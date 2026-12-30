//! Bytecode IR ABI (`abi_ir`) shared exclusively between `ast_compiler.o` and `bytecode.o`.
//!
//! Imports ONLY `abi_value` (zero AST pointers, zero `zparser`/`zstatements`/`zfunctions` imports).
//! `Opcode` partitions `0..127` (JIT-eable band: `0..64` active, `65..127` reserved) and `128..255` (high-level VM ops).
const std = @import("std");
const value_abi = @import("abi_value");

pub const JsBits = value_abi.JsBits;

pub const Opcode = enum(u8) {
    // ------------------------------------------------------------------
    // 0..127: JIT-eable band (0..64 active, mirrored as `u8` constants in abi_jit;
    // 65..127 reserved for future JIT-eable ops).
    // ------------------------------------------------------------------
    nop = 0,
    load_const = 1,
    move = 2,
    load_local = 3,
    store_local = 4,
    load_global = 5,
    store_global = 6,
    load_this = 7,
    load_undefined = 8,
    load_null = 9,
    load_true = 10,
    load_false = 11,
    add_num = 12,
    sub_num = 13,
    mul_num = 14,
    div_num = 15,
    mod_num = 16,
    lt_num = 17,
    gt_num = 18,
    le_num = 19,
    ge_num = 20,
    eq = 21,
    ne = 22,
    loose_eq = 23,
    loose_ne = 24,
    add = 25,
    neg = 26,
    not = 27,
    and_bits = 28,
    or_bits = 29,
    xor_bits = 30,
    not_bits = 31,
    shl = 32,
    shr = 33,
    ushr = 34,
    jump = 35,
    jump_if_true = 36,
    jump_if_false = 37,
    jump_if_not_nullish = 38,
    call = 39,
    call_global = 40,
    get_prop = 41,
    set_prop = 42,
    set_prop_transition = 43,
    get_elem = 44,
    set_elem = 45,
    get_elem_const = 46,
    set_elem_const = 47,
    add_local_const = 48,
    sub_local_const = 49,
    lt_local_const = 50,
    gt_local_const = 51,
    le_local_const = 52,
    ge_local_const = 53,
    eq_local_const = 54,
    jeq_local_const_false = 55,
    jlt_local_const_false = 56,
    jle_local_const_false = 57,
    jgt_local_const_false = 58,
    jge_local_const_false = 59,
    new_object = 60,
    new_array = 61,
    to_prop_key = 62,
    return_value = 63,
    return_undefined = 64,

    // ------------------------------------------------------------------
    // 128..255: High-level VM opcodes (adding here NEVER recompiles jit.o)
    // ------------------------------------------------------------------
    call_method = 128,
    pow_num = 129,
    load_capture = 130,
    store_capture = 131,
    new_value = 132,
    make_closure = 133,
    throw_value = 134,
    iter_init = 135,
    iter_next = 136,
    iter_end = 137,
    setup_catch = 138,
    end_catch = 139,
    typeof = 140,
    typeof_global = 141,
    tail_call = 142,
    tail_call_global = 143,
    // Reserved slots for Fase 2 & Fase 3 structural lowering:
    wide = 144,
    jump_wide = 145,
    load_upvalue = 146,
    store_upvalue = 147,
    new_upvalue = 148,
    clone_upvalue = 149,
    finish_finally = 150,
    add_disposable = 151,
    dispose_scope = 152,
    define_class = 153,
    super_call = 154,
    super_get_prop = 155,
    super_set_prop = 156,
    get_private = 157,
    set_private = 158,
    in_private = 159,
    install_private_brand = 160,
    load_new_target = 161,
    push_with_env = 162,
    pop_env = 163,
    load_dynamic = 164,
    store_dynamic = 165,
    direct_eval = 166,
    yield_value = 167,
    await_value = 168,
    load_bigint = 169,
    new_regex = 170,
    delete_prop = 171,
    delete_elem = 172,
    instanceof_op = 173,
    in_op = 174,
    get_template_obj = 175,
    array_push = 176,
    array_push_hole = 177,
    array_push_spread = 178,
    call_spread = 179,
    new_spread = 180,
    copy_data_props = 181,
    define_getter = 182,
    define_setter = 183,
    set_proto = 184,
    array_slice = 185,
    define_data_prop = 186,
    iter_close = 187,
    for_in_keys = 188,
    load_arguments = 189,
    load_rest_args = 190,
    push_env_var = 191,
    load_import_meta = 192,
    import_call = 193,
    import_call_defer = 194,
    import_call_source = 195,
    to_string = 196,
    update_step = 197,
    to_number = 198,
};

pub const Op = extern struct {
    opcode: Opcode,
    a: u8 = 0,
    b: u8 = 0,
    c: u8 = 0,
};

pub const ConstantKind = enum(u8) {
    number = 0,
    string = 1,
    boolean = 2,
    bigint = 3,
    property_key = 4,
    func_index = 5,
    regex = 6,
    template_obj = 7,
};

pub const ConstantDesc = extern struct {
    kind: ConstantKind,
    bool_val: bool = false,
    _pad: [2]u8 = .{ 0, 0 },
    u32_val: u32 = 0,
    ptr: ?[*]const u8 = null,
    len: usize = 0,
    num_val: f64 = 0,
    // TODO(Fase 4): transient opaque *zfunctions.FunctionNode handle while AST Tree-Walker lives.
    func_node_handle: ?*anyopaque = null,
};

pub const ExceptionKind = enum(u8) {
    catch_block = 0,
    finally_block = 1,
    dispose_block = 2,
};

pub const ExceptionRange = extern struct {
    start_pc: u32,
    end_pc: u32,
    handler_pc: u32,
    target_reg: u16,
    kind: ExceptionKind,
    env_depth: u8 = 0,
};

pub const UpvalueDesc = extern struct {
    index: u16,
    is_local: bool,
    is_const: bool,
};

pub const FuncFlags = packed struct(u16) {
    is_arrow: bool = false,
    is_generator: bool = false,
    is_async: bool = false,
    needs_arguments: bool = false,
    lexical_this: bool = false,
    has_try: bool = false,
    is_strict: bool = false,
    has_super: bool = false,
    has_nested_fn: bool = false,
    has_dynamic_scope: bool = false,
    _reserved: u6 = 0,
};

pub const BytecodeFunc = extern struct {
    name_ptr: ?[*]const u8 = null,
    name_len: usize = 0,
    param_count: u16 = 0,
    reg_count: u16 = 0,
    flags: FuncFlags = .{},
    _pad: u16 = 0,
    code_ptr: ?[*]const Op = null,
    code_len: usize = 0,
    consts_ptr: ?[*]const ConstantDesc = null,
    consts_len: usize = 0,
    ranges_ptr: ?[*]const ExceptionRange = null,
    ranges_len: usize = 0,
    upvalues_ptr: ?[*]const UpvalueDesc = null,
    upvalues_len: usize = 0,
};

pub const ClassBlueprint = extern struct {
    ctor_func_idx: u32,
    has_super: bool,
    _pad: [3]u8 = .{ 0, 0, 0 },
    method_count: u32 = 0,
    field_init_func_idx: u32 = std.math.maxInt(u32),
    static_init_func_idx: u32 = std.math.maxInt(u32),
};

pub const ModuleMeta = extern struct {
    is_module: bool = false,
    has_top_level_await: bool = false,
    _pad: [2]u8 = .{ 0, 0 },
    import_count: u32 = 0,
    export_count: u32 = 0,
};

pub const CompiledChunk = extern struct {
    entry_func_idx: u32 = 0,
    _pad: u32 = 0,
    funcs_ptr: ?[*]const BytecodeFunc = null,
    funcs_len: usize = 0,
    classes_ptr: ?[*]const ClassBlueprint = null,
    classes_len: usize = 0,
    module_meta: ModuleMeta = .{},
};

pub extern fn zvm_clear_prop_ic() callconv(.c) void;

pub const IrSlice = extern struct {
    ptr: ?[*]const u8 = null,
    len: usize = 0,
};

pub const IrCallSite = extern struct {
    arg_count: u8 = 0,
    this_reg: u8 = 0,
    has_this_reg: bool = false,
    _pad: [5]u8 = .{ 0, 0, 0, 0, 0 },
    global_name_ptr: ?[*]const u8 = null,
    global_name_len: usize = 0,
};

pub const IrCompileStatus = enum(u32) {
    ok = 0,
    unsupported_syntax = 1,
    unknown_local = 2,
    out_of_memory = 3,
    too_many_registers = 4,
    other_error = 5,
};

/// POD compiled bytecode block transferred from `ast_compiler.o` to `runtime.o`/`bytecode.o`.
/// All owned slices are allocated via the caller-supplied `*const abi_value.ZIntAlloc`
/// and must be freed via `zint_free_chunk`.
pub const IrCompiledBlock = extern struct {
    ops_ptr: ?[*]Op = null,
    ops_len: usize = 0,
    constants_ptr: ?[*]ConstantDesc = null,
    constants_len: usize = 0,
    call_sites_ptr: ?[*]IrCallSite = null,
    call_sites_len: usize = 0,
    captured_names_ptr: ?[*]IrSlice = null,
    captured_names_len: usize = 0,
    captured_is_lexical_ptr: ?[*]bool = null,
    captured_is_lexical_len: usize = 0,
    exception_ranges_ptr: ?[*]ExceptionRange = null,
    exception_ranges_len: usize = 0,
    name_ptr: ?[*]const u8 = null,
    name_len: usize = 0,
    local_count: u16 = 0,
    register_count: u16 = 0,
    param_count: u16 = 0,
    capture_count: u16 = 0,
    flags_bits: u16 = 0,
    _pad: [6]u8 = .{ 0, 0, 0, 0, 0, 0 },
};

pub extern fn zint_compile_fn_ast(
    alloc: *const value_abi.ZIntAlloc,
    fn_node_ptr: *const anyopaque,
    out: *IrCompiledBlock,
) callconv(.c) IrCompileStatus;
pub extern fn zint_compile_script_ast(
    alloc: *const value_abi.ZIntAlloc,
    stmts_ptr: [*]const u8,
    stmts_len: usize,
    out: *IrCompiledBlock,
) callconv(.c) IrCompileStatus;
pub extern fn zint_compile_module_ast(
    alloc: *const value_abi.ZIntAlloc,
    stmts_ptr: [*]const u8,
    stmts_len: usize,
    out: *IrCompiledBlock,
) callconv(.c) IrCompileStatus;
pub extern fn zint_free_chunk(
    alloc: *const value_abi.ZIntAlloc,
    chunk: *IrCompiledBlock,
) callconv(.c) void;

comptime {
    std.debug.assert(@sizeOf(Op) == 4);
    std.debug.assert(@alignOf(Op) == 1);
    std.debug.assert(@sizeOf(ExceptionRange) == 16);
    std.debug.assert(@sizeOf(FuncFlags) == 2);
    std.debug.assert(@backingInt(Opcode.return_undefined) == 64);
    std.debug.assert(@backingInt(Opcode.call_method) == 128);
}
