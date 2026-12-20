//! Dual-mode bridge between `z-interpreter` and `z-toml v1.0.0` (TOML 1.0.0).
//!
//! - Off (`enable_toml == false` and `toml_external == false`, default): compile-time no-op (0 B).
//! - Direct Zig (`enable_toml == true`): imports the zero-dependency `ztoml` v1.0.0 package directly.
//! - External C-ABI v1 (`toml_external == true`): does NOT import `ztoml`; links against
//!   the official C-ABI v1 symbols from `z-toml/include/ztoml.h`, satisfied at link time by
//!   either `libztoml.{a,lib,so}` (`ztoml_abi_version() == 1`) or `libztoml_stub.{a,lib,so}`
//!   (`ztoml_abi_version() == 0`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const build_options = @import("build_options");
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;
const Interpreter = @import("interpreter.zig").Interpreter;
const toml_builtins = @import("toml_builtins.zig");

pub const ParseError = error{
    OutOfMemory,
    DepthExceeded,
    InvalidToml,
};

pub const ErrorDiagnostic = struct {
    kind: zvalue.ErrorKind = .syntax_error,
    code: [48]u8 = @splat(0),
    code_len: usize = 0,
    message: [256]u8 = @splat(0),
    msg_len: usize = 0,
    has_loc: bool = false,
    offset: usize = 0,
    line: u32 = 0,
    column: u32 = 0,

    pub fn codeSlice(self: *const ErrorDiagnostic) []const u8 {
        return self.code[0..self.code_len];
    }

    pub fn messageSlice(self: *const ErrorDiagnostic) []const u8 {
        return self.message[0..self.msg_len];
    }

    fn setSlices(
        self: *ErrorDiagnostic,
        kind: zvalue.ErrorKind,
        code_s: []const u8,
        msg_s: []const u8,
        line: u32,
        column: u32,
        offset: usize,
    ) void {
        self.kind = kind;
        const cn = @min(code_s.len, self.code.len);
        @memcpy(self.code[0..cn], code_s[0..cn]);
        self.code_len = cn;
        const mn = @min(msg_s.len, self.message.len);
        @memcpy(self.message[0..mn], msg_s[0..mn]);
        self.msg_len = mn;
        self.has_loc = line > 0;
        self.line = line;
        self.column = column;
        self.offset = offset;
    }
};

// ── External C-ABI v1 declarations (exact match with z-toml/include/ztoml.h) ─

const ZTomlDocument = opaque {};
const ZTomlStr = extern struct {
    ptr: ?[*]const u8,
    len: usize,
};
const ZTomlErrorInfo = extern struct {
    code: u32,
    name: [*:0]const u8,
    message: [*:0]const u8,
    offset: usize,
    line: u32,
    column: u32,
};

const ZTomlDateTime = extern struct {
    kind: u8,
    month: u8,
    day: u8,
    hour: u8,
    minute: u8,
    second: u8,
    frac_digits: u8,
    is_utc_z: bool,
    year: u16,
    offset_minutes: i16,
    nanosecond: u32,
};

comptime {
    std.debug.assert(@sizeOf(ZTomlDateTime) == 16);
}

const ZTOML_INVALID_INDEX: usize = std.math.maxInt(usize);
const ZTOML_TAG_INVALID: u32 = std.math.maxInt(u32);

const ZTOML_TAG_BOOL: u32 = 0;
const ZTOML_TAG_INT: u32 = 1;
const ZTOML_TAG_FLOAT: u32 = 2;
const ZTOML_TAG_STRING: u32 = 3;
const ZTOML_TAG_OFFSET_DATETIME: u32 = 4;
const ZTOML_TAG_LOCAL_DATETIME: u32 = 5;
const ZTOML_TAG_LOCAL_DATE: u32 = 6;
const ZTOML_TAG_LOCAL_TIME: u32 = 7;
const ZTOML_TAG_ARRAY: u32 = 8;
const ZTOML_TAG_TABLE: u32 = 9;

const ZTOML_DT_OFFSET_DATETIME: u8 = 0;
const ZTOML_DT_LOCAL_DATETIME: u8 = 1;
const ZTOML_DT_LOCAL_DATE: u8 = 2;
const ZTOML_DT_LOCAL_TIME: u8 = 3;

const ZTOML_ERR_DEPTH_EXCEEDED: u32 = 9;
const ZTOML_ERR_UNSERIALIZABLE: u32 = 11;
const ZTOML_ERR_CIRCULAR_STRUCTURE: u32 = 12;
const ZTOML_ERR_OUT_OF_MEMORY: u32 = 13;
const ZTOML_ERR_INVALID_ARGUMENT: u32 = 14;

extern fn ztoml_abi_version() callconv(.c) u32;
extern fn ztoml_last_error_info(out: ?*ZTomlErrorInfo) callconv(.c) bool;
extern fn ztoml_validate(input: ?[*]const u8, input_len: usize) callconv(.c) bool;
extern fn ztoml_parse(input: ?[*]const u8, input_len: usize) callconv(.c) ?*ZTomlDocument;
extern fn ztoml_free(doc: ?*ZTomlDocument) callconv(.c) void;
extern fn ztoml_doc_root(doc: ?*const ZTomlDocument) callconv(.c) usize;
extern fn ztoml_node_tag(doc: ?*const ZTomlDocument, idx: usize) callconv(.c) u32;
extern fn ztoml_node_bool(doc: ?*const ZTomlDocument, idx: usize) callconv(.c) bool;
extern fn ztoml_node_i64(doc: ?*const ZTomlDocument, idx: usize) callconv(.c) i64;
extern fn ztoml_node_f64(doc: ?*const ZTomlDocument, idx: usize) callconv(.c) f64;
extern fn ztoml_node_str(doc: ?*const ZTomlDocument, idx: usize) callconv(.c) ZTomlStr;
extern fn ztoml_node_datetime(doc: ?*const ZTomlDocument, idx: usize, out: ?*ZTomlDateTime) callconv(.c) bool;
extern fn ztoml_node_len(doc: ?*const ZTomlDocument, idx: usize) callconv(.c) usize;
extern fn ztoml_array_at(doc: ?*const ZTomlDocument, arr_idx: usize, elem_idx: usize) callconv(.c) usize;
extern fn ztoml_table_key_at(doc: ?*const ZTomlDocument, tbl_idx: usize, entry_idx: usize) callconv(.c) ZTomlStr;
extern fn ztoml_table_val_at(doc: ?*const ZTomlDocument, tbl_idx: usize, entry_idx: usize) callconv(.c) usize;

pub fn isEnabled() bool {
    if (comptime build_options.toml_external) {
        return ztoml_abi_version() == 1;
    } else if (comptime build_options.enable_toml) {
        return true;
    } else {
        return false;
    }
}

pub fn install(self: *Interpreter) !void {
    if (comptime !(build_options.enable_toml or build_options.toml_external)) return;
    if (!isEnabled()) return;
    try toml_builtins.install(self);
}

pub fn validate(allocator: Allocator, source: []const u8) bool {
    if (comptime build_options.toml_external) {
        return ztoml_validate(source.ptr, source.len);
    } else if (comptime build_options.enable_toml) {
        const ztoml = @import("ztoml");
        ztoml.validate(allocator, source) catch return false;
        return true;
    } else {
        return false;
    }
}

fn kindFromTomlCode(code: u32) zvalue.ErrorKind {
    return switch (code) {
        ZTOML_ERR_DEPTH_EXCEEDED, ZTOML_ERR_OUT_OF_MEMORY => .range_error,
        ZTOML_ERR_UNSERIALIZABLE, ZTOML_ERR_CIRCULAR_STRUCTURE, ZTOML_ERR_INVALID_ARGUMENT => .type_error,
        else => .syntax_error,
    };
}

fn mapTomlCodeToParseError(code: u32) ParseError {
    return switch (code) {
        ZTOML_ERR_OUT_OF_MEMORY => error.OutOfMemory,
        ZTOML_ERR_DEPTH_EXCEEDED => error.DepthExceeded,
        else => error.InvalidToml,
    };
}

pub fn parseToJSValue(
    self: *Interpreter,
    allocator: Allocator,
    source: []const u8,
    out_diag: ?*ErrorDiagnostic,
) ParseError!JSValue {
    if (out_diag) |d| d.* = .{};
    if (comptime build_options.toml_external) {
        return parseExternalCAbi(self, allocator, source, out_diag);
    } else if (comptime build_options.enable_toml) {
        return parseDirectZig(self, allocator, source, out_diag);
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

inline fn write2(dst: [*]u8, v: u8) [*]u8 {
    dst[0] = '0' + (v / 10);
    dst[1] = '0' + (v % 10);
    return dst + 2;
}

inline fn write4(dst: [*]u8, v: u16) [*]u8 {
    dst[0] = '0' + @as(u8, @intCast(v / 1000));
    dst[1] = '0' + @as(u8, @intCast((v / 100) % 10));
    dst[2] = '0' + @as(u8, @intCast((v / 10) % 10));
    dst[3] = '0' + @as(u8, @intCast(v % 10));
    return dst + 4;
}

/// Format a `ZTomlDateTime` in canonical RFC 3339 / TOML 1.0.0 syntax (max 40 bytes).
fn formatDateTime(dt: ZTomlDateTime, buf: *[40]u8) []const u8 {
    var dst: [*]u8 = buf;
    if (dt.kind != ZTOML_DT_LOCAL_TIME) {
        dst = write4(dst, dt.year);
        dst[0] = '-';
        dst = write2(dst + 1, dt.month);
        dst[0] = '-';
        dst = write2(dst + 1, dt.day);
        if (dt.kind == ZTOML_DT_LOCAL_DATE) {
            return buf[0 .. @intFromPtr(dst) - @intFromPtr(buf)];
        }
        dst[0] = 'T';
        dst += 1;
    }
    dst = write2(dst, dt.hour);
    dst[0] = ':';
    dst = write2(dst + 1, dt.minute);
    dst[0] = ':';
    dst = write2(dst + 1, dt.second);

    if (dt.frac_digits > 0) {
        dst[0] = '.';
        dst += 1;
        var fbuf: [9]u8 = undefined;
        var ns = dt.nanosecond;
        var j: usize = 9;
        while (j > 0) {
            j -= 1;
            const q = ns / 10;
            fbuf[j] = '0' + @as(u8, @intCast(ns - q * 10));
            ns = q;
        }
        const d: usize = @min(@as(usize, dt.frac_digits), 9);
        @memcpy(dst[0..d], fbuf[0..d]);
        dst += d;
    }

    if (dt.kind == ZTOML_DT_OFFSET_DATETIME) {
        if (dt.is_utc_z) {
            dst[0] = 'Z';
            dst += 1;
        } else {
            const neg = dt.offset_minutes < 0;
            const abs_m: u16 = @intCast(if (neg) -@as(i32, dt.offset_minutes) else @as(i32, dt.offset_minutes));
            dst[0] = if (neg) '-' else '+';
            dst = write2(dst + 1, @intCast(abs_m / 60));
            dst[0] = ':';
            dst = write2(dst + 1, @intCast(abs_m % 60));
        }
    }
    return buf[0 .. @intFromPtr(dst) - @intFromPtr(buf)];
}

// ── Mode 1: Direct pure-Zig z-toml v1.0.0 materializer (iterative O(N)) ──────

fn scalarNodeDirect(self: *Interpreter, doc: anytype, n: anytype) ParseError!JSValue {
    return switch (n.rawTag()) {
        .bool_false => JSValue.fromBool(false),
        .bool_true => JSValue.fromBool(true),
        .int => JSValue.fromNumber(@floatFromInt(n.payload.i)),
        .float => JSValue.fromNumber(n.payload.f),
        .string => self.gcNewString(doc.resolveString(n)) catch return error.OutOfMemory,
        .offset_datetime, .local_datetime, .local_date, .local_time => blk: {
            const dt = n.unpackDateTime();
            var buf: [40]u8 = undefined;
            const end = dt.writeRaw(&buf);
            const slice = buf[0 .. @intFromPtr(end) - @intFromPtr(&buf)];
            break :blk self.gcNewString(slice) catch return error.OutOfMemory;
        },
        else => error.InvalidToml,
    };
}

fn copyDirectTomlDiag(lib_diag: anytype, out_diag: ?*ErrorDiagnostic) void {
    const d = out_diag orelse return;
    if (lib_diag.code == .ok) return;
    var msg_buf: [256]u8 = @splat(0);
    const msg = lib_diag.formatMessage(&msg_buf);
    d.setSlices(
        kindFromTomlCode(@backingInt(lib_diag.code)),
        lib_diag.code.name(),
        msg,
        lib_diag.line,
        lib_diag.column,
        lib_diag.offset,
    );
}

fn parseDirectZig(
    self: *Interpreter,
    allocator: Allocator,
    source: []const u8,
    out_diag: ?*ErrorDiagnostic,
) ParseError!JSValue {
    const ztoml = @import("ztoml");
    var lib_diag: ztoml.Diagnostic = .{};
    var doc = ztoml.Document.parseWithOptions(allocator, source, .{ .diagnostic = &lib_diag }) catch |err| {
        copyDirectTomlDiag(lib_diag, out_diag);
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.DepthExceeded => error.DepthExceeded,
            else => error.InvalidToml,
        };
    };
    defer doc.deinit();

    const Frame = struct {
        is_table: bool,
        src_id: u32,
        cursor: usize,
        dst: JSValue,
    };

    const root_obj = self.ordinaryObject() catch return error.OutOfMemory;
    errdefer root_obj.deinit();

    const root_entries_len = doc.tables[0].entries.items.len;
    if (root_entries_len > 0) {
        root_obj.asObject().value.properties.ensureTotalCapacity(self.gc_allocator, root_entries_len) catch return error.OutOfMemory;
    }

    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(allocator);
    stack.append(allocator, .{ .is_table = true, .src_id = 0, .cursor = 0, .dst = root_obj }) catch return error.OutOfMemory;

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
                    const ctid: u32 = @intCast(cn.payload.u);
                    const child = self.ordinaryObject() catch return error.OutOfMemory;
                    const clen = doc.tables[ctid].entries.items.len;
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
                    stack.append(allocator, .{ .is_table = true, .src_id = ctid, .cursor = 0, .dst = child }) catch return error.OutOfMemory;
                },
                .array, .array_of_tables => {
                    const caid: u32 = @intCast(cn.payload.u);
                    const child = self.gcNewArray() catch return error.OutOfMemory;
                    insertFreshGCProp(top.dst.asObject(), key, child) catch {
                        child.deinit();
                        return error.OutOfMemory;
                    };
                    stack.append(allocator, .{ .is_table = false, .src_id = caid, .cursor = 0, .dst = child }) catch return error.OutOfMemory;
                },
                else => {
                    const val = try scalarNodeDirect(self, &doc, cn);
                    insertFreshGCProp(top.dst.asObject(), key, val) catch {
                        val.deinit();
                        return error.OutOfMemory;
                    };
                },
            }
        } else {
            const items = doc.arrays[top.src_id].items.items;
            if (top.cursor >= items.len) {
                _ = stack.pop();
                continue;
            }
            const cn = doc.nodes[items[top.cursor]];
            top.cursor += 1;
            switch (cn.rawTag()) {
                .table => {
                    const ctid: u32 = @intCast(cn.payload.u);
                    const child = self.ordinaryObject() catch return error.OutOfMemory;
                    const clen = doc.tables[ctid].entries.items.len;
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
                    stack.append(allocator, .{ .is_table = true, .src_id = ctid, .cursor = 0, .dst = child }) catch return error.OutOfMemory;
                },
                .array, .array_of_tables => {
                    const caid: u32 = @intCast(cn.payload.u);
                    const child = self.gcNewArray() catch return error.OutOfMemory;
                    _ = top.dst.asArray().value.push(child) catch {
                        child.deinit();
                        return error.OutOfMemory;
                    };
                    stack.append(allocator, .{ .is_table = false, .src_id = caid, .cursor = 0, .dst = child }) catch return error.OutOfMemory;
                },
                else => {
                    const val = try scalarNodeDirect(self, &doc, cn);
                    _ = top.dst.asArray().value.push(val) catch {
                        val.deinit();
                        return error.OutOfMemory;
                    };
                },
            }
        }
    }

    return root_obj;
}

// ── Mode 2: External C-ABI v1 libztoml.{a,lib,so} materializer (iterative O(N))

fn scalarNodeExternal(self: *Interpreter, doc: *const ZTomlDocument, idx: usize, tag: u32) ParseError!JSValue {
    return switch (tag) {
        ZTOML_TAG_BOOL => JSValue.fromBool(ztoml_node_bool(doc, idx)),
        ZTOML_TAG_INT => JSValue.fromNumber(@floatFromInt(ztoml_node_i64(doc, idx))),
        ZTOML_TAG_FLOAT => JSValue.fromNumber(ztoml_node_f64(doc, idx)),
        ZTOML_TAG_STRING => blk: {
            const s = ztoml_node_str(doc, idx);
            const ptr = s.ptr orelse return error.InvalidToml;
            break :blk self.gcNewString(ptr[0..s.len]) catch return error.OutOfMemory;
        },
        ZTOML_TAG_OFFSET_DATETIME, ZTOML_TAG_LOCAL_DATETIME, ZTOML_TAG_LOCAL_DATE, ZTOML_TAG_LOCAL_TIME => blk: {
            var dt: ZTomlDateTime = undefined;
            if (!ztoml_node_datetime(doc, idx, &dt)) return error.InvalidToml;
            var buf: [40]u8 = undefined;
            const slice = formatDateTime(dt, &buf);
            break :blk self.gcNewString(slice) catch return error.OutOfMemory;
        },
        else => error.InvalidToml,
    };
}

fn captureExternalTomlError(out_diag: ?*ErrorDiagnostic) ParseError {
    var info: ZTomlErrorInfo = undefined;
    if (ztoml_last_error_info(&info)) {
        if (out_diag) |d| {
            d.setSlices(
                kindFromTomlCode(info.code),
                std.mem.span(info.name),
                std.mem.span(info.message),
                info.line,
                info.column,
                info.offset,
            );
        }
        return mapTomlCodeToParseError(info.code);
    }
    return error.InvalidToml;
}

fn parseExternalCAbi(
    self: *Interpreter,
    allocator: Allocator,
    source: []const u8,
    out_diag: ?*ErrorDiagnostic,
) ParseError!JSValue {
    const doc = ztoml_parse(source.ptr, source.len) orelse return captureExternalTomlError(out_diag);
    defer ztoml_free(doc);

    const root_idx = ztoml_doc_root(doc);
    if (root_idx == ZTOML_INVALID_INDEX) return error.InvalidToml;
    if (ztoml_node_tag(doc, root_idx) != ZTOML_TAG_TABLE) return error.InvalidToml;

    const Frame = struct {
        is_table: bool,
        node_idx: usize,
        cursor: usize,
        len: usize,
        dst: JSValue,
    };

    const root_len = ztoml_node_len(doc, root_idx);
    const root_obj = self.ordinaryObject() catch return error.OutOfMemory;
    errdefer root_obj.deinit();
    if (root_len > 0) {
        root_obj.asObject().value.properties.ensureTotalCapacity(self.gc_allocator, root_len) catch return error.OutOfMemory;
    }

    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(allocator);
    stack.append(allocator, .{ .is_table = true, .node_idx = root_idx, .cursor = 0, .len = root_len, .dst = root_obj }) catch return error.OutOfMemory;

    while (stack.items.len > 0) {
        const top = &stack.items[stack.items.len - 1];
        if (top.cursor >= top.len) {
            _ = stack.pop();
            continue;
        }
        const cur = top.cursor;
        top.cursor += 1;

        if (top.is_table) {
            const ks = ztoml_table_key_at(doc, top.node_idx, cur);
            const kptr = ks.ptr orelse return error.InvalidToml;
            const key = kptr[0..ks.len];
            const child_idx = ztoml_table_val_at(doc, top.node_idx, cur);
            if (child_idx == ZTOML_INVALID_INDEX) return error.InvalidToml;
            const ctag = ztoml_node_tag(doc, child_idx);
            if (ctag == ZTOML_TAG_INVALID) return error.InvalidToml;

            switch (ctag) {
                ZTOML_TAG_TABLE => {
                    const clen = ztoml_node_len(doc, child_idx);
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
                    stack.append(allocator, .{ .is_table = true, .node_idx = child_idx, .cursor = 0, .len = clen, .dst = child }) catch return error.OutOfMemory;
                },
                ZTOML_TAG_ARRAY => {
                    const clen = ztoml_node_len(doc, child_idx);
                    const child = self.gcNewArray() catch return error.OutOfMemory;
                    insertFreshGCProp(top.dst.asObject(), key, child) catch {
                        child.deinit();
                        return error.OutOfMemory;
                    };
                    stack.append(allocator, .{ .is_table = false, .node_idx = child_idx, .cursor = 0, .len = clen, .dst = child }) catch return error.OutOfMemory;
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
            const child_idx = ztoml_array_at(doc, top.node_idx, cur);
            if (child_idx == ZTOML_INVALID_INDEX) return error.InvalidToml;
            const ctag = ztoml_node_tag(doc, child_idx);
            if (ctag == ZTOML_TAG_INVALID) return error.InvalidToml;

            switch (ctag) {
                ZTOML_TAG_TABLE => {
                    const clen = ztoml_node_len(doc, child_idx);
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
                    stack.append(allocator, .{ .is_table = true, .node_idx = child_idx, .cursor = 0, .len = clen, .dst = child }) catch return error.OutOfMemory;
                },
                ZTOML_TAG_ARRAY => {
                    const clen = ztoml_node_len(doc, child_idx);
                    const child = self.gcNewArray() catch return error.OutOfMemory;
                    _ = top.dst.asArray().value.push(child) catch {
                        child.deinit();
                        return error.OutOfMemory;
                    };
                    stack.append(allocator, .{ .is_table = false, .node_idx = child_idx, .cursor = 0, .len = clen, .dst = child }) catch return error.OutOfMemory;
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

    return root_obj;
}
