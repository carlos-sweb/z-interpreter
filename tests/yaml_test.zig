const std = @import("std");
const testing = std.testing;
const zinterpreter = @import("zinterpreter");
const helpers = @import("helpers.zig");

fn yamlEnabled() bool {
    return zinterpreter.yaml_bridge.isEnabled();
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

test "YAML global respects -Dyaml / -Dyaml-external + stub ABI version" {
    if (!yamlEnabled()) {
        try expectString("typeof YAML", "undefined");
        try expectBool("'YAML' in globalThis", false);
        return;
    }

    try expectString("typeof YAML", "object");
    try expectString("Object.prototype.toString.call(YAML)", "[object YAML]");
    try helpers.expectNumber("YAML.parse.length", 2);
    try helpers.expectNumber("YAML.parseAll.length", 1);
    try helpers.expectNumber("YAML.stringify.length", 1);
    try helpers.expectNumber("YAML.validate.length", 1);
    try expectBool("Object.getOwnPropertyDescriptor(globalThis, 'YAML').enumerable", false);
}

test "YAML.validate: valid and invalid YAML 1.2 inputs" {
    if (!yamlEnabled()) return;

    try expectBool("YAML.validate('a: 1\\nb: [2, 3]\\n')", true);
    try expectBool("YAML.validate('a:\\n\\tb: 1')", false);
    try expectBool("YAML.validate('[1, 2')", false);
}

test "YAML.parse: YAML 1.2 Core Schema full feature coverage and ToString coercion" {
    if (!yamlEnabled()) return;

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

test "YAML.parseAll: multi-document and empty streams" {
    if (!yamlEnabled()) return;

    try expectString(
        \\const docs = YAML.parseAll("---\na: 1\n---\n- x\n- y\n---\nhello\n");
        \\[docs.length, docs[0].a, docs[1][1], docs[2]].join("|");
    ,
        "3|1|y|hello",
    );

    try helpers.expectNumber("YAML.parseAll('').length", 0);
}

test "YAML.parse: reviver callback" {
    if (!yamlEnabled()) return;

    try helpers.expectNumber(
        \\const d = YAML.parse("a: 10\nb: 20", (k, v) => typeof v === "number" ? v * 2 : v);
        \\d.a + d.b;
    ,
        60,
    );
}

test "YAML.parse: structured SyntaxError, RangeError (DepthExceeded & Billion Laughs)" {
    if (!yamlEnabled()) return;

    // 1. TAB_INDENTATION on line 2, col 1 (exact parity across Direct Zig and External C-ABI)
    try expectString(
        \\try {
        \\  YAML.parse("a:\n\tb: 1");
        \\  "ok";
        \\} catch (e) {
        \\  [
        \\    e instanceof SyntaxError,
        \\    e instanceof Error,
        \\    e.name,
        \\    e.code,
        \\    e.format,
        \\    e.line,
        \\    e.column,
        \\    e.offset,
        \\    e.message.includes("TAB_INDENTATION"),
        \\    Object.getOwnPropertyDescriptor(e, "message").enumerable,
        \\  ].join("|");
        \\}
    ,
        "true|true|SyntaxError|TAB_INDENTATION|yaml|2|1|3|true|false",
    );

    // 2. UNKNOWN_ALIAS on line 2
    try expectString(
        \\try {
        \\  YAML.parse("a: 1\nb: *missing\n");
        \\  "ok";
        \\} catch (e) {
        \\  [e instanceof SyntaxError, e.code, e.format, e.line, e.column >= 4].join("|");
        \\}
    ,
        "true|UNKNOWN_ALIAS|yaml|2|true",
    );

    // 3. DEPTH_EXCEEDED -> RangeError in BOTH Direct Zig and External C-ABI modes!
    try expectString(
        \\const deep = "[".repeat(1200) + "]".repeat(1200);
        \\try {
        \\  YAML.parse(deep);
        \\  "ok";
        \\} catch (e) {
        \\  [e instanceof RangeError, e.name, e.code, e.format, e.line].join("|");
        \\}
    ,
        "true|RangeError|DEPTH_EXCEEDED|yaml|1",
    );

    // 4. ALIAS_LIMIT_EXCEEDED -> RangeError in BOTH modes!
    try expectString(
        \\const bomb = "a: &a [1,1,1,1,1,1,1,1,1,1]\nb: &b [*a,*a,*a,*a,*a,*a,*a,*a,*a,*a]\nc: &c [*b,*b,*b,*b,*b,*b,*b,*b,*b,*b]\nd: &d [*c,*c,*c,*c,*c,*c,*c,*c,*c,*c]\ne: &e [*d,*d,*d,*d,*d,*d,*d,*d,*d,*d]\n";
        \\try {
        \\  YAML.parse(bomb);
        \\  "ok";
        \\} catch (e) {
        \\  [e instanceof RangeError, e.name, e.code, e.format].join("|");
        \\}
    ,
        "true|RangeError|ALIAS_LIMIT_EXCEEDED|yaml",
    );

    // 5. YAML.parseAll propagates the same structured error
    try expectString(
        \\try {
        \\  YAML.parseAll("---\na: 1\n---\nb:\n\tc: 2\n");
        \\  "ok";
        \\} catch (e) {
        \\  [e instanceof SyntaxError, e.code, e.format, e.line].join("|");
        \\}
    ,
        "true|TAB_INDENTATION|yaml|5",
    );
}

test "YAML.stringify: getters, Proxy, toJSON, BigInt, quoting, arrays and nested objects" {
    if (!yamlEnabled()) return;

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

    // Numeric, boolean, indicator, and control strings must roundtrip as strings
    try expectString(
        \\const q = { a: "42", b: "-1", c: "0xFF", d: "TRUE", e: ".inf", f: "-dash", g: "x\u0000\u001By" };
        \\const back = YAML.parse(YAML.stringify(q));
        \\[typeof back.a, typeof back.b, typeof back.c, typeof back.d, typeof back.e, back.f, back.g === q.g].join("|");
    ,
        "string|string|string|string|string|-dash|true",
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

test "YAML.stringify: circular structure, out-of-range BigInt, and deep nesting structured errors" {
    if (!yamlEnabled()) return;

    try expectString(
        \\try {
        \\  const o = {}; o.self = o;
        \\  YAML.stringify(o);
        \\  "ok";
        \\} catch (e) {
        \\  [e instanceof TypeError, e.name, e.code, e.format, e.line === undefined].join("|");
        \\}
    ,
        "true|TypeError|CIRCULAR_STRUCTURE|yaml|true",
    );

    try expectString(
        \\try {
        \\  YAML.stringify({ x: 999999999999999999999999n });
        \\  "ok";
        \\} catch (e) {
        \\  [e instanceof TypeError, e.name, e.code, e.format].join("|");
        \\}
    ,
        "true|TypeError|BIGINT_OUT_OF_RANGE|yaml",
    );

    try expectString(
        \\let o = { v: 1 };
        \\for (let i = 0; i < 600; i++) o = { n: o };
        \\try {
        \\  YAML.stringify(o);
        \\  "ok";
        \\} catch (e) {
        \\  [e instanceof RangeError, e.name, e.code, e.format].join("|");
        \\}
    ,
        "true|RangeError|DEPTH_EXCEEDED|yaml",
    );
}
