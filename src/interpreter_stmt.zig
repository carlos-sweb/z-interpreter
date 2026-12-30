//! Step 5 Phase C batch 8: disposable resource management (`using` / `await using`)
//! and `FeProgram` var/lexical hoisting pre-passes (zero AST imports).

const std = @import("std");
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;
const abi_fe = @import("abi_fe");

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

fn markGlobalVarName(self: *Interpreter, env: *Environment, name: []const u8) anyerror!void {
    if (self.global_var_env == env) {
        try self.global_var_names.put(self.gc_allocator, name, {});
    }
}

pub fn markLexNameTDZ(self: *Interpreter, env: *Environment, name: []const u8) anyerror!void {
    const arena = self.gc_allocator;
    if (env.declaresLocally(name) and !(self.global_var_env == env and self.eval_var_names.contains(name))) {
        return self.throwError(.syntax_error, "Identifier '{s}' has already been declared", .{name});
    }
    if (self.global_var_env == env and self.eval_var_names.remove(name)) {
        if (env.removeBinding(name)) |old_b| {
            try self.global_env.define(arena, name, old_b.value);
        }
    }
    try env.markTDZ(arena, name);
}

pub fn hoistVarDecls(self: *Interpreter, env: *Environment, decls: *const abi_fe.FeProgramDecls) anyerror!void {
    const arena = self.gc_allocator;
    for (decls.hoistedVars()) |hv| {
        const name = hv.name();
        if (hv.is_obj_rest != 0) {
            if (self.global_var_env == env) {
                if (self.global_object) |go| {
                    if (go.asObject().value.getOwnRecordMut(name)) |rec| {
                        rec.descriptor.configurable = false;
                    }
                }
                _ = self.eval_var_names.remove(name);
                if (!env.containsBinding(name)) {
                    const init_v: JSValue = if (self.global_object) |go|
                        if (go.asObject().value.getOwnRecord(name)) |rec|
                            (if (rec.isAccessor()) JSValue.UNDEFINED else rec.value.retain())
                        else if (self.global_env.getLocalBinding(name)) |gv|
                            gv.retain()
                        else
                            JSValue.UNDEFINED
                    else
                        JSValue.UNDEFINED;
                    try env.define(arena, name, init_v);
                }
                try markGlobalVarName(self, env, name);
            } else if (!env.containsBinding(name)) {
                try env.define(arena, name, JSValue.UNDEFINED);
            }
        } else {
            if (self.global_var_env == env) {
                const had_own = if (self.global_object) |go| go.asObject().value.getOwnRecord(name) != null else false;
                _ = self.eval_var_names.remove(name);
                if (!env.containsBinding(name)) {
                    const init_v: JSValue = if (self.global_object) |go|
                        if (go.asObject().value.getOwnRecord(name)) |rec|
                            (if (rec.isAccessor()) JSValue.UNDEFINED else rec.value.retain())
                        else if (self.global_env.getLocalBinding(name)) |gv|
                            gv.retain()
                        else
                            JSValue.UNDEFINED
                    else
                        JSValue.UNDEFINED;
                    try env.define(arena, name, init_v);
                }
                if (!had_own) {
                    try markGlobalVarName(self, env, name);
                }
            } else if (!env.containsBinding(name)) {
                try env.define(arena, name, JSValue.UNDEFINED);
            }
        }
    }
}

pub fn hoistLexicalDecls(self: *Interpreter, env: *Environment, decls: *const abi_fe.FeProgramDecls) anyerror!void {
    const arena = self.gc_allocator;
    for (decls.directDecls()) |d| {
        const name = d.name();
        switch (d.kind) {
            .func_decl => {
                if (env.tdz.contains(name) or env.indirect_bindings.contains(name)) {
                    return self.throwError(.syntax_error, "Identifier '{s}' has already been declared", .{name});
                }
                const value = try self.makeClosure(env, d.fn_handle.?);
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
            .var_check => {
                if (env.tdz.contains(name)) {
                    return self.throwError(.syntax_error, "Identifier '{s}' has already been declared", .{name});
                }
            },
            .lex_binding => {
                try markLexNameTDZ(self, env, name);
                if (d.is_const_like != 0) {
                    try env.markConst(arena, name);
                }
            },
            .class_decl => {
                try markLexNameTDZ(self, env, name);
            },
        }
    }
}

pub fn hoistVarScope(self: *Interpreter, env: *Environment, program: *const abi_fe.FeProgram) anyerror!void {
    const za = self.gcZIntAlloc();
    var decls: abi_fe.FeProgramDecls = .{};
    if (abi_fe.zfe_extract_program_decls(za, program, &decls) == 0) return error.OutOfMemory;
    defer abi_fe.zfe_free_program_decls(za, &decls);
    try hoistVarDecls(self, env, &decls);
}

pub fn hoistLexical(self: *Interpreter, env: *Environment, program: *const abi_fe.FeProgram) anyerror!void {
    const za = self.gcZIntAlloc();
    var decls: abi_fe.FeProgramDecls = .{};
    if (abi_fe.zfe_extract_program_decls(za, program, &decls) == 0) return error.OutOfMemory;
    defer abi_fe.zfe_free_program_decls(za, &decls);
    try hoistLexicalDecls(self, env, &decls);
}
