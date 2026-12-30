//! Standalone compilation unit root for `ast_compiler.o`.
//!
//! Imports ONLY `abi_value`, `abi_ir`, `abi_fe`, `zparser`, `zstatements`, and `zfunctions`
//! (plus sibling files inside `src/ast_compiler/`).
//! Guarantees `ast_compiler.o` exports `zint_compile_fn_ast`,
//! `zint_compile_script_ast`, `zint_free_chunk`, and `zfe_*`.

const builtin = @import("builtin");

comptime {
    _ = @import("scope_analyzer.zig");
    _ = @import("emitter.zig");
    _ = @import("frontend.zig");
    if (builtin.is_test) {
        const TestStubs = struct {
            export fn zvm_clear_prop_ic() callconv(.c) void {}
        };
        _ = TestStubs;
    }
}

test {
    _ = @import("scope_analyzer.zig");
    _ = @import("emitter.zig");
    _ = @import("frontend.zig");
}
