//! Implementation of `ZIntHostApi` C-ABI v1 (`zrt_host_api()`).
//!
//! Exports a single immutable vtable pointer for static/dynamic plugins and
//! `host_api_test.zig`. Zero error unions cross the C-ABI boundary: every
//! failure maps to `abi_rt.ErrCode` and (for JS throws) `it.pending_exception`.
const std = @import("std");
const abi_rt = @import("abi_rt");
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;
const interpreter_mod = @import("interpreter.zig");
const Interpreter = interpreter_mod.Interpreter;

inline fn interpFromRt(rt: *abi_rt.RtHandle) *Interpreter {
    return @ptrCast(@alignCast(rt));
}

inline fn errCode(err: anyerror) u32 {
    const ec: abi_rt.ErrCode = switch (err) {
        error.JsThrow, error.UncaughtException => .js_throw,
        error.OutOfMemory => .out_of_memory,
        error.NotImplemented => .not_implemented,
        error.StackOverflow => .stack_overflow,
        else => .unsupported,
    };
    return @backingInt(ec);
}

inline fn okResult(val: JSValue) abi_rt.CallResult {
    return .{ .val = val.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

inline fn errResult(err: anyerror) abi_rt.CallResult {
    return .{ .err_code = errCode(err) };
}

fn newStringUtf8(rt: *abi_rt.RtHandle, ptr: [*]const u8, len: usize) callconv(.c) abi_rt.CallResult {
    const it = interpFromRt(rt);
    const s = it.gcNewString(ptr[0..len]) catch |err| return errResult(err);
    return okResult(s);
}

fn stringSlice(val_bits: abi_rt.JsBits, out_view: *abi_rt.SliceView) callconv(.c) bool {
    const val: JSValue = .{ .bits = val_bits };
    if (!val.isString()) return false;
    const data = val.asString().value.data;
    out_view.* = .{ .ptr = data.ptr, .len = data.len };
    return true;
}

/// TODO(1C-2): TypedArray/ArrayBuffer view helper.
fn getBufferView(_: *abi_rt.RtHandle, _: abi_rt.JsBits, _: *abi_rt.BufferView) callconv(.c) bool {
    return false;
}

/// TODO(1C-2): external ArrayBuffer backing store.
fn newExternalBuffer(
    _: *abi_rt.RtHandle,
    _: [*]u8,
    _: usize,
    _: ?abi_rt.ExternalFinalizer,
    _: ?*anyopaque,
) callconv(.c) abi_rt.CallResult {
    return .{ .err_code = @backingInt(abi_rt.ErrCode.unsupported) };
}

fn newObject(rt: *abi_rt.RtHandle) callconv(.c) abi_rt.CallResult {
    const it = interpFromRt(rt);
    const obj = it.ordinaryObject() catch |err| return errResult(err);
    return okResult(obj);
}

/// TODO(1C-2): precompiled object shape template.
fn newObjectTemplate(_: *abi_rt.RtHandle, _: [*]const abi_rt.SliceView, _: usize) callconv(.c) ?*abi_rt.TemplateHandle {
    return null;
}

/// TODO(1C-2): batch object creation from template.
/// Always releases `vals[0..count]` to honor the `*_move` ownership contract.
fn newObjectFromTemplateMove(
    _: *abi_rt.RtHandle,
    _: *abi_rt.TemplateHandle,
    vals: [*]const abi_rt.JsBits,
    count: usize,
) callconv(.c) abi_rt.CallResult {
    for (vals[0..count]) |bits| {
        const v: JSValue = .{ .bits = bits };
        v.deinit();
    }
    return .{ .err_code = @backingInt(abi_rt.ErrCode.unsupported) };
}

/// Creates a JS array taking ownership of `vals[0..count]`.
/// On OOM, every un-moved element in `vals[0..count]` is freed before returning.
fn newArrayWithElemsMove(
    rt: *abi_rt.RtHandle,
    vals: [*]const abi_rt.JsBits,
    count: usize,
) callconv(.c) abi_rt.CallResult {
    const it = interpFromRt(rt);
    const arr = it.gcNewArray() catch |err| {
        for (vals[0..count]) |bits| {
            const v: JSValue = .{ .bits = bits };
            v.deinit();
        }
        return errResult(err);
    };
    arr.asArray().value.reserve(count) catch |err| {
        arr.deinit();
        for (vals[0..count]) |bits| {
            const v: JSValue = .{ .bits = bits };
            v.deinit();
        }
        return errResult(err);
    };
    var moved: usize = 0;
    for (vals[0..count]) |bits| {
        const v: JSValue = .{ .bits = bits };
        _ = arr.asArray().value.push(v) catch |err| {
            for (vals[moved..count]) |rem_bits| {
                const rv: JSValue = .{ .bits = rem_bits };
                rv.deinit();
            }
            arr.deinit();
            return errResult(err);
        };
        moved += 1;
    }
    return okResult(arr);
}

/// Defines a data property on an object.
/// `flags`: bit 0 = writable, bit 1 = enumerable, bit 2 = configurable.
fn defineProp(
    _: *abi_rt.RtHandle,
    obj_bits: abi_rt.JsBits,
    key_ptr: [*]const u8,
    key_len: usize,
    val_bits: abi_rt.JsBits,
    flags: u32,
) callconv(.c) u32 {
    const obj: JSValue = .{ .bits = obj_bits };
    if (!obj.isObject()) return @backingInt(abi_rt.ErrCode.type_error);
    const val: JSValue = .{ .bits = val_bits };
    const desc: zvalue.PropertyDescriptor = .{
        .writable = (flags & 1) != 0,
        .enumerable = (flags & 2) != 0,
        .configurable = (flags & 4) != 0,
        .is_accessor = false,
    };
    const retained = val.retain();
    obj.asObject().value.defineProperty(key_ptr[0..key_len], retained, desc) catch |err| {
        retained.deinit();
        return errCode(err);
    };
    return @backingInt(abi_rt.ErrCode.ok);
}

/// Defines an accessor property (getter/setter) on an object.
/// `flags`: bit 1 = enumerable, bit 2 = configurable.
fn defineAccessor(
    _: *abi_rt.RtHandle,
    obj_bits: abi_rt.JsBits,
    key_ptr: [*]const u8,
    key_len: usize,
    getter_bits: abi_rt.JsBits,
    setter_bits: abi_rt.JsBits,
    flags: u32,
) callconv(.c) u32 {
    const obj: JSValue = .{ .bits = obj_bits };
    if (!obj.isObject()) return @backingInt(abi_rt.ErrCode.type_error);
    const g: JSValue = .{ .bits = getter_bits };
    const s: JSValue = .{ .bits = setter_bits };
    const getter_opt: ?JSValue = if (!g.isUndefined() and !g.isNull()) g.retain() else null;
    const setter_opt: ?JSValue = if (!s.isUndefined() and !s.isNull()) s.retain() else null;
    obj.asObject().value.defineAccessor(key_ptr[0..key_len], getter_opt, setter_opt, JSValue.UNDEFINED) catch |err| {
        if (getter_opt) |gv| gv.deinit();
        if (setter_opt) |sv| sv.deinit();
        return errCode(err);
    };
    if (obj.asObject().value.properties.getPtr(key_ptr[0..key_len])) |prop| {
        prop.descriptor.enumerable = (flags & 2) != 0;
        prop.descriptor.configurable = (flags & 4) != 0;
    }
    return @backingInt(abi_rt.ErrCode.ok);
}

fn getProp(
    rt: *abi_rt.RtHandle,
    obj_bits: abi_rt.JsBits,
    key_ptr: [*]const u8,
    key_len: usize,
) callconv(.c) abi_rt.CallResult {
    const it = interpFromRt(rt);
    const res = it.getProperty(.{ .bits = obj_bits }, key_ptr[0..key_len]) catch |err| return errResult(err);
    return okResult(res);
}

fn setProp(
    rt: *abi_rt.RtHandle,
    obj_bits: abi_rt.JsBits,
    key_ptr: [*]const u8,
    key_len: usize,
    val_bits: abi_rt.JsBits,
) callconv(.c) u32 {
    const it = interpFromRt(rt);
    it.setPropertyOnValue(.{ .bits = obj_bits }, key_ptr[0..key_len], .{ .bits = val_bits }) catch |err| return errCode(err);
    return @backingInt(abi_rt.ErrCode.ok);
}

/// TODO(1C-2): requires `ObjectSlots.native_external` in `../z-object`.
fn newExternal(
    _: *abi_rt.RtHandle,
    _: ?*anyopaque,
    _: u64,
    _: ?abi_rt.ExternalFinalizer,
    _: ?*anyopaque,
) callconv(.c) abi_rt.CallResult {
    return .{ .err_code = @backingInt(abi_rt.ErrCode.unsupported) };
}

/// TODO(1C-2): requires `ObjectSlots.native_external` in `../z-object`.
fn getExternal(_: abi_rt.JsBits, _: u64) callconv(.c) ?*anyopaque {
    return null;
}

/// TODO(1C-2): `NativeFastFn` registration (`no_gc` / `no_reenter_js`).
fn newFastFn(
    _: *abi_rt.RtHandle,
    _: [*]const u8,
    _: usize,
    _: u16,
    _: abi_rt.NativeFastFn,
    _: ?*anyopaque,
    _: abi_rt.NativeFastFlags,
) callconv(.c) abi_rt.CallResult {
    return .{ .err_code = @backingInt(abi_rt.ErrCode.unsupported) };
}

fn callFn(
    rt: *abi_rt.RtHandle,
    callee_bits: abi_rt.JsBits,
    this_bits: abi_rt.JsBits,
    args_ptr: ?[*]const abi_rt.JsBits,
    argc: usize,
) callconv(.c) abi_rt.CallResult {
    const it = interpFromRt(rt);
    const args: []const JSValue = if (argc > 0 and args_ptr != null)
        @as([*]const JSValue, @ptrCast(args_ptr.?))[0..argc]
    else
        &.{};
    const res = it.callValue(.{ .bits = callee_bits }, .{ .bits = this_bits }, args, "host_api") catch |err| return errResult(err);
    return okResult(res);
}

fn constructFn(
    rt: *abi_rt.RtHandle,
    callee_bits: abi_rt.JsBits,
    args_ptr: ?[*]const abi_rt.JsBits,
    argc: usize,
    new_target_bits: abi_rt.JsBits,
) callconv(.c) abi_rt.CallResult {
    const it = interpFromRt(rt);
    const args: []const JSValue = if (argc > 0 and args_ptr != null)
        @as([*]const JSValue, @ptrCast(args_ptr.?))[0..argc]
    else
        &.{};
    const nt: JSValue = .{ .bits = new_target_bits };
    const res = (if (!nt.isUndefined() and !nt.isNull())
        it.constructValueWithNewTarget(.{ .bits = callee_bits }, args, nt, "host_api")
    else
        it.constructValue(.{ .bits = callee_bits }, args, "host_api")) catch |err| return errResult(err);
    return okResult(res);
}

fn rootCreate(rt: *abi_rt.RtHandle, val_bits: abi_rt.JsBits) callconv(.c) ?*abi_rt.RootHandle {
    const it = interpFromRt(rt);
    const slot = it.gc_allocator.create(Interpreter.HostRootSlot) catch return null;
    const val: JSValue = .{ .bits = val_bits };
    slot.* = .{ .val = val.retain() };
    it.host_roots.put(it.gc_allocator, slot, {}) catch {
        slot.val.deinit();
        it.gc_allocator.destroy(slot);
        return null;
    };
    return @ptrCast(slot);
}

fn rootGet(root: *abi_rt.RootHandle) callconv(.c) abi_rt.JsBits {
    const slot: *const Interpreter.HostRootSlot = @ptrCast(@alignCast(root));
    return slot.val.bits;
}

fn rootDestroy(rt: *abi_rt.RtHandle, root: *abi_rt.RootHandle) callconv(.c) void {
    const it = interpFromRt(rt);
    const slot: *Interpreter.HostRootSlot = @ptrCast(@alignCast(root));
    if (it.host_roots.remove(slot)) {
        slot.val.deinit();
        it.gc_allocator.destroy(slot);
    }
}

fn scopeEnter(rt: *abi_rt.RtHandle) callconv(.c) u32 {
    const it = interpFromRt(rt);
    return @intCast(it.host_scope_values.items.len);
}

fn scopeLeave(rt: *abi_rt.RtHandle, mark: u32) callconv(.c) void {
    const it = interpFromRt(rt);
    const target: usize = @min(@as(usize, mark), it.host_scope_values.items.len);
    while (it.host_scope_values.items.len > target) {
        const v = it.host_scope_values.pop().?;
        v.deinit();
    }
}

fn throwValue(rt: *abi_rt.RtHandle, val_bits: abi_rt.JsBits) callconv(.c) u32 {
    const it = interpFromRt(rt);
    const val: JSValue = .{ .bits = val_bits };
    const err = it.throwValue(val.retain());
    return errCode(err);
}

fn takeException(rt: *abi_rt.RtHandle) callconv(.c) abi_rt.JsBits {
    const it = interpFromRt(rt);
    if (it.pending_exception) |ex| {
        it.pending_exception = null;
        return ex.bits;
    }
    return JSValue.UNDEFINED.bits;
}

fn clearException(rt: *abi_rt.RtHandle) callconv(.c) void {
    const it = interpFromRt(rt);
    if (it.pending_exception) |ex| {
        ex.deinit();
        it.pending_exception = null;
    }
}

fn newPromise(rt: *abi_rt.RtHandle) callconv(.c) abi_rt.CallResult {
    const it = interpFromRt(rt);
    const p = it.gcNewPromise() catch |err| return errResult(err);
    return okResult(p);
}

fn promiseResolve(rt: *abi_rt.RtHandle, promise_bits: abi_rt.JsBits, val_bits: abi_rt.JsBits) callconv(.c) u32 {
    const it = interpFromRt(rt);
    it.resolvePromise(.{ .bits = promise_bits }, .{ .bits = val_bits }) catch |err| return errCode(err);
    return @backingInt(abi_rt.ErrCode.ok);
}

fn promiseReject(rt: *abi_rt.RtHandle, promise_bits: abi_rt.JsBits, reason_bits: abi_rt.JsBits) callconv(.c) u32 {
    const it = interpFromRt(rt);
    it.rejectPromiseValue(.{ .bits = promise_bits }, .{ .bits = reason_bits }) catch |err| return errCode(err);
    return @backingInt(abi_rt.ErrCode.ok);
}

/// TODO(1C-2): microtask enqueue from host API.
fn enqueueMicrotask(_: *abi_rt.RtHandle, _: abi_rt.JsBits, _: abi_rt.JsBits) callconv(.c) u32 {
    return @backingInt(abi_rt.ErrCode.unsupported);
}

/// TODO(1C-2): cross-thread event loop wakeup task.
fn postLoopTask(_: *abi_rt.RtHandle, _: abi_rt.LoopTaskFn, _: ?*anyopaque) callconv(.c) u32 {
    return @backingInt(abi_rt.ErrCode.unsupported);
}

/// TODO(Fase 3D): synthetic native module registration.
fn registerNativeModule(_: *abi_rt.RtHandle, _: [*]const u8, _: usize, _: abi_rt.JsBits) callconv(.c) u32 {
    return @backingInt(abi_rt.ErrCode.unsupported);
}

const g_host_api: abi_rt.ZIntHostApi = .{
    .abi_version = abi_rt.ZINT_HOST_ABI_VERSION,
    .struct_size = @sizeOf(abi_rt.ZIntHostApi),
    .new_string_utf8 = newStringUtf8,
    .string_slice = stringSlice,
    .get_buffer_view = getBufferView,
    .new_external_buffer = newExternalBuffer,
    .new_object = newObject,
    .new_object_template = newObjectTemplate,
    .new_object_from_template_move = newObjectFromTemplateMove,
    .new_array_with_elems_move = newArrayWithElemsMove,
    .define_prop = defineProp,
    .define_accessor = defineAccessor,
    .get_prop = getProp,
    .set_prop = setProp,
    .new_external = newExternal,
    .get_external = getExternal,
    .new_fast_fn = newFastFn,
    .call = callFn,
    .construct = constructFn,
    .root_create = rootCreate,
    .root_get = rootGet,
    .root_destroy = rootDestroy,
    .scope_enter = scopeEnter,
    .scope_leave = scopeLeave,
    .throw_value = throwValue,
    .take_exception = takeException,
    .clear_exception = clearException,
    .new_promise = newPromise,
    .promise_resolve = promiseResolve,
    .promise_reject = promiseReject,
    .enqueue_microtask = enqueueMicrotask,
    .post_loop_task = postLoopTask,
    .register_native_module = registerNativeModule,
};

pub export fn zrt_host_api() callconv(.c) *const abi_rt.ZIntHostApi {
    return &g_host_api;
}
