//! Runtime & Plugin Host C-ABI v1 (`abi_rt`).
//!
//! Imports ONLY `abi_value` (never `abi_ir`, `abi_jit`, or internal engine structs).
//! Provides opaque handles, `CallResult`, `NativeFastFlags`, `BufferView`,
//! the versioned `ZIntHostApi` vtable for static/dynamic plugins, and `zrt_*`
//! entry-point declarations.
const std = @import("std");
const value_abi = @import("abi_value");

pub const JsBits = value_abi.JsBits;

pub const ZINT_HOST_ABI_VERSION: u32 = 1;

// Opaque cross-.o handles (runtime.o owns their concrete definitions).
pub const RtHandle = opaque {};
pub const EnvHandle = opaque {};
pub const RealmHandle = opaque {};
pub const ChunkHandle = opaque {};
pub const FuncHandle = opaque {};
pub const ClosureHandle = opaque {};
pub const RootHandle = opaque {};
pub const TemplateHandle = opaque {};

pub const ErrCode = enum(u32) {
    ok = 0,
    js_throw = 1,
    out_of_memory = 2,
    type_error = 3,
    range_error = 4,
    syntax_error = 5,
    reference_error = 6,
    unsupported = 7,
    invalid_argument = 8,
    not_implemented = 9,
    stack_overflow = 10,
};

pub const CallResult = extern struct {
    val: JsBits = value_abi.UNDEFINED,
    err_code: u32 = @backingInt(ErrCode.ok),
    _pad: u32 = 0,
};

/// Fast-call GC/reentrancy contract declared by native builtins/plugins.
/// - `no_gc`: pure compute/buffer read; 0 JS allocations, 0 JS reentry (JIT skips spills).
/// - `no_reenter_js`: may allocate JS values, never executes JS (JIT flushes frame before call).
/// - `mutates_env`: may mutate environment bindings (invalidates `global_cache` on return).
pub const NativeFastFlags = packed struct(u32) {
    no_gc: bool = false,
    no_reenter_js: bool = false,
    mutates_env: bool = false,
    _reserved: u29 = 0,
};

pub const NativeFastFn = *const fn (
    rt: *RtHandle,
    user_ctx: ?*anyopaque,
    this_val: JsBits,
    args: [*]const JsBits,
    argc: u32,
) callconv(.c) CallResult;

pub const ExternalFinalizer = *const fn (ctx: ?*anyopaque, ptr: ?*anyopaque) callconv(.c) void;
pub const ExternalStringFinalizer = *const fn (ptr: [*]const u8, len: usize, ctx: ?*anyopaque) callconv(.c) void;
pub const LoopTaskFn = *const fn (rt: *RtHandle, user_ctx: ?*anyopaque) callconv(.c) void;

pub const BufferView = extern struct {
    ptr: ?[*]u8 = null,
    byte_len: usize = 0,
    elem_kind: u32 = 0,
    is_shared: bool = false,
    _pad: [3]u8 = .{ 0, 0, 0 },
};

pub const SliceView = extern struct {
    ptr: ?[*]const u8 = null,
    len: usize = 0,
};

/// Versioned Host API vtable passed to `pluginInit(rt, api)`.
/// New fields may only be appended at the end; check `struct_size` before reading.
pub const ZIntHostApi = extern struct {
    abi_version: u32 = ZINT_HOST_ABI_VERSION,
    struct_size: u32 = @sizeOf(ZIntHostApi),

    // Value / string / buffer helpers
    new_string_utf8: *const fn (rt: *RtHandle, ptr: [*]const u8, len: usize) callconv(.c) CallResult,
    string_slice: *const fn (val: JsBits, out_view: *SliceView) callconv(.c) bool,
    get_buffer_view: *const fn (rt: *RtHandle, val: JsBits, out_view: *BufferView) callconv(.c) bool,
    new_external_buffer: *const fn (rt: *RtHandle, ptr: [*]u8, len: usize, fin: ?ExternalFinalizer, fin_ctx: ?*anyopaque) callconv(.c) CallResult,

    // Objects / templates / arrays (batch `*_move` always take ownership of `vals[0..count]`)
    new_object: *const fn (rt: *RtHandle) callconv(.c) CallResult,
    new_object_template: *const fn (rt: *RtHandle, keys: [*]const SliceView, key_count: usize) callconv(.c) ?*TemplateHandle,
    new_object_from_template_move: *const fn (rt: *RtHandle, tmpl: *TemplateHandle, vals: [*]const JsBits, count: usize) callconv(.c) CallResult,
    new_array_with_elems_move: *const fn (rt: *RtHandle, vals: [*]const JsBits, count: usize) callconv(.c) CallResult,
    define_prop: *const fn (rt: *RtHandle, obj: JsBits, key: [*]const u8, key_len: usize, val: JsBits, flags: u32) callconv(.c) u32,
    define_accessor: *const fn (rt: *RtHandle, obj: JsBits, key: [*]const u8, key_len: usize, getter: JsBits, setter: JsBits, flags: u32) callconv(.c) u32,
    get_prop: *const fn (rt: *RtHandle, obj: JsBits, key: [*]const u8, key_len: usize) callconv(.c) CallResult,
    set_prop: *const fn (rt: *RtHandle, obj: JsBits, key: [*]const u8, key_len: usize, val: JsBits) callconv(.c) u32,

    // Multi-plugin externals (`ObjectSlots.native_external`)
    new_external: *const fn (rt: *RtHandle, ptr: ?*anyopaque, type_tag: u64, fin: ?ExternalFinalizer, fin_ctx: ?*anyopaque) callconv(.c) CallResult,
    get_external: *const fn (val: JsBits, expected_tag: u64) callconv(.c) ?*anyopaque,

    // Functions / calls / constructors
    new_fast_fn: *const fn (rt: *RtHandle, name: [*]const u8, name_len: usize, arity: u16, func: NativeFastFn, user_ctx: ?*anyopaque, flags: NativeFastFlags) callconv(.c) CallResult,
    call: *const fn (rt: *RtHandle, callee: JsBits, this_val: JsBits, args: ?[*]const JsBits, argc: usize) callconv(.c) CallResult,
    construct: *const fn (rt: *RtHandle, callee: JsBits, args: ?[*]const JsBits, argc: usize, new_target: JsBits) callconv(.c) CallResult,

    // GC roots & handle scope
    root_create: *const fn (rt: *RtHandle, val: JsBits) callconv(.c) ?*RootHandle,
    root_get: *const fn (root: *RootHandle) callconv(.c) JsBits,
    root_destroy: *const fn (rt: *RtHandle, root: *RootHandle) callconv(.c) void,
    scope_enter: *const fn (rt: *RtHandle) callconv(.c) u32,
    scope_leave: *const fn (rt: *RtHandle, mark: u32) callconv(.c) void,

    // Exceptions
    throw_value: *const fn (rt: *RtHandle, val: JsBits) callconv(.c) u32,
    take_exception: *const fn (rt: *RtHandle) callconv(.c) JsBits,
    clear_exception: *const fn (rt: *RtHandle) callconv(.c) void,

    // Promises / microtasks / cross-thread event loop wakeup
    new_promise: *const fn (rt: *RtHandle) callconv(.c) CallResult,
    promise_resolve: *const fn (rt: *RtHandle, promise: JsBits, val: JsBits) callconv(.c) u32,
    promise_reject: *const fn (rt: *RtHandle, promise: JsBits, reason: JsBits) callconv(.c) u32,
    enqueue_microtask: *const fn (rt: *RtHandle, callback: JsBits, arg: JsBits) callconv(.c) u32,
    post_loop_task: *const fn (rt: *RtHandle, task: LoopTaskFn, user_ctx: ?*anyopaque) callconv(.c) u32,

    // Synthetic native modules (implemented in Fase 3D)
    register_native_module: *const fn (rt: *RtHandle, specifier: [*]const u8, specifier_len: usize, ns_obj: JsBits) callconv(.c) u32,

    // Zero-copy immutable UTF-8/WTF-8 external string (appended in Fase 5C; abi_version = 1).
    // Takes ownership of `ptr[0..len]`: `fin` (if non-null) runs once on teardown or immediately on OOM.
    new_external_string_utf8: *const fn (
        rt: *RtHandle,
        ptr: ?[*]const u8,
        len: usize,
        fin: ?ExternalStringFinalizer,
        fin_ctx: ?*anyopaque,
    ) callconv(.c) CallResult,
};

pub const ZrtBuiltinPtrs = extern struct {
    math_sqrt: ?*const anyopaque = null,
    math_abs: ?*const anyopaque = null,
    math_floor: ?*const anyopaque = null,
    math_ceil: ?*const anyopaque = null,
    math_trunc: ?*const anyopaque = null,
    math_imul: ?*const anyopaque = null,
    math_min: ?*const anyopaque = null,
    math_max: ?*const anyopaque = null,
    str_char_code_at: ?*const anyopaque = null,
    str_code_point_at: ?*const anyopaque = null,
    str_from_char_code: ?*const anyopaque = null,
    global_decode_uri: ?*const anyopaque = null,
    global_decode_uri_component: ?*const anyopaque = null,
    global_encode_uri: ?*const anyopaque = null,
    global_encode_uri_component: ?*const anyopaque = null,
};

pub const ZrtBinOp = enum(u8) {
    add = 0,
    sub = 1,
    mul = 2,
    div = 3,
    mod = 4,
    pow = 5,
    lt = 6,
    gt = 7,
    le = 8,
    ge = 9,
    eq = 10,
    ne = 11,
    bit_and = 12,
    bit_or = 13,
    bit_xor = 14,
    shl = 15,
    shr = 16,
    ushr = 17,
};

pub const ZrtGlobalSlot = extern struct {
    value_ptr: ?*JsBits = null,
    struct_version: u64 = 0,
    is_mutable: u8 = 0,
    _pad: [7]u8 = .{ 0, 0, 0, 0, 0, 0, 0 },
};

pub const ZrtClosureInfo = extern struct {
    block_ptr: ?*const anyopaque = null,
    closure_env: ?*EnvHandle = null,
    rt: ?*RtHandle = null,
};

pub const ZrtEnvLookupKind = enum(u8) {
    not_found = 0,
    found = 1,
    tdz = 2,
};

pub const ZrtEnvLookupResult = extern struct {
    val: JsBits = value_abi.UNDEFINED,
    kind: u8 = @backingInt(ZrtEnvLookupKind.not_found),
    is_indirect: u8 = 0,
    _pad: [6]u8 = .{ 0, 0, 0, 0, 0, 0 },
};

// Link-time runtime symbols exported by `runtime.o` for `bytecode.o` / `bridges.o`.
pub extern fn zrt_host_api() callconv(.c) *const ZIntHostApi;
pub extern fn zobject_next_shape_id() callconv(.c) u32;
pub extern fn zobject_thread_shape_state() callconv(.c) *anyopaque;
pub extern fn zrt_retain(val: JsBits) callconv(.c) void;
pub extern fn zrt_release(rt: *RtHandle, val: JsBits) callconv(.c) void;
pub extern fn zrt_env_struct_version_ptr(rt: *const RtHandle) callconv(.c) *const u64;
pub extern fn zrt_env_struct_version_ptr_global() callconv(.c) *u64;
pub extern fn zrt_get_prop_slow(rt: *RtHandle, obj: JsBits, key: JsBits) callconv(.c) CallResult;
pub extern fn zrt_set_prop_slow(rt: *RtHandle, obj: JsBits, key: JsBits, val: JsBits) callconv(.c) u32;
pub extern fn zrt_call_slow(rt: *RtHandle, callee: JsBits, this_val: JsBits, args: ?[*]const JsBits, argc: usize) callconv(.c) CallResult;
pub extern fn zrt_throw_type_error(rt: *RtHandle, msg: [*]const u8, len: usize) callconv(.c) u32;
pub extern fn zrt_fill_builtin_ptrs(out: *ZrtBuiltinPtrs) callconv(.c) void;
pub extern fn zrt_math_pow(a: f64, b: f64) callconv(.c) f64;
pub extern fn zrt_eval_binary_op(rt: *RtHandle, op: ZrtBinOp, lhs: JsBits, rhs: JsBits) callconv(.c) CallResult;
pub extern fn zrt_to_display_string(rt: *RtHandle, val: JsBits) callconv(.c) CallResult;

// Environment helpers (Corte 1A-4b)
pub extern fn zrt_env_resolve_binding(env: *EnvHandle, name_ptr: [*]const u8, name_len: usize, out: *ZrtGlobalSlot) callconv(.c) u8;
pub extern fn zrt_env_lookup(env: *EnvHandle, name_ptr: [*]const u8, name_len: usize, out: *ZrtEnvLookupResult) callconv(.c) void;
pub extern fn zrt_env_store(rt: ?*RtHandle, env: *EnvHandle, name_ptr: [*]const u8, name_len: usize, val: JsBits, init_mode: u8, out_slot: *ZrtGlobalSlot) callconv(.c) u32;
pub extern fn zrt_alloc_captured_env(rt: *RtHandle, parent: *EnvHandle, has_this: u8, this_val: JsBits, names_ptr: ?[*]const SliceView, is_lex_ptr: ?[*]const u8, is_lex_len: usize, count: usize, out_env: *?*EnvHandle) callconv(.c) u32;

// Closure helpers (Corte 1A-4b)
pub extern fn zrt_inspect_closure(callee: JsBits, out: *ZrtClosureInfo) callconv(.c) u8;
pub extern fn zrt_make_closure(rt: *RtHandle, env: *EnvHandle, fn_node: *anyopaque) callconv(.c) CallResult;
pub extern fn zrt_set_fn_name(rt: *RtHandle, val: JsBits, name_ptr: [*]const u8, name_len: usize) callconv(.c) void;

// Interpreter / runtime queries & slow-paths (Corte 1A-4b)
pub extern fn zrt_get_strict_mode(rt: *const RtHandle) callconv(.c) u8;
pub extern fn zrt_set_strict_mode(rt: *RtHandle, strict: u8) callconv(.c) void;
pub extern fn zrt_is_any_global_object(rt: *const RtHandle, obj: JsBits) callconv(.c) u8;
pub extern fn zrt_is_function_prototype(rt: *const RtHandle, val: JsBits) callconv(.c) u8;
pub extern fn zrt_has_array_props(rt: *const RtHandle, box_addr: usize) callconv(.c) u8;
pub extern fn zrt_has_proto_refs(rt: *const RtHandle, box_addr: usize) callconv(.c) u8;
pub extern fn zrt_has_host_box_destroy(rt: *const RtHandle) callconv(.c) u8;
pub extern fn zrt_string_proto_obj(rt: *const RtHandle) callconv(.c) JsBits;
pub extern fn zrt_array_proto_obj(rt: *const RtHandle) callconv(.c) JsBits;
pub extern fn zrt_object_proto_obj(rt: *const RtHandle) callconv(.c) JsBits;
pub extern fn zrt_ordinary_object(rt: *RtHandle) callconv(.c) CallResult;
pub extern fn zrt_gc_new_array(rt: *RtHandle) callconv(.c) CallResult;
pub extern fn zrt_intern_prop_key(rt: *RtHandle, key_ptr: [*]const u8, key_len: usize, out_view: *SliceView) callconv(.c) u32;
pub extern fn zrt_global_object_get_own(rt: *RtHandle, name_ptr: [*]const u8, name_len: usize, out: *JsBits) callconv(.c) u8;
pub extern fn zrt_gc_track(rt: *RtHandle, val: JsBits) callconv(.c) u32;
pub extern fn zrt_gc_new_bigint_negate(rt: *RtHandle, val: JsBits) callconv(.c) CallResult;
pub extern fn zrt_to_numeric(rt: *RtHandle, val: JsBits) callconv(.c) CallResult;
pub extern fn zrt_to_int32(rt: *RtHandle, val: JsBits, out: *i32) callconv(.c) u32;
pub extern fn zrt_to_primitive_string(rt: *RtHandle, val: JsBits) callconv(.c) CallResult;
pub extern fn zrt_loose_eq(rt: *RtHandle, lhs: JsBits, rhs: JsBits, is_ne: u8) callconv(.c) CallResult;
pub extern fn zrt_get_prop_key(rt: *RtHandle, obj: JsBits, key_ptr: [*]const u8, key_len: usize) callconv(.c) CallResult;
pub extern fn zrt_get_elem_slow(rt: *RtHandle, obj: JsBits, key: JsBits) callconv(.c) CallResult;
pub extern fn zrt_set_prop_key(rt: *RtHandle, obj: JsBits, key_ptr: [*]const u8, key_len: usize, val: JsBits) callconv(.c) u32;
pub extern fn zrt_set_elem_slow(rt: *RtHandle, obj: JsBits, key: JsBits, val: JsBits) callconv(.c) u32;
pub extern fn zrt_call_value(rt: *RtHandle, callee: JsBits, this_val: JsBits, args: ?[*]const JsBits, argc: usize, ctx_kind: u8) callconv(.c) CallResult;
pub extern fn zrt_construct_value(rt: *RtHandle, callee: JsBits, args: ?[*]const JsBits, argc: usize) callconv(.c) CallResult;
pub extern fn zrt_throw_err(rt: *RtHandle, err_kind: u8, msg_ptr: [*]const u8, msg_len: usize) callconv(.c) u32;
pub extern fn zrt_set_pending_exception(rt: *RtHandle, thrown: JsBits) callconv(.c) void;
pub extern fn zrt_take_pending_exception(rt: *RtHandle, out: *JsBits) callconv(.c) u8;
pub extern fn zrt_throw_if_gap(rt: *RtHandle, is_not_implemented: u8) callconv(.c) u32;
// Corte 2-4a: BigInt, RegExp, delete, instanceof, in, tagged template object
pub extern fn zrt_new_bigint(rt: *RtHandle, raw_ptr: [*]const u8, raw_len: usize) callconv(.c) CallResult;
pub extern fn zrt_new_regex(rt: *RtHandle, pat_ptr: [*]const u8, pat_len: usize, flags_ptr: [*]const u8, flags_len: usize) callconv(.c) CallResult;
pub extern fn zrt_delete_prop(rt: *RtHandle, obj: JsBits, key_ptr: [*]const u8, key_len: usize) callconv(.c) u32;
pub extern fn zrt_delete_elem(rt: *RtHandle, obj: JsBits, key: JsBits) callconv(.c) u32;
pub extern fn zrt_instanceof(rt: *RtHandle, lhs: JsBits, rhs: JsBits) callconv(.c) CallResult;
pub extern fn zrt_in_op(rt: *RtHandle, lhs: JsBits, rhs: JsBits) callconv(.c) CallResult;
pub extern fn zrt_get_template_object(rt: *RtHandle, site_key: usize, packed_ptr: [*]const u8, packed_len: usize) callconv(.c) CallResult;
// Corte 2-4b: array holes/spread, CopyDataProperties, accessors, __proto__, array slice
pub extern fn zrt_array_push_hole(rt: *RtHandle, arr: JsBits) callconv(.c) u32;
pub extern fn zrt_array_push_spread(rt: *RtHandle, arr: JsBits, iterable: JsBits) callconv(.c) u32;
pub extern fn zrt_copy_data_props(rt: *RtHandle, target: JsBits, source: JsBits, excluded: JsBits) callconv(.c) u32;
pub extern fn zrt_define_accessor(rt: *RtHandle, obj: JsBits, key: JsBits, fn_val: JsBits, is_setter: u8) callconv(.c) u32;
pub extern fn zrt_set_proto(rt: *RtHandle, obj: JsBits, proto: JsBits) callconv(.c) u32;
pub extern fn zrt_array_slice_from(rt: *RtHandle, arr: JsBits, start_idx: usize) callconv(.c) CallResult;
pub extern fn zrt_define_data_prop(rt: *RtHandle, obj: JsBits, key: JsBits, val: JsBits) callconv(.c) u32;
pub extern fn zrt_set_home_object(obj: JsBits, fn_val: JsBits) callconv(.c) void;
// Corte 2-4c: iter protocol + IteratorClose, for..in, arguments, new.target
pub extern fn zrt_iter_init(rt: *RtHandle, iterable: JsBits) callconv(.c) CallResult;
pub extern fn zrt_iter_next(rt: *RtHandle, iterator: JsBits, out_done: *u8) callconv(.c) CallResult;
pub extern fn zrt_iter_close(rt: *RtHandle, iterator: JsBits) callconv(.c) u32;
pub extern fn zrt_async_iter_init(rt: *RtHandle, iterable: JsBits) callconv(.c) CallResult;
pub extern fn zrt_async_iter_close(rt: *RtHandle, iterator: JsBits, is_abrupt: u8) callconv(.c) CallResult;
pub extern fn zrt_for_in_keys(rt: *RtHandle, obj: JsBits) callconv(.c) CallResult;
pub extern fn zrt_make_arguments(rt: *RtHandle, args_ptr: ?[*]const JsBits, args_len: usize) callconv(.c) CallResult;
pub extern fn zrt_get_construct_new_target(rt: *const RtHandle) callconv(.c) JsBits;
pub extern fn zrt_env_resolve_new_target(env: *EnvHandle) callconv(.c) JsBits;
// Corte 3A-1: dynamic scopes (with, direct_eval)
pub extern fn zrt_with_check(rt: *RtHandle, obj: JsBits, is_empty: u8) callconv(.c) u32;
pub extern fn zrt_direct_eval(rt: *RtHandle, env: ?*EnvHandle, callee: JsBits, args_ptr: ?[*]const JsBits, args_len: usize) callconv(.c) CallResult;
// Corte 3A-2: GC-managed UpvalueCell (opcodes 146..149)
pub extern fn zrt_new_upvalue(rt: *RtHandle, init_val: JsBits) callconv(.c) CallResult;
pub extern fn zrt_load_upvalue(cell_obj: JsBits) callconv(.c) JsBits;
pub extern fn zrt_store_upvalue(rt: *RtHandle, cell_obj: JsBits, new_val: JsBits) callconv(.c) void;
pub extern fn zrt_clone_upvalue(rt: *RtHandle, cell_obj: JsBits) callconv(.c) CallResult;
// Corte 3A-3: per-iteration/block lexical Environment push/pop
pub extern fn zrt_push_env_var(rt: *RtHandle, parent: *EnvHandle, name_ptr: [*]const u8, name_len: usize, init_val: JsBits, is_const: u8, out_env: *?*EnvHandle) callconv(.c) u32;
pub extern fn zrt_pop_env(env: *EnvHandle) callconv(.c) ?*EnvHandle;
// Corte 3B-1: core classes, inheritance, super (opcode 153)
pub extern fn zrt_define_class(rt: *RtHandle, env: *EnvHandle, class_node_ptr: *anyopaque, name_ptr: ?[*]const u8, name_len: usize) callconv(.c) CallResult;
pub extern fn zrt_define_class_vals(rt: *RtHandle, env: *EnvHandle, class_node_ptr: *anyopaque, name_ptr: ?[*]const u8, name_len: usize, vals_arr: JsBits) callconv(.c) CallResult;
// Fase 4A: super and #private helpers (opcodes 154..159)
pub extern fn zrt_super_call(rt: *RtHandle, env: *EnvHandle, args_ptr: ?[*]const JsBits, args_len: usize) callconv(.c) CallResult;
pub extern fn zrt_super_get_prop(rt: *RtHandle, env: *EnvHandle, key_bits: JsBits) callconv(.c) CallResult;
pub extern fn zrt_super_set_prop(rt: *RtHandle, env: *EnvHandle, key_bits: JsBits, val_bits: JsBits, strict: u8) callconv(.c) u32;
pub extern fn zrt_get_private(rt: *RtHandle, env: *EnvHandle, obj_bits: JsBits, name_ptr: [*]const u8, name_len: usize) callconv(.c) CallResult;
pub extern fn zrt_set_private(rt: *RtHandle, env: *EnvHandle, obj_bits: JsBits, name_ptr: [*]const u8, name_len: usize, val_bits: JsBits) callconv(.c) u32;
pub extern fn zrt_in_private(rt: *RtHandle, env: *EnvHandle, obj_bits: JsBits, name_ptr: [*]const u8, name_len: usize) callconv(.c) CallResult;
// Corte 3C-1: VmGeneratorFrame GC-tracked suspension ABI (opcode 167)
pub extern fn zrt_vm_gen_new(rt: *RtHandle, reg_count: usize, env: ?*EnvHandle, this_val: JsBits, code_block_ptr: ?*anyopaque, is_async: u8) callconv(.c) CallResult;
pub extern fn zrt_vm_gen_save(
    gen_obj: JsBits,
    pc: u32,
    state: u8,
    pending_val: JsBits,
    env: ?*EnvHandle,
    dst_reg: u16,
    env_depth: u8,
    regs_ptr: ?[*]const JsBits,
    regs_len: usize,
) callconv(.c) u32;
pub extern fn zrt_vm_gen_load(
    gen_obj: JsBits,
    out_pc: *u32,
    out_state: *u8,
    out_pending_val: *JsBits,
    out_this_val: *JsBits,
    out_env: *?*EnvHandle,
    out_dst_reg: *u16,
    out_env_depth: *u8,
    regs_ptr: ?[*]JsBits,
    regs_len: usize,
) callconv(.c) u32;
pub extern fn zrt_vm_gen_args(
    gen_obj: JsBits,
    out_ptr: *?[*]const JsBits,
    out_len: *usize,
) callconv(.c) u32;
// Corte 3C-3: Explicit Resource Management (`using` / `await using`, opcodes 151..152)
pub extern fn zrt_add_disposable(rt: *RtHandle, env: *EnvHandle, val: JsBits, is_async: u8) callconv(.c) u32;
pub extern fn zrt_dispose_scope(rt: *RtHandle, env: *EnvHandle, has_throw: u8, thrown_val: JsBits, out_thrown: *JsBits) callconv(.c) u32;
pub extern fn zrt_dispose_scope_async(rt: *RtHandle, env: *EnvHandle, has_throw: u8, thrown_val: JsBits) callconv(.c) CallResult;
// Corte 3D-1: import.meta and dynamic import()
pub extern fn zrt_eval_import_meta(rt: *RtHandle, env: *EnvHandle) callconv(.c) CallResult;
pub extern fn zrt_eval_import_call(rt: *RtHandle, env: *EnvHandle, spec_val: JsBits, opts_val: JsBits, phase: u8) callconv(.c) CallResult;
// Corte 3D-4: multi-realm CallFrame save/restore
pub extern fn zrt_enter_fn_realm(rt: *RtHandle, fn_bits: JsBits) callconv(.c) ?*anyopaque;
pub extern fn zrt_restore_realm(rt: *RtHandle, prev_realm: ?*anyopaque) callconv(.c) void;
// Corte 4-1b: active bytecode VM stack root registration for GC
pub const ZvmRootMarkValueFn = *const fn (ctx: ?*anyopaque, bits: JsBits) callconv(.c) void;
pub const ZvmRootMarkEnvFn = *const fn (ctx: ?*anyopaque, env: *EnvHandle) callconv(.c) void;
pub const ZvmActiveRoots = extern struct {
    frames_ptr: ?*const anyopaque = null,
    frame_count_ptr: ?*const usize = null,
    registers_ptr: ?[*]const JsBits = null,
    reg_top_ptr: ?*const usize = null,
    walk_fn: *const fn (
        state: *const ZvmActiveRoots,
        ctx: ?*anyopaque,
        mark_val: ZvmRootMarkValueFn,
        mark_env: ZvmRootMarkEnvFn,
    ) callconv(.c) void,
    prev: ?*ZvmActiveRoots = null,
};
pub extern fn zrt_vm_roots_push(rt: *RtHandle, node: *ZvmActiveRoots) callconv(.c) void;
pub extern fn zrt_vm_roots_pop(rt: *RtHandle, node: *ZvmActiveRoots) callconv(.c) void;
// Corte 4-1c: ToNumeric single-step update (`++` / `--`, opcode 197)
pub extern fn zrt_numeric_step(rt: *RtHandle, val: JsBits, is_inc: u8, out_old: *JsBits) callconv(.c) CallResult;
pub const ZrtFastFnInfo = extern struct {
    func: NativeFastFn,
    user_ctx: ?*anyopaque = null,
    flags: NativeFastFlags = .{},
    _pad: u32 = 0,
};

pub extern fn zrt_env_resolve_this(env: ?*EnvHandle) callconv(.c) JsBits;
pub extern fn zrt_global_object_box_ptr(rt: *const RtHandle) callconv(.c) usize;
pub extern fn zrt_inspect_fast_fn(callee: JsBits, out: *ZrtFastFnInfo) callconv(.c) u8;
pub extern fn zrt_fast_fn_guard_enter(rt: *RtHandle, flags: NativeFastFlags) callconv(.c) void;
pub extern fn zrt_fast_fn_guard_leave(rt: *RtHandle, flags: NativeFastFlags) callconv(.c) void;

// ---------------------------------------------------------------------------
// Bytecode VM (`bytecode.o`) C-ABI v1 entrypoints (Corte 1A-4c)
// ---------------------------------------------------------------------------

/// Opaque handle to a `CompiledCodeBlock` owned by `bytecode.o`.
pub const VmBlockHandle = opaque {};

/// POD JIT layout offsets owned by `bytecode.o`.
pub const ZvmJitOffsets = extern struct {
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
};

/// POD inspection snapshot for JIT/OSR tests.
pub const ZvmBlockJitInfo = extern struct {
    jit_fn_non_null: u8 = 0,
    jit_pure_leaf: u8 = 0,
    has_compiled_osr: u8 = 0,
    has_compiled_osr_with_code: u8 = 0,
    has_failed_freed_osr: u8 = 0,
    _pad: [3]u8 = .{ 0, 0, 0 },
    jit_string_param_mask: u32 = 0,
    _pad2: u32 = 0,
};

pub const ZvmCompileStatus = enum(u32) {
    ok = 0,
    unsupported_syntax = 1,
    unknown_local = 2,
    out_of_memory = 3,
    too_many_registers = 4,
    other_error = 5,
};

pub extern fn zvm_compile_fn_ast(
    alloc: *const value_abi.ZIntAlloc,
    fn_node_ptr: *const anyopaque,
    out_block: *?*VmBlockHandle,
) callconv(.c) ZvmCompileStatus;
pub extern fn zvm_compile_script_ast(
    alloc: *const value_abi.ZIntAlloc,
    stmts_ptr: [*]const u8,
    stmts_len: usize,
    out_block: *?*VmBlockHandle,
) callconv(.c) ZvmCompileStatus;
pub extern fn zvm_compile_module_ast(
    alloc: *const value_abi.ZIntAlloc,
    stmts_ptr: [*]const u8,
    stmts_len: usize,
    out_block: *?*VmBlockHandle,
) callconv(.c) ZvmCompileStatus;
pub extern fn zvm_block_from_ir(alloc: *const value_abi.ZIntAlloc, ir_block: *const anyopaque) callconv(.c) ?*VmBlockHandle;
pub extern fn zvm_block_deinit(alloc: *const value_abi.ZIntAlloc, block: *VmBlockHandle) callconv(.c) void;
pub extern fn zvm_block_set_strict(block: *VmBlockHandle, is_strict: u8) callconv(.c) void;
pub extern fn zvm_block_set_jit_interp(block: *VmBlockHandle, rt: *RtHandle) callconv(.c) void;
pub extern fn zvm_block_register_count(block: *const VmBlockHandle) callconv(.c) u16;
pub extern fn zvm_block_disassemble(alloc: *const value_abi.ZIntAlloc, block: *const VmBlockHandle, out_view: *SliceView) callconv(.c) u32;
pub extern fn zvm_block_jit_info(callee: JsBits, out: *ZvmBlockJitInfo) callconv(.c) u8;
pub extern fn zvm_jit_offsets(out: *ZvmJitOffsets) callconv(.c) void;
pub extern fn zvm_call(
    alloc: *const value_abi.ZIntAlloc,
    block: *const VmBlockHandle,
    closure_env: ?*EnvHandle,
    this_val: JsBits,
    args_ptr: ?[*]const JsBits,
    argc: usize,
    rt: ?*RtHandle,
) callconv(.c) CallResult;
/// Resumes a suspended `VmGeneratorFrame` backed by `gen_obj`.
/// `resume_kind`: 0 = next/resolve, 1 = throw/reject, 2 = return.
/// `out_status`: 0 = returned, 1 = suspended, 2 = thrown.
pub extern fn zvm_resume_generator(
    alloc: *const value_abi.ZIntAlloc,
    gen_obj: JsBits,
    block: *const VmBlockHandle,
    resume_kind: u8,
    sent_val: JsBits,
    rt: ?*RtHandle,
    out_status: *u8,
) callconv(.c) CallResult;
pub extern fn zvm_clear_global_cache() callconv(.c) void;
pub extern fn zvm_clear_prop_ic() callconv(.c) void;
pub extern fn zvm_clear_call_target_caches(block: *VmBlockHandle) callconv(.c) void;

comptime {
    std.debug.assert(@sizeOf(CallResult) == 16);
    std.debug.assert(@sizeOf(NativeFastFlags) == 4);
    std.debug.assert(@offsetOf(ZIntHostApi, "abi_version") == 0);
    std.debug.assert(@offsetOf(ZIntHostApi, "struct_size") == 4);
}
