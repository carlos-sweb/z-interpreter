//! Shared JIT constants, layout offsets, and emitters used by the
//! whole-function tiers and the OSR compiler.

pub const std = @import("std");
pub const Allocator = std.mem.Allocator;
pub const abi_jit = @import("abi_jit");
pub const abi_value = @import("abi_value");

/// Pure NaN-box facade backed 100% by `abi_value` (zero `zvalue` import).
pub const JSValue = extern struct {
    bits: abi_value.JsBits,

    pub const CANONICAL_NAN: abi_value.JsBits = abi_value.CANONICAL_NAN;
    pub const BASE_TAG: abi_value.JsBits = abi_value.BASE_TAG;
    pub const HEAP_BASE: abi_value.JsBits = abi_value.HEAP_BASE;
    pub const PTR_MASK: abi_value.JsBits = abi_value.PTR_MASK;
    pub const ALIGNED_PTR_MASK: abi_value.JsBits = abi_value.ALIGNED_PTR_MASK;
    pub const TAG15_MASK: abi_value.JsBits = abi_value.TAG15_MASK;

    pub const UNDEFINED: JSValue = .{ .bits = abi_value.UNDEFINED };
    pub const NULL: JSValue = .{ .bits = abi_value.NULL };
    pub const TRUE: JSValue = .{ .bits = abi_value.TRUE };
    pub const FALSE: JSValue = .{ .bits = abi_value.FALSE };

    pub inline fn fromNumber(n: f64) JSValue {
        return .{ .bits = abi_value.fromNumber(n) };
    }
    pub inline fn fromBool(b: bool) JSValue {
        return .{ .bits = abi_value.fromBool(b) };
    }
    pub inline fn isNumber(self: JSValue) bool {
        return abi_value.isNumber(self.bits);
    }
    pub inline fn isUndefined(self: JSValue) bool {
        return abi_value.isUndefined(self.bits);
    }
    pub inline fn asNumber(self: JSValue) f64 {
        return abi_value.asNumber(self.bits);
    }
};

/// Pure bytecode IR facade backed 100% by `abi_jit` (zero `codeblock.zig` import).
pub const codeblock = struct {
    pub const Opcode = abi_jit.JitOpcode;
    pub const Op = extern struct {
        opcode: Opcode,
        a: u8 = 0,
        b: u8 = 0,
        c: u8 = 0,
    };
    pub const Constant = union(enum) {
        number: f64,
        string: []const u8,
        boolean: bool,
        bigint: []const u8,
        property_key: []const u8,
        other: void,
    };
    pub const Flags = packed struct(u16) {
        is_arrow: bool = false,
        is_generator: bool = false,
        is_async: bool = false,
        needs_arguments: bool = false,
        lexical_this: bool = false,
        has_try: bool = false,
        is_strict: bool = false,
        has_super: bool = false,
        has_nested_fn: bool = false,
        _reserved: u7 = 0,
    };
    pub const CallSiteCache = struct {
        raw_cs: ?*const anyopaque = null,
        arg_count: u8 = 0,
        this_reg: ?u8 = null,
        callee: ?JSValue = null,
        target_block: ?*const CodeBlock = null,
        closure_env: ?*anyopaque = null,
        interp: ?*anyopaque = null,
        global_name: ?[]const u8 = null,
        global_version: u64 = 0,
    };
    pub const CodeBlock = struct {
        raw_block: ?*const anyopaque = null,
        name: ?[]const u8 = null,
        ops: []const Op = &.{},
        constants: []const Constant = &.{},
        call_target_cache: []const CallSiteCache = &.{},
        exception_table: []const u8 = &.{},
        register_count: u16 = 0,
        param_count: u16 = 0,
        local_count: u16 = 0,
        capture_count: u16 = 0,
        flags: Flags = .{},
        jit_failed: bool = false,
        jit_pure_leaf: bool = false,
        jit_string_param_mask: u32 = 0,
        jit_code: ?abi_jit.JitCodeAllocation = null,
        jit_fn: ?abi_jit.JitFn = null,
        jit_global_slots: ?[]abi_jit.JitGlobalSlot = null,
    };
    pub const OsrEntry = struct {
        header_ip: u32 = 0,
        end_ip: u32 = 0,
        failed: bool = false,
        code: ?abi_jit.JitCodeAllocation = null,
        fn_ptr: ?abi_jit.OsrFn = null,
        prop_ics: ?[]OsrPropIC = null,
        global_slots: ?[]abi_jit.JitGlobalSlot = null,
    };
    pub const OsrPropIC = abi_jit.OsrPropIC;
    pub const OsrContext = abi_jit.OsrContext;
    pub const JitRuntimeContext = abi_jit.JitRuntimeContext;
    pub const JitGlobalSlot = abi_jit.JitGlobalSlot;
    pub const JitFn = abi_jit.JitFn;
    pub const OsrFn = abi_jit.OsrFn;
};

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

pub const JitFn = abi_jit.JitFn;
pub const OsrFn = abi_jit.OsrFn;
pub const JitGlobalSlot = abi_jit.JitGlobalSlot;
pub const JitRuntimeContext = abi_jit.JitRuntimeContext;
pub const HOT_THRESHOLD: u32 = 32;
pub const OSR_THRESHOLD: u32 = 64;

pub const HEADER_FUNCTION: u32 = @intCast(abi_value.HEADER_FUNCTION >> 47);
pub const HEADER_ARRAY: u32 = @intCast(abi_value.HEADER_ARRAY >> 47);
pub const HEADER_OBJECT: u32 = @intCast(abi_value.HEADER_OBJECT >> 47);
pub const HEADER_STRING: u32 = @intCast(abi_value.HEADER_STRING >> 47);
pub const HEADER_TYPED_ARRAY_BITS: u64 = abi_value.HEADER_TYPED_ARRAY;

// Populated once by `zjit_init` from `JitLayoutTable` (zero zvalue/zobject/zarray imports).
pub var str_val_off: i32 = 0;
pub var str_inline_off: i32 = 0;
pub var str_tag_byte_off: i32 = 0;
pub var str_heap_ptr_off: i32 = 0;
pub var str_heap_len_off: i32 = 0;
pub var str_sso_flag_mask: u8 = 0x80;
pub var str_sso_len_mask: u8 = 0x1F;

pub const SHAPE_DICT_BIT: u32 = 0x8000_0000;
pub const SHAPE_NON_WRITABLE_BIT: u32 = 0x4000_0000;
pub const SHAPE_NON_DEFAULT_BIT: u32 = 0x2000_0000;
pub const SHAPE_NON_FAST_WRITE_MASK: u32 = SHAPE_DICT_BIT | SHAPE_NON_WRITABLE_BIT;

pub var box_val_offset: i32 = 0;
pub var zobj_inline_slots_offset: i32 = 0;
pub var zobj_ext_slots_ptr_offset: i32 = 0;
pub var zobj_inline_cap: i32 = 4;
pub var slot_stride: i32 = 8;
pub var zobj_shape_id_offset: i32 = 0;
pub var zobj_cached_shape_id_offset: i32 = 0;
pub var zobj_prop_count_offset: i32 = 0;
pub var zobj_cached_len_offset: i32 = 0;
pub var zobj_ext_cap_offset: i32 = 0;
pub var zobj_is_frozen_offset: i32 = 0;
pub var zobj_is_extensible_offset: i32 = 0;
pub var zobj_is_dict_offset: i32 = 0;
pub var zobj_prototype_offset: i32 = 0;
pub var zobj_native_external_offset: i32 = 0;
pub var raw_zobj_inline_slots_offset: i32 = 0;
pub var raw_zobj_ext_slots_ptr_offset: i32 = 0;
pub var raw_zobj_shape_id_offset: i32 = 0;
pub var raw_zobj_prop_count_offset: i32 = 0;
pub var raw_zobj_cached_len_offset: i32 = 0;

pub var obj_rc_off: i32 = 0;
pub var zobj_is_sealed_offset: i32 = 0;
pub var zobj_is_error_data_offset: i32 = 0;

pub var arr_rc_off: i32 = 0;
pub var arr_val_off: i32 = 0;
pub var arr_holey_off: i32 = 0;
pub var arr_items_ptr_off: i32 = 0;
pub var arr_items_len_off: i32 = 0;
pub var arr_items_cap_off: i32 = 0;
pub var h_mask_ptr_off: i32 = 0;
pub var h_mask_len_off: i32 = 0;
pub var h_is_holey_off: i32 = 0;
pub var h_log_len_off: i32 = 0;

pub const PropIC = abi_jit.PropIC;
pub const ic_size: i32 = @intCast(@sizeOf(PropIC));
pub const ic_block_offset: i32 = @offsetOf(PropIC, "block");
pub const ic_key_ptr_offset: i32 = @offsetOf(PropIC, "key_ptr");
pub const ic_interned_key_ptr_offset: i32 = @offsetOf(PropIC, "interned_key_ptr");
pub const ic_pc_offset: i32 = @offsetOf(PropIC, "pc");
pub const ic_shape_id_offset: i32 = @offsetOf(PropIC, "shape_id");
pub const ic_next_shape_offset: i32 = @offsetOf(PropIC, "next_shape");
pub const ic_cached_shape_id_offset: i32 = @offsetOf(PropIC, "cached_shape_id");
pub const ic_slot_idx_offset: i32 = @offsetOf(PropIC, "slot_idx");

pub const jit_rt_global_ver_ptr_off: i32 = @offsetOf(abi_jit.JitRuntimeContext, "global_version_ptr");
pub const jit_rt_env_struct_ver_ptr_off: i32 = @offsetOf(abi_jit.JitRuntimeContext, "env_struct_version_ptr");
pub const ctx_frame_ptr_offset: i32 = @offsetOf(abi_jit.OsrContext, "frame_ptr");
pub const ctx_prop_ic_ptr_offset: i32 = @offsetOf(abi_jit.OsrContext, "prop_ic_ptr");
pub const ctx_jit_rt_off: i32 = @offsetOf(abi_jit.OsrContext, "jit_rt");
pub const ctx_global_ver_ptr_off: i32 = ctx_jit_rt_off + jit_rt_global_ver_ptr_off;
pub const ctx_env_struct_ver_ptr_off: i32 = ctx_jit_rt_off + jit_rt_env_struct_ver_ptr_off;
pub const ctx_global_obj_offset: i32 = @offsetOf(abi_jit.OsrContext, "global_obj_box_ptr");
pub const ctx_object_proto_ptr_off: i32 = @offsetOf(abi_jit.OsrContext, "object_proto_ptr");
pub const ctx_has_host_destroy_off: i32 = @offsetOf(abi_jit.OsrContext, "has_host_destroy_hook");

pub const osr_ic_shape_off: i32 = @offsetOf(abi_jit.OsrPropIC, "shape_id");
pub const osr_ic_slot_off: i32 = @offsetOf(abi_jit.OsrPropIC, "slot_idx");
pub const osr_ic_slot_byte_off: i32 = @offsetOf(abi_jit.OsrPropIC, "slot_byte_off");
pub const osr_ic_next_shape_off: i32 = @offsetOf(abi_jit.OsrPropIC, "next_shape");
pub const osr_ic_cached_shape_off: i32 = @offsetOf(abi_jit.OsrPropIC, "cached_shape_id");

pub export fn zjit_init(layout: *const abi_jit.JitLayoutTable, helpers: *const abi_jit.JitHelperTable) callconv(.c) void {
    g_layout = layout.*;
    g_helpers = helpers.*;

    str_val_off = layout.rc_value_off;
    str_inline_off = layout.str_inline_off;
    str_tag_byte_off = layout.str_tag_byte_off;
    str_heap_ptr_off = layout.str_heap_ptr_off;
    str_heap_len_off = layout.str_heap_len_off;
    str_sso_flag_mask = layout.str_sso_flag_mask;
    str_sso_len_mask = layout.str_sso_len_mask;

    box_val_offset = layout.obj_val_off;
    zobj_inline_slots_offset = layout.obj_inline_slots_off;
    zobj_ext_slots_ptr_offset = layout.obj_ext_slots_ptr_off;
    zobj_inline_cap = layout.obj_inline_cap;
    slot_stride = layout.slot_stride;
    zobj_shape_id_offset = layout.obj_shape_id_off;
    zobj_cached_shape_id_offset = layout.obj_cached_shape_id_off;
    zobj_prop_count_offset = layout.obj_prop_count_off;
    zobj_cached_len_offset = layout.obj_cached_len_off;
    zobj_ext_cap_offset = layout.obj_ext_cap_off;
    zobj_is_frozen_offset = layout.obj_is_frozen_off;
    zobj_is_extensible_offset = layout.obj_is_extensible_off;
    zobj_is_dict_offset = layout.obj_is_dict_off;
    zobj_prototype_offset = layout.obj_proto_off;
    zobj_native_external_offset = layout.obj_native_external_off;
    raw_zobj_inline_slots_offset = layout.raw_obj_inline_slots_off;
    raw_zobj_ext_slots_ptr_offset = layout.raw_obj_ext_slots_ptr_off;
    raw_zobj_shape_id_offset = layout.raw_obj_shape_id_off;
    raw_zobj_prop_count_offset = layout.raw_obj_prop_count_off;
    raw_zobj_cached_len_offset = layout.raw_obj_cached_len_off;

    obj_rc_off = layout.obj_rc_off;
    zobj_is_sealed_offset = layout.obj_is_sealed_off;
    zobj_is_error_data_offset = layout.obj_is_error_data_off;

    arr_rc_off = layout.arr_rc_off;
    arr_val_off = layout.arr_val_off;
    arr_holey_off = layout.arr_holey_off;
    arr_items_ptr_off = layout.arr_items_ptr_off;
    arr_items_len_off = layout.arr_items_len_off;
    arr_items_cap_off = layout.arr_items_cap_off;
    h_mask_ptr_off = layout.h_mask_ptr_off;
    h_mask_len_off = layout.h_mask_len_off;
    h_is_holey_off = layout.h_is_holey_off;
    h_log_len_off = layout.h_log_len_off;

    g_jit_initialized = true;
}

/// Adapts `abi_value.ZIntAlloc` to `std.mem.Allocator` preserving exact `len` and `log2_align`.
pub fn allocatorFromZInt(za: *const abi_value.ZIntAlloc) Allocator {
    const S = struct {
        fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
            const a: *const abi_value.ZIntAlloc = @ptrCast(@alignCast(ctx));
            return a.alloc(a.ctx, len, @backingInt(alignment));
        }
        fn freeFn(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, _: usize) void {
            const a: *const abi_value.ZIntAlloc = @ptrCast(@alignCast(ctx));
            a.free(a.ctx, buf.ptr, buf.len, @backingInt(alignment));
        }
        const vtable: Allocator.VTable = .{
            .alloc = allocFn,
            .resize = Allocator.noResize,
            .remap = Allocator.noRemap,
            .free = freeFn,
        };
    };
    return .{
        .ptr = @ptrCast(@constCast(za)),
        .vtable = &S.vtable,
    };
}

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

pub fn constantName(block: *const codeblock.CodeBlock, idx: u8) ?[]const u8 {
    if (idx >= block.constants.len) return null;
    return switch (block.constants[idx]) {
        .string, .property_key => |s| s,
        else => null,
    };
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
    try m.callC(@intFromPtr(g_helpers.resolve_global_slot.?), &.{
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
    try m.callC(@intFromPtr(g_helpers.deinit_slot.?), &.{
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
            try m.callC(@intFromPtr(g_helpers.bitwise.?), &.{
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
            try m.callC(@intFromPtr(g_helpers.bitwise.?), &.{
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

    try m.callC(@intFromPtr(g_helpers.string_length.?), &.{
        .{ .gpr = .r0 },
    }, true);
    try m.int64ToF64(.fp0, .r0);
}

/// Loads `(ptr, byte_len)` from a `LeafRc(ZString)` box in `box_gpr` without clobbering `box_gpr`.
/// Branches on `tag_and_len` bit `0x80` (`0` = 23-byte SSO inline, `!= 0` = Heap/Borrowed/External).
pub fn emitLoadStringPtrAndLen(
    m: *Masm,
    box_gpr: Gpr,
    out_ptr_gpr: Gpr,
    out_len_gpr: Gpr,
) !void {
    std.debug.assert(out_ptr_gpr != box_gpr);
    std.debug.assert(out_len_gpr != box_gpr);
    std.debug.assert(out_ptr_gpr != out_len_gpr);
    std.debug.assert(str_sso_flag_mask == 0x80);

    const heap_lbl = try m.createLabel();
    const done_lbl = try m.createLabel();

    try m.loadZeroExt8(out_len_gpr, box_gpr, str_tag_byte_off);
    try m.cmpImm32(out_len_gpr, @intCast(str_sso_flag_mask));
    try m.branch(.u_ge, heap_lbl);

    try m.andImm32(out_len_gpr, @intCast(str_sso_len_mask));
    try m.lea(out_ptr_gpr, box_gpr, str_inline_off);
    try m.jmp(done_lbl);

    m.bindLabel(heap_lbl);
    try m.load64(out_ptr_gpr, box_gpr, str_heap_ptr_off);
    try m.load64(out_len_gpr, box_gpr, str_heap_len_off);

    m.bindLabel(done_lbl);
}

/// Resolves the contiguous 8-byte `JSValue` slot array base pointer (`[*]JSValue`)
/// from an `Rc(ZObject)` box pointer in `box_gpr` (`ext_slots` if non-null, else `&inline_slots`).
pub inline fn emitLoadObjSlotsPtr(m: *Masm, box_gpr: Gpr, out_ptr_gpr: Gpr) !void {
    std.debug.assert(box_gpr != out_ptr_gpr);
    const have_ext = try m.createLabel();
    try m.load64(out_ptr_gpr, box_gpr, zobj_ext_slots_ptr_offset);
    try m.test64(out_ptr_gpr, out_ptr_gpr);
    try m.branch(.ne, have_ext);
    try m.lea(out_ptr_gpr, box_gpr, zobj_inline_slots_offset);
    m.bindLabel(have_ext);
}

/// Resolves the contiguous 8-byte `JSValue` slot array base pointer from a raw `*ZObject` pointer.
pub inline fn emitLoadRawObjSlotsPtr(m: *Masm, raw_obj_gpr: Gpr, out_ptr_gpr: Gpr) !void {
    std.debug.assert(raw_obj_gpr != out_ptr_gpr);
    const have_ext = try m.createLabel();
    try m.load64(out_ptr_gpr, raw_obj_gpr, raw_zobj_ext_slots_ptr_offset);
    try m.test64(out_ptr_gpr, out_ptr_gpr);
    try m.branch(.ne, have_ext);
    if (raw_zobj_inline_slots_offset == 0) {
        try m.mov64(out_ptr_gpr, raw_obj_gpr);
    } else {
        try m.lea(out_ptr_gpr, raw_obj_gpr, raw_zobj_inline_slots_offset);
    }
    m.bindLabel(have_ext);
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

        try emitLoadStringPtrAndLen(m, .r0, .r1, .r3);
        try m.cmp64(.r2, .r3);
        try m.branch(.u_ge, slow_lbl);

        try m.add64(.r1, .r2);
        try m.loadZeroExt8(.r1, .r1, 0);
        try m.cmpImm64(.r1, 0x80);
        try m.branch(.u_ge, slow_lbl);

        try m.int32ToF64(.fp0, .r1);
        try m.jmp(done_lbl);
    }

    m.bindLabel(slow_lbl);
    try m.callC(@intFromPtr(g_helpers.string_char_code_at.?), &.{
        .{ .gpr = .r0 },
        .{ .fpr_bits = .fp0 },
    }, true);
    try m.bitcastGprToFpr(.fp0, .r0);

    m.bindLabel(done_lbl);
}
