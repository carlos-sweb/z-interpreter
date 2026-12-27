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

// Link-time runtime symbols exported by `runtime.o` for `bytecode.o` / `bridges.o`.
pub extern fn zrt_host_api() callconv(.c) *const ZIntHostApi;
pub extern fn zobject_next_shape_id() callconv(.c) u32;
pub extern fn zrt_retain(val: JsBits) callconv(.c) void;
pub extern fn zrt_release(rt: *RtHandle, val: JsBits) callconv(.c) void;
pub extern fn zrt_env_struct_version_ptr(rt: *const RtHandle) callconv(.c) *const u64;
pub extern fn zrt_get_prop_slow(rt: *RtHandle, obj: JsBits, key: JsBits) callconv(.c) CallResult;
pub extern fn zrt_set_prop_slow(rt: *RtHandle, obj: JsBits, key: JsBits, val: JsBits) callconv(.c) u32;
pub extern fn zrt_call_slow(rt: *RtHandle, callee: JsBits, this_val: JsBits, args: ?[*]const JsBits, argc: usize) callconv(.c) CallResult;
pub extern fn zrt_throw_type_error(rt: *RtHandle, msg: [*]const u8, len: usize) callconv(.c) u32;
pub extern fn zrt_fill_builtin_ptrs(out: *ZrtBuiltinPtrs) callconv(.c) void;
pub extern fn zrt_math_pow(a: f64, b: f64) callconv(.c) f64;
pub extern fn zrt_eval_binary_op(rt: *RtHandle, op: ZrtBinOp, lhs: JsBits, rhs: JsBits) callconv(.c) CallResult;
pub extern fn zrt_to_display_string(rt: *RtHandle, val: JsBits) callconv(.c) CallResult;

comptime {
    std.debug.assert(@sizeOf(CallResult) == 16);
    std.debug.assert(@sizeOf(NativeFastFlags) == 4);
    std.debug.assert(@offsetOf(ZIntHostApi, "abi_version") == 0);
    std.debug.assert(@offsetOf(ZIntHostApi, "struct_size") == 4);
}
