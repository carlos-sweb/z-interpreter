//! Link-time boundary for ECMA-262 JSON (`json-external` build option).
//!
//! Lives inside `libzrun-core` and provides `JsonHostVTable` callbacks so that
//! `libzjson_builtin.{a,lib,so}` NEVER imports `interpreter.zig` or VM internals.
//!
//! When `build_options.json_external == false` (direct builds / unit tests / Test262),
//! calls `json_builtins.installWithHost` / `parseModuleWithHost` through the exact
//! same `host_vtable`, ensuring 100% parity between direct and external modes.
//! When `build_options.json_external == true` (used by `libzrun-core`), calls
//! 2 `extern` C-ABI symbols satisfied at link time by either:
//!   - `libzjson_builtin.{a,lib,so}` (~150-250 KB, zero duplicated VM code), or
//!   - `libzjson_stub.{a,lib,so}` (~1.2 KB stub).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const build_options = @import("build_options");
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;

const Interpreter = @import("interpreter.zig").Interpreter;
const coercion = @import("coercion.zig");
const builtin_helpers = @import("builtin_helpers.zig");
const property_desc = @import("property_desc.zig");
const object_builtins = @import("object_builtins.zig");
const abi = @import("zjson").host_abi;
const JsonHostVTable = abi.JsonHostVTable;
const JsonMethodFn = abi.JsonMethodFn;
const JsonSlice = abi.JsonSlice;

extern fn zrun_json_install(ctx: *anyopaque, vtable: *const JsonHostVTable) callconv(.c) c_int;
extern fn zrun_json_parse_module(
    ctx: *anyopaque,
    vtable: *const JsonHostVTable,
    src_ptr: [*]const u8,
    src_len: usize,
    out_bits: *u64,
) callconv(.c) c_int;

var cb_stringify: ?JsonMethodFn = null;
var cb_parse: ?JsonMethodFn = null;
var cb_raw_json: ?JsonMethodFn = null;
var cb_is_raw_json: ?JsonMethodFn = null;

fn interp(ctx: *anyopaque) *Interpreter {
    return @ptrCast(@alignCast(ctx));
}

fn mapErr(err: anyerror) c_int {
    return if (err == error.OutOfMemory) -3 else -1;
}

fn dispatchMethod(
    comptime slot: *?JsonMethodFn,
    ctx: *anyopaque,
    _: Allocator,
    this_value: JSValue,
    args: []const JSValue,
) anyerror!JSValue {
    const cb = slot.* orelse return error.JsThrow;
    var stack_bits: [8]u64 = undefined;
    const n = @min(args.len, stack_bits.len);
    for (0..n) |i| stack_bits[i] = args[i].bits;
    var out_bits: u64 = 0;
    const rc = cb(ctx, &host_vtable, this_value.bits, &stack_bits, n, &out_bits);
    return switch (rc) {
        0 => .{ .bits = out_bits },
        -3 => error.OutOfMemory,
        else => error.JsThrow,
    };
}

fn wrapStringify(ctx: *anyopaque, a: Allocator, this_v: JSValue, args: []const JSValue) anyerror!JSValue {
    return dispatchMethod(&cb_stringify, ctx, a, this_v, args);
}

fn wrapParse(ctx: *anyopaque, a: Allocator, this_v: JSValue, args: []const JSValue) anyerror!JSValue {
    return dispatchMethod(&cb_parse, ctx, a, this_v, args);
}

fn wrapRawJSON(ctx: *anyopaque, a: Allocator, this_v: JSValue, args: []const JSValue) anyerror!JSValue {
    return dispatchMethod(&cb_raw_json, ctx, a, this_v, args);
}

fn wrapIsRawJSON(ctx: *anyopaque, a: Allocator, this_v: JSValue, args: []const JSValue) anyerror!JSValue {
    return dispatchMethod(&cb_is_raw_json, ctx, a, this_v, args);
}

// ── Host VTable implementations ───────────────────────────────────────────────

fn hostAllocRaw(ctx: *anyopaque, len: usize, align_log2: u8) callconv(.c) ?[*]u8 {
    const gc = interp(ctx).gc_allocator;
    return gc.vtable.alloc(gc.ptr, len, @fromBackingInt(@intCast(align_log2)), @returnAddress());
}

fn hostResizeRaw(ctx: *anyopaque, ptr: [*]u8, len: usize, align_log2: u8, new_len: usize) callconv(.c) bool {
    const gc = interp(ctx).gc_allocator;
    return gc.vtable.resize(gc.ptr, ptr[0..len], @fromBackingInt(@intCast(align_log2)), new_len, @returnAddress());
}

fn hostRemapRaw(ctx: *anyopaque, ptr: [*]u8, len: usize, align_log2: u8, new_len: usize) callconv(.c) ?[*]u8 {
    const gc = interp(ctx).gc_allocator;
    return gc.vtable.remap(gc.ptr, ptr[0..len], @fromBackingInt(@intCast(align_log2)), new_len, @returnAddress());
}

fn hostFreeRaw(ctx: *anyopaque, ptr: [*]u8, len: usize, align_log2: u8) callconv(.c) void {
    const gc = interp(ctx).gc_allocator;
    gc.vtable.free(gc.ptr, ptr[0..len], @fromBackingInt(@intCast(align_log2)), @returnAddress());
}

fn hostInstallNamespace(
    ctx: *anyopaque,
    stringify_cb: JsonMethodFn,
    parse_cb: JsonMethodFn,
    raw_json_cb: JsonMethodFn,
    is_raw_json_cb: JsonMethodFn,
) callconv(.c) c_int {
    cb_stringify = stringify_cb;
    cb_parse = parse_cb;
    cb_raw_json = raw_json_cb;
    cb_is_raw_json = is_raw_json_cb;
    const self = interp(ctx);
    _ = builtin_helpers.installBuiltin(self, .{ .name = "JSON", .statics = &.{
        .{ .name = "stringify", .value = .{ .method = .{ .call = wrapStringify, .arity = 3 } } },
        .{ .name = "parse", .value = .{ .method = .{ .call = wrapParse, .arity = 2 } } },
        .{ .name = "rawJSON", .value = .{ .method = .{ .call = wrapRawJSON, .arity = 1 } } },
        .{ .name = "isRawJSON", .value = .{ .method = .{ .call = wrapIsRawJSON, .arity = 1 } } },
    } }) catch |err| return mapErr(err);
    return 0;
}

fn hostGetProperty(ctx: *anyopaque, obj_bits: u64, key_ptr: [*]const u8, key_len: usize, out_bits: *u64) callconv(.c) c_int {
    const self = interp(ctx);
    const val = self.getProperty(.{ .bits = obj_bits }, key_ptr[0..key_len]) catch |err| return mapErr(err);
    out_bits.* = val.bits;
    return 0;
}

fn hostCallValue(
    ctx: *anyopaque,
    fn_bits: u64,
    this_bits: u64,
    args_ptr: [*]const u64,
    args_len: usize,
    name_ptr: [*]const u8,
    name_len: usize,
    out_bits: *u64,
) callconv(.c) c_int {
    const self = interp(ctx);
    var vals: [4]JSValue = undefined;
    const n = @min(args_len, vals.len);
    for (0..n) |i| vals[i] = .{ .bits = args_ptr[i] };
    const res = self.callValue(
        .{ .bits = fn_bits },
        .{ .bits = this_bits },
        vals[0..n],
        name_ptr[0..name_len],
    ) catch |err| return mapErr(err);
    out_bits.* = res.bits;
    return 0;
}

fn hostCreateDataProperty(ctx: *anyopaque, obj_bits: u64, key_ptr: [*]const u8, key_len: usize, val_bits: u64, out_ok: *bool) callconv(.c) c_int {
    const self = interp(ctx);
    var d = property_desc.ParsedDesc{
        .has_value = true,
        .value = .{ .bits = val_bits },
        .has_writable = true,
        .writable = true,
        .has_enumerable = true,
        .enumerable = true,
        .has_configurable = true,
        .configurable = true,
    };
    out_ok.* = property_desc.defineOwnProperty(self, .{ .bits = obj_bits }, key_ptr[0..key_len], &d) catch |err| return mapErr(err);
    return 0;
}

fn hostDeleteProperty(ctx: *anyopaque, obj_bits: u64, key_ptr: [*]const u8, key_len: usize) callconv(.c) c_int {
    const self = interp(ctx);
    _ = self.deletePropertyOnValue(.{ .bits = obj_bits }, key_ptr[0..key_len]) catch |err| return mapErr(err);
    return 0;
}

fn hostOwnEnumerableKeys(ctx: *anyopaque, obj_bits: u64, out_ptr: *?[*]JsonSlice, out_len: *usize) callconv(.c) c_int {
    const self = interp(ctx);
    const gc = self.gc_allocator;
    const ks = object_builtins.ownEnumerableKeys(ctx, gc, .{ .bits = obj_bits }) catch |err| return mapErr(err);
    if (ks.len == 0) {
        gc.free(ks);
        out_ptr.* = null;
        out_len.* = 0;
        return 0;
    }
    const slices = gc.alloc(JsonSlice, ks.len) catch {
        for (ks) |k| gc.free(k);
        gc.free(ks);
        return -3;
    };
    for (ks, 0..) |k, i| {
        slices[i] = .{ .ptr = k.ptr, .len = k.len };
    }
    gc.free(ks);
    out_ptr.* = slices.ptr;
    out_len.* = slices.len;
    return 0;
}

fn hostFreeKeys(ctx: *anyopaque, ptr: ?[*]JsonSlice, len: usize) callconv(.c) void {
    const p = ptr orelse return;
    const gc = interp(ctx).gc_allocator;
    for (p[0..len]) |entry| {
        gc.free(entry.ptr[0..entry.len]);
    }
    gc.free(p[0..len]);
}

fn hostToLength(ctx: *anyopaque, val_bits: u64, out_len: *usize) callconv(.c) c_int {
    const self = interp(ctx);
    out_len.* = builtin_helpers.toLength(self, .{ .bits = val_bits }) catch |err| return mapErr(err);
    return 0;
}

fn hostToNumberStrict(ctx: *anyopaque, val_bits: u64, out_num: *f64) callconv(.c) c_int {
    const self = interp(ctx);
    out_num.* = builtin_helpers.toNumberStrict(self, .{ .bits = val_bits }) catch |err| return mapErr(err);
    return 0;
}

fn hostToDisplayStringJS(ctx: *anyopaque, val_bits: u64, out_ptr: *?[*]u8, out_len: *usize) callconv(.c) c_int {
    const self = interp(ctx);
    const s = self.toDisplayStringJS(self.gc_allocator, .{ .bits = val_bits }) catch |err| return mapErr(err);
    out_ptr.* = if (s.len > 0) @constCast(s.ptr) else null;
    out_len.* = s.len;
    return 0;
}

fn hostNumberToString(ctx: *anyopaque, val_bits: u64, out_ptr: *?[*]u8, out_len: *usize) callconv(.c) c_int {
    const self = interp(ctx);
    const s = coercion.toDisplayString(self.gc_allocator, .{ .bits = val_bits }) catch |err| return mapErr(err);
    out_ptr.* = if (s.len > 0) @constCast(s.ptr) else null;
    out_len.* = s.len;
    return 0;
}

fn hostFreeBytes(ctx: *anyopaque, ptr: ?[*]u8, len: usize) callconv(.c) void {
    const p = ptr orelse return;
    if (len == 0) return;
    interp(ctx).gc_allocator.free(p[0..len]);
}

fn hostGcNewString(ctx: *anyopaque, ptr: [*]const u8, len: usize, out_bits: *u64) callconv(.c) c_int {
    const self = interp(ctx);
    const v = self.gcNewString(ptr[0..len]) catch |err| return mapErr(err);
    out_bits.* = v.bits;
    return 0;
}

fn hostOrdinaryObject(ctx: *anyopaque, out_bits: *u64) callconv(.c) c_int {
    const self = interp(ctx);
    const v = self.ordinaryObject() catch |err| return mapErr(err);
    out_bits.* = v.bits;
    return 0;
}

fn hostGcNewRawJsonObject(ctx: *anyopaque, ptr: [*]const u8, len: usize, out_bits: *u64) callconv(.c) c_int {
    const self = interp(ctx);
    const obj = self.gcNewObject() catch |err| return mapErr(err);
    const s = self.gcNewString(ptr[0..len]) catch |err| {
        obj.deinit();
        return mapErr(err);
    };
    obj.asObject().value.defineProperty("rawJSON", s, .{
        .writable = false,
        .enumerable = true,
        .configurable = false,
    }) catch |err| {
        obj.deinit();
        return mapErr(err);
    };
    obj.asObject().value.freeze();
    self.raw_json_objects.put(self.gc_allocator, @intFromPtr(obj.asObject()), {}) catch |err| {
        obj.deinit();
        return mapErr(err);
    };
    out_bits.* = obj.bits;
    return 0;
}

fn hostIsRawJsonObject(ctx: *anyopaque, val_bits: u64) callconv(.c) bool {
    const v: JSValue = .{ .bits = val_bits };
    if (!v.isObject()) return false;
    return interp(ctx).raw_json_objects.contains(@intFromPtr(v.asObject()));
}

fn hostGetPrimitiveWrapper(ctx: *anyopaque, val_bits: u64, out_boxed_bits: *u64) callconv(.c) bool {
    const v: JSValue = .{ .bits = val_bits };
    if (!v.isObject()) return false;
    if (interp(ctx).primitive_wrapper_data.get(@intFromPtr(v.asObject()))) |boxed| {
        out_boxed_bits.* = boxed.bits;
        return true;
    }
    return false;
}

fn hostGcAdoptTree(ctx: *anyopaque, val_bits: u64) callconv(.c) c_int {
    const self = interp(ctx);
    self.gcAdoptTree(.{ .bits = val_bits }) catch |err| return mapErr(err);
    return 0;
}

fn hostIsObjectLike(val_bits: u64) callconv(.c) bool {
    return builtin_helpers.isObjectLike(.{ .bits = val_bits });
}

fn hostIsCallable(val_bits: u64) callconv(.c) bool {
    return property_desc.isCallable(.{ .bits = val_bits });
}

fn hostHeapBoxAddress(val_bits: u64) callconv(.c) usize {
    return Interpreter.heapBoxAddress(.{ .bits = val_bits }) orelse 0;
}

fn hostThrowError(ctx: *anyopaque, kind: u8, msg_ptr: [*]const u8, msg_len: usize) callconv(.c) c_int {
    const self = interp(ctx);
    const msg = msg_ptr[0..msg_len];
    const err = switch (kind) {
        0 => self.throwError(.type_error, "{s}", .{msg}),
        1 => self.throwError(.syntax_error, "{s}", .{msg}),
        else => self.throwError(.generic, "{s}", .{msg}),
    };
    return mapErr(err);
}

const host_vtable: JsonHostVTable = .{
    .alloc_raw = hostAllocRaw,
    .resize_raw = hostResizeRaw,
    .remap_raw = hostRemapRaw,
    .free_raw = hostFreeRaw,
    .install_json_namespace = hostInstallNamespace,
    .get_property = hostGetProperty,
    .call_value = hostCallValue,
    .create_data_property = hostCreateDataProperty,
    .delete_property = hostDeleteProperty,
    .own_enumerable_keys = hostOwnEnumerableKeys,
    .free_keys = hostFreeKeys,
    .to_length = hostToLength,
    .to_number_strict = hostToNumberStrict,
    .to_display_string_js = hostToDisplayStringJS,
    .number_to_string = hostNumberToString,
    .free_bytes = hostFreeBytes,
    .gc_new_string = hostGcNewString,
    .ordinary_object = hostOrdinaryObject,
    .gc_new_raw_json_object = hostGcNewRawJsonObject,
    .is_raw_json_object = hostIsRawJsonObject,
    .get_primitive_wrapper = hostGetPrimitiveWrapper,
    .gc_adopt_tree = hostGcAdoptTree,
    .is_object_like = hostIsObjectLike,
    .is_callable = hostIsCallable,
    .heap_box_address = hostHeapBoxAddress,
    .throw_error = hostThrowError,
};

// ── Public entrypoints called by builtins.zig & interpreter_module.zig ────────

pub fn install(self: *Interpreter) !void {
    const rc = if (comptime build_options.json_external)
        zrun_json_install(@ptrCast(self), &host_vtable)
    else
        @import("zjson").builtins.installWithHost(.{ .ctx = @ptrCast(self), .vtable = &host_vtable });
    if (rc != 0) return if (rc == -3) error.OutOfMemory else error.JsThrow;
}

pub fn parseModule(self: *Interpreter, source: []const u8, specifier: []const u8) !JSValue {
    var bits: u64 = 0;
    const rc = if (comptime build_options.json_external)
        zrun_json_parse_module(@ptrCast(self), &host_vtable, source.ptr, source.len, &bits)
    else
        @import("zjson").builtins.parseModuleWithHost(.{ .ctx = @ptrCast(self), .vtable = &host_vtable }, source, &bits);
    return switch (rc) {
        0 => JSValue{ .bits = bits },
        -2 => self.throwError(.reference_error, "JSON is disabled (set json = true in zrun.toml)", .{}),
        -3 => error.OutOfMemory,
        else => self.throwError(.syntax_error, "Unexpected token in JSON module '{s}'", .{specifier}),
    };
}
