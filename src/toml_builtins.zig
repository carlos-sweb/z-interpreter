//! Native `TOML` global namespace (compiled in only when `-Dtoml=true`).
//!
//! When `-Dtoml=false` (the default), `install()` is a compile-time no-op and
//! `z-toml` is neither fetched nor linked, keeping `z-interpreter` 100% pure
//! ECMA-262 for Test262 and minimal builds.
//!
//! When `-Dtoml=true`, installs `TOML` as a first-class non-enumerable global
//! namespace with `Symbol.toStringTag = "TOML"`:
//! - `TOML.parse(text[, reviver])`: TOML 1.0.0 compliant via `ztoml.Document`,
//!   iteratively materialized directly into GC-tracked JS values in a single
//!   pass (no recursive `gcAdoptTree`), with JS `ToString` coercion, optional
//!   `reviver`, `RangeError` on `DepthExceeded`, and `SyntaxError` on malformed
//!   TOML.
//! - `TOML.stringify(value)`: JS-aware serializer respecting getters, `Proxy`
//!   traps, `toJSON()`, `BigInt` (exact `i64` range), `Date` (ISO-8601 string),
//!   cycle detection (`TypeError`), and SIMD-accelerated key/string/number
//!   formatting via `ztoml.simd` and `ztoml.number_fmt`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const build_options = @import("build_options");
const zvalue = @import("zvalue");
const ztoml = if (build_options.enable_toml) @import("ztoml") else void;
const JSValue = zvalue.JSValue;

const interpreter_mod = @import("interpreter.zig");
const Interpreter = interpreter_mod.Interpreter;
const native_helpers = @import("native_helpers.zig");
const builtin_helpers = @import("builtin_helpers.zig");
const property_desc = @import("property_desc.zig");
const object_builtins = @import("object_builtins.zig");
const regex_builtins = @import("regex_builtins.zig");

const interp = native_helpers.interp;
const arg = native_helpers.arg;
const installBuiltin = builtin_helpers.installBuiltin;

/// Installs the native `TOML` global when `-Dtoml=true`; no-op when false.
pub fn install(self: *Interpreter) !void {
    if (comptime !build_options.enable_toml) return;

    const toml_obj = try installBuiltin(self, .{
        .name = "TOML",
        .statics = &.{
            .{ .name = "parse", .value = .{ .method = .{ .call = tomlParse, .arity = 2 } } },
            .{ .name = "stringify", .value = .{ .method = .{ .call = tomlStringify, .arity = 1 } } },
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
// TOML.parse(text[, reviver]) — single-pass iterative GC materialization
// ============================================================================

fn isInternalKey(k: []const u8) bool {
    return k.len > 0 and k[0] == 0;
}

fn isArrayValue(self: *Interpreter, v: JSValue) anyerror!bool {
    var cur = v;
    while (cur.isProxy()) {
        if (cur.asProxy().value.handler.isNull()) {
            return self.throwError(.type_error, "Cannot perform 'IsArray' on a proxy that has been revoked", .{});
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

fn insertFreshGCProp(obj_box: anytype, key: []const u8, val: JSValue) !void {
    const o = &obj_box.value;
    const gop = try o.properties.getOrPut(o.allocator, key);
    if (gop.found_existing) {
        gop.value_ptr.value.deinit();
        gop.value_ptr.value = val;
        return;
    }
    const key_copy = o.allocator.dupe(u8, key) catch |err| {
        o.properties.swapRemoveAt(gop.index);
        return err;
    };
    gop.key_ptr.* = key_copy;
    gop.value_ptr.* = .{ .value = val };
    if ((o.shape_id & 0x8000_0000) == 0) {
        const seed = @as(u64, o.shape_id) ^ ((@as(u64, gop.index) << 8) | 0b111);
        const h = std.hash.Wyhash.hash(seed, key);
        const folded: u32 = @truncate(h ^ (h >> 32));
        const clean = folded & 0x7FFF_FFFF;
        o.shape_id = if (clean <= 1) clean | 2 else clean;
    }
}

fn scalarNodeToGCValue(self: *Interpreter, doc: *const ztoml.Document, n: ztoml.Node) !JSValue {
    return switch (n.rawTag()) {
        .bool_false => JSValue.fromBool(false),
        .bool_true => JSValue.fromBool(true),
        .int => JSValue.fromNumber(@floatFromInt(n.payload.i)),
        .float => JSValue.fromNumber(n.payload.f),
        .string => try self.gcNewString(doc.resolveString(n)),
        .offset_datetime, .local_datetime, .local_date, .local_time => blk: {
            const dt = n.unpackDateTime();
            var buf: [ztoml.datetime.MAX_DATETIME_BYTES]u8 = undefined;
            const end = dt.writeRaw(&buf);
            const slice = buf[0 .. @intFromPtr(end) - @intFromPtr(&buf)];
            break :blk try self.gcNewString(slice);
        },
        else => unreachable,
    };
}

/// Iteratively materialize a parsed `ztoml.Document` directly into GC-tracked
/// `JSValue` objects/arrays/strings (no second `gcAdoptTree` pass, no C-stack
/// recursion).
fn documentToGCValue(self: *Interpreter, allocator: Allocator, doc: *const ztoml.Document) !JSValue {
    const Frame = struct {
        is_table: bool,
        src_id: u32,
        cursor: usize,
        dst: JSValue,
    };

    const root_obj = try self.ordinaryObject();
    errdefer root_obj.deinit();

    const root_entries_len = doc.tables[0].entries.items.len;
    if (root_entries_len > 0) {
        try root_obj.asObject().value.properties.ensureTotalCapacity(self.gc_allocator, root_entries_len);
    }

    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(allocator);
    try stack.append(allocator, .{ .is_table = true, .src_id = 0, .cursor = 0, .dst = root_obj });

    while (stack.items.len > 0) {
        const top = &stack.items[stack.items.len - 1];
        if (top.is_table) {
            const entries = doc.tables[top.src_id].entries.items;
            if (top.cursor >= entries.len) {
                _ = stack.pop();
                continue;
            }
            const e = entries[top.cursor];
            top.cursor += 1;
            const key = doc.resolveKey(e.key);
            const cn = doc.nodes[e.node_idx];
            switch (cn.rawTag()) {
                .table => {
                    const child_tid: u32 = @intCast(cn.payload.u);
                    const child_obj = try self.ordinaryObject();
                    const clen = doc.tables[child_tid].entries.items.len;
                    if (clen > 0) {
                        child_obj.asObject().value.properties.ensureTotalCapacity(self.gc_allocator, clen) catch |err| {
                            child_obj.deinit();
                            return err;
                        };
                    }
                    insertFreshGCProp(top.dst.asObject(), key, child_obj) catch |err| {
                        child_obj.deinit();
                        return err;
                    };
                    try stack.append(allocator, .{ .is_table = true, .src_id = child_tid, .cursor = 0, .dst = child_obj });
                },
                .array, .array_of_tables => {
                    const child_aid: u32 = @intCast(cn.payload.u);
                    const child_arr = try self.gcNewArray();
                    insertFreshGCProp(top.dst.asObject(), key, child_arr) catch |err| {
                        child_arr.deinit();
                        return err;
                    };
                    try stack.append(allocator, .{ .is_table = false, .src_id = child_aid, .cursor = 0, .dst = child_arr });
                },
                else => {
                    const val = try scalarNodeToGCValue(self, doc, cn);
                    insertFreshGCProp(top.dst.asObject(), key, val) catch |err| {
                        val.deinit();
                        return err;
                    };
                },
            }
        } else {
            const items = doc.arrays[top.src_id].items.items;
            if (top.cursor >= items.len) {
                _ = stack.pop();
                continue;
            }
            const child_nid = items[top.cursor];
            top.cursor += 1;
            const cn = doc.nodes[child_nid];
            switch (cn.rawTag()) {
                .table => {
                    const child_tid: u32 = @intCast(cn.payload.u);
                    const child_obj = try self.ordinaryObject();
                    const clen = doc.tables[child_tid].entries.items.len;
                    if (clen > 0) {
                        child_obj.asObject().value.properties.ensureTotalCapacity(self.gc_allocator, clen) catch |err| {
                            child_obj.deinit();
                            return err;
                        };
                    }
                    _ = top.dst.asArray().value.push(child_obj) catch |err| {
                        child_obj.deinit();
                        return err;
                    };
                    try stack.append(allocator, .{ .is_table = true, .src_id = child_tid, .cursor = 0, .dst = child_obj });
                },
                .array, .array_of_tables => {
                    const child_aid: u32 = @intCast(cn.payload.u);
                    const child_arr = try self.gcNewArray();
                    _ = top.dst.asArray().value.push(child_arr) catch |err| {
                        child_arr.deinit();
                        return err;
                    };
                    try stack.append(allocator, .{ .is_table = false, .src_id = child_aid, .cursor = 0, .dst = child_arr });
                },
                else => {
                    const val = try scalarNodeToGCValue(self, doc, cn);
                    _ = top.dst.asArray().value.push(val) catch |err| {
                        val.deinit();
                        return err;
                    };
                },
            }
        }
    }

    return root_obj;
}

fn internalizeTomlProperty(self: *Interpreter, allocator: Allocator, holder: JSValue, name: []const u8, reviver: JSValue) anyerror!JSValue {
    const val = try self.getProperty(holder, name);
    defer val.deinit();
    if (builtin_helpers.isObjectLike(val)) {
        if (try isArrayValue(self, val)) {
            const len_v = try self.getProperty(val, "length");
            defer len_v.deinit();
            const len = try builtin_helpers.toLength(self, len_v);
            var i: usize = 0;
            while (i < len) : (i += 1) {
                var kbuf: [32]u8 = undefined;
                const k = std.fmt.bufPrint(&kbuf, "{d}", .{i}) catch unreachable;
                const new_el = try internalizeTomlProperty(self, allocator, val, k, reviver);
                defer new_el.deinit();
                if (new_el.isUndefined()) {
                    _ = try self.deletePropertyOnValue(val, k);
                } else {
                    _ = try createDataProperty(self, val, k, new_el);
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
    if (comptime !build_options.enable_toml) unreachable;
    const self = interp(ctx);
    const toml_str = try self.toDisplayStringJS(allocator, arg(args, 0));
    defer allocator.free(toml_str);

    var doc = ztoml.Document.parse(allocator, toml_str) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.DepthExceeded => return self.throwError(.range_error, "TOML nesting depth exceeded", .{}),
        else => return self.throwError(.syntax_error, "Unexpected token in TOML: {t}", .{err}),
    };
    defer doc.deinit();

    const unfiltered = try documentToGCValue(self, allocator, &doc);
    const reviver = arg(args, 1);
    if (!property_desc.isCallable(reviver)) return unfiltered;

    const root = try self.ordinaryObject();
    defer root.deinit();
    try root.asObject().value.set("", unfiltered);
    return internalizeTomlProperty(self, allocator, root, "", reviver);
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
        try st.buf.ensureUnusedCapacity(st.allocator, key.len * 6 + 2);
        const dst = st.buf.items.ptr + st.buf.items.len;
        const end = ztoml.simd.writeKeyRaw(dst, key);
        st.buf.items.len = @intFromPtr(end) - @intFromPtr(st.buf.items.ptr);
    }

    fn writeQuotedString(st: *TomlStringifyState, s: []const u8) !void {
        try st.buf.ensureUnusedCapacity(st.allocator, s.len * 6 + 2);
        const dst = st.buf.items.ptr + st.buf.items.len;
        const end = ztoml.simd.writeQuotedStringRaw(dst, s);
        st.buf.items.len = @intFromPtr(end) - @intFromPtr(st.buf.items.ptr);
    }

    fn writeDottedPath(st: *TomlStringifyState, path: []const []const u8) !void {
        for (path, 0..) |seg, i| {
            if (i != 0) try st.buf.append(st.allocator, '.');
            try st.writeKey(seg);
        }
    }

    fn pushSeen(st: *TomlStringifyState, value: JSValue) anyerror!bool {
        const addr = Interpreter.heapBoxAddress(value) orelse return false;
        for (st.stack.items) |prev| {
            if (prev == addr) {
                return st.self.throwError(.type_error, "Converting circular structure to TOML", .{});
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
                return self.throwError(.type_error, "Cannot serialize a revoked Proxy to TOML", .{});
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
        return self.throwError(.type_error, "Cannot stringify value to TOML", .{});
    }
    switch (value.unpack()) {
        .boolean => |b| try st.buf.appendSlice(st.allocator, if (b) "true" else "false"),
        .number => |n| {
            try st.buf.ensureUnusedCapacity(st.allocator, ztoml.number_fmt.MAX_NUMBER_BYTES);
            const dst = st.buf.items.ptr + st.buf.items.len;
            const end = ztoml.number_fmt.writeJsNumber(dst, n);
            st.buf.items.len = @intFromPtr(end) - @intFromPtr(st.buf.items.ptr);
        },
        .bigint => |box| {
            const dec = try box.value.toString(st.allocator, 10);
            defer st.allocator.free(dec);
            const iv = std.fmt.parseInt(i64, dec, 10) catch {
                return self.throwError(.type_error, "BigInt value out of TOML 64-bit signed integer range", .{});
            };
            try st.buf.ensureUnusedCapacity(st.allocator, ztoml.number_fmt.MAX_NUMBER_BYTES);
            const dst = st.buf.items.ptr + st.buf.items.len;
            const end = ztoml.number_fmt.writeI64(dst, iv);
            st.buf.items.len = @intFromPtr(end) - @intFromPtr(st.buf.items.ptr);
        },
        .string => |box| try st.writeQuotedString(box.value.data),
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
            return self.throwError(.type_error, "Cannot stringify value to TOML", .{});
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

    // Evaluate every property ONCE (so getters and Proxy traps fire exactly once per key).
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
    if (comptime !build_options.enable_toml) unreachable;
    const self = interp(ctx);
    var st = TomlStringifyState{
        .self = self,
        .allocator = allocator,
    };
    defer st.deinit();

    const root_val = try resolveValue(&st, "", arg(args, 0).retain());
    defer root_val.deinit();

    if (!try isTableLike(self, root_val)) {
        return self.throwError(.type_error, "Cannot stringify value to TOML: top-level value must be an object", .{});
    }

    var path: std.ArrayList([]const u8) = .empty;
    defer path.deinit(allocator);
    try st.buf.ensureTotalCapacity(allocator, 256);
    try writeTableSection(&st, root_val, &path);

    return self.gcNewString(st.buf.items);
}
