//! Implementation of `ZIntHostApi` C-ABI v1 (`zrt_host_api()`).
//!
//! Exports a single immutable vtable pointer for static/dynamic plugins and
//! `host_api_test.zig`. Zero error unions cross the C-ABI boundary: every
//! failure maps to `abi_rt.ErrCode` and (for JS throws) `it.pending_exception`.
const std = @import("std");
const abi_rt = @import("abi_rt");
const zobject = @import("zobject");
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
    const box = val.asString();
    const data = box.value.slice();
    out_view.* = .{ .ptr = data.ptr, .len = data.len };
    return true;
}

fn newExternalStringUtf8(
    rt: *abi_rt.RtHandle,
    ptr: ?[*]const u8,
    len: usize,
    fin: ?abi_rt.ExternalStringFinalizer,
    fin_ctx: ?*anyopaque,
) callconv(.c) abi_rt.CallResult {
    const it = interpFromRt(rt);
    it.assertNotInNoGc();
    if (ptr == null and len != 0) {
        if (fin) |f| f("".ptr, len, fin_ctx);
        return .{ .err_code = @backingInt(abi_rt.ErrCode.invalid_argument) };
    }
    const non_null_ptr: [*]const u8 = ptr orelse "".ptr;
    const s = JSValue.newExternalString(it.gc_allocator, non_null_ptr, len, fin, fin_ctx) catch |err| return errResult(err);
    return okResult(s);
}

fn getBufferView(_: *abi_rt.RtHandle, val_bits: abi_rt.JsBits, out_view: *abi_rt.BufferView) callconv(.c) bool {
    const val: JSValue = .{ .bits = val_bits };
    if (val.isArrayBuffer()) {
        const ab = &val.asArrayBuffer().value;
        if (ab.isDetached()) return false;
        out_view.* = .{
            .ptr = if (ab.bytes.len > 0) ab.bytes.ptr else null,
            .byte_len = ab.bytes.len,
            .elem_kind = 0,
            .is_shared = ab.is_shared,
        };
        return true;
    }
    if (val.isTypedArray()) {
        const ta = &val.asTypedArray().value;
        if (!ta.owner.isArrayBuffer()) return false;
        const ab = &ta.owner.asArrayBuffer().value;
        if (ab.isDetached()) return false;
        if (ta.byte_offset > ab.bytes.len) return false;
        const avail = ab.bytes.len - ta.byte_offset;
        const elem_size = ta.kind.elemSize();
        const byte_len = if (ta.is_length_tracking)
            avail - (avail % elem_size)
        else blk: {
            const b = std.math.mul(usize, ta.len, elem_size) catch return false;
            if (b > avail) return false;
            break :blk b;
        };
        out_view.* = .{
            .ptr = if (byte_len > 0) ab.bytes.ptr + ta.byte_offset else null,
            .byte_len = byte_len,
            .elem_kind = @backingInt(ta.kind),
            .is_shared = ab.is_shared,
        };
        return true;
    }
    if (val.isDataView()) {
        const dv = &val.asDataView().value;
        if (!dv.owner.isArrayBuffer()) return false;
        const ab = &dv.owner.asArrayBuffer().value;
        if (ab.isDetached()) return false;
        if (dv.view.byte_offset > ab.bytes.len) return false;
        const avail = ab.bytes.len - dv.view.byte_offset;
        const byte_len = if (dv.view.is_length_tracking) avail else dv.view.byte_length;
        if (byte_len > avail) return false;
        out_view.* = .{
            .ptr = if (byte_len > 0) ab.bytes.ptr + dv.view.byte_offset else null,
            .byte_len = byte_len,
            .elem_kind = 0,
            .is_shared = ab.is_shared,
        };
        return true;
    }
    return false;
}

const ExternalBufState = struct {
    parent_alloc: std.mem.Allocator,
    ptr: [*]u8,
    len: usize,
    fin: ?abi_rt.ExternalFinalizer,
    fin_ctx: ?*anyopaque,
    freed: bool = false,

    fn allocFn(_: *anyopaque, _: usize, _: std.mem.Alignment, _: usize) ?[*]u8 {
        return null;
    }
    fn resizeFn(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }
    fn remapFn(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }
    fn freeFn(ctx: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize) void {
        const self: *ExternalBufState = @ptrCast(@alignCast(ctx));
        if (self.freed) return;
        self.freed = true;
        if (self.fin) |f| f(self.fin_ctx, @ptrCast(self.ptr));
        const pa = self.parent_alloc;
        pa.destroy(self);
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = allocFn,
        .resize = resizeFn,
        .remap = remapFn,
        .free = freeFn,
    };
};

fn newExternalBuffer(
    rt: *abi_rt.RtHandle,
    ptr: [*]u8,
    len: usize,
    fin: ?abi_rt.ExternalFinalizer,
    fin_ctx: ?*anyopaque,
) callconv(.c) abi_rt.CallResult {
    const it = interpFromRt(rt);
    const state = it.gc_allocator.create(ExternalBufState) catch |err| return errResult(err);
    state.* = .{
        .parent_alloc = it.gc_allocator,
        .ptr = ptr,
        .len = len,
        .fin = fin,
        .fin_ctx = fin_ctx,
    };
    const ext_alloc: std.mem.Allocator = .{
        .ptr = @ptrCast(state),
        .vtable = &ExternalBufState.vtable,
    };
    const payload: @import("zbuffer").ArrayBuffer = .{
        .allocator = ext_alloc,
        .bytes = ptr[0..len],
        .is_shared = false,
        .detached = false,
        .max_byte_length = null,
    };
    const box = zvalue.Rc(@import("zbuffer").ArrayBuffer).create(it.gc_allocator, payload) catch |err| {
        it.gc_allocator.destroy(state);
        return errResult(err);
    };
    const jv = JSValue.fromArrayBuffer(box);
    it.gcTrack(jv) catch |err| {
        jv.deinit();
        return errResult(err);
    };
    return okResult(jv);
}

fn newObject(rt: *abi_rt.RtHandle) callconv(.c) abi_rt.CallResult {
    const it = interpFromRt(rt);
    const obj = it.ordinaryObject() catch |err| return errResult(err);
    return okResult(obj);
}

fn newObjectTemplate(
    rt: *abi_rt.RtHandle,
    keys_ptr: [*]const abi_rt.SliceView,
    key_count: usize,
) callconv(.c) ?*abi_rt.TemplateHandle {
    const it = interpFromRt(rt);
    const tmpl = it.gc_allocator.create(Interpreter.HostObjectTemplate) catch return null;
    const keys = it.gc_allocator.alloc([]const u8, key_count) catch {
        it.gc_allocator.destroy(tmpl);
        return null;
    };
    var duped: usize = 0;
    errdefer {
        for (keys[0..duped]) |k| it.gc_allocator.free(k);
        it.gc_allocator.free(keys);
        it.gc_allocator.destroy(tmpl);
    }
    for (keys_ptr[0..key_count], 0..) |sv, i| {
        const raw = if (sv.ptr) |p| p[0..sv.len] else "";
        keys[i] = it.gc_allocator.dupe(u8, raw) catch {
            for (keys[0..duped]) |k| it.gc_allocator.free(k);
            it.gc_allocator.free(keys);
            it.gc_allocator.destroy(tmpl);
            return null;
        };
        duped += 1;
    }
    const fast_shape = zobject.ZObject(JSValue).buildTemplateShape(it.gc_allocator, keys) catch null;
    tmpl.* = .{ .keys = keys, .fast_shape = fast_shape };
    it.host_templates.append(it.gc_allocator, tmpl) catch {
        if (fast_shape) |s| s.release();
        for (keys) |k| it.gc_allocator.free(k);
        it.gc_allocator.free(keys);
        it.gc_allocator.destroy(tmpl);
        return null;
    };
    return @ptrCast(tmpl);
}

/// Instantiates a JS object from a template, always taking ownership of `vals[0..count]`.
/// Strict OOM invariant: every value in `vals[0..count]` is freed exactly once on failure.
fn newObjectFromTemplateMove(
    rt: *abi_rt.RtHandle,
    tmpl_h: *abi_rt.TemplateHandle,
    vals: [*]const abi_rt.JsBits,
    count: usize,
) callconv(.c) abi_rt.CallResult {
    const it = interpFromRt(rt);
    const tmpl: *const Interpreter.HostObjectTemplate = @ptrCast(@alignCast(tmpl_h));
    if (count != tmpl.keys.len) {
        for (vals[0..count]) |bits| {
            (JSValue{ .bits = bits }).deinit();
        }
        return .{ .err_code = @backingInt(abi_rt.ErrCode.invalid_argument) };
    }
    if (tmpl.fast_shape) |shape| {
        it.assertNotInNoGc();
        const proto_ptr: ?*zobject.ZObject(JSValue) = if (it.protos.object.isObject())
            &it.protos.object.asObject().value
        else
            null;
        const js_vals: [*]const JSValue = @ptrCast(vals);
        var zobj = zobject.ZObject(JSValue).initWithTemplateShape(
            it.gc_allocator,
            proto_ptr,
            shape,
            js_vals[0..count],
        ) catch |err| {
            for (vals[0..count]) |bits| {
                (JSValue{ .bits = bits }).deinit();
            }
            return errResult(err);
        };
        const box = zvalue.Rc(zobject.ZObject(JSValue)).create(it.gc_allocator, zobj) catch |err| {
            zobj.deinit();
            for (vals[0..count]) |bits| {
                (JSValue{ .bits = bits }).deinit();
            }
            return errResult(err);
        };
        const obj = JSValue.fromObject(box);
        it.gcTrack(obj) catch |err| {
            obj.deinit();
            return errResult(err);
        };
        return okResult(obj);
    }
    const obj = it.ordinaryObject() catch |err| {
        for (vals[0..count]) |bits| {
            (JSValue{ .bits = bits }).deinit();
        }
        return errResult(err);
    };
    var moved: usize = 0;
    for (tmpl.keys, 0..) |key, i| {
        const v: JSValue = .{ .bits = vals[i] };
        moved += 1;
        obj.objectSet(key, v) catch |err| {
            for (vals[moved..count]) |rem_bits| {
                (JSValue{ .bits = rem_bits }).deinit();
            }
            obj.deinit();
            return errResult(err);
        };
    }
    return okResult(obj);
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
    obj.objectDefine(key_ptr[0..key_len], val.retain(), desc) catch |err| {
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
    const key_slice = key_ptr[0..key_len];
    const zobj = &obj.asObject().value;
    const prev_rec = zobj.getOwnRecord(key_slice);
    const g: JSValue = .{ .bits = getter_bits };
    const s: JSValue = .{ .bits = setter_bits };
    const getter_opt: ?JSValue = if (!g.isUndefined() and !g.isNull()) g.retain() else null;
    const setter_opt: ?JSValue = if (!s.isUndefined() and !s.isNull()) s.retain() else null;
    zobj.defineAccessor(key_slice, getter_opt, setter_opt, JSValue.UNDEFINED) catch |err| {
        if (getter_opt) |gv| gv.deinit();
        if (setter_opt) |sv| sv.deinit();
        return errCode(err);
    };
    if (prev_rec) |old| {
        if (!old.isAccessor()) {
            old.value.deinit();
        } else {
            if (getter_opt != null) {
                if (old.getter) |og| og.deinit();
            }
            if (setter_opt != null) {
                if (old.setter) |os| os.deinit();
            }
        }
    }
    if (zobj.getOwnRecordMut(key_slice)) |prop| {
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

fn newExternal(
    rt: *abi_rt.RtHandle,
    ptr: ?*anyopaque,
    type_tag: u64,
    fin: ?abi_rt.ExternalFinalizer,
    fin_ctx: ?*anyopaque,
) callconv(.c) abi_rt.CallResult {
    const it = interpFromRt(rt);
    const obj = it.ordinaryObject() catch |err| return errResult(err);
    const zobj = &obj.asObject().value;
    const ext = zobj.allocator.create(@import("zobject").NativeExternal) catch |err| {
        obj.deinit();
        return errResult(err);
    };
    ext.* = .{
        .ptr = ptr,
        .type_tag = type_tag,
        .fin = fin,
        .fin_ctx = fin_ctx,
    };
    zobj.native_external = ext;
    return okResult(obj);
}

fn getExternal(val_bits: abi_rt.JsBits, expected_tag: u64) callconv(.c) ?*anyopaque {
    const val: JSValue = .{ .bits = val_bits };
    if (!val.isObject()) return null;
    const ext = val.asObject().value.native_external orelse return null;
    if (ext.type_tag != expected_tag) return null;
    return ext.ptr;
}

fn hostFastFnTrampoline(
    ctx_ptr: *anyopaque,
    _: std.mem.Allocator,
    this_value: JSValue,
    args: []const JSValue,
) anyerror!JSValue {
    const fc: *Interpreter.HostFastFnCtx = @ptrCast(@alignCast(ctx_ptr));
    const it = fc.interp;
    if (fc.flags.no_gc) it.no_gc_depth += 1;
    if (fc.flags.no_reenter_js) it.no_reenter_js_depth += 1;
    defer {
        if (fc.flags.no_reenter_js) it.no_reenter_js_depth -= 1;
        if (fc.flags.no_gc) it.no_gc_depth -= 1;
    }
    var dummy: [1]abi_rt.JsBits = .{0};
    const args_ptr: [*]const abi_rt.JsBits = if (args.len > 0) @ptrCast(args.ptr) else &dummy;
    const res = fc.func(@ptrCast(it), fc.user_ctx, this_value.bits, args_ptr, @intCast(args.len));
    if (res.err_code != @backingInt(abi_rt.ErrCode.ok)) {
        return switch (@as(abi_rt.ErrCode, @fromBackingInt(res.err_code))) {
            .js_throw => error.JsThrow,
            .out_of_memory => error.OutOfMemory,
            .not_implemented => error.NotImplemented,
            .stack_overflow => error.StackOverflow,
            else => error.UnsupportedOpcode,
        };
    }
    return .{ .bits = res.val };
}

fn newFastFn(
    rt: *abi_rt.RtHandle,
    name_ptr: [*]const u8,
    name_len: usize,
    arity: u16,
    func: abi_rt.NativeFastFn,
    user_ctx: ?*anyopaque,
    flags: abi_rt.NativeFastFlags,
) callconv(.c) abi_rt.CallResult {
    const it = interpFromRt(rt);
    const fc = it.gc_allocator.create(Interpreter.HostFastFnCtx) catch |err| return errResult(err);
    fc.* = .{
        .interp = it,
        .func = func,
        .user_ctx = user_ctx,
        .flags = flags,
    };
    it.host_fast_fns.append(it.gc_allocator, fc) catch |err| {
        it.gc_allocator.destroy(fc);
        return errResult(err);
    };
    const fn_val = it.gcNewFunction(.{
        .call = hostFastFnTrampoline,
        .ctx = @ptrCast(fc),
        .arity = arity,
        .name = name_ptr[0..name_len],
    }) catch |err| return errResult(err);
    return okResult(fn_val);
}

pub export fn zrt_inspect_fast_fn(callee_bits: abi_rt.JsBits, out: *abi_rt.ZrtFastFnInfo) callconv(.c) u8 {
    const val: JSValue = .{ .bits = callee_bits };
    if (!val.isFunction()) return 0;
    const callable = &val.asFunction().value;
    if (callable.call != hostFastFnTrampoline) return 0;
    const fc: *const Interpreter.HostFastFnCtx = @ptrCast(@alignCast(callable.ctx));
    out.* = .{
        .func = fc.func,
        .user_ctx = fc.user_ctx,
        .flags = fc.flags,
    };
    return 1;
}

pub export fn zrt_fast_fn_guard_enter(rt: *abi_rt.RtHandle, flags: abi_rt.NativeFastFlags) callconv(.c) void {
    const it = interpFromRt(rt);
    if (flags.no_gc) it.no_gc_depth += 1;
    if (flags.no_reenter_js) it.no_reenter_js_depth += 1;
}

pub export fn zrt_fast_fn_guard_leave(rt: *abi_rt.RtHandle, flags: abi_rt.NativeFastFlags) callconv(.c) void {
    const it = interpFromRt(rt);
    if (flags.no_reenter_js) it.no_reenter_js_depth -= 1;
    if (flags.no_gc) it.no_gc_depth -= 1;
}

fn callFn(
    rt: *abi_rt.RtHandle,
    callee_bits: abi_rt.JsBits,
    this_bits: abi_rt.JsBits,
    args_ptr: ?[*]const abi_rt.JsBits,
    argc: usize,
) callconv(.c) abi_rt.CallResult {
    const it = interpFromRt(rt);
    it.assertNotInNoGc();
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
    it.assertNotInNoGc();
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

fn enqueueMicrotask(rt: *abi_rt.RtHandle, callback_bits: abi_rt.JsBits, arg_bits: abi_rt.JsBits) callconv(.c) u32 {
    const it = interpFromRt(rt);
    const cb: JSValue = .{ .bits = callback_bits };
    const arg: JSValue = .{ .bits = arg_bits };
    const h = cb.retain();
    const a = arg.retain();
    it.pending_jobs.append(it.gc_allocator, .{
        .handler = h,
        .argument = a,
        .rejected = false,
        .derived = null,
    }) catch |err| {
        h.deinit();
        a.deinit();
        return errCode(err);
    };
    return @backingInt(abi_rt.ErrCode.ok);
}

fn postLoopTask(rt: *abi_rt.RtHandle, task: abi_rt.LoopTaskFn, user_ctx: ?*anyopaque) callconv(.c) u32 {
    const it = interpFromRt(rt);
    it.host_loop_mutex.lock();
    defer it.host_loop_mutex.unlock();
    it.host_loop_tasks.append(it.gc_allocator, .{
        .task = task,
        .user_ctx = user_ctx,
    }) catch |err| return errCode(err);
    return @backingInt(abi_rt.ErrCode.ok);
}

/// Registers a synthetic native module namespace object under `spec_ptr[0..spec_len]`.
fn registerNativeModule(rt: *abi_rt.RtHandle, spec_ptr: [*]const u8, spec_len: usize, ns_bits: abi_rt.JsBits) callconv(.c) u32 {
    const it = interpFromRt(rt);
    const ns_obj: JSValue = .{ .bits = ns_bits };
    if (!ns_obj.isObject()) return @backingInt(abi_rt.ErrCode.invalid_argument);
    const spec = spec_ptr[0..spec_len];
    const gop = it.native_modules.getOrPut(it.gc_allocator, spec) catch |err| return errCode(err);
    if (gop.found_existing) {
        const old = gop.value_ptr.*;
        gop.value_ptr.* = ns_obj.retain();
        old.deinit();
    } else {
        const owned_key = it.gc_allocator.dupe(u8, spec) catch |err| {
            _ = it.native_modules.remove(spec);
            return errCode(err);
        };
        gop.key_ptr.* = owned_key;
        gop.value_ptr.* = ns_obj.retain();
    }
    return @backingInt(abi_rt.ErrCode.ok);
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
    .new_external_string_utf8 = newExternalStringUtf8,
};

pub export fn zrt_host_api() callconv(.c) *const abi_rt.ZIntHostApi {
    return &g_host_api;
}
