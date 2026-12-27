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
pub const bytecode = @import("bytecode/codeblock.zig");
pub const bytecode_emitter = @import("bytecode/emitter.zig");
pub const bytecode_vm = @import("bytecode/vm.zig");
pub const nan_box = @import("bytecode/nan_box.zig");

pub const coercion = @import("coercion.zig");
pub const inspect = @import("inspect.zig");
pub const json_bridge = @import("json_bridge.zig");
pub const yaml_bridge = @import("yaml_bridge.zig");
pub const toml_bridge = @import("toml_bridge.zig");

// Temporary test-only re-exports for tests/jit_baseline_test.zig until Corte 3C decouples jit.o.
pub const jit_common = @import("jit/jit_common.zig");
pub const jit_masm = @import("jit/masm.zig");
pub const jit_x64_asm = @import("jit/x64_asm.zig");

// TODO(3C-5): remove once src/jit/ is compiled as standalone jit.o via b.addObject.
comptime {
    _ = @import("jit/baseline.zig");
}

test {
    _ = @import("environment.zig");
    _ = @import("completion.zig");
    _ = @import("coercion.zig");
    _ = @import("inspect.zig");
    _ = @import("bytecode/codeblock.zig");
    _ = @import("bytecode/emitter.zig");
    _ = @import("bytecode/vm.zig");
    _ = @import("bytecode/nan_box.zig");
    _ = @import("interpreter.zig");
    _ = @import("fiber.zig");
}
