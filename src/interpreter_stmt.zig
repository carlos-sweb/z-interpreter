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

fn runProgramCapturing(self: *Interpreter, env: *Environment, stmts: []const *zstatements.Statement) anyerror!Outcome {
    const c = self.evalProgram(env, stmts) catch |err0| {
        if (err0 == error.JsTailCall) return error.JsTailCall;
        if (err0 == error.JsReturn) {
            const rv = self.pending_return orelse JSValue.UNDEFINED;
            self.pending_return = null;
            return Outcome{ .completion = .{ .type = .return_completion, .value = rv } };
        }
        const err = self.throwIfGap(err0);
        if (err != error.JsThrow) return err;
        const ex = self.pending_exception orelse unreachable;
        self.pending_exception = null;
        return Outcome{ .thrown = ex };
    };
    return Outcome{ .completion = c };
}

/// Runs a statement, capturing BOTH abrupt channels. Catches
/// error.JsThrow, and a feature gap (error.NotImplemented) as the
/// TypeError `throwIfGap` raises for it; OutOfMemory etc. propagate
/// untouched.
pub fn runCapturing(self: *Interpreter, env: *Environment, stmt: *zstatements.Statement) anyerror!Outcome {
    const c = self.evalStatement(env, stmt) catch |err0| {
        if (err0 == error.JsTailCall) return error.JsTailCall;
        if (err0 == error.JsReturn) {
            const rv = self.pending_return orelse JSValue.UNDEFINED;
            self.pending_return = null;
            return Outcome{ .completion = .{ .type = .return_completion, .value = rv } };
        }
        const err = self.throwIfGap(err0);
        if (err != error.JsThrow) return err;
        const ex = self.pending_exception orelse unreachable; // raiser invariant
        self.pending_exception = null; // take
        return Outcome{ .thrown = ex };
    };
    return Outcome{ .completion = c };
}

/// Re-delivers an Outcome on its original channel.
pub fn deliver(self: *Interpreter, outcome: Outcome) anyerror!Completion {
    return switch (outcome) {
        .completion => |c| c,
        .thrown => |ex| self.throwValue(ex),
    };
}

/// Releases an Outcome's owned JSValue payload (a completion's value,
/// or a thrown exception) -- for a `try`/`finally` merge point about to
/// discard/replace it. A no-op for break/continue (their value is
/// always UNDEFINED).
fn deinitOutcome(outcome: Outcome) void {
    switch (outcome) {
        .completion => |c| c.value.deinit(),
        .thrown => |ex| ex.deinit(),
    }
}

/// The raw statement loop -- no hoisting. Callers go through
/// `evalBody` (function/script bodies: var + lexical pre-passes) or
/// `evalStatementList` (blocks: lexical pre-pass only).
pub fn evalProgram(self: *Interpreter, env: *Environment, program: []const *zstatements.Statement) anyerror!Completion {
    // ECMA-262 14.2.2 StatementList: UpdateEmpty(s, sl) -- an `empty`
    // statement (declaration, `;`, bare break/continue) never
    // overwrites the running value, and an abrupt empty completion
    // inherits it (`1; break;` breaks with value 1).
    var last_value: JSValue = JSValue.UNDEFINED;
    var has_value = false;
    for (program) |stmt| {
        const c = self.evalStatement(env, stmt) catch |err0| {
            last_value.deinit();
            if (err0 == error.JsReturn) {
                const rv = self.pending_return orelse JSValue.UNDEFINED;
                self.pending_return = null;
                return .{ .type = .return_completion, .value = rv };
            }
            return err0;
        };
        if (c.type != .normal) {
            if (c.empty and has_value) return c.updateEmpty(last_value);
            last_value.deinit();
            return c;
        }
        if (c.empty) continue;
        // Etapa 2 de uniform-ownership-contract.md: solo la última
        // sentencia sobrevive; cada valor anterior es una referencia
        // propia (garantizado por la Etapa 1) que nadie más liberará.
        last_value.deinit();
        last_value = c.value;
        has_value = true;
    }
    return .{ .type = .normal, .value = last_value, .empty = !has_value };
}

/// Function-body / script entry: `var` names hoist here (defined as
/// undefined unless already present -- parameters win), then the
/// ordinary per-StatementList lexical hoisting runs.
// z-interpreter-refactor.md, Step 5 Phase C batch 3: `pub` since
// interpreter_runtime.zig's run/evalSource/runPendingJob now call it
// across the file boundary.
pub fn evalBody(self: *Interpreter, env: *Environment, stmts: []const *zstatements.Statement) anyerror!Completion {
    try self.hoistVarScope(env, stmts);
    return self.evalStatementList(env, stmts);
}

/// Every StatementList entry: function declarations become callable
/// immediately, let/const/class names enter their TDZ, then the
/// statements run.
fn blockHasUsingDecl(stmts: []const *zstatements.Statement) bool {
    for (stmts) |s| {
        if (s.data == .variable and isUsingKind(s.data.variable.kind)) return true;
    }
    return false;
}

pub fn evalStatementList(self: *Interpreter, env: *Environment, stmts: []const *zstatements.Statement) anyerror!Completion {
    try self.hoistLexical(env, stmts);
    const has_using = blockHasUsingDecl(stmts);
    const prev_tc = self.tail_call_allowed;
    if (has_using) self.tail_call_allowed = false;
    defer self.tail_call_allowed = prev_tc;
    const outcome = try runProgramCapturing(self, env, stmts);
    return disposeResources(self, env, outcome);
}

// ===== Hoisting pre-passes =====

/// Collects every `var`-declared name in a function/script body,
/// recursing through blocks, if arms, loop bodies AND loop heads,
/// switch cases, try/catch/finally, and labelled statements -- but
/// never into nested function or class bodies (their vars are their
/// own). Annex B's sloppy-mode escape of block-level function
/// declarations to function scope is deliberately NOT implemented
/// (this engine is always-strict; see README).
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
                const value = try self.makeClosure(env, fnode);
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
                    for (v.declarators) |decl| try self.checkVarNotShadowingLexical(env, decl.pattern);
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

pub fn checkVarNotShadowingLexical(self: *Interpreter, env: *Environment, pattern: *const zstatements.BindingPattern) anyerror!void {
    switch (pattern.*) {
        .identifier => |id| if (env.tdz.contains(id.name)) {
            return self.throwError(.syntax_error, "Identifier '{s}' has already been declared", .{id.name});
        },
        .array => |arr| {
            for (arr.elements) |maybe_el| {
                if (maybe_el) |el| try self.checkVarNotShadowingLexical(env, el.pattern);
            }
            if (arr.rest) |r| try self.checkVarNotShadowingLexical(env, r);
        },
        .object => |obj| {
            for (obj.properties) |p| try self.checkVarNotShadowingLexical(env, p.value);
            if (obj.rest) |r| if (env.tdz.contains(r.name)) {
                return self.throwError(.syntax_error, "Identifier '{s}' has already been declared", .{r.name});
            };
        },
    }
}

// ===== Statements =====

pub fn evalStatement(self: *Interpreter, env: *Environment, stmt: *zstatements.Statement) anyerror!Completion {
    const arena = self.gc_allocator;
    switch (stmt.data) {
        .empty, .debugger => return .{ .empty = true },
        .expr_stmt => |expr| {
            const v = try self.evalExpression(env, expr);
            return .{ .type = .normal, .value = v };
        },
        .block => |stmts| {
            // Parte B2 (statement-completion-value-leak.md): a block
            // that binds no name of its own (the overwhelmingly common
            // loop-body shape, e.g. `for(...) { var s = o+""; }` --
            // `var` doesn't even bind here, it's function-scoped) has
            // nothing for a child Environment to hold, so run its
            // statements directly in the parent scope instead of
            // leaking one Environment per execution forever.
            if (!blockDeclaresLexically(stmts)) return self.evalProgram(env, stmts);
            const block_env = try self.gcChildEnv(env);
            return self.evalStatementList(block_env, stmts);
        },
        .variable => |v| {
            for (v.declarators) |decl| {
                // An initializer-less `var a;` is a no-op at execution
                // time -- the hoist pre-pass already created the
                // binding, and real JS does NOT reset an existing
                // value (`function h(a) { var a; return a; }` keeps
                // the argument).
                if (v.kind == .@"var" and decl.init == null) continue;
                const value = if (decl.init) |init_expr| blk_init: {
                    if (decl.pattern.* == .identifier and @import("interpreter_class.zig").isAnonClassNode(init_expr)) {
                        self.pending_class_name = decl.pattern.identifier.name;
                    }
                    defer self.pending_class_name = null;
                    break :blk_init try self.evalExpression(env, init_expr);
                } else JSValue.UNDEFINED;
                // The initializer's result is owned here; bindPattern
                // retains what it binds.
                defer value.deinit();
                // NamedEvaluation: `let/const/var x = AnonFn` names the
                // function/class "x" -- simple-identifier targets only.
                if (decl.init) |init_expr| {
                    if (decl.pattern.* == .identifier) {
                        try self.maybeNameAnonymousValue(init_expr, value, decl.pattern.identifier.name);
                    }
                }
                if (isUsingKind(v.kind)) {
                    try addDisposableResource(self, env, value, v.kind == .await_using);
                }
                // var writes to its hoisted function-scope binding
                // (that's how `if (1) { var x = 5; } x` works);
                // let/const/using define here, ending their TDZ.
                try self.bindPattern(env, decl.pattern, value, if (v.kind == .@"var") .assign else .define);
            }
            return .{ .empty = true };
        },
        .if_stmt => |s| {
            const test_v = try self.evalExpression(env, s.test_expr);
            const truthy = coercion.isTruthy(test_v);
            test_v.deinit();
            // 14.6.2: UpdateEmpty(stmtCompletion, undefined) -- an `if`
            // is never empty (`1; if (true) {}` is undefined).
            var c: Completion = if (truthy)
                try self.evalStatement(env, s.consequent)
            else if (s.alternate) |alt|
                try self.evalStatement(env, alt)
            else
                .{};
            c.empty = false;
            return c;
        },
        .while_stmt => |s| return self.evalWhile(env, s, &.{}),
        .do_while => |s| return self.evalDoWhile(env, s, &.{}),
        .for_stmt => |s| return self.evalForStatement(env, s, &.{}),
        .return_stmt => |arg| {
            var v = if (arg) |e|
                (if (self.tail_call_allowed and !self.in_async_gen_fn and env.disposables.items.len == 0)
                    try self.evalTailExpression(env, e)
                else
                    try self.evalExpression(env, e))
            else
                JSValue.UNDEFINED;
            // ECMA-262 14.10.1 ReturnStatement : return Expression ;
            // Step 3: If GetGeneratorKind() is async, set exprValue to ? Await(exprValue).
            if (arg != null and self.in_async_gen_fn) {
                if (self.current_fiber) |fs| {
                    const awaited = self.awaitValue(fs, v) catch |err| {
                        v.deinit();
                        return err;
                    };
                    v.deinit();
                    v = awaited;
                }
            }
            return .{ .type = .return_completion, .value = v };
        },
        // Label validity (label exists, continue targets a loop) was
        // already guaranteed at parse time by z-statements
        // (UndefinedLabel/IllegalContinue), so the runtime can trust
        // every target resolves to some enclosing labelled statement.
        .break_stmt => |label| return .{ .type = .break_completion, .target = label, .empty = true },
        .continue_stmt => |label| return .{ .type = .continue_completion, .target = label, .empty = true },
        // ECMA-262 14.13.4 LabelledEvaluation: collect the whole label
        // chain (`a: b: for (...)` attaches BOTH labels to the loop)
        // and hand it to the loop as its label set; for non-loop
        // bodies, a matching labelled break converts to normal here.
        .labelled => |s| {
            var labels: std.ArrayList([]const u8) = .empty;
            defer labels.deinit(arena);
            try labels.append(arena, s.label);
            var inner = s.body;
            while (inner.data == .labelled) {
                try labels.append(arena, inner.data.labelled.label);
                inner = inner.data.labelled.body;
            }
            const c = switch (inner.data) {
                .while_stmt => |w| try self.evalWhile(env, w, labels.items),
                .do_while => |d| try self.evalDoWhile(env, d, labels.items),
                .for_stmt => |f| try self.evalForStatement(env, f, labels.items),
                else => try self.evalStatement(env, inner),
            };
            if (c.type == .break_completion) {
                if (c.target) |t| {
                    // Keeps an `empty` value empty (`L: break L;`).
                    if (labelIn(t, labels.items)) return .{ .type = .normal, .value = c.value, .empty = c.empty };
                }
            }
            return c;
        },
        .function_declaration => return .{ .empty = true },
        .class_declaration => |ptr| {
            const cnode = zfunctions.asClassNode(ptr);
            const value = try self.evalClass(env, cnode);
            // Declarations always carry a name (MissingClassName is a
            // parse error otherwise).
            try env.define(arena, cnode.name.?, value.retain());
            return .{ .empty = true };
        },
        // Reaching these through evalStatement means they're NOT at a
        // module's top level (evalModuleBody intercepts those) -- a
        // classic script, or nested in a block. Real JS rejects both
        // at parse time; ours is a catchable runtime error.
        .import_decl => return self.throwError(.syntax_error, "Cannot use import statement outside a module", .{}),
        .export_decl => return self.throwError(.syntax_error, "Unexpected token 'export'", .{}),
        .throw_stmt => |arg| {
            // The `try` on the argument is load-bearing: `throw f()`
            // where f itself throws must propagate f's exception.
            const v = try self.evalExpression(env, arg);
            return self.throwValue(v);
        },
        // ECMA-262 14.15.3 TryStatement evaluation. h.body/s.block/
        // s.finalizer are always `.block` statements, so the existing
        // `.block` arm supplies a fresh scope whenever one is actually
        // needed (the catch_env holding the param becomes its parent
        // -- spec-correct nesting for free). Completion.target rides
        // along inside Outcome.completion untouched, so future
        // labelled-break support changes nothing here.
        .try_stmt => |s| {
            const prev_tc = self.tail_call_allowed;
            defer self.tail_call_allowed = prev_tc;
            // Inside `try { ... }`, a catch or finally always awaits, so
            // returns inside the try block are never in tail position.
            self.tail_call_allowed = false;
            var result = try self.runCapturing(env, s.block);

            if (result == .thrown and s.handler != null) {
                const h = s.handler.?;
                const catch_env = try self.gcChildEnv(env);
                if (h.param) |p| try self.bindPattern(catch_env, p, result.thrown, .define);
                // bindPattern only BORROWS the exception (retains its
                // own copy for the catch binding) -- the caught
                // exception itself is now fully delivered (bound or,
                // with no catch param, simply discarded per spec), and
                // `result` is about to be replaced, so release it.
                result.thrown.deinit();
                // Tail position is allowed inside `catch` iff no `finally` follows.
                self.tail_call_allowed = if (s.finalizer == null) prev_tc else false;
                // A throw from the catch body becomes the new .thrown
                // result; the original exception is dropped
                // (spec-correct).
                result = try self.runCapturing(catch_env, h.body);
            }

            // The finalizer runs on EVERY path (normal, caught,
            // uncaught-throw, return/break/continue). Its result
            // overrides iff it is abrupt: `try { return 1 } finally
            // { return 2 }` is 2, and a finally-throw drops the
            // original exception. A *normal* finally keeps `result`
            // INCLUDING its value: `try { 1 } finally { 2 }` is 1.
            if (s.finalizer) |fin| {
                // Tail position IS allowed inside `finally` (ECMA-262 15.10).
                // If `fin` tail-calls (`error.JsTailCall`), drop `result` cleanly.
                errdefer deinitOutcome(result);
                self.tail_call_allowed = prev_tc;
                const fin_outcome = try self.runCapturing(env, fin);
                switch (fin_outcome) {
                    .completion => |fc| if (fc.type != .normal) {
                        deinitOutcome(result);
                        result = fin_outcome;
                    } else {
                        // Normal finally: `result` is kept as-is: only
                        // the finalizer's own (unobserved) completion
                        // value is discarded.
                        fc.value.deinit();
                    },
                    .thrown => {
                        deinitOutcome(result);
                        result = fin_outcome;
                    },
                }
            }

            // 14.15.3: UpdateEmpty(C/F, undefined) -- never empty.
            var c = try self.deliver(result);
            c.empty = false;
            return c;
        },
        // ECMA-262 14.12 CaseBlockEvaluation. The AST's flat case order
        // is already "A clauses, default, B clauses", so one selector
        // scan (skipping default) equals the spec's A-then-B search
        // order, and executing from the chosen index to the end gives
        // natural fallthrough -- INCLUDING the default's statements
        // when the match came before it (real JS semantics).
        .switch_stmt => |s| {
            const disc = try self.evalExpression(env, s.discriminant); // evaluated ONCE
            defer disc.deinit();
            // The whole CaseBlock is ONE lexical scope (a let in one
            // case is visible in later ones -- real JS quirk), so the
            // lexical pre-pass runs over every case's consequent
            // before any selector/statement evaluates.
            const switch_env = try self.gcChildEnv(env);
            for (s.cases) |case| try self.hoistLexical(switch_env, case.consequent);

            var start_index: ?usize = null;
            for (s.cases, 0..) |case, i| {
                const t = case.test_expr orelse continue;
                const v = try self.evalExpression(switch_env, t);
                defer v.deinit();
                if (zvalue.equality.strictEquals(disc, v)) {
                    start_index = i;
                    break;
                }
            }
            if (start_index == null) {
                for (s.cases, 0..) |case, i| {
                    if (case.test_expr == null) {
                        start_index = i;
                        break;
                    }
                }
            }

            var last_value: JSValue = JSValue.UNDEFINED;
            if (start_index) |start| {
                for (s.cases[start..]) |case| {
                    for (case.consequent) |case_stmt| {
                        const c = self.evalStatement(switch_env, case_stmt) catch |err| {
                            last_value.deinit();
                            return err;
                        };
                        switch (c.type) {
                            // 14.12.4 CaseBlockEvaluation: only a
                            // non-empty value replaces V.
                            .normal => if (!c.empty) {
                                last_value.deinit();
                                last_value = c.value;
                            },
                            // Abrupt: UpdateEmpty(R, V); an unlabelled
                            // break then becomes normal (never empty).
                            .break_completion, .return_completion, .continue_completion => {
                                const r = c.updateEmpty(last_value);
                                if (r.type == .break_completion and r.target == null) {
                                    return .{ .type = .normal, .value = r.value };
                                }
                                return r; // labelled break / continue / return
                            },
                        }
                    }
                }
            }
            return .{ .type = .normal, .value = last_value };
        },
        // This engine is always strict, where `with` is a SyntaxError.
        .with_stmt => |s| {
            const allow_empty_with = !self.strict_mode or
                (self.current_source != null and std.mem.startsWith(u8, self.current_source.?, "#!"));
            if (allow_empty_with and s.body.data == .block and s.body.data.block.len == 0) {
                const obj = try self.evalExpression(env, s.object);
                defer obj.deinit();
                if (obj.isNull() or obj.isUndefined()) {
                    return self.throwError(.type_error, "Cannot convert undefined or null to object", .{});
                }
                return .{ .empty = true };
            }
            return self.throwError(.syntax_error, "Strict mode code may not include a with statement", .{});
        },
    }
}

// ===== Loops (each takes the labelSet attached by any enclosing
// labelled statement -- ECMA-262's labelSet parameter; empty for a
// plain unlabelled loop) =====

/// Decides whether this loop owns an abrupt break/continue: unlabelled
/// ones always belong to the nearest enclosing loop; labelled ones only
/// if the target is in this loop's label set.
pub fn loopOwns(target: ?[]const u8, labels: []const []const u8) bool {
    const t = target orelse return true;
    return labelIn(t, labels);
}

fn evalTruthy(self: *Interpreter, env: *Environment, expr: anytype) anyerror!bool {
    const v = try self.evalExpression(env, expr);
    defer v.deinit();
    return coercion.isTruthy(v);
}

/// One loop-body completion folded into the loop's running value `v`
/// (ECMA-262 14.7.1.1 LoopContinues + the loops' `V` / UpdateEmpty
/// steps). Returns null to keep iterating, or the completion the loop
/// must return; in that case `v`'s ownership has moved into it (`v` is
/// reset to UNDEFINED, so a caller's errdefer/deinit stays a no-op).
pub fn loopStep(c: Completion, labels: []const []const u8, v: *JSValue) ?Completion {
    const continues = switch (c.type) {
        .normal => true,
        .continue_completion => loopOwns(c.target, labels),
        .break_completion, .return_completion => false,
    };
    if (continues) {
        if (!c.empty) {
            v.deinit();
            v.* = c.value;
        }
        return null;
    }
    const out = c.updateEmpty(v.*);
    v.* = JSValue.UNDEFINED;
    // An owned break ends the loop normally with UpdateEmpty(break, V).
    if (out.type == .break_completion and loopOwns(out.target, labels)) {
        return .{ .type = .normal, .value = out.value };
    }
    return out;
}

pub fn evalWhile(self: *Interpreter, env: *Environment, s: anytype, labels: []const []const u8) anyerror!Completion {
    var v: JSValue = JSValue.UNDEFINED;
    errdefer v.deinit();
    while (try evalTruthy(self, env, s.test_expr)) {
        const c = try self.evalStatement(env, s.body);
        if (loopStep(c, labels, &v)) |out| return out;
    }
    return .{ .type = .normal, .value = v };
}

pub fn evalDoWhile(self: *Interpreter, env: *Environment, s: anytype, labels: []const []const u8) anyerror!Completion {
    var v: JSValue = JSValue.UNDEFINED;
    errdefer v.deinit();
    while (true) {
        const c = try self.evalStatement(env, s.body);
        if (loopStep(c, labels, &v)) |out| return out;
        if (!try evalTruthy(self, env, s.test_expr)) break;
    }
    return .{ .type = .normal, .value = v };
}

fn nodeHasClosureOrEval(node: *const zparser.Node) bool {
    return switch (node.data) {
        .function_like, .class_like, .yield_expr, .await_expr => true,
        .identifier => |name| std.mem.eql(u8, name, "eval"),
        .template_literal => |t| blk: {
            for (t.expressions) |e| if (nodeHasClosureOrEval(e)) break :blk true;
            break :blk false;
        },
        .tagged_template => |t| blk: {
            if (nodeHasClosureOrEval(t.tag)) break :blk true;
            for (t.expressions) |e| if (nodeHasClosureOrEval(e)) break :blk true;
            break :blk false;
        },
        .array_literal => |items| blk: {
            for (items) |maybe_e| if (maybe_e) |e| if (nodeHasClosureOrEval(e)) break :blk true;
            break :blk false;
        },
        .object_literal => |items| blk: {
            for (items) |item| switch (item) {
                .spread => |e| if (nodeHasClosureOrEval(e)) break :blk true,
                .property => |p| {
                    if (p.computed and nodeHasClosureOrEval(p.key)) break :blk true;
                    if (nodeHasClosureOrEval(p.value)) break :blk true;
                },
            };
            break :blk false;
        },
        .spread, .paren => |op| nodeHasClosureOrEval(op),
        .unary => |u| nodeHasClosureOrEval(u.operand),
        .binary => |b| nodeHasClosureOrEval(b.left) or nodeHasClosureOrEval(b.right),
        .logical => |l| nodeHasClosureOrEval(l.left) or nodeHasClosureOrEval(l.right),
        .assignment => |a| nodeHasClosureOrEval(a.target) or nodeHasClosureOrEval(a.value),
        .conditional => |c| nodeHasClosureOrEval(c.test_expr) or nodeHasClosureOrEval(c.consequent) or nodeHasClosureOrEval(c.alternate),
        .sequence => |items| blk: {
            for (items) |e| if (nodeHasClosureOrEval(e)) break :blk true;
            break :blk false;
        },
        .call => |c| blk: {
            if (nodeHasClosureOrEval(c.callee)) break :blk true;
            for (c.args) |a| if (nodeHasClosureOrEval(a)) break :blk true;
            break :blk false;
        },
        .new_expr => |n| blk: {
            if (nodeHasClosureOrEval(n.callee)) break :blk true;
            if (n.args) |args| for (args) |a| if (nodeHasClosureOrEval(a)) break :blk true;
            break :blk false;
        },
        .member => |m| nodeHasClosureOrEval(m.object) or (m.computed and nodeHasClosureOrEval(m.property)),
        else => false,
    };
}

fn patternHasClosureOrEval(pattern: *const zstatements.BindingPattern) bool {
    return switch (pattern.*) {
        .identifier => false,
        .array => |arr| blk: {
            for (arr.elements) |maybe_el| if (maybe_el) |el| {
                if (patternHasClosureOrEval(el.pattern)) break :blk true;
                if (el.default) |d| if (nodeHasClosureOrEval(d)) break :blk true;
            };
            if (arr.rest) |r| if (patternHasClosureOrEval(r)) break :blk true;
            break :blk false;
        },
        .object => |obj| blk: {
            for (obj.properties) |p| {
                if (p.computed_key) |ck| if (nodeHasClosureOrEval(ck)) break :blk true;
                if (patternHasClosureOrEval(p.value)) break :blk true;
                if (p.default) |d| if (nodeHasClosureOrEval(d)) break :blk true;
            }
            break :blk false;
        },
    };
}

fn stmtHasClosureOrEval(stmt: *const zstatements.Statement) bool {
    return switch (stmt.data) {
        .function_declaration, .class_declaration => true,
        .empty, .continue_stmt, .break_stmt, .debugger, .import_decl => false,
        .expr_stmt, .throw_stmt => |e| nodeHasClosureOrEval(e),
        .return_stmt => |maybe_e| if (maybe_e) |e| nodeHasClosureOrEval(e) else false,
        .block => |stmts| blk: {
            for (stmts) |s| if (stmtHasClosureOrEval(s)) break :blk true;
            break :blk false;
        },
        .variable => |v| blk: {
            for (v.declarators) |decl| {
                if (patternHasClosureOrEval(decl.pattern)) break :blk true;
                if (decl.init) |e| if (nodeHasClosureOrEval(e)) break :blk true;
            }
            break :blk false;
        },
        .if_stmt => |s| nodeHasClosureOrEval(s.test_expr) or stmtHasClosureOrEval(s.consequent) or (s.alternate != null and stmtHasClosureOrEval(s.alternate.?)),
        .while_stmt => |s| nodeHasClosureOrEval(s.test_expr) or stmtHasClosureOrEval(s.body),
        .do_while => |s| stmtHasClosureOrEval(s.body) or nodeHasClosureOrEval(s.test_expr),
        .for_stmt => |s| blk: {
            switch (s.head) {
                .c_style => |h| {
                    if (h.init) |ic| switch (ic) {
                        .decl => |d| for (d.declarators) |decl| {
                            if (patternHasClosureOrEval(decl.pattern)) break :blk true;
                            if (decl.init) |e| if (nodeHasClosureOrEval(e)) break :blk true;
                        },
                        .expr => |e| if (nodeHasClosureOrEval(e)) break :blk true,
                    };
                    if (h.test_expr) |t| if (nodeHasClosureOrEval(t)) break :blk true;
                    if (h.update) |u| if (nodeHasClosureOrEval(u)) break :blk true;
                },
                .for_in => |h| {
                    if (h.binding == .declared and patternHasClosureOrEval(h.binding.declared.pattern)) break :blk true;
                    if (h.binding == .existing_pattern and nodeHasClosureOrEval(h.binding.existing_pattern)) break :blk true;
                    if (nodeHasClosureOrEval(h.object)) break :blk true;
                },
                .for_of => |h| {
                    if (h.binding == .declared and patternHasClosureOrEval(h.binding.declared.pattern)) break :blk true;
                    if (h.binding == .existing_pattern and nodeHasClosureOrEval(h.binding.existing_pattern)) break :blk true;
                    if (nodeHasClosureOrEval(h.iterable)) break :blk true;
                },
            }
            break :blk stmtHasClosureOrEval(s.body);
        },
        .labelled => |s| stmtHasClosureOrEval(s.body),
        .try_stmt => |s| blk: {
            if (stmtHasClosureOrEval(s.block)) break :blk true;
            if (s.handler) |h| {
                if (h.param) |p| if (patternHasClosureOrEval(p)) break :blk true;
                if (stmtHasClosureOrEval(h.body)) break :blk true;
            }
            if (s.finalizer) |fin| if (stmtHasClosureOrEval(fin)) break :blk true;
            break :blk false;
        },
        .switch_stmt => |s| blk: {
            if (nodeHasClosureOrEval(s.discriminant)) break :blk true;
            for (s.cases) |c| {
                if (c.test_expr) |t| if (nodeHasClosureOrEval(t)) break :blk true;
                for (c.consequent) |cs| if (stmtHasClosureOrEval(cs)) break :blk true;
            }
            break :blk false;
        },
        .with_stmt => |s| nodeHasClosureOrEval(s.object) or stmtHasClosureOrEval(s.body),
        .export_decl => |e| switch (e) {
            .declaration => |inner| stmtHasClosureOrEval(inner),
            .default => |expr| nodeHasClosureOrEval(expr),
            .named, .all => false,
        },
    };
}

fn forLetNeedsPerIterationEnv(head: anytype, body: *const zstatements.Statement) bool {
    if (head.init) |ic| switch (ic) {
        .decl => |d| for (d.declarators) |decl| {
            if (patternHasClosureOrEval(decl.pattern)) return true;
            if (decl.init) |e| if (nodeHasClosureOrEval(e)) return true;
        },
        .expr => |e| if (nodeHasClosureOrEval(e)) return true,
    };
    if (head.test_expr) |t| if (nodeHasClosureOrEval(t)) return true;
    if (head.update) |u| if (nodeHasClosureOrEval(u)) return true;
    return stmtHasClosureOrEval(body);
}

fn createPerIterationEnv(self: *Interpreter, outer_env: *Environment, last_env: *Environment) anyerror!*Environment {
    const next_env = try self.gcChildEnv(outer_env);
    for (last_env.bindings.items) |binding| {
        try next_env.define(self.gc_allocator, binding.name, binding.value.retain());
    }
    return next_env;
}

fn evalForCStyleBody(self: *Interpreter, env: *Environment, loop_env: *Environment, head: anytype, body: *zstatements.Statement, labels: []const []const u8) anyerror!Completion {
    var is_let_init = false;
    if (head.init) |init_clause| {
        switch (init_clause) {
            .decl => |d| {
                is_let_init = d.kind == .let;
                if (d.kind != .@"var") {
                    for (d.declarators) |decl| try self.markPatternTDZ(loop_env, decl.pattern);
                    if (isConstLike(d.kind)) {
                        for (d.declarators) |decl| try self.markPatternConst(loop_env, decl.pattern);
                    }
                }
                for (d.declarators) |decl| {
                    // Same no-op rule as the .variable arm:
                    // `for (var i; ...)` must not reset a
                    // hoisted binding.
                    if (d.kind == .@"var" and decl.init == null) continue;
                    const value = if (decl.init) |e| blk_init: {
                        if (decl.pattern.* == .identifier and @import("interpreter_class.zig").isAnonClassNode(e)) {
                            self.pending_class_name = decl.pattern.identifier.name;
                        }
                        defer self.pending_class_name = null;
                        break :blk_init try self.evalExpression(loop_env, e);
                    } else JSValue.UNDEFINED;
                    defer value.deinit();
                    if (decl.init) |init_expr| {
                        if (decl.pattern.* == .identifier) {
                            try self.maybeNameAnonymousValue(init_expr, value, decl.pattern.identifier.name);
                        }
                    }
                    if (isUsingKind(d.kind)) {
                        try addDisposableResource(self, loop_env, value, d.kind == .await_using);
                    }
                    try self.bindPattern(loop_env, decl.pattern, value, if (d.kind == .@"var") .assign else .define);
                }
            },
            .expr => |e| (try self.evalExpression(loop_env, e)).deinit(),
        }
    }
    const needs_per_iter = is_let_init and forLetNeedsPerIterationEnv(head, body);
    var cur_env = if (needs_per_iter) try createPerIterationEnv(self, env, loop_env) else loop_env;
    var v: JSValue = JSValue.UNDEFINED;
    errdefer v.deinit();
    while (true) {
        if (head.test_expr) |t| {
            if (!try evalTruthy(self, cur_env, t)) break;
        }
        const c = try self.evalStatement(cur_env, body);
        if (loopStep(c, labels, &v)) |out| return out;
        if (needs_per_iter) cur_env = try createPerIterationEnv(self, env, cur_env);
        if (head.update) |u| (try self.evalExpression(cur_env, u)).deinit();
    }
    return .{ .type = .normal, .value = v };
}

pub fn evalForStatement(self: *Interpreter, env: *Environment, s: anytype, labels: []const []const u8) anyerror!Completion {
    switch (s.head) {
        .c_style => |head| {
            const loop_env = try self.gcChildEnv(env);
            const has_using_head = if (head.init) |ic| switch (ic) {
                .decl => |d| isUsingKind(d.kind),
                .expr => false,
            } else false;
            if (!has_using_head) {
                return evalForCStyleBody(self, env, loop_env, head, s.body, labels);
            }
            const prev_tc = self.tail_call_allowed;
            self.tail_call_allowed = false;
            defer self.tail_call_allowed = prev_tc;
            const outcome: Outcome = blk: {
                const c = evalForCStyleBody(self, env, loop_env, head, s.body, labels) catch |err0| {
                    if (err0 == error.JsReturn) {
                        const rv = self.pending_return orelse JSValue.UNDEFINED;
                        self.pending_return = null;
                        break :blk Outcome{ .completion = .{ .type = .return_completion, .value = rv } };
                    }
                    const err = self.throwIfGap(err0);
                    if (err != error.JsThrow) return err;
                    const ex = self.pending_exception orelse unreachable;
                    self.pending_exception = null;
                    break :blk Outcome{ .thrown = ex };
                };
                break :blk Outcome{ .completion = c };
            };
            return disposeResources(self, loop_env, outcome);
        },
        .for_in => |head| {
            const prev_tc = self.tail_call_allowed;
            self.tail_call_allowed = false;
            defer self.tail_call_allowed = prev_tc;
            return self.evalForIn(env, head, s.body, labels);
        },
        .for_of => |head| {
            const prev_tc = self.tail_call_allowed;
            self.tail_call_allowed = false;
            defer self.tail_call_allowed = prev_tc;
            return self.evalForOf(env, head, s.body, labels);
        },
    }
}

fn labelIn(target: []const u8, labels: []const []const u8) bool {
    for (labels) |l| {
        if (std.mem.eql(u8, l, target)) return true;
    }
    return false;
}
