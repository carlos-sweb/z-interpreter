//! Native `Voca` global namespace (compiled in only when `-Dvoca=true`).
//!
//! When `-Dvoca=false` (the default), `install()` is a compile-time no-op and
//! `z-voca` is neither fetched nor linked, keeping `z-interpreter` 100% pure
//! ECMA-262 for Test262 and minimal builds.
//!
//! When `-Dvoca=true`, installs `Voca` with full parity for `z-voca` v0.2.0
//! (all 10 chapters of voca.js: Case, Chop, Count, Escape, Format, Index,
//! Manipulate, Query, Split, Strip) plus `Voca.chain(subject)` (with `.value()`
//! and `.thru(fn)`) and `Voca.version`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const build_options = @import("build_options");
const zvalue = @import("zvalue");
const zvoca = if (build_options.enable_voca) @import("zvoca") else void;
const JSValue = zvalue.JSValue;

const interpreter_mod = @import("interpreter.zig");
const Interpreter = interpreter_mod.Interpreter;
const native_helpers = @import("native_helpers.zig");
const builtin_helpers = @import("builtin_helpers.zig");
const property_desc = @import("property_desc.zig");
const object_builtins = @import("object_builtins.zig");
const regex_builtins = @import("regex_builtins.zig");

const NativeFn = native_helpers.NativeFn;
const interp = native_helpers.interp;
const arg = native_helpers.arg;
const native = native_helpers.native;

const method_attrs = zvalue.PropertyDescriptor{ .writable = true, .enumerable = false, .configurable = true };
const const_attrs = zvalue.PropertyDescriptor{ .writable = false, .enumerable = false, .configurable = false };
const tag_attrs = zvalue.PropertyDescriptor{ .writable = false, .enumerable = false, .configurable = true };
const slot_attrs = zvalue.PropertyDescriptor{ .writable = true, .enumerable = false, .configurable = false };

const KEY_CHAIN_PROTO = "\x00voca_chain_proto";
const KEY_CHAIN_VAL = "\x00voca_val";

const MethodEntry = struct {
    name: []const u8,
    arity: usize,
    call: NativeFn,
};

const voca_methods = [_]MethodEntry{
    // Case (9)
    .{ .name = "camelCase", .arity = 1, .call = wrapUnaryStr(zvoca.camelCase) },
    .{ .name = "capitalize", .arity = 2, .call = vocaCapitalize },
    .{ .name = "decapitalize", .arity = 1, .call = wrapUnaryStr(zvoca.decapitalize) },
    .{ .name = "kebabCase", .arity = 1, .call = wrapUnaryStr(zvoca.kebabCase) },
    .{ .name = "lowerCase", .arity = 1, .call = wrapUnaryStr(zvoca.lowerCase) },
    .{ .name = "snakeCase", .arity = 1, .call = wrapUnaryStr(zvoca.snakeCase) },
    .{ .name = "swapCase", .arity = 1, .call = wrapUnaryStr(zvoca.swapCase) },
    .{ .name = "titleCase", .arity = 2, .call = vocaTitleCase },
    .{ .name = "upperCase", .arity = 1, .call = wrapUnaryStr(zvoca.upperCase) },

    // Chop (10)
    .{ .name = "charAt", .arity = 2, .call = vocaCharAt },
    .{ .name = "codePointAt", .arity = 2, .call = vocaCodePointAt },
    .{ .name = "first", .arity = 2, .call = vocaFirst },
    .{ .name = "graphemeAt", .arity = 2, .call = vocaGraphemeAt },
    .{ .name = "last", .arity = 2, .call = vocaLast },
    .{ .name = "prune", .arity = 3, .call = vocaPrune },
    .{ .name = "slice", .arity = 3, .call = vocaSlice },
    .{ .name = "substr", .arity = 3, .call = vocaSubstr },
    .{ .name = "substring", .arity = 3, .call = vocaSubstring },
    .{ .name = "truncate", .arity = 3, .call = vocaTruncate },

    // Count (5)
    .{ .name = "count", .arity = 1, .call = wrapUnaryCount(zvoca.count) },
    .{ .name = "countGraphemes", .arity = 1, .call = wrapUnaryCount(zvoca.countGraphemes) },
    .{ .name = "countSubstrings", .arity = 2, .call = vocaCountSubstrings },
    .{ .name = "countWhere", .arity = 3, .call = vocaCountWhere },
    .{ .name = "countWords", .arity = 2, .call = vocaCountWords },

    // Escape (3)
    .{ .name = "escapeHtml", .arity = 1, .call = wrapUnaryStr(zvoca.escapeHtml) },
    .{ .name = "escapeRegExp", .arity = 1, .call = wrapUnaryStr(zvoca.escapeRegExp) },
    .{ .name = "unescapeHtml", .arity = 1, .call = wrapUnaryStr(zvoca.unescapeHtml) },

    // Format (2)
    .{ .name = "sprintf", .arity = 1, .call = vocaSprintf },
    .{ .name = "vprintf", .arity = 2, .call = vocaVprintf },

    // Index (3)
    .{ .name = "indexOf", .arity = 3, .call = vocaIndexOf },
    .{ .name = "lastIndexOf", .arity = 3, .call = vocaLastIndexOf },
    .{ .name = "search", .arity = 2, .call = vocaSearch },

    // Manipulate (17)
    .{ .name = "insert", .arity = 3, .call = vocaInsert },
    .{ .name = "latinise", .arity = 1, .call = wrapUnaryStr(zvoca.latinise) },
    .{ .name = "pad", .arity = 3, .call = wrapPad(zvoca.pad) },
    .{ .name = "padLeft", .arity = 3, .call = wrapPad(zvoca.padLeft) },
    .{ .name = "padRight", .arity = 3, .call = wrapPad(zvoca.padRight) },
    .{ .name = "repeat", .arity = 2, .call = vocaRepeat },
    .{ .name = "replace", .arity = 3, .call = vocaReplace },
    .{ .name = "replaceAll", .arity = 3, .call = vocaReplaceAll },
    .{ .name = "reverse", .arity = 1, .call = wrapUnaryStr(zvoca.reverse) },
    .{ .name = "reverseGrapheme", .arity = 1, .call = wrapUnaryStr(zvoca.reverseGrapheme) },
    .{ .name = "slugify", .arity = 1, .call = wrapUnaryStr(zvoca.slugify) },
    .{ .name = "splice", .arity = 4, .call = vocaSplice },
    .{ .name = "tr", .arity = 3, .call = vocaTr },
    .{ .name = "trim", .arity = 2, .call = wrapTrim(zvoca.trimChars) },
    .{ .name = "trimLeft", .arity = 2, .call = wrapTrim(zvoca.trimLeftChars) },
    .{ .name = "trimRight", .arity = 2, .call = wrapTrim(zvoca.trimRightChars) },
    .{ .name = "wordWrap", .arity = 2, .call = vocaWordWrap },

    // Query (13)
    .{ .name = "endsWith", .arity = 3, .call = vocaEndsWith },
    .{ .name = "includes", .arity = 3, .call = vocaIncludes },
    .{ .name = "isAlpha", .arity = 1, .call = wrapUnaryBool(zvoca.isAlpha) },
    .{ .name = "isAlphaDigit", .arity = 1, .call = wrapUnaryBool(zvoca.isAlphaDigit) },
    .{ .name = "isBlank", .arity = 1, .call = wrapUnaryBool(zvoca.isBlank) },
    .{ .name = "isDigit", .arity = 1, .call = wrapUnaryBool(zvoca.isDigit) },
    .{ .name = "isEmpty", .arity = 1, .call = wrapUnaryBool(zvoca.isEmpty) },
    .{ .name = "isLowerCase", .arity = 1, .call = wrapUnaryBool(zvoca.isLowerCase) },
    .{ .name = "isNumeric", .arity = 1, .call = wrapUnaryBool(zvoca.isNumeric) },
    .{ .name = "isString", .arity = 1, .call = vocaIsString },
    .{ .name = "isUpperCase", .arity = 1, .call = wrapUnaryBool(zvoca.isUpperCase) },
    .{ .name = "matches", .arity = 2, .call = vocaMatches },
    .{ .name = "startsWith", .arity = 3, .call = vocaStartsWith },

    // Split (5)
    .{ .name = "chars", .arity = 1, .call = wrapUnaryStrArray(zvoca.chars) },
    .{ .name = "codePoints", .arity = 1, .call = vocaCodePoints },
    .{ .name = "graphemes", .arity = 1, .call = wrapUnaryStrArray(zvoca.graphemes) },
    .{ .name = "split", .arity = 3, .call = vocaSplit },
    .{ .name = "words", .arity = 2, .call = vocaWords },

    // Strip (2)
    .{ .name = "stripBom", .arity = 1, .call = wrapUnaryStr(zvoca.stripBom) },
    .{ .name = "stripTags", .arity = 2, .call = vocaStripTags },
};

const InstalledMethod = struct {
    name: []const u8,
    arity: usize,
    call: NativeFn,
    chain_call: NativeFn,
};

const installed_methods = blk: {
    @setEvalBranchQuota(10_000);
    var out: [voca_methods.len]InstalledMethod = undefined;
    for (voca_methods, 0..) |m, i| {
        out[i] = .{
            .name = m.name,
            .arity = m.arity,
            .call = m.call,
            .chain_call = makeChainMethod(m.call),
        };
    }
    break :blk out;
};

/// Installs the native `Voca` global when `-Dvoca=true`; no-op when false.
pub fn install(self: *Interpreter) !void {
    if (comptime !build_options.enable_voca) return;

    const tag_key = try regex_builtins.wellKnownKey(self, "toStringTag");
    defer self.gc_allocator.free(tag_key);

    // Build shared prototype for `Voca.chain(subject)` wrappers.
    var chain_proto = try self.ordinaryObject();
    var chain_proto_owned = true;
    errdefer if (chain_proto_owned) chain_proto.deinit();
    try chain_proto.asObject().value.defineProperty("value", try native(self, "value", 0, chainValue), method_attrs);
    try chain_proto.asObject().value.defineProperty("thru", try native(self, "thru", 1, chainThru), method_attrs);
    try chain_proto.asObject().value.defineProperty(tag_key, try self.gcNewString("VocaChain"), tag_attrs);

    // Build `Voca` namespace object.
    var voca_obj = try self.ordinaryObject();
    errdefer voca_obj.deinit();
    try voca_obj.asObject().value.defineProperty("version", try self.gcNewString(zvoca.version), const_attrs);
    try voca_obj.asObject().value.defineProperty("chain", try native(self, "chain", 1, vocaChain), method_attrs);
    try voca_obj.asObject().value.defineProperty(tag_key, try self.gcNewString("Voca"), tag_attrs);

    for (installed_methods) |m| {
        try voca_obj.asObject().value.defineProperty(m.name, try native(self, m.name, m.arity, m.call), method_attrs);
        try chain_proto.asObject().value.defineProperty(m.name, try native(self, m.name, if (m.arity > 0) m.arity - 1 else 0, m.chain_call), method_attrs);
    }

    // Store chain_proto on Voca in a hidden slot so GC keeps it alive.
    try voca_obj.asObject().value.defineProperty(KEY_CHAIN_PROTO, chain_proto, slot_attrs);
    chain_proto_owned = false;
    try self.global_env.define(self.gc_allocator, "Voca", voca_obj);
}

// ============================================================================
// Coercion & generic wrapper helpers
// ============================================================================

fn isInternalKey(k: []const u8) bool {
    return k.len > 0 and k[0] == 0;
}

fn isArrayValue(self: *Interpreter, v: JSValue) anyerror!bool {
    var cur = v;
    while (cur.isProxy()) {
        if (cur.asProxy().value.handler.isNull()) {
            return self.throwError(.type_error, "Cannot perform 'IsArray' on a revoked Proxy", .{});
        }
        cur = cur.asProxy().value.target;
    }
    return cur.isArray();
}

/// Coerce JS value per voca.js convention: null/undefined -> "", string -> zero-copy slice,
/// anything else -> ToString allocated in scratch arena.
fn toVocaStr(self: *Interpreter, aa: Allocator, v: JSValue) anyerror![]const u8 {
    if (v.isUndefined() or v.isNull()) return "";
    if (v.isString()) return v.asString().value.slice();
    return try self.toDisplayStringJS(aa, v);
}

fn toOptVocaStr(self: *Interpreter, aa: Allocator, v: JSValue) anyerror!?[]const u8 {
    if (v.isUndefined() or v.isNull()) return null;
    if (v.isString()) return v.asString().value.slice();
    return try self.toDisplayStringJS(aa, v);
}

/// Coerce pattern argument: accepts either a JS `RegExp` (uses its `.source`) or a string.
fn toPatternStr(self: *Interpreter, aa: Allocator, v: JSValue) anyerror![]const u8 {
    if (v.tag() == .regex) return self.regexState(v).source;
    return toVocaStr(self, aa, v);
}

fn toOptPatternStr(self: *Interpreter, aa: Allocator, v: JSValue) anyerror!?[]const u8 {
    if (v.isUndefined() or v.isNull()) return null;
    if (v.tag() == .regex) return self.regexState(v).source;
    return try toVocaStr(self, aa, v);
}

fn toIsize(self: *Interpreter, v: JSValue, default_val: isize) anyerror!isize {
    if (v.isUndefined() or v.isNull()) return default_val;
    const n = try self.toNumberJS(v);
    if (std.math.isNan(n)) return default_val;
    if (n >= @as(f64, @floatFromInt(std.math.maxInt(isize) / 2))) return std.math.maxInt(isize) / 2;
    if (n <= @as(f64, @floatFromInt(std.math.minInt(isize) / 2))) return std.math.minInt(isize) / 2;
    return @intFromFloat(@trunc(n));
}

fn toOptIsize(self: *Interpreter, v: JSValue) anyerror!?isize {
    if (v.isUndefined() or v.isNull()) return null;
    return try toIsize(self, v, 0);
}

fn toUsize(self: *Interpreter, v: JSValue, default_val: usize) anyerror!usize {
    if (v.isUndefined() or v.isNull()) return default_val;
    const n = try self.toNumberJS(v);
    if (std.math.isNan(n) or n <= 0) return 0;
    if (n >= @as(f64, @floatFromInt(std.math.maxInt(usize) / 2))) return std.math.maxInt(usize) / 2;
    return @intFromFloat(@trunc(n));
}

fn toOptUsize(self: *Interpreter, v: JSValue) anyerror!?usize {
    if (v.isUndefined() or v.isNull()) return null;
    return try toUsize(self, v, 0);
}

fn ownedSliceToJSArray(self: *Interpreter, items: [][]u8) anyerror!JSValue {
    var arr = try self.gcNewArray();
    errdefer arr.deinit();
    for (items) |s| {
        const jv = try self.gcNewString(s);
        _ = arr.asArray().value.push(jv) catch |err| {
            jv.deinit();
            return err;
        };
    }
    return arr;
}

fn wrapUnaryStr(comptime func: anytype) NativeFn {
    return struct {
        fn call(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
            const self = interp(ctx);
            var scratch = std.heap.ArenaAllocator.init(allocator);
            defer scratch.deinit();
            const aa = scratch.allocator();
            const s = try toVocaStr(self, aa, arg(args, 0));
            const out = try func(aa, s);
            return self.gcNewString(out);
        }
    }.call;
}

fn wrapUnaryBool(comptime func: anytype) NativeFn {
    return struct {
        fn call(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
            const self = interp(ctx);
            var scratch = std.heap.ArenaAllocator.init(allocator);
            defer scratch.deinit();
            const s = try toVocaStr(self, scratch.allocator(), arg(args, 0));
            return JSValue.fromBool(func(s));
        }
    }.call;
}

fn wrapUnaryCount(comptime func: anytype) NativeFn {
    return struct {
        fn call(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
            const self = interp(ctx);
            var scratch = std.heap.ArenaAllocator.init(allocator);
            defer scratch.deinit();
            const s = try toVocaStr(self, scratch.allocator(), arg(args, 0));
            return JSValue.fromNumber(@floatFromInt(func(s)));
        }
    }.call;
}

fn wrapUnaryStrArray(comptime func: anytype) NativeFn {
    return struct {
        fn call(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
            const self = interp(ctx);
            var scratch = std.heap.ArenaAllocator.init(allocator);
            defer scratch.deinit();
            const aa = scratch.allocator();
            const s = try toVocaStr(self, aa, arg(args, 0));
            const items = try func(aa, s);
            return ownedSliceToJSArray(self, items);
        }
    }.call;
}

fn wrapPad(comptime func: anytype) NativeFn {
    return struct {
        fn call(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
            const self = interp(ctx);
            var scratch = std.heap.ArenaAllocator.init(allocator);
            defer scratch.deinit();
            const aa = scratch.allocator();
            const s = try toVocaStr(self, aa, arg(args, 0));
            const target_len = try toUsize(self, arg(args, 1), 0);
            const pad_str = try toOptVocaStr(self, aa, arg(args, 2));
            const out = try func(aa, s, target_len, pad_str);
            return self.gcNewString(out);
        }
    }.call;
}

fn wrapTrim(comptime func: anytype) NativeFn {
    return struct {
        fn call(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
            const self = interp(ctx);
            var scratch = std.heap.ArenaAllocator.init(allocator);
            defer scratch.deinit();
            const aa = scratch.allocator();
            const s = try toVocaStr(self, aa, arg(args, 0));
            const ws = try toOptVocaStr(self, aa, arg(args, 1));
            const out = try func(aa, s, ws);
            return self.gcNewString(out);
        }
    }.call;
}

// ============================================================================
// Chaining (`Voca.chain(subject)`)
// ============================================================================

fn getChainProto(self: *Interpreter, hint_obj: JSValue) anyerror!JSValue {
    if (hint_obj.tag() == .object) {
        if (hint_obj.asObject().value.get(KEY_CHAIN_PROTO)) |p| return p;
    }
    if (self.global_env.get("Voca")) |voca_obj| {
        if (voca_obj.tag() == .object) {
            if (voca_obj.asObject().value.get(KEY_CHAIN_PROTO)) |p| return p;
        }
    }
    return self.throwError(.type_error, "Voca chain prototype unavailable", .{});
}

fn newChainObject(self: *Interpreter, chain_proto: JSValue, owned_val: JSValue) anyerror!JSValue {
    var obj = try self.ordinaryObject();
    errdefer obj.deinit();
    try self.setOwnedPrototype(obj, chain_proto);
    try obj.asObject().value.defineProperty(KEY_CHAIN_PROTO, chain_proto.retain(), slot_attrs);
    obj.asObject().value.defineProperty(KEY_CHAIN_VAL, owned_val, slot_attrs) catch |err| {
        owned_val.deinit();
        return err;
    };
    return obj;
}

fn requireChainValue(self: *Interpreter, this_value: JSValue) anyerror!JSValue {
    if (this_value.tag() != .object) {
        return self.throwError(.type_error, "Method called on incompatible VocaChain receiver", .{});
    }
    return this_value.asObject().value.get(KEY_CHAIN_VAL) orelse {
        return self.throwError(.type_error, "Method called on incompatible VocaChain receiver", .{});
    };
}

fn vocaChain(ctx: *anyopaque, _: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    const proto = try getChainProto(self, this_value);
    const subject = arg(args, 0);
    return newChainObject(self, proto, subject.retain());
}

fn chainValue(ctx: *anyopaque, _: Allocator, this_value: JSValue, _: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    const val = try requireChainValue(self, this_value);
    return val.retain();
}

fn chainThru(ctx: *anyopaque, _: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    const cur = try requireChainValue(self, this_value);
    const proto = try getChainProto(self, this_value);
    const fn_val = arg(args, 0);
    if (!property_desc.isCallable(fn_val)) {
        return self.throwError(.type_error, "Voca.chain().thru expects a function", .{});
    }
    const next_val = try self.callValue(fn_val, JSValue.UNDEFINED, &.{cur}, "thru");
    return newChainObject(self, proto, next_val);
}

fn makeChainMethod(comptime target: NativeFn) NativeFn {
    return struct {
        fn call(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
            const self = interp(ctx);
            const cur = try requireChainValue(self, this_value);
            const proto = try getChainProto(self, this_value);
            var fwd: std.ArrayList(JSValue) = .empty;
            defer fwd.deinit(allocator);
            try fwd.ensureTotalCapacity(allocator, args.len + 1);
            fwd.appendAssumeCapacity(cur);
            for (args) |a| fwd.appendAssumeCapacity(a);
            const res = try target(ctx, allocator, JSValue.UNDEFINED, fwd.items);
            return newChainObject(self, proto, res);
        }
    }.call;
}

// ============================================================================
// Case
// ============================================================================

fn vocaCapitalize(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();
    const s = try toVocaStr(self, aa, arg(args, 0));
    const rest_lower = arg(args, 1).toBoolean();
    return self.gcNewString(try zvoca.capitalize(aa, s, rest_lower));
}

fn vocaTitleCase(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();
    const s = try toVocaStr(self, aa, arg(args, 0));
    const ns_val = arg(args, 1);

    var no_split: ?[]const []const u8 = null;
    if (!ns_val.isUndefined() and !ns_val.isNull()) {
        if (!try isArrayValue(self, ns_val)) {
            return self.throwError(.type_error, "titleCase noSplit must be an array of strings", .{});
        }
        const len_v = try self.getProperty(ns_val, "length");
        defer len_v.deinit();
        const len = try builtin_helpers.toLength(self, len_v);
        const list = try aa.alloc([]const u8, len);
        var i: usize = 0;
        while (i < len) : (i += 1) {
            var kbuf: [32]u8 = undefined;
            const k = std.fmt.bufPrint(&kbuf, "{d}", .{i}) catch unreachable;
            const el = try self.getProperty(ns_val, k);
            defer el.deinit();
            list[i] = try aa.dupe(u8, try toVocaStr(self, aa, el));
        }
        no_split = list;
    }

    return self.gcNewString(try zvoca.titleCase(aa, s, no_split));
}

// ============================================================================
// Chop
// ============================================================================

fn vocaCharAt(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();
    const s = try toVocaStr(self, aa, arg(args, 0));
    const pos = try toIsize(self, arg(args, 1), 0);
    return self.gcNewString(try zvoca.charAt(aa, s, pos));
}

fn vocaCodePointAt(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const s = try toVocaStr(self, scratch.allocator(), arg(args, 0));
    const pos = try toIsize(self, arg(args, 1), 0);
    const cp = zvoca.codePointAt(s, pos) orelse return JSValue.UNDEFINED;
    return JSValue.fromNumber(@floatFromInt(cp));
}

fn vocaFirst(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();
    const s = try toVocaStr(self, aa, arg(args, 0));
    const len = try toOptUsize(self, arg(args, 1));
    return self.gcNewString(try zvoca.first(aa, s, len));
}

fn vocaLast(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();
    const s = try toVocaStr(self, aa, arg(args, 0));
    const len = try toOptUsize(self, arg(args, 1));
    return self.gcNewString(try zvoca.last(aa, s, len));
}

fn vocaGraphemeAt(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();
    const s = try toVocaStr(self, aa, arg(args, 0));
    const pos = try toOptUsize(self, arg(args, 1));
    return self.gcNewString(try zvoca.graphemeAt(aa, s, pos));
}

fn vocaSlice(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();
    const s = try toVocaStr(self, aa, arg(args, 0));
    const start = try toIsize(self, arg(args, 1), 0);
    const end = try toOptIsize(self, arg(args, 2));
    return self.gcNewString(try zvoca.slice(aa, s, start, end));
}

fn vocaSubstr(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();
    const s = try toVocaStr(self, aa, arg(args, 0));
    const start = try toIsize(self, arg(args, 1), 0);
    const len = try toOptUsize(self, arg(args, 2));
    return self.gcNewString(try zvoca.substr(aa, s, start, len));
}

fn vocaSubstring(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();
    const s = try toVocaStr(self, aa, arg(args, 0));
    const start = try toIsize(self, arg(args, 1), 0);
    const end = try toOptIsize(self, arg(args, 2));
    return self.gcNewString(try zvoca.substring(aa, s, start, end));
}

fn vocaTruncate(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();
    const s = try toVocaStr(self, aa, arg(args, 0));
    const len = try toUsize(self, arg(args, 1), s.len);
    const end_str = try toOptVocaStr(self, aa, arg(args, 2));
    return self.gcNewString(try zvoca.truncate(aa, s, len, end_str));
}

fn vocaPrune(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();
    const s = try toVocaStr(self, aa, arg(args, 0));
    const len = try toUsize(self, arg(args, 1), s.len);
    const end_str = try toOptVocaStr(self, aa, arg(args, 2));
    return self.gcNewString(try zvoca.prune(aa, s, len, end_str));
}

// ============================================================================
// Count
// ============================================================================

fn vocaCountSubstrings(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();
    const s = try toVocaStr(self, aa, arg(args, 0));
    const sub = try toVocaStr(self, aa, arg(args, 1));
    return JSValue.fromNumber(@floatFromInt(zvoca.countSubstrings(s, sub)));
}

fn vocaCountWords(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();
    const s = try toVocaStr(self, aa, arg(args, 0));
    const pat = try toOptPatternStr(self, aa, arg(args, 1));
    return JSValue.fromNumber(@floatFromInt(try zvoca.countWords(aa, s, pat)));
}

fn vocaCountWhere(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();
    const s = try toVocaStr(self, aa, arg(args, 0));
    const pred = arg(args, 1);
    if (!property_desc.isCallable(pred)) {
        return self.throwError(.type_error, "Voca.countWhere predicate must be a function", .{});
    }
    const this_arg = arg(args, 2);

    const PredCtx = struct {
        interp_ptr: *Interpreter,
        fn_val: JSValue,
        this_val: JSValue,

        fn invoke(c: *@This(), cp_bytes: []const u8) anyerror!bool {
            const ch_js = try c.interp_ptr.gcNewString(cp_bytes);
            defer ch_js.deinit();
            const r = try c.interp_ptr.callValue(c.fn_val, c.this_val, &.{ch_js}, "predicate");
            defer r.deinit();
            return r.toBoolean();
        }
    };

    var pctx = PredCtx{ .interp_ptr = self, .fn_val = pred, .this_val = this_arg };
    const total = try zvoca.countWhereWithCtx(s, &pctx, PredCtx.invoke);
    return JSValue.fromNumber(@floatFromInt(total));
}

// ============================================================================
// Format (`sprintf`, `vprintf`)
// ============================================================================

fn jsToFormatArg(self: *Interpreter, aa: Allocator, v: JSValue) anyerror!zvoca.FormatArg {
    if (v.isBool()) return .{ .boolean = v.asBool() };
    if (v.isNumber()) {
        const n = v.asNumber();
        if (std.math.isFinite(n) and @trunc(n) == n and n >= -9007199254740991.0 and n <= 9007199254740991.0) {
            return .{ .integer = @intFromFloat(n) };
        }
        return .{ .float = n };
    }
    if (v.isString()) return .{ .string = v.asString().value.slice() };
    if (v.isUndefined() or v.isNull()) return .{ .string = "" };
    return .{ .string = try self.toDisplayStringJS(aa, v) };
}

fn formatWithSlice(self: *Interpreter, aa: Allocator, fmt_str: []const u8, fargs: []const zvoca.FormatArg) anyerror!JSValue {
    const out = zvoca.sprintfSlice(aa, fmt_str, fargs) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return self.throwError(.range_error, "Voca format error: {s}", .{@errorName(err)}),
    };
    return self.gcNewString(out);
}

fn vocaSprintf(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();

    const fmt_str = try toVocaStr(self, aa, arg(args, 0));
    const rest = if (args.len > 1) args[1..] else &[_]JSValue{};
    const fargs = try aa.alloc(zvoca.FormatArg, rest.len);
    for (rest, 0..) |v, i| {
        fargs[i] = try jsToFormatArg(self, aa, v);
    }
    return formatWithSlice(self, aa, fmt_str, fargs);
}

fn vocaVprintf(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();

    const fmt_str = try toVocaStr(self, aa, arg(args, 0));
    const list_v = arg(args, 1);
    if (list_v.isUndefined() or list_v.isNull()) {
        return formatWithSlice(self, aa, fmt_str, &.{});
    }
    if (!try isArrayValue(self, list_v)) {
        return self.throwError(.type_error, "Voca.vprintf replacements must be an array", .{});
    }
    const len_v = try self.getProperty(list_v, "length");
    defer len_v.deinit();
    const len = try builtin_helpers.toLength(self, len_v);
    const fargs = try aa.alloc(zvoca.FormatArg, len);
    var i: usize = 0;
    while (i < len) : (i += 1) {
        var kbuf: [32]u8 = undefined;
        const k = std.fmt.bufPrint(&kbuf, "{d}", .{i}) catch unreachable;
        const el = try self.getProperty(list_v, k);
        defer el.deinit();
        fargs[i] = try jsToFormatArg(self, aa, el);
    }
    return formatWithSlice(self, aa, fmt_str, fargs);
}

// ============================================================================
// Index
// ============================================================================

fn vocaIndexOf(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();
    const s = try toVocaStr(self, aa, arg(args, 0));
    const sub = try toVocaStr(self, aa, arg(args, 1));
    const pos = try toOptIsize(self, arg(args, 2));
    return JSValue.fromNumber(@floatFromInt(zvoca.indexOf(s, sub, pos)));
}

fn vocaLastIndexOf(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();
    const s = try toVocaStr(self, aa, arg(args, 0));
    const sub = try toVocaStr(self, aa, arg(args, 1));
    const pos = try toOptIsize(self, arg(args, 2));
    return JSValue.fromNumber(@floatFromInt(zvoca.lastIndexOf(s, sub, pos)));
}

fn vocaSearch(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();
    const s = try toVocaStr(self, aa, arg(args, 0));
    const pat = try toPatternStr(self, aa, arg(args, 1));
    return JSValue.fromNumber(@floatFromInt(try zvoca.search(aa, s, pat)));
}

// ============================================================================
// Manipulate
// ============================================================================

fn vocaInsert(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();
    const s = try toVocaStr(self, aa, arg(args, 0));
    const to_ins = try toVocaStr(self, aa, arg(args, 1));
    const pos = try toUsize(self, arg(args, 2), 0);
    return self.gcNewString(try zvoca.insert(aa, s, to_ins, pos));
}

fn vocaRepeat(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();
    const s = try toVocaStr(self, aa, arg(args, 0));
    const times = try toIsize(self, arg(args, 1), 1);
    const out = zvoca.repeat(aa, s, times) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return self.throwError(.range_error, "Voca.repeat count must be non-negative", .{}),
    };
    return self.gcNewString(out);
}

fn vocaReplace(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();
    const s = try toVocaStr(self, aa, arg(args, 0));
    const pat = try toPatternStr(self, aa, arg(args, 1));
    const repl = try toVocaStr(self, aa, arg(args, 2));
    return self.gcNewString(try zvoca.replace(aa, s, pat, repl));
}

fn vocaReplaceAll(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();
    const s = try toVocaStr(self, aa, arg(args, 0));
    const pat = try toPatternStr(self, aa, arg(args, 1));
    const repl = try toVocaStr(self, aa, arg(args, 2));
    return self.gcNewString(try zvoca.replaceAll(aa, s, pat, repl));
}

fn vocaSplice(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();
    const s = try toVocaStr(self, aa, arg(args, 0));
    const start = try toUsize(self, arg(args, 1), 0);
    const del_count = try toOptUsize(self, arg(args, 2));
    const repl = try toOptVocaStr(self, aa, arg(args, 3));
    return self.gcNewString(try zvoca.splice(aa, s, start, del_count, repl));
}

fn vocaTr(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();
    const s = try toVocaStr(self, aa, arg(args, 0));
    const from_v = arg(args, 1);

    // Support voca.js object-map overload: `Voca.tr(str, { a: 'A', hello: 'hi' })`
    if (builtin_helpers.isObjectLike(from_v) and !from_v.isString()) {
        const keys = try object_builtins.ownEnumerableKeys(@ptrCast(self), aa, from_v);
        const Pair = struct { k: []const u8, v: []const u8 };
        var pairs: std.ArrayList(Pair) = .empty;
        for (keys) |k| {
            if (isInternalKey(k) or k.len == 0) continue;
            const val_js = try self.getProperty(from_v, k);
            defer val_js.deinit();
            const val_s = try aa.dupe(u8, try toVocaStr(self, aa, val_js));
            try pairs.append(aa, .{ .k = try aa.dupe(u8, k), .v = val_s });
        }
        // Longest key first (matches voca.js map-replacement semantics).
        std.mem.sort(Pair, pairs.items, {}, struct {
            fn gt(_: void, a: Pair, b: Pair) bool {
                return a.k.len > b.k.len;
            }
        }.gt);
        var out: std.ArrayList(u8) = .empty;
        var pos: usize = 0;
        while (pos < s.len) {
            var matched = false;
            for (pairs.items) |p| {
                if (std.mem.startsWith(u8, s[pos..], p.k)) {
                    try out.appendSlice(aa, p.v);
                    pos += p.k.len;
                    matched = true;
                    break;
                }
            }
            if (!matched) {
                try out.append(aa, s[pos]);
                pos += 1;
            }
        }
        return self.gcNewString(out.items);
    }

    const from_s = try toVocaStr(self, aa, from_v);
    const to_s = try toVocaStr(self, aa, arg(args, 2));
    return self.gcNewString(try zvoca.tr(aa, s, from_s, to_s));
}

fn vocaWordWrap(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();
    const s = try toVocaStr(self, aa, arg(args, 0));

    var width: ?usize = null;
    var newline_str: ?[]const u8 = null;
    var cut: ?bool = null;

    const second = arg(args, 1);
    if (builtin_helpers.isObjectLike(second) and !second.isString()) {
        const w_v = try self.getProperty(second, "width");
        defer w_v.deinit();
        width = try toOptUsize(self, w_v);

        const nl_v = try self.getProperty(second, "newLine");
        defer nl_v.deinit();
        newline_str = try toOptVocaStr(self, aa, nl_v);

        const cut_v = try self.getProperty(second, "cut");
        defer cut_v.deinit();
        if (!cut_v.isUndefined() and !cut_v.isNull()) cut = cut_v.toBoolean();
    } else {
        width = try toOptUsize(self, second);
        newline_str = try toOptVocaStr(self, aa, arg(args, 2));
        const cut_v = arg(args, 3);
        if (!cut_v.isUndefined() and !cut_v.isNull()) cut = cut_v.toBoolean();
    }

    return self.gcNewString(try zvoca.wordWrap(aa, s, width, newline_str, cut));
}

// ============================================================================
// Query
// ============================================================================

fn vocaIsString(_: *anyopaque, _: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    return JSValue.fromBool(arg(args, 0).isString());
}

fn vocaMatches(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();
    const s = try toVocaStr(self, aa, arg(args, 0));
    const pat = try toPatternStr(self, aa, arg(args, 1));
    return JSValue.fromBool(try zvoca.matches(aa, s, pat));
}

fn vocaEndsWith(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();
    const s = try toVocaStr(self, aa, arg(args, 0));
    const end_s = try toVocaStr(self, aa, arg(args, 1));
    const pos = try toOptIsize(self, arg(args, 2));
    return JSValue.fromBool(zvoca.endsWith(s, end_s, pos));
}

fn vocaIncludes(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();
    const s = try toVocaStr(self, aa, arg(args, 0));
    const sub = try toVocaStr(self, aa, arg(args, 1));
    const pos = try toOptIsize(self, arg(args, 2));
    return JSValue.fromBool(zvoca.includes(s, sub, pos));
}

fn vocaStartsWith(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();
    const s = try toVocaStr(self, aa, arg(args, 0));
    const prefix = try toVocaStr(self, aa, arg(args, 1));
    const pos = try toOptIsize(self, arg(args, 2));
    return JSValue.fromBool(zvoca.startsWith(s, prefix, pos));
}

// ============================================================================
// Split
// ============================================================================

fn vocaCodePoints(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();
    const s = try toVocaStr(self, aa, arg(args, 0));
    const cps = try zvoca.codePoints(aa, s);

    var arr = try self.gcNewArray();
    errdefer arr.deinit();
    for (cps) |cp| {
        _ = try arr.asArray().value.push(JSValue.fromNumber(@floatFromInt(cp)));
    }
    return arr;
}

fn vocaSplit(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();
    const s = try toVocaStr(self, aa, arg(args, 0));
    const sep = try toOptPatternStr(self, aa, arg(args, 1));
    const limit = try toOptUsize(self, arg(args, 2));
    const parts = try zvoca.split(aa, s, sep, limit);
    return ownedSliceToJSArray(self, parts);
}

fn vocaWords(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();
    const s = try toVocaStr(self, aa, arg(args, 0));
    const pat = try toOptPatternStr(self, aa, arg(args, 1));
    const items = try zvoca.words(aa, s, pat);
    return ownedSliceToJSArray(self, items);
}

// ============================================================================
// Strip
// ============================================================================

fn vocaStripTags(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();
    const s = try toVocaStr(self, aa, arg(args, 0));
    const allow_v = arg(args, 1);

    var allowed: ?[]const u8 = null;
    if (!allow_v.isUndefined() and !allow_v.isNull()) {
        if (try isArrayValue(self, allow_v)) {
            // voca.js accepts array of tag names like ['b', 'a'] -> "<b><a>"
            const len_v = try self.getProperty(allow_v, "length");
            defer len_v.deinit();
            const len = try builtin_helpers.toLength(self, len_v);
            var buf: std.ArrayList(u8) = .empty;
            var i: usize = 0;
            while (i < len) : (i += 1) {
                var kbuf: [32]u8 = undefined;
                const k = std.fmt.bufPrint(&kbuf, "{d}", .{i}) catch unreachable;
                const el = try self.getProperty(allow_v, k);
                defer el.deinit();
                const tag = try toVocaStr(self, aa, el);
                if (tag.len > 0 and tag[0] == '<') {
                    try buf.appendSlice(aa, tag);
                } else {
                    try buf.append(aa, '<');
                    try buf.appendSlice(aa, tag);
                    try buf.append(aa, '>');
                }
            }
            allowed = buf.items;
        } else {
            allowed = try toVocaStr(self, aa, allow_v);
        }
    }

    return self.gcNewString(try zvoca.stripTags(aa, s, allowed));
}
