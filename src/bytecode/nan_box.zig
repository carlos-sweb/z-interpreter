const std = @import("std");
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;

pub const BoxError = error{
    OutOfMemory,
    UnsupportedValue,
};

pub const NaNBoxedValue = struct {
    bits: u64,

    pub const BASE_BOX: u64 = 0xFFF8_0000_0000_0000;
    pub const CANONICAL_NAN: u64 = 0x7FF8_0000_0000_0001;
    pub const PTR_MASK: u64 = 0x0000_7FFF_FFFF_FFFF;
    pub const TAG_MASK: u64 = 0xFFFF_8000_0000_0000;

    // Primitives encoded in the low payload bits of BASE_BOX
    pub const TAG_UNDEFINED: u64 = BASE_BOX | 1;
    pub const TAG_NULL: u64 = BASE_BOX | 2;
    pub const TAG_FALSE: u64 = BASE_BOX | 3;
    pub const TAG_TRUE: u64 = BASE_BOX | 4;

    // Heap variants (tags 5..7 map to distinct upper-16-bit headers)
    pub const TAG_STRING: u64 = BASE_BOX | (5 << 48); // 0xFFFD_0000_0000_0000
    pub const TAG_ARRAY: u64 = BASE_BOX | (6 << 48); // 0xFFFE_0000_0000_0000
    pub const TAG_OBJECT: u64 = BASE_BOX | (7 << 48); // 0xFFFF_0000_0000_0000

    // Additional heap tags (note: tags >= 8 wrap modulo 8 in bits 48..50)
    pub const TAG_FUNCTION: u64 = BASE_BOX | (8 << 48); // 0xFFF8_0000_0000_0000
    pub const TAG_BIGINT: u64 = BASE_BOX | (9 << 48); // 0xFFF9_0000_0000_0000
    pub const TAG_SYMBOL: u64 = BASE_BOX | (10 << 48); // 0xFFFA_0000_0000_0000
    pub const TAG_REGEX: u64 = BASE_BOX | (11 << 48); // 0xFFFB_0000_0000_0000
    pub const TAG_MAP: u64 = BASE_BOX | (12 << 48); // 0xFFFC_0000_0000_0000

    // TAG_OTHER: base prefix uses slot 14 (modulo 8 = 6) with bit 47 set to disambiguate from TAG_ARRAY (slot 6).
    pub const TAG_OTHER: u64 = (BASE_BOX | (14 << 48)) | (@as(u64, 1) << 47); // 0xFFFE_8000_0000_0000

    pub fn isBoxed(bits: u64) bool {
        return (bits & 0xFFF8_0000_0000_0000) == 0xFFF8_0000_0000_0000 and (bits & 0x0007_FFFF_FFFF_FFFF) != 0;
    }

    pub fn isNumber(self: NaNBoxedValue) bool {
        return !isBoxed(self.bits) or self.bits == CANONICAL_NAN;
    }

    pub fn asNumber(self: NaNBoxedValue) f64 {
        if (self.bits == CANONICAL_NAN) return std.math.nan(f64);
        return @bitCast(self.bits);
    }

    pub fn fromJSValue(v: JSValue, allocator: ?std.mem.Allocator) BoxError!NaNBoxedValue {
        switch (v.unpack()) {
            .number => |n| {
                if (std.math.isNan(n)) {
                    return .{ .bits = CANONICAL_NAN };
                }
                return .{ .bits = @bitCast(n) };
            },
            .boolean => |b| return .{ .bits = if (b) TAG_TRUE else TAG_FALSE },
            .undefined => return .{ .bits = TAG_UNDEFINED },
            .null => return .{ .bits = TAG_NULL },
            .string => |box| return fromHeapPtr(TAG_STRING, box),
            .array => |box| return fromHeapPtr(TAG_ARRAY, box),
            .object => |box| return fromHeapPtr(TAG_OBJECT, box),
            .function => |box| return fromHeapPtr(TAG_FUNCTION, box),
            .bigint => |box| return fromHeapPtr(TAG_BIGINT, box),
            .symbol => |box| return fromHeapPtr(TAG_SYMBOL, box),
            .regex => |box| return fromHeapPtr(TAG_REGEX, box),
            .map => |box| return fromHeapPtr(TAG_MAP, box),
            .set,
            .@"error",
            .date,
            .promise,
            .proxy,
            .array_buffer,
            .data_view,
            .typed_array,
            .temporal,
            => {
                const alloc = allocator orelse return error.UnsupportedValue;
                const box = try zvalue.Rc(JSValue).create(alloc, v.retain());
                return fromHeapPtr(TAG_OTHER, box);
            },
        }
    }

    fn fromHeapPtr(tag_prefix: u64, ptr: anytype) NaNBoxedValue {
        const raw = @intFromPtr(ptr);
        std.debug.assert(raw <= PTR_MASK);
        return .{ .bits = tag_prefix | (raw & PTR_MASK) };
    }

    pub fn toJSValue(self: NaNBoxedValue) JSValue {
        const v = self.toJSValueNoRetain();
        return v.retain();
    }

    pub fn toJSValueNoRetain(self: NaNBoxedValue) JSValue {
        if (!isBoxed(self.bits)) {
            return JSValue.fromNumber(@bitCast(self.bits));
        }
        if (self.bits == CANONICAL_NAN) {
            return JSValue.fromNumber(std.math.nan(f64));
        }
        const tag = self.bits & TAG_MASK;
        const raw_ptr = self.bits & PTR_MASK;

        if (tag == BASE_BOX) {
            switch (raw_ptr) {
                1 => return JSValue.UNDEFINED,
                2 => return JSValue.NULL,
                3 => return JSValue.fromBool(false),
                4 => return JSValue.fromBool(true),
                else => return JSValue.pack(.{ .function = @ptrFromInt(raw_ptr) }),
            }
        }

        return switch (tag) {
            TAG_STRING => JSValue.pack(.{ .string = @ptrFromInt(raw_ptr) }),
            TAG_ARRAY => JSValue.pack(.{ .array = @ptrFromInt(raw_ptr) }),
            TAG_OBJECT => JSValue.pack(.{ .object = @ptrFromInt(raw_ptr) }),
            TAG_BIGINT => JSValue.pack(.{ .bigint = @ptrFromInt(raw_ptr) }),
            TAG_SYMBOL => JSValue.pack(.{ .symbol = @ptrFromInt(raw_ptr) }),
            TAG_REGEX => JSValue.pack(.{ .regex = @ptrFromInt(raw_ptr) }),
            TAG_MAP => JSValue.pack(.{ .map = @ptrFromInt(raw_ptr) }),
            TAG_OTHER => {
                const box: *zvalue.Rc(JSValue) = @ptrFromInt(raw_ptr);
                return box.value;
            },
            else => JSValue.UNDEFINED,
        };
    }

    pub fn retain(self: NaNBoxedValue) void {
        if (!isBoxed(self.bits)) return;
        const tag = self.bits & TAG_MASK;
        const raw_ptr = self.bits & PTR_MASK;
        if (tag == BASE_BOX and raw_ptr <= 4) return;
        if (tag == TAG_OTHER) {
            const box: *zvalue.Rc(JSValue) = @ptrFromInt(raw_ptr);
            _ = box.retain();
            return;
        }
        _ = self.toJSValueNoRetain().retain();
    }

    pub fn deinit(self: NaNBoxedValue) void {
        if (!isBoxed(self.bits)) return;
        const tag = self.bits & TAG_MASK;
        const raw_ptr = self.bits & PTR_MASK;
        if (tag == BASE_BOX and raw_ptr <= 4) return;
        if (tag == TAG_OTHER) {
            const box: *zvalue.Rc(JSValue) = @ptrFromInt(raw_ptr);
            if (box.decref()) {
                box.value.deinit();
                box.destroy();
            }
            return;
        }
        self.toJSValueNoRetain().deinit();
    }
};

test "NaNBoxedValue layout and size" {
    const testing = std.testing;
    try testing.expectEqual(@as(usize, 8), @sizeOf(NaNBoxedValue));
    try testing.expectEqual(@as(usize, 8), @alignOf(NaNBoxedValue));
}

test "NaNBoxedValue roundtrip and helpers" {
    const testing = std.testing;
    // 5. Roundtrip .number = 42.5
    {
        const v = JSValue.fromNumber(42.5);
        const nb = try NaNBoxedValue.fromJSValue(v, null);
        try testing.expect(nb.isNumber());
        try testing.expectEqual(@as(f64, 42.5), nb.asNumber());
        const back = nb.toJSValue();
        try testing.expect(back.isNumber());
        try testing.expectEqual(@as(f64, 42.5), back.asNumber());
    }

    // .number = nan (positive)
    {
        const v = JSValue.fromNumber(std.math.nan(f64));
        const nb = try NaNBoxedValue.fromJSValue(v, null);
        try testing.expect(nb.isNumber());
        try testing.expect(std.math.isNan(nb.asNumber()));
        try testing.expectEqual(NaNBoxedValue.CANONICAL_NAN, nb.bits);
        const back = nb.toJSValue();
        try testing.expect(back.isNumber());
        try testing.expect(std.math.isNan(back.asNumber()));
    }

    // .number = -nan (canonicalized to positive)
    {
        const neg_nan: f64 = @bitCast(@as(u64, 0xFFF8_0000_0000_0000));
        const v = JSValue.fromNumber(neg_nan);
        const nb = try NaNBoxedValue.fromJSValue(v, null);
        try testing.expect(nb.isNumber());
        try testing.expect(std.math.isNan(nb.asNumber()));
        try testing.expectEqual(NaNBoxedValue.CANONICAL_NAN, nb.bits);
        const back = nb.toJSValue();
        try testing.expect(back.isNumber());
        try testing.expect(std.math.isNan(back.asNumber()));
    }

    // .boolean = true / false
    {
        const v_true = JSValue.fromBool(true);
        const nb_true = try NaNBoxedValue.fromJSValue(v_true, null);
        try testing.expect(!nb_true.isNumber());
        const back_true = nb_true.toJSValue();
        try testing.expect(back_true.isBool() and back_true.asBool() == true);

        const v_false = JSValue.fromBool(false);
        const nb_false = try NaNBoxedValue.fromJSValue(v_false, null);
        try testing.expect(!nb_false.isNumber());
        const back_false = nb_false.toJSValue();
        try testing.expect(back_false.isBool() and back_false.asBool() == false);
    }

    // .null, .undefined
    {
        const v_null = JSValue.NULL;
        const nb_null = try NaNBoxedValue.fromJSValue(v_null, null);
        try testing.expect(!nb_null.isNumber());
        const back_null = nb_null.toJSValue();
        try testing.expect(back_null.isNull());

        const v_undef = JSValue.UNDEFINED;
        const nb_undef = try NaNBoxedValue.fromJSValue(v_undef, null);
        try testing.expect(!nb_undef.isNumber());
        const back_undef = nb_undef.toJSValue();
        try testing.expect(back_undef.isUndefined());
    }

    // .string = "hello" (pointer equality)
    {
        const str = try JSValue.newString(testing.allocator, "hello");
        defer str.deinit();
        const nb = try NaNBoxedValue.fromJSValue(str, null);
        try testing.expect(!nb.isNumber());
        const back = nb.toJSValueNoRetain();
        try testing.expect(back.isString());
        try testing.expectEqual(str.asString(), back.asString());
    }

    // .array = [...] (pointer equality)
    {
        const arr = try JSValue.newArray(testing.allocator);
        defer arr.deinit();
        const nb = try NaNBoxedValue.fromJSValue(arr, null);
        try testing.expect(!nb.isNumber());
        const back = nb.toJSValueNoRetain();
        try testing.expect(back.isArray());
        try testing.expectEqual(arr.asArray(), back.asArray());
    }

    // .object = {...} (pointer equality)
    {
        const obj = try JSValue.newObject(testing.allocator);
        defer obj.deinit();
        const nb = try NaNBoxedValue.fromJSValue(obj, null);
        try testing.expect(!nb.isNumber());
        const back = nb.toJSValueNoRetain();
        try testing.expect(back.isObject());
        try testing.expectEqual(obj.asObject(), back.asObject());
    }

    // TAG_OTHER variants roundtrip
    // 1. set
    {
        const val = try JSValue.newSet(testing.allocator);
        defer val.deinit();
        const nb = try NaNBoxedValue.fromJSValue(val, testing.allocator);
        defer nb.deinit();
        try testing.expect(!nb.isNumber());
        const back = nb.toJSValueNoRetain();
        try testing.expect(back.isSet());
        try testing.expectEqual(val.asSet(), back.asSet());

        // toJSValue() creates an owned JSValue reference
        const owned_back = nb.toJSValue();
        defer owned_back.deinit();
        try testing.expect(owned_back.isSet());
        try testing.expectEqual(val.asSet(), owned_back.asSet());
    }

    // 2. @"error"
    {
        const val = try JSValue.newError(testing.allocator, .type_error, "test error");
        defer val.deinit();
        const nb = try NaNBoxedValue.fromJSValue(val, testing.allocator);
        defer nb.deinit();
        try testing.expect(!nb.isNumber());
        const back = nb.toJSValueNoRetain();
        try testing.expect(back.isError());
        try testing.expectEqual(val.asError(), back.asError());
    }

    // 3. date
    {
        const val = try JSValue.newDate(testing.allocator, 1700000000000);
        defer val.deinit();
        const nb = try NaNBoxedValue.fromJSValue(val, testing.allocator);
        defer nb.deinit();
        try testing.expect(!nb.isNumber());
        const back = nb.toJSValueNoRetain();
        try testing.expect(back.isDate());
        try testing.expectEqual(val.asDate(), back.asDate());
    }

    // 4. promise
    {
        const val = try JSValue.newPromise(testing.allocator);
        defer val.deinit();
        const nb = try NaNBoxedValue.fromJSValue(val, testing.allocator);
        defer nb.deinit();
        try testing.expect(!nb.isNumber());
        const back = nb.toJSValueNoRetain();
        try testing.expect(back.isPromise());
        try testing.expectEqual(val.asPromise(), back.asPromise());
    }

    // 5. proxy
    {
        const target = try JSValue.newObject(testing.allocator);
        const handler = try JSValue.newObject(testing.allocator);
        const val = try JSValue.newProxy(testing.allocator, target, handler);
        defer val.deinit();
        const nb = try NaNBoxedValue.fromJSValue(val, testing.allocator);
        defer nb.deinit();
        try testing.expect(!nb.isNumber());
        const back = nb.toJSValueNoRetain();
        try testing.expect(back.isProxy());
        try testing.expectEqual(val.asProxy(), back.asProxy());
    }

    // 6. array_buffer
    {
        const val = try JSValue.newArrayBuffer(testing.allocator, 32);
        defer val.deinit();
        const nb = try NaNBoxedValue.fromJSValue(val, testing.allocator);
        defer nb.deinit();
        try testing.expect(!nb.isNumber());
        const back = nb.toJSValueNoRetain();
        try testing.expect(back.isArrayBuffer());
        try testing.expectEqual(val.asArrayBuffer(), back.asArrayBuffer());
    }

    // 7. data_view
    {
        const buf = try JSValue.newArrayBuffer(testing.allocator, 32);
        const val = try JSValue.newDataView(testing.allocator, buf, 0, null);
        defer val.deinit();
        const nb = try NaNBoxedValue.fromJSValue(val, testing.allocator);
        defer nb.deinit();
        try testing.expect(!nb.isNumber());
        const back = nb.toJSValueNoRetain();
        try testing.expect(back.isDataView());
        try testing.expectEqual(val.asDataView(), back.asDataView());
    }

    // 8. typed_array
    {
        const buf = try JSValue.newArrayBuffer(testing.allocator, 32);
        const val = try JSValue.newTypedArray(testing.allocator, buf, 0, null, .u8);
        defer val.deinit();
        const nb = try NaNBoxedValue.fromJSValue(val, testing.allocator);
        defer nb.deinit();
        try testing.expect(!nb.isNumber());
        const back = nb.toJSValueNoRetain();
        try testing.expect(back.isTypedArray());
        try testing.expectEqual(val.asTypedArray(), back.asTypedArray());
    }

    // TAG_OTHER requires allocator: error.UnsupportedValue when null
    {
        const val = try JSValue.newSet(testing.allocator);
        defer val.deinit();
        try testing.expectError(error.UnsupportedValue, NaNBoxedValue.fromJSValue(val, null));
    }
}
