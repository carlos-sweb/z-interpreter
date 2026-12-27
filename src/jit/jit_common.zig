//! Shared JIT constants, layout offsets, and emitters used by the
//! whole-function tiers and the OSR compiler.

pub const std = @import("std");
pub const Allocator = std.mem.Allocator;
pub const abi_jit = @import("abi_jit");
// TODO(3C-2): remove direct imports of zvalue/zstring/environment/codeblock/vm/builtins
// once all osr_*.zig and whole_fn.zig/fast_int_ascii.zig read exclusively from g_layout/g_helpers.
pub const zvalue = @import("zvalue");
pub const zstring = @import("zstring");
pub const JSValue = zvalue.JSValue;
pub const environment_mod = @import("../environment.zig");
pub const Environment = environment_mod.Environment;
pub const codeblock = @import("../bytecode/codeblock.zig");
pub const vm = @import("../bytecode/vm.zig");
pub const math_builtins = @import("../math_builtins.zig");
pub const string_builtins = @import("../string_builtins.zig");
pub const abi = @import("abi.zig");
pub const masm = @import("masm.zig");
pub const Masm = masm.Masm;
pub const Gpr = abi.Gpr;
pub const Fpr = abi.Fpr;
pub const code_memory = @import("code_memory.zig");
pub const CodeAllocation = code_memory.CodeAllocation;
pub const Label = masm.Label;

/// Runtime-initialized layout & helper tables filled via `zjit_init`.
pub var g_layout: abi_jit.JitLayoutTable = .{};
pub var g_helpers: abi_jit.JitHelperTable = .{};
pub var g_jit_initialized: bool = false;

pub export fn zjit_init(layout: *const abi_jit.JitLayoutTable, helpers: *const abi_jit.JitHelperTable) callconv(.c) void {
    g_layout = layout.*;
    g_helpers = helpers.*;
    g_jit_initialized = true;
}

extern fn zrt_fill_jit_layout(out: *abi_jit.JitLayoutTable) callconv(.c) void;
extern fn zvm_fill_jit_helpers(out: *abi_jit.JitHelperTable) callconv(.c) void;

pub fn ensureInitialized() void {
    if (g_jit_initialized) return;
    var layout: abi_jit.JitLayoutTable = .{};
    var helpers: abi_jit.JitHelperTable = .{};
    zrt_fill_jit_layout(&layout);
    zvm_fill_jit_helpers(&helpers);
    zjit_init(&layout, &helpers);
}

pub const JitFn = codeblock.JitFn;
pub const OsrFn = codeblock.OsrFn;
pub const JitGlobalSlot = codeblock.JitGlobalSlot;
pub const JitRuntimeContext = codeblock.JitRuntimeContext;
pub const HOT_THRESHOLD: u32 = 32;
pub const OSR_THRESHOLD: u32 = 64;
pub const HEADER_FUNCTION: u32 = blk: {
    const dummy: JSValue = JSValue.fromHeap(.function, @as(*zvalue.Rc(zvalue.Callable), @ptrFromInt(8)));
    break :blk @intCast(dummy.bits >> 47);
};
pub const HEADER_ARRAY: u32 = blk: {
    const dummy: JSValue = JSValue.fromHeap(.array, @as(*zvalue.Rc(zvalue.ZArray(JSValue)), @ptrFromInt(8)));
    break :blk @intCast(dummy.bits >> 47);
};
pub const HEADER_OBJECT: u32 = blk: {
    const dummy: JSValue = JSValue.fromHeap(.object, @as(*zvalue.Rc(zvalue.ZObject(JSValue)), @ptrFromInt(8)));
    break :blk @intCast(dummy.bits >> 47);
};
pub const StringBox = zvalue.Rc(zstring.ZString);
pub const ZStr = zstring.ZString;
pub const HEADER_STRING: u32 = blk: {
    const dummy: JSValue = JSValue.fromHeap(.string, @as(*StringBox, @ptrFromInt(8)));
    break :blk @intCast(dummy.bits >> 47);
};
pub const HEADER_TYPED_ARRAY_BITS: u64 = blk: {
    const dummy: JSValue = JSValue.fromHeap(.typed_array, @as(*zvalue.Rc(zvalue.TypedArrayBox), @ptrFromInt(8)));
    break :blk dummy.bits & JSValue.TAG15_MASK;
};

pub const str_val_off: i32 = @intCast(@offsetOf(StringBox, "value"));
pub const str_data_ptr_off: i32 = str_val_off + @as(i32, @intCast(@offsetOf(ZStr, "data")));
pub const str_data_len_off: i32 = str_data_ptr_off + @as(i32, @intCast(@sizeOf(usize)));
comptime {
    std.debug.assert(@sizeOf([]const u8) == 2 * @sizeOf(usize));
    std.debug.assert(str_data_len_off == str_data_ptr_off + @as(i32, @intCast(@sizeOf(usize))));
}

pub const ObjectBox = zvalue.Rc(zvalue.ZObject(JSValue));
pub const ZObj = zvalue.ZObject(JSValue);
pub const PropMap = @TypeOf(@as(ZObj, undefined).properties);
pub const PropDataList = PropMap.DataList;
pub const PropEntry = PropMap.Data;
pub const Prop = @TypeOf(@as(PropEntry, undefined).value);
pub const KeySlice = @TypeOf(@as(PropEntry, undefined).key);

pub const PropIC = struct {
    block: ?*const codeblock.CodeBlock = null,
    key_ptr: [*]const u8 = undefined,
    interned_key_ptr: ?[*]const u8 = null,
    pc: u32 = 0,
    shape_id: u32 = 0,
    next_shape: u32 = 0,
    cached_shape_id: u32 = 0,
    slot_idx: u32 = 0,
};

pub const key_byte_offset_multiplier: usize = blk: {
    var dummy: PropDataList = .empty;
    dummy.capacity = 1;
    dummy.len = 1;
    dummy.bytes = @ptrFromInt(0x1000);
    const slice_ptr = @intFromPtr(dummy.items(.key).ptr);
    break :blk slice_ptr - 0x1000;
};
pub const key_size: i32 = @intCast(@sizeOf(KeySlice));
pub const key_ptr_offset: i32 = blk: {
    const dummy_key: *KeySlice = @ptrFromInt(0x1000);
    break :blk @intCast(@intFromPtr(&dummy_key.ptr) - 0x1000);
};

pub const value_byte_offset_multiplier: usize = blk: {
    var dummy: PropDataList = .empty;
    dummy.capacity = 1;
    dummy.len = 1;
    dummy.bytes = @ptrFromInt(0x1000);
    const slice_ptr = @intFromPtr(dummy.items(.value).ptr);
    break :blk slice_ptr - 0x1000;
};

pub const box_val_offset: i32 = @offsetOf(ObjectBox, "value");
pub const zobj_shape_id_offset: i32 = box_val_offset + @offsetOf(ZObj, "shape_id");
pub const zobj_cached_shape_id_offset: i32 = box_val_offset + @offsetOf(ZObj, "cached_shape_id");
pub const zobj_cached_len_offset: i32 = box_val_offset + @offsetOf(ZObj, "cached_len");
pub const zobj_active_len_offset: i32 = box_val_offset + @offsetOf(ZObj, "active_len");
pub const zobj_is_frozen_offset: i32 = box_val_offset + @offsetOf(ZObj, "is_frozen");
pub const zobj_is_extensible_offset: i32 = box_val_offset + @offsetOf(ZObj, "is_extensible");
pub const zobj_prototype_offset: i32 = box_val_offset + @offsetOf(ZObj, "prototype");
pub const raw_zobj_shape_id_offset: i32 = @offsetOf(ZObj, "shape_id");
pub const raw_zobj_cached_len_offset: i32 = @offsetOf(ZObj, "cached_len");
pub const raw_zobj_entries_bytes_offset: i32 = @offsetOf(ZObj, "properties") + @offsetOf(PropMap, "entries") + @offsetOf(PropDataList, "bytes");
pub const zobj_entries_offset: i32 = box_val_offset + @offsetOf(ZObj, "properties") + @offsetOf(PropMap, "entries");
pub const zobj_entries_bytes_offset: i32 = zobj_entries_offset + @offsetOf(PropDataList, "bytes");
pub const zobj_entries_len_offset: i32 = zobj_entries_offset + @offsetOf(PropDataList, "len");
pub const zobj_entries_cap_offset: i32 = zobj_entries_offset + @offsetOf(PropDataList, "capacity");

pub const prop_val_offset: i32 = @offsetOf(Prop, "value");
pub const prop_desc_offset: i32 = @offsetOf(Prop, "descriptor");
pub const prop_size: i32 = @intCast(@sizeOf(Prop));

pub const ic_size: i32 = @intCast(@sizeOf(PropIC));
pub const ic_block_offset: i32 = @offsetOf(PropIC, "block");
pub const ic_key_ptr_offset: i32 = @offsetOf(PropIC, "key_ptr");
pub const ic_interned_key_ptr_offset: i32 = @offsetOf(PropIC, "interned_key_ptr");
pub const ic_pc_offset: i32 = @offsetOf(PropIC, "pc");
pub const ic_shape_id_offset: i32 = @offsetOf(PropIC, "shape_id");
pub const ic_next_shape_offset: i32 = @offsetOf(PropIC, "next_shape");
pub const ic_cached_shape_id_offset: i32 = @offsetOf(PropIC, "cached_shape_id");
pub const ic_slot_idx_offset: i32 = @offsetOf(PropIC, "slot_idx");

pub const jit_rt_global_ver_ptr_off: i32 = @offsetOf(codeblock.JitRuntimeContext, "global_version_ptr");
pub const jit_rt_env_struct_ver_ptr_off: i32 = @offsetOf(codeblock.JitRuntimeContext, "env_struct_version_ptr");
pub const ctx_frame_ptr_offset: i32 = @offsetOf(codeblock.OsrContext, "frame_ptr");
pub const ctx_prop_ic_ptr_offset: i32 = @offsetOf(codeblock.OsrContext, "prop_ic_ptr");
pub const ctx_jit_rt_off: i32 = @offsetOf(codeblock.OsrContext, "jit_rt");
pub const ctx_global_ver_ptr_off: i32 = ctx_jit_rt_off + jit_rt_global_ver_ptr_off;
pub const ctx_env_struct_ver_ptr_off: i32 = ctx_jit_rt_off + jit_rt_env_struct_ver_ptr_off;
pub const ctx_global_obj_offset: i32 = @offsetOf(codeblock.OsrContext, "global_obj_box_ptr");
pub const frame_closure_env_offset: i32 = @offsetOf(vm.CallFrame, "closure_env");
pub const frame_has_rc_offset: i32 = @offsetOf(vm.CallFrame, "has_rc");

pub noinline fn jitMathRound(bits: u64, mode: u32) callconv(.c) u64 {
    const val: f64 = @bitCast(bits);
    const res: f64 = switch (mode) {
        0 => @floor(val),
        1 => @ceil(val),
        2 => @trunc(val),
        else => val,
    };
    return JSValue.fromNumber(res).bits;
}

pub const MathIntrinsicGuard = struct {
    prop_name: []const u8 = "",
    expected_bits: u64 = 0,
};

pub noinline fn jitCheckMathIntrinsic(
    ctx: *codeblock.OsrContext,
    prop_ptr: [*]const u8,
    prop_len: usize,
    expected_bits: u64,
) callconv(.c) u64 {
    const frame: *vm.CallFrame = @ptrCast(@alignCast(ctx.frame_ptr));
    const env = frame.closure_env orelse return 1;
    const prop_name = prop_ptr[0..prop_len];
    var cur: ?*Environment = env;
    while (cur) |e| : (cur = e.parent) {
        if (e.tdz.contains("Math")) return 1;
        if (e.bindingIndex("Math")) |idx| {
            const math_val = e.bindings.items[idx].value;
            if (!math_val.isObject()) return 1;
            const rec = math_val.asObject().value.getOwnRecord(prop_name) orelse return 1;
            if (rec.isAccessor()) return 1;
            return if (rec.value.bits == expected_bits) 0 else 1;
        }
    }
    return 1;
}

pub noinline fn jitGetPropInlinedOsr(
    ctx: *codeblock.OsrContext,
    obj_bits: u64,
    key_ptr: [*]const u8,
    key_len: usize,
    ic: *codeblock.OsrPropIC,
    out_val: *u64,
) callconv(.c) u8 {
    const key = key_ptr[0..key_len];
    const obj: JSValue = .{ .bits = obj_bits };
    if (obj.isObject()) {
        const box = obj.asObject();
        if (@intFromPtr(box) != ctx.global_obj_box_ptr) {
            if (box.value.cached_len > 0) box.value.syncPartialRecycle();
            if (box.value.properties.getIndex(key)) |slot_idx| {
                const rec = &box.value.properties.entries.items(.value)[slot_idx];
                if (rec.isAccessor()) return 1;
                if (!rec.value.isNumber()) return 1;
                ic.* = .{
                    .shape_id = box.value.shape_id,
                    .slot_idx = @intCast(slot_idx),
                    .slot_byte_off = @as(u64, @intCast(slot_idx)) * @sizeOf(Prop),
                };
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
pub const osr_ic_shape_off: i32 = @offsetOf(codeblock.OsrPropIC, "shape_id");
pub const osr_ic_slot_off: i32 = @offsetOf(codeblock.OsrPropIC, "slot_idx");
pub const osr_ic_slot_byte_off: i32 = @offsetOf(codeblock.OsrPropIC, "slot_byte_off");
pub const osr_ic_next_shape_off: i32 = @offsetOf(codeblock.OsrPropIC, "next_shape");
pub const osr_ic_cached_shape_off: i32 = @offsetOf(codeblock.OsrPropIC, "cached_shape_id");
pub const obj_rc_off: i32 = @intCast(@offsetOf(ObjectBox, "_count"));
pub const zobj_is_sealed_offset: i32 = box_val_offset + @offsetOf(ZObj, "is_sealed");
pub const zobj_is_error_data_offset: i32 = box_val_offset + @offsetOf(ZObj, "is_error_data");

pub const ArrayBox = zvalue.Rc(zvalue.ZArray(JSValue));
pub const ZArr = zvalue.ZArray(JSValue);
pub const ArrList = @FieldType(ZArr, "items");
pub const HoleyState = ZArr.HoleyState;
pub const HoleMaskList = @FieldType(HoleyState, "hole_mask");
pub const arr_rc_off: i32 = @intCast(@offsetOf(ArrayBox, "_count"));
pub const arr_val_off: i32 = @intCast(@offsetOf(ArrayBox, "value"));
pub const arr_holey_off: i32 = arr_val_off + @as(i32, @intCast(@offsetOf(ZArr, "holey")));
pub const arr_list_off: i32 = arr_val_off + @as(i32, @intCast(@offsetOf(ZArr, "items")));
pub const arr_items_ptr_off: i32 = arr_list_off + @as(i32, @intCast(@offsetOf(ArrList, "items")));
pub const arr_items_len_off: i32 = arr_items_ptr_off + 8;
pub const arr_items_cap_off: i32 = arr_list_off + @as(i32, @intCast(@offsetOf(ArrList, "capacity")));
pub const h_mask_off: i32 = @intCast(@offsetOf(HoleyState, "hole_mask"));
pub const h_mask_ptr_off: i32 = h_mask_off + @as(i32, @intCast(@offsetOf(HoleMaskList, "items")));
pub const h_mask_len_off: i32 = h_mask_ptr_off + 8;
pub const h_is_holey_off: i32 = @intCast(@offsetOf(HoleyState, "is_holey"));
pub const h_log_len_off: i32 = @intCast(@offsetOf(HoleyState, "logical_length"));

pub fn constantName(block: *const codeblock.CodeBlock, idx: u8) ?[]const u8 {
    if (idx >= block.constants.len) return null;
    return switch (block.constants[idx]) {
        .string, .property_key => |s| s,
        else => null,
    };
}

pub fn jitResolveGlobalSlot(
    env_ptr: ?*anyopaque,
    name_ptr: [*]const u8,
    name_len: usize,
    slot: *JitGlobalSlot,
) callconv(.c) u8 {
    const env: *Environment = @ptrCast(@alignCast(env_ptr orelse return 1));
    const name = name_ptr[0..name_len];
    var cur: ?*Environment = env;
    while (cur) |e| : (cur = e.parent) {
        if (e.tdz.contains(name)) return 1;
        if (e.bindingIndex(name)) |idx| {
            slot.* = .{
                .env = env_ptr,
                .value_ptr = &e.bindings.items[idx].value,
                .struct_version = environment_mod.env_struct_version,
                .is_mutable = @intFromBool(!e.consts.contains(name)),
            };
            return 0;
        }
    }
    return 1;
}

pub noinline fn emitGlobalSlotLookup(
    m: *Masm,
    slot_addr: u64,
    name: []const u8,
    bailout_label: Label,
) !void {
    const resolve_label = try m.createLabel();
    const hit_label = try m.createLabel();

    try m.movImm64(.r7, slot_addr);
    try m.load64(.r8, abi.REG_RT_CTX, jit_rt_env_struct_ver_ptr_off);
    // slot.env == REG_ENV (offset 0)
    try m.load64(.r0, .r7, 0);
    try m.cmp64(.r0, abi.REG_ENV);
    try m.branch(.ne, resolve_label);
    // slot.struct_version == *env_struct_version_ptr (offset 16)
    try m.load64(.r0, .r8, 0);
    try m.load64(.r1, .r7, 16);
    try m.cmp64(.r0, .r1);
    try m.branch(.eq, hit_label);

    m.bindLabel(resolve_label);
    try m.callC(@intFromPtr(&jitResolveGlobalSlot), &.{
        .{ .gpr = abi.REG_ENV },
        .{ .imm64 = @intFromPtr(name.ptr) },
        .{ .imm64 = name.len },
        .{ .gpr = .r7 },
    }, true);
    try m.test64(.r0, .r0);
    try m.branch(.ne, bailout_label);
    try m.movImm64(.r7, slot_addr);

    m.bindLabel(hit_label);
}

pub noinline fn emitGuardNonHeapInOsr(m: *Masm, reg_idx: u8, _: Label) !void {
    const clean_lbl = try m.createLabel();
    try m.loadJsSlot(.r2, reg_idx);
    try m.branchIfNonHeap(.r2, clean_lbl);
    try m.push(.r0);
    try m.push(.r1);
    try m.callC(@intFromPtr(&vm.jitDeinitSlot), &.{
        .{ .addr = .{ .base = abi.REG_REGS, .disp = @intCast(@as(usize, reg_idx) * 8) } },
    }, false);
    try m.pop(.r1);
    try m.pop(.r0);
    m.bindLabel(clean_lbl);
}

pub noinline fn emitCmpToBool(m: *Masm, opcode: codeblock.Opcode) !void {
    // Assumes fp0 = lhs, fp1 = rhs; produces JSValue.fromBool(result) in r0.
    const done_lbl = try m.createLabel();
    const true_lbl = try m.createLabel();

    switch (opcode) {
        .lt_num, .lt_local_const => {
            try m.cmpF64(.fp1, .fp0);
            try m.branch(.u_gt, true_lbl);
        },
        .le_num, .le_local_const => {
            try m.cmpF64(.fp1, .fp0);
            try m.branch(.u_ge, true_lbl);
        },
        .gt_num, .gt_local_const => {
            try m.cmpF64(.fp0, .fp1);
            try m.branch(.u_gt, true_lbl);
        },
        .ge_num, .ge_local_const => {
            try m.cmpF64(.fp0, .fp1);
            try m.branch(.u_ge, true_lbl);
        },
        .eq, .loose_eq, .eq_local_const => {
            const false_lbl = try m.createLabel();
            try m.cmpF64(.fp0, .fp1);
            try m.branch(.unordered, false_lbl);
            try m.branch(.eq, true_lbl);
            m.bindLabel(false_lbl);
        },
        .ne, .loose_ne => {
            try m.cmpF64(.fp0, .fp1);
            try m.branch(.unordered, true_lbl);
            try m.branch(.ne, true_lbl);
        },
        else => unreachable,
    }
    try m.movImm64(.r0, JSValue.fromBool(false).bits);
    try m.jmp(done_lbl);
    m.bindLabel(true_lbl);
    try m.movImm64(.r0, JSValue.fromBool(true).bits);
    m.bindLabel(done_lbl);
}

pub noinline fn emitCondJump(m: *Masm, is_true_jump: bool, src_reg: u8, target_lbl: Label, bail_lbl: Label) !void {
    const num_lbl = try m.createLabel();
    const fallthrough_lbl = try m.createLabel();

    try m.loadJsSlot(.r0, src_reg);
    try m.cmp64(.r0, abi.REG_BASE_TAG);
    try m.branch(.u_lt, num_lbl);

    try m.cmp64(.r0, abi.REG_BASE_TAG);
    try m.branch(.eq, if (is_true_jump) fallthrough_lbl else target_lbl);

    try m.movImm64(.r1, JSValue.NULL.bits);
    try m.cmp64(.r0, .r1);
    try m.branch(.eq, if (is_true_jump) fallthrough_lbl else target_lbl);

    try m.movImm64(.r1, JSValue.fromBool(false).bits);
    try m.cmp64(.r0, .r1);
    try m.branch(.eq, if (is_true_jump) fallthrough_lbl else target_lbl);

    try m.movImm64(.r1, JSValue.fromBool(true).bits);
    try m.cmp64(.r0, .r1);
    try m.branch(.ne, bail_lbl);
    try m.jmp(if (is_true_jump) target_lbl else fallthrough_lbl);

    m.bindLabel(num_lbl);
    try m.bitcastGprToFpr(.fp0, .r0);
    try m.zeroF64(.fp1);
    try m.cmpF64(.fp0, .fp1);
    if (is_true_jump) {
        try m.branch(.unordered, fallthrough_lbl);
        try m.branch(.ne, target_lbl);
    } else {
        try m.branch(.unordered, target_lbl);
        try m.branch(.eq, target_lbl);
    }
    m.bindLabel(fallthrough_lbl);
}

pub noinline fn emitSharedOp(m: *Masm, block: *const codeblock.CodeBlock, op: codeblock.Op, is_osr: bool, bail_lbl: Label) !bool {
    switch (op.opcode) {
        .load_null => {
            if (is_osr) try emitGuardNonHeapInOsr(m, op.a, bail_lbl);
            try m.movImm64(.r0, JSValue.NULL.bits);
            try m.storeJsSlot(op.a, .r0);
            return true;
        },
        .load_true => {
            if (is_osr) try emitGuardNonHeapInOsr(m, op.a, bail_lbl);
            try m.movImm64(.r0, JSValue.fromBool(true).bits);
            try m.storeJsSlot(op.a, .r0);
            return true;
        },
        .load_false => {
            if (is_osr) try emitGuardNonHeapInOsr(m, op.a, bail_lbl);
            try m.movImm64(.r0, JSValue.fromBool(false).bits);
            try m.storeJsSlot(op.a, .r0);
            return true;
        },
        .not => {
            try m.loadJsSlot(.r0, op.b);
            const false_bits = JSValue.fromBool(false).bits;
            const true_bits = JSValue.fromBool(true).bits;
            const is_false_lbl = try m.createLabel();
            const store_lbl = try m.createLabel();
            try m.movImm64(.r1, false_bits);
            try m.cmp64(.r0, .r1);
            try m.branch(.eq, is_false_lbl);
            try m.movImm64(.r2, true_bits);
            try m.cmp64(.r0, .r2);
            try m.branch(.ne, bail_lbl);
            try m.mov64(.r0, .r1);
            try m.jmp(store_lbl);
            m.bindLabel(is_false_lbl);
            try m.movImm64(.r0, true_bits);
            m.bindLabel(store_lbl);
            if (is_osr and op.a != op.b) try emitGuardNonHeapInOsr(m, op.a, bail_lbl);
            try m.storeJsSlot(op.a, .r0);
            return true;
        },
        .neg => {
            try m.loadJsSlot(.r0, op.b);
            try m.branchIfNotNumber(.r0, bail_lbl);
            if (is_osr and op.a != op.b) try emitGuardNonHeapInOsr(m, op.a, bail_lbl);
            try m.bitcastGprToFpr(.fp0, .r0);
            try m.movImm64(.r1, 0x8000_0000_0000_0000);
            try m.xor64(.r0, .r1);
            try m.cmpF64(.fp0, .fp0);
            try m.movImm64(.r1, JSValue.CANONICAL_NAN);
            try m.cmovUnordered64(.r0, .r1);
            try m.storeJsSlot(op.a, .r0);
            return true;
        },
        .div_num => {
            try m.loadJsSlot(.r0, op.b);
            try m.branchIfNotNumber(.r0, bail_lbl);
            try m.loadJsSlot(.r1, op.c);
            try m.branchIfNotNumber(.r1, bail_lbl);
            if (is_osr and op.a != op.b and op.a != op.c) try emitGuardNonHeapInOsr(m, op.a, bail_lbl);
            try m.bitcastGprToFpr(.fp0, .r0);
            try m.bitcastGprToFpr(.fp1, .r1);
            try m.divF64(.fp0, .fp1);
            try m.canonicalizeF64ToGpr(.r0, .fp0, .r1);
            try m.storeJsSlot(op.a, .r0);
            return true;
        },
        .mod_num => {
            try m.loadJsSlot(.r0, op.b);
            try m.branchIfNotNumber(.r0, bail_lbl);
            try m.loadJsSlot(.r1, op.c);
            try m.branchIfNotNumber(.r1, bail_lbl);
            // lhs: positive exact integer in [0, 2^53 - 1] (also rejects -0.0 via sign bit)
            try m.mov64(.r2, .r0);
            try m.shrImm64(.r2, 63);
            try m.test64(.r2, .r2);
            try m.branch(.ne, bail_lbl);
            try m.bitcastGprToFpr(.fp0, .r0);
            try m.truncF64ToI64(.r0, .fp0);
            try m.mov64(.r2, .r0);
            try m.shrImm64(.r2, 53);
            try m.test64(.r2, .r2);
            try m.branch(.ne, bail_lbl);
            try m.int64ToF64(.fp2, .r0);
            try m.cmpF64(.fp0, .fp2);
            try m.branch(.unordered, bail_lbl);
            try m.branch(.ne, bail_lbl);
            // rhs: strictly positive exact integer in [1, 2^53 - 1]
            try m.mov64(.r2, .r1);
            try m.shrImm64(.r2, 63);
            try m.test64(.r2, .r2);
            try m.branch(.ne, bail_lbl);
            try m.bitcastGprToFpr(.fp1, .r1);
            try m.truncF64ToI64(.r1, .fp1);
            try m.mov64(.r2, .r1);
            try m.shrImm64(.r2, 53);
            try m.test64(.r2, .r2);
            try m.branch(.ne, bail_lbl);
            try m.test64(.r1, .r1);
            try m.branch(.eq, bail_lbl);
            try m.int64ToF64(.fp2, .r1);
            try m.cmpF64(.fp1, .fp2);
            try m.branch(.unordered, bail_lbl);
            try m.branch(.ne, bail_lbl);
            if (is_osr and op.a != op.b and op.a != op.c) try emitGuardNonHeapInOsr(m, op.a, bail_lbl);
            try m.udiv64(.r1);
            try m.int64ToF64(.fp0, .r2);
            try m.bitcastFprToGpr(.r0, .fp0);
            try m.storeJsSlot(op.a, .r0);
            return true;
        },
        .not_bits => {
            const slow_lbl = try m.createLabel();
            const done_lbl = try m.createLabel();
            try m.loadJsSlot(.r0, op.b);
            try m.branchIfNotNumber(.r0, bail_lbl);
            try m.bitcastGprToFpr(.fp0, .r0);
            try m.truncF64ToI32(.r0, .fp0);
            try m.cmpImm32(.r0, -0x80000000);
            try m.branch(.eq, slow_lbl);
            if (is_osr and op.a != op.b) try emitGuardNonHeapInOsr(m, op.a, bail_lbl);
            try m.not32(.r0);
            try m.int32ToF64(.fp0, .r0);
            try m.bitcastFprToGpr(.r0, .fp0);
            try m.storeJsSlot(op.a, .r0);
            try m.jmp(done_lbl);

            m.bindLabel(slow_lbl);
            try m.callC(@intFromPtr(&vm.jitBitwise), &.{
                .{ .gpr = abi.REG_REGS },
                .{ .imm32 = op.a },
                .{ .imm32 = op.b },
                .{ .imm32 = op.b },
                .{ .imm32 = 6 },
            }, !is_osr);
            try m.test64(.r0, .r0);
            try m.branch(.ne, bail_lbl);
            m.bindLabel(done_lbl);
            return true;
        },
        .and_bits, .or_bits, .xor_bits, .shl, .shr, .ushr => {
            const slow_lbl = try m.createLabel();
            const done_lbl = try m.createLabel();
            try m.loadJsSlot(.r0, op.b);
            try m.branchIfNotNumber(.r0, bail_lbl);
            try m.loadJsSlot(.r1, op.c);
            try m.branchIfNotNumber(.r1, bail_lbl);
            try m.bitcastGprToFpr(.fp0, .r0);
            try m.bitcastGprToFpr(.fp1, .r1);
            try m.truncF64ToI32(.r0, .fp0);
            try m.cmpImm32(.r0, -0x80000000);
            try m.branch(.eq, slow_lbl);
            try m.truncF64ToI32(.r1, .fp1);
            try m.cmpImm32(.r1, -0x80000000);
            try m.branch(.eq, slow_lbl);
            if (is_osr and op.a != op.b and op.a != op.c) try emitGuardNonHeapInOsr(m, op.a, bail_lbl);
            switch (op.opcode) {
                .and_bits => {
                    try m.and32(.r0, .r1);
                    try m.int32ToF64(.fp0, .r0);
                },
                .or_bits => {
                    try m.or32(.r0, .r1);
                    try m.int32ToF64(.fp0, .r0);
                },
                .xor_bits => {
                    try m.xor32(.r0, .r1);
                    try m.int32ToF64(.fp0, .r0);
                },
                .shl => {
                    try m.shl32ByR1(.r0);
                    try m.int32ToF64(.fp0, .r0);
                },
                .shr => {
                    try m.sar32ByR1(.r0);
                    try m.int32ToF64(.fp0, .r0);
                },
                .ushr => {
                    try m.shr32ByR1(.r0);
                    try m.int64ToF64(.fp0, .r0);
                },
                else => unreachable,
            }
            try m.bitcastFprToGpr(.r0, .fp0);
            try m.storeJsSlot(op.a, .r0);
            try m.jmp(done_lbl);

            m.bindLabel(slow_lbl);
            const kind_u32: u32 = switch (op.opcode) {
                .and_bits => 0,
                .or_bits => 1,
                .xor_bits => 2,
                .shl => 3,
                .shr => 4,
                .ushr => 5,
                else => unreachable,
            };
            try m.callC(@intFromPtr(&vm.jitBitwise), &.{
                .{ .gpr = abi.REG_REGS },
                .{ .imm32 = op.a },
                .{ .imm32 = op.b },
                .{ .imm32 = op.c },
                .{ .imm32 = kind_u32 },
            }, !is_osr);
            try m.test64(.r0, .r0);
            try m.branch(.ne, bail_lbl);
            m.bindLabel(done_lbl);
            return true;
        },
        .lt_num, .gt_num, .le_num, .ge_num, .eq, .ne, .loose_eq, .loose_ne => {
            try m.loadJsSlot(.r0, op.b);
            try m.branchIfNotNumber(.r0, bail_lbl);
            try m.loadJsSlot(.r1, op.c);
            try m.branchIfNotNumber(.r1, bail_lbl);
            if (is_osr and op.a != op.b and op.a != op.c) try emitGuardNonHeapInOsr(m, op.a, bail_lbl);
            try m.bitcastGprToFpr(.fp0, .r0);
            try m.bitcastGprToFpr(.fp1, .r1);
            try emitCmpToBool(m, op.opcode);
            try m.storeJsSlot(op.a, .r0);
            return true;
        },
        .lt_local_const, .gt_local_const, .le_local_const, .ge_local_const, .eq_local_const => {
            const c_bits = JSValue.fromNumber(block.constants[op.c].number).bits;
            try m.loadJsSlot(.r0, op.b);
            try m.branchIfNotNumber(.r0, bail_lbl);
            if (is_osr and op.a != op.b) try emitGuardNonHeapInOsr(m, op.a, bail_lbl);
            try m.bitcastGprToFpr(.fp0, .r0);
            try m.movImm64(.r1, c_bits);
            try m.bitcastGprToFpr(.fp1, .r1);
            try emitCmpToBool(m, op.opcode);
            try m.storeJsSlot(op.a, .r0);
            return true;
        },
        else => return false,
    }
}

pub fn isKnownNum(known_num: u64, reg: u8) bool {
    if (reg >= 64) return false;
    return (known_num & (@as(u64, 1) << @intCast(reg))) != 0;
}

pub fn isKnownNonHeap(known_non_heap: u64, reg: u8) bool {
    if (reg >= 64) return false;
    return (known_non_heap & (@as(u64, 1) << @intCast(reg))) != 0;
}

pub fn markNum(reg: u8, known_num: *u64, known_non_heap: *u64) void {
    if (reg < 64) {
        const mask = @as(u64, 1) << @intCast(reg);
        known_num.* |= mask;
        known_non_heap.* |= mask;
    }
}

pub fn clearReg(reg: u8, known_num: *u64, known_non_heap: *u64) void {
    if (reg < 64) {
        const mask = ~(@as(u64, 1) << @intCast(reg));
        known_num.* &= mask;
        known_non_heap.* &= mask;
    }
}

pub noinline fn emitStringLengthToXmm0(
    m: *Masm,
    str_reg: u8,
    use_r14_prepared: bool,
    bail_lbl: Label,
) !void {
    if (use_r14_prepared) {
        try m.mov64(.r0, abi.REG_ENV);
        try m.movImm64(.r1, 0x3FFF_FFFF_FFFF_FFFF);
        try m.and64(.r0, .r1);
        try m.int64ToF64(.fp0, .r0);
        return;
    }

    try m.loadJsSlot(.r0, str_reg);
    try m.mov64(.r1, .r0);
    try m.shrImm64(.r1, 47);
    try m.cmpImm64(.r1, HEADER_STRING);
    try m.branch(.ne, bail_lbl);

    try m.extractHeapPtr(.r0, .r1);

    try m.callC(@intFromPtr(&vm.jitStringLength), &.{
        .{ .gpr = .r0 },
    }, true);
    try m.int64ToF64(.fp0, .r0);
}

pub noinline fn emitStringCharCodeAtFromXmm0(
    m: *Masm,
    str_reg: u8,
    use_r14_prepared: bool,
    idx_is_exact_int: bool,
    bail_lbl: Label,
) !void {
    const slow_lbl = try m.createLabel();
    const done_lbl = try m.createLabel();

    try m.loadJsSlot(.r0, str_reg);
    if (!use_r14_prepared) {
        try m.mov64(.r1, .r0);
        try m.shrImm64(.r1, 47);
        try m.cmpImm64(.r1, HEADER_STRING);
        try m.branch(.ne, bail_lbl);
    }

    try m.extractHeapPtr(.r0, .r1);

    if (use_r14_prepared) {
        try m.mov64(.r1, abi.REG_ENV);
        try m.shrImm64(.r1, 62);
        try m.test64(.r1, .r1);
        try m.branch(.eq, slow_lbl);

        try m.truncF64ToI64(.r2, .fp0);
        if (!idx_is_exact_int) {
            try m.int64ToF64(.fp1, .r2);
            try m.cmpF64(.fp0, .fp1);
            try m.branch(.unordered, slow_lbl);
            try m.branch(.ne, slow_lbl);
        }

        try m.cmpMem64(.r2, .r0, str_data_len_off);
        try m.branch(.u_ge, slow_lbl);

        try m.load64(.r1, .r0, str_data_ptr_off);
        try m.add64(.r1, .r2);
        try m.loadZeroExt8(.r1, .r1, 0);
        try m.cmpImm64(.r1, 0x80);
        try m.branch(.u_ge, slow_lbl);

        try m.int32ToF64(.fp0, .r1);
        try m.jmp(done_lbl);
    }

    m.bindLabel(slow_lbl);
    try m.callC(@intFromPtr(&vm.jitStringCharCodeAt), &.{
        .{ .gpr = .r0 },
        .{ .fpr_bits = .fp0 },
    }, true);
    try m.bitcastGprToFpr(.fp0, .r0);

    m.bindLabel(done_lbl);
}
