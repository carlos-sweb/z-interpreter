//! Native `TOML` global namespace (compiled in when `-Dtoml=true` or `-Dtoml-external=true`).
//!
//! Decoupled from `z-toml` package internals: all parsing and validation delegate
//! to `toml_bridge.zig` (which supports both direct Zig `ztoml` v1.0.0 and external
//! C-ABI v1 `libztoml.{a,lib,so}` / `libztoml_stub.{a,lib,so}`), while `TOML.stringify`
//! handles JS semantics (getters, `Proxy`, `toJSON`, `BigInt`, `Date`, cycles, depth limit)
//! with local TOML 1.0.0 key/string quoting and `coercion.toDisplayString`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const build_options = @import("build_options");
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;

const interpreter_mod = @import("interpreter.zig");
const Interpreter = interpreter_mod.Interpreter;
const toml_bridge = @import("toml_bridge.zig");
const coercion = @import("coercion.zig");
const native_helpers = @import("native_helpers.zig");
const builtin_helpers = @import("builtin_helpers.zig");
const property_desc = @import("property_desc.zig");
const object_builtins = @import("object_builtins.zig");
const regex_builtins = @import("regex_builtins.zig");

const interp = native_helpers.interp;
const arg = native_helpers.arg;
const installBuiltin = builtin_helpers.installBuiltin;

const toml_compiled = build_options.enable_toml or build_options.toml_external;
const MAX_STRINGIFY_DEPTH: usize = 512;

/// Installs the native `TOML` global (called by `toml_bridge.install()` when enabled).
pub fn install(self: *Interpreter) !void {
    if (comptime !toml_compiled) return;

    const toml_obj = try installBuiltin(self, .{
        .name = "TOML",
        .statics = &.{
            .{ .name = "parse", .value = .{ .method = .{ .call = tomlParse, .arity = 2 } } },
            .{ .name = "stringify", .value = .{ .method = .{ .call = tomlStringify, .arity = 1 } } },
            .{ .name = "validate", .value = .{ .method = .{ .call = tomlValidate, .arity = 1 } } },
        },
    });
    const tag_key = try regex_builtins.wellKnownKey(self, "toStringTag");
    defer self.gc_allocator.free(tag_key);
    try toml_obj.asObject().value.defineProperty(tag_key, try self.gcNewString("TOML"), .{
        .writable = false,
        .enumerable = false,
        .configurable = true,
    });
}

// ============================================================================
// TOML.parse(text[, reviver]) & TOML.validate(text)
// ============================================================================

const ErrorLocation = struct {
    line: u32,
    column: u32,
    offset: usize,
};

fn throwFormatError(
    self: *Interpreter,
    kind: zvalue.ErrorKind,
    code: []const u8,
    msg: []const u8,
    loc: ?ErrorLocation,
) anyerror {
    var o = try self.gcNewObject();
    var owned = true;
    errdefer if (owned) o.deinit();
    const proto = self.protos.errorProtoFor(kind);
    if (proto.tag() == .object) {
        try o.asObject().value.setPrototype(&proto.asObject().value);
    }
    o.asObject().value.is_error_data = true;
    const hidden = zvalue.PropertyDescriptor{ .writable = true, .enumerable = false, .configurable = true };
    try o.asObject().value.defineProperty("message", try self.gcNewString(msg), hidden);
    try o.asObject().value.set("code", try self.gcNewString(code));
    try o.asObject().value.set("format", try self.gcNewString("toml"));
    if (loc) |l| {
        try o.asObject().value.set("line", JSValue.fromNumber(@floatFromInt(l.line)));
        try o.asObject().value.set("column", JSValue.fromNumber(@floatFromInt(l.column)));
        try o.asObject().value.set("offset", JSValue.fromNumber(@floatFromInt(l.offset)));
    }
    owned = false;
    return self.throwValue(o);
}

fn throwBridgeError(self: *Interpreter, err: toml_bridge.ParseError, diag: *const toml_bridge.ErrorDiagnostic) anyerror {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    if (diag.code_len > 0) {
        const loc: ?ErrorLocation = if (diag.has_loc) .{
            .line = diag.line,
            .column = diag.column,
            .offset = diag.offset,
        } else null;
        return throwFormatError(self, diag.kind, diag.codeSlice(), diag.messageSlice(), loc);
    }
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.DepthExceeded => throwFormatError(self, .range_error, "DEPTH_EXCEEDED", "TOML [DEPTH_EXCEEDED]: maximum TOML nesting depth exceeded", null),
        error.InvalidToml => throwFormatError(self, .syntax_error, "UNEXPECTED_TOKEN", "TOML [UNEXPECTED_TOKEN]: unexpected token in TOML", null),
    };
}

fn isInternalKey(k: []const u8) bool {
    return k.len > 0 and k[0] == 0;
}

fn isArrayValue(self: *Interpreter, v: JSValue) anyerror!bool {
    var cur = v;
    while (cur.isProxy()) {
        if (cur.asProxy().value.handler.isNull()) {
            return throwFormatError(self, .type_error, "REVOKED_PROXY", "TOML [REVOKED_PROXY]: Cannot perform 'IsArray' on a proxy that has been revoked", null);
        }
        cur = cur.asProxy().value.target;
    }
    return cur.isArray();
}

fn createDataProperty(self: *Interpreter, obj: JSValue, key: []const u8, val: JSValue) anyerror!bool {
    var d = property_desc.ParsedDesc{
        .has_value = true,
        .value = val,
        .has_writable = true,
        .writable = true,
        .has_enumerable = true,
        .enumerable = true,
        .has_configurable = true,
        .configurable = true,
    };
    return property_desc.defineOwnProperty(self, obj, key, &d);
}

fn internalizeTomlProperty(
    self: *Interpreter,
    allocator: Allocator,
    holder: JSValue,
    name: []const u8,
    reviver: JSValue,
) anyerror!JSValue {
    const val = try self.getProperty(holder, name);
    defer val.deinit();

    if (builtin_helpers.isObjectLike(val)) {
        if (try isArrayValue(self, val)) {
            const len_v = try self.getProperty(val, "length");
            defer len_v.deinit();
            const len = try builtin_helpers.toLength(self, len_v);
            var i: usize = 0;
            while (i < len) : (i += 1) {
                var idx_buf: [32]u8 = undefined;
                const key = std.fmt.bufPrint(&idx_buf, "{d}", .{i}) catch unreachable;
                const new_el = try internalizeTomlProperty(self, allocator, val, key, reviver);
                defer new_el.deinit();
                if (new_el.isUndefined()) {
                    _ = try self.deletePropertyOnValue(val, key);
                } else {
                    _ = try createDataProperty(self, val, key, new_el);
                }
            }
        } else {
            const keys = try object_builtins.ownEnumerableKeys(@ptrCast(self), allocator, val);
            defer {
                for (keys) |k| allocator.free(k);
                allocator.free(keys);
            }
            for (keys) |k| {
                if (isInternalKey(k)) continue;
                const new_el = try internalizeTomlProperty(self, allocator, val, k, reviver);
                defer new_el.deinit();
                if (new_el.isUndefined()) {
                    _ = try self.deletePropertyOnValue(val, k);
                } else {
                    _ = try createDataProperty(self, val, k, new_el);
                }
            }
        }
    }
    const name_val = try self.gcNewString(name);
    defer name_val.deinit();
    return self.callValue(reviver, holder, &.{ name_val, val }, "reviver");
}

fn tomlParse(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = this_value;
    if (comptime !toml_compiled) unreachable;
    const self = interp(ctx);
    const toml_str = try self.toDisplayStringJS(allocator, arg(args, 0));
    defer allocator.free(toml_str);

    var diag: toml_bridge.ErrorDiagnostic = .{};
    const unfiltered = toml_bridge.parseToJSValue(self, allocator, toml_str, &diag) catch |err| {
        return throwBridgeError(self, err, &diag);
    };

    const reviver = arg(args, 1);
    if (!property_desc.isCallable(reviver)) return unfiltered;

    const root = try self.ordinaryObject();
    defer root.deinit();
    try root.asObject().value.set("", unfiltered);
    return internalizeTomlProperty(self, allocator, root, "", reviver);
}

fn tomlValidate(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = this_value;
    if (comptime !toml_compiled) unreachable;
    const self = interp(ctx);
    const toml_str = try self.toDisplayStringJS(allocator, arg(args, 0));
    defer allocator.free(toml_str);
    return JSValue.fromBool(toml_bridge.validate(allocator, toml_str));
}

// ============================================================================
// Local TOML 1.0.0 key & basic string quoting (zero ztoml import)
// ============================================================================

const hex_lower: [16]u8 = "0123456789abcdef".*;

inline fn checkedNeed(len: usize, mult: usize, add: usize) error{OutOfMemory}!usize {
    const scaled = std.math.mul(usize, len, mult) catch return error.OutOfMemory;
    return std.math.add(usize, scaled, add) catch return error.OutOfMemory;
}

fn isBareTomlKey(key: []const u8) bool {
    if (key.len == 0) return false;
    for (key) |c| {
        const ok = (c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or
            (c >= '0' and c <= '9') or c == '_' or c == '-';
        if (!ok) return false;
    }
    return true;
}

fn appendTomlQuotedString(allocator: Allocator, buf: *std.ArrayList(u8), s: []const u8) !void {
    const need = try checkedNeed(s.len, 6, 2);
    try buf.ensureUnusedCapacity(allocator, need);
    buf.appendAssumeCapacity('"');
    for (s) |c| {
        switch (c) {
            '"' => buf.appendSliceAssumeCapacity("\\\""),
            '\\' => buf.appendSliceAssumeCapacity("\\\\"),
            0x08 => buf.appendSliceAssumeCapacity("\\b"),
            0x0C => buf.appendSliceAssumeCapacity("\\f"),
            '\n' => buf.appendSliceAssumeCapacity("\\n"),
            '\r' => buf.appendSliceAssumeCapacity("\\r"),
            '\t' => buf.appendSliceAssumeCapacity("\\t"),
            0x00...0x07, 0x0B, 0x0E...0x1F, 0x7F => {
                buf.appendSliceAssumeCapacity(&.{ '\\', 'u', '0', '0', hex_lower[c >> 4], hex_lower[c & 0x0F] });
            },
            else => buf.appendAssumeCapacity(c),
        }
    }
    buf.appendAssumeCapacity('"');
}

fn appendTomlKey(allocator: Allocator, buf: *std.ArrayList(u8), key: []const u8) !void {
    if (isBareTomlKey(key)) {
        try buf.appendSlice(allocator, key);
    } else {
        try appendTomlQuotedString(allocator, buf, key);
    }
}

// ============================================================================
// TOML.stringify(value) — JS-aware (getters, Proxy, toJSON, BigInt, cycles)
// ============================================================================

const TomlStringifyState = struct {
    self: *Interpreter,
    allocator: Allocator,
    buf: std.ArrayList(u8) = .empty,
    stack: std.ArrayList(usize) = .empty,

    fn deinit(st: *TomlStringifyState) void {
        st.buf.deinit(st.allocator);
        st.stack.deinit(st.allocator);
    }

    fn writeKey(st: *TomlStringifyState, key: []const u8) !void {
        try appendTomlKey(st.allocator, &st.buf, key);
    }

    fn writeQuotedString(st: *TomlStringifyState, s: []const u8) !void {
        try appendTomlQuotedString(st.allocator, &st.buf, s);
    }

    fn writeDottedPath(st: *TomlStringifyState, path: []const []const u8) !void {
        for (path, 0..) |seg, i| {
            if (i != 0) try st.buf.append(st.allocator, '.');
            try st.writeKey(seg);
        }
    }

    fn pushSeen(st: *TomlStringifyState, value: JSValue) anyerror!bool {
        if (st.stack.items.len >= MAX_STRINGIFY_DEPTH) {
            return throwFormatError(st.self, .range_error, "DEPTH_EXCEEDED", "TOML [DEPTH_EXCEEDED]: maximum TOML nesting depth exceeded", null);
        }
        const addr = Interpreter.heapBoxAddress(value) orelse return false;
        for (st.stack.items) |prev| {
            if (prev == addr) {
                return throwFormatError(st.self, .type_error, "CIRCULAR_STRUCTURE", "TOML [CIRCULAR_STRUCTURE]: converting circular structure to TOML", null);
            }
        }
        try st.stack.append(st.allocator, addr);
        return true;
    }

    fn popSeen(st: *TomlStringifyState, pushed: bool) void {
        if (pushed) _ = st.stack.pop();
    }
};

fn isOmittedInTable(v: JSValue) bool {
    if (property_desc.isCallable(v)) return true;
    return switch (v.tag()) {
        .undefined, .null, .symbol, .function, .map, .set, .regex, .@"error", .promise => true,
        else => false,
    };
}

fn isTableLike(self: *Interpreter, v: JSValue) anyerror!bool {
    if (v.isObject()) return true;
    if (v.isProxy()) {
        if (try isArrayValue(self, v)) return false;
        var cur = v;
        while (cur.isProxy()) {
            if (cur.asProxy().value.handler.isNull()) {
                return throwFormatError(self, .type_error, "REVOKED_PROXY", "TOML [REVOKED_PROXY]: cannot serialize a revoked Proxy to TOML", null);
            }
            cur = cur.asProxy().value.target;
        }
        return cur.isObject();
    }
    return false;
}

/// Apply `toJSON(key)` and unbox boxed primitives (`new Number`/`String`/`Boolean`/`BigInt`).
/// Returns an owned `JSValue` (caller must `.deinit()`).
fn resolveValue(st: *TomlStringifyState, key: []const u8, initial: JSValue) anyerror!JSValue {
    const self = st.self;
    var value = initial;
    errdefer value.deinit();

    if (builtin_helpers.isObjectLike(value) or value.isBigInt()) {
        const to_json = try self.getProperty(value, "toJSON");
        defer to_json.deinit();
        if (property_desc.isCallable(to_json)) {
            const key_val = try self.gcNewString(key);
            defer key_val.deinit();
            const next = try self.callValue(to_json, value, &.{key_val}, "toJSON");
            value.deinit();
            value = next;
        }
    }

    if (value.isObject()) {
        if (self.primitive_wrapper_data.get(@intFromPtr(value.asObject()))) |boxed| {
            if (boxed.isNumber()) {
                const n = try builtin_helpers.toNumberStrict(self, value);
                value.deinit();
                value = JSValue.fromNumber(n);
            } else if (boxed.isString()) {
                const s = try self.toDisplayStringJS(st.allocator, value);
                defer st.allocator.free(s);
                value.deinit();
                value = try self.gcNewString(s);
            } else if (boxed.isBool()) {
                const b = boxed.asBool();
                value.deinit();
                value = JSValue.fromBool(b);
            } else if (boxed.isBigInt()) {
                const bi = boxed.retain();
                value.deinit();
                value = bi;
            }
        }
    }

    return value;
}

fn writeInlineResolved(st: *TomlStringifyState, value: JSValue) anyerror!void {
    const self = st.self;
    if (isOmittedInTable(value)) {
        return throwFormatError(self, .type_error, "UNSERIALIZABLE", "TOML [UNSERIALIZABLE]: value cannot be serialized to TOML", null);
    }
    switch (value.unpack()) {
        .boolean => |b| try st.buf.appendSlice(st.allocator, if (b) "true" else "false"),
        .number => |n| {
            if (std.math.isNan(n)) {
                try st.buf.appendSlice(st.allocator, "nan");
            } else if (std.math.isPositiveInf(n)) {
                try st.buf.appendSlice(st.allocator, "inf");
            } else if (std.math.isNegativeInf(n)) {
                try st.buf.appendSlice(st.allocator, "-inf");
            } else {
                const s = try coercion.toDisplayString(st.allocator, value);
                defer st.allocator.free(s);
                try st.buf.appendSlice(st.allocator, s);
            }
        },
        .bigint => |box| {
            const dec = try box.value.toString(st.allocator, 10);
            defer st.allocator.free(dec);
            const iv = std.fmt.parseInt(i64, dec, 10) catch {
                return throwFormatError(self, .type_error, "BIGINT_OUT_OF_RANGE", "TOML [BIGINT_OUT_OF_RANGE]: BigInt value out of TOML 64-bit signed integer range", null);
            };
            var num_buf: [32]u8 = undefined;
            const num_s = std.fmt.bufPrint(&num_buf, "{d}", .{iv}) catch unreachable;
            try st.buf.appendSlice(st.allocator, num_s);
        },
        .string => |box| try st.writeQuotedString(box.value.slice()),
        .date => |box| {
            const iso = box.value.toISOString(st.allocator) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return st.buf.appendSlice(st.allocator, "\"\""),
            };
            defer st.allocator.free(iso);
            try st.writeQuotedString(iso);
        },
        else => {
            if (try isArrayValue(self, value)) {
                const pushed = try st.pushSeen(value);
                defer st.popSeen(pushed);
                try st.buf.append(st.allocator, '[');
                const len_v = try self.getProperty(value, "length");
                defer len_v.deinit();
                const len = try builtin_helpers.toLength(self, len_v);
                var i: usize = 0;
                while (i < len) : (i += 1) {
                    if (i != 0) try st.buf.appendSlice(st.allocator, ", ");
                    var kbuf: [32]u8 = undefined;
                    const k = std.fmt.bufPrint(&kbuf, "{d}", .{i}) catch unreachable;
                    const raw_el = try self.getProperty(value, k);
                    const el = try resolveValue(st, k, raw_el);
                    defer el.deinit();
                    try writeInlineResolved(st, el);
                }
                try st.buf.append(st.allocator, ']');
                return;
            }
            if (try isTableLike(self, value)) {
                const pushed = try st.pushSeen(value);
                defer st.popSeen(pushed);
                try st.buf.append(st.allocator, '{');
                const keys = try object_builtins.ownEnumerableKeys(@ptrCast(self), st.allocator, value);
                defer {
                    for (keys) |k| st.allocator.free(k);
                    st.allocator.free(keys);
                }
                var wrote_one = false;
                for (keys) |k| {
                    if (isInternalKey(k)) continue;
                    const raw_v = try self.getProperty(value, k);
                    const v = try resolveValue(st, k, raw_v);
                    defer v.deinit();
                    if (isOmittedInTable(v)) continue;
                    if (wrote_one) try st.buf.appendSlice(st.allocator, ", ");
                    wrote_one = true;
                    try st.writeKey(k);
                    try st.buf.appendSlice(st.allocator, " = ");
                    try writeInlineResolved(st, v);
                }
                try st.buf.append(st.allocator, '}');
                return;
            }
            return throwFormatError(self, .type_error, "UNSERIALIZABLE", "TOML [UNSERIALIZABLE]: value cannot be serialized to TOML", null);
        },
    }
}

const ResolvedEntry = struct {
    key: []const u8,
    val: JSValue,
    is_table: bool,
    is_aot: bool,
};

fn isResolvedArrayOfTables(self: *Interpreter, st: *TomlStringifyState, arr_val: JSValue) anyerror!bool {
    const len_v = try self.getProperty(arr_val, "length");
    defer len_v.deinit();
    const len = try builtin_helpers.toLength(self, len_v);
    if (len == 0) return false;
    var i: usize = 0;
    while (i < len) : (i += 1) {
        var kbuf: [32]u8 = undefined;
        const k = std.fmt.bufPrint(&kbuf, "{d}", .{i}) catch unreachable;
        const raw_el = try self.getProperty(arr_val, k);
        const el = try resolveValue(st, k, raw_el);
        defer el.deinit();
        if (!try isTableLike(self, el)) return false;
    }
    return true;
}

fn writeTableSection(st: *TomlStringifyState, obj: JSValue, path: *std.ArrayList([]const u8)) anyerror!void {
    const self = st.self;
    const pushed = try st.pushSeen(obj);
    defer st.popSeen(pushed);

    const keys = try object_builtins.ownEnumerableKeys(@ptrCast(self), st.allocator, obj);
    defer {
        for (keys) |k| st.allocator.free(k);
        st.allocator.free(keys);
    }

    var resolved: std.ArrayList(ResolvedEntry) = .empty;
    defer {
        for (resolved.items) |*e| e.val.deinit();
        resolved.deinit(st.allocator);
    }

    for (keys) |k| {
        if (isInternalKey(k)) continue;
        const raw_v = try self.getProperty(obj, k);
        const v = try resolveValue(st, k, raw_v);
        if (isOmittedInTable(v)) {
            v.deinit();
            continue;
        }
        const is_tbl = isTableLike(self, v) catch |err| {
            v.deinit();
            return err;
        };
        const is_aot = if (!is_tbl and (isArrayValue(self, v) catch |err| {
            v.deinit();
            return err;
        }))
            isResolvedArrayOfTables(self, st, v) catch |err| {
                v.deinit();
                return err;
            }
        else
            false;
        resolved.append(st.allocator, .{
            .key = k,
            .val = v,
            .is_table = is_tbl,
            .is_aot = is_aot,
        }) catch |err| {
            v.deinit();
            return err;
        };
    }

    // 1. Direct keys (scalars, regular arrays) first.
    for (resolved.items) |e| {
        if (e.is_table or e.is_aot) continue;
        try st.writeKey(e.key);
        try st.buf.appendSlice(st.allocator, " = ");
        try writeInlineResolved(st, e.val);
        try st.buf.append(st.allocator, '\n');
    }

    // 2. Subtable `[path]` and array-of-tables `[[path]]` sections.
    for (resolved.items) |e| {
        if (e.is_table) {
            try path.append(st.allocator, e.key);
            defer _ = path.pop();
            if (st.buf.items.len > 0) try st.buf.append(st.allocator, '\n');
            try st.buf.append(st.allocator, '[');
            try st.writeDottedPath(path.items);
            try st.buf.appendSlice(st.allocator, "]\n");
            try writeTableSection(st, e.val, path);
        } else if (e.is_aot) {
            const arr_pushed = try st.pushSeen(e.val);
            defer st.popSeen(arr_pushed);
            try path.append(st.allocator, e.key);
            defer _ = path.pop();
            const len_v = try self.getProperty(e.val, "length");
            defer len_v.deinit();
            const len = try builtin_helpers.toLength(self, len_v);
            var i: usize = 0;
            while (i < len) : (i += 1) {
                var kbuf: [32]u8 = undefined;
                const k = std.fmt.bufPrint(&kbuf, "{d}", .{i}) catch unreachable;
                const raw_el = try self.getProperty(e.val, k);
                const el = try resolveValue(st, k, raw_el);
                defer el.deinit();
                if (st.buf.items.len > 0) try st.buf.append(st.allocator, '\n');
                try st.buf.appendSlice(st.allocator, "[[");
                try st.writeDottedPath(path.items);
                try st.buf.appendSlice(st.allocator, "]]\n");
                try writeTableSection(st, el, path);
            }
        }
    }
}

fn tomlStringify(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = this_value;
    if (comptime !toml_compiled) unreachable;
    const self = interp(ctx);
    var st = TomlStringifyState{
        .self = self,
        .allocator = allocator,
    };
    defer st.deinit();

    const root_val = try resolveValue(&st, "", arg(args, 0).retain());
    defer root_val.deinit();

    if (!try isTableLike(self, root_val)) {
        return throwFormatError(self, .type_error, "TOP_LEVEL_NOT_OBJECT", "TOML [TOP_LEVEL_NOT_OBJECT]: top-level value must be an object", null);
    }

    var path: std.ArrayList([]const u8) = .empty;
    defer path.deinit(allocator);
    try st.buf.ensureTotalCapacity(allocator, 256);
    try writeTableSection(&st, root_val, &path);

    return self.gcNewString(st.buf.items);
}
