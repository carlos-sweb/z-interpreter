//! Module loading (`import`/`export`): host-provided `ModuleLoader`
//! wiring, the module cache (`ModuleRecord`), and the load/link/evaluate
//! pipeline. No interleaving -- this was already a single self-contained
//! "===== Modules (import/export) =====" section. Every method here is
//! `pub` (batch 1's lesson: `self.foo()` always resolves through
//! whichever file declares the `Interpreter` struct's alias, regardless
//! of where the calling method's body lives -- true even for calls
//! between two methods that moved here together, e.g. `runModule`
//! calling `loadModule`). `runEventLoop`/`hoistLexical`/`hoistVarScope`
//! (still in `interpreter.zig`, not yet extracted) were made `pub`
//! there for this file's sake; `evalStatement`/`evalExpression` were
//! already `pub`. `ModuleRecord` made `pub` in `interpreter.zig` too.
//! z-interpreter-refactor.md, Step 5 Phase C batch 2.

const std = @import("std");
const Allocator = std.mem.Allocator;
const zparser = @import("zparser");
const zstatements = @import("zstatements");
const zfunctions = @import("zfunctions");
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;

const interpreter_mod = @import("interpreter.zig");
const Interpreter = interpreter_mod.Interpreter;
const Environment = interpreter_mod.Environment;
const Completion = interpreter_mod.Completion;
const ModuleLoader = interpreter_mod.ModuleLoader;
const ModuleRecord = interpreter_mod.ModuleRecord;
const LoadedModule = interpreter_mod.LoadedModule;
const builtins = @import("builtins.zig");

// ===== Modules (import/export) =====

pub fn setModuleLoader(self: *Interpreter, loader: ModuleLoader) void {
    self.module_loader = loader;
}

/// Loads and evaluates a module graph from its entry specifier, then
/// drains the event loop (async-heavy modules behave like run()).
/// The loader must be set first.
pub fn runModule(self: *Interpreter, specifier: []const u8) anyerror!JSValue {
    self.pending_exception = null;
    self.strict_mode = true;
    self.stack_limit = @frameAddress() -| Interpreter.main_stack_budget;
    if (!self.globals_ready) {
        try builtins.setupGlobals(self);
        self.globals_ready = true;
    }
    if (self.script_env == null) self.script_env = try self.gcChildEnv(self.global_env);
    _ = self.loadModule(specifier, null) catch |err0| {
        const err = self.throwIfGap(err0);
        if (err != error.JsThrow) return err;
        return error.UncaughtException;
    };
    self.runEventLoop() catch |err0| {
        const err = self.throwIfGap(err0);
        if (err != error.JsThrow) return err;
        return error.UncaughtException;
    };
    return JSValue.UNDEFINED;
}

/// Resolve + parse + evaluate one module, once (cache by resolved
/// path). Cycles are the documented narrowing: bindings snapshot at
/// the end of a module's evaluation instead of staying live, so a
/// dependency cycle can't be linked -- catchable error instead.
pub fn loadModule(self: *Interpreter, specifier: []const u8, referrer: ?[]const u8) anyerror!*ModuleRecord {
    // AST nodes stay on the arena; the module record/env/exports and
    // everything else this function creates are GC-tracked.
    const ast_arena = self.arena_state.allocator();
    const gc = self.gc_allocator;
    const loader = self.module_loader orelse
        return self.throwError(.syntax_error, "Cannot use import statement outside a module", .{});
    const loaded = (try loader.load(loader.ctx, ast_arena, specifier, referrer)) orelse
        return self.throwError(.generic, "Cannot find module '{s}' imported from {s}", .{ specifier, referrer orelse "<entry>" });
    const cache_key = if (self.current_realm != null and self.current_realm != self.root_realm)
        try std.fmt.allocPrint(ast_arena, "{x}\x00{s}", .{ @intFromPtr(self.current_realm.?), loaded.path })
    else
        loaded.path;
    if (self.modules.get(cache_key)) |rec| {
        if (rec.state == .loading) {
            return self.throwError(.generic, "Circular dependency detected: '{s}' (live bindings are not supported)", .{loaded.path});
        }
        return rec;
    }
    const rec = try gc.create(ModuleRecord);
    rec.* = .{ .path = loaded.path, .exports = try self.gcNewObject(), .state = .loading };
    try self.modules.put(gc, cache_key, rec);
    errdefer if (rec.state == .loading) {
        _ = self.modules.remove(cache_key);
        rec.exports.deinit();
        gc.destroy(rec);
    };
    if (referrer == null and self.entry_module_path == null) {
        self.entry_module_path = loaded.path;
    }
    const prev_mod_path = self.current_module_path;
    self.current_module_path = rec.path;
    defer self.current_module_path = prev_mod_path;

    const parsed = try @import("interpreter_class.zig").parseProgramWithAsi(ast_arena, loaded.source, self.stack_limit, null);
    const program = parsed.program;
    var has_module_syntax = false;
    for (program) |stmt| {
        if (stmt.data == .import_decl or stmt.data == .export_decl) {
            has_module_syntax = true;
            break;
        }
    }
    const is_strict = referrer != null or has_module_syntax or @import("bytecode/codeblock.zig").hasUseStrict(program);
    const prev_strict = self.strict_mode;
    self.strict_mode = true;
    defer self.strict_mode = prev_strict;
    try interpreter_mod.normalizePrivateInProgramMode(ast_arena, parsed.source, program, is_strict);
    const module_env = try self.gcChildEnv(self.global_env);
    if (referrer == null and self.global_var_env == null) {
        self.global_var_env = module_env;
        if (!has_module_syntax) {
            if (self.global_object) |go| module_env.this_value = go.retain();
        }
    }

    // Import pre-pass: dependencies evaluate first (DFS), then their
    // exports bind here -- snapshots, taken after the dep finished.
    for (program) |stmt| {
        if (stmt.data != .import_decl) continue;
        const imp = stmt.data.import_decl;
        const dep = try self.loadModule(imp.source, rec.path);
        // immutable-bindings.md: every import binding is immutable in
        // the importing module's scope (confirmed against real Node
        // ESM: `import {x} from './dep.mjs'; x = 5;` is a runtime
        // TypeError there too, not a static SyntaxError).
        if (imp.namespace_local) |ns| {
            try module_env.define(gc, ns, dep.exports.retain());
            try module_env.markConst(gc, ns);
        }
        if (imp.default_local) |dl| {
            const v = dep.exports.asObject().value.get("default") orelse
                return self.throwError(.syntax_error, "The requested module '{s}' does not provide an export named 'default'", .{imp.source});
            try module_env.define(gc, dl, v.retain());
            try module_env.markConst(gc, dl);
        }
        for (imp.named) |spec| {
            const v = dep.exports.asObject().value.get(spec.imported) orelse
                return self.throwError(.syntax_error, "The requested module '{s}' does not provide an export named '{s}'", .{ imp.source, spec.imported });
            try module_env.define(gc, spec.local, v.retain());
            try module_env.markConst(gc, spec.local);
        }
    }

    const prev_source = self.current_source;
    self.current_source = loaded.source;
    defer self.current_source = prev_source;
    try self.evalModuleBody(module_env, program, rec);
    rec.state = .evaluated;
    return rec;
}

/// The module-flavored evalBody: same hoisting (the pre-passes see
/// through `export` wrappers), plus export handling. Exported values
/// are collected AFTER the body runs -- `export { x }` before the
/// declaration works, and an `export let` mutated during evaluation
/// exports its final value.
pub fn evalModuleBody(self: *Interpreter, env: *Environment, stmts: []const *zstatements.Statement, rec: *ModuleRecord) anyerror!void {
    const arena = self.gc_allocator;
    if (self.global_var_env == env) {
        try @import("interpreter_runtime.zig").globalValidateScriptDecls(self, env, stmts);
    }
    try self.hoistVarScope(env, stmts);
    try self.hoistLexical(env, stmts);

    var decl_names: std.ArrayList([]const u8) = .empty;
    defer decl_names.deinit(arena);
    var local_specs: std.ArrayList(zstatements.ExportSpecifier) = .empty;
    defer local_specs.deinit(arena);

    for (stmts) |stmt| {
        switch (stmt.data) {
            .import_decl => {}, // bound by the pre-pass
            .export_decl => |e| switch (e) {
                .declaration => |inner| {
                    _ = try self.evalStatement(env, inner);
                    try self.collectDeclaredNames(inner, &decl_names);
                },
                .default => |expr| {
                    // `v` is owned (evalExpression's contract since
                    // Etapa 1): it moves into the export.
                    if (@import("interpreter_class.zig").isAnonClassNode(expr)) {
                        self.pending_class_name = "default";
                    }
                    defer self.pending_class_name = null;
                    const v = try self.evalExpression(env, expr);
                    try self.maybeNameAnonymousValue(expr, v, "default");
                    try rec.exports.objectSet("default", v);
                },
                .named => |n| {
                    if (n.source) |src| {
                        const dep = try self.loadModule(src, rec.path);
                        for (n.specifiers) |spec| {
                            const v = dep.exports.asObject().value.get(spec.local) orelse
                                return self.throwError(.syntax_error, "The requested module '{s}' does not provide an export named '{s}'", .{ src, spec.local });
                            try rec.exports.objectSet(spec.exported, v.retain());
                        }
                    } else {
                        for (n.specifiers) |spec| try local_specs.append(arena, spec);
                    }
                },
                .all => |a| {
                    // `export *` re-exports everything EXCEPT default
                    // (the real rule).
                    const dep = try self.loadModule(a.source, rec.path);
                    const keys = try dep.exports.asObject().value.keys(arena);
                    defer arena.free(keys);
                    for (keys) |k| {
                        if (std.mem.eql(u8, k, "default")) continue;
                        try rec.exports.objectSet(k, dep.exports.asObject().value.get(k).?.retain());
                    }
                },
            },
            else => _ = try self.evalStatement(env, stmt),
        }
    }

    for (decl_names.items) |name| {
        const v = env.get(name) orelse continue;
        try rec.exports.objectSet(name, v.retain());
    }
    for (local_specs.items) |spec| {
        const v = env.get(spec.local) orelse
            return self.throwError(.syntax_error, "Export '{s}' is not defined in module", .{spec.local});
        try rec.exports.objectSet(spec.exported, v.retain());
    }
}

/// Every name an exported declaration binds: declarator patterns
/// (destructuring included), function and class names.
pub fn collectDeclaredNames(self: *Interpreter, stmt: *zstatements.Statement, list: *std.ArrayList([]const u8)) anyerror!void {
    const arena = self.gc_allocator;
    switch (stmt.data) {
        .variable => |v| for (v.declarators) |d| try self.collectPatternNames(d.pattern, list),
        .function_declaration => |ptr| {
            try list.append(arena, zfunctions.asFunctionNode(ptr).kind.function_decl.name);
        },
        .class_declaration => |ptr| {
            try list.append(arena, zfunctions.asClassNode(ptr).name.?);
        },
        else => {},
    }
}

pub fn collectPatternNames(self: *Interpreter, pattern: *const zstatements.BindingPattern, list: *std.ArrayList([]const u8)) anyerror!void {
    const arena = self.gc_allocator;
    switch (pattern.*) {
        .identifier => |id| try list.append(arena, id.name),
        .array => |arr| {
            for (arr.elements) |maybe_el| {
                if (maybe_el) |el| try self.collectPatternNames(el.pattern, list);
            }
            if (arr.rest) |r| try self.collectPatternNames(r, list);
        },
        .object => |obj| {
            for (obj.properties) |p| try self.collectPatternNames(p.value, list);
            if (obj.rest) |r| try list.append(arena, r.name);
        },
    }
}
