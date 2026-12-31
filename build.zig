const std = @import("std");

fn overrideImportGraph(
    alloc: std.mem.Allocator,
    mod: *std.Build.Module,
    import_name: []const u8,
    replacement: *std.Build.Module,
    visited: *std.AutoHashMapUnmanaged(*std.Build.Module, void),
) void {
    const gop = visited.getOrPut(alloc, mod) catch @panic("OOM");
    if (gop.found_existing) return;
    if (mod == replacement) return;

    if (mod.import_table.contains(import_name)) {
        mod.addImport(import_name, replacement);
    }
    mod.cached_graph = .{ .modules = &.{}, .names = &.{} };

    for (mod.import_table.values()) |child| {
        overrideImportGraph(alloc, child, import_name, replacement, visited);
    }
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const regex_sdk_dir = b.option([]const u8, "regex-sdk-dir", "Path to precompiled z-regex prefix containing lib/libzregex.a and sdk/zregex_sdk.zig");
    const temporal_intl = b.option(bool, "temporal-intl", "Enable ICU calendars in z-temporal") orelse false;
    const temporal_external = b.option(bool, "temporal-external", "Decouple Temporal behind link-time C-ABI hooks (for libzrun-core + libztemporal_builtin/stub)") orelse false;
    const json_external = b.option(bool, "json-external", "Decouple JSON behind link-time C-ABI hooks (for libzrun-core + libzjson_builtin/stub)") orelse false;
    const toml_external = b.option(bool, "toml-external", "Decouple TOML behind link-time C-ABI v1 hooks (for libzrun-core + libztoml/stub)") orelse false;
    const yaml_external = b.option(bool, "yaml-external", "Decouple YAML behind link-time C-ABI v1 hooks (for libzrun-core + libzyaml/stub)") orelse false;
    const toml_lib_path = b.option([]const u8, "toml-lib", "Path to precompiled libztoml.a to link in tests when -Dtoml-external=true");
    const yaml_lib_path = b.option([]const u8, "yaml-lib", "Path to precompiled libzyaml.a to link in tests when -Dyaml-external=true");
    const enable_toml = (b.option(bool, "toml", "Enable native TOML global (TOML.parse/stringify/validate)") orelse false) and !toml_external;
    const enable_yaml = (b.option(bool, "yaml", "Enable native YAML global (YAML.parse/parseAll/stringify/validate)") orelse false) and !yaml_external;
    const enable_args = b.option(bool, "args", "Enable native ParseArgs global (Tiers 1-4 via z-args)") orelse false;
    const enable_voca = b.option(bool, "voca", "Enable native Voca global (voca.js string API via z-voca)") orelse false;
    const enable_crypto = b.option(bool, "crypto", "Enable native Crypto global (master switch via z-crypto/z-uuid)") orelse false;
    const enable_crypto_uuid = (b.option(bool, "crypto-uuid", "Enable Crypto.uuid.*") orelse true) and enable_crypto;
    const enable_crypto_random = (b.option(bool, "crypto-random", "Enable Crypto.random.*") orelse true) and enable_crypto;
    const enable_crypto_hash = (b.option(bool, "crypto-hash", "Enable Crypto.hash.*") orelse true) and enable_crypto;
    const enable_crypto_hmac = (b.option(bool, "crypto-hmac", "Enable Crypto.hmac.*") orelse true) and enable_crypto;
    const enable_crypto_aead = (b.option(bool, "crypto-aead", "Enable Crypto.aead.*") orelse true) and enable_crypto;
    const enable_crypto_password = (b.option(bool, "crypto-password", "Enable Crypto.password.*") orelse true) and enable_crypto;
    const enable_crypto_base32 = (b.option(bool, "crypto-base32", "Enable Crypto.base32.*") orelse true) and enable_crypto;
    const enable_crypto_totp = (b.option(bool, "crypto-totp", "Enable Crypto.totp.*") orelse true) and enable_crypto;
    const enable_crypto_jws = (b.option(bool, "crypto-jws", "Enable Crypto.jws.*") orelse true) and enable_crypto;
    const test_filter = b.option([]const u8, "filter", "Filter unit tests by substring");

    const build_options = b.addOptions();
    build_options.addOption(bool, "temporal_external", temporal_external);
    build_options.addOption(bool, "json_external", json_external);
    build_options.addOption(bool, "toml_external", toml_external);
    build_options.addOption(bool, "yaml_external", yaml_external);
    build_options.addOption(bool, "enable_toml", enable_toml);
    build_options.addOption(bool, "enable_yaml", enable_yaml);
    build_options.addOption(bool, "enable_args", enable_args);
    build_options.addOption(bool, "enable_voca", enable_voca);
    build_options.addOption(bool, "enable_crypto", enable_crypto);
    build_options.addOption(bool, "enable_crypto_uuid", enable_crypto_uuid);
    build_options.addOption(bool, "enable_crypto_random", enable_crypto_random);
    build_options.addOption(bool, "enable_crypto_hash", enable_crypto_hash);
    build_options.addOption(bool, "enable_crypto_hmac", enable_crypto_hmac);
    build_options.addOption(bool, "enable_crypto_aead", enable_crypto_aead);
    build_options.addOption(bool, "enable_crypto_password", enable_crypto_password);
    build_options.addOption(bool, "enable_crypto_base32", enable_crypto_base32);
    build_options.addOption(bool, "enable_crypto_totp", enable_crypto_totp);
    build_options.addOption(bool, "enable_crypto_jws", enable_crypto_jws);
    const build_options_module = build_options.createModule();

    // Isolated ABI modules (no shared abi/root.zig).
    // Each downstream .o imports only the subset it needs to prevent cache invalidation.
    const abi_value_module = b.addModule("abi_value", .{
        .root_source_file = b.path("src/abi/value_abi.zig"),
        .target = target,
        .optimize = optimize,
    });
    const abi_rt_module = b.addModule("abi_rt", .{
        .root_source_file = b.path("src/abi/rt_abi.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "abi_value", .module = abi_value_module }},
    });
    const abi_ir_module = b.addModule("abi_ir", .{
        .root_source_file = b.path("src/abi/ir_abi.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "abi_value", .module = abi_value_module }},
    });
    const abi_jit_module = b.addModule("abi_jit", .{
        .root_source_file = b.path("src/abi/jit_abi.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "abi_value", .module = abi_value_module }},
    });
    const abi_fe_module = b.addModule("abi_fe", .{
        .root_source_file = b.path("src/abi/frontend_abi.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "abi_value", .module = abi_value_module }},
    });

    // Standalone JIT object (`jit.o`): imports ONLY abi_value and abi_jit.
    const jit_obj_module = b.createModule(.{
        .root_source_file = b.path("src/jit/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "abi_value", .module = abi_value_module },
            .{ .name = "abi_jit", .module = abi_jit_module },
        },
    });
    const jit_obj = b.addObject(.{
        .name = "jit",
        .root_module = jit_obj_module,
    });
    const objs_step = b.step("objs", "Compile and install standalone modular object files into zig-out/obj/");
    const install_jit_obj = b.addInstallFileWithDir(jit_obj.getEmittedBin(), .{ .custom = "obj" }, "jit.o");
    objs_step.dependOn(&install_jit_obj.step);

    const zparser_dep = b.dependency("zparser", .{ .target = target, .optimize = optimize });
    const zparser_module = zparser_dep.module("zparser");

    const zstatements_dep = b.dependency("zstatements", .{ .target = target, .optimize = optimize });
    const zstatements_module = zstatements_dep.module("zstatements");

    const zfunctions_dep = b.dependency("zfunctions", .{ .target = target, .optimize = optimize });
    const zfunctions_module = zfunctions_dep.module("zfunctions");

    // Standalone AST compiler object (`ast_compiler.o`):
    // imports ONLY abi_value, abi_ir, abi_fe, zparser, zstatements, zfunctions.
    const ast_compiler_obj_module = b.createModule(.{
        .root_source_file = b.path("src/ast_compiler/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "abi_value", .module = abi_value_module },
            .{ .name = "abi_ir", .module = abi_ir_module },
            .{ .name = "abi_fe", .module = abi_fe_module },
            .{ .name = "zparser", .module = zparser_module },
            .{ .name = "zstatements", .module = zstatements_module },
            .{ .name = "zfunctions", .module = zfunctions_module },
        },
    });
    const ast_compiler_obj = b.addObject(.{
        .name = "ast_compiler",
        .root_module = ast_compiler_obj_module,
    });
    const install_ast_compiler_obj = b.addInstallFileWithDir(ast_compiler_obj.getEmittedBin(), .{ .custom = "obj" }, "ast_compiler.o");
    objs_step.dependOn(&install_ast_compiler_obj.step);

    const zvalue_dep = b.dependency("zvalue", .{ .target = target, .optimize = optimize });
    const zvalue_module = zvalue_dep.module("zvalue");
    b.modules.put(b.allocator, b.dupe("zvalue"), zvalue_module) catch @panic("OOM");

    const znumber_dep = b.dependency("znumber", .{ .target = target, .optimize = optimize });
    const znumber_module = znumber_dep.module("znumber");

    const zmath_dep = b.dependency("zmath", .{ .target = target, .optimize = optimize });
    const zmath_module = zmath_dep.module("zmath");

    const zjson_module: ?*std.Build.Module = if (!json_external)
        b.dependency("zjson", .{ .target = target, .optimize = optimize }).module("zjson")
    else
        null;

    const zstring_dep = b.dependency("zstring", .{ .target = target, .optimize = optimize });
    const zstring_module = zstring_dep.module("zstring");
    // Unify `zstring` across `zvalue` and `zinterpreter`/`bytecode.o` so both see the exact same `ZString` type.
    zvalue_module.addImport("zstring", zstring_module);

    const zdate_dep = b.dependency("zdate", .{ .target = target, .optimize = optimize });
    const zdate_module = zdate_dep.module("zdate");

    const regex_lib_lp: ?std.Build.LazyPath = if (regex_sdk_dir) |dir|
        .{ .cwd_relative = b.fmt("{s}/lib/libzregex.a", .{dir}) }
    else
        null;

    const zregex_module: *std.Build.Module = if (regex_sdk_dir) |dir|
        b.createModule(.{
            .root_source_file = .{ .cwd_relative = b.fmt("{s}/sdk/zregex_sdk.zig", .{dir}) },
            .target = target,
            .optimize = optimize,
        })
    else
        b.dependency("zregex", .{ .target = target, .optimize = optimize }).module("zregex");

    const zarray_dep = b.dependency("zarray", .{ .target = target, .optimize = optimize });
    const zarray_module = zarray_dep.module("zarray");

    const zobject_dep = b.dependency("zobject", .{
        .target = target,
        .optimize = optimize,
        .@"external-shape-counter" = true,
    });
    const zobject_module = zobject_dep.module("zobject");
    zvalue_module.addImport("zobject", zobject_module);

    // Standalone Bytecode VM object (`bytecode.o`):
    // imports ONLY abi_value, abi_ir, abi_rt, abi_jit, zvalue, zobject, zarray, zstring.
    const bytecode_obj_module = b.createModule(.{
        .root_source_file = b.path("src/bytecode/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "abi_value", .module = abi_value_module },
            .{ .name = "abi_ir", .module = abi_ir_module },
            .{ .name = "abi_rt", .module = abi_rt_module },
            .{ .name = "abi_jit", .module = abi_jit_module },
            .{ .name = "zvalue", .module = zvalue_module },
            .{ .name = "zobject", .module = zobject_module },
            .{ .name = "zarray", .module = zarray_module },
            .{ .name = "zstring", .module = zstring_module },
        },
    });
    const bytecode_obj = b.addObject(.{
        .name = "bytecode",
        .root_module = bytecode_obj_module,
    });
    const install_bytecode_obj = b.addInstallFileWithDir(bytecode_obj.getEmittedBin(), .{ .custom = "obj" }, "bytecode.o");
    objs_step.dependOn(&install_bytecode_obj.step);

    const zmap_dep = b.dependency("zmap", .{ .target = target, .optimize = optimize });
    const zmap_module = zmap_dep.module("zmap");

    const zset_dep = b.dependency("zset", .{ .target = target, .optimize = optimize });
    const zset_module = zset_dep.module("zset");

    const zerror_dep = b.dependency("zerror", .{ .target = target, .optimize = optimize });
    const zerror_module = zerror_dep.module("zerror");

    const zsymbol_dep = b.dependency("zsymbol", .{ .target = target, .optimize = optimize });
    const zsymbol_module = zsymbol_dep.module("zsymbol");

    const zbigint_dep = b.dependency("zbigint", .{ .target = target, .optimize = optimize });
    const zbigint_module = zbigint_dep.module("zbigint");
    zvalue_module.addImport("zbigint", zbigint_module);

    const zbuffer_dep = b.dependency("zbuffer", .{ .target = target, .optimize = optimize });
    const zbuffer_module = zbuffer_dep.module("zbuffer");

    const ztemporal_dep = b.dependency("ztemporal", .{ .target = target, .optimize = optimize, .intl = temporal_intl });
    const ztemporal_module = ztemporal_dep.module("ztemporal");
    // JSValue payloads and builtins must share the same Temporal types.
    zvalue_module.addImport("ztemporal", ztemporal_module);

    const zurlcode_dep = b.dependency("zurlcode", .{ .target = target, .optimize = optimize });
    const zurlcode_module = zurlcode_dep.module("zurlcode");

    const ztoml_module: ?*std.Build.Module = if (enable_toml)
        if (b.lazyDependency("ztoml", .{ .target = target, .optimize = optimize })) |dep|
            dep.module("ztoml")
        else
            null
    else
        null;

    const zyaml_module: ?*std.Build.Module = if (enable_yaml)
        if (b.lazyDependency("zyaml", .{ .target = target, .optimize = optimize })) |dep|
            dep.module("zyaml")
        else
            null
    else
        null;

    const zargs_module: ?*std.Build.Module = if (enable_args)
        if (b.lazyDependency("zargs", .{ .target = target, .optimize = optimize })) |dep|
            dep.module("zargs")
        else
            null
    else
        null;

    const zvoca_module: ?*std.Build.Module = if (enable_voca)
        if (b.lazyDependency("zvoca", .{ .target = target, .optimize = optimize })) |dep|
            dep.module("z_voca")
        else
            null
    else
        null;

    const zuuid_module: ?*std.Build.Module = if (enable_crypto_uuid)
        if (b.lazyDependency("zuuid", .{ .target = target, .optimize = optimize })) |dep|
            dep.module("zuuid")
        else
            null
    else
        null;

    const need_zcrypto = enable_crypto_random or enable_crypto_hash or enable_crypto_hmac or
        enable_crypto_aead or enable_crypto_password or enable_crypto_base32 or
        enable_crypto_totp or enable_crypto_jws;
    const zcrypto_module: ?*std.Build.Module = if (need_zcrypto)
        if (b.lazyDependency("zcrypto", .{ .target = target, .optimize = optimize })) |dep|
            dep.module("zcrypto")
        else
            null
    else
        null;

    const zinterpreter_module = b.addModule("zinterpreter", .{
        .root_source_file = b.path("src/zinterpreter.zig"),
    });
    zinterpreter_module.addImport("build_options", build_options_module);
    zinterpreter_module.addImport("abi_value", abi_value_module);
    zinterpreter_module.addImport("abi_rt", abi_rt_module);
    zinterpreter_module.addImport("abi_jit", abi_jit_module);
    zinterpreter_module.addImport("abi_fe", abi_fe_module);
    zinterpreter_module.addObject(jit_obj);
    zinterpreter_module.addObject(ast_compiler_obj);
    zinterpreter_module.addObject(bytecode_obj);
    if (ztoml_module) |m| zinterpreter_module.addImport("ztoml", m);
    if (zyaml_module) |m| zinterpreter_module.addImport("zyaml", m);
    if (zargs_module) |m| zinterpreter_module.addImport("zargs", m);
    if (zvoca_module) |m| zinterpreter_module.addImport("zvoca", m);
    if (zuuid_module) |m| zinterpreter_module.addImport("zuuid", m);
    if (zcrypto_module) |m| zinterpreter_module.addImport("zcrypto", m);
    zinterpreter_module.addImport("zvalue", zvalue_module);
    zinterpreter_module.addImport("znumber", znumber_module);
    zinterpreter_module.addImport("zmath", zmath_module);
    if (zjson_module) |m| zinterpreter_module.addImport("zjson", m);
    zinterpreter_module.addImport("zstring", zstring_module);
    zinterpreter_module.addImport("zdate", zdate_module);
    zinterpreter_module.addImport("zregex", zregex_module);
    zinterpreter_module.addImport("zarray", zarray_module);
    zinterpreter_module.addImport("zobject", zobject_module);
    zinterpreter_module.addImport("zmap", zmap_module);
    zinterpreter_module.addImport("zset", zset_module);
    zinterpreter_module.addImport("zerror", zerror_module);
    zinterpreter_module.addImport("zsymbol", zsymbol_module);
    zinterpreter_module.addImport("zbigint", zbigint_module);
    zinterpreter_module.addImport("zbuffer", zbuffer_module);
    zinterpreter_module.addImport("ztemporal", ztemporal_module);
    zinterpreter_module.addImport("zurlcode", zurlcode_module);

    // Expose link-time Temporal ABI modules so downstream consumers (e.g. z-run)
    // can build `libztemporal_builtin.{a,lib,so}` and `libztemporal_stub.{a,lib,so}`
    // against the exact same Interpreter layout while keeping `libzrun-core` Temporal-free.
    const temporal_builtin_mod = b.addModule("temporal_builtin_abi", .{
        .root_source_file = b.path("src/temporal_builtin_abi.zig"),
    });
    temporal_builtin_mod.addImport("build_options", build_options_module);
    temporal_builtin_mod.addImport("abi_value", abi_value_module);
    temporal_builtin_mod.addImport("abi_rt", abi_rt_module);
    temporal_builtin_mod.addImport("abi_jit", abi_jit_module);
    temporal_builtin_mod.addImport("abi_fe", abi_fe_module);
    if (ztoml_module) |m| temporal_builtin_mod.addImport("ztoml", m);
    if (zyaml_module) |m| temporal_builtin_mod.addImport("zyaml", m);
    if (zargs_module) |m| temporal_builtin_mod.addImport("zargs", m);
    if (zvoca_module) |m| temporal_builtin_mod.addImport("zvoca", m);
    if (zuuid_module) |m| temporal_builtin_mod.addImport("zuuid", m);
    if (zcrypto_module) |m| temporal_builtin_mod.addImport("zcrypto", m);
    temporal_builtin_mod.addImport("zvalue", zvalue_module);
    temporal_builtin_mod.addImport("znumber", znumber_module);
    temporal_builtin_mod.addImport("zmath", zmath_module);
    if (zjson_module) |m| temporal_builtin_mod.addImport("zjson", m);
    temporal_builtin_mod.addImport("zstring", zstring_module);
    temporal_builtin_mod.addImport("zdate", zdate_module);
    temporal_builtin_mod.addImport("zregex", zregex_module);
    temporal_builtin_mod.addImport("zarray", zarray_module);
    temporal_builtin_mod.addImport("zobject", zobject_module);
    temporal_builtin_mod.addImport("zmap", zmap_module);
    temporal_builtin_mod.addImport("zset", zset_module);
    temporal_builtin_mod.addImport("zerror", zerror_module);
    temporal_builtin_mod.addImport("zsymbol", zsymbol_module);
    temporal_builtin_mod.addImport("zbigint", zbigint_module);
    temporal_builtin_mod.addImport("zbuffer", zbuffer_module);
    temporal_builtin_mod.addImport("ztemporal", ztemporal_module);
    temporal_builtin_mod.addImport("zurlcode", zurlcode_module);

    _ = b.addModule("temporal_stub_abi", .{
        .root_source_file = b.path("src/temporal_stub_abi.zig"),
    });

    // Expose link-time JSON/YAML/TOML stub ABI modules so downstream consumers
    // (e.g. z-run) can build ~1.2 KB stub libraries when a feature is disabled.
    // The full standalone libraries are built directly by z-json, z-yaml, z-toml.
    _ = b.addModule("json_stub_abi", .{
        .root_source_file = b.path("src/json_stub_abi.zig"),
    });
    _ = b.addModule("yaml_stub_abi", .{
        .root_source_file = b.path("src/yaml_stub_abi.zig"),
    });
    _ = b.addModule("toml_stub_abi", .{
        .root_source_file = b.path("src/toml_stub_abi.zig"),
    });

    const yaml_lib_lp: ?std.Build.LazyPath = if (yaml_external)
        if (yaml_lib_path) |p| .{ .cwd_relative = p } else null
    else
        null;
    const yaml_stub_lib: ?*std.Build.Step.Compile = if (yaml_external and yaml_lib_lp == null)
        b.addLibrary(.{
            .name = "zyaml_stub",
            .linkage = .static,
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/yaml_stub_abi.zig"),
                .target = target,
                .optimize = optimize,
            }),
        })
    else
        null;

    const toml_lib_lp: ?std.Build.LazyPath = if (toml_external)
        if (toml_lib_path) |p| .{ .cwd_relative = p } else null
    else
        null;
    const toml_stub_lib: ?*std.Build.Step.Compile = if (toml_external and toml_lib_lp == null)
        b.addLibrary(.{
            .name = "ztoml_stub",
            .linkage = .static,
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/toml_stub_abi.zig"),
                .target = target,
                .optimize = optimize,
            }),
        })
    else
        null;

    if (regex_sdk_dir != null) {
        var visited: std.AutoHashMapUnmanaged(*std.Build.Module, void) = .empty;
        overrideImportGraph(b.allocator, zinterpreter_module, "zregex", zregex_module, &visited);
        overrideImportGraph(b.allocator, zvalue_module, "zregex", zregex_module, &visited);
        overrideImportGraph(b.allocator, zstring_module, "zregex", zregex_module, &visited);
    }

    const vm_bench = b.addExecutable(.{
        .name = "vm_fib_bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/vm_fib.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    vm_bench.root_module.addImport("zinterpreter", zinterpreter_module);
    if (regex_lib_lp) |lp| vm_bench.root_module.addObjectFile(lp);
    if (yaml_lib_lp) |lp| vm_bench.root_module.addObjectFile(lp);
    if (yaml_stub_lib) |lib| vm_bench.root_module.linkLibrary(lib);
    if (toml_lib_lp) |lp| vm_bench.root_module.addObjectFile(lp);
    if (toml_stub_lib) |lib| vm_bench.root_module.linkLibrary(lib);
    const run_vm_bench = b.addRunArtifact(vm_bench);
    const bench_vm_step = b.step("bench-vm", "Benchmark VM and AST walker on fib");
    bench_vm_step.dependOn(&run_vm_bench.step);

    const mem_bench = b.addExecutable(.{
        .name = "mem_compact_bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/mem_compact_bench.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    mem_bench.root_module.addImport("zinterpreter", zinterpreter_module);
    mem_bench.root_module.addImport("abi_rt", abi_rt_module);
    mem_bench.root_module.addImport("zvalue", zvalue_module);
    if (regex_lib_lp) |lp| mem_bench.root_module.addObjectFile(lp);
    if (yaml_lib_lp) |lp| mem_bench.root_module.addObjectFile(lp);
    if (yaml_stub_lib) |lib| mem_bench.root_module.linkLibrary(lib);
    if (toml_lib_lp) |lp| mem_bench.root_module.addObjectFile(lp);
    if (toml_stub_lib) |lib| mem_bench.root_module.linkLibrary(lib);
    const run_mem_bench = b.addRunArtifact(mem_bench);
    const bench_mem_step = b.step("bench-mem", "Benchmark compact memory engine (100k rows, 200k SSO strings, GC sweep)");
    bench_mem_step.dependOn(&run_mem_bench.step);

    const test_step = b.step("test", "Run all tests (supports -Dfilter=...)");

    // Unified test runner (replaces 59 separate b.addTest binaries).
    const all_tests = b.addTest(.{
        .name = "all_tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/all_tests.zig"),
            .target = target,
            .optimize = optimize,
        }),
        .filters = if (test_filter) |f| &.{f} else &.{},
    });
    all_tests.root_module.addImport("zinterpreter", zinterpreter_module);
    all_tests.root_module.addImport("abi_rt", abi_rt_module);
    all_tests.root_module.addImport("abi_jit", abi_jit_module);
    all_tests.root_module.addImport("build_options", build_options_module);
    if (ztoml_module) |m| all_tests.root_module.addImport("ztoml", m);
    if (zyaml_module) |m| all_tests.root_module.addImport("zyaml", m);
    if (zargs_module) |m| all_tests.root_module.addImport("zargs", m);
    if (zvoca_module) |m| all_tests.root_module.addImport("zvoca", m);
    if (zuuid_module) |m| all_tests.root_module.addImport("zuuid", m);
    if (zcrypto_module) |m| all_tests.root_module.addImport("zcrypto", m);
    all_tests.root_module.addImport("zvalue", zvalue_module);
    all_tests.root_module.addImport("znumber", znumber_module);
    all_tests.root_module.addImport("zmath", zmath_module);
    if (zjson_module) |m| all_tests.root_module.addImport("zjson", m);
    all_tests.root_module.addImport("zstring", zstring_module);
    all_tests.root_module.addImport("zdate", zdate_module);
    all_tests.root_module.addImport("zregex", zregex_module);
    all_tests.root_module.addImport("ztemporal", ztemporal_module);
    if (regex_lib_lp) |lp| all_tests.root_module.addObjectFile(lp);
    if (yaml_lib_lp) |lp| all_tests.root_module.addObjectFile(lp);
    if (yaml_stub_lib) |lib| all_tests.root_module.linkLibrary(lib);
    if (toml_lib_lp) |lp| all_tests.root_module.addObjectFile(lp);
    if (toml_stub_lib) |lib| all_tests.root_module.linkLibrary(lib);

    const run_all_tests = b.addRunArtifact(all_tests);
    test_step.dependOn(&run_all_tests.step);

    const src_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/zinterpreter.zig"),
            .target = target,
            .optimize = optimize,
        }),
        .filters = if (test_filter) |f| &.{f} else &.{},
    });
    src_tests.root_module.addImport("build_options", build_options_module);
    src_tests.root_module.addImport("abi_value", abi_value_module);
    src_tests.root_module.addImport("abi_rt", abi_rt_module);
    src_tests.root_module.addImport("abi_jit", abi_jit_module);
    src_tests.root_module.addImport("abi_fe", abi_fe_module);
    src_tests.root_module.addObject(jit_obj);
    src_tests.root_module.addObject(ast_compiler_obj);
    src_tests.root_module.addObject(bytecode_obj);
    if (ztoml_module) |m| src_tests.root_module.addImport("ztoml", m);
    if (zyaml_module) |m| src_tests.root_module.addImport("zyaml", m);
    if (zargs_module) |m| src_tests.root_module.addImport("zargs", m);
    if (zvoca_module) |m| src_tests.root_module.addImport("zvoca", m);
    if (zuuid_module) |m| src_tests.root_module.addImport("zuuid", m);
    if (zcrypto_module) |m| src_tests.root_module.addImport("zcrypto", m);
    src_tests.root_module.addImport("zvalue", zvalue_module);
    src_tests.root_module.addImport("znumber", znumber_module);
    src_tests.root_module.addImport("zmath", zmath_module);
    if (zjson_module) |m| src_tests.root_module.addImport("zjson", m);
    src_tests.root_module.addImport("zstring", zstring_module);
    src_tests.root_module.addImport("zdate", zdate_module);
    src_tests.root_module.addImport("zregex", zregex_module);
    src_tests.root_module.addImport("zarray", zarray_module);
    src_tests.root_module.addImport("zobject", zobject_module);
    src_tests.root_module.addImport("zmap", zmap_module);
    src_tests.root_module.addImport("zset", zset_module);
    src_tests.root_module.addImport("zerror", zerror_module);
    src_tests.root_module.addImport("zsymbol", zsymbol_module);
    src_tests.root_module.addImport("zbigint", zbigint_module);
    src_tests.root_module.addImport("zbuffer", zbuffer_module);
    src_tests.root_module.addImport("ztemporal", ztemporal_module);
    src_tests.root_module.addImport("zurlcode", zurlcode_module);
    if (regex_lib_lp) |lp| src_tests.root_module.addObjectFile(lp);
    if (yaml_lib_lp) |lp| src_tests.root_module.addObjectFile(lp);
    if (yaml_stub_lib) |lib| src_tests.root_module.linkLibrary(lib);
    if (toml_lib_lp) |lp| src_tests.root_module.addObjectFile(lp);
    if (toml_stub_lib) |lib| src_tests.root_module.linkLibrary(lib);
    const run_src_tests = b.addRunArtifact(src_tests);
    test_step.dependOn(&run_src_tests.step);

    const test_src_step = b.step("test-src", "Run unit tests in src/ (supports -Dfilter=...)");
    test_src_step.dependOn(&run_src_tests.step);

    const test_jit_step = b.step("test-jit", "Run standalone unit tests for src/jit/ (incl. code_memory.zig)");
    const jit_tests = b.addTest(.{
        .name = "test_jit",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/jit/root.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "abi_value", .module = abi_value_module },
                .{ .name = "abi_jit", .module = abi_jit_module },
            },
        }),
        .filters = if (test_filter) |f| &.{f} else &.{},
    });
    const run_jit_tests = b.addRunArtifact(jit_tests);
    test_jit_step.dependOn(&run_jit_tests.step);
    test_step.dependOn(&run_jit_tests.step);

    const test_ast_compiler_step = b.step("test-ast-compiler", "Run standalone unit tests for src/ast_compiler/");
    const ast_compiler_tests = b.addTest(.{
        .name = "test_ast_compiler",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/ast_compiler/root.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "abi_value", .module = abi_value_module },
                .{ .name = "abi_ir", .module = abi_ir_module },
                .{ .name = "abi_fe", .module = abi_fe_module },
                .{ .name = "zparser", .module = zparser_module },
                .{ .name = "zstatements", .module = zstatements_module },
                .{ .name = "zfunctions", .module = zfunctions_module },
            },
        }),
        .filters = if (test_filter) |f| &.{f} else &.{},
    });
    const run_ast_compiler_tests = b.addRunArtifact(ast_compiler_tests);
    test_ast_compiler_step.dependOn(&run_ast_compiler_tests.step);
    test_step.dependOn(&run_ast_compiler_tests.step);

    const test_bytecode_step = b.step("test-bytecode", "Run standalone unit tests for src/bytecode/");
    const bytecode_tests = b.addTest(.{
        .name = "test_bytecode",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bytecode/root.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "abi_value", .module = abi_value_module },
                .{ .name = "abi_ir", .module = abi_ir_module },
                .{ .name = "abi_rt", .module = abi_rt_module },
                .{ .name = "abi_jit", .module = abi_jit_module },
                .{ .name = "zvalue", .module = zvalue_module },
                .{ .name = "zobject", .module = zobject_module },
                .{ .name = "zarray", .module = zarray_module },
                .{ .name = "zstring", .module = zstring_module },
            },
        }),
        .filters = if (test_filter) |f| &.{f} else &.{},
    });
    bytecode_tests.root_module.addObject(jit_obj);
    const run_bytecode_tests = b.addRunArtifact(bytecode_tests);
    test_bytecode_step.dependOn(&run_bytecode_tests.step);
    test_step.dependOn(&run_bytecode_tests.step);

    const test_abi_step = b.step("test-abi", "Compile and validate the isolated ABI modules (abi_value, abi_rt, abi_ir, abi_jit, abi_fe)");
    const abi_test_specs = [_]struct { name: []const u8, mod: *std.Build.Module }{
        .{ .name = "abi_value", .mod = abi_value_module },
        .{ .name = "abi_rt", .mod = abi_rt_module },
        .{ .name = "abi_ir", .mod = abi_ir_module },
        .{ .name = "abi_jit", .mod = abi_jit_module },
        .{ .name = "abi_fe", .mod = abi_fe_module },
    };
    for (abi_test_specs) |spec| {
        const abi_test = b.addTest(.{
            .name = b.fmt("test_{s}", .{spec.name}),
            .root_module = spec.mod,
        });
        test_abi_step.dependOn(&b.addRunArtifact(abi_test).step);
    }

    const check_step = b.step("check", "Compile jit.o, ast_compiler.o, bytecode.o, and src unit tests without executing");
    check_step.dependOn(&jit_obj.step);
    check_step.dependOn(&ast_compiler_obj.step);
    check_step.dependOn(&bytecode_obj.step);
    const install_src_tests = b.addInstallBinFile(src_tests.getEmittedBin(), "src_tests");
    check_step.dependOn(&install_src_tests.step);

    b.default_step = test_step;
}
