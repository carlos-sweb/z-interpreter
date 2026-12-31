//! Register VM for the initial arithmetic, branch, and bare-call subset.

const std = @import("std");
const Allocator = std.mem.Allocator;
const zvalue = @import("zvalue");
const zstring = @import("zstring");
const JSValue = zvalue.JSValue;
const codeblock = @import("codeblock.zig");
const abi_rt = @import("abi_rt");
const abi_jit = @import("abi_jit");

pub export fn jitCompactFilledHoleyArray(arr_ptr: *anyopaque) callconv(.c) void {
    const arr: *zvalue.ZArray(JSValue) = @ptrCast(@alignCast(arr_ptr));
    maybeCompactFilledHoleyArray(arr);
}

pub export fn jitCalleeFnPtr(bits: u64) callconv(.c) ?*const anyopaque {
    const v: JSValue = .{ .bits = bits };
    if (!v.isFunction()) return null;
    return @ptrCast(v.asFunction().value.call);
}

pub export fn jitCheckPromotedObj(obj_bits: u64, max_slot: u32, slots_ptr: [*]const u32, slot_count: u32) callconv(.c) u8 {
    const v: JSValue = .{ .bits = obj_bits };
    if (!v.isObject()) return 0;
    const zobj = &v.asObject().value;
    if (zobj.isDictionaryMode() or zobj.cached_len != 0 or max_slot >= zobj.prop_count) return 0;
    const slots = zobj.fastSlotsConstSlice();
    for (0..slot_count) |p| {
        const s = slots_ptr[p];
        if (s >= slots.len or !slots[s].isNumber()) return 0;
    }
    return 1;
}

pub export fn jitClassifyTypedArray(bits: u64) callconv(.c) u8 {
    const v: JSValue = .{ .bits = bits };
    if (!v.isTypedArray()) return 0;
    const ta = &v.asTypedArray().value;
    if (!ta.owner.isArrayBuffer()) return 0;
    const ab = &ta.owner.asArrayBuffer().value;
    if (ab.isDetached() or !ab.isFixedLength() or ta.is_length_tracking) return 0;
    if (ta.len > 0x7FFF_F000) return 0;
    return switch (ta.kind) {
        .f64 => 1,
        .i32 => 2,
        .u8 => 3,
        else => 0,
    };
}

pub export fn jitCheckHoistedArray(bits: u64, is_written: u8) callconv(.c) u8 {
    const v: JSValue = .{ .bits = bits };
    if (!v.isArray()) return 0;
    const box = v.asArray();
    const arr = &box.value;
    if (is_written != 0 and @hasField(@TypeOf(arr.*), "is_frozen") and arr.is_frozen) return 0;
    if (arr.items.items.len > 0x7FFF_F000) return 0;
    if (arr.holey != null) maybeCompactFilledHoleyArray(arr);
    if (arr.holey) |h| {
        if (h.sparse != null or h.has_element_descriptors or !h.length_writable) return 0;
        return 2; // holey
    }
    return 1; // dense
}

pub export fn jitResolveInlinedMethod(
    obj_bits: u64,
    prop_ptr: [*]const u8,
    prop_len: usize,
    expected_callee_bits: u64,
    out: *abi_jit.JitInlinedMethodInfo,
) callconv(.c) u8 {
    const v: JSValue = .{ .bits = obj_bits };
    if (!v.isObject()) return 0;
    const box = v.asObject();
    const ZObj = zvalue.ZObject(JSValue);
    if (box.value.isDictionaryMode() or box.value.cached_len != 0 or box.value.shape_id == 0 or (box.value.shape_id & ZObj.DICT_SHAPE_BIT_CONST) != 0) return 0;
    const prop_name = prop_ptr[0..prop_len];
    if (box.value.findFastSlot(prop_name)) |slot_idx| {
        const slot_val = box.value.getSlotValue(slot_idx);
        if (slot_val.bits == expected_callee_bits) {
            out.* = .{
                .receiver_shape_id = box.value.shape_id,
                .is_proto = 0,
                .own_slot_idx = @intCast(slot_idx),
                .own_slot_byte_off = @as(u64, @intCast(slot_idx)) * ZObj.SLOT_STRIDE,
            };
            return 1;
        }
    } else if (box.value.getPrototype()) |proto| {
        if (!proto.isDictionaryMode() and proto.cached_len == 0 and proto.shape_id != 0 and (proto.shape_id & ZObj.DICT_SHAPE_BIT_CONST) == 0) {
            if (proto.findFastSlot(prop_name)) |slot_idx| {
                const slot_ptr = proto.getSlotConstPtr(slot_idx);
                if (slot_ptr.bits == expected_callee_bits) {
                    out.* = .{
                        .receiver_shape_id = box.value.shape_id,
                        .is_proto = 1,
                        .proto_ptr = @intFromPtr(proto),
                        .proto_shape_id = proto.shape_id,
                        .proto_slot_idx = @intCast(slot_idx),
                        .proto_slot_byte_off = @as(u64, @intCast(slot_idx)) * ZObj.SLOT_STRIDE,
                        .proto_slot_addr = @intFromPtr(slot_ptr),
                    };
                    return 1;
                }
            }
        }
    }
    return 0;
}

pub export fn jitCheckMathIntrinsic(
    ctx: *codeblock.OsrContext,
    prop_ptr: [*]const u8,
    prop_len: usize,
    expected_bits: u64,
) callconv(.c) u64 {
    const frame: *CallFrame = @ptrCast(@alignCast(ctx.frame_ptr));
    const env = frame.closure_env orelse return 1;
    const prop_name = prop_ptr[0..prop_len];
    var lr: abi_rt.ZrtEnvLookupResult = .{};
    abi_rt.zrt_env_lookup(env, "Math", 4, &lr);
    if (lr.kind != @backingInt(abi_rt.ZrtEnvLookupKind.found)) return 1;
    const math_val: JSValue = .{ .bits = lr.val };
    if (!math_val.isObject()) return 1;
    const rec = math_val.asObject().value.getOwnRecord(prop_name) orelse return 1;
    if (rec.isAccessor()) return 1;
    return if (rec.value.bits == expected_bits) 0 else 1;
}

pub export fn jitResolveGlobalSlot(
    env_ptr: ?*anyopaque,
    name_ptr: [*]const u8,
    name_len: usize,
    slot: *codeblock.JitGlobalSlot,
) callconv(.c) u8 {
    const env: *abi_rt.EnvHandle = @ptrCast(@alignCast(env_ptr orelse return 1));
    var gs: abi_rt.ZrtGlobalSlot = .{};
    if (abi_rt.zrt_env_resolve_binding(env, name_ptr, name_len, &gs) != 0) return 1;
    slot.* = .{
        .env = env_ptr,
        .value_ptr = @ptrCast(gs.value_ptr),
        .struct_version = gs.struct_version,
        .is_mutable = gs.is_mutable,
    };
    return 0;
}

pub export fn jitGetPropInlinedOsr(
    ctx: *codeblock.OsrContext,
    obj_bits: u64,
    key_ptr: [*]const u8,
    key_len: usize,
    ic: *codeblock.OsrPropIC,
    out_val: *u64,
) callconv(.c) u8 {
    const ZObj = zvalue.ZObject(JSValue);
    const key = key_ptr[0..key_len];
    const obj: JSValue = .{ .bits = obj_bits };
    if (obj.isObject()) {
        const box = obj.asObject();
        if (@intFromPtr(box) != ctx.global_obj_box_ptr) {
            if (box.value.cached_len > 0) box.value.syncPartialRecycle();
            if (box.value.findFastSlot(key)) |slot_idx| {
                const v = box.value.getSlotValue(slot_idx);
                if (!v.isNumber()) return 1;
                if ((box.value.shape_id & ZObj.DICT_SHAPE_BIT_CONST) == 0) {
                    ic.* = .{
                        .shape_id = box.value.shape_id,
                        .slot_idx = @intCast(slot_idx),
                        .slot_byte_off = @as(u64, @intCast(slot_idx)) * ZObj.SLOT_STRIDE,
                    };
                }
                out_val.* = v.bits;
                return 0;
            }
            if (box.value.getOwnRecord(key)) |rec| {
                if (rec.isAccessor() or !rec.value.isNumber()) return 1;
                out_val.* = rec.value.bits;
                return 0;
            }
            var cur = box.value.getPrototype();
            while (cur) |p| : (cur = p.getPrototype()) {
                if (p.getOwnRecord(key)) |rec| {
                    if (rec.isAccessor()) return 1;
                    if (!rec.value.isNumber()) return 1;
                    out_val.* = rec.value.bits;
                    return 0;
                }
            }
        }
    } else if (obj.isArray()) {
        if (std.mem.eql(u8, key, "length")) {
            const box = obj.asArray();
            if (box.value.holey != null) return 1;
            out_val.* = JSValue.fromNumber(@floatFromInt(box.value.items.items.len)).bits;
            return 0;
        }
    } else if (obj.isString()) {
        if (std.mem.eql(u8, key, "length")) {
            const box = obj.asString();
            out_val.* = JSValue.fromNumber(@floatFromInt(box.value.length())).bits;
            return 0;
        }
    }
    return 1;
}

extern fn zrt_fill_jit_layout(out: *abi_jit.JitLayoutTable) callconv(.c) void;
extern fn zjit_init(layout: *const abi_jit.JitLayoutTable, helpers: *const abi_jit.JitHelperTable) callconv(.c) void;

threadlocal var tl_jit_initialized: bool = false;

pub inline fn ensureJitInitialized() void {
    if (tl_jit_initialized) return;
    var layout: abi_jit.JitLayoutTable = .{};
    var helpers: abi_jit.JitHelperTable = .{};
    zrt_fill_jit_layout(&layout);
    zvm_fill_jit_helpers(&helpers);
    zjit_init(&layout, &helpers);
    tl_jit_initialized = true;
}

fn zIntAllocFromAllocator(alloc_ptr: *const Allocator) @import("abi_value").ZIntAlloc {
    const S = struct {
        fn allocFn(ctx: ?*anyopaque, len: usize, log2_align: u8) callconv(.c) ?[*]u8 {
            const a: *const Allocator = @ptrCast(@alignCast(ctx.?));
            const align_enum: std.mem.Alignment = @fromBackingInt(@intCast(log2_align));
            return a.rawAlloc(len, align_enum, @returnAddress());
        }
        fn freeFn(ctx: ?*anyopaque, ptr: [*]u8, len: usize, log2_align: u8) callconv(.c) void {
            const a: *const Allocator = @ptrCast(@alignCast(ctx.?));
            const align_enum: std.mem.Alignment = @fromBackingInt(@intCast(log2_align));
            a.rawFree(ptr[0..len], align_enum, @returnAddress());
        }
    };
    return .{
        .ctx = @ptrCast(@constCast(alloc_ptr)),
        .alloc = S.allocFn,
        .free = S.freeFn,
    };
}

fn buildJitView(allocator: Allocator, cb: *const codeblock.CodeBlock, depth: u8) !abi_jit.JitCodeBlockView {
    var consts_ptr: ?[*]const abi_jit.JitConstantView = null;
    if (cb.constants.len > 0) {
        const dst = try allocator.alloc(abi_jit.JitConstantView, cb.constants.len);
        for (cb.constants, 0..) |c, i| {
            dst[i] = switch (c) {
                .number => |n| .{ .kind = .number, .num_val = n },
                .boolean => |b| .{ .kind = .boolean, .bool_val = b },
                .string => |s| .{ .kind = .string, .ptr = s.ptr, .len = s.len },
                .property_key => |s| .{ .kind = .property_key, .ptr = s.ptr, .len = s.len },
                else => .{ .kind = .other },
            };
        }
        consts_ptr = dst.ptr;
    }

    var cs_ptr: ?[*]const abi_jit.JitCallSiteView = null;
    if (cb.call_target_cache.len > 0) {
        const dst = try allocator.alloc(abi_jit.JitCallSiteView, cb.call_target_cache.len);
        for (cb.call_target_cache, 0..) |*cs, i| {
            var tb_view: ?*const abi_jit.JitCodeBlockView = null;
            if (depth < 2) {
                if (cs.target_block) |tb| {
                    const v = try allocator.create(abi_jit.JitCodeBlockView);
                    v.* = try buildJitView(allocator, tb, depth + 1);
                    tb_view = v;
                }
            }
            dst[i] = .{
                .raw_cs = cs,
                .callee_bits = if (cs.callee) |cal| cal.bits else 0,
                .target_block = tb_view,
                .target_raw_block = if (cs.target_block) |tb| tb else null,
                .global_name_ptr = if (cs.global_name) |gn| gn.ptr else null,
                .global_name_len = if (cs.global_name) |gn| gn.len else 0,
                .global_version = cs.global_version,
                .arg_count = cs.arg_count,
                .this_reg = cs.this_reg orelse 0,
                .has_this_reg = cs.this_reg != null,
                .has_callee = cs.callee != null,
                .is_function_callee = if (cs.callee) |cal| cal.isFunction() else false,
            };
        }
        cs_ptr = dst.ptr;
    }

    return .{
        .raw_block = cb,
        .ops_ptr = @ptrCast(cb.ops.ptr),
        .ops_len = cb.ops.len,
        .consts_ptr = consts_ptr,
        .consts_len = cb.constants.len,
        .call_sites_ptr = cs_ptr,
        .call_sites_len = cb.call_target_cache.len,
        .name_ptr = if (cb.name) |n| n.ptr else null,
        .name_len = if (cb.name) |n| n.len else 0,
        .register_count = cb.register_count,
        .param_count = cb.param_count,
        .local_count = cb.local_count,
        .capture_count = cb.capture_count,
        .is_async = cb.flags.is_async,
        .is_generator = cb.flags.is_generator,
        .needs_arguments = cb.flags.needs_arguments,
        .lexical_this = cb.flags.lexical_this,
        .has_super = cb.flags.has_super,
        .has_try = cb.flags.has_try,
        .has_exception_table = cb.exception_table.len > 0 or cb.exception_ranges.len > 0,
        .jit_failed = cb.jit_failed,
        .jit_pure_leaf = cb.jit_pure_leaf,
        .jit_fn = if (cb.jit_fn) |p| @ptrCast(p) else null,
        .jit_string_param_mask = cb.jit_string_param_mask,
    };
}

fn freeJitView(allocator: Allocator, v: *const abi_jit.JitCodeBlockView) void {
    if (v.call_sites_ptr) |csp| {
        const csc = csp[0..v.call_sites_len];
        for (csc) |s| {
            if (s.target_block) |tbv| {
                freeJitView(allocator, tbv);
                allocator.destroy(@constCast(tbv));
            }
        }
        allocator.free(@constCast(csc));
    }
    if (v.consts_ptr) |cp| {
        allocator.free(@constCast(cp[0..v.consts_len]));
    }
}

fn compileFnViaAbi(allocator: Allocator, mut_cb: *codeblock.CodeBlock) bool {
    if (mut_cb.jit_fn != null) return true;
    if (mut_cb.jit_failed) return false;
    ensureJitInitialized();
    const view = buildJitView(allocator, mut_cb, 0) catch {
        mut_cb.jit_failed = true;
        return false;
    };
    defer freeJitView(allocator, &view);
    const za = zIntAllocFromAllocator(&allocator);
    var res: abi_jit.JitCompileFnResult = .{};
    if (!abi_jit.zjit_compile_fn(&za, &view, &res)) {
        mut_cb.jit_failed = true;
        return false;
    }
    mut_cb.jit_code = res.code;
    mut_cb.jit_fn = if (res.fn_ptr) |p| @ptrCast(@alignCast(p)) else null;
    mut_cb.jit_global_slots = if (res.global_slots_ptr) |p| @as([*]codeblock.JitGlobalSlot, @ptrCast(@alignCast(p)))[0..res.global_slots_len] else null;
    mut_cb.jit_pure_leaf = res.jit_pure_leaf;
    mut_cb.jit_string_param_mask = @intCast(res.jit_string_param_mask);
    return true;
}

fn compileOsrViaAbi(
    allocator: Allocator,
    mut_cb: *codeblock.CodeBlock,
    entry: *codeblock.OsrEntry,
    start_ip: usize,
    end_ip: usize,
    prop_ic: ?*const anyopaque,
    frame_regs: ?[]const JSValue,
) bool {
    if (entry.fn_ptr != null) return true;
    if (entry.failed) return false;
    ensureJitInitialized();
    const view = buildJitView(allocator, mut_cb, 0) catch {
        entry.failed = true;
        return false;
    };
    defer freeJitView(allocator, &view);
    const za = zIntAllocFromAllocator(&allocator);
    var res: abi_jit.JitCompileOsrResult = .{};
    const fr_ptr: ?[*]const u64 = if (frame_regs) |fr| @ptrCast(fr.ptr) else null;
    const fr_len: usize = if (frame_regs) |fr| fr.len else 0;
    if (!abi_jit.zjit_compile_osr(&za, &view, start_ip, end_ip, prop_ic, fr_ptr, fr_len, &res)) {
        entry.failed = true;
        return false;
    }
    entry.header_ip = res.header_ip;
    entry.end_ip = res.end_ip;
    entry.code = res.code;
    entry.fn_ptr = if (res.fn_ptr) |p| @ptrCast(@alignCast(p)) else null;
    entry.prop_ics = if (res.prop_ics_ptr) |p| @as([*]codeblock.OsrPropIC, @ptrCast(@alignCast(p)))[0..res.prop_ics_len] else null;
    entry.global_slots = if (res.global_slots_ptr) |p| @as([*]codeblock.JitGlobalSlot, @ptrCast(@alignCast(p)))[0..res.global_slots_len] else null;
    return true;
}

/// Populates `JitHelperTable` once at startup with `callconv(.c)` VM helper
/// pointers and builtin identity pointers so `jit.o` never imports `vm.zig`
/// or `*_builtins.zig`.
pub export fn zvm_fill_jit_helpers(out: *abi_jit.JitHelperTable) callconv(.c) void {
    var bp: abi_rt.ZrtBuiltinPtrs = .{};
    abi_rt.zrt_fill_builtin_ptrs(&bp);
    out.* = .{
        .new_array = @ptrCast(&jitNewArray),
        .new_object = @ptrCast(&jitNewObject),
        .set_elem_const = @ptrCast(&jitSetElemConst),
        .get_elem_const = @ptrCast(&jitGetElemConst),
        .set_elem_holey_or_grow = @ptrCast(&jitSetElemHoleyOrGrow),
        .check_holey_array = @ptrCast(&jitCheckHoleyArray),
        .prepare_hoisted_array = @ptrCast(&jitPrepareHoistedArray),
        .prepare_hoisted_typed_array = @ptrCast(&jitPrepareHoistedTypedArray),
        .f64_to_int32 = @ptrCast(&jitF64ToInt32),
        .load_global = @ptrCast(&jitLoadGlobal),
        .check_math_sqrt = @ptrCast(&jitCheckMathSqrt),
        .check_string_char_code_at_interp = @ptrCast(&jitCheckStringCharCodeAtInterp),
        .get_string_char_code_at_guard = @ptrCast(&jitGetStringCharCodeAtGuard),
        .check_string_char_code_at_block = @ptrCast(&jitCheckStringCharCodeAtBlock),
        .check_string_char_code_at = @ptrCast(&jitCheckStringCharCodeAt),
        .string_length = @ptrCast(&jitStringLength),
        .prepare_whole_fn_string = @ptrCast(&jitPrepareWholeFnString),
        .string_char_code_at = @ptrCast(&jitStringCharCodeAt),
        .move_slot = @ptrCast(&jitMoveSlot),
        .deinit_slot = @ptrCast(&jitDeinitSlot),
        .bitwise = @ptrCast(&jitBitwise),
        .set_prop_osr = @ptrCast(&jitSetPropOsr),
        .get_prop_osr = @ptrCast(&jitGetPropOsr),
        .set_prop = @ptrCast(&jitSetProp),
        .get_prop = @ptrCast(&jitGetProp),
        .compact_filled_holey_array = @ptrCast(&jitCompactFilledHoleyArray),
        .check_math_intrinsic = @ptrCast(&jitCheckMathIntrinsic),
        .resolve_global_slot = @ptrCast(&jitResolveGlobalSlot),
        .get_prop_inlined_osr = @ptrCast(&jitGetPropInlinedOsr),
        .callee_fn_ptr = @ptrCast(&jitCalleeFnPtr),
        .check_promoted_obj = @ptrCast(&jitCheckPromotedObj),
        .classify_typed_array = @ptrCast(&jitClassifyTypedArray),
        .check_hoisted_array = @ptrCast(&jitCheckHoistedArray),
        .resolve_inlined_method = @ptrCast(&jitResolveInlinedMethod),
        .math_sqrt = bp.math_sqrt,
        .math_abs = bp.math_abs,
        .math_floor = bp.math_floor,
        .math_ceil = bp.math_ceil,
        .math_trunc = bp.math_trunc,
        .math_imul = bp.math_imul,
        .math_min = bp.math_min,
        .math_max = bp.math_max,
        .str_char_code_at = bp.str_char_code_at,
    };
}

threadlocal var tl_builtin_ptrs: abi_rt.ZrtBuiltinPtrs = .{};
threadlocal var tl_builtin_ptrs_init: bool = false;

fn getBuiltinPtrs() *const abi_rt.ZrtBuiltinPtrs {
    if (!tl_builtin_ptrs_init) {
        abi_rt.zrt_fill_builtin_ptrs(&tl_builtin_ptrs);
        tl_builtin_ptrs_init = true;
    }
    return &tl_builtin_ptrs;
}

fn errFromRtCode(code: u32) anyerror {
    return switch (@as(abi_rt.ErrCode, @fromBackingInt(code))) {
        .js_throw => error.JsThrow,
        .out_of_memory => error.OutOfMemory,
        .stack_overflow => error.StackOverflow,
        else => error.UnsupportedOpcode,
    };
}

fn evalBinaryOpRt(it: *abi_rt.RtHandle, op: abi_rt.ZrtBinOp, lhs: JSValue, rhs: JSValue) !JSValue {
    const res = abi_rt.zrt_eval_binary_op(it, op, lhs.bits, rhs.bits);
    if (res.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(res.err_code);
    return .{ .bits = res.val };
}

fn toDisplayStringRt(it: *abi_rt.RtHandle, val: JSValue) !JSValue {
    const res = abi_rt.zrt_to_display_string(it, val.bits);
    if (res.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(res.err_code);
    return .{ .bits = res.val };
}

fn throwRtErr(it: *abi_rt.RtHandle, is_ref: bool, msg: []const u8) anyerror {
    const code = abi_rt.zrt_throw_err(it, @intFromBool(is_ref), msg.ptr, msg.len);
    return errFromRtCode(code);
}

fn isPrimitiveTag(v: JSValue) bool {
    return switch (v.tag()) {
        .undefined, .null, .boolean, .number, .string, .bigint, .symbol => true,
        else => false,
    };
}

pub const MAX_FRAMES = 1024;
pub const MAX_REGISTERS = 16384;

pub const MAX_CATCH_HANDLERS = 64;

pub const CatchHandler = struct {
    frame_idx: u16,
    error_reg: u8,
    target_pc: u32,
    reg_top: u32,
};

const ObjectBox = zvalue.Rc(zvalue.ZObject(JSValue));
const ArrayBox = zvalue.Rc(zvalue.ZArray(JSValue));

threadlocal var obj_pool: [32]*ObjectBox = undefined;
threadlocal var obj_pool_len: usize = 0;
threadlocal var tl_has_host_destroy_hook: bool = false;
threadlocal var tl_object_proto_ptr: ?*const anyopaque = null;
threadlocal var arr_pool: [32]*ArrayBox = undefined;
threadlocal var arr_pool_len: usize = 0;

pub const CallFrame = struct {
    block: *const codeblock.CodeBlock,
    closure_env: ?*abi_rt.EnvHandle,
    interp: ?*abi_rt.RtHandle = null,
    this_value: JSValue,
    new_target: JSValue = JSValue.UNDEFINED,
    args_ptr: ?[*]const JSValue = null,
    args_count: u16 = 0,
    pc: u32,
    reg_base: u32,
    env_depth: u8 = 0,
    return_reg: u8,
    has_rc: bool = false,
    saved_strict: bool = false,
    owns_this: bool = false,
};

const SavedRealm = struct {
    realm: ?*anyopaque = null,
    active: bool = false,
};

inline fn restoreFrameState(frame: *const CallFrame, saved_realm: SavedRealm) void {
    if (frame.interp) |it| {
        abi_rt.zrt_set_strict_mode(it, @intFromBool(frame.saved_strict));
        if (saved_realm.active) {
            abi_rt.zrt_restore_realm(it, saved_realm.realm);
        }
    }
}

const TDZ_THIS_BITS: abi_rt.JsBits = 0xFFF9_0000_0000_00FF;

fn resolveLexicalThis(env: ?*abi_rt.EnvHandle) JSValue {
    const bits = abi_rt.zrt_env_resolve_this(env);
    if (bits == TDZ_THIS_BITS) return JSValue.UNDEFINED;
    return .{ .bits = bits };
}

const PropIC = struct {
    block: ?*const codeblock.CodeBlock = null,
    key_ptr: [*]const u8 = undefined,
    interned_key_ptr: ?[*]const u8 = null,
    pc: u32 = 0,
    shape_id: u32 = 0,
    next_shape: u32 = 0,
    cached_shape_id: u32 = 0,
    slot_idx: u32 = 0,
};

inline fn needsDeinit(v: JSValue) bool {
    return v.needsDeinit();
}

inline fn setRegPrimitive(registers: []JSValue, index: u8, val: JSValue) !void {
    if (index >= registers.len) return error.InvalidRegister;
    const slot = &registers[index];
    if (needsDeinit(slot.*)) deinitSlot(slot);
    slot.* = val;
}

inline fn gcTrackIfInterp(frame: *const CallFrame, v: JSValue) void {
    if (v.isString() or v.isSymbol() or v.isBigInt()) return;
    if (frame.interp) |itp| {
        _ = abi_rt.zrt_gc_track(itp, v.bits);
    }
}

inline fn setRegValue(frame: *CallFrame, registers: []JSValue, index: u8, val: JSValue) !void {
    if (index >= registers.len) {
        val.deinit();
        return error.InvalidRegister;
    }
    const slot = &registers[index];
    if (needsDeinit(slot.*)) deinitSlot(slot);
    slot.* = val;
    if (needsDeinit(val)) frame.has_rc = true;
}

const setRegTracked = setRegValue;

pub const BytecodeTarget = struct {
    block: *const codeblock.CodeBlock,
    closure_env: ?*abi_rt.EnvHandle,
    interp: ?*abi_rt.RtHandle = null,
};

pub fn getBytecodeTarget(callee: JSValue) ?BytecodeTarget {
    var info: abi_rt.ZrtClosureInfo = .{};
    if (abi_rt.zrt_inspect_closure(callee.bits, &info) == 0) return null;
    return .{
        .block = @ptrCast(@alignCast(info.block_ptr.?)),
        .closure_env = info.closure_env,
        .interp = info.rt,
    };
}

fn calleeMatches(cached: JSValue, current: JSValue) bool {
    if (!cached.isFunction() or !current.isFunction()) return false;
    return cached.asFunction() == current.asFunction() or (cached.asFunction().value.ctx == current.asFunction().value.ctx and cached.asFunction().value.call == current.asFunction().value.call);
}

inline fn deinitSlot(v: *JSValue) void {
    const val = v.*;
    if (!val.needsDeinit()) return;
    if (val.isObject()) {
        const box = val.asObject();
        if (box._count > 1) {
            box._count -= 1;
            v.* = JSValue.UNDEFINED;
            return;
        }
    } else if (val.isArray()) {
        const box = val.asArray();
        if (box._count > 1) {
            box._count -= 1;
            v.* = JSValue.UNDEFINED;
            return;
        }
    }
    deinitSlotSlow(v);
}

noinline fn deinitSlotSlow(v: *JSValue) void {
    @branchHint(.cold);
    if (!v.needsDeinit()) return;
    if (v.isObject()) {
        const box = v.asObject();
        if (!tl_has_host_destroy_hook and box._count == 1 and obj_pool_len < 32 and box.value.canPoolReuse() and @as(?*const anyopaque, box.value.getPrototype()) == tl_object_proto_ptr) {
            if (box.value.cached_len > 0) box.value.syncPartialRecycle();
            const can_preserve = box.value.canPreserveShape();
            const slots = box.value.fastSlotsSlice();
            for (slots) |*slot_val| {
                if (slot_val.needsDeinit()) slot_val.deinit();
                slot_val.* = JSValue.UNDEFINED;
            }
            if (can_preserve) {
                box.value.recyclePreserveShape();
            } else {
                box.value.clearRetainingCapacity();
            }
            obj_pool[obj_pool_len] = box;
            obj_pool_len += 1;
            v.* = JSValue.UNDEFINED;
            return;
        }
        v.deinit();
        v.* = JSValue.UNDEFINED;
    } else if (v.isArray()) {
        const box = v.asArray();
        if (box._count == 1 and arr_pool_len < 32 and box.value.holey == null and box.value.items.capacity <= 32) {
            for (box.value.items.items) |*el| {
                if (el.needsDeinit()) el.deinit();
            }
            box.value.items.items.len = 0;
            arr_pool[arr_pool_len] = box;
            arr_pool_len += 1;
            v.* = JSValue.UNDEFINED;
            return;
        }
        v.deinit();
        v.* = JSValue.UNDEFINED;
    } else {
        v.deinit();
        v.* = JSValue.UNDEFINED;
    }
}

fn callFallback(frame: *CallFrame, allocator: Allocator, callee: JSValue, this_value: JSValue, args_slice: []const JSValue) !JSValue {
    if (!callee.isFunction()) {
        if (frame.interp) |it| {
            if (callee.isProxy()) {
                var inline_args: [4]JSValue = undefined;
                const is_heap = args_slice.len > inline_args.len;
                const call_args = if (is_heap)
                    try allocator.alloc(JSValue, args_slice.len)
                else
                    inline_args[0..args_slice.len];
                defer {
                    for (call_args) |arg| arg.deinit();
                    if (is_heap) allocator.free(call_args);
                }
                for (call_args, args_slice) |*dest, src| dest.* = src.retain();
                const cr = abi_rt.zrt_call_value(it, callee.bits, this_value.bits, @ptrCast(call_args.ptr), call_args.len, 1);
                if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(cr.err_code);
                return .{ .bits = cr.val };
            }
            if (abi_rt.zrt_is_function_prototype(it, callee.bits) != 0) return JSValue.UNDEFINED;
            var mbuf: [96]u8 = undefined;
            const msg = std.fmt.bufPrint(&mbuf, "{s} is not a function", .{callee.typeOf()}) catch "Value is not a function";
            return throwRtErr(it, false, msg);
        }
        return error.UnsupportedOpcode;
    }
    var inline_args: [4]JSValue = undefined;
    const is_heap = args_slice.len > inline_args.len;
    const call_args = if (is_heap)
        try allocator.alloc(JSValue, args_slice.len)
    else
        inline_args[0..args_slice.len];
    defer {
        for (call_args) |arg| arg.deinit();
        if (is_heap) allocator.free(call_args);
    }
    for (call_args, args_slice) |*dest, src| dest.* = src.retain();
    if (frame.interp) |it| {
        const cr = abi_rt.zrt_call_value(it, callee.bits, this_value.bits, @ptrCast(call_args.ptr), call_args.len, 0);
        if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(cr.err_code);
        return .{ .bits = cr.val };
    }
    return try callee.asFunction().value.call(callee.asFunction().value.ctx, allocator, this_value, call_args);
}

fn constantKey(block: *const codeblock.CodeBlock, index: u8) ![]const u8 {
    if (index >= block.constants.len) return error.InvalidConstant;
    return switch (block.constants[index]) {
        .string, .property_key => |s| s,
        else => return error.InvalidConstant,
    };
}

fn keyToString(allocator: Allocator, key_val: JSValue, buf: *[32]u8) ![]const u8 {
    _ = allocator;
    if (key_val.isString()) {
        return key_val.asString().value.slice();
    } else if (key_val.isNumber()) {
        const n = key_val.asNumber();
        if (std.math.isNan(n) or std.math.isInf(n)) return error.UnsupportedOpcode;
        const idx: i64 = @intFromFloat(n);
        if (@as(f64, @floatFromInt(idx)) == n) {
            return std.fmt.bufPrint(buf, "{d}", .{idx}) catch return error.UnsupportedOpcode;
        } else {
            return std.fmt.bufPrint(buf, "{d}", .{n}) catch return error.UnsupportedOpcode;
        }
    }
    return error.UnsupportedOpcode;
}

fn isCanonicalArrayIndexKey(key: []const u8) bool {
    if (key.len == 0) return false;
    if (key.len > 1 and key[0] == '0') return false;
    for (key) |ch| {
        if (ch < '0' or ch > '9') return false;
    }
    return true;
}

fn getPropRt(it: *abi_rt.RtHandle, obj: JSValue, key: []const u8) !JSValue {
    const cr = abi_rt.zrt_get_prop_key(it, obj.bits, key.ptr, key.len);
    if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(cr.err_code);
    return .{ .bits = cr.val };
}

fn setPropRt(it: *abi_rt.RtHandle, obj: JSValue, key: []const u8, val: JSValue) !void {
    const ec = abi_rt.zrt_set_prop_key(it, obj.bits, key.ptr, key.len, val.bits);
    if (ec != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(ec);
}

fn getProp(frame: *CallFrame, allocator: Allocator, obj: JSValue, key: []const u8) !JSValue {
    if (frame.interp) |it| {
        if (abi_rt.zrt_is_any_global_object(it, obj.bits) != 0) {
            return getPropRt(it, obj, key);
        }
    }
    if (obj.isObject()) {
        const box = obj.asObject();
        if (box.value.getOwnRecord(key)) |rec| {
            if (rec.isAccessor()) {
                if (frame.interp) |it| return getPropRt(it, obj, key);
                return error.UnsupportedOpcode;
            }
            return rec.value.retain();
        }
        var current = box.value.getPrototype();
        while (current) |p| : (current = p.getPrototype()) {
            if (p.getOwnRecord(key)) |rec| {
                if (rec.isAccessor()) {
                    if (frame.interp) |it| return getPropRt(it, obj, key);
                    return error.UnsupportedOpcode;
                }
                return rec.value.retain();
            }
        }
        if (frame.interp) |it| return getPropRt(it, obj, key);
        return JSValue.UNDEFINED;
    } else if (obj.isArray()) {
        const box = obj.asArray();
        const has_props = if (frame.interp) |it| abi_rt.zrt_has_array_props(it, @intFromPtr(box)) != 0 else false;
        if (std.mem.eql(u8, key, "length")) {
            if (has_props) {
                if (frame.interp) |it| return getPropRt(it, obj, key);
            }
            return JSValue.fromNumber(@floatFromInt(box.value.length()));
        }
        if (box.value.holey == null and !has_props and isCanonicalArrayIndexKey(key)) {
            const idx = std.fmt.parseInt(usize, key, 10) catch return if (frame.interp) |it| getPropRt(it, obj, key) else JSValue.UNDEFINED;
            if (idx < box.value.items.items.len) return box.value.items.items[idx].retain();
        }
        if (frame.interp) |it| return getPropRt(it, obj, key);
        const idx = std.fmt.parseInt(usize, key, 10) catch return JSValue.UNDEFINED;
        if (idx >= box.value.length()) return JSValue.UNDEFINED;
        return box.value.get(idx).retain();
    } else if (obj.isString()) {
        const box = obj.asString();
        if (std.mem.eql(u8, key, "length")) {
            return JSValue.fromNumber(@floatFromInt(box.value.length()));
        }
        if (frame.interp) |it| {
            const sproto_val: JSValue = .{ .bits = abi_rt.zrt_string_proto_obj(it) };
            if (sproto_val.isObject()) {
                const sproto = &sproto_val.asObject().value;
                if (sproto.getOwnRecord(key)) |rec| {
                    if (!rec.isAccessor()) return rec.value.retain();
                }
            }
            return getPropRt(it, obj, key);
        }
        const idx = std.fmt.parseInt(usize, key, 10) catch return JSValue.UNDEFINED;
        const str_slice = box.value.slice();
        if (idx >= str_slice.len) return JSValue.UNDEFINED;
        return try JSValue.newString(allocator, str_slice[idx .. idx + 1]);
    } else if (frame.interp) |it| {
        return getPropRt(it, obj, key);
    }
    return error.UnsupportedOpcode;
}

fn setProp(frame: *CallFrame, allocator: Allocator, obj: JSValue, key: []const u8, val: JSValue) !void {
    _ = allocator;
    if (frame.interp) |it| {
        if (std.mem.eql(u8, key, "__proto__")) {
            return setPropRt(it, obj, key, val);
        }
        if (abi_rt.zrt_is_any_global_object(it, obj.bits) != 0) {
            return setPropRt(it, obj, key, val);
        }
    }
    if (obj.isObject()) {
        const box = obj.asObject();
        const is_strict = if (frame.interp) |it| abi_rt.zrt_get_strict_mode(it) != 0 else false;
        if (box.value.getOwnRecord(key)) |rec| {
            if (rec.isAccessor() or (is_strict and !rec.descriptor.writable)) {
                if (frame.interp) |it| return setPropRt(it, obj, key, val);
                return error.UnsupportedOpcode;
            }
        } else {
            if (box.value.getPrototype() == null) {
                if (frame.interp) |it| return setPropRt(it, obj, key, val);
            }
            var current = box.value.getPrototype();
            while (current) |p| : (current = p.getPrototype()) {
                if (p.getOwnRecord(key)) |rec| {
                    if (rec.isAccessor() or !rec.descriptor.writable) {
                        if (frame.interp) |it| return setPropRt(it, obj, key, val);
                        return error.UnsupportedOpcode;
                    }
                    break;
                }
            }
            if (!box.value.is_extensible or box.value.is_frozen) {
                if (frame.interp) |it| return setPropRt(it, obj, key, val);
                return error.UnsupportedOpcode;
            }
        }
        const old = box.value.getOwn(key);
        const retained = val.retain();
        box.value.set(key, retained) catch |err| {
            retained.deinit();
            switch (err) {
                error.ObjectIsFrozen, error.ObjectNotExtensible, error.PropertyNotWritable => {
                    if (frame.interp) |it| return setPropRt(it, obj, key, val);
                    return err;
                },
                else => return err,
            }
        };
        if (old) |o| o.deinit();
    } else if (obj.isArray()) {
        if (frame.interp) |it| {
            return setPropRt(it, obj, key, val);
        }
        return error.UnsupportedOpcode;
    } else if (frame.interp) |it| {
        return setPropRt(it, obj, key, val);
    } else return error.UnsupportedOpcode;
}

pub fn maybeCompactFilledHoleyArray(arr: *zvalue.ZArray(JSValue)) void {
    const h = arr.holey orelse return;
    if (h.sparse != null or h.has_element_descriptors or !h.length_writable) return;
    const len = arr.items.items.len;
    if (len < h.logical_length) return;
    if (h.is_holey) {
        const full_words = len >> 6;
        const mask_words = h.hole_mask.items;
        if (mask_words.len < full_words) return;
        for (mask_words[0..full_words]) |w| {
            if (w != 0) return;
        }
        const rem_bits: u6 = @intCast(len & 63);
        if (rem_bits != 0) {
            if (full_words >= mask_words.len) return;
            const rem_mask = (@as(u64, 1) << rem_bits) - 1;
            if ((mask_words[full_words] & rem_mask) != 0) return;
        }
    }
    h.deinit(arr.allocator);
    arr.allocator.destroy(h);
    arr.holey = null;
}

noinline fn getElem(frame: *CallFrame, allocator: Allocator, obj: JSValue, key_val: JSValue) !JSValue {
    if (obj.isNull() or obj.isUndefined()) {
        if (frame.interp) |it| {
            return throwRtErr(it, false, if (obj.isNull()) "Cannot read properties of null" else "Cannot read properties of undefined");
        }
        return error.UnsupportedOpcode;
    }
    if (obj.isArray() and key_val.isNumber()) {
        const box = obj.asArray();
        const has_props = if (frame.interp) |it| abi_rt.zrt_has_array_props(it, @intFromPtr(box)) != 0 else false;
        if (!has_props) {
            const arr = &box.value;
            const n = key_val.asNumber();
            if (n >= 0 and !std.math.isNan(n) and !std.math.isInf(n) and n <= 4294967294.0) {
                const idx: usize = @intFromFloat(n);
                if (@as(f64, @floatFromInt(idx)) == n) {
                    if (arr.holey == null) {
                        if (idx < arr.items.items.len) return arr.items.items[idx].retain();
                        const has_proto_props = if (frame.interp) |it| blk: {
                            const aproto: JSValue = .{ .bits = abi_rt.zrt_array_proto_obj(it) };
                            break :blk aproto.isObject() and aproto.asObject().value.size() > 0;
                        } else false;
                        if (!has_proto_props) return JSValue.UNDEFINED;
                    } else if (arr.holey) |h| {
                        if (h.sparse == null and !h.has_element_descriptors and idx < arr.items.items.len and !arr.isHole(idx)) {
                            return arr.items.items[idx].retain();
                        }
                    }
                }
            }
        }
    } else if (obj.isString() and key_val.isNumber()) {
        const box = obj.asString();
        const n = key_val.asNumber();
        if (n >= 0 and !std.math.isNan(n) and !std.math.isInf(n)) {
            const idx: usize = @intFromFloat(n);
            if (@as(f64, @floatFromInt(idx)) == n) {
                const clen = box.value.length();
                const str_slice = box.value.slice();
                if (idx < clen and clen == str_slice.len and str_slice[idx] < 0x80) {
                    const s = try JSValue.newString(allocator, str_slice[idx .. idx + 1]);
                    if (frame.interp) |it| {
                        const ec = abi_rt.zrt_gc_track(it, s.bits);
                        if (ec != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(ec);
                    }
                    return s;
                }
            }
        }
    }
    var buf: [32]u8 = undefined;
    if (keyToString(allocator, key_val, &buf)) |key| {
        return getProp(frame, allocator, obj, key) catch |err| {
            if (frame.interp) |it| {
                return getPropRt(it, obj, key);
            }
            return err;
        };
    } else |_| {
        if (frame.interp) |it| {
            const cr = abi_rt.zrt_get_elem_slow(it, obj.bits, key_val.bits);
            if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(cr.err_code);
            return .{ .bits = cr.val };
        }
        return error.UnsupportedOpcode;
    }
}

noinline fn setElem(frame: *CallFrame, allocator: Allocator, obj: JSValue, key_val: JSValue, val: JSValue) !void {
    if (obj.isNull() or obj.isUndefined()) {
        if (frame.interp) |it| {
            return throwRtErr(it, false, if (obj.isNull()) "Cannot set properties of null" else "Cannot set properties of undefined");
        }
        return error.UnsupportedOpcode;
    }
    if (obj.isArray() and key_val.isNumber()) {
        const arr = &obj.asArray().value;
        const frozen = if (@hasField(@TypeOf(arr.*), "is_frozen")) arr.is_frozen else false;
        const is_strict = if (frame.interp) |it| abi_rt.zrt_get_strict_mode(it) != 0 else false;
        const has_props = if (frame.interp) |it| abi_rt.zrt_has_array_props(it, @intFromPtr(obj.asArray())) != 0 else false;
        const has_proto = if (frame.interp) |it| abi_rt.zrt_has_proto_refs(it, @intFromPtr(obj.asArray())) != 0 else false;
        if (is_strict and frozen) {
            if (frame.interp) |it| {
                var buf: [32]u8 = undefined;
                const key = try std.fmt.bufPrint(&buf, "{d}", .{key_val.asNumber()});
                return setPropRt(it, obj, key, val);
            }
        }
        if (!frozen and !has_props and !has_proto) {
            const n = key_val.asNumber();
            if (n >= 0 and !std.math.isNan(n) and !std.math.isInf(n) and n <= 4294967294.0) {
                const idx: usize = @intFromFloat(n);
                if (@as(f64, @floatFromInt(idx)) == n) {
                    if (arr.holey == null) {
                        if (idx < arr.items.items.len) {
                            const old = arr.items.items[idx];
                            arr.items.items[idx] = if (needsDeinit(val)) val.retain() else val;
                            if (needsDeinit(old)) old.deinit();
                            return;
                        } else if (idx == arr.items.items.len) {
                            try arr.items.append(arr.allocator, if (needsDeinit(val)) val.retain() else val);
                            return;
                        }
                    } else if (arr.holey) |h| {
                        if (h.sparse == null and !h.has_element_descriptors and h.length_writable) {
                            if (idx < arr.items.items.len) {
                                const was_hole = arr.isHole(idx);
                                const old = arr.items.items[idx];
                                const retained = if (needsDeinit(val)) val.retain() else val;
                                try arr.set(idx, retained);
                                if (!was_hole and needsDeinit(old)) old.deinit();
                                maybeCompactFilledHoleyArray(arr);
                                return;
                            } else if (idx == arr.items.items.len) {
                                const retained = if (needsDeinit(val)) val.retain() else val;
                                errdefer if (needsDeinit(retained)) retained.deinit();
                                try arr.set(idx, retained);
                                maybeCompactFilledHoleyArray(arr);
                                return;
                            }
                        }
                    }
                }
            }
        }
    }
    var buf: [32]u8 = undefined;
    if (keyToString(allocator, key_val, &buf)) |key| {
        if (frame.interp) |it| {
            return setPropRt(it, obj, key, val);
        }
        try setProp(frame, allocator, obj, key, val);
        return;
    } else |_| {
        if (frame.interp) |it| {
            const ec = abi_rt.zrt_set_elem_slow(it, obj.bits, key_val.bits, val.bits);
            if (ec != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(ec);
            return;
        }
        return error.UnsupportedOpcode;
    }
}

/// Executes a CodeBlock without consulting the AST. The caller owns the
/// returned value. Every register owns its value for the duration of the
/// call, including values copied from arguments and locals.
noinline fn deinitFrameRegs(slots: []JSValue) void {
    @branchHint(.cold);
    for (slots) |*slot| {
        if (needsDeinit(slot.*)) deinitSlot(slot);
    }
}

noinline fn loadConstSlow(allocator: Allocator, frame: *CallFrame, frame_regs: []JSValue, op: codeblock.Op) !void {
    @branchHint(.cold);
    const v = try constantValue(allocator, frame.block, op.b);
    errdefer v.deinit();
    if (frame.interp) |itp| {
        const ec = abi_rt.zrt_gc_track(itp, v.bits);
        if (ec != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(ec);
    }
    try setRegValue(frame, frame_regs, op.a, v);
}

noinline fn newObjectSlow(allocator: Allocator, frame: *CallFrame, frame_regs: []JSValue, op: codeblock.Op) !void {
    @branchHint(.cold);
    const obj: JSValue = if (frame.interp) |itp| blk: {
        const cr = abi_rt.zrt_ordinary_object(itp);
        if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(cr.err_code);
        break :blk .{ .bits = cr.val };
    } else try JSValue.newObject(allocator);
    try setRegValue(frame, frame_regs, op.a, obj);
}

noinline fn newArraySlow(allocator: Allocator, frame: *CallFrame, frame_regs: []JSValue, op: codeblock.Op) !void {
    @branchHint(.cold);
    const arr: JSValue = if (frame.interp) |itp| blk: {
        const cr = abi_rt.zrt_gc_new_array(itp);
        if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(cr.err_code);
        break :blk .{ .bits = cr.val };
    } else try JSValue.newArray(allocator);
    const cap = @max(@as(usize, op.b), 4);
    try arr.asArray().value.reserve(cap);
    try setRegValue(frame, frame_regs, op.a, arr);
}

noinline fn getPropSlow(allocator: Allocator, frame: *CallFrame, frame_regs: []JSValue, op: codeblock.Op, op_pc: u32, obj: JSValue, key: []const u8, ic: *PropIC) !void {
    @branchHint(.cold);
    const ZObj = zvalue.ZObject(JSValue);
    const is_global = if (frame.interp) |it| abi_rt.zrt_is_any_global_object(it, obj.bits) != 0 else false;
    if (obj.isObject() and !is_global) {
        const box = obj.asObject();
        if (box.value.cached_len > 0) box.value.syncPartialRecycle();
        if (box.value.findFastSlot(key)) |slot_idx| {
            const val = box.value.getSlotValue(slot_idx);
            if ((box.value.shape_id & ZObj.DICT_SHAPE_BIT_CONST) == 0) {
                ic.* = .{
                    .block = frame.block,
                    .pc = op_pc,
                    .shape_id = box.value.shape_id,
                    .slot_idx = @intCast(slot_idx),
                    .key_ptr = key.ptr,
                };
            }
            if (!needsDeinit(val)) {
                try setRegPrimitive(frame_regs, op.a, val);
            } else {
                try setRegValue(frame, frame_regs, op.a, val.retain());
            }
            return;
        }
    }
    const result = try getProp(frame, allocator, obj, key);
    if (!needsDeinit(result)) {
        try setRegPrimitive(frame_regs, op.a, result);
    } else {
        try setRegValue(frame, frame_regs, op.a, result);
    }
}

noinline fn setPropSlow(allocator: Allocator, frame: *CallFrame, op: codeblock.Op, op_pc: u32, obj: JSValue, key: []const u8, val: JSValue, ic: *PropIC) !void {
    @branchHint(.cold);
    const ZObj = zvalue.ZObject(JSValue);
    if (std.mem.eql(u8, key, "__proto__")) {
        if (frame.interp) |it| return setPropRt(it, obj, key, val);
    }
    const is_global = if (frame.interp) |it| abi_rt.zrt_is_any_global_object(it, obj.bits) != 0 else false;
    if (obj.isObject() and !is_global) {
        const box = obj.asObject();
        if (ic.block == frame.block and ic.pc == op_pc and ic.shape_id == box.value.shape_id and ic.key_ptr == key.ptr) {
            if (ic.next_shape != 0) {
                if (ic.interned_key_ptr) |ik_ptr| {
                    const prev_cached_shape = box.value.cached_shape_id;
                    const was_recycled_hit = prev_cached_shape != 0 and ic.slot_idx == box.value.prop_count and ic.slot_idx < box.value.cached_len;
                    const interned = ik_ptr[0..key.len];
                    const val_to_store = if (needsDeinit(val)) val.retain() else val;
                    if (box.value.putBorrowedTransition(interned, val_to_store, ic.slot_idx, ic.next_shape) catch false) {
                        if (was_recycled_hit) {
                            ic.cached_shape_id = prev_cached_shape;
                            @constCast(frame.block.ops)[op_pc].opcode = .set_prop_transition;
                        } else if (op.opcode == .set_prop_transition) {
                            @constCast(frame.block.ops)[op_pc].opcode = .set_prop;
                        }
                        return;
                    } else if (needsDeinit(val)) {
                        val_to_store.deinit();
                    }
                }
            }
        }
        if (op.opcode == .set_prop_transition) {
            @constCast(frame.block.ops)[op_pc].opcode = .set_prop;
        }
        if (box.value.cached_len > 0) box.value.syncPartialRecycle();
        if (frame.interp) |itp| {
            const oproto_val: JSValue = .{ .bits = abi_rt.zrt_object_proto_obj(itp) };
            const proto_is_obj_proto = if (box.value.prototype) |p| (oproto_val.isObject() and p == &oproto_val.asObject().value) else false;
            if (!box.value.hasOwnProperty(key)) {
                if (box.value.prototype == null) {
                    return setPropRt(itp, obj, key, val);
                }
                var has_proto_setter_or_non_writable = false;
                if (!proto_is_obj_proto) {
                    var current = box.value.getPrototype();
                    while (current) |p| : (current = p.getPrototype()) {
                        if (p.getOwnRecord(key)) |rec| {
                            if (rec.isAccessor() or !rec.descriptor.writable) {
                                has_proto_setter_or_non_writable = true;
                            }
                            break;
                        }
                    }
                }
                if (has_proto_setter_or_non_writable or !box.value.is_extensible or box.value.is_frozen) {
                    return setPropRt(itp, obj, key, val);
                }
                if (proto_is_obj_proto and box.value.isFastMode() and box.value.prop_count < ZObj.MAX_FAST_SLOTS) {
                    const prev_shape = box.value.shape_id;
                    const prev_count = box.value.prop_count;
                    const interned = if (ic.block == frame.block and ic.pc == op_pc and ic.key_ptr == key.ptr and ic.interned_key_ptr != null)
                        ic.interned_key_ptr.?[0..key.len]
                    else blk_ik: {
                        var sv: abi_rt.SliceView = .{};
                        const ec = abi_rt.zrt_intern_prop_key(itp, key.ptr, key.len, &sv);
                        if (ec != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(ec);
                        break :blk_ik sv.ptr.?[0..sv.len];
                    };
                    const val_to_store = if (needsDeinit(val)) val.retain() else val;
                    box.value.setBorrowedKey(interned, val_to_store) catch |err| switch (err) {
                        error.ObjectIsFrozen, error.ObjectNotExtensible, error.PropertyNotWritable => {
                            if (needsDeinit(val)) val_to_store.deinit();
                            return setPropRt(itp, obj, key, val);
                        },
                        else => {
                            if (needsDeinit(val)) val_to_store.deinit();
                            return err;
                        },
                    };
                    if ((box.value.shape_id & ZObj.DICT_SHAPE_BIT_CONST) == 0) {
                        ic.* = .{
                            .block = frame.block,
                            .pc = op_pc,
                            .shape_id = prev_shape,
                            .next_shape = box.value.shape_id,
                            .cached_shape_id = 0,
                            .slot_idx = @intCast(prev_count),
                            .key_ptr = key.ptr,
                            .interned_key_ptr = interned.ptr,
                        };
                    }
                    return;
                }
            }
        }
        try setProp(frame, allocator, obj, key, val);
        if (box.value.findFastSlot(key)) |slot_idx| {
            if (box.value.isFastSlotWritable(slot_idx) and (box.value.shape_id & (ZObj.DICT_SHAPE_BIT_CONST | ZObj.NON_WRITABLE_SHAPE_BIT_CONST)) == 0) {
                ic.* = .{
                    .block = frame.block,
                    .pc = op_pc,
                    .shape_id = box.value.shape_id,
                    .next_shape = 0,
                    .cached_shape_id = 0,
                    .slot_idx = @intCast(slot_idx),
                    .key_ptr = key.ptr,
                };
            }
        }
    } else {
        if (op.opcode == .set_prop_transition) {
            @constCast(frame.block.ops)[op_pc].opcode = .set_prop;
        }
        try setProp(frame, allocator, obj, key, val);
    }
}

noinline fn getElemConstSlow(allocator: Allocator, frame: *CallFrame, frame_regs: []JSValue, op: codeblock.Op, obj: JSValue) !void {
    @branchHint(.cold);
    const key_val = try constantValue(allocator, frame.block, op.c);
    defer key_val.deinit();
    const result = try getElem(frame, allocator, obj, key_val);
    if (!needsDeinit(result)) {
        try setRegPrimitive(frame_regs, op.a, result);
    } else {
        try setRegValue(frame, frame_regs, op.a, result);
    }
}

noinline fn setElemConstSlow(frame: *CallFrame, allocator: Allocator, obj: JSValue, idx: usize, val: JSValue) !void {
    @branchHint(.cold);
    if (frame.interp) |it| {
        var buf: [32]u8 = undefined;
        const key = try std.fmt.bufPrint(&buf, "{d}", .{idx});
        return setPropRt(it, obj, key, val);
    }
    if (obj.isArray()) {
        const arr = &obj.asArray().value;
        const frozen = if (@hasField(@TypeOf(arr.*), "is_frozen")) arr.is_frozen else false;
        const is_strict = if (frame.interp) |it| abi_rt.zrt_get_strict_mode(it) != 0 else false;
        if (is_strict and frozen) {
            if (frame.interp) |it| {
                var buf: [32]u8 = undefined;
                const key = try std.fmt.bufPrint(&buf, "{d}", .{idx});
                return setPropRt(it, obj, key, val);
            }
        }
        const val_to_store = if (needsDeinit(val)) val.retain() else val;
        const cur = arr.length();
        if (idx < cur) {
            const old = arr.toSliceMut()[idx];
            arr.toSliceMut()[idx] = val_to_store;
            if (needsDeinit(old)) old.deinit();
        } else {
            while (arr.length() < idx) {
                _ = try arr.push(JSValue.UNDEFINED);
            }
            _ = try arr.push(val_to_store);
        }
    } else {
        var buf: [32]u8 = undefined;
        const key = try std.fmt.bufPrint(&buf, "{d}", .{idx});
        try setProp(frame, allocator, obj, key, val);
    }
}

noinline fn resolveCallCache(cache: *codeblock.CallSiteCache, callee: JSValue) void {
    @branchHint(.cold);
    if (cache.callee) |old| {
        var v = old;
        v.deinit();
    }
    cache.callee = callee.retain();
    if (getBytecodeTarget(callee)) |target| {
        cache.target_block = target.block;
        cache.closure_env = target.closure_env;
        cache.interp = target.interp;
    } else {
        cache.target_block = null;
        cache.closure_env = null;
        cache.interp = null;
    }
}

noinline fn resolveCallGlobalCache(frame: *CallFrame, cache: *codeblock.CallSiteCache, env: *abi_rt.EnvHandle, gname: []const u8) !void {
    @branchHint(.cold);
    var lr: abi_rt.ZrtEnvLookupResult = .{};
    abi_rt.zrt_env_lookup(env, gname.ptr, gname.len, &lr);
    switch (@as(abi_rt.ZrtEnvLookupKind, @fromBackingInt(lr.kind))) {
        .tdz => {
            if (frame.interp) |it| {
                var mbuf: [128]u8 = undefined;
                const msg = std.fmt.bufPrint(&mbuf, "Cannot access '{s}' before initialization", .{gname}) catch "Cannot access variable before initialization";
                return throwRtErr(it, true, msg);
            }
            return error.UnsupportedOpcode;
        },
        .found => {
            const callee: JSValue = .{ .bits = lr.val };
            if (cache.callee) |old| {
                var v = old;
                v.deinit();
            }
            cache.callee = callee.retain();
            cache.global_version = if (lr.is_indirect != 0) 0 else global_version;
            if (getBytecodeTarget(callee)) |target| {
                cache.target_block = target.block;
                cache.closure_env = target.closure_env;
                cache.interp = target.interp;
            } else {
                cache.target_block = null;
                cache.closure_env = null;
                cache.interp = null;
            }
        },
        .not_found => {
            if (frame.interp) |it| {
                var mbuf: [128]u8 = undefined;
                const msg = std.fmt.bufPrint(&mbuf, "{s} is not defined", .{gname}) catch "Variable is not defined";
                return throwRtErr(it, true, msg);
            }
            return error.UnsupportedOpcode;
        },
    }
}

inline fn isPurePrimitiveVal(v: JSValue) bool {
    return v.isNumber() or v.isString() or v.isBool() or v.isUndefined() or v.isNull();
}

noinline fn callNativeFallback(allocator: Allocator, frame: *CallFrame, frame_regs: []JSValue, op_a: u8, callee: JSValue, this_value: JSValue, args_slice: []const JSValue) !void {
    @branchHint(.cold);
    if (frame.interp) |it| {
        if (callee.isFunction()) {
            var info: abi_rt.ZrtFastFnInfo = undefined;
            if (abi_rt.zrt_inspect_fast_fn(callee.bits, &info) != 0) {
                abi_rt.zrt_fast_fn_guard_enter(it, info.flags);
                defer abi_rt.zrt_fast_fn_guard_leave(it, info.flags);
                var dummy: [1]abi_rt.JsBits = .{0};
                const args_ptr: [*]const abi_rt.JsBits = if (args_slice.len > 0) @ptrCast(args_slice.ptr) else &dummy;
                const cr = info.func(it, info.user_ctx, this_value.bits, args_ptr, @intCast(args_slice.len));
                if (info.flags.mutates_env) clearGlobalCache();
                if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(cr.err_code);
                try setRegValue(frame, frame_regs, op_a, .{ .bits = cr.val });
                return;
            }
        }
    }
    if (callee.isFunction() and isPurePrimitiveVal(this_value)) {
        const fn_val = &callee.asFunction().value;
        const call_ptr = fn_val.call;
        const call_any: ?*const anyopaque = @ptrCast(call_ptr);
        const bp = getBuiltinPtrs();
        if (call_any == bp.str_char_code_at or
            call_any == bp.str_code_point_at or
            call_any == bp.str_from_char_code or
            call_any == bp.math_sqrt)
        {
            var all_prim = true;
            for (args_slice) |a| {
                if (!isPurePrimitiveVal(a)) {
                    all_prim = false;
                    break;
                }
            }
            if (all_prim) {
                const result = try call_ptr(fn_val.ctx, allocator, this_value, args_slice);
                try setRegValue(frame, frame_regs, op_a, result);
                return;
            }
        }
    }
    defer clearGlobalCache();
    const result = try callFallback(frame, allocator, callee, this_value, args_slice);
    try setRegValue(frame, frame_regs, op_a, result);
}

noinline fn makeClosureOp(frame: *CallFrame, frame_regs: []JSValue, op: codeblock.Op) !void {
    @branchHint(.cold);
    const vm_interp = frame.interp orelse return error.UnsupportedOpcode;
    const env = frame.closure_env orelse return error.UnsupportedOpcode;
    if (op.b >= frame.block.constants.len) return error.InvalidConstant;
    const fnode = switch (frame.block.constants[op.b]) {
        .function_node => |fn_node| fn_node orelse return error.InvalidConstant,
        else => return error.InvalidConstant,
    };
    const cr = abi_rt.zrt_make_closure(vm_interp, env, fnode);
    if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(cr.err_code);
    if (op.c > 0) {
        const name_idx: usize = op.c - 1;
        if (name_idx < frame.block.constants.len) {
            const name_slice: ?[]const u8 = switch (frame.block.constants[name_idx]) {
                .property_key => |k| k,
                .string => |s| s,
                else => null,
            };
            if (name_slice) |n| abi_rt.zrt_set_fn_name(vm_interp, cr.val, n.ptr, n.len);
        }
    }
    try setRegTracked(frame, frame_regs, op.a, .{ .bits = cr.val });
}

noinline fn iterInitOp(allocator: Allocator, frame: *CallFrame, frame_regs: []JSValue, op: codeblock.Op) !void {
    @branchHint(.cold);
    const iterable = try getRegister(frame_regs, op.b);
    if (frame.interp) |it| {
        const cr = if (op.c == 1)
            abi_rt.zrt_async_iter_init(it, iterable.bits)
        else
            abi_rt.zrt_iter_init(it, iterable.bits);
        if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(cr.err_code);
        try setRegTracked(frame, frame_regs, op.a, .{ .bits = cr.val });
        return;
    }
    if (!iterable.isArray() and !iterable.isString()) return error.UnsupportedOpcode;
    const it = try JSValue.newArray(allocator);
    _ = try it.asArray().value.push(iterable.retain());
    _ = try it.asArray().value.push(JSValue.fromNumber(0));
    try setRegTracked(frame, frame_regs, op.a, it);
}

noinline fn iterNextOp(allocator: Allocator, frame: *CallFrame, frame_regs: []JSValue, op: codeblock.Op) !void {
    @branchHint(.cold);
    const it_val = try getRegister(frame_regs, op.c);
    if (frame.interp) |it| {
        var done_flag: u8 = 0;
        const cr = abi_rt.zrt_iter_next(it, it_val.bits, &done_flag);
        if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(cr.err_code);
        try setRegTracked(frame, frame_regs, op.a, .{ .bits = cr.val });
        try setRegister(frame_regs, op.b, JSValue.fromBool(done_flag != 0));
        return;
    }
    if (!it_val.isArray() or it_val.asArray().value.length() < 2) return error.UnsupportedOpcode;
    const target = it_val.asArray().value.get(0);
    const idx_val = it_val.asArray().value.get(1);
    if (!idx_val.isNumber()) return error.UnsupportedOpcode;
    const idx: usize = @intFromFloat(idx_val.asNumber());
    if (target.isArray()) {
        if (idx < target.asArray().value.length()) {
            const val = target.asArray().value.get(idx).retain();
            it_val.asArray().value.toSliceMut()[1] = JSValue.fromNumber(@floatFromInt(idx + 1));
            try setRegTracked(frame, frame_regs, op.a, val);
            try setRegister(frame_regs, op.b, JSValue.fromBool(false));
        } else {
            try setRegister(frame_regs, op.a, JSValue.UNDEFINED);
            try setRegister(frame_regs, op.b, JSValue.fromBool(true));
        }
    } else if (target.isString()) {
        const str_slice = target.asString().value.slice();
        if (idx < str_slice.len) {
            const ch = try JSValue.newString(allocator, str_slice[idx .. idx + 1]);
            it_val.asArray().value.toSliceMut()[1] = JSValue.fromNumber(@floatFromInt(idx + 1));
            try setRegTracked(frame, frame_regs, op.a, ch);
            try setRegister(frame_regs, op.b, JSValue.fromBool(false));
        } else {
            try setRegister(frame_regs, op.a, JSValue.UNDEFINED);
            try setRegister(frame_regs, op.b, JSValue.fromBool(true));
        }
    } else return error.UnsupportedOpcode;
}

fn findExceptionRange(ranges: []const codeblock.ExceptionRange, pc: u32) ?codeblock.ExceptionRange {
    var best: ?codeblock.ExceptionRange = null;
    var best_span: u32 = std.math.maxInt(u32);
    for (ranges) |r| {
        if (r.start_pc <= pc and pc < r.end_pc) {
            const span = r.end_pc - r.start_pc;
            if (span < best_span) {
                best_span = span;
                best = r;
            }
        }
    }
    return best;
}

fn hasActiveExceptionHandler(frames: []const CallFrame, catch_top: usize) bool {
    if (catch_top > 0) return true;
    var fi = frames.len;
    while (fi > 0) {
        fi -= 1;
        const lookup_pc: u32 = if (fi + 1 < frames.len) frames[fi].pc -| 1 else frames[fi].pc;
        if (findExceptionRange(frames[fi].block.exception_ranges, lookup_pc) != null) return true;
    }
    return false;
}

noinline fn handleJsThrow(
    frames: []CallFrame,
    saved_realms: []SavedRealm,
    frame_count: *usize,
    registers: []JSValue,
    reg_top: *usize,
    catch_stack: []CatchHandler,
    catch_top: *usize,
    thrown: JSValue,
) !*CallFrame {
    const legacy_frame_idx: ?usize = if (catch_top.* > 0) @as(usize, catch_stack[catch_top.* - 1].frame_idx) else null;

    var fi = frame_count.*;
    while (fi > 0) {
        fi -= 1;
        if (legacy_frame_idx) |lf| {
            if (lf > fi) break;
        }
        const f = &frames[fi];
        const lookup_pc: u32 = if (fi + 1 < frame_count.*) f.pc -| 1 else f.pc;
        if (findExceptionRange(f.block.exception_ranges, lookup_pc)) |range| {
            while (frame_count.* > fi + 1) {
                const cur_frame = &frames[frame_count.* - 1];
                for (registers[cur_frame.reg_base..reg_top.*]) |*r| deinitSlot(r);
                if (cur_frame.owns_this) {
                    cur_frame.this_value.deinit();
                    cur_frame.owns_this = false;
                }
                reg_top.* = cur_frame.reg_base;
                frame_count.* -= 1;
            }
            const cur_frame = &frames[fi];
            restoreFrameState(cur_frame, saved_realms[fi]);
            const target_reg_top = cur_frame.reg_base + cur_frame.block.register_count;
            if (reg_top.* > target_reg_top) {
                for (registers[target_reg_top..reg_top.*]) |*r| deinitSlot(r);
                reg_top.* = target_reg_top;
            }
            if (cur_frame.env_depth > range.env_depth) {
                while (cur_frame.env_depth > range.env_depth) {
                    if (cur_frame.closure_env) |ce| cur_frame.closure_env = abi_rt.zrt_pop_env(ce) orelse ce;
                    cur_frame.env_depth -= 1;
                }
                clearGlobalCache();
            }
            cur_frame.pc = range.handler_pc;
            const hregs = registers[cur_frame.reg_base .. cur_frame.reg_base + cur_frame.block.register_count];
            if (range.target_reg < cur_frame.block.register_count) {
                try setRegTracked(cur_frame, hregs, @intCast(range.target_reg), thrown);
            } else {
                thrown.deinit();
            }
            return cur_frame;
        }
    }

    if (catch_top.* > 0) {
        catch_top.* -= 1;
        const handler = catch_stack[catch_top.*];
        const target_frame_idx = @as(usize, handler.frame_idx);
        while (frame_count.* > target_frame_idx + 1) {
            const cur_frame = &frames[frame_count.* - 1];
            for (registers[cur_frame.reg_base..reg_top.*]) |*r| deinitSlot(r);
            if (cur_frame.owns_this) {
                cur_frame.this_value.deinit();
                cur_frame.owns_this = false;
            }
            reg_top.* = cur_frame.reg_base;
            frame_count.* -= 1;
        }
        const cur_frame = &frames[target_frame_idx];
        restoreFrameState(cur_frame, saved_realms[target_frame_idx]);
        for (registers[handler.reg_top..reg_top.*]) |*r| deinitSlot(r);
        reg_top.* = handler.reg_top;
        cur_frame.pc = handler.target_pc;
        const hregs = registers[cur_frame.reg_base .. cur_frame.reg_base + cur_frame.block.register_count];
        try setRegTracked(cur_frame, hregs, handler.error_reg, thrown);
        return cur_frame;
    }
    const interp_opt = if (frame_count.* > 0) frames[0].interp else null;
    for (registers[0..reg_top.*]) |*r| deinitSlot(r);
    reg_top.* = 0;
    frame_count.* = 0;
    if (interp_opt) |it| {
        abi_rt.zrt_set_pending_exception(it, thrown.bits);
    } else {
        thrown.deinit();
    }
    return error.JsThrow;
}

noinline fn throwValueOp(
    frames: []CallFrame,
    saved_realms: []SavedRealm,
    frame_count: *usize,
    registers: []JSValue,
    reg_top: *usize,
    catch_stack: []CatchHandler,
    catch_top: *usize,
    frame_regs: []JSValue,
    op: codeblock.Op,
) !*CallFrame {
    @branchHint(.cold);
    if (op.b >= 1 and op.b <= 5) {
        if (frame_count.* > 0) {
            if (frames[frame_count.* - 1].interp) |it| {
                const err_kind: u8 = switch (op.b) {
                    2 => 1,
                    3, 4, 5 => 3,
                    else => 0,
                };
                var msg_buf: [256]u8 = undefined;
                const msg: []const u8 = switch (op.b) {
                    2 => blk: {
                        if (op.a < frame_regs.len and frame_regs[op.a].isString()) {
                            const vname = frame_regs[op.a].asString().value.slice();
                            break :blk std.fmt.bufPrint(&msg_buf, "Cannot access '{s}' before initialization", .{vname}) catch "Cannot access parameter before initialization";
                        }
                        break :blk "Cannot access parameter before initialization";
                    },
                    3 => "Delete of an unqualified identifier in strict mode.",
                    4 => blk: {
                        if (op.a < frame_regs.len and frame_regs[op.a].isString()) {
                            const pname = frame_regs[op.a].asString().value.slice();
                            break :blk std.fmt.bufPrint(&msg_buf, "Private fields can not be deleted: {s}", .{pname}) catch "Private fields can not be deleted";
                        }
                        break :blk "Private fields can not be deleted";
                    },
                    5 => blk: {
                        if (op.a < frame_regs.len and frame_regs[op.a].isString()) {
                            break :blk frame_regs[op.a].asString().value.slice();
                        }
                        break :blk "SyntaxError";
                    },
                    else => "Assignment to constant variable.",
                };
                _ = abi_rt.zrt_throw_err(it, err_kind, msg.ptr, msg.len);
                var thrown_bits: abi_rt.JsBits = 0;
                if (abi_rt.zrt_take_pending_exception(it, &thrown_bits) != 0) {
                    return handleJsThrow(frames, saved_realms, frame_count, registers, reg_top, catch_stack, catch_top, .{ .bits = thrown_bits });
                }
            }
        }
        return error.UnsupportedOpcode;
    }
    const thrown = (try getRegister(frame_regs, op.a)).retain();
    return handleJsThrow(frames, saved_realms, frame_count, registers, reg_top, catch_stack, catch_top, thrown);
}

noinline fn jcmpLocalConstSlow(allocator: Allocator, frame: *CallFrame, frame_regs: []const JSValue, constants: []const codeblock.Constant, op: codeblock.Op, kind: Comparison) !bool {
    @branchHint(.cold);
    if (op.a >= frame_regs.len) return error.InvalidRegister;
    if (op.b >= constants.len) return error.InvalidConstant;
    const left = frame_regs[op.a];
    const c = constants[op.b];
    if (left.isNumber() and c == .number) {
        const lnum = left.asNumber();
        return switch (kind) {
            .lt => lnum < c.number,
            .gt => lnum > c.number,
            .le => lnum <= c.number,
            .ge => lnum >= c.number,
            .eq => lnum == c.number,
            .ne => lnum != c.number,
        };
    } else if (left.isString() and c == .string) {
        const eq = std.mem.eql(u8, left.asString().value.slice(), c.string);
        return switch (kind) {
            .eq => eq,
            .ne => !eq,
            else => {
                if (frame.interp) |it| {
                    var rval = try constantValue(allocator, frame.block, op.b);
                    defer rval.deinit();
                    const res = try evalBinaryOpRt(it, comparisonToBinaryOp(kind), left, rval);
                    return res.isTruthy();
                }
                return error.UnsupportedOpcode;
            },
        };
    } else if (left.isBool() and c == .boolean) {
        const eq = (left.asBool() == c.boolean);
        return switch (kind) {
            .eq => eq,
            .ne => !eq,
            else => error.UnsupportedOpcode,
        };
    } else if (kind == .eq or kind == .ne) {
        if (left.isNumber() and c != .number) {
            return kind == .ne;
        } else if (left.isString() and c != .string) {
            return kind == .ne;
        } else if (left.isBool() and c != .boolean) {
            return kind == .ne;
        } else if (left.isNull() or left.isUndefined()) {
            return kind == .ne;
        } else if (frame.interp) |it| {
            var rval = try constantValue(allocator, frame.block, op.b);
            defer rval.deinit();
            const res = try evalBinaryOpRt(it, comparisonToBinaryOp(kind), left, rval);
            return res.isTruthy();
        }
        return error.UnsupportedOpcode;
    } else if (frame.interp) |it| {
        var rval = try constantValue(allocator, frame.block, op.b);
        defer rval.deinit();
        const res = try evalBinaryOpRt(it, comparisonToBinaryOp(kind), left, rval);
        return res.isTruthy();
    }
    return error.UnsupportedOpcode;
}

noinline fn setupCatchOp(
    catch_stack: []CatchHandler,
    catch_top: *usize,
    frame_count: usize,
    reg_top: usize,
    block: *const codeblock.CodeBlock,
    op: codeblock.Op,
) !void {
    @branchHint(.cold);
    if (catch_top.* >= MAX_CATCH_HANDLERS) return error.UnsupportedOpcode;
    catch_stack[catch_top.*] = .{
        .frame_idx = @intCast(frame_count - 1),
        .error_reg = op.a,
        .target_pc = @intCast(try jumpTarget(block, op)),
        .reg_top = @intCast(reg_top),
    };
    catch_top.* += 1;
}

noinline fn vmCallCleanup(registers: []JSValue, reg_top: usize, prev_obj_pool_len: usize, prev_arr_pool_len: usize) void {
    for (registers[0..reg_top]) |*register| deinitSlot(register);
    while (obj_pool_len > prev_obj_pool_len) {
        obj_pool_len -= 1;
        const b = obj_pool[obj_pool_len];
        b.value.deinit();
        b.destroy();
    }
    while (arr_pool_len > prev_arr_pool_len) {
        arr_pool_len -= 1;
        const b = arr_pool[arr_pool_len];
        b.value.deinit();
        b.destroy();
    }
}

noinline fn allocCapturedEnv(allocator: Allocator, interp_opt: ?*abi_rt.RtHandle, parent_opt: ?*abi_rt.EnvHandle, this_val_opt: ?JSValue, block: *const codeblock.CodeBlock, is_call_frame: bool) !?*abi_rt.EnvHandle {
    @branchHint(.cold);
    const itp = interp_opt orelse return parent_opt;
    const parent = parent_opt orelse return parent_opt;
    var views_buf: [16]abi_rt.SliceView = undefined;
    const is_heap = block.captured_names.len > views_buf.len;
    const views = if (is_heap) try allocator.alloc(abi_rt.SliceView, block.captured_names.len) else views_buf[0..block.captured_names.len];
    defer if (is_heap) allocator.free(views);
    for (block.captured_names, 0..) |name, i| {
        views[i] = .{ .ptr = name.ptr, .len = name.len };
    }
    var lex_buf: [16]u8 = undefined;
    const lex_heap = block.captured_is_lexical.len > lex_buf.len;
    const lex = if (lex_heap) try allocator.alloc(u8, block.captured_is_lexical.len) else lex_buf[0..block.captured_is_lexical.len];
    defer if (lex_heap) allocator.free(lex);
    for (block.captured_is_lexical, 0..) |b, i| lex[i] = @intFromBool(b);
    var out_env: ?*abi_rt.EnvHandle = null;
    const has_this_flag: u8 = if (this_val_opt == null or block.flags.is_arrow) 0 else if (is_call_frame) 2 else 1;
    const ec = abi_rt.zrt_alloc_captured_env(
        itp,
        parent,
        has_this_flag,
        if (this_val_opt) |tv| tv.bits else JSValue.UNDEFINED.bits,
        if (views.len > 0) views.ptr else null,
        if (lex.len > 0) lex.ptr else null,
        lex.len,
        views.len,
        &out_env,
    );
    if (ec != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(ec);
    return out_env;
}

fn checkSelfRecursionGuard(callee_block: *const codeblock.CodeBlock, env_opt: ?*abi_rt.EnvHandle) bool {
    for (callee_block.call_target_cache) |*cs| {
        if (cs.global_name) |gname| {
            const env = env_opt orelse return false;
            var lr: abi_rt.ZrtEnvLookupResult = .{};
            abi_rt.zrt_env_lookup(env, gname.ptr, gname.len, &lr);
            if (lr.kind != @backingInt(abi_rt.ZrtEnvLookupKind.found)) return false;
            const target = getBytecodeTarget(.{ .bits = lr.val }) orelse return false;
            if (target.block != callee_block) return false;
        }
    }
    return true;
}

noinline fn tryInvokeJitTopLevel(
    allocator: Allocator,
    mut_cb: *codeblock.CodeBlock,
    cenv: ?*abi_rt.EnvHandle,
    args: []const JSValue,
    registers: []JSValue,
) ?JSValue {
    @branchHint(.cold);
    if (mut_cb.jit_fn == null) {
        ensureJitInitialized();
        if (!compileFnViaAbi(allocator, mut_cb)) return null;
    }
    const jfn = mut_cb.jit_fn orelse return null;
    if (args.len != mut_cb.param_count) return null;
    const str_mask = mut_cb.jit_string_param_mask;
    for (args, 0..) |a, i| {
        if (needsDeinit(a)) {
            if (!a.isString() or i >= 32 or (str_mask & (@as(u32, 1) << @intCast(i))) == 0) return null;
        }
    }
    if (!checkSelfRecursionGuard(mut_cb, cenv)) return null;
    for (0..mut_cb.param_count) |i| {
        registers[i] = args[i];
    }
    const limit_idx = @min(MAX_REGISTERS, MAX_FRAMES * @as(usize, mut_cb.register_count));
    var jit_out: JSValue = JSValue.UNDEFINED;
    const jit_rt = codeblock.JitRuntimeContext{
        .global_version_ptr = &global_version,
        .env_struct_version_ptr = abi_rt.zrt_env_struct_version_ptr_global(),
    };
    const status = jfn(registers.ptr, &jit_out, registers.ptr + limit_idx, cenv, &jit_rt);
    if (str_mask != 0) {
        @memset(registers[0..mut_cb.param_count], JSValue.UNDEFINED);
    }
    if (status == 0) {
        return jit_out;
    }
    return null;
}

noinline fn tryInvokeJit(
    allocator: Allocator,
    mut_cb: *codeblock.CodeBlock,
    cenv: ?*abi_rt.EnvHandle,
    registers: []JSValue,
    callee_reg_base: usize,
    frame_count: usize,
    frame_regs: []JSValue,
    arg_start: usize,
    arg_count: usize,
    param_count: usize,
    dst_reg: u8,
    callee_has_rc: bool,
) bool {
    @branchHint(.cold);
    if (dst_reg >= frame_regs.len) return false;
    if (mut_cb.jit_fn == null) {
        ensureJitInitialized();
        if (!compileFnViaAbi(allocator, mut_cb)) return false;
    }
    const jfn = mut_cb.jit_fn orelse return false;
    if (arg_count != mut_cb.param_count or param_count != mut_cb.param_count) return false;
    if (callee_has_rc) {
        const str_mask = mut_cb.jit_string_param_mask;
        if (str_mask == 0) return false;
        for (0..param_count) |i| {
            const v = frame_regs[arg_start + i];
            if (needsDeinit(v)) {
                if (!v.isString() or i >= 32 or (str_mask & (@as(u32, 1) << @intCast(i))) == 0) return false;
            }
        }
    }
    if (!checkSelfRecursionGuard(mut_cb, cenv)) return false;
    const remaining_frames = MAX_FRAMES - frame_count;
    const limit_idx = @min(MAX_REGISTERS, callee_reg_base + remaining_frames * @as(usize, mut_cb.register_count));
    var jit_out: JSValue = JSValue.UNDEFINED;
    const jit_rt = codeblock.JitRuntimeContext{
        .global_version_ptr = &global_version,
        .env_struct_version_ptr = abi_rt.zrt_env_struct_version_ptr_global(),
    };
    if (jfn(registers.ptr + callee_reg_base, &jit_out, registers.ptr + limit_idx, cenv, &jit_rt) == 0) {
        if (callee_has_rc) {
            for (0..param_count) |i| {
                deinitSlot(&registers[callee_reg_base + i]);
            }
        }
        const slot = &frame_regs[dst_reg];
        if (needsDeinit(slot.*)) deinitSlot(slot);
        slot.* = jit_out;
        return true;
    }
    for (0..param_count) |i| {
        if (!needsDeinit(frame_regs[arg_start + i])) {
            registers[callee_reg_base + i] = frame_regs[arg_start + i];
        }
    }
    if (param_count < mut_cb.local_count) {
        @memset(registers[callee_reg_base + param_count .. callee_reg_base + mut_cb.local_count], JSValue.UNDEFINED);
    }
    if (frame_count > 64) {
        mut_cb.freeJitFnCode(allocator);
        mut_cb.jit_failed = true;
    }
    return false;
}

pub fn jitNewArray(ctx: *codeblock.OsrContext, regs: [*]JSValue, dst: u32, len_hint: u32) callconv(.c) u8 {
    const frame: *CallFrame = @ptrCast(@alignCast(ctx.frame_ptr));
    const allocator: *const Allocator = @ptrCast(@alignCast(ctx.allocator_ptr));
    const slot = &regs[dst];
    const cap = @max(@as(usize, len_hint), 4);
    if (slot.isArray()) {
        const box = slot.asArray();
        if (box._count == 1 and box.value.holey == null and box.value.items.capacity >= cap and box.value.items.capacity <= 32) {
            for (box.value.items.items) |*el| {
                if (el.needsDeinit()) el.deinit();
            }
            box.value.items.items.len = 0;
            frame.has_rc = true;
            return 0;
        }
    }
    if (needsDeinit(slot.*)) deinitSlot(slot);
    if (arr_pool_len > 0) {
        arr_pool_len -= 1;
        const box = arr_pool[arr_pool_len];
        box._count = 1;
        if (box.value.items.capacity < cap) {
            box.value.reserve(cap) catch {
                box.value.deinit();
                box.destroy();
                return 1;
            };
        }
        slot.* = JSValue.fromArray(box);
        frame.has_rc = true;
        return 0;
    }
    const arr: JSValue = (if (frame.interp) |itp| blk: {
        const cr = abi_rt.zrt_gc_new_array(itp);
        if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return 1;
        break :blk .{ .bits = cr.val };
    } else JSValue.newArray(allocator.*) catch return 1);
    arr.asArray().value.reserve(cap) catch {
        arr.deinit();
        return 1;
    };
    slot.* = arr;
    frame.has_rc = true;
    return 0;
}

pub fn jitSetElemConst(regs: [*]JSValue, arr_reg: u32, idx: u32, val_reg: u32) callconv(.c) u8 {
    const obj = regs[arr_reg];
    if (!obj.isArray()) return 1;
    const arr = &obj.asArray().value;
    if (arr.holey != null) return 1;
    const val = regs[val_reg];
    const len = arr.items.items.len;
    if (idx == len) {
        const val_to_store = if (needsDeinit(val)) val.retain() else val;
        if (len < arr.items.capacity) {
            arr.items.items.len = len + 1;
            arr.items.items.ptr[len] = val_to_store;
            return 0;
        }
        arr.items.append(arr.allocator, val_to_store) catch {
            if (needsDeinit(val_to_store)) val_to_store.deinit();
            return 1;
        };
        return 0;
    } else if (idx < len) {
        const val_to_store = if (needsDeinit(val)) val.retain() else val;
        const old = arr.items.items[idx];
        arr.items.items[idx] = val_to_store;
        if (needsDeinit(old)) old.deinit();
        return 0;
    }
    return 1;
}

pub fn jitGetElemConst(regs: [*]JSValue, dst: u32, arr_reg: u32, idx: u32) callconv(.c) u8 {
    const obj = regs[arr_reg];
    if (!obj.isArray()) return 1;
    const arr = &obj.asArray().value;
    if (arr.holey != null or idx >= arr.items.items.len) return 1;
    const elem = arr.items.items[idx];
    if (!elem.isNumber()) return 1;
    const slot = &regs[dst];
    if (needsDeinit(slot.*)) deinitSlot(slot);
    slot.* = elem;
    return 0;
}

pub fn jitCheckHoleyArray(ctx: *codeblock.OsrContext, box_addr: usize) callconv(.c) u8 {
    const frame: *CallFrame = @ptrCast(@alignCast(ctx.frame_ptr));
    const box: *ArrayBox = @ptrFromInt(box_addr);
    const arr = &box.value;
    if (@hasField(@TypeOf(arr.*), "is_frozen") and arr.is_frozen) return 1;
    if (frame.interp) |it| {
        if (abi_rt.zrt_has_array_props(it, box_addr) != 0) return 1;
    }
    if (arr.holey) |h| {
        if (h.sparse != null or h.has_element_descriptors or !h.length_writable) return 1;
    }
    return 0;
}

pub fn jitPrepareHoistedArray(ctx: *codeblock.OsrContext, box_addr: usize, flags: u64) callconv(.c) u64 {
    const require_dense = (flags & 1) != 0;
    const is_written = (flags & 2) != 0;
    const frame: *CallFrame = @ptrCast(@alignCast(ctx.frame_ptr));
    const box: *ArrayBox = @ptrFromInt(box_addr);
    const arr = &box.value;
    if (is_written and @hasField(@TypeOf(arr.*), "is_frozen") and arr.is_frozen) return 1;
    if (frame.interp) |it| {
        if (abi_rt.zrt_has_array_props(it, box_addr) != 0) return 1;
    }
    if (arr.holey != null) {
        maybeCompactFilledHoleyArray(arr);
    }
    if (arr.holey) |h| {
        if (require_dense) return 1;
        if (h.sparse != null or h.has_element_descriptors or !h.length_writable) return 1;
    }
    if (arr.items.items.len > 0x7FFF_F000) return 1;
    return 0;
}

pub noinline fn jitPrepareHoistedTypedArray(ctx: *codeblock.OsrContext, box_addr: usize, expected_kind: u64, out_slot: *[2]u64) callconv(.c) u64 {
    const frame: *CallFrame = @ptrCast(@alignCast(ctx.frame_ptr));
    const box: *zvalue.Rc(zvalue.TypedArrayBox) = @ptrFromInt(box_addr);
    const ta = &box.value;
    if (@backingInt(ta.kind) != expected_kind) return 1;
    if (!ta.owner.isArrayBuffer()) return 1;
    const ab = &ta.owner.asArrayBuffer().value;
    if (ab.isDetached() or !ab.isFixedLength() or ta.is_length_tracking) return 1;
    if (ta.len > 0x7FFF_F000) return 1;
    const elem_bytes = std.math.mul(usize, ta.len, ta.kind.elemSize()) catch return 1;
    const byte_end = std.math.add(usize, ta.byte_offset, elem_bytes) catch return 1;
    if (byte_end > ab.bytes.len) return 1;
    if (frame.interp) |it| {
        if (abi_rt.zrt_has_array_props(it, box_addr) != 0) return 1;
        if (abi_rt.zrt_has_proto_refs(it, box_addr) != 0) return 1;
    }
    out_slot[0] = @intFromPtr(ab.bytes.ptr) + ta.byte_offset;
    out_slot[1] = ta.len;
    return 0;
}

pub noinline fn jitF64ToInt32(bits: u64) callconv(.c) i32 {
    return numberToInt32(@bitCast(bits));
}

pub fn jitLoadGlobal(ctx: *codeblock.OsrContext, regs: [*]JSValue, dst: u32, name_ptr: [*]const u8, name_len: usize) callconv(.c) u64 {
    const frame: *CallFrame = @ptrCast(@alignCast(ctx.frame_ptr));
    const env = frame.closure_env orelse return 1;
    var gs: abi_rt.ZrtGlobalSlot = .{};
    if (abi_rt.zrt_env_resolve_binding(env, name_ptr, name_len, &gs) != 0) return 1;
    const v: JSValue = .{ .bits = gs.value_ptr.?.* };
    const slot = &regs[dst];
    if (!needsDeinit(v)) {
        if (needsDeinit(slot.*)) deinitSlot(slot);
        slot.* = v;
    } else {
        const retained = v.retain();
        if (needsDeinit(slot.*)) deinitSlot(slot);
        slot.* = retained;
        frame.has_rc = true;
    }
    return 0;
}

pub fn jitCheckMathSqrt(ctx: *codeblock.OsrContext, expected_bits: u64) callconv(.c) u64 {
    const frame: *CallFrame = @ptrCast(@alignCast(ctx.frame_ptr));
    const env = frame.closure_env orelse return 1;
    var lr: abi_rt.ZrtEnvLookupResult = .{};
    abi_rt.zrt_env_lookup(env, "Math", 4, &lr);
    if (lr.kind != @backingInt(abi_rt.ZrtEnvLookupKind.found)) return 1;
    const math_val: JSValue = .{ .bits = lr.val };
    if (!math_val.isObject()) return 1;
    const rec = math_val.asObject().value.getOwnRecord("sqrt") orelse return 1;
    if (rec.isAccessor()) return 1;
    return if (rec.value.bits == expected_bits) 0 else 1;
}

threadlocal var tl_sproto_box: ?*ObjectBox = null;
threadlocal var tl_sproto_shape_id: u32 = 0;
threadlocal var tl_sproto_charcodeat_slot: u32 = 0;

pub noinline fn jitCheckStringCharCodeAtInterp(interp_ptr: ?*anyopaque) callconv(.c) u64 {
    const it: *const abi_rt.RtHandle = @ptrCast(@alignCast(interp_ptr orelse return 1));
    const sproto_val: JSValue = .{ .bits = abi_rt.zrt_string_proto_obj(it) };
    if (!sproto_val.isObject()) return 1;
    const box = sproto_val.asObject();
    const sproto = &box.value;
    const cca_ptr = getBuiltinPtrs().str_char_code_at;
    if (!sproto.isDictionaryMode() and tl_sproto_box == box and sproto.shape_id == tl_sproto_shape_id and tl_sproto_charcodeat_slot < sproto.prop_count) {
        const val = sproto.getSlotValue(tl_sproto_charcodeat_slot);
        if (val.isFunction() and @as(?*const anyopaque, @ptrCast(val.asFunction().value.call)) == cca_ptr) {
            return 0;
        }
    }
    if (sproto.findFastSlot("charCodeAt")) |slot_idx| {
        const val = sproto.getSlotValue(slot_idx);
        if (val.isFunction() and @as(?*const anyopaque, @ptrCast(val.asFunction().value.call)) == cca_ptr) {
            tl_sproto_box = box;
            tl_sproto_shape_id = sproto.shape_id;
            tl_sproto_charcodeat_slot = @intCast(slot_idx);
            return 0;
        }
    }
    if (sproto.getOwnRecord("charCodeAt")) |rec| {
        if (!rec.isAccessor() and rec.value.isFunction() and @as(?*const anyopaque, @ptrCast(rec.value.asFunction().value.call)) == cca_ptr) {
            return 0;
        }
    }
    return 1;
}

pub const StringCharCodeAtGuard = abi_jit.StringCharCodeAtGuard;

pub noinline fn jitGetStringCharCodeAtGuard(
    block_ptr: *const codeblock.CodeBlock,
    out_guard: *StringCharCodeAtGuard,
) callconv(.c) u8 {
    const cca_ptr = getBuiltinPtrs().str_char_code_at;
    var interp_ptr: ?*anyopaque = block_ptr.jit_interp;
    if (interp_ptr == null) {
        for (block_ptr.call_target_cache) |*cs| {
            if (cs.interp) |it_ptr| {
                interp_ptr = it_ptr;
                break;
            }
            if (cs.callee) |cal| {
                if (cal.isFunction() and @as(?*const anyopaque, @ptrCast(cal.asFunction().value.call)) == cca_ptr) {
                    interp_ptr = cal.asFunction().value.ctx;
                    break;
                }
            }
        }
    }
    const it: *const abi_rt.RtHandle = @ptrCast(@alignCast(interp_ptr orelse return 1));
    const sproto_val: JSValue = .{ .bits = abi_rt.zrt_string_proto_obj(it) };
    if (!sproto_val.isObject()) return 1;
    const box = sproto_val.asObject();
    const sproto = &box.value;
    if (sproto.isDictionaryMode() or sproto.cached_len != 0 or (sproto.shape_id & zvalue.ZObject(JSValue).DICT_SHAPE_BIT_CONST) != 0) return 1;
    const slot_idx = sproto.findFastSlot("charCodeAt") orelse return 1;
    const slot_ptr = sproto.getSlotConstPtr(slot_idx);
    const val = slot_ptr.*;
    if (!val.isFunction() or @as(?*const anyopaque, @ptrCast(val.asFunction().value.call)) != cca_ptr) {
        return 1;
    }
    out_guard.* = .{
        .sproto_box_addr = @intFromPtr(box),
        .expected_shape_id = sproto.shape_id,
        .slot_idx = @intCast(slot_idx),
        .expected_ext_slots_addr = if (sproto.ext_slots) |ext| @intFromPtr(ext) else 0,
        .slot_addr = @intFromPtr(slot_ptr),
        .expected_val_bits = val.bits,
    };
    return 0;
}

pub noinline fn jitCheckStringCharCodeAtBlock(block_ptr: *const codeblock.CodeBlock) callconv(.c) u64 {
    if (block_ptr.jit_interp) |it_ptr| {
        return jitCheckStringCharCodeAtInterp(it_ptr);
    }
    for (block_ptr.call_target_cache) |*cs| {
        if (cs.interp) |it_ptr| {
            return jitCheckStringCharCodeAtInterp(it_ptr);
        }
        if (cs.callee) |cal| {
            if (cal.isFunction() and @as(?*const anyopaque, @ptrCast(cal.asFunction().value.call)) == getBuiltinPtrs().str_char_code_at) {
                return jitCheckStringCharCodeAtInterp(cal.asFunction().value.ctx);
            }
        }
    }
    return 1;
}

pub noinline fn jitCheckStringCharCodeAt(ctx: *codeblock.OsrContext) callconv(.c) u64 {
    const frame: *CallFrame = @ptrCast(@alignCast(ctx.frame_ptr));
    return jitCheckStringCharCodeAtInterp(frame.interp);
}

pub noinline fn jitStringLength(box_addr: usize) callconv(.c) usize {
    const box: *zvalue.LeafRc(zstring.ZString) = @ptrFromInt(box_addr);
    return box.value.length();
}

pub noinline fn jitPrepareWholeFnString(
    block_ptr: *const codeblock.CodeBlock,
    str_bits: u64,
    check_char_code_at: u64,
) callconv(.c) u64 {
    if (check_char_code_at != 0) {
        if (jitCheckStringCharCodeAtBlock(block_ptr) != 0) return std.math.maxInt(u64);
    }
    const val: JSValue = .{ .bits = str_bits };
    if (!val.isString()) return std.math.maxInt(u64);
    const box = val.asString();
    const clen = box.value.length();
    if (clen > 0x3FFF_FFFF_FFFF_FFFF) return std.math.maxInt(u64);
    const is_1byte: u64 = if (clen == box.value.len()) (@as(u64, 1) << 62) else 0;
    return is_1byte | @as(u64, clen);
}

pub noinline fn jitStringCharCodeAt(box_addr: usize, idx_bits: u64) callconv(.c) u64 {
    const box: *zvalue.LeafRc(zstring.ZString) = @ptrFromInt(box_addr);
    const clen = box.value.length();
    const num: f64 = @bitCast(idx_bits);
    var u_pos: usize = 0;
    if (!std.math.isNan(num) and num != 0) {
        if (std.math.isInf(num)) return JSValue.CANONICAL_NAN;
        const trunc = @trunc(num);
        if (trunc != 0) {
            if (trunc < 0 or trunc >= @as(f64, @floatFromInt(clen))) return JSValue.CANONICAL_NAN;
            u_pos = @intFromFloat(trunc);
        } else {
            if (clen == 0) return JSValue.CANONICAL_NAN;
        }
    } else {
        if (clen == 0) return JSValue.CANONICAL_NAN;
    }
    const data = box.value.slice();
    if (clen == data.len and data[u_pos] < 0x80) {
        return JSValue.fromNumberFast(@floatFromInt(data[u_pos])).bits;
    }
    const code = zstring.access.charCodeAt(data, @intCast(u_pos)) orelse return JSValue.CANONICAL_NAN;
    return JSValue.fromNumberFast(@floatFromInt(code)).bits;
}

pub fn jitSetElemHoleyOrGrow(ctx: *codeblock.OsrContext, box_addr: usize, idx: u32, val_bits: u64) callconv(.c) u8 {
    if (jitCheckHoleyArray(ctx, box_addr) != 0) return 1;
    const box: *ArrayBox = @ptrFromInt(box_addr);
    const arr = &box.value;
    const val: JSValue = .{ .bits = val_bits };
    if (idx < arr.items.items.len) {
        const was_hole = arr.isHole(idx);
        const old = arr.items.items[idx];
        if (!was_hole and needsDeinit(old)) return 1;
        arr.set(idx, val) catch return 1;
        maybeCompactFilledHoleyArray(arr);
        return 0;
    }
    if (idx <= arr.items.items.len + 1024) {
        arr.set(idx, val) catch return 1;
        maybeCompactFilledHoleyArray(arr);
        return 0;
    }
    return 1;
}

pub fn jitMoveSlot(ctx: *codeblock.OsrContext, regs: [*]JSValue, dst: u32, src: u32) callconv(.c) u8 {
    const frame: *CallFrame = @ptrCast(@alignCast(ctx.frame_ptr));
    const v = regs[src];
    const slot = &regs[dst];
    if (!needsDeinit(v)) {
        if (needsDeinit(slot.*)) deinitSlot(slot);
        slot.* = v;
    } else {
        const retained = v.retain();
        if (needsDeinit(slot.*)) deinitSlot(slot);
        slot.* = retained;
        frame.has_rc = true;
    }
    return 0;
}

pub fn jitDeinitSlot(slot: *JSValue) callconv(.c) void {
    if (needsDeinit(slot.*)) deinitSlot(slot);
}

pub fn jitBitwise(regs: [*]JSValue, dst: u32, lhs_reg: u32, rhs_reg: u32, kind_u32: u32) callconv(.c) u8 {
    const left = regs[lhs_reg];
    const right = regs[rhs_reg];
    if (!left.isNumber() or !right.isNumber()) return 1;
    const lnum = left.asNumber();
    const rnum = right.asNumber();
    const result: f64 = switch (kind_u32) {
        0 => @floatFromInt(numberToInt32(lnum) & numberToInt32(rnum)),
        1 => @floatFromInt(numberToInt32(lnum) | numberToInt32(rnum)),
        2 => @floatFromInt(numberToInt32(lnum) ^ numberToInt32(rnum)),
        3 => @floatFromInt(numberToInt32(lnum) << @as(u5, @intCast(numberToUint32(rnum) & 31))),
        4 => @floatFromInt(numberToInt32(lnum) >> @as(u5, @intCast(numberToUint32(rnum) & 31))),
        5 => @floatFromInt(numberToUint32(lnum) >> @as(u5, @intCast(numberToUint32(rnum) & 31))),
        6 => @floatFromInt(~numberToInt32(lnum)),
        else => return 1,
    };
    const slot = &regs[dst];
    if (needsDeinit(slot.*)) deinitSlot(slot);
    slot.* = JSValue.fromNumberFast(result);
    return 0;
}

pub fn jitNewObject(ctx: *codeblock.OsrContext, regs: [*]JSValue, dst: u32) callconv(.c) u8 {
    const frame: *CallFrame = @ptrCast(@alignCast(ctx.frame_ptr));
    const allocator: *const Allocator = @ptrCast(@alignCast(ctx.allocator_ptr));
    const slot = &regs[dst];
    if (slot.isObject()) {
        const box = slot.asObject();
        if (!tl_has_host_destroy_hook and box._count == 1 and box.value.cached_len == 0 and box.value.canPoolReuse()) {
            const can_preserve = box.value.canPreserveShape();
            const slots = box.value.fastSlotsSlice();
            for (slots) |*slot_val| {
                if (slot_val.needsDeinit()) slot_val.deinit();
                slot_val.* = JSValue.UNDEFINED;
            }
            if (can_preserve) {
                box.value.recyclePreserveShape();
            } else {
                box.value.clearRetainingCapacity();
            }
            if (frame.interp) |itp| {
                const oproto_val: JSValue = .{ .bits = abi_rt.zrt_object_proto_obj(itp) };
                if (oproto_val.isObject()) {
                    box.value.prototype = &oproto_val.asObject().value;
                } else {
                    box.value.prototype = null;
                }
            } else {
                box.value.prototype = null;
            }
            frame.has_rc = true;
            return 0;
        }
    }
    if (needsDeinit(slot.*)) deinitSlot(slot);
    if (obj_pool_len > 0) {
        obj_pool_len -= 1;
        const box = obj_pool[obj_pool_len];
        box._count = 1;
        if (frame.interp) |itp| {
            const oproto_val: JSValue = .{ .bits = abi_rt.zrt_object_proto_obj(itp) };
            if (oproto_val.isObject()) {
                box.value.prototype = &oproto_val.asObject().value;
            } else {
                box.value.prototype = null;
            }
        } else {
            box.value.prototype = null;
        }
        slot.* = JSValue.fromObject(box);
        frame.has_rc = true;
        return 0;
    }
    const obj: JSValue = (if (frame.interp) |itp| blk: {
        const cr = abi_rt.zrt_ordinary_object(itp);
        if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return 1;
        break :blk .{ .bits = cr.val };
    } else JSValue.newObject(allocator.*) catch return 1);
    slot.* = obj;
    frame.has_rc = true;
    return 0;
}

pub noinline fn jitSetPropOsr(ctx: *codeblock.OsrContext, regs: [*]JSValue, packed_info: u64, ic: *codeblock.OsrPropIC) callconv(.c) u8 {
    const obj_reg: u8 = @truncate(packed_info);
    const val_reg: u8 = @truncate(packed_info >> 8);
    const key_const_idx: u8 = @truncate(packed_info >> 16);
    const is_transition = ((packed_info >> 24) & 1) != 0;
    const frame: *CallFrame = @ptrCast(@alignCast(ctx.frame_ptr));
    if (key_const_idx >= frame.block.constants.len or frame.block.constants[key_const_idx] != .property_key) return 1;
    const key = frame.block.constants[key_const_idx].property_key;
    if (std.mem.eql(u8, key, "__proto__")) return 1;

    const obj = regs[obj_reg];
    if (!obj.isObject()) return 1;
    const box = obj.asObject();
    if (@intFromPtr(box) == ctx.global_obj_box_ptr) return 1;
    if (box.value.is_frozen) return 1;

    const val = regs[val_reg];
    const ZObj = zvalue.ZObject(JSValue);

    if (box.value.cached_len > 0) {
        if (ic.next_shape != 0 and
            !box.value.isDictionaryMode() and
            box.value.shape_id == ic.shape_id and
            box.value.prop_count == ic.slot_idx and
            ic.slot_idx < box.value.cached_len and
            box.value.is_extensible)
        {
            const prev_cached_shape = box.value.cached_shape_id;
            const shape = box.value.fastShape().?;
            const next_count: u16 = @intCast(ic.slot_idx + 1);
            if (std.mem.eql(u8, shape.props[ic.slot_idx].key, key) and shape.ancestorAt(next_count).shape_id == ic.next_shape) {
                const slot_val = box.value.getSlotPtr(ic.slot_idx);
                const old = slot_val.*;
                slot_val.* = if (needsDeinit(val)) val.retain() else val;
                if (needsDeinit(old)) old.deinit();
                box.value.prop_count = next_count;
                box.value.shape_id = ic.next_shape;
                if (next_count == box.value.cached_len) {
                    box.value.cached_len = 0;
                    box.value.cached_shape_id = 0;
                }
                if (is_transition and prev_cached_shape != 0) {
                    ic.cached_shape_id = prev_cached_shape;
                }
                return 0;
            }
        }
        box.value.syncPartialRecycle();
    }

    if (box.value.findFastSlot(key)) |slot_idx| {
        if (!box.value.isFastSlotWritable(slot_idx)) return 1;
        const slot_val = box.value.getSlotPtr(slot_idx);
        const old = slot_val.*;
        slot_val.* = if (needsDeinit(val)) val.retain() else val;
        if (needsDeinit(old)) old.deinit();
        if ((box.value.shape_id & (ZObj.DICT_SHAPE_BIT_CONST | ZObj.NON_WRITABLE_SHAPE_BIT_CONST)) == 0) {
            ic.* = .{
                .shape_id = box.value.shape_id,
                .slot_idx = @intCast(slot_idx),
                .slot_byte_off = @as(u64, @intCast(slot_idx)) * ZObj.SLOT_STRIDE,
            };
        }
        return 0;
    }

    if (box.value.isDictionaryMode()) {
        if (box.value.getOwnRecord(key)) |rec| {
            if (rec.isAccessor() or !rec.descriptor.writable) return 1;
            const val_to_store = if (needsDeinit(val)) val.retain() else val;
            obj.objectSet(key, val_to_store) catch return 1;
            return 0;
        }
    }

    if (!box.value.is_extensible) return 1;

    var last_obj: *const ZObj = &box.value;
    var cur = box.value.getPrototype();
    while (cur) |p| : (cur = p.getPrototype()) {
        last_obj = p;
        if (p.getOwnRecord(key)) |rec| {
            if (rec.isAccessor() or !rec.descriptor.writable) return 1;
            break;
        }
    }
    if (frame.interp) |itp| {
        const last_box: *const ObjectBox = @fieldParentPtr("value", last_obj);
        if (abi_rt.zrt_has_proto_refs(itp, @intFromPtr(last_box)) != 0) return 1;
        const oproto_val: JSValue = .{ .bits = abi_rt.zrt_object_proto_obj(itp) };
        const proto_is_obj_proto = if (box.value.prototype) |p| (oproto_val.isObject() and p == &oproto_val.asObject().value) else true;
        if (proto_is_obj_proto and box.value.isFastMode() and box.value.prop_count < ZObj.MAX_FAST_SLOTS) {
            const prev_shape = box.value.shape_id;
            const prev_count = box.value.prop_count;
            var sv: abi_rt.SliceView = .{};
            if (abi_rt.zrt_intern_prop_key(itp, key.ptr, key.len, &sv) != @backingInt(abi_rt.ErrCode.ok)) return 1;
            const interned = sv.ptr.?[0..sv.len];
            const val_to_store = if (needsDeinit(val)) val.retain() else val;
            box.value.setBorrowedKey(interned, val_to_store) catch {
                if (needsDeinit(val)) val_to_store.deinit();
                return 1;
            };
            if ((box.value.shape_id & (ZObj.DICT_SHAPE_BIT_CONST | ZObj.NON_WRITABLE_SHAPE_BIT_CONST)) == 0) {
                if (is_transition and (prev_shape & (ZObj.DICT_SHAPE_BIT_CONST | ZObj.NON_WRITABLE_SHAPE_BIT_CONST)) == 0) {
                    ic.* = .{
                        .shape_id = prev_shape,
                        .slot_idx = @intCast(prev_count),
                        .slot_byte_off = @as(u64, @intCast(prev_count)) * ZObj.SLOT_STRIDE,
                        .next_shape = box.value.shape_id,
                        .cached_shape_id = 0,
                    };
                } else {
                    ic.* = .{
                        .shape_id = box.value.shape_id,
                        .slot_idx = @intCast(prev_count),
                        .slot_byte_off = @as(u64, @intCast(prev_count)) * ZObj.SLOT_STRIDE,
                    };
                }
            }
            return 0;
        }
    }

    const val_to_store = if (needsDeinit(val)) val.retain() else val;
    box.value.set(key, val_to_store) catch {
        if (needsDeinit(val)) val_to_store.deinit();
        return 1;
    };
    if (box.value.findFastSlot(key)) |slot_idx| {
        if ((box.value.shape_id & (ZObj.DICT_SHAPE_BIT_CONST | ZObj.NON_WRITABLE_SHAPE_BIT_CONST)) == 0) {
            ic.* = .{
                .shape_id = box.value.shape_id,
                .slot_idx = @intCast(slot_idx),
                .slot_byte_off = @as(u64, @intCast(slot_idx)) * ZObj.SLOT_STRIDE,
            };
        }
    }
    return 0;
}

pub noinline fn jitGetPropOsr(ctx: *codeblock.OsrContext, regs: [*]JSValue, packed_info: u64, ic: *codeblock.OsrPropIC) callconv(.c) u8 {
    const dst_reg: u8 = @truncate(packed_info);
    const obj_reg: u8 = @truncate(packed_info >> 8);
    const key_const_idx: u8 = @truncate(packed_info >> 16);
    const allow_non_num = ((packed_info >> 24) & 1) != 0;
    const frame: *CallFrame = @ptrCast(@alignCast(ctx.frame_ptr));
    if (key_const_idx >= frame.block.constants.len or frame.block.constants[key_const_idx] != .property_key) return 1;
    const key = frame.block.constants[key_const_idx].property_key;

    const obj = regs[obj_reg];
    if (obj.isObject()) {
        const box = obj.asObject();
        if (@intFromPtr(box) != ctx.global_obj_box_ptr) {
            const ZObj = zvalue.ZObject(JSValue);
            if (box.value.cached_len > 0) box.value.syncPartialRecycle();
            if (box.value.findFastSlot(key)) |slot_idx| {
                const v = box.value.getSlotValue(slot_idx);
                if ((box.value.shape_id & ZObj.DICT_SHAPE_BIT_CONST) == 0) {
                    ic.* = .{
                        .shape_id = box.value.shape_id,
                        .slot_idx = @intCast(slot_idx),
                        .slot_byte_off = @as(u64, @intCast(slot_idx)) * ZObj.SLOT_STRIDE,
                    };
                }
                if (!v.isNumber() and !allow_non_num) return 1;
                const slot = &regs[dst_reg];
                if (!needsDeinit(v)) {
                    if (needsDeinit(slot.*)) deinitSlot(slot);
                    slot.* = v;
                } else {
                    const retained = v.retain();
                    if (needsDeinit(slot.*)) deinitSlot(slot);
                    slot.* = retained;
                    frame.has_rc = true;
                }
                return 0;
            }
            if (box.value.getOwnRecord(key)) |rec| {
                if (rec.isAccessor()) return 1;
                const v = rec.value;
                if (!v.isNumber() and !allow_non_num) return 1;
                const slot = &regs[dst_reg];
                if (!needsDeinit(v)) {
                    if (needsDeinit(slot.*)) deinitSlot(slot);
                    slot.* = v;
                } else {
                    const retained = v.retain();
                    if (needsDeinit(slot.*)) deinitSlot(slot);
                    slot.* = retained;
                    frame.has_rc = true;
                }
                return 0;
            }
            var last_obj: *const ZObj = &box.value;
            var cur = box.value.getPrototype();
            while (cur) |p| : (cur = p.getPrototype()) {
                last_obj = p;
                if (p.getOwnRecord(key)) |rec| {
                    if (rec.isAccessor()) return 1;
                    const v = rec.value;
                    if (!v.isNumber() and !allow_non_num) return 1;
                    const slot = &regs[dst_reg];
                    if (!needsDeinit(v)) {
                        if (needsDeinit(slot.*)) deinitSlot(slot);
                        slot.* = v;
                    } else {
                        const retained = v.retain();
                        if (needsDeinit(slot.*)) deinitSlot(slot);
                        slot.* = retained;
                        frame.has_rc = true;
                    }
                    return 0;
                }
            }
            const has_ext_proto = if (frame.interp) |it| blk: {
                const last_box: *const ObjectBox = @fieldParentPtr("value", last_obj);
                break :blk (abi_rt.zrt_has_proto_refs(it, @intFromPtr(last_box)) != 0);
            } else false;
            if (!has_ext_proto) {
                if (!allow_non_num) return 1;
                const slot = &regs[dst_reg];
                if (needsDeinit(slot.*)) deinitSlot(slot);
                slot.* = JSValue.UNDEFINED;
                return 0;
            }
        }
    }
    return 1;
}

pub fn jitSetProp(ctx: *codeblock.OsrContext, regs: [*]JSValue, packed_info: u64, key_ptr: [*]const u8) callconv(.c) u8 {
    const obj_reg: u8 = @truncate(packed_info);
    const val_reg: u8 = @truncate(packed_info >> 8);
    const ic_idx: u8 = @truncate(packed_info >> 16);
    const op_pc: u32 = @truncate(packed_info >> 32);
    const frame: *CallFrame = @ptrCast(@alignCast(ctx.frame_ptr));
    const prop_ic: *[256]PropIC = @ptrCast(@alignCast(ctx.prop_ic_ptr));
    const obj = regs[obj_reg];
    if (!obj.isObject()) return 1;
    const box = obj.asObject();
    if (frame.interp) |it| {
        if (abi_rt.zrt_is_any_global_object(it, obj.bits) != 0) return 1;
    }
    const val = regs[val_reg];
    const ic = &prop_ic[ic_idx];
    const slot = ic.slot_idx;

    const ZObj = zvalue.ZObject(JSValue);
    if (ic.block == frame.block and ic.pc == op_pc and box.value.shape_id == ic.shape_id and (box.value.shape_id & ZObj.DICT_SHAPE_BIT_CONST) == 0) {
        if (ic.next_shape != 0) {
            if (!box.value.isDictionaryMode() and
                box.value.cached_shape_id == ic.cached_shape_id and
                box.value.prop_count == slot and
                slot < box.value.cached_len and
                !box.value.is_frozen and
                box.value.is_extensible)
            {
                const next_count: u16 = @intCast(slot + 1);
                box.value.setAtSlot(slot, if (needsDeinit(val)) val.retain() else val);
                box.value.prop_count = next_count;
                box.value.shape_id = ic.next_shape;
                if (next_count == box.value.cached_len) {
                    box.value.cached_len = 0;
                    box.value.cached_shape_id = 0;
                }
                return 0;
            }
        } else {
            if ((box.value.shape_id & ZObj.NON_WRITABLE_SHAPE_BIT_CONST) == 0 and
                !box.value.isDictionaryMode() and
                box.value.cached_len == 0 and
                !box.value.is_frozen and
                ic.key_ptr == key_ptr and
                slot < box.value.prop_count)
            {
                const slot_ptr = box.value.getSlotPtr(slot);
                if (!needsDeinit(slot_ptr.*) and !needsDeinit(val)) {
                    slot_ptr.* = val;
                } else {
                    const old = slot_ptr.*;
                    slot_ptr.* = val.retain();
                    old.deinit();
                }
                return 0;
            }
        }
    }
    return 1;
}

pub fn jitGetProp(ctx: *codeblock.OsrContext, regs: [*]JSValue, packed_info: u64, key_ptr: [*]const u8) callconv(.c) u8 {
    const dst_reg: u8 = @truncate(packed_info);
    const obj_reg: u8 = @truncate(packed_info >> 8);
    const ic_idx: u8 = @truncate(packed_info >> 16);
    const allow_non_num = ((packed_info >> 24) & 1) != 0;
    const op_pc: u32 = @truncate(packed_info >> 32);
    const frame: *CallFrame = @ptrCast(@alignCast(ctx.frame_ptr));
    const prop_ic: *[256]PropIC = @ptrCast(@alignCast(ctx.prop_ic_ptr));
    const obj = regs[obj_reg];
    if (!obj.isObject()) return 1;
    const box = obj.asObject();
    if (frame.interp) |it| {
        if (abi_rt.zrt_is_any_global_object(it, obj.bits) != 0) return 1;
    }
    const ZObj = zvalue.ZObject(JSValue);
    const ic = &prop_ic[ic_idx];
    if (ic.block == frame.block and
        ic.pc == op_pc and
        ic.shape_id == box.value.shape_id and
        (box.value.shape_id & ZObj.DICT_SHAPE_BIT_CONST) == 0 and
        !box.value.isDictionaryMode() and
        box.value.cached_len == 0 and
        ic.key_ptr == key_ptr and
        ic.slot_idx < box.value.prop_count)
    {
        const v = box.value.getSlotValue(ic.slot_idx);
        if (!v.isNumber()) {
            if (!allow_non_num) return 1;
            const slot = &regs[dst_reg];
            if (!needsDeinit(v)) {
                if (needsDeinit(slot.*)) deinitSlot(slot);
                slot.* = v;
            } else {
                const retained = v.retain();
                if (needsDeinit(slot.*)) deinitSlot(slot);
                slot.* = retained;
                frame.has_rc = true;
            }
            return 0;
        }
        const slot = &regs[dst_reg];
        if (needsDeinit(slot.*)) deinitSlot(slot);
        slot.* = v;
        return 0;
    }
    return 1;
}

noinline fn tryEnterOsr(
    allocator: *const Allocator,
    frame: *CallFrame,
    frame_regs: []JSValue,
    prop_ic: *[256]PropIC,
    start_ip: usize,
    end_ip: usize,
    regs_limit: [*]JSValue,
) usize {
    @branchHint(.cold);
    const mut_cb = @constCast(frame.block);
    const s_ip: u32 = @intCast(start_ip);
    const e_ip: u32 = @intCast(end_ip);

    var target_entry: ?*codeblock.OsrEntry = null;
    for (&mut_cb.osr_entries) |*entry| {
        if (entry.header_ip == s_ip and entry.end_ip == e_ip) {
            target_entry = entry;
            break;
        }
        if (entry.header_ip == std.math.maxInt(u32)) {
            entry.header_ip = s_ip;
            entry.end_ip = e_ip;
            target_entry = entry;
            break;
        }
    }
    const entry = target_entry orelse return start_ip;
    if (entry.failed) return start_ip;
    if (entry.fn_ptr == null) {
        entry.count +%= 1;
        if (entry.count < abi_jit.OSR_THRESHOLD) return start_ip;
        ensureJitInitialized();
        if (!compileOsrViaAbi(allocator.*, mut_cb, entry, start_ip, end_ip, prop_ic, frame_regs)) return start_ip;
    }
    const ofn = entry.fn_ptr orelse return start_ip;
    frame.has_rc = true;
    const global_obj_box_ptr: usize = if (frame.interp) |it| abi_rt.zrt_global_object_box_ptr(it) else 0;
    var ctx = codeblock.OsrContext{
        .allocator_ptr = allocator,
        .frame_ptr = frame,
        .prop_ic_ptr = prop_ic,
        .regs_limit = regs_limit,
        .jit_rt = .{
            .global_version_ptr = &global_version,
            .env_struct_version_ptr = abi_rt.zrt_env_struct_version_ptr_global(),
        },
        .global_obj_box_ptr = global_obj_box_ptr,
        .object_proto_ptr = if (tl_object_proto_ptr) |p| @intFromPtr(p) else 0,
        .has_host_destroy_hook = @intFromBool(tl_has_host_destroy_hook),
    };
    const next_ip: usize = ofn(frame_regs.ptr, &ctx);
    if (next_ip >= start_ip and next_ip <= end_ip) {
        entry.freeCode(allocator.*);
        entry.failed = true;
    }
    return next_ip;
}

threadlocal var tl_registers: [MAX_REGISTERS]JSValue = undefined;
threadlocal var tl_frames: [MAX_FRAMES]CallFrame = undefined;
threadlocal var tl_saved_realms: [MAX_FRAMES]SavedRealm = undefined;
threadlocal var tl_prop_ic: [256]PropIC = @splat(.{});
threadlocal var vm_buf_in_use: bool = false;

pub fn clearPropIC() void {
    @memset(&tl_prop_ic, .{});
}

pub export fn zvm_clear_prop_ic() callconv(.c) void {
    clearPropIC();
}

pub export fn zvm_clear_global_cache() callconv(.c) void {
    clearGlobalCache();
}

fn allocatorFromZInt(za: *const @import("abi_value").ZIntAlloc) Allocator {
    const S = struct {
        fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
            const z: *const @import("abi_value").ZIntAlloc = @ptrCast(@alignCast(ctx));
            return z.alloc(z.ctx, len, @intCast(@backingInt(alignment)));
        }
        fn resizeFn(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
            return false;
        }
        fn remapFn(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
            return null;
        }
        fn freeFn(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, _: usize) void {
            const z: *const @import("abi_value").ZIntAlloc = @ptrCast(@alignCast(ctx));
            z.free(z.ctx, buf.ptr, buf.len, @intCast(@backingInt(alignment)));
        }
        const vtable: Allocator.VTable = .{
            .alloc = allocFn,
            .resize = resizeFn,
            .remap = remapFn,
            .free = freeFn,
        };
    };
    return .{
        .ptr = @ptrCast(@constCast(za)),
        .vtable = &S.vtable,
    };
}

fn compileStatusFromIr(s: @import("abi_ir").IrCompileStatus) abi_rt.ZvmCompileStatus {
    return switch (s) {
        .ok => .ok,
        .unsupported_syntax => .unsupported_syntax,
        .unknown_local => .unknown_local,
        .out_of_memory => .out_of_memory,
        .too_many_registers => .too_many_registers,
        .other_error => .other_error,
    };
}

pub export fn zvm_compile_fn_ast(
    alloc_za: *const @import("abi_value").ZIntAlloc,
    fn_node_ptr: *const anyopaque,
    out_block: *?*abi_rt.VmBlockHandle,
) callconv(.c) abi_rt.ZvmCompileStatus {
    const abi_ir = @import("abi_ir");
    out_block.* = null;
    var ir_chunk: abi_ir.IrCompiledBlock = .{};
    const status = abi_ir.zint_compile_fn_ast(alloc_za, fn_node_ptr, &ir_chunk);
    if (status != .ok) return compileStatusFromIr(status);
    defer abi_ir.zint_free_chunk(alloc_za, &ir_chunk);
    const cb = zvm_block_from_ir(alloc_za, &ir_chunk) orelse return .out_of_memory;
    out_block.* = cb;
    return .ok;
}

pub export fn zvm_compile_script_ast(
    alloc_za: *const @import("abi_value").ZIntAlloc,
    stmts_ptr: [*]const u8,
    stmts_len: usize,
    out_block: *?*abi_rt.VmBlockHandle,
) callconv(.c) abi_rt.ZvmCompileStatus {
    const abi_ir = @import("abi_ir");
    out_block.* = null;
    var ir_chunk: abi_ir.IrCompiledBlock = .{};
    const status = abi_ir.zint_compile_script_ast(alloc_za, stmts_ptr, stmts_len, &ir_chunk);
    if (status != .ok) return compileStatusFromIr(status);
    defer abi_ir.zint_free_chunk(alloc_za, &ir_chunk);
    const cb = zvm_block_from_ir(alloc_za, &ir_chunk) orelse return .out_of_memory;
    out_block.* = cb;
    return .ok;
}

pub export fn zvm_compile_module_ast(
    alloc_za: *const @import("abi_value").ZIntAlloc,
    stmts_ptr: [*]const u8,
    stmts_len: usize,
    out_block: *?*abi_rt.VmBlockHandle,
) callconv(.c) abi_rt.ZvmCompileStatus {
    const abi_ir = @import("abi_ir");
    out_block.* = null;
    var ir_chunk: abi_ir.IrCompiledBlock = .{};
    const status = abi_ir.zint_compile_module_ast(alloc_za, stmts_ptr, stmts_len, &ir_chunk);
    if (status != .ok) return compileStatusFromIr(status);
    defer abi_ir.zint_free_chunk(alloc_za, &ir_chunk);
    const cb = zvm_block_from_ir(alloc_za, &ir_chunk) orelse return .out_of_memory;
    out_block.* = cb;
    return .ok;
}

pub export fn zvm_block_from_ir(
    alloc_za: *const @import("abi_value").ZIntAlloc,
    ir_block_ptr: *const anyopaque,
) callconv(.c) ?*abi_rt.VmBlockHandle {
    const allocator = allocatorFromZInt(alloc_za);
    const ir_block: *const @import("abi_ir").IrCompiledBlock = @ptrCast(@alignCast(ir_block_ptr));
    const compiled = codeblock.CompiledCodeBlock.fromIrBlock(allocator, ir_block) catch return null;
    const cb = allocator.create(codeblock.CompiledCodeBlock) catch {
        var mut_c = compiled;
        mut_c.deinit(allocator);
        return null;
    };
    cb.* = compiled;
    return @ptrCast(cb);
}

pub export fn zvm_block_deinit(
    alloc_za: *const @import("abi_value").ZIntAlloc,
    block_h: *abi_rt.VmBlockHandle,
) callconv(.c) void {
    const allocator = allocatorFromZInt(alloc_za);
    const cb: *codeblock.CompiledCodeBlock = @ptrCast(@alignCast(block_h));
    cb.deinit(allocator);
    allocator.destroy(cb);
}

pub export fn zvm_block_set_strict(block_h: *abi_rt.VmBlockHandle, is_strict: u8) callconv(.c) void {
    const cb: *codeblock.CompiledCodeBlock = @ptrCast(@alignCast(block_h));
    cb.block.flags.is_strict = is_strict != 0;
}

pub export fn zvm_block_set_jit_interp(block_h: *abi_rt.VmBlockHandle, rt: *abi_rt.RtHandle) callconv(.c) void {
    const cb: *codeblock.CompiledCodeBlock = @ptrCast(@alignCast(block_h));
    cb.block.jit_interp = rt;
}

pub export fn zvm_block_disassemble(
    alloc_za: *const @import("abi_value").ZIntAlloc,
    block_h: *const abi_rt.VmBlockHandle,
    out_view: *abi_rt.SliceView,
) callconv(.c) u32 {
    const allocator = allocatorFromZInt(alloc_za);
    const cb: *const codeblock.CompiledCodeBlock = @ptrCast(@alignCast(block_h));
    const text = codeblock.disassemble(allocator, &cb.block) catch |err| return switch (err) {
        error.OutOfMemory => @backingInt(abi_rt.ErrCode.out_of_memory),
    };
    out_view.* = .{ .ptr = text.ptr, .len = text.len };
    return @backingInt(abi_rt.ErrCode.ok);
}

pub export fn zvm_block_jit_info(callee_bits: abi_rt.JsBits, out: *abi_rt.ZvmBlockJitInfo) callconv(.c) u8 {
    const target = getBytecodeTarget(.{ .bits = callee_bits }) orelse return 0;
    const cb = target.block;
    var has_osr: u8 = 0;
    var has_osr_code: u8 = 0;
    var has_failed_freed: u8 = 0;
    for (cb.osr_entries) |oe| {
        if (oe.fn_ptr != null and !oe.failed) {
            has_osr = 1;
            if (oe.code != null) has_osr_code = 1;
        }
        if (oe.failed and oe.code == null and oe.fn_ptr == null) {
            has_failed_freed = 1;
        }
    }
    out.* = .{
        .jit_fn_non_null = @intFromBool(cb.jit_fn != null),
        .jit_pure_leaf = @intFromBool(cb.jit_pure_leaf),
        .has_compiled_osr = has_osr,
        .has_compiled_osr_with_code = has_osr_code,
        .has_failed_freed_osr = has_failed_freed,
        .jit_string_param_mask = cb.jit_string_param_mask,
    };
    return 1;
}

pub export fn zvm_jit_offsets(out: *abi_rt.ZvmJitOffsets) callconv(.c) void {
    out.* = .{
        .frame_closure_env_off = @intCast(@offsetOf(CallFrame, "closure_env")),
        .frame_has_rc_off = @intCast(@offsetOf(CallFrame, "has_rc")),
        .cb_jit_fn_off = @intCast(@offsetOf(codeblock.CodeBlock, "jit_fn")),
        .cs_closure_env_off = @intCast(@offsetOf(codeblock.CallSiteCache, "closure_env")),
        .cs_global_version_off = @intCast(@offsetOf(codeblock.CallSiteCache, "global_version")),
        .osr_ic_shape_off = @intCast(@offsetOf(codeblock.OsrPropIC, "shape_id")),
        .osr_ic_slot_off = @intCast(@offsetOf(codeblock.OsrPropIC, "slot_idx")),
        .osr_ic_slot_byte_off = @intCast(@offsetOf(codeblock.OsrPropIC, "slot_byte_off")),
        .osr_ic_next_shape_off = @intCast(@offsetOf(codeblock.OsrPropIC, "next_shape")),
        .osr_ic_cached_shape_off = @intCast(@offsetOf(codeblock.OsrPropIC, "cached_shape_id")),
    };
}

threadlocal var tl_active_gen_obj: abi_rt.JsBits = 0;
threadlocal var tl_active_gen_suspended: bool = false;
threadlocal var tl_active_gen_raw: bool = false;
threadlocal var tl_active_gen_is_await: bool = false;

pub export fn zvm_clear_call_target_caches(block_h: *abi_rt.VmBlockHandle) callconv(.c) void {
    const cb: *codeblock.CompiledCodeBlock = @ptrCast(@alignCast(block_h));
    for (cb.block.call_target_cache) |*cs| {
        if (cs.callee) |v| {
            var val = v;
            val.deinit();
            cs.callee = null;
        }
        cs.target_block = null;
        cs.closure_env = null;
        cs.interp = null;
        cs.global_version = 0;
    }
}

pub export fn zvm_block_register_count(block_h: *const abi_rt.VmBlockHandle) callconv(.c) u16 {
    const cb: *const codeblock.CompiledCodeBlock = @ptrCast(@alignCast(block_h));
    return cb.block.register_count;
}

pub export fn zvm_resume_generator(
    alloc_za: *const @import("abi_value").ZIntAlloc,
    gen_obj: abi_rt.JsBits,
    block_h: *const abi_rt.VmBlockHandle,
    resume_kind: u8,
    sent_val_bits: abi_rt.JsBits,
    rt: ?*abi_rt.RtHandle,
    out_status: *u8,
) callconv(.c) abi_rt.CallResult {
    const allocator = allocatorFromZInt(alloc_za);
    const cb: *const codeblock.CompiledCodeBlock = @ptrCast(@alignCast(block_h));
    const res = vmResumeGenerator(allocator, gen_obj, &cb.block, resume_kind, .{ .bits = sent_val_bits }, rt, out_status) catch |err| {
        const ec: abi_rt.ErrCode = switch (err) {
            error.JsThrow => .js_throw,
            error.OutOfMemory => .out_of_memory,
            error.NotImplemented => .not_implemented,
            error.StackOverflow => .stack_overflow,
            else => .unsupported,
        };
        return .{ .err_code = @backingInt(ec) };
    };
    return .{ .val = res.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

fn vmResumeGenerator(
    allocator: Allocator,
    gen_obj: abi_rt.JsBits,
    block: *const codeblock.CodeBlock,
    resume_kind: u8,
    sent_val: JSValue,
    interp: ?*abi_rt.RtHandle,
    out_status: *u8,
) !JSValue {
    const use_tl = !vm_buf_in_use;
    if (use_tl) vm_buf_in_use = true;
    defer if (use_tl) {
        vm_buf_in_use = false;
    };

    const frames: []CallFrame = if (use_tl) &tl_frames else try allocator.alloc(CallFrame, MAX_FRAMES);
    defer if (!use_tl) allocator.free(frames);

    const saved_realms: []SavedRealm = if (use_tl) &tl_saved_realms else try allocator.alloc(SavedRealm, MAX_FRAMES);
    defer if (!use_tl) allocator.free(saved_realms);

    const registers: []JSValue = if (use_tl) &tl_registers else try allocator.alloc(JSValue, MAX_REGISTERS);
    defer if (!use_tl) allocator.free(registers);

    var reg_top: usize = 0;
    const prev_obj_pool_len = obj_pool_len;
    const prev_arr_pool_len = arr_pool_len;
    defer vmCallCleanup(registers, reg_top, prev_obj_pool_len, prev_arr_pool_len);

    const reg_count: usize = block.register_count;
    if (reg_count > registers.len) return error.TooManyRegisters;

    var saved_pc: u32 = 0;
    var saved_state: u8 = 0;
    var saved_pending_bits: abi_rt.JsBits = JSValue.UNDEFINED.bits;
    var saved_this_bits: abi_rt.JsBits = JSValue.UNDEFINED.bits;
    var saved_env: ?*abi_rt.EnvHandle = null;
    var saved_dst_reg: u16 = 0;
    var saved_env_depth: u8 = 0;
    const reg_bits_ptr: ?[*]abi_rt.JsBits = if (reg_count > 0) @ptrCast(registers.ptr) else null;
    const load_ec = abi_rt.zrt_vm_gen_load(
        gen_obj,
        &saved_pc,
        &saved_state,
        &saved_pending_bits,
        &saved_this_bits,
        &saved_env,
        &saved_dst_reg,
        &saved_env_depth,
        reg_bits_ptr,
        reg_count,
    );
    if (load_ec != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(load_ec);
    (JSValue{ .bits = saved_pending_bits }).deinit();
    const saved_this: JSValue = .{ .bits = saved_this_bits };
    var owns_saved_this = needsDeinit(saved_this);
    defer if (owns_saved_this) saved_this.deinit();
    reg_top = reg_count;

    if (saved_state == 3) {
        out_status.* = 0;
        return JSValue.UNDEFINED;
    }

    const prev_strict: bool = if (interp) |it| abi_rt.zrt_get_strict_mode(it) != 0 else block.flags.is_strict;
    if (interp) |it| abi_rt.zrt_set_strict_mode(it, @intFromBool(block.flags.is_strict));
    defer if (interp) |it| abi_rt.zrt_set_strict_mode(it, @intFromBool(prev_strict));

    var catch_stack: [MAX_CATCH_HANDLERS]CatchHandler = undefined;
    var catch_top: usize = 0;
    const prop_ic: *[256]PropIC = &tl_prop_ic;
    var frame_count: usize = 1;

    var gen_args_ptr: ?[*]const abi_rt.JsBits = null;
    var gen_args_len: usize = 0;
    _ = abi_rt.zrt_vm_gen_args(gen_obj, &gen_args_ptr, &gen_args_len);
    if (saved_state == 0) {
        const needs_env = block.capture_count > 0 or block.flags.has_dynamic_scope or (!block.flags.is_arrow and (block.flags.has_nested_fn or block.flags.needs_arguments));
        if (needs_env) {
            saved_env = try allocCapturedEnv(allocator, interp, saved_env, if (block.flags.is_arrow) null else saved_this, block, false);
        }
    }
    frames[0] = .{
        .block = block,
        .closure_env = saved_env,
        .interp = interp,
        .this_value = saved_this,
        .args_ptr = if (gen_args_len > 0 and gen_args_ptr != null) @ptrCast(gen_args_ptr.?) else null,
        .args_count = @intCast(@min(gen_args_len, std.math.maxInt(u16))),
        .pc = saved_pc,
        .reg_base = 0,
        .env_depth = saved_env_depth,
        .return_reg = 0,
        .has_rc = true,
        .saved_strict = prev_strict,
        .owns_this = owns_saved_this,
    };
    saved_realms[0] = .{};

    const VmRootsWalker = struct {
        fn walk(
            state: *const abi_rt.ZvmActiveRoots,
            ctx: ?*anyopaque,
            mark_val: abi_rt.ZvmRootMarkValueFn,
            mark_env: abi_rt.ZvmRootMarkEnvFn,
        ) callconv(.c) void {
            const fc = if (state.frame_count_ptr) |p| p.* else 0;
            if (state.frames_ptr) |fp| {
                const frs: [*]const CallFrame = @ptrCast(@alignCast(fp));
                for (frs[0..fc]) |*fr| {
                    if (fr.closure_env) |ce| mark_env(ctx, ce);
                    mark_val(ctx, fr.this_value.bits);
                    mark_val(ctx, fr.new_target.bits);
                    for (fr.block.call_target_cache) |*cs| {
                        if (cs.callee) |callee| mark_val(ctx, callee.bits);
                    }
                }
            }
            const rt_len = if (state.reg_top_ptr) |p| p.* else 0;
            if (state.registers_ptr) |rp| {
                for (rp[0..rt_len]) |bits| {
                    mark_val(ctx, bits);
                }
            }
            for (obj_pool[0..obj_pool_len]) |b| {
                mark_val(ctx, JSValue.fromObject(b).bits);
            }
            for (arr_pool[0..arr_pool_len]) |b| {
                mark_val(ctx, JSValue.fromArray(b).bits);
            }
        }
    };
    var active_roots: abi_rt.ZvmActiveRoots = .{
        .frames_ptr = frames.ptr,
        .frame_count_ptr = &frame_count,
        .registers_ptr = @ptrCast(registers.ptr),
        .reg_top_ptr = &reg_top,
        .walk_fn = VmRootsWalker.walk,
    };
    if (interp) |it| abi_rt.zrt_vm_roots_push(it, &active_roots);
    defer if (interp) |it| abi_rt.zrt_vm_roots_pop(it, &active_roots);

    if (saved_state == 1) {
        const yield_c: u8 = if (saved_pc > 0 and saved_pc - 1 < block.ops.len and block.ops[saved_pc - 1].opcode == .yield_value)
            block.ops[saved_pc - 1].c
        else
            0;
        if (resume_kind == 2 and yield_c == 0) {
            _ = abi_rt.zrt_vm_gen_save(gen_obj, saved_pc, 3, JSValue.UNDEFINED.bits, saved_env, saved_dst_reg, saved_env_depth, null, 0);
            out_status.* = 0;
            return if (needsDeinit(sent_val)) sent_val.retain() else sent_val;
        } else if (resume_kind == 1 and yield_c != 2) {
            // saved_pc points to the instruction AFTER `.await_value`/`.yield_value`. Rewind by 1
            // so `findExceptionRange` matches try blocks ending right at `await`/`yield`.
            frames[0].pc = saved_pc -| 1;
            const thrown = if (needsDeinit(sent_val)) sent_val.retain() else sent_val;
            _ = handleJsThrow(frames, saved_realms, &frame_count, registers, &reg_top, &catch_stack, &catch_top, thrown) catch |err| {
                _ = abi_rt.zrt_vm_gen_save(gen_obj, saved_pc, 3, JSValue.UNDEFINED.bits, null, 0, 0, null, 0);
                out_status.* = 2;
                return err;
            };
        } else {
            if (saved_dst_reg < reg_count) {
                try setRegTracked(&frames[0], registers[0..reg_count], @intCast(saved_dst_reg), if (needsDeinit(sent_val)) sent_val.retain() else sent_val);
            }
            if ((yield_c == 1 or yield_c == 2) and saved_dst_reg + 1 < reg_count) {
                const k_val = JSValue.fromNumberFast(@as(f64, @floatFromInt(resume_kind)));
                try setRegTracked(&frames[0], registers[0..reg_count], @intCast(saved_dst_reg + 1), k_val);
            }
        }
    }

    const prev_gen_obj = tl_active_gen_obj;
    const prev_gen_susp = tl_active_gen_suspended;
    const prev_gen_raw = tl_active_gen_raw;
    const prev_gen_is_await = tl_active_gen_is_await;
    tl_active_gen_obj = gen_obj;
    tl_active_gen_suspended = false;
    tl_active_gen_raw = false;
    tl_active_gen_is_await = false;
    defer {
        tl_active_gen_obj = prev_gen_obj;
        tl_active_gen_suspended = prev_gen_susp;
        tl_active_gen_raw = prev_gen_raw;
        tl_active_gen_is_await = prev_gen_is_await;
    }

    // Ownership of `frames[0].this_value` transfers to `vmExecLoop` when it
    // returns normally or throws; only take it back if `.await_value` suspended
    // early without popping `frames[0]`.
    owns_saved_this = false;
    var max_reg_water_mark: usize = reg_top;
    const res = while (true) {
        const val = vmExecLoop(
            allocator,
            frames,
            saved_realms,
            &frame_count,
            registers,
            &reg_top,
            &reg_top,
            &max_reg_water_mark,
            &catch_stack,
            &catch_top,
            prop_ic,
        ) catch |err0| {
            const has_handler = hasActiveExceptionHandler(frames[0..frame_count], catch_top);
            const err = if (err0 == error.NotImplemented and has_handler and interp != null) blk_gap: {
                const ec = abi_rt.zrt_throw_if_gap(interp.?, 1);
                break :blk_gap if (ec == @backingInt(abi_rt.ErrCode.js_throw)) error.JsThrow else errFromRtCode(ec);
            } else err0;
            if (err == error.JsThrow and has_handler and interp != null) {
                var thrown_bits: abi_rt.JsBits = 0;
                if (abi_rt.zrt_take_pending_exception(interp.?, &thrown_bits) != 0) {
                    _ = handleJsThrow(frames, saved_realms, &frame_count, registers, &reg_top, &catch_stack, &catch_top, .{ .bits = thrown_bits }) catch |herr| {
                        if (herr != error.JsThrow and frames[0].owns_this) {
                            frames[0].this_value.deinit();
                            frames[0].owns_this = false;
                        }
                        _ = abi_rt.zrt_vm_gen_save(gen_obj, frames[0].pc, 3, JSValue.UNDEFINED.bits, null, 0, 0, null, 0);
                        out_status.* = 2;
                        return herr;
                    };
                    continue;
                }
            }
            if (err != error.JsThrow and frames[0].owns_this) {
                frames[0].this_value.deinit();
                frames[0].owns_this = false;
            }
            _ = abi_rt.zrt_vm_gen_save(gen_obj, frames[0].pc, 3, JSValue.UNDEFINED.bits, null, 0, 0, null, 0);
            out_status.* = 2;
            return err;
        };
        break val;
    };

    if (tl_active_gen_suspended) {
        if (frames[0].owns_this) {
            frames[0].this_value.deinit();
            frames[0].owns_this = false;
        }
        out_status.* = if (tl_active_gen_is_await) 4 else if (tl_active_gen_raw) 3 else 1;
    } else {
        _ = abi_rt.zrt_vm_gen_save(gen_obj, 0, 3, JSValue.UNDEFINED.bits, null, 0, 0, null, 0);
        out_status.* = 0;
    }
    return res;
}

pub export fn zvm_call(
    alloc_za: *const @import("abi_value").ZIntAlloc,
    block_h: *const abi_rt.VmBlockHandle,
    closure_env: ?*abi_rt.EnvHandle,
    this_val_bits: abi_rt.JsBits,
    args_ptr: ?[*]const abi_rt.JsBits,
    argc: usize,
    rt: ?*abi_rt.RtHandle,
) callconv(.c) abi_rt.CallResult {
    const allocator = allocatorFromZInt(alloc_za);
    const cb: *const codeblock.CompiledCodeBlock = @ptrCast(@alignCast(block_h));
    const args: []const JSValue = if (argc > 0 and args_ptr != null)
        @as([*]const JSValue, @ptrCast(args_ptr.?))[0..argc]
    else
        &.{};
    const res = vmCall(allocator, &cb.block, closure_env, .{ .bits = this_val_bits }, args, rt) catch |err| {
        const ec: abi_rt.ErrCode = switch (err) {
            error.JsThrow => .js_throw,
            error.OutOfMemory => .out_of_memory,
            error.NotImplemented => .not_implemented,
            error.StackOverflow => .stack_overflow,
            else => .unsupported,
        };
        return .{ .err_code = @backingInt(ec) };
    };
    return .{ .val = res.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

pub fn vmCall(allocator: Allocator, block: *const codeblock.CodeBlock, closure_env: ?*abi_rt.EnvHandle, this_value: JSValue, args: []const JSValue, interp: ?*abi_rt.RtHandle) !JSValue {
    const use_tl = !vm_buf_in_use;
    if (use_tl) vm_buf_in_use = true;
    defer if (use_tl) {
        vm_buf_in_use = false;
    };
    const registers: []JSValue = if (use_tl) &tl_registers else try allocator.alloc(JSValue, MAX_REGISTERS);
    defer if (!use_tl) allocator.free(registers);

    if (!block.jit_failed) {
        const mut_cb = @constCast(block);
        if (interp) |itp| mut_cb.jit_interp = itp;
        mut_cb.call_count +%= 1;
        if (mut_cb.jit_fn != null or mut_cb.call_count >= abi_jit.HOT_THRESHOLD) {
            if (tryInvokeJitTopLevel(allocator, mut_cb, closure_env, args, registers)) |res| {
                return res;
            }
        }
    }

    clearGlobalCache();
    defer clearGlobalCache();

    const frames: []CallFrame = if (use_tl) &tl_frames else try allocator.alloc(CallFrame, MAX_FRAMES);
    defer if (!use_tl) allocator.free(frames);
    const saved_realms: []SavedRealm = if (use_tl) &tl_saved_realms else try allocator.alloc(SavedRealm, MAX_FRAMES);
    defer if (!use_tl) allocator.free(saved_realms);

    var reg_top: usize = 0;
    const prev_obj_pool_len = obj_pool_len;
    const prev_arr_pool_len = arr_pool_len;
    defer vmCallCleanup(registers, reg_top, prev_obj_pool_len, prev_arr_pool_len);

    return vmCallDispatch(allocator, block, closure_env, this_value, args, interp, frames, saved_realms, registers, &reg_top);
}

noinline fn vmCallDispatch(
    allocator: Allocator,
    block: *const codeblock.CodeBlock,
    closure_env: ?*abi_rt.EnvHandle,
    initial_this: JSValue,
    args: []const JSValue,
    interp: ?*abi_rt.RtHandle,
    frames: []CallFrame,
    saved_realms: []SavedRealm,
    registers: []JSValue,
    reg_top_out: *usize,
) !JSValue {
    var catch_stack: [MAX_CATCH_HANDLERS]CatchHandler = undefined;
    var catch_top: usize = 0;
    const prop_ic: *[256]PropIC = &tl_prop_ic;

    var frame_count: usize = 0;
    var reg_top: usize = 0;
    const VmRootsWalker = struct {
        fn walk(
            state: *const abi_rt.ZvmActiveRoots,
            ctx: ?*anyopaque,
            mark_val: abi_rt.ZvmRootMarkValueFn,
            mark_env: abi_rt.ZvmRootMarkEnvFn,
        ) callconv(.c) void {
            const fc = if (state.frame_count_ptr) |p| p.* else 0;
            if (state.frames_ptr) |fp| {
                const frs: [*]const CallFrame = @ptrCast(@alignCast(fp));
                for (frs[0..fc]) |*fr| {
                    if (fr.closure_env) |ce| mark_env(ctx, ce);
                    mark_val(ctx, fr.this_value.bits);
                    mark_val(ctx, fr.new_target.bits);
                    for (fr.block.call_target_cache) |*cs| {
                        if (cs.callee) |callee| mark_val(ctx, callee.bits);
                    }
                }
            }
            const rt_len = if (state.reg_top_ptr) |p| p.* else 0;
            if (state.registers_ptr) |rp| {
                for (rp[0..rt_len]) |bits| {
                    mark_val(ctx, bits);
                }
            }
            for (obj_pool[0..obj_pool_len]) |b| {
                mark_val(ctx, JSValue.fromObject(b).bits);
            }
            for (arr_pool[0..arr_pool_len]) |b| {
                mark_val(ctx, JSValue.fromArray(b).bits);
            }
        }
    };
    var active_roots: abi_rt.ZvmActiveRoots = .{
        .frames_ptr = frames.ptr,
        .frame_count_ptr = &frame_count,
        .registers_ptr = @ptrCast(registers.ptr),
        .reg_top_ptr = &reg_top,
        .walk_fn = VmRootsWalker.walk,
    };
    if (interp) |it| abi_rt.zrt_vm_roots_push(it, &active_roots);
    defer if (interp) |it| abi_rt.zrt_vm_roots_pop(it, &active_roots);
    errdefer {
        for (frames[0..frame_count]) |*fr| {
            if (fr.owns_this) {
                fr.this_value.deinit();
                fr.owns_this = false;
            }
        }
    }
    var max_reg_water_mark: usize = 0;

    if (block.register_count > MAX_REGISTERS) return error.OutOfMemory;

    reg_top = block.register_count;
    reg_top_out.* = reg_top;
    max_reg_water_mark = reg_top;

    var init_has_rc = false;
    const parameter_count = @min(args.len, block.param_count);
    for (0..parameter_count) |index| {
        const v = args[index].retain();
        registers[index] = v;
        if (needsDeinit(v)) init_has_rc = true;
    }
    @memset(registers[parameter_count..reg_top], JSValue.UNDEFINED);

    const prev_has_host_destroy = tl_has_host_destroy_hook;
    const prev_obj_proto_ptr = tl_object_proto_ptr;
    tl_has_host_destroy_hook = if (interp) |it| abi_rt.zrt_has_host_box_destroy(it) != 0 else false;
    tl_object_proto_ptr = if (interp) |it| blk: {
        const oproto_val: JSValue = .{ .bits = abi_rt.zrt_object_proto_obj(it) };
        break :blk if (oproto_val.isObject()) @ptrCast(&oproto_val.asObject().value) else null;
    } else null;
    defer {
        tl_has_host_destroy_hook = prev_has_host_destroy;
        tl_object_proto_ptr = prev_obj_proto_ptr;
    }

    const prev_strict = if (interp) |it| abi_rt.zrt_get_strict_mode(it) != 0 else false;
    if (block.flags.is_strict) {
        if (interp) |it| abi_rt.zrt_set_strict_mode(it, 1);
    }
    defer {
        if (interp) |it| abi_rt.zrt_set_strict_mode(it, @intFromBool(prev_strict));
    }

    const needs_env = block.capture_count > 0 or block.flags.has_dynamic_scope or (!block.flags.is_arrow and (block.flags.has_nested_fn or block.flags.needs_arguments));
    const initial_cenv = if (needs_env) try allocCapturedEnv(allocator, interp, closure_env, if (block.flags.is_arrow) null else initial_this, block, false) else closure_env;

    frames[0] = CallFrame{
        .block = block,
        .pc = 0,
        .reg_base = 0,
        .this_value = initial_this,
        .new_target = if (interp) |it| .{ .bits = abi_rt.zrt_get_construct_new_target(it) } else JSValue.UNDEFINED,
        .args_ptr = if (args.len > 0) args.ptr else null,
        .args_count = @intCast(args.len),
        .closure_env = initial_cenv,
        .has_rc = init_has_rc,
        .return_reg = 0,
        .interp = interp,
        .saved_strict = prev_strict,
    };
    saved_realms[0] = .{};
    frame_count = 1;

    while (true) {
        const val = vmExecLoop(
            allocator,
            frames,
            saved_realms,
            &frame_count,
            registers,
            &reg_top,
            reg_top_out,
            &max_reg_water_mark,
            &catch_stack,
            &catch_top,
            prop_ic,
        ) catch |err0| {
            const has_handler = hasActiveExceptionHandler(frames[0..frame_count], catch_top);
            const err = if (err0 == error.NotImplemented and has_handler and interp != null) blk_gap: {
                const ec = abi_rt.zrt_throw_if_gap(interp.?, 1);
                break :blk_gap if (ec == @backingInt(abi_rt.ErrCode.js_throw)) error.JsThrow else errFromRtCode(ec);
            } else err0;
            if (err == error.JsThrow and has_handler and interp != null) {
                var thrown_bits: abi_rt.JsBits = 0;
                if (abi_rt.zrt_take_pending_exception(interp.?, &thrown_bits) != 0) {
                    _ = try handleJsThrow(frames, saved_realms, &frame_count, registers, &reg_top, &catch_stack, &catch_top, .{ .bits = thrown_bits });
                    reg_top_out.* = reg_top;
                    continue;
                }
            }
            return err;
        };
        return val;
    }
}

noinline fn vmExecLoop(
    allocator: Allocator,
    frames: []CallFrame,
    saved_realms: []SavedRealm,
    frame_count_ptr: *usize,
    registers: []JSValue,
    reg_top_ptr: *usize,
    reg_top_out: *usize,
    max_reg_water_mark_ptr: *usize,
    catch_stack: []CatchHandler,
    catch_top_ptr: *usize,
    prop_ic: *[256]PropIC,
) !JSValue {
    @setEvalBranchQuota(10_000);
    var frame_count: usize = frame_count_ptr.*;
    var reg_top: usize = reg_top_ptr.*;
    var catch_top: usize = catch_top_ptr.*;
    var max_reg_water_mark: usize = max_reg_water_mark_ptr.*;

    var frame: *CallFrame = &frames[frame_count - 1];
    var code: []const codeblock.Op = frame.block.ops;
    var ip: usize = frame.pc;
    var frame_regs: []JSValue = registers[frame.reg_base .. frame.reg_base + frame.block.register_count];

    defer {
        frame_count_ptr.* = frame_count;
        reg_top_ptr.* = reg_top;
        catch_top_ptr.* = catch_top;
        max_reg_water_mark_ptr.* = max_reg_water_mark;
        frame.pc = @intCast(ip);
    }

    if (ip >= code.len) return error.MissingReturn;

    dispatch: switch (code[ip].opcode) {
        .nop => {
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .load_const => {
            const op = code[ip];
            if (op.b >= frame.block.constants.len) return error.InvalidConstant;
            const c = frame.block.constants[op.b];
            switch (c) {
                .number => |n| try setRegPrimitive(frame_regs, op.a, JSValue.fromNumber(n)),
                .boolean => |b| try setRegPrimitive(frame_regs, op.a, JSValue.fromBool(b)),
                else => try loadConstSlow(allocator, frame, frame_regs, op),
            }
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .load_undefined => {
            try setRegPrimitive(frame_regs, code[ip].a, JSValue.UNDEFINED);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .new_object => {
            const op = code[ip];
            if (op.a >= frame_regs.len) return error.InvalidRegister;
            const slot = &frame_regs[op.a];
            if (needsDeinit(slot.*)) deinitSlot(slot);
            if (obj_pool_len > 0) {
                obj_pool_len -= 1;
                const box = obj_pool[obj_pool_len];
                box._count = 1;
                if (frame.interp) |itp| {
                    const oproto_val: JSValue = .{ .bits = abi_rt.zrt_object_proto_obj(itp) };
                    if (oproto_val.isObject()) {
                        box.value.prototype = &oproto_val.asObject().value;
                    } else {
                        box.value.prototype = null;
                    }
                } else {
                    box.value.prototype = null;
                }
                slot.* = JSValue.fromObject(box);
                frame.has_rc = true;
            } else {
                try newObjectSlow(allocator, frame, frame_regs, op);
            }
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .new_array => {
            const op = code[ip];
            if (op.a >= frame_regs.len) return error.InvalidRegister;
            const slot = &frame_regs[op.a];
            if (needsDeinit(slot.*)) deinitSlot(slot);
            if (arr_pool_len > 0) {
                arr_pool_len -= 1;
                const box = arr_pool[arr_pool_len];
                box._count = 1;
                const cap = @max(@as(usize, op.b), 4);
                if (box.value.items.capacity < cap) try box.value.reserve(cap);
                slot.* = JSValue.fromArray(box);
                frame.has_rc = true;
            } else {
                try newArraySlow(allocator, frame, frame_regs, op);
            }
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .get_prop => {
            const op_pc: u32 = @intCast(ip);
            const op = code[ip];
            const obj = try getRegister(frame_regs, op.b);
            const key = try constantKey(frame.block, op.c);
            const ic_idx = ((@intFromPtr(frame.block) >> 4) +% op_pc) & 255;
            const ic = &prop_ic[ic_idx];
            if (obj.isObject()) {
                const ZObj = zvalue.ZObject(JSValue);
                const box = obj.asObject();
                const is_global = if (frame.interp) |it| abi_rt.zrt_is_any_global_object(it, obj.bits) != 0 else false;
                if (!is_global and
                    ic.block == frame.block and
                    ic.pc == op_pc and
                    ic.shape_id == box.value.shape_id and
                    (box.value.shape_id & ZObj.DICT_SHAPE_BIT_CONST) == 0 and
                    !box.value.isDictionaryMode() and
                    box.value.cached_len == 0 and
                    ic.key_ptr == key.ptr and
                    ic.slot_idx < box.value.prop_count)
                {
                    const v = box.value.getSlotValue(ic.slot_idx);
                    if (!needsDeinit(v)) {
                        try setRegPrimitive(frame_regs, op.a, v);
                    } else {
                        try setRegValue(frame, frame_regs, op.a, v.retain());
                    }
                    ip += 1;
                    if (ip >= code.len) return error.MissingReturn;
                    continue :dispatch code[ip].opcode;
                }
            }
            try getPropSlow(allocator, frame, frame_regs, op, op_pc, obj, key, ic);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .set_prop => {
            const op_pc: u32 = @intCast(ip);
            const op = code[ip];
            const obj = try getRegister(frame_regs, op.a);
            const key = try constantKey(frame.block, op.b);
            const val = try getRegister(frame_regs, op.c);
            const ic_idx = ((@intFromPtr(frame.block) >> 4) +% op_pc) & 255;
            const ic = &prop_ic[ic_idx];
            if (obj.isObject()) {
                const ZObj = zvalue.ZObject(JSValue);
                const box = obj.asObject();
                const is_global = if (frame.interp) |it| abi_rt.zrt_is_any_global_object(it, obj.bits) != 0 else false;
                if (!is_global and
                    ic.block == frame.block and
                    ic.pc == op_pc and
                    ic.shape_id == box.value.shape_id and
                    (box.value.shape_id & (ZObj.DICT_SHAPE_BIT_CONST | ZObj.NON_WRITABLE_SHAPE_BIT_CONST)) == 0 and
                    !box.value.isDictionaryMode() and
                    box.value.cached_len == 0 and
                    !box.value.is_frozen and
                    ic.key_ptr == key.ptr and
                    ic.next_shape == 0 and
                    ic.slot_idx < box.value.prop_count)
                {
                    const slot_ptr = box.value.getSlotPtr(ic.slot_idx);
                    if (!needsDeinit(slot_ptr.*) and !needsDeinit(val)) {
                        slot_ptr.* = val;
                    } else {
                        const old = slot_ptr.*;
                        slot_ptr.* = val.retain();
                        old.deinit();
                    }
                    ip += 1;
                    if (ip >= code.len) return error.MissingReturn;
                    continue :dispatch code[ip].opcode;
                }
            }
            try setPropSlow(allocator, frame, op, op_pc, obj, key, val, ic);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .set_prop_transition => {
            const op_pc: u32 = @intCast(ip);
            const op = code[ip];
            const obj = try getRegister(frame_regs, op.a);
            const val = try getRegister(frame_regs, op.c);
            const ic_idx = ((@intFromPtr(frame.block) >> 4) +% op_pc) & 255;
            const ic = &prop_ic[ic_idx];
            if (obj.isObject()) {
                const ZObj = zvalue.ZObject(JSValue);
                const box = obj.asObject();
                const is_global = if (frame.interp) |it| abi_rt.zrt_is_any_global_object(it, obj.bits) != 0 else false;
                const slot = ic.slot_idx;
                if (!is_global and
                    ic.block == frame.block and
                    ic.pc == op_pc and
                    !box.value.isDictionaryMode() and
                    box.value.shape_id == ic.shape_id and
                    (box.value.shape_id & ZObj.DICT_SHAPE_BIT_CONST) == 0 and
                    box.value.cached_shape_id == ic.cached_shape_id and
                    box.value.prop_count == slot and
                    slot < box.value.cached_len and
                    !box.value.is_frozen and
                    box.value.is_extensible)
                {
                    const next_count: u16 = @intCast(slot + 1);
                    box.value.setAtSlot(slot, if (needsDeinit(val)) val.retain() else val);
                    box.value.prop_count = next_count;
                    box.value.shape_id = ic.next_shape;
                    if (next_count == box.value.cached_len) {
                        box.value.cached_len = 0;
                        box.value.cached_shape_id = 0;
                    }
                    ip += 1;
                    if (ip >= code.len) return error.MissingReturn;
                    continue :dispatch code[ip].opcode;
                }
            }
            const key = try constantKey(frame.block, op.b);
            try setPropSlow(allocator, frame, op, op_pc, obj, key, val, ic);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .get_elem => {
            const op = code[ip];
            const obj = try getRegister(frame_regs, op.b);
            const key_val = try getRegister(frame_regs, op.c);
            const result = try getElem(frame, allocator, obj, key_val);
            try setRegTracked(frame, frame_regs, op.a, result);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .get_elem_const => {
            const op = code[ip];
            const obj = try getRegister(frame_regs, op.b);
            if (obj.isArray() and op.c < frame.block.constants.len) {
                const c = frame.block.constants[op.c];
                if (c == .number) {
                    const idx: usize = @intFromFloat(c.number);
                    const arr = &obj.asArray().value;
                    if (arr.holey == null) {
                        if (idx < arr.items.items.len) {
                            const elem = arr.items.items[idx];
                            if (!needsDeinit(elem)) {
                                try setRegPrimitive(frame_regs, op.a, elem);
                            } else {
                                try setRegValue(frame, frame_regs, op.a, elem.retain());
                            }
                            ip += 1;
                            if (ip >= code.len) return error.MissingReturn;
                            continue :dispatch code[ip].opcode;
                        }
                    }
                }
            }
            try getElemConstSlow(allocator, frame, frame_regs, op, obj);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .set_elem => {
            const op = code[ip];
            const obj = try getRegister(frame_regs, op.a);
            const key_val = try getRegister(frame_regs, op.b);
            const val = try getRegister(frame_regs, op.c);
            try setElem(frame, allocator, obj, key_val, val);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .set_elem_const => {
            const op = code[ip];
            const obj = try getRegister(frame_regs, op.a);
            const val = try getRegister(frame_regs, op.c);
            const idx: usize = op.b;
            if (obj.isArray() and obj.asArray().value.holey == null and idx == obj.asArray().value.items.items.len) {
                const arr = &obj.asArray().value;
                const val_to_store = if (needsDeinit(val)) val.retain() else val;
                try arr.items.append(arr.allocator, val_to_store);
            } else {
                try setElemConstSlow(frame, allocator, obj, idx, val);
            }
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .load_null => {
            try setRegPrimitive(frame_regs, code[ip].a, JSValue.NULL);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .load_true => {
            try setRegPrimitive(frame_regs, code[ip].a, JSValue.fromBool(true));
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .load_false => {
            try setRegPrimitive(frame_regs, code[ip].a, JSValue.fromBool(false));
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .load_this => {
            const raw_bits: abi_rt.JsBits = if (frame.block.flags.is_arrow and frame.closure_env != null)
                abi_rt.zrt_env_resolve_this(frame.closure_env)
            else
                frame.this_value.bits;
            if (raw_bits == TDZ_THIS_BITS) {
                if (frame.interp) |it| {
                    return throwRtErr(it, true, "Must call super constructor in derived class before accessing 'this' or returning from derived constructor");
                }
                return error.UnsupportedOpcode;
            }
            const resolved: JSValue = .{ .bits = raw_bits };
            try setRegValue(frame, frame_regs, code[ip].a, resolved.retain());
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .move, .load_local, .store_local => {
            const op = code[ip];
            const v = try getRegister(frame_regs, op.b);
            if (!needsDeinit(v)) {
                try setRegPrimitive(frame_regs, op.a, v);
            } else {
                try setRegValue(frame, frame_regs, op.a, v.retain());
            }
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .load_global => {
            const op = code[ip];
            const env = frame.closure_env orelse return error.UnsupportedOpcode;
            const name = try constantKey(frame.block, op.b);
            const slot_idx = ((@intFromPtr(env) >> 4) +% (@intFromPtr(name.ptr) >> 3)) & 31;
            const entry = &global_cache[slot_idx];
            if (entry.env == env and entry.name_ptr == name.ptr and entry.struct_version == abi_rt.zrt_env_struct_version_ptr_global().*) {
                const v: JSValue = .{ .bits = entry.value_ptr.* };
                if (!needsDeinit(v)) {
                    try setRegPrimitive(frame_regs, op.a, v);
                } else {
                    try setRegValue(frame, frame_regs, op.a, v.retain());
                }
            } else {
                try loadGlobalSlow(frame, frame_regs, op, env, name, entry);
            }
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .store_global => {
            const op = code[ip];
            const env = frame.closure_env orelse return error.UnsupportedOpcode;
            const name = try constantKey(frame.block, op.a);
            const val = try getRegister(frame_regs, op.b);
            const slot_idx = ((@intFromPtr(env) >> 4) +% (@intFromPtr(name.ptr) >> 3)) & 31;
            const entry = &global_cache[slot_idx];
            if (op.c == 0 and entry.env == env and entry.name_ptr == name.ptr and entry.is_mutable and entry.struct_version == abi_rt.zrt_env_struct_version_ptr_global().*) {
                global_version +%= 1;
                const slot: *JSValue = @ptrCast(entry.value_ptr);
                if (!needsDeinit(slot.*) and !needsDeinit(val)) {
                    slot.* = val;
                } else {
                    const old = slot.*;
                    slot.* = val.retain();
                    old.deinit();
                }
            } else {
                try storeGlobalSlow(frame, env, name, val, entry, op.c);
            }
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .add => {
            const op = code[ip];
            const left = try getRegister(frame_regs, op.b);
            const right = try getRegister(frame_regs, op.c);
            if (left.isNumber() and right.isNumber()) {
                try setRegPrimitive(frame_regs, op.a, JSValue.fromNumberFast(left.asNumber() + right.asNumber()));
            } else {
                try addOp(frame, frame_regs, allocator, op);
            }
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .add_num => {
            try arithmetic(frame, frame_regs, code[ip], .add);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .sub_num => {
            try arithmetic(frame, frame_regs, code[ip], .sub);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .mul_num => {
            try arithmetic(frame, frame_regs, code[ip], .mul);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .div_num => {
            try arithmetic(frame, frame_regs, code[ip], .div);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .mod_num => {
            try arithmetic(frame, frame_regs, code[ip], .mod);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .pow_num => {
            try arithmetic(frame, frame_regs, code[ip], .pow);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .lt_num => {
            try comparison(frame, frame_regs, code[ip], .lt);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .gt_num => {
            try comparison(frame, frame_regs, code[ip], .gt);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .le_num => {
            try comparison(frame, frame_regs, code[ip], .le);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .ge_num => {
            try comparison(frame, frame_regs, code[ip], .ge);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .eq => {
            try comparison(frame, frame_regs, code[ip], .eq);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .ne => {
            try comparison(frame, frame_regs, code[ip], .ne);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .loose_eq => {
            try looseEquality(frame, frame_regs, code[ip], false);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .loose_ne => {
            try looseEquality(frame, frame_regs, code[ip], true);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .and_bits => {
            try bitwise(frame, frame_regs, code[ip], .bit_and);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .or_bits => {
            try bitwise(frame, frame_regs, code[ip], .bit_or);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .xor_bits => {
            try bitwise(frame, frame_regs, code[ip], .bit_xor);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .shl => {
            try bitwise(frame, frame_regs, code[ip], .shl);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .shr => {
            try bitwise(frame, frame_regs, code[ip], .shr);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .ushr => {
            try bitwise(frame, frame_regs, code[ip], .ushr);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .sub_local_const => {
            const op = code[ip];
            const left = try getRegister(frame_regs, op.b);
            if (op.c < frame.block.constants.len) {
                const c = frame.block.constants[op.c];
                if (left.isNumber() and c == .number) {
                    try setRegPrimitive(frame_regs, op.a, JSValue.fromNumberFast(left.asNumber() - c.number));
                } else {
                    try arithmeticLocalConst(allocator, frame, frame_regs, frame.block, op, .sub);
                }
            } else return error.InvalidConstant;
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .add_local_const => {
            const op = code[ip];
            const left = try getRegister(frame_regs, op.b);
            if (op.c < frame.block.constants.len) {
                const c = frame.block.constants[op.c];
                if (left.isNumber() and c == .number) {
                    try setRegPrimitive(frame_regs, op.a, JSValue.fromNumberFast(left.asNumber() + c.number));
                } else {
                    try addLocalConst(frame, frame_regs, allocator, frame.block, op);
                }
            } else return error.InvalidConstant;
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .lt_local_const => {
            const op = code[ip];
            const left = try getRegister(frame_regs, op.b);
            if (op.c < frame.block.constants.len) {
                const c = frame.block.constants[op.c];
                if (left.isNumber() and c == .number) {
                    try setRegPrimitive(frame_regs, op.a, JSValue.fromBool(left.asNumber() < c.number));
                } else {
                    try comparisonLocalConst(allocator, frame, frame_regs, frame.block, op, .lt);
                }
            } else return error.InvalidConstant;
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .gt_local_const => {
            try comparisonLocalConst(allocator, frame, frame_regs, frame.block, code[ip], .gt);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .le_local_const => {
            try comparisonLocalConst(allocator, frame, frame_regs, frame.block, code[ip], .le);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .ge_local_const => {
            try comparisonLocalConst(allocator, frame, frame_regs, frame.block, code[ip], .ge);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .eq_local_const => {
            const op = code[ip];
            const left = try getRegister(frame_regs, op.b);
            if (op.c < frame.block.constants.len) {
                const c = frame.block.constants[op.c];
                if (left.isNumber() and c == .number) {
                    try setRegPrimitive(frame_regs, op.a, JSValue.fromBool(left.asNumber() == c.number));
                } else {
                    try comparisonLocalConst(allocator, frame, frame_regs, frame.block, op, .eq);
                }
            } else return error.InvalidConstant;
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .jeq_local_const_false => {
            const op = code[ip];
            const consts = frame.block.constants;
            const cond = if (op.a < frame_regs.len and op.b < consts.len and frame_regs[op.a].isNumber() and consts[op.b] == .number)
                frame_regs[op.a].asNumber() == consts[op.b].number
            else
                try jcmpLocalConstSlow(allocator, frame, frame_regs, consts, op, .eq);
            ip += if (cond) 1 else op.c;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .jlt_local_const_false => {
            const op = code[ip];
            const consts = frame.block.constants;
            const cond = if (op.a < frame_regs.len and op.b < consts.len and frame_regs[op.a].isNumber() and consts[op.b] == .number)
                frame_regs[op.a].asNumber() < consts[op.b].number
            else
                try jcmpLocalConstSlow(allocator, frame, frame_regs, consts, op, .lt);
            ip += if (cond) 1 else op.c;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .jle_local_const_false => {
            const op = code[ip];
            const consts = frame.block.constants;
            const cond = if (op.a < frame_regs.len and op.b < consts.len and frame_regs[op.a].isNumber() and consts[op.b] == .number)
                frame_regs[op.a].asNumber() <= consts[op.b].number
            else
                try jcmpLocalConstSlow(allocator, frame, frame_regs, consts, op, .le);
            ip += if (cond) 1 else op.c;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .jgt_local_const_false => {
            const op = code[ip];
            const consts = frame.block.constants;
            const cond = if (op.a < frame_regs.len and op.b < consts.len and frame_regs[op.a].isNumber() and consts[op.b] == .number)
                frame_regs[op.a].asNumber() > consts[op.b].number
            else
                try jcmpLocalConstSlow(allocator, frame, frame_regs, consts, op, .gt);
            ip += if (cond) 1 else op.c;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .jge_local_const_false => {
            const op = code[ip];
            const consts = frame.block.constants;
            const cond = if (op.a < frame_regs.len and op.b < consts.len and frame_regs[op.a].isNumber() and consts[op.b] == .number)
                frame_regs[op.a].asNumber() >= consts[op.b].number
            else
                try jcmpLocalConstSlow(allocator, frame, frame_regs, consts, op, .ge);
            ip += if (cond) 1 else op.c;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .neg => {
            const op = code[ip];
            const src = try getRegister(frame_regs, op.b);
            if (!src.isNumber()) {
                if (frame.interp) |it| {
                    const nr = abi_rt.zrt_to_numeric(it, src.bits);
                    if (nr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(nr.err_code);
                    const n: JSValue = .{ .bits = nr.val };
                    defer n.deinit();
                    if (n.isBigInt()) {
                        const br = abi_rt.zrt_gc_new_bigint_negate(it, n.bits);
                        if (br.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(br.err_code);
                        try setRegTracked(frame, frame_regs, op.a, .{ .bits = br.val });
                    } else {
                        try setRegPrimitive(frame_regs, op.a, JSValue.fromNumber(-n.asNumber()));
                    }
                    ip += 1;
                    if (ip >= code.len) return error.MissingReturn;
                    continue :dispatch code[ip].opcode;
                }
                return error.UnsupportedOpcode;
            }
            try setRegPrimitive(frame_regs, op.a, JSValue.fromNumber(-src.asNumber()));
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .not => {
            const op = code[ip];
            const truthy = try isTruthy(frame_regs, op.b);
            try setRegPrimitive(frame_regs, op.a, JSValue.fromBool(!truthy));
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .not_bits => {
            try notBitsOp(frame, frame_regs, code[ip]);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .typeof => {
            const op = code[ip];
            const src = try getRegister(frame_regs, op.b);
            const t_str = if (frame.interp) |it| (if (abi_rt.zrt_is_function_prototype(it, src.bits) != 0) "function" else src.typeOf()) else src.typeOf();
            const str = try JSValue.newString(allocator, t_str);
            gcTrackIfInterp(frame, str);
            try setRegTracked(frame, frame_regs, op.a, str);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .typeof_global => {
            try typeofGlobal(allocator, frame, frame_regs, code[ip]);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .wide => {
            if (ip + 1 >= code.len) return error.InvalidConstant;
            const hi = code[ip];
            const lo = code[ip + 1];
            if (lo.opcode == .define_data_prop and hi.a == 0xFF) {
                const it = frame.interp orelse return error.UnsupportedOpcode;
                const obj = try getRegister(frame_regs, lo.a);
                const key = try getRegister(frame_regs, lo.b);
                const val = try getRegister(frame_regs, lo.c);
                const ec = abi_rt.zrt_define_data_prop(it, obj.bits, key.bits, val.bits);
                if (ec != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(ec);
                abi_rt.zrt_set_home_object(obj.bits, val.bits);
                ip += 2;
                if (ip >= code.len) return error.MissingReturn;
                continue :dispatch code[ip].opcode;
            }
            const wa: u16 = (@as(u16, hi.a) << 8) | lo.a;
            const wb: u16 = (@as(u16, hi.b) << 8) | lo.b;
            const wc: u16 = (@as(u16, hi.c) << 8) | lo.c;
            if (try execWideOp(allocator, frame, frame_regs, lo.opcode, wa, wb, wc)) |ret_val| {
                if (frame.has_rc) deinitFrameRegs(registers[frame.reg_base..reg_top]);
                if (frame.owns_this) frame.this_value.deinit();
                reg_top = frame.reg_base;
                reg_top_out.* = reg_top;
                if (catch_top > 0) {
                    while (catch_top > 0 and catch_stack[catch_top - 1].frame_idx >= frame_count - 1) catch_top -= 1;
                }
                restoreFrameState(frame, saved_realms[frame_count - 1]);
                const return_reg = frame.return_reg;
                frame_count -= 1;
                if (frame_count == 0) return ret_val;
                frame = &frames[frame_count - 1];
                code = frame.block.ops;
                ip = frame.pc;
                frame_regs = registers[frame.reg_base .. frame.reg_base + frame.block.register_count];
                if (!needsDeinit(ret_val)) {
                    try setRegPrimitive(frame_regs, return_reg, ret_val);
                } else {
                    try setRegValue(frame, frame_regs, return_reg, ret_val);
                }
                if (ip >= code.len) return error.MissingReturn;
                continue :dispatch code[ip].opcode;
            }
            ip += 2;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .jump_wide => {
            const op = code[ip];
            const target_ip: usize = (@as(usize, op.a) << 16) | (@as(usize, op.b) << 8) | op.c;
            if (target_ip >= code.len) return error.InvalidJump;
            ip = target_ip;
            continue :dispatch code[ip].opcode;
        },
        .jump => {
            const target_ip: usize = @intCast(try jumpTarget(frame.block, code[ip]));
            if (target_ip < ip) {
                const remaining_frames = MAX_FRAMES - frame_count;
                const limit_idx = @min(MAX_REGISTERS, frame.reg_base + remaining_frames * @as(usize, frame.block.register_count));
                ip = tryEnterOsr(&allocator, frame, frame_regs, prop_ic, target_ip, ip, registers.ptr + limit_idx);
            } else {
                ip = target_ip;
            }
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .jump_if_true => {
            const op = code[ip];
            const val = try getRegister(frame_regs, op.a);
            const truthy = if (val.isBool()) val.asBool() else try isTruthy(frame_regs, op.a);
            ip = if (truthy) @intCast(try jumpTarget(frame.block, op)) else ip + 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .jump_if_false => {
            const op = code[ip];
            const val = try getRegister(frame_regs, op.a);
            const truthy = if (val.isBool()) val.asBool() else try isTruthy(frame_regs, op.a);
            ip = if (!truthy) @intCast(try jumpTarget(frame.block, op)) else ip + 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .jump_if_not_nullish => {
            const op = code[ip];
            const val = try getRegister(frame_regs, op.a);
            ip = if (!val.isUndefined() and !val.isNull()) @intCast(try jumpTarget(frame.block, op)) else ip + 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .call => {
            const op = code[ip];
            const callee = try getRegister(frame_regs, op.b);
            const cache_slice: []codeblock.CallSiteCache = @constCast(frame.block.call_target_cache);
            if (op.c >= cache_slice.len) return error.InvalidRegister;
            const cache = &cache_slice[op.c];
            const arg_count = cache.arg_count;
            const start = @as(usize, op.b) + 1;
            const end = start + arg_count;
            if (end > frame_regs.len) return error.InvalidRegister;

            const hit = if (cache.callee) |cached| calleeMatches(cached, callee) else false;
            if (!hit) resolveCallCache(cache, callee);

            const this_value = if (cache.this_reg) |r| frame_regs[r] else JSValue.UNDEFINED;
            if (cache.target_block) |callee_block| {
                if (frame_count >= MAX_FRAMES) {
                    if (frame.interp) |it| {
                        const msg = "Maximum call stack size exceeded";
                        const ec = abi_rt.zrt_throw_err(it, 2, msg.ptr, msg.len);
                        return errFromRtCode(ec);
                    }
                    return error.StackOverflow;
                }
                const callee_reg_base = reg_top;
                const new_reg_top = callee_reg_base + callee_block.register_count;
                if (new_reg_top > MAX_REGISTERS) return error.OutOfMemory;

                if (new_reg_top > max_reg_water_mark) {
                    @memset(registers[max_reg_water_mark..new_reg_top], JSValue.UNDEFINED);
                    max_reg_water_mark = new_reg_top;
                }
                var callee_has_rc = false;
                const param_count = @min(arg_count, callee_block.param_count);
                if (param_count == 1) {
                    const v = frame_regs[start];
                    if (!needsDeinit(v)) {
                        registers[callee_reg_base] = v;
                    } else {
                        registers[callee_reg_base] = v.retain();
                        callee_has_rc = true;
                    }
                } else {
                    for (0..param_count) |i| {
                        const v = frame_regs[start + i].retain();
                        registers[callee_reg_base + i] = v;
                        if (needsDeinit(v)) callee_has_rc = true;
                    }
                }
                const local_count: usize = callee_block.local_count;
                if (param_count < local_count) {
                    @memset(registers[callee_reg_base + param_count .. callee_reg_base + local_count], JSValue.UNDEFINED);
                }
                if (!callee_block.jit_failed) {
                    const mut_cb = @constCast(callee_block);
                    mut_cb.call_count +%= 1;
                    if (mut_cb.jit_fn != null or mut_cb.call_count >= abi_jit.HOT_THRESHOLD) {
                        const cenv: ?*abi_rt.EnvHandle = if (cache.closure_env) |ce| @ptrCast(@alignCast(ce)) else frame.closure_env;
                        if (tryInvokeJit(allocator, mut_cb, cenv, registers, callee_reg_base, frame_count, frame_regs, start, arg_count, param_count, op.a, callee_has_rc)) {
                            ip += 1;
                            if (ip >= code.len) return error.MissingReturn;
                            continue :dispatch code[ip].opcode;
                        }
                    }
                }

                const base_cenv: ?*abi_rt.EnvHandle = if (cache.closure_env) |env| @ptrCast(@alignCast(env)) else null;
                const callee_this = if (callee_block.flags.lexical_this)
                    resolveLexicalThis(base_cenv)
                else
                    this_value;
                const cur_strict = if (frame.interp) |it| abi_rt.zrt_get_strict_mode(it) != 0 else false;
                if (callee_block.flags.is_strict) {
                    if (frame.interp) |it| abi_rt.zrt_set_strict_mode(it, 1);
                }
                const prev_realm: ?*anyopaque = if (frame.interp) |it| abi_rt.zrt_enter_fn_realm(it, callee.bits) else null;
                const needs_env = callee_block.capture_count > 0 or callee_block.flags.has_dynamic_scope or (!callee_block.flags.is_arrow and (callee_block.flags.has_nested_fn or callee_block.flags.needs_arguments));
                frame.pc = @intCast(ip + 1);
                frames[frame_count] = CallFrame{
                    .block = callee_block,
                    .pc = 0,
                    .reg_base = @intCast(callee_reg_base),
                    .this_value = callee_this,
                    .new_target = JSValue.UNDEFINED,
                    .args_ptr = if (arg_count > 0) frame_regs.ptr + start else null,
                    .args_count = arg_count,
                    .closure_env = if (needs_env) try allocCapturedEnv(allocator, frame.interp, base_cenv, callee_this, callee_block, true) else base_cenv,
                    .has_rc = callee_has_rc,
                    .return_reg = op.a,
                    .interp = if (cache.interp) |itp| @ptrCast(@alignCast(itp)) else null,
                    .saved_strict = cur_strict,
                };
                saved_realms[frame_count] = .{ .realm = prev_realm, .active = frame.interp != null };
                frame = &frames[frame_count];
                frame_count += 1;
                reg_top = new_reg_top;
                reg_top_out.* = new_reg_top;
                code = callee_block.ops;
                ip = 0;
                frame_regs = registers[callee_reg_base .. callee_reg_base + callee_block.register_count];
                if (ip >= code.len) return error.MissingReturn;
                continue :dispatch code[0].opcode;
            } else {
                frame_count_ptr.* = frame_count;
                reg_top_ptr.* = reg_top;
                try callNativeFallback(allocator, frame, frame_regs, op.a, callee, this_value, frame_regs[start..end]);
                ip += 1;
                if (ip >= code.len) return error.MissingReturn;
                continue :dispatch code[ip].opcode;
            }
        },
        .call_global => {
            const op = code[ip];
            const cache_slice: []codeblock.CallSiteCache = @constCast(frame.block.call_target_cache);
            if (op.c >= cache_slice.len) return error.InvalidRegister;
            const cache = &cache_slice[op.c];
            const arg_count = cache.arg_count;
            const start = @as(usize, op.b) + 1;
            const end = start + arg_count;
            if (end > frame_regs.len) return error.InvalidRegister;

            const gname = cache.global_name orelse return error.InvalidConstant;
            const env = frame.closure_env orelse return error.UnsupportedOpcode;
            if (cache.callee == null or cache.global_version != global_version) {
                try resolveCallGlobalCache(frame, cache, env, gname);
            }
            const callee = cache.callee.?;
            if (cache.target_block) |callee_block| {
                if (frame_count >= MAX_FRAMES) {
                    if (frame.interp) |it| {
                        const msg = "Maximum call stack size exceeded";
                        const ec = abi_rt.zrt_throw_err(it, 2, msg.ptr, msg.len);
                        return errFromRtCode(ec);
                    }
                    return error.StackOverflow;
                }
                const callee_reg_base = reg_top;
                const new_reg_top = callee_reg_base + callee_block.register_count;
                if (new_reg_top > MAX_REGISTERS) return error.OutOfMemory;

                if (new_reg_top > max_reg_water_mark) {
                    @memset(registers[max_reg_water_mark..new_reg_top], JSValue.UNDEFINED);
                    max_reg_water_mark = new_reg_top;
                }
                var callee_has_rc = false;
                const param_count = @min(arg_count, callee_block.param_count);
                if (param_count == 1) {
                    const v = frame_regs[start];
                    if (!needsDeinit(v)) {
                        registers[callee_reg_base] = v;
                    } else {
                        registers[callee_reg_base] = v.retain();
                        callee_has_rc = true;
                    }
                } else {
                    for (0..param_count) |i| {
                        const v = frame_regs[start + i].retain();
                        registers[callee_reg_base + i] = v;
                        if (needsDeinit(v)) callee_has_rc = true;
                    }
                }
                const local_count: usize = callee_block.local_count;
                if (param_count < local_count) {
                    @memset(registers[callee_reg_base + param_count .. callee_reg_base + local_count], JSValue.UNDEFINED);
                }
                if (!callee_block.jit_failed) {
                    const mut_cb = @constCast(callee_block);
                    mut_cb.call_count +%= 1;
                    if (mut_cb.jit_fn != null or mut_cb.call_count >= abi_jit.HOT_THRESHOLD) {
                        const cenv: ?*abi_rt.EnvHandle = if (cache.closure_env) |ce| @ptrCast(@alignCast(ce)) else frame.closure_env;
                        if (tryInvokeJit(allocator, mut_cb, cenv, registers, callee_reg_base, frame_count, frame_regs, start, arg_count, param_count, op.a, callee_has_rc)) {
                            ip += 1;
                            if (ip >= code.len) return error.MissingReturn;
                            continue :dispatch code[ip].opcode;
                        }
                    }
                }

                const base_cenv: ?*abi_rt.EnvHandle = if (cache.closure_env) |cenv| @ptrCast(@alignCast(cenv)) else null;
                const callee_this = if (callee_block.flags.lexical_this)
                    resolveLexicalThis(base_cenv)
                else
                    JSValue.UNDEFINED;
                const cur_strict = if (frame.interp) |it| abi_rt.zrt_get_strict_mode(it) != 0 else false;
                if (callee_block.flags.is_strict) {
                    if (frame.interp) |it| abi_rt.zrt_set_strict_mode(it, 1);
                }
                const prev_realm: ?*anyopaque = if (frame.interp) |it| abi_rt.zrt_enter_fn_realm(it, callee.bits) else null;
                const needs_env = callee_block.capture_count > 0 or callee_block.flags.has_dynamic_scope or (!callee_block.flags.is_arrow and (callee_block.flags.has_nested_fn or callee_block.flags.needs_arguments));
                frame.pc = @intCast(ip + 1);
                frames[frame_count] = CallFrame{
                    .block = callee_block,
                    .pc = 0,
                    .reg_base = @intCast(callee_reg_base),
                    .this_value = callee_this,
                    .new_target = JSValue.UNDEFINED,
                    .args_ptr = if (arg_count > 0) frame_regs.ptr + start else null,
                    .args_count = arg_count,
                    .closure_env = if (needs_env) try allocCapturedEnv(allocator, frame.interp, base_cenv, callee_this, callee_block, true) else base_cenv,
                    .has_rc = callee_has_rc,
                    .return_reg = op.a,
                    .interp = if (cache.interp) |itp| @ptrCast(@alignCast(itp)) else null,
                    .saved_strict = cur_strict,
                };
                saved_realms[frame_count] = .{ .realm = prev_realm, .active = frame.interp != null };
                frame = &frames[frame_count];
                frame_count += 1;
                reg_top = new_reg_top;
                reg_top_out.* = new_reg_top;
                code = callee_block.ops;
                ip = 0;
                frame_regs = registers[callee_reg_base .. callee_reg_base + callee_block.register_count];
                if (ip >= code.len) return error.MissingReturn;
                continue :dispatch code[0].opcode;
            } else {
                frame_count_ptr.* = frame_count;
                reg_top_ptr.* = reg_top;
                try callNativeFallback(allocator, frame, frame_regs, op.a, callee, JSValue.UNDEFINED, frame_regs[start..end]);
                ip += 1;
                if (ip >= code.len) return error.MissingReturn;
                continue :dispatch code[ip].opcode;
            }
        },
        .tail_call => {
            const op = code[ip];
            const callee = try getRegister(frame_regs, op.b);
            const cache_slice: []codeblock.CallSiteCache = @constCast(frame.block.call_target_cache);
            if (op.c >= cache_slice.len) return error.InvalidRegister;
            const cache = &cache_slice[op.c];
            const arg_count = cache.arg_count;
            const start = @as(usize, op.b) + 1;
            const end = start + arg_count;
            if (end > frame_regs.len) return error.InvalidRegister;

            const hit = if (cache.callee) |cached| calleeMatches(cached, callee) else false;
            if (!hit) resolveCallCache(cache, callee);

            const this_value = if (cache.this_reg) |r| frame_regs[r] else JSValue.UNDEFINED;
            if (cache.target_block) |callee_block| {
                const callee_reg_base: usize = frame.reg_base;
                const new_reg_top = callee_reg_base + callee_block.register_count;
                if (new_reg_top > MAX_REGISTERS) return error.OutOfMemory;

                const param_count = @min(arg_count, callee_block.param_count);
                var stack_args: [32]JSValue = undefined;
                var heap_args: ?[]JSValue = null;
                defer if (heap_args) |ha| allocator.free(ha);
                const tmp_args: []JSValue = if (param_count <= 32)
                    stack_args[0..param_count]
                else blk_ha: {
                    const ha = try allocator.alloc(JSValue, param_count);
                    heap_args = ha;
                    break :blk_ha ha;
                };
                var callee_has_rc = false;
                for (0..param_count) |i| {
                    const v = frame_regs[start + i];
                    if (!needsDeinit(v)) {
                        tmp_args[i] = v;
                    } else {
                        tmp_args[i] = v.retain();
                        callee_has_rc = true;
                    }
                }
                const base_cenv: ?*abi_rt.EnvHandle = if (cache.closure_env) |env| @ptrCast(@alignCast(env)) else null;
                const new_owns_this = !callee_block.flags.lexical_this and needsDeinit(this_value);
                const callee_this = if (callee_block.flags.lexical_this)
                    resolveLexicalThis(base_cenv)
                else if (new_owns_this)
                    this_value.retain()
                else
                    this_value;

                // Tear down the outgoing frame in-place (preserving return_reg & saved_strict).
                if (frame.has_rc) deinitFrameRegs(registers[callee_reg_base..reg_top]);
                if (frame.owns_this) {
                    frame.this_value.deinit();
                    frame.owns_this = false;
                }
                if (catch_top > 0) {
                    while (catch_top > 0 and catch_stack[catch_top - 1].frame_idx >= frame_count - 1) catch_top -= 1;
                }

                if (new_reg_top > max_reg_water_mark) {
                    @memset(registers[max_reg_water_mark..new_reg_top], JSValue.UNDEFINED);
                    max_reg_water_mark = new_reg_top;
                }
                for (0..param_count) |i| {
                    registers[callee_reg_base + i] = tmp_args[i];
                }
                const clear_end = @max(new_reg_top, reg_top);
                if (callee_reg_base + param_count < clear_end) {
                    @memset(registers[callee_reg_base + param_count .. clear_end], JSValue.UNDEFINED);
                }
                reg_top = new_reg_top;
                reg_top_out.* = new_reg_top;

                const saved_return_reg = frame.return_reg;
                const saved_strict = frame.saved_strict;
                if (callee_block.flags.is_strict) {
                    if (frame.interp) |it| abi_rt.zrt_set_strict_mode(it, 1);
                }
                const next_interp: ?*abi_rt.RtHandle = if (cache.interp) |itp| @ptrCast(@alignCast(itp)) else frame.interp;
                if (next_interp) |it| _ = abi_rt.zrt_enter_fn_realm(it, callee.bits);
                const needs_env = callee_block.capture_count > 0 or callee_block.flags.has_dynamic_scope or (!callee_block.flags.is_arrow and (callee_block.flags.has_nested_fn or callee_block.flags.needs_arguments));
                frame.* = CallFrame{
                    .block = callee_block,
                    .pc = 0,
                    .reg_base = @intCast(callee_reg_base),
                    .this_value = callee_this,
                    .closure_env = if (needs_env) try allocCapturedEnv(allocator, next_interp, base_cenv, callee_this, callee_block, true) else base_cenv,
                    .has_rc = callee_has_rc,
                    .return_reg = saved_return_reg,
                    .interp = next_interp,
                    .saved_strict = saved_strict,
                    .owns_this = new_owns_this,
                };
                code = callee_block.ops;
                ip = 0;
                frame_regs = registers[callee_reg_base .. callee_reg_base + callee_block.register_count];
                if (ip >= code.len) return error.MissingReturn;
                continue :dispatch code[0].opcode;
            } else {
                frame_count_ptr.* = frame_count;
                reg_top_ptr.* = reg_top;
                frame_count_ptr.* = frame_count;
                reg_top_ptr.* = reg_top;
                try callNativeFallback(allocator, frame, frame_regs, op.a, callee, this_value, frame_regs[start..end]);
                const raw_val = try getRegister(frame_regs, op.a);
                const is_prim = !needsDeinit(raw_val);
                const val = if (is_prim) raw_val else raw_val.retain();
                if (frame.has_rc) deinitFrameRegs(registers[frame.reg_base..reg_top]);
                if (frame.owns_this) frame.this_value.deinit();
                reg_top = frame.reg_base;
                reg_top_out.* = reg_top;
                if (catch_top > 0) {
                    while (catch_top > 0 and catch_stack[catch_top - 1].frame_idx >= frame_count - 1) catch_top -= 1;
                }
                restoreFrameState(frame, saved_realms[frame_count - 1]);
                const return_reg = frame.return_reg;
                frame_count -= 1;
                if (frame_count == 0) return val;
                frame = &frames[frame_count - 1];
                code = frame.block.ops;
                ip = frame.pc;
                frame_regs = registers[frame.reg_base .. frame.reg_base + frame.block.register_count];
                if (is_prim) {
                    try setRegPrimitive(frame_regs, return_reg, val);
                } else {
                    try setRegValue(frame, frame_regs, return_reg, val);
                }
                if (ip >= code.len) return error.MissingReturn;
                continue :dispatch code[ip].opcode;
            }
        },
        .tail_call_global => {
            const op = code[ip];
            const cache_slice: []codeblock.CallSiteCache = @constCast(frame.block.call_target_cache);
            if (op.c >= cache_slice.len) return error.InvalidRegister;
            const cache = &cache_slice[op.c];
            const arg_count = cache.arg_count;
            const start = @as(usize, op.b) + 1;
            const end = start + arg_count;
            if (end > frame_regs.len) return error.InvalidRegister;

            const gname = cache.global_name orelse return error.InvalidConstant;
            const env = frame.closure_env orelse return error.UnsupportedOpcode;
            if (cache.callee == null or cache.global_version != global_version) {
                try resolveCallGlobalCache(frame, cache, env, gname);
            }
            const callee = cache.callee.?;
            if (cache.target_block) |callee_block| {
                const callee_reg_base: usize = frame.reg_base;
                const new_reg_top = callee_reg_base + callee_block.register_count;
                if (new_reg_top > MAX_REGISTERS) return error.OutOfMemory;

                const param_count = @min(arg_count, callee_block.param_count);
                var stack_args: [32]JSValue = undefined;
                var heap_args: ?[]JSValue = null;
                defer if (heap_args) |ha| allocator.free(ha);
                const tmp_args: []JSValue = if (param_count <= 32)
                    stack_args[0..param_count]
                else blk_ha: {
                    const ha = try allocator.alloc(JSValue, param_count);
                    heap_args = ha;
                    break :blk_ha ha;
                };
                var callee_has_rc = false;
                for (0..param_count) |i| {
                    const v = frame_regs[start + i];
                    if (!needsDeinit(v)) {
                        tmp_args[i] = v;
                    } else {
                        tmp_args[i] = v.retain();
                        callee_has_rc = true;
                    }
                }
                const base_cenv: ?*abi_rt.EnvHandle = if (cache.closure_env) |cenv| @ptrCast(@alignCast(cenv)) else null;
                const callee_this = if (callee_block.flags.lexical_this)
                    resolveLexicalThis(base_cenv)
                else
                    JSValue.UNDEFINED;

                if (frame.has_rc) deinitFrameRegs(registers[callee_reg_base..reg_top]);
                if (frame.owns_this) {
                    frame.this_value.deinit();
                    frame.owns_this = false;
                }
                if (catch_top > 0) {
                    while (catch_top > 0 and catch_stack[catch_top - 1].frame_idx >= frame_count - 1) catch_top -= 1;
                }

                if (new_reg_top > max_reg_water_mark) {
                    @memset(registers[max_reg_water_mark..new_reg_top], JSValue.UNDEFINED);
                    max_reg_water_mark = new_reg_top;
                }
                for (0..param_count) |i| {
                    registers[callee_reg_base + i] = tmp_args[i];
                }
                const clear_end = @max(new_reg_top, reg_top);
                if (callee_reg_base + param_count < clear_end) {
                    @memset(registers[callee_reg_base + param_count .. clear_end], JSValue.UNDEFINED);
                }
                reg_top = new_reg_top;
                reg_top_out.* = new_reg_top;

                const saved_return_reg = frame.return_reg;
                const saved_strict = frame.saved_strict;
                if (callee_block.flags.is_strict) {
                    if (frame.interp) |it| abi_rt.zrt_set_strict_mode(it, 1);
                }
                const next_interp: ?*abi_rt.RtHandle = if (cache.interp) |itp| @ptrCast(@alignCast(itp)) else frame.interp;
                if (next_interp) |it| _ = abi_rt.zrt_enter_fn_realm(it, callee.bits);
                const needs_env = callee_block.capture_count > 0 or callee_block.flags.has_dynamic_scope or (!callee_block.flags.is_arrow and (callee_block.flags.has_nested_fn or callee_block.flags.needs_arguments));
                frame.* = CallFrame{
                    .block = callee_block,
                    .pc = 0,
                    .reg_base = @intCast(callee_reg_base),
                    .this_value = callee_this,
                    .closure_env = if (needs_env) try allocCapturedEnv(allocator, next_interp, base_cenv, callee_this, callee_block, true) else base_cenv,
                    .has_rc = callee_has_rc,
                    .return_reg = saved_return_reg,
                    .interp = next_interp,
                    .saved_strict = saved_strict,
                    .owns_this = false,
                };
                code = callee_block.ops;
                ip = 0;
                frame_regs = registers[callee_reg_base .. callee_reg_base + callee_block.register_count];
                if (ip >= code.len) return error.MissingReturn;
                continue :dispatch code[0].opcode;
            } else {
                frame_count_ptr.* = frame_count;
                reg_top_ptr.* = reg_top;
                frame_count_ptr.* = frame_count;
                reg_top_ptr.* = reg_top;
                try callNativeFallback(allocator, frame, frame_regs, op.a, callee, JSValue.UNDEFINED, frame_regs[start..end]);
                const raw_val = try getRegister(frame_regs, op.a);
                const is_prim = !needsDeinit(raw_val);
                const val = if (is_prim) raw_val else raw_val.retain();
                if (frame.has_rc) deinitFrameRegs(registers[frame.reg_base..reg_top]);
                if (frame.owns_this) frame.this_value.deinit();
                reg_top = frame.reg_base;
                reg_top_out.* = reg_top;
                if (catch_top > 0) {
                    while (catch_top > 0 and catch_stack[catch_top - 1].frame_idx >= frame_count - 1) catch_top -= 1;
                }
                restoreFrameState(frame, saved_realms[frame_count - 1]);
                const return_reg = frame.return_reg;
                frame_count -= 1;
                if (frame_count == 0) return val;
                frame = &frames[frame_count - 1];
                code = frame.block.ops;
                ip = frame.pc;
                frame_regs = registers[frame.reg_base .. frame.reg_base + frame.block.register_count];
                if (is_prim) {
                    try setRegPrimitive(frame_regs, return_reg, val);
                } else {
                    try setRegValue(frame, frame_regs, return_reg, val);
                }
                if (ip >= code.len) return error.MissingReturn;
                continue :dispatch code[ip].opcode;
            }
        },
        .return_value => {
            const raw_val = try getRegister(frame_regs, code[ip].a);
            const is_prim = !needsDeinit(raw_val);
            const val = if (is_prim) raw_val else raw_val.retain();
            if (frame.has_rc) deinitFrameRegs(registers[frame.reg_base..reg_top]);
            if (frame.owns_this) frame.this_value.deinit();
            reg_top = frame.reg_base;
            reg_top_out.* = reg_top;
            if (catch_top > 0) {
                while (catch_top > 0 and catch_stack[catch_top - 1].frame_idx >= frame_count - 1) catch_top -= 1;
            }
            restoreFrameState(frame, saved_realms[frame_count - 1]);
            const return_reg = frame.return_reg;
            frame_count -= 1;
            if (frame_count == 0) return val;
            frame = &frames[frame_count - 1];
            code = frame.block.ops;
            ip = frame.pc;
            frame_regs = registers[frame.reg_base .. frame.reg_base + frame.block.register_count];
            if (is_prim) {
                try setRegPrimitive(frame_regs, return_reg, val);
            } else {
                try setRegValue(frame, frame_regs, return_reg, val);
            }
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .return_undefined => {
            if (frame.has_rc) deinitFrameRegs(registers[frame.reg_base..reg_top]);
            if (frame.owns_this) frame.this_value.deinit();
            reg_top = frame.reg_base;
            reg_top_out.* = reg_top;
            if (catch_top > 0) {
                while (catch_top > 0 and catch_stack[catch_top - 1].frame_idx >= frame_count - 1) catch_top -= 1;
            }
            restoreFrameState(frame, saved_realms[frame_count - 1]);
            const return_reg = frame.return_reg;
            frame_count -= 1;
            if (frame_count == 0) return JSValue.UNDEFINED;
            frame = &frames[frame_count - 1];
            code = frame.block.ops;
            ip = frame.pc;
            frame_regs = registers[frame.reg_base .. frame.reg_base + frame.block.register_count];
            try setRegPrimitive(frame_regs, return_reg, JSValue.UNDEFINED);
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .load_bigint => {
            const op = code[ip];
            const it = frame.interp orelse return error.UnsupportedOpcode;
            if (op.b >= frame.block.constants.len) return error.InvalidConstant;
            const c = frame.block.constants[op.b];
            if (c != .bigint) return error.InvalidConstant;
            const cr = abi_rt.zrt_new_bigint(it, c.bigint.ptr, c.bigint.len);
            if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(cr.err_code);
            try setRegTracked(frame, frame_regs, op.a, .{ .bits = cr.val });
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .new_regex => {
            const op = code[ip];
            const it = frame.interp orelse return error.UnsupportedOpcode;
            if (op.b >= frame.block.constants.len or op.c >= frame.block.constants.len) return error.InvalidConstant;
            const cp = frame.block.constants[op.b];
            const cf = frame.block.constants[op.c];
            if (cp != .string or cf != .string) return error.InvalidConstant;
            const cr = abi_rt.zrt_new_regex(it, cp.string.ptr, cp.string.len, cf.string.ptr, cf.string.len);
            if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(cr.err_code);
            try setRegTracked(frame, frame_regs, op.a, .{ .bits = cr.val });
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .delete_prop => {
            const op = code[ip];
            const it = frame.interp orelse return error.UnsupportedOpcode;
            if (op.c >= frame.block.constants.len) return error.InvalidConstant;
            const c = frame.block.constants[op.c];
            if (c != .property_key) return error.InvalidConstant;
            const obj = try getRegister(frame_regs, op.b);
            const ec = abi_rt.zrt_delete_prop(it, obj.bits, c.property_key.ptr, c.property_key.len);
            if (ec != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(ec);
            try setRegister(frame_regs, op.a, JSValue.fromBool(true));
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .delete_elem => {
            const op = code[ip];
            const it = frame.interp orelse return error.UnsupportedOpcode;
            const obj = try getRegister(frame_regs, op.b);
            const key = try getRegister(frame_regs, op.c);
            const ec = abi_rt.zrt_delete_elem(it, obj.bits, key.bits);
            if (ec != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(ec);
            try setRegister(frame_regs, op.a, JSValue.fromBool(true));
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .instanceof_op => {
            const op = code[ip];
            const it = frame.interp orelse return error.UnsupportedOpcode;
            const lhs = try getRegister(frame_regs, op.b);
            const rhs = try getRegister(frame_regs, op.c);
            const cr = abi_rt.zrt_instanceof(it, lhs.bits, rhs.bits);
            if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(cr.err_code);
            try setRegTracked(frame, frame_regs, op.a, .{ .bits = cr.val });
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .in_op => {
            const op = code[ip];
            const it = frame.interp orelse return error.UnsupportedOpcode;
            const lhs = try getRegister(frame_regs, op.b);
            const rhs = try getRegister(frame_regs, op.c);
            const cr = abi_rt.zrt_in_op(it, lhs.bits, rhs.bits);
            if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(cr.err_code);
            try setRegTracked(frame, frame_regs, op.a, .{ .bits = cr.val });
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .get_template_obj => {
            const op = code[ip];
            const it = frame.interp orelse return error.UnsupportedOpcode;
            if (op.b >= frame.block.constants.len) return error.InvalidConstant;
            const c = frame.block.constants[op.b];
            if (c != .template_obj) return error.InvalidConstant;
            const cr = abi_rt.zrt_get_template_object(it, c.template_obj.site_key, c.template_obj.packed_data.ptr, c.template_obj.packed_data.len);
            if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(cr.err_code);
            try setRegTracked(frame, frame_regs, op.a, .{ .bits = cr.val });
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .array_push => {
            const op = code[ip];
            const arr = try getRegister(frame_regs, op.a);
            const val = try getRegister(frame_regs, op.b);
            if (!arr.isArray()) return error.UnsupportedOpcode;
            _ = try arr.asArray().value.push(if (needsDeinit(val)) val.retain() else val);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .array_push_hole => {
            const op = code[ip];
            const it = frame.interp orelse return error.UnsupportedOpcode;
            const arr = try getRegister(frame_regs, op.a);
            const ec = abi_rt.zrt_array_push_hole(it, arr.bits);
            if (ec != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(ec);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .array_push_spread => {
            const op = code[ip];
            const it = frame.interp orelse return error.UnsupportedOpcode;
            const arr = try getRegister(frame_regs, op.a);
            const iterable = try getRegister(frame_regs, op.b);
            const ec = abi_rt.zrt_array_push_spread(it, arr.bits, iterable.bits);
            if (ec != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(ec);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .call_spread => {
            const op = code[ip];
            const callee = try getRegister(frame_regs, op.b);
            const args_arr = try getRegister(frame_regs, op.b + 1);
            if (!args_arr.isArray()) return error.UnsupportedOpcode;
            const cache_slice = frame.block.call_target_cache;
            if (op.c >= cache_slice.len) return error.InvalidRegister;
            const cache = &cache_slice[op.c];
            const this_value = if (cache.this_reg) |r| frame_regs[r] else JSValue.UNDEFINED;
            frame_count_ptr.* = frame_count;
            reg_top_ptr.* = reg_top;
            try callNativeFallback(allocator, frame, frame_regs, op.a, callee, this_value, args_arr.asArray().value.toSlice());
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .new_spread => {
            const op = code[ip];
            const it = frame.interp orelse return error.UnsupportedOpcode;
            const callee = try getRegister(frame_regs, op.b);
            const args_arr = try getRegister(frame_regs, op.c);
            if (!args_arr.isArray()) return error.UnsupportedOpcode;
            const slice = args_arr.asArray().value.toSlice();
            const args_ptr: ?[*]const abi_rt.JsBits = if (slice.len > 0) @ptrCast(slice.ptr) else null;
            const cr = abi_rt.zrt_construct_value(it, callee.bits, args_ptr, slice.len);
            if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(cr.err_code);
            try setRegTracked(frame, frame_regs, op.a, .{ .bits = cr.val });
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .copy_data_props => {
            const op = code[ip];
            const it = frame.interp orelse return error.UnsupportedOpcode;
            const target = try getRegister(frame_regs, op.a);
            const source = try getRegister(frame_regs, op.b);
            const excluded = try getRegister(frame_regs, op.c);
            const ec = abi_rt.zrt_copy_data_props(it, target.bits, source.bits, excluded.bits);
            if (ec != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(ec);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .define_getter => {
            const op = code[ip];
            const it = frame.interp orelse return error.UnsupportedOpcode;
            const obj = try getRegister(frame_regs, op.a);
            const key = try getRegister(frame_regs, op.b);
            const fn_val = try getRegister(frame_regs, op.c);
            const ec = abi_rt.zrt_define_accessor(it, obj.bits, key.bits, fn_val.bits, 0);
            if (ec != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(ec);
            abi_rt.zrt_set_home_object(obj.bits, fn_val.bits);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .define_setter => {
            const op = code[ip];
            const it = frame.interp orelse return error.UnsupportedOpcode;
            const obj = try getRegister(frame_regs, op.a);
            const key = try getRegister(frame_regs, op.b);
            const fn_val = try getRegister(frame_regs, op.c);
            const ec = abi_rt.zrt_define_accessor(it, obj.bits, key.bits, fn_val.bits, 1);
            if (ec != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(ec);
            abi_rt.zrt_set_home_object(obj.bits, fn_val.bits);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .set_proto => {
            const op = code[ip];
            const it = frame.interp orelse return error.UnsupportedOpcode;
            const obj = try getRegister(frame_regs, op.a);
            const proto = try getRegister(frame_regs, op.b);
            const ec = abi_rt.zrt_set_proto(it, obj.bits, proto.bits);
            if (ec != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(ec);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .array_slice => {
            const op = code[ip];
            const it = frame.interp orelse return error.UnsupportedOpcode;
            const arr = try getRegister(frame_regs, op.b);
            if (op.c >= frame.block.constants.len) return error.InvalidConstant;
            const c = frame.block.constants[op.c];
            if (c != .number) return error.InvalidConstant;
            const start_idx: usize = @intFromFloat(c.number);
            const cr = abi_rt.zrt_array_slice_from(it, arr.bits, start_idx);
            if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(cr.err_code);
            try setRegTracked(frame, frame_regs, op.a, .{ .bits = cr.val });
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .define_data_prop => {
            const op = code[ip];
            const it = frame.interp orelse return error.UnsupportedOpcode;
            const obj = try getRegister(frame_regs, op.a);
            const key = try getRegister(frame_regs, op.b);
            const val = try getRegister(frame_regs, op.c);
            const ec = abi_rt.zrt_define_data_prop(it, obj.bits, key.bits, val.bits);
            if (ec != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(ec);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .make_closure => {
            try makeClosureOp(frame, frame_regs, code[ip]);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .iter_init => {
            try iterInitOp(allocator, frame, frame_regs, code[ip]);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .iter_next => {
            try iterNextOp(allocator, frame, frame_regs, code[ip]);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .iter_end => {
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .iter_close => {
            const op = code[ip];
            if (frame.interp) |it| {
                const iter_val = try getRegister(frame_regs, op.a);
                if (op.b == 3 or op.b == 4) {
                    const is_abrupt_u8: u8 = if (op.b == 4) 1 else 0;
                    const cr = abi_rt.zrt_async_iter_close(it, iter_val.bits, is_abrupt_u8);
                    if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(cr.err_code);
                    try setRegTracked(frame, frame_regs, op.c, .{ .bits = cr.val });
                } else {
                    const is_abrupt = (op.b == 1) or (op.b == 2 and op.c < frame_regs.len and frame_regs[op.c].isNumber() and frame_regs[op.c].asNumber() == 1.0);
                    const ec = abi_rt.zrt_iter_close(it, iter_val.bits);
                    if (ec != @backingInt(abi_rt.ErrCode.ok)) {
                        if (is_abrupt) {
                            // ECMA-262 7.4.6 IteratorClose: abrupt completion always wins over return() errors.
                            var discarded: abi_rt.JsBits = 0;
                            if (abi_rt.zrt_take_pending_exception(it, &discarded) != 0) {
                                var dv: JSValue = .{ .bits = discarded };
                                deinitSlot(&dv);
                            }
                        } else {
                            return errFromRtCode(ec);
                        }
                    }
                }
            }
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .for_in_keys => {
            const op = code[ip];
            const it = frame.interp orelse return error.UnsupportedOpcode;
            const obj = try getRegister(frame_regs, op.b);
            const cr = abi_rt.zrt_for_in_keys(it, obj.bits);
            if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(cr.err_code);
            try setRegTracked(frame, frame_regs, op.a, .{ .bits = cr.val });
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .load_new_target => {
            const op = code[ip];
            if (frame.block.flags.is_arrow and frame.closure_env != null) {
                const nt: JSValue = .{ .bits = abi_rt.zrt_env_resolve_new_target(frame.closure_env.?) };
                try setRegTracked(frame, frame_regs, op.a, nt);
            } else {
                try setRegTracked(frame, frame_regs, op.a, frame.new_target.retain());
            }
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .load_arguments => {
            const op = code[ip];
            const it = frame.interp orelse return error.UnsupportedOpcode;
            const ap: ?[*]const abi_rt.JsBits = if (frame.args_count > 0 and frame.args_ptr != null) @ptrCast(frame.args_ptr.?) else null;
            const cr = abi_rt.zrt_make_arguments(it, ap, frame.args_count);
            if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(cr.err_code);
            try setRegTracked(frame, frame_regs, op.a, .{ .bits = cr.val });
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .load_rest_args => {
            const op = code[ip];
            const it = frame.interp orelse return error.UnsupportedOpcode;
            const start_idx: usize = op.b;
            const arr_cr = abi_rt.zrt_gc_new_array(it);
            if (arr_cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(arr_cr.err_code);
            const arr_val: JSValue = .{ .bits = arr_cr.val };
            if (start_idx < frame.args_count and frame.args_ptr != null) {
                const slice = frame.args_ptr.?[start_idx..frame.args_count];
                for (slice) |av| {
                    _ = try arr_val.asArray().value.push(if (needsDeinit(av)) av.retain() else av);
                }
            }
            try setRegTracked(frame, frame_regs, op.a, arr_val);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .push_with_env => {
            const op = code[ip];
            const it = frame.interp orelse return error.UnsupportedOpcode;
            const obj = try getRegister(frame_regs, op.a);
            const ec = abi_rt.zrt_with_check(it, obj.bits, op.b);
            if (ec != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(ec);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .direct_eval => {
            const op = code[ip];
            const it = frame.interp orelse return error.UnsupportedOpcode;
            const args_arr = try getRegister(frame_regs, op.b);
            const callee = try getRegister(frame_regs, op.c);
            if (!args_arr.isArray()) return error.UnsupportedOpcode;
            const slice = args_arr.asArray().value.toSlice();
            const ap: ?[*]const abi_rt.JsBits = if (slice.len > 0) @ptrCast(slice.ptr) else null;
            const cr = abi_rt.zrt_direct_eval(it, frame.closure_env, callee.bits, ap, slice.len);
            if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(cr.err_code);
            try setRegTracked(frame, frame_regs, op.a, .{ .bits = cr.val });
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .new_upvalue => {
            const op = code[ip];
            const it = frame.interp orelse return error.UnsupportedOpcode;
            const init_val = try getRegister(frame_regs, op.b);
            const cr = abi_rt.zrt_new_upvalue(it, init_val.bits);
            if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(cr.err_code);
            try setRegTracked(frame, frame_regs, op.a, .{ .bits = cr.val });
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .load_upvalue => {
            const op = code[ip];
            const cell_obj = try getRegister(frame_regs, op.b);
            const val_bits = abi_rt.zrt_load_upvalue(cell_obj.bits);
            try setRegTracked(frame, frame_regs, op.a, .{ .bits = val_bits });
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .store_upvalue => {
            const op = code[ip];
            const it = frame.interp orelse return error.UnsupportedOpcode;
            const cell_obj = try getRegister(frame_regs, op.a);
            const new_val = try getRegister(frame_regs, op.b);
            abi_rt.zrt_store_upvalue(it, cell_obj.bits, new_val.bits);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .clone_upvalue => {
            const op = code[ip];
            const it = frame.interp orelse return error.UnsupportedOpcode;
            const cell_obj = try getRegister(frame_regs, op.b);
            const cr = abi_rt.zrt_clone_upvalue(it, cell_obj.bits);
            if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(cr.err_code);
            try setRegTracked(frame, frame_regs, op.a, .{ .bits = cr.val });
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .push_env_var => {
            const op = code[ip];
            const it = frame.interp orelse return error.UnsupportedOpcode;
            const parent = frame.closure_env orelse return error.UnsupportedOpcode;
            const name = try constantKey(frame.block, op.a);
            const init_val = try getRegister(frame_regs, op.c);
            var child_env: ?*abi_rt.EnvHandle = null;
            const ec = abi_rt.zrt_push_env_var(it, parent, name.ptr, name.len, init_val.bits, op.b, &child_env);
            if (ec != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(ec);
            frame.closure_env = child_env;
            frame.env_depth += 1;
            clearGlobalCache();
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .pop_env => {
            if (frame.env_depth > 0) {
                if (frame.closure_env) |env| {
                    frame.closure_env = abi_rt.zrt_pop_env(env) orelse env;
                }
                frame.env_depth -= 1;
                clearGlobalCache();
            }
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .define_class => {
            const op = code[ip];
            const it = frame.interp orelse return error.UnsupportedOpcode;
            const env = frame.closure_env orelse return error.UnsupportedOpcode;
            if (op.b >= frame.block.constants.len) return error.InvalidConstant;
            const cnode_ptr = switch (frame.block.constants[op.b]) {
                .function_node => |p| p orelse return error.InvalidConstant,
                else => return error.InvalidConstant,
            };
            var name_slice: ?[]const u8 = null;
            const cr = if (op.c == 255) blk_vals: {
                const vals_arr = try getRegister(frame_regs, op.a);
                break :blk_vals abi_rt.zrt_define_class_vals(it, env, cnode_ptr, null, 0, vals_arr.bits);
            } else blk_plain: {
                if (op.c > 0) {
                    const name_idx: usize = op.c - 1;
                    if (name_idx < frame.block.constants.len) {
                        name_slice = switch (frame.block.constants[name_idx]) {
                            .property_key => |k| k,
                            .string => |s| s,
                            else => null,
                        };
                    }
                }
                break :blk_plain abi_rt.zrt_define_class(
                    it,
                    env,
                    cnode_ptr,
                    if (name_slice) |n| n.ptr else null,
                    if (name_slice) |n| n.len else 0,
                );
            };
            if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(cr.err_code);
            if (name_slice) |n| abi_rt.zrt_set_fn_name(it, cr.val, n.ptr, n.len);
            try setRegTracked(frame, frame_regs, op.a, .{ .bits = cr.val });
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .super_call => {
            const op = code[ip];
            const it = frame.interp orelse return error.UnsupportedOpcode;
            const env = frame.closure_env orelse return error.UnsupportedOpcode;
            const cr = if (op.c == 255) blk: {
                const args_arr = try getRegister(frame_regs, op.b);
                if (!args_arr.isArray()) return error.UnsupportedOpcode;
                const slice = args_arr.asArray().value.toSlice();
                const ap: ?[*]const abi_rt.JsBits = if (slice.len > 0) @ptrCast(slice.ptr) else null;
                break :blk abi_rt.zrt_super_call(it, env, ap, slice.len);
            } else blk: {
                const args_start: usize = op.b;
                const args_len: usize = op.c;
                if (args_start + args_len > frame_regs.len) return error.InvalidRegister;
                const args_ptr: ?[*]const abi_rt.JsBits = if (args_len > 0) @ptrCast(frame_regs[args_start..].ptr) else null;
                break :blk abi_rt.zrt_super_call(it, env, args_ptr, args_len);
            };
            if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(cr.err_code);
            const new_this: JSValue = .{ .bits = cr.val };
            if (new_this.bits != frame.this_value.bits) {
                if (frame.owns_this) frame.this_value.deinit();
                frame.this_value = new_this.retain();
                frame.owns_this = needsDeinit(frame.this_value);
            }
            try setRegTracked(frame, frame_regs, op.a, new_this);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .super_get_prop => {
            const op = code[ip];
            const it = frame.interp orelse return error.UnsupportedOpcode;
            const env = frame.closure_env orelse return error.UnsupportedOpcode;
            const key = try getRegister(frame_regs, op.b);
            const cr = abi_rt.zrt_super_get_prop(it, env, key.bits);
            if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(cr.err_code);
            try setRegTracked(frame, frame_regs, op.a, .{ .bits = cr.val });
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .super_set_prop => {
            const op = code[ip];
            const it = frame.interp orelse return error.UnsupportedOpcode;
            const env = frame.closure_env orelse return error.UnsupportedOpcode;
            const key = try getRegister(frame_regs, op.a);
            const val = try getRegister(frame_regs, op.b);
            const strict_flag: u8 = @intFromBool(op.c != 0 or frame.block.flags.is_strict or abi_rt.zrt_get_strict_mode(it) != 0);
            const ec = abi_rt.zrt_super_set_prop(it, env, key.bits, val.bits, strict_flag);
            if (ec != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(ec);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .get_private => {
            const op = code[ip];
            const it = frame.interp orelse return error.UnsupportedOpcode;
            const env = frame.closure_env orelse return error.UnsupportedOpcode;
            const obj = try getRegister(frame_regs, op.b);
            if (op.c >= frame.block.constants.len) return error.InvalidConstant;
            const name_slice = switch (frame.block.constants[op.c]) {
                .property_key => |k| k,
                .string => |s| s,
                else => return error.InvalidConstant,
            };
            const cr = abi_rt.zrt_get_private(it, env, obj.bits, name_slice.ptr, name_slice.len);
            if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(cr.err_code);
            try setRegTracked(frame, frame_regs, op.a, .{ .bits = cr.val });
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .set_private => {
            const op = code[ip];
            const it = frame.interp orelse return error.UnsupportedOpcode;
            const env = frame.closure_env orelse return error.UnsupportedOpcode;
            const obj = try getRegister(frame_regs, op.a);
            const val = try getRegister(frame_regs, op.b);
            if (op.c >= frame.block.constants.len) return error.InvalidConstant;
            const name_slice = switch (frame.block.constants[op.c]) {
                .property_key => |k| k,
                .string => |s| s,
                else => return error.InvalidConstant,
            };
            const ec = abi_rt.zrt_set_private(it, env, obj.bits, name_slice.ptr, name_slice.len, val.bits);
            if (ec != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(ec);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .in_private => {
            const op = code[ip];
            const it = frame.interp orelse return error.UnsupportedOpcode;
            const env = frame.closure_env orelse return error.UnsupportedOpcode;
            const obj = try getRegister(frame_regs, op.b);
            if (op.c >= frame.block.constants.len) return error.InvalidConstant;
            const name_slice = switch (frame.block.constants[op.c]) {
                .property_key => |k| k,
                .string => |s| s,
                else => return error.InvalidConstant,
            };
            const cr = abi_rt.zrt_in_private(it, env, obj.bits, name_slice.ptr, name_slice.len);
            if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(cr.err_code);
            try setRegTracked(frame, frame_regs, op.a, .{ .bits = cr.val });
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .yield_value => {
            const op = code[ip];
            if (tl_active_gen_obj == 0 or frame_count != 1) return error.UnsupportedOpcode;
            const yielded = try getRegister(frame_regs, op.b);
            const regs_bits: ?[*]const abi_rt.JsBits = if (frame_regs.len > 0) @ptrCast(frame_regs.ptr) else null;
            const ec = abi_rt.zrt_vm_gen_save(
                tl_active_gen_obj,
                @intCast(ip + 1),
                1,
                yielded.bits,
                frame.closure_env,
                op.a,
                frame.env_depth,
                regs_bits,
                frame_regs.len,
            );
            if (ec != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(ec);
            tl_active_gen_suspended = true;
            tl_active_gen_raw = (op.c == 2);
            tl_active_gen_is_await = false;
            return if (needsDeinit(yielded)) yielded.retain() else yielded;
        },
        .await_value => {
            const op = code[ip];
            if (tl_active_gen_obj == 0 or frame_count != 1) return error.UnsupportedOpcode;
            const awaited = try getRegister(frame_regs, op.b);
            const regs_bits: ?[*]const abi_rt.JsBits = if (frame_regs.len > 0) @ptrCast(frame_regs.ptr) else null;
            const ec = abi_rt.zrt_vm_gen_save(
                tl_active_gen_obj,
                @intCast(ip + 1),
                1,
                awaited.bits,
                frame.closure_env,
                op.a,
                frame.env_depth,
                regs_bits,
                frame_regs.len,
            );
            if (ec != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(ec);
            tl_active_gen_suspended = true;
            tl_active_gen_raw = false;
            tl_active_gen_is_await = true;
            return if (needsDeinit(awaited)) awaited.retain() else awaited;
        },
        .add_disposable => {
            const op = code[ip];
            const it = frame.interp orelse return error.UnsupportedOpcode;
            const env = frame.closure_env orelse return error.UnsupportedOpcode;
            const val = try getRegister(frame_regs, op.a);
            const ec = abi_rt.zrt_add_disposable(it, env, val.bits, op.b);
            if (ec != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(ec);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .dispose_scope => {
            const op = code[ip];
            const it = frame.interp orelse return error.UnsupportedOpcode;
            const kind_val = try getRegister(frame_regs, op.b);
            const has_throw: u8 = if (kind_val.isNumber() and kind_val.asNumber() == 1.0) 1 else 0;
            const thrown_val = if (has_throw != 0) try getRegister(frame_regs, op.a) else JSValue.UNDEFINED;
            if (frame.closure_env) |env| {
                if (op.c == 1) {
                    const cr = abi_rt.zrt_dispose_scope_async(it, env, has_throw, thrown_val.bits);
                    if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(cr.err_code);
                    try setRegTracked(frame, frame_regs, op.a, .{ .bits = cr.val });
                } else {
                    var out_thrown: abi_rt.JsBits = JSValue.UNDEFINED.bits;
                    const ec = abi_rt.zrt_dispose_scope(it, env, has_throw, thrown_val.bits, &out_thrown);
                    if (ec == @backingInt(abi_rt.ErrCode.js_throw)) {
                        try setRegTracked(frame, frame_regs, op.a, .{ .bits = out_thrown });
                        try setRegister(frame_regs, op.b, JSValue.fromNumberFast(1.0));
                    } else if (ec != @backingInt(abi_rt.ErrCode.ok)) {
                        return errFromRtCode(ec);
                    }
                }
            } else if (op.c == 1) {
                if (has_throw != 0) return errFromRtCode(@backingInt(abi_rt.ErrCode.js_throw));
                try setRegTracked(frame, frame_regs, op.a, JSValue.UNDEFINED);
            }
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .load_import_meta => {
            const op = code[ip];
            const it = frame.interp orelse return error.UnsupportedOpcode;
            const env = frame.closure_env orelse return error.UnsupportedOpcode;
            const cr = abi_rt.zrt_eval_import_meta(it, env);
            if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(cr.err_code);
            try setRegTracked(frame, frame_regs, op.a, .{ .bits = cr.val });
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .import_call, .import_call_defer, .import_call_source => {
            const op = code[ip];
            const it = frame.interp orelse return error.UnsupportedOpcode;
            const env = frame.closure_env orelse return error.UnsupportedOpcode;
            const spec_val = try getRegister(frame_regs, op.b);
            const opts_val = try getRegister(frame_regs, op.c);
            const phase: u8 = switch (op.opcode) {
                .import_call => 0,
                .import_call_defer => 1,
                .import_call_source => 2,
                else => unreachable,
            };
            const cr = abi_rt.zrt_eval_import_call(it, env, spec_val.bits, opts_val.bits, phase);
            if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(cr.err_code);
            try setRegTracked(frame, frame_regs, op.a, .{ .bits = cr.val });
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .to_string => {
            const op = code[ip];
            const src = try getRegister(frame_regs, op.b);
            if (src.isString()) {
                try setRegValue(frame, frame_regs, op.a, src.retain());
            } else if (frame.interp) |it| {
                const cr = abi_rt.zrt_to_display_string(it, src.bits);
                if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(cr.err_code);
                try setRegTracked(frame, frame_regs, op.a, .{ .bits = cr.val });
            } else return error.UnsupportedOpcode;
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .update_step => {
            const op = code[ip];
            const src = try getRegister(frame_regs, op.b);
            if (src.isNumber()) {
                const n = src.asNumber();
                const next = if (op.c != 0) n + 1.0 else n - 1.0;
                try setRegPrimitive(frame_regs, op.a, src);
                try setRegPrimitive(frame_regs, op.b, JSValue.fromNumberFast(next));
            } else if (frame.interp) |it| {
                var old_bits: abi_rt.JsBits = JSValue.UNDEFINED.bits;
                const cr = abi_rt.zrt_numeric_step(it, src.bits, op.c, &old_bits);
                if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(cr.err_code);
                try setRegTracked(frame, frame_regs, op.a, .{ .bits = old_bits });
                try setRegTracked(frame, frame_regs, op.b, .{ .bits = cr.val });
            } else return error.UnsupportedOpcode;
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .to_number => {
            const op = code[ip];
            const src = try getRegister(frame_regs, op.b);
            if (src.isNumber()) {
                try setRegPrimitive(frame_regs, op.a, src);
            } else if (src.isBigInt()) {
                if (frame.interp) |it| {
                    return throwRtErr(it, false, "Cannot convert a BigInt value to a number");
                }
                return error.UnsupportedOpcode;
            } else if (frame.interp) |it| {
                const res = try evalBinaryOpRt(it, .sub, src, JSValue.fromNumberFast(0.0));
                try setRegTracked(frame, frame_regs, op.a, res);
            } else return error.UnsupportedOpcode;
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .setup_catch => {
            try setupCatchOp(catch_stack, &catch_top, frame_count, reg_top, frame.block, code[ip]);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .end_catch => {
            if (catch_top > 0 and catch_stack[catch_top - 1].frame_idx == frame_count - 1) catch_top -= 1;
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .throw_value => {
            frame.pc = @intCast(ip);
            frame = try throwValueOp(frames, saved_realms, &frame_count, registers, &reg_top, catch_stack, &catch_top, frame_regs, code[ip]);
            reg_top_out.* = reg_top;
            code = frame.block.ops;
            ip = frame.pc;
            frame_regs = registers[frame.reg_base .. frame.reg_base + frame.block.register_count];
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .new_value => {
            try execNewValue(frame, frame_regs, code[ip]);
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        .to_prop_key => {
            const op = code[ip];
            const obj = frame_regs[op.b];
            const kv = frame_regs[op.a];
            if (obj.isUndefined() or obj.isNull() or !(kv.isNumber() or kv.isString() or kv.isSymbol())) {
                try toPropKeySlow(frame, frame_regs, op);
            }
            ip += 1;
            if (ip >= code.len) return error.MissingReturn;
            continue :dispatch code[ip].opcode;
        },
        else => return error.UnsupportedOpcode,
    }
}

noinline fn execNewValue(frame: *CallFrame, frame_regs: []JSValue, op: codeblock.Op) !void {
    @branchHint(.cold);
    defer clearGlobalCache();
    const it = frame.interp orelse return error.UnsupportedOpcode;
    const callee = try getRegister(frame_regs, op.b);
    const start = @as(usize, op.b) + 1;
    const end = start + op.c;
    if (end > frame_regs.len) return error.InvalidRegister;
    const cr = abi_rt.zrt_construct_value(it, callee.bits, @ptrCast(frame_regs[start..end].ptr), end - start);
    if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(cr.err_code);
    try setRegValue(frame, frame_regs, op.a, .{ .bits = cr.val });
}

noinline fn toPropKeySlow(frame: *CallFrame, frame_regs: []JSValue, op: codeblock.Op) !void {
    @branchHint(.cold);
    const it = frame.interp orelse return error.UnsupportedOpcode;
    const obj = try getRegister(frame_regs, op.b);
    const kv = try getRegister(frame_regs, op.a);
    if (obj.isUndefined() or obj.isNull()) {
        var mbuf: [96]u8 = undefined;
        const msg = std.fmt.bufPrint(&mbuf, "Cannot read properties of {s}", .{obj.typeOf()}) catch "Cannot read properties of nullish";
        return throwRtErr(it, false, msg);
    }
    if (kv.isNumber() or kv.isString() or kv.isSymbol()) return;
    if (isPrimitiveTag(kv)) {
        const sv = try toDisplayStringRt(it, kv);
        try setRegValue(frame, frame_regs, op.a, sv);
        return;
    }
    const pr = abi_rt.zrt_to_primitive_string(it, kv.bits);
    if (pr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(pr.err_code);
    const prim: JSValue = .{ .bits = pr.val };
    if (prim.isSymbol()) {
        try setRegValue(frame, frame_regs, op.a, prim);
        return;
    }
    defer prim.deinit();
    const sv = try toDisplayStringRt(it, prim);
    try setRegValue(frame, frame_regs, op.a, sv);
}

const Arithmetic = enum { add, sub, mul, div, mod, pow };
const Comparison = enum { lt, gt, le, ge, eq, ne };

const BitwiseOp = enum { bit_and, bit_or, bit_xor, shl, shr, ushr };

fn numberToUint32(n: f64) u32 {
    if (std.math.isNan(n) or std.math.isInf(n) or n == 0) return 0;
    const wrapped = @mod(@trunc(n), 4294967296.0);
    return @intFromFloat(wrapped);
}

fn numberToInt32(n: f64) i32 {
    return @bitCast(numberToUint32(n));
}

fn isDifferentType(l: JSValue, r: JSValue) bool {
    if (l.isNumber() != r.isNumber()) return true;
    if (l.isString() != r.isString()) return true;
    if (l.isBool() != r.isBool()) return true;
    if (l.isNull() != r.isNull()) return true;
    if (l.isUndefined() != r.isUndefined()) return true;
    return false;
}

noinline fn looseEquality(frame: *CallFrame, registers: []JSValue, op: codeblock.Op, is_ne: bool) !void {
    @branchHint(.cold);
    if (frame.interp) |it| {
        const left = try getRegister(registers, op.b);
        const right = try getRegister(registers, op.c);
        const cr = abi_rt.zrt_loose_eq(it, left.bits, right.bits, @intFromBool(is_ne));
        if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(cr.err_code);
        try setRegTracked(frame, registers, op.a, .{ .bits = cr.val });
    } else return error.UnsupportedOpcode;
}

noinline fn typeofGlobal(allocator: Allocator, frame: *CallFrame, frame_regs: []JSValue, op: codeblock.Op) !void {
    @branchHint(.cold);
    const name = try constantKey(frame.block, op.b);
    if (frame.closure_env) |env| {
        var lr: abi_rt.ZrtEnvLookupResult = .{};
        abi_rt.zrt_env_lookup(env, name.ptr, name.len, &lr);
        switch (@as(abi_rt.ZrtEnvLookupKind, @fromBackingInt(lr.kind))) {
            .found => {
                const v: JSValue = .{ .bits = lr.val };
                const t_str = if (frame.interp) |it| (if (abi_rt.zrt_is_function_prototype(it, v.bits) != 0) "function" else v.typeOf()) else v.typeOf();
                const str = try JSValue.newString(allocator, t_str);
                gcTrackIfInterp(frame, str);
                try setRegTracked(frame, frame_regs, op.a, str);
                return;
            },
            .tdz => {
                if (frame.interp) |it| {
                    var mbuf: [128]u8 = undefined;
                    const msg = std.fmt.bufPrint(&mbuf, "Cannot access '{s}' before initialization", .{name}) catch "Cannot access variable before initialization";
                    return throwRtErr(it, true, msg);
                }
                return error.UnsupportedOpcode;
            },
            .not_found => {},
        }
    }
    if (frame.interp) |it| {
        var gbits: abi_rt.JsBits = 0;
        if (abi_rt.zrt_global_object_get_own(it, name.ptr, name.len, &gbits) != 0) {
            const v: JSValue = .{ .bits = gbits };
            const str = try JSValue.newString(allocator, v.typeOf());
            gcTrackIfInterp(frame, str);
            try setRegTracked(frame, frame_regs, op.a, str);
            return;
        }
    }
    const str = try JSValue.newString(allocator, "undefined");
    gcTrackIfInterp(frame, str);
    try setRegTracked(frame, frame_regs, op.a, str);
}

noinline fn notBitsOp(frame: *CallFrame, frame_regs: []JSValue, op: codeblock.Op) !void {
    const src = try getRegister(frame_regs, op.b);
    if (src.isNumber()) {
        try setRegPrimitive(frame_regs, op.a, JSValue.fromNumber(@floatFromInt(~numberToInt32(src.asNumber()))));
    } else if (src.isBigInt()) {
        if (frame.interp) |it| {
            const one_cr = abi_rt.zrt_new_bigint(it, "1", 1);
            if (one_cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(one_cr.err_code);
            const one_val: JSValue = .{ .bits = one_cr.val };
            defer one_val.deinit();
            const neg_one_cr = abi_rt.zrt_gc_new_bigint_negate(it, one_val.bits);
            if (neg_one_cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(neg_one_cr.err_code);
            const neg_one: JSValue = .{ .bits = neg_one_cr.val };
            defer neg_one.deinit();
            const res = try evalBinaryOpRt(it, .bit_xor, src, neg_one);
            try setRegTracked(frame, frame_regs, op.a, res);
            return;
        }
        return error.UnsupportedOpcode;
    } else if (frame.interp) |it| {
        const nr = abi_rt.zrt_to_numeric(it, src.bits);
        if (nr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(nr.err_code);
        const n: JSValue = .{ .bits = nr.val };
        defer n.deinit();
        if (n.isBigInt()) {
            const one_cr = abi_rt.zrt_new_bigint(it, "1", 1);
            if (one_cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(one_cr.err_code);
            const one_val: JSValue = .{ .bits = one_cr.val };
            defer one_val.deinit();
            const neg_one_cr = abi_rt.zrt_gc_new_bigint_negate(it, one_val.bits);
            if (neg_one_cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(neg_one_cr.err_code);
            const neg_one: JSValue = .{ .bits = neg_one_cr.val };
            defer neg_one.deinit();
            const res = try evalBinaryOpRt(it, .bit_xor, n, neg_one);
            try setRegTracked(frame, frame_regs, op.a, res);
            return;
        }
        try setRegPrimitive(frame_regs, op.a, JSValue.fromNumber(@floatFromInt(~numberToInt32(n.asNumber()))));
    } else return error.UnsupportedOpcode;
}

noinline fn bitwise(frame: *CallFrame, registers: []JSValue, op: codeblock.Op, kind: BitwiseOp) !void {
    const left = try getRegister(registers, op.b);
    const right = try getRegister(registers, op.c);
    if (left.isNumber() and right.isNumber()) {
        const lnum = left.asNumber();
        const rnum = right.asNumber();
        const result: f64 = switch (kind) {
            .bit_and => @floatFromInt(numberToInt32(lnum) & numberToInt32(rnum)),
            .bit_or => @floatFromInt(numberToInt32(lnum) | numberToInt32(rnum)),
            .bit_xor => @floatFromInt(numberToInt32(lnum) ^ numberToInt32(rnum)),
            .shl => @floatFromInt(numberToInt32(lnum) << @as(u5, @intCast(numberToUint32(rnum) & 31))),
            .shr => @floatFromInt(numberToInt32(lnum) >> @as(u5, @intCast(numberToUint32(rnum) & 31))),
            .ushr => @floatFromInt(numberToUint32(lnum) >> @as(u5, @intCast(numberToUint32(rnum) & 31))),
        };
        try setRegister(registers, op.a, JSValue.fromNumberFast(result));
        return;
    }
    if (frame.interp) |it| {
        const bop: abi_rt.ZrtBinOp = switch (kind) {
            .bit_and => .bit_and,
            .bit_or => .bit_or,
            .bit_xor => .bit_xor,
            .shl => .shl,
            .shr => .shr,
            .ushr => .ushr,
        };
        const res = try evalBinaryOpRt(it, bop, left, right);
        try setRegTracked(frame, registers, op.a, res);
        return;
    }
    return error.UnsupportedOpcode;
}

fn arithmetic(frame: *CallFrame, registers: []JSValue, op: codeblock.Op, kind: Arithmetic) !void {
    const left = try getRegister(registers, op.b);
    const right = try getRegister(registers, op.c);
    if (left.isNumber() and right.isNumber()) {
        const lnum = left.asNumber();
        const rnum = right.asNumber();
        const result = switch (kind) {
            .add => lnum + rnum,
            .sub => lnum - rnum,
            .mul => lnum * rnum,
            .div => lnum / rnum,
            .mod => @rem(lnum, rnum),
            .pow => abi_rt.zrt_math_pow(lnum, rnum),
        };
        try setRegister(registers, op.a, if (kind == .div) JSValue.fromNumber(result) else JSValue.fromNumberFast(result));
    } else if (frame.interp) |it| {
        const bop: abi_rt.ZrtBinOp = switch (kind) {
            .add => .add,
            .sub => .sub,
            .mul => .mul,
            .div => .div,
            .mod => .mod,
            .pow => .pow,
        };
        const res = try evalBinaryOpRt(it, bop, left, right);
        try setRegTracked(frame, registers, op.a, res);
    } else return error.UnsupportedOpcode;
}

fn comparisonToBinaryOp(kind: Comparison) abi_rt.ZrtBinOp {
    return switch (kind) {
        .lt => .lt,
        .gt => .gt,
        .le => .le,
        .ge => .ge,
        .eq => .eq,
        .ne => .ne,
    };
}

fn comparison(frame: *CallFrame, registers: []JSValue, op: codeblock.Op, kind: Comparison) !void {
    const left = try getRegister(registers, op.b);
    const right = try getRegister(registers, op.c);
    if (left.isNumber() and right.isNumber()) {
        const lnum = left.asNumber();
        const rnum = right.asNumber();
        const result = switch (kind) {
            .lt => lnum < rnum,
            .gt => lnum > rnum,
            .le => lnum <= rnum,
            .ge => lnum >= rnum,
            .eq => lnum == rnum,
            .ne => lnum != rnum,
        };
        try setRegister(registers, op.a, JSValue.fromBool(result));
    } else if (left.isString() and right.isString()) {
        const eq = std.mem.eql(u8, left.asString().value.slice(), right.asString().value.slice());
        const result = switch (kind) {
            .eq => eq,
            .ne => !eq,
            else => {
                if (frame.interp) |it| {
                    const res = try evalBinaryOpRt(it, comparisonToBinaryOp(kind), left, right);
                    try setRegTracked(frame, registers, op.a, res);
                    return;
                }
                return error.UnsupportedOpcode;
            },
        };
        try setRegister(registers, op.a, JSValue.fromBool(result));
    } else if (kind == .eq or kind == .ne) {
        if (left.isBool() and right.isBool()) {
            const eq = (left.asBool() == right.asBool());
            try setRegister(registers, op.a, JSValue.fromBool(if (kind == .eq) eq else !eq));
        } else if (left.isNull() and right.isNull()) {
            try setRegister(registers, op.a, JSValue.fromBool(kind == .eq));
        } else if (left.isUndefined() and right.isUndefined()) {
            try setRegister(registers, op.a, JSValue.fromBool(kind == .eq));
        } else if (isDifferentType(left, right)) {
            try setRegister(registers, op.a, JSValue.fromBool(kind == .ne));
        } else if (frame.interp) |it| {
            const res = try evalBinaryOpRt(it, comparisonToBinaryOp(kind), left, right);
            try setRegTracked(frame, registers, op.a, res);
        } else return error.UnsupportedOpcode;
    } else if (left.isBool() and right.isBool()) {
        const lv = @as(u8, @intFromBool(left.asBool()));
        const rv = @as(u8, @intFromBool(right.asBool()));
        const result = switch (kind) {
            .lt => lv < rv,
            .gt => lv > rv,
            .le => lv <= rv,
            .ge => lv >= rv,
            .eq, .ne => unreachable,
        };
        try setRegister(registers, op.a, JSValue.fromBool(result));
    } else if (frame.interp) |it| {
        const res = try evalBinaryOpRt(it, comparisonToBinaryOp(kind), left, right);
        try setRegTracked(frame, registers, op.a, res);
    } else return error.UnsupportedOpcode;
}

noinline fn addOp(frame: *CallFrame, registers: []JSValue, allocator: Allocator, op: codeblock.Op) !void {
    @branchHint(.cold);
    const left = try getRegister(registers, op.b);
    const right = try getRegister(registers, op.c);
    if (left.isNumber() and right.isNumber()) {
        try setRegister(registers, op.a, JSValue.fromNumberFast(left.asNumber() + right.asNumber()));
        return;
    }
    if (left.isString() or right.isString()) {
        var buf_l: [32]u8 = undefined;
        var buf_r: [32]u8 = undefined;
        const sl = stringSlice(left, &buf_l);
        const sr = stringSlice(right, &buf_r);
        if (sl != null and sr != null) {
            const s_l = sl.?;
            const s_r = sr.?;
            var merged_buf: [4]u8 = undefined;
            const merged_len: usize = blk_m: {
                if (s_l.len >= 3 and s_r.len >= 3) {
                    const l3 = s_l[s_l.len - 3 ..];
                    const r3 = s_r[0..3];
                    if (l3[0] == 0xED and l3[1] >= 0xA0 and l3[1] <= 0xAF and (l3[2] & 0xC0) == 0x80 and
                        r3[0] == 0xED and r3[1] >= 0xB0 and r3[1] <= 0xBF and (r3[2] & 0xC0) == 0x80)
                    {
                        const hi: u32 = (@as(u32, l3[0] & 0x0F) << 12) | (@as(u32, l3[1] & 0x3F) << 6) | @as(u32, l3[2] & 0x3F);
                        const lo: u32 = (@as(u32, r3[0] & 0x0F) << 12) | (@as(u32, r3[1] & 0x3F) << 6) | @as(u32, r3[2] & 0x3F);
                        const cp: u21 = @intCast(0x10000 + ((hi - 0xD800) << 10) + (lo - 0xDC00));
                        merged_buf[0] = @intCast(0xF0 | (cp >> 18));
                        merged_buf[1] = @intCast(0x80 | ((cp >> 12) & 0x3F));
                        merged_buf[2] = @intCast(0x80 | ((cp >> 6) & 0x3F));
                        merged_buf[3] = @intCast(0x80 | (cp & 0x3F));
                        break :blk_m 4;
                    }
                }
                break :blk_m 0;
            };
            const l_out = if (merged_len == 4) s_l[0 .. s_l.len - 3] else s_l;
            const r_out = if (merged_len == 4) s_r[3..] else s_r;
            const total_len = l_out.len + merged_len + r_out.len;
            if (total_len <= 128) {
                var sbuf: [128]u8 = undefined;
                @memcpy(sbuf[0..l_out.len], l_out);
                if (merged_len == 4) @memcpy(sbuf[l_out.len .. l_out.len + 4], &merged_buf);
                @memcpy(sbuf[l_out.len + merged_len .. total_len], r_out);
                const result = try JSValue.newString(allocator, sbuf[0..total_len]);
                gcTrackIfInterp(frame, result);
                try setRegTracked(frame, registers, op.a, result);
                return;
            }
            const combined = try allocator.alloc(u8, total_len);
            defer allocator.free(combined);
            @memcpy(combined[0..l_out.len], l_out);
            if (merged_len == 4) @memcpy(combined[l_out.len .. l_out.len + 4], &merged_buf);
            @memcpy(combined[l_out.len + merged_len .. total_len], r_out);
            const result = try JSValue.newString(allocator, combined);
            gcTrackIfInterp(frame, result);
            try setRegTracked(frame, registers, op.a, result);
            return;
        }
    }
    if (frame.interp) |it| {
        const res = try evalBinaryOpRt(it, .add, left, right);
        try setRegTracked(frame, registers, op.a, res);
        return;
    }
    return error.UnsupportedOpcode;
}

fn arithmeticLocalConst(allocator: Allocator, frame: *CallFrame, registers: []JSValue, block: *const codeblock.CodeBlock, op: codeblock.Op, kind: Arithmetic) !void {
    const left = try getRegister(registers, op.b);
    if (op.c >= block.constants.len) return error.InvalidConstant;
    const c = block.constants[op.c];
    if (left.isNumber() and c == .number) {
        const lnum = left.asNumber();
        const result = switch (kind) {
            .add => lnum + c.number,
            .sub => lnum - c.number,
            .mul => lnum * c.number,
            .div => lnum / c.number,
            .mod => @rem(lnum, c.number),
            .pow => abi_rt.zrt_math_pow(lnum, c.number),
        };
        try setRegister(registers, op.a, if (kind == .div) JSValue.fromNumber(result) else JSValue.fromNumberFast(result));
    } else if (frame.interp) |it| {
        var rval = try constantValue(allocator, block, op.c);
        defer rval.deinit();
        const bop: abi_rt.ZrtBinOp = switch (kind) {
            .add => .add,
            .sub => .sub,
            .mul => .mul,
            .div => .div,
            .mod => .mod,
            .pow => .pow,
        };
        const res = try evalBinaryOpRt(it, bop, left, rval);
        try setRegTracked(frame, registers, op.a, res);
    } else return error.UnsupportedOpcode;
}

fn comparisonLocalConst(allocator: Allocator, frame: *CallFrame, registers: []JSValue, block: *const codeblock.CodeBlock, op: codeblock.Op, kind: Comparison) !void {
    const left = try getRegister(registers, op.b);
    if (op.c >= block.constants.len) return error.InvalidConstant;
    const c = block.constants[op.c];
    if (left.isNumber() and c == .number) {
        const lnum = left.asNumber();
        const result = switch (kind) {
            .lt => lnum < c.number,
            .gt => lnum > c.number,
            .le => lnum <= c.number,
            .ge => lnum >= c.number,
            .eq => lnum == c.number,
            .ne => lnum != c.number,
        };
        try setRegister(registers, op.a, JSValue.fromBool(result));
    } else if (left.isString() and c == .string) {
        const eq = std.mem.eql(u8, left.asString().value.slice(), c.string);
        const result = switch (kind) {
            .eq => eq,
            .ne => !eq,
            else => {
                if (frame.interp) |it| {
                    var rval = try constantValue(allocator, block, op.c);
                    defer rval.deinit();
                    const res = try evalBinaryOpRt(it, comparisonToBinaryOp(kind), left, rval);
                    try setRegTracked(frame, registers, op.a, res);
                    return;
                }
                return error.UnsupportedOpcode;
            },
        };
        try setRegister(registers, op.a, JSValue.fromBool(result));
    } else if (left.isBool() and c == .boolean) {
        const eq = (left.asBool() == c.boolean);
        const result = switch (kind) {
            .eq => eq,
            .ne => !eq,
            else => return error.UnsupportedOpcode,
        };
        try setRegister(registers, op.a, JSValue.fromBool(result));
    } else if (kind == .eq or kind == .ne) {
        if (left.isNumber() and c != .number) {
            try setRegister(registers, op.a, JSValue.fromBool(kind == .ne));
        } else if (left.isString() and c != .string) {
            try setRegister(registers, op.a, JSValue.fromBool(kind == .ne));
        } else if (left.isBool() and c != .boolean) {
            try setRegister(registers, op.a, JSValue.fromBool(kind == .ne));
        } else if (left.isNull() or left.isUndefined()) {
            try setRegister(registers, op.a, JSValue.fromBool(kind == .ne));
        } else if (frame.interp) |it| {
            var rval = try constantValue(allocator, block, op.c);
            defer rval.deinit();
            const res = try evalBinaryOpRt(it, comparisonToBinaryOp(kind), left, rval);
            try setRegTracked(frame, registers, op.a, res);
        } else return error.UnsupportedOpcode;
    } else if (frame.interp) |it| {
        var rval = try constantValue(allocator, block, op.c);
        defer rval.deinit();
        const res = try evalBinaryOpRt(it, comparisonToBinaryOp(kind), left, rval);
        try setRegTracked(frame, registers, op.a, res);
    } else return error.UnsupportedOpcode;
}

noinline fn addLocalConst(frame: *CallFrame, registers: []JSValue, allocator: Allocator, block: *const codeblock.CodeBlock, op: codeblock.Op) !void {
    @branchHint(.cold);
    const left = try getRegister(registers, op.b);
    if (op.c >= block.constants.len) return error.InvalidConstant;
    const c = block.constants[op.c];
    if (left.isNumber() and c == .number) {
        try setRegister(registers, op.a, JSValue.fromNumberFast(left.asNumber() + c.number));
        return;
    }
    const right = try constantValue(allocator, block, op.c);
    defer right.deinit();
    if (left.isString() or right.isString()) {
        var buf_l: [32]u8 = undefined;
        var buf_r: [32]u8 = undefined;
        const sl = stringSlice(left, &buf_l);
        const sr = stringSlice(right, &buf_r);
        if (sl != null and sr != null) {
            const s_l = sl.?;
            const s_r = sr.?;
            var merged_buf: [4]u8 = undefined;
            const merged_len: usize = blk_m: {
                if (s_l.len >= 3 and s_r.len >= 3) {
                    const l3 = s_l[s_l.len - 3 ..];
                    const r3 = s_r[0..3];
                    if (l3[0] == 0xED and l3[1] >= 0xA0 and l3[1] <= 0xAF and (l3[2] & 0xC0) == 0x80 and
                        r3[0] == 0xED and r3[1] >= 0xB0 and r3[1] <= 0xBF and (r3[2] & 0xC0) == 0x80)
                    {
                        const hi: u32 = (@as(u32, l3[0] & 0x0F) << 12) | (@as(u32, l3[1] & 0x3F) << 6) | @as(u32, l3[2] & 0x3F);
                        const lo: u32 = (@as(u32, r3[0] & 0x0F) << 12) | (@as(u32, r3[1] & 0x3F) << 6) | @as(u32, r3[2] & 0x3F);
                        const cp: u21 = @intCast(0x10000 + ((hi - 0xD800) << 10) + (lo - 0xDC00));
                        merged_buf[0] = @intCast(0xF0 | (cp >> 18));
                        merged_buf[1] = @intCast(0x80 | ((cp >> 12) & 0x3F));
                        merged_buf[2] = @intCast(0x80 | ((cp >> 6) & 0x3F));
                        merged_buf[3] = @intCast(0x80 | (cp & 0x3F));
                        break :blk_m 4;
                    }
                }
                break :blk_m 0;
            };
            const l_out = if (merged_len == 4) s_l[0 .. s_l.len - 3] else s_l;
            const r_out = if (merged_len == 4) s_r[3..] else s_r;
            const total_len = l_out.len + merged_len + r_out.len;
            if (total_len <= 128) {
                var sbuf: [128]u8 = undefined;
                @memcpy(sbuf[0..l_out.len], l_out);
                if (merged_len == 4) @memcpy(sbuf[l_out.len .. l_out.len + 4], &merged_buf);
                @memcpy(sbuf[l_out.len + merged_len .. total_len], r_out);
                const result = try JSValue.newString(allocator, sbuf[0..total_len]);
                gcTrackIfInterp(frame, result);
                try setRegTracked(frame, registers, op.a, result);
                return;
            }
            const combined = try allocator.alloc(u8, total_len);
            defer allocator.free(combined);
            @memcpy(combined[0..l_out.len], l_out);
            if (merged_len == 4) @memcpy(combined[l_out.len .. l_out.len + 4], &merged_buf);
            @memcpy(combined[l_out.len + merged_len .. total_len], r_out);
            const result = try JSValue.newString(allocator, combined);
            gcTrackIfInterp(frame, result);
            try setRegTracked(frame, registers, op.a, result);
            return;
        }
    }
    if (frame.interp) |it| {
        const res = try evalBinaryOpRt(it, .add, left, right);
        try setRegTracked(frame, registers, op.a, res);
        return;
    }
    return error.UnsupportedOpcode;
}

fn stringSlice(v: JSValue, buf: *[32]u8) ?[]const u8 {
    if (v.isString()) return v.asString().value.slice();
    if (v.isNumber()) {
        const n = v.asNumber();
        if (std.math.isNan(n)) return "NaN";
        if (std.math.isInf(n)) return if (n < 0) "-Infinity" else "Infinity";
        if (n == 0) return "0";
        if (n >= -9007199254740991.0 and n <= 9007199254740991.0) {
            const i: i64 = @intFromFloat(n);
            if (@as(f64, @floatFromInt(i)) == n) {
                return std.fmt.bufPrint(buf, "{d}", .{i}) catch null;
            }
        }
        return null;
    }
    if (v.isBool()) return if (v.asBool()) "true" else "false";
    if (v.isNull()) return "null";
    if (v.isUndefined()) return "undefined";
    return null;
}

fn isTruthy(registers: []const JSValue, index: u8) !bool {
    const value = try getRegister(registers, index);
    return value.isTruthy();
}

const GlobalCacheEntry = struct {
    env: ?*abi_rt.EnvHandle = null,
    value_ptr: *abi_rt.JsBits = undefined,
    name_ptr: [*]const u8 = undefined,
    struct_version: u64 = 0,
    is_mutable: bool = false,
};

threadlocal var global_cache: [32]GlobalCacheEntry = @splat(.{});
pub threadlocal var global_version: u64 = 1;

pub fn clearGlobalCache() void {
    @memset(&global_cache, .{});
    global_version +%= 1;
    abi_rt.zrt_env_struct_version_ptr_global().* +%= 1;
}

noinline fn loadGlobalSlow(
    frame: *CallFrame,
    frame_regs: []JSValue,
    op: codeblock.Op,
    env: *abi_rt.EnvHandle,
    name: []const u8,
    entry: *GlobalCacheEntry,
) !void {
    @branchHint(.cold);
    var gs: abi_rt.ZrtGlobalSlot = .{};
    if (abi_rt.zrt_env_resolve_binding(env, name.ptr, name.len, &gs) == 0) {
        const v: JSValue = .{ .bits = gs.value_ptr.?.* };
        entry.* = .{
            .env = env,
            .value_ptr = gs.value_ptr.?,
            .name_ptr = name.ptr,
            .struct_version = gs.struct_version,
            .is_mutable = gs.is_mutable != 0,
        };
        if (!needsDeinit(v)) {
            try setRegPrimitive(frame_regs, op.a, v);
        } else {
            try setRegValue(frame, frame_regs, op.a, v.retain());
        }
        return;
    }
    var lr: abi_rt.ZrtEnvLookupResult = .{};
    abi_rt.zrt_env_lookup(env, name.ptr, name.len, &lr);
    switch (@as(abi_rt.ZrtEnvLookupKind, @fromBackingInt(lr.kind))) {
        .tdz => {
            if (frame.interp) |it| {
                var mbuf: [128]u8 = undefined;
                const msg = std.fmt.bufPrint(&mbuf, "Cannot access '{s}' before initialization", .{name}) catch "Cannot access variable before initialization";
                return throwRtErr(it, true, msg);
            }
            return error.UnsupportedOpcode;
        },
        .found => {
            const v: JSValue = .{ .bits = lr.val };
            if (!needsDeinit(v)) {
                try setRegPrimitive(frame_regs, op.a, v);
            } else {
                try setRegValue(frame, frame_regs, op.a, v.retain());
            }
        },
        .not_found => {
            if (frame.interp) |it| {
                var mbuf: [128]u8 = undefined;
                const msg = std.fmt.bufPrint(&mbuf, "{s} is not defined", .{name}) catch "Variable is not defined";
                return throwRtErr(it, true, msg);
            }
            return error.UnsupportedOpcode;
        },
    }
}

noinline fn storeGlobalSlow(
    frame: *CallFrame,
    env: *abi_rt.EnvHandle,
    name: []const u8,
    val: JSValue,
    entry: *GlobalCacheEntry,
    init_mode: u8,
) !void {
    @branchHint(.cold);
    global_version +%= 1;
    var gs: abi_rt.ZrtGlobalSlot = .{};
    const prev_ver = abi_rt.zrt_env_struct_version_ptr_global().*;
    const ec = abi_rt.zrt_env_store(frame.interp, env, name.ptr, name.len, val.bits, init_mode, &gs);
    if (abi_rt.zrt_env_struct_version_ptr_global().* != prev_ver) {
        @memset(&global_cache, .{});
    }
    if (ec != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(ec);
    if (gs.value_ptr) |vp| {
        entry.* = .{
            .env = env,
            .value_ptr = vp,
            .name_ptr = name.ptr,
            .struct_version = gs.struct_version,
            .is_mutable = gs.is_mutable != 0,
        };
    }
}

fn jumpTarget(block: *const codeblock.CodeBlock, op: codeblock.Op) !usize {
    const target = (@as(usize, op.b) << 8) | op.c;
    if (target > block.ops.len) return error.InvalidJump;
    return target;
}

fn constantValue(allocator: Allocator, block: *const codeblock.CodeBlock, index: u8) !JSValue {
    if (index >= block.constants.len) return error.InvalidConstant;
    return switch (block.constants[index]) {
        .number => |number| JSValue.fromNumber(number),
        .boolean => |boolean| JSValue.fromBool(boolean),
        .string, .property_key, .bigint => |text| try JSValue.newString(allocator, text),
        .function_node, .template_obj => return error.InvalidConstant,
    };
}

fn getRegister(registers: []const JSValue, index: u8) !JSValue {
    if (index >= registers.len) return error.InvalidRegister;
    return registers[index];
}

fn setRegister(registers: []JSValue, index: u8, value: JSValue) !void {
    try setRegPrimitive(registers, index, value);
}

noinline fn execWideOp(
    allocator: Allocator,
    frame: *CallFrame,
    frame_regs: []JSValue,
    target_op: codeblock.Opcode,
    a: u16,
    b: u16,
    c: u16,
) !?JSValue {
    @branchHint(.cold);
    switch (target_op) {
        .load_const => {
            if (a >= frame_regs.len) return error.InvalidRegister;
            if (b >= frame.block.constants.len) return error.InvalidConstant;
            const v = switch (frame.block.constants[b]) {
                .number => |n| JSValue.fromNumber(n),
                .boolean => |bv| JSValue.fromBool(bv),
                .string, .property_key, .bigint => |t| blk: {
                    const s = try JSValue.newString(allocator, t);
                    errdefer s.deinit();
                    if (frame.interp) |it| {
                        const ec = abi_rt.zrt_gc_track(it, s.bits);
                        if (ec != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(ec);
                    }
                    break :blk s;
                },
                .function_node, .template_obj => return error.InvalidConstant,
            };
            if (needsDeinit(frame_regs[a])) deinitSlot(&frame_regs[a]);
            frame_regs[a] = v;
            if (needsDeinit(v)) frame.has_rc = true;
            return null;
        },
        .move, .load_local, .store_local => {
            if (a >= frame_regs.len or b >= frame_regs.len) return error.InvalidRegister;
            const src = frame_regs[b];
            const val = if (needsDeinit(src)) src.retain() else src;
            if (needsDeinit(frame_regs[a])) deinitSlot(&frame_regs[a]);
            frame_regs[a] = val;
            if (needsDeinit(val)) frame.has_rc = true;
            return null;
        },
        .load_undefined => {
            if (a >= frame_regs.len) return error.InvalidRegister;
            if (needsDeinit(frame_regs[a])) deinitSlot(&frame_regs[a]);
            frame_regs[a] = JSValue.UNDEFINED;
            return null;
        },
        .load_null => {
            if (a >= frame_regs.len) return error.InvalidRegister;
            if (needsDeinit(frame_regs[a])) deinitSlot(&frame_regs[a]);
            frame_regs[a] = JSValue.NULL;
            return null;
        },
        .load_true => {
            if (a >= frame_regs.len) return error.InvalidRegister;
            if (needsDeinit(frame_regs[a])) deinitSlot(&frame_regs[a]);
            frame_regs[a] = JSValue.fromBool(true);
            return null;
        },
        .load_false => {
            if (a >= frame_regs.len) return error.InvalidRegister;
            if (needsDeinit(frame_regs[a])) deinitSlot(&frame_regs[a]);
            frame_regs[a] = JSValue.fromBool(false);
            return null;
        },
        .load_global => {
            if (a >= frame_regs.len) return error.InvalidRegister;
            if (b >= frame.block.constants.len) return error.InvalidConstant;
            const cval = frame.block.constants[b];
            if (cval != .property_key) return error.InvalidConstant;
            const env = frame.closure_env orelse return error.UnsupportedOpcode;
            const gname = cval.property_key;
            var lr: abi_rt.ZrtEnvLookupResult = .{};
            abi_rt.zrt_env_lookup(env, gname.ptr, gname.len, &lr);
            switch (@as(abi_rt.ZrtEnvLookupKind, @fromBackingInt(lr.kind))) {
                .tdz => {
                    if (frame.interp) |it| {
                        var mbuf: [128]u8 = undefined;
                        const msg = std.fmt.bufPrint(&mbuf, "Cannot access '{s}' before initialization", .{gname}) catch "Cannot access variable before initialization";
                        return throwRtErr(it, true, msg);
                    }
                    return error.UnsupportedOpcode;
                },
                .found => {
                    const v: JSValue = .{ .bits = lr.val };
                    try setRegTracked(frame, frame_regs, @intCast(a), if (needsDeinit(v)) v.retain() else v);
                    return null;
                },
                .not_found => {
                    if (frame.interp) |it| {
                        var mbuf: [128]u8 = undefined;
                        const msg = std.fmt.bufPrint(&mbuf, "{s} is not defined", .{gname}) catch "ReferenceError";
                        return throwRtErr(it, true, msg);
                    }
                    return error.UnsupportedOpcode;
                },
            }
        },
        .store_global => {
            if (a >= frame.block.constants.len) return error.InvalidConstant;
            if (b >= frame_regs.len) return error.InvalidRegister;
            const cval = frame.block.constants[a];
            if (cval != .property_key) return error.InvalidConstant;
            const env = frame.closure_env orelse return error.UnsupportedOpcode;
            var slot_out: abi_rt.ZrtGlobalSlot = .{};
            const ec = abi_rt.zrt_env_store(frame.interp, env, cval.property_key.ptr, cval.property_key.len, frame_regs[b].bits, @intCast(c), &slot_out);
            if (ec != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(ec);
            return null;
        },
        .get_prop => {
            if (a >= frame_regs.len or b >= frame_regs.len) return error.InvalidRegister;
            if (c >= frame.block.constants.len) return error.InvalidConstant;
            const cval = frame.block.constants[c];
            if (cval != .property_key) return error.InvalidConstant;
            const it = frame.interp orelse return error.UnsupportedOpcode;
            const cr = abi_rt.zrt_get_prop_key(it, frame_regs[b].bits, cval.property_key.ptr, cval.property_key.len);
            if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(cr.err_code);
            try setRegTracked(frame, frame_regs, @intCast(a), .{ .bits = cr.val });
            return null;
        },
        .set_prop => {
            if (a >= frame_regs.len or c >= frame_regs.len) return error.InvalidRegister;
            if (b >= frame.block.constants.len) return error.InvalidConstant;
            const cval = frame.block.constants[b];
            if (cval != .property_key) return error.InvalidConstant;
            const it = frame.interp orelse return error.UnsupportedOpcode;
            const ec = abi_rt.zrt_set_prop_key(it, frame_regs[a].bits, cval.property_key.ptr, cval.property_key.len, frame_regs[c].bits);
            if (ec != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(ec);
            return null;
        },
        .load_bigint => {
            if (a >= frame_regs.len) return error.InvalidRegister;
            if (b >= frame.block.constants.len) return error.InvalidConstant;
            const it = frame.interp orelse return error.UnsupportedOpcode;
            const cval = frame.block.constants[b];
            if (cval != .bigint) return error.InvalidConstant;
            const cr = abi_rt.zrt_new_bigint(it, cval.bigint.ptr, cval.bigint.len);
            if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(cr.err_code);
            try setRegTracked(frame, frame_regs, @intCast(a), .{ .bits = cr.val });
            return null;
        },
        .new_regex => {
            if (a >= frame_regs.len) return error.InvalidRegister;
            if (b >= frame.block.constants.len or c >= frame.block.constants.len) return error.InvalidConstant;
            const it = frame.interp orelse return error.UnsupportedOpcode;
            const cp = frame.block.constants[b];
            const cf = frame.block.constants[c];
            if (cp != .string or cf != .string) return error.InvalidConstant;
            const cr = abi_rt.zrt_new_regex(it, cp.string.ptr, cp.string.len, cf.string.ptr, cf.string.len);
            if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(cr.err_code);
            try setRegTracked(frame, frame_regs, @intCast(a), .{ .bits = cr.val });
            return null;
        },
        .delete_prop => {
            if (a >= frame_regs.len or b >= frame_regs.len) return error.InvalidRegister;
            if (c >= frame.block.constants.len) return error.InvalidConstant;
            const it = frame.interp orelse return error.UnsupportedOpcode;
            const cval = frame.block.constants[c];
            if (cval != .property_key) return error.InvalidConstant;
            const ec = abi_rt.zrt_delete_prop(it, frame_regs[b].bits, cval.property_key.ptr, cval.property_key.len);
            if (ec != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(ec);
            try setRegister(frame_regs, @intCast(a), JSValue.fromBool(true));
            return null;
        },
        .push_env_var => {
            if (a >= frame.block.constants.len) return error.InvalidConstant;
            if (c >= frame_regs.len) return error.InvalidRegister;
            const it = frame.interp orelse return error.UnsupportedOpcode;
            const parent = frame.closure_env orelse return error.UnsupportedOpcode;
            const cval = frame.block.constants[a];
            if (cval != .property_key) return error.InvalidConstant;
            var child_env: ?*abi_rt.EnvHandle = null;
            const ec = abi_rt.zrt_push_env_var(it, parent, cval.property_key.ptr, cval.property_key.len, frame_regs[c].bits, @intCast(b), &child_env);
            if (ec != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(ec);
            frame.closure_env = child_env;
            frame.env_depth += 1;
            clearGlobalCache();
            return null;
        },
        .make_closure => {
            if (a >= frame_regs.len) return error.InvalidRegister;
            if (b >= frame.block.constants.len) return error.InvalidConstant;
            const it = frame.interp orelse return error.UnsupportedOpcode;
            const env = frame.closure_env orelse return error.UnsupportedOpcode;
            const fnode = switch (frame.block.constants[b]) {
                .function_node => |p| p orelse return error.InvalidConstant,
                else => return error.InvalidConstant,
            };
            const cr = abi_rt.zrt_make_closure(it, env, fnode);
            if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(cr.err_code);
            if (c > 0) {
                const name_idx: usize = c - 1;
                if (name_idx < frame.block.constants.len) {
                    const name_slice: ?[]const u8 = switch (frame.block.constants[name_idx]) {
                        .property_key => |k| k,
                        .string => |s| s,
                        else => null,
                    };
                    if (name_slice) |n| abi_rt.zrt_set_fn_name(it, cr.val, n.ptr, n.len);
                }
            }
            try setRegTracked(frame, frame_regs, @intCast(a), .{ .bits = cr.val });
            return null;
        },
        .define_class => {
            if (a >= frame_regs.len) return error.InvalidRegister;
            if (b >= frame.block.constants.len) return error.InvalidConstant;
            const it = frame.interp orelse return error.UnsupportedOpcode;
            const env = frame.closure_env orelse return error.UnsupportedOpcode;
            const cnode_ptr = switch (frame.block.constants[b]) {
                .function_node => |p| p orelse return error.InvalidConstant,
                else => return error.InvalidConstant,
            };
            var name_slice: ?[]const u8 = null;
            const cr = if (c == 255) blk_vals: {
                break :blk_vals abi_rt.zrt_define_class_vals(it, env, cnode_ptr, null, 0, frame_regs[a].bits);
            } else blk_plain: {
                if (c > 0) {
                    const name_idx: usize = c - 1;
                    if (name_idx < frame.block.constants.len) {
                        name_slice = switch (frame.block.constants[name_idx]) {
                            .property_key => |k| k,
                            .string => |s| s,
                            else => null,
                        };
                    }
                }
                break :blk_plain abi_rt.zrt_define_class(
                    it,
                    env,
                    cnode_ptr,
                    if (name_slice) |n| n.ptr else null,
                    if (name_slice) |n| n.len else 0,
                );
            };
            if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return errFromRtCode(cr.err_code);
            if (name_slice) |n| abi_rt.zrt_set_fn_name(it, cr.val, n.ptr, n.len);
            try setRegTracked(frame, frame_regs, @intCast(a), .{ .bits = cr.val });
            return null;
        },
        .call, .tail_call => {
            if (a >= frame_regs.len or b >= frame_regs.len) return error.InvalidRegister;
            const cache_slice = frame.block.call_target_cache;
            if (c >= cache_slice.len) return error.InvalidRegister;
            const cache = &cache_slice[c];
            const start = @as(usize, b) + 1;
            const end = start + cache.arg_count;
            if (end > frame_regs.len) return error.InvalidRegister;
            const callee = frame_regs[b];
            const this_value = if (cache.this_reg) |r| frame_regs[r] else JSValue.UNDEFINED;
            clearGlobalCache();
            const result = try callFallback(frame, allocator, callee, this_value, frame_regs[start..end]);
            if (target_op == .tail_call) return result;
            try setRegTracked(frame, frame_regs, @intCast(a), result);
            return null;
        },
        .call_global, .tail_call_global => {
            if (a >= frame_regs.len or b >= frame_regs.len) return error.InvalidRegister;
            const cache_slice: []codeblock.CallSiteCache = @constCast(frame.block.call_target_cache);
            if (c >= cache_slice.len) return error.InvalidRegister;
            const cache = &cache_slice[c];
            const start = @as(usize, b) + 1;
            const end = start + cache.arg_count;
            if (end > frame_regs.len) return error.InvalidRegister;
            const gname = cache.global_name orelse return error.InvalidConstant;
            const env = frame.closure_env orelse return error.UnsupportedOpcode;
            if (cache.callee == null or cache.global_version != global_version) {
                try resolveCallGlobalCache(frame, cache, env, gname);
            }
            const callee = cache.callee.?;
            clearGlobalCache();
            const result = try callFallback(frame, allocator, callee, JSValue.UNDEFINED, frame_regs[start..end]);
            if (target_op == .tail_call_global) return result;
            try setRegTracked(frame, frame_regs, @intCast(a), result);
            return null;
        },
        .call_spread => {
            if (a >= frame_regs.len or b + 1 >= frame_regs.len) return error.InvalidRegister;
            const cache_slice = frame.block.call_target_cache;
            if (c >= cache_slice.len) return error.InvalidRegister;
            const cache = &cache_slice[c];
            const args_arr = frame_regs[b + 1];
            if (!args_arr.isArray()) return error.UnsupportedOpcode;
            const this_value = if (cache.this_reg) |r| frame_regs[r] else JSValue.UNDEFINED;
            try callNativeFallback(allocator, frame, frame_regs, @intCast(a), frame_regs[b], this_value, args_arr.asArray().value.toSlice());
            return null;
        },
        .typeof_global => {
            if (a >= frame_regs.len) return error.InvalidRegister;
            if (b >= frame.block.constants.len) return error.InvalidConstant;
            const cval = frame.block.constants[b];
            if (cval != .property_key) return error.InvalidConstant;
            const name = cval.property_key;
            if (frame.closure_env) |env| {
                var lr: abi_rt.ZrtEnvLookupResult = .{};
                abi_rt.zrt_env_lookup(env, name.ptr, name.len, &lr);
                switch (@as(abi_rt.ZrtEnvLookupKind, @fromBackingInt(lr.kind))) {
                    .found => {
                        const v: JSValue = .{ .bits = lr.val };
                        const t_str = if (frame.interp) |it| (if (abi_rt.zrt_is_function_prototype(it, v.bits) != 0) "function" else v.typeOf()) else v.typeOf();
                        const str = try JSValue.newString(allocator, t_str);
                        gcTrackIfInterp(frame, str);
                        try setRegTracked(frame, frame_regs, @intCast(a), str);
                        return null;
                    },
                    .tdz => {
                        if (frame.interp) |it| {
                            var mbuf: [128]u8 = undefined;
                            const msg = std.fmt.bufPrint(&mbuf, "Cannot access '{s}' before initialization", .{name}) catch "Cannot access variable before initialization";
                            return throwRtErr(it, true, msg);
                        }
                        return error.UnsupportedOpcode;
                    },
                    .not_found => {},
                }
            }
            const undef_s = try JSValue.newString(allocator, "undefined");
            gcTrackIfInterp(frame, undef_s);
            try setRegTracked(frame, frame_regs, @intCast(a), undef_s);
            return null;
        },
        .return_value => {
            if (a >= frame_regs.len) return error.InvalidRegister;
            const raw = frame_regs[a];
            return if (needsDeinit(raw)) raw.retain() else raw;
        },
        else => return error.UnsupportedOpcode,
    }
}

test "vm executes arithmetic and retains its result" {
    try std.testing.expect(@sizeOf(CallFrame) <= 64);
    var block = codeblock.CodeBlock{
        .ops = &.{
            .{ .opcode = .load_local, .a = 2, .b = 0 },
            .{ .opcode = .load_local, .a = 3, .b = 1 },
            .{ .opcode = .add, .a = 4, .b = 2, .c = 3 },
            .{ .opcode = .return_value, .a = 4 },
        },
        .local_count = 2,
        .register_count = 5,
        .param_count = 2,
    };
    const value = try vmCall(std.testing.allocator, &block, null, JSValue.UNDEFINED, &.{ JSValue.fromNumber(2), JSValue.fromNumber(3) }, null);
    defer value.deinit();
    try std.testing.expect(value.isNumber());
    try std.testing.expectEqual(@as(f64, 5), value.asNumber());
}

test "vm executes wide (>255 registers and constants) and jump_wide" {
    var consts: [270]codeblock.Constant = undefined;
    for (&consts, 0..) |*c, i| {
        c.* = .{ .number = @floatFromInt(i) };
    }
    const target_reg: u16 = 300;
    const target_const: u16 = 269;
    var block = codeblock.CodeBlock{
        .ops = &.{
            // 0..1: wide load_const r300, #269
            .{ .opcode = .wide, .a = target_reg >> 8, .b = target_const >> 8 },
            .{ .opcode = .load_const, .a = @truncate(target_reg), .b = @truncate(target_const) },
            // 2: jump_wide -> 4 (skipping 3)
            .{ .opcode = .jump_wide, .a = 0, .b = 0, .c = 4 },
            // 3: skipped
            .{ .opcode = .return_undefined },
            // 4..5: wide return_value r300
            .{ .opcode = .wide, .a = target_reg >> 8 },
            .{ .opcode = .return_value, .a = @truncate(target_reg) },
        },
        .constants = &consts,
        .local_count = 0,
        .register_count = 320,
        .param_count = 0,
    };
    const dis = try codeblock.disassemble(std.testing.allocator, &block);
    defer std.testing.allocator.free(dis);
    try std.testing.expect(std.mem.indexOf(u8, dis, "wide load_const 300, 269") != null);
    try std.testing.expect(std.mem.indexOf(u8, dis, "jump_wide 4") != null);

    const value = try vmCall(std.testing.allocator, &block, null, JSValue.UNDEFINED, &.{}, null);
    defer value.deinit();
    try std.testing.expect(value.isNumber());
    try std.testing.expectEqual(@as(f64, 269), value.asNumber());
}
