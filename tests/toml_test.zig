const std = @import("std");
const testing = std.testing;
const zinterpreter = @import("zinterpreter");
const helpers = @import("helpers.zig");

fn tomlEnabled() bool {
    return zinterpreter.toml_bridge.isEnabled();
}

fn expectString(source: []const u8, expected: []const u8) !void {
    try helpers.runAndCheck(source, expected, struct {
        fn check(want: []const u8, r: helpers.Result) !void {
            try testing.expect(r.value.isString());
            try testing.expectEqualStrings(want, r.value.asString().value.slice());
        }
    }.check);
}

fn expectBool(source: []const u8, expected: bool) !void {
    try helpers.runAndCheck(source, expected, struct {
        fn check(want: bool, r: helpers.Result) !void {
            try testing.expect(r.value.isBool());
            try testing.expectEqual(want, r.value.asBool());
        }
    }.check);
}

test "TOML global respects -Dtoml / -Dtoml-external + stub ABI version" {
    if (!tomlEnabled()) {
        try expectString("typeof TOML", "undefined");
        try expectBool("'TOML' in globalThis", false);
        return;
    }

    try expectString("typeof TOML", "object");
    try expectString("Object.prototype.toString.call(TOML)", "[object TOML]");
    try helpers.expectNumber("TOML.parse.length", 2);
    try helpers.expectNumber("TOML.stringify.length", 1);
    try helpers.expectNumber("TOML.validate.length", 1);
    try expectBool("Object.getOwnPropertyDescriptor(globalThis, 'TOML').enumerable", false);
}

test "TOML.validate: valid and invalid TOML 1.0.0 inputs" {
    if (!tomlEnabled()) return;

    try expectBool("TOML.validate('a = 1\\n[t]\\nb = \"ok\"\\n')", true);
    try expectBool("TOML.validate('= 1')", false);
    try expectBool("TOML.validate('bad = { a = 1, }')", false);
}

test "TOML.parse: TOML 1.0.0 full feature coverage and ToString coercion" {
    if (!tomlEnabled()) return;

    try expectString(
        \\const src = `
        \\name = "z-interpreter"
        \\port = 8080
        \\hex = 0xFF
        \\banner = """
        \\hello \\
        \\   world"""
        \\raw = '''
        \\a\\b'''
        \\created = 2026-01-15T10:30:00Z
        \\spaced = 2026-01-15 10:30:00-03:00
        \\date = 2026-01-15
        \\time = 08:45:00.5
        \\[server]
        \\pool = { min = 2, max = 8 }
        \\[[workers]]
        \\name = "http"
        \\[[workers]]
        \\name = "cron"
        \\`;
        \\const d = TOML.parse(src);
        \\[d.name, d.port, d.hex, d.banner, d.raw, d.created, d.spaced, d.date, d.time, d.server.pool.max, d.workers[1].name].join("|");
    ,
        "z-interpreter|8080|255|hello world|a\\b|2026-01-15T10:30:00Z|2026-01-15T10:30:00-03:00|2026-01-15|08:45:00.5|8|cron",
    );

    // JS ToString coercion on non-string argument
    try helpers.expectNumber("TOML.parse({ toString() { return 'a = 42'; } }).a", 42);
}

test "TOML.parse: reviver callback" {
    if (!tomlEnabled()) return;

    try helpers.expectNumber(
        \\const d = TOML.parse("a = 10\nb = 20", (k, v) => typeof v === "number" ? v * 2 : v);
        \\d.a + d.b;
    ,
        60,
    );
}

test "TOML.parse: structured SyntaxError and RangeError (DepthExceeded)" {
    if (!tomlEnabled()) return;

    // 1. DUPLICATE_KEY on line 2
    try expectString(
        \\try {
        \\  TOML.parse("port = 80\nport = 90\n");
        \\  "ok";
        \\} catch (e) {
        \\  [
        \\    e instanceof SyntaxError,
        \\    e instanceof Error,
        \\    e.name,
        \\    e.code,
        \\    e.format,
        \\    e.line,
        \\    e.column >= 1,
        \\    e.offset >= 10,
        \\    e.message.includes("DUPLICATE_KEY"),
        \\    Object.getOwnPropertyDescriptor(e, "message").enumerable,
        \\  ].join("|");
        \\}
    ,
        "true|true|SyntaxError|DUPLICATE_KEY|toml|2|true|true|true|false",
    );

    // 2. INVALID_DATETIME on line 2
    try expectString(
        \\try {
        \\  TOML.parse("ok = 1\nd = 2026-13-40T00:00:00Z\n");
        \\  "ok";
        \\} catch (e) {
        \\  [e instanceof SyntaxError, e.code, e.format, e.line].join("|");
        \\}
    ,
        "true|INVALID_DATETIME|toml|2",
    );

    // 3. DEPTH_EXCEEDED -> RangeError in BOTH Direct Zig and External C-ABI modes!
    try expectString(
        \\const deep = "a = " + "[".repeat(1200) + "]".repeat(1200);
        \\try {
        \\  TOML.parse(deep);
        \\  "ok";
        \\} catch (e) {
        \\  [e instanceof RangeError, e.name, e.code, e.format, e.line].join("|");
        \\}
    ,
        "true|RangeError|DEPTH_EXCEEDED|toml|1",
    );
}

test "TOML.stringify: getters, Proxy, toJSON, BigInt, tables and arrays of tables" {
    if (!tomlEnabled()) return;

    // Getters & toJSON
    try expectString(
        \\const obj = {
        \\  get computed() { return 42; },
        \\  inner: { toJSON() { return "from-toJSON"; } },
        \\  big: 9007199254740993n,
        \\  skip: undefined,
        \\  fn() {},
        \\  server: { host: "localhost", port: 8080 },
        \\  nodes: [{ id: "n1" }, { id: "n2" }],
        \\};
        \\const text = TOML.stringify(obj);
        \\const parsed = TOML.parse(text);
        \\[parsed.computed, parsed.inner, parsed.server.port, parsed.nodes[1].id, text.includes("9007199254740993")].join("|");
    ,
        "42|from-toJSON|8080|n2|true",
    );

    // Proxy support
    try expectString(
        \\const target = { a: 1, b: "ok" };
        \\const proxy = new Proxy(target, {
        \\  get(t, p) { return p === "a" ? 99 : t[p]; }
        \\});
        \\const d = TOML.parse(TOML.stringify(proxy));
        \\d.a + ":" + d.b;
    ,
        "99:ok",
    );
}

test "TOML.stringify: structured errors on non-object root, cycles, BigInt, and deep nesting" {
    if (!tomlEnabled()) return;

    try expectString(
        \\try { TOML.stringify(123); "ok"; } catch (e) {
        \\  [e instanceof TypeError, e.name, e.code, e.format, e.line === undefined].join("|");
        \\}
    ,
        "true|TypeError|TOP_LEVEL_NOT_OBJECT|toml|true",
    );

    try expectString(
        \\try { TOML.stringify([1, 2]); "ok"; } catch (e) {
        \\  [e instanceof TypeError, e.code, e.format].join("|");
        \\}
    ,
        "true|TOP_LEVEL_NOT_OBJECT|toml",
    );

    try expectString(
        \\try { const o = {}; o.self = o; TOML.stringify(o); "ok"; } catch (e) {
        \\  [e instanceof TypeError, e.code, e.format].join("|");
        \\}
    ,
        "true|CIRCULAR_STRUCTURE|toml",
    );

    try expectString(
        \\try { TOML.stringify({ x: 999999999999999999999999n }); "ok"; } catch (e) {
        \\  [e instanceof TypeError, e.code, e.format].join("|");
        \\}
    ,
        "true|BIGINT_OUT_OF_RANGE|toml",
    );

    try expectString(
        \\try { TOML.stringify({ arr: [1, undefined] }); "ok"; } catch (e) {
        \\  [e instanceof TypeError, e.code, e.format].join("|");
        \\}
    ,
        "true|UNSERIALIZABLE|toml",
    );

    try expectString(
        \\let o = { v: 1 };
        \\for (let i = 0; i < 600; i++) o = { n: o };
        \\try { TOML.stringify(o); "ok"; } catch (e) {
        \\  [e instanceof RangeError, e.name, e.code, e.format].join("|");
        \\}
    ,
        "true|RangeError|DEPTH_EXCEEDED|toml",
    );
}
