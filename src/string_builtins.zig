//! `String.prototype` (basic + extended coverage + RegExp-pattern
//! methods: match/matchAll/search/replace/replaceAll) and the `String`
//! constructor + statics (fromCharCode/fromCodePoint). `argString` is
//! `pub` here -- `globalParseInt`/`globalParseFloat` (still in
//! builtins.zig, "Loose globals", not yet its own domain) reach it via
//! `builtins.argString`. `stringFromCodePoint` physically lived inside
//! the old "String.prototype (extended coverage)" section in
//! builtins.zig (should have been next to stringFromCharCode, a
//! static) -- same recurring interleaving shape found in earlier
//! batches (globalBoolean/globalNumber), fixed here by grouping it with
//! the other static instead of transcribing the misplacement forward.
//! z-interpreter-refactor.md, Step 5 Phase A batch 6.

const std = @import("std");
const Allocator = std.mem.Allocator;
const znumber = @import("znumber");
const zstring = @import("zstring");
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;

const interpreter_mod = @import("interpreter.zig");
const Interpreter = interpreter_mod.Interpreter;
const native_helpers = @import("native_helpers.zig");
const builtin_helpers = @import("builtin_helpers.zig");
const coercion = @import("coercion.zig");
const regex_builtins = @import("regex_builtins.zig");
const regex_protocol = @import("regex_protocol.zig");

pub const NativeFn = native_helpers.NativeFn;
const MethodSpec = native_helpers.MethodSpec;
const interp = native_helpers.interp;
const arg = native_helpers.arg;
const native = native_helpers.native;
const installBuiltin = builtin_helpers.installBuiltin;
const toIntSat = builtin_helpers.toIntSat;
const toLength = builtin_helpers.toLength;
const isObjectLike = builtin_helpers.isObjectLike;
const makeArrayIterator = builtin_helpers.makeArrayIterator;

pub const string_methods = std.StaticStringMap(MethodSpec).initComptime(.{
    .{ "toUpperCase", MethodSpec{ .call = stringToUpperCase, .arity = 0 } },
    .{ "toLowerCase", MethodSpec{ .call = stringToLowerCase, .arity = 0 } },
    .{ "toLocaleUpperCase", MethodSpec{ .call = stringToLocaleUpperCase, .arity = 0 } },
    .{ "toLocaleLowerCase", MethodSpec{ .call = stringToLocaleLowerCase, .arity = 0 } },
    .{ "charAt", MethodSpec{ .call = stringCharAt, .arity = 1 } },
    .{ "indexOf", MethodSpec{ .call = stringIndexOf, .arity = 1 } },
    .{ "includes", MethodSpec{ .call = stringIncludes, .arity = 1 } },
    .{ "startsWith", MethodSpec{ .call = stringStartsWith, .arity = 1 } },
    .{ "endsWith", MethodSpec{ .call = stringEndsWith, .arity = 1 } },
    .{ "slice", MethodSpec{ .call = stringSlice, .arity = 2 } },
    .{ "repeat", MethodSpec{ .call = stringRepeat, .arity = 1 } },
    .{ "split", MethodSpec{ .call = regex_protocol.stringSplit, .arity = 2 } },
    .{ "trim", MethodSpec{ .call = stringTrim, .arity = 0 } },
    .{ "trimStart", MethodSpec{ .call = stringTrimStart, .arity = 0 } },
    .{ "trimEnd", MethodSpec{ .call = stringTrimEnd, .arity = 0 } },
    .{ "charCodeAt", MethodSpec{ .call = stringCharCodeAt, .arity = 1 } },
    .{ "codePointAt", MethodSpec{ .call = stringCodePointAt, .arity = 1 } },
    .{ "at", MethodSpec{ .call = stringAt, .arity = 1 } },
    .{ "padStart", MethodSpec{ .call = stringPadStart, .arity = 1 } },
    .{ "padEnd", MethodSpec{ .call = stringPadEnd, .arity = 1 } },
    .{ "substring", MethodSpec{ .call = stringSubstring, .arity = 2 } },
    .{ "substr", MethodSpec{ .call = stringSubstr, .arity = 2 } },
    .{ "lastIndexOf", MethodSpec{ .call = stringLastIndexOf, .arity = 1 } },
    .{ "concat", MethodSpec{ .call = stringConcat, .arity = 1 } },
    .{ "replace", MethodSpec{ .call = regex_protocol.stringReplace, .arity = 2 } },
    .{ "replaceAll", MethodSpec{ .call = regex_protocol.stringReplaceAll, .arity = 2 } },
    .{ "match", MethodSpec{ .call = regex_protocol.stringMatch, .arity = 1 } },
    .{ "matchAll", MethodSpec{ .call = regex_protocol.stringMatchAll, .arity = 1 } },
    .{ "search", MethodSpec{ .call = regex_protocol.stringSearch, .arity = 1 } },
    .{ "localeCompare", MethodSpec{ .call = stringLocaleCompare, .arity = 1 } },
    .{ "isWellFormed", MethodSpec{ .call = stringIsWellFormed, .arity = 0 } },
    .{ "toWellFormed", MethodSpec{ .call = stringToWellFormed, .arity = 0 } },
    .{ "normalize", MethodSpec{ .call = stringNormalize, .arity = 0 } },
    .{ "toString", MethodSpec{ .call = stringToStringMethod, .arity = 0 } },
    .{ "valueOf", MethodSpec{ .call = stringToStringMethod, .arity = 0 } },
});

// ===== String.prototype (direct reuse of z-string's standalone method
// modules, all operating on ([]const u8, allocator)) =====

/// Real spec: String.prototype methods are generic -- RequireObjectCoercible
/// (throw only for null/undefined) then ToString(this), NOT "this must
/// already be a string" (confirmed against real Node:
/// `String.prototype.charAt.call(new Object(42), 0)` works, giving "4").
/// Always returns a fresh, caller-owned copy (even for the already-a-
/// string fast path) so every call site has one uniform cleanup
/// contract regardless of which path produced it.
fn requireString(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, method: []const u8) anyerror![]const u8 {
    if (this_value.tag() == .undefined or this_value.tag() == .null) {
        return interp(ctx).throwError(.type_error, "String.prototype.{s} called on null or undefined", .{method});
    }
    const self = interp(ctx);
    const v = self.unboxPrimitiveWrapper(this_value) orelse this_value;
    if (v.tag() == .string) return allocator.dupe(u8, v.asString().value.data);
    // toDisplayStringJS (not the pure coercion.toDisplayString): a
    // plain object with a real .toString()/.valueOf()/@@toPrimitive
    // needs the interpreter to actually call it (real ToPrimitive),
    // which the allocation-only coercion.zig helper can't do on its
    // own -- confirmed String({toString(){...}}) already goes through
    // this same wrapper elsewhere, so reusing it here rather than the
    // narrower coercion.toDisplayString picks up that case too.
    return self.toDisplayStringJS(allocator, v);
}

pub fn argString(self: *Interpreter, allocator: Allocator, args: []const JSValue, i: usize) ![]u8 {
    return self.toDisplayStringJS(allocator, arg(args, i));
}

fn stringToUpperCase(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = args;
    if (this_value.isString()) {
        const raw = this_value.asString().value.data;
        if (raw.len <= 64) {
            var sbuf: [64]u8 = undefined;
            var all_ascii = true;
            for (raw, 0..) |c, idx| {
                if (c >= 0x80) {
                    all_ascii = false;
                    break;
                }
                sbuf[idx] = std.ascii.toUpper(c);
            }
            if (all_ascii) return interp(ctx).gcNewString(sbuf[0..raw.len]);
        }
    }
    const data = try requireString(ctx, allocator, this_value, "toUpperCase");
    defer allocator.free(data);
    const out = try zstring.case.toUpperCase(allocator, data);
    defer allocator.free(out);
    return interp(ctx).gcNewString(out);
}

fn stringToLowerCase(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = args;
    if (this_value.isString()) {
        const raw = this_value.asString().value.data;
        if (raw.len <= 64) {
            var sbuf: [64]u8 = undefined;
            var all_ascii = true;
            for (raw, 0..) |c, idx| {
                if (c >= 0x80) {
                    all_ascii = false;
                    break;
                }
                sbuf[idx] = std.ascii.toLower(c);
            }
            if (all_ascii) return interp(ctx).gcNewString(sbuf[0..raw.len]);
        }
    }
    const data = try requireString(ctx, allocator, this_value, "toLowerCase");
    defer allocator.free(data);
    const out = try zstring.case.toLowerCase(allocator, data);
    defer allocator.free(out);
    return interp(ctx).gcNewString(out);
}

// toLocaleLowerCase/toLocaleUpperCase: locale-insensitive simplification
// (no Intl/locale data in this engine) -- same narrowing already used
// elsewhere for other toLocale* methods. Real spec permits a
// locale-unaware default mapping when no locale-specific one exists.
const stringToLocaleUpperCase = stringToUpperCase;
const stringToLocaleLowerCase = stringToLowerCase;

fn stringCharAt(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const data = try requireString(ctx, allocator, this_value, "charAt");
    defer allocator.free(data);
    const idx: isize = toIntSat(if (arg(args, 0).tag() == .undefined) 0 else try interp(ctx).toNumberJS(arg(args, 0)));
    const out = try zstring.access.charAt(allocator, data, idx);
    defer allocator.free(out);
    return interp(ctx).gcNewString(out);
}

fn toNumberStrict(self: *Interpreter, v: JSValue) anyerror!f64 {
    const unwrapped = self.unboxPrimitiveWrapper(v) orelse v;
    if (unwrapped.tag() == .bigint) return self.throwError(.type_error, "Cannot convert a BigInt value to a number", .{});
    if (unwrapped.tag() == .symbol) return self.throwError(.type_error, "Cannot convert a Symbol value to a number", .{});
    if (isObjectLike(unwrapped)) {
        const prim = try self.toPrimitive(unwrapped, .number);
        defer prim.deinit();
        if (prim.tag() == .bigint) return self.throwError(.type_error, "Cannot convert a BigInt value to a number", .{});
        if (prim.tag() == .symbol) return self.throwError(.type_error, "Cannot convert a Symbol value to a number", .{});
        return try self.toNumberJS(prim);
    }
    return try self.toNumberJS(unwrapped);
}

fn stringIndexOf(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    const data = try requireString(ctx, allocator, this_value, "indexOf");
    defer allocator.free(data);
    const search = try argString(self, allocator, args, 0);
    defer allocator.free(search);
    const pos_arg = arg(args, 1);
    const pos: ?isize = if (pos_arg.tag() == .undefined) null else toIntSat(try toNumberStrict(self, pos_arg));
    return JSValue.fromNumber(@floatFromInt(zstring.search.indexOf(data, search, pos)));
}

fn isRegExp(self: *Interpreter, v: JSValue) anyerror!bool {
    if (!isObjectLike(v)) return false;
    const key = try regex_builtins.wellKnownKey(self, "match");
    defer self.gc_allocator.free(key);
    const m = try self.getProperty(v, key);
    defer m.deinit();
    if (m.tag() != .undefined) return coercion.isTruthy(m);
    return v.tag() == .regex;
}

fn throwIfRegExp(self: *Interpreter, v: JSValue, comptime method: []const u8) anyerror!void {
    if (try isRegExp(self, v)) {
        return self.throwError(.type_error, "First argument to String.prototype.{s} must not be a regular expression", .{method});
    }
}

fn stringIncludes(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    const data = try requireString(ctx, allocator, this_value, "includes");
    defer allocator.free(data);
    const search_val = arg(args, 0);
    try throwIfRegExp(self, search_val, "includes");
    const search = try argString(self, allocator, args, 0);
    defer allocator.free(search);
    const pos_arg = arg(args, 1);
    const pos: ?isize = if (pos_arg.tag() == .undefined) null else toIntSat(try toNumberStrict(self, pos_arg));
    return JSValue.fromBool(zstring.search.includes(data, search, pos));
}

fn stringStartsWith(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    const data = try requireString(ctx, allocator, this_value, "startsWith");
    defer allocator.free(data);
    const search_val = arg(args, 0);
    try throwIfRegExp(self, search_val, "startsWith");
    const search = try argString(self, allocator, args, 0);
    defer allocator.free(search);
    const pos_arg = arg(args, 1);
    const pos: ?isize = if (pos_arg.tag() == .undefined) null else toIntSat(try toNumberStrict(self, pos_arg));
    return JSValue.fromBool(zstring.search.startsWith(data, search, pos));
}

fn stringEndsWith(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    const data = try requireString(ctx, allocator, this_value, "endsWith");
    defer allocator.free(data);
    const search_val = arg(args, 0);
    try throwIfRegExp(self, search_val, "endsWith");
    const search = try argString(self, allocator, args, 0);
    defer allocator.free(search);
    const pos_arg = arg(args, 1);
    const pos: ?isize = if (pos_arg.tag() == .undefined) null else toIntSat(try toNumberStrict(self, pos_arg));
    return JSValue.fromBool(zstring.search.endsWith(data, search, pos));
}

fn stringSlice(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const data = try requireString(ctx, allocator, this_value, "slice");
    defer allocator.free(data);
    const start: isize = toIntSat(if (arg(args, 0).tag() == .undefined) 0 else try interp(ctx).toNumberJS(arg(args, 0)));
    const end: ?isize = if (arg(args, 1).tag() == .undefined) null else toIntSat(try interp(ctx).toNumberJS(arg(args, 1)));
    const out = try zstring.transform.slice(allocator, data, start, end);
    defer allocator.free(out);
    return interp(ctx).gcNewString(out);
}

fn stringRepeat(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const data = try requireString(ctx, allocator, this_value, "repeat");
    defer allocator.free(data);
    const nf = if (arg(args, 0).tag() == .undefined) 0 else try interp(ctx).toNumberJS(arg(args, 0));
    // A negative or infinite count is a RangeError (before any saturation).
    if (nf < 0 or std.math.isInf(nf)) return interp(ctx).throwError(.range_error, "Invalid count value: {d}", .{nf});
    const count: isize = toIntSat(nf);
    const out = try zstring.transform.repeat(allocator, data, count);
    defer allocator.free(out);
    return interp(ctx).gcNewString(out);
}

fn stringTrim(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = args;
    const data = try requireString(ctx, allocator, this_value, "trim");
    defer allocator.free(data);
    const out = try zstring.trimming.trim(allocator, data);
    defer allocator.free(out);
    return interp(ctx).gcNewString(out);
}

// ===== String.prototype (extended coverage) =====

fn stringTrimStart(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = args;
    const data = try requireString(ctx, allocator, this_value, "trimStart");
    defer allocator.free(data);
    const out = try zstring.trimming.trimStart(allocator, data);
    defer allocator.free(out);
    return interp(ctx).gcNewString(out);
}

fn stringTrimEnd(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = args;
    const data = try requireString(ctx, allocator, this_value, "trimEnd");
    defer allocator.free(data);
    const out = try zstring.trimming.trimEnd(allocator, data);
    defer allocator.free(out);
    return interp(ctx).gcNewString(out);
}

pub fn stringCharCodeAt(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const a0 = arg(args, 0);
    if (this_value.isString() and (a0.isNumber() or a0.isUndefined())) {
        const sbox = this_value.asString();
        const data = sbox.value.data;
        const idx: isize = if (a0.isUndefined()) 0 else toIntSat(a0.asNumber());
        if (idx < 0) return JSValue.fromNumber(std.math.nan(f64));
        const u_idx: usize = @intCast(idx);
        const clen = sbox.value.length();
        if (u_idx >= clen) return JSValue.fromNumber(std.math.nan(f64));
        if (clen == data.len and data[u_idx] < 0x80) {
            return JSValue.fromNumber(@floatFromInt(data[u_idx]));
        }
        return if (zstring.access.charCodeAt(data, idx)) |c| JSValue.fromNumber(@floatFromInt(c)) else JSValue.fromNumber(std.math.nan(f64));
    }
    const data = try requireString(ctx, allocator, this_value, "charCodeAt");
    defer allocator.free(data);
    const idx: isize = toIntSat(if (a0.tag() == .undefined) 0 else try interp(ctx).toNumberJS(a0));
    return if (zstring.access.charCodeAt(data, idx)) |c| JSValue.fromNumber(@floatFromInt(c)) else JSValue.fromNumber(std.math.nan(f64));
}

pub fn stringCodePointAt(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const a0 = arg(args, 0);
    if (this_value.isString() and (a0.isNumber() or a0.isUndefined())) {
        const sbox = this_value.asString();
        const data = sbox.value.data;
        const idx: isize = if (a0.isUndefined()) 0 else toIntSat(a0.asNumber());
        if (idx < 0) return JSValue.UNDEFINED;
        const u_idx: usize = @intCast(idx);
        const clen = sbox.value.length();
        if (u_idx >= clen) return JSValue.UNDEFINED;
        if (clen == data.len and data[u_idx] < 0x80) {
            return JSValue.fromNumber(@floatFromInt(data[u_idx]));
        }
        return if (zstring.access.codePointAt(data, idx)) |c| JSValue.fromNumber(@floatFromInt(c)) else JSValue.UNDEFINED;
    }
    const data = try requireString(ctx, allocator, this_value, "codePointAt");
    defer allocator.free(data);
    const idx: isize = toIntSat(if (a0.tag() == .undefined) 0 else try interp(ctx).toNumberJS(a0));
    return if (zstring.access.codePointAt(data, idx)) |c| JSValue.fromNumber(@floatFromInt(c)) else JSValue.UNDEFINED;
}

fn stringAt(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const data = try requireString(ctx, allocator, this_value, "at");
    defer allocator.free(data);
    const idx: isize = toIntSat(if (arg(args, 0).tag() == .undefined) 0 else try interp(ctx).toNumberJS(arg(args, 0)));
    const out = (try zstring.access.at(allocator, data, idx)) orelse return JSValue.UNDEFINED;
    defer allocator.free(out);
    return interp(ctx).gcNewString(out);
}

fn stringPadStart(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const data = try requireString(ctx, allocator, this_value, "padStart");
    defer allocator.free(data);
    const target: isize = toIntSat(try interp(ctx).toNumberJS(arg(args, 0)));
    const pad_owned = try padFillArg(interp(ctx), allocator, args);
    defer if (pad_owned) |p| allocator.free(p);
    const out = try zstring.padding.padStart(allocator, data, target, pad_owned);
    defer allocator.free(out);
    return interp(ctx).gcNewString(out);
}

fn stringPadEnd(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const data = try requireString(ctx, allocator, this_value, "padEnd");
    defer allocator.free(data);
    const target: isize = toIntSat(try interp(ctx).toNumberJS(arg(args, 0)));
    const pad_owned = try padFillArg(interp(ctx), allocator, args);
    defer if (pad_owned) |p| allocator.free(p);
    const out = try zstring.padding.padEnd(allocator, data, target, pad_owned);
    defer allocator.free(out);
    return interp(ctx).gcNewString(out);
}

/// padStart/padEnd's `fillString` argument: `undefined` (including not
/// passed) means "use the default (space)", real spec's ONLY exemption
/// from ToString -- any other value (even `false`/a number/an object)
/// must be ToString-coerced, not silently treated as absent (confirmed
/// against real Node: `"abc".padEnd(10, false)` pads with "false", not
/// spaces).
fn padFillArg(self: *Interpreter, allocator: Allocator, args: []const JSValue) anyerror!?[]const u8 {
    if (arg(args, 1).tag() == .undefined) return null;
    return try self.toDisplayStringJS(allocator, arg(args, 1));
}

fn stringSubstring(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const data = try requireString(ctx, allocator, this_value, "substring");
    defer allocator.free(data);
    const start: isize = toIntSat(if (arg(args, 0).tag() == .undefined) 0 else try interp(ctx).toNumberJS(arg(args, 0)));
    const end: ?isize = if (arg(args, 1).tag() == .undefined) null else toIntSat(try interp(ctx).toNumberJS(arg(args, 1)));
    const out = try zstring.transform.substring(allocator, data, start, end);
    defer allocator.free(out);
    return interp(ctx).gcNewString(out);
}

/// Legacy substr(start, length) -- start can be negative (from end).
fn stringSubstr(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const data = try requireString(ctx, allocator, this_value, "substr");
    defer allocator.free(data);
    const total: isize = @intCast(zstring.utf16.lengthUtf16(data));
    var start: isize = toIntSat(if (arg(args, 0).tag() == .undefined) 0 else try interp(ctx).toNumberJS(arg(args, 0)));
    if (start < 0) start = @max(total + start, 0);
    const length: isize = if (arg(args, 1).tag() == .undefined) total else toIntSat(try interp(ctx).toNumberJS(arg(args, 1)));
    const end = @min(start + @max(length, 0), total);
    const out = try zstring.transform.substring(allocator, data, start, end);
    defer allocator.free(out);
    return interp(ctx).gcNewString(out);
}

fn stringLastIndexOf(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    const data = try requireString(ctx, allocator, this_value, "lastIndexOf");
    defer allocator.free(data);
    const search = try argString(self, allocator, args, 0);
    defer allocator.free(search);
    const pos_arg = arg(args, 1);
    const pos: ?isize = if (pos_arg.tag() == .undefined) null else blk: {
        const num = try toNumberStrict(self, pos_arg);
        if (std.math.isNan(num)) break :blk null;
        break :blk toIntSat(num);
    };
    return JSValue.fromNumber(@floatFromInt(zstring.search.lastIndexOf(data, search, pos)));
}

fn stringConcat(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const data = try requireString(ctx, allocator, this_value, "concat");
    defer allocator.free(data);
    const self = interp(ctx);
    var pieces: std.ArrayList([]const u8) = .empty;
    defer pieces.deinit(allocator);
    var owned: std.ArrayList([]u8) = .empty;
    defer {
        for (owned.items) |o| allocator.free(o);
        owned.deinit(allocator);
    }
    for (args) |a| {
        if (a.tag() == .string) {
            try pieces.append(allocator, a.asString().value.data);
        } else {
            const s = try self.toDisplayStringJS(allocator, a);
            try owned.append(allocator, s);
            try pieces.append(allocator, s);
        }
    }
    const out = try zstring.transform.concat(allocator, data, pieces.items);
    defer allocator.free(out);
    return interp(ctx).gcNewString(out);
}

fn stringLocaleCompare(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    const data = try requireString(ctx, allocator, this_value, "localeCompare");
    defer allocator.free(data);
    const other = try self.toDisplayStringJS(allocator, arg(args, 0));
    defer allocator.free(other);
    const z_data = zstring.ZString{ .data = data };
    const z_other = zstring.ZString{ .data = other };
    const norm_data = z_data.normalizeStrict(allocator, "NFC") catch null;
    defer if (norm_data) |nd| allocator.free(nd);
    const norm_other = z_other.normalizeStrict(allocator, "NFC") catch null;
    defer if (norm_other) |no| allocator.free(no);
    const lhs = norm_data orelse data;
    const rhs = norm_other orelse other;
    return JSValue.fromNumber(switch (std.mem.order(u8, lhs, rhs)) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    });
}

fn stringIsWellFormed(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = args;
    const data = try requireString(ctx, allocator, this_value, "isWellFormed");
    defer allocator.free(data);
    const zstr = zstring.ZString{ .data = data };
    return JSValue.fromBool(zstr.isWellFormed());
}

fn stringToWellFormed(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = args;
    const data = try requireString(ctx, allocator, this_value, "toWellFormed");
    defer allocator.free(data);
    // Preserve valid WTF-8 surrogate pairs verbatim (matching string concat)
    // and replace only unpaired surrogates with U+FFFD.
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);
    var changed = false;
    var i: usize = 0;
    while (i < data.len) {
        const b0 = data[i];
        if (b0 == 0xED and i + 2 < data.len and data[i + 1] >= 0xA0 and data[i + 1] <= 0xBF and data[i + 2] >= 0x80 and data[i + 2] <= 0xBF) {
            const is_high = data[i + 1] <= 0xAF;
            if (is_high and i + 5 < data.len and data[i + 3] == 0xED and data[i + 4] >= 0xB0 and data[i + 4] <= 0xBF and data[i + 5] >= 0x80 and data[i + 5] <= 0xBF) {
                try out.appendSlice(allocator, data[i .. i + 6]);
                i += 6;
                continue;
            }
            changed = true;
            try out.appendSlice(allocator, "\xEF\xBF\xBD");
            i += 3;
            continue;
        }
        try out.append(allocator, b0);
        i += 1;
    }
    if (!changed) return interp(ctx).gcNewString(data);
    return interp(ctx).gcNewString(out.items);
}

fn stringNormalize(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    const data = try requireString(ctx, allocator, this_value, "normalize");
    defer allocator.free(data);
    const form_val = arg(args, 0);
    const form_str = if (form_val.tag() == .undefined) null else blk: {
        const s = try argString(self, allocator, args, 0);
        break :blk s;
    };
    defer if (form_str) |s| allocator.free(s);
    const zstr = zstring.ZString{ .data = data };
    const out = zstr.normalizeStrict(allocator, form_str) catch |err| switch (err) {
        error.InvalidNormalizationForm => return self.throwError(.range_error, "The normalization form should be one of 'NFC', 'NFD', 'NFKC', or 'NFKD'", .{}),
        else => return err,
    };
    defer allocator.free(out);
    return self.gcNewString(out);
}

fn stringToStringMethod(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    _ = args;
    const self = interp(ctx);
    if (this_value.isString()) return this_value.retain();
    if (this_value.isObject()) {
        if (self.primitive_wrapper_data.get(@intFromPtr(this_value.asObject()))) |prim| {
            if (prim.isString()) return prim.retain();
        }
    }
    return self.throwError(.type_error, "String.prototype.toString requires that 'this' be a String", .{});
}

pub fn stringSymbolIterator(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = args;
    const self = interp(ctx);
    if (this_value.isUndefined() or this_value.isNull()) {
        return self.throwError(.type_error, "String.prototype[Symbol.iterator] called on null or undefined", .{});
    }
    const str_val: JSValue = if (this_value.isString())
        this_value.retain()
    else blk: {
        const s = try self.toDisplayStringJS(allocator, this_value);
        defer allocator.free(s);
        break :blk try self.gcNewString(s);
    };
    defer str_val.deinit();
    return builtin_helpers.makeStringIterator(self, allocator, str_val);
}

/// Appends `chunk` to `buf`, merging a WTF-8 high-surrogate tail with a
/// WTF-8 low-surrogate head into the real 4-byte UTF-8 astral sequence --
/// see z-string-surrogate-charat.md (same helper as interpreter_expr.zig's
/// and array_builtins.zig's).
pub fn appendWtf8Merged(buf: *std.ArrayList(u8), allocator: Allocator, chunk: []const u8) !void {
    if (zstring.utf16.mergeSurrogateBoundary(buf.items, chunk)) |merged| {
        buf.items.len -= 3;
        try buf.appendSlice(allocator, &merged);
        try buf.appendSlice(allocator, chunk[3..]);
    } else {
        try buf.appendSlice(allocator, chunk);
    }
}

// ===== String statics (fromCharCode/fromCodePoint) =====

pub fn stringFromCharCode(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = this_value;
    const self = interp(ctx);
    // Stack fast-path for 1..4 numeric arguments (e.g. String.fromCharCode(c) or String.fromCharCode(H, L) in tight loops).
    if (args.len <= 4) {
        var all_numbers = true;
        for (args) |a| {
            if (!a.isNumber()) {
                all_numbers = false;
                break;
            }
        }
        if (all_numbers) {
            var sbuf: [16]u8 = undefined;
            var slen: usize = 0;
            for (args) |a| {
                const num = a.asNumber();
                const wrapped: f64 = if (std.math.isFinite(num)) @mod(@trunc(num), 65536.0) else 0;
                const code: u21 = @intFromFloat(wrapped);
                if (code >= 0xD800 and code <= 0xDFFF) {
                    var tmp: [3]u8 = undefined;
                    zstring.utf16.encodeSurrogateWtf8(&tmp, @intCast(code));
                    if (zstring.utf16.mergeSurrogateBoundary(sbuf[0..slen], &tmp)) |merged| {
                        slen -= 3;
                        @memcpy(sbuf[slen .. slen + 4], &merged);
                        slen += 4;
                    } else {
                        @memcpy(sbuf[slen .. slen + 3], &tmp);
                        slen += 3;
                    }
                    continue;
                }
                const n = std.unicode.utf8Encode(code, sbuf[slen..]) catch continue;
                slen += n;
            }
            return self.gcNewString(sbuf[0..slen]);
        }
    }
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    for (args) |a| {
        // ToUint16: wrap into [0, 65536) (NaN/Infinity -> 0), never panicking.
        const num = try toNumberStrict(self, a);
        const wrapped: f64 = if (std.math.isFinite(num)) @mod(@trunc(num), 65536.0) else 0;
        const code: u21 = @intFromFloat(wrapped);
        // A lone surrogate (0xD800-0xDFFF) is a real, legal UTF-16
        // code unit -- `fromCharCode` just encodes each argument as
        // its own code unit, no pairing/validation at all (real spec
        // never checks; confirmed against Node:
        // `String.fromCharCode(0xD800).length === 1`). std.unicode's
        // own encoder rejects it as an invalid Unicode scalar value,
        // so WTF-8-encode it directly instead (z-string's
        // encodeSurrogateWtf8; z-string-surrogate-charat.md) -- this
        // used to silently DROP the argument entirely (`catch
        // continue`).
        if (code >= 0xD800 and code <= 0xDFFF) {
            var tmp: [3]u8 = undefined;
            zstring.utf16.encodeSurrogateWtf8(&tmp, @intCast(code));
            // Building up one code unit per argument is really the
            // same as repeated concatenation -- a high surrogate
            // argument immediately followed by a low surrogate one
            // must canonicalize into real UTF-8 at that boundary too,
            // same as `+`/String.prototype.concat (confirmed against
            // Node: `String.fromCharCode(0xD83D, 0xDE00) === "😀"`).
            if (zstring.utf16.mergeSurrogateBoundary(buf.items, &tmp)) |merged| {
                buf.items.len -= 3;
                try buf.appendSlice(allocator, &merged);
            } else {
                try buf.appendSlice(allocator, &tmp);
            }
            continue;
        }
        var tmp: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(code, &tmp) catch continue;
        try buf.appendSlice(allocator, tmp[0..n]);
    }
    return interp(ctx).gcNewString(buf.items);
}

fn stringFromCodePoint(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = this_value;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    const self = interp(ctx);
    for (args) |a| {
        // Each argument must be an integer code point in [0, 0x10FFFF].
        const num = try toNumberStrict(self, a);
        if (!std.math.isFinite(num) or num != @trunc(num) or num < 0 or num > 0x10FFFF)
            return interp(ctx).throwError(.range_error, "Invalid code point {d}", .{num});
        const cp: u21 = @intFromFloat(num);
        // Real spec's range check above (0-0x10FFFF) does NOT exclude
        // the surrogate range -- confirmed against Node:
        // `String.fromCodePoint(0xD800)` succeeds (length 1, not a
        // RangeError). std.unicode's own encoder rejects it as an
        // invalid Unicode scalar value, so WTF-8-encode it directly
        // instead (same as fromCharCode above; z-string's
        // encodeSurrogateWtf8; z-string-surrogate-charat.md).
        if (cp >= 0xD800 and cp <= 0xDFFF) {
            var tmp: [3]u8 = undefined;
            zstring.utf16.encodeSurrogateWtf8(&tmp, @intCast(cp));
            // Same boundary canonicalization as fromCharCode above
            // (confirmed against Node: `String.fromCodePoint(0xD83D,
            // 0xDE00) === "😀"`).
            if (zstring.utf16.mergeSurrogateBoundary(buf.items, &tmp)) |merged| {
                buf.items.len -= 3;
                try buf.appendSlice(allocator, &merged);
            } else {
                try buf.appendSlice(allocator, &tmp);
            }
            continue;
        }
        var tmp: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &tmp) catch continue;
        try buf.appendSlice(allocator, tmp[0..n]);
    }
    return interp(ctx).gcNewString(buf.items);
}

/// String.raw(template, ...substitutions) -- ECMA-262 22.1.2.4. Doesn't
/// need real tagged-template SYNTAX support (not implemented in this
/// engine's parser yet, confirmed separately): the function itself only
/// needs a "template object" with a `.raw` array-like, which test262
/// mostly constructs by hand (`String.raw({raw: [...]}, ...)`) rather
/// than via `` tag`...` ``.
fn stringRaw(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = this_value;
    const self = interp(ctx);
    const template = arg(args, 0);
    if (template.tag() == .undefined or template.tag() == .null) {
        return self.throwError(.type_error, "Cannot convert undefined or null to object", .{});
    }
    const raw = try self.getProperty(template, "raw");
    defer raw.deinit();
    if (raw.tag() == .undefined or raw.tag() == .null) {
        return self.throwError(.type_error, "Cannot convert undefined or null to object", .{});
    }
    const len_val = try self.getProperty(raw, "length");
    defer len_val.deinit();
    const len_f = try self.toNumberJS(len_val);
    // ToLength clamps to [0, 2^53-1] (real spec) -- well within usize
    // range on any platform this engine targets, so a straight
    // @intFromFloat after that clamp never overflows.
    const len: usize = if (len_f > 0) @intFromFloat(@min(len_f, 9007199254740991.0)) else 0;
    const subs: []const JSValue = if (args.len > 1) args[1..] else &.{};

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    var i: usize = 0;
    while (i < len) : (i += 1) {
        const key = try std.fmt.allocPrint(allocator, "{d}", .{i});
        defer allocator.free(key);
        const lit_val = try self.getProperty(raw, key);
        defer lit_val.deinit();
        const lit = try self.toDisplayStringJS(allocator, lit_val);
        defer allocator.free(lit);
        try out.appendSlice(allocator, lit);
        if (i + 1 == len) break;
        if (i < subs.len) {
            const sub = try self.toDisplayStringJS(allocator, subs[i]);
            defer allocator.free(sub);
            try out.appendSlice(allocator, sub);
        }
    }
    return self.gcNewString(out.items);
}

// ===== String constructor callable (String(x) / new String(x)) =====

fn globalString(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    // Real spec (22.1.1.1): "If no arguments were passed to this function
    // invocation, let s be the empty String." -- NOT ToString(undefined)
    // ("undefined"), which is what a bare `arg(args, 0)` default would
    // give since a missing argument reads as JSValue.UNDEFINED here.
    // Confirmed against real Node: `new String()` boxes "", `new
    // String(undefined)` (an EXPLICIT undefined argument) boxes
    // "undefined" -- the empty-arg-list case is genuinely special, not
    // just ToString of the default.
    if (args.len == 0) return self.boxPrimitiveIfConstructed(ctx, this_value, try self.gcNewString(""));
    const is_construct = if (self.construct_target) |ct| ct == ctx else false;
    // String(symbol) (called as a function, NOT `new String(symbol)`) is
    // the one explicit coercion the spec allows -- "Symbol(desc)" --
    // unlike implicit `sym + ''` or `new String(sym)` which throw.
    if (!is_construct and arg(args, 0).tag() == .symbol) {
        const s = try arg(args, 0).asSymbol().value.toString(allocator);
        defer allocator.free(s);
        return try self.gcNewString(s);
    }
    // String(regex) is regex.toString() -- /source/flags (with flags).
    if (arg(args, 0).tag() == .regex) {
        const st = self.regexState(arg(args, 0));
        var flags_buf: [8]u8 = undefined;
        const s = try std.fmt.allocPrint(allocator, "/{s}/{s}", .{ st.source, Interpreter.canonicalFlags(st, &flags_buf) });
        defer allocator.free(s);
        return self.boxPrimitiveIfConstructed(ctx, this_value, try self.gcNewString(s));
    }
    const s = try self.toDisplayStringJS(allocator, arg(args, 0));
    defer allocator.free(s);
    return self.boxPrimitiveIfConstructed(ctx, this_value, try self.gcNewString(s));
}

/// Installs the `String` constructor + statics.
pub fn install(self: *Interpreter) !void {
    // String/Number/Boolean: callable = coercion (as before);
    // constructable = evalNew keeps the hollow instance (typeof "object",
    // no [[PrimitiveValue]] -- documented narrowing). Statics via bags.
    _ = try installBuiltin(self, .{ .name = "String", .ctor = .{ .arity = 1, .call = globalString, .constructable = true }, .statics = &.{
        .{ .name = "fromCharCode", .value = .{ .method = .{ .call = stringFromCharCode, .arity = 1 } } },
        .{ .name = "fromCodePoint", .value = .{ .method = .{ .call = stringFromCodePoint, .arity = 1 } } },
        .{ .name = "raw", .value = .{ .method = .{ .call = stringRaw, .arity = 1 } } },
    } });
}
