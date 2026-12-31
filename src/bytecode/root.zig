//! Standalone Bytecode VM object (`bytecode.o`).
//! Imports ONLY `abi_value`, `abi_ir`, `abi_rt`, `abi_jit`, `zvalue`, `zobject`, `zarray`, `zstring`.
const std = @import("std");
const builtin = @import("builtin");

pub const codeblock = @import("codeblock.zig");
pub const vm = @import("vm.zig");
pub const nan_box = @import("nan_box.zig");

comptime {
    _ = vm.zvm_compile_fn_ast;
    _ = vm.zvm_compile_script_ast;
    _ = vm.zvm_compile_module_ast;
    _ = vm.zvm_block_from_ir;
    _ = vm.zvm_block_deinit;
    _ = vm.zvm_block_set_strict;
    _ = vm.zvm_block_set_jit_interp;
    _ = vm.zvm_block_disassemble;
    _ = vm.zvm_block_jit_info;
    _ = vm.zvm_jit_offsets;
    _ = vm.zvm_call;
    _ = vm.zvm_clear_prop_ic;
    _ = vm.zvm_clear_global_cache;
    _ = vm.zvm_fill_jit_helpers;
    _ = vm.jitCompactFilledHoleyArray;
    _ = vm.jitCalleeFnPtr;
    _ = vm.jitCheckPromotedObj;
    _ = vm.jitClassifyTypedArray;
    _ = vm.jitCheckHoistedArray;
    _ = vm.jitResolveInlinedMethod;
    _ = vm.jitCheckMathIntrinsic;
    _ = vm.jitResolveGlobalSlot;
    _ = vm.jitGetPropInlinedOsr;
}

test {
    _ = codeblock;
    _ = vm;
    _ = nan_box;
}

// Standalone `zig build test-bytecode` stubs for `extern fn zrt_*` / `zobject_next_shape_id`
// normally provided by `runtime.o`. Compiled ONLY under `builtin.is_test`.
const _test_stubs = if (builtin.is_test) struct {
    const abi_rt = @import("abi_rt");
    export fn zrt_fill_jit_layout(_: *anyopaque) callconv(.c) void {}
    export fn zrt_fill_builtin_ptrs(out: *abi_rt.ZrtBuiltinPtrs) callconv(.c) void {
        out.* = .{};
    }
    export fn zrt_math_pow(a: f64, b: f64) callconv(.c) f64 {
        return std.math.pow(f64, a, b);
    }
    export fn zrt_eval_binary_op(_: *abi_rt.RtHandle, _: abi_rt.ZrtBinOp, _: abi_rt.JsBits, _: abi_rt.JsBits) callconv(.c) abi_rt.CallResult {
        return .{};
    }
    export fn zrt_to_display_string(_: *abi_rt.RtHandle, _: abi_rt.JsBits) callconv(.c) abi_rt.CallResult {
        return .{};
    }
    var g_env_ver: u64 = 1;
    export fn zrt_env_struct_version_ptr_global() callconv(.c) *u64 {
        return &g_env_ver;
    }
    export fn zrt_env_resolve_binding(_: *abi_rt.EnvHandle, _: [*]const u8, _: usize, _: *abi_rt.ZrtGlobalSlot) callconv(.c) u8 {
        return 1;
    }
    export fn zrt_env_lookup(_: *abi_rt.EnvHandle, _: [*]const u8, _: usize, out: *abi_rt.ZrtEnvLookupResult) callconv(.c) void {
        out.* = .{};
    }
    export fn zrt_env_store(_: ?*abi_rt.RtHandle, _: *abi_rt.EnvHandle, _: [*]const u8, _: usize, _: abi_rt.JsBits, _: u8, _: *abi_rt.ZrtGlobalSlot) callconv(.c) u32 {
        return 7;
    }
    export fn zrt_alloc_captured_env(_: *abi_rt.RtHandle, _: *abi_rt.EnvHandle, _: u8, _: abi_rt.JsBits, _: ?[*]const abi_rt.SliceView, _: ?[*]const u8, _: usize, _: usize, _: *?*abi_rt.EnvHandle) callconv(.c) u32 {
        return 7;
    }
    export fn zrt_env_resolve_this(_: ?*abi_rt.EnvHandle) callconv(.c) abi_rt.JsBits {
        return 0;
    }
    export fn zrt_inspect_closure(_: abi_rt.JsBits, _: *abi_rt.ZrtClosureInfo) callconv(.c) u8 {
        return 0;
    }
    export fn zrt_make_closure(_: *abi_rt.RtHandle, _: *abi_rt.EnvHandle, _: *anyopaque) callconv(.c) abi_rt.CallResult {
        return .{ .err_code = 7 };
    }
    export fn zrt_set_fn_name(_: *abi_rt.RtHandle, _: abi_rt.JsBits, _: [*]const u8, _: usize) callconv(.c) void {}
    export fn zrt_get_strict_mode(_: *const abi_rt.RtHandle) callconv(.c) u8 {
        return 0;
    }
    export fn zrt_set_strict_mode(_: *abi_rt.RtHandle, _: u8) callconv(.c) void {}
    export fn zrt_is_any_global_object(_: *const abi_rt.RtHandle, _: abi_rt.JsBits) callconv(.c) u8 {
        return 0;
    }
    export fn zrt_is_function_prototype(_: *const abi_rt.RtHandle, _: abi_rt.JsBits) callconv(.c) u8 {
        return 0;
    }
    export fn zrt_has_array_props(_: *const abi_rt.RtHandle, _: usize) callconv(.c) u8 {
        return 0;
    }
    export fn zrt_has_proto_refs(_: *const abi_rt.RtHandle, _: usize) callconv(.c) u8 {
        return 0;
    }
    export fn zrt_has_host_box_destroy(_: *const abi_rt.RtHandle) callconv(.c) u8 {
        return 0;
    }
    export fn zrt_string_proto_obj(_: *const abi_rt.RtHandle) callconv(.c) abi_rt.JsBits {
        return 0;
    }
    export fn zrt_array_proto_obj(_: *const abi_rt.RtHandle) callconv(.c) abi_rt.JsBits {
        return 0;
    }
    export fn zrt_object_proto_obj(_: *const abi_rt.RtHandle) callconv(.c) abi_rt.JsBits {
        return 0;
    }
    export fn zrt_ordinary_object(_: *abi_rt.RtHandle) callconv(.c) abi_rt.CallResult {
        return .{ .err_code = 7 };
    }
    export fn zrt_gc_new_array(_: *abi_rt.RtHandle) callconv(.c) abi_rt.CallResult {
        return .{ .err_code = 7 };
    }
    export fn zrt_intern_prop_key(_: *abi_rt.RtHandle, _: [*]const u8, _: usize, _: *abi_rt.SliceView) callconv(.c) u32 {
        return 7;
    }
    export fn zrt_global_object_get_own(_: *abi_rt.RtHandle, _: [*]const u8, _: usize, _: *abi_rt.JsBits) callconv(.c) u8 {
        return 0;
    }
    export fn zrt_global_object_box_ptr(_: *const abi_rt.RtHandle) callconv(.c) usize {
        return 0;
    }
    export fn zrt_gc_track(_: *abi_rt.RtHandle, _: abi_rt.JsBits) callconv(.c) u32 {
        return 0;
    }
    export fn zrt_gc_new_bigint_negate(_: *abi_rt.RtHandle, _: abi_rt.JsBits) callconv(.c) abi_rt.CallResult {
        return .{ .err_code = 7 };
    }
    export fn zrt_to_numeric(_: *abi_rt.RtHandle, _: abi_rt.JsBits) callconv(.c) abi_rt.CallResult {
        return .{ .err_code = 7 };
    }
    export fn zrt_to_int32(_: *abi_rt.RtHandle, _: abi_rt.JsBits, _: *i32) callconv(.c) u32 {
        return 7;
    }
    export fn zrt_to_primitive_string(_: *abi_rt.RtHandle, _: abi_rt.JsBits) callconv(.c) abi_rt.CallResult {
        return .{ .err_code = 7 };
    }
    export fn zrt_loose_eq(_: *abi_rt.RtHandle, _: abi_rt.JsBits, _: abi_rt.JsBits, _: u8) callconv(.c) abi_rt.CallResult {
        return .{ .err_code = 7 };
    }
    export fn zrt_get_prop_key(_: *abi_rt.RtHandle, _: abi_rt.JsBits, _: [*]const u8, _: usize) callconv(.c) abi_rt.CallResult {
        return .{ .err_code = 7 };
    }
    export fn zrt_get_elem_slow(_: *abi_rt.RtHandle, _: abi_rt.JsBits, _: abi_rt.JsBits) callconv(.c) abi_rt.CallResult {
        return .{ .err_code = 7 };
    }
    export fn zrt_set_prop_key(_: *abi_rt.RtHandle, _: abi_rt.JsBits, _: [*]const u8, _: usize, _: abi_rt.JsBits) callconv(.c) u32 {
        return 7;
    }
    export fn zrt_set_elem_slow(_: *abi_rt.RtHandle, _: abi_rt.JsBits, _: abi_rt.JsBits, _: abi_rt.JsBits) callconv(.c) u32 {
        return 7;
    }
    export fn zrt_call_value(_: *abi_rt.RtHandle, _: abi_rt.JsBits, _: abi_rt.JsBits, _: ?[*]const abi_rt.JsBits, _: usize, _: u8) callconv(.c) abi_rt.CallResult {
        return .{ .err_code = 7 };
    }
    export fn zrt_construct_value(_: *abi_rt.RtHandle, _: abi_rt.JsBits, _: ?[*]const abi_rt.JsBits, _: usize) callconv(.c) abi_rt.CallResult {
        return .{ .err_code = 7 };
    }
    export fn zrt_throw_err(_: *abi_rt.RtHandle, _: u8, _: [*]const u8, _: usize) callconv(.c) u32 {
        return 1;
    }
    export fn zrt_set_pending_exception(_: *abi_rt.RtHandle, _: abi_rt.JsBits) callconv(.c) void {}
    export fn zrt_take_pending_exception(_: *abi_rt.RtHandle, _: *abi_rt.JsBits) callconv(.c) u8 {
        return 0;
    }
    export fn zrt_throw_if_gap(_: *abi_rt.RtHandle, _: u8) callconv(.c) u32 {
        return 7;
    }
    export fn zrt_new_bigint(_: *abi_rt.RtHandle, _: [*]const u8, _: usize) callconv(.c) abi_rt.CallResult {
        return .{};
    }
    export fn zrt_new_regex(_: *abi_rt.RtHandle, _: [*]const u8, _: usize, _: [*]const u8, _: usize) callconv(.c) abi_rt.CallResult {
        return .{};
    }
    export fn zrt_delete_prop(_: *abi_rt.RtHandle, _: abi_rt.JsBits, _: [*]const u8, _: usize) callconv(.c) u32 {
        return 0;
    }
    export fn zrt_delete_elem(_: *abi_rt.RtHandle, _: abi_rt.JsBits, _: abi_rt.JsBits) callconv(.c) u32 {
        return 0;
    }
    export fn zrt_instanceof(_: *abi_rt.RtHandle, _: abi_rt.JsBits, _: abi_rt.JsBits) callconv(.c) abi_rt.CallResult {
        return .{};
    }
    export fn zrt_in_op(_: *abi_rt.RtHandle, _: abi_rt.JsBits, _: abi_rt.JsBits) callconv(.c) abi_rt.CallResult {
        return .{};
    }
    export fn zrt_get_template_object(_: *abi_rt.RtHandle, _: usize, _: [*]const u8, _: usize) callconv(.c) abi_rt.CallResult {
        return .{};
    }
    export fn zrt_array_push_hole(_: *abi_rt.RtHandle, _: abi_rt.JsBits) callconv(.c) u32 {
        return 0;
    }
    export fn zrt_array_push_spread(_: *abi_rt.RtHandle, _: abi_rt.JsBits, _: abi_rt.JsBits) callconv(.c) u32 {
        return 0;
    }
    export fn zrt_copy_data_props(_: *abi_rt.RtHandle, _: abi_rt.JsBits, _: abi_rt.JsBits, _: abi_rt.JsBits) callconv(.c) u32 {
        return 0;
    }
    export fn zrt_define_accessor(_: *abi_rt.RtHandle, _: abi_rt.JsBits, _: abi_rt.JsBits, _: abi_rt.JsBits, _: u8) callconv(.c) u32 {
        return 0;
    }
    export fn zrt_set_proto(_: *abi_rt.RtHandle, _: abi_rt.JsBits, _: abi_rt.JsBits) callconv(.c) u32 {
        return 0;
    }
    export fn zrt_array_slice_from(_: *abi_rt.RtHandle, _: abi_rt.JsBits, _: usize) callconv(.c) abi_rt.CallResult {
        return .{};
    }
    export fn zrt_define_data_prop(_: *abi_rt.RtHandle, _: abi_rt.JsBits, _: abi_rt.JsBits, _: abi_rt.JsBits) callconv(.c) u32 {
        return 0;
    }
    export fn zrt_set_home_object(_: abi_rt.JsBits, _: abi_rt.JsBits) callconv(.c) void {}
    export fn zrt_iter_init(_: *abi_rt.RtHandle, _: abi_rt.JsBits) callconv(.c) abi_rt.CallResult {
        return .{};
    }
    export fn zrt_iter_next(_: *abi_rt.RtHandle, _: abi_rt.JsBits, out_done: *u8) callconv(.c) abi_rt.CallResult {
        out_done.* = 1;
        return .{};
    }
    export fn zrt_iter_close(_: *abi_rt.RtHandle, _: abi_rt.JsBits) callconv(.c) u32 {
        return 0;
    }
    export fn zrt_async_iter_init(_: *abi_rt.RtHandle, _: abi_rt.JsBits) callconv(.c) abi_rt.CallResult {
        return .{};
    }
    export fn zrt_async_iter_close(_: *abi_rt.RtHandle, _: abi_rt.JsBits, _: u8) callconv(.c) abi_rt.CallResult {
        return .{};
    }
    export fn zrt_for_in_keys(_: *abi_rt.RtHandle, _: abi_rt.JsBits) callconv(.c) abi_rt.CallResult {
        return .{};
    }
    export fn zrt_make_arguments(_: *abi_rt.RtHandle, _: ?[*]const abi_rt.JsBits, _: usize) callconv(.c) abi_rt.CallResult {
        return .{};
    }
    export fn zrt_get_construct_new_target(_: *const abi_rt.RtHandle) callconv(.c) abi_rt.JsBits {
        return 0x7ff8_0000_0000_0000;
    }
    export fn zrt_env_resolve_new_target(_: *abi_rt.EnvHandle) callconv(.c) abi_rt.JsBits {
        return 0x7ff8_0000_0000_0000;
    }
    export fn zrt_with_check(_: *abi_rt.RtHandle, _: abi_rt.JsBits, _: u8) callconv(.c) u32 {
        return 5;
    }
    export fn zrt_direct_eval(_: *abi_rt.RtHandle, _: ?*abi_rt.EnvHandle, _: abi_rt.JsBits, _: ?[*]const abi_rt.JsBits, _: usize) callconv(.c) abi_rt.CallResult {
        return .{};
    }
    export fn zrt_new_upvalue(_: *abi_rt.RtHandle, _: abi_rt.JsBits) callconv(.c) abi_rt.CallResult {
        return .{};
    }
    export fn zrt_load_upvalue(_: abi_rt.JsBits) callconv(.c) abi_rt.JsBits {
        return 0x7ff8_0000_0000_0000;
    }
    export fn zrt_store_upvalue(_: *abi_rt.RtHandle, _: abi_rt.JsBits, _: abi_rt.JsBits) callconv(.c) void {}
    export fn zrt_clone_upvalue(_: *abi_rt.RtHandle, _: abi_rt.JsBits) callconv(.c) abi_rt.CallResult {
        return .{};
    }
    export fn zrt_push_env_var(_: *abi_rt.RtHandle, parent: *abi_rt.EnvHandle, _: [*]const u8, _: usize, _: abi_rt.JsBits, _: u8, out_env: *?*abi_rt.EnvHandle) callconv(.c) u32 {
        out_env.* = parent;
        return 0;
    }
    export fn zrt_pop_env(env: *abi_rt.EnvHandle) callconv(.c) ?*abi_rt.EnvHandle {
        return env;
    }
    export fn zrt_define_class(_: *abi_rt.RtHandle, _: *abi_rt.EnvHandle, _: *anyopaque, _: ?[*]const u8, _: usize) callconv(.c) abi_rt.CallResult {
        return .{};
    }
    export fn zrt_define_class_vals(_: *abi_rt.RtHandle, _: *abi_rt.EnvHandle, _: *anyopaque, _: ?[*]const u8, _: usize, _: abi_rt.JsBits) callconv(.c) abi_rt.CallResult {
        return .{};
    }
    export fn zrt_super_call(_: *abi_rt.RtHandle, _: *abi_rt.EnvHandle, _: ?[*]const abi_rt.JsBits, _: usize) callconv(.c) abi_rt.CallResult {
        return .{};
    }
    export fn zrt_super_get_prop(_: *abi_rt.RtHandle, _: *abi_rt.EnvHandle, _: abi_rt.JsBits) callconv(.c) abi_rt.CallResult {
        return .{};
    }
    export fn zrt_super_set_prop(_: *abi_rt.RtHandle, _: *abi_rt.EnvHandle, _: abi_rt.JsBits, _: abi_rt.JsBits, _: u8) callconv(.c) u32 {
        return 0;
    }
    export fn zrt_get_private(_: *abi_rt.RtHandle, _: *abi_rt.EnvHandle, _: abi_rt.JsBits, _: [*]const u8, _: usize) callconv(.c) abi_rt.CallResult {
        return .{};
    }
    export fn zrt_set_private(_: *abi_rt.RtHandle, _: *abi_rt.EnvHandle, _: abi_rt.JsBits, _: [*]const u8, _: usize, _: abi_rt.JsBits) callconv(.c) u32 {
        return 0;
    }
    export fn zrt_in_private(_: *abi_rt.RtHandle, _: *abi_rt.EnvHandle, _: abi_rt.JsBits, _: [*]const u8, _: usize) callconv(.c) abi_rt.CallResult {
        return .{};
    }
    export fn zrt_vm_gen_new(_: *abi_rt.RtHandle, _: usize, _: ?*abi_rt.EnvHandle, _: abi_rt.JsBits, _: ?*anyopaque, _: u8) callconv(.c) abi_rt.CallResult {
        return .{};
    }
    export fn zrt_vm_gen_save(_: abi_rt.JsBits, _: u32, _: u8, _: abi_rt.JsBits, _: ?*abi_rt.EnvHandle, _: u16, _: u8, _: ?[*]const abi_rt.JsBits, _: usize) callconv(.c) u32 {
        return 0;
    }
    export fn zrt_vm_gen_load(_: abi_rt.JsBits, _: *u32, _: *u8, _: *abi_rt.JsBits, _: *abi_rt.JsBits, _: *?*abi_rt.EnvHandle, _: *u16, _: *u8, _: ?[*]abi_rt.JsBits, _: usize) callconv(.c) u32 {
        return 0;
    }
    export fn zrt_vm_gen_args(_: abi_rt.JsBits, out_ptr: *?[*]const abi_rt.JsBits, out_len: *usize) callconv(.c) u32 {
        out_ptr.* = null;
        out_len.* = 0;
        return 0;
    }
    export fn zrt_add_disposable(_: *abi_rt.RtHandle, _: *abi_rt.EnvHandle, _: abi_rt.JsBits, _: u8) callconv(.c) u32 {
        return 0;
    }
    export fn zrt_dispose_scope(_: *abi_rt.RtHandle, _: *abi_rt.EnvHandle, _: u8, _: abi_rt.JsBits, _: *abi_rt.JsBits) callconv(.c) u32 {
        return 0;
    }
    export fn zrt_dispose_scope_async(_: *abi_rt.RtHandle, _: *abi_rt.EnvHandle, _: u8, _: abi_rt.JsBits) callconv(.c) abi_rt.CallResult {
        return .{};
    }
    export fn zrt_eval_import_meta(_: *abi_rt.RtHandle, _: *abi_rt.EnvHandle) callconv(.c) abi_rt.CallResult {
        return .{};
    }
    export fn zrt_eval_import_call(_: *abi_rt.RtHandle, _: *abi_rt.EnvHandle, _: abi_rt.JsBits, _: abi_rt.JsBits, _: u8) callconv(.c) abi_rt.CallResult {
        return .{};
    }
    export fn zrt_enter_fn_realm(_: *abi_rt.RtHandle, _: abi_rt.JsBits) callconv(.c) ?*anyopaque {
        return null;
    }
    export fn zrt_restore_realm(_: *abi_rt.RtHandle, _: ?*anyopaque) callconv(.c) void {}
    export fn zrt_vm_roots_push(_: *abi_rt.RtHandle, _: *abi_rt.ZvmActiveRoots) callconv(.c) void {}
    export fn zrt_vm_roots_pop(_: *abi_rt.RtHandle, _: *abi_rt.ZvmActiveRoots) callconv(.c) void {}
    export fn zrt_numeric_step(_: *abi_rt.RtHandle, _: abi_rt.JsBits, _: u8, _: *abi_rt.JsBits) callconv(.c) abi_rt.CallResult {
        return .{};
    }
    export fn zrt_inspect_fast_fn(_: abi_rt.JsBits, _: *abi_rt.ZrtFastFnInfo) callconv(.c) u8 {
        return 0;
    }
    export fn zrt_fast_fn_guard_enter(_: *abi_rt.RtHandle, _: abi_rt.NativeFastFlags) callconv(.c) void {}
    export fn zrt_fast_fn_guard_leave(_: *abi_rt.RtHandle, _: abi_rt.NativeFastFlags) callconv(.c) void {}
    const zobject = @import("zobject");
    var g_shape_id: std.atomic.Value(u32) = std.atomic.Value(u32).init(2);
    export fn zobject_next_shape_id() callconv(.c) u32 {
        return 0x8000_0000 | (g_shape_id.fetchAdd(1, .monotonic) & 0x7FFF_FFFF);
    }
    threadlocal var tl_stub_shape_state: zobject.ShapeThreadState = .{};
    export fn zobject_thread_shape_state() callconv(.c) *anyopaque {
        return @ptrCast(&tl_stub_shape_state);
    }
    const abi_ir = @import("abi_ir");
    const abi_value = @import("abi_value");
    export fn zint_compile_fn_ast(_: *const abi_value.ZIntAlloc, _: *const anyopaque, _: *abi_ir.IrCompiledBlock) callconv(.c) abi_ir.IrCompileStatus {
        return .unsupported_syntax;
    }
    export fn zint_compile_script_ast(_: *const abi_value.ZIntAlloc, _: [*]const u8, _: usize, _: *abi_ir.IrCompiledBlock) callconv(.c) abi_ir.IrCompileStatus {
        return .unsupported_syntax;
    }
    export fn zint_compile_module_ast(_: *const abi_value.ZIntAlloc, _: [*]const u8, _: usize, _: *abi_ir.IrCompiledBlock) callconv(.c) abi_ir.IrCompileStatus {
        return .unsupported_syntax;
    }
    export fn zint_free_chunk(_: *const abi_value.ZIntAlloc, _: *abi_ir.IrCompiledBlock) callconv(.c) void {}
} else struct {};

comptime {
    _ = _test_stubs;
}
