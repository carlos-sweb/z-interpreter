//! Native `YAML` global namespace (compiled in only when `-Dyaml=true`).
//!
//! When `-Dyaml=false` (the default), `install()` is a compile-time no-op and
//! `z-yaml` is neither fetched nor linked, keeping `z-interpreter` 100% pure
//! ECMA-262 for Test262 and minimal builds.
//!
//! When `-Dyaml=true`, installs `YAML` as a first-class non-enumerable global
//! namespace with `Symbol.toStringTag = "YAML"`:
//! - `YAML.parse(text[, reviver])`: YAML 1.2 Core Schema via `zyaml.Document`,
//!   iteratively materialized directly into GC-tracked JS values in a single
//!   pass (no recursive `gcAdoptTree`), with JS `ToString` coercion, optional
//!   `reviver`, `RangeError` on `DepthExceeded`/`AliasLimitExceeded`, and
//!   `SyntaxError` on malformed YAML.
//! - `YAML.parseAll(text)`: parses multi-document YAML streams into a JS Array.
//! - `YAML.stringify(value)`: JS-aware block-style YAML 1.2 serializer respecting
//!   getters, `Proxy` traps, `toJSON()`, `BigInt` (`i64` range), `Date`
//!   (ISO-8601 string), cycle detection (`TypeError`), and SIMD-accelerated
//!   scalar/number formatting via `zyaml.simd` and `zyaml.number_fmt`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const build_options = @import("build_options");
const zvalue = @import("zvalue");
const zyaml = if (build_options.enable_yaml) @import("zyaml") else void;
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

/// Installs the native `YAML` global when `-Dyaml=true`; no-op when false.
pub fn install(self: *Interpreter) !void {
    if (comptime !build_options.enable_yaml) return;

    const yaml_obj = try installBuiltin(self, .{
        .name = "YAML",
        .statics = &.{
            .{ .name = "parse", .value = .{ .method = .{ .call = yamlParse, .arity = 2 } } },
            .{ .name = "parseAll", .value = .{ .method = .{ .call = yamlParseAll, .arity = 1 } } },
            .{ .name = "stringify", .value = .{ .method = .{ .call = yamlStringify, .arity = 1 } } },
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
// YAML.parse(text[, reviver]) & YAML.parseAll(text)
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

fn scalarNodeToGCValue(self: *Interpreter, doc: *const zyaml.Document, n: zyaml.Node) !JSValue {
    return switch (n.rawTag()) {
        .null_val => JSValue.NULL,
        .bool_false => JSValue.fromBool(false),
        .bool_true => JSValue.fromBool(true),
        .int => JSValue.fromNumber(@floatFromInt(n.payload.i)),
        .float => JSValue.fromNumber(n.payload.f),
        .string => try self.gcNewString(doc.resolveString(n)),
        else => unreachable,
    };
}

/// Iteratively materialize a node of `zyaml.Document` directly into GC-tracked
/// `JSValue` objects/arrays/strings (single pass, no C-stack recursion).
fn nodeToGCValue(self: *Interpreter, allocator: Allocator, doc: *const zyaml.Document, root_nid: u32) !JSValue {
    const Frame = struct {
        is_map: bool,
        src_id: u32,
        cursor: usize,
        dst: JSValue,
    };

    const rn = doc.nodes[root_nid];
    var root_val: JSValue = undefined;
    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(allocator);

    switch (rn.rawTag()) {
        .map => {
            const mid: u32 = @intCast(rn.payload.u);
            root_val = try self.ordinaryObject();
            errdefer root_val.deinit();
            const len = doc.maps[mid].entries.items.len;
            if (len > 0) {
                try root_val.asObject().value.properties.ensureTotalCapacity(self.gc_allocator, len);
            }
            try stack.append(allocator, .{ .is_map = true, .src_id = mid, .cursor = 0, .dst = root_val });
        },
        .seq => {
            const sid: u32 = @intCast(rn.payload.u);
            root_val = try self.gcNewArray();
            errdefer root_val.deinit();
            try stack.append(allocator, .{ .is_map = false, .src_id = sid, .cursor = 0, .dst = root_val });
        },
        else => return scalarNodeToGCValue(self, doc, rn),
    }

    errdefer root_val.deinit();

    while (stack.items.len > 0) {
        const top = &stack.items[stack.items.len - 1];
        if (top.is_map) {
            const entries = doc.maps[top.src_id].entries.items;
            if (top.cursor >= entries.len) {
                _ = stack.pop();
                continue;
            }
            const e = entries[top.cursor];
            top.cursor += 1;
            const key = doc.resolveKey(e.key);
            const cn = doc.nodes[e.node_idx];
            switch (cn.rawTag()) {
                .map => {
                    const child_mid: u32 = @intCast(cn.payload.u);
                    const child_obj = try self.ordinaryObject();
                    const clen = doc.maps[child_mid].entries.items.len;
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
                    try stack.append(allocator, .{ .is_map = true, .src_id = child_mid, .cursor = 0, .dst = child_obj });
                },
                .seq => {
                    const child_sid: u32 = @intCast(cn.payload.u);
                    const child_arr = try self.gcNewArray();
                    insertFreshGCProp(top.dst.asObject(), key, child_arr) catch |err| {
                        child_arr.deinit();
                        return err;
                    };
                    try stack.append(allocator, .{ .is_map = false, .src_id = child_sid, .cursor = 0, .dst = child_arr });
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
            const items = doc.seqs[top.src_id].items.items;
            if (top.cursor >= items.len) {
                _ = stack.pop();
                continue;
            }
            const child_nid = items[top.cursor];
            top.cursor += 1;
            const cn = doc.nodes[child_nid];
            switch (cn.rawTag()) {
                .map => {
                    const child_mid: u32 = @intCast(cn.payload.u);
                    const child_obj = try self.ordinaryObject();
                    const clen = doc.maps[child_mid].entries.items.len;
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
                    try stack.append(allocator, .{ .is_map = true, .src_id = child_mid, .cursor = 0, .dst = child_obj });
                },
                .seq => {
                    const child_sid: u32 = @intCast(cn.payload.u);
                    const child_arr = try self.gcNewArray();
                    _ = top.dst.asArray().value.push(child_arr) catch |err| {
                        child_arr.deinit();
                        return err;
                    };
                    try stack.append(allocator, .{ .is_map = false, .src_id = child_sid, .cursor = 0, .dst = child_arr });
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

    return root_val;
}

fn internalizeYamlProperty(self: *Interpreter, allocator: Allocator, holder: JSValue, name: []const u8, reviver: JSValue) anyerror!JSValue {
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
                const new_el = try internalizeYamlProperty(self, allocator, val, k, reviver);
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
    if (comptime !build_options.enable_yaml) unreachable;
    const self = interp(ctx);
    const yaml_str = try self.toDisplayStringJS(allocator, arg(args, 0));
    defer allocator.free(yaml_str);

    var doc = zyaml.Document.parse(allocator, yaml_str) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.DepthExceeded => return self.throwError(.range_error, "YAML nesting depth exceeded", .{}),
        error.AliasLimitExceeded => return self.throwError(.range_error, "YAML alias expansion limit exceeded", .{}),
        else => return self.throwError(.syntax_error, "Unexpected token in YAML: {t}", .{err}),
    };
    defer doc.deinit();

    const unfiltered = if (doc.roots.len > 0)
        try nodeToGCValue(self, allocator, &doc, doc.roots[0])
    else
        JSValue.NULL;

    const reviver = arg(args, 1);
    if (!property_desc.isCallable(reviver)) return unfiltered;

    const root = try self.ordinaryObject();
    defer root.deinit();
    try root.asObject().value.set("", unfiltered);
    return internalizeYamlProperty(self, allocator, root, "", reviver);
}

fn yamlParseAll(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = this_value;
    if (comptime !build_options.enable_yaml) unreachable;
    const self = interp(ctx);
    const yaml_str = try self.toDisplayStringJS(allocator, arg(args, 0));
    defer allocator.free(yaml_str);

    var doc = zyaml.Document.parseAll(allocator, yaml_str) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.DepthExceeded => return self.throwError(.range_error, "YAML nesting depth exceeded", .{}),
        error.AliasLimitExceeded => return self.throwError(.range_error, "YAML alias expansion limit exceeded", .{}),
        else => return self.throwError(.syntax_error, "Unexpected token in YAML: {t}", .{err}),
    };
    defer doc.deinit();

    const arr = try self.gcNewArray();
    errdefer arr.deinit();
    for (doc.roots) |root_nid| {
        const val = try nodeToGCValue(self, allocator, &doc, root_nid);
        _ = arr.asArray().value.push(val) catch |err| {
            val.deinit();
            return err;
        };
    }
    return arr;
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
        if (depth > 0) try st.buf.appendNTimes(st.allocator, ' ', depth * 2);
    }

    fn writeScalarString(st: *YamlStringifyState, s: []const u8) !void {
        try st.buf.ensureUnusedCapacity(st.allocator, s.len * 6 + 2);
        const dst = st.buf.items.ptr + st.buf.items.len;
        const end = zyaml.simd.writeYamlScalarRaw(dst, s);
        st.buf.items.len = @intFromPtr(end) - @intFromPtr(st.buf.items.ptr);
    }

    fn pushSeen(st: *YamlStringifyState, value: JSValue) anyerror!bool {
        const addr = Interpreter.heapBoxAddress(value) orelse return false;
        for (st.stack.items) |prev| {
            if (prev == addr) {
                return st.self.throwError(.type_error, "Converting circular structure to YAML", .{});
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
                return self.throwError(.type_error, "Cannot serialize a revoked Proxy to YAML", .{});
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
            try st.buf.ensureUnusedCapacity(st.allocator, zyaml.number_fmt.MAX_NUMBER_BYTES);
            const dst = st.buf.items.ptr + st.buf.items.len;
            const end = zyaml.number_fmt.writeJsNumber(dst, n);
            st.buf.items.len = @intFromPtr(end) - @intFromPtr(st.buf.items.ptr);
        },
        .bigint => |box| {
            const dec = try box.value.toString(st.allocator, 10);
            defer st.allocator.free(dec);
            const iv = std.fmt.parseInt(i64, dec, 10) catch {
                return self.throwError(.type_error, "BigInt value out of YAML 64-bit signed integer range", .{});
            };
            try st.buf.ensureUnusedCapacity(st.allocator, zyaml.number_fmt.MAX_NUMBER_BYTES);
            const dst = st.buf.items.ptr + st.buf.items.len;
            const end = zyaml.number_fmt.writeI64(dst, iv);
            st.buf.items.len = @intFromPtr(end) - @intFromPtr(st.buf.items.ptr);
        },
        .string => |box| try st.writeScalarString(box.value.data),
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
                // Peek if empty object or non-empty via writeBlockValue after colon:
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
    if (comptime !build_options.enable_yaml) unreachable;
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
