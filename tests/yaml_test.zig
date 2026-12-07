const std = @import("std");
const testing = std.testing;
const build_options = @import("build_options");
const helpers = @import("helpers.zig");

fn expectString(source: []const u8, expected: []const u8) !void {
    try helpers.runAndCheck(source, expected, struct {
        fn check(want: []const u8, r: helpers.Result) !void {
            try testing.expect(r.value.isString());
            try testing.expectEqualStrings(want, r.value.asString().value.data);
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

test "YAML global respects -Dyaml compile-time flag" {
    if (!build_options.enable_yaml) {
        try expectString("typeof YAML", "undefined");
        try expectBool("'YAML' in globalThis", false);
        return;
    }

    try expectString("typeof YAML", "object");
    try expectString("Object.prototype.toString.call(YAML)", "[object YAML]");
    try helpers.expectNumber("YAML.parse.length", 2);
    try helpers.expectNumber("YAML.parseAll.length", 1);
    try helpers.expectNumber("YAML.stringify.length", 1);
    try expectBool("Object.getOwnPropertyDescriptor(globalThis, 'YAML').enumerable", false);
}

test "YAML.parse: YAML 1.2 Core Schema full feature coverage and ToString coercion" {
    if (!build_options.enable_yaml) return;

    try expectString(
        \\const src = `
        \\defaults: &def
        \\  timeout: 30
        \\  retries: 3
        \\name: z-interpreter
        \\hex: 0xFF
        \\oct: 0o755
        \\tag_str: !!str 42
        \\script: |-
        \\  echo "hi"
        \\  exit 0
        \\folded: >-
        \\  hello
        \\  world
        \\service:
        \\  <<: *def
        \\  host: localhost
        \\ports: [
        \\  80,
        \\  443,
        \\]
        \\`;
        \\const d = YAML.parse(src);
        \\[d.name, d.hex, d.oct, typeof d.tag_str, d.tag_str, d.script, d.folded, d.service.timeout, d.service.host, d.ports[1]].join("|");
    ,
        "z-interpreter|255|493|string|42|echo \"hi\"\nexit 0|hello world|30|localhost|443",
    );

    // JS ToString coercion on non-string argument
    try helpers.expectNumber("YAML.parse({ toString() { return 'a: 42'; } }).a", 42);
}

test "YAML.parseAll: multi-document streams" {
    if (!build_options.enable_yaml) return;

    try expectString(
        \\const docs = YAML.parseAll("---\na: 1\n---\n- x\n- y\n---\nhello\n");
        \\[docs.length, docs[0].a, docs[1][1], docs[2]].join("|");
    ,
        "3|1|y|hello",
    );
}

test "YAML.parse: reviver callback" {
    if (!build_options.enable_yaml) return;

    try helpers.expectNumber(
        \\const d = YAML.parse("a: 10\nb: 20", (k, v) => typeof v === "number" ? v * 2 : v);
        \\d.a + d.b;
    ,
        60,
    );
}

test "YAML.parse: SyntaxError, DepthExceeded RangeError, and Billion Laughs RangeError" {
    if (!build_options.enable_yaml) return;

    try expectString(
        \\try { YAML.parse("a:\n\tb: 1"); "ok"; } catch (e) { e.name; }
    ,
        "SyntaxError",
    );

    try expectString(
        \\const deep = "[".repeat(1200) + "]".repeat(1200);
        \\try { YAML.parse(deep); "ok"; } catch (e) { e.name; }
    ,
        "RangeError",
    );

    try expectString(
        \\const bomb = "a: &a [1,1,1,1,1,1,1,1,1,1]\nb: &b [*a,*a,*a,*a,*a,*a,*a,*a,*a,*a]\nc: &c [*b,*b,*b,*b,*b,*b,*b,*b,*b,*b]\nd: &d [*c,*c,*c,*c,*c,*c,*c,*c,*c,*c]\ne: &e [*d,*d,*d,*d,*d,*d,*d,*d,*d,*d]\n";
        \\try { YAML.parse(bomb); "ok"; } catch (e) { e.name; }
    ,
        "RangeError",
    );
}

test "YAML.stringify: getters, Proxy, toJSON, BigInt, arrays and nested objects" {
    if (!build_options.enable_yaml) return;

    try expectString(
        \\const obj = {
        \\  get computed() { return 42; },
        \\  inner: { toJSON() { return "from-toJSON"; } },
        \\  big: 9007199254740993n,
        \\  skip: undefined,
        \\  fn() {},
        \\  server: { host: "localhost", port: 8080 },
        \\  nodes: [{ id: "n1" }, { id: "n2" }],
        \\  emptyObj: {},
        \\  emptyArr: [],
        \\};
        \\const text = YAML.stringify(obj);
        \\const parsed = YAML.parse(text);
        \\[parsed.computed, parsed.inner, parsed.server.port, parsed.nodes[1].id, text.includes("9007199254740993"), Object.keys(parsed.emptyObj).length, parsed.emptyArr.length].join("|");
    ,
        "42|from-toJSON|8080|n2|true|0|0",
    );

    // Proxy support
    try expectString(
        \\const target = { a: 1, b: "ok" };
        \\const proxy = new Proxy(target, {
        \\  get(t, p) { return p === "a" ? 99 : t[p]; }
        \\});
        \\const d = YAML.parse(YAML.stringify(proxy));
        \\d.a + ":" + d.b;
    ,
        "99:ok",
    );

    // Top-level primitives and arrays
    try expectString("YAML.stringify(42)", "42\n");
    try expectString("YAML.stringify([1, 2])", "- 1\n- 2\n");
}

test "YAML.stringify: circular structure and out-of-range BigInt throw TypeError" {
    if (!build_options.enable_yaml) return;

    try expectString("try { const o = {}; o.self = o; YAML.stringify(o); 'ok'; } catch (e) { e.name; }", "TypeError");
    try expectString("try { YAML.stringify({ x: 999999999999999999999999n }); 'ok'; } catch (e) { e.name; }", "TypeError");
}
