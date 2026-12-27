//! Standalone NaN-boxing value ABI shared by all modular `.o` units and plugins.
//!
//! ZERO imports of `zvalue` or any other `abi_*` module.
//! All constants match `zvalue.JSValue` (v0.1.16) bit-for-bit.
const std = @import("std");

/// Raw 64-bit NaN-boxed ECMAScript value representation.
pub const JsBits = u64;

/// Canonical quiet NaN bit pattern.
pub const CANONICAL_NAN: JsBits = 0x7FF8_0000_0000_0000;
/// Primitive tag base (undefined / null / boolean).
pub const BASE_TAG: JsBits = 0xFFF9_0000_0000_0000;
/// Heap pointer tag base.
pub const HEAP_BASE: JsBits = 0xFFF9_8000_0000_0000;
/// 47-bit pointer payload mask.
pub const PTR_MASK: JsBits = 0x0000_7FFF_FFFF_FFFF;
/// 8-byte aligned 47-bit pointer payload mask.
pub const ALIGNED_PTR_MASK: JsBits = 0x0000_7FFF_FFFF_FFF8;
/// Top 17-bit header mask.
pub const HEADER_MASK: JsBits = 0xFFFF_8000_0000_0000;
/// Mask for extended sub-tagged heap types (tag4 == 15 + low 3 bits).
pub const TAG15_MASK: JsBits = HEADER_MASK | 7;
/// Shifted header base (`0xFFF8_0000_0000_0000 >> 47`).
pub const BASE_HEADER17: u17 = @intCast(0xFFF8_0000_0000_0000 >> 47);

pub const TAG_UNDEFINED: JsBits = BASE_TAG | 0;
pub const TAG_NULL: JsBits = BASE_TAG | 1;
pub const TAG_BOOLEAN_BASE: JsBits = BASE_TAG | 2;
pub const TAG_FALSE: JsBits = TAG_BOOLEAN_BASE;
pub const TAG_TRUE: JsBits = TAG_BOOLEAN_BASE | 1;

pub const UNDEFINED: JsBits = TAG_UNDEFINED;
pub const NULL: JsBits = TAG_NULL;
pub const FALSE: JsBits = TAG_FALSE;
pub const TRUE: JsBits = TAG_TRUE;

pub const Tag = enum(u5) {
    number = 0,
    undefined = 1,
    null = 2,
    boolean = 3,
    string = 4,
    array = 5,
    object = 6,
    regex = 7,
    symbol = 8,
    map = 9,
    set = 10,
    @"error" = 11,
    function = 12,
    date = 13,
    promise = 14,
    bigint = 15,
    proxy = 16,
    array_buffer = 17,
    data_view = 18,
    typed_array = 19,
    temporal = 20,
};

pub inline fn makeHeader4(comptime tag4: u4) u64 {
    return 0xFFF8_0000_0000_0000 | (@as(u64, tag4) << 47);
}

pub inline fn header17(comptime tag4: u4) u17 {
    return BASE_HEADER17 | @as(u17, tag4);
}

pub const HEADER_OBJECT: u64 = makeHeader4(3);
pub const HEADER_ARRAY: u64 = makeHeader4(4);
pub const HEADER_STRING: u64 = makeHeader4(5);
pub const HEADER_FUNCTION: u64 = makeHeader4(6);
pub const HEADER_SYMBOL: u64 = makeHeader4(7);
pub const HEADER_BIGINT: u64 = makeHeader4(8);
pub const HEADER_REGEX: u64 = makeHeader4(9);
pub const HEADER_MAP: u64 = makeHeader4(10);
pub const HEADER_SET: u64 = makeHeader4(11);
pub const HEADER_DATE: u64 = makeHeader4(12);
pub const HEADER_ERROR: u64 = makeHeader4(13);
pub const HEADER_PROMISE: u64 = makeHeader4(14);
pub const HEADER_TYPED_ARRAY: u64 = makeHeader4(15) | 0;
pub const HEADER_ARRAY_BUFFER: u64 = makeHeader4(15) | 1;
pub const HEADER_PROXY: u64 = makeHeader4(15) | 2;
pub const HEADER_DATA_VIEW: u64 = makeHeader4(15) | 3;
pub const HEADER_TEMPORAL: u64 = makeHeader4(15) | 4;

pub inline fn isNumber(bits: JsBits) bool {
    return bits < BASE_TAG;
}

pub inline fn isUndefined(bits: JsBits) bool {
    return bits == TAG_UNDEFINED;
}

pub inline fn isNull(bits: JsBits) bool {
    return bits == TAG_NULL;
}

pub inline fn isNullish(bits: JsBits) bool {
    return bits == TAG_UNDEFINED or bits == TAG_NULL;
}

pub inline fn isBool(bits: JsBits) bool {
    return (bits & ~@as(u64, 1)) == TAG_BOOLEAN_BASE;
}

pub inline fn isHeap(bits: JsBits) bool {
    return bits >= HEAP_BASE;
}

pub inline fn fromBool(value: bool) JsBits {
    return if (value) TAG_TRUE else TAG_FALSE;
}

pub inline fn fromNumber(value: f64) JsBits {
    const b: u64 = @bitCast(value);
    return if (b >= BASE_TAG) CANONICAL_NAN else b;
}

pub inline fn fromNumberFast(value: f64) JsBits {
    return @bitCast(value);
}

pub inline fn asNumber(bits: JsBits) f64 {
    return @bitCast(bits);
}

pub inline fn asBool(bits: JsBits) bool {
    return (bits & 1) != 0;
}

pub inline fn heapPtr(bits: JsBits) ?*anyopaque {
    if (!isHeap(bits)) return null;
    const raw = bits & ALIGNED_PTR_MASK;
    if (raw == 0) return null;
    return @ptrFromInt(raw);
}

pub inline fn tagOf(bits: JsBits) Tag {
    if (isNumber(bits)) return .number;
    if (bits < HEAP_BASE) {
        return switch (bits) {
            TAG_UNDEFINED => .undefined,
            TAG_NULL => .null,
            TAG_FALSE, TAG_TRUE => .boolean,
            else => .number,
        };
    }
    const h = bits & HEADER_MASK;
    return switch (h) {
        HEADER_OBJECT => .object,
        HEADER_ARRAY => .array,
        HEADER_STRING => .string,
        HEADER_FUNCTION => .function,
        HEADER_SYMBOL => .symbol,
        HEADER_BIGINT => .bigint,
        HEADER_REGEX => .regex,
        HEADER_MAP => .map,
        HEADER_SET => .set,
        HEADER_DATE => .date,
        HEADER_ERROR => .@"error",
        HEADER_PROMISE => .promise,
        else => switch (bits & TAG15_MASK) {
            HEADER_TYPED_ARRAY => .typed_array,
            HEADER_ARRAY_BUFFER => .array_buffer,
            HEADER_PROXY => .proxy,
            HEADER_DATA_VIEW => .data_view,
            HEADER_TEMPORAL => .temporal,
            else => .undefined,
        },
    };
}

/// C-ABI allocator vtable mirroring `std.mem.Allocator.VTable` size and alignment
/// requirements so `std.testing.allocator` / `smp_allocator` can cross `.o` boundaries.
pub const ZIntAlloc = extern struct {
    ctx: ?*anyopaque,
    alloc: *const fn (ctx: ?*anyopaque, len: usize, log2_align: u8) callconv(.c) ?[*]u8,
    free: *const fn (ctx: ?*anyopaque, ptr: [*]u8, len: usize, log2_align: u8) callconv(.c) void,
};

comptime {
    std.debug.assert(@sizeOf(JsBits) == 8);
    std.debug.assert(BASE_HEADER17 == 0x1FFF0);
    std.debug.assert(HEADER_MASK == 0xFFFF_8000_0000_0000);
    std.debug.assert(TAG15_MASK == (HEADER_MASK | 7));
    std.debug.assert(TAG_UNDEFINED == 0xFFF9_0000_0000_0000);
    std.debug.assert(TAG_NULL == 0xFFF9_0000_0000_0001);
    std.debug.assert(TAG_FALSE == 0xFFF9_0000_0000_0002);
    std.debug.assert(TAG_TRUE == 0xFFF9_0000_0000_0003);
    std.debug.assert(isUndefined(UNDEFINED));
    std.debug.assert(isNull(NULL));
    std.debug.assert(isBool(TRUE) and isBool(FALSE));
    std.debug.assert(!isHeap(UNDEFINED) and !isHeap(CANONICAL_NAN));
    std.debug.assert(@sizeOf(ZIntAlloc) == 3 * @sizeOf(usize));
}
