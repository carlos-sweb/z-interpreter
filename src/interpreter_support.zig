//! Step 5 Phase C batch 6: the regex+arrayextra+boxing+coerce+native
//! grab-bag cluster -- RegExp value/state creation, the array named-own-
//! property side table, primitive-wrapper boxing, `+`/BigInt arithmetic
//! coercion helpers, and the shared native-method/proxy-trap/args-array
//! plumbing. Split out of interpreter.zig; see z-interpreter-refactor.md.

const std = @import("std");
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;
const zparser = @import("zparser");
const zregex = @import("zregex");
const zbigint = @import("zbigint");
const zbuffer = @import("zbuffer");
const zstring = @import("zstring");

const coercion = @import("coercion.zig");
const native_helpers = @import("native_helpers.zig");

const interpreter_mod = @import("interpreter.zig");
const Interpreter = interpreter_mod.Interpreter;
const RegexState = interpreter_mod.RegexState;

/// Real spec: `.flags` (and anywhere else `/source/flags` gets
/// re-derived, e.g. RegExp.prototype.toString / String(regex)) is a
/// COMPUTED property in fixed canonical order (d,g,i,m,s,u,v,y) -- NOT
/// the raw source text's own flag order (confirmed against real Node:
/// `/x/yusmigd`.flags === "dgimsuy", not "yusmigd"). Returns a slice
/// into `buf` (caller-provided, must be at least 8 bytes -- one per
/// flag).
pub fn canonicalFlags(st: *const RegexState, buf: []u8) []const u8 {
    var n: usize = 0;
    if (st.has_indices) {
        buf[n] = 'd';
        n += 1;
    }
    if (st.global) {
        buf[n] = 'g';
        n += 1;
    }
    if (st.ignore_case) {
        buf[n] = 'i';
        n += 1;
    }
    if (st.multiline) {
        buf[n] = 'm';
        n += 1;
    }
    if (st.dot_all) {
        buf[n] = 's';
        n += 1;
    }
    if (st.unicode) {
        buf[n] = 'u';
        n += 1;
    }
    if (st.unicode_sets) {
        buf[n] = 'v';
        n += 1;
    }
    if (st.sticky) {
        buf[n] = 'y';
        n += 1;
    }
    return buf[0..n];
}

/// A pattern and flags parsed and compiled: the RegexState to record
/// (owning its `source`/`flags` copies) and the z-regex program.
const CompiledRegex = struct { state: RegexState, re: zregex.Regex };

/// RegExpInitialize's validation and compilation: a bad flag, a repeated
/// flag, `u` with `v`, or a bad pattern is a catchable SyntaxError.
fn compileRegex(self: *Interpreter, pattern: []const u8, flags: []const u8) anyerror!CompiledRegex {
    const arena = self.gc_allocator;
    // Two separate dupes, so a failed second one releases the first.
    const source = try arena.dupe(u8, pattern);
    errdefer arena.free(source);
    const flags_copy = try arena.dupe(u8, flags);
    errdefer arena.free(flags_copy);
    var state: RegexState = .{
        .source = source,
        .flags = flags_copy,
        .global = false,
        .ignore_case = false,
        .multiline = false,
        .dot_all = false,
        .sticky = false,
        .unicode = false,
        .has_indices = false,
        .unicode_sets = false,
    };
    // The errdefers above fire on an error return below (invalid
    // flags/pattern) -- on success the caller takes over both dupes.
    for (flags) |f| {
        const slot: *bool = switch (f) {
            'g' => &state.global,
            'i' => &state.ignore_case,
            'm' => &state.multiline,
            's' => &state.dot_all,
            'y' => &state.sticky,
            'u' => &state.unicode,
            'd' => &state.has_indices,
            'v' => &state.unicode_sets,
            else => return self.throwError(.syntax_error, "Invalid flags supplied to RegExp constructor '{s}'", .{flags}),
        };
        // A repeated flag is a SyntaxError (RegExpInitialize step 7).
        if (slot.*) return self.throwError(.syntax_error, "Invalid flags supplied to RegExp constructor '{s}'", .{flags});
        slot.* = true;
    }
    // `u` and `v` together is a SyntaxError too.
    if (state.unicode and state.unicode_sets)
        return self.throwError(.syntax_error, "Invalid flags supplied to RegExp constructor '{s}'", .{flags});
    // The program keeps a reference to its pattern text: hand it the
    // state's own copy (it lives as long as the program), not the
    // caller's buffer.
    const re = zregex.Regex.compileWithOptions(arena, state.source, .{
        .case_insensitive = state.ignore_case,
        .multiline = state.multiline,
        .dot_all = state.dot_all,
        .sticky = state.sticky,
        .unicode = state.unicode,
        .v = state.unicode_sets,
    }) catch {
        return self.throwError(.syntax_error, "Invalid regular expression: /{s}/", .{pattern});
    };
    return .{ .state = state, .re = re };
}

/// Compiles `pattern` with `flags` into a `.regex` value and records
/// its JS-level state. A bad pattern is a catchable SyntaxError.
pub fn makeRegex(self: *Interpreter, pattern: []const u8, flags: []const u8) anyerror!JSValue {
    const arena = self.gc_allocator;
    const c = try compileRegex(self, pattern, flags);
    // Until regex_state owns them, the state's two dupes are ours.
    errdefer {
        arena.free(c.state.source);
        arena.free(c.state.flags);
    }
    const value = try JSValue.fromRegex(arena, c.re);
    errdefer value.deinit();
    try self.gcTrack(value);
    try self.regex_state.put(arena, @intFromPtr(value.asRegex()), c.state);
    if (self.current_realm != self.root_realm and self.protos.regex.isObject()) {
        try self.setOwnedPrototype(value, self.protos.regex);
    }
    return value;
}

/// RegExp.prototype.compile's RegExpInitialize on an existing RegExp: a
/// new program, source and flags in place; lastIndex (and its
/// writability) and own properties stay. On a SyntaxError nothing changes.
pub fn recompileRegex(self: *Interpreter, value: JSValue, pattern: []const u8, flags: []const u8) anyerror!void {
    const arena = self.gc_allocator;
    const c = try compileRegex(self, pattern, flags);
    const st = self.regexState(value);
    arena.free(st.source);
    arena.free(st.flags);
    value.asRegex().value.deinit();
    value.asRegex().value = c.re;
    var next = c.state;
    next.last_index = st.last_index;
    next.last_index_writable = st.last_index_writable;
    next.props = st.props;
    st.* = next;
}

/// The RegexState for a `.regex` value (always present -- every
/// `.regex` is created through makeRegex).
pub fn regexState(self: *Interpreter, value: JSValue) *RegexState {
    return self.regex_state.getPtr(@intFromPtr(value.asRegex())).?;
}

/// Stores a named own property on an array (via the array_props side
/// table) -- exec/match result arrays' index/input/groups.
pub fn setArrayExtra(self: *Interpreter, array: JSValue, key: []const u8, value: JSValue) anyerror!void {
    const arena = self.gc_allocator;
    const gop = try self.array_props.getOrPut(arena, @intFromPtr(array.asArray()));
    if (!gop.found_existing) gop.value_ptr.* = try self.gcNewObject();
    try gop.value_ptr.asObject().value.set(key, value.retain());
}

/// A named own property of an array, if any (array_props side table).
pub fn arrayExtra(self: *Interpreter, array: JSValue, key: []const u8) ?JSValue {
    const extras = self.array_props.get(@intFromPtr(array.asArray())) orelse return null;
    return extras.asObject().value.get(key);
}

/// The array's named-own-property object (array_props side table),
/// created on first use. A real `.object`, so it carries full property
/// descriptors -- lets Object.defineProperty target an array's non-index
/// named keys.
pub fn arrayPropsObject(self: *Interpreter, array: JSValue) !JSValue {
    const arena = self.gc_allocator;
    const gop = try self.array_props.getOrPut(arena, @intFromPtr(array.asArray()));
    if (!gop.found_existing) gop.value_ptr.* = try self.ordinaryObject();
    return gop.value_ptr.*;
}

pub fn temporalProps(self: *Interpreter, value: JSValue) ?JSValue {
    return self.temporal_props.get(@intFromPtr(value.asTemporal()));
}

pub fn temporalPropsObject(self: *Interpreter, value: JSValue) !JSValue {
    if (self.temporalProps(value)) |bag| return bag;
    const bag = try self.gcNewObject();
    errdefer bag.deinit();
    try self.temporal_props.put(self.gc_allocator, @intFromPtr(value.asTemporal()), bag);
    return bag;
}

/// A RegExp's own-property bag (other than `lastIndex`), if it has one.
pub fn regexProps(self: *Interpreter, re: JSValue) ?JSValue {
    return self.regexState(re).props;
}

/// The RegExp's own-property bag, created on first use: a real
/// `.object` with no prototype (lookups on it see own properties only;
/// the RegExp's inherited ones come from RegExp.prototype).
pub fn regexPropsObject(self: *Interpreter, re: JSValue) !JSValue {
    const st = self.regexState(re);
    if (st.props) |bag| return bag;
    const bag = try self.gcNewObject();
    st.props = bag;
    return bag;
}

/// Own-property bag for other boxed object types (date, error, map, set,
/// promise, array_buffer, data_view, typed_array), stored in `array_props`
/// keyed by the box pointer.
pub fn extraProps(self: *Interpreter, value: JSValue) ?JSValue {
    const addr = Interpreter.heapBoxAddress(value) orelse return null;
    return self.array_props.get(addr);
}

pub fn extraPropsObject(self: *Interpreter, value: JSValue) !JSValue {
    const addr = Interpreter.heapBoxAddress(value).?;
    const gop = try self.array_props.getOrPut(self.gc_allocator, addr);
    if (!gop.found_existing) gop.value_ptr.* = try self.gcNewObject();
    return gop.value_ptr.*;
}

/// `new String(...)`/`new Number(...)`/`new Boolean(...)`: JSValue's
/// `.object` variant has no internal-slot concept, so the wrapped
/// primitive a boxed constructor computes has nowhere to live inside
/// the object `evalNew` already created -- store it in the
/// primitive_wrapper_data side table (same shape as array_props),
/// keyed by the wrapper's Rc box pointer, and return the wrapper
/// object itself instead of the bare primitive (evalNew already
/// keeps `.object` results as-is, no changes needed there). Called
/// from inside a constructor native (globalString/globalNumber/
/// globalBoolean) with the primitive it just computed; a plain call
/// (no `new`) passes `primitive` through unchanged. Ownership: takes
/// `primitive` by value, no retain -- the constructor's own local
/// computation is the only reference, and it's either returned
/// (plain call) or moved into the table (constructed call), never
/// both. See /home/sweb/.plans/primitive-wrapper-objects.md.
pub fn boxPrimitiveIfConstructed(self: *Interpreter, ctx: *anyopaque, this_value: JSValue, primitive: JSValue) anyerror!JSValue {
    if (self.construct_target != ctx) return primitive;
    try self.primitive_wrapper_data.put(self.gc_allocator, @intFromPtr(this_value.asObject()), primitive);
    if (primitive.isString()) {
        try self.initStringWrapperProperties(this_value, primitive);
    }
    return this_value;
}

pub fn initStringWrapperProperties(self: *Interpreter, obj: JSValue, str_prim: JSValue) anyerror!void {
    if (!obj.isObject() or !str_prim.isString()) return;
    const raw = str_prim.asString().value.data;
    const len = zstring.utf16.lengthUtf16(raw);
    var buf: [32]u8 = undefined;
    var i: usize = 0;
    while (i < len) : (i += 1) {
        const ch = try zstring.access.charAt(self.gc_allocator, raw, @intCast(i));
        defer self.gc_allocator.free(ch);
        const ch_str = try self.gcNewString(ch);
        const key_str = std.fmt.bufPrint(&buf, "{d}", .{i}) catch continue;
        obj.asObject().value.defineProperty(key_str, ch_str, .{
            .writable = false,
            .enumerable = true,
            .configurable = false,
        }) catch |err| {
            ch_str.deinit();
            return err;
        };
    }
    obj.asObject().value.defineProperty("length", JSValue.fromNumber(@floatFromInt(len)), .{
        .writable = false,
        .enumerable = false,
        .configurable = false,
    }) catch |err| return err;
}

/// The primitive value boxed inside a wrapper object created via
/// `boxPrimitiveIfConstructed`, if `value` is one (primitive_wrapper_data
/// side table). Used by requireString/requireNumber/requireBoolean to
/// unwrap `new String(x)`/etc. before falling back to a TypeError.
pub fn unboxPrimitiveWrapper(self: *Interpreter, value: JSValue) ?JSValue {
    if (!value.isObject()) return null;
    return self.primitive_wrapper_data.get(@intFromPtr(value.asObject()));
}

/// `delete f.name`/`delete f.length`'s deletion state (deleted_fn_props
/// side table), defaulting to "not deleted" for a function never touched.
pub fn deletedFnProps(self: *Interpreter, fn_val: JSValue) interpreter_mod.DeletedFnProps {
    return self.deleted_fn_props.get(@intFromPtr(fn_val.asFunction())) orelse .{};
}

/// Marks one of `name`/`length` as deleted on `fn_val` (deleted_fn_props
/// side table) -- called by `deletePropertyOnValue`'s `.function` case.
pub fn markFnPropDeleted(self: *Interpreter, fn_val: JSValue, comptime field: []const u8) anyerror!void {
    const gop = try self.deleted_fn_props.getOrPut(self.gc_allocator, @intFromPtr(fn_val.asFunction()));
    if (!gop.found_existing) gop.value_ptr.* = .{};
    @field(gop.value_ptr.*, field) = true;
}

/// A shared native-method JSValue for a (type, name) pair, cached so
/// `a.push === b.push` holds like real JS prototype methods.
pub fn nativeMethod(self: *Interpreter, comptime type_prefix: []const u8, name: []const u8, arity: usize, call_fn: native_helpers.NativeFn) anyerror!JSValue {
    const arena = self.gc_allocator;
    const cache_key = try std.fmt.allocPrint(arena, type_prefix ++ ".{s}", .{name});
    // Ownership: method_cache holds its OWN retained reference,
    // independent of whatever the caller does with the one they get
    // back (every consumer, cached hit or fresh miss, gets a
    // reference they own and must eventually release -- same
    // contract as every other getter in this file). Getting this
    // wrong (as it used to be: no retain either way) meant a shared
    // cached method could be decref'd to zero by ONE holder
    // releasing its copy while method_cache -- and every OTHER
    // holder -- still pointed at it.
    if (self.method_cache.get(cache_key)) |cached| {
        self.gc_allocator.free(cache_key);
        return cached.retain();
    }
    const fn_value = try self.gcNewFunction(.{ .ctx = self, .name = name, .arity = arity, .call = call_fn });
    try self.method_cache.put(arena, cache_key, fn_value.retain());
    return fn_value;
}

/// Looks up `proxy.handler[trap_name]`; returns it if present AND
/// callable, `null` otherwise -- `null` is exactly the "no trap
/// installed, delegate to target directly" case every Proxy
/// operation falls back to. `getProperty` on the handler already
/// returns an owned (retained) value; callers of this function own
/// the returned function and must `.deinit()` it when done (a
/// `null` result has already released it).
pub fn proxyTrap(self: *Interpreter, proxy: *zvalue.Rc(zvalue.Proxy), trap_name: []const u8) anyerror!?JSValue {
    // A revoked proxy (Proxy.revocable) has a null [[ProxyHandler]].
    if (proxy.value.handler.isNull())
        return self.throwError(.type_error, "Cannot perform '{s}' on a proxy that has been revoked", .{trap_name});
    const fn_val = try self.getProperty(proxy.value.handler, trap_name);
    if (fn_val.isUndefined() or fn_val.isNull()) {
        return null;
    }
    if (!std.mem.eql(u8, fn_val.typeOf(), "function")) {
        fn_val.deinit();
        return self.throwError(.type_error, "'{s}' on proxy: trap is not a function", .{trap_name});
    }
    return fn_val;
}

/// Builds a real JS array from a native args slice -- the shape the
/// `apply`/`construct` traps' `argumentsList` parameter needs (a
/// real Array, not a raw Zig slice). Retains each item, matching
/// every other array-building site.
pub fn argsToArray(self: *Interpreter, args: []const JSValue) anyerror!JSValue {
    var arr = try self.gcNewArray();
    for (args) |a| _ = try arr.asArray().value.push(a.retain());
    return arr;
}

/// `+`'s string-concat path (ECMA-262: if either operand's
/// ToPrimitive is a String, `+` concatenates rather than adding
/// numerically) -- intercepted here, before `coercion.binaryOp`,
/// instead of living inside `coercion.binaryOp` itself (which used
/// to build the result via a raw `JSValue.newString`, invisible to
/// the GC registry -- a real, long-documented leak, since nothing
/// ever calls `gcTrack`/`deinit` on a bare expression-statement
/// result that's simply discarded). `gcNewString` needs `self`,
/// which `coercion.zig` deliberately doesn't have (same reasoning as
/// `bigintArithmetic` right below). Returns `null` when neither
/// operand is a string, so the caller falls through to
/// `coercion.binaryOp`'s plain numeric `+`.
pub fn stringConcat(self: *Interpreter, left: JSValue, right: JSValue) anyerror!?JSValue {
    if (left.isString() and right.isString()) {
        const ls = left.asString().value.data;
        const rs = right.asString().value.data;
        if (ls.len + rs.len <= 128 and zstring.utf16.mergeSurrogateBoundary(ls, rs) == null) {
            var sbuf: [128]u8 = undefined;
            @memcpy(sbuf[0..ls.len], ls);
            @memcpy(sbuf[ls.len .. ls.len + rs.len], rs);
            return try self.gcNewString(sbuf[0 .. ls.len + rs.len]);
        }
        const joined = try zstring.utf16.concatUtf8(self.gc_allocator, ls, rs);
        defer self.gc_allocator.free(joined);
        return try self.gcNewString(joined);
    }
    if (!left.isString() and !right.isString()) return null;
    const ls = try toDisplayStringJS(self, self.gc_allocator, left);
    defer self.gc_allocator.free(ls);
    const rs = try toDisplayStringJS(self, self.gc_allocator, right);
    defer self.gc_allocator.free(rs);
    const joined = try zstring.utf16.concatUtf8(self.gc_allocator, ls, rs);
    defer self.gc_allocator.free(joined);
    return try self.gcNewString(joined);
}

/// ToPrimitive's hint -- its tag name is also the exact string a
/// user-defined `[Symbol.toPrimitive]` method receives.
pub const PrimitiveHint = enum { default, number, string };

/// OrdinaryToPrimitive only ever sees "number" or "string" ("default"
/// is folded into "number" by the time it gets there).
pub const OrdinaryHint = enum { number, string };

/// ECMA-262 7.1.1 ToPrimitive: an own or inherited `[Symbol.toPrimitive]`
/// wins (called with the hint as a string; its result must be a
/// primitive), otherwise `ordinaryToPrimitive`. Dates need no special
/// case here -- `Date.prototype[Symbol.toPrimitive]` (date_builtins
/// `dateToPrimitive`) is a real method this lookup finds, and it is what
/// maps a Date's "default" hint to "string". Needs `self` (real method
/// dispatch via `getProperty`/`callValue`) -- `coercion.zig`
/// deliberately has none of that, hence its object-shaped
/// `error.NotImplemented`. Always returns an owned value.
pub fn toPrimitive(self: *Interpreter, v: JSValue, hint: PrimitiveHint) anyerror!JSValue {
    if (isPrimitiveTag(v)) return v.retain();
    if (self.symbol_to_primitive) |sym| {
        const key = try self.encodeKey(sym);
        defer self.gc_allocator.free(key);
        const exotic = try self.getProperty(v, key);
        defer exotic.deinit();
        if (!exotic.isUndefined() and !exotic.isNull()) {
            if (!exotic.isFunction() and !exotic.isProxy()) {
                return self.throwError(.type_error, "Symbol.toPrimitive is not a function", .{});
            }
            const hint_str = try self.gcNewString(@tagName(hint));
            defer hint_str.deinit();
            // A call's result may be BORROWED: `return someVar` hands back
            // the binding's own reference unretained (invokeFunctionNode
            // returns the completion value as-is). Never deinit it; retain
            // what we return. Worst case a fresh result lives until GC.
            const result = try self.callValue(exotic, v, &.{hint_str}, "[Symbol.toPrimitive]");
            if (isPrimitiveTag(result)) return result.retain();
            return self.throwError(.type_error, "Cannot convert object to primitive value", .{});
        }
    }
    return ordinaryToPrimitive(self, v, if (hint == .string) .string else .number);
}

/// ECMA-262 7.1.1.1 OrdinaryToPrimitive: hint "string" tries
/// `toString()` then `valueOf()`; "number" tries them the other way
/// round. The first one that is callable AND returns a primitive wins.
pub fn ordinaryToPrimitive(self: *Interpreter, v: JSValue, hint: OrdinaryHint) anyerror!JSValue {
    const order: [2][]const u8 = if (hint == .string) .{ "toString", "valueOf" } else .{ "valueOf", "toString" };
    for (order) |method_name| {
        const method = try self.getProperty(v, method_name);
        // `defer method.deinit()` used to be unsafe here (an ACCESSOR
        // property could hand back a value BORROWED from a getter's own
        // closure, causing a real Rc.decref-underflow crash -- see the
        // Fase 4 note in toprimitive-coercion.md and
        // ordinarytoprimitive-method-leak.md for the full history).
        // Fixed for free by uniform-ownership-contract.md's Etapa 1:
        // evalExpression's `.identifier` (the leaf that produced the
        // borrowed reference in the crashing case) now always retains,
        // so every `return` from an interpreted getter is genuinely
        // owned. Re-verified: the exact regression test that crashed
        // before (removed-symbol-wrapper-ordinary-toprimitive.js)
        // passes clean, and the full suite stays at 533/543 (same
        // known leak groups), 0 crashes.
        defer method.deinit();
        if (!method.isFunction() and !method.isProxy()) continue;
        const result = try self.callValue(method, v, &.{}, method_name);
        if (isPrimitiveTag(result)) return result.retain();
    }
    return self.throwError(.type_error, "Cannot convert object to primitive value", .{});
}

pub fn isPrimitiveTag(v: JSValue) bool {
    return switch (v.tag()) {
        .undefined, .null, .boolean, .number, .string, .bigint, .symbol => true,
        else => false,
    };
}

/// `coercion.joinElementToString`, but real ToPrimitive-aware (an element
/// with a custom `.toString()`/`.valueOf()`/`@@toPrimitive` works) --
/// z-array's `joinWith` takes this as its comptime stringify callback
/// when the context type is `*Interpreter` (Array.prototype.join/
/// toString) instead of `void` (the pure `coercion.toDisplayString`
/// caller, which can't run user code).
pub fn joinElementToStringJS(self: *Interpreter, item: JSValue, allocator: std.mem.Allocator) anyerror![]u8 {
    if (item.isUndefined() or item.isNull()) return try allocator.dupe(u8, "");
    return self.toDisplayStringJS(allocator, item);
}

/// `coercion.toDisplayString` plus a real ToPrimitive fallback for the
/// object-shaped kinds it can't handle on its own (see `toPrimitive`
/// above) -- the general-purpose ToString callers (template literals,
/// `String(x)`, `+`'s string-concat path) should reach for this
/// instead of `coercion.toDisplayString` directly.
pub fn toDisplayStringJS(self: *Interpreter, allocator: std.mem.Allocator, v: JSValue) anyerror![]u8 {
    if (v.isArray()) {
        const prim = try toPrimitive(self, v, .string);
        defer prim.deinit();
        if (prim.isSymbol()) return self.throwError(.type_error, "Cannot convert a Symbol value to a string", .{});
        return try coercion.toDisplayString(allocator, prim);
    }
    return coercion.toDisplayString(allocator, v) catch |err| switch (err) {
        error.NotImplemented => blk: {
            // Implicit ToString(Symbol) is a real TypeError (explicit
            // `String(sym)` never reaches here -- globalString handles it).
            if (v.isSymbol()) return self.throwError(.type_error, "Cannot convert a Symbol value to a string", .{});
            const prim = try toPrimitive(self, v, .string);
            defer prim.deinit();
            if (prim.isSymbol()) return self.throwError(.type_error, "Cannot convert a Symbol value to a string", .{});
            break :blk try coercion.toDisplayString(allocator, prim);
        },
        else => err,
    };
}

/// `coercion.toNumber` plus the same real-ToPrimitive fallback (hint
/// "number") that `toDisplayStringJS` gives ToString.
pub fn toNumberJS(self: *Interpreter, v: JSValue) anyerror!f64 {
    // coercion.toNumber's inferred error set is just `error.NotImplemented`
    // (no allocation in its body, unlike toDisplayString) -- a bare `catch`
    // covers it without an unreachable `else` prong.
    return coercion.toNumber(v) catch {
        if (v.isSymbol()) return self.throwError(.type_error, "Cannot convert a Symbol value to a number", .{});
        const prim = try toPrimitive(self, v, .number);
        defer prim.deinit();
        if (prim.isSymbol()) return self.throwError(.type_error, "Cannot convert a Symbol value to a number", .{});
        return try coercion.toNumber(prim);
    };
}

/// `coercion.toInt32`/`toUint32` plus the same real-ToPrimitive fallback,
/// for contexts that need a genuine ToInt32/ToUint32 (DataView setters,
/// bitwise operators via toNumericJS's ToNumber fallback) rather than
/// ToNumeric's BigInt-preserving behavior.
pub fn toUint32JS(self: *Interpreter, v: JSValue) anyerror!u32 {
    const n = try toNumberJS(self, v);
    if (std.math.isNan(n) or std.math.isInf(n) or n == 0) return 0;
    const wrapped = @mod(@trunc(n), 4294967296.0);
    return @intFromFloat(wrapped);
}

pub fn toInt32JS(self: *Interpreter, v: JSValue) anyerror!i32 {
    return @bitCast(try toUint32JS(self, v));
}

/// ECMA-262 7.1.3 ToNumeric: ToPrimitive (hint "number"), then a BigInt
/// stays a BigInt and anything else goes through ToNumber (a Symbol is a
/// TypeError). Always returns an owned `.number` or `.bigint`.
pub fn toNumericJS(self: *Interpreter, v: JSValue) anyerror!JSValue {
    if (v.isNumber()) return v;
    if (v.isBigInt()) return v.retain();
    const prim = try toPrimitive(self, v, .number);
    if (prim.isBigInt()) return prim;
    defer prim.deinit();
    if (prim.isSymbol()) return self.throwError(.type_error, "Cannot convert a Symbol value to a number", .{});
    return JSValue.fromNumber(try coercion.toNumber(prim));
}

/// `coercion.looseEquals` plus a real-ToPrimitive fallback: ECMA-262
/// Abstract Equality Comparison says that when one side is an Object
/// and the other isn't (and neither side is null/undefined), the
/// Object side is reduced via `? ToPrimitive(x)` (no hint, i.e.
/// "default") and the comparison retried -- exactly the same shape as
/// `toNumberJS`/`toDisplayStringJS` above, just plugged into equality
/// instead of ToNumber/ToString. `coercion.looseEquals` already
/// throws `error.NotImplemented` in precisely that situation (mismatched
/// tags it can't resolve on its own), so a bare catch-and-retry is
/// sufficient -- no need to duplicate its tag-dispatch logic here.
pub fn looseEqualsJS(self: *Interpreter, allocator: std.mem.Allocator, a: JSValue, b: JSValue) anyerror!bool {
    if (isPrimitiveTag(a) and !isPrimitiveTag(b) and !a.isUndefined() and !a.isNull()) {
        const pb = try toPrimitive(self, b, .default);
        defer pb.deinit();
        return try coercion.looseEquals(allocator, a, pb);
    }
    if (!isPrimitiveTag(a) and isPrimitiveTag(b) and !b.isUndefined() and !b.isNull()) {
        const pa = try toPrimitive(self, a, .default);
        defer pa.deinit();
        return try coercion.looseEquals(allocator, pa, b);
    }
    return coercion.looseEquals(allocator, a, b) catch {
        const pa = if (isPrimitiveTag(a)) a.retain() else try toPrimitive(self, a, .default);
        defer pa.deinit();
        const pb = if (isPrimitiveTag(b)) b.retain() else try toPrimitive(self, b, .default);
        defer pb.deinit();
        return try coercion.looseEquals(allocator, pa, pb);
    };
}

/// Real JS BigInt arithmetic/bitwise operators need same-type
/// enforcement (mixing BigInt and Number is a TypeError, not a
/// silent coercion) plus RangeError machinery (division by zero,
/// negative exponent) that coercion.zig's `binaryOp` deliberately
/// doesn't have (same reasoning as instanceof/in above) -- also
/// needs `gcNewBigIntValue` to keep the result GC-tracked, which
/// coercion.zig has no access to at all. Intercepted here, before
/// `coercion.binaryOp`, whenever at least one operand is a bigint.
///
/// Returns `null` for anything that should fall through to
/// `coercion.binaryOp` unchanged: neither operand is a bigint, `+`'s
/// string-concat path (handled separately by `stringConcat`, a
/// bigint operand there just needs its ToString, which
/// `coercion.toDisplayString` already handles), and every
/// relational/equality operator (`<`/`>`/`<=`/`>=`/`==`/`!=`/`===`/
/// `!==`) -- real JS allows those to mix BigInt and Number without
/// throwing, and `coercion.zig` already handles that mixing itself
/// (no throw machinery needed for a comparison).
pub fn bigintArithmetic(self: *Interpreter, op: zparser.BinaryOp, left: JSValue, right: JSValue) anyerror!?JSValue {
    const l_big = left.isBigInt();
    const r_big = right.isBigInt();
    if (!l_big and !r_big) return null;
    switch (op) {
        .add => if (left.isString() or right.isString()) return null,
        .lt, .gt, .le, .ge, .eq, .ne, .eqeqeq, .noteqeq => return null,
        .instanceof, .in => unreachable, // intercepted by the caller before this is ever reached
        else => {},
    }
    if (op == .ushr) {
        if (l_big and r_big) {
            return self.throwError(.type_error, "BigInts have no unsigned right shift, use >> instead", .{});
        }
        return self.throwError(.type_error, "Cannot mix BigInt and other types, use explicit conversions", .{});
    }
    if (!l_big or !r_big) {
        return self.throwError(.type_error, "Cannot mix BigInt and other types, use explicit conversions", .{});
    }
    const a = left.asBigInt().value;
    const b = right.asBigInt().value;
    const result: zbigint.ZBigInt = switch (op) {
        .add => zbigint.ZBigInt.add(self.gc_allocator, a, b) catch |e| return try self.bigintErr(e),
        .sub => zbigint.ZBigInt.sub(self.gc_allocator, a, b) catch |e| return try self.bigintErr(e),
        .mul => zbigint.ZBigInt.mul(self.gc_allocator, a, b) catch |e| return try self.bigintErr(e),
        .div => zbigint.ZBigInt.divTrunc(self.gc_allocator, a, b) catch |e| return try self.bigintErr(e),
        .mod => zbigint.ZBigInt.remTrunc(self.gc_allocator, a, b) catch |e| return try self.bigintErr(e),
        .pow => zbigint.ZBigInt.pow(self.gc_allocator, a, b) catch |e| return try self.bigintErr(e),
        .bitand => zbigint.ZBigInt.bitAnd(self.gc_allocator, a, b) catch |e| return try self.bigintErr(e),
        .bitor => zbigint.ZBigInt.bitOr(self.gc_allocator, a, b) catch |e| return try self.bigintErr(e),
        .bitxor => zbigint.ZBigInt.bitXor(self.gc_allocator, a, b) catch |e| return try self.bigintErr(e),
        // A negative shift count flips direction (`a << -n === a >>
        // n`), matching real JS BigInt semantics -- z-bigint's own
        // shiftLeft/shiftRight only take an unsigned `usize`.
        .shl => try self.bigintShift(a, b, true),
        .shr => try self.bigintShift(a, b, false),
        else => unreachable,
    };
    return try self.gcNewBigIntValue(result);
}

pub fn bigintShift(self: *Interpreter, a: zbigint.ZBigInt, b: zbigint.ZBigInt, left_shift: bool) anyerror!zbigint.ZBigInt {
    const amt = b.value.toInt(i64) catch return self.throwError(.range_error, "BigInt shift amount out of range", .{});
    const do_left = if (amt >= 0) left_shift else !left_shift;
    const magnitude: usize = @intCast(if (amt >= 0) amt else -amt);
    return if (do_left) zbigint.ZBigInt.shiftLeft(self.gc_allocator, a, magnitude) else zbigint.ZBigInt.shiftRight(self.gc_allocator, a, magnitude);
}

pub fn bigintErr(self: *Interpreter, e: zbigint.BigIntError) anyerror!JSValue {
    return switch (e) {
        error.DivisionByZero => self.throwError(.range_error, "Division by zero", .{}),
        error.NegativeExponent => self.throwError(.range_error, "Exponent must be positive", .{}),
        error.ExponentTooLarge, error.ResultTooLarge => self.throwError(.range_error, "Maximum BigInt size exceeded", .{}),
        error.OutOfMemory => error.OutOfMemory,
        // One-shot arithmetic owns its buffers and never parses text/numbers
        // or accepts a caller-provided radix, buffer, or aliased destination.
        error.InvalidDigits,
        error.InvalidRadix,
        error.InvalidFloat,
        error.NonIntegralFloat,
        error.BufferTooSmall,
        error.InvalidAlias,
        => unreachable,
    };
}

/// Converts a `zbuffer.BufferError` into a real, catchable
/// `RangeError` -- matches real JS: both an out-of-range byte
/// offset/length AND a misaligned TypedArray byte_offset are
/// RangeErrors, not TypeErrors.
pub fn bufferErr(self: *Interpreter, e: zbuffer.BufferError) anyerror!JSValue {
    return switch (e) {
        error.OutOfBounds => self.throwError(.range_error, "Offset is outside the bounds of the buffer", .{}),
        error.Misaligned => self.throwError(.range_error, "byte_offset is not a multiple of the element size", .{}),
        error.OutOfMemory => error.OutOfMemory,
    };
}

/// `++`/`--`'s shared "add or subtract exactly one" step -- bigint
/// stays bigint (`1n++` must not silently become a Number), anything
/// else goes through the existing ToNumber-based path unchanged.
pub fn incDecOne(self: *Interpreter, current: JSValue, increment: bool) anyerror!JSValue {
    if (current.isBigInt()) {
        var one = try zbigint.ZBigInt.fromInt(self.gc_allocator, 1);
        defer one.deinit();
        const result = if (increment)
            try zbigint.ZBigInt.add(self.gc_allocator, current.asBigInt().value, one)
        else
            try zbigint.ZBigInt.sub(self.gc_allocator, current.asBigInt().value, one);
        return try self.gcNewBigIntValue(result);
    }
    const n = try coercion.toNumber(current);
    return JSValue.fromNumber(if (increment) n + 1 else n - 1);
}
