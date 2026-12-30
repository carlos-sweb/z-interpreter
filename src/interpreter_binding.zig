//! Step 5 Phase C batch 7: the binding+iter cluster -- destructuring/
//! binding-pattern initialization, destructuring assignment, for-in/
//! for-of iteration, and the iterator-protocol helpers (resolveIterator/
//! drainIterator/iterableItems/yield*). Split out of interpreter.zig;
//! see z-interpreter-refactor.md.

const std = @import("std");
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;
const zparser = @import("zparser");
const zstatements = @import("zstatements");
const zstring = @import("zstring");

const coercion = @import("coercion.zig");
const builtins = @import("builtins.zig");
const array_builtins = @import("array_builtins.zig");

const interpreter_mod = @import("interpreter.zig");
const Interpreter = interpreter_mod.Interpreter;
const Environment = interpreter_mod.Environment;
const Completion = interpreter_mod.Completion;
const FiberState = interpreter_mod.FiberState;

pub fn isIntactArrayIterator(self: *Interpreter, value: JSValue) bool {
    if (!value.isArray()) return false;
    const arr = &value.asArray().value;
    if (arr.isHoley() or arr.isSparse() or arr.hasElementDescriptors()) return false;
    if (self.proto_refs.get(@intFromPtr(value.asArray())) != null) return false;
    const sym = self.symbol_iterator orelse return true;
    var key_buf: [64]u8 = undefined;
    const key = std.fmt.bufPrint(&key_buf, "\x00S{x}", .{@intFromPtr(sym.asSymbol())}) catch return false;
    if (self.array_props.get(@intFromPtr(value.asArray()))) |bag| {
        if (bag.asObject().value.getOwnRecord(key) != null) return false;
    }
    if (!self.protos.array.isObject()) return false;
    const rec = self.protos.array.asObject().value.getOwnRecord(key) orelse return false;
    if (rec.isAccessor()) return false;
    if (!rec.value.isFunction()) return false;
    return rec.value.asFunction().value.call == array_builtins.arrayValues;
}

/// The source side of array destructuring, shared by binding patterns
/// and destructuring assignment: the same narrowed iterables as for-of
/// (arrays by element, strings by code point); anything else is the
/// real TypeError Node raises.
/// Every branch returns a FRESH, caller-owned slice (the container
/// only -- the `JSValue`s inside are the same already-alive
/// references the source held, not retained here; callers `.retain()`
/// individually wherever they actually store one). Callers must
/// free the returned slice with `self.gc_allocator.free(...)` once
/// done. The `.array` case dupes rather than returning
/// `box.value.toSlice()`'s borrowed slice directly -- a single
/// uniform contract across every branch, same reasoning as
/// `ownEnumerableKeys`/`freeOwnedKeys`'s always-owned contract.
///
/// Ownership is mixed (pre-existing, not fixed): array and set sources
/// hand back BORROWED elements, string, map and iterator sources OWNED
/// ones (fresh strings, fresh pairs, drained values). Callers that
/// retain every item are right for the borrowed case and leak for the
/// owned one.
pub fn iterableItems(self: *Interpreter, value: JSValue) anyerror![]const JSValue {
    const arena = self.gc_allocator;
    return switch (value.unpack()) {
        .array => |box| blk: {
            if (!isIntactArrayIterator(self, value)) {
                break :blk try self.drainIterator(try self.resolveIterator(value));
            }
            const src = box.value.toSlice();
            const out = try arena.alloc(JSValue, src.len);
            @memcpy(out, src);
            break :blk out;
        },
        .string => |box| blk: {
            var cps: std.ArrayList(JSValue) = .empty;
            var it = std.unicode.Utf8Iterator{ .bytes = box.value.data, .i = 0 };
            while (it.nextCodepointSlice()) |cp| {
                try cps.append(arena, try self.gcNewString(cp));
            }
            break :blk try cps.toOwnedSlice(arena);
        },
        // A user iterable (Symbol.iterator) or a hand-written iterator
        // (duck-typed `next`) -- drained fully.
        .object => try self.drainIterator(try self.resolveIterator(value)),
        // Sets iterate their values; Maps their [key, value] pairs --
        // so `[...set]`, `Array.from(map)`, `f(...set)` all work.
        .set => |box| blk: {
            const vals = box.value.values();
            const out = try arena.alloc(JSValue, vals.len);
            for (vals, 0..) |v, i| out[i] = v;
            break :blk out;
        },
        .map => |box| blk: {
            const ks = box.value.keys();
            const vs = box.value.values();
            var out: std.ArrayList(JSValue) = .empty;
            for (ks, vs) |k, v| {
                var pair = try self.gcNewArray();
                _ = try pair.asArray().value.push(k.retain());
                _ = try pair.asArray().value.push(v.retain());
                try out.append(arena, pair);
            }
            break :blk try out.toOwnedSlice(arena);
        },
        // Structurally recognized like array/set/map above (no
        // Symbol.iterator lookup) -- needed for `[...ta]`/`for...of`/
        // `Array.from(ta)` AND for this engine's own TypedArray
        // constructors' iterable-source overload
        // (`new Int32Array(new Uint8Array([1,2,3]))`).
        .typed_array => |box| blk: {
            if (box.value.isOutOfBounds()) {
                return self.throwError(.type_error, "Cannot iterate over a detached or out-of-bounds TypedArray", .{});
            }
            const ta_len = box.value.length();
            const out = try arena.alloc(JSValue, ta_len);
            var i: usize = 0;
            while (i < ta_len) : (i += 1) {
                out[i] = try builtins.typedElemGet(self, box.value.kind, &box.value.owner.asArrayBuffer().value, box.value.byte_offset, ta_len, i);
            }
            break :blk out;
        },
        else => self.throwError(.type_error, "{s} is not iterable", .{value.typeOf()}),
    };
}

fn isCallableVal(v: JSValue) bool {
    return switch (v.unpack()) {
        .function => true,
        .proxy => |box| isCallableVal(box.value.target),
        else => false,
    };
}

pub const ResolvedAsyncIter = struct {
    iter: JSValue,
    is_async: bool,
};

/// ECMA-262 GetIterator(obj, sync): strictly calls GetMethod(obj, @@iterator).
/// Throws TypeError if @@iterator is neither undefined/null nor callable, or
/// if undefined/null (no `.next` duck-typing fallback).
pub fn resolveIterator(self: *Interpreter, obj: JSValue) anyerror!JSValue {
    const sym = self.symbol_iterator orelse return self.throwError(.type_error, "{s} is not iterable", .{obj.typeOf()});
    const key = try self.encodeKey(sym);
    defer self.gc_allocator.free(key);
    const method = try self.getProperty(obj, key);
    defer method.deinit();
    if (method.isUndefined() or method.isNull()) {
        return self.throwError(.type_error, "{s} is not iterable", .{obj.typeOf()});
    }
    if (!isCallableVal(method)) {
        return self.throwError(.type_error, "Symbol.iterator is not a function", .{});
    }
    const iter = try self.callValue(method, obj, &.{}, "[Symbol.iterator]");
    errdefer iter.deinit();
    if (!@import("builtin_helpers.zig").isObjectLike(iter)) {
        return self.throwError(.type_error, "Result of the Symbol.iterator method is not an object", .{});
    }
    return iter;
}

/// ECMA-262 GetIterator(obj, async): checks GetMethod(obj, @@asyncIterator)
/// strictly (throwing TypeError if non-nullish and non-callable without
/// falling back to @@iterator), and falls back to resolveIterator only when
/// @@asyncIterator is undefined or null.
pub fn resolveAsyncIteratorDetail(self: *Interpreter, obj: JSValue) anyerror!ResolvedAsyncIter {
    if (self.symbol_async_iterator) |sym| {
        const key = try self.encodeKey(sym);
        defer self.gc_allocator.free(key);
        const method = try self.getProperty(obj, key);
        defer method.deinit();
        if (!method.isUndefined() and !method.isNull()) {
            if (!isCallableVal(method)) {
                return self.throwError(.type_error, "Symbol.asyncIterator is not a function", .{});
            }
            const iter = try self.callValue(method, obj, &.{}, "[Symbol.asyncIterator]");
            errdefer iter.deinit();
            if (!@import("builtin_helpers.zig").isObjectLike(iter)) {
                return self.throwError(.type_error, "Result of the Symbol.asyncIterator method is not an object", .{});
            }
            return .{ .iter = iter, .is_async = true };
        }
    }
    return .{ .iter = try self.resolveIterator(obj), .is_async = false };
}

pub fn resolveAsyncIterator(self: *Interpreter, obj: JSValue) anyerror!JSValue {
    return (try self.resolveAsyncIteratorDetail(obj)).iter;
}

/// Runs an iterator object to completion, collecting its values.
pub fn drainIterator(self: *Interpreter, iter: JSValue) anyerror![]const JSValue {
    const arena = self.gc_allocator;
    const next_fn = try self.getProperty(iter, "next");
    defer next_fn.deinit();
    if (!isCallableVal(next_fn)) return self.throwError(.type_error, "iterator.next is not a function", .{});
    var out: std.ArrayList(JSValue) = .empty;
    errdefer {
        for (out.items) |it| it.deinit();
        out.deinit(arena);
    }
    while (true) {
        const step = try self.callValue(next_fn, iter, &.{}, "next");
        defer step.deinit();
        if (!@import("builtin_helpers.zig").isObjectLike(step)) return self.throwError(.type_error, "Iterator result {s} is not an object", .{step.typeOf()});
        const done = try self.getProperty(step, "done");
        defer done.deinit();
        if (coercion.isTruthy(done)) break;
        try out.append(arena, try self.getProperty(step, "value"));
    }
    return out.toOwnedSlice(arena);
}

fn iteratorComplete(self: *Interpreter, step: JSValue) anyerror!bool {
    const done = try self.getProperty(step, "done");
    defer done.deinit();
    return coercion.isTruthy(done);
}

pub fn closeIteratorOnThrow(self: *Interpreter, iterator: JSValue) void {
    const saved = self.pending_exception;
    self.pending_exception = null;
    defer self.pending_exception = saved;
    closeIterator(self, iterator) catch {
        if (self.pending_exception) |ie| ie.deinit();
        self.pending_exception = null;
    };
}

fn closeIteratorOnReturn(self: *Interpreter, iterator: JSValue) anyerror!void {
    const saved_ret = self.pending_return;
    self.pending_return = null;
    closeIterator(self, iterator) catch |err| {
        if (saved_ret) |sr| sr.deinit();
        return err;
    };
    self.pending_return = saved_ret;
}

fn stepIteratorValue(self: *Interpreter, arena: std.mem.Allocator, iter: JSValue, next_fn: JSValue, iterator_done: *bool) anyerror!JSValue {
    _ = arena;
    if (iterator_done.*) return JSValue.UNDEFINED;
    const step = self.callValue(next_fn, iter, &.{}, "iterator.next") catch |err| {
        iterator_done.* = true;
        return err;
    };
    defer step.deinit();
    if (!@import("builtin_helpers.zig").isObjectLike(step)) {
        iterator_done.* = true;
        return self.throwError(.type_error, "Iterator result {s} is not an object", .{step.typeOf()});
    }
    const done_val = self.getProperty(step, "done") catch |err| {
        iterator_done.* = true;
        return err;
    };
    const is_done = coercion.isTruthy(done_val);
    done_val.deinit();
    if (is_done) {
        iterator_done.* = true;
        return JSValue.UNDEFINED;
    }
    return self.getProperty(step, "value") catch |err| {
        iterator_done.* = true;
        return err;
    };
}

pub fn copyDataProperties(self: *Interpreter, arena: std.mem.Allocator, target: JSValue, source: JSValue, excluded: []const []const u8) anyerror!void {
    if (source.isUndefined() or source.isNull()) return;
    const property_desc = @import("property_desc.zig");
    const object_builtins = @import("object_builtins.zig");
    const from = try property_desc.toObject(self, source);
    defer from.deinit();
    const keys = try object_builtins.ownPropertyKeyList(self, arena, from);
    defer object_builtins.freeOwnedKeys(arena, keys);
    outer: for (keys) |k| {
        if (k.len >= 2 and k[0] == 0 and k[1] == 'P') continue;
        for (excluded) |ex| {
            if (std.mem.eql(u8, ex, k)) continue :outer;
        }
        const kv = try property_desc.keyToValue(self, k);
        defer kv.deinit();
        const desc = try object_builtins.objectGetOwnPropertyDescriptor(self, arena, JSValue.UNDEFINED, &.{ from, kv });
        defer desc.deinit();
        if (desc.isObject()) {
            if (desc.asObject().value.get("enumerable")) |en| {
                if (coercion.isTruthy(en)) {
                    const prop_val = try self.getProperty(from, k);
                    const existing_borrowed = if (target.asObject().value.getOwnRecord(k)) |rec| rec.descriptor.borrowed_key else false;
                    try target.objectDefine(k, prop_val, .{ .writable = true, .enumerable = true, .configurable = true, .borrowed_key = existing_borrowed });
                }
            }
        }
    }
}

pub fn closeIterator(self: *Interpreter, iterator: JSValue) anyerror!void {
    const ret = try self.getProperty(iterator, "return");
    defer ret.deinit();
    if (ret.isUndefined() or ret.isNull()) return;
    if (!isCallableVal(ret)) return self.throwError(.type_error, "iterator.return is not a function", .{});
    const r = try self.callValue(ret, iterator, &.{}, "return");
    defer r.deinit();
    if (!@import("builtin_helpers.zig").isObjectLike(r)) return self.throwError(.type_error, "Iterator result {s} is not an object", .{r.typeOf()});
}

fn asyncFromSyncFulfillFalse(ctx: *anyopaque, allocator: std.mem.Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    _ = this_value;
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    const v = if (args.len > 0) args[0] else JSValue.UNDEFINED;
    return @import("interpreter_runtime.zig").iterResult(self, v, false);
}

fn asyncFromSyncFulfillTrue(ctx: *anyopaque, allocator: std.mem.Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    _ = this_value;
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    const v = if (args.len > 0) args[0] else JSValue.UNDEFINED;
    return @import("interpreter_runtime.zig").iterResult(self, v, true);
}

/// ECMA-262 27.1.4.2.1 %AsyncFromSyncIteratorPrototype%.next +
/// 27.1.4.4 AsyncFromSyncIteratorContinuation:
/// Runs sync `next_fn`, reads `done`/`value`, runs `PromiseResolve(%Promise%, value)`
/// (performing the spec's `value.constructor` lookup and converting abrupt completions
/// into a rejected promise after closing the sync iterator when `!done`), and returns
/// the step Promise settling to `{ value: awaited, done }`.
pub fn asyncFromSyncNextPromise(self: *Interpreter, iter: JSValue, next_fn: JSValue, args: []const JSValue, close_on_reject_out: *bool) anyerror!JSValue {
    close_on_reject_out.* = false;
    const step_result = self.callValue(next_fn, iter, args, "next") catch |err0| {
        const err = self.throwIfGap(err0);
        if (err == error.JsThrow) {
            const ex = self.pending_exception.?;
            self.pending_exception = null;
            defer ex.deinit();
            const p = try self.gcNewPromise();
            try self.rejectPromiseValue(p, ex);
            return p;
        }
        return err;
    };
    defer step_result.deinit();
    if (!@import("builtin_helpers.zig").isObjectLike(step_result)) {
        const msg = try std.fmt.allocPrint(self.gc_allocator, "Iterator result {s} is not an object", .{step_result.typeOf()});
        defer self.gc_allocator.free(msg);
        const ex = try self.gcNewError(.type_error, msg);
        defer ex.deinit();
        const p = try self.gcNewPromise();
        try self.rejectPromiseValue(p, ex);
        return p;
    }
    const done_val = self.getProperty(step_result, "done") catch |err0| {
        const err = self.throwIfGap(err0);
        if (err == error.JsThrow) {
            const ex = self.pending_exception.?;
            self.pending_exception = null;
            defer ex.deinit();
            const p = try self.gcNewPromise();
            try self.rejectPromiseValue(p, ex);
            return p;
        }
        return err;
    };
    const done = coercion.isTruthy(done_val);
    done_val.deinit();

    const value = self.getProperty(step_result, "value") catch |err0| {
        const err = self.throwIfGap(err0);
        if (err == error.JsThrow) {
            const ex = self.pending_exception.?;
            self.pending_exception = null;
            defer ex.deinit();
            const p = try self.gcNewPromise();
            try self.rejectPromiseValue(p, ex);
            return p;
        }
        return err;
    };
    defer value.deinit();

    const is_native_promise = if (value.isPromise()) blk: {
        const ctor_prop = self.getProperty(value, "constructor") catch |err0| {
            const err = self.throwIfGap(err0);
            if (err == error.JsThrow) {
                const ex = self.pending_exception.?;
                self.pending_exception = null;
                defer ex.deinit();
                if (!done) closeIteratorOnThrow(self, iter);
                const p = try self.gcNewPromise();
                try self.rejectPromiseValue(p, ex);
                return p;
            }
            return err;
        };
        defer ctor_prop.deinit();
        break :blk builtins.isPromiseConstructor(ctor_prop);
    } else false;

    const value_wrapper = if (is_native_promise)
        value
    else blk: {
        const fresh = try self.gcNewPromise();
        self.resolvePromise(fresh, value) catch |err0| {
            const err = self.throwIfGap(err0);
            if (err == error.JsThrow) {
                const ex = self.pending_exception.?;
                self.pending_exception = null;
                defer ex.deinit();
                if (!done) closeIteratorOnThrow(self, iter);
                const p = try self.gcNewPromise();
                try self.rejectPromiseValue(p, ex);
                return p;
            }
            return err;
        };
        break :blk fresh;
    };

    close_on_reject_out.* = !done;
    const on_f = try self.gcNewFunction(.{
        .ctx = self,
        .name = "",
        .call = if (done) asyncFromSyncFulfillTrue else asyncFromSyncFulfillFalse,
    });
    return self.promiseThen(value_wrapper, on_f, null);
}
