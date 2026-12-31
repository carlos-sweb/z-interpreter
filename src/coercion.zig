const std = @import("std");
const Allocator = std.mem.Allocator;
const zvalue = @import("zvalue");
const znumber = @import("znumber");
const zbigint = @import("zbigint");
const zstring = @import("zstring");
const JSValue = zvalue.JSValue;

fn compareStringsUtf16(a: []const u8, b: []const u8) std.math.Order {
    const len_a = zstring.utf16.lengthUtf16(a);
    const len_b = zstring.utf16.lengthUtf16(b);
    if (len_a == a.len and len_b == b.len) {
        return std.mem.order(u8, a, b);
    }
    const min_len = @min(len_a, len_b);
    var i: usize = 0;
    while (i < min_len) : (i += 1) {
        const ca = zstring.utf16.codeUnitAt(a, i) catch 0;
        const cb = zstring.utf16.codeUnitAt(b, i) catch 0;
        if (ca < cb) return .lt;
        if (ca > cb) return .gt;
    }
    return std.math.order(len_a, len_b);
}

/// ECMA-262 ToBoolean. Arrays/objects/functions are truthy even when
/// empty -- the real JS quirk, not a bug.
pub fn isTruthy(v: JSValue) bool {
    return v.isTruthy();
}

fn isJsWhitespaceCp(cp: u21) bool {
    return switch (cp) {
        0x0009, 0x000A, 0x000B, 0x000C, 0x000D, 0x0020, 0x00A0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF => true,
        else => false,
    };
}

fn trimJsWhitespace(s: []const u8) []const u8 {
    var start: usize = 0;
    while (start < s.len) {
        if (s[start] < 0x80) {
            if (!isJsWhitespaceCp(s[start])) break;
            start += 1;
        } else {
            const n = std.unicode.utf8ByteSequenceLength(s[start]) catch break;
            if (start + n > s.len) break;
            const cp = std.unicode.utf8Decode(s[start .. start + n]) catch break;
            if (!isJsWhitespaceCp(cp)) break;
            start += n;
        }
    }
    var end: usize = s.len;
    while (end > start) {
        if (s[end - 1] < 0x80) {
            if (!isJsWhitespaceCp(s[end - 1])) break;
            end -= 1;
        } else {
            var k: usize = end - 1;
            while (k > start and (s[k] & 0xC0) == 0x80) k -= 1;
            const cp = std.unicode.utf8Decode(s[k..end]) catch break;
            if (!isJsWhitespaceCp(cp)) break;
            end = k;
        }
    }
    return s[start..end];
}

fn isValidStrDecimalLiteral(s: []const u8) bool {
    if (s.len == 0) return false;
    var i: usize = 0;
    if (s[i] == '+' or s[i] == '-') i += 1;
    if (i >= s.len) return false;
    if (std.mem.eql(u8, s[i..], "Infinity")) return true;
    var has_digits = false;
    while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) has_digits = true;
    if (i < s.len and s[i] == '.') {
        i += 1;
        while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) has_digits = true;
    }
    if (!has_digits) return false;
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        i += 1;
        if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
        var has_exp = false;
        while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) has_exp = true;
        if (!has_exp) return false;
    }
    return i == s.len;
}

fn parseRadixLiteral(digits: []const u8, base: u8) f64 {
    if (digits.len == 0) return std.math.nan(f64);
    var acc: f64 = 0;
    const fbase: f64 = @floatFromInt(base);
    for (digits) |c| {
        const d: u8 = switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            'A'...'F' => c - 'A' + 10,
            else => return std.math.nan(f64),
        };
        if (d >= base) return std.math.nan(f64);
        acc = acc * fbase + @as(f64, @floatFromInt(d));
    }
    return acc;
}

/// ECMA-262 ToNumber, narrowed to the primitives this phase's operators
/// need. Real ToPrimitive (valueOf/Symbol.toPrimitive) doesn't exist in
/// this ecosystem yet, so object-shaped values are `error.NotImplemented`.
pub fn toNumber(v: JSValue) !f64 {
    return switch (v.unpack()) {
        .number => |n| n,
        .boolean => |b| if (b) @as(f64, 1) else @as(f64, 0),
        .undefined => std.math.nan(f64),
        .null => 0,
        // Real ToNumber(string) requires the *whole* (trimmed) string to be
        // a valid numeric literal, else NaN -- znumber's parseFloat is more
        // permissive (stops at trailing garbage). Narrowed/simplified for
        // this phase; not spec-exact.
        //
        // One StringNumericLiteral case znumber's parseFloat gets wrong
        // for THIS caller specifically: an empty (or all-whitespace)
        // string is explicitly defined as 0 by the grammar (StrWhiteSpace
        // alone is a valid StringNumericLiteral, empty StrNumericLiteral
        // production), not NaN -- confirmed against real Node
        // (`Number("")`/`Number("   ")` === 0). `parseFloat`/
        // `Number.parseFloat` (the JS global, a DIFFERENT algorithm) is
        // NOT touched here and correctly keeps giving NaN for "" -- this
        // special case belongs only to ToNumber, not to znumber's shared
        // parser.
        .string => |box| blk: {
            const trimmed = trimJsWhitespace(box.value.slice());
            if (trimmed.len == 0) break :blk 0;
            if (std.mem.eql(u8, trimmed, "Infinity") or std.mem.eql(u8, trimmed, "+Infinity")) break :blk std.math.inf(f64);
            if (std.mem.eql(u8, trimmed, "-Infinity")) break :blk -std.math.inf(f64);
            if (trimmed.len >= 3 and (trimmed[0] == '+' or trimmed[0] == '-') and trimmed[1] == '0') {
                const p = trimmed[2];
                if (p == 'x' or p == 'X' or p == 'b' or p == 'B' or p == 'o' or p == 'O') {
                    break :blk std.math.nan(f64);
                }
            }
            if (trimmed.len >= 2 and trimmed[0] == '0') {
                if (trimmed[1] == 'x' or trimmed[1] == 'X') break :blk parseRadixLiteral(trimmed[2..], 16);
                if (trimmed[1] == 'b' or trimmed[1] == 'B') break :blk parseRadixLiteral(trimmed[2..], 2);
                if (trimmed[1] == 'o' or trimmed[1] == 'O') break :blk parseRadixLiteral(trimmed[2..], 8);
            }
            if (!isValidStrDecimalLiteral(trimmed)) break :blk std.math.nan(f64);
            break :blk std.fmt.parseFloat(f64, trimmed) catch std.math.nan(f64);
        },
        // Number(date) is its millisecond timestamp (real ToPrimitive
        // "number" hint behavior for Dates).
        .date => |box| @floatFromInt(box.value.getTime()),
        // Explicit Number(1n) is spec-legal and must work -- but this
        // function being callable does NOT mean implicit `1n + 1` is
        // safe; binaryOp/evalUnary must intercept bigint operands before
        // reaching a blind toNumber call on a mixed pair (roadmap item
        // 18, phase 4 -- not yet wired, so implicit arithmetic mixing
        // is temporarily silently permitted rather than a TypeError).
        .bigint => |box| box.value.toFloat(),
        .array, .object, .regex, .symbol, .map, .set, .@"error", .function, .promise, .proxy, .array_buffer, .data_view, .typed_array, .temporal => error.NotImplemented,
    };
}

/// ECMA-262 7.1.6 ToInt32: NaN/±0/±Inf map to +0; otherwise truncate
/// toward zero and wrap modulo 2^32 into the signed 32-bit range.
pub fn toInt32(v: JSValue) !i32 {
    return @bitCast(try toUint32(v));
}

/// ECMA-262 7.1.7 ToUint32 -- same as ToInt32 but reinterpreted unsigned.
pub fn toUint32(v: JSValue) !u32 {
    const n = try toNumber(v);
    if (std.math.isNan(n) or std.math.isInf(n) or n == 0) return 0;
    // Truncate toward zero, then wrap modulo 2^32 (float @mod's result
    // takes the divisor's sign, so it already lands in [0, 2^32)).
    const wrapped = @mod(@trunc(n), 4294967296.0);
    return @intFromFloat(wrapped);
}

/// Array.prototype.join()/toString()'s per-element stringify policy: holes
/// (undefined/null) become "" rather than the literal "undefined"/"null"
/// text general ToString produces for those same values -- a rule specific
/// to Array join, not to ToString itself. Shared by toDisplayString's own
/// `.array` case below and by `array_builtins.zig`'s arrayJoin/
/// arrayToStringMethod, all three of which used to hand-roll this same
/// loop independently (see ~/.plans/builtins-consolidation-analysis.md).
/// z-array's joinWith() takes this as its comptime stringify callback.
pub fn joinElementToString(_: void, item: JSValue, allocator: Allocator) anyerror![]u8 {
    return switch (item.tag()) {
        .undefined, .null => try allocator.dupe(u8, ""),
        else => toDisplayString(allocator, item),
    };
}

/// ECMA-262 ToString, narrowed to what template literals and `+`'s
/// string-concat branch need. Caller owns the returned slice.
pub fn toDisplayString(allocator: Allocator, v: JSValue) ![]u8 {
    return switch (v.unpack()) {
        .number => |n| try znumber.FormattingMethods.toString(n, allocator, null),
        .string => |box| try allocator.dupe(u8, box.value.slice()),
        .boolean => |b| try allocator.dupe(u8, if (b) "true" else "false"),
        .undefined => try allocator.dupe(u8, "undefined"),
        .null => try allocator.dupe(u8, "null"),
        // Array.prototype.toString's default behavior: comma-join each
        // element's own ToString (holes/null/undefined become "").
        .array => |box| try box.value.joinWith(",", allocator, {}, joinElementToString),
        // ToString(date) uses toString() ("Wed Jul 20 2026 ...") -- NOT
        // toISOString (that's console.log/inspect's job); see the .date case
        // in inspect.zig.
        .date => |box| box.value.toString(allocator) catch try allocator.dupe(u8, "Invalid Date"),
        .promise => try allocator.dupe(u8, "[object Promise]"),
        // Digits only, no trailing `n` -- that suffix is a console.log/
        // inspect-only display convention (see inspect.zig's own .bigint
        // case), not part of ToString: `${1n}` === "1", not "1n".
        .bigint => |box| try box.value.toString(allocator, 10),
        .object, .regex, .symbol, .map, .set, .@"error", .function, .proxy, .array_buffer, .data_view, .typed_array, .temporal => error.NotImplemented,
    };
}

/// ECMA-262 Strict Equality plus a narrowed Abstract Equality Comparison
/// (`==`/`!=`) -- only the primitive-coercion cases; any comparison
/// involving a non-null/undefined array/object/function/etc. against a
/// mismatched tag is `error.NotImplemented` (needs real ToPrimitive --
/// see `interpreter_support.zig`'s `looseEqualsJS`, which retries via
/// `toPrimitive` on whichever side isn't already primitive). `pub` so
/// that wrapper can call back into the primitive-only cases here once
/// both sides have been reduced to primitives.
pub fn looseEquals(allocator: Allocator, a: JSValue, b: JSValue) !bool {
    if (a.tag() == b.tag()) {
        return zvalue.equality.strictEquals(a, b);
    }
    if ((a.isUndefined() or a.isNull()) and (b.isUndefined() or b.isNull())) return true;
    if (a.isUndefined() or a.isNull() or b.isUndefined() or b.isNull()) return false;
    if (a.isSymbol() or b.isSymbol()) return false;
    if (a.isBool()) return looseEquals(allocator, JSValue.fromNumber(try toNumber(a)), b);
    if (b.isBool()) return looseEquals(allocator, a, JSValue.fromNumber(try toNumber(b)));
    if (a.isNumber() and b.isString()) return a.asNumber() == try toNumber(b);
    if (a.isString() and b.isNumber()) return (try toNumber(a)) == b.asNumber();
    // Real JS explicitly allows `==`/`!=` to mix BigInt with Number/
    // String (unlike the arithmetic operators, which throw) --
    // number mixing is narrowed to float comparison (documented
    // precision-loss narrowing, same as ToNumber(bigint) elsewhere in
    // this file); string mixing parses exact digit text (StringToBigInt
    // is integer-only, unlike the general numeric-string grammar), a
    // parse failure meaning "not equal", not an error.
    if (a.isBigInt() and b.isNumber()) return try bigintEqualsNumber(allocator, a.asBigInt().value, b.asNumber());
    if (a.isNumber() and b.isBigInt()) return try bigintEqualsNumber(allocator, b.asBigInt().value, a.asNumber());
    if (a.isBigInt() and b.isString()) return try bigintEqualsString(allocator, a.asBigInt().value, b.asString().value.slice());
    if (a.isString() and b.isBigInt()) return try bigintEqualsString(allocator, b.asBigInt().value, a.asString().value.slice());
    return error.NotImplemented;
}

fn compareBigIntAndNumber(allocator: Allocator, bi: zbigint.ZBigInt, n: f64) !?std.math.Order {
    if (std.math.isNan(n)) return null;
    if (std.math.isInf(n)) return if (n > 0) .lt else .gt;
    if (n == 0) {
        var zero = try zbigint.ZBigInt.fromInt(allocator, 0);
        defer zero.deinit();
        return bi.cmp(zero);
    }
    const bits: u64 = @bitCast(n);
    const sign = (bits >> 63) != 0;
    const exp_bits: u11 = @truncate(bits >> 52);
    const frac: u52 = @truncate(bits);
    if (exp_bits < 1023) {
        var zero = try zbigint.ZBigInt.fromInt(allocator, 0);
        defer zero.deinit();
        const ord0 = bi.cmp(zero);
        if (!sign) {
            return if (ord0 == .gt) .gt else .lt;
        } else {
            return if (ord0 == .lt) .lt else .gt;
        }
    }
    const mantissa: u64 = (@as(u64, 1) << 52) | frac;
    const unbiased_exp: usize = @intCast(exp_bits - 1023);
    if (unbiased_exp >= 52) {
        var base = try zbigint.ZBigInt.fromInt(allocator, @intCast(mantissa));
        defer base.deinit();
        var mag = try zbigint.ZBigInt.shiftLeft(allocator, base, unbiased_exp - 52);
        defer mag.deinit();
        if (sign) {
            var neg = try mag.negate();
            defer neg.deinit();
            return bi.cmp(neg);
        }
        return bi.cmp(mag);
    }
    const shift: u6 = @intCast(52 - unbiased_exp);
    const int_part: i64 = @intCast(mantissa >> shift);
    const mask: u64 = (@as(u64, 1) << shift) - 1;
    const has_frac = (mantissa & mask) != 0;
    const signed_int: i64 = if (sign) -int_part else int_part;
    var int_big = try zbigint.ZBigInt.fromInt(allocator, signed_int);
    defer int_big.deinit();
    const ord = bi.cmp(int_big);
    if (!has_frac) return ord;
    if (ord == .eq) return if (!sign) .lt else .gt;
    return ord;
}

fn bigintEqualsNumber(allocator: Allocator, bi: zbigint.ZBigInt, n: f64) !bool {
    const ord = (try compareBigIntAndNumber(allocator, bi, n)) orelse return false;
    return ord == .eq;
}

fn bigintEqualsString(allocator: Allocator, bi: zbigint.ZBigInt, s: []const u8) !bool {
    var parsed = zbigint.ZBigInt.fromEcmaString(allocator, s) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return false;
    };
    defer parsed.deinit();
    return bi.eql(parsed);
}

fn compareRelational(allocator: Allocator, left: JSValue, right: JSValue) !?std.math.Order {
    if (left.isBigInt() and right.isBigInt()) {
        return left.asBigInt().value.cmp(right.asBigInt().value);
    }
    if (left.isString() and right.isString()) {
        return compareStringsUtf16(left.asString().value.slice(), right.asString().value.slice());
    }
    if (left.isBigInt() and right.isString()) {
        var parsed = zbigint.ZBigInt.fromEcmaString(allocator, right.asString().value.slice()) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return null;
        };
        defer parsed.deinit();
        return left.asBigInt().value.cmp(parsed);
    }
    if (left.isString() and right.isBigInt()) {
        var parsed = zbigint.ZBigInt.fromEcmaString(allocator, left.asString().value.slice()) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return null;
        };
        defer parsed.deinit();
        return parsed.cmp(right.asBigInt().value);
    }
    if (left.isBigInt()) {
        return try compareBigIntAndNumber(allocator, left.asBigInt().value, try toNumber(right));
    }
    if (right.isBigInt()) {
        const ord = (try compareBigIntAndNumber(allocator, right.asBigInt().value, try toNumber(left))) orelse return null;
        return ord.invert();
    }
    const ln = try toNumber(left);
    const rn = try toNumber(right);
    if (std.math.isNan(ln) or std.math.isNan(rn)) return null;
    return std.math.order(ln, rn);
}

pub const BinaryOp = enum {
    add,
    sub,
    mul,
    div,
    mod,
    pow,
    lt,
    gt,
    le,
    ge,
    eqeqeq,
    noteqeq,
    eq,
    ne,
    bitand,
    bitor,
    bitxor,
    shl,
    shr,
    ushr,
    instanceof,
    in,
};

/// Evaluates every non-short-circuiting BinaryOp. `&&`/`||`/`??` and their
/// compound-assignment forms are short-circuiting and live in the
/// interpreter's own expression evaluator instead, since they must not
/// eagerly evaluate the right operand.
pub fn binaryOp(allocator: Allocator, op: BinaryOp, left: JSValue, right: JSValue) !JSValue {
    return switch (op) {
        // String-concat is always intercepted by the interpreter's own
        // `stringConcat` BEFORE reaching here (needs `gcNewString` for
        // GC tracking, which this module deliberately doesn't have --
        // same reasoning as instanceof/in below) -- only the plain
        // numeric case ever actually runs this branch.
        .add => JSValue.fromNumber((try toNumber(left)) + (try toNumber(right))),
        .sub => JSValue.fromNumber((try toNumber(left)) - (try toNumber(right))),
        .mul => JSValue.fromNumber((try toNumber(left)) * (try toNumber(right))),
        .div => JSValue.fromNumber((try toNumber(left)) / (try toNumber(right))),
        // ECMA-262 `%` is a truncated-division remainder (result takes
        // the DIVIDEND's sign, e.g. -1 % 2 === -1) -- `@rem`, not `@mod`
        // (Zig's `@mod` is floored, taking the DIVISOR's sign instead,
        // e.g. would give -1 % 2 === 1). Confirmed against real Node.
        .mod => JSValue.fromNumber(@rem(try toNumber(left), try toNumber(right))),
        .pow => blk: {
            const base = try toNumber(left);
            const exp = try toNumber(right);
            if (std.math.isInf(exp) and @abs(base) == 1.0) break :blk JSValue.fromNumber(std.math.nan(f64));
            break :blk JSValue.fromNumber(std.math.pow(f64, base, exp));
        },
        .lt => JSValue.fromBool(if (try compareRelational(allocator, left, right)) |ord| ord == .lt else false),
        .gt => JSValue.fromBool(if (try compareRelational(allocator, left, right)) |ord| ord == .gt else false),
        .le => JSValue.fromBool(if (try compareRelational(allocator, left, right)) |ord| ord != .gt else false),
        .ge => JSValue.fromBool(if (try compareRelational(allocator, left, right)) |ord| ord != .lt else false),
        .eqeqeq => JSValue.fromBool(zvalue.equality.strictEquals(left, right)),
        .noteqeq => JSValue.fromBool(!zvalue.equality.strictEquals(left, right)),
        .eq => JSValue.fromBool(try looseEquals(allocator, left, right)),
        .ne => JSValue.fromBool(!try looseEquals(allocator, left, right)),
        .bitand => JSValue.fromNumber(@floatFromInt((try toInt32(left)) & (try toInt32(right)))),
        .bitor => JSValue.fromNumber(@floatFromInt((try toInt32(left)) | (try toInt32(right)))),
        .bitxor => JSValue.fromNumber(@floatFromInt((try toInt32(left)) ^ (try toInt32(right)))),
        // Shift counts are ToUint32(rhs) mod 32 per spec -- @truncate to u5
        // IS that mod. Left shifts run on the u32 bit pattern (Zig's `<<`
        // on a signed operand would be checked arithmetic, but JS wants
        // plain bit movement with silent wrap); `>>` on i32 is Zig's
        // arithmetic shift, exactly JS's `>>`.
        .shl => blk: {
            const l: u32 = @bitCast(try toInt32(left));
            const shift: u5 = @truncate(try toUint32(right));
            break :blk JSValue.fromNumber(@floatFromInt(@as(i32, @bitCast(l << shift))));
        },
        .shr => blk: {
            const l = try toInt32(left);
            const shift: u5 = @truncate(try toUint32(right));
            break :blk JSValue.fromNumber(@floatFromInt(l >> shift));
        },
        .ushr => blk: {
            const l = try toUint32(left);
            const shift: u5 = @truncate(try toUint32(right));
            break :blk JSValue.fromNumber(@floatFromInt(l >> shift));
        },
        // Always intercepted by the interpreter's own .binary arm (they
        // need the throw machinery and the prototype chain, which this
        // module doesn't have) -- never delegated here.
        .instanceof, .in => unreachable,
    };
}
