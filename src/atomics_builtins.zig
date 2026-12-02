//! `Atomics` -- ECMA-262 25.4 (with real `.seq_cst` atomic operations,
//! thread-safe FIFO WaiterList, `Atomics.wait`, `Atomics.waitAsync`, and
//! `Atomics.notify`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const zvalue = @import("zvalue");
const zbigint = @import("zbigint");
const zbuffer = @import("zbuffer");
const JSValue = zvalue.JSValue;
const TypedKind = zvalue.TypedKind;

const interpreter_mod = @import("interpreter.zig");
const Interpreter = interpreter_mod.Interpreter;
const agent_cluster = @import("agent_cluster.zig");
const native_helpers = @import("native_helpers.zig");
const builtin_helpers = @import("builtin_helpers.zig");

const interp = native_helpers.interp;
const arg = native_helpers.arg;
const installBuiltin = builtin_helpers.installBuiltin;
const toByteIndexArg = builtin_helpers.toByteIndexArg;
const toInt8Wrap = builtin_helpers.toInt8Wrap;
const toUint8Wrap = builtin_helpers.toUint8Wrap;
const toInt16Wrap = builtin_helpers.toInt16Wrap;
const toUint16Wrap = builtin_helpers.toUint16Wrap;
const toU64Wrapped = builtin_helpers.toU64Wrapped;
const toI64Wrapped = builtin_helpers.toI64Wrapped;
const bigIntFromU64 = builtin_helpers.bigIntFromU64;
const toBigIntValue = builtin_helpers.toBigIntValue;

const data_attrs = zvalue.PropertyDescriptor{ .writable = true, .enumerable = true, .configurable = true };

fn isAtomicsKind(kind: TypedKind) bool {
    return switch (kind) {
        .u8_clamped, .f32, .f64 => false,
        else => true,
    };
}

fn isWaitableKind(kind: TypedKind) bool {
    return kind == .i32 or kind == .i64;
}

const TA = struct {
    buffer: *zbuffer.ArrayBuffer,
    byte_offset: usize,
    len: usize,
    kind: TypedKind,
    is_shared: bool,
};

fn requireIntegerTypedArray(self: *Interpreter, v: JSValue, comptime waitable: bool, comptime write_mode: bool) anyerror!TA {
    if (v.tag() != .typed_array) return self.throwError(.type_error, "The typed array argument must be an integer or bigint typed array", .{});
    const box = &v.asTypedArray().value;
    const ok = if (waitable) isWaitableKind(box.kind) else isAtomicsKind(box.kind);
    if (!ok) return self.throwError(.type_error, "The typed array argument must be an integer or bigint typed array", .{});
    if (write_mode and self.isTypedArrayImmutable(v)) {
        return self.throwError(.type_error, "Cannot perform Atomics write on an immutable ArrayBuffer", .{});
    }
    const buffer = &box.owner.asArrayBuffer().value;
    if (box.isOutOfBounds()) return self.throwError(.type_error, "Cannot perform Atomics operation on a detached or out-of-bounds ArrayBuffer", .{});
    return .{ .buffer = buffer, .byte_offset = box.byte_offset, .len = box.length(), .kind = box.kind, .is_shared = buffer.is_shared };
}

fn requireIndex(self: *Interpreter, ta: TA, index_arg: JSValue) anyerror!usize {
    const idx = try toByteIndexArg(self, index_arg, "index");
    if (idx >= ta.len) return self.throwError(.range_error, "index out of bounds", .{});
    return idx;
}

fn atomicPtrChecked(comptime T: type, ta: TA, index: usize) ?*align(@alignOf(T)) T {
    if (ta.buffer.isDetached()) return null;
    const off = ta.byte_offset + index * @sizeOf(T);
    if (off + @sizeOf(T) > ta.buffer.bytes.len) return null;
    return @ptrCast(@alignCast(&ta.buffer.bytes[off]));
}

const AtomicOp = enum { add, sub, @"and", @"or", xor, exchange };

fn rmwOp(comptime op: AtomicOp) std.builtin.AtomicRmwOp {
    return switch (op) {
        .add => .Add,
        .sub => .Sub,
        .@"and" => .And,
        .@"or" => .Or,
        .xor => .Xor,
        .exchange => .Xchg,
    };
}

fn atomicRMW(self: *Interpreter, comptime op: AtomicOp, ta: TA, index: usize, value_arg: JSValue) anyerror!JSValue {
    const r = comptime rmwOp(op);
    switch (ta.kind) {
        .i8 => {
            const operand = try toInt8Wrap(self, value_arg);
            const ptr = atomicPtrChecked(i8, ta, index) orelse return JSValue.fromNumber(0);
            const old = @atomicRmw(i8, ptr, r, operand, .seq_cst);
            return JSValue.fromNumber(@floatFromInt(old));
        },
        .u8 => {
            const operand = try toUint8Wrap(self, value_arg);
            const ptr = atomicPtrChecked(u8, ta, index) orelse return JSValue.fromNumber(0);
            const old = @atomicRmw(u8, ptr, r, operand, .seq_cst);
            return JSValue.fromNumber(@floatFromInt(old));
        },
        .i16 => {
            const operand = try toInt16Wrap(self, value_arg);
            const ptr = atomicPtrChecked(i16, ta, index) orelse return JSValue.fromNumber(0);
            const old = @atomicRmw(i16, ptr, r, operand, .seq_cst);
            return JSValue.fromNumber(@floatFromInt(old));
        },
        .u16 => {
            const operand = try toUint16Wrap(self, value_arg);
            const ptr = atomicPtrChecked(u16, ta, index) orelse return JSValue.fromNumber(0);
            const old = @atomicRmw(u16, ptr, r, operand, .seq_cst);
            return JSValue.fromNumber(@floatFromInt(old));
        },
        .i32 => {
            const operand = try self.toInt32JS(value_arg);
            const ptr = atomicPtrChecked(i32, ta, index) orelse return JSValue.fromNumber(0);
            const old = @atomicRmw(i32, ptr, r, operand, .seq_cst);
            return JSValue.fromNumber(@floatFromInt(old));
        },
        .u32 => {
            const operand = try self.toUint32JS(value_arg);
            const ptr = atomicPtrChecked(u32, ta, index) orelse return JSValue.fromNumber(0);
            const old = @atomicRmw(u32, ptr, r, operand, .seq_cst);
            return JSValue.fromNumber(@floatFromInt(old));
        },
        .i64 => {
            const big = try toBigIntValue(self, self.gc_allocator, value_arg);
            defer big.deinit();
            const operand = try toI64Wrapped(self, big.asBigInt().value);
            const ptr = atomicPtrChecked(i64, ta, index) orelse return self.gcNewBigIntValue(try zbigint.ZBigInt.fromInt(self.gc_allocator, 0));
            const old = @atomicRmw(i64, ptr, r, operand, .seq_cst);
            return self.gcNewBigIntValue(try zbigint.ZBigInt.fromInt(self.gc_allocator, old));
        },
        .u64 => {
            const big = try toBigIntValue(self, self.gc_allocator, value_arg);
            defer big.deinit();
            const operand = try toU64Wrapped(self, big.asBigInt().value);
            const ptr = atomicPtrChecked(u64, ta, index) orelse return bigIntFromU64(self, 0);
            const old = @atomicRmw(u64, ptr, r, operand, .seq_cst);
            return bigIntFromU64(self, old);
        },
        .u8_clamped, .f32, .f64 => unreachable,
    }
}

fn atomicCompareExchange(self: *Interpreter, ta: TA, index: usize, expected_arg: JSValue, replacement_arg: JSValue) anyerror!JSValue {
    switch (ta.kind) {
        .i8 => {
            const expected = try toInt8Wrap(self, expected_arg);
            const replacement = try toInt8Wrap(self, replacement_arg);
            const ptr = atomicPtrChecked(i8, ta, index) orelse return JSValue.fromNumber(0);
            const old = @cmpxchgStrong(i8, ptr, expected, replacement, .seq_cst, .seq_cst) orelse expected;
            return JSValue.fromNumber(@floatFromInt(old));
        },
        .u8 => {
            const expected = try toUint8Wrap(self, expected_arg);
            const replacement = try toUint8Wrap(self, replacement_arg);
            const ptr = atomicPtrChecked(u8, ta, index) orelse return JSValue.fromNumber(0);
            const old = @cmpxchgStrong(u8, ptr, expected, replacement, .seq_cst, .seq_cst) orelse expected;
            return JSValue.fromNumber(@floatFromInt(old));
        },
        .i16 => {
            const expected = try toInt16Wrap(self, expected_arg);
            const replacement = try toInt16Wrap(self, replacement_arg);
            const ptr = atomicPtrChecked(i16, ta, index) orelse return JSValue.fromNumber(0);
            const old = @cmpxchgStrong(i16, ptr, expected, replacement, .seq_cst, .seq_cst) orelse expected;
            return JSValue.fromNumber(@floatFromInt(old));
        },
        .u16 => {
            const expected = try toUint16Wrap(self, expected_arg);
            const replacement = try toUint16Wrap(self, replacement_arg);
            const ptr = atomicPtrChecked(u16, ta, index) orelse return JSValue.fromNumber(0);
            const old = @cmpxchgStrong(u16, ptr, expected, replacement, .seq_cst, .seq_cst) orelse expected;
            return JSValue.fromNumber(@floatFromInt(old));
        },
        .i32 => {
            const expected = try self.toInt32JS(expected_arg);
            const replacement = try self.toInt32JS(replacement_arg);
            const ptr = atomicPtrChecked(i32, ta, index) orelse return JSValue.fromNumber(0);
            const old = @cmpxchgStrong(i32, ptr, expected, replacement, .seq_cst, .seq_cst) orelse expected;
            return JSValue.fromNumber(@floatFromInt(old));
        },
        .u32 => {
            const expected = try self.toUint32JS(expected_arg);
            const replacement = try self.toUint32JS(replacement_arg);
            const ptr = atomicPtrChecked(u32, ta, index) orelse return JSValue.fromNumber(0);
            const old = @cmpxchgStrong(u32, ptr, expected, replacement, .seq_cst, .seq_cst) orelse expected;
            return JSValue.fromNumber(@floatFromInt(old));
        },
        .i64 => {
            const eb = try toBigIntValue(self, self.gc_allocator, expected_arg);
            defer eb.deinit();
            const expected = try toI64Wrapped(self, eb.asBigInt().value);
            const rb = try toBigIntValue(self, self.gc_allocator, replacement_arg);
            defer rb.deinit();
            const replacement = try toI64Wrapped(self, rb.asBigInt().value);
            const ptr = atomicPtrChecked(i64, ta, index) orelse return self.gcNewBigIntValue(try zbigint.ZBigInt.fromInt(self.gc_allocator, 0));
            const old = @cmpxchgStrong(i64, ptr, expected, replacement, .seq_cst, .seq_cst) orelse expected;
            return self.gcNewBigIntValue(try zbigint.ZBigInt.fromInt(self.gc_allocator, old));
        },
        .u64 => {
            const eb = try toBigIntValue(self, self.gc_allocator, expected_arg);
            defer eb.deinit();
            const expected = try toU64Wrapped(self, eb.asBigInt().value);
            const rb = try toBigIntValue(self, self.gc_allocator, replacement_arg);
            defer rb.deinit();
            const replacement = try toU64Wrapped(self, rb.asBigInt().value);
            const ptr = atomicPtrChecked(u64, ta, index) orelse return bigIntFromU64(self, 0);
            const old = @cmpxchgStrong(u64, ptr, expected, replacement, .seq_cst, .seq_cst) orelse expected;
            return bigIntFromU64(self, old);
        },
        .u8_clamped, .f32, .f64 => unreachable,
    }
}

fn atomicsAdd(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    _ = this_value;
    const self = interp(ctx);
    const ta = try requireIntegerTypedArray(self, arg(args, 0), false, true);
    const index = try requireIndex(self, ta, arg(args, 1));
    return atomicRMW(self, .add, ta, index, arg(args, 2));
}
fn atomicsSub(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    _ = this_value;
    const self = interp(ctx);
    const ta = try requireIntegerTypedArray(self, arg(args, 0), false, true);
    const index = try requireIndex(self, ta, arg(args, 1));
    return atomicRMW(self, .sub, ta, index, arg(args, 2));
}
fn atomicsAnd(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    _ = this_value;
    const self = interp(ctx);
    const ta = try requireIntegerTypedArray(self, arg(args, 0), false, true);
    const index = try requireIndex(self, ta, arg(args, 1));
    return atomicRMW(self, .@"and", ta, index, arg(args, 2));
}
fn atomicsOr(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    _ = this_value;
    const self = interp(ctx);
    const ta = try requireIntegerTypedArray(self, arg(args, 0), false, true);
    const index = try requireIndex(self, ta, arg(args, 1));
    return atomicRMW(self, .@"or", ta, index, arg(args, 2));
}
fn atomicsXor(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    _ = this_value;
    const self = interp(ctx);
    const ta = try requireIntegerTypedArray(self, arg(args, 0), false, true);
    const index = try requireIndex(self, ta, arg(args, 1));
    return atomicRMW(self, .xor, ta, index, arg(args, 2));
}
fn atomicsExchange(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    _ = this_value;
    const self = interp(ctx);
    const ta = try requireIntegerTypedArray(self, arg(args, 0), false, true);
    const index = try requireIndex(self, ta, arg(args, 1));
    return atomicRMW(self, .exchange, ta, index, arg(args, 2));
}
fn atomicsCompareExchange(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    _ = this_value;
    const self = interp(ctx);
    const ta = try requireIntegerTypedArray(self, arg(args, 0), false, true);
    const index = try requireIndex(self, ta, arg(args, 1));
    return atomicCompareExchange(self, ta, index, arg(args, 2), arg(args, 3));
}

fn atomicsLoad(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    _ = this_value;
    const self = interp(ctx);
    const ta = try requireIntegerTypedArray(self, arg(args, 0), false, false);
    const index = try requireIndex(self, ta, arg(args, 1));
    return switch (ta.kind) {
        .i8 => JSValue.fromNumber(@floatFromInt(if (atomicPtrChecked(i8, ta, index)) |p| @atomicLoad(i8, p, .seq_cst) else 0)),
        .u8 => JSValue.fromNumber(@floatFromInt(if (atomicPtrChecked(u8, ta, index)) |p| @atomicLoad(u8, p, .seq_cst) else 0)),
        .i16 => JSValue.fromNumber(@floatFromInt(if (atomicPtrChecked(i16, ta, index)) |p| @atomicLoad(i16, p, .seq_cst) else 0)),
        .u16 => JSValue.fromNumber(@floatFromInt(if (atomicPtrChecked(u16, ta, index)) |p| @atomicLoad(u16, p, .seq_cst) else 0)),
        .i32 => JSValue.fromNumber(@floatFromInt(if (atomicPtrChecked(i32, ta, index)) |p| @atomicLoad(i32, p, .seq_cst) else 0)),
        .u32 => JSValue.fromNumber(@floatFromInt(if (atomicPtrChecked(u32, ta, index)) |p| @atomicLoad(u32, p, .seq_cst) else 0)),
        .i64 => self.gcNewBigIntValue(try zbigint.ZBigInt.fromInt(self.gc_allocator, if (atomicPtrChecked(i64, ta, index)) |p| @atomicLoad(i64, p, .seq_cst) else 0)),
        .u64 => bigIntFromU64(self, if (atomicPtrChecked(u64, ta, index)) |p| @atomicLoad(u64, p, .seq_cst) else 0),
        .u8_clamped, .f32, .f64 => unreachable,
    };
}

fn atomicsStore(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    _ = this_value;
    const self = interp(ctx);
    const ta = try requireIntegerTypedArray(self, arg(args, 0), false, true);
    const index = try requireIndex(self, ta, arg(args, 1));
    const val_arg = arg(args, 2);
    if (ta.kind.isBigInt()) {
        if (val_arg.isSymbol()) return self.throwError(.type_error, "Cannot convert a Symbol value to a BigInt", .{});
        const v = try toBigIntValue(self, self.gc_allocator, val_arg);
        errdefer v.deinit();
        if (ta.kind == .i64) {
            const wrapped = try toI64Wrapped(self, v.asBigInt().value);
            if (atomicPtrChecked(i64, ta, index)) |p| @atomicStore(i64, p, wrapped, .seq_cst);
        } else {
            const wrapped = try toU64Wrapped(self, v.asBigInt().value);
            if (atomicPtrChecked(u64, ta, index)) |p| @atomicStore(u64, p, wrapped, .seq_cst);
        }
        return v;
    }
    if (val_arg.isSymbol()) return self.throwError(.type_error, "Cannot convert a Symbol value to a number", .{});
    const n = try builtin_helpers.toNumberStrict(self, val_arg);
    const int_v: f64 = if (std.math.isNan(n) or n == 0.0)
        0.0
    else if (std.math.isInf(n))
        n
    else blk: {
        const t = @trunc(n);
        break :blk if (t == 0.0) 0.0 else t;
    };
    const v = JSValue.fromNumber(int_v);
    switch (ta.kind) {
        .i8 => if (atomicPtrChecked(i8, ta, index)) |p| @atomicStore(i8, p, try toInt8Wrap(self, v), .seq_cst),
        .u8 => if (atomicPtrChecked(u8, ta, index)) |p| @atomicStore(u8, p, try toUint8Wrap(self, v), .seq_cst),
        .i16 => if (atomicPtrChecked(i16, ta, index)) |p| @atomicStore(i16, p, try toInt16Wrap(self, v), .seq_cst),
        .u16 => if (atomicPtrChecked(u16, ta, index)) |p| @atomicStore(u16, p, try toUint16Wrap(self, v), .seq_cst),
        .i32 => if (atomicPtrChecked(i32, ta, index)) |p| @atomicStore(i32, p, try self.toInt32JS(v), .seq_cst),
        .u32 => if (atomicPtrChecked(u32, ta, index)) |p| @atomicStore(u32, p, try self.toUint32JS(v), .seq_cst),
        .i64, .u64, .u8_clamped, .f32, .f64 => unreachable,
    }
    return v;
}

fn atomicsIsLockFree(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    _ = this_value;
    const self = interp(ctx);
    const n = try self.toNumberJS(arg(args, 0));
    const size: i64 = if (std.math.isFinite(n)) @intFromFloat(@trunc(n)) else 0;
    return JSValue.fromBool(size == 1 or size == 2 or size == 4 or size == 8);
}

fn atomicsPause(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    _ = this_value;
    _ = args;
    _ = ctx;
    std.atomic.spinLoopHint();
    return JSValue.UNDEFINED;
}

/// Converts JS timeout argument per ECMA-262 DoWait step 6-7:
/// NaN or +Infinity -> null (infinite), <= 0 -> 0, else ns (clamped to 1e12 ms).
fn coerceTimeoutNs(self: *Interpreter, timeout_arg: JSValue) anyerror!?i128 {
    const q = try self.toNumberJS(timeout_arg);
    if (std.math.isNan(q) or std.math.isPositiveInf(q)) return null;
    if (q <= 0) return 0;
    const clamped_ms: f64 = @min(q, 1e12);
    return @intFromFloat(clamped_ms * 1_000_000.0);
}

fn makeWaitAsyncResult(self: *Interpreter, is_async: bool, value: JSValue) anyerror!JSValue {
    errdefer value.deinit();
    var obj = try self.ordinaryObject();
    errdefer obj.deinit();
    try obj.asObject().value.defineProperty("async", JSValue.fromBool(is_async), data_attrs);
    try obj.asObject().value.defineProperty("value", value, data_attrs);
    return obj;
}

fn atomicsWait(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    _ = this_value;
    const self = interp(ctx);
    const ta = try requireIntegerTypedArray(self, arg(args, 0), true, false);
    if (!ta.is_shared) return self.throwError(.type_error, "Atomics.wait requires a shared typed array", .{});
    const index = try requireIndex(self, ta, arg(args, 1));

    var exp_i32: i32 = 0;
    var exp_i64: i64 = 0;
    if (ta.kind == .i64) {
        const big = try toBigIntValue(self, self.gc_allocator, arg(args, 2));
        defer big.deinit();
        exp_i64 = try toI64Wrapped(self, big.asBigInt().value);
    } else {
        exp_i32 = try self.toInt32JS(arg(args, 2));
    }
    const timeout_ns = try coerceTimeoutNs(self, arg(args, 3));
    const cluster = try self.ensureAgentCluster();

    const res: agent_cluster.SyncWaitResult = if (ta.kind == .i64) blk: {
        const ptr = atomicPtrChecked(i64, ta, index) orelse return self.gcNewString("not-equal");
        break :blk try cluster.waitSync(i64, ptr, exp_i64, timeout_ns, self.owns_agent_cluster);
    } else blk: {
        const ptr = atomicPtrChecked(i32, ta, index) orelse return self.gcNewString("not-equal");
        break :blk try cluster.waitSync(i32, ptr, exp_i32, timeout_ns, self.owns_agent_cluster);
    };

    return switch (res) {
        .not_equal => self.gcNewString("not-equal"),
        .timed_out => self.gcNewString("timed-out"),
        .ok => self.gcNewString("ok"),
    };
}

fn atomicsWaitAsync(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    _ = this_value;
    const self = interp(ctx);
    const ta = try requireIntegerTypedArray(self, arg(args, 0), true, false);
    if (!ta.is_shared) return self.throwError(.type_error, "Atomics.waitAsync requires a shared typed array", .{});
    const index = try requireIndex(self, ta, arg(args, 1));

    var exp_i32: i32 = 0;
    var exp_i64: i64 = 0;
    if (ta.kind == .i64) {
        const big = try toBigIntValue(self, self.gc_allocator, arg(args, 2));
        defer big.deinit();
        exp_i64 = try toI64Wrapped(self, big.asBigInt().value);
    } else {
        exp_i32 = try self.toInt32JS(arg(args, 2));
    }
    const timeout_ns = try coerceTimeoutNs(self, arg(args, 3));
    const cluster = try self.ensureAgentCluster();

    const reg: agent_cluster.AsyncWaitResult = if (ta.kind == .i64) blk: {
        const ptr = atomicPtrChecked(i64, ta, index) orelse return makeWaitAsyncResult(self, false, try self.gcNewString("not-equal"));
        break :blk try cluster.registerAsyncWaiter(i64, ptr, exp_i64, timeout_ns, self.agent_id);
    } else blk: {
        const ptr = atomicPtrChecked(i32, ta, index) orelse return makeWaitAsyncResult(self, false, try self.gcNewString("not-equal"));
        break :blk try cluster.registerAsyncWaiter(i32, ptr, exp_i32, timeout_ns, self.agent_id);
    };

    return switch (reg) {
        .not_equal => makeWaitAsyncResult(self, false, try self.gcNewString("not-equal")),
        .timed_out => makeWaitAsyncResult(self, false, try self.gcNewString("timed-out")),
        .waiting => |w| blk: {
            errdefer cluster.cancelAsyncWaiter(w);
            const p = try self.gcNewPromise();
            errdefer p.deinit();
            try self.async_waiters.append(self.gc_allocator, .{
                .waiter_id = w.waiter_id,
                .promise = p.retain(),
                .waiter = w,
            });
            break :blk makeWaitAsyncResult(self, true, p);
        },
    };
}

fn atomicsNotify(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    _ = this_value;
    const self = interp(ctx);
    const ta = try requireIntegerTypedArray(self, arg(args, 0), true, false);
    const index = try requireIndex(self, ta, arg(args, 1));
    const count_arg = arg(args, 2);
    const count_limit: usize = if (count_arg.tag() == .undefined)
        std.math.maxInt(usize)
    else blk: {
        const n = try self.toNumberJS(count_arg);
        if (std.math.isNan(n) or n <= 0) break :blk 0;
        if (std.math.isPositiveInf(n) or n >= @as(f64, @floatFromInt(std.math.maxInt(usize)))) {
            break :blk std.math.maxInt(usize);
        }
        break :blk @intFromFloat(@trunc(n));
    };
    if (!ta.is_shared) return JSValue.fromNumber(0);
    const cluster = self.agent_cluster orelse return JSValue.fromNumber(0);
    const elem_size: usize = if (ta.kind == .i64) @sizeOf(i64) else @sizeOf(i32);
    if (ta.buffer.isDetached() or ta.byte_offset + (index + 1) * elem_size > ta.buffer.bytes.len) {
        return JSValue.fromNumber(0);
    }
    const addr = @intFromPtr(&ta.buffer.bytes[ta.byte_offset + index * elem_size]);
    const res = cluster.notify(addr, count_limit, self.agent_id);
    if (res.woke_same_thread_async) {
        _ = try self.flushAsyncWaiters();
    }
    return JSValue.fromNumber(@floatFromInt(res.woken));
}

pub fn install(self: *Interpreter) !void {
    _ = try installBuiltin(self, .{ .name = "Atomics", .statics = &.{
        .{ .name = "add", .value = .{ .method = .{ .call = atomicsAdd, .arity = 3 } } },
        .{ .name = "sub", .value = .{ .method = .{ .call = atomicsSub, .arity = 3 } } },
        .{ .name = "and", .value = .{ .method = .{ .call = atomicsAnd, .arity = 3 } } },
        .{ .name = "or", .value = .{ .method = .{ .call = atomicsOr, .arity = 3 } } },
        .{ .name = "xor", .value = .{ .method = .{ .call = atomicsXor, .arity = 3 } } },
        .{ .name = "exchange", .value = .{ .method = .{ .call = atomicsExchange, .arity = 3 } } },
        .{ .name = "compareExchange", .value = .{ .method = .{ .call = atomicsCompareExchange, .arity = 4 } } },
        .{ .name = "load", .value = .{ .method = .{ .call = atomicsLoad, .arity = 2 } } },
        .{ .name = "store", .value = .{ .method = .{ .call = atomicsStore, .arity = 3 } } },
        .{ .name = "isLockFree", .value = .{ .method = .{ .call = atomicsIsLockFree, .arity = 1 } } },
        .{ .name = "pause", .value = .{ .method = .{ .call = atomicsPause, .arity = 0 } } },
        .{ .name = "wait", .value = .{ .method = .{ .call = atomicsWait, .arity = 4 } } },
        .{ .name = "waitAsync", .value = .{ .method = .{ .call = atomicsWaitAsync, .arity = 4 } } },
        .{ .name = "notify", .value = .{ .method = .{ .call = atomicsNotify, .arity = 3 } } },
    } });
}
