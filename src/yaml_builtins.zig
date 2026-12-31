//! Native `YAML` global namespace (compiled in when `-Dyaml=true` or `-Dyaml-external=true`).
//!
//! Decoupled from `z-yaml` package internals: all parsing and validation delegate
//! to `yaml_bridge.zig` (which supports both direct Zig `zyaml` v1.0.0 and external
//! C-ABI v1 `libzyaml.{a,lib,so}` / `libzyaml_stub.{a,lib,so}`), while `YAML.stringify`
//! handles JS semantics (getters, `Proxy`, `toJSON`, `BigInt`, `Date`, cycles, depth limit)
//! with local YAML 1.2 Core Schema scalar quoting and `coercion.toDisplayString`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const build_options = @import("build_options");
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;

const interpreter_mod = @import("interpreter.zig");
const Interpreter = interpreter_mod.Interpreter;
const yaml_bridge = @import("yaml_bridge.zig");
const coercion = @import("coercion.zig");
const native_helpers = @import("native_helpers.zig");
const builtin_helpers = @import("builtin_helpers.zig");
const property_desc = @import("property_desc.zig");
const object_builtins = @import("object_builtins.zig");
const regex_builtins = @import("regex_builtins.zig");

const interp = native_helpers.interp;
const arg = native_helpers.arg;
const installBuiltin = builtin_helpers.installBuiltin;

const yaml_compiled = build_options.enable_yaml or build_options.yaml_external;
const MAX_STRINGIFY_DEPTH: usize = 512;

/// Installs the native `YAML` global (called by `yaml_bridge.install()` when enabled).
pub fn install(self: *Interpreter) !void {
    if (comptime !yaml_compiled) return;

    const yaml_obj = try installBuiltin(self, .{
        .name = "YAML",
        .statics = &.{
            .{ .name = "parse", .value = .{ .method = .{ .call = yamlParse, .arity = 2 } } },
            .{ .name = "parseAll", .value = .{ .method = .{ .call = yamlParseAll, .arity = 1 } } },
            .{ .name = "stringify", .value = .{ .method = .{ .call = yamlStringify, .arity = 1 } } },
            .{ .name = "validate", .value = .{ .method = .{ .call = yamlValidate, .arity = 1 } } },
        },
    });
    const tag_key = try regex_builtins.wellKnownKey(self, "toStringTag");
    defer self.gc_allocator.free(tag_key);
    try yaml_obj.asObject().value.defineProperty(tag_key, try self.gcNewString("YAML"), .{
        .writable = false,
        .enumerable = false,
        .configurable = true,
    });
}

// ============================================================================
// YAML.parse(text[, reviver]), YAML.parseAll(text), YAML.validate(text)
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
    try o.asObject().value.set("format", try self.gcNewString("yaml"));
    if (loc) |l| {
        try o.asObject().value.set("line", JSValue.fromNumber(@floatFromInt(l.line)));
        try o.asObject().value.set("column", JSValue.fromNumber(@floatFromInt(l.column)));
        try o.asObject().value.set("offset", JSValue.fromNumber(@floatFromInt(l.offset)));
    }
    owned = false;
    return self.throwValue(o);
}

fn throwBridgeError(self: *Interpreter, err: yaml_bridge.ParseError, diag: *const yaml_bridge.ErrorDiagnostic) anyerror {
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
        error.DepthExceeded => throwFormatError(self, .range_error, "DEPTH_EXCEEDED", "YAML [DEPTH_EXCEEDED]: maximum YAML nesting depth exceeded", null),
        error.AliasLimitExceeded => throwFormatError(self, .range_error, "ALIAS_LIMIT_EXCEEDED", "YAML [ALIAS_LIMIT_EXCEEDED]: YAML alias expansion limit exceeded", null),
        error.InvalidYaml => throwFormatError(self, .syntax_error, "UNEXPECTED_TOKEN", "YAML [UNEXPECTED_TOKEN]: unexpected token in YAML", null),
    };
}

fn isInternalKey(k: []const u8) bool {
    return k.len > 0 and k[0] == 0;
}

fn isArrayValue(self: *Interpreter, v: JSValue) anyerror!bool {
    var cur = v;
    while (cur.isProxy()) {
        if (cur.asProxy().value.handler.isNull()) {
            return throwFormatError(self, .type_error, "REVOKED_PROXY", "YAML [REVOKED_PROXY]: Cannot perform 'IsArray' on a proxy that has been revoked", null);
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

fn internalizeYamlProperty(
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
                const new_el = try internalizeYamlProperty(self, allocator, val, key, reviver);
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
                const new_el = try internalizeYamlProperty(self, allocator, val, k, reviver);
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

fn yamlParse(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = this_value;
    if (comptime !yaml_compiled) unreachable;
    const self = interp(ctx);
    const yaml_str = try self.toDisplayStringJS(allocator, arg(args, 0));
    defer allocator.free(yaml_str);

    var diag: yaml_bridge.ErrorDiagnostic = .{};
    const unfiltered = yaml_bridge.parseToJSValue(self, allocator, yaml_str, &diag) catch |err| {
        return throwBridgeError(self, err, &diag);
    };

    const reviver = arg(args, 1);
    if (!property_desc.isCallable(reviver)) return unfiltered;

    const root = try self.ordinaryObject();
    defer root.deinit();
    try root.asObject().value.set("", unfiltered);
    return internalizeYamlProperty(self, allocator, root, "", reviver);
}

fn yamlParseAll(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = this_value;
    if (comptime !yaml_compiled) unreachable;
    const self = interp(ctx);
    const yaml_str = try self.toDisplayStringJS(allocator, arg(args, 0));
    defer allocator.free(yaml_str);

    var diag: yaml_bridge.ErrorDiagnostic = .{};
    return yaml_bridge.parseAllToJSValue(self, allocator, yaml_str, &diag) catch |err| {
        return throwBridgeError(self, err, &diag);
    };
}

fn yamlValidate(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = this_value;
    if (comptime !yaml_compiled) unreachable;
    const self = interp(ctx);
    const yaml_str = try self.toDisplayStringJS(allocator, arg(args, 0));
    defer allocator.free(yaml_str);
    return JSValue.fromBool(yaml_bridge.validate(allocator, yaml_str));
}

// ============================================================================
// Local YAML 1.2 Core Schema scalar quoting & escaping (zero zyaml import)
// ============================================================================

const hex_lower: [16]u8 = "0123456789abcdef".*;

inline fn checkedNeed(len: usize, mult: usize, add: usize) error{OutOfMemory}!usize {
    const scaled = std.math.mul(usize, len, mult) catch return error.OutOfMemory;
    return std.math.add(usize, scaled, add) catch return error.OutOfMemory;
}

fn isYamlKeyword(s: []const u8) bool {
    return switch (s.len) {
        4 => std.mem.eql(u8, s, "null") or std.mem.eql(u8, s, "Null") or std.mem.eql(u8, s, "NULL") or
            std.mem.eql(u8, s, "true") or std.mem.eql(u8, s, "True") or std.mem.eql(u8, s, "TRUE"),
        5 => std.mem.eql(u8, s, "false") or std.mem.eql(u8, s, "False") or std.mem.eql(u8, s, "FALSE"),
        else => false,
    };
}

/// Checks if a non-empty string starting with `'0'..'9'` matches a YAML 1.2 Core
/// Schema integer (`0x..`, `0o..`, decimal) or float (`1.5`, `1e10`, `1.`).
fn looksLikeYamlNumber(s: []const u8) bool {
    if (s.len == 0) return false;
    if (s[0] == '0' and s.len >= 3) {
        if (s[1] == 'x') {
            for (s[2..]) |c| {
                if (!std.ascii.isHex(c)) return false;
            }
            return true;
        }
        if (s[1] == 'o') {
            for (s[2..]) |c| {
                if (c < '0' or c > '7') return false;
            }
            return true;
        }
    }
    var i: usize = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {}
    if (i == 0) return false;
    if (i == s.len) return true;
    if (s[i] == '.') {
        i += 1;
        while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {}
        if (i == s.len) return true;
    }
    if (s[i] == 'e' or s[i] == 'E') {
        i += 1;
        if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
        const exp_start = i;
        while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {}
        return i > exp_start and i == s.len;
    }
    return false;
}

fn canBeUnquotedYaml(s: []const u8) bool {
    if (s.len == 0) return false;
    const first = s[0];
    const last = s[s.len - 1];
    if (first == ' ' or first == '\t' or last == ' ' or last == '\t') return false;

    switch (first) {
        '-', '?', ':', ',', '[', ']', '{', '}', '#', '&', '*', '!', '|', '>', '\'', '"', '%', '@', '`', '~', '.', '+' => return false,
        '0'...'9' => if (looksLikeYamlNumber(s)) return false,
        't', 'T', 'f', 'F', 'n', 'N' => if (isYamlKeyword(s)) return false,
        else => {},
    }

    for (s, 0..) |c, i| {
        if (c < 0x20 or c == 0x7F) return false;
        switch (c) {
            ',', '[', ']', '{', '}' => return false,
            ':' => if (i + 1 == s.len or s[i + 1] == ' ' or s[i + 1] == '\t') return false,
            '#' => if (i == 0 or s[i - 1] == ' ' or s[i - 1] == '\t') return false,
            else => {},
        }
    }
    return true;
}

fn appendYamlScalar(allocator: Allocator, buf: *std.ArrayList(u8), s: []const u8) !void {
    if (canBeUnquotedYaml(s)) {
        try buf.appendSlice(allocator, s);
        return;
    }
    const need = try checkedNeed(s.len, 4, 2);
    try buf.ensureUnusedCapacity(allocator, need);
    buf.appendAssumeCapacity('"');
    for (s) |c| {
        switch (c) {
            0x00 => buf.appendSliceAssumeCapacity("\\0"),
            0x07 => buf.appendSliceAssumeCapacity("\\a"),
            0x08 => buf.appendSliceAssumeCapacity("\\b"),
            0x09 => buf.appendSliceAssumeCapacity("\\t"),
            0x0A => buf.appendSliceAssumeCapacity("\\n"),
            0x0B => buf.appendSliceAssumeCapacity("\\v"),
            0x0C => buf.appendSliceAssumeCapacity("\\f"),
            0x0D => buf.appendSliceAssumeCapacity("\\r"),
            0x1B => buf.appendSliceAssumeCapacity("\\e"),
            '"' => buf.appendSliceAssumeCapacity("\\\""),
            '\\' => buf.appendSliceAssumeCapacity("\\\\"),
            0x01...0x06, 0x0E...0x1A, 0x1C...0x1F, 0x7F => {
                buf.appendSliceAssumeCapacity(&.{ '\\', 'x', hex_lower[c >> 4], hex_lower[c & 0x0F] });
            },
            else => buf.appendAssumeCapacity(c),
        }
    }
    buf.appendAssumeCapacity('"');
}

// ============================================================================
// YAML.stringify(value) — JS-aware (getters, Proxy, toJSON, BigInt, cycles)
// ============================================================================

const YamlStringifyState = struct {
    self: *Interpreter,
    allocator: Allocator,
    buf: std.ArrayList(u8) = .empty,
    stack: std.ArrayList(usize) = .empty,

    fn deinit(st: *YamlStringifyState) void {
        st.buf.deinit(st.allocator);
        st.stack.deinit(st.allocator);
    }

    fn writeIndent(st: *YamlStringifyState, depth: usize) !void {
        if (depth == 0) return;
        const spaces = std.math.mul(usize, depth, 2) catch return error.OutOfMemory;
        try st.buf.appendNTimes(st.allocator, ' ', spaces);
    }

    fn writeScalarString(st: *YamlStringifyState, s: []const u8) !void {
        try appendYamlScalar(st.allocator, &st.buf, s);
    }

    fn pushSeen(st: *YamlStringifyState, value: JSValue) anyerror!bool {
        if (st.stack.items.len >= MAX_STRINGIFY_DEPTH) {
            return throwFormatError(st.self, .range_error, "DEPTH_EXCEEDED", "YAML [DEPTH_EXCEEDED]: maximum YAML nesting depth exceeded", null);
        }
        const addr = Interpreter.heapBoxAddress(value) orelse return false;
        for (st.stack.items) |prev| {
            if (prev == addr) {
                return throwFormatError(st.self, .type_error, "CIRCULAR_STRUCTURE", "YAML [CIRCULAR_STRUCTURE]: converting circular structure to YAML", null);
            }
        }
        try st.stack.append(st.allocator, addr);
        return true;
    }

    fn popSeen(st: *YamlStringifyState, pushed: bool) void {
        if (pushed) _ = st.stack.pop();
    }
};

fn isObjectLikeNonArray(self: *Interpreter, v: JSValue) anyerror!bool {
    if (v.isObject()) return true;
    if (v.isProxy()) {
        if (try isArrayValue(self, v)) return false;
        var cur = v;
        while (cur.isProxy()) {
            if (cur.asProxy().value.handler.isNull()) {
                return throwFormatError(self, .type_error, "REVOKED_PROXY", "YAML [REVOKED_PROXY]: cannot serialize a revoked Proxy to YAML", null);
            }
            cur = cur.asProxy().value.target;
        }
        return cur.isObject();
    }
    return false;
}

/// Apply `toJSON(key)` and unbox boxed primitives (`new Number`/`String`/`Boolean`/`BigInt`).
/// Returns an owned `JSValue` (caller must `.deinit()`).
fn resolveValue(st: *YamlStringifyState, key: []const u8, initial: JSValue) anyerror!JSValue {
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

fn writeScalarValue(st: *YamlStringifyState, value: JSValue) anyerror!void {
    const self = st.self;
    switch (value.unpack()) {
        .undefined, .null, .symbol, .function => try st.buf.appendSlice(st.allocator, "null"),
        .boolean => |b| try st.buf.appendSlice(st.allocator, if (b) "true" else "false"),
        .number => |n| {
            if (std.math.isNan(n)) {
                try st.buf.appendSlice(st.allocator, ".nan");
            } else if (std.math.isPositiveInf(n)) {
                try st.buf.appendSlice(st.allocator, ".inf");
            } else if (std.math.isNegativeInf(n)) {
                try st.buf.appendSlice(st.allocator, "-.inf");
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
                return throwFormatError(self, .type_error, "BIGINT_OUT_OF_RANGE", "YAML [BIGINT_OUT_OF_RANGE]: BigInt value out of YAML 64-bit signed integer range", null);
            };
            var num_buf: [32]u8 = undefined;
            const num_s = std.fmt.bufPrint(&num_buf, "{d}", .{iv}) catch unreachable;
            try st.buf.appendSlice(st.allocator, num_s);
        },
        .string => |box| try st.writeScalarString(box.value.slice()),
        .date => |box| {
            const iso = box.value.toISOString(st.allocator) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return st.buf.appendSlice(st.allocator, "null"),
            };
            defer st.allocator.free(iso);
            try st.writeScalarString(iso);
        },
        else => try st.buf.appendSlice(st.allocator, "null"),
    }
}

fn isOmittedObjectProp(v: JSValue) bool {
    return v.isUndefined() or v.isSymbol() or property_desc.isCallable(v);
}

fn writeBlockValue(st: *YamlStringifyState, value: JSValue, depth: usize, inline_first: bool) anyerror!void {
    const self = st.self;
    if (try isArrayValue(self, value)) {
        const pushed = try st.pushSeen(value);
        defer st.popSeen(pushed);
        const len_v = try self.getProperty(value, "length");
        defer len_v.deinit();
        const len = try builtin_helpers.toLength(self, len_v);
        if (len == 0) {
            try st.buf.appendSlice(st.allocator, "[]\n");
            return;
        }
        var i: usize = 0;
        while (i < len) : (i += 1) {
            if (!(i == 0 and inline_first)) try st.writeIndent(depth);
            try st.buf.appendSlice(st.allocator, "- ");
            var kbuf: [32]u8 = undefined;
            const k = std.fmt.bufPrint(&kbuf, "{d}", .{i}) catch unreachable;
            const raw_el = try self.getProperty(value, k);
            const el = try resolveValue(st, k, raw_el);
            defer el.deinit();
            if (try isArrayValue(self, el) or try isObjectLikeNonArray(self, el)) {
                try writeBlockValue(st, el, depth + 1, true);
            } else {
                try writeScalarValue(st, el);
                try st.buf.append(st.allocator, '\n');
            }
        }
        return;
    }

    if (try isObjectLikeNonArray(self, value)) {
        const pushed = try st.pushSeen(value);
        defer st.popSeen(pushed);
        const keys = try object_builtins.ownEnumerableKeys(@ptrCast(self), st.allocator, value);
        defer {
            for (keys) |k| st.allocator.free(k);
            st.allocator.free(keys);
        }

        var wrote_any = false;
        for (keys) |k| {
            if (isInternalKey(k)) continue;
            const raw_v = try self.getProperty(value, k);
            const v = try resolveValue(st, k, raw_v);
            defer v.deinit();
            if (isOmittedObjectProp(v)) continue;

            if (!wrote_any and inline_first) {
                // First key after `- ` starts immediately on the same line.
            } else {
                try st.writeIndent(depth);
            }
            wrote_any = true;
            try st.writeScalarString(k);

            if (try isArrayValue(self, v)) {
                const len_v = try self.getProperty(v, "length");
                defer len_v.deinit();
                const len = try builtin_helpers.toLength(self, len_v);
                if (len == 0) {
                    try st.buf.appendSlice(st.allocator, ": []\n");
                } else {
                    try st.buf.appendSlice(st.allocator, ":\n");
                    try writeBlockValue(st, v, depth + 1, false);
                }
            } else if (try isObjectLikeNonArray(self, v)) {
                const save_len = st.buf.items.len;
                try st.buf.appendSlice(st.allocator, ":\n");
                const before_child = st.buf.items.len;
                try writeBlockValue(st, v, depth + 1, false);
                if (std.mem.eql(u8, st.buf.items[before_child..], "{}\n")) {
                    st.buf.items.len = save_len;
                    try st.buf.appendSlice(st.allocator, ": {}\n");
                }
            } else {
                try st.buf.appendSlice(st.allocator, ": ");
                try writeScalarValue(st, v);
                try st.buf.append(st.allocator, '\n');
            }
        }
        if (!wrote_any) {
            try st.buf.appendSlice(st.allocator, "{}\n");
        }
        return;
    }

    try writeScalarValue(st, value);
    try st.buf.append(st.allocator, '\n');
}

fn yamlStringify(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = this_value;
    if (comptime !yaml_compiled) unreachable;
    const self = interp(ctx);
    var st = YamlStringifyState{
        .self = self,
        .allocator = allocator,
    };
    defer st.deinit();

    const root_val = try resolveValue(&st, "", arg(args, 0).retain());
    defer root_val.deinit();

    try st.buf.ensureTotalCapacity(allocator, 256);
    try writeBlockValue(&st, root_val, 0, false);

    return self.gcNewString(st.buf.items);
}
