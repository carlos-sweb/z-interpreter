//! Step 5 Phase C batch 9 (FINAL): the expr+propkey cluster --
//! evalExpression and its whole family (unary/assignment/call/new
//! dispatch), plus property-key encoding (mutually coupled with expr).
//! Split out of interpreter.zig; see z-interpreter-refactor.md.
//!
//! NOTE: this cluster's original line range in interpreter.zig was NOT
//! purely this cluster -- batches 5/6's alias blocks for interpreter_props
//! and interpreter_support happened to sit physically interspersed within
//! it (their real bodies had already moved out in earlier batches; only
//! the one-line pub-const aliases remained, sitting between propertyKeyString
//! and evalInstanceof, and between evalIn and evalUnary). Those alias
//! blocks were deliberately left IN PLACE in interpreter.zig -- they are
//! not part of this cluster, just neighbors -- and are not duplicated here.

const std = @import("std");
const Allocator = std.mem.Allocator;
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;
const zparser = @import("zparser");
const zobject = @import("zobject");
const znumber = @import("znumber");
const zfunctions = @import("zfunctions");
const zbigint = @import("zbigint");
const zstring = @import("zstring");
const zarray = @import("zarray");

const coercion = @import("coercion.zig");
const builtins = @import("builtins.zig");
const function_builtins = @import("function_builtins.zig");
const promise_builtins = @import("promise_builtins.zig");
const arraybuffer_builtins = @import("arraybuffer_builtins.zig");
const property_desc = @import("property_desc.zig");

const interpreter_mod = @import("interpreter.zig");
const Interpreter = interpreter_mod.Interpreter;
const ClassCtx = interpreter_mod.ClassCtx;
const Environment = interpreter_mod.Environment;

/// Appends `chunk` to `buf`, merging a WTF-8 high-surrogate tail with a
/// WTF-8 low-surrogate head into the real 4-byte UTF-8 astral sequence --
/// see z-string-surrogate-charat.md. Needed anywhere string pieces are
/// joined byte-by-byte (template literals here; String.prototype.concat
/// and the `+` operator have their own call sites in z-string/z-interpreter).
fn appendWtf8Merged(buf: *std.ArrayList(u8), allocator: Allocator, chunk: []const u8) !void {
    if (zstring.utf16.mergeSurrogateBoundary(buf.items, chunk)) |merged| {
        buf.items.len -= 3;
        try buf.appendSlice(allocator, &merged);
        try buf.appendSlice(allocator, chunk[3..]);
    } else {
        try buf.appendSlice(allocator, chunk);
    }
}

fn isOptionalChain(node: *const zparser.Node) bool {
    return switch (node.data) {
        .member => |m| m.optional or isOptionalChain(m.object),
        .call => |c| c.optional or isOptionalChain(c.callee),
        else => false,
    };
}

/// Evaluates an optional-chain expression, returning `null` if any `?.` link
/// short-circuited on `null` or `undefined`.
fn evalOptionalChain(self: *Interpreter, env: *Environment, node: *zparser.Node) anyerror!?JSValue {
    switch (node.data) {
        .member => |m| {
            const obj = (if (isOptionalChain(m.object)) try evalOptionalChain(self, env, m.object) else try self.evalExpression(env, m.object)) orelse return null;
            defer obj.deinit();
            if (m.optional and (obj.isUndefined() or obj.isNull())) return null;
            if (privateMemberName(m)) |pn| return try self.privateGet(env, obj, pn);
            if (m.computed) {
                const pv = try self.evalExpression(env, m.property);
                defer pv.deinit();
                if (obj.isNull() or obj.isUndefined()) {
                    return self.throwError(.type_error, "Cannot read properties of {s}", .{if (obj.isNull()) "null" else "undefined"});
                }
                const key = try self.encodeKey(pv);
                defer self.gc_allocator.free(key);
                return try self.getProperty(obj, key);
            }
            const pk = try self.memberKeyString(env, m);
            defer pk.free(self.gc_allocator);
            return try self.getProperty(obj, pk.key);
        },
        .call => |c| {
            var callee_node = c.callee;
            while (callee_node.data == .paren) callee_node = callee_node.data.paren;
            if (callee_node.data == .member and callee_node.data.member.object.data == .super_expr) {
                const m = callee_node.data.member;
                const sproto = try resolveSuperBase(self, env);
                defer sproto.deinit();
                const pk = try self.memberKeyString(env, m);
                defer pk.free(self.gc_allocator);
                const this_v = env.resolveThis();
                defer this_v.deinit();
                if (sproto.isNull() or sproto.isUndefined()) {
                    return self.throwError(.type_error, "Cannot read properties of null (reading '{s}')", .{pk.key});
                }
                const method = (try self.getFromProto(this_v, sproto, pk.key)) orelse JSValue.UNDEFINED;
                defer method.deinit();
                if (c.optional and (method.isUndefined() or method.isNull())) return null;
                var call_args = try self.evalArgsInline(env, c.args);
                defer call_args.deinit(self.gc_allocator);
                return try self.callValue(method, this_v, call_args.slice(), pk.key);
            }
            if (callee_node.data == .member and callee_node.data.member.object.data != .super_expr) {
                const m = callee_node.data.member;
                const obj = (if (isOptionalChain(m.object)) try evalOptionalChain(self, env, m.object) else try self.evalExpression(env, m.object)) orelse return null;
                defer obj.deinit();
                if (m.optional and (obj.isUndefined() or obj.isNull())) return null;
                const callee_val = if (privateMemberName(m)) |pn|
                    try self.privateGet(env, obj, pn)
                else if (m.computed) blk_c: {
                    const pv = try self.evalExpression(env, m.property);
                    defer pv.deinit();
                    if (obj.isNull() or obj.isUndefined()) {
                        return self.throwError(.type_error, "Cannot read properties of {s}", .{if (obj.isNull()) "null" else "undefined"});
                    }
                    const key = try self.encodeKey(pv);
                    defer self.gc_allocator.free(key);
                    break :blk_c try self.getProperty(obj, key);
                } else blk: {
                    const pk = try self.memberKeyString(env, m);
                    defer pk.free(self.gc_allocator);
                    break :blk try self.getProperty(obj, pk.key);
                };
                defer callee_val.deinit();
                if (c.optional and (callee_val.isUndefined() or callee_val.isNull())) return null;
                var call_args = try self.evalArgsInline(env, c.args);
                defer call_args.deinit(self.gc_allocator);
                return try self.callValue(callee_val, obj, call_args.slice(), "(optional)");
            }
            const callee_val = (if (isOptionalChain(callee_node)) try evalOptionalChain(self, env, callee_node) else try self.evalExpression(env, callee_node)) orelse return null;
            defer callee_val.deinit();
            if (c.optional and (callee_val.isUndefined() or callee_val.isNull())) return null;
            var call_args = try self.evalArgsInline(env, c.args);
            defer call_args.deinit(self.gc_allocator);
            return try self.callValue(callee_val, JSValue.UNDEFINED, call_args.slice(), "(optional)");
        },
        .paren => |inner| return evalOptionalChain(self, env, inner),
        else => return try self.evalExpression(env, node),
    }
}

pub fn evalExpression(self: *Interpreter, env: *Environment, node: *zparser.Node) anyerror!JSValue {
    const prev_tc = self.tail_call_allowed;
    self.tail_call_allowed = false;
    defer self.tail_call_allowed = prev_tc;
    // The stack-depth guard (byte-based: adapts to Debug/Release
    // frame sizes and to fiber stacks) -- deep call chains AND deep
    // expression trees both surface as the real RangeError instead
    // of a native stack overflow.
    if (self.stack_limit != 0 and @frameAddress() < self.stack_limit) {
        return self.throwError(.range_error, "Maximum call stack size exceeded", .{});
    }
    const arena = self.gc_allocator;
    switch (node.data) {
        .number_literal => |n| return JSValue.fromNumber(n),
        .string_literal => |s| return try self.gcNewString(s),
        .boolean_literal => |b| return JSValue.fromBool(b),
        .null_literal => return JSValue.NULL,
        .identifier => |name| switch (env.lookup(name)) {
            // Etapa 1 de uniform-ownership-contract.md: todo productor
            // entrega una referencia propia -- antes esto devolvía la
            // caja cruda del binding, sin retener (referencia PRESTADA).
            .value => |v| return v.retain(),
            .tdz => return self.throwError(.reference_error, "Cannot access '{s}' before initialization", .{name}),
            .not_found => {
                if (self.global_object) |go| {
                    if (go.asObject().value.has(name)) {
                        return self.getProperty(go, name);
                    }
                }
                return self.throwError(.reference_error, "{s} is not defined", .{name});
            },
        },
        .this_expr => {
            if (env.resolveThisEnv()) |te| {
                if (!te.this_initialized) {
                    return self.throwError(.reference_error, "Must call super constructor in derived class before accessing 'this' or returning from derived constructor", .{});
                }
            }
            return env.resolveThis();
        },
        .paren => |inner| return self.evalExpression(env, inner),
        .sequence => |items| {
            // Every value but the last is discarded: release it.
            var result: JSValue = JSValue.UNDEFINED;
            for (items) |item| {
                result.deinit();
                result = try self.evalExpression(env, item);
            }
            return result;
        },
        .template_literal => |t| {
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(arena);
            for (t.quasis, 0..) |quasi, i| {
                try appendWtf8Merged(&buf, arena, quasi);
                if (i < t.expressions.len) {
                    const v = try self.evalExpression(env, t.expressions[i]);
                    defer v.deinit();
                    const s = try self.toDisplayStringJS(arena, v);
                    defer arena.free(s);
                    try appendWtf8Merged(&buf, arena, s);
                }
            }
            return try self.gcNewString(buf.items);
        },
        .tagged_template => |tt| return evalTaggedTemplate(self, env, node, tt),
        .array_literal => |elements| {
            var arr = try self.gcNewArray();
            for (elements) |maybe_el| {
                const el = maybe_el orelse {
                    try arr.asArray().value.appendHole();
                    continue;
                };
                if (el.data == .spread) {
                    const spread_val = try self.evalExpression(env, el.data.spread);
                    defer spread_val.deinit();
                    const items = try self.iterableItems(spread_val);
                    defer arena.free(items);
                    for (items) |item| _ = try arr.asArray().value.push(item.retain());
                    continue;
                }
                // The element's value is owned here and moves into the array.
                const v = try self.evalExpression(env, el);
                _ = arr.asArray().value.push(v) catch |err| {
                    v.deinit();
                    return err;
                };
            }
            return arr;
        },
        .object_literal => |elements| {
            var obj = try self.ordinaryObject();
            for (elements) |el| {
                switch (el) {
                    .property => |prop| {
                        const pk = try self.propertyKeyString(env, prop.computed, prop.key);
                        defer pk.free(self.gc_allocator);
                        const key_str = pk.key;
                        switch (prop.kind) {
                            .init => {
                                const value = try self.evalExpression(env, prop.value);
                                if (!prop.computed and !prop.shorthand and std.mem.eql(u8, key_str, "__proto__")) {
                                    if (value.isObject()) {
                                        try self.setOwnedPrototype(obj, value);
                                        value.deinit();
                                    } else if (value.isNull()) {
                                        try obj.asObject().value.setPrototype(null);
                                        if (self.proto_refs.fetchRemove(@intFromPtr(obj.asObject()))) |kv| kv.value.deinit();
                                    } else {
                                        value.deinit();
                                    }
                                } else {
                                    // NamedEvaluation: `{ x: AnonFn }` names
                                    // the function/class with the (already
                                    // static-or-computed-resolved) key.
                                    try self.maybeNameAnonymousValue(prop.value, value, key_str);
                                    try obj.objectDefine(key_str, value, .{ .writable = true, .enumerable = true, .configurable = true });
                                }
                            },
                            .method => {
                                const f = try self.makeObjectMethodClosure(env, zfunctions.asFunctionNode(prop.value.data.function_like), obj);
                                try @import("interpreter_class.zig").setFunctionName(self, f, key_str, null);
                                try obj.objectSet(key_str, f);
                            },
                            .get, .set => {
                                const f = try self.makeObjectMethodClosure(env, zfunctions.asFunctionNode(prop.value.data.function_like), obj);
                                try @import("interpreter_class.zig").setFunctionName(self, f, key_str, if (prop.kind == .get) "get" else "set");
                                try obj.asObject().value.defineAccessor(
                                    key_str,
                                    if (prop.kind == .get) f else null,
                                    if (prop.kind == .set) f else null,
                                    JSValue.UNDEFINED,
                                );
                            },
                        }
                    },
                    .spread => |spread_node| {
                        const spread_val = try self.evalExpression(env, spread_node.data.spread);
                        defer spread_val.deinit();
                        try @import("interpreter_binding.zig").copyDataProperties(self, arena, obj, spread_val, &.{});
                    },
                }
            }
            return obj;
        },
        .unary => |u| return self.evalUnary(env, u),
        .binary => |b| {
            // `#x in obj` (private brand check): the LHS is a bare
            // private name -- it must NOT be evaluated as an identifier
            // (that would be a ReferenceError); intercept on the node.
            if (b.op == .in and b.left.data == .identifier and b.left.data.identifier.len > 0 and b.left.data.identifier[0] == '#') {
                const r = try self.evalExpression(env, b.right);
                defer r.deinit();
                return JSValue.fromBool(try self.privateHas(env, r, b.left.data.identifier));
            }
            const l = try self.evalExpression(env, b.left);
            defer l.deinit();
            const r = try self.evalExpression(env, b.right);
            defer r.deinit();
            if (numericBinaryFastPath(b.op, l, r)) |result| return result;
            // instanceof/in need the throw machinery and the prototype
            // chain, which coercion.zig doesn't have -- intercepted
            // here, never delegated.
            switch (b.op) {
                .instanceof => return self.evalInstanceof(l, r),
                .in => return self.evalIn(l, r),
                else => return applyBinaryOp(self, b.op, l, r),
            }
        },
        .logical => |l| {
            const left = try self.evalExpression(env, l.left);
            const take_right = switch (l.op) {
                .and_op => coercion.isTruthy(left),
                .or_op => !coercion.isTruthy(left),
                .nullish => left.isUndefined() or left.isNull(),
            };
            if (!take_right) return left;
            left.deinit();
            return try self.evalExpression(env, l.right);
        },
        .assignment => |a| return self.evalAssignment(env, a),
        .conditional => |c| {
            const test_v = try self.evalExpression(env, c.test_expr);
            const truthy = coercion.isTruthy(test_v);
            test_v.deinit();
            if (truthy) return self.evalExpression(env, c.consequent);
            return self.evalExpression(env, c.alternate);
        },
        .call => |c| {
            if (isOptionalChain(node)) return (try evalOptionalChain(self, env, node)) orelse JSValue.UNDEFINED;
            return self.evalCall(env, c);
        },
        .member => |m| {
            // `super.x` as a plain value: lookup on the parent
            // prototype (accessor getters get the current `this` --
            // getProperty's receiver rule -- close enough for this
            // narrow phase).
            if (m.object.data == .super_expr) {
                const sproto = try resolveSuperBase(self, env);
                defer sproto.deinit();
                const this_v = env.resolveThis();
                defer this_v.deinit();
                const pk = try self.memberKeyString(env, m);
                defer pk.free(self.gc_allocator);
                if (sproto.isNull() or sproto.isUndefined()) {
                    return self.throwError(.type_error, "Cannot read properties of null (reading '{s}')", .{pk.key});
                }
                return (try self.getFromProto(this_v, sproto, pk.key)) orelse JSValue.UNDEFINED;
            }
            const obj_opt = if (isOptionalChain(m.object)) try evalOptionalChain(self, env, m.object) else try self.evalExpression(env, m.object);
            const obj = obj_opt orelse return JSValue.UNDEFINED;
            defer obj.deinit();
            if (m.optional and (obj.isUndefined() or obj.isNull())) return JSValue.UNDEFINED;
            if (privateMemberName(m)) |pn| return self.privateGet(env, obj, pn);
            if (m.computed) {
                const pv = try self.evalExpression(env, m.property);
                defer pv.deinit();
                if (obj.isNull() or obj.isUndefined()) {
                    return self.throwError(.type_error, "Cannot read properties of {s}", .{if (obj.isNull()) "null" else "undefined"});
                }
                const key = try self.encodeKey(pv);
                defer self.gc_allocator.free(key);
                return try self.getProperty(obj, key);
            }
            const pk = try self.memberKeyString(env, m);
            defer pk.free(self.gc_allocator);
            return try self.getProperty(obj, pk.key);
        },
        .function_like => |ptr| return try self.makeClosure(env, zfunctions.asFunctionNode(ptr)),
        .class_like => |ptr| return try self.evalClass(env, zfunctions.asClassNode(ptr)),
        // The suspension points. The parser only produces these inside
        // generator/async bodies, which only execute on a fiber -- a
        // missing current_fiber would be an interpreter bug.
        .yield_expr => |y| {
            const fs = self.current_fiber orelse return error.NotImplemented;
            if (!fs.is_generator) return error.NotImplemented;
            if (y.delegate) return self.evalYieldDelegate(env, fs, y.argument.?);
            var value = if (y.argument) |a| try self.evalExpression(env, a) else JSValue.UNDEFINED;
            // AsyncGeneratorYield: an async generator's `yield` first
            // Awaits its operand (so `yield somePromise` yields the
            // RESOLVED value, and rejection propagates as a thrown
            // exception at the yield point) before suspending.
            if (fs.is_async) value = try self.awaitValue(fs, value);
            fs.yielded = value;
            fs.fiber.suspendSelf();
            // The resume value is the fiber's until taken: taking it
            // hands this expression the only reference.
            if (fs.resume_is_return) {
                fs.resume_is_return = false;
                var ret_val = fs.takeResumeValue();
                if (fs.is_async) {
                    ret_val = try self.awaitValue(fs, ret_val);
                }
                if (self.pending_return) |pr| pr.deinit();
                self.pending_return = ret_val;
                return error.JsReturn;
            }
            if (fs.resume_is_throw) {
                fs.resume_is_throw = false;
                return self.throwValue(fs.takeResumeValue());
            }
            return fs.takeResumeValue();
        },
        .await_expr => |operand_node| {
            const fs = self.current_fiber orelse return error.NotImplemented;
            if (!fs.is_async) return error.NotImplemented;
            const operand = try self.evalExpression(env, operand_node);
            return self.awaitValue(fs, operand);
        },
        // Bare `super` outside call/member position, or super in a
        // non-method context (the call/member interceptors resolve
        // their own bindings first and raise this same error when
        // there's nothing to resolve).
        .super_expr => return self.throwError(.syntax_error, "'super' keyword unexpected here", .{}),
        .new_target => return env.resolveNewTarget(),
        .import_meta => return @import("interpreter_module.zig").evalImportMeta(self, env),
        .import_call => |ic| return @import("interpreter_module.zig").evalImportCall(self, env, ic),
        .new_expr => |n| return self.evalNew(env, n),
        .regex_literal => |r| return self.makeRegex(r.pattern, r.flags),
        .bigint_literal => |raw| return self.gcNewBigInt(raw),
        // Only ever nested inside array/object-literal/call-argument
        // constructs, which unwrap `.data.spread` themselves before
        // recursing -- never reached as a standalone expression.
        .spread => unreachable,
    }
}

/// ECMA-262 ToPropertyKey, encoded. An object key is first reduced with
/// ToPrimitive (hint "string"), which may itself produce a symbol.
/// Symbols encode to a reserved `\x00S<ptr>` string (invisible to string
/// iteration; registered for getOwnPropertySymbols); everything else
/// goes through ToString. Always returns a FRESH, caller-owned
/// allocation (even for a symbol seen before) -- `self.symbol_keys`
/// keeps its own independent copy as the map key, so the two owners
/// never alias the same buffer.
pub fn encodeKey(self: *Interpreter, value: JSValue) anyerror![]const u8 {
    if (value.isSymbol()) return encodeSymbolKey(self, value);
    if (Interpreter.isPrimitiveTag(value)) return coercion.toDisplayString(self.gc_allocator, value);
    const prim = try self.toPrimitive(value, .string);
    defer prim.deinit();
    if (prim.isSymbol()) return encodeSymbolKey(self, prim);
    return coercion.toDisplayString(self.gc_allocator, prim);
}

fn encodeSymbolKey(self: *Interpreter, sym: JSValue) anyerror![]const u8 {
    const arena = self.gc_allocator;
    const key = try std.fmt.allocPrint(arena, "\x00S{x}", .{@intFromPtr(sym.asSymbol())});
    if (!self.symbol_keys.contains(key)) {
        const stored_key = try arena.dupe(u8, key);
        try self.symbol_keys.put(arena, stored_key, sym.retain());
    }
    return key;
}

/// True for the reserved symbol-key encoding -- these must stay
/// invisible to for-in / Object.keys/values/entries / JSON.
pub fn isSymbolKey(k: []const u8) bool {
    return k.len > 0 and k[0] == 0;
}

/// A property-key string that may or may not be a fresh allocation --
/// `.identifier`/literal keys are AST-borrowed (`owned = false`, must
/// NOT be freed: some consumers, e.g. `Environment.define`/`assign`,
/// store the key slice directly rather than duplicating it, so freeing
/// a borrowed one would leave a dangling map key); computed keys go
/// through `encodeKey` and ARE a fresh allocation (`owned = true`).
/// Call `.free()` unconditionally at every call site -- it's a no-op
/// for the borrowed case.
pub const PropKey = struct {
    key: []const u8,
    owned: bool,

    pub fn free(self: PropKey, allocator: Allocator) void {
        if (self.owned) allocator.free(self.key);
    }
};

pub fn memberKeyString(self: *Interpreter, env: *Environment, m: anytype) anyerror!PropKey {
    if (m.computed) {
        // Etapa 1 de uniform-ownership-contract.md made evalExpression
        // uniformly owned (including `.identifier`), so this is now
        // safe -- previously NOT deiniting `k` was the workaround for
        // exactly the non-uniformity that migration fixed at the root.
        const k = try self.evalExpression(env, m.property);
        defer k.deinit();
        return .{ .key = try self.encodeKey(k), .owned = true };
    }
    return switch (m.property.data) {
        .identifier => |name| .{ .key = name, .owned = false },
        else => error.NotImplemented,
    };
}

/// Same ownership contract as `memberKeyString` (see its comment).
pub fn propertyKeyString(self: *Interpreter, env: *Environment, computed: bool, key: *zparser.Node) anyerror!PropKey {
    if (computed) {
        const v = try self.evalExpression(env, key);
        defer v.deinit();
        return .{ .key = try self.encodeKey(v), .owned = true };
    }
    return switch (key.data) {
        .identifier => |name| .{ .key = name, .owned = false },
        .string_literal => |s| .{ .key = s, .owned = false },
        .number_literal => |n| .{ .key = try znumber.FormattingMethods.toString(n, self.gc_allocator, null), .owned = true },
        else => error.NotImplemented,
    };
}

/// ECMA-262 13.10.2 InstanceofOperator(V, target).
pub fn evalInstanceof(self: *Interpreter, l: JSValue, r: JSValue) anyerror!JSValue {
    if (!@import("builtin_helpers.zig").isObjectLike(r)) {
        return self.throwError(.type_error, "Right-hand side of 'instanceof' is not an object", .{});
    }
    if (self.symbol_has_instance) |hi_sym| {
        const hi_key = try self.encodeKey(hi_sym);
        defer self.gc_allocator.free(hi_key);
        const handler = try self.getProperty(r, hi_key);
        defer handler.deinit();
        if (!handler.isUndefined() and !handler.isNull()) {
            if (!property_desc.isCallableWithInterp(self, handler)) {
                return self.throwError(.type_error, "Symbol.hasInstance property is not callable", .{});
            }
            const res = try self.callValue(handler, r, &.{l}, "Symbol.hasInstance");
            defer res.deinit();
            return JSValue.fromBool(coercion.isTruthy(res));
        }
    }
    if (!property_desc.isCallableWithInterp(self, r)) {
        return self.throwError(.type_error, "Right-hand side of 'instanceof' is not callable", .{});
    }
    return JSValue.fromBool(try @import("function_builtins.zig").ordinaryHasInstance(self, self.gc_allocator, r, l));
}

/// The `in` operator: property existence including the prototype chain
/// (ZObject.has already walks it). Arrays support numeric indices and
/// "length"; primitives are a real spec TypeError; map/set/etc are
/// objects in real JS but have no property model here yet.
pub fn evalIn(self: *Interpreter, l: JSValue, r: JSValue) anyerror!JSValue {
    const arena = self.gc_allocator;
    // ToPropertyKey, not ToDisplayString: `Symbol.iterator in arr` must
    // resolve the same key encoding `arr[Symbol.iterator]` would (see
    // `encodeKey`) -- a Symbol left-hand side isn't stringified at all
    // in real spec.
    const key = try self.encodeKey(l);
    defer arena.free(key);
    return switch (r.unpack()) {
        .object => |box| blk: {
            if (@import("module_namespace.zig").info(self, r)) |ns| {
                break :blk JSValue.fromBool(try @import("module_namespace.zig").has(self, ns, key));
            }
            if (self.realmOfGlobalObject(r)) |gr| {
                if (gr.global_var_names.contains(key) or gr.eval_var_names.contains(key) or gr.global_env.declaresLocally(key)) {
                    break :blk JSValue.fromBool(true);
                }
            }
            var current: ?*const @TypeOf(box.value) = &box.value;
            while (current) |o| : (current = o.getPrototype()) {
                const Box = @TypeOf(r.asObject().*);
                const cur_box: *const Box = @fieldParentPtr("value", o);
                const cur_val = JSValue.fromObject(@constCast(cur_box));
                if (@import("module_namespace.zig").info(self, cur_val)) |ns| {
                    break :blk JSValue.fromBool(try @import("module_namespace.zig").has(self, ns, key));
                }
                if (o.hasOwnProperty(key)) break :blk JSValue.fromBool(true);
                if (self.isArrayPrototype(cur_val) and std.mem.eql(u8, key, "length")) {
                    break :blk JSValue.fromBool(true);
                }
                if (self.proto_refs.get(@intFromPtr(cur_box))) |ext_proto| {
                    if (!ext_proto.isObject() and !ext_proto.isNull()) {
                        break :blk try self.evalIn(l, ext_proto);
                    }
                }
            }
            break :blk JSValue.fromBool(false);
        },
        .array => |box| blk: {
            if (std.mem.eql(u8, key, "length")) break :blk JSValue.fromBool(true);
            if (self.array_props.get(@intFromPtr(box))) |bag| {
                if (bag.asObject().value.hasOwnProperty(key)) break :blk JSValue.fromBool(true);
            }
            if (zarray.CanonicalNumericIndexString(key)) |idx| {
                if (idx < box.value.length() and !box.value.isHole(idx)) break :blk JSValue.fromBool(true);
            }
            if (self.proto_refs.get(@intFromPtr(box))) |ext_proto| {
                if (!ext_proto.isNull()) break :blk try self.evalIn(l, ext_proto);
                break :blk JSValue.fromBool(false);
            }
            const rp = self.rootProtos();
            const arr_proto = if (self.arguments_arrays.contains(@intFromPtr(box))) rp.object else rp.array;
            break :blk JSValue.fromBool(arr_proto.asObject().value.has(key));
        },
        // `key` is the raw `\x00S<ptr>` encoding when `l` is a symbol --
        // display the real "Symbol(desc)" form in the message instead
        // of leaking that internal encoding to user-visible text.
        .undefined, .null, .boolean, .number, .string => if (l.isSymbol())
            self.throwError(.type_error, "Cannot use 'in' operator to search for 'Symbol({s})'", .{l.asSymbol().value.description orelse ""})
        else
            self.throwError(.type_error, "Cannot use 'in' operator to search for '{s}'", .{key}),
        // has(target, property) -- ToBoolean-coerced.
        .proxy => |box| blk: {
            if (try self.proxyTrap(box, "has")) |trap_fn| {
                defer trap_fn.deinit();
                const key_val = try property_desc.keyToValue(self, key);
                defer key_val.deinit();
                const result = try self.callValue(trap_fn, box.value.handler, &.{ box.value.target, key_val }, "has");
                defer result.deinit();
                const has_res = coercion.isTruthy(result);
                if (!has_res) {
                    const object_builtins = @import("object_builtins.zig");
                    const target_desc = try object_builtins.objectGetOwnPropertyDescriptor(self, self.gc_allocator, JSValue.UNDEFINED, &.{ box.value.target, key_val });
                    defer target_desc.deinit();
                    if (target_desc.isObject()) {
                        const target_cfg = if (target_desc.asObject().value.get("configurable")) |c| coercion.isTruthy(c) else false;
                        if (!target_cfg) {
                            return self.throwError(.type_error, "'has' on proxy: trap returned falsish for property '{s}' which exists in the proxy target as non-configurable", .{property_desc.displayKey(key)});
                        }
                        if (!try object_builtins.isExtensibleInternal(self, box.value.target)) {
                            return self.throwError(.type_error, "'has' on proxy: trap returned falsish for property '{s}' but the proxy target is not extensible", .{property_desc.displayKey(key)});
                        }
                    }
                }
                break :blk JSValue.fromBool(has_res);
            }
            break :blk try self.evalIn(l, box.value.target);
        },
        // A RegExp's own `lastIndex`, or anything on RegExp.prototype's
        // chain (source, flags, global, ... are accessors there).
        .regex => |box| blk: {
            if (std.mem.eql(u8, key, "lastIndex")) break :blk JSValue.fromBool(true);
            if (self.regexProps(r)) |bag| if (bag.asObject().value.hasOwnProperty(key)) break :blk JSValue.fromBool(true);
            const p = self.proto_refs.get(@intFromPtr(box)) orelse self.rootProtos().regex;
            if (p.isObject()) break :blk JSValue.fromBool(p.asObject().value.has(key));
            if (!p.isNull()) break :blk try self.evalIn(l, p);
            break :blk JSValue.fromBool(false);
        },
        .temporal => |box| blk: {
            if (self.temporal_props.get(@intFromPtr(box))) |bag| if (bag.asObject().value.hasOwnProperty(key)) break :blk JSValue.fromBool(true);
            const p = self.temporalPrototype(r);
            if (p.isObject()) break :blk JSValue.fromBool(p.asObject().value.has(key));
            break :blk JSValue.fromBool(false);
        },
        .typed_array => |box| blk: {
            switch (@import("interpreter_props.zig").canonicalNumericIndex(self.gc_allocator, key, box.value.length())) {
                .valid_index => break :blk JSValue.fromBool(!box.value.isOutOfBounds()),
                .invalid_index => break :blk JSValue.fromBool(false),
                .not_numeric => {
                    if (self.extraProps(r)) |bag| {
                        if (bag.asObject().value.hasOwnProperty(key)) break :blk JSValue.fromBool(true);
                    }
                    const proto = @import("interpreter_props.zig").typedArrayInstanceProto(self, r);
                    if (proto.isObject()) break :blk JSValue.fromBool(proto.asObject().value.has(key));
                    if (!proto.isNull()) break :blk try self.evalIn(l, proto);
                    break :blk JSValue.fromBool(false);
                },
            }
        },
        .function => |box| blk: {
            const deleted = self.deletedFnProps(r);
            if (box.value.statics) |bag| {
                if (bag.asObject().value.has(key)) break :blk JSValue.fromBool(true);
            }
            if (std.mem.eql(u8, key, "length") and !deleted.length) break :blk JSValue.fromBool(true);
            if (std.mem.eql(u8, key, "name") and !deleted.name) break :blk JSValue.fromBool(true);
            if (std.mem.eql(u8, key, "prototype") and !property_desc.isProxyConstructor(self, r) and function_builtins.boundContext(r) == null and (box.value.prototype != null or box.value.constructable)) break :blk JSValue.fromBool(true);
            const fp = self.proto_refs.get(@intFromPtr(box)) orelse self.defaultFunctionProto(r);
            if (fp.isObject()) break :blk JSValue.fromBool(fp.asObject().value.has(key));
            if (!fp.isNull()) break :blk try self.evalIn(l, fp);
            break :blk JSValue.fromBool(false);
        },
        .array_buffer => |box| blk: {
            if (self.extraProps(r)) |bag| if (bag.asObject().value.hasOwnProperty(key)) break :blk JSValue.fromBool(true);
            const p = self.proto_refs.get(@intFromPtr(box)) orelse (if (box.value.is_shared) self.rootProtos().shared_array_buffer else self.rootProtos().array_buffer);
            if (p.isObject()) break :blk JSValue.fromBool(p.asObject().value.has(key));
            if (!p.isNull()) break :blk try self.evalIn(l, p);
            break :blk JSValue.fromBool(false);
        },
        .data_view => |box| blk: {
            if (self.extraProps(r)) |bag| if (bag.asObject().value.hasOwnProperty(key)) break :blk JSValue.fromBool(true);
            const p = self.proto_refs.get(@intFromPtr(box)) orelse self.rootProtos().data_view;
            if (p.isObject()) break :blk JSValue.fromBool(p.asObject().value.has(key));
            if (!p.isNull()) break :blk try self.evalIn(l, p);
            break :blk JSValue.fromBool(false);
        },
        .@"error" => |box| blk: {
            if (std.mem.eql(u8, key, "name") or std.mem.eql(u8, key, "message") or std.mem.eql(u8, key, "constructor")) break :blk JSValue.fromBool(true);
            if (self.extraProps(r)) |bag| if (bag.asObject().value.hasOwnProperty(key)) break :blk JSValue.fromBool(true);
            const p = self.proto_refs.get(@intFromPtr(box)) orelse self.rootProtos().errorProtoFor(box.value.kind);
            if (p.isObject()) break :blk JSValue.fromBool(p.asObject().value.has(key));
            if (!p.isNull()) break :blk try self.evalIn(l, p);
            break :blk JSValue.fromBool(false);
        },
        .date => |box| blk: {
            if (self.extraProps(r)) |bag| if (bag.asObject().value.hasOwnProperty(key)) break :blk JSValue.fromBool(true);
            const p = self.proto_refs.get(@intFromPtr(box)) orelse self.rootProtos().date;
            if (p.isObject()) break :blk JSValue.fromBool(p.asObject().value.has(key));
            if (!p.isNull()) break :blk try self.evalIn(l, p);
            break :blk JSValue.fromBool(false);
        },
        .promise => |box| blk: {
            if (self.extraProps(r)) |bag| if (bag.asObject().value.hasOwnProperty(key)) break :blk JSValue.fromBool(true);
            const p = self.proto_refs.get(@intFromPtr(box)) orelse self.rootProtos().promise;
            if (p.isObject()) break :blk JSValue.fromBool(p.asObject().value.has(key));
            if (!p.isNull()) break :blk try self.evalIn(l, p);
            break :blk JSValue.fromBool(false);
        },
        .map => |box| blk: {
            if (self.extraProps(r)) |bag| if (bag.asObject().value.hasOwnProperty(key)) break :blk JSValue.fromBool(true);
            const p = self.proto_refs.get(@intFromPtr(box)) orelse self.rootProtos().map;
            if (p.isObject()) break :blk JSValue.fromBool(p.asObject().value.has(key));
            if (!p.isNull()) break :blk try self.evalIn(l, p);
            break :blk JSValue.fromBool(false);
        },
        .set => |box| blk: {
            if (self.extraProps(r)) |bag| if (bag.asObject().value.hasOwnProperty(key)) break :blk JSValue.fromBool(true);
            const p = self.proto_refs.get(@intFromPtr(box)) orelse self.rootProtos().set;
            if (p.isObject()) break :blk JSValue.fromBool(p.asObject().value.has(key));
            if (!p.isNull()) break :blk try self.evalIn(l, p);
            break :blk JSValue.fromBool(false);
        },
        // Symbol / BigInt are primitives: real TypeError.
        .symbol => self.throwError(.type_error, "Cannot use 'in' operator to search for '{s}' in a Symbol", .{key}),
        .bigint => self.throwError(.type_error, "Cannot use 'in' operator to search for '{s}' in a BigInt", .{key}),
    };
}

pub fn evalUnary(self: *Interpreter, env: *Environment, u: anytype) anyerror!JSValue {
    switch (u.op) {
        .not => {
            const v = try self.evalExpression(env, u.operand);
            defer v.deinit();
            return JSValue.fromBool(!coercion.isTruthy(v));
        },
        .minus => {
            const v = try self.evalExpression(env, u.operand);
            defer v.deinit();
            const n = try self.toNumericJS(v);
            if (n.isBigInt()) {
                defer n.deinit();
                return try self.gcNewBigIntValue(try n.asBigInt().value.negate());
            }
            return JSValue.fromNumber(-n.asNumber());
        },
        .plus => {
            // Real spec: unary `+` is ALWAYS a ToNumber, and
            // ToNumber(bigint) is itself a TypeError -- unlike
            // explicit `Number(1n)` (a different, permissive
            // conversion), so this can't just delegate to
            // coercion.toNumber (which intentionally allows the
            // explicit-conversion case).
            const v = try self.evalExpression(env, u.operand);
            defer v.deinit();
            return JSValue.fromNumber(try @import("builtin_helpers.zig").toNumberStrict(self, v));
        },
        .typeof => {
            // typeof on an undeclared identifier is "undefined", not a
            // ReferenceError -- a real, deliberate spec quirk. But a
            // TDZ binding still throws (`typeof x; let x;` is the real
            // ReferenceError). Bypasses evalExpression's `.identifier`
            // case on purpose (undeclared must not throw here), so `v`
            // here is `env.lookup`'s own raw result -- still genuinely
            // BORROWED (Etapa 1 only retained at the evalExpression call
            // site, not inside `lookup` itself) -- do not deinit it.
            var op_node = u.operand;
            while (op_node.data == .paren) op_node = op_node.data.paren;
            if (op_node.data == .identifier) {
                const name = op_node.data.identifier;
                switch (env.lookup(name)) {
                    .value => |v| return try self.gcNewString(if (self.isFunctionPrototype(v)) "function" else v.typeOf()),
                    .tdz => return self.throwError(.reference_error, "Cannot access '{s}' before initialization", .{name}),
                    .not_found => {
                        if (self.global_object) |go| {
                            if (go.asObject().value.has(name)) {
                                const v = try self.getProperty(go, name);
                                defer v.deinit();
                                return try self.gcNewString(if (self.isFunctionPrototype(v)) "function" else v.typeOf());
                            }
                        }
                        return try self.gcNewString("undefined");
                    },
                }
            }
            const v = try self.evalExpression(env, u.operand);
            defer v.deinit();
            return try self.gcNewString(if (self.isFunctionPrototype(v)) "function" else v.typeOf());
        },
        .void_op => {
            (try self.evalExpression(env, u.operand)).deinit();
            return JSValue.UNDEFINED;
        },
        .pre_inc, .pre_dec => {
            // Member targets evaluate base and key exactly once
            // (`obj[k()]++` must not re-run `k()` or re-coerce the key).
            if (u.operand.data == .member and !u.operand.data.member.optional) {
                return evalMemberUpdate(self, env, u.operand.data.member, u.op == .pre_inc, true);
            }
            const v = try self.evalExpression(env, u.operand);
            defer v.deinit();
            const old_num = try self.toNumericJS(v);
            defer old_num.deinit();
            const new_val = try self.incDecOne(old_num, u.op == .pre_inc);
            try self.assignTo(env, u.operand, new_val);
            return new_val;
        },
        .post_inc, .post_dec => {
            if (u.operand.data == .member and !u.operand.data.member.optional) {
                return evalMemberUpdate(self, env, u.operand.data.member, u.op == .post_inc, false);
            }
            const old = try self.evalExpression(env, u.operand);
            defer old.deinit();
            // ToNumeric exactly once: the conversion (e.g. a user
            // valueOf) is observable, and its result is both the
            // increment's input and the expression's value.
            const old_num = try self.toNumericJS(old);
            const new_val = try self.incDecOne(old_num, u.op == .post_inc);
            try self.assignTo(env, u.operand, new_val);
            // Real spec: the EXPRESSION's value is `old` already
            // ToNumeric'd, not the raw pre-coercion operand (e.g.
            // `let x = "1"; x++` evaluates to the number 1, not the
            // string "1"). `old_num` is always independently owned now
            // (toNumericJS's own contract, Etapa 1): either a fresh
            // number/bigint clone, or `old` itself when `old` was
            // already `.number` (harmless alias -- numbers aren't
            // refcounted, so `old`'s own `defer .deinit()` above is a
            // no-op either way).
            if (old_num.isBigInt()) {
                defer old_num.deinit();
                return try self.gcNewBigIntValue(try old_num.asBigInt().value.clone());
            }
            return old_num;
        },
        .bitnot => {
            const v = try self.evalExpression(env, u.operand);
            defer v.deinit();
            const n = try self.toNumericJS(v);
            if (n.isBigInt()) {
                defer n.deinit();
                return try self.gcNewBigIntValue(try zbigint.ZBigInt.not(self.gc_allocator, n.asBigInt().value));
            }
            return JSValue.fromNumber(@floatFromInt(~(try coercion.toInt32(n))));
        },
        .delete => {
            // Always-strict delete: unqualified identifiers are the
            // real SyntaxError; member deletion enforces
            // configurable; anything else evaluates and yields true.
            if (u.operand.data == .identifier) {
                return self.throwError(.syntax_error, "Delete of an unqualified identifier in strict mode.", .{});
            }
            if (u.operand.data == .member) {
                const m = u.operand.data.member;
                // `delete this.#x` is a spec EARLY error; surfaced at
                // runtime here (narrowing -- no static private scope).
                if (privateMemberName(m)) |pn| {
                    return self.throwError(.syntax_error, "Private fields can not be deleted: {s}", .{pn});
                }
                // `delete super.x` / `delete super[k]`: the SuperProperty
                // is evaluated (GetThisBinding first -- uninitialized
                // `this` throws before the key expression runs -- then
                // the key expression, WITHOUT ToPropertyKey), and then
                // delete always throws a ReferenceError (13.5.1.2 5.a).
                if (m.object.data == .super_expr) {
                    if (env.resolveThisEnv()) |te| {
                        if (!te.this_initialized) {
                            return self.throwError(.reference_error, "Must call super constructor in derived class before accessing 'this' or returning from derived constructor", .{});
                        }
                    }
                    if (m.computed) (try self.evalExpression(env, m.property)).deinit();
                    return self.throwError(.reference_error, "Unsupported reference to 'super'", .{});
                }
                const obj = try self.evalExpression(env, m.object);
                defer obj.deinit();
                // Base and key expression are evaluated first; then
                // ToObject(base) (TypeError for null/undefined) runs
                // BEFORE ToPropertyKey(key).
                const prop_val: ?JSValue = if (m.computed) try self.evalExpression(env, m.property) else null;
                defer if (prop_val) |pv| pv.deinit();
                if (obj.isNull() or obj.isUndefined()) {
                    return self.throwError(.type_error, "Cannot convert undefined or null to object", .{});
                }
                const pk: PropKey = if (prop_val) |pv|
                    .{ .key = try self.encodeKey(pv), .owned = true }
                else
                    try self.memberKeyString(env, m);
                defer pk.free(self.gc_allocator);
                const ok = try self.deletePropertyOnValue(obj, pk.key);
                if (!ok) {
                    return self.throwError(.type_error, "Cannot delete property '{s}'", .{pk.key});
                }
                return JSValue.fromBool(true);
            }
            (try self.evalExpression(env, u.operand)).deinit();
            return JSValue.fromBool(true);
        },
    }
}

pub fn evalAssignment(self: *Interpreter, env: *Environment, a: anytype) anyerror!JSValue {
    if (a.op == .assign and a.target.data == .member and a.target.data.member.object.data == .super_expr) {
        const m = a.target.data.member;
        const sproto = try resolveSuperBase(self, env);
        defer sproto.deinit();
        const receiver = env.resolveThis();
        defer receiver.deinit();
        var key_owned: ?[]const u8 = null;
        defer if (key_owned) |ko| self.gc_allocator.free(ko);
        const prop_val: ?JSValue = if (m.computed) try self.evalExpression(env, m.property) else null;
        defer if (prop_val) |pv| pv.deinit();
        const value = try self.evalExpression(env, a.value);
        errdefer value.deinit();
        const key: []const u8 = if (prop_val) |pv| blk: {
            const ko = try self.encodeKey(pv);
            key_owned = ko;
            break :blk ko;
        } else switch (m.property.data) {
            .identifier => |name| name,
            else => return error.NotImplemented,
        };
        try assignSuperProperty(self, sproto, receiver, key, value);
        return value;
    }
    if (a.op == .assign) {
        var target_unwrapped = a.target;
        while (target_unwrapped.data == .paren) target_unwrapped = target_unwrapped.data.paren;
        const unresolvable_ident: ?[]const u8 = if (target_unwrapped.data == .identifier) blk: {
            const name = target_unwrapped.data.identifier;
            if (env.lookup(name) != .not_found) break :blk null;
            if (self.global_object) |go| {
                if (go.asObject().value.has(name)) break :blk null;
            }
            break :blk name;
        } else null;
        if (a.target.data == .identifier and @import("interpreter_class.zig").isAnonClassNode(a.value)) {
            self.pending_class_name = a.target.data.identifier;
        }
        defer self.pending_class_name = null;
        const value = try self.evalExpression(env, a.value);
        errdefer value.deinit();
        if (unresolvable_ident) |name| {
            if (!self.in_sloppy_eval or self.strict_mode) {
                value.deinit();
                return self.throwError(.reference_error, "{s} is not defined", .{name});
            }
        }
        switch (a.target.data) {
            // Cover-grammar reinterpretation: the literal IS the
            // pattern. The expression's own value stays the RHS
            // (`([a] = [7])[0]` is 7), per spec.
            .array_literal, .object_literal => try self.destructuringAssign(env, a.target, value),
            else => try self.assignTo(env, a.target, value),
        }
        // NamedEvaluation: `x = AnonFn` names the function/class "x" --
        // real spec gates this on IsIdentifierRef(LeftHandSideExpression),
        // i.e. only a bare identifier target (`obj.x = () => {}` does NOT
        // get named "x").
        if (a.target.data == .identifier) {
            try self.maybeNameAnonymousValue(a.value, value, a.target.data.identifier);
        }
        return value;
    }
    const is_regular_member = a.target.data == .member and !a.target.data.member.optional and a.target.data.member.object.data != .super_expr and
        (a.target.data.member.computed or a.target.data.member.property.data != .identifier or a.target.data.member.property.data.identifier.len == 0 or a.target.data.member.property.data.identifier[0] != '#');
    if (is_regular_member) {
        const m = a.target.data.member;
        const base = try self.evalExpression(env, m.object);
        defer base.deinit();
        var key_owned: ?[]const u8 = null;
        defer if (key_owned) |ko| self.gc_allocator.free(ko);
        const key: []const u8 = if (m.computed) blk: {
            const prop_val = try self.evalExpression(env, m.property);
            defer prop_val.deinit();
            if (base.isNull() or base.isUndefined()) {
                return self.throwError(.type_error, "Cannot read properties of {s}", .{base.typeOf()});
            }
            const ko = try self.encodeKey(prop_val);
            key_owned = ko;
            break :blk ko;
        } else blk: {
            if (base.isNull() or base.isUndefined()) {
                return self.throwError(.type_error, "Cannot read properties of {s}", .{base.typeOf()});
            }
            break :blk switch (m.property.data) {
                .identifier => |name| name,
                else => return error.NotImplemented,
            };
        };
        const current = try self.getProperty(base, key);
        switch (a.op) {
            .logical_and, .logical_or, .nullish => {
                const should_assign = switch (a.op) {
                    .logical_and => coercion.isTruthy(current),
                    .logical_or => !coercion.isTruthy(current),
                    .nullish => current.isUndefined() or current.isNull(),
                    else => unreachable,
                };
                if (!should_assign) return current;
                current.deinit();
                const value = try self.evalExpression(env, a.value);
                errdefer value.deinit();
                try self.setPropertyOnValue(base, key, value);
                return value;
            },
            else => {
                defer current.deinit();
                const rhs = try self.evalExpression(env, a.value);
                defer rhs.deinit();
                const result = try applyBinaryOp(self, compoundToBinary(a.op), current, rhs);
                errdefer result.deinit();
                try self.setPropertyOnValue(base, key, result);
                return result;
            },
        }
    }
    switch (a.op) {
        .logical_and, .logical_or, .nullish => {
            const current = try self.evalExpression(env, a.target);
            const should_assign = switch (a.op) {
                .logical_and => coercion.isTruthy(current),
                .logical_or => !coercion.isTruthy(current),
                .nullish => current.isUndefined() or current.isNull(),
                else => unreachable,
            };
            if (!should_assign) return current;
            current.deinit();
            const value = try self.evalExpression(env, a.value);
            errdefer value.deinit();
            // NamedEvaluation (13.15.2): `x ??= AnonFn` names it "x"
            // when the target is a bare IdentifierReference.
            if (a.target.data == .identifier) {
                try self.maybeNameAnonymousValue(a.value, value, a.target.data.identifier);
            }
            try self.assignTo(env, a.target, value);
            return value;
        },
        else => {
            const current = try self.evalExpression(env, a.target);
            defer current.deinit();
            const rhs = try self.evalExpression(env, a.value);
            defer rhs.deinit();
            const result = try applyBinaryOp(self, compoundToBinary(a.op), current, rhs);
            try self.assignTo(env, a.target, result);
            return result;
        },
    }
}

/// Avoid the general coercion dispatcher for the overwhelmingly common
/// Number/Number arithmetic and relational cases. The operands were still
/// evaluated left-to-right above; this only skips work after both are values.
fn numericBinaryFastPath(op: zparser.BinaryOp, left: JSValue, right: JSValue) ?JSValue {
    if (!left.isNumber() or !right.isNumber()) return null;
    const l = left.asNumber();
    const r = right.asNumber();
    return switch (op) {
        .add => JSValue.fromNumber(l + r),
        .sub => JSValue.fromNumber(l - r),
        .mul => JSValue.fromNumber(l * r),
        .div => JSValue.fromNumber(l / r),
        .mod => JSValue.fromNumber(@rem(l, r)),
        .lt => JSValue.fromBool(l < r),
        .gt => JSValue.fromBool(l > r),
        .le => JSValue.fromBool(l <= r),
        .ge => JSValue.fromBool(l >= r),
        .eq, .eqeqeq => JSValue.fromBool(l == r),
        .ne, .noteqeq => JSValue.fromBool(l != r),
        else => null,
    };
}

/// Every binary operator except `instanceof`/`in` (the caller's). Object
/// operands are reduced first -- ToPrimitive with hint "default" for `+`,
/// "number" for the relational operators, ToNumeric for arithmetic/
/// bitwise/shift operators -- the left operand fully before the right
/// one (a throw from the left means the right is never converted), so
/// `stringConcat`/`bigintArithmetic`/`coercion.binaryOp` only ever see
/// primitives. `==`/`!=` keep `looseEqualsJS`, which does its own
/// spec-shaped reduction. Shared by binary expressions and compound
/// assignment.
pub fn applyBinaryOp(self: *Interpreter, op: zparser.BinaryOp, l: JSValue, r: JSValue) anyerror!JSValue {
    const allocator = self.gc_allocator;
    switch (op) {
        .instanceof, .in => unreachable,
        .eqeqeq, .noteqeq => return coercion.binaryOp(allocator, op, l, r),
        .eq => return JSValue.fromBool(try self.looseEqualsJS(allocator, l, r)),
        .ne => return JSValue.fromBool(!try self.looseEqualsJS(allocator, l, r)),
        .add => {
            const lp = try self.toPrimitive(l, .default);
            defer lp.deinit();
            const rp = try self.toPrimitive(r, .default);
            defer rp.deinit();
            if (try self.stringConcat(lp, rp)) |s| return s;
            try rejectSymbolOperands(self, lp, rp);
            if (try self.bigintArithmetic(op, lp, rp)) |n| return n;
            return coercion.binaryOp(allocator, op, lp, rp);
        },
        .lt, .gt, .le, .ge => {
            const lp = try self.toPrimitive(l, .number);
            defer lp.deinit();
            const rp = try self.toPrimitive(r, .number);
            defer rp.deinit();
            try rejectSymbolOperands(self, lp, rp);
            return coercion.binaryOp(allocator, op, lp, rp);
        },
        else => {
            const ln = try self.toNumericJS(l);
            defer ln.deinit();
            const rn = try self.toNumericJS(r);
            defer rn.deinit();
            if (try self.bigintArithmetic(op, ln, rn)) |n| return n;
            return coercion.binaryOp(allocator, op, ln, rn);
        },
    }
}

fn rejectSymbolOperands(self: *Interpreter, a: JSValue, b: JSValue) anyerror!void {
    if (a.isSymbol() or b.isSymbol()) {
        return self.throwError(.type_error, "Cannot convert a Symbol value to a number", .{});
    }
}

fn assignSuperProperty(self: *Interpreter, sproto: JSValue, receiver: JSValue, key: []const u8, value: JSValue) anyerror!void {
    if (sproto.isNull() or sproto.isUndefined()) {
        return self.throwError(.type_error, "Cannot set properties of null (setting '{s}')", .{key});
    }
    const obj_proto: ?JSValue = if (sproto.isObject()) sproto else if (sproto.isFunction()) try self.functionStatics(sproto) else null;
    if (obj_proto) |op| {
        const Box = @TypeOf(op.asObject().*);
        var cur: ?*const @TypeOf(op.asObject().value) = &op.asObject().value;
        while (cur) |o| : (cur = o.getPrototype()) {
            const cur_box: *const Box = @fieldParentPtr("value", o);
            if (@import("module_namespace.zig").info(self, JSValue.fromObject(@constCast(cur_box))) != null) {
                // Module Namespace Exotic Object [[Set]] unconditionally returns false
                // without triggering deferred evaluation.
                return self.throwError(.type_error, "Cannot assign to read only property '{s}' of module namespace", .{key});
            }
            if (o.getOwnRecord(key)) |rec| {
                if (rec.isAccessor()) {
                    const setter = rec.setter orelse
                        return self.throwError(.type_error, "Cannot set property {s} of #<Object> which has only a getter", .{key});
                    _ = try self.callValue(setter, receiver, &.{value}, key);
                    return;
                }
                if (!rec.descriptor.writable) {
                    return self.throwError(.type_error, "Cannot assign to read only property '{s}'", .{key});
                }
                break;
            }
        }
    }
    if (@import("module_namespace.zig").info(self, receiver)) |ns| {
        // ECMA-262 OrdinarySetWithOwnDescriptor calls Receiver.[[GetOwnProperty]](P)
        // before [[DefineOwnProperty]]: triggers deferred eval / TDZ for non-symbol-like keys
        // and ignores symbol-like keys (Symbol / "then" on deferred namespace).
        const desc = try @import("module_namespace.zig").getOwnPropertyDescriptor(self, ns, key);
        desc.deinit();
        return self.throwError(.type_error, "Cannot assign to read only property '{s}' of module namespace", .{key});
    }
    try self.setPropertyOnValue(receiver, key, value);
}

pub fn assignTo(self: *Interpreter, env: *Environment, target: *zparser.Node, value: JSValue) anyerror!void {
    switch (target.data) {
        // env.assign takes ownership -- retain, matching bindPattern's
        // convention (the caller keeps its own reference to `value`).
        .identifier => |name| env.assign(name, value.retain()) catch |err| return switch (err) {
            error.ReferenceError => blk: {
                if (self.global_object) |go| {
                    if (go.asObject().value.has(name) or (self.in_sloppy_eval and !self.strict_mode)) {
                        try self.setPropertyOnValue(go, name, value);
                        break :blk;
                    }
                } else if (self.in_sloppy_eval and !self.strict_mode) {
                    try self.global_env.define(self.gc_allocator, name, value.retain());
                    break :blk;
                }
                break :blk self.throwError(.reference_error, "{s} is not defined", .{name});
            },
            error.BeforeInitialization => self.throwError(.reference_error, "Cannot access '{s}' before initialization", .{name}),
            error.ImmutableBinding => self.throwError(.type_error, "Assignment to constant variable.", .{}),
        },
        .paren => |inner| try self.assignTo(env, inner, value),
        .member => |m| {
            if (m.object.data == .super_expr) {
                const sproto = try resolveSuperBase(self, env);
                defer sproto.deinit();
                const pk = try self.memberKeyString(env, m);
                defer pk.free(self.gc_allocator);
                const receiver = env.resolveThis();
                defer receiver.deinit();
                return assignSuperProperty(self, sproto, receiver, pk.key, value);
            }
            const obj = try self.evalExpression(env, m.object);
            // Owned (evalExpression's); the setters only borrow it.
            defer obj.deinit();
            if (privateMemberName(m)) |pn| return self.privateSet(env, obj, pn, value);
            if (m.computed) {
                const pv = try self.evalExpression(env, m.property);
                defer pv.deinit();
                if (obj.isNull() or obj.isUndefined()) {
                    return self.throwError(.type_error, "Cannot set properties of {s}", .{if (obj.isNull()) "null" else "undefined"});
                }
                const key = try self.encodeKey(pv);
                defer self.gc_allocator.free(key);
                return self.setPropertyOnValue(obj, key, value);
            }
            const pk = try self.memberKeyString(env, m);
            defer pk.free(self.gc_allocator);
            return self.setPropertyOnValue(obj, pk.key, value);
        },
        else => return error.NotImplemented,
    }
}

/// `++`/`--` on a member target (13.4.2-13.4.5): base and key are
/// evaluated ONCE, RequireObjectCoercible(base) runs before
/// ToPropertyKey(key), the old value is ToNumeric'd exactly once, and the
/// write goes to the same (base, key) reference that was read.
fn evalMemberUpdate(self: *Interpreter, env: *Environment, m: anytype, is_inc: bool, is_prefix: bool) anyerror!JSValue {
    var key_owned: ?[]const u8 = null;
    defer if (key_owned) |ko| self.gc_allocator.free(ko);

    var old: JSValue = undefined;
    var sproto: ?JSValue = null;
    defer if (sproto) |sp| sp.deinit();
    var receiver: ?JSValue = null;
    defer if (receiver) |r| r.deinit();
    var base: ?JSValue = null;
    defer if (base) |b| b.deinit();
    var private_name: ?[]const u8 = null;
    var key: []const u8 = "";

    if (m.object.data == .super_expr) {
        sproto = try resolveSuperBase(self, env);
        receiver = env.resolveThis();
        if (m.computed) {
            const pv = try self.evalExpression(env, m.property);
            defer pv.deinit();
            const ko = try self.encodeKey(pv);
            key_owned = ko;
            key = ko;
        } else key = switch (m.property.data) {
            .identifier => |name| name,
            else => return error.NotImplemented,
        };
        if (sproto.?.isNull() or sproto.?.isUndefined()) {
            return self.throwError(.type_error, "Cannot read properties of null (reading '{s}')", .{key});
        }
        old = (try self.getFromProto(receiver.?, sproto.?, key)) orelse JSValue.UNDEFINED;
    } else {
        base = try self.evalExpression(env, m.object);
        const b = base.?;
        if (m.computed) {
            const pv = try self.evalExpression(env, m.property);
            defer pv.deinit();
            if (b.isNull() or b.isUndefined()) {
                return self.throwError(.type_error, "Cannot read properties of {s}", .{b.typeOf()});
            }
            const ko = try self.encodeKey(pv);
            key_owned = ko;
            key = ko;
            old = try self.getProperty(b, key);
        } else if (privateMemberName(m)) |pn| {
            private_name = pn;
            old = try self.privateGet(env, b, pn);
        } else {
            if (b.isNull() or b.isUndefined()) {
                return self.throwError(.type_error, "Cannot read properties of {s}", .{b.typeOf()});
            }
            key = switch (m.property.data) {
                .identifier => |name| name,
                else => return error.NotImplemented,
            };
            old = try self.getProperty(b, key);
        }
    }
    defer old.deinit();

    const old_num = try self.toNumericJS(old);
    var old_num_owned = true;
    defer if (old_num_owned) old_num.deinit();
    const new_val = try self.incDecOne(old_num, is_inc);
    var new_val_owned = true;
    defer if (new_val_owned) new_val.deinit();

    if (sproto) |sp| {
        try assignSuperProperty(self, sp, receiver.?, key, new_val);
    } else if (private_name) |pn| {
        try self.privateSet(env, base.?, pn, new_val);
    } else {
        try self.setPropertyOnValue(base.?, key, new_val);
    }

    if (is_prefix) {
        new_val_owned = false;
        return new_val;
    }
    // Postfix value: the ToNumeric'd old value (see `.post_inc` above).
    if (old_num.isBigInt()) {
        return try self.gcNewBigIntValue(try old_num.asBigInt().value.clone());
    }
    old_num_owned = false;
    return old_num;
}

fn resolveSuperBase(self: *Interpreter, env: *Environment) anyerror!JSValue {
    if (env.resolveThisEnv()) |te| {
        if (!te.this_initialized) {
            return self.throwError(.reference_error, "Must call super constructor in derived class before accessing 'this' or returning from derived constructor", .{});
        }
    }
    if (env.resolveSuperHome()) |home| {
        defer home.deinit();
        const object_builtins = @import("object_builtins.zig");
        return object_builtins.objectGetPrototypeOf(@ptrCast(self), self.gc_allocator, JSValue.UNDEFINED, &.{home});
    }
    return env.resolveSuperProto() orelse
        return self.throwError(.syntax_error, "'super' keyword unexpected here", .{});
}

pub fn evalCall(self: *Interpreter, env: *Environment, c: anytype) anyerror!JSValue {
    const arena = self.gc_allocator;
    // `super(args)`: the parent constructor invoked with the CURRENT
    // `this` (the instance under construction), armed as a
    // construction so the parent's without-new check passes.
    if (c.callee.data == .super_expr) {
        const sctor: JSValue = blk_sctor: {
            if (env.resolvePrivateCtx()) |p| {
                const cctx = interpreter_mod.classCtxFromOpaque(p);
                if (cctx.class_fn_box) |cfb| {
                    if (self.proto_refs.get(@intFromPtr(cfb))) |dyn| {
                        break :blk_sctor dyn.retain();
                    }
                }
            }
            break :blk_sctor env.resolveSuperCtor() orelse
                return self.throwError(.syntax_error, "'super' keyword unexpected here", .{});
        };
        defer sctor.deinit();
        const args = try self.evalArgs(env, c.args);
        defer freeArgs(self, args);
        if (!self.isConstructor(sctor)) {
            return self.throwError(.type_error, "Super constructor is not a constructor", .{});
        }
        const prev_target = self.construct_target;
        const prev_new_target = self.construct_new_target;
        const cur_nt = env.resolveNewTarget();
        defer cur_nt.deinit();
        self.construct_target = if (sctor.isFunction()) sctor.asFunction().value.ctx else null;
        self.construct_new_target = cur_nt.retain();
        defer {
            self.construct_target = prev_target;
            if (self.construct_new_target) |nt| nt.deinit();
            self.construct_new_target = prev_new_target;
        }
        const this_env = env.resolveThisEnv();
        const this_v = if (this_env) |te| (te.this_value orelse JSValue.UNDEFINED).retain() else env.resolveThis();
        defer this_v.deinit();
        const result = if (sctor.isFunction())
            try self.invokeFunctionAlloc(sctor, arena, this_v, args)
        else
            try self.constructValue(sctor, args, "super");
        if (this_env) |te| {
            if (te.this_initialized) {
                result.deinit();
                return self.throwError(.reference_error, "Super constructor may only be called once", .{});
            }
            const iclass = @import("interpreter_class.zig");
            const sctor_is_js = sctor.isProxy() or (sctor.isFunction() and (sctor.asFunction().value.call == iclass.closureCall or sctor.asFunction().value.call == iclass.classConstructorCall));
            const should_adopt = (sctor_is_js and @import("builtin_helpers.zig").isObjectLike(result)) or
                result.isFunction() or result.isArray() or result.isRegex() or
                (result.isTemporal() and self.temporal_protos.contains(@intFromPtr(result.asTemporal()))) or
                result.isTypedArray() or result.isArrayBuffer() or result.isDataView() or result.isSet() or result.isMap() or
                result.isPromise() or result.isDate();
            if (should_adopt) {
                // Exotic results built by a native parent (`class P extends
                // Promise`, `extends Date`, ...) take new.target's prototype
                // from the provisional `this`.
                if ((result.isFunction() or result.isArray() or result.isRegex() or result.isPromise() or result.isDate()) and this_v.isObject()) {
                    if (this_v.asObject().value.getPrototype()) |pp| {
                        const Box = @TypeOf(this_v.asObject().*);
                        const box: *Box = @fieldParentPtr("value", pp);
                        try self.setOwnedPrototype(result, JSValue.fromObject(box));
                    }
                }
                if (te.this_value) |previous| previous.deinit();
                te.this_value = result.retain();
                if (self.adopted_super_this) |previous| previous.deinit();
                self.adopted_super_this = result.retain();
            }
            te.this_initialized = true;
        }
        // The derived class's own instance fields initialize exactly
        // when super() returns (spec order: parent fields ran during
        // the parent ctor; own fields now; rest of the body after).
        if (self.pending_field_init) |p| {
            self.pending_field_init = null;
            const pc: *ClassCtx = @ptrCast(@alignCast(p));
            const this_v2 = if (this_env) |te| (te.this_value orelse JSValue.UNDEFINED).retain() else env.resolveThis();
            defer this_v2.deinit();
            try self.runInstanceFields(pc, this_v2);
        }
        if (this_env) |te| {
            if (!zvalue.equality.strictEquals(result, this_v)) result.deinit();
            return (te.this_value orelse JSValue.UNDEFINED).retain();
        }
        return result;
    }
    // `super.m(args)`: method looked up on the PARENT prototype but
    // invoked with the current `this` -- the whole point of super.
    if (c.callee.data == .member and c.callee.data.member.object.data == .super_expr) {
        const m = c.callee.data.member;
        const sproto = try resolveSuperBase(self, env);
        defer sproto.deinit();
        const pk = try self.memberKeyString(env, m);
        defer pk.free(self.gc_allocator);
        const this_v = env.resolveThis();
        defer this_v.deinit();
        if (sproto.isNull() or sproto.isUndefined()) {
            return self.throwError(.type_error, "Cannot read properties of null (reading '{s}')", .{pk.key});
        }
        const method = (try self.getFromProto(this_v, sproto, pk.key)) orelse JSValue.UNDEFINED;
        defer method.deinit();
        const args = try self.evalArgs(env, c.args);
        defer freeArgs(self, args);
        if (!method.isFunction() and !method.isProxy()) {
            return self.throwError(.type_error, "(intermediate value).{s} is not a function", .{pk.key});
        }
        return try self.callValue(method, this_v, args, pk.key);
    }
    var this_value: JSValue = JSValue.UNDEFINED;
    defer this_value.deinit();
    var callee_val: JSValue = undefined;
    var callee_unwrapped = c.callee;
    while (callee_unwrapped.data == .paren) callee_unwrapped = callee_unwrapped.data.paren;
    if (callee_unwrapped.data == .member) {
        const m = callee_unwrapped.data.member;
        const obj_opt = if (isOptionalChain(m.object)) try evalOptionalChain(self, env, m.object) else try self.evalExpression(env, m.object);
        const obj = obj_opt orelse return JSValue.UNDEFINED;
        if (m.optional and (obj.isUndefined() or obj.isNull())) {
            obj.deinit();
            return JSValue.UNDEFINED;
        }
        this_value = obj;
        if (privateMemberName(m)) |pn| {
            // `this.#m(args)` -- private method/field call, `this`
            // preserved like any member call.
            callee_val = try self.privateGet(env, obj, pn);
        } else if (m.computed) {
            const pv = try self.evalExpression(env, m.property);
            defer pv.deinit();
            if (obj.isNull() or obj.isUndefined()) {
                return self.throwError(.type_error, "Cannot read properties of {s}", .{if (obj.isNull()) "null" else "undefined"});
            }
            const key = try self.encodeKey(pv);
            defer self.gc_allocator.free(key);
            callee_val = try self.getProperty(obj, key);
        } else {
            const pk = try self.memberKeyString(env, m);
            defer pk.free(self.gc_allocator);
            callee_val = try self.getProperty(obj, pk.key);
        }
    } else {
        callee_val = (if (isOptionalChain(c.callee)) try evalOptionalChain(self, env, c.callee) else try self.evalExpression(env, c.callee)) orelse return JSValue.UNDEFINED;
    }
    defer callee_val.deinit();
    if (c.optional and (callee_val.isUndefined() or callee_val.isNull())) return JSValue.UNDEFINED;

    var call_args = try self.evalArgsInline(env, c.args);
    defer call_args.deinit(self.gc_allocator);
    const args = call_args.slice();

    // Best-effort callee name for the "is not a function" message --
    // no expression printer, just the two cheap cases. Needed both
    // for the immediate check below AND (a no-trap proxy chain whose
    // target still isn't callable) inside callValue's own recursion.
    const callee_name: []const u8 = switch (callee_unwrapped.data) {
        .identifier => |name| name,
        .member => |m| if (!m.computed and m.property.data == .identifier) m.property.data.identifier else "expression",
        else => "expression",
    };
    if (!callee_val.isFunction() and !callee_val.isProxy() and !self.isFunctionPrototype(callee_val)) {
        return self.throwError(.type_error, "{s} is not a function", .{callee_name});
    }

    // Direct eval: a call written literally as `eval(...)` where `eval`
    // still refers to the intrinsic runs its string argument in the
    // CURRENT scope (always-strict -> a child of it). Any other reference
    // to eval (aliased, member access, optional call `eval?.(...)`) is
    // indirect and runs the global native below.
    if (!c.optional and callee_val.isFunction()) {
        if (self.eval_fn) |ev| {
            if (callee_unwrapped.data == .identifier and std.mem.eql(u8, callee_unwrapped.data.identifier, "eval") and callee_val.asFunction() == ev.asFunction()) {
                if (args.len == 0) return JSValue.UNDEFINED;
                if (!args[0].isString()) return args[0].retain();
                return self.evalSource(env, args[0].asString().value.data);
            }
        }
    }
    return try self.callValue(callee_val, this_value, args, callee_name);
}

fn getTemplateObject(self: *Interpreter, node: *zparser.Node, cooked: []const ?[]const u8, raw: []const []const u8) anyerror!JSValue {
    const site_key = @intFromPtr(node);
    if (self.template_objects.get(site_key)) |cached| {
        return cached.retain();
    }
    var template_arr = try self.gcNewArray();
    errdefer template_arr.deinit();
    var raw_arr = try self.gcNewArray();
    errdefer raw_arr.deinit();

    for (cooked, raw) |c_opt, r_str| {
        const c_val = if (c_opt) |s| try self.gcNewString(s) else JSValue.UNDEFINED;
        _ = template_arr.asArray().value.push(c_val) catch |err| {
            c_val.deinit();
            return err;
        };
        const r_val = try self.gcNewString(r_str);
        _ = raw_arr.asArray().value.push(r_val) catch |err| {
            r_val.deinit();
            return err;
        };
    }

    raw_arr.asArray().value.setLengthWritable(false) catch {};
    (try self.arrayPropsObject(raw_arr)).asObject().value.freeze();

    const tmpl_bag = try self.arrayPropsObject(template_arr);
    try tmpl_bag.objectDefine("raw", raw_arr, .{ .writable = false, .enumerable = false, .configurable = false });
    template_arr.asArray().value.setLengthWritable(false) catch {};
    tmpl_bag.asObject().value.freeze();

    try self.template_objects.put(self.gc_allocator, site_key, template_arr.retain());
    return template_arr;
}

fn evalTaggedTemplate(self: *Interpreter, env: *Environment, node: *zparser.Node, tt: anytype) anyerror!JSValue {
    const arena = self.gc_allocator;
    var this_value: JSValue = JSValue.UNDEFINED;
    defer this_value.deinit();
    var callee_val: JSValue = undefined;
    if (tt.tag.data == .member and tt.tag.data.member.object.data == .super_expr) {
        const m = tt.tag.data.member;
        const pk = try self.memberKeyString(env, m);
        defer pk.free(arena);
        const sproto: JSValue = blk: {
            if (env.resolveSuperHome()) |home| {
                defer home.deinit();
                const p = home.asObject().value.getPrototype();
                break :blk if (p) |pp| inner: {
                    const Box = @TypeOf(home.asObject().*);
                    const box: *Box = @fieldParentPtr("value", pp);
                    break :inner (JSValue.fromObject(box)).retain();
                } else JSValue.NULL;
            }
            break :blk env.resolveSuperProto() orelse
                return self.throwError(.syntax_error, "'super' keyword unexpected here", .{});
        };
        defer sproto.deinit();
        callee_val = try self.getProperty(sproto, pk.key);
        this_value = env.resolveThis();
    } else if (tt.tag.data == .member) {
        const m = tt.tag.data.member;
        const obj = try self.evalExpression(env, m.object);
        this_value = obj;
        if (privateMemberName(m)) |pn| {
            callee_val = try self.privateGet(env, obj, pn);
        } else {
            const pk = try self.memberKeyString(env, m);
            defer pk.free(arena);
            callee_val = try self.getProperty(obj, pk.key);
        }
    } else {
        callee_val = try self.evalExpression(env, tt.tag);
    }
    defer callee_val.deinit();

    const tmpl_obj = try getTemplateObject(self, node, tt.cooked, tt.raw);
    const total_args = 1 + tt.expressions.len;
    const args = try arena.alloc(JSValue, total_args);
    var built: usize = 1;
    args[0] = tmpl_obj;
    defer {
        for (args[0..built]) |a| a.deinit();
        arena.free(args);
    }
    for (tt.expressions) |expr| {
        args[built] = try self.evalExpression(env, expr);
        built += 1;
    }

    const callee_name: []const u8 = switch (tt.tag.data) {
        .identifier => |name| name,
        .member => |m| if (!m.computed and m.property.data == .identifier) m.property.data.identifier else "expression",
        else => "expression",
    };
    if (!callee_val.isFunction() and !callee_val.isProxy() and !self.isFunctionPrototype(callee_val)) {
        return self.throwError(.type_error, "{s} is not a function", .{callee_name});
    }
    return try self.callValue(callee_val, this_value, args, callee_name);
}

/// ECMA-262 15.10 HasCallInTailPosition evaluator for tree-walker returns.
/// Evaluates `node` in tail position; when the terminal operation is an
/// eligible call or tagged template, stores `self.pending_tail_call` and
/// returns `error.JsTailCall` so the trampoline in `invokeFunctionNode`
/// can tear down the current frame before invoking the callee.
pub fn evalTailExpression(self: *Interpreter, env: *Environment, node: *zparser.Node) anyerror!JSValue {
    if (self.stack_limit != 0 and @frameAddress() < self.stack_limit) {
        return self.throwError(.range_error, "Maximum call stack size exceeded", .{});
    }
    switch (node.data) {
        .paren => |inner| return self.evalTailExpression(env, inner),
        .sequence => |items| {
            if (items.len == 0) return JSValue.UNDEFINED;
            for (items[0 .. items.len - 1]) |item| {
                const v = try self.evalExpression(env, item);
                v.deinit();
            }
            return self.evalTailExpression(env, items[items.len - 1]);
        },
        .conditional => |c| {
            const cond = try self.evalExpression(env, c.test_expr);
            const truthy = coercion.isTruthy(cond);
            cond.deinit();
            return self.evalTailExpression(env, if (truthy) c.consequent else c.alternate);
        },
        .logical => |l| {
            const left = try self.evalExpression(env, l.left);
            const short_circuit = switch (l.op) {
                .and_op => !coercion.isTruthy(left),
                .or_op => coercion.isTruthy(left),
                .nullish => !left.isNull() and !left.isUndefined(),
            };
            if (short_circuit) return left;
            left.deinit();
            return self.evalTailExpression(env, l.right);
        },
        .call => |c| {
            if (c.callee.data == .super_expr or c.optional) {
                return self.evalExpression(env, node);
            }
            return evalCallTail(self, env, c);
        },
        .tagged_template => |tt| return evalTaggedTemplateTail(self, env, node, tt),
        else => return self.evalExpression(env, node),
    }
}

fn evalCallTail(self: *Interpreter, env: *Environment, c: anytype) anyerror!JSValue {
    const arena = self.gc_allocator;
    if (c.callee.data == .member and c.callee.data.member.object.data == .super_expr) {
        const m = c.callee.data.member;
        const sproto = try resolveSuperBase(self, env);
        defer sproto.deinit();
        const pk = try self.memberKeyString(env, m);
        defer pk.free(arena);
        var moved_super = false;
        const this_v = env.resolveThis();
        errdefer if (!moved_super) this_v.deinit();
        if (sproto.isNull() or sproto.isUndefined()) {
            return self.throwError(.type_error, "Cannot read properties of null (reading '{s}')", .{pk.key});
        }
        const method = (try self.getFromProto(this_v, sproto, pk.key)) orelse JSValue.UNDEFINED;
        errdefer if (!moved_super) method.deinit();
        const args = try self.evalArgs(env, c.args);
        if (!method.isFunction() and !method.isProxy()) {
            freeArgs(self, args);
            return self.throwError(.type_error, "(intermediate value).{s} is not a function", .{pk.key});
        }
        const owned_args = try arena.dupe(JSValue, args);
        arena.free(args);
        self.pending_tail_call = .{ .callee = method, .this_value = this_v, .args = owned_args };
        moved_super = true;
        return error.JsTailCall;
    }

    var moved_to_tc = false;
    var this_value: JSValue = JSValue.UNDEFINED;
    errdefer if (!moved_to_tc) this_value.deinit();
    var callee_val: JSValue = undefined;
    var callee_unwrapped = c.callee;
    while (callee_unwrapped.data == .paren) callee_unwrapped = callee_unwrapped.data.paren;
    if (callee_unwrapped.data == .member) {
        const m = callee_unwrapped.data.member;
        const obj_opt = if (isOptionalChain(m.object)) try evalOptionalChain(self, env, m.object) else try self.evalExpression(env, m.object);
        const obj = obj_opt orelse return JSValue.UNDEFINED;
        if (m.optional and (obj.isUndefined() or obj.isNull())) {
            obj.deinit();
            return JSValue.UNDEFINED;
        }
        this_value = obj;
        if (privateMemberName(m)) |pn| {
            callee_val = try self.privateGet(env, obj, pn);
        } else if (m.computed) {
            const pv = try self.evalExpression(env, m.property);
            defer pv.deinit();
            if (obj.isNull() or obj.isUndefined()) {
                return self.throwError(.type_error, "Cannot read properties of {s}", .{if (obj.isNull()) "null" else "undefined"});
            }
            const key = try self.encodeKey(pv);
            defer arena.free(key);
            callee_val = try self.getProperty(obj, key);
        } else {
            const pk = try self.memberKeyString(env, m);
            defer pk.free(arena);
            callee_val = try self.getProperty(obj, pk.key);
        }
    } else {
        callee_val = (if (isOptionalChain(c.callee)) try evalOptionalChain(self, env, c.callee) else try self.evalExpression(env, c.callee)) orelse return JSValue.UNDEFINED;
    }
    errdefer if (!moved_to_tc) callee_val.deinit();

    var call_args = try self.evalArgsInline(env, c.args);
    var args_moved = false;
    defer if (!args_moved) call_args.deinit(arena);
    const args = call_args.slice();

    const callee_name: []const u8 = switch (callee_unwrapped.data) {
        .identifier => |name| name,
        .member => |m| if (!m.computed and m.property.data == .identifier) m.property.data.identifier else "expression",
        else => "expression",
    };
    if (!callee_val.isFunction() and !callee_val.isProxy() and !self.isFunctionPrototype(callee_val)) {
        return self.throwError(.type_error, "{s} is not a function", .{callee_name});
    }

    // Direct eval is NEVER a tail call (ECMA-262 15.10).
    if (callee_val.isFunction()) {
        if (self.eval_fn) |ev| {
            if (callee_unwrapped.data == .identifier and std.mem.eql(u8, callee_unwrapped.data.identifier, "eval") and callee_val.asFunction() == ev.asFunction()) {
                const ev_res = if (args.len == 0)
                    JSValue.UNDEFINED
                else if (!args[0].isString())
                    args[0].retain()
                else
                    try self.evalSource(env, args[0].asString().value.data);
                callee_val.deinit();
                this_value.deinit();
                return ev_res;
            }
        }
    }

    const owned_args = try arena.alloc(JSValue, args.len);
    @memcpy(owned_args, args);
    if (call_args.heap_slice) |hs| arena.free(hs);
    args_moved = true;
    self.pending_tail_call = .{
        .callee = callee_val,
        .this_value = this_value,
        .args = owned_args,
    };
    moved_to_tc = true;
    return error.JsTailCall;
}

fn evalTaggedTemplateTail(self: *Interpreter, env: *Environment, node: *zparser.Node, tt: anytype) anyerror!JSValue {
    const arena = self.gc_allocator;
    var moved_to_tc = false;
    var this_value: JSValue = JSValue.UNDEFINED;
    errdefer if (!moved_to_tc) this_value.deinit();
    var callee_val: JSValue = undefined;
    if (tt.tag.data == .member and tt.tag.data.member.object.data == .super_expr) {
        const m = tt.tag.data.member;
        const pk = try self.memberKeyString(env, m);
        defer pk.free(arena);
        const sproto: JSValue = blk: {
            if (env.resolveSuperHome()) |home| {
                defer home.deinit();
                const p = home.asObject().value.getPrototype();
                break :blk if (p) |pp| inner: {
                    const Box = @TypeOf(home.asObject().*);
                    const box: *Box = @fieldParentPtr("value", pp);
                    break :inner (JSValue.fromObject(box)).retain();
                } else JSValue.NULL;
            }
            break :blk env.resolveSuperProto() orelse
                return self.throwError(.syntax_error, "'super' keyword unexpected here", .{});
        };
        defer sproto.deinit();
        callee_val = try self.getProperty(sproto, pk.key);
        this_value = env.resolveThis();
    } else if (tt.tag.data == .member) {
        const m = tt.tag.data.member;
        const obj = try self.evalExpression(env, m.object);
        this_value = obj;
        if (privateMemberName(m)) |pn| {
            callee_val = try self.privateGet(env, obj, pn);
        } else {
            const pk = try self.memberKeyString(env, m);
            defer pk.free(arena);
            callee_val = try self.getProperty(obj, pk.key);
        }
    } else {
        callee_val = try self.evalExpression(env, tt.tag);
    }
    errdefer if (!moved_to_tc) callee_val.deinit();

    const tmpl_obj = try getTemplateObject(self, node, tt.cooked, tt.raw);
    const total_args = 1 + tt.expressions.len;
    const args = try arena.alloc(JSValue, total_args);
    var built: usize = 1;
    args[0] = tmpl_obj;
    errdefer if (!moved_to_tc) {
        for (args[0..built]) |a| a.deinit();
        arena.free(args);
    };
    for (tt.expressions) |expr| {
        args[built] = try self.evalExpression(env, expr);
        built += 1;
    }

    const callee_name: []const u8 = switch (tt.tag.data) {
        .identifier => |name| name,
        .member => |m| if (!m.computed and m.property.data == .identifier) m.property.data.identifier else "expression",
        else => "expression",
    };
    if (!callee_val.isFunction() and !callee_val.isProxy() and !self.isFunctionPrototype(callee_val)) {
        return self.throwError(.type_error, "{s} is not a function", .{callee_name});
    }
    self.pending_tail_call = .{
        .callee = callee_val,
        .this_value = this_value,
        .args = args,
    };
    moved_to_tc = true;
    return error.JsTailCall;
}

/// Invokes `callee` (`.function` or `.proxy`, recursively unwrapping
/// nested proxies) with `this_value`/`args` -- the tail of every
/// plain function call, and a Proxy's `apply` trap dispatch (or its
/// no-trap fallback: delegate to target directly). Only ever called
/// with a callee already confirmed to be one of those two tags.
/// `callee_name` is only used for the "is not a function" message a
/// no-trap proxy chain can still hit if its target (transitively)
/// isn't callable -- e.g. `(new Proxy({}, {}))()`.
pub fn callValue(self: *Interpreter, callee: JSValue, this_value: JSValue, args: []const JSValue, callee_name: []const u8) anyerror!JSValue {
    if (@import("builtin").mode == .debug and self.no_reenter_js_depth > 0) {
        @panic("JS reentry attempted while inside a NativeFastFn marked no_reenter_js");
    }
    try self.checkStack();
    if (callee.isProxy()) {
        const box = callee.asProxy();
        if (box.value.handler.isNull()) {
            return self.throwError(.type_error, "Cannot perform 'apply' on a proxy that has been revoked", .{});
        }
        if (!property_desc.isCallableWithInterp(self, box.value.target)) {
            return self.throwError(.type_error, "{s} is not a function", .{callee_name});
        }
        if (try self.proxyTrap(box, "apply")) |trap_fn| {
            defer trap_fn.deinit();
            const args_array = try self.argsToArray(args);
            defer args_array.deinit();
            return try self.callValue(trap_fn, box.value.handler, &.{ box.value.target, this_value, args_array }, "apply");
        }
        return self.callValue(box.value.target, this_value, args, callee_name);
    }
    if (self.isFunctionPrototype(callee)) return JSValue.UNDEFINED;
    if (!callee.isFunction()) return self.throwError(.type_error, "{s} is not a function", .{callee_name});
    return try self.invokeFunction(callee, this_value, args);
}

pub const CallArgs = struct {
    inline_buf: [4]JSValue = undefined,
    heap_slice: ?[]const JSValue = null,
    len: usize = 0,

    pub fn slice(self: *const CallArgs) []const JSValue {
        if (self.heap_slice) |hs| return hs;
        return self.inline_buf[0..self.len];
    }

    pub fn deinit(self: *CallArgs, allocator: Allocator) void {
        for (self.slice()) |a| a.deinit();
        if (self.heap_slice) |hs| allocator.free(hs);
    }
};

pub fn evalArgsInline(self: *Interpreter, env: *Environment, arg_nodes: []const *zparser.Node) anyerror!CallArgs {
    var has_spread = false;
    for (arg_nodes) |arg_node| {
        if (arg_node.data == .spread) {
            has_spread = true;
            break;
        }
    }
    if (!has_spread and arg_nodes.len <= 4) {
        var res = CallArgs{ .len = arg_nodes.len };
        var idx: usize = 0;
        errdefer for (res.inline_buf[0..idx]) |v| v.deinit();
        for (arg_nodes) |arg_node| {
            res.inline_buf[idx] = try self.evalExpression(env, arg_node);
            idx += 1;
        }
        return res;
    }
    const heap_slice = try self.evalArgs(env, arg_nodes);
    return CallArgs{ .heap_slice = heap_slice };
}

pub fn evalArgs(self: *Interpreter, env: *Environment, arg_nodes: []const *zparser.Node) anyerror![]const JSValue {
    const arena = self.gc_allocator;
    var args: std.ArrayList(JSValue) = .empty;
    errdefer {
        for (args.items) |a| a.deinit();
        args.deinit(arena);
    }
    for (arg_nodes) |arg_node| {
        if (arg_node.data == .spread) {
            const spread_val = try self.evalExpression(env, arg_node.data.spread);
            defer spread_val.deinit();
            const items = try self.iterableItems(spread_val);
            defer arena.free(items);
            for (items) |item| {
                const r = item.retain();
                args.append(arena, r) catch |err| {
                    r.deinit();
                    return err;
                };
            }
        } else {
            const v = try self.evalExpression(env, arg_node);
            args.append(arena, v) catch |err| {
                v.deinit();
                return err;
            };
        }
    }
    return args.toOwnedSlice(arena);
}

/// Releases what `evalArgs` returned: every value is owned by the
/// caller (callees borrow their arguments and retain what they keep),
/// so the call site drops them once the call has returned.
fn freeArgs(self: *Interpreter, args: []const JSValue) void {
    for (args) |a| a.deinit();
    self.gc_allocator.free(args);
}

/// ECMA-262 10.2.2 [[Construct]], narrowed: fresh object wired to
/// F.prototype, constructor called with it as `this`, and an
/// object-like return value overrides the instance (a primitive
/// return is ignored -- the real rule). Delegates entirely to
/// `constructValue` (below), which also handles a Proxy `construct`
/// trap (or its no-trap fallback: delegate to target's own
/// [[Construct]]) recursively through nested proxies.
pub fn evalNew(self: *Interpreter, env: *Environment, n: anytype) anyerror!JSValue {
    const callee = try self.evalExpression(env, n.callee);
    // Owned (evalExpression's); constructValue only borrows it. Safe to
    // drop: the instance retains its own prototype (setOwnedPrototype).
    defer callee.deinit();
    const callee_name: []const u8 = switch (n.callee.data) {
        .identifier => |name| name,
        else => "expression",
    };
    // `new Foo` with no parens at all (args == null) is `new Foo()`.
    const args = try self.evalArgs(env, n.args orelse &.{});
    defer freeArgs(self, args);
    return self.constructValue(callee, args, callee_name);
}

/// ECMA-262 IsConstructor: does `v` implement [[Construct]]? Unwraps
/// proxies to their target (a Proxy is a constructor iff its target
/// is, regardless of whether a `construct` trap is present).
pub fn isConstructor(self: *Interpreter, v: JSValue) bool {
    _ = self;
    var cur = v;
    var depth: usize = 0;
    while (cur.isProxy() and depth < 256) : (depth += 1) {
        if (cur.asProxy().value.handler.isNull()) return false;
        cur = cur.asProxy().value.target;
    }
    return cur.isFunction() and cur.asFunction().value.constructable;
}

pub fn constructValue(self: *Interpreter, callee: JSValue, args: []const JSValue, callee_name: []const u8) anyerror!JSValue {
    return self.constructValueWithNewTarget(callee, args, callee, callee_name);
}

/// [[Construct]] with target and newTarget kept separate. The newTarget
/// prototype is read once, before the constructor runs, and retained in the
/// construction context so native constructors can create branded exotics with
/// the caller-selected prototype.
pub fn constructValueWithNewTarget(self: *Interpreter, target: JSValue, args: []const JSValue, new_target: JSValue, callee_name: []const u8) anyerror!JSValue {
    try self.checkStack();
    if (target.isProxy()) {
        const box = target.asProxy();
        if (box.value.handler.isNull()) {
            return self.throwError(.type_error, "Cannot perform 'construct' on a proxy that has been revoked", .{});
        }
        if (!self.isConstructor(box.value.target)) {
            return self.throwError(.type_error, "{s} is not a constructor", .{callee_name});
        }
        if (try self.proxyTrap(box, "construct")) |trap_fn| {
            defer trap_fn.deinit();
            const args_array = try self.argsToArray(args);
            defer args_array.deinit();
            const res = try self.callValue(trap_fn, box.value.handler, &.{ box.value.target, args_array, new_target }, "construct");
            if (!@import("builtin_helpers.zig").isObjectLike(res)) {
                res.deinit();
                return self.throwError(.type_error, "'construct' on proxy: trap returned non-object", .{});
            }
            return res;
        }
        return self.constructValueWithNewTarget(box.value.target, args, new_target, callee_name);
    }
    if (!target.isFunction() or !target.asFunction().value.constructable) {
        return self.throwError(.type_error, "{s} is not a constructor", .{callee_name});
    }

    // BoundFunctionCreate forwards [[Construct]] to its target before
    // GetPrototypeFromConstructor observes newTarget.prototype. The bound
    // this value is deliberately ignored for construction.
    if (function_builtins.boundContext(target)) |bound| {
        const combined = try self.gc_allocator.alloc(JSValue, bound.pre_args.len + args.len);
        defer self.gc_allocator.free(combined);
        @memcpy(combined[0..bound.pre_args.len], bound.pre_args);
        @memcpy(combined[bound.pre_args.len..], args);
        const effective_new_target = if (zvalue.equality.strictEquals(target, new_target)) bound.target else new_target;
        return self.constructValueWithNewTarget(bound.target, combined, effective_new_target, callee_name);
    }

    // Switch to the target constructor's realm (ECMA-262 10.2.2 / 10.3.2):
    // both pre-validation errors and GetPrototypeFromConstructor execute with
    // target.[[Realm]] active.
    const target_realm = self.fnRealm(target);
    const prev_realm = self.switchRealm(target_realm);
    defer self.restoreRealm(prev_realm);

    // Pre-prototype validation for builtins that validate arguments before OrdinaryCreateFromConstructor:
    var dv_pre: ?arraybuffer_builtins.DataViewPrevalidated = null;
    var ab_pre: ?arraybuffer_builtins.ArrayBufferPrevalidated = null;
    if (promise_builtins.isPromiseConstructor(target)) {
        const executor = if (args.len > 0) args[0] else JSValue.UNDEFINED;
        if (!executor.isFunction()) {
            return self.throwError(.type_error, "Promise resolver {s} is not a function", .{executor.typeOf()});
        }
    } else if (arraybuffer_builtins.isTypedArrayConstructor(target)) {
        if (args.len > 0) {
            const first = args[0];
            if (first.isSymbol() or first.isBigInt()) {
                return self.throwError(.type_error, "Cannot convert a {s} value to a number", .{@tagName(first.tag())});
            }
        }
    } else if (arraybuffer_builtins.isDataViewConstructor(target)) {
        dv_pre = try arraybuffer_builtins.prevalidateDataViewArgs(self, args);
    } else if (arraybuffer_builtins.isArrayBufferOrSharedConstructor(target)) {
        ab_pre = try arraybuffer_builtins.prevalidateArrayBufferArgs(self, args);
    }

    // GetPrototypeFromConstructor observes newTarget.prototype exactly once.
    const observed_proto = try self.getProperty(new_target, "prototype");
    defer observed_proto.deinit();
    const has_custom_proto = @import("builtin_helpers.zig").isObjectLike(observed_proto);
    var nt_realm = target_realm;
    if (!has_custom_proto) {
        nt_realm = try self.getFunctionRealm(new_target);
    }
    const proto: JSValue = if (has_custom_proto)
        observed_proto
    else if (self.ctor_intrinsics.get(@intFromPtr(target.asFunction()))) |kind|
        self.protoForRealm(nt_realm, kind)
    else if (nt_realm) |nr|
        self.realmProtos(nr).object
    else
        self.protos.object;

    const instance = try self.gcNewObject();
    errdefer instance.deinit();
    if (proto.isObject() or !arraybuffer_builtins.isTypedArrayConstructor(target)) {
        try self.setOwnedPrototype(instance, proto);
    }

    const prev_target = self.construct_target;
    const prev_new_target = self.construct_new_target;
    const prev_proto = self.construct_proto;
    const prev_caller_realm = self.construct_caller_realm;
    const prev_dv_offset = self.pending_dataview_offset;
    const prev_dv_has_len = self.pending_dataview_has_len;
    const prev_dv_len = self.pending_dataview_len;
    const prev_ab_has_pre = self.pending_ab_has_pre;
    const prev_ab_len = self.pending_ab_len;
    const prev_ab_max = self.pending_ab_max;
    self.construct_target = target.asFunction().value.ctx;
    self.construct_new_target = new_target.retain();
    self.construct_proto = if (has_custom_proto or nt_realm != target_realm) proto.retain() else null;
    self.construct_caller_realm = prev_realm;
    if (dv_pre) |dvp| {
        self.pending_dataview_offset = dvp.byte_offset;
        self.pending_dataview_has_len = true;
        self.pending_dataview_len = dvp.byte_length;
    } else {
        self.pending_dataview_offset = null;
        self.pending_dataview_has_len = false;
        self.pending_dataview_len = null;
    }
    if (ab_pre) |abp| {
        self.pending_ab_has_pre = true;
        self.pending_ab_len = abp.byte_length;
        self.pending_ab_max = abp.max_byte_length;
    } else {
        self.pending_ab_has_pre = false;
        self.pending_ab_len = 0;
        self.pending_ab_max = null;
    }
    defer {
        self.construct_target = prev_target;
        self.construct_new_target.?.deinit();
        self.construct_new_target = prev_new_target;
        if (self.construct_proto) |cp| cp.deinit();
        self.construct_proto = prev_proto;
        self.construct_caller_realm = prev_caller_realm;
        self.pending_dataview_offset = prev_dv_offset;
        self.pending_dataview_has_len = prev_dv_has_len;
        self.pending_dataview_len = prev_dv_len;
        self.pending_ab_has_pre = prev_ab_has_pre;
        self.pending_ab_len = prev_ab_len;
        self.pending_ab_max = prev_ab_max;
    }

    const result = try target.asFunction().value.call(target.asFunction().value.ctx, self.gc_allocator, instance, args);
    return switch (result.tag()) {
        .object, .array, .function, .regex, .map, .set, .@"error", .date, .promise, .proxy, .array_buffer, .data_view, .typed_array, .temporal => result,
        else => instance,
    };
}

/// A non-computed member access whose property name starts with '#' can
/// only have come from `.#name` syntax (ordinary identifiers can't contain
/// '#') -- it denotes PRIVATE member access. Computed `obj["#x"]` remains a
/// normal string-keyed property, per spec.
fn privateMemberName(m: anytype) ?[]const u8 {
    if (m.computed) return null;
    if (m.property.data != .identifier) return null;
    const n = m.property.data.identifier;
    if (n.len > 0 and n[0] == '#') return n;
    return null;
}

fn compoundToBinary(op: zparser.AssignOp) zparser.BinaryOp {
    return switch (op) {
        .add => .add,
        .sub => .sub,
        .mul => .mul,
        .div => .div,
        .mod => .mod,
        .pow => .pow,
        .shl => .shl,
        .shr => .shr,
        .ushr => .ushr,
        .bitand => .bitand,
        .bitor => .bitor,
        .bitxor => .bitxor,
        .assign, .logical_and, .logical_or, .nullish => unreachable, // handled separately by evalAssignment
    };
}
