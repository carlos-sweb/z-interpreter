//! Bytecode IR ABI (`abi_ir`) shared exclusively between `ast_compiler.o` and `bytecode.o`.
//!
//! Imports ONLY `abi_value` (zero AST pointers, zero `zparser`/`zstatements`/`zfunctions` imports).
//! `Opcode` partitions `0..63` (JIT-eable core ops, matching `abi_jit`) and `64..255` (high-level VM ops).
const std = @import("std");
const value_abi = @import("abi_value");

pub const JsBits = value_abi.JsBits;

pub const Opcode = enum(u8) {
    // ------------------------------------------------------------------
    // 0..63: JIT-eable core opcodes (mirrored as `u8` constants in abi_jit)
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
    pow_num = 17,
    lt_num = 18,
    gt_num = 19,
    le_num = 20,
    ge_num = 21,
    eq = 22,
    ne = 23,
    loose_eq = 24,
    loose_ne = 25,
    add = 26,
    neg = 27,
    not = 28,
    and_bits = 29,
    or_bits = 30,
    xor_bits = 31,
    not_bits = 32,
    shl = 33,
    shr = 34,
    ushr = 35,
    jump = 36,
    jump_if_true = 37,
    jump_if_false = 38,
    jump_if_not_nullish = 39,
    call = 40,
    call_global = 41,
    call_method = 42,
    get_prop = 43,
    set_prop = 44,
    set_prop_transition = 45,
    get_elem = 46,
    set_elem = 47,
    get_elem_const = 48,
    set_elem_const = 49,
    add_local_const = 50,
    sub_local_const = 51,
    lt_local_const = 52,
    gt_local_const = 53,
    le_local_const = 54,
    ge_local_const = 55,
    eq_local_const = 56,
    jeq_local_const_false = 57,
    jlt_local_const_false = 58,
    jle_local_const_false = 59,
    jgt_local_const_false = 60,
    jge_local_const_false = 61,
    return_value = 62,
    return_undefined = 63,

    // ------------------------------------------------------------------
    // 64..255: High-level VM opcodes (adding here NEVER recompiles jit.o)
    // ------------------------------------------------------------------
    wide = 64,
    jump_wide = 65,
    load_capture = 66,
    store_capture = 67,
    load_upvalue = 68,
    store_upvalue = 69,
    new_upvalue = 70,
    clone_upvalue = 71,
    new_value = 72,
    make_closure = 73,
    throw_value = 74,
    new_object = 75,
    new_array = 76,
    iter_init = 77,
    iter_next = 78,
    iter_end = 79,
    setup_catch = 80,
    end_catch = 81,
    typeof = 82,
    typeof_global = 83,
    to_prop_key = 84,
    tail_call = 85,
    tail_call_global = 86,
    // Reserved slots for Fase 2 & Fase 3 structural lowering:
    finish_finally = 87,
    add_disposable = 88,
    dispose_scope = 89,
    define_class = 90,
    super_call = 91,
    super_get_prop = 92,
    super_set_prop = 93,
    get_private = 94,
    set_private = 95,
    in_private = 96,
    install_private_brand = 97,
    load_new_target = 98,
    push_with_env = 99,
    pop_env = 100,
    load_dynamic = 101,
    store_dynamic = 102,
    direct_eval = 103,
    yield_value = 104,
    await_value = 105,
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
};

pub const ConstantDesc = extern struct {
    kind: ConstantKind,
    bool_val: bool = false,
    _pad: [2]u8 = .{ 0, 0 },
    u32_val: u32 = 0,
    ptr: ?[*]const u8 = null,
    len: usize = 0,
    num_val: f64 = 0,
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
    _pad: u8 = 0,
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

comptime {
    std.debug.assert(@sizeOf(Op) == 4);
    std.debug.assert(@alignOf(Op) == 1);
    std.debug.assert(@sizeOf(FuncFlags) == 2);
    std.debug.assert(@backingInt(Opcode.return_undefined) == 63);
    std.debug.assert(@backingInt(Opcode.wide) == 64);
}
