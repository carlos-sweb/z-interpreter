//! Native `ParseArgs` global class/namespace (compiled in only when `-Dargs=true`).
//!
//! When `-Dargs=false` (the default), `install()` is a compile-time no-op and
//! `z-args` is neither fetched nor linked, keeping `z-interpreter` 100% pure
//! ECMA-262 for Test262 and minimal builds.
//!
//! When `-Dargs=true`, installs `ParseArgs` supporting all 4 tiers of `z-args`:
//! - **Tier 1 (`Simple`)**: `ParseArgs.simple(argv, specs)` — POSIX/GNU
//!   `getopt_long`-style pull tokenizer via `zargs.Simple.SliceParser`.
//! - **Tier 2 (`Builder`)**: `new ParseArgs(bannerOrOpts?)` with fluent methods
//!   `.banner()`, `.stopAtPositional()`, `.flag()`, `.option()`, `.requires()`,
//!   `.conflicts()`, `.parse(argv)`, `.usage()` via `zargs.Builder.Parser`.
//! - **Tier 3 (`Declarative` / `Schema`)**: `ParseArgs.parse(argv, schema)` and
//!   `ParseArgs.usage(schema)` — typed parsing (`boolean`/`string`/`int`/`number`/
//!   `enum`), kebab-case derivation, `--no-<flag>` negation, `multiple`, ordered
//!   positionals + `rest`, `requires`/`conflicts`, via `zargs.Schema`.
//! - **Tier 4 (`Commands`)**: `ParseArgs.resolve(argv, tree)`,
//!   `ParseArgs.run(argv, tree)`, and `ParseArgs.commandUsage(tree[, path])`
//!   via `zargs.Commands` + optional Tier 3 schema parsing per subcommand.

const std = @import("std");
const Allocator = std.mem.Allocator;
const build_options = @import("build_options");
const zvalue = @import("zvalue");
const zargs = if (build_options.enable_args) @import("zargs") else void;
const JSValue = zvalue.JSValue;

const interpreter_mod = @import("interpreter.zig");
const Interpreter = interpreter_mod.Interpreter;
const native_helpers = @import("native_helpers.zig");
const builtin_helpers = @import("builtin_helpers.zig");
const property_desc = @import("property_desc.zig");
const object_builtins = @import("object_builtins.zig");
const regex_builtins = @import("regex_builtins.zig");

const interp = native_helpers.interp;
const arg = native_helpers.arg;
const installBuiltin = builtin_helpers.installBuiltin;

const method_attrs = zvalue.PropertyDescriptor{ .writable = true, .enumerable = false, .configurable = true };
const tag_attrs = zvalue.PropertyDescriptor{ .writable = false, .enumerable = false, .configurable = true };
const slot_attrs = zvalue.PropertyDescriptor{ .writable = true, .enumerable = false, .configurable = false };

const KEY_BANNER = "\x00pa_banner";
const KEY_STOP = "\x00pa_stop";
const KEY_SPECS = "\x00pa_specs";
const KEY_REQUIRES = "\x00pa_requires";
const KEY_CONFLICTS = "\x00pa_conflicts";

/// Installs the native `ParseArgs` global when `-Dargs=true`; no-op when false.
pub fn install(self: *Interpreter) !void {
    if (comptime !build_options.enable_args) return;

    const ctor = try installBuiltin(self, .{
        .name = "ParseArgs",
        .ctor = .{ .arity = 0, .call = parseArgsConstructor, .constructable = true },
        .statics = &.{
            .{ .name = "simple", .value = .{ .method = .{ .call = staticSimple, .arity = 2 } } },
            .{ .name = "parse", .value = .{ .method = .{ .call = staticParse, .arity = 2 } } },
            .{ .name = "usage", .value = .{ .method = .{ .call = staticUsage, .arity = 1 } } },
            .{ .name = "resolve", .value = .{ .method = .{ .call = staticResolve, .arity = 2 } } },
            .{ .name = "run", .value = .{ .method = .{ .call = staticRun, .arity = 2 } } },
            .{ .name = "commandUsage", .value = .{ .method = .{ .call = staticCommandUsage, .arity = 1 } } },
        },
    });

    const proto = try self.functionPrototype(ctor);
    if (self.protos.object.tag() == .object) {
        try proto.asObject().value.setPrototype(&self.protos.object.asObject().value);
    }
    try proto.asObject().value.defineProperty("constructor", ctor.retain(), method_attrs);

    try proto.asObject().value.defineProperty("banner", try native_helpers.native(self, "banner", 1, builderBanner), method_attrs);
    try proto.asObject().value.defineProperty("stopAtPositional", try native_helpers.native(self, "stopAtPositional", 1, builderStopAtPositional), method_attrs);
    try proto.asObject().value.defineProperty("flag", try native_helpers.native(self, "flag", 2, builderFlag), method_attrs);
    try proto.asObject().value.defineProperty("option", try native_helpers.native(self, "option", 2, builderOption), method_attrs);
    try proto.asObject().value.defineProperty("requires", try native_helpers.native(self, "requires", 2, builderRequires), method_attrs);
    try proto.asObject().value.defineProperty("conflicts", try native_helpers.native(self, "conflicts", 2, builderConflicts), method_attrs);
    try proto.asObject().value.defineProperty("parse", try native_helpers.native(self, "parse", 1, builderParse), method_attrs);
    try proto.asObject().value.defineProperty("usage", try native_helpers.native(self, "usage", 0, builderUsage), method_attrs);

    const tag_key = try regex_builtins.wellKnownKey(self, "toStringTag");
    defer self.gc_allocator.free(tag_key);
    try proto.asObject().value.defineProperty(tag_key, try self.gcNewString("ParseArgs"), tag_attrs);
}

// ============================================================================
// Shared JS <-> Zig helpers & structured CLI Error builder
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

fn throwArgsError(
    self: *Interpreter,
    code: []const u8,
    msg: []const u8,
    field: ?[]const u8,
    option_str: ?[]const u8,
    raw: ?[]const u8,
    related: ?[]const u8,
) anyerror {
    var o = try self.gcNewObject();
    var owned = true;
    errdefer if (owned) o.deinit();
    if (self.protos.@"error".tag() == .object) {
        try o.asObject().value.setPrototype(&self.protos.@"error".asObject().value);
    }
    o.asObject().value.is_error_data = true;
    const hidden = zvalue.PropertyDescriptor{ .writable = true, .enumerable = false, .configurable = true };
    try o.asObject().value.defineProperty("message", try self.gcNewString(msg), hidden);
    try o.asObject().value.set("code", try self.gcNewString(code));
    if (field) |f| try o.asObject().value.set("field", try self.gcNewString(f));
    if (option_str) |opt| try o.asObject().value.set("option", try self.gcNewString(opt));
    if (raw) |r| try o.asObject().value.set("raw", try self.gcNewString(r));
    if (related) |rel| try o.asObject().value.set("related", try self.gcNewString(rel));
    owned = false;
    return self.throwValue(o);
}

fn coerceArgv(self: *Interpreter, arena: Allocator, argv_val: JSValue) anyerror![]const []const u8 {
    if (!try isArrayValue(self, argv_val)) {
        return self.throwError(.type_error, "argv must be an array of strings", .{});
    }
    const len_v = try self.getProperty(argv_val, "length");
    defer len_v.deinit();
    const len = try builtin_helpers.toLength(self, len_v);

    const out = try arena.alloc([]const u8, len);
    var i: usize = 0;
    while (i < len) : (i += 1) {
        var kbuf: [32]u8 = undefined;
        const k = std.fmt.bufPrint(&kbuf, "{d}", .{i}) catch unreachable;
        const item = try self.getProperty(argv_val, k);
        defer item.deinit();
        if (!item.isString()) {
            return self.throwError(.type_error, "argv must contain only strings", .{});
        }
        out[i] = try arena.dupe(u8, item.asString().value.slice());
    }
    return out;
}

fn getOptStringProp(self: *Interpreter, arena: Allocator, obj: JSValue, key: []const u8, prop_label: []const u8) anyerror!?[]const u8 {
    const v = try self.getProperty(obj, key);
    defer v.deinit();
    if (v.isUndefined() or v.isNull()) return null;
    if (!v.isString()) return self.throwError(.type_error, "{s} must be a string", .{prop_label});
    return try arena.dupe(u8, v.asString().value.slice());
}

fn getOptCharProp(self: *Interpreter, obj: JSValue, key: []const u8, prop_label: []const u8) anyerror!?u8 {
    const v = try self.getProperty(obj, key);
    defer v.deinit();
    if (v.isUndefined() or v.isNull()) return null;
    if (!v.isString()) return self.throwError(.type_error, "{s} must be a single-character string", .{prop_label});
    const s = v.asString().value.slice();
    if (s.len != 1) return self.throwError(.range_error, "{s} must be a single ASCII character", .{prop_label});
    return s[0];
}

fn getOptBoolProp(self: *Interpreter, obj: JSValue, key: []const u8, default_val: bool) anyerror!bool {
    const v = try self.getProperty(obj, key);
    defer v.deinit();
    if (v.isUndefined()) return default_val;
    return v.toBoolean();
}

fn setOptChar(self: *Interpreter, obj: JSValue, key: []const u8, v: ?u8) !void {
    if (v) |c| try obj.asObject().value.set(key, try self.gcNewString(&[_]u8{c}));
}

fn setOptStr(self: *Interpreter, obj: JSValue, key: []const u8, v: ?[]const u8) !void {
    if (v) |s| try obj.asObject().value.set(key, try self.gcNewString(s));
}

fn formatOptionLabel(arena: Allocator, short: ?u8, long: ?[]const u8, raw: ?[]const u8) !?[]const u8 {
    if (long) |l| return try std.fmt.allocPrint(arena, "--{s}", .{l});
    if (short) |s| return try std.fmt.allocPrint(arena, "-{c}", .{s});
    return raw;
}

// ============================================================================
// Tier 1: ParseArgs.simple(argv, specs)
// ============================================================================

fn staticSimple(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = this_value;
    if (comptime !build_options.enable_args) unreachable;
    const self = interp(ctx);

    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();

    const argv = try coerceArgv(self, aa, arg(args, 0));
    const specs_val = arg(args, 1);
    if (!try isArrayValue(self, specs_val)) {
        return self.throwError(.type_error, "specs must be an array", .{});
    }
    const len_v = try self.getProperty(specs_val, "length");
    defer len_v.deinit();
    const slen = try builtin_helpers.toLength(self, len_v);

    const specs = try aa.alloc(zargs.Simple.OptionSpec, slen);
    var i: usize = 0;
    while (i < slen) : (i += 1) {
        var kbuf: [32]u8 = undefined;
        const k = std.fmt.bufPrint(&kbuf, "{d}", .{i}) catch unreachable;
        const item = try self.getProperty(specs_val, k);
        defer item.deinit();
        if (!builtin_helpers.isObjectLike(item)) {
            return self.throwError(.type_error, "each spec must be an object", .{});
        }
        var spec: zargs.Simple.OptionSpec = .{};
        spec.short = try getOptCharProp(self, item, "short", "spec.short");
        spec.long = try getOptStringProp(self, aa, item, "long", "spec.long");
        if (spec.short == null and spec.long == null) {
            return self.throwError(.type_error, "spec needs at least one of short or long", .{});
        }
        if (try getOptStringProp(self, aa, item, "kind", "spec.kind")) |kind_s| {
            if (std.mem.eql(u8, kind_s, "value")) {
                spec.kind = .value;
            } else if (std.mem.eql(u8, kind_s, "flag")) {
                spec.kind = .flag;
            } else {
                return self.throwError(.range_error, "spec.kind must be \"flag\" or \"value\"", .{});
            }
        }
        specs[i] = spec;
    }

    var parser = zargs.Simple.SliceParser.init(argv, specs);
    var tokens = try self.gcNewArray();
    errdefer tokens.deinit();
    while (true) {
        const tok = parser.next();
        if (tok == .end) break;
        const tok_obj = try simpleTokenToJSValue(self, tok);
        _ = tokens.asArray().value.push(tok_obj) catch |err| {
            tok_obj.deinit();
            return err;
        };
    }
    return tokens;
}

fn simpleTokenToJSValue(self: *Interpreter, tok: zargs.Simple.Token) anyerror!JSValue {
    var obj = try self.ordinaryObject();
    errdefer obj.deinit();
    switch (tok) {
        .flag => |f| {
            try obj.asObject().value.set("type", try self.gcNewString("flag"));
            try setOptChar(self, obj, "short", f.short);
            try setOptStr(self, obj, "long", f.long);
        },
        .option => |o| {
            try obj.asObject().value.set("type", try self.gcNewString("option"));
            try setOptChar(self, obj, "short", o.short);
            try setOptStr(self, obj, "long", o.long);
            try obj.asObject().value.set("value", try self.gcNewString(o.value));
        },
        .positional => |p| {
            try obj.asObject().value.set("type", try self.gcNewString("positional"));
            try obj.asObject().value.set("value", try self.gcNewString(p));
        },
        .unknown_option => |u| {
            try obj.asObject().value.set("type", try self.gcNewString("unknownOption"));
            try setOptChar(self, obj, "short", u.short);
            try setOptStr(self, obj, "long", u.long);
        },
        .missing_value => |m| {
            try obj.asObject().value.set("type", try self.gcNewString("missingValue"));
            try setOptChar(self, obj, "short", m.short);
            try setOptStr(self, obj, "long", m.long);
        },
        .unexpected_value => |uv| {
            try obj.asObject().value.set("type", try self.gcNewString("unexpectedValue"));
            try setOptChar(self, obj, "short", uv.short);
            try setOptStr(self, obj, "long", uv.long);
            try obj.asObject().value.set("value", try self.gcNewString(uv.value));
        },
        .end => unreachable,
    }
    return obj;
}

// ============================================================================
// Tier 2: new ParseArgs(bannerOrOpts?) fluent Builder
// ============================================================================

fn requireBuilderThis(self: *Interpreter, this_value: JSValue) anyerror!JSValue {
    if (this_value.tag() != .object or this_value.asObject().value.getOwnRecord(KEY_SPECS) == null) {
        return self.throwError(.type_error, "Method called on incompatible ParseArgs receiver", .{});
    }
    return this_value;
}

fn parseArgsConstructor(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    if (comptime !build_options.enable_args) unreachable;
    const self = interp(ctx);
    if (self.construct_target != ctx or this_value.tag() != .object) {
        return self.throwError(.type_error, "Constructor ParseArgs requires 'new'", .{});
    }

    var banner_slice: []const u8 = "";
    var banner_owned: ?[]u8 = null;
    defer if (banner_owned) |b| allocator.free(b);
    var stop_pos = false;

    const first = arg(args, 0);
    if (first.isString()) {
        banner_slice = first.asString().value.slice();
    } else if (builtin_helpers.isObjectLike(first)) {
        const b_v = try self.getProperty(first, "banner");
        defer b_v.deinit();
        if (!b_v.isUndefined() and !b_v.isNull()) {
            banner_owned = try self.toDisplayStringJS(allocator, b_v);
            banner_slice = banner_owned.?;
        }
        stop_pos = try getOptBoolProp(self, first, "stopAtPositional", false);
    } else if (!first.isUndefined() and !first.isNull()) {
        return self.throwError(.type_error, "ParseArgs constructor expects a banner string or options object", .{});
    }

    const obj = &this_value.asObject().value;
    try obj.defineProperty(KEY_BANNER, try self.gcNewString(banner_slice), slot_attrs);
    try obj.defineProperty(KEY_STOP, JSValue.fromBool(stop_pos), slot_attrs);
    try obj.defineProperty(KEY_SPECS, try self.gcNewArray(), slot_attrs);
    try obj.defineProperty(KEY_REQUIRES, try self.gcNewArray(), slot_attrs);
    try obj.defineProperty(KEY_CONFLICTS, try self.gcNewArray(), slot_attrs);

    return this_value.retain();
}

fn builderBanner(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    const recv = try requireBuilderThis(self, this_value);
    const text = try self.toDisplayStringJS(allocator, arg(args, 0));
    defer allocator.free(text);
    try recv.asObject().value.set(KEY_BANNER, try self.gcNewString(text));
    return recv.retain();
}

fn builderStopAtPositional(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    const self = interp(ctx);
    const recv = try requireBuilderThis(self, this_value);
    const enabled = if (args.len == 0) true else arg(args, 0).toBoolean();
    try recv.asObject().value.set(KEY_STOP, JSValue.fromBool(enabled));
    return recv.retain();
}

fn builderAddSpec(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue, is_option: bool) anyerror!JSValue {
    const self = interp(ctx);
    const recv = try requireBuilderThis(self, this_value);

    const name_v = arg(args, 0);
    if (!name_v.isString() or name_v.asString().value.slice().len == 0) {
        return self.throwError(.type_error, "option/flag name must be a non-empty string", .{});
    }
    const name_str = name_v.asString().value.slice();
    const opts_v = arg(args, 1);

    var entry = try self.ordinaryObject();
    errdefer entry.deinit();
    try entry.asObject().value.set("name", try self.gcNewString(name_str));
    try entry.asObject().value.set("kind", try self.gcNewString(if (is_option) "value" else "flag"));

    var has_short = false;
    var has_long = false;

    if (builtin_helpers.isObjectLike(opts_v)) {
        if (try getOptCharProp(self, opts_v, "short", "opts.short")) |sc| {
            try entry.asObject().value.set("short", try self.gcNewString(&[_]u8{sc}));
            has_short = true;
        }
        const long_v = try self.getProperty(opts_v, "long");
        defer long_v.deinit();
        if (!long_v.isUndefined() and !long_v.isNull()) {
            if (!long_v.isString()) return self.throwError(.type_error, "opts.long must be a string", .{});
            try entry.asObject().value.set("long", try self.gcNewString(long_v.asString().value.slice()));
            has_long = true;
        }
        const help_v = try self.getProperty(opts_v, "help");
        defer help_v.deinit();
        if (!help_v.isUndefined() and !help_v.isNull()) {
            const hs = try self.toDisplayStringJS(allocator, help_v);
            defer allocator.free(hs);
            try entry.asObject().value.set("help", try self.gcNewString(hs));
        }
        const vn_v = try self.getProperty(opts_v, "valueName");
        defer vn_v.deinit();
        if (!vn_v.isUndefined() and !vn_v.isNull()) {
            const vns = try self.toDisplayStringJS(allocator, vn_v);
            defer allocator.free(vns);
            try entry.asObject().value.set("valueName", try self.gcNewString(vns));
        }
    } else if (!opts_v.isUndefined() and !opts_v.isNull()) {
        return self.throwError(.type_error, "opts must be an object", .{});
    }

    // If neither short nor long was specified, default `long` to kebab-case of `name`.
    if (!has_short and !has_long) {
        const kebab = try zargs.Schema.kebabAlloc(allocator, name_str);
        defer allocator.free(kebab);
        try entry.asObject().value.set("long", try self.gcNewString(kebab));
    }

    const specs_arr = recv.asObject().value.get(KEY_SPECS).?;
    _ = specs_arr.asArray().value.push(entry) catch |err| {
        return err;
    };
    return recv.retain();
}

fn builderFlag(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    return builderAddSpec(ctx, allocator, this_value, args, false);
}

fn builderOption(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    return builderAddSpec(ctx, allocator, this_value, args, true);
}

fn builderAddRule(ctx: *anyopaque, this_value: JSValue, args: []const JSValue, slot_key: []const u8) anyerror!JSValue {
    const self = interp(ctx);
    const recv = try requireBuilderThis(self, this_value);
    const a_v = arg(args, 0);
    const b_v = arg(args, 1);
    if (!a_v.isString() or !b_v.isString()) {
        return self.throwError(.type_error, "rule arguments must be option name strings", .{});
    }
    var pair = try self.gcNewArray();
    errdefer pair.deinit();
    _ = try pair.asArray().value.push(try self.gcNewString(a_v.asString().value.slice()));
    _ = try pair.asArray().value.push(try self.gcNewString(b_v.asString().value.slice()));
    const list_arr = recv.asObject().value.get(slot_key).?;
    _ = try list_arr.asArray().value.push(pair);
    return recv.retain();
}

fn builderRequires(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    return builderAddRule(ctx, this_value, args, KEY_REQUIRES);
}

fn builderConflicts(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    return builderAddRule(ctx, this_value, args, KEY_CONFLICTS);
}

fn buildZigBuilder(aa: Allocator, recv: JSValue) !zargs.Builder.Parser {
    var parser = zargs.Builder.Parser.init(aa);
    const obj = &recv.asObject().value;

    if (obj.get(KEY_BANNER)) |bv| {
        if (bv.isString()) parser.setBanner(try aa.dupe(u8, bv.asString().value.slice()));
    }
    if (obj.get(KEY_STOP)) |sv| {
        parser.setStopAtPositional(sv.toBoolean());
    }
    if (obj.get(KEY_SPECS)) |specs_v| {
        for (specs_v.asArray().value.toSlice()) |item| {
            const so = &item.asObject().value;
            const name = try aa.dupe(u8, so.get("name").?.asString().value.slice());
            const is_val = std.mem.eql(u8, so.get("kind").?.asString().value.slice(), "value");
            const short: ?u8 = if (so.get("short")) |sv| sv.asString().value.slice()[0] else null;
            const long: ?[]const u8 = if (so.get("long")) |lv| try aa.dupe(u8, lv.asString().value.slice()) else null;
            const help: []const u8 = if (so.get("help")) |hv| try aa.dupe(u8, hv.asString().value.slice()) else "";
            const value_name: []const u8 = if (so.get("valueName")) |vv| try aa.dupe(u8, vv.asString().value.slice()) else "VALUE";
            const spec = zargs.Builder.Spec{
                .name = name,
                .short = short,
                .long = long,
                .help = help,
                .value_name = value_name,
            };
            if (is_val) {
                try parser.addOption(spec);
            } else {
                try parser.addFlag(spec);
            }
        }
    }
    if (obj.get(KEY_REQUIRES)) |req_v| {
        for (req_v.asArray().value.toSlice()) |pair| {
            const sl = pair.asArray().value.toSlice();
            try parser.requires(try aa.dupe(u8, sl[0].asString().value.slice()), try aa.dupe(u8, sl[1].asString().value.slice()));
        }
    }
    if (obj.get(KEY_CONFLICTS)) |conf_v| {
        for (conf_v.asArray().value.toSlice()) |pair| {
            const sl = pair.asArray().value.toSlice();
            try parser.conflicts(try aa.dupe(u8, sl[0].asString().value.slice()), try aa.dupe(u8, sl[1].asString().value.slice()));
        }
    }
    return parser;
}

fn builderUsage(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = args;
    const self = interp(ctx);
    const recv = try requireBuilderThis(self, this_value);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();

    var parser = try buildZigBuilder(aa, recv);
    const text = try parser.usageAlloc(aa);
    return self.gcNewString(text);
}

fn builderParse(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    const recv = try requireBuilderThis(self, this_value);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();

    const argv = try coerceArgv(self, aa, arg(args, 0));
    var parser = try buildZigBuilder(aa, recv);

    var diag: zargs.Builder.Diagnostics = .{};
    var res = parser.parseSlice(aa, argv, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnknownOption => {
            const opt = try formatOptionLabel(aa, diag.short, diag.long, diag.raw);
            const msg = if (opt) |o| try std.fmt.allocPrint(aa, "Unknown option '{s}'", .{o}) else "Unknown option";
            return throwArgsError(self, "UNKNOWN_OPTION", msg, null, opt, diag.raw, null);
        },
        error.MissingValue => {
            const opt = try formatOptionLabel(aa, diag.short, diag.long, diag.raw);
            const msg = if (opt) |o| try std.fmt.allocPrint(aa, "Option '{s}' requires a value", .{o}) else "Missing option value";
            return throwArgsError(self, "MISSING_VALUE", msg, null, opt, diag.raw, null);
        },
        error.UnexpectedValue => {
            const opt = try formatOptionLabel(aa, diag.short, diag.long, diag.raw);
            const msg = if (opt) |o| try std.fmt.allocPrint(aa, "Flag '{s}' does not take a value", .{o}) else "Unexpected option value";
            return throwArgsError(self, "UNEXPECTED_VALUE", msg, null, opt, diag.raw, null);
        },
        error.MissingRequirement => {
            const msg = try std.fmt.allocPrint(aa, "Option '{s}' requires '{s}'", .{ diag.name orelse "", diag.related orelse "" });
            return throwArgsError(self, "MISSING_REQUIREMENT", msg, diag.name, null, null, diag.related);
        },
        error.ConflictingOptions => {
            const msg = try std.fmt.allocPrint(aa, "Option '{s}' conflicts with '{s}'", .{ diag.name orelse "", diag.related orelse "" });
            return throwArgsError(self, "CONFLICTING_OPTIONS", msg, diag.name, null, null, diag.related);
        },
    };
    defer res.deinit(aa);

    var out = try self.ordinaryObject();
    errdefer out.deinit();

    var flags_obj = try self.ordinaryObject();
    out.asObject().value.set("flags", flags_obj) catch |err| {
        flags_obj.deinit();
        return err;
    };
    var options_obj = try self.ordinaryObject();
    out.asObject().value.set("options", options_obj) catch |err| {
        options_obj.deinit();
        return err;
    };
    var pos_arr = try self.gcNewArray();
    out.asObject().value.set("positionals", pos_arr) catch |err| {
        pos_arr.deinit();
        return err;
    };

    for (parser.specs.items) |sp| {
        if (sp.kind == .flag) {
            try flags_obj.asObject().value.set(sp.name, JSValue.fromBool(res.flag(sp.name)));
        } else if (res.option(sp.name)) |val_s| {
            try options_obj.asObject().value.set(sp.name, try self.gcNewString(val_s));
        }
    }
    for (res.positionals.items) |p| {
        _ = try pos_arr.asArray().value.push(try self.gcNewString(p));
    }

    return out;
}

// ============================================================================
// Tier 3: ParseArgs.parse(argv, schema) & ParseArgs.usage(schema)
// ============================================================================

fn parseValueType(self: *Interpreter, raw: []const u8) anyerror!zargs.Schema.ValueType {
    if (std.mem.eql(u8, raw, "boolean") or std.mem.eql(u8, raw, "bool")) return .boolean;
    if (std.mem.eql(u8, raw, "string")) return .string;
    if (std.mem.eql(u8, raw, "int") or std.mem.eql(u8, raw, "integer")) return .int;
    if (std.mem.eql(u8, raw, "number") or std.mem.eql(u8, raw, "float")) return .float;
    if (std.mem.eql(u8, raw, "enum")) return .@"enum";
    return self.throwError(.range_error, "Unknown schema value type '{s}'", .{raw});
}

fn coerceDefaultValue(self: *Interpreter, aa: Allocator, vt: zargs.Schema.ValueType, v: JSValue, label: []const u8) anyerror!?zargs.Schema.DefaultValue {
    if (v.isUndefined()) return null;
    return switch (vt) {
        .boolean => {
            if (!v.isBool()) return self.throwError(.type_error, "default for '{s}' must be a boolean", .{label});
            return .{ .boolean = v.asBool() };
        },
        .string, .@"enum" => {
            if (!v.isString()) return self.throwError(.type_error, "default for '{s}' must be a string", .{label});
            return .{ .string = try aa.dupe(u8, v.asString().value.slice()) };
        },
        .int => {
            if (!v.isNumber()) return self.throwError(.type_error, "default for '{s}' must be an integer", .{label});
            const n = v.asNumber();
            if (!std.math.isFinite(n) or @trunc(n) != n) return self.throwError(.range_error, "default for '{s}' must be a finite integer", .{label});
            return .{ .int = @intFromFloat(n) };
        },
        .float => {
            if (!v.isNumber()) return self.throwError(.type_error, "default for '{s}' must be a number", .{label});
            const n = v.asNumber();
            if (!std.math.isFinite(n)) return self.throwError(.range_error, "default for '{s}' must be finite", .{label});
            return .{ .float = n };
        },
    };
}

fn coerceChoices(self: *Interpreter, aa: Allocator, obj: JSValue) anyerror![]const []const u8 {
    const cv = try self.getProperty(obj, "choices");
    defer cv.deinit();
    if (cv.isUndefined() or cv.isNull()) return &.{};
    if (!try isArrayValue(self, cv)) return self.throwError(.type_error, "choices must be an array of strings", .{});
    const len_v = try self.getProperty(cv, "length");
    defer len_v.deinit();
    const len = try builtin_helpers.toLength(self, len_v);
    const out = try aa.alloc([]const u8, len);
    var i: usize = 0;
    while (i < len) : (i += 1) {
        var kbuf: [32]u8 = undefined;
        const k = std.fmt.bufPrint(&kbuf, "{d}", .{i}) catch unreachable;
        const el = try self.getProperty(cv, k);
        defer el.deinit();
        if (!el.isString()) return self.throwError(.type_error, "choices must contain only strings", .{});
        out[i] = try aa.dupe(u8, el.asString().value.slice());
    }
    return out;
}

fn coerceRules(self: *Interpreter, aa: Allocator, obj: JSValue, prop_name: []const u8) anyerror![]const zargs.Schema.Rule {
    const rv = try self.getProperty(obj, prop_name);
    defer rv.deinit();
    if (rv.isUndefined() or rv.isNull()) return &.{};
    if (!try isArrayValue(self, rv)) return self.throwError(.type_error, "{s} must be an array of [a, b] pairs", .{prop_name});
    const len_v = try self.getProperty(rv, "length");
    defer len_v.deinit();
    const len = try builtin_helpers.toLength(self, len_v);
    const out = try aa.alloc(zargs.Schema.Rule, len);
    var i: usize = 0;
    while (i < len) : (i += 1) {
        var kbuf: [32]u8 = undefined;
        const k = std.fmt.bufPrint(&kbuf, "{d}", .{i}) catch unreachable;
        const pair = try self.getProperty(rv, k);
        defer pair.deinit();
        if (!try isArrayValue(self, pair)) return self.throwError(.type_error, "each rule must be a [a, b] string pair", .{});
        const a_v = try self.getProperty(pair, "0");
        defer a_v.deinit();
        const b_v = try self.getProperty(pair, "1");
        defer b_v.deinit();
        if (!a_v.isString() or !b_v.isString()) return self.throwError(.type_error, "each rule must be a [a, b] string pair", .{});
        out[i] = .{
            .a = try aa.dupe(u8, a_v.asString().value.slice()),
            .b = try aa.dupe(u8, b_v.asString().value.slice()),
        };
    }
    return out;
}

fn coerceSchema(self: *Interpreter, aa: Allocator, schema_val: JSValue) anyerror!zargs.Schema.Schema {
    if (!builtin_helpers.isObjectLike(schema_val)) {
        return self.throwError(.type_error, "schema must be an object", .{});
    }

    var schema = zargs.Schema.Schema{};
    if (try getOptStringProp(self, aa, schema_val, "banner", "schema.banner")) |b| {
        schema.banner = b;
    }
    schema.stop_at_first_positional = try getOptBoolProp(self, schema_val, "stopAtPositional", false);

    // Flags / options map (`schema.flags` or alias `schema.options`)
    const flags_v = blk: {
        const f = try self.getProperty(schema_val, "flags");
        if (!f.isUndefined() and !f.isNull()) break :blk f;
        f.deinit();
        break :blk try self.getProperty(schema_val, "options");
    };
    defer flags_v.deinit();

    if (!flags_v.isUndefined() and !flags_v.isNull()) {
        if (!builtin_helpers.isObjectLike(flags_v)) {
            return self.throwError(.type_error, "schema.flags must be an object", .{});
        }
        const keys = try object_builtins.ownEnumerableKeys(@ptrCast(self), aa, flags_v);
        var flist: std.ArrayList(zargs.Schema.FlagSpec) = .empty;
        for (keys) |k| {
            if (isInternalKey(k)) continue;
            const fv = try self.getProperty(flags_v, k);
            defer fv.deinit();
            if (!builtin_helpers.isObjectLike(fv)) {
                return self.throwError(.type_error, "flag specification for '{s}' must be an object", .{k});
            }
            var spec = zargs.Schema.FlagSpec{
                .name = try aa.dupe(u8, k),
            };
            if (try getOptStringProp(self, aa, fv, "type", "flag.type")) |ts| {
                spec.value_type = try parseValueType(self, ts);
            }
            spec.short = try getOptCharProp(self, fv, "short", "flag.short");
            spec.long = try getOptStringProp(self, aa, fv, "long", "flag.long");
            if (try getOptStringProp(self, aa, fv, "help", "flag.help")) |hs| spec.help = hs;
            if (try getOptStringProp(self, aa, fv, "valueName", "flag.valueName")) |vns| spec.value_name = vns;
            spec.required = try getOptBoolProp(self, fv, "required", false);
            spec.multiple = try getOptBoolProp(self, fv, "multiple", false);
            spec.choices = try coerceChoices(self, aa, fv);
            const def_v = try self.getProperty(fv, "default");
            defer def_v.deinit();
            spec.default = try coerceDefaultValue(self, aa, spec.value_type, def_v, k);
            try flist.append(aa, spec);
        }
        schema.flags = flist.items;
    }

    // Positionals array (`schema.positionals`)
    const pos_v = try self.getProperty(schema_val, "positionals");
    defer pos_v.deinit();
    if (!pos_v.isUndefined() and !pos_v.isNull()) {
        if (!try isArrayValue(self, pos_v)) {
            return self.throwError(.type_error, "schema.positionals must be an array", .{});
        }
        const len_v = try self.getProperty(pos_v, "length");
        defer len_v.deinit();
        const plen = try builtin_helpers.toLength(self, len_v);
        const plist = try aa.alloc(zargs.Schema.PositionalSpec, plen);
        var i: usize = 0;
        while (i < plen) : (i += 1) {
            var kbuf: [32]u8 = undefined;
            const k = std.fmt.bufPrint(&kbuf, "{d}", .{i}) catch unreachable;
            const pv = try self.getProperty(pos_v, k);
            defer pv.deinit();
            if (!builtin_helpers.isObjectLike(pv)) {
                return self.throwError(.type_error, "each positional spec must be an object", .{});
            }
            const pname = try getOptStringProp(self, aa, pv, "name", "positional.name") orelse {
                return self.throwError(.type_error, "positional spec requires a 'name' string", .{});
            };
            var pspec = zargs.Schema.PositionalSpec{ .name = pname };
            if (try getOptStringProp(self, aa, pv, "type", "positional.type")) |ts| {
                pspec.value_type = try parseValueType(self, ts);
            }
            if (try getOptStringProp(self, aa, pv, "help", "positional.help")) |hs| pspec.help = hs;
            pspec.required = try getOptBoolProp(self, pv, "required", false);
            pspec.rest = try getOptBoolProp(self, pv, "rest", false);
            pspec.choices = try coerceChoices(self, aa, pv);
            const def_v = try self.getProperty(pv, "default");
            defer def_v.deinit();
            pspec.default = try coerceDefaultValue(self, aa, pspec.value_type, def_v, pname);
            plist[i] = pspec;
        }
        schema.positionals = plist;
    }

    schema.requires = try coerceRules(self, aa, schema_val, "requires");
    schema.conflicts = try coerceRules(self, aa, schema_val, "conflicts");
    return schema;
}

fn parsedValueToJS(self: *Interpreter, pv: zargs.Schema.ParsedValue) anyerror!JSValue {
    return switch (pv) {
        .boolean => |b| JSValue.fromBool(b),
        .string => |s| try self.gcNewString(s),
        .int => |iv| JSValue.fromNumber(@floatFromInt(iv)),
        .float => |fv| JSValue.fromNumber(fv),
        .list => |items| blk: {
            var arr = try self.gcNewArray();
            errdefer arr.deinit();
            for (items) |it| {
                const jv = try parsedValueToJS(self, it);
                _ = arr.asArray().value.push(jv) catch |err| {
                    jv.deinit();
                    return err;
                };
            }
            break :blk arr;
        },
    };
}

fn throwSchemaError(self: *Interpreter, aa: Allocator, err: zargs.Schema.Error, diag: zargs.Schema.Diagnostics) anyerror {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidSchema => self.throwError(.type_error, "Invalid ParseArgs schema (field '{s}')", .{diag.field orelse ""}),
        error.UnknownOption => {
            const opt = try formatOptionLabel(aa, diag.short, diag.long, diag.raw);
            const msg = if (opt) |o| try std.fmt.allocPrint(aa, "Unknown option '{s}'", .{o}) else "Unknown option";
            return throwArgsError(self, "UNKNOWN_OPTION", msg, diag.field, opt, diag.raw, null);
        },
        error.MissingValue => {
            const opt = try formatOptionLabel(aa, diag.short, diag.long, diag.raw);
            const msg = if (opt) |o| try std.fmt.allocPrint(aa, "Option '{s}' requires a value", .{o}) else "Missing option value";
            return throwArgsError(self, "MISSING_VALUE", msg, diag.field, opt, diag.raw, null);
        },
        error.UnexpectedValue => {
            const opt = try formatOptionLabel(aa, diag.short, diag.long, diag.raw);
            const msg = if (opt) |o| try std.fmt.allocPrint(aa, "Flag '{s}' does not take a value", .{o}) else "Unexpected option value";
            return throwArgsError(self, "UNEXPECTED_VALUE", msg, diag.field, opt, diag.raw, null);
        },
        error.InvalidValue => {
            const msg = try std.fmt.allocPrint(aa, "Invalid value '{s}' for '{s}'", .{ diag.raw orelse "", diag.field orelse "" });
            return throwArgsError(self, "INVALID_VALUE", msg, diag.field, try formatOptionLabel(aa, diag.short, diag.long, null), diag.raw, null);
        },
        error.MissingRequiredFlag => {
            const msg = try std.fmt.allocPrint(aa, "Missing required flag '{s}'", .{diag.field orelse ""});
            return throwArgsError(self, "MISSING_REQUIRED_FLAG", msg, diag.field, try formatOptionLabel(aa, diag.short, diag.long, null), null, null);
        },
        error.MissingRequiredPositional => {
            const msg = try std.fmt.allocPrint(aa, "Missing required positional argument '{s}'", .{diag.field orelse ""});
            return throwArgsError(self, "MISSING_REQUIRED_POSITIONAL", msg, diag.field, null, null, null);
        },
        error.TooManyPositionals => {
            const msg = try std.fmt.allocPrint(aa, "Unexpected positional argument '{s}'", .{diag.raw orelse ""});
            return throwArgsError(self, "TOO_MANY_POSITIONALS", msg, null, null, diag.raw, null);
        },
        error.MissingRequirement => {
            const msg = try std.fmt.allocPrint(aa, "Option '{s}' requires '{s}'", .{ diag.field orelse "", diag.related orelse "" });
            return throwArgsError(self, "MISSING_REQUIREMENT", msg, diag.field, null, null, diag.related);
        },
        error.ConflictingOptions => {
            const msg = try std.fmt.allocPrint(aa, "Option '{s}' conflicts with '{s}'", .{ diag.field orelse "", diag.related orelse "" });
            return throwArgsError(self, "CONFLICTING_OPTIONS", msg, diag.field, null, null, diag.related);
        },
    };
}

fn schemaResultToJS(self: *Interpreter, schema: zargs.Schema.Schema, res: *const zargs.Schema.Result) anyerror!JSValue {
    var out = try self.ordinaryObject();
    errdefer out.deinit();

    var values_obj = try self.ordinaryObject();
    out.asObject().value.set("values", values_obj) catch |err| {
        values_obj.deinit();
        return err;
    };
    for (schema.flags) |f| {
        if (res.get(f.name)) |pv| {
            const jv = try parsedValueToJS(self, pv);
            values_obj.asObject().value.set(f.name, jv) catch |err| {
                jv.deinit();
                return err;
            };
        }
    }

    var pos_obj = try self.ordinaryObject();
    out.asObject().value.set("positionals", pos_obj) catch |err| {
        pos_obj.deinit();
        return err;
    };
    for (schema.positionals) |ps| {
        if (res.getPositional(ps.name)) |pv| {
            const jv = try parsedValueToJS(self, pv);
            pos_obj.asObject().value.set(ps.name, jv) catch |err| {
                jv.deinit();
                return err;
            };
        }
    }

    var rest_arr = try self.gcNewArray();
    out.asObject().value.set("rest", rest_arr) catch |err| {
        rest_arr.deinit();
        return err;
    };
    for (res.rest.items) |s| {
        _ = try rest_arr.asArray().value.push(try self.gcNewString(s));
    }

    var raw_arr = try self.gcNewArray();
    out.asObject().value.set("rawPositionals", raw_arr) catch |err| {
        raw_arr.deinit();
        return err;
    };
    for (res.raw_positionals.items) |s| {
        _ = try raw_arr.asArray().value.push(try self.gcNewString(s));
    }

    return out;
}

fn staticParse(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = this_value;
    if (comptime !build_options.enable_args) unreachable;
    const self = interp(ctx);

    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();

    const argv = try coerceArgv(self, aa, arg(args, 0));
    const schema = try coerceSchema(self, aa, arg(args, 1));

    var diag: zargs.Schema.Diagnostics = .{};
    var res = zargs.Schema.parseSlice(schema, aa, argv, &diag) catch |err| {
        return throwSchemaError(self, aa, err, diag);
    };
    defer res.deinit(aa);

    return schemaResultToJS(self, schema, &res);
}

fn staticUsage(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = this_value;
    if (comptime !build_options.enable_args) unreachable;
    const self = interp(ctx);

    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();

    const schema = try coerceSchema(self, aa, arg(args, 0));
    const text = try zargs.Schema.usageAlloc(schema, aa);
    return self.gcNewString(text);
}

// ============================================================================
// Tier 4: ParseArgs.resolve / ParseArgs.run / ParseArgs.commandUsage
// ============================================================================

const JsCommandTable = struct {
    nodes: std.ArrayList(JSValue) = .empty,

    fn deinit(self: *JsCommandTable, aa: Allocator) void {
        for (self.nodes.items) |v| v.deinit();
        self.nodes.deinit(aa);
    }
};

fn buildCommandTree(self: *Interpreter, aa: Allocator, table: *JsCommandTable, node_val: JSValue, depth: u32) anyerror!zargs.Commands.Command {
    if (depth > 64) return self.throwError(.range_error, "Command tree nesting depth exceeded", .{});
    if (!builtin_helpers.isObjectLike(node_val)) {
        return self.throwError(.type_error, "command node must be an object", .{});
    }

    const idx = table.nodes.items.len;
    try table.nodes.append(aa, node_val.retain());

    const name = try getOptStringProp(self, aa, node_val, "name", "command.name") orelse "";
    const alias = try getOptStringProp(self, aa, node_val, "alias", "command.alias");
    const help = try getOptStringProp(self, aa, node_val, "help", "command.help") orelse "";

    const children_v = blk: {
        const c = try self.getProperty(node_val, "commands");
        if (!c.isUndefined() and !c.isNull()) break :blk c;
        c.deinit();
        break :blk try self.getProperty(node_val, "children");
    };
    defer children_v.deinit();

    var children: []const zargs.Commands.Command = &.{};
    if (!children_v.isUndefined() and !children_v.isNull()) {
        if (!try isArrayValue(self, children_v)) {
            return self.throwError(.type_error, "command.commands must be an array", .{});
        }
        const len_v = try self.getProperty(children_v, "length");
        defer len_v.deinit();
        const clen = try builtin_helpers.toLength(self, len_v);
        const carr = try aa.alloc(zargs.Commands.Command, clen);
        var i: usize = 0;
        while (i < clen) : (i += 1) {
            var kbuf: [32]u8 = undefined;
            const k = std.fmt.bufPrint(&kbuf, "{d}", .{i}) catch unreachable;
            const ch_v = try self.getProperty(children_v, k);
            defer ch_v.deinit();
            carr[i] = try buildCommandTree(self, aa, table, ch_v, depth + 1);
        }
        children = carr;
    }

    return .{
        .name = name,
        .alias = alias,
        .help = help,
        .children = children,
        .user_data = idx,
    };
}

fn formatCommandUsage(self: *Interpreter, aa: Allocator, cmd: zargs.Commands.Command, js_node: JSValue) anyerror![]const u8 {
    const explicit_banner = try getOptStringProp(self, aa, js_node, "banner", "command.banner");
    const banner = explicit_banner orelse if (cmd.name.len > 0)
        try std.fmt.allocPrint(aa, "Usage: {s} <command>", .{cmd.name})
    else
        "Usage: <command>";

    if (cmd.children.len > 0) {
        return try zargs.Commands.usageAlloc(cmd, aa, banner);
    }
    const schema = try coerceSchema(self, aa, js_node);
    var s = schema;
    if (s.banner.len == 0) s.banner = banner;
    return try zargs.Schema.usageAlloc(s, aa);
}

fn staticResolve(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = this_value;
    if (comptime !build_options.enable_args) unreachable;
    const self = interp(ctx);

    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();

    const argv = try coerceArgv(self, aa, arg(args, 0));
    var table = JsCommandTable{};
    defer table.deinit(aa);

    const root_cmd = try buildCommandTree(self, aa, &table, arg(args, 1), 0);
    const resolved = try zargs.Commands.resolveSliceWithPath(&root_cmd, aa, argv);
    const matched_js = table.nodes.items[resolved.command.user_data];
    const usage_text = try formatCommandUsage(self, aa, resolved.command.*, matched_js);

    var out = try self.ordinaryObject();
    errdefer out.deinit();
    try out.asObject().value.set("command", try self.gcNewString(resolved.command.name));

    var path_arr = try self.gcNewArray();
    out.asObject().value.set("path", path_arr) catch |err| {
        path_arr.deinit();
        return err;
    };
    for (resolved.path) |seg| {
        _ = try path_arr.asArray().value.push(try self.gcNewString(seg));
    }

    var rem_arr = try self.gcNewArray();
    out.asObject().value.set("args", rem_arr) catch |err| {
        rem_arr.deinit();
        return err;
    };
    for (resolved.remaining) |a| {
        _ = try rem_arr.asArray().value.push(try self.gcNewString(a));
    }

    try out.asObject().value.set("node", matched_js.retain());
    try out.asObject().value.set("usage", try self.gcNewString(usage_text));
    return out;
}

fn staticRun(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = this_value;
    if (comptime !build_options.enable_args) unreachable;
    const self = interp(ctx);

    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();

    const argv = try coerceArgv(self, aa, arg(args, 0));
    var table = JsCommandTable{};
    defer table.deinit(aa);

    const root_cmd = try buildCommandTree(self, aa, &table, arg(args, 1), 0);
    const resolved = try zargs.Commands.resolveSliceWithPath(&root_cmd, aa, argv);
    const matched_js = table.nodes.items[resolved.command.user_data];

    const action_v = try self.getProperty(matched_js, "action");
    defer action_v.deinit();
    if (!property_desc.isCallable(action_v)) {
        const msg = try std.fmt.allocPrint(aa, "Missing subcommand for '{s}'", .{resolved.command.name});
        return throwArgsError(self, "MISSING_SUBCOMMAND", msg, resolved.command.name, null, if (resolved.remaining.len > 0) resolved.remaining[0] else null, null);
    }

    const usage_text = try formatCommandUsage(self, aa, resolved.command.*, matched_js);

    // If the matched node declares schema fields (`flags`/`options`/`positionals`/`requires`/`conflicts`),
    // parse remaining args with Tier 3 `zargs.Schema` automatically!
    const schema = try coerceSchema(self, aa, matched_js);
    const has_schema = schema.flags.len > 0 or schema.positionals.len > 0 or schema.requires.len > 0 or schema.conflicts.len > 0;

    var ctx_obj = try self.ordinaryObject();
    defer ctx_obj.deinit();

    try ctx_obj.asObject().value.set("command", try self.gcNewString(resolved.command.name));

    var path_arr = try self.gcNewArray();
    ctx_obj.asObject().value.set("path", path_arr) catch |err| {
        path_arr.deinit();
        return err;
    };
    for (resolved.path) |seg| {
        _ = try path_arr.asArray().value.push(try self.gcNewString(seg));
    }

    var rem_arr = try self.gcNewArray();
    ctx_obj.asObject().value.set("args", rem_arr) catch |err| {
        rem_arr.deinit();
        return err;
    };
    for (resolved.remaining) |a| {
        _ = try rem_arr.asArray().value.push(try self.gcNewString(a));
    }
    try ctx_obj.asObject().value.set("usage", try self.gcNewString(usage_text));

    if (has_schema) {
        var diag: zargs.Schema.Diagnostics = .{};
        var res = zargs.Schema.parseSlice(schema, aa, resolved.remaining, &diag) catch |err| {
            return throwSchemaError(self, aa, err, diag);
        };
        defer res.deinit(aa);

        const parsed_js = try schemaResultToJS(self, schema, &res);
        defer parsed_js.deinit();
        const po = &parsed_js.asObject().value;
        try ctx_obj.asObject().value.set("values", po.get("values").?.retain());
        try ctx_obj.asObject().value.set("positionals", po.get("positionals").?.retain());
        try ctx_obj.asObject().value.set("rest", po.get("rest").?.retain());
        try ctx_obj.asObject().value.set("rawPositionals", po.get("rawPositionals").?.retain());
    } else {
        try ctx_obj.asObject().value.set("values", try self.ordinaryObject());
        try ctx_obj.asObject().value.set("positionals", try self.ordinaryObject());
        var rest_copy = try self.gcNewArray();
        ctx_obj.asObject().value.set("rest", rest_copy) catch |err| {
            rest_copy.deinit();
            return err;
        };
        for (resolved.remaining) |a| _ = try rest_copy.asArray().value.push(try self.gcNewString(a));
        var raw_copy = try self.gcNewArray();
        ctx_obj.asObject().value.set("rawPositionals", raw_copy) catch |err| {
            raw_copy.deinit();
            return err;
        };
        for (resolved.remaining) |a| _ = try raw_copy.asArray().value.push(try self.gcNewString(a));
    }

    return self.callValue(action_v, matched_js, &.{ctx_obj}, "action");
}

fn staticCommandUsage(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = this_value;
    if (comptime !build_options.enable_args) unreachable;
    const self = interp(ctx);

    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const aa = scratch.allocator();

    var table = JsCommandTable{};
    defer table.deinit(aa);

    const root_cmd = try buildCommandTree(self, aa, &table, arg(args, 0), 0);
    const path_v = arg(args, 1);

    var target_cmd = root_cmd;
    if (!path_v.isUndefined() and !path_v.isNull()) {
        const path_args = try coerceArgv(self, aa, path_v);
        const resolved = zargs.Commands.resolveSlice(&root_cmd, path_args);
        target_cmd = resolved.command.*;
    }

    const matched_js = table.nodes.items[target_cmd.user_data];
    const usage_text = try formatCommandUsage(self, aa, target_cmd, matched_js);
    return self.gcNewString(usage_text);
}
