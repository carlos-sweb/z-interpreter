const interpreter_mod = @import("interpreter.zig");
const environment_mod = @import("environment.zig");
const completion_mod = @import("completion.zig");

pub const Interpreter = interpreter_mod.Interpreter;
pub const ModuleLoader = interpreter_mod.ModuleLoader;
pub const LoadedModule = interpreter_mod.LoadedModule;
pub const Environment = environment_mod.Environment;
pub const Completion = completion_mod.Completion;
pub const CompletionType = completion_mod.CompletionType;
pub const CompileOptions = interpreter_mod.CompileOptions;

pub const coercion = @import("coercion.zig");
pub const inspect = @import("inspect.zig");
pub const json_bridge = @import("json_bridge.zig");
pub const yaml_bridge = @import("yaml_bridge.zig");
pub const toml_bridge = @import("toml_bridge.zig");

// Force emission of all runtime C-ABI exports referenced by `bytecode.o` / `jit.o`
// even when `zig build test -Dfilter=...` prunes internal tests.
comptime {
    const rt = @import("interpreter_runtime.zig");
    _ = rt.zobject_next_shape_id;
    _ = rt.zrt_fill_builtin_ptrs;
    _ = rt.zrt_math_pow;
    _ = rt.zrt_eval_binary_op;
    _ = rt.zrt_to_display_string;
    _ = rt.zrt_env_struct_version_ptr_global;
    _ = rt.zrt_env_resolve_binding;
    _ = rt.zrt_env_lookup;
    _ = rt.zrt_env_store;
    _ = rt.zrt_alloc_captured_env;
    _ = rt.zrt_inspect_closure;
    _ = rt.zrt_make_closure;
    _ = rt.zrt_get_strict_mode;
    _ = rt.zrt_set_strict_mode;
    _ = rt.zrt_is_any_global_object;
    _ = rt.zrt_is_function_prototype;
    _ = rt.zrt_has_array_props;
    _ = rt.zrt_has_proto_refs;
    _ = rt.zrt_string_proto_obj;
    _ = rt.zrt_array_proto_obj;
    _ = rt.zrt_object_proto_obj;
    _ = rt.zrt_ordinary_object;
    _ = rt.zrt_gc_new_array;
    _ = rt.zrt_intern_prop_key;
    _ = rt.zrt_global_object_get_own;
    _ = rt.zrt_gc_track;
    _ = rt.zrt_gc_new_bigint_negate;
    _ = rt.zrt_to_numeric;
    _ = rt.zrt_to_int32;
    _ = rt.zrt_to_primitive_string;
    _ = rt.zrt_loose_eq;
    _ = rt.zrt_get_prop_key;
    _ = rt.zrt_get_elem_slow;
    _ = rt.zrt_set_prop_key;
    _ = rt.zrt_set_elem_slow;
    _ = rt.zrt_call_value;
    _ = rt.zrt_construct_value;
    _ = rt.zrt_throw_err;
    _ = rt.zrt_set_pending_exception;
    _ = rt.zrt_take_pending_exception;
    _ = rt.zrt_throw_if_gap;
    _ = rt.zrt_new_bigint;
    _ = rt.zrt_new_regex;
    _ = rt.zrt_delete_prop;
    _ = rt.zrt_delete_elem;
    _ = rt.zrt_instanceof;
    _ = rt.zrt_in_op;
    _ = rt.zrt_get_template_object;
    _ = rt.zrt_array_push_hole;
    _ = rt.zrt_array_push_spread;
    _ = rt.zrt_copy_data_props;
    _ = rt.zrt_define_accessor;
    _ = rt.zrt_set_proto;
    _ = rt.zrt_array_slice_from;
    _ = rt.zrt_define_data_prop;
    _ = rt.zrt_env_resolve_this;
    _ = rt.zrt_global_object_box_ptr;
    _ = rt.zrt_fill_jit_layout;
    const host_api = @import("host_api.zig");
    _ = host_api.zrt_host_api;
    _ = host_api.zrt_inspect_fast_fn;
    _ = host_api.zrt_fast_fn_guard_enter;
    _ = host_api.zrt_fast_fn_guard_leave;
}

test {
    _ = @import("environment.zig");
    _ = @import("completion.zig");
    _ = @import("coercion.zig");
    _ = @import("inspect.zig");
    _ = @import("interpreter.zig");
    _ = @import("fiber.zig");
}
