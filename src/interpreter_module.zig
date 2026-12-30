//! ES Modules (ECMA-262 16.2): 3-phase Load Graph -> Link (live bindings,
//! export resolution, ambiguous star-export detection, hoisted functions, TDZ)
//! -> Evaluate (DFS post-order), plus `import.meta`, `runModuleStrict` (`--module`),
//! and `runScriptFile` (`--script`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const zparser = @import("zparser");
const zstatements = @import("zstatements");
const zfunctions = @import("zfunctions");
const json_bridge = @import("json_bridge.zig");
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
const fiber_mod = @import("fiber.zig");
const FiberState = interpreter_mod.FiberState;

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

const ImportAttrType = enum { js, json, text, bytes };

fn attrSuffix(kind: ImportAttrType) []const u8 {
    return switch (kind) {
        .js => "js",
        .json => "json",
        .text => "text",
        .bytes => "bytes",
    };
}

fn parseStaticImportAttrs(self: *Interpreter, attrs: []const zstatements.ImportAttribute) anyerror!ImportAttrType {
    var attr_type: ImportAttrType = .js;
    for (attrs) |a| {
        if (std.mem.eql(u8, a.key, "type")) {
            if (std.mem.eql(u8, a.value, "json")) {
                attr_type = .json;
            } else if (std.mem.eql(u8, a.value, "text")) {
                attr_type = .text;
            } else if (std.mem.eql(u8, a.value, "bytes")) {
                attr_type = .bytes;
            } else {
                return self.throwError(.type_error, "Unsupported import attribute type '{s}'", .{a.value});
            }
        } else {
            return self.throwError(.type_error, "Unsupported import attribute '{s}'", .{a.key});
        }
    }
    return attr_type;
}

fn depSpecKey(ast_arena: Allocator, spec: []const u8, attr_type: ImportAttrType) ![]const u8 {
    if (attr_type == .js) return spec;
    return std.fmt.allocPrint(ast_arena, "{s}\x00{s}", .{ spec, attrSuffix(attr_type) });
}

fn lookupDep(self: *Interpreter, rec: *ModuleRecord, spec: []const u8, attrs: []const zstatements.ImportAttribute) anyerror!?*ModuleRecord {
    const attr_type = try parseStaticImportAttrs(self, attrs);
    if (attr_type == .js) return rec.dep_by_spec.get(spec);
    const key = try depSpecKey(self.arena_state.allocator(), spec, attr_type);
    return rec.dep_by_spec.get(key);
}

const DynamicImportCtx = struct {
    interp: *Interpreter,
    realm: ?*interpreter_mod.Realm,
    specifier: []const u8,
    referrer: ?[]const u8,
    attr_type: ImportAttrType,
    phase: zparser.ImportPhase,
};

/// Evaluates `import(specifier[, options])` (ECMA-262 13.3.10.1 EvaluateImportCall).
pub fn evalImportCall(self: *Interpreter, env: *Environment, ic: anytype) anyerror!JSValue {
    // Steps 2-5: Evaluate specifier & optional options synchronously.
    // Abrupt completions here propagate synchronously, NOT as a rejected Promise.
    const rt = @import("interpreter_runtime.zig");
    const cur_this = env.resolveThis();
    defer cur_this.deinit();
    const spec_val = try rt.evalExprBytecode(self, env, ic.specifier, cur_this, false, false);
    defer spec_val.deinit();
    const opts_val: JSValue = if (ic.options) |opt_node|
        try rt.evalExprBytecode(self, env, opt_node, cur_this, false, false)
    else
        JSValue.UNDEFINED;
    defer opts_val.deinit();
    return evalImportCallValues(self, env, spec_val, opts_val, ic.phase);
}

pub fn evalImportCallValues(self: *Interpreter, env: *Environment, spec_val: JSValue, opts_val: JSValue, phase: zparser.ImportPhase) anyerror!JSValue {
    // Step 1: GetActiveScriptOrModule() — prefer lexical ModuleRecord so
    // closures defined in module A invoked from module B resolve against A.
    const referrer: ?[]const u8 = blk: {
        if (env.resolveModuleRecord()) |mr_ptr| {
            const rec: *ModuleRecord = @ptrCast(@alignCast(mr_ptr));
            break :blk rec.path;
        }
        break :blk self.current_module_path orelse self.entry_module_path;
    };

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
                    } else if (std.mem.eql(u8, vs, "bytes")) {
                        attr_type = .bytes;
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
        .phase = phase,
    };
    const handler = try self.gcNewFunction(.{ .ctx = ctx, .name = "", .call = dynamicImportJob });
    try self.pending_jobs.append(gc, .{
        .handler = handler,
        .argument = promise.retain(),
        .rejected = false,
        .derived = null,
    });
    return promise;
}

const DeferWaitAllCtx = struct {
    interp: *Interpreter,
    rec: *ModuleRecord,
    out_promise: JSValue,
    remaining: usize,
    deferred: bool,
    settled: bool = false,
};

fn onDeferDepFulfilled(ctx_ptr: *anyopaque, _: Allocator, _: JSValue, _: []const JSValue) anyerror!JSValue {
    const ctx: *DeferWaitAllCtx = @ptrCast(@alignCast(ctx_ptr));
    if (ctx.settled) return JSValue.UNDEFINED;
    ctx.remaining -= 1;
    if (ctx.remaining == 0) {
        ctx.settled = true;
        defer ctx.out_promise.deinit();
        const ns = module_namespace.getOrCreatePhase(ctx.interp, ctx.rec, ctx.deferred) catch |err0| {
            const err = ctx.interp.throwIfGap(err0);
            if (err == error.JsThrow) {
                const ex = ctx.interp.pending_exception orelse JSValue.UNDEFINED;
                ctx.interp.pending_exception = null;
                defer ex.deinit();
                try ctx.interp.rejectPromiseValue(ctx.out_promise, ex);
                return JSValue.UNDEFINED;
            }
            return err;
        };
        defer ns.deinit();
        try ctx.interp.resolvePromise(ctx.out_promise, ns);
    }
    return JSValue.UNDEFINED;
}

fn onDeferDepRejected(ctx_ptr: *anyopaque, _: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const ctx: *DeferWaitAllCtx = @ptrCast(@alignCast(ctx_ptr));
    if (ctx.settled) return JSValue.UNDEFINED;
    ctx.settled = true;
    defer ctx.out_promise.deinit();
    const reason = if (args.len > 0) args[0] else JSValue.UNDEFINED;
    try ctx.interp.rejectPromiseValue(ctx.out_promise, reason);
    return JSValue.UNDEFINED;
}

fn dynamicImportJob(ctx_ptr: *anyopaque, _: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const ctx: *DynamicImportCtx = @ptrCast(@alignCast(ctx_ptr));
    const self = ctx.interp;
    const out_promise = args[0];
    const prev_realm = if (ctx.realm) |r| self.switchRealm(r) else null;
    defer if (prev_realm) |pr| {
        _ = self.switchRealm(pr);
    };
    const maybe_val = dynamicImportJobInner(self, ctx, out_promise) catch |err0| {
        const err = self.throwIfGap(err0);
        if (err == error.JsThrow) {
            const ex = self.pending_exception orelse JSValue.UNDEFINED;
            self.pending_exception = null;
            defer ex.deinit();
            try self.rejectPromiseValue(out_promise, ex);
            return JSValue.UNDEFINED;
        }
        return err;
    };
    if (maybe_val) |val| {
        defer val.deinit();
        try self.resolvePromise(out_promise, val);
    }
    return JSValue.UNDEFINED;
}

fn dynamicImportJobInner(self: *Interpreter, ctx: *const DynamicImportCtx, out_promise: JSValue) anyerror!?JSValue {
    const is_defer = ctx.phase == .defer_phase;

    if (ctx.phase == .source) {
        if (std.mem.eql(u8, ctx.specifier, "<module source>")) {
            const rec = try loadSyntheticModuleSource(self);
            return rec.module_source_obj.?.retain();
        }
        const ast_arena = self.arena_state.allocator();
        const loader = self.module_loader orelse
            return self.throwError(.type_error, "Module loader is not configured", .{});
        const loaded = (try loader.load(loader.ctx, ast_arena, ctx.specifier, ctx.referrer)) orelse
            return self.throwError(.generic, "Cannot find module '{s}' imported from {s}", .{ ctx.specifier, ctx.referrer orelse "<entry>" });
        _ = loaded;
        // ECMA-262 Source Phase Imports 16.2.1.7.2: GetModuleSource() on a
        // Source Text Module Record always throws a SyntaxError.
        return self.throwError(.syntax_error, "Source phase import is not available for module '{s}'", .{ctx.specifier});
    }

    switch (ctx.attr_type) {
        .json, .text, .bytes => {
            const rec = try loadSyntheticDataModule(self, ctx.specifier, ctx.referrer, ctx.attr_type);
            return try module_namespace.getOrCreatePhase(self, rec, is_defer);
        },
        .js => {
            const root = try parseAndLinkForDynamicImport(self, ctx.specifier, ctx.referrer);
            if (is_defer) {
                const gc = self.gc_allocator;
                var seen: std.AutoHashMapUnmanaged(*ModuleRecord, void) = .empty;
                defer seen.deinit(gc);
                var async_deps: std.ArrayListUnmanaged(*ModuleRecord) = .empty;
                defer async_deps.deinit(gc);
                try gatherAsyncTransitiveDeps(gc, root, &seen, &async_deps);

                if (async_deps.items.len == 0) {
                    return try module_namespace.getOrCreatePhase(self, root, true);
                }

                var pending_promises: std.ArrayListUnmanaged(JSValue) = .empty;
                defer {
                    for (pending_promises.items) |p| p.deinit();
                    pending_promises.deinit(gc);
                }
                for (async_deps.items) |dep| {
                    const ep = try evaluateModule(self, dep);
                    const pval = &ep.asPromise().value;
                    switch (pval.state) {
                        .fulfilled => ep.deinit(),
                        .rejected => {
                            const reason = (pval.result orelse JSValue.UNDEFINED).retain();
                            ep.deinit();
                            self.pending_exception = reason;
                            return error.JsThrow;
                        },
                        .pending => try pending_promises.append(gc, ep),
                    }
                }
                if (pending_promises.items.len == 0) {
                    return try module_namespace.getOrCreatePhase(self, root, true);
                }
                // Wait for all pending async transitive dependencies using internal
                // subscribePromise directly onto out_promise (never calls Promise.prototype.then).
                const ast_arena = self.arena_state.allocator();
                const wctx = try ast_arena.create(DeferWaitAllCtx);
                wctx.* = .{
                    .interp = self,
                    .rec = root,
                    .out_promise = out_promise.retain(),
                    .remaining = pending_promises.items.len,
                    .deferred = true,
                };
                const on_f = try self.gcNewFunction(.{ .ctx = wctx, .name = "", .call = onDeferDepFulfilled });
                defer on_f.deinit();
                const on_r = try self.gcNewFunction(.{ .ctx = wctx, .name = "", .call = onDeferDepRejected });
                defer on_r.deinit();
                for (pending_promises.items) |p| {
                    try self.subscribePromise(p, on_f, on_r, null);
                }
                return null;
            }
            const eval_promise = try evaluateModule(self, root);
            defer eval_promise.deinit();
            const pval = &eval_promise.asPromise().value;
            switch (pval.state) {
                .fulfilled => return try module_namespace.getOrCreatePhase(self, root, false),
                .rejected => {
                    self.pending_exception = (pval.result orelse JSValue.UNDEFINED).retain();
                    return error.JsThrow;
                },
                .pending => {
                    const ast_arena = self.arena_state.allocator();
                    const wctx = try ast_arena.create(DeferWaitAllCtx);
                    wctx.* = .{
                        .interp = self,
                        .rec = root,
                        .out_promise = out_promise.retain(),
                        .remaining = 1,
                        .deferred = false,
                    };
                    const on_f = try self.gcNewFunction(.{ .ctx = wctx, .name = "", .call = onDeferDepFulfilled });
                    defer on_f.deinit();
                    const on_r = try self.gcNewFunction(.{ .ctx = wctx, .name = "", .call = onDeferDepRejected });
                    defer on_r.deinit();
                    try self.subscribePromise(eval_promise, on_f, on_r, null);
                    return null;
                },
            }
        },
    }
}

fn loadSyntheticModuleSource(self: *Interpreter) anyerror!*ModuleRecord {
    const ast_arena = self.arena_state.allocator();
    const gc = self.gc_allocator;
    const base_key = try moduleCacheKey(self, ast_arena, "<module source>");
    const cache_key = try std.fmt.allocPrint(ast_arena, "{s}\x00source", .{base_key});
    if (self.modules.get(cache_key)) |existing| return existing;

    const ms_obj = try self.gcNewObject();
    errdefer ms_obj.deinit();
    if (self.abstract_module_source_proto) |proto| {
        if (proto.isObject()) {
            try ms_obj.asObject().value.setPrototype(&proto.asObject().value);
        }
    }
    try self.object_slots.put(gc, @intFromPtr(ms_obj.asObject()), .{ .module_source = "ModuleSource" });

    const rec = try gc.create(ModuleRecord);
    rec.* = .{
        .path = "<module source>",
        .is_synthetic = true,
        .is_module = true,
        .state = .evaluated,
        .module_source_obj = ms_obj,
    };
    try self.modules.put(gc, cache_key, rec);
    return rec;
}

fn loadSyntheticDataModule(self: *Interpreter, specifier: []const u8, referrer: ?[]const u8, kind: ImportAttrType) anyerror!*ModuleRecord {
    const ast_arena = self.arena_state.allocator();
    const gc = self.gc_allocator;
    const loader = self.module_loader orelse
        return self.throwError(.type_error, "Module loader is not configured", .{});
    const loaded = (try loader.load(loader.ctx, ast_arena, specifier, referrer)) orelse
        return self.throwError(.generic, "Cannot find module '{s}' imported from {s}", .{ specifier, referrer orelse "<entry>" });

    const base_key = try moduleCacheKey(self, ast_arena, loaded.path);
    const cache_key = try std.fmt.allocPrint(ast_arena, "{s}\x00{s}", .{ base_key, attrSuffix(kind) });
    if (self.modules.get(cache_key)) |existing| {
        return existing;
    }

    const default_val: JSValue = switch (kind) {
        .json => try json_bridge.parseModule(self, loaded.source, specifier),
        .text => try self.gcNewString(loaded.source),
        .bytes => blk: {
            const ab = try self.gcNewArrayBuffer(loaded.source.len);
            if (loaded.source.len > 0) {
                @memcpy(ab.asArrayBuffer().value.bytes[0..loaded.source.len], loaded.source);
            }
            try self.immutable_array_buffers.put(gc, @intFromPtr(ab.asArrayBuffer()), {});
            break :blk try self.gcNewTypedArray(ab, 0, loaded.source.len, .u8);
        },
        .js => unreachable,
    };

    const rec = try gc.create(ModuleRecord);
    rec.* = .{
        .path = loaded.path,
        .source = loaded.source,
        .is_synthetic = true,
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

fn parseAndLinkForDynamicImport(self: *Interpreter, specifier: []const u8, referrer: ?[]const u8) anyerror!*ModuleRecord {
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
    const is_strict = @import("interpreter_runtime.zig").hasUseStrict(program);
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
    const this_val = if (self.global_object) |go| go else JSValue.UNDEFINED;
    const maybe_vm_val = @import("interpreter_runtime.zig").tryRunProgramBytecode(self, self.script_env.?, program, this_val, true, true) catch |err0| {
        const err = self.throwIfGap(err0);
        if (err != error.JsThrow) return err;
        return error.UncaughtException;
    };
    const result_val = if (maybe_vm_val) |v| v else blk: {
        if (self.compile_options.use_bytecode_vm) return error.UnsupportedSyntax;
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
        break :blk c.value;
    };
    self.runEventLoop() catch |err0| {
        const err = self.throwIfGap(err0);
        if (err != error.JsThrow) return err;
        return error.UncaughtException;
    };
    return result_val;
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

    const root = parseModuleGraph(self, specifier, null, force_module) catch |err0| {
        purgeUnlinkedModules(self);
        const err = self.throwIfGap(err0);
        if (err != error.JsThrow) return err;
        return error.UncaughtException;
    };
    if (!root.is_module) {
        if (root.state != .evaluated) {
            evalLegacyScriptModule(self, root) catch |err0| {
                const err = self.throwIfGap(err0);
                if (err != error.JsThrow) return err;
                return error.UncaughtException;
            };
        }
        self.runEventLoop() catch |err0| {
            const err = self.throwIfGap(err0);
            if (err != error.JsThrow) return err;
            return error.UncaughtException;
        };
        return JSValue.UNDEFINED;
    }

    linkModuleGraph(self, root) catch |err0| {
        purgeUnlinkedModules(self);
        const err = self.throwIfGap(err0);
        if (err != error.JsThrow) return err;
        return error.UncaughtException;
    };
    const eval_promise = evaluateModule(self, root) catch |err0| {
        const err = self.throwIfGap(err0);
        if (err != error.JsThrow) return err;
        return error.UncaughtException;
    };
    defer eval_promise.deinit();

    self.runEventLoop() catch |err0| {
        const err = self.throwIfGap(err0);
        if (err != error.JsThrow) return err;
        return error.UncaughtException;
    };
    if (eval_promise.asPromise().value.state == .rejected) {
        self.pending_exception = (eval_promise.asPromise().value.result orelse JSValue.UNDEFINED).retain();
        return error.UncaughtException;
    }
    return JSValue.UNDEFINED;
}

/// Loads, links, and evaluates a module graph rooted at `specifier`
/// (used by `ShadowRealm.prototype.importValue` and unit tests).
pub fn loadModule(self: *Interpreter, specifier: []const u8, referrer: ?[]const u8) anyerror!*ModuleRecord {
    if (self.stack_limit == 0) {
        self.stack_limit = @frameAddress() -| Interpreter.main_stack_budget;
    }
    if (!self.globals_ready) {
        try builtins.setupGlobals(self);
        self.globals_ready = true;
    }
    const prev_strict = self.strict_mode;
    defer self.strict_mode = prev_strict;
    const root = parseModuleGraph(self, specifier, referrer, true) catch |err| {
        purgeUnlinkedModules(self);
        return err;
    };
    linkModuleGraph(self, root) catch |err| {
        purgeUnlinkedModules(self);
        return err;
    };
    const eval_promise = try evaluateModule(self, root);
    defer eval_promise.deinit();
    if (eval_promise.asPromise().value.state == .rejected) {
        self.pending_exception = (eval_promise.asPromise().value.result orelse JSValue.UNDEFINED).retain();
        return error.JsThrow;
    }
    return root;
}

fn moduleCacheKey(self: *Interpreter, ast_arena: Allocator, path: []const u8) ![]const u8 {
    if (self.current_realm != null and self.current_realm != self.root_realm) {
        return std.fmt.allocPrint(ast_arena, "{x}\x00{s}", .{ @intFromPtr(self.current_realm.?), path });
    }
    return path;
}

fn loadSyntheticNativeModule(self: *Interpreter, specifier: []const u8, ns_obj: JSValue) anyerror!*ModuleRecord {
    const ast_arena = self.arena_state.allocator();
    const gc = self.gc_allocator;
    const base_key = try moduleCacheKey(self, ast_arena, specifier);
    const cache_key = try std.fmt.allocPrint(ast_arena, "{s}\x00native", .{base_key});
    if (self.modules.get(cache_key)) |existing| {
        return existing;
    }

    const owned_path = try ast_arena.dupe(u8, specifier);
    const rec = try gc.create(ModuleRecord);
    rec.* = .{
        .path = owned_path,
        .is_synthetic = true,
        .is_module = true,
        .state = .evaluated,
        .namespace = ns_obj.retain(),
    };
    const parent_env = self.global_var_env orelse self.script_env orelse self.global_env;
    const env = try self.gcChildEnv(parent_env);
    env.this_value = JSValue.UNDEFINED;
    env.module_record = rec;
    rec.env = env;

    const keys = try builtins.ownEnumerableKeys(self, gc, ns_obj);
    defer builtins.freeOwnedKeys(gc, keys);
    var names_list: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer names_list.deinit(gc);

    for (keys) |k| {
        if (Interpreter.isSymbolKey(k)) continue;
        const val = try self.getProperty(ns_obj, k);
        errdefer val.deinit();
        const key_dup = try ast_arena.dupe(u8, k);
        try env.define(gc, key_dup, val);
        try rec.exports_map.put(gc, key_dup, .{ .binding = .{ .module = rec, .local_name = key_dup } });
        try names_list.append(gc, key_dup);
    }
    rec.ordered_export_names = try names_list.toOwnedSlice(gc);
    try self.modules.put(gc, cache_key, rec);
    return rec;
}

/// Phase 1: recursively load and parse the module graph without evaluating.
/// Cycles terminate immediately via `self.modules`.
fn parseModuleGraph(self: *Interpreter, specifier: []const u8, referrer: ?[]const u8, force_module: bool) anyerror!*ModuleRecord {
    if (self.native_modules.get(specifier)) |ns_obj| {
        return loadSyntheticNativeModule(self, specifier, ns_obj);
    }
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
    const is_strict = is_module or @import("interpreter_runtime.zig").hasUseStrict(program);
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
        .has_tla = if (is_module) programHasTopLevelAwait(program) else false,
        .is_module = is_module,
        .state = .parsed,
    };
    try self.modules.put(gc, cache_key, rec);
    if (referrer == null) {
        self.entry_module_path = loaded.path;
    }

    if (!is_module) return rec;

    // Collect static module requests in source order and parse dependencies.
    const StaticReq = struct {
        spec: []const u8,
        phase: zstatements.ImportPhase,
        attrs: []const zstatements.ImportAttribute,
    };
    for (program) |stmt| {
        const maybe_req: ?StaticReq = switch (stmt.data) {
            .import_decl => |imp| .{ .spec = imp.source, .phase = imp.phase, .attrs = imp.attributes },
            .export_decl => |e| switch (e) {
                .named => |n| if (n.source) |s| .{ .spec = s, .phase = .evaluation, .attrs = n.attributes } else null,
                .all => |a| .{ .spec = a.source, .phase = .evaluation, .attrs = a.attributes },
                else => null,
            },
            else => null,
        };
        if (maybe_req) |req| {
            const attr_type = try parseStaticImportAttrs(self, req.attrs);
            const map_key = try depSpecKey(ast_arena, req.spec, attr_type);
            const dep: *ModuleRecord = if (rec.dep_by_spec.get(map_key)) |existing_dep| existing_dep else blk: {
                const loaded_dep: *ModuleRecord = if (req.phase == .source and std.mem.eql(u8, req.spec, "<module source>"))
                    try loadSyntheticModuleSource(self)
                else if (attr_type != .js)
                    try loadSyntheticDataModule(self, req.spec, rec.path, attr_type)
                else
                    try parseModuleGraph(self, req.spec, rec.path, true);
                try rec.dep_by_spec.put(gc, map_key, loaded_dep);
                break :blk loaded_dep;
            };
            var already_in_deps = false;
            for (rec.deps.items) |d| {
                if (d.module == dep and d.phase == req.phase) {
                    already_in_deps = true;
                    break;
                }
            }
            if (!already_in_deps) {
                try rec.deps.append(gc, .{ .module = dep, .phase = req.phase });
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
    const is_global_var_env = self.global_var_env == module_env;
    const this_val = if (self.global_object) |go| go else JSValue.UNDEFINED;
    if (try @import("interpreter_runtime.zig").tryRunProgramBytecode(self, module_env, rec.stmts, this_val, is_global_var_env, true)) |v| {
        v.deinit();
        rec.state = .evaluated;
        return;
    }
    if (self.compile_options.use_bytecode_vm) return error.UnsupportedSyntax;
    if (is_global_var_env) {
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
        .deferred_namespace => |na| switch (b) {
            .deferred_namespace => |nb| na == nb,
            else => false,
        },
        .module_source => |sa| switch (b) {
            .module_source => |sb| sa == sb,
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
        const dep = (try lookupDep(self, rec, imp.source, imp.attributes)) orelse continue;
        if (imp.phase == .source) {
            if (imp.default_local) |dl| {
                if (std.mem.eql(u8, dl, local_name)) {
                    return .{ .found = .{ .module_source = dep } };
                }
            }
            continue;
        }
        if (imp.namespace_local) |ns| {
            if (std.mem.eql(u8, ns, local_name)) {
                return .{ .found = if (imp.phase == .defer_phase) .{ .deferred_namespace = dep } else .{ .namespace = dep } };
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

    // Step 4-5: synthetic modules only expose explicit exports_map entries (e.g. "default").
    if (rec.is_synthetic) {
        return rec.exports_map.get(export_name);
    }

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
                        const dep = (try lookupDep(self, rec, src, n.attributes)) orelse return null;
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
                        const dep = (try lookupDep(self, rec, a.source, a.attributes)) orelse return null;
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
        const dep = (try lookupDep(self, rec, a.source, a.attributes)) orelse continue;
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

    if (rec.is_synthetic) {
        for (rec.ordered_export_names) |name| try out.put(self.gc_allocator, name, {});
        return;
    }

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
                } else if (try lookupDep(self, rec, a.source, a.attributes)) |dep| {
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
        try collectReachableUnlinked(gc, dep.module, visited, list);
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
                const dep = (try lookupDep(self, m, src, n.attributes)).?;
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
            const dep = (try lookupDep(self, m, imp.source, imp.attributes)).?;
            if (imp.phase == .source) {
                const dl = imp.default_local.?;
                if (env.declaresLocally(dl)) {
                    return self.throwError(.syntax_error, "Identifier '{s}' has already been declared", .{dl});
                }
                const ms = dep.module_source_obj orelse
                    return self.throwError(.syntax_error, "Source phase import is not available for module '{s}'", .{imp.source});
                try env.define(gc, dl, ms.retain());
                try env.markConst(gc, dl);
                continue;
            }
            if (imp.namespace_local) |ns_local| {
                if (env.declaresLocally(ns_local)) {
                    return self.throwError(.syntax_error, "Identifier '{s}' has already been declared", .{ns_local});
                }
                const ns = try module_namespace.getOrCreatePhase(self, dep, imp.phase == .defer_phase);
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
                        const ns = try module_namespace.getOrCreatePhase(self, ns_mod, false);
                        try env.define(gc, dl, ns);
                        try env.markConst(gc, dl);
                    },
                    .deferred_namespace => |ns_mod| {
                        const ns = try module_namespace.getOrCreatePhase(self, ns_mod, true);
                        try env.define(gc, dl, ns);
                        try env.markConst(gc, dl);
                    },
                    .module_source => |src_mod| {
                        const ms = src_mod.module_source_obj orelse
                            return self.throwError(.syntax_error, "Source phase import is not available for module '{s}'", .{imp.source});
                        try env.define(gc, dl, ms.retain());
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
                        const ns = try module_namespace.getOrCreatePhase(self, ns_mod, false);
                        try env.define(gc, spec.local, ns);
                        try env.markConst(gc, spec.local);
                    },
                    .deferred_namespace => |ns_mod| {
                        const ns = try module_namespace.getOrCreatePhase(self, ns_mod, true);
                        try env.define(gc, spec.local, ns);
                        try env.markConst(gc, spec.local);
                    },
                    .module_source => |src_mod| {
                        const ms = src_mod.module_source_obj orelse
                            return self.throwError(.syntax_error, "Source phase import is not available for module '{s}'", .{imp.source});
                        try env.define(gc, spec.local, ms.retain());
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

fn patternHasTopLevelAwait(pat: *const zstatements.BindingPattern) bool {
    return switch (pat.*) {
        .identifier => false,
        .array => |arr| blk: {
            for (arr.elements) |maybe_el| {
                if (maybe_el) |el| {
                    if (patternHasTopLevelAwait(el.pattern)) break :blk true;
                    if (el.default) |def| if (nodeHasTopLevelAwait(def)) break :blk true;
                }
            }
            if (arr.rest) |r| if (patternHasTopLevelAwait(r)) break :blk true;
            break :blk false;
        },
        .object => |obj| blk: {
            for (obj.properties) |p| {
                if (p.computed_key) |ck| if (nodeHasTopLevelAwait(ck)) break :blk true;
                if (patternHasTopLevelAwait(p.value)) break :blk true;
                if (p.default) |def| if (nodeHasTopLevelAwait(def)) break :blk true;
            }
            break :blk false;
        },
    };
}

fn classHasTopLevelAwait(cls: *const zfunctions.ClassNode) bool {
    for (cls.decorators) |dec| if (nodeHasTopLevelAwait(dec)) return true;
    if (cls.superclass) |sc| if (nodeHasTopLevelAwait(sc)) return true;
    for (cls.elements) |el| {
        for (el.decorators) |dec| if (nodeHasTopLevelAwait(dec)) return true;
        switch (el.key) {
            .computed => |ck| if (nodeHasTopLevelAwait(ck)) return true,
            else => {},
        }
        // Do NOT descend into method/accessor/static_block/field-initializer
        // bodies: those establish their own evaluation boundaries without TLA.
    }
    return false;
}

fn nodeHasTopLevelAwait(node: *const zparser.Node) bool {
    return switch (node.data) {
        .await_expr => true,
        .function_like => false,
        .class_like => |ptr| classHasTopLevelAwait(zfunctions.asClassNode(ptr)),
        .unary => |u| nodeHasTopLevelAwait(u.operand),
        .binary => |b| nodeHasTopLevelAwait(b.left) or nodeHasTopLevelAwait(b.right),
        .logical => |l| nodeHasTopLevelAwait(l.left) or nodeHasTopLevelAwait(l.right),
        .assignment => |a| nodeHasTopLevelAwait(a.target) or nodeHasTopLevelAwait(a.value),
        .conditional => |c| nodeHasTopLevelAwait(c.test_expr) or nodeHasTopLevelAwait(c.consequent) or nodeHasTopLevelAwait(c.alternate),
        .sequence => |items| blk: {
            for (items) |e| if (nodeHasTopLevelAwait(e)) break :blk true;
            break :blk false;
        },
        .call => |c| blk: {
            if (nodeHasTopLevelAwait(c.callee)) break :blk true;
            for (c.args) |a| if (nodeHasTopLevelAwait(a)) break :blk true;
            break :blk false;
        },
        .new_expr => |n| blk: {
            if (nodeHasTopLevelAwait(n.callee)) break :blk true;
            if (n.args) |args| for (args) |a| if (nodeHasTopLevelAwait(a)) break :blk true;
            break :blk false;
        },
        .member => |m| nodeHasTopLevelAwait(m.object) or (m.computed and nodeHasTopLevelAwait(m.property)),
        .array_literal => |items| blk: {
            for (items) |maybe_e| if (maybe_e) |e| if (nodeHasTopLevelAwait(e)) break :blk true;
            break :blk false;
        },
        .object_literal => |items| blk: {
            for (items) |item| switch (item) {
                .spread => |e| if (nodeHasTopLevelAwait(e)) break :blk true,
                .property => |p| {
                    if (p.computed and nodeHasTopLevelAwait(p.key)) break :blk true;
                    if (nodeHasTopLevelAwait(p.value)) break :blk true;
                },
            };
            break :blk false;
        },
        .spread, .paren => |op| nodeHasTopLevelAwait(op),
        .template_literal => |t| blk: {
            for (t.expressions) |e| if (nodeHasTopLevelAwait(e)) break :blk true;
            break :blk false;
        },
        .tagged_template => |t| blk: {
            if (nodeHasTopLevelAwait(t.tag)) break :blk true;
            for (t.expressions) |e| if (nodeHasTopLevelAwait(e)) break :blk true;
            break :blk false;
        },
        .import_call => |ic| nodeHasTopLevelAwait(ic.specifier) or (ic.options != null and nodeHasTopLevelAwait(ic.options.?)),
        .yield_expr => |y| if (y.argument) |a| nodeHasTopLevelAwait(a) else false,
        .identifier, .number_literal, .bigint_literal, .string_literal, .boolean_literal, .null_literal, .regex_literal, .this_expr, .super_expr, .new_target, .import_meta => false,
    };
}

fn stmtHasTopLevelAwait(stmt: *const zstatements.Statement) bool {
    return switch (stmt.data) {
        .expr_stmt, .throw_stmt => |e| nodeHasTopLevelAwait(e),
        .return_stmt => |maybe_e| if (maybe_e) |e| nodeHasTopLevelAwait(e) else false,
        .block => |stmts| blk: {
            for (stmts) |s| if (stmtHasTopLevelAwait(s)) break :blk true;
            break :blk false;
        },
        .variable => |v| blk: {
            if (v.kind == .await_using) break :blk true;
            for (v.declarators) |d| {
                if (patternHasTopLevelAwait(d.pattern)) break :blk true;
                if (d.init) |init| if (nodeHasTopLevelAwait(init)) break :blk true;
            }
            break :blk false;
        },
        .if_stmt => |s| nodeHasTopLevelAwait(s.test_expr) or stmtHasTopLevelAwait(s.consequent) or (s.alternate != null and stmtHasTopLevelAwait(s.alternate.?)),
        .while_stmt => |s| nodeHasTopLevelAwait(s.test_expr) or stmtHasTopLevelAwait(s.body),
        .do_while => |s| stmtHasTopLevelAwait(s.body) or nodeHasTopLevelAwait(s.test_expr),
        .for_stmt => |s| blk: {
            switch (s.head) {
                .c_style => |h| {
                    if (h.init) |init| switch (init) {
                        .expr => |e| if (nodeHasTopLevelAwait(e)) break :blk true,
                        .decl => |d| {
                            if (d.kind == .await_using) break :blk true;
                            for (d.declarators) |decl| {
                                if (patternHasTopLevelAwait(decl.pattern)) break :blk true;
                                if (decl.init) |di| if (nodeHasTopLevelAwait(di)) break :blk true;
                            }
                        },
                    };
                    if (h.test_expr) |te| if (nodeHasTopLevelAwait(te)) break :blk true;
                    if (h.update) |up| if (nodeHasTopLevelAwait(up)) break :blk true;
                },
                .for_in => |h| {
                    switch (h.binding) {
                        .existing => {},
                        .existing_pattern => |ep| if (nodeHasTopLevelAwait(ep)) break :blk true,
                        .declared => |d| if (patternHasTopLevelAwait(d.pattern)) break :blk true,
                    }
                    if (nodeHasTopLevelAwait(h.object)) break :blk true;
                },
                .for_of => |h| {
                    if (h.is_await) break :blk true;
                    switch (h.binding) {
                        .existing => {},
                        .existing_pattern => |ep| if (nodeHasTopLevelAwait(ep)) break :blk true,
                        .declared => |d| {
                            if (d.kind == .await_using) break :blk true;
                            if (patternHasTopLevelAwait(d.pattern)) break :blk true;
                        },
                    }
                    if (nodeHasTopLevelAwait(h.iterable)) break :blk true;
                },
            }
            break :blk stmtHasTopLevelAwait(s.body);
        },
        .switch_stmt => |s| blk: {
            if (nodeHasTopLevelAwait(s.discriminant)) break :blk true;
            for (s.cases) |c| {
                if (c.test_expr) |te| if (nodeHasTopLevelAwait(te)) break :blk true;
                for (c.consequent) |cs| if (stmtHasTopLevelAwait(cs)) break :blk true;
            }
            break :blk false;
        },
        .try_stmt => |s| blk: {
            if (stmtHasTopLevelAwait(s.block)) break :blk true;
            if (s.handler) |h| {
                if (h.param) |p| if (patternHasTopLevelAwait(p)) break :blk true;
                if (stmtHasTopLevelAwait(h.body)) break :blk true;
            }
            if (s.finalizer) |f| if (stmtHasTopLevelAwait(f)) break :blk true;
            break :blk false;
        },
        .labelled => |s| stmtHasTopLevelAwait(s.body),
        .with_stmt => |s| nodeHasTopLevelAwait(s.object) or stmtHasTopLevelAwait(s.body),
        .class_declaration => |ptr| classHasTopLevelAwait(zfunctions.asClassNode(ptr)),
        .export_decl => |e| switch (e) {
            .declaration => |inner| stmtHasTopLevelAwait(inner),
            .default => |expr| nodeHasTopLevelAwait(expr),
            .named, .all => false,
        },
        .function_declaration, .import_decl, .empty, .break_stmt, .continue_stmt, .debugger => false,
    };
}

fn programHasTopLevelAwait(stmts: []const *zstatements.Statement) bool {
    for (stmts) |s| if (stmtHasTopLevelAwait(s)) return true;
    return false;
}

/// Phase 3 (ECMA-262 16.2.1.5.2): Evaluate() concrete method for Cyclic Module Records.
/// Returns a Promise representing completion of the module graph (sync or async TLA).
fn evaluateModule(self: *Interpreter, module_in: *ModuleRecord) anyerror!JSValue {
    var module = module_in;
    if (module.state == .evaluating_async or module.state == .evaluated) {
        if (module.cycle_root) |root| module = root;
    }
    if (module.top_level_capability) |tlc| {
        return tlc.retain();
    }

    const gc = self.gc_allocator;
    const capability = try self.gcNewPromise();
    module.top_level_capability = capability.retain();

    var stack: std.ArrayListUnmanaged(*ModuleRecord) = .empty;
    defer stack.deinit(gc);

    _ = innerModuleEvaluation(self, module, &stack, 0) catch |err0| {
        const err = self.throwIfGap(err0);
        if (err != error.JsThrow) return err;
        const ex = self.pending_exception orelse JSValue.UNDEFINED;
        self.pending_exception = null;
        defer ex.deinit();
        for (stack.items) |sm| {
            sm.state = .evaluated;
            if (sm.eval_error) |old| old.deinit();
            sm.eval_error = ex.retain();
        }
        module.state = .evaluated;
        if (module.eval_error) |old| old.deinit();
        module.eval_error = ex.retain();
        try self.rejectPromiseValue(capability, ex);
        return capability;
    };

    if (module.state != .evaluating_async) {
        try self.resolvePromise(capability, JSValue.UNDEFINED);
    }
    return capability;
}

/// TC39 `import-defer`: GatherAsynchronousTransitiveDependencies ( module, [ seen ] )
fn gatherAsyncTransitiveDeps(
    gc: Allocator,
    module: *ModuleRecord,
    seen: *std.AutoHashMapUnmanaged(*ModuleRecord, void),
    result: *std.ArrayListUnmanaged(*ModuleRecord),
) anyerror!void {
    if ((try seen.getOrPut(gc, module)).found_existing) return;
    if (module.is_synthetic) return;
    if (module.state == .evaluating or module.state == .evaluated) return;
    if (module.has_tla) {
        try result.append(gc, module);
        return;
    }
    for (module.deps.items) |dep| {
        if (dep.phase == .source) continue;
        try gatherAsyncTransitiveDeps(gc, dep.module, seen, result);
    }
}

/// TC39 `import-defer`: ReadyForSyncExecution ( module, [ seen ] )
fn readyForSyncExecution(
    gc: Allocator,
    module: *ModuleRecord,
    seen: *std.AutoHashMapUnmanaged(*ModuleRecord, void),
) anyerror!bool {
    if ((try seen.getOrPut(gc, module)).found_existing) return true;
    if (module.is_synthetic or module.state == .evaluated) return true;
    if (module.state == .evaluating or module.state == .evaluating_async) return false;
    if (module.has_tla) return false;
    for (module.deps.items) |dep| {
        if (dep.phase == .source) continue;
        if (!try readyForSyncExecution(gc, dep.module, seen)) return false;
    }
    return true;
}

/// TC39 `import-defer`: EnsureDeferredNamespaceEvaluation ( O )
pub fn ensureDeferredNamespaceEvaluation(self: *Interpreter, module: *ModuleRecord) anyerror!void {
    if (module.is_synthetic) return;
    if (module.state == .evaluated) {
        if (module.eval_error) |ee| {
            self.pending_exception = ee.retain();
            return error.JsThrow;
        }
        return;
    }
    const gc = self.gc_allocator;
    var seen: std.AutoHashMapUnmanaged(*ModuleRecord, void) = .empty;
    defer seen.deinit(gc);
    if (!try readyForSyncExecution(gc, module, &seen)) {
        return self.throwError(.type_error, "Cannot synchronously evaluate deferred module while it or a dependency is evaluating or async", .{});
    }
    const eval_promise = try evaluateModule(self, module);
    defer eval_promise.deinit();
    const pval = &eval_promise.asPromise().value;
    if (pval.state == .rejected) {
        self.pending_exception = (pval.result orelse JSValue.UNDEFINED).retain();
        return error.JsThrow;
    }
}

/// ECMA-262 16.2.1.5.2.1 InnerModuleEvaluation ( module, stack, index )
fn innerModuleEvaluation(
    self: *Interpreter,
    module: *ModuleRecord,
    stack: *std.ArrayListUnmanaged(*ModuleRecord),
    index_in: u32,
) anyerror!u32 {
    if (module.state == .evaluating_async or module.state == .evaluated) {
        if (module.eval_error) |ee| {
            self.pending_exception = ee.retain();
            return error.JsThrow;
        }
        return index_in;
    }
    if (module.state == .evaluating) return index_in;

    const gc = self.gc_allocator;
    var index = index_in;
    module.state = .evaluating;
    module.dfs_index = index;
    module.dfs_ancestor_index = index;
    module.pending_async_deps = 0;
    index += 1;
    try stack.append(gc, module);

    // Build evaluationList per TC39 `import-defer` InnerModuleEvaluation:
    // - `.evaluation` requests evaluate the target directly.
    // - `.defer_phase` requests evaluate only GatherAsynchronousTransitiveDependencies(target).
    // - `.source` requests do not evaluate the target.
    var eval_list: std.ArrayListUnmanaged(*ModuleRecord) = .empty;
    defer eval_list.deinit(gc);
    for (module.deps.items) |dep| {
        switch (dep.phase) {
            .source => {},
            .defer_phase => {
                var seen: std.AutoHashMapUnmanaged(*ModuleRecord, void) = .empty;
                defer seen.deinit(gc);
                var additional: std.ArrayListUnmanaged(*ModuleRecord) = .empty;
                defer additional.deinit(gc);
                try gatherAsyncTransitiveDeps(gc, dep.module, &seen, &additional);
                for (additional.items) |am| {
                    var dup = false;
                    for (eval_list.items) |em| {
                        if (em == am) {
                            dup = true;
                            break;
                        }
                    }
                    if (!dup) try eval_list.append(gc, am);
                }
            },
            .evaluation => {
                var dup = false;
                for (eval_list.items) |em| {
                    if (em == dep.module) {
                        dup = true;
                        break;
                    }
                }
                if (!dup) try eval_list.append(gc, dep.module);
            },
        }
    }

    for (eval_list.items) |dep| {
        index = try innerModuleEvaluation(self, dep, stack, index);
        var req = dep;
        if (req.state == .evaluating) {
            module.dfs_ancestor_index = @min(module.dfs_ancestor_index, req.dfs_ancestor_index);
        } else {
            if (req.cycle_root) |root| req = root;
            if (req.eval_error) |ee| {
                self.pending_exception = ee.retain();
                return error.JsThrow;
            }
        }
        // ECMA-262 16.2.1.5.2.1 step 11.c.v: applies to BOTH same-cycle
        // (.evaluating) and external (.evaluating_async) async dependencies.
        if (req.state != .evaluated and req.async_eval_order != null) {
            module.pending_async_deps += 1;
            try req.async_parent_modules.append(gc, module);
        }
    }

    if (module.pending_async_deps > 0 or module.has_tla) {
        module.async_eval_order = self.module_async_eval_count;
        self.module_async_eval_count += 1;
        if (module.pending_async_deps == 0) {
            try executeAsyncModule(self, module);
        }
    } else {
        try execModuleStatements(self, module);
    }

    if (module.dfs_ancestor_index == module.dfs_index) {
        while (true) {
            const m = stack.pop().?;
            m.cycle_root = module;
            m.state = if (m.async_eval_order != null) .evaluating_async else .evaluated;
            if (m == module) break;
        }
    }

    return index;
}

const AsyncModCbCtx = struct {
    interp: *Interpreter,
    rec: *ModuleRecord,
};

fn onAsyncModuleFulfilled(ctx_ptr: *anyopaque, _: Allocator, _: JSValue, _: []const JSValue) anyerror!JSValue {
    const ctx: *AsyncModCbCtx = @ptrCast(@alignCast(ctx_ptr));
    try asyncModuleExecutionFulfilled(ctx.interp, ctx.rec);
    return JSValue.UNDEFINED;
}

fn onAsyncModuleRejected(ctx_ptr: *anyopaque, _: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const ctx: *AsyncModCbCtx = @ptrCast(@alignCast(ctx_ptr));
    const reason = if (args.len > 0) args[0] else JSValue.UNDEFINED;
    try asyncModuleExecutionRejected(ctx.interp, ctx.rec, reason);
    return JSValue.UNDEFINED;
}

fn asyncModuleFiberEntry(arg: *anyopaque) void {
    const fs: *FiberState = @ptrCast(@alignCast(arg));
    const self = fs.interp;
    const rec = fs.module_record.?;
    execModuleStatements(self, rec) catch |err0| {
        const err = self.throwIfGap(err0);
        if (err == error.JsThrow) {
            const ex = self.pending_exception orelse JSValue.UNDEFINED;
            self.pending_exception = null;
            defer ex.deinit();
            self.rejectPromiseValue(fs.promise.?, ex) catch |e2| {
                fs.fatal_error = e2;
            };
        } else {
            fs.fatal_error = err;
        }
        return;
    };
    self.resolvePromise(fs.promise.?, JSValue.UNDEFINED) catch |e2| {
        fs.fatal_error = e2;
    };
}

/// ECMA-262 16.2.1.5.2.3 ExecuteAsyncModule ( module )
fn executeAsyncModule(self: *Interpreter, rec: *ModuleRecord) anyerror!void {
    const gc = self.gc_allocator;
    const ast_arena = self.arena_state.allocator();
    const capability = try self.gcNewPromise();

    const cb_ctx = try ast_arena.create(AsyncModCbCtx);
    cb_ctx.* = .{ .interp = self, .rec = rec };
    const on_f = try self.gcNewFunction(.{ .ctx = cb_ctx, .name = "", .call = onAsyncModuleFulfilled });
    defer on_f.deinit();
    const on_r = try self.gcNewFunction(.{ .ctx = cb_ctx, .name = "", .call = onAsyncModuleRejected });
    defer on_r.deinit();
    try self.subscribePromise(capability, on_f, on_r, null);

    if (try @import("interpreter_runtime.zig").tryRunAsyncModuleBytecode(self, rec.env.?, rec.stmts, capability)) {
        capability.deinit();
        return;
    }
    if (self.compile_options.use_bytecode_vm) return error.UnsupportedSyntax;

    const fs = try gc.create(FiberState);
    fs.* = .{
        .is_generator = false,
        .is_async = true,
        .interp = self,
        .fiber = undefined,
        .fnode = undefined,
        .closure_env = rec.env.?,
        .this_value = JSValue.UNDEFINED,
        .private_ctx = null,
        .args = &.{},
        .promise = capability,
        .module_record = rec,
    };
    fs.fiber = try fiber_mod.Fiber.init(gc, asyncModuleFiberEntry, fs);
    try self.gcTrackFiberState(fs);
    try self.resumeFiber(fs);
}

/// ECMA-262 16.2.1.5.2.6 GatherAvailableAncestors ( module, execList )
fn gatherAvailableAncestors(
    gc: Allocator,
    module: *ModuleRecord,
    exec_list: *std.ArrayListUnmanaged(*ModuleRecord),
) anyerror!void {
    for (module.async_parent_modules.items) |m| {
        var already_in = false;
        for (exec_list.items) |em| {
            if (em == m) {
                already_in = true;
                break;
            }
        }
        if (already_in) continue;
        const root = m.cycle_root orelse m;
        if (root.eval_error != null) continue;
        if (m.state != .evaluating_async or m.pending_async_deps == 0) continue;
        m.pending_async_deps -= 1;
        if (m.pending_async_deps == 0) {
            try exec_list.append(gc, m);
            if (!m.has_tla) {
                try gatherAvailableAncestors(gc, m, exec_list);
            }
        }
    }
}

fn compareAsyncEvalOrder(_: void, a: *ModuleRecord, b: *ModuleRecord) bool {
    const ao = a.async_eval_order orelse std.math.maxInt(u64);
    const bo = b.async_eval_order orelse std.math.maxInt(u64);
    return ao < bo;
}

/// ECMA-262 16.2.1.5.2.4 AsyncModuleExecutionFulfilled ( module )
fn asyncModuleExecutionFulfilled(self: *Interpreter, module: *ModuleRecord) anyerror!void {
    if (module.state == .evaluated) return;
    module.state = .evaluated;
    if (module.top_level_capability) |tlc| {
        try self.resolvePromise(tlc, JSValue.UNDEFINED);
    }

    const gc = self.gc_allocator;
    var exec_list: std.ArrayListUnmanaged(*ModuleRecord) = .empty;
    defer exec_list.deinit(gc);
    try gatherAvailableAncestors(gc, module, &exec_list);

    std.mem.sort(*ModuleRecord, exec_list.items, {}, compareAsyncEvalOrder);

    for (exec_list.items) |m| {
        if (m.state == .evaluated or (m.cycle_root orelse m).eval_error != null) continue;
        if (m.has_tla) {
            try executeAsyncModule(self, m);
        } else {
            execModuleStatements(self, m) catch |err0| {
                const err = self.throwIfGap(err0);
                if (err != error.JsThrow) return err;
                const ex = self.pending_exception orelse JSValue.UNDEFINED;
                self.pending_exception = null;
                defer ex.deinit();
                try asyncModuleExecutionRejected(self, m, ex);
                continue;
            };
            m.state = .evaluated;
            if (m.top_level_capability) |tlc| {
                try self.resolvePromise(tlc, JSValue.UNDEFINED);
            }
        }
    }
}

/// ECMA-262 16.2.1.5.2.5 AsyncModuleExecutionRejected ( module, error )
fn asyncModuleExecutionRejected(self: *Interpreter, module: *ModuleRecord, err_val: JSValue) anyerror!void {
    if (module.state == .evaluated) return;
    module.state = .evaluated;
    if (module.eval_error) |old| old.deinit();
    module.eval_error = err_val.retain();
    if (module.top_level_capability) |tlc| {
        try self.rejectPromiseValue(tlc, err_val);
    }
    for (module.async_parent_modules.items) |parent| {
        try asyncModuleExecutionRejected(self, parent, err_val);
    }
}

/// Executes a single module's top-level statements (sync or inside an async fiber).
fn execModuleStatements(self: *Interpreter, rec: *ModuleRecord) anyerror!void {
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
    const ran_bytecode: bool = if (self.compile_options.use_bytecode_vm) blk_vm: {
        if (rec.has_tla) {
            self.tw_fallbacks.module_tla += 1;
            break :blk_vm false;
        }
        break :blk_vm @import("interpreter_runtime.zig").tryRunModuleBytecode(self, env, rec.stmts) catch |err| {
            eval_err = err;
            break :blk_vm true;
        };
    } else false;
    if (!ran_bytecode) for (rec.stmts) |stmt| {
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
    };

    if (env.disposables.items.len > 0) {
        if (eval_err) |err0| {
            const err = self.throwIfGap(err0);
            if (err == error.JsThrow) {
                const thrown = self.pending_exception orelse JSValue.UNDEFINED;
                self.pending_exception = null;
                const dc = try interpreter_stmt.disposeResources(self, env, .{ .thrown = thrown });
                dc.value.deinit();
            } else {
                const dc = interpreter_stmt.disposeResources(self, env, .{ .completion = Completion{ .empty = true } }) catch null;
                if (dc) |c| c.value.deinit();
                return err;
            }
        } else {
            const dc = try interpreter_stmt.disposeResources(self, env, .{ .completion = Completion{ .empty = true } });
            dc.value.deinit();
        }
    } else if (eval_err) |err| {
        return err;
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
