//! Step 5 Phase C batch 8: the statement/hoisting/loop cluster --
//! evalStatement and its whole family: program/body evaluation, the
//! var/lexical hoisting pre-passes, and while/do-while/for(-in/-of
//! dispatch) loop evaluation. Split out of interpreter.zig; see
//! z-interpreter-refactor.md.

const std = @import("std");
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;
const zparser = @import("zparser");
const zstatements = @import("zstatements");
const zfunctions = @import("zfunctions");

const coercion = @import("coercion.zig");
const builtin_helpers = @import("builtin_helpers.zig");
const property_desc = @import("property_desc.zig");
const error_builtins = @import("error_builtins.zig");

const interpreter_mod = @import("interpreter.zig");
const Interpreter = interpreter_mod.Interpreter;
const Environment = interpreter_mod.Environment;
const Completion = interpreter_mod.Completion;

/// Everything a statement can do, flattened into one value: the
/// Completion channel (normal/return/break/continue) and the JsThrow
/// channel. This is the merge point try/finally hangs on.
pub const Outcome = union(enum) {
    completion: Completion,
    thrown: JSValue,
};

fn isConstLike(kind: zstatements.VariableKind) bool {
    return kind == .@"const" or kind == .using or kind == .await_using;
}

fn isUsingKind(kind: zstatements.VariableKind) bool {
    return kind == .using or kind == .await_using;
}

/// ECMA-262 AddDisposableResource / CreateDisposableResource / GetDisposeMethod.
pub fn addDisposableResource(self: *Interpreter, env: *Environment, value: JSValue, is_async: bool) anyerror!void {
    if (!is_async) {
        if (value.isNull() or value.isUndefined()) return;
        if (!builtin_helpers.isObjectLike(value)) {
            return self.throwError(.type_error, "Value is not an object", .{});
        }
        const sym = self.symbol_dispose orelse return self.throwError(.type_error, "Symbol.dispose is not defined", .{});
        const key = try self.encodeKey(sym);
        defer self.gc_allocator.free(key);
        const method = try self.getProperty(value, key);
        errdefer method.deinit();
        if (method.isUndefined() or method.isNull()) {
            return self.throwError(.type_error, "Object is not disposable", .{});
        }
        if (!property_desc.isCallable(method)) {
            return self.throwError(.type_error, "Symbol.dispose is not a function", .{});
        }
        try env.disposables.append(self.gc_allocator, .{
            .value = value.retain(),
            .method = method,
            .hint = .sync,
        });
        return;
    }

    if (value.isNull() or value.isUndefined()) {
        try env.disposables.append(self.gc_allocator, .{
            .value = JSValue.UNDEFINED,
            .method = JSValue.UNDEFINED,
            .hint = .dummy,
        });
        return;
    }
    if (!builtin_helpers.isObjectLike(value)) {
        return self.throwError(.type_error, "Value is not an object", .{});
    }
    const async_sym = self.symbol_async_dispose orelse return self.throwError(.type_error, "Symbol.asyncDispose is not defined", .{});
    const async_key = try self.encodeKey(async_sym);
    defer self.gc_allocator.free(async_key);
    const async_method = try self.getProperty(value, async_key);
    if (!async_method.isUndefined() and !async_method.isNull()) {
        errdefer async_method.deinit();
        if (!property_desc.isCallable(async_method)) {
            return self.throwError(.type_error, "Symbol.asyncDispose is not a function", .{});
        }
        try env.disposables.append(self.gc_allocator, .{
            .value = value.retain(),
            .method = async_method,
            .hint = .async_method,
        });
        return;
    }
    async_method.deinit();

    const sync_sym = self.symbol_dispose orelse return self.throwError(.type_error, "Symbol.dispose is not defined", .{});
    const sync_key = try self.encodeKey(sync_sym);
    defer self.gc_allocator.free(sync_key);
    const sync_method = try self.getProperty(value, sync_key);
    errdefer sync_method.deinit();
    if (sync_method.isUndefined() or sync_method.isNull()) {
        return self.throwError(.type_error, "Object is not disposable", .{});
    }
    if (!property_desc.isCallable(sync_method)) {
        return self.throwError(.type_error, "Symbol.dispose is not a function", .{});
    }
    try env.disposables.append(self.gc_allocator, .{
        .value = value.retain(),
        .method = sync_method,
        .hint = .sync_fallback,
    });
}

fn recordDisposalThrow(self: *Interpreter, outcome: *Outcome, caught: JSValue) anyerror!void {
    switch (outcome.*) {
        .thrown => |prev| {
            const sup = error_builtins.newSuppressedError(self, caught, prev, "An error was suppressed during disposal") catch |alloc_err| {
                caught.deinit();
                return alloc_err;
            };
            caught.deinit();
            prev.deinit();
            outcome.* = .{ .thrown = sup };
        },
        .completion => |c| {
            c.value.deinit();
            outcome.* = .{ .thrown = caught };
        },
    }
}

/// ECMA-262 DisposeResources(env.[[DisposeCapability]], completion).
/// Pops resources LIFO directly from `env.disposables` so any remaining
/// entries stay GC-reachable across `awaitValue` suspensions.
fn deinitOutcome(outcome: Outcome) void {
    switch (outcome) {
        .completion => |c| c.value.deinit(),
        .thrown => |ex| ex.deinit(),
    }
}

fn deliver(self: *Interpreter, outcome: Outcome) anyerror!Completion {
    return switch (outcome) {
        .completion => |c| c,
        .thrown => |ex| self.throwValue(ex),
    };
}

pub fn disposeResources(self: *Interpreter, env: *Environment, initial_outcome: Outcome) anyerror!Completion {
    if (env.disposables.items.len == 0) return deliver(self, initial_outcome);

    var outcome = initial_outcome;
    var outcome_owned = true;
    errdefer if (outcome_owned) deinitOutcome(outcome);

    var needs_await = false;
    var has_awaited = false;

    while (env.disposables.pop()) |entry| {
        defer {
            entry.value.deinit();
            entry.method.deinit();
        }
        switch (entry.hint) {
            .dummy => {
                needs_await = true;
            },
            .sync => {
                const call_res = self.callValue(entry.method, entry.value, &.{}, "dispose");
                if (call_res) |r| {
                    r.deinit();
                } else |err0| {
                    const err = self.throwIfGap(err0);
                    if (err != error.JsThrow) return err;
                    const caught = self.pending_exception orelse JSValue.UNDEFINED;
                    self.pending_exception = null;
                    try recordDisposalThrow(self, &outcome, caught);
                }
            },
            .sync_fallback => {
                needs_await = true;
                const call_res = self.callValue(entry.method, entry.value, &.{}, "dispose");
                if (call_res) |r| {
                    r.deinit();
                    if (self.current_fiber) |fs| {
                        has_awaited = true;
                        const aw = self.awaitValue(fs, JSValue.UNDEFINED) catch |err0| {
                            const err = self.throwIfGap(err0);
                            if (err != error.JsThrow) return err;
                            const caught = self.pending_exception orelse JSValue.UNDEFINED;
                            self.pending_exception = null;
                            try recordDisposalThrow(self, &outcome, caught);
                            continue;
                        };
                        aw.deinit();
                    }
                } else |err0| {
                    const err = self.throwIfGap(err0);
                    if (err != error.JsThrow) return err;
                    const caught = self.pending_exception orelse JSValue.UNDEFINED;
                    self.pending_exception = null;
                    try recordDisposalThrow(self, &outcome, caught);
                }
            },
            .async_method => {
                needs_await = true;
                const call_res = self.callValue(entry.method, entry.value, &.{}, "asyncDispose");
                if (call_res) |r| {
                    defer r.deinit();
                    if (self.current_fiber) |fs| {
                        has_awaited = true;
                        const aw = self.awaitValue(fs, r) catch |err0| {
                            const err = self.throwIfGap(err0);
                            if (err != error.JsThrow) return err;
                            const caught = self.pending_exception orelse JSValue.UNDEFINED;
                            self.pending_exception = null;
                            try recordDisposalThrow(self, &outcome, caught);
                            continue;
                        };
                        aw.deinit();
                    }
                } else |err0| {
                    const err = self.throwIfGap(err0);
                    if (err != error.JsThrow) return err;
                    const caught = self.pending_exception orelse JSValue.UNDEFINED;
                    self.pending_exception = null;
                    try recordDisposalThrow(self, &outcome, caught);
                }
            },
        }
    }

    if (needs_await and !has_awaited) {
        if (self.current_fiber) |fs| {
            if (self.awaitValue(fs, JSValue.UNDEFINED)) |aw| {
                aw.deinit();
            } else |err0| {
                const err = self.throwIfGap(err0);
                if (err != error.JsThrow) return err;
                const caught = self.pending_exception orelse JSValue.UNDEFINED;
                self.pending_exception = null;
                try recordDisposalThrow(self, &outcome, caught);
            }
        }
    }

    outcome_owned = false;
    return deliver(self, outcome);
}

pub fn hoistVarScope(self: *Interpreter, env: *Environment, stmts: []const *zstatements.Statement) anyerror!void {
    for (stmts) |stmt| try self.hoistVarsInStatement(env, stmt);
}

pub fn hoistVarsInStatement(self: *Interpreter, env: *Environment, stmt: *zstatements.Statement) anyerror!void {
    switch (stmt.data) {
        .variable => |v| if (v.kind == .@"var") {
            for (v.declarators) |decl| try self.hoistVarPattern(env, decl.pattern);
        },
        .block => |stmts| try self.hoistVarScope(env, stmts),
        .if_stmt => |s| {
            try self.hoistVarsInStatement(env, s.consequent);
            if (s.alternate) |alt| try self.hoistVarsInStatement(env, alt);
        },
        .while_stmt => |s| try self.hoistVarsInStatement(env, s.body),
        .do_while => |s| try self.hoistVarsInStatement(env, s.body),
        .for_stmt => |s| {
            switch (s.head) {
                .c_style => |head| if (head.init) |init_clause| {
                    switch (init_clause) {
                        .decl => |d| if (d.kind == .@"var") {
                            for (d.declarators) |decl| try self.hoistVarPattern(env, decl.pattern);
                        },
                        .expr => {},
                    }
                },
                .for_in => |head| try self.hoistVarForBinding(env, head.binding),
                .for_of => |head| try self.hoistVarForBinding(env, head.binding),
            }
            try self.hoistVarsInStatement(env, s.body);
        },
        .labelled => |s| try self.hoistVarsInStatement(env, s.body),
        .try_stmt => |s| {
            try self.hoistVarsInStatement(env, s.block);
            if (s.handler) |h| try self.hoistVarsInStatement(env, h.body);
            if (s.finalizer) |fin| try self.hoistVarsInStatement(env, fin);
        },
        .switch_stmt => |s| for (s.cases) |case| {
            for (case.consequent) |cs| try self.hoistVarsInStatement(env, cs);
        },
        .with_stmt => |s| try self.hoistVarsInStatement(env, s.body),
        // `export var x = ...` must hoist like its bare declaration.
        .export_decl => |e| switch (e) {
            .declaration => |inner| try self.hoistVarsInStatement(env, inner),
            else => {},
        },
        else => {},
    }
}

pub fn hoistVarForBinding(self: *Interpreter, env: *Environment, binding: zstatements.ForBinding) anyerror!void {
    switch (binding) {
        .declared => |d| if (d.kind == .@"var") try self.hoistVarPattern(env, d.pattern),
        .existing, .existing_pattern => {},
    }
}

/// Defines every name a var declarator's pattern binds as undefined,
/// unless this env already has it (parameters, earlier vars).
pub fn hoistVarPattern(self: *Interpreter, env: *Environment, pattern: *const zstatements.BindingPattern) anyerror!void {
    const arena = self.gc_allocator;
    switch (pattern.*) {
        .identifier => |id| {
            if (self.global_var_env == env) {
                const had_own = if (self.global_object) |go| go.asObject().value.getOwnRecord(id.name) != null else false;
                _ = self.eval_var_names.remove(id.name);
                if (!env.containsBinding(id.name)) {
                    const init_v: JSValue = if (self.global_object) |go|
                        if (go.asObject().value.getOwnRecord(id.name)) |rec|
                            (if (rec.isAccessor()) JSValue.UNDEFINED else rec.value.retain())
                        else if (self.global_env.getLocalBinding(id.name)) |gv|
                            gv.retain()
                        else
                            JSValue.UNDEFINED
                    else
                        JSValue.UNDEFINED;
                    try env.define(arena, id.name, init_v);
                }
                if (!had_own) {
                    try markGlobalVarName(self, env, id.name);
                }
            } else if (!env.containsBinding(id.name)) {
                try env.define(arena, id.name, JSValue.UNDEFINED);
            }
        },
        .array => |arr| {
            for (arr.elements) |maybe_el| {
                if (maybe_el) |el| try self.hoistVarPattern(env, el.pattern);
            }
            if (arr.rest) |r| try self.hoistVarPattern(env, r);
        },
        .object => |obj| {
            for (obj.properties) |p| try self.hoistVarPattern(env, p.value);
            if (obj.rest) |r| {
                if (self.global_var_env == env) {
                    if (self.global_object) |go| {
                        if (go.asObject().value.getOwnRecordMut(r.name)) |rec| {
                            rec.descriptor.configurable = false;
                        }
                    }
                    _ = self.eval_var_names.remove(r.name);
                    if (!env.containsBinding(r.name)) {
                        const init_v: JSValue = if (self.global_object) |go|
                            if (go.asObject().value.getOwnRecord(r.name)) |rec|
                                (if (rec.isAccessor()) JSValue.UNDEFINED else rec.value.retain())
                            else if (self.global_env.getLocalBinding(r.name)) |gv|
                                gv.retain()
                            else
                                JSValue.UNDEFINED
                        else
                            JSValue.UNDEFINED;
                        try env.define(arena, r.name, init_v);
                    }
                    try markGlobalVarName(self, env, r.name);
                } else if (!env.containsBinding(r.name)) {
                    try env.define(arena, r.name, JSValue.UNDEFINED);
                }
            }
        },
    }
}

/// Records `name` as a real (non-configurable) own property of the
/// global object -- but ONLY when `env` is script_env itself, i.e. this
/// is a genuine top-level `var`/function declaration, not one nested in
/// a function body or block scope (those never reach script_env: blocks
/// get their own child env, and function calls hoist into their own
/// call env). See `global_var_names`'s doc comment for why this can't
/// just be derived from `env.bindings` directly.
fn markGlobalVarName(self: *Interpreter, env: *Environment, name: []const u8) anyerror!void {
    if (self.global_var_env == env) {
        try self.global_var_names.put(self.gc_allocator, name, {});
    }
}

/// Same DIRECT-statements-only scope as `hoistLexical` (mirrors every
/// branch that would actually touch `env`): true if this StatementList
/// itself introduces a function/class/let/const name. Lets `.block`
/// skip allocating a child Environment when the answer is false --
/// with nothing to bind, `hoistLexical`'s own redeclaration check
/// (`checkVarNotShadowingLexical`) is vacuously a no-op (the block's
/// own tdz map would stay empty regardless), so reusing the parent env
/// changes nothing observable. statement-completion-value-leak.md
/// Parte B2: every block-bodied loop iteration otherwise leaks one
/// Environment forever (never freed -- `collectGarbage()` is not
/// wired into any real execution path).
fn blockDeclaresLexically(stmts: []const *zstatements.Statement) bool {
    for (stmts) |stmt| {
        switch (stmt.data) {
            .function_declaration, .class_declaration => return true,
            .variable => |v| if (v.kind != .@"var") return true,
            .export_decl => |e| switch (e) {
                .declaration => |inner| if (blockDeclaresLexically(&.{inner})) return true,
                else => {},
            },
            else => {},
        }
    }
    return false;
}

/// The per-StatementList lexical pre-pass, over DIRECT statements
/// only (nested blocks get their own on entry). Function declarations
/// hoist fully (mutual recursion, call-before-declaration);
/// let/const/class names enter the TDZ; duplicate declarations in the
/// same scope are the real "already been declared" SyntaxError
/// (catchable here since this engine has no parse-time scope
/// analysis).
pub fn hoistLexical(self: *Interpreter, env: *Environment, stmts: []const *zstatements.Statement) anyerror!void {
    const arena = self.gc_allocator;
    for (stmts) |stmt| {
        switch (stmt.data) {
            .function_declaration => |ptr| {
                const fnode = zfunctions.asFunctionNode(ptr);
                const name = fnode.kind.function_decl.name;
                // `let f; function f() {}` is the real SyntaxError;
                // f-over-f or f-over-var stays legal (later wins).
                if (env.tdz.contains(name) or env.indirect_bindings.contains(name)) {
                    return self.throwError(.syntax_error, "Identifier '{s}' has already been declared", .{name});
                }
                const value = try self.makeClosure(env, @ptrCast(fnode));
                if (self.global_var_env == env) {
                    if (self.global_object) |go| {
                        const go_obj = &go.asObject().value;
                        if (go_obj.getOwnRecordMut(name)) |rec| {
                            if (rec.descriptor.configurable) {
                                _ = try self.deleteObjectProperty(go, name);
                            } else {
                                const old = rec.value;
                                rec.value = value.retain();
                                old.deinit();
                            }
                        }
                    }
                    _ = self.eval_var_names.remove(name);
                }
                try env.define(arena, name, value);
                try markGlobalVarName(self, env, name);
            },
            .variable => |v| {
                if (v.kind == .@"var") {
                    // Bindings come from the var pre-pass; here vars
                    // only participate in the redeclaration check
                    // (`let x; var x;` is the real SyntaxError).
                    for (v.declarators) |decl| try checkVarNotShadowingLexical(self, env, decl.pattern);
                    continue;
                }
                for (v.declarators) |decl| try self.markPatternTDZ(env, decl.pattern);
                if (isConstLike(v.kind)) {
                    for (v.declarators) |decl| try self.markPatternConst(env, decl.pattern);
                }
            },
            .class_declaration => |ptr| {
                const cnode = zfunctions.asClassNode(ptr);
                const name = cnode.name.?;
                if (env.declaresLocally(name) and !(self.global_var_env == env and self.eval_var_names.contains(name))) {
                    return self.throwError(.syntax_error, "Identifier '{s}' has already been declared", .{name});
                }
                if (self.global_var_env == env and self.eval_var_names.remove(name)) {
                    if (env.removeBinding(name)) |old_b| {
                        try self.global_env.define(arena, name, old_b.value);
                    }
                }
                try env.markTDZ(arena, name);
            },
            // `export function f() {}` hoists exactly like the bare
            // declaration (call-before-declaration inside the module).
            .export_decl => |e| switch (e) {
                .declaration => |inner| try self.hoistLexical(env, &.{inner}),
                else => {},
            },
            else => {},
        }
    }
}

/// Marks each identifier of `pattern` as immutable in `env` -- same
/// walk as `markPatternTDZ` but without the redeclaration check
/// (`markPatternTDZ` already did that for this exact pattern, when
/// this is called right after it; the for-loop call sites don't need
/// it either, since `bindPattern` already defined the name fresh in a
/// brand-new env there). immutable-bindings.md.
pub fn markPatternConst(self: *Interpreter, env: *Environment, pattern: *const zstatements.BindingPattern) anyerror!void {
    const arena = self.gc_allocator;
    switch (pattern.*) {
        .identifier => |id| try env.markConst(arena, id.name),
        .array => |arr| {
            for (arr.elements) |maybe_el| {
                if (maybe_el) |el| try self.markPatternConst(env, el.pattern);
            }
            if (arr.rest) |r| try self.markPatternConst(env, r);
        },
        .object => |obj| {
            for (obj.properties) |p| try self.markPatternConst(env, p.value);
            if (obj.rest) |r| try env.markConst(arena, r.name);
        },
    }
}

pub fn markPatternTDZ(self: *Interpreter, env: *Environment, pattern: *const zstatements.BindingPattern) anyerror!void {
    const arena = self.gc_allocator;
    switch (pattern.*) {
        .identifier => |id| {
            if (env.declaresLocally(id.name) and !(self.global_var_env == env and self.eval_var_names.contains(id.name))) {
                return self.throwError(.syntax_error, "Identifier '{s}' has already been declared", .{id.name});
            }
            if (self.global_var_env == env and self.eval_var_names.remove(id.name)) {
                if (env.removeBinding(id.name)) |old_b| {
                    try self.global_env.define(arena, id.name, old_b.value);
                }
            }
            try env.markTDZ(arena, id.name);
        },
        .array => |arr| {
            for (arr.elements) |maybe_el| {
                if (maybe_el) |el| try self.markPatternTDZ(env, el.pattern);
            }
            if (arr.rest) |r| try self.markPatternTDZ(env, r);
        },
        .object => |obj| {
            for (obj.properties) |p| try self.markPatternTDZ(env, p.value);
            if (obj.rest) |r| {
                if (env.declaresLocally(r.name) and !(self.global_var_env == env and self.eval_var_names.contains(r.name))) {
                    return self.throwError(.syntax_error, "Identifier '{s}' has already been declared", .{r.name});
                }
                if (self.global_var_env == env and self.eval_var_names.remove(r.name)) {
                    if (env.removeBinding(r.name)) |old_b| {
                        try self.global_env.define(arena, r.name, old_b.value);
                    }
                }
                try env.markTDZ(arena, r.name);
            }
        },
    }
}

fn checkVarNotShadowingLexical(self: *Interpreter, env: *Environment, pattern: *const zstatements.BindingPattern) anyerror!void {
    switch (pattern.*) {
        .identifier => |id| if (env.tdz.contains(id.name)) {
            return self.throwError(.syntax_error, "Identifier '{s}' has already been declared", .{id.name});
        },
        .array => |arr| {
            for (arr.elements) |maybe_el| {
                if (maybe_el) |el| try checkVarNotShadowingLexical(self, env, el.pattern);
            }
            if (arr.rest) |r| try checkVarNotShadowingLexical(self, env, r);
        },
        .object => |obj| {
            for (obj.properties) |p| try checkVarNotShadowingLexical(self, env, p.value);
            if (obj.rest) |r| if (env.tdz.contains(r.name)) {
                return self.throwError(.syntax_error, "Identifier '{s}' has already been declared", .{r.name});
            };
        },
    }
}
