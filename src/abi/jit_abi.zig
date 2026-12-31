//! Decoupled JIT ABI (`abi_jit`).
//!
//! Imports ONLY `abi_value` (never `abi_ir`, `abi_rt`, or AST/VM internals).
//! Defines `JitOp` with raw `opcode: u8` and `OP_*` constants ONLY for `0..127` (`0..64` active),
//! so adding high-level VM opcodes `128..255` in `abi_ir` never recompiles `jit.o`.
const std = @import("std");
const value_abi = @import("abi_value");

pub const JsBits = value_abi.JsBits;

// JIT-eable opcode band (0..127 ONLY; 0..64 active, 65..127 reserved; mirrors `abi_ir.Opcode`).
pub const OP_NOP: u8 = 0;
pub const OP_LOAD_CONST: u8 = 1;
pub const OP_MOVE: u8 = 2;
pub const OP_LOAD_LOCAL: u8 = 3;
pub const OP_STORE_LOCAL: u8 = 4;
pub const OP_LOAD_GLOBAL: u8 = 5;
pub const OP_STORE_GLOBAL: u8 = 6;
pub const OP_LOAD_THIS: u8 = 7;
pub const OP_LOAD_UNDEFINED: u8 = 8;
pub const OP_LOAD_NULL: u8 = 9;
pub const OP_LOAD_TRUE: u8 = 10;
pub const OP_LOAD_FALSE: u8 = 11;
pub const OP_ADD_NUM: u8 = 12;
pub const OP_SUB_NUM: u8 = 13;
pub const OP_MUL_NUM: u8 = 14;
pub const OP_DIV_NUM: u8 = 15;
pub const OP_MOD_NUM: u8 = 16;
pub const OP_LT_NUM: u8 = 17;
pub const OP_GT_NUM: u8 = 18;
pub const OP_LE_NUM: u8 = 19;
pub const OP_GE_NUM: u8 = 20;
pub const OP_EQ: u8 = 21;
pub const OP_NE: u8 = 22;
pub const OP_LOOSE_EQ: u8 = 23;
pub const OP_LOOSE_NE: u8 = 24;
pub const OP_ADD: u8 = 25;
pub const OP_NEG: u8 = 26;
pub const OP_NOT: u8 = 27;
pub const OP_AND_BITS: u8 = 28;
pub const OP_OR_BITS: u8 = 29;
pub const OP_XOR_BITS: u8 = 30;
pub const OP_NOT_BITS: u8 = 31;
pub const OP_SHL: u8 = 32;
pub const OP_SHR: u8 = 33;
pub const OP_USHR: u8 = 34;
pub const OP_JUMP: u8 = 35;
pub const OP_JUMP_IF_TRUE: u8 = 36;
pub const OP_JUMP_IF_FALSE: u8 = 37;
pub const OP_JUMP_IF_NOT_NULLISH: u8 = 38;
pub const OP_CALL: u8 = 39;
pub const OP_CALL_GLOBAL: u8 = 40;
pub const OP_GET_PROP: u8 = 41;
pub const OP_SET_PROP: u8 = 42;
pub const OP_SET_PROP_TRANSITION: u8 = 43;
pub const OP_GET_ELEM: u8 = 44;
pub const OP_SET_ELEM: u8 = 45;
pub const OP_GET_ELEM_CONST: u8 = 46;
pub const OP_SET_ELEM_CONST: u8 = 47;
pub const OP_ADD_LOCAL_CONST: u8 = 48;
pub const OP_SUB_LOCAL_CONST: u8 = 49;
pub const OP_LT_LOCAL_CONST: u8 = 50;
pub const OP_GT_LOCAL_CONST: u8 = 51;
pub const OP_LE_LOCAL_CONST: u8 = 52;
pub const OP_GE_LOCAL_CONST: u8 = 53;
pub const OP_EQ_LOCAL_CONST: u8 = 54;
pub const OP_JEQ_LOCAL_CONST_FALSE: u8 = 55;
pub const OP_JLT_LOCAL_CONST_FALSE: u8 = 56;
pub const OP_JLE_LOCAL_CONST_FALSE: u8 = 57;
pub const OP_JGT_LOCAL_CONST_FALSE: u8 = 58;
pub const OP_JGE_LOCAL_CONST_FALSE: u8 = 59;
pub const OP_NEW_OBJECT: u8 = 60;
pub const OP_NEW_ARRAY: u8 = 61;
pub const OP_TO_PROP_KEY: u8 = 62;
pub const OP_RETURN_VALUE: u8 = 63;
pub const OP_RETURN_UNDEFINED: u8 = 64;

pub const HOT_THRESHOLD: u32 = 32;
pub const OSR_THRESHOLD: u32 = 64;

pub const JitOp = extern struct {
    opcode: u8,
    a: u8 = 0,
    b: u8 = 0,
    c: u8 = 0,
};

pub const JitCodeHandle = extern struct {
    ptr: ?*anyopaque = null,
    len: usize = 0,
};

pub const JitCodeAllocation = extern struct {
    ptr: usize = 0,
    len: usize = 0,
    mapped_len: usize = 0,
    slab_idx: u16 = std.math.maxInt(u16),
    _pad: [6]u8 = .{ 0, 0, 0, 0, 0, 0 },
};

pub const JitRuntimeContext = extern struct {
    global_version_ptr: *u64,
    env_struct_version_ptr: *const u64,
};

pub const JitGlobalSlot = extern struct {
    env: ?*anyopaque = null,
    value_ptr: ?*JsBits = null,
    struct_version: u64 = 0,
    is_mutable: u64 = 0,
};

pub const OsrContext = extern struct {
    allocator_ptr: *const anyopaque,
    frame_ptr: *anyopaque,
    prop_ic_ptr: *anyopaque,
    regs_limit: [*]JsBits,
    jit_rt: JitRuntimeContext,
    global_obj_box_ptr: usize = 0,
    object_proto_ptr: usize = 0,
    has_host_destroy_hook: u8 = 0,
    _pad_hook: [7]u8 = .{ 0, 0, 0, 0, 0, 0, 0 },
};

pub const PropIC = extern struct {
    block: ?*const anyopaque = null,
    key_ptr: ?[*]const u8 = null,
    interned_key_ptr: ?[*]const u8 = null,
    proto_ptr: ?*const anyopaque = null,
    pc: u32 = 0,
    shape_id: u32 = 0,
    next_shape: u32 = 0,
    cached_shape_id: u32 = 0,
    slot_idx: u32 = 0,
    _pad: u32 = 0,
};

pub const JitInlinedMethodInfo = extern struct {
    receiver_shape_id: u32 = 0,
    is_proto: u8 = 0,
    _pad: [3]u8 = .{ 0, 0, 0 },
    own_slot_idx: u32 = 0,
    _pad2: u32 = 0,
    own_slot_byte_off: u64 = 0,
    proto_ptr: u64 = 0,
    proto_shape_id: u32 = 0,
    _pad3: u32 = 0,
    proto_bytes_ptr: u64 = 0,
    proto_rec_addr: u64 = 0,
};

pub const JitOpcode = enum(u8) {
    nop = OP_NOP,
    load_const = OP_LOAD_CONST,
    move = OP_MOVE,
    load_local = OP_LOAD_LOCAL,
    store_local = OP_STORE_LOCAL,
    load_global = OP_LOAD_GLOBAL,
    store_global = OP_STORE_GLOBAL,
    load_this = OP_LOAD_THIS,
    load_undefined = OP_LOAD_UNDEFINED,
    load_null = OP_LOAD_NULL,
    load_true = OP_LOAD_TRUE,
    load_false = OP_LOAD_FALSE,
    add_num = OP_ADD_NUM,
    sub_num = OP_SUB_NUM,
    mul_num = OP_MUL_NUM,
    div_num = OP_DIV_NUM,
    mod_num = OP_MOD_NUM,
    lt_num = OP_LT_NUM,
    gt_num = OP_GT_NUM,
    le_num = OP_LE_NUM,
    ge_num = OP_GE_NUM,
    eq = OP_EQ,
    ne = OP_NE,
    loose_eq = OP_LOOSE_EQ,
    loose_ne = OP_LOOSE_NE,
    add = OP_ADD,
    neg = OP_NEG,
    not = OP_NOT,
    and_bits = OP_AND_BITS,
    or_bits = OP_OR_BITS,
    xor_bits = OP_XOR_BITS,
    not_bits = OP_NOT_BITS,
    shl = OP_SHL,
    shr = OP_SHR,
    ushr = OP_USHR,
    jump = OP_JUMP,
    jump_if_true = OP_JUMP_IF_TRUE,
    jump_if_false = OP_JUMP_IF_FALSE,
    jump_if_not_nullish = OP_JUMP_IF_NOT_NULLISH,
    call = OP_CALL,
    call_global = OP_CALL_GLOBAL,
    get_prop = OP_GET_PROP,
    set_prop = OP_SET_PROP,
    set_prop_transition = OP_SET_PROP_TRANSITION,
    get_elem = OP_GET_ELEM,
    set_elem = OP_SET_ELEM,
    get_elem_const = OP_GET_ELEM_CONST,
    set_elem_const = OP_SET_ELEM_CONST,
    add_local_const = OP_ADD_LOCAL_CONST,
    sub_local_const = OP_SUB_LOCAL_CONST,
    lt_local_const = OP_LT_LOCAL_CONST,
    gt_local_const = OP_GT_LOCAL_CONST,
    le_local_const = OP_LE_LOCAL_CONST,
    ge_local_const = OP_GE_LOCAL_CONST,
    eq_local_const = OP_EQ_LOCAL_CONST,
    jeq_local_const_false = OP_JEQ_LOCAL_CONST_FALSE,
    jlt_local_const_false = OP_JLT_LOCAL_CONST_FALSE,
    jle_local_const_false = OP_JLE_LOCAL_CONST_FALSE,
    jgt_local_const_false = OP_JGT_LOCAL_CONST_FALSE,
    jge_local_const_false = OP_JGE_LOCAL_CONST_FALSE,
    new_object = OP_NEW_OBJECT,
    new_array = OP_NEW_ARRAY,
    to_prop_key = OP_TO_PROP_KEY,
    return_value = OP_RETURN_VALUE,
    return_undefined = OP_RETURN_UNDEFINED,
    _,
};

pub const JitConstKind = enum(u8) {
    number = 0,
    string = 1,
    boolean = 2,
    property_key = 3,
    other = 4,
};

pub const JitConstantView = extern struct {
    kind: JitConstKind = .other,
    bool_val: bool = false,
    _pad: [2]u8 = .{ 0, 0 },
    ptr: ?[*]const u8 = null,
    len: usize = 0,
    num_val: f64 = 0,
};

pub const JitCallSiteView = extern struct {
    raw_cs: ?*const anyopaque = null,
    callee_bits: JsBits = 0,
    callee_fn_ptr: ?*const anyopaque = null,
    target_block: ?*const JitCodeBlockView = null,
    target_raw_block: ?*const anyopaque = null,
    global_name_ptr: ?[*]const u8 = null,
    global_name_len: usize = 0,
    global_version: u64 = 0,
    arg_count: u8 = 0,
    this_reg: u8 = 0,
    has_this_reg: bool = false,
    has_callee: bool = false,
    is_function_callee: bool = false,
    _pad: [3]u8 = .{ 0, 0, 0 },
};

pub const JitCodeBlockView = extern struct {
    raw_block: ?*const anyopaque = null,
    ops_ptr: [*]const JitOp,
    ops_len: usize = 0,
    consts_ptr: ?[*]const JitConstantView = null,
    consts_len: usize = 0,
    call_sites_ptr: ?[*]const JitCallSiteView = null,
    call_sites_len: usize = 0,
    name_ptr: ?[*]const u8 = null,
    name_len: usize = 0,
    register_count: u16 = 0,
    param_count: u16 = 0,
    local_count: u16 = 0,
    capture_count: u16 = 0,
    is_async: bool = false,
    is_generator: bool = false,
    needs_arguments: bool = false,
    lexical_this: bool = false,
    has_super: bool = false,
    has_try: bool = false,
    has_exception_table: bool = false,
    jit_failed: bool = false,
    jit_pure_leaf: bool = false,
    jit_fn: ?*const anyopaque = null,
    jit_string_param_mask: u64 = 0,
};

pub const JitCompileFnResult = extern struct {
    code: JitCodeAllocation = .{},
    fn_ptr: ?*const anyopaque = null,
    global_slots_ptr: ?[*]JitGlobalSlot = null,
    global_slots_len: usize = 0,
    jit_pure_leaf: bool = false,
    _pad: [7]u8 = .{ 0, 0, 0, 0, 0, 0, 0 },
    jit_string_param_mask: u64 = 0,
};

pub const JitCompileOsrResult = extern struct {
    code: JitCodeAllocation = .{},
    fn_ptr: ?*const anyopaque = null,
    header_ip: u32 = 0,
    end_ip: u32 = 0,
    prop_ics_ptr: ?[*]OsrPropIC = null,
    prop_ics_len: usize = 0,
    global_slots_ptr: ?[*]JitGlobalSlot = null,
    global_slots_len: usize = 0,
};

pub const StringCharCodeAtGuard = extern struct {
    sproto_box_addr: u64 = 0,
    expected_shape_id: u32 = 0,
    _pad: u32 = 0,
    expected_bytes_addr: u64 = 0,
    rec_addr: u64 = 0,
    expected_val_bits: u64 = 0,
};

pub const OsrPropIC = extern struct {
    shape_id: u32 = 0,
    slot_idx: u32 = 0,
    slot_byte_off: u64 = 0,
    next_shape: u32 = 0,
    cached_shape_id: u32 = 0,
};

/// Struct field offsets computed once in `comptime` by `runtime.o` / `bytecode.o`
/// and passed to `zjit_init` so `jit.o` never imports `ZObject`, `ZArray`, `ZString`,
/// `Environment`, `CallFrame`, or `CodeBlock`.
pub const JitLayoutTable = extern struct {
    abi_version: u32 = 1,
    struct_size: u32 = @sizeOf(JitLayoutTable),
    // ZString / StringBox (32 B SSO + Heap/External)
    rc_value_off: i32 = 0,
    rc_count_off: i32 = 0,
    str_inline_off: i32 = 0,
    str_tag_byte_off: i32 = 0,
    str_heap_ptr_off: i32 = 0,
    str_heap_len_off: i32 = 0,
    str_sso_flag_mask: u8 = 0x80,
    str_sso_len_mask: u8 = 0x1F,
    _pad_str: [2]u8 = .{ 0, 0 },
    // ZObject / ObjectBox / Property
    obj_rc_off: i32 = 0,
    obj_val_off: i32 = 0,
    obj_shape_id_off: i32 = 0,
    obj_cached_shape_id_off: i32 = 0,
    obj_cached_len_off: i32 = 0,
    obj_active_len_off: i32 = 0,
    obj_is_frozen_off: i32 = 0,
    obj_is_sealed_off: i32 = 0,
    obj_is_error_data_off: i32 = 0,
    obj_is_extensible_off: i32 = 0,
    obj_proto_off: i32 = 0,
    obj_native_external_off: i32 = 0,
    obj_entries_bytes_off: i32 = 0,
    obj_entries_len_off: i32 = 0,
    obj_entries_cap_off: i32 = 0,
    raw_obj_shape_id_off: i32 = 0,
    raw_obj_cached_len_off: i32 = 0,
    raw_obj_entries_bytes_off: i32 = 0,
    prop_entry_stride: i32 = 0,
    prop_value_off: i32 = 0,
    prop_desc_off: i32 = 0,
    key_stride: i32 = 0,
    key_ptr_off: i32 = 0,
    key_len_off: i32 = 0,
    key_byte_offset_mul: usize = 0,
    value_byte_offset_mul: usize = 0,
    // ZArray / ArrayBox / HoleyState
    arr_rc_off: i32 = 0,
    arr_val_off: i32 = 0,
    arr_holey_off: i32 = 0,
    arr_frozen_off: i32 = 0,
    arr_items_ptr_off: i32 = 0,
    arr_items_len_off: i32 = 0,
    arr_items_cap_off: i32 = 0,
    h_mask_ptr_off: i32 = 0,
    h_mask_len_off: i32 = 0,
    h_is_holey_off: i32 = 0,
    h_log_len_off: i32 = 0,
    h_log_len_size: u32 = 0,
    // Callable / CallFrame / CodeBlock / CallSiteCache / OsrPropIC
    callable_rc_off: i32 = 0,
    frame_closure_env_off: i32 = 0,
    frame_has_rc_off: i32 = 0,
    cb_jit_fn_off: i32 = 0,
    cs_closure_env_off: i32 = 0,
    cs_global_version_off: i32 = 0,
    osr_ic_shape_off: i32 = 0,
    osr_ic_slot_off: i32 = 0,
    osr_ic_slot_byte_off: i32 = 0,
    osr_ic_next_shape_off: i32 = 0,
    osr_ic_cached_shape_off: i32 = 0,
    // TypedArray kind tags for OSR hoisting (avoids importing zvalue.TypedKind)
    typed_kind_f64: u8 = 0,
    typed_kind_i32: u8 = 0,
    typed_kind_u8: u8 = 0,
    _pad_kinds: u8 = 0,
};

/// Out-of-line runtime helper callbacks & intrinsic identity pointers
/// supplied by `bytecode.o` to `jit.o` via `zjit_init`.
pub const JitHelperTable = extern struct {
    abi_version: u32 = 1,
    struct_size: u32 = @sizeOf(JitHelperTable),
    // vm.jit* callconv(.c) helpers
    new_array: ?*const anyopaque = null,
    new_object: ?*const anyopaque = null,
    set_elem_const: ?*const anyopaque = null,
    get_elem_const: ?*const anyopaque = null,
    set_elem_holey_or_grow: ?*const anyopaque = null,
    check_holey_array: ?*const anyopaque = null,
    prepare_hoisted_array: ?*const anyopaque = null,
    prepare_hoisted_typed_array: ?*const anyopaque = null,
    f64_to_int32: ?*const anyopaque = null,
    load_global: ?*const anyopaque = null,
    check_math_sqrt: ?*const anyopaque = null,
    check_string_char_code_at_interp: ?*const anyopaque = null,
    get_string_char_code_at_guard: ?*const anyopaque = null,
    check_string_char_code_at_block: ?*const anyopaque = null,
    check_string_char_code_at: ?*const anyopaque = null,
    string_length: ?*const anyopaque = null,
    prepare_whole_fn_string: ?*const anyopaque = null,
    string_char_code_at: ?*const anyopaque = null,
    move_slot: ?*const anyopaque = null,
    deinit_slot: ?*const anyopaque = null,
    bitwise: ?*const anyopaque = null,
    set_prop_osr: ?*const anyopaque = null,
    get_prop_osr: ?*const anyopaque = null,
    set_prop: ?*const anyopaque = null,
    get_prop: ?*const anyopaque = null,
    compact_filled_holey_array: ?*const anyopaque = null,
    check_math_intrinsic: ?*const anyopaque = null,
    resolve_global_slot: ?*const anyopaque = null,
    get_prop_inlined_osr: ?*const anyopaque = null,
    callee_fn_ptr: ?*const anyopaque = null,
    check_promoted_obj: ?*const anyopaque = null,
    classify_typed_array: ?*const anyopaque = null,
    check_hoisted_array: ?*const anyopaque = null,
    resolve_inlined_method: ?*const anyopaque = null,
    // Intrinsic identity pointers (pointer equality checks only)
    math_sqrt: ?*const anyopaque = null,
    math_abs: ?*const anyopaque = null,
    math_floor: ?*const anyopaque = null,
    math_ceil: ?*const anyopaque = null,
    math_trunc: ?*const anyopaque = null,
    math_imul: ?*const anyopaque = null,
    math_min: ?*const anyopaque = null,
    math_max: ?*const anyopaque = null,
    str_char_code_at: ?*const anyopaque = null,
};

pub const JitFn = *const fn (
    regs: [*]JsBits,
    out: *JsBits,
    regs_limit: [*]JsBits,
    env: ?*anyopaque,
    rt: *const JitRuntimeContext,
) callconv(.c) u8;

pub const OsrFn = *const fn (regs: [*]JsBits, ctx: *OsrContext) callconv(.c) u32;

pub extern fn zjit_init(layout: *const JitLayoutTable, helpers: *const JitHelperTable) callconv(.c) void;
pub extern fn zjit_free_code(code: JitCodeAllocation) callconv(.c) void;
pub extern fn zjit_compile_fn(
    alloc: *const value_abi.ZIntAlloc,
    view: *const JitCodeBlockView,
    out: *JitCompileFnResult,
) callconv(.c) bool;
pub extern fn zjit_compile_osr(
    alloc: *const value_abi.ZIntAlloc,
    view: *const JitCodeBlockView,
    start_ip: usize,
    end_ip: usize,
    prop_ic_ptr: ?*const anyopaque,
    frame_regs_ptr: ?[*]const JsBits,
    frame_regs_len: usize,
    out: *JitCompileOsrResult,
) callconv(.c) bool;

comptime {
    std.debug.assert(@sizeOf(JitOp) == 4);
    std.debug.assert(@alignOf(JitOp) == 1);
    std.debug.assert(OP_RETURN_UNDEFINED == 64);
    std.debug.assert(@offsetOf(JitLayoutTable, "abi_version") == 0);
    std.debug.assert(@offsetOf(JitHelperTable, "abi_version") == 0);
}
