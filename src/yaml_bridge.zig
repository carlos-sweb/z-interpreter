//! Dual-mode bridge between `z-interpreter` and `z-yaml v1.0.0` (YAML 1.2 Core Schema).
//!
//! - Off (`enable_yaml == false` and `yaml_external == false`, default): compile-time no-op (0 B).
//! - Direct Zig (`enable_yaml == true`): imports the zero-dependency `zyaml` v1.0.0 package directly.
//! - External C-ABI v1 (`yaml_external == true`): does NOT import `zyaml`; links against
//!   the official C-ABI v1 symbols from `z-yaml/include/zyaml.h`, satisfied at link time by
//!   either `libzyaml.{a,lib,so}` (`zyaml_abi_version() == 1`) or `libzyaml_stub.{a,lib,so}`
//!   (`zyaml_abi_version() == 0`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const build_options = @import("build_options");
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;
const Interpreter = @import("interpreter.zig").Interpreter;
const yaml_builtins = @import("yaml_builtins.zig");

pub const ParseError = error{
    OutOfMemory,
    DepthExceeded,
    AliasLimitExceeded,
    InvalidYaml,
};

// ── External C-ABI v1 declarations (exact match with z-yaml/include/zyaml.h) ─

const ZYamlDocument = opaque {};
const ZYamlStr = extern struct {
    ptr: ?[*]const u8,
    len: usize,
};

const ZYAML_INVALID_INDEX: usize = std.math.maxInt(usize);
const ZYAML_TAG_INVALID: u32 = std.math.maxInt(u32);

const ZYAML_TAG_NULL: u32 = 0;
const ZYAML_TAG_BOOL: u32 = 1;
const ZYAML_TAG_INT: u32 = 2;
const ZYAML_TAG_FLOAT: u32 = 3;
const ZYAML_TAG_STRING: u32 = 4;
const ZYAML_TAG_SEQ: u32 = 5;
const ZYAML_TAG_MAP: u32 = 6;

extern fn zyaml_abi_version() callconv(.c) u32;
extern fn zyaml_validate(input: ?[*]const u8, input_len: usize) callconv(.c) bool;
extern fn zyaml_parse(input: ?[*]const u8, input_len: usize) callconv(.c) ?*ZYamlDocument;
extern fn zyaml_parse_all(input: ?[*]const u8, input_len: usize) callconv(.c) ?*ZYamlDocument;
extern fn zyaml_free(doc: ?*ZYamlDocument) callconv(.c) void;
extern fn zyaml_doc_count(doc: ?*const ZYamlDocument) callconv(.c) usize;
extern fn zyaml_doc_root(doc: ?*const ZYamlDocument) callconv(.c) usize;
extern fn zyaml_doc_root_at(doc: ?*const ZYamlDocument, doc_idx: usize) callconv(.c) usize;
extern fn zyaml_node_tag(doc: ?*const ZYamlDocument, idx: usize) callconv(.c) u32;
extern fn zyaml_node_bool(doc: ?*const ZYamlDocument, idx: usize) callconv(.c) bool;
extern fn zyaml_node_i64(doc: ?*const ZYamlDocument, idx: usize) callconv(.c) i64;
extern fn zyaml_node_f64(doc: ?*const ZYamlDocument, idx: usize) callconv(.c) f64;
extern fn zyaml_node_str(doc: ?*const ZYamlDocument, idx: usize) callconv(.c) ZYamlStr;
extern fn zyaml_node_len(doc: ?*const ZYamlDocument, idx: usize) callconv(.c) usize;
extern fn zyaml_seq_at(doc: ?*const ZYamlDocument, seq_idx: usize, elem_idx: usize) callconv(.c) usize;
extern fn zyaml_map_key_at(doc: ?*const ZYamlDocument, map_idx: usize, entry_idx: usize) callconv(.c) ZYamlStr;
extern fn zyaml_map_val_at(doc: ?*const ZYamlDocument, map_idx: usize, entry_idx: usize) callconv(.c) usize;

pub fn isEnabled() bool {
    if (comptime build_options.yaml_external) {
        return zyaml_abi_version() == 1;
    } else if (comptime build_options.enable_yaml) {
        return true;
    } else {
        return false;
    }
}

pub fn install(self: *Interpreter) !void {
    if (comptime !(build_options.enable_yaml or build_options.yaml_external)) return;
    if (!isEnabled()) return;
    try yaml_builtins.install(self);
}

pub fn validate(allocator: Allocator, source: []const u8) bool {
    if (comptime build_options.yaml_external) {
        return zyaml_validate(source.ptr, source.len);
    } else if (comptime build_options.enable_yaml) {
        const zyaml = @import("zyaml");
        zyaml.validate(allocator, source) catch return false;
        return true;
    } else {
        return false;
    }
}

pub fn parseToJSValue(self: *Interpreter, allocator: Allocator, source: []const u8) ParseError!JSValue {
    if (comptime build_options.yaml_external) {
        return parseExternalCAbi(self, allocator, source);
    } else if (comptime build_options.enable_yaml) {
        return parseDirectZig(self, allocator, source);
    } else {
        unreachable;
    }
}

pub fn parseAllToJSValue(self: *Interpreter, allocator: Allocator, source: []const u8) ParseError!JSValue {
    if (comptime build_options.yaml_external) {
        return parseAllExternalCAbi(self, allocator, source);
    } else if (comptime build_options.enable_yaml) {
        return parseAllDirectZig(self, allocator, source);
    } else {
        unreachable;
    }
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

// ── Mode 1: Direct pure-Zig z-yaml v1.0.0 materializer (iterative O(N)) ──────

fn mapZigYamlError(err: anyerror) ParseError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.DepthExceeded => error.DepthExceeded,
        error.AliasLimitExceeded => error.AliasLimitExceeded,
        else => error.InvalidYaml,
    };
}

fn scalarNodeDirect(self: *Interpreter, doc: anytype, n: anytype) ParseError!JSValue {
    return switch (n.rawTag()) {
        .null_val => JSValue.NULL,
        .bool_false => JSValue.fromBool(false),
        .bool_true => JSValue.fromBool(true),
        .int => JSValue.fromNumber(@floatFromInt(n.payload.i)),
        .float => JSValue.fromNumber(n.payload.f),
        .string => self.gcNewString(doc.resolveString(n)) catch return error.OutOfMemory,
        else => error.InvalidYaml,
    };
}

fn nodeToGCValueDirect(self: *Interpreter, allocator: Allocator, doc: anytype, root_nid: u32) ParseError!JSValue {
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
            root_val = self.ordinaryObject() catch return error.OutOfMemory;
            errdefer root_val.deinit();
            const len = doc.maps[mid].entries.items.len;
            if (len > 0) {
                root_val.asObject().value.properties.ensureTotalCapacity(self.gc_allocator, len) catch return error.OutOfMemory;
            }
            stack.append(allocator, .{ .is_map = true, .src_id = mid, .cursor = 0, .dst = root_val }) catch return error.OutOfMemory;
        },
        .seq => {
            const sid: u32 = @intCast(rn.payload.u);
            root_val = self.gcNewArray() catch return error.OutOfMemory;
            errdefer root_val.deinit();
            stack.append(allocator, .{ .is_map = false, .src_id = sid, .cursor = 0, .dst = root_val }) catch return error.OutOfMemory;
        },
        else => return scalarNodeDirect(self, doc, rn),
    }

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
                    const cmid: u32 = @intCast(cn.payload.u);
                    const child = self.ordinaryObject() catch return error.OutOfMemory;
                    const clen = doc.maps[cmid].entries.items.len;
                    if (clen > 0) {
                        child.asObject().value.properties.ensureTotalCapacity(self.gc_allocator, clen) catch {
                            child.deinit();
                            return error.OutOfMemory;
                        };
                    }
                    insertFreshGCProp(top.dst.asObject(), key, child) catch {
                        child.deinit();
                        return error.OutOfMemory;
                    };
                    stack.append(allocator, .{ .is_map = true, .src_id = cmid, .cursor = 0, .dst = child }) catch return error.OutOfMemory;
                },
                .seq => {
                    const csid: u32 = @intCast(cn.payload.u);
                    const child = self.gcNewArray() catch return error.OutOfMemory;
                    insertFreshGCProp(top.dst.asObject(), key, child) catch {
                        child.deinit();
                        return error.OutOfMemory;
                    };
                    stack.append(allocator, .{ .is_map = false, .src_id = csid, .cursor = 0, .dst = child }) catch return error.OutOfMemory;
                },
                else => {
                    const val = try scalarNodeDirect(self, doc, cn);
                    insertFreshGCProp(top.dst.asObject(), key, val) catch {
                        val.deinit();
                        return error.OutOfMemory;
                    };
                },
            }
        } else {
            const items = doc.seqs[top.src_id].items.items;
            if (top.cursor >= items.len) {
                _ = stack.pop();
                continue;
            }
            const cn = doc.nodes[items[top.cursor]];
            top.cursor += 1;
            switch (cn.rawTag()) {
                .map => {
                    const cmid: u32 = @intCast(cn.payload.u);
                    const child = self.ordinaryObject() catch return error.OutOfMemory;
                    const clen = doc.maps[cmid].entries.items.len;
                    if (clen > 0) {
                        child.asObject().value.properties.ensureTotalCapacity(self.gc_allocator, clen) catch {
                            child.deinit();
                            return error.OutOfMemory;
                        };
                    }
                    _ = top.dst.asArray().value.push(child) catch {
                        child.deinit();
                        return error.OutOfMemory;
                    };
                    stack.append(allocator, .{ .is_map = true, .src_id = cmid, .cursor = 0, .dst = child }) catch return error.OutOfMemory;
                },
                .seq => {
                    const csid: u32 = @intCast(cn.payload.u);
                    const child = self.gcNewArray() catch return error.OutOfMemory;
                    _ = top.dst.asArray().value.push(child) catch {
                        child.deinit();
                        return error.OutOfMemory;
                    };
                    stack.append(allocator, .{ .is_map = false, .src_id = csid, .cursor = 0, .dst = child }) catch return error.OutOfMemory;
                },
                else => {
                    const val = try scalarNodeDirect(self, doc, cn);
                    _ = top.dst.asArray().value.push(val) catch {
                        val.deinit();
                        return error.OutOfMemory;
                    };
                },
            }
        }
    }

    return root_val;
}

fn parseDirectZig(self: *Interpreter, allocator: Allocator, source: []const u8) ParseError!JSValue {
    const zyaml = @import("zyaml");
    var doc = zyaml.Document.parse(allocator, source) catch |err| return mapZigYamlError(err);
    defer doc.deinit();
    if (doc.roots.len == 0) return JSValue.NULL;
    return nodeToGCValueDirect(self, allocator, &doc, doc.roots[0]);
}

fn parseAllDirectZig(self: *Interpreter, allocator: Allocator, source: []const u8) ParseError!JSValue {
    const zyaml = @import("zyaml");
    var doc = zyaml.Document.parseAll(allocator, source) catch |err| return mapZigYamlError(err);
    defer doc.deinit();

    const arr = self.gcNewArray() catch return error.OutOfMemory;
    errdefer arr.deinit();
    for (doc.roots) |root_nid| {
        const val = try nodeToGCValueDirect(self, allocator, &doc, root_nid);
        _ = arr.asArray().value.push(val) catch {
            val.deinit();
            return error.OutOfMemory;
        };
    }
    return arr;
}

// ── Mode 2: External C-ABI v1 libzyaml.{a,lib,so} materializer (iterative O(N))

fn scalarNodeExternal(self: *Interpreter, doc: *const ZYamlDocument, idx: usize, tag: u32) ParseError!JSValue {
    return switch (tag) {
        ZYAML_TAG_NULL => JSValue.NULL,
        ZYAML_TAG_BOOL => JSValue.fromBool(zyaml_node_bool(doc, idx)),
        ZYAML_TAG_INT => JSValue.fromNumber(@floatFromInt(zyaml_node_i64(doc, idx))),
        ZYAML_TAG_FLOAT => JSValue.fromNumber(zyaml_node_f64(doc, idx)),
        ZYAML_TAG_STRING => blk: {
            const s = zyaml_node_str(doc, idx);
            const ptr = s.ptr orelse return error.InvalidYaml;
            break :blk self.gcNewString(ptr[0..s.len]) catch return error.OutOfMemory;
        },
        else => error.InvalidYaml,
    };
}

fn nodeToGCValueExternal(self: *Interpreter, allocator: Allocator, doc: *const ZYamlDocument, root_idx: usize) ParseError!JSValue {
    const Frame = struct {
        is_map: bool,
        node_idx: usize,
        cursor: usize,
        len: usize,
        dst: JSValue,
    };

    const rtag = zyaml_node_tag(doc, root_idx);
    if (rtag == ZYAML_TAG_INVALID) return error.InvalidYaml;

    var root_val: JSValue = undefined;
    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(allocator);

    switch (rtag) {
        ZYAML_TAG_MAP => {
            const len = zyaml_node_len(doc, root_idx);
            root_val = self.ordinaryObject() catch return error.OutOfMemory;
            errdefer root_val.deinit();
            if (len > 0) {
                root_val.asObject().value.properties.ensureTotalCapacity(self.gc_allocator, len) catch return error.OutOfMemory;
            }
            stack.append(allocator, .{ .is_map = true, .node_idx = root_idx, .cursor = 0, .len = len, .dst = root_val }) catch return error.OutOfMemory;
        },
        ZYAML_TAG_SEQ => {
            const len = zyaml_node_len(doc, root_idx);
            root_val = self.gcNewArray() catch return error.OutOfMemory;
            errdefer root_val.deinit();
            stack.append(allocator, .{ .is_map = false, .node_idx = root_idx, .cursor = 0, .len = len, .dst = root_val }) catch return error.OutOfMemory;
        },
        else => return scalarNodeExternal(self, doc, root_idx, rtag),
    }

    while (stack.items.len > 0) {
        const top = &stack.items[stack.items.len - 1];
        if (top.cursor >= top.len) {
            _ = stack.pop();
            continue;
        }
        const cur = top.cursor;
        top.cursor += 1;

        if (top.is_map) {
            const ks = zyaml_map_key_at(doc, top.node_idx, cur);
            const kptr = ks.ptr orelse return error.InvalidYaml;
            const key = kptr[0..ks.len];
            const child_idx = zyaml_map_val_at(doc, top.node_idx, cur);
            if (child_idx == ZYAML_INVALID_INDEX) return error.InvalidYaml;
            const ctag = zyaml_node_tag(doc, child_idx);
            if (ctag == ZYAML_TAG_INVALID) return error.InvalidYaml;

            switch (ctag) {
                ZYAML_TAG_MAP => {
                    const clen = zyaml_node_len(doc, child_idx);
                    const child = self.ordinaryObject() catch return error.OutOfMemory;
                    if (clen > 0) {
                        child.asObject().value.properties.ensureTotalCapacity(self.gc_allocator, clen) catch {
                            child.deinit();
                            return error.OutOfMemory;
                        };
                    }
                    insertFreshGCProp(top.dst.asObject(), key, child) catch {
                        child.deinit();
                        return error.OutOfMemory;
                    };
                    stack.append(allocator, .{ .is_map = true, .node_idx = child_idx, .cursor = 0, .len = clen, .dst = child }) catch return error.OutOfMemory;
                },
                ZYAML_TAG_SEQ => {
                    const clen = zyaml_node_len(doc, child_idx);
                    const child = self.gcNewArray() catch return error.OutOfMemory;
                    insertFreshGCProp(top.dst.asObject(), key, child) catch {
                        child.deinit();
                        return error.OutOfMemory;
                    };
                    stack.append(allocator, .{ .is_map = false, .node_idx = child_idx, .cursor = 0, .len = clen, .dst = child }) catch return error.OutOfMemory;
                },
                else => {
                    const val = try scalarNodeExternal(self, doc, child_idx, ctag);
                    insertFreshGCProp(top.dst.asObject(), key, val) catch {
                        val.deinit();
                        return error.OutOfMemory;
                    };
                },
            }
        } else {
            const child_idx = zyaml_seq_at(doc, top.node_idx, cur);
            if (child_idx == ZYAML_INVALID_INDEX) return error.InvalidYaml;
            const ctag = zyaml_node_tag(doc, child_idx);
            if (ctag == ZYAML_TAG_INVALID) return error.InvalidYaml;

            switch (ctag) {
                ZYAML_TAG_MAP => {
                    const clen = zyaml_node_len(doc, child_idx);
                    const child = self.ordinaryObject() catch return error.OutOfMemory;
                    if (clen > 0) {
                        child.asObject().value.properties.ensureTotalCapacity(self.gc_allocator, clen) catch {
                            child.deinit();
                            return error.OutOfMemory;
                        };
                    }
                    _ = top.dst.asArray().value.push(child) catch {
                        child.deinit();
                        return error.OutOfMemory;
                    };
                    stack.append(allocator, .{ .is_map = true, .node_idx = child_idx, .cursor = 0, .len = clen, .dst = child }) catch return error.OutOfMemory;
                },
                ZYAML_TAG_SEQ => {
                    const clen = zyaml_node_len(doc, child_idx);
                    const child = self.gcNewArray() catch return error.OutOfMemory;
                    _ = top.dst.asArray().value.push(child) catch {
                        child.deinit();
                        return error.OutOfMemory;
                    };
                    stack.append(allocator, .{ .is_map = false, .node_idx = child_idx, .cursor = 0, .len = clen, .dst = child }) catch return error.OutOfMemory;
                },
                else => {
                    const val = try scalarNodeExternal(self, doc, child_idx, ctag);
                    _ = top.dst.asArray().value.push(val) catch {
                        val.deinit();
                        return error.OutOfMemory;
                    };
                },
            }
        }
    }

    return root_val;
}

fn parseExternalCAbi(self: *Interpreter, allocator: Allocator, source: []const u8) ParseError!JSValue {
    const doc = zyaml_parse(source.ptr, source.len) orelse return error.InvalidYaml;
    defer zyaml_free(doc);
    const root_idx = zyaml_doc_root(doc);
    if (root_idx == ZYAML_INVALID_INDEX) return JSValue.NULL;
    return nodeToGCValueExternal(self, allocator, doc, root_idx);
}

fn parseAllExternalCAbi(self: *Interpreter, allocator: Allocator, source: []const u8) ParseError!JSValue {
    const doc = zyaml_parse_all(source.ptr, source.len) orelse return error.InvalidYaml;
    defer zyaml_free(doc);

    const count = zyaml_doc_count(doc);
    const arr = self.gcNewArray() catch return error.OutOfMemory;
    errdefer arr.deinit();

    for (0..count) |i| {
        const root_idx = zyaml_doc_root_at(doc, i);
        if (root_idx == ZYAML_INVALID_INDEX) return error.InvalidYaml;
        const val = try nodeToGCValueExternal(self, allocator, doc, root_idx);
        _ = arr.asArray().value.push(val) catch {
            val.deinit();
            return error.OutOfMemory;
        };
    }
    return arr;
}
