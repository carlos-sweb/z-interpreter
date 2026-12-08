//! ES Modules (ECMA-262 16.2): 3-phase Load Graph -> Link (live bindings,
//! export resolution, ambiguous star-export detection, hoisted functions, TDZ)
//! -> Evaluate (DFS post-order), plus `import.meta`, `runModuleStrict` (`--module`),
//! and `runScriptFile` (`--script`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const zparser = @import("zparser");
const zstatements = @import("zstatements");
const zfunctions = @import("zfunctions");
const zjson = @import("zjson");
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;

const interpreter_mod = @import("interpreter.zig");
const Interpreter = interpreter_mod.Interpreter;
const Environment = interpreter_mod.Environment;
const Completion = interpreter_mod.Completion;
const ModuleLoader = interpreter_mod.ModuleLoader;
const ModuleRecord = interpreter_mod.ModuleRecord;
const ExportTarget = interpreter_mod.ExportTarget;
const LoadedModule = interpreter_mod.LoadedModule;
const builtins = @import("builtins.zig");
const module_namespace = @import("module_namespace.zig");
const interpreter_stmt = @import("interpreter_stmt.zig");

pub fn setModuleLoader(self: *Interpreter, loader: ModuleLoader) void {
    self.module_loader = loader;
}

/// Evaluates `import.meta` (ECMA-262 13.3.12.1) by resolving the lexically
/// enclosing `ModuleRecord` via `env.resolveModuleRecord()`.
pub fn evalImportMeta(self: *Interpreter, env: *const Environment) anyerror!JSValue {
    const mr_ptr = env.resolveModuleRecord() orelse {
        return self.throwError(.syntax_error, "Cannot use 'import.meta' outside a module", .{});
    };
    const rec: *ModuleRecord = @ptrCast(@alignCast(mr_ptr));
    return module_namespace.getImportMeta(self, rec);
}

/// Reads a live exported value from a linked/evaluated `ModuleRecord`
/// (used by `ShadowRealm.prototype.importValue`).
pub fn getModuleExport(self: *Interpreter, rec: *ModuleRecord, export_name: []const u8) anyerror!?JSValue {
    return module_namespace.getExportValue(self, rec, export_name);
}

fn isJsObject(v: JSValue) bool {
    return !(v.isUndefined() or v.isNull() or v.isBool() or v.isNumber() or v.isString() or v.isSymbol() or v.isBigInt());
}

fn rejectPromiseWithCurrentError(self: *Interpreter, promise: JSValue, err0: anyerror) anyerror!JSValue {
    const err = self.throwIfGap(err0);
    if (err == error.JsThrow) {
        const ex = self.pending_exception orelse JSValue.UNDEFINED;
        self.pending_exception = null;
        defer ex.deinit();
        try self.rejectPromiseValue(promise, ex);
        return promise;
    }
    return err;
}

const ImportAttrType = enum { js, json, text };

const DynamicImportCtx = struct {
    interp: *Interpreter,
    realm: ?*interpreter_mod.Realm,
    specifier: []const u8,
    referrer: ?[]const u8,
    attr_type: ImportAttrType,
};

/// Evaluates `import(specifier[, options])` (ECMA-262 13.3.10.1 EvaluateImportCall).
pub fn evalImportCall(self: *Interpreter, env: *Environment, ic: anytype) anyerror!JSValue {
    // Step 1: GetActiveScriptOrModule() — prefer lexical ModuleRecord so
    // closures defined in module A invoked from module B resolve against A.
    const referrer: ?[]const u8 = blk: {
        if (env.resolveModuleRecord()) |mr_ptr| {
            const rec: *ModuleRecord = @ptrCast(@alignCast(mr_ptr));
            break :blk rec.path;
        }
        break :blk self.current_module_path orelse self.entry_module_path;
    };

    // Steps 2-5: Evaluate specifier & optional options synchronously.
    // Abrupt completions here propagate synchronously, NOT as a rejected Promise.
    const spec_val = try self.evalExpression(env, ic.specifier);
    defer spec_val.deinit();
    const opts_val: JSValue = if (ic.options) |opt_node|
        try self.evalExpression(env, opt_node)
    else
        JSValue.UNDEFINED;
    defer opts_val.deinit();

    // Step 6: NewPromiseCapability(%Promise%).
    const gc = self.gc_allocator;
    const promise = try self.gcNewPromise();
    errdefer promise.deinit();

    // Step 7: ToString(specifier) under IfAbruptRejectPromise.
    const spec_str = self.toDisplayStringJS(gc, spec_val) catch |err0| {
        return rejectPromiseWithCurrentError(self, promise, err0);
    };
    defer gc.free(spec_str);

    // Steps 8-10: Import attributes validation (ECMA-262 13.3.10.1.1).
    var attr_type: ImportAttrType = .js;
    var unsupported_attr = false;
    if (!opts_val.isUndefined()) {
        if (!isJsObject(opts_val)) {
            const err_obj = try self.gcNewError(.type_error, "Import call options must be an object");
            defer err_obj.deinit();
            try self.rejectPromiseValue(promise, err_obj);
            return promise;
        }
        const with_val = self.getProperty(opts_val, "with") catch |err0| {
            return rejectPromiseWithCurrentError(self, promise, err0);
        };
        defer with_val.deinit();
        if (!with_val.isUndefined()) {
            if (!isJsObject(with_val)) {
                const err_obj = try self.gcNewError(.type_error, "Import attributes 'with' must be an object");
                defer err_obj.deinit();
                try self.rejectPromiseValue(promise, err_obj);
                return promise;
            }
            const keys = builtins.ownEnumerableKeys(self, gc, with_val) catch |err0| {
                return rejectPromiseWithCurrentError(self, promise, err0);
            };
            defer builtins.freeOwnedKeys(gc, keys);
            for (keys) |k| {
                if (Interpreter.isSymbolKey(k)) continue;
                const v = self.getProperty(with_val, k) catch |err0| {
                    return rejectPromiseWithCurrentError(self, promise, err0);
                };
                defer v.deinit();
                if (!v.isString()) {
                    const err_obj = try self.gcNewError(.type_error, "Import attribute value must be a string");
                    defer err_obj.deinit();
                    try self.rejectPromiseValue(promise, err_obj);
                    return promise;
                }
                const vs = v.asString().value.data;
                if (std.mem.eql(u8, k, "type")) {
                    if (std.mem.eql(u8, vs, "json")) {
                        attr_type = .json;
                    } else if (std.mem.eql(u8, vs, "text")) {
                        attr_type = .text;
                    } else {
                        unsupported_attr = true;
                    }
                } else {
                    unsupported_attr = true;
                }
            }
        }
    }
    if (unsupported_attr) {
        const err_obj = try self.gcNewError(.type_error, "Unsupported import attribute");
        defer err_obj.deinit();
        try self.rejectPromiseValue(promise, err_obj);
        return promise;
    }

    // Step 11: HostLoadImportedModule — schedule ContinueDynamicImport as a microtask.
    const ast_arena = self.arena_state.allocator();
    const ctx = try ast_arena.create(DynamicImportCtx);
    ctx.* = .{
        .interp = self,
        .realm = self.current_realm,
        .specifier = try ast_arena.dupe(u8, spec_str),
        .referrer = if (referrer) |r| try ast_arena.dupe(u8, r) else null,
        .attr_type = attr_type,
    };
    const handler = try self.gcNewFunction(.{ .ctx = ctx, .name = "", .call = dynamicImportJob });
    try self.pending_jobs.append(gc, .{
        .handler = handler,
        .argument = JSValue.UNDEFINED,
        .rejected = false,
        .derived = promise.retain(),
    });
    return promise;
}

fn dynamicImportJob(ctx_ptr: *anyopaque, _: Allocator, _: JSValue, _: []const JSValue) anyerror!JSValue {
    const ctx: *DynamicImportCtx = @ptrCast(@alignCast(ctx_ptr));
    const self = ctx.interp;
    const prev_realm = if (ctx.realm) |r| self.switchRealm(r) else null;
    defer if (prev_realm) |pr| {
        _ = self.switchRealm(pr);
    };
    const rec = switch (ctx.attr_type) {
        .json => try loadSyntheticDataModule(self, ctx.specifier, ctx.referrer, .json),
        .text => try loadSyntheticDataModule(self, ctx.specifier, ctx.referrer, .text),
        .js => try loadModuleForDynamicImport(self, ctx.specifier, ctx.referrer),
    };
    return module_namespace.getOrCreate(self, rec);
}

fn loadSyntheticDataModule(self: *Interpreter, specifier: []const u8, referrer: ?[]const u8, kind: ImportAttrType) anyerror!*ModuleRecord {
    const ast_arena = self.arena_state.allocator();
    const gc = self.gc_allocator;
    const loader = self.module_loader orelse
        return self.throwError(.type_error, "Module loader is not configured", .{});
    const loaded = (try loader.load(loader.ctx, ast_arena, specifier, referrer)) orelse
        return self.throwError(.generic, "Cannot find module '{s}' imported from {s}", .{ specifier, referrer orelse "<entry>" });

    const base_key = try moduleCacheKey(self, ast_arena, loaded.path);
    const suffix = if (kind == .json) "json" else "text";
    const cache_key = try std.fmt.allocPrint(ast_arena, "{s}\x00{s}", .{ base_key, suffix });
    if (self.modules.get(cache_key)) |existing| {
        return existing;
    }

    const default_val: JSValue = if (kind == .json) blk: {
        const parsed = zjson.parse(gc, loaded.source) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return self.throwError(.syntax_error, "Unexpected token in JSON module '{s}'", .{specifier}),
        };
        try self.gcAdoptTree(parsed);
        break :blk parsed;
    } else try self.gcNewString(loaded.source);

    const rec = try gc.create(ModuleRecord);
    rec.* = .{
        .path = loaded.path,
        .source = loaded.source,
        .is_module = true,
        .state = .evaluated,
    };
    const parent_env = self.global_var_env orelse self.script_env orelse self.global_env;
    const env = try self.gcChildEnv(parent_env);
    env.this_value = JSValue.UNDEFINED;
    env.module_record = rec;
    try env.define(gc, "default", default_val);
    rec.env = env;
    try rec.exports_map.put(gc, "default", .{ .binding = .{ .module = rec, .local_name = "default" } });
    const names = try gc.alloc([]const u8, 1);
    names[0] = "default";
    rec.ordered_export_names = names;
    try self.modules.put(gc, cache_key, rec);
    return rec;
}

fn purgeUnlinkedModules(self: *Interpreter) void {
    const gc = self.gc_allocator;
    var keys_to_remove: std.ArrayListUnmanaged([]const u8) = .empty;
    defer keys_to_remove.deinit(gc);
    var it = self.modules.iterator();
    while (it.next()) |entry| {
        const st = entry.value_ptr.*.state;
        if (st == .parsed or st == .linking) {
            keys_to_remove.append(gc, entry.key_ptr.*) catch break;
        }
    }
    for (keys_to_remove.items) |k| {
        if (self.modules.fetchRemove(k)) |kv| {
            kv.value.deinitStorage(gc);
            gc.destroy(kv.value);
        }
    }
}

fn loadModuleForDynamicImport(self: *Interpreter, specifier: []const u8, referrer: ?[]const u8) anyerror!*ModuleRecord {
    const prev_strict = self.strict_mode;
    defer self.strict_mode = prev_strict;

    const root = parseModuleGraph(self, specifier, referrer, true) catch |err0| {
        purgeUnlinkedModules(self);
        const err = self.throwIfGap(err0);
        if (err == error.JsThrow or err == error.OutOfMemory) return err;
        return self.throwError(.syntax_error, "{s}", .{@errorName(err)});
    };
    linkModuleGraph(self, root) catch |err0| {
        purgeUnlinkedModules(self);
        const err = self.throwIfGap(err0);
        if (err == error.JsThrow or err == error.OutOfMemory) return err;
        return self.throwError(.syntax_error, "{s}", .{@errorName(err)});
    };
    try evalModuleGraph(self, root);
    return root;
}

/// Shared script body executor for `--preload` and `--script`: runs the
/// top-level statement list directly via `evalBody` (matching `evalLegacyScriptModule`
/// while leaving `use_bytecode_vm` intact so nested functions & JIT keep running),
/// validates strict-mode early errors according to the script's own `"use strict"`
/// directive, and then runs in strict runtime mode (`strict_mode = true`).
fn runScriptBody(self: *Interpreter, path_opt: ?[]const u8, source: []const u8) anyerror!JSValue {
    self.pending_exception = null;
    self.stack_limit = @frameAddress() -| Interpreter.main_stack_budget;
    if (!self.globals_ready) {
        try builtins.setupGlobals(self);
        self.globals_ready = true;
    }
    if (self.script_env == null) {
        self.script_env = try self.gcChildEnv(self.global_env);
        if (self.global_object) |go| self.script_env.?.this_value = go.retain();
    }
    if (self.global_var_env == null) self.global_var_env = self.script_env;

    const ast_arena = self.arena_state.allocator();
    const prev_source = self.current_source;
    const prev_mod_path = self.current_module_path;
    defer {
        self.current_source = prev_source;
        self.current_module_path = prev_mod_path;
    }

    if (path_opt) |path| {
        const resolved = try std.fs.path.resolve(ast_arena, &.{path});
        self.entry_module_path = resolved;
        self.current_module_path = resolved;
    }

    const parsed = try @import("interpreter_class.zig").parseProgramWithOptions(
        ast_arena,
        source,
        self.stack_limit,
        null,
        false,
    );
    self.current_source = parsed.source;
    const program = parsed.program;
    const is_strict = @import("bytecode/codeblock.zig").hasUseStrict(program);
    interpreter_mod.normalizePrivateInProgramMode(ast_arena, parsed.source, program, is_strict) catch |err| switch (err) {
        error.InvalidOctalLiteral => {
            _ = self.throwError(.syntax_error, "Octal literals are not allowed in strict mode", .{}) catch {};
            return error.UncaughtException;
        },
        error.InvalidStrictAssignment => {
            _ = self.throwError(.syntax_error, "Unexpected eval or arguments in strict mode", .{}) catch {};
            return error.UncaughtException;
        },
        else => return err,
    };

    self.strict_mode = true;
    @import("interpreter_runtime.zig").globalValidateScriptDecls(self, self.script_env.?, program) catch |err0| {
        const err = self.throwIfGap(err0);
        if (err != error.JsThrow) return err;
        return error.UncaughtException;
    };
    const c = self.evalBody(self.script_env.?, program) catch |err0| {
        const err = self.throwIfGap(err0);
        if (err != error.JsThrow) return err;
        return error.UncaughtException;
    };
    self.runEventLoop() catch |err0| {
        const err = self.throwIfGap(err0);
        if (err != error.JsThrow) return err;
        return error.UncaughtException;
    };
    return c.value;
}

/// Runs a preload script (e.g. test harness) on the Realm's `script_env`
/// (`global_var_env`) without overwriting `entry_module_path`.
pub fn runPreload(self: *Interpreter, source: []const u8) anyerror!JSValue {
    return runScriptBody(self, null, source);
}

/// Runs a script file from disk (preserving raw bytes and recording
/// `entry_module_path` so relative dynamic imports / ShadowRealm.importValue
/// resolve against the script's real directory).
pub fn runScriptFile(self: *Interpreter, path: []const u8, source: []const u8) anyerror!JSValue {
    return runScriptBody(self, path, source);
}

/// Backward-compatible entry point (`z-run foo.js` without `--module` / `--script`):
/// auto-detects whether the entry file contains module syntax.
pub fn runModule(self: *Interpreter, specifier: []const u8) anyerror!JSValue {
    return runModuleImpl(self, specifier, false);
}

/// Forced ES Module entry point (`z-run --module foo.js`): always parses and
/// evaluates the entry file with the Module goal symbol (`this === undefined`,
/// module-scoped lexical env, `import.meta` allowed, top-level `using` allowed).
pub fn runModuleStrict(self: *Interpreter, specifier: []const u8) anyerror!JSValue {
    return runModuleImpl(self, specifier, true);
}

fn runModuleImpl(self: *Interpreter, specifier: []const u8, force_module: bool) anyerror!JSValue {
    self.pending_exception = null;
    self.strict_mode = true;
    self.stack_limit = @frameAddress() -| Interpreter.main_stack_budget;
    if (!self.globals_ready) {
        try builtins.setupGlobals(self);
        self.globals_ready = true;
    }
    if (self.script_env == null) self.script_env = try self.gcChildEnv(self.global_env);
    _ = loadModuleImpl(self, specifier, null, force_module) catch |err0| {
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

/// Loads, links, and evaluates a module graph rooted at `specifier`.
pub fn loadModule(self: *Interpreter, specifier: []const u8, referrer: ?[]const u8) anyerror!*ModuleRecord {
    return loadModuleImpl(self, specifier, referrer, true);
}

fn loadModuleImpl(self: *Interpreter, specifier: []const u8, referrer: ?[]const u8, force_module: bool) anyerror!*ModuleRecord {
    const prev_strict = self.strict_mode;
    defer self.strict_mode = prev_strict;
    const root = parseModuleGraph(self, specifier, referrer, force_module) catch |err| {
        purgeUnlinkedModules(self);
        return err;
    };
    if (!root.is_module) {
        // Legacy non-module script entry via plain `z-run foo.js`.
        if (root.state != .evaluated) {
            try evalLegacyScriptModule(self, root);
        }
        return root;
    }
    linkModuleGraph(self, root) catch |err| {
        purgeUnlinkedModules(self);
        return err;
    };
    try evalModuleGraph(self, root);
    return root;
}

fn moduleCacheKey(self: *Interpreter, ast_arena: Allocator, path: []const u8) ![]const u8 {
    if (self.current_realm != null and self.current_realm != self.root_realm) {
        return std.fmt.allocPrint(ast_arena, "{x}\x00{s}", .{ @intFromPtr(self.current_realm.?), path });
    }
    return path;
}

/// Phase 1: recursively load and parse the module graph without evaluating.
/// Cycles terminate immediately via `self.modules`.
fn parseModuleGraph(self: *Interpreter, specifier: []const u8, referrer: ?[]const u8, force_module: bool) anyerror!*ModuleRecord {
    const ast_arena = self.arena_state.allocator();
    const gc = self.gc_allocator;
    const loader = self.module_loader orelse
        return self.throwError(.syntax_error, "Cannot use import statement outside a module", .{});
    const loaded = (try loader.load(loader.ctx, ast_arena, specifier, referrer)) orelse
        return self.throwError(.generic, "Cannot find module '{s}' imported from {s}", .{ specifier, referrer orelse "<entry>" });

    const cache_key = try moduleCacheKey(self, ast_arena, loaded.path);
    if (self.modules.get(cache_key)) |existing| {
        return existing;
    }

    const parse_as_module = force_module or referrer != null;
    const parsed = try @import("interpreter_class.zig").parseProgramWithOptions(
        ast_arena,
        loaded.source,
        self.stack_limit,
        null,
        parse_as_module,
    );
    const program = parsed.program;
    var has_module_syntax = false;
    for (program) |stmt| {
        if (stmt.data == .import_decl or stmt.data == .export_decl) {
            has_module_syntax = true;
            break;
        }
    }
    const is_module = parse_as_module or has_module_syntax;
    const is_strict = is_module or @import("bytecode/codeblock.zig").hasUseStrict(program);
    try interpreter_mod.normalizePrivateInProgramMode(ast_arena, parsed.source, program, is_strict);
    if (is_module) {
        var declared_privates: std.StringHashMapUnmanaged(void) = .empty;
        defer declared_privates.deinit(ast_arena);
        for (program) |stmt| {
            if (!try @import("interpreter_class.zig").validatePrivateInStatement(ast_arena, stmt, &declared_privates)) {
                return self.throwError(.syntax_error, "Private field must be declared in an enclosing class", .{});
            }
        }
        try validateModuleDeclCollisions(self, program);
    }

    const rec = try gc.create(ModuleRecord);
    rec.* = .{
        .path = loaded.path,
        .source = parsed.source,
        .stmts = program,
        .is_module = is_module,
        .state = .parsed,
    };
    try self.modules.put(gc, cache_key, rec);
    if (referrer == null) {
        self.entry_module_path = loaded.path;
    }

    if (!is_module) return rec;

    // Collect static module requests in source order and parse dependencies.
    for (program) |stmt| {
        const dep_spec: ?[]const u8 = switch (stmt.data) {
            .import_decl => |imp| imp.source,
            .export_decl => |e| switch (e) {
                .named => |n| n.source,
                .all => |a| a.source,
                else => null,
            },
            else => null,
        };
        if (dep_spec) |spec| {
            if (rec.dep_by_spec.get(spec) != null) continue;
            const dep = try parseModuleGraph(self, spec, rec.path, true);
            try rec.dep_by_spec.put(gc, spec, dep);
            var already_in_deps = false;
            for (rec.deps.items) |d| {
                if (d == dep) {
                    already_in_deps = true;
                    break;
                }
            }
            if (!already_in_deps) {
                try rec.deps.append(gc, dep);
            }
        }
    }
    return rec;
}

fn addUniqueLexName(self: *Interpreter, lex_names: *std.StringHashMapUnmanaged(void), name: []const u8) anyerror!void {
    const res = try lex_names.getOrPut(self.gc_allocator, name);
    if (res.found_existing) {
        return self.throwError(.syntax_error, "Identifier '{s}' has already been declared", .{name});
    }
}

/// ECMA-262 16.2.1.1 ModuleBody Early Errors:
/// - No duplicate LexicallyDeclaredNames (imports, let/const/using, class,
///   top-level function declarations, named default function/class exports).
/// - No overlap between LexicallyDeclaredNames and VarDeclaredNames.
fn validateModuleDeclCollisions(self: *Interpreter, program: []const *zstatements.Statement) anyerror!void {
    const gc = self.gc_allocator;
    var lex_names: std.StringHashMapUnmanaged(void) = .empty;
    defer lex_names.deinit(gc);
    var var_names: std.ArrayList([]const u8) = .empty;
    defer var_names.deinit(gc);
    var tmp: std.ArrayList([]const u8) = .empty;
    defer tmp.deinit(gc);

    for (program) |stmt| {
        switch (stmt.data) {
            .import_decl => |imp| {
                if (imp.default_local) |dl| try addUniqueLexName(self, &lex_names, dl);
                if (imp.namespace_local) |ns| try addUniqueLexName(self, &lex_names, ns);
                for (imp.named) |spec| try addUniqueLexName(self, &lex_names, spec.local);
            },
            .function_declaration => |ptr| {
                try addUniqueLexName(self, &lex_names, zfunctions.asFunctionNode(ptr).kind.function_decl.name);
            },
            .class_declaration => |ptr| {
                if (zfunctions.asClassNode(ptr).name) |cn| try addUniqueLexName(self, &lex_names, cn);
            },
            .variable => |v| {
                if (v.kind == .@"var") {
                    for (v.declarators) |d| try self.collectPatternNames(d.pattern, &var_names);
                } else {
                    tmp.clearRetainingCapacity();
                    for (v.declarators) |d| try self.collectPatternNames(d.pattern, &tmp);
                    for (tmp.items) |n| try addUniqueLexName(self, &lex_names, n);
                }
            },
            .export_decl => |e| switch (e) {
                .declaration => |inner| switch (inner.data) {
                    .function_declaration => |ptr| {
                        try addUniqueLexName(self, &lex_names, zfunctions.asFunctionNode(ptr).kind.function_decl.name);
                    },
                    .class_declaration => |ptr| {
                        if (zfunctions.asClassNode(ptr).name) |cn| try addUniqueLexName(self, &lex_names, cn);
                    },
                    .variable => |v| {
                        if (v.kind == .@"var") {
                            for (v.declarators) |d| try self.collectPatternNames(d.pattern, &var_names);
                        } else {
                            tmp.clearRetainingCapacity();
                            for (v.declarators) |d| try self.collectPatternNames(d.pattern, &tmp);
                            for (tmp.items) |n| try addUniqueLexName(self, &lex_names, n);
                        }
                    },
                    else => {},
                },
                .default => |expr| {
                    const ln = defaultLocalName(expr);
                    if (!std.mem.eql(u8, ln, "*default*")) {
                        try addUniqueLexName(self, &lex_names, ln);
                    }
                },
                else => {},
            },
            else => try collectNestedVarNames(self, stmt, &var_names),
        }
    }

    for (var_names.items) |vn| {
        if (lex_names.contains(vn)) {
            return self.throwError(.syntax_error, "Identifier '{s}' has already been declared", .{vn});
        }
    }
}

fn evalLegacyScriptModule(self: *Interpreter, rec: *ModuleRecord) anyerror!void {
    const prev_strict = self.strict_mode;
    const prev_source = self.current_source;
    const prev_mod_path = self.current_module_path;
    self.strict_mode = true;
    self.current_source = rec.source;
    self.current_module_path = rec.path;
    defer {
        self.strict_mode = prev_strict;
        self.current_source = prev_source;
        self.current_module_path = prev_mod_path;
    }

    const module_env = try self.gcChildEnv(self.global_env);
    rec.env = module_env;
    if (self.global_var_env == null) {
        self.global_var_env = module_env;
        if (self.global_object) |go| module_env.this_value = go.retain();
    }
    if (self.global_var_env == module_env) {
        try @import("interpreter_runtime.zig").globalValidateScriptDecls(self, module_env, rec.stmts);
    }
    _ = try self.evalBody(module_env, rec.stmts);
    rec.state = .evaluated;
}

fn isHoistableDefaultFn(expr: *zparser.Node) bool {
    if (expr.data != .function_like) return false;
    const fnode = zfunctions.asFunctionNode(expr.data.function_like);
    return fnode.kind == .function_expr or fnode.kind == .function_decl;
}

fn defaultLocalName(expr: *zparser.Node) []const u8 {
    switch (expr.data) {
        .function_like => |ptr| {
            const fnode = zfunctions.asFunctionNode(ptr);
            return switch (fnode.kind) {
                .function_decl => |d| d.name,
                .function_expr => |e| e.name orelse "*default*",
                else => "*default*",
            };
        },
        .class_like => |ptr| {
            const cnode = zfunctions.asClassNode(ptr);
            return cnode.name orelse "*default*";
        },
        else => return "*default*",
    }
}

fn sameExportTarget(a: ExportTarget, b: ExportTarget) bool {
    return switch (a) {
        .binding => |ba| switch (b) {
            .binding => |bb| ba.module == bb.module and std.mem.eql(u8, ba.local_name, bb.local_name),
            else => false,
        },
        .namespace => |na| switch (b) {
            .namespace => |nb| na == nb,
            else => false,
        },
        .ambiguous => false,
    };
}

const ResolveKey = struct {
    module: *ModuleRecord,
    name: []const u8,
};

fn containsResolveKey(set: []const ResolveKey, mod: *ModuleRecord, name: []const u8) bool {
    for (set) |k| {
        if (k.module == mod and std.mem.eql(u8, k.name, name)) return true;
    }
    return false;
}

/// Checks whether `local_name` is bound by an `import` declaration in `rec`
/// and resolves it through the imported module if so.
fn resolveImportedLocal(
    self: *Interpreter,
    rec: *ModuleRecord,
    local_name: []const u8,
    resolve_set: *std.ArrayListUnmanaged(ResolveKey),
) anyerror!union(enum) { not_import, found: ?ExportTarget } {
    for (rec.stmts) |stmt| {
        if (stmt.data != .import_decl) continue;
        const imp = stmt.data.import_decl;
        const dep = rec.dep_by_spec.get(imp.source) orelse continue;
        if (imp.namespace_local) |ns| {
            if (std.mem.eql(u8, ns, local_name)) {
                return .{ .found = .{ .namespace = dep } };
            }
        }
        if (imp.default_local) |dl| {
            if (std.mem.eql(u8, dl, local_name)) {
                return .{ .found = try resolveExport(self, dep, "default", resolve_set) };
            }
        }
        for (imp.named) |spec| {
            if (std.mem.eql(u8, spec.local, local_name)) {
                return .{ .found = try resolveExport(self, dep, spec.imported, resolve_set) };
            }
        }
    }
    return .not_import;
}

/// ECMA-262 16.2.1.6.3 ResolveExport ( exportName [ , resolveSet ] )
fn resolveExport(
    self: *Interpreter,
    rec: *ModuleRecord,
    export_name: []const u8,
    resolve_set: *std.ArrayListUnmanaged(ResolveKey),
) anyerror!?ExportTarget {
    if (containsResolveKey(resolve_set.items, rec, export_name)) return null;
    try resolve_set.append(self.gc_allocator, .{ .module = rec, .name = export_name });

    // Step 4-5: local & indirect explicit export entries.
    var decl_names: std.ArrayList([]const u8) = .empty;
    defer decl_names.deinit(self.gc_allocator);

    for (rec.stmts) |stmt| {
        if (stmt.data != .export_decl) continue;
        switch (stmt.data.export_decl) {
            .declaration => |inner| {
                decl_names.clearRetainingCapacity();
                try self.collectDeclaredNames(inner, &decl_names);
                for (decl_names.items) |name| {
                    if (std.mem.eql(u8, name, export_name)) {
                        return .{ .binding = .{ .module = rec, .local_name = name } };
                    }
                }
            },
            .default => |expr| {
                if (std.mem.eql(u8, export_name, "default")) {
                    return .{ .binding = .{ .module = rec, .local_name = defaultLocalName(expr) } };
                }
            },
            .named => |n| {
                for (n.specifiers) |spec| {
                    if (!std.mem.eql(u8, spec.exported, export_name)) continue;
                    if (n.source) |src| {
                        const dep = rec.dep_by_spec.get(src) orelse return null;
                        return resolveExport(self, dep, spec.local, resolve_set);
                    }
                    switch (try resolveImportedLocal(self, rec, spec.local, resolve_set)) {
                        .found => |res| return res,
                        .not_import => return .{ .binding = .{ .module = rec, .local_name = spec.local } },
                    }
                }
            },
            .all => |a| {
                if (a.alias) |alias| {
                    if (std.mem.eql(u8, alias, export_name)) {
                        const dep = rec.dep_by_spec.get(a.source) orelse return null;
                        return .{ .namespace = dep };
                    }
                }
            },
        }
    }

    // Step 6: "default" is never re-exported via `export *`.
    if (std.mem.eql(u8, export_name, "default")) return null;

    // Step 7-8: `export * from '...'` entries.
    var star_resolution: ?ExportTarget = null;
    for (rec.stmts) |stmt| {
        if (stmt.data != .export_decl) continue;
        if (stmt.data.export_decl != .all) continue;
        const a = stmt.data.export_decl.all;
        if (a.alias != null) continue;
        const dep = rec.dep_by_spec.get(a.source) orelse continue;
        const res = (try resolveExport(self, dep, export_name, resolve_set)) orelse continue;
        if (res == .ambiguous) return .ambiguous;
        if (star_resolution) |prev| {
            if (!sameExportTarget(prev, res)) return .ambiguous;
        } else {
            star_resolution = res;
        }
    }
    return star_resolution;
}

/// ECMA-262 16.2.1.6.2 GetExportedNames ( [ exportStarSet ] )
fn getExportedNames(
    self: *Interpreter,
    rec: *ModuleRecord,
    visited: *std.ArrayListUnmanaged(*ModuleRecord),
    out: *std.StringHashMapUnmanaged(void),
) anyerror!void {
    for (visited.items) |v| {
        if (v == rec) return;
    }
    try visited.append(self.gc_allocator, rec);

    var decl_names: std.ArrayList([]const u8) = .empty;
    defer decl_names.deinit(self.gc_allocator);

    for (rec.stmts) |stmt| {
        if (stmt.data != .export_decl) continue;
        switch (stmt.data.export_decl) {
            .declaration => |inner| {
                decl_names.clearRetainingCapacity();
                try self.collectDeclaredNames(inner, &decl_names);
                for (decl_names.items) |name| try out.put(self.gc_allocator, name, {});
            },
            .default => try out.put(self.gc_allocator, "default", {}),
            .named => |n| for (n.specifiers) |spec| try out.put(self.gc_allocator, spec.exported, {}),
            .all => |a| {
                if (a.alias) |alias| {
                    try out.put(self.gc_allocator, alias, {});
                } else if (rec.dep_by_spec.get(a.source)) |dep| {
                    var dep_names: std.StringHashMapUnmanaged(void) = .empty;
                    defer dep_names.deinit(self.gc_allocator);
                    try getExportedNames(self, dep, visited, &dep_names);
                    var it = dep_names.keyIterator();
                    while (it.next()) |k| {
                        if (!std.mem.eql(u8, k.*, "default")) {
                            try out.put(self.gc_allocator, k.*, {});
                        }
                    }
                }
            },
        }
    }
}

fn collectAllLocalDeclaredNames(self: *Interpreter, rec: *const ModuleRecord, out: *std.StringHashMapUnmanaged(void)) anyerror!void {
    const gc = self.gc_allocator;
    var tmp: std.ArrayList([]const u8) = .empty;
    defer tmp.deinit(gc);

    for (rec.stmts) |stmt| {
        switch (stmt.data) {
            .import_decl => |imp| {
                if (imp.default_local) |dl| try out.put(gc, dl, {});
                if (imp.namespace_local) |ns| try out.put(gc, ns, {});
                for (imp.named) |spec| try out.put(gc, spec.local, {});
            },
            .export_decl => |e| switch (e) {
                .declaration => |inner| {
                    tmp.clearRetainingCapacity();
                    try self.collectDeclaredNames(inner, &tmp);
                    for (tmp.items) |n| try out.put(gc, n, {});
                },
                .default => |expr| {
                    const ln = defaultLocalName(expr);
                    try out.put(gc, ln, {});
                },
                else => {},
            },
            else => {
                tmp.clearRetainingCapacity();
                try self.collectDeclaredNames(stmt, &tmp);
                for (tmp.items) |n| try out.put(gc, n, {});
                // Also collect nested `var` declarations inside blocks/loops/if/try/switch.
                try collectNestedVarNames(self, stmt, &tmp);
                for (tmp.items) |n| try out.put(gc, n, {});
            },
        }
    }
}

fn collectNestedVarNames(self: *Interpreter, stmt: *zstatements.Statement, list: *std.ArrayList([]const u8)) anyerror!void {
    switch (stmt.data) {
        .variable => |v| if (v.kind == .@"var") {
            for (v.declarators) |d| try self.collectPatternNames(d.pattern, list);
        },
        .block => |stmts| for (stmts) |s| try collectNestedVarNames(self, s, list),
        .if_stmt => |s| {
            try collectNestedVarNames(self, s.consequent, list);
            if (s.alternate) |a| try collectNestedVarNames(self, a, list);
        },
        .while_stmt => |s| try collectNestedVarNames(self, s.body, list),
        .do_while => |s| try collectNestedVarNames(self, s.body, list),
        .for_stmt => |s| {
            switch (s.head) {
                .c_style => |h| if (h.init) |init| switch (init) {
                    .decl => |d| if (d.kind == .@"var") {
                        for (d.declarators) |decl| try self.collectPatternNames(decl.pattern, list);
                    },
                    .expr => {},
                },
                .for_in => |h| switch (h.binding) {
                    .declared => |d| if (d.kind == .@"var") try self.collectPatternNames(d.pattern, list),
                    else => {},
                },
                .for_of => |h| switch (h.binding) {
                    .declared => |d| if (d.kind == .@"var") try self.collectPatternNames(d.pattern, list),
                    else => {},
                },
            }
            try collectNestedVarNames(self, s.body, list);
        },
        .try_stmt => |s| {
            try collectNestedVarNames(self, s.block, list);
            if (s.handler) |h| try collectNestedVarNames(self, h.body, list);
            if (s.finalizer) |f| try collectNestedVarNames(self, f, list);
        },
        .switch_stmt => |s| for (s.cases) |c| for (c.consequent) |cs| try collectNestedVarNames(self, cs, list),
        .labelled => |s| try collectNestedVarNames(self, s.body, list),
        else => {},
    }
}

fn collectReachableUnlinked(
    gc: Allocator,
    rec: *ModuleRecord,
    visited: *std.AutoHashMapUnmanaged(*ModuleRecord, void),
    list: *std.ArrayListUnmanaged(*ModuleRecord),
) !void {
    if (rec.state != .parsed) return;
    if ((try visited.getOrPut(gc, rec)).found_existing) return;
    for (rec.deps.items) |dep| {
        try collectReachableUnlinked(gc, dep, visited, list);
    }
    try list.append(gc, rec);
}

/// Phase 2: Link every unlinked module in the graph rooted at `root`.
/// Creates `ModuleEnvironment`s, validates exports & bindings, builds
/// `exports_map` + UTF-16 `ordered_export_names`, wires live indirect import
/// bindings, and hoists function declarations + TDZ marks BEFORE any code runs.
fn linkModuleGraph(self: *Interpreter, root: *ModuleRecord) anyerror!void {
    const gc = self.gc_allocator;
    var visited: std.AutoHashMapUnmanaged(*ModuleRecord, void) = .empty;
    defer visited.deinit(gc);
    var mods: std.ArrayListUnmanaged(*ModuleRecord) = .empty;
    defer mods.deinit(gc);
    try collectReachableUnlinked(gc, root, &visited, &mods);
    if (mods.items.len == 0) return;

    // 2a. Create ModuleEnvironments, validate duplicate explicit exports and
    // local export existence, and build `exports_map` + `ordered_export_names`.
    for (mods.items) |m| {
        m.state = .linking;
        const parent_env = self.global_var_env orelse self.script_env orelse self.global_env;
        const env = try self.gcChildEnv(parent_env);
        env.this_value = JSValue.UNDEFINED;
        env.module_record = m;
        m.env = env;

        // Check duplicate explicit export names.
        var explicit_exports: std.StringHashMapUnmanaged(void) = .empty;
        defer explicit_exports.deinit(gc);
        var decl_names: std.ArrayList([]const u8) = .empty;
        defer decl_names.deinit(gc);

        var local_decls: std.StringHashMapUnmanaged(void) = .empty;
        defer local_decls.deinit(gc);
        try collectAllLocalDeclaredNames(self, m, &local_decls);

        for (m.stmts) |stmt| {
            if (stmt.data != .export_decl) continue;
            switch (stmt.data.export_decl) {
                .declaration => |inner| {
                    decl_names.clearRetainingCapacity();
                    try self.collectDeclaredNames(inner, &decl_names);
                    for (decl_names.items) |name| {
                        if ((try explicit_exports.getOrPut(gc, name)).found_existing) {
                            return self.throwError(.syntax_error, "Duplicate export of '{s}'", .{name});
                        }
                    }
                },
                .default => {
                    if ((try explicit_exports.getOrPut(gc, "default")).found_existing) {
                        return self.throwError(.syntax_error, "Duplicate export of 'default'", .{});
                    }
                },
                .named => |n| {
                    for (n.specifiers) |spec| {
                        if ((try explicit_exports.getOrPut(gc, spec.exported)).found_existing) {
                            return self.throwError(.syntax_error, "Duplicate export of '{s}'", .{spec.exported});
                        }
                        if (n.source == null and !local_decls.contains(spec.local)) {
                            return self.throwError(.syntax_error, "Export '{s}' is not defined in module", .{spec.local});
                        }
                    }
                },
                .all => |a| {
                    if (a.alias) |alias| {
                        if ((try explicit_exports.getOrPut(gc, alias)).found_existing) {
                            return self.throwError(.syntax_error, "Duplicate export of '{s}'", .{alias});
                        }
                    }
                },
            }
        }
    }

    // 2b. Resolve all exported names (including indirect re-exports & star exports)
    // now that every module in the graph has its `env` created.
    for (mods.items) |m| {
        // Validate every explicit indirect re-export (`export { a as b } from '...'`).
        for (m.stmts) |stmt| {
            if (stmt.data != .export_decl) continue;
            if (stmt.data.export_decl != .named) continue;
            const n = stmt.data.export_decl.named;
            if (n.source) |src| {
                const dep = m.dep_by_spec.get(src).?;
                for (n.specifiers) |spec| {
                    var rset: std.ArrayListUnmanaged(ResolveKey) = .empty;
                    defer rset.deinit(gc);
                    const res = (try resolveExport(self, dep, spec.local, &rset)) orelse
                        return self.throwError(.syntax_error, "The requested module '{s}' does not provide an export named '{s}'", .{ src, spec.local });
                    if (res == .ambiguous) {
                        return self.throwError(.syntax_error, "Ambiguous indirect export '{s}' from '{s}'", .{ spec.local, src });
                    }
                }
            }
        }

        var exp_names: std.StringHashMapUnmanaged(void) = .empty;
        defer exp_names.deinit(gc);
        var star_visited: std.ArrayListUnmanaged(*ModuleRecord) = .empty;
        defer star_visited.deinit(gc);
        try getExportedNames(self, m, &star_visited, &exp_names);

        var ordered: std.ArrayListUnmanaged([]const u8) = .empty;
        errdefer ordered.deinit(gc);

        var it = exp_names.keyIterator();
        while (it.next()) |k| {
            var rset: std.ArrayListUnmanaged(ResolveKey) = .empty;
            defer rset.deinit(gc);
            const resolved = (try resolveExport(self, m, k.*, &rset)) orelse continue;
            try m.exports_map.put(gc, k.*, resolved);
            if (resolved != .ambiguous) {
                try ordered.append(gc, k.*);
            }
        }
        const slice = try ordered.toOwnedSlice(gc);
        std.mem.sort([]const u8, slice, {}, module_namespace.compareUtf16);
        m.ordered_export_names = slice;
    }

    // 2c. InitializeEnvironment (ECMA-262 16.2.1.6.4):
    // bind live imports, hoist `var` & `function` (incl. `export default function`),
    // mark `let`/`const`/`using`/`class`/non-hoisted `export default` in TDZ.
    for (mods.items) |m| {
        const env = m.env.?;
        const prev_source = self.current_source;
        const prev_strict = self.strict_mode;
        self.current_source = m.source;
        self.strict_mode = true;
        defer {
            self.current_source = prev_source;
            self.strict_mode = prev_strict;
        }

        // Bind imports first.
        for (m.stmts) |stmt| {
            if (stmt.data != .import_decl) continue;
            const imp = stmt.data.import_decl;
            const dep = m.dep_by_spec.get(imp.source).?;
            if (imp.namespace_local) |ns_local| {
                if (env.declaresLocally(ns_local)) {
                    return self.throwError(.syntax_error, "Identifier '{s}' has already been declared", .{ns_local});
                }
                const ns = try module_namespace.getOrCreate(self, dep);
                try env.define(gc, ns_local, ns);
                try env.markConst(gc, ns_local);
            }
            if (imp.default_local) |dl| {
                if (env.declaresLocally(dl)) {
                    return self.throwError(.syntax_error, "Identifier '{s}' has already been declared", .{dl});
                }
                var rset: std.ArrayListUnmanaged(ResolveKey) = .empty;
                defer rset.deinit(gc);
                const res = (try resolveExport(self, dep, "default", &rset)) orelse
                    return self.throwError(.syntax_error, "The requested module '{s}' does not provide an export named 'default'", .{imp.source});
                switch (res) {
                    .ambiguous => return self.throwError(.syntax_error, "Ambiguous export 'default' in '{s}'", .{imp.source}),
                    .namespace => |ns_mod| {
                        const ns = try module_namespace.getOrCreate(self, ns_mod);
                        try env.define(gc, dl, ns);
                        try env.markConst(gc, dl);
                    },
                    .binding => |b| try env.defineIndirect(gc, dl, b.module.env.?, b.local_name),
                }
            }
            for (imp.named) |spec| {
                if (env.declaresLocally(spec.local)) {
                    return self.throwError(.syntax_error, "Identifier '{s}' has already been declared", .{spec.local});
                }
                var rset: std.ArrayListUnmanaged(ResolveKey) = .empty;
                defer rset.deinit(gc);
                const res = (try resolveExport(self, dep, spec.imported, &rset)) orelse
                    return self.throwError(.syntax_error, "The requested module '{s}' does not provide an export named '{s}'", .{ imp.source, spec.imported });
                switch (res) {
                    .ambiguous => return self.throwError(.syntax_error, "Ambiguous export '{s}' in '{s}'", .{ spec.imported, imp.source }),
                    .namespace => |ns_mod| {
                        const ns = try module_namespace.getOrCreate(self, ns_mod);
                        try env.define(gc, spec.local, ns);
                        try env.markConst(gc, spec.local);
                    },
                    .binding => |b| try env.defineIndirect(gc, spec.local, b.module.env.?, b.local_name),
                }
            }
        }

        // Hoist `var` and `function` declarations, plus `export default function`.
        try self.hoistVarScope(env, m.stmts);
        try self.hoistLexical(env, m.stmts);

        // Handle `export default` binding instantiation:
        // - Hoistable function/generator/async-function: instantiate immediately!
        // - Class or any other expression: mark local binding in TDZ.
        for (m.stmts) |stmt| {
            if (stmt.data != .export_decl) continue;
            if (stmt.data.export_decl != .default) continue;
            const expr = stmt.data.export_decl.default;
            const local_name = defaultLocalName(expr);
            if (env.declaresLocally(local_name)) {
                return self.throwError(.syntax_error, "Identifier '{s}' has already been declared", .{local_name});
            }
            if (isHoistableDefaultFn(expr)) {
                const fnode = zfunctions.asFunctionNode(expr.data.function_like);
                if (fnode.kind == .function_expr) {
                    if (fnode.kind.function_expr.name) |fname| {
                        fnode.kind = .{ .function_decl = .{ .name = fname } };
                    }
                }
                const fn_val = try self.makeClosure(env, fnode);
                try self.maybeNameAnonymousValue(expr, fn_val, "default");
                try env.define(gc, local_name, fn_val);
            } else {
                try env.markTDZ(gc, local_name);
            }
        }

        m.state = .linked;
    }
}

fn recordEvalError(self: *Interpreter, rec: *ModuleRecord, err0: anyerror) anyerror {
    const err = self.throwIfGap(err0);
    rec.state = .errored;
    if (err == error.JsThrow) {
        if (self.pending_exception) |pe| {
            if (rec.eval_error) |old| old.deinit();
            rec.eval_error = pe.retain();
        }
    }
    return err;
}

/// Phase 3: Evaluate module graph in DFS post-order (each module evaluated once).
fn evalModuleGraph(self: *Interpreter, rec: *ModuleRecord) anyerror!void {
    if (rec.state == .errored) {
        if (rec.eval_error) |ee| {
            self.pending_exception = ee.retain();
        }
        return error.JsThrow;
    }
    if (rec.state == .evaluating or rec.state == .evaluated) return;
    rec.state = .evaluating;

    for (rec.deps.items) |dep| {
        evalModuleGraph(self, dep) catch |err| {
            return recordEvalError(self, rec, err);
        };
    }

    const gc = self.gc_allocator;
    const env = rec.env.?;
    const prev_source = self.current_source;
    const prev_strict = self.strict_mode;
    const prev_mod_path = self.current_module_path;
    self.current_source = rec.source;
    self.strict_mode = true;
    self.current_module_path = rec.path;
    defer {
        self.current_source = prev_source;
        self.strict_mode = prev_strict;
        self.current_module_path = prev_mod_path;
    }

    var eval_err: ?anyerror = null;
    for (rec.stmts) |stmt| {
        switch (stmt.data) {
            .import_decl => {},
            .function_declaration => {}, // hoisted in Link
            .export_decl => |e| switch (e) {
                .declaration => |inner| {
                    if (inner.data == .function_declaration) continue;
                    const c = self.evalStatement(env, inner) catch |err| {
                        eval_err = err;
                        break;
                    };
                    c.value.deinit();
                },
                .default => |expr| {
                    if (isHoistableDefaultFn(expr)) continue;
                    const local_name = defaultLocalName(expr);
                    if (@import("interpreter_class.zig").isAnonClassNode(expr)) {
                        self.pending_class_name = "default";
                    }
                    defer self.pending_class_name = null;
                    const v = self.evalExpression(env, expr) catch |err| {
                        eval_err = err;
                        break;
                    };
                    self.maybeNameAnonymousValue(expr, v, "default") catch |err| {
                        v.deinit();
                        eval_err = err;
                        break;
                    };
                    env.define(gc, local_name, v) catch |err| {
                        v.deinit();
                        eval_err = err;
                        break;
                    };
                },
                .named, .all => {},
            },
            else => {
                const c = self.evalStatement(env, stmt) catch |err| {
                    eval_err = err;
                    break;
                };
                c.value.deinit();
            },
        }
    }

    if (env.disposables.items.len > 0) {
        if (eval_err) |err0| {
            const err = self.throwIfGap(err0);
            if (err == error.JsThrow) {
                const thrown = self.pending_exception orelse JSValue.UNDEFINED;
                self.pending_exception = null;
                const dc = interpreter_stmt.disposeResources(self, env, .{ .thrown = thrown }) catch |derr| {
                    return recordEvalError(self, rec, derr);
                };
                dc.value.deinit();
            } else {
                const dc = interpreter_stmt.disposeResources(self, env, .{ .completion = Completion{ .empty = true } }) catch null;
                if (dc) |c| c.value.deinit();
                return recordEvalError(self, rec, err);
            }
        } else {
            const dc = interpreter_stmt.disposeResources(self, env, .{ .completion = Completion{ .empty = true } }) catch |derr| {
                return recordEvalError(self, rec, derr);
            };
            dc.value.deinit();
        }
    } else if (eval_err) |err| {
        return recordEvalError(self, rec, err);
    }

    rec.state = .evaluated;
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

pub fn collectPatternNames(self: *Interpreter, pat: *const zstatements.BindingPattern, list: *std.ArrayList([]const u8)) anyerror!void {
    const arena = self.gc_allocator;
    switch (pat.*) {
        .identifier => |id| try list.append(arena, id.name),
        .array => |arr| {
            for (arr.elements) |el| if (el) |e| try self.collectPatternNames(e.pattern, list);
            if (arr.rest) |r| try self.collectPatternNames(r, list);
        },
        .object => |obj| {
            for (obj.properties) |p| try self.collectPatternNames(p.value, list);
            if (obj.rest) |r| try list.append(arena, r.name);
        },
    }
}
