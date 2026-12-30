//! Phase 2 foundations. This module has no execution path yet.

const std = @import("std");
const Allocator = std.mem.Allocator;
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;

pub const Opcode = enum(u8) {
    // ------------------------------------------------------------------
    // 0..127: JIT-eable band (0..64 active, 65..127 reserved for future JIT ops).
    // Must match abi_ir.Opcode and abi_jit.OP_* bit-for-bit.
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
    // 128..255: High-level VM band (never present in abi_jit).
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
    wide = 144,
    jump_wide = 145,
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
    load_new_target = 161,
    iter_close = 187,
    for_in_keys = 188,
    load_arguments = 189,
    load_rest_args = 190,
    push_with_env = 162,
    direct_eval = 166,
    load_upvalue = 146,
    store_upvalue = 147,
    new_upvalue = 148,
    clone_upvalue = 149,
    pop_env = 163,
    push_env_var = 191,
    define_class = 153,
    super_call = 154,
    super_get_prop = 155,
    super_set_prop = 156,
    get_private = 157,
    set_private = 158,
    in_private = 159,
    yield_value = 167,
    await_value = 168,
    add_disposable = 151,
    dispose_scope = 152,
    load_import_meta = 192,
    import_call = 193,
    import_call_defer = 194,
    import_call_source = 195,
    to_string = 196,
    update_step = 197,
    to_number = 198,
};

comptime {
    const abi_ir = @import("abi_ir");
    const abi_jit = @import("abi_jit");

    // 1. Exact parity between codeblock.Opcode and abi_ir.Opcode for every variant here.
    const cb_enum = @typeInfo(Opcode).@"enum";
    for (cb_enum.field_names, cb_enum.field_values) |f_name, f_val| {
        const ir_val = @backingInt(@field(abi_ir.Opcode, f_name));
        if (ir_val != f_val) {
            @compileError("Opcode mismatch with abi_ir for: " ++ f_name);
        }
    }

    // 2. Exact parity for all abi_jit OP_* constants against codeblock.Opcode,
    //    and strict invariant that no abi_jit opcode enters the 128..255 high-level band.
    const jit_pairs = .{
        .{ "OP_NOP", Opcode.nop },
        .{ "OP_LOAD_CONST", Opcode.load_const },
        .{ "OP_MOVE", Opcode.move },
        .{ "OP_LOAD_LOCAL", Opcode.load_local },
        .{ "OP_STORE_LOCAL", Opcode.store_local },
        .{ "OP_LOAD_GLOBAL", Opcode.load_global },
        .{ "OP_STORE_GLOBAL", Opcode.store_global },
        .{ "OP_LOAD_THIS", Opcode.load_this },
        .{ "OP_LOAD_UNDEFINED", Opcode.load_undefined },
        .{ "OP_LOAD_NULL", Opcode.load_null },
        .{ "OP_LOAD_TRUE", Opcode.load_true },
        .{ "OP_LOAD_FALSE", Opcode.load_false },
        .{ "OP_ADD_NUM", Opcode.add_num },
        .{ "OP_SUB_NUM", Opcode.sub_num },
        .{ "OP_MUL_NUM", Opcode.mul_num },
        .{ "OP_DIV_NUM", Opcode.div_num },
        .{ "OP_MOD_NUM", Opcode.mod_num },
        .{ "OP_LT_NUM", Opcode.lt_num },
        .{ "OP_GT_NUM", Opcode.gt_num },
        .{ "OP_LE_NUM", Opcode.le_num },
        .{ "OP_GE_NUM", Opcode.ge_num },
        .{ "OP_EQ", Opcode.eq },
        .{ "OP_NE", Opcode.ne },
        .{ "OP_LOOSE_EQ", Opcode.loose_eq },
        .{ "OP_LOOSE_NE", Opcode.loose_ne },
        .{ "OP_ADD", Opcode.add },
        .{ "OP_NEG", Opcode.neg },
        .{ "OP_NOT", Opcode.not },
        .{ "OP_AND_BITS", Opcode.and_bits },
        .{ "OP_OR_BITS", Opcode.or_bits },
        .{ "OP_XOR_BITS", Opcode.xor_bits },
        .{ "OP_NOT_BITS", Opcode.not_bits },
        .{ "OP_SHL", Opcode.shl },
        .{ "OP_SHR", Opcode.shr },
        .{ "OP_USHR", Opcode.ushr },
        .{ "OP_JUMP", Opcode.jump },
        .{ "OP_JUMP_IF_TRUE", Opcode.jump_if_true },
        .{ "OP_JUMP_IF_FALSE", Opcode.jump_if_false },
        .{ "OP_JUMP_IF_NOT_NULLISH", Opcode.jump_if_not_nullish },
        .{ "OP_CALL", Opcode.call },
        .{ "OP_CALL_GLOBAL", Opcode.call_global },
        .{ "OP_GET_PROP", Opcode.get_prop },
        .{ "OP_SET_PROP", Opcode.set_prop },
        .{ "OP_SET_PROP_TRANSITION", Opcode.set_prop_transition },
        .{ "OP_GET_ELEM", Opcode.get_elem },
        .{ "OP_SET_ELEM", Opcode.set_elem },
        .{ "OP_GET_ELEM_CONST", Opcode.get_elem_const },
        .{ "OP_SET_ELEM_CONST", Opcode.set_elem_const },
        .{ "OP_ADD_LOCAL_CONST", Opcode.add_local_const },
        .{ "OP_SUB_LOCAL_CONST", Opcode.sub_local_const },
        .{ "OP_LT_LOCAL_CONST", Opcode.lt_local_const },
        .{ "OP_GT_LOCAL_CONST", Opcode.gt_local_const },
        .{ "OP_LE_LOCAL_CONST", Opcode.le_local_const },
        .{ "OP_GE_LOCAL_CONST", Opcode.ge_local_const },
        .{ "OP_EQ_LOCAL_CONST", Opcode.eq_local_const },
        .{ "OP_JEQ_LOCAL_CONST_FALSE", Opcode.jeq_local_const_false },
        .{ "OP_JLT_LOCAL_CONST_FALSE", Opcode.jlt_local_const_false },
        .{ "OP_JLE_LOCAL_CONST_FALSE", Opcode.jle_local_const_false },
        .{ "OP_JGT_LOCAL_CONST_FALSE", Opcode.jgt_local_const_false },
        .{ "OP_JGE_LOCAL_CONST_FALSE", Opcode.jge_local_const_false },
        .{ "OP_NEW_OBJECT", Opcode.new_object },
        .{ "OP_NEW_ARRAY", Opcode.new_array },
        .{ "OP_TO_PROP_KEY", Opcode.to_prop_key },
        .{ "OP_RETURN_VALUE", Opcode.return_value },
        .{ "OP_RETURN_UNDEFINED", Opcode.return_undefined },
    };
    for (jit_pairs) |pair| {
        const jit_val: u8 = @field(abi_jit, pair[0]);
        const cb_val: u8 = @backingInt(pair[1]);
        std.debug.assert(jit_val == cb_val);
        std.debug.assert(jit_val < 128);
    }

    // 3. Verify every OP_* decl in abi_jit stays strictly inside 0..127.
    for (@typeInfo(abi_jit).@"struct".decl_names) |d_name| {
        if (std.mem.startsWith(u8, d_name, "OP_")) {
            const v: u8 = @field(abi_jit, d_name);
            std.debug.assert(v < 128);
        }
    }
}

pub const Op = packed struct(u32) {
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
    /// TODO(Fase 4): opaque `*zfunctions.FunctionNode` handle until AST Tree-Walker is removed.
    function_node: ?*anyopaque,
    template_obj: struct {
        site_key: usize,
        packed_data: []const u8,
    },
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
    has_dynamic_scope: bool = false,
    _reserved: u6 = 0,
};

pub const ExceptionHandler = struct {
    start_pc: u32,
    end_pc: u32,
    target_pc: u32,
    kind: enum { @"catch", finally, catch_finally },
    catch_local: ?u16 = null,
};

pub const CallSiteCache = struct {
    arg_count: u8 = 0,
    this_reg: ?u8 = null,
    callee: ?JSValue = null,
    target_block: ?*const CodeBlock = null,
    closure_env: ?*anyopaque = null,
    interp: ?*anyopaque = null,
    global_name: ?[]const u8 = null,
    global_version: u64 = 0,
};

pub const CodeAllocation = @import("abi_jit").JitCodeAllocation;
extern fn zjit_free_code(code: CodeAllocation) callconv(.c) void;

pub const JitRuntimeContext = extern struct {
    global_version_ptr: *u64,
    env_struct_version_ptr: *const u64,
};

pub const JitGlobalSlot = extern struct {
    env: ?*anyopaque = null,
    value_ptr: ?*JSValue = null,
    struct_version: u64 = 0,
    is_mutable: u64 = 0,
};

pub const OsrContext = extern struct {
    allocator_ptr: *const anyopaque,
    frame_ptr: *anyopaque,
    prop_ic_ptr: *anyopaque,
    regs_limit: [*]JSValue,
    jit_rt: JitRuntimeContext,
    global_obj_box_ptr: usize = 0,
    object_proto_ptr: usize = 0,
    has_host_destroy_hook: u8 = 0,
    _pad_hook: [7]u8 = .{ 0, 0, 0, 0, 0, 0, 0 },
};

pub const OsrPropIC = extern struct {
    shape_id: u32 = 0,
    slot_idx: u32 = 0,
    slot_byte_off: u64 = 0,
    next_shape: u32 = 0,
    cached_shape_id: u32 = 0,
};

pub const JitFn = *const fn (
    regs: [*]JSValue,
    out: *JSValue,
    regs_limit: [*]JSValue,
    env: ?*anyopaque,
    rt: *const JitRuntimeContext,
) callconv(.c) u8;
pub const OsrFn = *const fn (regs: [*]JSValue, ctx: *OsrContext) callconv(.c) u32;

pub const MAX_OSR_LOOPS: usize = 12;

pub const OsrEntry = struct {
    header_ip: u32 = std.math.maxInt(u32),
    end_ip: u32 = 0,
    count: u32 = 0,
    failed: bool = false,
    code: ?CodeAllocation = null,
    fn_ptr: ?OsrFn = null,
    prop_ics: ?[]OsrPropIC = null,
    global_slots: ?[]JitGlobalSlot = null,

    pub fn freeCode(self: *OsrEntry, allocator: Allocator) void {
        if (self.code) |oc| {
            zjit_free_code(oc);
            self.code = null;
        }
        self.fn_ptr = null;
        if (self.prop_ics) |pics| {
            allocator.free(pics);
            self.prop_ics = null;
        }
        if (self.global_slots) |gslots| {
            allocator.free(gslots);
            self.global_slots = null;
        }
    }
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

comptime {
    std.debug.assert(@sizeOf(ExceptionRange) == 16);
    std.debug.assert(@sizeOf(ExceptionRange) == @sizeOf(@import("abi_ir").ExceptionRange));
}

/// Immutable representation emitted by a later compiler pass.
pub const CodeBlock = struct {
    ops: []const Op = &.{},
    constants: []const Constant = &.{},
    exception_table: []const ExceptionHandler = &.{},
    exception_ranges: []const ExceptionRange = &.{},
    call_target_cache: []CallSiteCache = &.{},
    captured_names: []const []const u8 = &.{},
    captured_is_lexical: []const bool = &.{},
    local_count: u16 = 0,
    register_count: u16 = 0,
    param_count: u16 = 0,
    capture_count: u16 = 0,
    flags: Flags = .{},
    name: ?[]const u8 = null,
    call_count: u32 = 0,
    jit_failed: bool = false,
    jit_pure_leaf: bool = false,
    jit_string_param_mask: u32 = 0,
    jit_interp: ?*anyopaque = null,
    jit_code: ?CodeAllocation = null,
    jit_fn: ?JitFn = null,
    jit_global_slots: ?[]JitGlobalSlot = null,
    osr_entries: [MAX_OSR_LOOPS]OsrEntry = @splat(.{}),

    pub fn freeJitFnCode(self: *CodeBlock, allocator: Allocator) void {
        if (self.jit_code) |jc| {
            zjit_free_code(jc);
            self.jit_code = null;
        }
        self.jit_fn = null;
        if (self.jit_global_slots) |slots| {
            allocator.free(slots);
            self.jit_global_slots = null;
        }
    }

    pub fn deinitJit(self: *CodeBlock, allocator: Allocator) void {
        self.freeJitFnCode(allocator);
        for (&self.osr_entries) |*entry| {
            entry.freeCode(allocator);
        }
    }
};

pub fn disassemble(allocator: Allocator, block: *const CodeBlock) ![]u8 {
    var output: std.ArrayListUnmanaged(u8) = .empty;
    errdefer output.deinit(allocator);
    var index: usize = 0;
    while (index < block.ops.len) : (index += 1) {
        const op = block.ops[index];
        if (op.opcode == .wide and index + 1 < block.ops.len) {
            const next = block.ops[index + 1];
            const wa = (@as(u16, op.a) << 8) | next.a;
            const wb = (@as(u16, op.b) << 8) | next.b;
            const wc = (@as(u16, op.c) << 8) | next.c;
            try output.print(allocator, "{d:0>4} wide {s} {d}, {d}, {d}\n", .{ index, @tagName(next.opcode), wa, wb, wc });
            index += 1;
            continue;
        }
        try output.print(allocator, "{d:0>4} {s}", .{ index, @tagName(op.opcode) });
        switch (op.opcode) {
            .load_const => try output.print(allocator, " r{d}, #{d}", .{ op.a, op.b }),
            .load_local, .load_global, .load_capture => try output.print(allocator, " r{d}, @{d}", .{ op.a, op.b }),
            .store_local, .store_global, .store_capture => try output.print(allocator, " @{d}, r{d}", .{ op.a, op.b }),
            .neg, .not, .not_bits, .typeof => try output.print(allocator, " r{d}, r{d}", .{ op.a, op.b }),
            .typeof_global => try output.print(allocator, " r{d}, #{d}", .{ op.a, op.b }),
            .add, .sub_num, .mul_num, .div_num, .mod_num, .pow_num, .lt_num, .gt_num, .le_num, .ge_num, .eq, .ne, .loose_eq, .loose_ne, .and_bits, .or_bits, .xor_bits, .shl, .shr, .ushr => try output.print(allocator, " r{d}, r{d}, r{d}", .{ op.a, op.b, op.c }),
            .add_local_const, .sub_local_const, .lt_local_const, .gt_local_const, .le_local_const, .ge_local_const, .eq_local_const => try output.print(allocator, " r{d}, @{d}, #{d}", .{ op.a, op.b, op.c }),
            .jeq_local_const_false, .jlt_local_const_false, .jle_local_const_false, .jgt_local_const_false, .jge_local_const_false => try output.print(allocator, " @{d}, #{d}, +{d}", .{ op.a, op.b, op.c }),
            .jump => try output.print(allocator, " {d}", .{jumpTarget(op)}),
            .jump_wide => try output.print(allocator, " {d}", .{jumpTargetWide(op)}),
            .jump_if_true, .jump_if_false, .jump_if_not_nullish => try output.print(allocator, " r{d}, {d}", .{ op.a, jumpTarget(op) }),
            .call, .call_global, .tail_call, .tail_call_global => try output.print(allocator, " r{d}, r{d}, [cache:{d}]", .{ op.a, op.b, op.c }),
            .move => try output.print(allocator, " r{d}, r{d}", .{ op.a, op.b }),
            .new_object => try output.print(allocator, " r{d}", .{op.a}),
            .new_array => try output.print(allocator, " r{d}, {d}", .{ op.a, op.b }),
            .get_prop => try output.print(allocator, " r{d}, r{d}, #{d}", .{ op.a, op.b, op.c }),
            .set_prop, .set_prop_transition => try output.print(allocator, " r{d}, #{d}, r{d}", .{ op.a, op.b, op.c }),
            .get_elem => try output.print(allocator, " r{d}, r{d}, r{d}", .{ op.a, op.b, op.c }),
            .get_elem_const => try output.print(allocator, " r{d}, r{d}, #{d}", .{ op.a, op.b, op.c }),
            .set_elem => try output.print(allocator, " r{d}, r{d}, r{d}", .{ op.a, op.b, op.c }),
            .set_elem_const => try output.print(allocator, " r{d}, #{d}, r{d}", .{ op.a, op.b, op.c }),
            .make_closure => try output.print(allocator, " r{d}, #{d}", .{ op.a, op.b }),
            .iter_init => try output.print(allocator, " r{d}, r{d}", .{ op.a, op.b }),
            .iter_next => try output.print(allocator, " r{d}, r{d}, r{d}", .{ op.a, op.b, op.c }),
            .iter_end, .iter_close, .load_new_target, .load_arguments => try output.print(allocator, " r{d}", .{op.a}),
            .for_in_keys => try output.print(allocator, " r{d}, r{d}", .{ op.a, op.b }),
            .load_rest_args => try output.print(allocator, " r{d}, {d}", .{ op.a, op.b }),
            .push_with_env => try output.print(allocator, " r{d}, {d}", .{ op.a, op.b }),
            .direct_eval => try output.print(allocator, " r{d}, r{d}, r{d}", .{ op.a, op.b, op.c }),
            .load_upvalue, .store_upvalue, .new_upvalue, .clone_upvalue => try output.print(allocator, " r{d}, r{d}", .{ op.a, op.b }),
            .pop_env => {},
            .push_env_var => try output.print(allocator, " #{d}, {d}, r{d}", .{ op.a, op.b, op.c }),
            .define_class => try output.print(allocator, " r{d}, #{d}", .{ op.a, op.b }),
            .super_call => try output.print(allocator, " r{d}, r{d}, {d}", .{ op.a, op.b, op.c }),
            .super_get_prop => try output.print(allocator, " r{d}, r{d}", .{ op.a, op.b }),
            .super_set_prop => try output.print(allocator, " r{d}, r{d}, {d}", .{ op.a, op.b, op.c }),
            .get_private, .in_private => try output.print(allocator, " r{d}, r{d}, #{d}", .{ op.a, op.b, op.c }),
            .set_private => try output.print(allocator, " r{d}, r{d}, #{d}", .{ op.a, op.b, op.c }),
            .yield_value => try output.print(allocator, " r{d}, r{d}", .{ op.a, op.b }),
            .await_value => try output.print(allocator, " r{d}, r{d}", .{ op.a, op.b }),
            .add_disposable => try output.print(allocator, " r{d}, {d}", .{ op.a, op.b }),
            .dispose_scope => try output.print(allocator, " r{d}, r{d}", .{ op.a, op.b }),
            .load_import_meta => try output.print(allocator, " r{d}", .{op.a}),
            .import_call, .import_call_defer, .import_call_source => try output.print(allocator, " r{d}, r{d}, r{d}", .{ op.a, op.b, op.c }),
            .to_string => try output.print(allocator, " r{d}, r{d}", .{ op.a, op.b }),
            .update_step => try output.print(allocator, " r{d}, r{d}, {d}", .{ op.a, op.b, op.c }),
            .to_number => try output.print(allocator, " r{d}, r{d}", .{ op.a, op.b }),
            .setup_catch => try output.print(allocator, " r{d}, {d}", .{ op.a, jumpTarget(op) }),
            .end_catch => {},
            .load_this => try output.print(allocator, " r{d}", .{op.a}),
            .load_bigint, .get_template_obj => try output.print(allocator, " r{d}, #{d}", .{ op.a, op.b }),
            .new_regex => try output.print(allocator, " r{d}, #{d}, #{d}", .{ op.a, op.b, op.c }),
            .delete_prop => try output.print(allocator, " r{d}, r{d}, #{d}", .{ op.a, op.b, op.c }),
            .delete_elem, .instanceof_op, .in_op, .copy_data_props, .define_getter, .define_setter, .new_spread, .define_data_prop => try output.print(allocator, " r{d}, r{d}, r{d}", .{ op.a, op.b, op.c }),
            .array_push, .array_push_spread, .set_proto => try output.print(allocator, " r{d}, r{d}", .{ op.a, op.b }),
            .array_push_hole => try output.print(allocator, " r{d}", .{op.a}),
            .array_slice => try output.print(allocator, " r{d}, r{d}, #{d}", .{ op.a, op.b, op.c }),
            .call_spread => try output.print(allocator, " r{d}, r{d}, [cache:{d}]", .{ op.a, op.b, op.c }),
            .throw_value => try output.print(allocator, " r{d}", .{op.a}),
            .return_value => try output.print(allocator, " r{d}", .{op.a}),
            else => {},
        }
        try output.append(allocator, '\n');
    }
    if (block.exception_ranges.len > 0) {
        try output.appendSlice(allocator, "exceptions:\n");
        for (block.exception_ranges) |r| {
            try output.print(allocator, "  [{d}..{d}) -> {d} ({s} r{d})\n", .{
                r.start_pc,
                r.end_pc,
                r.handler_pc,
                @tagName(r.kind),
                r.target_reg,
            });
        }
    }
    return output.toOwnedSlice(allocator);
}

pub fn jumpTarget(op: Op) usize {
    return (@as(usize, op.b) << 8) | op.c;
}

pub fn jumpTargetWide(op: Op) usize {
    return (@as(usize, op.a) << 16) | (@as(usize, op.b) << 8) | op.c;
}

pub const CompiledCodeBlock = struct {
    block: CodeBlock,

    pub fn deinit(self: *CompiledCodeBlock, allocator: Allocator) void {
        self.block.deinitJit(allocator);
        allocator.free(self.block.ops);
        for (self.block.constants) |c| {
            if (c == .template_obj) allocator.free(c.template_obj.packed_data);
        }
        allocator.free(self.block.constants);
        allocator.free(self.block.exception_table);
        allocator.free(self.block.exception_ranges);
        for (self.block.captured_names) |name| {
            allocator.free(name);
        }
        allocator.free(self.block.captured_names);
        allocator.free(self.block.captured_is_lexical);
        @import("abi_ir").zvm_clear_prop_ic();
        for (self.block.call_target_cache) |*c| {
            if (c.callee) |v| {
                var val = v;
                val.deinit();
            }
        }
        allocator.free(self.block.call_target_cache);
        self.* = undefined;
    }

    pub fn fromIrBlock(allocator: Allocator, ir: *const @import("abi_ir").IrCompiledBlock) !CompiledCodeBlock {
        const ops = try allocator.alloc(Op, ir.ops_len);
        errdefer allocator.free(ops);
        if (ir.ops_len > 0 and ir.ops_ptr != null) {
            const src_ops = ir.ops_ptr.?[0..ir.ops_len];
            for (src_ops, 0..) |so, i| {
                ops[i] = .{
                    .opcode = @fromBackingInt(@intCast(@backingInt(so.opcode))),
                    .a = so.a,
                    .b = so.b,
                    .c = so.c,
                };
            }
        }

        const constants = try allocator.alloc(Constant, ir.constants_len);
        errdefer allocator.free(constants);
        if (ir.constants_len > 0 and ir.constants_ptr != null) {
            const src_c = ir.constants_ptr.?[0..ir.constants_len];
            for (src_c, 0..) |sc, i| {
                constants[i] = switch (sc.kind) {
                    .number => .{ .number = sc.num_val },
                    .boolean => .{ .boolean = sc.bool_val },
                    .string => .{ .string = if (sc.ptr) |p| p[0..sc.len] else "" },
                    .bigint => .{ .bigint = if (sc.ptr) |p| p[0..sc.len] else "" },
                    .property_key => .{ .property_key = if (sc.ptr) |p| p[0..sc.len] else "" },
                    .func_index => .{ .function_node = sc.func_node_handle },
                    .template_obj => blk: {
                        const raw = if (sc.ptr) |p| p[0..sc.len] else "";
                        const copy = try allocator.dupe(u8, raw);
                        break :blk .{ .template_obj = .{
                            .site_key = @intFromPtr(sc.func_node_handle),
                            .packed_data = copy,
                        } };
                    },
                    else => .{ .boolean = false },
                };
            }
        }

        const call_target_cache = try allocator.alloc(CallSiteCache, ir.call_sites_len);
        errdefer allocator.free(call_target_cache);
        if (ir.call_sites_len > 0 and ir.call_sites_ptr != null) {
            const src_cs = ir.call_sites_ptr.?[0..ir.call_sites_len];
            for (src_cs, 0..) |sc, i| {
                call_target_cache[i] = .{
                    .arg_count = sc.arg_count,
                    .this_reg = if (sc.has_this_reg) sc.this_reg else null,
                    .global_name = if (sc.global_name_ptr) |p| p[0..sc.global_name_len] else null,
                };
            }
        }

        const captured_names = try allocator.alloc([]const u8, ir.captured_names_len);
        errdefer allocator.free(captured_names);
        var duped: usize = 0;
        errdefer for (captured_names[0..duped]) |n| allocator.free(n);
        if (ir.captured_names_len > 0 and ir.captured_names_ptr != null) {
            const src_n = ir.captured_names_ptr.?[0..ir.captured_names_len];
            for (src_n, 0..) |sn, i| {
                captured_names[i] = try allocator.dupe(u8, if (sn.ptr) |p| p[0..sn.len] else "");
                duped += 1;
            }
        }

        const captured_is_lexical = try allocator.alloc(bool, ir.captured_is_lexical_len);
        errdefer allocator.free(captured_is_lexical);
        if (ir.captured_is_lexical_len > 0 and ir.captured_is_lexical_ptr != null) {
            @memcpy(captured_is_lexical, ir.captured_is_lexical_ptr.?[0..ir.captured_is_lexical_len]);
        }

        const exception_ranges = try allocator.alloc(ExceptionRange, ir.exception_ranges_len);
        errdefer allocator.free(exception_ranges);
        if (ir.exception_ranges_len > 0 and ir.exception_ranges_ptr != null) {
            const src_er = ir.exception_ranges_ptr.?[0..ir.exception_ranges_len];
            for (src_er, 0..) |er, i| {
                exception_ranges[i] = .{
                    .start_pc = er.start_pc,
                    .end_pc = er.end_pc,
                    .handler_pc = er.handler_pc,
                    .target_reg = er.target_reg,
                    .kind = @fromBackingInt(@backingInt(er.kind)),
                    .env_depth = er.env_depth,
                };
            }
        }

        return .{ .block = .{
            .ops = ops,
            .constants = constants,
            .exception_ranges = exception_ranges,
            .call_target_cache = call_target_cache,
            .captured_names = captured_names,
            .captured_is_lexical = captured_is_lexical,
            .local_count = ir.local_count,
            .register_count = ir.register_count,
            .param_count = ir.param_count,
            .capture_count = ir.capture_count,
            .flags = @bitCast(ir.flags_bits),
            .name = if (ir.name_ptr) |p| p[0..ir.name_len] else null,
        } };
    }
};
