//! `Array.prototype` (basic + extended coverage) and the `Array`
//! constructor + statics. `normIndex` is `pub` here (used by
//! `arrayCopyWithin`/`arrayFill`/`arraySplice` in this file) -- also
//! reused by TypedArray's `taCopyWithin`/`taFill`/`taSlice`, which reach
//! it via `builtins.normIndex` (re-exported below, unchanged since batch
//! 4 -- `arraybuffer_builtins.zig` needs no edits for this move).
//! z-interpreter-refactor.md, Step 5 Phase A batch 5.

const std = @import("std");
const Allocator = std.mem.Allocator;
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;
const zstring = @import("zstring");

const interpreter_mod = @import("interpreter.zig");
const Interpreter = interpreter_mod.Interpreter;
const coercion = @import("coercion.zig");
const native_helpers = @import("native_helpers.zig");
const builtin_helpers = @import("builtin_helpers.zig");
const object_builtins = @import("object_builtins.zig");
const property_desc = @import("property_desc.zig");

pub const NativeFn = native_helpers.NativeFn;
const MethodSpec = native_helpers.MethodSpec;
const interp = native_helpers.interp;
const arg = native_helpers.arg;
const native = native_helpers.native;
const installBuiltin = builtin_helpers.installBuiltin;
const requireTag = builtin_helpers.requireTag;
const requireCallback = builtin_helpers.requireCallback;
const callCallback = builtin_helpers.callCallback;
const callCallbackWithThis = builtin_helpers.callCallbackWithThis;
const toIntSat = builtin_helpers.toIntSat;
const toLength = builtin_helpers.toLength;
const makeArrayIterator = builtin_helpers.makeArrayIterator;

/// See interpreter_expr.zig's twin of this helper: merges a WTF-8
/// high-surrogate tail with a low-surrogate head into the real 4-byte
/// UTF-8 astral sequence instead of leaving two lone WTF-8 surrogate
/// halves adjacent (z-string-surrogate-charat.md). Duplicated locally
/// rather than made pub+shared across files for one 8-line helper.
fn appendWtf8Merged(buf: *std.ArrayList(u8), allocator: Allocator, chunk: []const u8) !void {
    if (zstring.utf16.mergeSurrogateBoundary(buf.items, chunk)) |merged| {
        buf.items.len -= 3;
        try buf.appendSlice(allocator, &merged);
        try buf.appendSlice(allocator, chunk[3..]);
    } else {
        try buf.appendSlice(allocator, chunk);
    }
}

pub const array_methods = std.StaticStringMap(MethodSpec).initComptime(.{
    .{ "push", MethodSpec{ .call = arrayPush, .arity = 1 } },
    .{ "pop", MethodSpec{ .call = arrayPop, .arity = 0 } },
    .{ "shift", MethodSpec{ .call = arrayShift, .arity = 0 } },
    .{ "unshift", MethodSpec{ .call = arrayUnshift, .arity = 1 } },
    .{ "indexOf", MethodSpec{ .call = arrayIndexOf, .arity = 1 } },
    .{ "includes", MethodSpec{ .call = arrayIncludes, .arity = 1 } },
    .{ "join", MethodSpec{ .call = arrayJoin, .arity = 1 } },
    .{ "slice", MethodSpec{ .call = arraySlice, .arity = 2 } },
    .{ "concat", MethodSpec{ .call = arrayConcat, .arity = 1 } },
    .{ "reverse", MethodSpec{ .call = arrayReverse, .arity = 0 } },
    .{ "map", MethodSpec{ .call = arrayMap, .arity = 1 } },
    .{ "filter", MethodSpec{ .call = arrayFilter, .arity = 1 } },
    .{ "forEach", MethodSpec{ .call = arrayForEach, .arity = 1 } },
    .{ "reduce", MethodSpec{ .call = arrayReduce, .arity = 1 } },
    .{ "find", MethodSpec{ .call = arrayFind, .arity = 1 } },
    .{ "findIndex", MethodSpec{ .call = arrayFindIndex, .arity = 1 } },
    .{ "findLast", MethodSpec{ .call = arrayFindLast, .arity = 1 } },
    .{ "findLastIndex", MethodSpec{ .call = arrayFindLastIndex, .arity = 1 } },
    .{ "some", MethodSpec{ .call = arraySome, .arity = 1 } },
    .{ "every", MethodSpec{ .call = arrayEvery, .arity = 1 } },
    .{ "reduceRight", MethodSpec{ .call = arrayReduceRight, .arity = 1 } },
    .{ "flatMap", MethodSpec{ .call = arrayFlatMap, .arity = 1 } },
    .{ "at", MethodSpec{ .call = arrayAt, .arity = 1 } },
    .{ "lastIndexOf", MethodSpec{ .call = arrayLastIndexOf, .arity = 1 } },
    .{ "fill", MethodSpec{ .call = arrayFill, .arity = 1 } },
    .{ "copyWithin", MethodSpec{ .call = arrayCopyWithin, .arity = 2 } },
    .{ "flat", MethodSpec{ .call = arrayFlat, .arity = 0 } },
    .{ "splice", MethodSpec{ .call = arraySplice, .arity = 2 } },
    .{ "sort", MethodSpec{ .call = arraySort, .arity = 1 } },
    .{ "toString", MethodSpec{ .call = arrayToStringMethod, .arity = 0 } },
    .{ "toLocaleString", MethodSpec{ .call = arrayToLocaleString, .arity = 0 } },
    .{ "toReversed", MethodSpec{ .call = arrayToReversed, .arity = 0 } },
    .{ "toSorted", MethodSpec{ .call = arrayToSorted, .arity = 1 } },
    .{ "toSpliced", MethodSpec{ .call = arrayToSpliced, .arity = 2 } },
    .{ "with", MethodSpec{ .call = arrayWith, .arity = 2 } },
    .{ "keys", MethodSpec{ .call = arrayKeys, .arity = 0 } },
    .{ "values", MethodSpec{ .call = arrayValues, .arity = 0 } },
    .{ "entries", MethodSpec{ .call = arrayEntries, .arity = 0 } },
});

// ===== Array.prototype =====

fn arrayToLocaleString(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = args;
    const obj = try toArrayLikeObject(ctx, this_value, "toLocaleString");
    defer obj.deinit();
    const self = interp(ctx);
    const len = try arrayLikeLength(ctx, obj);
    if (len == 0) return self.gcNewString("");
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    var i: usize = 0;
    while (i < len) : (i += 1) {
        if (i > 0) try buf.append(allocator, ',');
        const elem = (try arrayLikeElem(ctx, allocator, obj, i)) orelse JSValue.UNDEFINED;
        defer elem.deinit();
        if (elem.isUndefined() or elem.isNull()) continue;
        const tl = try self.getProperty(elem, "toLocaleString");
        defer tl.deinit();
        const res = try self.callValue(tl, elem, &.{}, "toLocaleString");
        defer res.deinit();
        const s = try self.toDisplayStringJS(allocator, res);
        defer allocator.free(s);
        try appendWtf8Merged(&buf, allocator, s);
    }
    return self.gcNewString(buf.items);
}

fn requireArray(ctx: *anyopaque, this_value: JSValue, method: []const u8) anyerror!void {
    _ = try requireTag(ctx, this_value, .array, "Array.prototype.{s} called on a non-array", method);
}

/// array-generic-methods.md: real spec's `Array.prototype.*` methods
/// are generic -- they only require `this` to be object-coercible
/// (ToObject(this) fails solely for null/undefined), not a real
/// Array. Used by the methods converted below to accept any
/// array-like (`{length: N, 0: ..., 1: ...}`), matching
/// `Array.prototype.slice.call(arguments)`-style patterns. Kept
/// SEPARATE from `requireArray` (still used, unchanged, by the
/// mutators below whose bodies still do a direct `.array` union-field
/// access -- loosening THEIR guard without also rewriting their
/// bodies would trade a clean TypeError for a Zig-level union-access
/// panic; that conversion is Fase 2, not attempted here).
fn requireArrayLike(ctx: *anyopaque, this_value: JSValue, method: []const u8) anyerror!void {
    if (this_value.tag() == .undefined or this_value.tag() == .null) {
        return interp(ctx).throwError(.type_error, "Array.prototype.{s} called on null or undefined", .{method});
    }
}

fn toArrayLikeObject(ctx: *anyopaque, this_value: JSValue, method: []const u8) anyerror!JSValue {
    if (this_value.tag() == .undefined or this_value.tag() == .null) {
        return interp(ctx).throwError(.type_error, "Array.prototype.{s} called on null or undefined", .{method});
    }
    if (this_value.tag() == .array) return this_value.retain();
    return try property_desc.toObject(interp(ctx), this_value);
}

fn setArrayLikeIndex(self: *Interpreter, obj: JSValue, i: usize, val: JSValue) anyerror!void {
    var buf: [32]u8 = undefined;
    const key = std.fmt.bufPrint(&buf, "{d}", .{i}) catch unreachable;
    try self.setPropertyOnValue(obj, key, val);
}

fn deleteArrayLikeIndexOrThrow(self: *Interpreter, obj: JSValue, i: usize) anyerror!void {
    var buf: [32]u8 = undefined;
    const key = std.fmt.bufPrint(&buf, "{d}", .{i}) catch unreachable;
    if (!try self.deletePropertyOnValue(obj, key)) {
        return self.throwError(.type_error, "Cannot delete property '{s}'", .{key});
    }
}

fn setArrayLikeLength(self: *Interpreter, obj: JSValue, len: usize) anyerror!void {
    try self.setPropertyOnValue(obj, "length", JSValue.fromNumber(@floatFromInt(len)));
}

/// Generic array-like length (ECMA-262 LengthOfArrayLike): a real
/// `.array` keeps the existing fast path; anything else does
/// Get(obj, "length") + ToLength.
fn arrayLikeLength(ctx: *anyopaque, this_value: JSValue) anyerror!usize {
    if (this_value.tag() == .array and !interp(ctx).arguments_arrays.contains(@intFromPtr(this_value.asArray()))) {
        return this_value.asArray().value.length();
    }
    const self = interp(ctx);
    const len_v = try self.getProperty(this_value, "length");
    defer len_v.deinit();
    return toLength(self, len_v);
}

/// Generic array-like element read at index `i`: a real `.array` uses
/// the existing `liveElem` fast path; anything else checks `HasProperty`
/// first and returns `null` for missing properties, then `Get(obj, i)`.
fn arrayLikeElem(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, i: usize) anyerror!?JSValue {
    if (this_value.tag() == .array) return liveElem(ctx, allocator, this_value, i);
    const self = interp(ctx);
    var buf: [32]u8 = undefined;
    const key = std.fmt.bufPrint(&buf, "{d}", .{i}) catch unreachable;
    if (!try property_desc.hasProperty(self, this_value, key)) return null;
    return try self.getProperty(this_value, key);
}

const MAX_ARRAY_LIKE_LEN: usize = 9007199254740991; // 2^53 - 1

fn isArrayValue(self: *Interpreter, v: JSValue) anyerror!bool {
    var cur = v;
    while (cur.isProxy()) {
        if (cur.asProxy().value.handler.isNull()) {
            return self.throwError(.type_error, "Cannot perform 'IsArray' on a proxy that has been revoked", .{});
        }
        cur = cur.asProxy().value.target;
    }
    if (cur.isObject() and zvalue.equality.strictEquals(cur, self.protos.array)) return true;
    return cur.isArray() and !self.arguments_arrays.contains(@intFromPtr(cur.asArray()));
}

fn createDataPropertyOrThrow(self: *Interpreter, obj: JSValue, idx: usize, val: JSValue) anyerror!void {
    var buf: [32]u8 = undefined;
    const key = std.fmt.bufPrint(&buf, "{d}", .{idx}) catch unreachable;
    var d = property_desc.ParsedDesc{
        .has_value = true,
        .value = val,
        .has_writable = true,
        .writable = true,
        .has_enumerable = true,
        .enumerable = true,
        .has_configurable = true,
        .configurable = true,
    };
    if (!try property_desc.defineOwnProperty(self, obj, key, &d)) {
        return self.throwError(.type_error, "Cannot define property {s}, object is not extensible", .{key});
    }
}

const SpeciesResult = struct {
    arr: JSValue,
    is_default: bool,
};

fn arraySpeciesCreate(self: *Interpreter, allocator: Allocator, original: JSValue, len: usize) anyerror!SpeciesResult {
    // Fast path for ordinary arrays without own "constructor" or altered prototype/Array[@@species]
    if (self.current_realm == self.root_realm and original.tag() == .array and self.array_props.get(@intFromPtr(original.asArray())) == null and self.proto_refs.get(@intFromPtr(original.asArray())) == null) {
        if (self.global_env.get("Array")) |array_ctor| {
            const proto_ctor = self.protos.array.asObject().value.getOwn("constructor");
            if (proto_ctor != null and zvalue.equality.strictEquals(proto_ctor.?, array_ctor)) {
                const skey = try @import("regex_builtins.zig").wellKnownKey(self, "species");
                defer allocator.free(skey);
                if (array_ctor.tag() == .function) {
                    if (array_ctor.asFunction().value.statics) |bag| {
                        if (bag.asObject().value.getOwnRecord(skey)) |rec| {
                            if (rec.isAccessor() and rec.getter != null) {
                                if (rec.getter.?.asFunction().value.ctx == @as(*anyopaque, @ptrCast(self))) {
                                    return .{ .arr = try self.gcNewArray(), .is_default = true };
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    if (!try isArrayValue(self, original)) {
        if (len > 4_294_967_295) return self.throwError(.range_error, "Invalid array length", .{});
        return .{ .arr = try self.gcNewArray(), .is_default = true };
    }
    var ctor = try self.getProperty(original, "constructor");
    defer ctor.deinit();
    // ECMA-262 9.4.2.3 step 6: if IsConstructor(C) and C is another realm's %Array%,
    // reset C to undefined so the current realm's Array is constructed.
    if (self.realms.items.len > 1 and self.isConstructor(ctor)) {
        const realm_c = try self.getFunctionRealm(ctor);
        if (realm_c != self.current_realm and ctor.isFunction()) {
            if (self.ctor_intrinsics.get(@intFromPtr(ctor.asFunction()))) |kind| {
                if (kind == .array) {
                    ctor.deinit();
                    ctor = JSValue.UNDEFINED;
                }
            }
        }
    }
    if (builtin_helpers.isObjectLike(ctor)) {
        const skey = try @import("regex_builtins.zig").wellKnownKey(self, "species");
        defer allocator.free(skey);
        const s = try self.getProperty(ctor, skey);
        ctor.deinit();
        ctor = s;
        if (ctor.tag() == .null) {
            ctor.deinit();
            ctor = JSValue.UNDEFINED;
        }
    }
    if (ctor.tag() == .undefined) {
        if (len > 4_294_967_295) return self.throwError(.range_error, "Invalid array length", .{});
        return .{ .arr = try self.gcNewArray(), .is_default = true };
    }
    if (!self.isConstructor(ctor)) {
        return self.throwError(.type_error, "Species is not a constructor", .{});
    }
    if (self.global_env.get("Array")) |array_ctor| {
        if (zvalue.equality.strictEquals(ctor, array_ctor)) {
            if (len > 4_294_967_295) return self.throwError(.range_error, "Invalid array length", .{});
            return .{ .arr = try self.gcNewArray(), .is_default = true };
        }
    }
    const len_val = JSValue.fromNumber(@floatFromInt(len));
    const res = try self.constructValue(ctor, &.{len_val}, "species");
    return .{ .arr = res, .is_default = false };
}

fn isConcatSpreadable(self: *Interpreter, allocator: Allocator, val: JSValue) anyerror!bool {
    if (!builtin_helpers.isObjectLike(val)) return false;
    const key = try @import("regex_builtins.zig").wellKnownKey(self, "isConcatSpreadable");
    defer allocator.free(key);
    const sp = try self.getProperty(val, key);
    defer sp.deinit();
    if (sp.tag() != .undefined) return coercion.isTruthy(sp);
    var cur = val;
    while (cur.isProxy()) {
        const box = cur.asProxy();
        if (box.value.handler.isNull()) {
            return self.throwError(.type_error, "Cannot perform 'isArray' on a proxy that has been revoked", .{});
        }
        cur = box.value.target;
    }
    return isArrayValue(self, cur);
}

fn protoChainHasIndexProps(self: *Interpreter) bool {
    var cur: ?*const @TypeOf(self.protos.array.asObject().value) = &self.protos.array.asObject().value;
    while (cur) |o| : (cur = o.getPrototype()) {
        var pit = o.ownPropertiesIterator();
        while (pit.next()) |prop| {
            const k = prop.key;
            if (k.len > 0 and k[0] >= '0' and k[0] <= '9') return true;
        }
    }
    return false;
}

fn arrayPush(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    const self = interp(ctx);
    if (this_value.tag() == .array and this_value.asArray().value.isLengthWritable() and self.array_props.get(@intFromPtr(this_value.asArray())) == null and !this_value.asArray().value.isHoley() and !this_value.asArray().value.isSparse() and !this_value.asArray().value.hasElementDescriptors() and self.proto_refs.get(@intFromPtr(this_value.asArray())) == null and !protoChainHasIndexProps(self)) {
        for (args) |a| _ = try this_value.asArray().value.push(a.retain());
        return JSValue.fromNumber(@floatFromInt(this_value.asArray().value.length()));
    }
    const obj = try toArrayLikeObject(ctx, this_value, "push");
    defer obj.deinit();
    var len = try arrayLikeLength(ctx, obj);
    if (args.len > MAX_ARRAY_LIKE_LEN or len > MAX_ARRAY_LIKE_LEN - args.len) {
        return self.throwError(.type_error, "Invalid array length", .{});
    }
    for (args) |a| {
        try setArrayLikeIndex(self, obj, len, a);
        len += 1;
    }
    try setArrayLikeLength(self, obj, len);
    return JSValue.fromNumber(@floatFromInt(len));
}

fn arrayPop(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = args;
    if (this_value.tag() == .array and this_value.asArray().value.isLengthWritable() and interp(ctx).array_props.get(@intFromPtr(this_value.asArray())) == null and !this_value.asArray().value.isHoley() and !this_value.asArray().value.isSparse() and !this_value.asArray().value.hasElementDescriptors()) {
        return this_value.asArray().value.pop() orelse JSValue.UNDEFINED;
    }
    const obj = try toArrayLikeObject(ctx, this_value, "pop");
    defer obj.deinit();
    const self = interp(ctx);
    const len = try arrayLikeLength(ctx, obj);
    if (len == 0) {
        try setArrayLikeLength(self, obj, 0);
        return JSValue.UNDEFINED;
    }
    const new_len = len - 1;
    const element = (try arrayLikeElem(ctx, allocator, obj, new_len)) orelse JSValue.UNDEFINED;
    errdefer element.deinit();
    try deleteArrayLikeIndexOrThrow(self, obj, new_len);
    try setArrayLikeLength(self, obj, new_len);
    return element;
}

fn arrayShift(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = args;
    if (this_value.tag() == .array and this_value.asArray().value.isLengthWritable() and interp(ctx).array_props.get(@intFromPtr(this_value.asArray())) == null and !this_value.asArray().value.isHoley() and !this_value.asArray().value.isSparse() and !this_value.asArray().value.hasElementDescriptors()) {
        return this_value.asArray().value.shift() orelse JSValue.UNDEFINED;
    }
    const obj = try toArrayLikeObject(ctx, this_value, "shift");
    defer obj.deinit();
    const self = interp(ctx);
    const len = try arrayLikeLength(ctx, obj);
    if (len == 0) {
        try setArrayLikeLength(self, obj, 0);
        return JSValue.UNDEFINED;
    }
    const first = (try arrayLikeElem(ctx, allocator, obj, 0)) orelse JSValue.UNDEFINED;
    errdefer first.deinit();
    var k: usize = 1;
    while (k < len) : (k += 1) {
        if (try arrayLikeElem(ctx, allocator, obj, k)) |from_val| {
            defer from_val.deinit();
            try setArrayLikeIndex(self, obj, k - 1, from_val);
        } else {
            try deleteArrayLikeIndexOrThrow(self, obj, k - 1);
        }
    }
    try deleteArrayLikeIndexOrThrow(self, obj, len - 1);
    try setArrayLikeLength(self, obj, len - 1);
    return first;
}

fn arrayUnshift(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    if (this_value.tag() == .array and this_value.asArray().value.isLengthWritable() and self.array_props.get(@intFromPtr(this_value.asArray())) == null and !this_value.asArray().value.isHoley() and !this_value.asArray().value.isSparse() and !this_value.asArray().value.hasElementDescriptors() and self.proto_refs.get(@intFromPtr(this_value.asArray())) == null and !protoChainHasIndexProps(self)) {
        // Insert in reverse so the args end up in order at the front.
        var i = args.len;
        while (i > 0) {
            i -= 1;
            _ = try this_value.asArray().value.unshift(args[i].retain());
        }
        return JSValue.fromNumber(@floatFromInt(this_value.asArray().value.length()));
    }
    const obj = try toArrayLikeObject(ctx, this_value, "unshift");
    defer obj.deinit();
    const len = try arrayLikeLength(ctx, obj);
    const arg_count = args.len;
    if (arg_count > 0) {
        if (arg_count > MAX_ARRAY_LIKE_LEN or len > MAX_ARRAY_LIKE_LEN - arg_count) {
            return self.throwError(.type_error, "Invalid array length", .{});
        }
        var k = len;
        while (k > 0) {
            k -= 1;
            if (try arrayLikeElem(ctx, allocator, obj, k)) |from_val| {
                defer from_val.deinit();
                try setArrayLikeIndex(self, obj, k + arg_count, from_val);
            } else {
                try deleteArrayLikeIndexOrThrow(self, obj, k + arg_count);
            }
        }
        for (args, 0..) |a, j| {
            try setArrayLikeIndex(self, obj, j, a);
        }
    }
    try setArrayLikeLength(self, obj, len + arg_count);
    return JSValue.fromNumber(@floatFromInt(len + arg_count));
}

fn arrayIndexOf(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const obj = try toArrayLikeObject(ctx, this_value, "indexOf");
    defer obj.deinit();
    const target = arg(args, 0);
    const len = try arrayLikeLength(ctx, obj);
    if (len == 0) return JSValue.fromNumber(-1);
    const self = interp(ctx);
    const n: f64 = if (args.len > 1) blk: {
        const raw = try self.toNumberJS(args[1]);
        if (std.math.isNan(raw) or raw == 0) break :blk 0;
        break :blk @trunc(raw);
    } else 0;
    if (n >= @as(f64, @floatFromInt(len))) return JSValue.fromNumber(-1);
    const k: usize = if (n >= 0) @intFromFloat(n) else blk: {
        const kf = @as(f64, @floatFromInt(len)) + n;
        break :blk if (kf < 0) 0 else @intFromFloat(kf);
    };
    if (obj.tag() == .array and !self.arguments_arrays.contains(@intFromPtr(obj.asArray())) and !obj.asArray().value.isHoley() and !obj.asArray().value.isSparse() and !obj.asArray().value.hasElementDescriptors()) {
        const slice = obj.asArray().value.toSlice();
        const limit = @min(len, slice.len);
        var i = k;
        while (i < limit) : (i += 1) {
            if (zvalue.equality.strictEquals(slice[i], target)) return JSValue.fromNumber(@floatFromInt(i));
        }
        return JSValue.fromNumber(-1);
    }
    var i = k;
    while (i < len) : (i += 1) {
        const item = (try arrayLikeElem(ctx, allocator, obj, i)) orelse continue;
        defer item.deinit();
        if (zvalue.equality.strictEquals(item, target)) return JSValue.fromNumber(@floatFromInt(i));
    }
    return JSValue.fromNumber(-1);
}

fn arrayIncludes(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    const obj = try toArrayLikeObject(ctx, this_value, "includes");
    defer obj.deinit();
    const self = interp(ctx);
    const len = try arrayLikeLength(ctx, obj);
    if (len == 0) return JSValue.fromBool(false);
    const target = arg(args, 0);
    const n: f64 = if (args.len > 1 and args[1].tag() != .undefined) blk: {
        const raw = try self.toNumberJS(args[1]);
        if (std.math.isNan(raw) or raw == 0) break :blk 0;
        break :blk @trunc(raw);
    } else 0;
    if (n >= @as(f64, @floatFromInt(len))) return JSValue.fromBool(false);
    const start_k: usize = if (n >= 0) @intFromFloat(n) else blk: {
        const kf = @as(f64, @floatFromInt(len)) + n;
        break :blk if (kf < 0) 0 else @intFromFloat(kf);
    };
    if (obj.tag() == .array and !obj.asArray().value.isHoley() and !obj.asArray().value.isSparse() and !obj.asArray().value.hasElementDescriptors()) {
        const slice = obj.asArray().value.toSlice();
        var i = start_k;
        while (i < slice.len) : (i += 1) {
            if (zvalue.equality.sameValueZero(slice[i], target)) return JSValue.fromBool(true);
        }
        return JSValue.fromBool(false);
    }
    var buf: [32]u8 = undefined;
    var i = start_k;
    while (i < len) : (i += 1) {
        const key = std.fmt.bufPrint(&buf, "{d}", .{i}) catch unreachable;
        const item = try self.getProperty(obj, key);
        defer item.deinit();
        if (zvalue.equality.sameValueZero(item, target)) return JSValue.fromBool(true);
    }
    return JSValue.fromBool(false);
}

fn arrayJoin(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const obj = try toArrayLikeObject(ctx, this_value, "join");
    defer obj.deinit();
    const self = interp(ctx);
    const len = try arrayLikeLength(ctx, obj);
    const sep_arg = arg(args, 0);
    const owned_sep: ?[]const u8 = if (sep_arg.tag() == .undefined) null else try self.toDisplayStringJS(allocator, sep_arg);
    defer if (owned_sep) |s| allocator.free(s);
    const sep = owned_sep orelse ",";
    if (obj.tag() == .array and !obj.asArray().value.isHoley() and !obj.asArray().value.isSparse() and !obj.asArray().value.hasElementDescriptors() and obj.asArray().value.items.items.len == len) {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(allocator);
        for (obj.asArray().value.toSlice(), 0..) |item, i| {
            if (i > 0) try appendWtf8Merged(&buf, allocator, sep);
            const piece = try Interpreter.joinElementToStringJS(self, item, allocator);
            defer allocator.free(piece);
            try appendWtf8Merged(&buf, allocator, piece);
        }
        return self.gcNewString(buf.items);
    }
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    var i: usize = 0;
    while (i < len) : (i += 1) {
        if (i > 0) try appendWtf8Merged(&buf, allocator, sep);
        const item = (try arrayLikeElem(ctx, allocator, obj, i)) orelse JSValue.UNDEFINED;
        defer item.deinit();
        const piece = try Interpreter.joinElementToStringJS(self, item, allocator);
        defer allocator.free(piece);
        try appendWtf8Merged(&buf, allocator, piece);
    }
    return self.gcNewString(buf.items);
}

fn arraySlice(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const obj = try toArrayLikeObject(ctx, this_value, "slice");
    defer obj.deinit();
    const self = interp(ctx);
    const len = try arrayLikeLength(ctx, obj);
    const start_raw = if (arg(args, 0).tag() == .undefined) 0 else try self.toNumberJS(arg(args, 0));
    const end_raw = if (arg(args, 1).tag() == .undefined) @as(f64, @floatFromInt(len)) else try self.toNumberJS(arg(args, 1));
    const start = normIndex(start_raw, len);
    const end = @max(start, normIndex(end_raw, len));
    const count = end - start;
    const sp = try arraySpeciesCreate(self, allocator, obj, count);
    var result = sp.arr;
    errdefer result.deinit();
    if (sp.is_default) {
        if (count > 4294967295) return self.throwError(.range_error, "Invalid array length", .{});
        if (obj.tag() == .array and !obj.asArray().value.isHoley() and !obj.asArray().value.isSparse()) {
            const slice_items = obj.asArray().value.toSlice();
            const safe_end = @min(end, slice_items.len);
            const safe_start = @min(start, safe_end);
            for (slice_items[safe_start..safe_end]) |item| {
                _ = try result.asArray().value.push(item.retain());
            }
            return result;
        }
        var i = start;
        while (i < end) : (i += 1) {
            if (try arrayLikeElem(ctx, allocator, obj, i)) |item| {
                errdefer item.deinit();
                _ = try result.asArray().value.push(item);
            } else {
                try result.asArray().value.appendHole();
            }
        }
        return result;
    }
    var n: usize = 0;
    var k = start;
    while (k < end) : (k += 1) {
        if (try arrayLikeElem(ctx, allocator, obj, k)) |item| {
            defer item.deinit();
            try createDataPropertyOrThrow(self, result, n, item);
        }
        n += 1;
    }
    try setArrayLikeLength(self, result, n);
    return result;
}

fn arrayConcat(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const obj = try toArrayLikeObject(ctx, this_value, "concat");
    defer obj.deinit();
    const self = interp(ctx);
    const sp = try arraySpeciesCreate(self, allocator, obj, 0);
    var result = sp.arr;
    errdefer result.deinit();
    var n: usize = 0;

    // Process `obj` followed by each `args` element
    var idx: usize = 0;
    while (idx <= args.len) : (idx += 1) {
        const elem = if (idx == 0) obj else args[idx - 1];
        if (try isConcatSpreadable(self, allocator, elem)) {
            if (sp.is_default and elem.tag() == .array and !elem.asArray().value.isHoley() and !elem.asArray().value.isSparse() and self.array_props.get(@intFromPtr(elem.asArray())) == null) {
                const slice_items = elem.asArray().value.toSlice();
                if (slice_items.len > MAX_ARRAY_LIKE_LEN or n > MAX_ARRAY_LIKE_LEN - slice_items.len) {
                    return self.throwError(.type_error, "Invalid array length", .{});
                }
                for (slice_items) |it| {
                    _ = try result.asArray().value.push(it.retain());
                }
                n += slice_items.len;
            } else {
                const elen = try arrayLikeLength(ctx, elem);
                if (elen > MAX_ARRAY_LIKE_LEN or n > MAX_ARRAY_LIKE_LEN - elen) {
                    return self.throwError(.type_error, "Invalid array length", .{});
                }
                var k: usize = 0;
                while (k < elen) : (k += 1) {
                    if (try arrayLikeElem(ctx, allocator, elem, k)) |sub| {
                        defer sub.deinit();
                        if (sp.is_default) {
                            _ = try result.asArray().value.push(sub.retain());
                        } else {
                            try createDataPropertyOrThrow(self, result, n, sub);
                        }
                    } else if (sp.is_default) {
                        try result.asArray().value.appendHole();
                    }
                    n += 1;
                }
            }
        } else {
            if (n >= MAX_ARRAY_LIKE_LEN) return self.throwError(.type_error, "Invalid array length", .{});
            if (sp.is_default) {
                _ = try result.asArray().value.push(elem.retain());
            } else {
                try createDataPropertyOrThrow(self, result, n, elem);
            }
            n += 1;
        }
    }
    if (!sp.is_default) try setArrayLikeLength(self, result, n);
    return result;
}

fn arrayReverse(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = args;
    if (this_value.tag() == .array and !this_value.asArray().value.isHoley() and !this_value.asArray().value.isSparse() and !this_value.asArray().value.hasElementDescriptors()) {
        if (!this_value.asArray().value.isHoley() and !this_value.asArray().value.isSparse()) {
            this_value.asArray().value.reverse();
            return this_value.retain();
        }
        const arr = &this_value.asArray().value;
        const len = arr.length();
        var lower: usize = 0;
        while (lower < len / 2) : (lower += 1) {
            const upper = len - lower - 1;
            const lower_val = arr.getOpt(lower);
            const upper_val = arr.getOpt(upper);
            if (lower_val != null and upper_val != null) {
                try arr.set(lower, upper_val.?);
                try arr.set(upper, lower_val.?);
            } else if (lower_val != null and upper_val == null) {
                try arr.set(upper, lower_val.?);
                arr.delete(lower);
            } else if (lower_val == null and upper_val != null) {
                try arr.set(lower, upper_val.?);
                arr.delete(upper);
            }
        }
        return this_value.retain();
    }
    const obj = try toArrayLikeObject(ctx, this_value, "reverse");
    defer obj.deinit();
    const self = interp(ctx);
    const len = try arrayLikeLength(ctx, obj);
    var lower: usize = 0;
    while (lower < len / 2) : (lower += 1) {
        const upper = len - lower - 1;
        const lower_val = try arrayLikeElem(ctx, allocator, obj, lower);
        defer if (lower_val) |v| v.deinit();
        const upper_val = try arrayLikeElem(ctx, allocator, obj, upper);
        defer if (upper_val) |v| v.deinit();
        if (lower_val != null and upper_val != null) {
            try setArrayLikeIndex(self, obj, lower, upper_val.?);
            try setArrayLikeIndex(self, obj, upper, lower_val.?);
        } else if (lower_val == null and upper_val != null) {
            try setArrayLikeIndex(self, obj, lower, upper_val.?);
            try deleteArrayLikeIndexOrThrow(self, obj, upper);
        } else if (lower_val != null and upper_val == null) {
            try deleteArrayLikeIndexOrThrow(self, obj, lower);
            try setArrayLikeIndex(self, obj, upper, lower_val.?);
        }
    }
    return obj.retain();
}

/// Live element at `i`, retained so it stays valid across a callback that
/// mutates the array (e.g. `arr.length = k`, which would otherwise free the
/// element and leave a cached `toSlice()` dangling -> "switch on corrupt
/// value"). Null when `i` is now out of bounds (removed mid-iteration ->
/// skip, matching the spec's per-index HasProperty check). The extra ref is
/// reclaimed with the run's arena; callers needn't release it.
fn liveElem(ctx: *anyopaque, allocator: Allocator, array: JSValue, i: usize) anyerror!?JSValue {
    _ = allocator;
    const arr = &array.asArray().value;
    const in_bounds = i < arr.length();
    if (in_bounds and !arr.isHole(i) and !arr.hasElementDescriptors()) {
        return arr.get(i).retain();
    }
    const self = interp(ctx);
    var buf: [32]u8 = undefined;
    const key = std.fmt.bufPrint(&buf, "{d}", .{i}) catch unreachable;
    if (in_bounds and arr.hasElementDescriptors()) {
        if (self.array_props.get(@intFromPtr(array.asArray()))) |bag| {
            if (bag.asObject().value.getOwnRecord(key)) |rec| {
                if (!rec.isAccessor()) return rec.value.retain();
                const g = rec.getter orelse return JSValue.UNDEFINED;
                return try self.invokeFunction(g, array, &.{});
            }
        }
    }
    if (!in_bounds or arr.isHole(i)) {
        if (self.proto_refs.get(@intFromPtr(array.asArray()))) |ext_proto| {
            if (ext_proto.isNull()) return null;
            if (ext_proto.isObject()) {
                if (try self.getFromProto(array, ext_proto, key)) |v| return v;
                return null;
            }
            if (try property_desc.hasProperty(self, ext_proto, key)) {
                return try self.getProperty(ext_proto, key);
            }
            return null;
        }
        if (try self.getFromProto(array, self.rootProtos().array, key)) |v| return v;
        return null;
    }
    return arr.get(i).retain();
}

fn arrayMap(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const obj = try toArrayLikeObject(ctx, this_value, "map");
    defer obj.deinit();
    const self = interp(ctx);
    const len = try arrayLikeLength(ctx, obj);
    const cb = try requireCallback(ctx, args);
    const this_arg = if (args.len > 1) args[1] else JSValue.UNDEFINED;
    if (len > 4294967295) return self.throwError(.range_error, "Invalid array length", .{});
    const sp = try arraySpeciesCreate(self, allocator, obj, len);
    var result = sp.arr;
    errdefer result.deinit();
    var i: usize = 0;
    while (i < len) : (i += 1) {
        if (try arrayLikeElem(ctx, allocator, obj, i)) |item| {
            defer item.deinit();
            const v = try callCallbackWithThis(self, cb, allocator, this_arg, item, i, obj);
            if (sp.is_default) {
                _ = try result.asArray().value.push(v);
            } else {
                defer v.deinit();
                try createDataPropertyOrThrow(self, result, i, v);
            }
        } else if (sp.is_default) {
            try result.asArray().value.appendHole();
        }
    }
    return result;
}

fn arrayFilter(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const obj = try toArrayLikeObject(ctx, this_value, "filter");
    defer obj.deinit();
    const self = interp(ctx);
    const len = try arrayLikeLength(ctx, obj);
    const cb = try requireCallback(ctx, args);
    const this_arg = if (args.len > 1) args[1] else JSValue.UNDEFINED;
    const sp = try arraySpeciesCreate(self, allocator, obj, 0);
    var result = sp.arr;
    errdefer result.deinit();
    var to: usize = 0;
    var i: usize = 0;
    while (i < len) : (i += 1) {
        const item = try arrayLikeElem(ctx, allocator, obj, i) orelse continue;
        defer item.deinit();
        const pred = try callCallbackWithThis(self, cb, allocator, this_arg, item, i, obj);
        defer pred.deinit();
        if (coercion.isTruthy(pred)) {
            if (sp.is_default) {
                _ = try result.asArray().value.push(item.retain());
            } else {
                try createDataPropertyOrThrow(self, result, to, item);
                to += 1;
            }
        }
    }
    return result;
}

fn arrayForEach(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const obj = try toArrayLikeObject(ctx, this_value, "forEach");
    defer obj.deinit();
    const len = try arrayLikeLength(ctx, obj);
    const cb = try requireCallback(ctx, args);
    const this_arg = if (args.len > 1) args[1] else JSValue.UNDEFINED;
    var i: usize = 0;
    while (i < len) : (i += 1) {
        const item = try arrayLikeElem(ctx, allocator, obj, i) orelse continue;
        defer item.deinit();
        const res = try callCallbackWithThis(interp(ctx), cb, allocator, this_arg, item, i, obj);
        res.deinit();
    }
    return JSValue.UNDEFINED;
}

fn arrayReduce(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const obj = try toArrayLikeObject(ctx, this_value, "reduce");
    defer obj.deinit();
    const len = try arrayLikeLength(ctx, obj);
    const cb = try requireCallback(ctx, args);
    var acc: JSValue = JSValue.UNDEFINED;
    var have = args.len > 1;
    if (have) acc = args[1].retain();
    errdefer if (have) acc.deinit();
    var i: usize = 0;
    while (i < len) : (i += 1) {
        const item = try arrayLikeElem(ctx, allocator, obj, i) orelse continue;
        if (!have) {
            acc = item;
            have = true;
            continue;
        }
        defer item.deinit();
        const old_acc = acc;
        have = false;
        defer old_acc.deinit();
        acc = try interp(ctx).invokeFunctionAlloc(cb, allocator, JSValue.UNDEFINED, &.{
            old_acc, item, JSValue.fromNumber(@floatFromInt(i)), obj,
        });
        have = true;
    }
    if (!have) return interp(ctx).throwError(.type_error, "Reduce of empty array with no initial value", .{});
    return acc;
}

fn arrayFind(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const obj = try toArrayLikeObject(ctx, this_value, "find");
    defer obj.deinit();
    const len = try arrayLikeLength(ctx, obj);
    const cb = try requireCallback(ctx, args);
    const this_arg = if (args.len > 1) args[1] else JSValue.UNDEFINED;
    var i: usize = 0;
    while (i < len) : (i += 1) {
        const item = (try arrayLikeElem(ctx, allocator, obj, i)) orelse JSValue.UNDEFINED;
        defer item.deinit();
        const pred = try callCallbackWithThis(interp(ctx), cb, allocator, this_arg, item, i, obj);
        defer pred.deinit();
        if (coercion.isTruthy(pred)) return item.retain();
    }
    return JSValue.UNDEFINED;
}

fn arraySome(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const obj = try toArrayLikeObject(ctx, this_value, "some");
    defer obj.deinit();
    const len = try arrayLikeLength(ctx, obj);
    const cb = try requireCallback(ctx, args);
    const this_arg = if (args.len > 1) args[1] else JSValue.UNDEFINED;
    var i: usize = 0;
    while (i < len) : (i += 1) {
        const item = try arrayLikeElem(ctx, allocator, obj, i) orelse continue;
        defer item.deinit();
        const pred = try callCallbackWithThis(interp(ctx), cb, allocator, this_arg, item, i, obj);
        defer pred.deinit();
        if (coercion.isTruthy(pred)) return JSValue.fromBool(true);
    }
    return JSValue.fromBool(false);
}

fn arrayEvery(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const obj = try toArrayLikeObject(ctx, this_value, "every");
    defer obj.deinit();
    const len = try arrayLikeLength(ctx, obj);
    const cb = try requireCallback(ctx, args);
    const this_arg = if (args.len > 1) args[1] else JSValue.UNDEFINED;
    var i: usize = 0;
    while (i < len) : (i += 1) {
        const item = try arrayLikeElem(ctx, allocator, obj, i) orelse continue;
        defer item.deinit();
        const pred = try callCallbackWithThis(interp(ctx), cb, allocator, this_arg, item, i, obj);
        defer pred.deinit();
        if (!coercion.isTruthy(pred)) return JSValue.fromBool(false);
    }
    return JSValue.fromBool(true);
}

fn arrayIsArray(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    _ = this_value;
    return JSValue.fromBool(try isArrayValue(interp(ctx), arg(args, 0)));
}

// ===== Array / Function constructors and statics =====

fn arrayConstructor(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    _ = this_value;
    const self = interp(ctx);
    var result = try self.gcNewArray();
    errdefer result.deinit();
    if (self.construct_proto) |proto| {
        if (!zvalue.equality.strictEquals(proto, self.protos.array)) {
            try self.setOwnedPrototype(result, proto);
        }
    }
    if (args.len == 1 and args[0].isNumber()) {
        const n = args[0].asNumber();
        if (n < 0 or n != @trunc(n) or n > 4294967295.0) {
            return self.throwError(.range_error, "Invalid array length", .{});
        }
        const len: u32 = @intFromFloat(n);
        try result.asArray().value.setLength(len);
        return result;
    }
    for (args) |a| _ = try result.asArray().value.push(a.retain());
    return result;
}

fn arrayOf(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    const self = interp(ctx);
    const len = args.len;
    const c_val = this_value;
    var result = if (self.isConstructor(c_val))
        try self.constructValue(c_val, &.{JSValue.fromNumber(@floatFromInt(len))}, "Array.of")
    else
        try self.gcNewArray();
    errdefer result.deinit();
    for (args, 0..) |a, k| {
        try createDataPropertyOrThrow(self, result, k, a);
    }
    try setArrayLikeLength(self, result, len);
    return result;
}

/// ECMA-262 23.1.2.1 Array.from ( items [ , mapfn [ , thisArg ] ] ).
fn arrayFrom(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    const self = interp(ctx);
    const c_val = this_value;
    const items = arg(args, 0);
    const mapfn = arg(args, 1);
    const this_arg = arg(args, 2);
    const mapping = !mapfn.isUndefined();
    if (mapping and !property_desc.isCallableWithInterp(self, mapfn)) {
        return self.throwError(.type_error, "Array.from: when provided, the second argument must be a function", .{});
    }
    if (items.isUndefined() or items.isNull()) {
        return self.throwError(.type_error, "Cannot convert undefined or null to object", .{});
    }

    const binding = @import("interpreter_binding.zig");
    var using_iter: JSValue = JSValue.UNDEFINED;
    if (self.symbol_iterator) |sym| {
        const key = try self.encodeKey(sym);
        defer self.gc_allocator.free(key);
        using_iter = try self.getProperty(items, key);
    }
    defer using_iter.deinit();

    if (!using_iter.isUndefined() and !using_iter.isNull()) {
        if (!property_desc.isCallableWithInterp(self, using_iter)) {
            return self.throwError(.type_error, "Symbol.iterator is not a function", .{});
        }
        var result = if (self.isConstructor(c_val))
            try self.constructValue(c_val, &.{}, "Array.from")
        else
            try self.gcNewArray();
        errdefer result.deinit();

        const iter = try self.callValue(using_iter, items, &.{}, "[Symbol.iterator]");
        defer iter.deinit();
        if (!builtin_helpers.isObjectLike(iter)) {
            return self.throwError(.type_error, "Result of the Symbol.iterator method is not an object", .{});
        }
        const next_fn = try self.getProperty(iter, "next");
        defer next_fn.deinit();
        if (!property_desc.isCallableWithInterp(self, next_fn)) {
            return self.throwError(.type_error, "iterator.next is not a function", .{});
        }

        const is_plain_result = result.tag() == .array and result.asArray().value.isLengthWritable() and self.array_props.get(@intFromPtr(result.asArray())) == null and !result.asArray().value.hasElementDescriptors();
        var k: usize = 0;
        while (true) : (k += 1) {
            if (k >= MAX_ARRAY_LIKE_LEN) {
                _ = self.throwError(.type_error, "Array length exceeded maximum safe integer", .{}) catch {};
                binding.closeIteratorOnThrow(self, iter);
                return error.JsThrow;
            }
            const step = try self.callValue(next_fn, iter, &.{}, "next");
            defer step.deinit();
            if (!builtin_helpers.isObjectLike(step)) {
                return self.throwError(.type_error, "Iterator result {s} is not an object", .{step.typeOf()});
            }
            const done_v = try self.getProperty(step, "done");
            const done = coercion.isTruthy(done_v);
            done_v.deinit();
            if (done) {
                try setArrayLikeLength(self, result, k);
                return result;
            }
            const next_val = try self.getProperty(step, "value");
            defer next_val.deinit();

            const mapped = if (mapping)
                self.callValue(mapfn, this_arg, &.{ next_val, JSValue.fromNumber(@floatFromInt(k)) }, "mapFn") catch |err| {
                    binding.closeIteratorOnThrow(self, iter);
                    return err;
                }
            else
                next_val.retain();
            defer mapped.deinit();

            if (is_plain_result and k == result.asArray().value.length() and result.asArray().value.isLengthWritable() and self.array_props.get(@intFromPtr(result.asArray())) == null) {
                _ = try result.asArray().value.push(mapped.retain());
            } else {
                createDataPropertyOrThrow(self, result, k, mapped) catch |err| {
                    binding.closeIteratorOnThrow(self, iter);
                    return err;
                };
            }
        }
    }

    const array_like = try property_desc.toObject(self, items);
    defer array_like.deinit();
    const len = try arrayLikeLength(ctx, array_like);
    var result = if (self.isConstructor(c_val))
        try self.constructValue(c_val, &.{JSValue.fromNumber(@floatFromInt(len))}, "Array.from")
    else blk: {
        if (len > 4294967295) return self.throwError(.range_error, "Invalid array length", .{});
        break :blk try self.gcNewArray();
    };
    errdefer result.deinit();

    const is_plain_result = result.tag() == .array and result.asArray().value.isLengthWritable() and self.array_props.get(@intFromPtr(result.asArray())) == null and !result.asArray().value.hasElementDescriptors();
    var buf: [32]u8 = undefined;
    var k: usize = 0;
    while (k < len) : (k += 1) {
        const pk = std.fmt.bufPrint(&buf, "{d}", .{k}) catch unreachable;
        const k_val = try self.getProperty(array_like, pk);
        defer k_val.deinit();
        const mapped = if (mapping)
            try self.callValue(mapfn, this_arg, &.{ k_val, JSValue.fromNumber(@floatFromInt(k)) }, "mapFn")
        else
            k_val.retain();
        defer mapped.deinit();
        if (is_plain_result and k == result.asArray().value.length() and result.asArray().value.isLengthWritable() and self.array_props.get(@intFromPtr(result.asArray())) == null) {
            _ = try result.asArray().value.push(mapped.retain());
        } else {
            try createDataPropertyOrThrow(self, result, k, mapped);
        }
    }
    try setArrayLikeLength(self, result, len);
    return result;
}

// ===== Array.prototype (extended coverage) =====

pub fn normIndex(raw: f64, len: usize) usize {
    const i = toIntSat(raw); // NaN/Infinity-safe
    if (i < 0) {
        const from_end = @as(isize, @intCast(len)) + i;
        return if (from_end < 0) 0 else @intCast(from_end);
    }
    return @min(@as(usize, @intCast(i)), len);
}

fn arrayAt(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const obj = try toArrayLikeObject(ctx, this_value, "at");
    defer obj.deinit();
    const len: isize = @intCast(try arrayLikeLength(ctx, obj));
    const rel = toIntSat(try interp(ctx).toNumberJS(arg(args, 0)));
    const idx = if (rel < 0) len + rel else rel;
    if (idx < 0 or idx >= len) return JSValue.UNDEFINED;
    return (try arrayLikeElem(ctx, allocator, obj, @intCast(idx))) orelse JSValue.UNDEFINED;
}

fn arrayFindIndex(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const obj = try toArrayLikeObject(ctx, this_value, "findIndex");
    defer obj.deinit();
    const len = try arrayLikeLength(ctx, obj);
    const cb = try requireCallback(ctx, args);
    const this_arg = if (args.len > 1) args[1] else JSValue.UNDEFINED;
    var i: usize = 0;
    while (i < len) : (i += 1) {
        const item = (try arrayLikeElem(ctx, allocator, obj, i)) orelse JSValue.UNDEFINED;
        defer item.deinit();
        const pred = try callCallbackWithThis(interp(ctx), cb, allocator, this_arg, item, i, obj);
        defer pred.deinit();
        if (coercion.isTruthy(pred)) return JSValue.fromNumber(@floatFromInt(i));
    }
    return JSValue.fromNumber(-1);
}

fn arrayFindLast(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const obj = try toArrayLikeObject(ctx, this_value, "findLast");
    defer obj.deinit();
    var i = try arrayLikeLength(ctx, obj);
    const cb = try requireCallback(ctx, args);
    const this_arg = if (args.len > 1) args[1] else JSValue.UNDEFINED;
    while (i > 0) {
        i -= 1;
        const item = (try arrayLikeElem(ctx, allocator, obj, i)) orelse JSValue.UNDEFINED;
        defer item.deinit();
        const pred = try callCallbackWithThis(interp(ctx), cb, allocator, this_arg, item, i, obj);
        defer pred.deinit();
        if (coercion.isTruthy(pred)) return item.retain();
    }
    return JSValue.UNDEFINED;
}

fn arrayFindLastIndex(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const obj = try toArrayLikeObject(ctx, this_value, "findLastIndex");
    defer obj.deinit();
    var i = try arrayLikeLength(ctx, obj);
    const cb = try requireCallback(ctx, args);
    const this_arg = if (args.len > 1) args[1] else JSValue.UNDEFINED;
    while (i > 0) {
        i -= 1;
        const item = (try arrayLikeElem(ctx, allocator, obj, i)) orelse JSValue.UNDEFINED;
        defer item.deinit();
        const pred = try callCallbackWithThis(interp(ctx), cb, allocator, this_arg, item, i, obj);
        defer pred.deinit();
        if (coercion.isTruthy(pred)) return JSValue.fromNumber(@floatFromInt(i));
    }
    return JSValue.fromNumber(-1);
}

fn arrayReduceRight(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const obj = try toArrayLikeObject(ctx, this_value, "reduceRight");
    defer obj.deinit();
    var i: usize = try arrayLikeLength(ctx, obj);
    const cb = try requireCallback(ctx, args);
    var acc: JSValue = JSValue.UNDEFINED;
    var have = args.len > 1;
    if (have) acc = args[1].retain();
    errdefer if (have) acc.deinit();
    while (i > 0) {
        i -= 1;
        const item = try arrayLikeElem(ctx, allocator, obj, i) orelse continue;
        if (!have) {
            acc = item;
            have = true;
            continue;
        }
        defer item.deinit();
        const old_acc = acc;
        have = false;
        defer old_acc.deinit();
        acc = try interp(ctx).invokeFunctionAlloc(cb, allocator, JSValue.UNDEFINED, &.{ old_acc, item, JSValue.fromNumber(@floatFromInt(i)), obj });
        have = true;
    }
    if (!have) return interp(ctx).throwError(.type_error, "Reduce of empty array with no initial value", .{});
    return acc;
}

fn arrayFlatMap(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const obj = try toArrayLikeObject(ctx, this_value, "flatMap");
    defer obj.deinit();
    const self = interp(ctx);
    const len = try arrayLikeLength(ctx, obj);
    const cb = try requireCallback(ctx, args);
    const this_arg = if (args.len > 1) args[1] else JSValue.UNDEFINED;
    const sp = try arraySpeciesCreate(self, allocator, obj, 0);
    var result = sp.arr;
    errdefer result.deinit();
    var target_idx: usize = 0;
    var i: usize = 0;
    while (i < len) : (i += 1) {
        const item = try arrayLikeElem(ctx, allocator, obj, i) orelse continue;
        defer item.deinit();
        const v = try callCallbackWithThis(self, cb, allocator, this_arg, item, i, obj);
        defer v.deinit();
        if (try isArrayValue(self, v)) {
            const vlen = try arrayLikeLength(ctx, v);
            var j: usize = 0;
            while (j < vlen) : (j += 1) {
                const sub = try arrayLikeElem(ctx, allocator, v, j) orelse continue;
                defer sub.deinit();
                if (sp.is_default) {
                    _ = try result.asArray().value.push(sub.retain());
                } else {
                    try createDataPropertyOrThrow(self, result, target_idx, sub);
                }
                target_idx += 1;
            }
        } else {
            if (sp.is_default) {
                _ = try result.asArray().value.push(v.retain());
            } else {
                try createDataPropertyOrThrow(self, result, target_idx, v);
            }
            target_idx += 1;
        }
    }
    return result;
}

fn arrayLastIndexOf(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const obj = try toArrayLikeObject(ctx, this_value, "lastIndexOf");
    defer obj.deinit();
    const target = arg(args, 0);
    const len = try arrayLikeLength(ctx, obj);
    if (len == 0) return JSValue.fromNumber(-1);
    const self = interp(ctx);
    const n: f64 = if (args.len > 1) blk: {
        const raw = try self.toNumberJS(args[1]);
        if (std.math.isNan(raw) or raw == 0) break :blk 0;
        break :blk @trunc(raw);
    } else @as(f64, @floatFromInt(len - 1));
    if (std.math.isNegativeInf(n)) return JSValue.fromNumber(-1);
    const k: usize = if (n >= 0) blk: {
        const max_k: f64 = @floatFromInt(len - 1);
        break :blk if (n >= max_k) len - 1 else @intFromFloat(n);
    } else blk: {
        const kf = @as(f64, @floatFromInt(len)) + n;
        if (kf < 0) return JSValue.fromNumber(-1);
        break :blk @intFromFloat(kf);
    };
    if (obj.tag() == .array and !self.arguments_arrays.contains(@intFromPtr(obj.asArray())) and !obj.asArray().value.isHoley() and !obj.asArray().value.isSparse() and !obj.asArray().value.hasElementDescriptors()) {
        const slice = obj.asArray().value.toSlice();
        var i = @min(k + 1, @min(len, slice.len));
        while (i > 0) {
            i -= 1;
            if (zvalue.equality.strictEquals(slice[i], target)) return JSValue.fromNumber(@floatFromInt(i));
        }
        return JSValue.fromNumber(-1);
    }
    var i = k + 1;
    while (i > 0) {
        i -= 1;
        const item = (try arrayLikeElem(ctx, allocator, obj, i)) orelse continue;
        defer item.deinit();
        if (zvalue.equality.strictEquals(item, target)) return JSValue.fromNumber(@floatFromInt(i));
    }
    return JSValue.fromNumber(-1);
}

fn arrayFill(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    if (this_value.tag() == .array and !this_value.asArray().value.isHoley() and !this_value.asArray().value.isSparse() and !this_value.asArray().value.hasElementDescriptors()) {
        const arr = &this_value.asArray().value;
        const val = arg(args, 0);
        const start: ?isize = if (arg(args, 1).tag() == .undefined) null else toIntSat(try interp(ctx).toNumberJS(arg(args, 1)));
        const end: ?isize = if (arg(args, 2).tag() == .undefined) null else toIntSat(try interp(ctx).toNumberJS(arg(args, 2)));
        var touched = try arr.slice(start, end);
        defer touched.deinit();
        for (touched.toSlice()) |v| v.deinit();
        for (touched.toSlice()) |_| _ = val.retain();
        arr.fill(val, start, end);
        return this_value.retain();
    }
    const obj = try toArrayLikeObject(ctx, this_value, "fill");
    defer obj.deinit();
    const self = interp(ctx);
    const len = try arrayLikeLength(ctx, obj);
    const val = arg(args, 0);
    const start = if (arg(args, 1).tag() == .undefined) 0 else normIndex(try self.toNumberJS(arg(args, 1)), len);
    const end = if (arg(args, 2).tag() == .undefined) len else normIndex(try self.toNumberJS(arg(args, 2)), len);
    var k = start;
    while (k < end) : (k += 1) {
        try setArrayLikeIndex(self, obj, k, val);
    }
    return obj.retain();
}

fn arrayCopyWithin(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const obj = try toArrayLikeObject(ctx, this_value, "copyWithin");
    defer obj.deinit();
    const self = interp(ctx);
    const len = try arrayLikeLength(ctx, obj);
    const to = normIndex(try self.toNumberJS(arg(args, 0)), len);
    const from = if (arg(args, 1).tag() == .undefined) 0 else normIndex(try self.toNumberJS(arg(args, 1)), len);
    const final = if (arg(args, 2).tag() == .undefined) len else normIndex(try self.toNumberJS(arg(args, 2)), len);
    if (from >= final or to >= len) return obj.retain();
    const count = @min(final - from, len - to);
    if (count == 0) return obj.retain();
    if (obj.tag() == .array and !self.arguments_arrays.contains(@intFromPtr(obj.asArray())) and obj.asArray().value.length() == len and !obj.asArray().value.isHoley() and !obj.asArray().value.isSparse() and !obj.asArray().value.hasElementDescriptors() and self.proto_refs.get(@intFromPtr(obj.asArray())) == null and !protoChainHasIndexProps(self)) {
        const arr = &obj.asArray().value;
        for (arr.toSlice()[from..][0..count]) |v| _ = v.retain();
        for (arr.toSlice()[to..][0..count]) |v| v.deinit();
        arr.copyWithin(@intCast(to), @intCast(from), @intCast(from + count));
        return obj.retain();
    }
    if (from < to and to < from + count) {
        var rem = count;
        while (rem > 0) {
            rem -= 1;
            const from_idx = from + rem;
            const to_idx = to + rem;
            if (try arrayLikeElem(ctx, allocator, obj, from_idx)) |v| {
                defer v.deinit();
                try setArrayLikeIndex(self, obj, to_idx, v);
            } else {
                try deleteArrayLikeIndexOrThrow(self, obj, to_idx);
            }
        }
    } else {
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const from_idx = from + i;
            const to_idx = to + i;
            if (try arrayLikeElem(ctx, allocator, obj, from_idx)) |v| {
                defer v.deinit();
                try setArrayLikeIndex(self, obj, to_idx, v);
            } else {
                try deleteArrayLikeIndexOrThrow(self, obj, to_idx);
            }
        }
    }
    return obj.retain();
}

fn flattenInto(ctx: *anyopaque, allocator: Allocator, result: *JSValue, is_default: bool, target_idx: *usize, source: JSValue, source_len: usize, depth: i64) anyerror!void {
    const self = interp(ctx);
    var i: usize = 0;
    while (i < source_len) : (i += 1) {
        const item = (try arrayLikeElem(ctx, allocator, source, i)) orelse continue;
        defer item.deinit();
        var should_flatten = false;
        if (depth > 0) {
            should_flatten = try isArrayValue(self, item);
        }
        if (should_flatten) {
            if (target_idx.* >= MAX_ARRAY_LIKE_LEN) {
                return self.throwError(.type_error, "Invalid array length", .{});
            }
            const element_len = try arrayLikeLength(ctx, item);
            try flattenInto(ctx, allocator, result, is_default, target_idx, item, element_len, depth - 1);
        } else {
            if (target_idx.* >= MAX_ARRAY_LIKE_LEN) {
                return self.throwError(.type_error, "Invalid array length", .{});
            }
            if (is_default) {
                _ = try result.asArray().value.push(item.retain());
            } else {
                try createDataPropertyOrThrow(self, result.*, target_idx.*, item);
            }
            target_idx.* += 1;
        }
    }
}

fn arrayFlat(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const obj = try toArrayLikeObject(ctx, this_value, "flat");
    defer obj.deinit();
    const self = interp(ctx);
    const source_len = try arrayLikeLength(ctx, obj);
    const depth: i64 = if (arg(args, 0).tag() == .undefined) 1 else toIntSat(try self.toNumberJS(arg(args, 0)));
    const sp = try arraySpeciesCreate(self, allocator, obj, 0);
    var result = sp.arr;
    errdefer result.deinit();
    var target_idx: usize = 0;
    try flattenInto(ctx, allocator, &result, sp.is_default, &target_idx, obj, source_len, depth);
    return result;
}

fn arrayToReversed(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = args;
    const obj = try toArrayLikeObject(ctx, this_value, "toReversed");
    defer obj.deinit();
    const len = try arrayLikeLength(ctx, obj);
    if (len > 4294967295) return interp(ctx).throwError(.range_error, "Invalid array length", .{});
    var result = try interp(ctx).gcNewArray();
    var i: usize = len;
    while (i > 0) {
        i -= 1;
        const item = (try arrayLikeElem(ctx, allocator, obj, i)) orelse JSValue.UNDEFINED;
        _ = try result.asArray().value.push(item);
    }
    return result;
}

fn arrayToSorted(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const obj = try toArrayLikeObject(ctx, this_value, "toSorted");
    defer obj.deinit();
    const cmp = arg(args, 0);
    const self = interp(ctx);
    if (cmp.tag() != .undefined and cmp.tag() != .function) return self.throwError(.type_error, "The comparison function must be either a function or undefined", .{});
    const len = try arrayLikeLength(ctx, obj);
    if (len > 4294967295) return interp(ctx).throwError(.range_error, "Invalid array length", .{});
    const items = try allocator.alloc(JSValue, len);
    defer allocator.free(items);
    var i: usize = 0;
    while (i < len) : (i += 1) {
        items[i] = (try arrayLikeElem(ctx, allocator, obj, i)) orelse JSValue.UNDEFINED;
    }
    var idx: usize = 1;
    while (idx < len) : (idx += 1) {
        const key = items[idx];
        var j = idx;
        while (j > 0) {
            const before = try sortLess(self, allocator, cmp, key, items[j - 1]);
            if (!before) break;
            items[j] = items[j - 1];
            j -= 1;
        }
        items[j] = key;
    }
    var result = try interp(ctx).gcNewArray();
    for (items) |it| _ = try result.asArray().value.push(it);
    return result;
}

fn arrayToSpliced(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const obj = try toArrayLikeObject(ctx, this_value, "toSpliced");
    defer obj.deinit();
    const len = try arrayLikeLength(ctx, obj);
    const start_raw = if (args.len == 0) 0 else try interp(ctx).toNumberJS(arg(args, 0));
    const start_int = toIntSat(start_raw);
    const actual_start: usize = if (start_int < 0) blk: {
        const p = @as(isize, @intCast(len)) + start_int;
        break :blk if (p < 0) 0 else @intCast(p);
    } else @min(@as(usize, @intCast(start_int)), len);

    const delete_count: usize = if (args.len == 0)
        0
    else if (args.len == 1)
        len - actual_start
    else blk: {
        const dc = try interp(ctx).toNumberJS(arg(args, 1));
        if (dc <= 0) break :blk 0;
        break :blk @min(@as(usize, @intCast(toIntSat(dc))), len - actual_start);
    };

    const raw_inserts = if (args.len > 2) args[2..] else &[_]JSValue{};
    const new_len = len + raw_inserts.len - delete_count;
    if (new_len > MAX_ARRAY_LIKE_LEN) return interp(ctx).throwError(.type_error, "Invalid array length", .{});
    if (new_len > 4294967295) return interp(ctx).throwError(.range_error, "Invalid array length", .{});

    var result = try interp(ctx).gcNewArray();
    var i: usize = 0;
    while (i < actual_start) : (i += 1) {
        const item = (try arrayLikeElem(ctx, allocator, obj, i)) orelse JSValue.UNDEFINED;
        _ = try result.asArray().value.push(item);
    }
    for (raw_inserts) |ins| _ = try result.asArray().value.push(ins.retain());
    i = actual_start + delete_count;
    while (i < len) : (i += 1) {
        const item = (try arrayLikeElem(ctx, allocator, obj, i)) orelse JSValue.UNDEFINED;
        _ = try result.asArray().value.push(item);
    }
    return result;
}

fn arrayWith(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const obj = try toArrayLikeObject(ctx, this_value, "with");
    defer obj.deinit();
    const len = try arrayLikeLength(ctx, obj);
    const raw_index = try interp(ctx).toNumberJS(arg(args, 0));
    const actual_index = toIntSat(raw_index);
    const idx: usize = if (actual_index < 0) blk: {
        const p = @as(isize, @intCast(len)) + actual_index;
        if (p < 0 or p >= len) return interp(ctx).throwError(.range_error, "Invalid index", .{});
        break :blk @intCast(p);
    } else blk: {
        if (actual_index >= len) return interp(ctx).throwError(.range_error, "Invalid index", .{});
        break :blk @intCast(actual_index);
    };
    if (len > 4_294_967_295) return interp(ctx).throwError(.range_error, "Invalid array length", .{});
    const value = arg(args, 1);
    var result = try interp(ctx).gcNewArray();
    var i: usize = 0;
    while (i < len) : (i += 1) {
        if (i == idx) {
            _ = try result.asArray().value.push(value.retain());
        } else {
            const item = (try arrayLikeElem(ctx, allocator, obj, i)) orelse JSValue.UNDEFINED;
            _ = try result.asArray().value.push(item);
        }
    }
    return result;
}

fn arraySplice(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    if (this_value.tag() == .array and this_value.asArray().value.isLengthWritable() and interp(ctx).array_props.get(@intFromPtr(this_value.asArray())) == null and !this_value.asArray().value.isHoley() and !this_value.asArray().value.isSparse() and !this_value.asArray().value.hasElementDescriptors()) {
        const arr = &this_value.asArray().value;
        const start: isize = if (args.len == 0) 0 else toIntSat(try interp(ctx).toNumberJS(arg(args, 0)));
        const delete_count: ?usize = if (args.len == 0)
            0
        else if (args.len == 1)
            null
        else blk: {
            const dc = try interp(ctx).toNumberJS(arg(args, 1));
            if (dc <= 0) break :blk 0;
            break :blk @intCast(toIntSat(dc));
        };
        const raw_inserts = if (args.len > 2) args[2..] else &[_]JSValue{};
        const inserts = try allocator.alloc(JSValue, raw_inserts.len);
        defer allocator.free(inserts);
        for (raw_inserts, 0..) |item, i| inserts[i] = item.retain();

        var deleted = try arr.splice(start, delete_count, inserts);
        defer deleted.deinit();
        const self = interp(ctx);
        const del_slice = deleted.toSlice();
        const sp = try arraySpeciesCreate(self, allocator, this_value, del_slice.len);
        var removed = sp.arr;
        errdefer removed.deinit();
        if (sp.is_default) {
            for (del_slice) |item| _ = try removed.asArray().value.push(item);
        } else {
            for (del_slice, 0..) |item, idx| {
                defer item.deinit();
                try createDataPropertyOrThrow(self, removed, idx, item);
            }
            try setArrayLikeLength(self, removed, del_slice.len);
        }
        return removed;
    }
    const obj = try toArrayLikeObject(ctx, this_value, "splice");
    defer obj.deinit();
    const self = interp(ctx);
    const len = try arrayLikeLength(ctx, obj);
    const actual_start = if (args.len == 0) 0 else normIndex(try self.toNumberJS(args[0]), len);
    const actual_delete_count: usize = if (args.len == 0)
        0
    else if (args.len == 1)
        len - actual_start
    else blk: {
        const dc = try self.toNumberJS(args[1]);
        if (dc <= 0) break :blk 0;
        break :blk @min(@as(usize, @intCast(toIntSat(dc))), len - actual_start);
    };
    const items = if (args.len > 2) args[2..] else &[_]JSValue{};
    if (len - actual_delete_count > MAX_ARRAY_LIKE_LEN - items.len) {
        return self.throwError(.type_error, "Invalid array length", .{});
    }
    const sp = try arraySpeciesCreate(self, allocator, obj, actual_delete_count);
    var removed = sp.arr;
    errdefer removed.deinit();
    var k: usize = 0;
    while (k < actual_delete_count) : (k += 1) {
        if (try arrayLikeElem(ctx, allocator, obj, actual_start + k)) |v| {
            if (sp.is_default) {
                _ = try removed.asArray().value.push(v);
            } else {
                defer v.deinit();
                try createDataPropertyOrThrow(self, removed, k, v);
            }
        } else if (sp.is_default) {
            try removed.asArray().value.appendHole();
        }
    }
    if (!sp.is_default) {
        try setArrayLikeLength(self, removed, actual_delete_count);
    }
    if (items.len < actual_delete_count) {
        var from = actual_start + actual_delete_count;
        while (from < len) : (from += 1) {
            const to = from - actual_delete_count + items.len;
            if (try arrayLikeElem(ctx, allocator, obj, from)) |v| {
                defer v.deinit();
                try setArrayLikeIndex(self, obj, to, v);
            } else {
                try deleteArrayLikeIndexOrThrow(self, obj, to);
            }
        }
        var d = len;
        const target_len = len - actual_delete_count + items.len;
        while (d > target_len) {
            d -= 1;
            try deleteArrayLikeIndexOrThrow(self, obj, d);
        }
    } else if (items.len > actual_delete_count) {
        var from = len;
        while (from > actual_start + actual_delete_count) {
            from -= 1;
            const to = from - actual_delete_count + items.len;
            if (try arrayLikeElem(ctx, allocator, obj, from)) |v| {
                defer v.deinit();
                try setArrayLikeIndex(self, obj, to, v);
            } else {
                try deleteArrayLikeIndexOrThrow(self, obj, to);
            }
        }
    }
    for (items, 0..) |ins, j| {
        try setArrayLikeIndex(self, obj, actual_start + j, ins);
    }
    try setArrayLikeLength(self, obj, len - actual_delete_count + items.len);
    return removed;
}

fn arraySort(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    const cmp = arg(args, 0);
    if (cmp.tag() != .undefined and cmp.tag() != .function) return self.throwError(.type_error, "The comparison function must be either a function or undefined", .{});
    if (this_value.tag() == .array and !this_value.asArray().value.isHoley() and !this_value.asArray().value.isSparse() and !this_value.asArray().value.hasElementDescriptors()) {
        const arr = &this_value.asArray().value;
        const n = arr.length();
        var i: usize = 1;
        const mut = arr.toSliceMut();
        while (i < n) : (i += 1) {
            const key = mut[i];
            var j = i;
            while (j > 0) {
                const before = try sortLess(self, allocator, cmp, key, mut[j - 1]);
                if (!before) break;
                mut[j] = mut[j - 1];
                j -= 1;
            }
            mut[j] = key;
        }
        return this_value.retain();
    }
    const obj = try toArrayLikeObject(ctx, this_value, "sort");
    defer obj.deinit();
    const len = try arrayLikeLength(ctx, obj);
    var items: std.ArrayList(JSValue) = .empty;
    defer {
        for (items.items) |it| it.deinit();
        items.deinit(allocator);
    }
    var idx: usize = 0;
    while (idx < len) : (idx += 1) {
        if (try arrayLikeElem(ctx, allocator, obj, idx)) |v| {
            try items.append(allocator, v);
        }
    }
    var i: usize = 1;
    while (i < items.items.len) : (i += 1) {
        const key = items.items[i];
        var j = i;
        while (j > 0) {
            const before = try sortLess(self, allocator, cmp, key, items.items[j - 1]);
            if (!before) break;
            items.items[j] = items.items[j - 1];
            j -= 1;
        }
        items.items[j] = key;
    }
    for (items.items, 0..) |it, j| {
        try setArrayLikeIndex(self, obj, j, it);
    }
    var d = items.items.len;
    while (d < len) : (d += 1) {
        try deleteArrayLikeIndexOrThrow(self, obj, d);
    }
    return obj.retain();
}

/// Whether `a` should sort before `b` (comparator < 0, or default string
/// order). undefined always sorts last (spec).
fn sortLess(self: *Interpreter, allocator: Allocator, cmp: JSValue, a: JSValue, b: JSValue) anyerror!bool {
    if (a.tag() == .undefined) return false;
    if (b.tag() == .undefined) return true;
    if (cmp.tag() == .function) {
        const r = try self.invokeFunctionAlloc(cmp, allocator, JSValue.UNDEFINED, &.{ a, b });
        return (try self.toNumberJS(r)) < 0;
    }
    const sa = try self.toDisplayStringJS(allocator, a);
    defer allocator.free(sa);
    const sb = try self.toDisplayStringJS(allocator, b);
    defer allocator.free(sb);
    return std.mem.order(u8, sa, sb) == .lt;
}

fn arrayToStringMethod(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = args;
    const obj = try toArrayLikeObject(ctx, this_value, "toString");
    defer obj.deinit();
    const self = interp(ctx);
    const join_fn = try self.getProperty(obj, "join");
    defer join_fn.deinit();
    if (property_desc.isCallableWithInterp(self, join_fn)) {
        return try self.callValue(join_fn, obj, &.{}, "join");
    }
    return object_builtins.objToString(ctx, allocator, obj, &.{});
}

fn arrayKeys(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = args;
    const obj = try toArrayLikeObject(ctx, this_value, "keys");
    defer obj.deinit();
    return makeArrayIterator(interp(ctx), allocator, obj, .keys);
}

pub fn arrayValues(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = args;
    const obj = try toArrayLikeObject(ctx, this_value, "values");
    defer obj.deinit();
    return makeArrayIterator(interp(ctx), allocator, obj, .values);
}

fn arrayEntries(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = args;
    const obj = try toArrayLikeObject(ctx, this_value, "entries");
    defer obj.deinit();
    return makeArrayIterator(interp(ctx), allocator, obj, .entries);
}

fn arrayFromAsync(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    return interp(ctx).runFromAsync(this_value, args);
}

/// Installs the `Array` constructor + statics.
pub fn install(self: *Interpreter) !void {
    // Array: constructable (new Array(n) / Array(a, b, c)) + statics.
    _ = try installBuiltin(self, .{ .name = "Array", .ctor = .{ .arity = 1, .call = arrayConstructor, .constructable = true }, .statics = &.{
        .{ .name = "isArray", .value = .{ .method = .{ .call = arrayIsArray, .arity = 1 } } },
        .{ .name = "of", .value = .{ .method = .{ .call = arrayOf, .arity = 0 } } },
        .{ .name = "from", .value = .{ .method = .{ .call = arrayFrom, .arity = 1 } } },
        .{ .name = "fromAsync", .value = .{ .method = .{ .call = arrayFromAsync, .arity = 1 } } },
    } });
}
