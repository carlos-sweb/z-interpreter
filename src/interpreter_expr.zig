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
