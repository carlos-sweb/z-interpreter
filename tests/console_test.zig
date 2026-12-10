const std = @import("std");
const testing = std.testing;
const zinterpreter = @import("zinterpreter");
const helpers = @import("helpers.zig");

fn expectColorStdout(source: []const u8, expected: []const u8) !void {
    var allocating = std.Io.Writer.Allocating.init(testing.allocator);
    defer allocating.deinit();
    var interp = try zinterpreter.Interpreter.init(testing.allocator, &allocating.writer);
    interp.console_color = true;
    defer interp.deinit();
    _ = try interp.run(source);
    try testing.expectEqualStrings(expected, allocating.written());
}

test "console.log(\"Hello World\")" {
    try helpers.expectStdout("console.log(\"Hello World\");", "Hello World\n");
}

test "console.log with multiple arguments, space-separated" {
    try helpers.expectStdout("console.log(1, 'a', true);", "1 a true\n");
}

test "console.log rendering of arrays and objects is legible, not spec-exact" {
    try helpers.expectStdout("console.log([1, 2, 3]);", "[1, 2, 3]\n");
    try helpers.expectStdout("console.log({a: 1});", "{ a: 1 }\n");
    try helpers.expectStdout("console.log({});", "{}\n");
    try helpers.expectStdout("console.log([]);", "[]\n");
}

test "console.log(undefined) / console.log(null)" {
    try helpers.expectStdout("console.log(undefined);", "undefined\n");
    try helpers.expectStdout("console.log(null);", "null\n");
}

test "console.log ANSI colors (Bun palette)" {
    try expectColorStdout("console.log(10);", "\x1b[33m10\x1b[0m\n");
    try expectColorStdout("console.log(true, false);", "\x1b[33mtrue\x1b[0m \x1b[33mfalse\x1b[0m\n");
    try expectColorStdout("console.log(42n);", "\x1b[33m42n\x1b[0m\n");
    try expectColorStdout("console.log('hola');", "hola\n");
    try expectColorStdout("console.log(undefined, null);", "\x1b[90mundefined\x1b[0m \x1b[1mnull\x1b[0m\n");
    try expectColorStdout(
        "console.log({ name: 'z-run', n: 10 });",
        "{ name: \x1b[32m\"z-run\"\x1b[0m, n: \x1b[33m10\x1b[0m }\n",
    );
    try expectColorStdout(
        "function hi() {} console.log(hi);",
        "\x1b[36m[Function: hi]\x1b[0m\n",
    );
    try expectColorStdout(
        "console.log(Symbol('tok'));",
        "\x1b[32mSymbol(tok)\x1b[0m\n",
    );
    try expectColorStdout(
        "console.log(/abc/);",
        "\x1b[31m/abc/\x1b[0m\n",
    );
}

test "console.log rich types: Map, Set, TypedArray, ArrayBuffer, DataView, Symbol" {
    try helpers.expectStdout("console.log(new Map([['a', 1], ['b', 2]]));", "Map(2) { \"a\" => 1, \"b\" => 2 }\n");
    try helpers.expectStdout("console.log(new Map());", "Map(0) {}\n");
    try helpers.expectStdout("console.log(new Set([1, 'x', true]));", "Set(3) { 1, \"x\", true }\n");
    try helpers.expectStdout("console.log(new Set());", "Set(0) {}\n");
    try helpers.expectStdout("console.log(new Uint8Array([1, 2, 255]));", "Uint8Array(3) [ 1, 2, 255 ]\n");
    try helpers.expectStdout("console.log(new Int16Array([-5, 10]));", "Int16Array(2) [ -5, 10 ]\n");
    try helpers.expectStdout("console.log(new ArrayBuffer(3));", "ArrayBuffer(3) { 00 00 00 }\n");
    try helpers.expectStdout("console.log(new DataView(new ArrayBuffer(8), 2, 4));", "DataView { byteLength: 4, byteOffset: 2 }\n");
    try helpers.expectStdout("console.log(Symbol('k'), Symbol());", "Symbol(k) Symbol()\n");
}

test "console.log handles circular references and deep nesting safely" {
    try helpers.expectStdout("const a = {}; a.self = a; console.log(a);", "{ self: [Circular] }\n");
    try helpers.expectStdout("const arr = [1]; arr.push(arr); console.log(arr);", "[1, [Circular]]\n");
    try helpers.expectStdout(
        "console.log({ a: { b: { c: { d: { e: 1 } } } } });",
        "{ a: { b: { c: { d: [Object] } } } }\n",
    );
}

test "console.log multi-line pretty-print for long objects" {
    try helpers.expectStdout(
        "console.log({ alpha: 'one two three', beta: 'four five six', gamma: 'seven eight nine' });",
        "{\n  alpha: \"one two three\",\n  beta: \"four five six\",\n  gamma: \"seven eight nine\"\n}\n",
    );
}

test "console.log printf format specifiers (%s, %d, %i, %f, %o, %j, %%)" {
    try helpers.expectStdout("console.log('hi %s, n=%d, int=%i, pct=100%%', 'Carlos', 3.5, 3.9);", "hi Carlos, n=3.5, int=3, pct=100%\n");
    try helpers.expectStdout("console.log('obj=%o json=%j', { a: 1 }, { b: 'x' });", "obj={ a: 1 } json={\"b\":\"x\"}\n");
    try helpers.expectStdout("console.log('x=%d', 1, 'extra');", "x=1 extra\n");
    try expectColorStdout("console.log('n=%d', 10);", "n=\x1b[33m10\x1b[0m\n");
}

test "console.dir supports depth and colors options" {
    try helpers.expectStdout("console.dir('hi');", "\"hi\"\n");
    try helpers.expectStdout("console.dir({ a: { b: { c: 1 } } }, { depth: 1 });", "{ a: [Object] }\n");
    try helpers.expectStdout(
        "console.dir({ a: { b: { c: { d: { e: 1 } } } } }, { depth: null });",
        "{ a: { b: { c: { d: { e: 1 } } } } }\n",
    );
    try helpers.expectStdout("console.dir(10, { colors: true });", "\x1b[33m10\x1b[0m\n");
}

test "console.table renders Unicode box table and column filter" {
    try helpers.expectStdout(
        "console.table([{ name: 'Ana', age: 30 }, { name: 'Bob', age: 25 }]);",
        "┌─────────┬───────┬─────┐\n" ++
            "│ (index) │ name  │ age │\n" ++
            "├─────────┼───────┼─────┤\n" ++
            "│ 0       │ \"Ana\" │ 30  │\n" ++
            "│ 1       │ \"Bob\" │ 25  │\n" ++
            "└─────────┴───────┴─────┘\n",
    );
    try helpers.expectStdout(
        "console.table([{ a: 1, b: 2 }], ['b']);",
        "┌─────────┬───┐\n" ++
            "│ (index) │ b │\n" ++
            "├─────────┼───┤\n" ++
            "│ 0       │ 2 │\n" ++
            "└─────────┴───┘\n",
    );
}

test "console.assert writes only when falsy" {
    try helpers.expectStdout(
        "console.assert(true, 'ok'); console.assert(false, 'boom', 42); console.assert(0);",
        "Assertion failed: boom 42\nAssertion failed\n",
    );
}

test "console.count and console.countReset" {
    try helpers.expectStdout(
        "console.count(); console.count(); console.count('req'); console.countReset('req'); console.count('req');",
        "default: 1\ndefault: 2\nreq: 1\nreq: 1\n",
    );
}

test "console.group / groupCollapsed / groupEnd indent nested logs" {
    try helpers.expectStdout(
        "console.log('top'); console.group('A'); console.log('in A'); console.groupCollapsed('B'); console.log('in B'); console.groupEnd(); console.groupEnd(); console.log('done');",
        "top\nA\n  in A\n  B\n    in B\ndone\n",
    );
}

test "console.time / timeLog / timeEnd" {
    var allocating = std.Io.Writer.Allocating.init(testing.allocator);
    defer allocating.deinit();
    var interp = try zinterpreter.Interpreter.init(testing.allocator, &allocating.writer);
    defer interp.deinit();
    _ = try interp.run("console.time('t'); console.timeLog('t', 'mid'); console.timeEnd('t'); console.timeEnd('t');");
    const out = allocating.written();
    try testing.expect(std.mem.indexOf(u8, out, "t: ") != null);
    try testing.expect(std.mem.indexOf(u8, out, " mid\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Timer 't' does not exist\n") != null);
}

test "console.clear emits ANSI clear only when color/TTY is enabled" {
    try helpers.expectStdout("console.clear();", "");
    try expectColorStdout("console.clear();", "\x1b[2J\x1b[H");
}

test "console.trace writes Trace prefix" {
    try helpers.expectStdout("console.trace(); console.trace('here', 1);", "Trace\nTrace: here 1\n");
}
