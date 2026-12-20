//! Clean dual-mode bridge between `z-interpreter` (ECMA-262) and `z-json v1.0.0` (RFC 8259).
//!
//! - When `build_options.json_external == false` (default for direct builds, unit tests, Test262):
//!   imports the pure-Zig `zjson` v1.0.0 package directly.
//! - When `build_options.json_external == true` (used by `libzrun-core` in `z-run`):
//!   does NOT import `zjson`; links against the official C-ABI v1 symbols from `include/zjson.h`,
//!   satisfied at link time by either:
//!     • `libzjson.{a,lib,so}` (~162 KB, from `carlos-sweb/z-json v1.0.0`), or
//!     • `libzjson_stub.{a,lib,so}` (~1.2 KB, where `zjson_abi_version() == 0`).
//!
//! All JS objects/arrays/strings are created directly via `Interpreter`'s GC constructors
//! (`ordinaryObject`, `gcNewArray`, `gcNewString`) in a single iterative O(N) pass over
//! `z-json`'s flat-arena tape — zero duplicated VM code, zero callback VTables, zero leaks.

const std = @import("std");
const Allocator = std.mem.Allocator;
const build_options = @import("build_options");
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;
const Interpreter = @import("interpreter.zig").Interpreter;
const json_builtins = @import("json_builtins.zig");

pub const RawJsonKind = enum {
    primitive,
    container,
    invalid,
};

// ── External C-ABI v1 declarations (exact match with z-json/include/zjson.h) ─

const ZJsonDocument = opaque {};
const ZJsonStr = extern struct {
    ptr: ?[*]const u8,
    len: usize,
};

const ZJSON_INVALID_INDEX: usize = std.math.maxInt(usize);

const ZJSON_TAG_NULL: u32 = 0;
const ZJSON_TAG_BOOL_FALSE: u32 = 1;
const ZJSON_TAG_BOOL_TRUE: u32 = 2;
const ZJSON_TAG_INT: u32 = 3;
const ZJSON_TAG_UINT: u32 = 4;
const ZJSON_TAG_FLOAT: u32 = 5;
const ZJSON_TAG_STRING: u32 = 6;
const ZJSON_TAG_ARRAY: u32 = 7;
const ZJSON_TAG_OBJECT: u32 = 8;

extern fn zjson_abi_version() callconv(.c) u32;
extern fn zjson_parse_opts(input: ?[*]const u8, input_len: usize, max_depth: u32, strict_utf8: bool) callconv(.c) ?*ZJsonDocument;
extern fn zjson_free(doc: ?*ZJsonDocument) callconv(.c) void;
extern fn zjson_doc_root(doc: ?*const ZJsonDocument) callconv(.c) usize;
extern fn zjson_node_tag(doc: ?*const ZJsonDocument, idx: usize) callconv(.c) u32;
extern fn zjson_node_i64(doc: ?*const ZJsonDocument, idx: usize) callconv(.c) i64;
extern fn zjson_node_u64(doc: ?*const ZJsonDocument, idx: usize) callconv(.c) u64;
extern fn zjson_node_f64(doc: ?*const ZJsonDocument, idx: usize) callconv(.c) f64;
extern fn zjson_node_str(doc: ?*const ZJsonDocument, idx: usize) callconv(.c) ZJsonStr;
extern fn zjson_array_first(doc: ?*const ZJsonDocument, arr_idx: usize) callconv(.c) usize;
extern fn zjson_array_next(doc: ?*const ZJsonDocument, arr_idx: usize, elem_idx: usize) callconv(.c) usize;
extern fn zjson_object_first(doc: ?*const ZJsonDocument, obj_idx: usize) callconv(.c) usize;
extern fn zjson_object_next(doc: ?*const ZJsonDocument, obj_idx: usize, key_idx: usize) callconv(.c) usize;
extern fn zjson_object_key(doc: ?*const ZJsonDocument, key_idx: usize) callconv(.c) ZJsonStr;
extern fn zjson_object_val(doc: ?*const ZJsonDocument, key_idx: usize) callconv(.c) usize;

fn cStrSlice(s: ZJsonStr) []const u8 {
    return if (s.ptr) |p| p[0..s.len] else "";
}

// ── Public API used by builtins.zig, interpreter_module.zig & json_builtins.zig ─

pub fn isEnabled() bool {
    if (comptime build_options.json_external) {
        return zjson_abi_version() == 1;
    } else {
        return true;
    }
}

pub fn install(self: *Interpreter) !void {
    if (!isEnabled()) return;
    try json_builtins.install(self);
}

pub fn parseModule(self: *Interpreter, source: []const u8, specifier: []const u8) !JSValue {
    if (!isEnabled()) {
        return self.throwError(.reference_error, "JSON is disabled (set json = true in zrun.toml)", .{});
    }
    return parseToJSValue(self, source) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => self.throwError(.syntax_error, "Unexpected token in JSON module '{s}'", .{specifier}),
    };
}

/// Parse JSON text (with `strict_utf8 = false` for ECMA-262 lone-surrogate WTF-8
/// compatibility) and materialize directly into GC-tracked `JSValue` nodes in O(N).
pub fn parseToJSValue(self: *Interpreter, source: []const u8) !JSValue {
    if (comptime build_options.json_external) {
        return parseExternalCAbi(self, source);
    } else {
        return parseDirectZig(self, source);
    }
}

/// Classify a JSON text for `JSON.rawJSON(text)` without allocating JS objects.
pub fn classifyRawJson(allocator: Allocator, source: []const u8) !RawJsonKind {
    if (comptime build_options.json_external) {
        const doc = zjson_parse_opts(source.ptr, source.len, 0, false) orelse return .invalid;
        defer zjson_free(doc);
        const root = zjson_doc_root(doc);
        if (root == ZJSON_INVALID_INDEX) return .invalid;
        const tag = zjson_node_tag(doc, root);
        return if (tag == ZJSON_TAG_ARRAY or tag == ZJSON_TAG_OBJECT) .container else .primitive;
    } else {
        const zjson = @import("zjson");
        var doc = zjson.parseWithOptions(allocator, source, .{ .strict_utf8 = false }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .invalid,
        };
        defer doc.deinit();
        const tag = doc.root().tag();
        return if (tag == .array or tag == .object) .container else .primitive;
    }
}

/// Decode a raw JSON string literal (e.g. `"foo\nbar"`) into an arena-owned slice
/// for `JsonSourceScanner` (`JSON.parse` reviver `context.source` matching).
pub fn decodeKeyString(arena: Allocator, raw_key: []const u8) ?[]const u8 {
    if (comptime build_options.json_external) {
        const doc = zjson_parse_opts(raw_key.ptr, raw_key.len, 0, false) orelse return null;
        defer zjson_free(doc);
        const root = zjson_doc_root(doc);
        if (root == ZJSON_INVALID_INDEX or zjson_node_tag(doc, root) != ZJSON_TAG_STRING) return null;
        return arena.dupe(u8, cStrSlice(zjson_node_str(doc, root))) catch null;
    } else {
        const zjson = @import("zjson");
        var doc = zjson.parseWithOptions(arena, raw_key, .{ .strict_utf8 = false }) catch return null;
        defer doc.deinit();
        const s = doc.root().asString() orelse return null;
        return arena.dupe(u8, s) catch null;
    }
}

// ── Mode 1: Direct pure-Zig z-json v1.0.0 materializer (iterative O(N)) ──────

fn parseDirectZig(self: *Interpreter, source: []const u8) !JSValue {
    const zjson = @import("zjson");
    var doc = zjson.parseWithOptions(self.gc_allocator, source, .{ .strict_utf8 = false }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJson,
    };
    defer doc.deinit();

    const Frame = struct {
        container: JSValue,
        is_object: bool,
        arr_it: zjson.ArrayIterator = undefined,
        obj_it: zjson.ObjectIterator = undefined,
    };

    const root_v = doc.root();
    switch (root_v.tag()) {
        .null_val => return JSValue.NULL,
        .bool_false => return JSValue.FALSE,
        .bool_true => return JSValue.TRUE,
        .int => return JSValue.fromNumber(@floatFromInt(root_v.asInt().?)),
        .uint => return JSValue.fromNumber(@floatFromInt(root_v.asUint().?)),
        .float => return JSValue.fromNumber(root_v.asFloat().?),
        .string => return self.gcNewString(root_v.asString().?),
        .array, .object => {},
    }

    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(self.gc_allocator);

    const root_js: JSValue = if (root_v.tag() == .array) try self.gcNewArray() else try self.ordinaryObject();
    errdefer root_js.deinit();

    if (root_v.tag() == .array) {
        try stack.append(self.gc_allocator, .{
            .container = root_js,
            .is_object = false,
            .arr_it = root_v.arrayIterator(),
        });
    } else {
        try stack.append(self.gc_allocator, .{
            .container = root_js,
            .is_object = true,
            .obj_it = root_v.objectIterator(),
        });
    }

    while (stack.items.len > 0) {
        const top = &stack.items[stack.items.len - 1];
        if (top.is_object) {
            if (top.obj_it.next()) |entry| {
                const v = entry.value;
                const js_val: JSValue = switch (v.tag()) {
                    .null_val => JSValue.NULL,
                    .bool_false => JSValue.FALSE,
                    .bool_true => JSValue.TRUE,
                    .int => JSValue.fromNumber(@floatFromInt(v.asInt().?)),
                    .uint => JSValue.fromNumber(@floatFromInt(v.asUint().?)),
                    .float => JSValue.fromNumber(v.asFloat().?),
                    .string => try self.gcNewString(v.asString().?),
                    .array => {
                        const child = try self.gcNewArray();
                        try top.container.asObject().value.set(entry.key, child);
                        try stack.append(self.gc_allocator, .{
                            .container = child,
                            .is_object = false,
                            .arr_it = v.arrayIterator(),
                        });
                        continue;
                    },
                    .object => {
                        const child = try self.ordinaryObject();
                        try top.container.asObject().value.set(entry.key, child);
                        try stack.append(self.gc_allocator, .{
                            .container = child,
                            .is_object = true,
                            .obj_it = v.objectIterator(),
                        });
                        continue;
                    },
                };
                try top.container.asObject().value.set(entry.key, js_val);
            } else {
                _ = stack.pop();
            }
        } else {
            if (top.arr_it.next()) |v| {
                const js_val: JSValue = switch (v.tag()) {
                    .null_val => JSValue.NULL,
                    .bool_false => JSValue.FALSE,
                    .bool_true => JSValue.TRUE,
                    .int => JSValue.fromNumber(@floatFromInt(v.asInt().?)),
                    .uint => JSValue.fromNumber(@floatFromInt(v.asUint().?)),
                    .float => JSValue.fromNumber(v.asFloat().?),
                    .string => try self.gcNewString(v.asString().?),
                    .array => {
                        const child = try self.gcNewArray();
                        _ = try top.container.asArray().value.push(child);
                        try stack.append(self.gc_allocator, .{
                            .container = child,
                            .is_object = false,
                            .arr_it = v.arrayIterator(),
                        });
                        continue;
                    },
                    .object => {
                        const child = try self.ordinaryObject();
                        _ = try top.container.asArray().value.push(child);
                        try stack.append(self.gc_allocator, .{
                            .container = child,
                            .is_object = true,
                            .obj_it = v.objectIterator(),
                        });
                        continue;
                    },
                };
                _ = try top.container.asArray().value.push(js_val);
            } else {
                _ = stack.pop();
            }
        }
    }

    return root_js;
}

// ── Mode 2: External C-ABI v1 libzjson.{a,lib,so} materializer (iterative O(N))

fn parseExternalCAbi(self: *Interpreter, source: []const u8) !JSValue {
    const doc = zjson_parse_opts(source.ptr, source.len, 0, false) orelse return error.InvalidJson;
    defer zjson_free(doc);

    const root_idx = zjson_doc_root(doc);
    if (root_idx == ZJSON_INVALID_INDEX) return error.InvalidJson;

    const root_tag = zjson_node_tag(doc, root_idx);
    switch (root_tag) {
        ZJSON_TAG_NULL => return JSValue.NULL,
        ZJSON_TAG_BOOL_FALSE => return JSValue.FALSE,
        ZJSON_TAG_BOOL_TRUE => return JSValue.TRUE,
        ZJSON_TAG_INT => return JSValue.fromNumber(@floatFromInt(zjson_node_i64(doc, root_idx))),
        ZJSON_TAG_UINT => return JSValue.fromNumber(@floatFromInt(zjson_node_u64(doc, root_idx))),
        ZJSON_TAG_FLOAT => return JSValue.fromNumber(zjson_node_f64(doc, root_idx)),
        ZJSON_TAG_STRING => return self.gcNewString(cStrSlice(zjson_node_str(doc, root_idx))),
        ZJSON_TAG_ARRAY, ZJSON_TAG_OBJECT => {},
        else => return error.InvalidJson,
    }

    const Frame = struct {
        container: JSValue,
        is_object: bool,
        parent_idx: usize,
        cur_idx: usize,
    };

    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(self.gc_allocator);

    const root_js: JSValue = if (root_tag == ZJSON_TAG_ARRAY) try self.gcNewArray() else try self.ordinaryObject();
    errdefer root_js.deinit();

    try stack.append(self.gc_allocator, .{
        .container = root_js,
        .is_object = root_tag == ZJSON_TAG_OBJECT,
        .parent_idx = root_idx,
        .cur_idx = if (root_tag == ZJSON_TAG_OBJECT)
            zjson_object_first(doc, root_idx)
        else
            zjson_array_first(doc, root_idx),
    });

    while (stack.items.len > 0) {
        const top = &stack.items[stack.items.len - 1];
        if (top.cur_idx == ZJSON_INVALID_INDEX) {
            _ = stack.pop();
            continue;
        }

        if (top.is_object) {
            const key_idx = top.cur_idx;
            const key = cStrSlice(zjson_object_key(doc, key_idx));
            const val_idx = zjson_object_val(doc, key_idx);
            top.cur_idx = zjson_object_next(doc, top.parent_idx, key_idx);

            const vtag = zjson_node_tag(doc, val_idx);
            const js_val: JSValue = switch (vtag) {
                ZJSON_TAG_NULL => JSValue.NULL,
                ZJSON_TAG_BOOL_FALSE => JSValue.FALSE,
                ZJSON_TAG_BOOL_TRUE => JSValue.TRUE,
                ZJSON_TAG_INT => JSValue.fromNumber(@floatFromInt(zjson_node_i64(doc, val_idx))),
                ZJSON_TAG_UINT => JSValue.fromNumber(@floatFromInt(zjson_node_u64(doc, val_idx))),
                ZJSON_TAG_FLOAT => JSValue.fromNumber(zjson_node_f64(doc, val_idx)),
                ZJSON_TAG_STRING => try self.gcNewString(cStrSlice(zjson_node_str(doc, val_idx))),
                ZJSON_TAG_ARRAY => {
                    const child = try self.gcNewArray();
                    try top.container.asObject().value.set(key, child);
                    try stack.append(self.gc_allocator, .{
                        .container = child,
                        .is_object = false,
                        .parent_idx = val_idx,
                        .cur_idx = zjson_array_first(doc, val_idx),
                    });
                    continue;
                },
                ZJSON_TAG_OBJECT => {
                    const child = try self.ordinaryObject();
                    try top.container.asObject().value.set(key, child);
                    try stack.append(self.gc_allocator, .{
                        .container = child,
                        .is_object = true,
                        .parent_idx = val_idx,
                        .cur_idx = zjson_object_first(doc, val_idx),
                    });
                    continue;
                },
                else => return error.InvalidJson,
            };
            try top.container.asObject().value.set(key, js_val);
        } else {
            const elem_idx = top.cur_idx;
            top.cur_idx = zjson_array_next(doc, top.parent_idx, elem_idx);

            const vtag = zjson_node_tag(doc, elem_idx);
            const js_val: JSValue = switch (vtag) {
                ZJSON_TAG_NULL => JSValue.NULL,
                ZJSON_TAG_BOOL_FALSE => JSValue.FALSE,
                ZJSON_TAG_BOOL_TRUE => JSValue.TRUE,
                ZJSON_TAG_INT => JSValue.fromNumber(@floatFromInt(zjson_node_i64(doc, elem_idx))),
                ZJSON_TAG_UINT => JSValue.fromNumber(@floatFromInt(zjson_node_u64(doc, elem_idx))),
                ZJSON_TAG_FLOAT => JSValue.fromNumber(zjson_node_f64(doc, elem_idx)),
                ZJSON_TAG_STRING => try self.gcNewString(cStrSlice(zjson_node_str(doc, elem_idx))),
                ZJSON_TAG_ARRAY => {
                    const child = try self.gcNewArray();
                    _ = try top.container.asArray().value.push(child);
                    try stack.append(self.gc_allocator, .{
                        .container = child,
                        .is_object = false,
                        .parent_idx = elem_idx,
                        .cur_idx = zjson_array_first(doc, elem_idx),
                    });
                    continue;
                },
                ZJSON_TAG_OBJECT => {
                    const child = try self.ordinaryObject();
                    _ = try top.container.asArray().value.push(child);
                    try stack.append(self.gc_allocator, .{
                        .container = child,
                        .is_object = true,
                        .parent_idx = elem_idx,
                        .cur_idx = zjson_object_first(doc, elem_idx),
                    });
                    continue;
                },
                else => return error.InvalidJson,
            };
            _ = try top.container.asArray().value.push(js_val);
        }
    }

    return root_js;
}
