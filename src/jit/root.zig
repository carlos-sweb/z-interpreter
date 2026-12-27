//! Standalone compilation unit root for `jit.o`.
//!
//! Imports ONLY `abi_value` and `abi_jit` (plus sibling files inside `src/jit/`).
//! Guarantees `jit.o` exports all `zjit_*` C-ABI symbols.

comptime {
    _ = @import("jit_common.zig");
    _ = @import("baseline.zig");
    _ = @import("code_memory.zig");
    _ = @import("x64_asm.zig");
}

test {
    _ = @import("abi.zig");
    _ = @import("a64_asm.zig");
    _ = @import("rv64_asm.zig");
    _ = @import("masm.zig");
    _ = @import("x64_asm.zig");
    _ = @import("code_memory.zig");
    _ = @import("baseline.zig");
}
