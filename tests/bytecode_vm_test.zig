const std = @import("std");
const testing = std.testing;
const zinterpreter = @import("zinterpreter");

fn runAdd(use_bytecode_vm: bool) !void {
    var output = std.Io.Writer.Allocating.init(testing.allocator);
    defer output.deinit();
    var interpreter = try zinterpreter.Interpreter.init(testing.allocator, &output.writer);
    defer interpreter.deinit();
    interpreter.compile_options.use_bytecode_vm = use_bytecode_vm;

    const result = try interpreter.run("function add(a, b) { return a + b; } add(2, 3);");
    defer result.deinit();
    try testing.expect(result.isNumber());
    try testing.expectEqual(@as(f64, 5), result.asNumber());
}

fn runNumber(source: []const u8, use_bytecode_vm: bool) !f64 {
    var output = std.Io.Writer.Allocating.init(testing.allocator);
    defer output.deinit();
    var interpreter = try zinterpreter.Interpreter.init(testing.allocator, &output.writer);
    defer interpreter.deinit();
    interpreter.compile_options.use_bytecode_vm = use_bytecode_vm;
    const result = try interpreter.run(source);
    defer result.deinit();
    try testing.expect(result.isNumber());
    return result.asNumber();
}

test "basic bytecode function is opt-in and preserves AST fallback" {
    try runAdd(false);
    try runAdd(true);
}

test "bytecode opt-in falls back for an unsupported call expression" {
    var output = std.Io.Writer.Allocating.init(testing.allocator);
    defer output.deinit();
    var interpreter = try zinterpreter.Interpreter.init(testing.allocator, &output.writer);
    defer interpreter.deinit();
    interpreter.compile_options.use_bytecode_vm = true;

    const result = try interpreter.run("function identity(x) { return x; } function throughCall(x) { return identity(x); } throughCall(5);");
    defer result.deinit();
    try testing.expect(result.isNumber());
    try testing.expectEqual(@as(f64, 5), result.asNumber());
}

test "bytecode VM matches AST recursion, branches, and calls" {
    const source = "function fib(n) { return n < 2 ? n : fib(n - 1) + fib(n - 2); } fib(10);";
    for (0..11) |n| {
        const program = try std.fmt.allocPrint(testing.allocator, "function fib(n) {{ return n < 2 ? n : fib(n - 1) + fib(n - 2); }} fib({d});", .{n});
        defer testing.allocator.free(program);
        const ast = try runNumber(program, false);
        const vm = try runNumber(program, true);
        try testing.expectEqual(ast, vm);
    }
    try testing.expectEqual(@as(f64, 55), try runNumber(source, true));
}

test "bytecode VM executes if else and while" {
    const source =
        "function count(n) { let total = 0; let i = 0; while (i < n) { if (i < 3) total = total + 1; else total = total + 2; i = i + 1; } return total; } count(5);";
    const ast = try runNumber(source, false);
    const vm = try runNumber(source, true);
    try testing.expectEqual(@as(f64, 7), ast);
    try testing.expectEqual(ast, vm);
}

test "bytecode VM top-level arithmetic, unaries, comparisons, and strings" {
    // 1 + 2 -> 3
    {
        var output = std.Io.Writer.Allocating.init(testing.allocator);
        defer output.deinit();
        var interpreter = try zinterpreter.Interpreter.init(testing.allocator, &output.writer);
        defer interpreter.deinit();
        interpreter.compile_options.use_bytecode_vm = true;
        const res = try interpreter.run("1 + 2");
        defer res.deinit();
        try testing.expect(res.isNumber());
        try testing.expectEqual(@as(f64, 3), res.asNumber());
    }
    // 10 * 5 - 3 -> 47
    {
        var output = std.Io.Writer.Allocating.init(testing.allocator);
        defer output.deinit();
        var interpreter = try zinterpreter.Interpreter.init(testing.allocator, &output.writer);
        defer interpreter.deinit();
        interpreter.compile_options.use_bytecode_vm = true;
        const res = try interpreter.run("10 * 5 - 3");
        defer res.deinit();
        try testing.expect(res.isNumber());
        try testing.expectEqual(@as(f64, 47), res.asNumber());
    }
    // "hello" + " " + "world" -> "hello world"
    {
        var output = std.Io.Writer.Allocating.init(testing.allocator);
        defer output.deinit();
        var interpreter = try zinterpreter.Interpreter.init(testing.allocator, &output.writer);
        defer interpreter.deinit();
        interpreter.compile_options.use_bytecode_vm = true;
        const res = try interpreter.run("\"hello\" + \" \" + \"world\"");
        defer res.deinit();
        try testing.expect(res.isString());
        try testing.expectEqualStrings("hello world", res.asString().value.data);
    }
    // 1 < 2 -> true
    {
        var output = std.Io.Writer.Allocating.init(testing.allocator);
        defer output.deinit();
        var interpreter = try zinterpreter.Interpreter.init(testing.allocator, &output.writer);
        defer interpreter.deinit();
        interpreter.compile_options.use_bytecode_vm = true;
        const res = try interpreter.run("1 < 2");
        defer res.deinit();
        try testing.expect(res.isBool());
        try testing.expectEqual(true, res.asBool());
    }
    // -5 + 3 -> -2
    {
        var output = std.Io.Writer.Allocating.init(testing.allocator);
        defer output.deinit();
        var interpreter = try zinterpreter.Interpreter.init(testing.allocator, &output.writer);
        defer interpreter.deinit();
        interpreter.compile_options.use_bytecode_vm = true;
        const res = try interpreter.run("-5 + 3");
        defer res.deinit();
        try testing.expect(res.isNumber());
        try testing.expectEqual(@as(f64, -2), res.asNumber());
    }
    // !true -> false
    {
        var output = std.Io.Writer.Allocating.init(testing.allocator);
        defer output.deinit();
        var interpreter = try zinterpreter.Interpreter.init(testing.allocator, &output.writer);
        defer interpreter.deinit();
        interpreter.compile_options.use_bytecode_vm = true;
        const res = try interpreter.run("!true");
        defer res.deinit();
        try testing.expect(res.isBool());
        try testing.expectEqual(false, res.asBool());
    }
    // !false -> true
    {
        var output = std.Io.Writer.Allocating.init(testing.allocator);
        defer output.deinit();
        var interpreter = try zinterpreter.Interpreter.init(testing.allocator, &output.writer);
        defer interpreter.deinit();
        interpreter.compile_options.use_bytecode_vm = true;
        const res = try interpreter.run("!false");
        defer res.deinit();
        try testing.expect(res.isBool());
        try testing.expectEqual(true, res.asBool());
    }
}

test "bytecode VM objects, arrays, and property access" {
    // ({a: 1, b: 2}).a -> 1
    try testing.expectEqual(@as(f64, 1), try runNumber("({a: 1, b: 2}).a", true));
    try testing.expectEqual(@as(f64, 2), try runNumber("({a: 1, b: 2}).b", true));

    // [1, 2, 3][1] -> 2
    try testing.expectEqual(@as(f64, 2), try runNumber("[1, 2, 3][1]", true));
    try testing.expectEqual(@as(f64, 1), try runNumber("[1, 2, 3][0]", true));
    try testing.expectEqual(@as(f64, 3), try runNumber("[1, 2, 3].length", true));

    // let o = {}; o.x = 5; o.x -> 5
    try testing.expectEqual(@as(f64, 5), try runNumber("let o = {}; o.x = 5; o.x", true));

    // let a = []; a[0] = 10; a[0] -> 10
    try testing.expectEqual(@as(f64, 10), try runNumber("let a = []; a[0] = 10; a[0]", true));

    // ({nested: {v: 42}}).nested.v -> 42
    try testing.expectEqual(@as(f64, 42), try runNumber("({nested: {v: 42}}).nested.v", true));

    // Getter fallback preserves AST evaluation
    try testing.expectEqual(@as(f64, 99), try runNumber("let o = { get val() { return 99; } }; o.val", true));
}

test "bytecode VM closures" {
    const source = "let counter = 0; function inc() { counter++; return counter; } inc(); inc();";
    try testing.expectEqual(@as(f64, 2), try runNumber(source, true));
}

test "bytecode VM for of iteration" {
    const source = "let sum = 0; for (const x of [1, 2, 3]) sum += x; sum;";
    try testing.expectEqual(@as(f64, 6), try runNumber(source, true));
}

test "bytecode VM try catch throw" {
    var output = std.Io.Writer.Allocating.init(testing.allocator);
    defer output.deinit();
    var interpreter = try zinterpreter.Interpreter.init(testing.allocator, &output.writer);
    defer interpreter.deinit();
    interpreter.compile_options.use_bytecode_vm = true;
    const res = try interpreter.run("let r; try { throw 'err'; } catch(e) { r = e; } r;");
    defer res.deinit();
    try testing.expect(res.isString());
    try testing.expectEqualStrings("err", res.asString().value.data);
}

test "bytecode opt-in falls back for generator functions" {
    var output = std.Io.Writer.Allocating.init(testing.allocator);
    defer output.deinit();
    var interpreter = try zinterpreter.Interpreter.init(testing.allocator, &output.writer);
    defer interpreter.deinit();
    interpreter.compile_options.use_bytecode_vm = true;

    const source = "function* g() { yield 1; yield 2; } let it = g(); let r = [it.next().value, it.next().value]; r[0] + r[1];";
    const result = try interpreter.run(source);
    defer result.deinit();
    try testing.expect(result.isNumber());
    try testing.expectEqual(@as(f64, 3), result.asNumber());
}

test "bytecode opt-in falls back for async functions" {
    var output = std.Io.Writer.Allocating.init(testing.allocator);
    defer output.deinit();
    var interpreter = try zinterpreter.Interpreter.init(testing.allocator, &output.writer);
    defer interpreter.deinit();
    interpreter.compile_options.use_bytecode_vm = true;

    const result = try interpreter.run("async function f() { return await 1; } f();");
    defer result.deinit();
    try testing.expect(result.isPromise());
}

test "bytecode VM superinstructions" {
    // Funcional: let x = 5; let y = x - 2; return y; -> 3
    try testing.expectEqual(@as(f64, 3), try runNumber("(function() { let x = 5; let y = x - 2; return y; })()", true));
    // Funcional: let x = 5; if (x > 3) return 1; return 0; -> 1
    try testing.expectEqual(@as(f64, 1), try runNumber("(function() { let x = 5; if (x > 3) return 1; return 0; })()", true));
    // Tests for eq, inverted eq, lt, le, ge, add
    try testing.expectEqual(@as(f64, 1), try runNumber("(function() { let x = 5; return x == 5 ? 1 : 0; })()", true));
    try testing.expectEqual(@as(f64, 1), try runNumber("(function() { let x = 5; return 5 == x ? 1 : 0; })()", true));
    try testing.expectEqual(@as(f64, 1), try runNumber("(function() { let x = 5; return x < 10 ? 1 : 0; })()", true));
    try testing.expectEqual(@as(f64, 1), try runNumber("(function() { let x = 5; return x <= 5 ? 1 : 0; })()", true));
    try testing.expectEqual(@as(f64, 1), try runNumber("(function() { let x = 5; return x >= 5 ? 1 : 0; })()", true));
    try testing.expectEqual(@as(f64, 7), try runNumber("(function() { let x = 5; return x + 2; })()", true));
}

test "bytecode VM superinstructions disasm" {
    var output = std.Io.Writer.Allocating.init(testing.allocator);
    defer output.deinit();
    var interpreter = try zinterpreter.Interpreter.init(testing.allocator, &output.writer);
    defer interpreter.deinit();
    interpreter.compile_options.use_bytecode_vm = true;
    interpreter.compile_options.disasm = true;

    const result = try interpreter.run("function check(x) { return x === 5; } check(5);");
    defer result.deinit();
    try testing.expect(std.mem.indexOf(u8, output.written(), "eq_local_const") != null);
}

test "bytecode VM register recycling in fib" {
    var output = std.Io.Writer.Allocating.init(testing.allocator);
    defer output.deinit();
    var interpreter = try zinterpreter.Interpreter.init(testing.allocator, &output.writer);
    defer interpreter.deinit();
    interpreter.compile_options.use_bytecode_vm = true;
    interpreter.compile_options.disasm = true;

    const result = try interpreter.run("function fib(n) { return n < 2 ? n : fib(n - 1) + fib(n - 2); } fib(10);");
    defer result.deinit();
    try testing.expectEqual(@as(f64, 55), result.asNumber());
    const disasm = output.written();
    try testing.expect(std.mem.indexOf(u8, disasm, "r1") != null);
    try testing.expect(std.mem.indexOf(u8, disasm, "r2") != null);
    try testing.expect(std.mem.indexOf(u8, disasm, "r5") == null);
}

test "bytecode VM call inline cache disasm" {
    var output = std.Io.Writer.Allocating.init(testing.allocator);
    defer output.deinit();
    var interpreter = try zinterpreter.Interpreter.init(testing.allocator, &output.writer);
    defer interpreter.deinit();
    interpreter.compile_options.use_bytecode_vm = true;
    interpreter.compile_options.disasm = true;

    const result = try interpreter.run("function f(n) { return n < 1 ? 0 : f(n - 1); } f(1);");
    defer result.deinit();
    const disasm = output.written();
    try testing.expect(std.mem.indexOf(u8, disasm, "call") != null);
    try testing.expect(std.mem.indexOf(u8, disasm, "cache:0") != null);
}

test "bytecode VM call site cache invalidation when callee changes" {
    var output = std.Io.Writer.Allocating.init(testing.allocator);
    defer output.deinit();
    var interpreter = try zinterpreter.Interpreter.init(testing.allocator, &output.writer);
    defer interpreter.deinit();
    interpreter.compile_options.use_bytecode_vm = true;

    const source =
        \\let f = () => 1;
        \\function invoke() { return f(); }
        \\let first = invoke();
        \\f = () => 2;
        \\let second = invoke();
        \\first * 10 + second;
    ;
    const result = try interpreter.run(source);
    defer result.deinit();
    try testing.expect(result.isNumber());
    try testing.expectEqual(@as(f64, 12), result.asNumber());
}

test "bytecode VM get_elem_const and array pre-size" {
    // 11. Funcional: [10, 20, 30][1] -> 20
    try testing.expectEqual(@as(f64, 20), try runNumber("[10, 20, 30][1]", true));

    // 12. Funcional: let a = [1,2,3]; a[0] + a[1] + a[2] -> 6
    try testing.expectEqual(@as(f64, 6), try runNumber("let a = [1,2,3]; a[0] + a[1] + a[2];", true));

    // 13. Funcional: let a = [1,2]; a[5] -> undefined (OOB, fallback)
    {
        var output = std.Io.Writer.Allocating.init(testing.allocator);
        defer output.deinit();
        var interpreter = try zinterpreter.Interpreter.init(testing.allocator, &output.writer);
        defer interpreter.deinit();
        interpreter.compile_options.use_bytecode_vm = true;
        const result = try interpreter.run("let a = [1,2]; a[5];");
        defer result.deinit();
        try testing.expect(result.isUndefined());
    }

    // 14. Funcional: let a = [1]; let i = 0; a[i] -> 1 (key no es const, fallback)
    try testing.expectEqual(@as(f64, 1), try runNumber("let a = [1]; let i = 0; a[i];", true));

    // 15. Disasm: verificar que a[0] con indice literal emite get_elem_const
    {
        var output = std.Io.Writer.Allocating.init(testing.allocator);
        defer output.deinit();
        var interpreter = try zinterpreter.Interpreter.init(testing.allocator, &output.writer);
        defer interpreter.deinit();
        interpreter.compile_options.use_bytecode_vm = true;
        interpreter.compile_options.disasm = true;
        const res = try interpreter.run("let a = [1, 2]; a[0];");
        defer res.deinit();
        const disasm = output.written();
        try testing.expect(std.mem.indexOf(u8, disasm, "get_elem_const") != null);
    }
}

test "bytecode VM compiles top-level script loops with break and continue without fallback" {
    var output = std.Io.Writer.Allocating.init(testing.allocator);
    defer output.deinit();
    var interpreter = try zinterpreter.Interpreter.init(testing.allocator, &output.writer);
    defer interpreter.deinit();
    interpreter.compile_options.use_bytecode_vm = true;
    const res = try interpreter.run(
        \\var sum = 0;
        \\for (var i = 0; i < 10; i++) {
        \\  if (i === 3) continue;
        \\  if (i === 7) break;
        \\  sum += i;
        \\}
        \\sum;
    );
    defer res.deinit();
    try testing.expect(res.isNumber());
    try testing.expectEqual(@as(f64, 18), res.asNumber());
    try testing.expectEqualStrings("", output.written());
}

test "proper tail calls (TCO) in bytecode VM and tree-walker trampoline" {
    // 1. Bytecode VM: 100,000 recursive tail calls (direct, ternary, logical, comma, try-catch)
    try testing.expectEqual(@as(f64, 1), try runNumber(
        \\var done = 0;
        \\function f(n) {
        \\  if (n === 0) { done = 1; return 1; }
        \\  return (n & 1) ? (null ?? f(n - 1)) : (0, true && f(n - 1));
        \\}
        \\f(100000);
    , true));

    // 2. Tree-walker trampoline: switch, labeled, try-finally, tagged template (100,000 depth)
    try testing.expectEqual(@as(f64, 42), try runNumber(
        \\function g(n) {
        \\  if (n === 0) return 42;
        \\  switch (n & 1) {
        \\    case 0:
        \\      try {} finally { return g(n - 1); }
        \\    default:
        \\      lbl: return g(n - 1);
        \\  }
        \\}
        \\g(100000);
    , true));

    try testing.expectEqual(@as(f64, 7), try runNumber(
        \\function t(_, n) {
        \\  if (n === 0) return 7;
        \\  return t`${n - 1}`;
        \\}
        \\t(null, 100000);
    , true));
}

test "nested chained member calls compile to bytecode without fallback warning" {
    var out = std.Io.Writer.Allocating.init(testing.allocator);
    defer out.deinit();
    var err_out = std.Io.Writer.Allocating.init(testing.allocator);
    defer err_out.deinit();

    var interp = try zinterpreter.Interpreter.init(testing.allocator, &out.writer);
    defer interp.deinit();
    interp.console_error_writer = &err_out.writer;
    interp.compile_options.use_bytecode_vm = true;

    const res = try interp.run(
        \\var ns = { sub: { val: 41, get: function() { return this.val + 1; } } };
        \\console.log(ns.sub.get());
        \\ns.sub.get();
    );
    defer res.deinit();
    try testing.expect(res.isNumber());
    try testing.expectEqual(@as(f64, 42), res.asNumber());
    try testing.expectEqualStrings("42\n", out.written());
    try testing.expectEqualStrings("", err_out.written());
}

test "static ExceptionRange: try/catch, try/finally, nested, break/continue/return" {
    // 1. try/finally with normal exit, throw, return, and return override in finally
    const script_fin =
        \\var log = "";
        \\function normal() {
        \\  try { log += "t"; } finally { log += "f"; }
        \\  return 1;
        \\}
        \\function retTry() {
        \\  try { log += "R"; return 10; } finally { log += "F"; }
        \\}
        \\function retOverride() {
        \\  try { return 10; } finally { return 20; }
        \\}
        \\function throwCaught() {
        \\  try {
        \\    try { log += "a"; throw 7; } finally { log += "b"; }
        \\  } catch (e) {
        \\    log += "c" + e;
        \\  }
        \\}
        \\function nestedCatchThrow() {
        \\  try {
        \\    try { throw 1; } catch (e) { log += "C"; throw e + 4; } finally { log += "F"; }
        \\  } catch (e2) {
        \\    return e2;
        \\  }
        \\}
        \\function loopBreakCont() {
        \\  var s = 0;
        \\  for (var i = 0; i < 5; i++) {
        \\    try {
        \\      if (i === 1) continue;
        \\      if (i === 3) break;
        \\      s += i;
        \\    } finally {
        \\      s += 100;
        \\    }
        \\  }
        \\  return s;
        \\}
        \\normal();
        \\var r1 = retTry();
        \\var r2 = retOverride();
        \\throwCaught();
        \\var r3 = nestedCatchThrow();
        \\var r4 = loopBreakCont();
        \\(log === "tfRFabc7CF") && r1 === 10 && r2 === 20 && r3 === 5 && r4 === 402 ? 1 : 0;
    ;
    try testing.expectEqual(@as(f64, 1), try runNumber(script_fin, false));
    try testing.expectEqual(@as(f64, 1), try runNumber(script_fin, true));

    // 2. Top-level try/catch completion value matches tree-walker
    const top_level_catch =
        \\try { throw 99; } catch (e) { e + 1; }
    ;
    try testing.expectEqual(@as(f64, 100), try runNumber(top_level_catch, false));
    try testing.expectEqual(@as(f64, 100), try runNumber(top_level_catch, true));

    const top_level_try =
        \\try { 41 + 1; } catch (e) { 0; }
    ;
    try testing.expectEqual(@as(f64, 42), try runNumber(top_level_try, false));
    try testing.expectEqual(@as(f64, 42), try runNumber(top_level_try, true));

    // 3. Uncaught exception still propagates cleanly
    var out = std.Io.Writer.Allocating.init(testing.allocator);
    defer out.deinit();
    var interp = try zinterpreter.Interpreter.init(testing.allocator, &out.writer);
    defer interp.deinit();
    interp.compile_options.use_bytecode_vm = true;
    const err_res = interp.run("try { throw 'boom'; } finally { var x = 1; }");
    try testing.expectError(error.UncaughtException, err_res);
    const exc = interp.pending_exception orelse return error.TestUnexpectedResult;
    try testing.expect(exc.isString());
    try testing.expectEqualStrings("boom", exc.asString().value.data);
}

test "trivial syntax parity: switch, labelled, break/continue label, debugger, +x, logical assign, member ++/--, numeric obj keys, bool cmp" {
    const script =
        \\debugger;
        \\function testSwitch(x) {
        \\  var r = 0;
        \\  switch (x) {
        \\    case 1:
        \\    case 2:
        \\      r = 10;
        \\      break;
        \\    case 3:
        \\      r = 20;
        \\    default:
        \\      r += 5;
        \\  }
        \\  return r;
        \\}
        \\function testLabels() {
        \\  var sum = 0;
        \\  outer: for (var i = 0; i < 5; i++) {
        \\    for (var j = 0; j < 5; j++) {
        \\      if (j === 2 && i === 1) continue outer;
        \\      if (i === 3 && j === 1) break outer;
        \\      sum += 1;
        \\    }
        \\  }
        \\  var blk = 0;
        \\  lbl: {
        \\    blk = 7;
        \\    break lbl;
        \\    blk = 99;
        \\  }
        \\  return sum * 10 + blk;
        \\}
        \\function testUnaryPlus() {
        \\  var s = "42";
        \\  return (+s) + (+true) + (+false) + (+null);
        \\}
        \\function testLogicalAssign() {
        \\  var a = 1;
        \\  a &&= 5;
        \\  var b = 0;
        \\  b &&= 9;
        \\  var c = 0;
        \\  c ||= 7;
        \\  var d = 3;
        \\  d ||= 8;
        \\  var e = null;
        \\  e ??= 4;
        \\  var f = 0;
        \\  f ??= 11;
        \\  var obj = { x: 0, y: 2 };
        \\  obj.x ||= 6;
        \\  obj.y &&= 9;
        \\  obj["z"] ??= 3;
        \\  return a + b + c + d + e + f + obj.x + obj.y + obj.z;
        \\}
        \\function testMemberIncDec() {
        \\  var o = { a: 5, b: "10" };
        \\  var r1 = o.a++;
        \\  var r2 = ++o.a;
        \\  var r3 = o["b"]--;
        \\  var r4 = --o["b"];
        \\  return r1 + r2 + r3 + r4 + o.a + o.b;
        \\}
        \\var nk = { 0: 10, 42: 32, a: 1 };
        \\var boolCmp = (false < true) && (true > false) && (false <= false) && (true >= false) && !(true < false);
        \\var ok =
        \\  testSwitch(1) === 10 &&
        \\  testSwitch(2) === 10 &&
        \\  testSwitch(3) === 25 &&
        \\  testSwitch(9) === 5 &&
        \\  testLabels() === 137 &&
        \\  testUnaryPlus() === 43 &&
        \\  testLogicalAssign() === 37 &&
        \\  testMemberIncDec() === 45 &&
        \\  (nk[0] + nk[42] + nk.a) === 43 &&
        \\  boolCmp;
        \\ok ? 1 : 0;
    ;
    try testing.expectEqual(@as(f64, 1), try runNumber(script, false));
    try testing.expectEqual(@as(f64, 1), try runNumber(script, true));
}

test "medium syntax part 1 parity: templates, tagged templates, bigint, regex, delete, instanceof, in, optional chaining" {
    const script =
        \\// 1. template_literal
        \\var name = "world";
        \\var t1 = `hello ${name}! ${2 + 3}`;
        \\var t2 = `${42}`;
        \\var t3 = `plain`;
        \\var ok_tmpl = t1 === "hello world! 5" && t2 === "42" && t3 === "plain";
        \\
        \\// 2. tagged_template (cooked + raw frozen + cached identity)
        \\function tag(strings, a, b) {
        \\  return strings[0] + "|" + strings.raw[0] + "|" + a + "|" + b;
        \\}
        \\var tag_out = tag`a\nb${10}c${20}`;
        \\var ok_tag = tag_out === "a\nb|a\\nb|10|20";
        \\function getSite() { return (function(s) { return s; })`same`; }
        \\var s1 = getSite();
        \\var s2 = getSite();
        \\var ok_tag_cache = (s1 === s2) && Object.isFrozen(s1) && Object.isFrozen(s1.raw);
        \\
        \\// 3. bigint_literal (decimal/hex/bin/octal)
        \\var bi1 = 9007199254740993n;
        \\var bi2 = 0x10n;
        \\var bi3 = 0b1010n;
        \\var bi4 = 0o12n;
        \\var ok_bi = (bi1 + 1n === 9007199254740994n) && (bi2 === 16n) && (bi3 === 10n) && (bi4 === 10n);
        \\
        \\// 4. regex_literal (fresh instance per evaluation)
        \\function makeRe() { return /ab/g; }
        \\var r1 = makeRe();
        \\var r2 = makeRe();
        \\var ok_re = (r1 !== r2) && r1.test("ab") && !r1.test("ab") && r2.test("ab");
        \\
        \\// 5. delete (fixed, computed, primitive true, null TypeError)
        \\var o = { a: 1, b: 2 };
        \\var d1 = delete o.a;
        \\var d2 = delete o["b"];
        \\var d3 = delete 42;
        \\var del_null_err = false;
        \\try { var dn = null; delete dn.x; } catch (e) { del_null_err = e instanceof TypeError; }
        \\var ok_del = d1 && d2 && d3 && !("a" in o) && !("b" in o) && del_null_err;
        \\
        \\// 6. instanceof (prototype chain + Symbol.hasInstance)
        \\function Foo() {}
        \\var foo = new Foo();
        \\var customHas = { [Symbol.hasInstance]: function(x) { return x === 7; } };
        \\var ok_inst = (foo instanceof Foo) && !(foo instanceof Array) && (7 instanceof customHas) && !(8 instanceof customHas);
        \\
        \\// 7. in (own + inherited + TypeError on primitive RHS)
        \\var proto = { inherited: 1 };
        \\var child = Object.create(proto);
        \\child.own = 2;
        \\var in_err = false;
        \\try { "x" in 123; } catch (e) { in_err = e instanceof TypeError; }
        \\var ok_in = ("own" in child) && ("inherited" in child) && !("missing" in child) && in_err;
        \\
        \\// 8. optional chaining (short-circuit side effects + preserves `this`)
        \\var calls = 0;
        \\function bump() { calls++; return 1; }
        \\var nil = null;
        \\var undef = undefined;
        \\var oc1 = nil?.a?.b;
        \\var oc2 = undef?.[bump()];
        \\var oc3 = nil?.(bump());
        \\var holder = { v: 41, get: function(x) { return this.v + x; } };
        \\var oc4 = holder?.get(1);
        \\var oc5 = holder?.missing?.(bump());
        \\var oc_code = (oc1 !== undefined) ? 1091 : (oc2 !== undefined) ? 1092 : (oc3 !== undefined) ? 1093 : (oc4 !== 42) ? 1094 : (oc5 !== undefined) ? 1095 : (calls !== 0) ? 1096 : 0;
        \\
        \\!ok_tmpl ? 101 : !ok_tag ? 102 : !ok_tag_cache ? 103 : !ok_bi ? 104 : !ok_re ? 105 : !ok_del ? 106 : !ok_inst ? 107 : !ok_in ? 108 : oc_code !== 0 ? oc_code : 1;
    ;
    try testing.expectEqual(@as(f64, 1), try runNumber(script, false));
    try testing.expectEqual(@as(f64, 1), try runNumber(script, true));
}

test "medium syntax part 2 parity: elisions, spread (array/call/new/object), advanced object literals, destructuring" {
    const script =
        \\// 1. Array elisions (real holes) and spread
        \\var holey = [1, , 3];
        \\var ok_hole = holey.length === 3 && holey[0] === 1 && !(1 in holey) && holey[2] === 3;
        \\var s_arr = [0, ...[1, 2], 3, ..."ab"];
        \\var ok_sarr = s_arr.length === 6 && s_arr[1] === 1 && s_arr[4] === "a" && s_arr[5] === "b";
        \\
        \\// 2. Call & new spread (preserving `this`)
        \\function sum4(a, b, c, d) { return a + b + c + d; }
        \\var mid = [2, 3];
        \\var holder = { base: 100, add: function(x, y) { return this.base + x + y; } };
        \\function Pair(x, y) { this.total = x * 10 + y; }
        \\var p = new Pair(...[4, 2]);
        \\var ok_call_new = sum4(1, ...mid, 4) === 10 && holder.add(...[5, 6]) === 111 && p.total === 42;
        \\
        \\// 3. Advanced object literals (computed order, method, get/set, spread, __proto__)
        \\var order = "";
        \\function k(name) { order += "K"; return name; }
        \\function v(val) { order += "V"; return val; }
        \\var backing = 0;
        \\var protoBase = { inherited: 77 };
        \\var adv = {
        \\  __proto__: protoBase,
        \\  [k("dyn")]: v(5),
        \\  inc(n) { return this.dyn + n; },
        \\  get x() { return backing; },
        \\  set x(nv) { backing = nv * 2; },
        \\  ...null,
        \\  ...undefined,
        \\  ...{ extra: 9 },
        \\  ["__proto__"]: 123
        \\};
        \\adv.x = 6;
        \\var obj_code = order !== "KV" ? 2041 : adv.dyn !== 5 ? 2042 : adv.inc(3) !== 8 ? 2043 : adv.x !== 12 ? 2044 : adv.inherited !== 77 ? 2045 : adv.extra !== 9 ? 2046 : !Object.prototype.hasOwnProperty.call(adv, "__proto__") ? 2047 : adv["__proto__"] !== 123 ? 2048 : 0;
        \\
        \\// 4. Destructuring (declarations + assignment + nested + elisions + lazy defaults + rest + closures)
        \\var defCalls = 0;
        \\function def() { defCalls++; return 99; }
        \\const [da, , dc = def(), ...drest] = [10, 20, undefined, 40, 50];
        \\const [noDef = def()] = [1];
        \\let { a: oa, b: ob = 20, ...orest } = { a: 1, c: 3, d: 4 };
        \\var ea, eb, ex, ey;
        \\([ea, [eb = 5]] = [7, [undefined]]);
        \\({ x: ex, y: ey = 8 } = { x: 6 });
        \\let [cap] = [42];
        \\function readCap() { return cap; }
        \\var ok_destr = da === 10 && dc === 99 && defCalls === 1 &&
        \\               drest.length === 2 && drest[0] === 40 && drest[1] === 50 &&
        \\               noDef === 1 && oa === 1 && ob === 20 &&
        \\               !("a" in orest) && orest.c === 3 && orest.d === 4 &&
        \\               ea === 7 && eb === 5 && ex === 6 && ey === 8 && readCap() === 42;
        \\
        \\!ok_hole ? 201 : !ok_sarr ? 202 : !ok_call_new ? 203 : obj_code !== 0 ? obj_code : !ok_destr ? 205 : 1;
    ;
    try testing.expectEqual(@as(f64, 1), try runNumber(script, false));
    try testing.expectEqual(@as(f64, 1), try runNumber(script, true));
}

test "medium syntax part 3 parity: advanced params, for..of + IteratorClose, for..in, arguments, new.target" {
    const script =
        \\// 1. Advanced params: lazy defaults + destructuring + rest
        \\var pdefCalls = 0;
        \\function pdef() { pdefCalls++; return 5; }
        \\function fnParams(a = pdef(), [b, c = 3], { x, ...xr }, ...more) {
        \\  return a + b + c + x + (xr.y || 0) + more.length;
        \\}
        \\var pr1 = fnParams(undefined, [1, undefined], { x: 10, y: 20 }, 7, 8, 9);
        \\var pr2 = fnParams(2, [1, 4], { x: 10 });
        \\var ok_params = pr1 === 42 && pr2 === 17 && pdefCalls === 1;
        \\
        \\// 2. for..of + custom Symbol.iterator + IteratorClose on break/return/throw
        \\var closed = 0;
        \\function makeIter(max) {
        \\  var i = 0;
        \\  return {
        \\    [Symbol.iterator]: function() { return this; },
        \\    next: function() { return i < max ? { value: i++, done: false } : { value: undefined, done: true }; },
        \\    return: function() { closed++; return { value: undefined, done: true }; }
        \\  };
        \\}
        \\var ofSum = 0;
        \\for (const [k, v] of [[1, 10], [2, 20]]) { ofSum += k + v; }
        \\for (const x of makeIter(5)) { if (x === 1) break; }
        \\function retFromOf() { for (const x of makeIter(5)) { if (x === 0) return 77; } }
        \\var rv = retFromOf();
        \\var threw = false;
        \\try { for (const x of makeIter(5)) { if (x === 0) throw 9; } } catch (e) { threw = e === 9; }
        \\for (const x of makeIter(2)) {} // normal completion should NOT call return()
        \\var ok_for_of = ofSum === 33 && rv === 77 && threw && closed === 3;
        \\
        \\// 3. for..in (prototype chain, skip symbols & non-enumerable, ignore null/undefined, no duplicates)
        \\var fiProto = { p: 1, own: 99 };
        \\var fiObj = Object.create(fiProto);
        \\fiObj.own = 2;
        \\var sym = Symbol("s");
        \\fiObj[sym] = 3;
        \\Object.defineProperty(fiObj, "hidden", { value: 4, enumerable: false });
        \\var fiKeys = [];
        \\for (let k in fiObj) { fiKeys.push(k); }
        \\for (let k in null) { fiKeys.push("bad"); }
        \\for (let k in undefined) { fiKeys.push("bad"); }
        \\var ok_for_in = fiKeys.length === 2 && fiKeys.indexOf("own") >= 0 && fiKeys.indexOf("p") >= 0;
        \\
        \\// 4. arguments (more and fewer args than declared params)
        \\function useArgs(a, b) {
        \\  return arguments.length * 100 + (arguments[0] || 0) + (arguments[2] || 0);
        \\}
        \\var ok_args = useArgs(5, 6, 7, 8) === 412 && useArgs(3) === 103;
        \\
        \\// 5. new.target (with new, without new, nested normal call inside ctor)
        \\function Target() {
        \\  var inner = (function() { return new.target; })();
        \\  if (new.target) {
        \\    this.isTarget = new.target === Target;
        \\    this.innerUndef = inner === undefined;
        \\    return;
        \\  }
        \\  return new.target;
        \\}
        \\var ntCall = Target();
        \\var ntObj = new Target();
        \\var ok_nt = ntCall === undefined && ntObj.isTarget && ntObj.innerUndef;
        \\
        \\!ok_params ? 301 : !ok_for_of ? 302 : !ok_for_in ? 303 : !ok_args ? 304 : !ok_nt ? 305 : 1;
    ;
    try testing.expectEqual(@as(f64, 1), try runNumber(script, false));
    try testing.expectEqual(@as(f64, 1), try runNumber(script, true));
}

test "phase 3A-1 parity: catch destructuring, with strict SyntaxError, direct eval" {
    const script =
        \\// 1. catch destructuring with default
        \\var cd = "";
        \\try {
        \\  throw { code: 404 };
        \\} catch ({ code, msg = "not_found" }) {
        \\  cd = code + ":" + msg;
        \\}
        \\var ok_catch = cd === "404:not_found";
        \\
        \\// 2. with statement throws SyntaxError in strict mode
        \\var with_err = false;
        \\try { eval("with ({ a: 1 }) { a; }"); } catch (e) { with_err = e instanceof SyntaxError; }
        \\var ok_with = with_err;
        \\
        \\// 3. direct eval (string, non-string, empty)
        \\var ok_eval = eval("20 + 22") === 42 && eval(7) === 7 && eval() === undefined;
        \\
        \\// 4. shadowed eval invokes local binding
        \\function useShadow() {
        \\  var eval = function(x) { return x * 2; };
        \\  return eval(21);
        \\}
        \\var ok_shadow = useShadow() === 42;
        \\
        \\!ok_catch ? 401 : !ok_with ? 402 : !ok_eval ? 403 : !ok_shadow ? 404 : 1;
    ;
    try testing.expectEqual(@as(f64, 1), try runNumber(script, false));
    try testing.expectEqual(@as(f64, 1), try runNumber(script, true));

    // direct eval reading and mutating local variables inside a bytecode function
    const local_eval_script =
        \\function testLocalEval() {
        \\  var a = 5;
        \\  eval("a = a * 2 + 1");
        \\  return a;
        \\}
        \\testLocalEval();
    ;
    try testing.expectEqual(@as(f64, 11), try runNumber(local_eval_script, false));
    try testing.expectEqual(@as(f64, 11), try runNumber(local_eval_script, true));
}

test "phase 3A-2: GC-managed UpvalueCell ABI (new/load/store/clone/cycle break)" {
    var out = std.Io.Writer.Allocating.init(testing.allocator);
    defer out.deinit();
    var interp = try zinterpreter.Interpreter.init(testing.allocator, &out.writer);
    defer interp.deinit();
    const abi_rt = @import("abi_rt");
    const JSValue = @import("zvalue").JSValue;

    const rt: *abi_rt.RtHandle = @ptrCast(&interp);
    const v1 = JSValue.fromNumber(10);
    const c1_cr = abi_rt.zrt_new_upvalue(rt, v1.bits);
    try testing.expectEqual(@backingInt(abi_rt.ErrCode.ok), c1_cr.err_code);
    const c1: JSValue = .{ .bits = c1_cr.val };

    // Clone produces an independent cell
    const c2_cr = abi_rt.zrt_clone_upvalue(rt, c1.bits);
    try testing.expectEqual(@backingInt(abi_rt.ErrCode.ok), c2_cr.err_code);
    const c2: JSValue = .{ .bits = c2_cr.val };

    const v2 = JSValue.fromNumber(42);
    abi_rt.zrt_store_upvalue(rt, c2.bits, v2.bits);

    const r1: JSValue = .{ .bits = abi_rt.zrt_load_upvalue(c1.bits) };
    const r2: JSValue = .{ .bits = abi_rt.zrt_load_upvalue(c2.bits) };
    try testing.expectEqual(@as(f64, 10), r1.asNumber());
    try testing.expectEqual(@as(f64, 42), r2.asNumber());
    r1.deinit();
    r2.deinit();
    c1.deinit();
    c2.deinit();

    // Self-cycle through UpvalueCell must be collected cleanly with 0 leaks
    const cyc_cr = abi_rt.zrt_new_upvalue(rt, v1.bits);
    try testing.expectEqual(@backingInt(abi_rt.ErrCode.ok), cyc_cr.err_code);
    const cyc: JSValue = .{ .bits = cyc_cr.val };
    abi_rt.zrt_store_upvalue(rt, cyc.bits, cyc.bits);
    cyc.deinit();
    interp.collectGarbage();
}

test "phase 3A-3 parity: per-iteration for(let), for..of(let), for..in(let), and nested block captures" {
    const script =
        \\// 1. for (let i = 0; i < 5; i++) with closure read, closure mutate, and body mutate + update
        \\var fns1 = [];
        \\var muts = [];
        \\for (let i = 0; i < 5; i++) {
        \\  fns1.push(function() { return i; });
        \\  muts.push(function() { i += 10; return i; });
        \\}
        \\var bodyMut = [];
        \\for (let j = 0; j < 6; j++) {
        \\  j += 1;
        \\  bodyMut.push(function() { return j; });
        \\}
        \\var ok_for_let =
        \\  fns1[0]() === 0 && fns1[2]() === 2 && fns1[4]() === 4 &&
        \\  muts[1]() === 11 && fns1[1]() === 11 && fns1[2]() === 2 &&
        \\  bodyMut.length === 3 && bodyMut[0]() === 1 && bodyMut[1]() === 3 && bodyMut[2]() === 5;
        \\
        \\// 2. for (let x of ...) capturing binding per iteration
        \\var fnsOf = [];
        \\for (let x of [10, 20, 30]) {
        \\  fnsOf.push(function() { return x; });
        \\}
        \\var ok_for_of_let = fnsOf[0]() === 10 && fnsOf[1]() === 20 && fnsOf[2]() === 30;
        \\
        \\// 3. for (let k in ...) capturing binding per iteration
        \\var fnsIn = [];
        \\for (let k in { a: 1, b: 2, c: 3 }) {
        \\  fnsIn.push(function() { return k; });
        \\}
        \\var joined = fnsIn[0]() + fnsIn[1]() + fnsIn[2]();
        \\var ok_for_in_let = fnsIn.length === 3 && joined.indexOf("a") >= 0 && joined.indexOf("b") >= 0 && joined.indexOf("c") >= 0;
        \\
        \\// 4. Nested blocks with shadowed let/const captured by closures
        \\var fOut, fIn;
        \\{
        \\  let x = 1;
        \\  fOut = function() { return x; };
        \\  {
        \\    const x = 99;
        \\    fIn = function() { return x; };
        \\  }
        \\  x = 2;
        \\}
        \\var ok_blocks = fOut() === 2 && fIn() === 99;
        \\
        \\!ok_for_let ? 501 : !ok_for_of_let ? 502 : !ok_for_in_let ? 503 : !ok_blocks ? 504 : 1;
    ;
    try testing.expectEqual(@as(f64, 1), try runNumber(script, false));
    try testing.expectEqual(@as(f64, 1), try runNumber(script, true));
}

test "phase 3B-1 parity: classes, constructors, static/get/set/computed, extends, super, instanceof, new.target" {
    const script =
        \\// 1. class declaration (explicit ctor + method + get/set)
        \\var backing = 0;
        \\class Base {
        \\  constructor(v) {
        \\    this.v = v;
        \\    this.ntName = new.target === Base ? "Base" : "Sub";
        \\  }
        \\  get value() { return backing + this.v; }
        \\  set value(nv) { backing = nv; }
        \\  greet(x) { return this.v + x; }
        \\  ["comp"]() { return 7; }
        \\  static kind() { return "base"; }
        \\  static get tag() { return backing; }
        \\  static set tag(nv) { backing = nv; }
        \\}
        \\var b = new Base(10);
        \\b.value = 5;
        \\var ok_decl = b.greet(2) === 12 && b.value === 15 && b.comp() === 7;
        \\
        \\// 2. class expression (anonymous & named)
        \\var Anon = class { double(x) { return x * 2; } };
        \\var Named = class Inner { id() { return typeof Inner; } };
        \\var ok_expr = new Anon().double(21) === 42 && new Named().id() === "function";
        \\
        \\// 3. default constructor (base & derived)
        \\class EmptyBase {}
        \\class EmptySub extends EmptyBase {}
        \\var ok_def = (new EmptyBase() instanceof EmptyBase) && (new EmptySub() instanceof EmptyBase);
        \\
        \\// 4. calling class without `new` throws TypeError
        \\var no_new_err = false;
        \\try { Base(1); } catch (e) { no_new_err = e instanceof TypeError; }
        \\var ok_no_new = no_new_err;
        \\
        \\// 5. static methods + static get/set + computed
        \\Base.tag = 9;
        \\var ok_static = Base.kind() === "base" && Base.tag === 9;
        \\
        \\// 6. extends + super(...) + super.method() + super[k]
        \\class Sub extends Base {
        \\  constructor(v, extra) {
        \\    super(v);
        \\    this.extra = extra;
        \\  }
        \\  greet(x) { return super.greet(x) + this.extra; }
        \\  callComp() { return super["comp"](); }
        \\}
        \\var s = new Sub(10, 100);
        \\var ok_super = s.greet(5) === 115 && s.callComp() === 7 && Sub.kind() === "base";
        \\
        \\// 7. instanceof chain
        \\var ok_inst = (s instanceof Sub) && (s instanceof Base) && !(b instanceof Sub);
        \\
        \\// 8. new.target in base & derived constructors
        \\var ok_nt = b.ntName === "Base" && s.ntName === "Sub";
        \\
        \\// 9. classes inside a bytecode function (computed key + extends + super)
        \\function testFnClasses() {
        \\  const k = "m";
        \\  class A {
        \\    constructor(n) { this.n = n; }
        \\    [k]() { return this.n + 1; }
        \\  }
        \\  class B extends A {
        \\    [k]() { return super[k]() * 2; }
        \\  }
        \\  return new B(20).m();
        \\}
        \\var ok_fn = testFnClasses() === 42;
        \\
        \\!ok_decl ? 601 : !ok_expr ? 602 : !ok_def ? 603 : !ok_no_new ? 604 : !ok_static ? 605 : !ok_super ? 606 : !ok_inst ? 607 : !ok_nt ? 608 : !ok_fn ? 609 : 1;
    ;
    try testing.expectEqual(@as(f64, 1), try runNumber(script, false));
    try testing.expectEqual(@as(f64, 1), try runNumber(script, true));
}

test "phase 3B-2 parity: public/static fields, #private + brand + in, static blocks, decorators" {
    const script =
        \\// 1. Public and static fields + init order + computed field key
        \\var order = "";
        \\function rec(tag, v) { order += tag; return v; }
        \\var fk = "dynField";
        \\class Fields {
        \\  static s = rec("S", 10);
        \\  a = rec("A", 1);
        \\  [fk] = rec("D", 2);
        \\  constructor() { order += "C"; }
        \\}
        \\var fi = new Fields();
        \\var ok_fields = Fields.s === 10 && fi.a === 1 && fi.dynField === 2 && order === "SADC";
        \\
        \\// 2. #private fields, methods, getters/setters
        \\class Secret {
        \\  #val = 0;
        \\  constructor(v) { this.#val = v; }
        \\  get #double() { return this.#val * 2; }
        \\  set #double(nv) { this.#val = nv / 2; }
        \\  #add(x) { return this.#double + x; }
        \\  run(x) { this.#double = 20; return this.#add(x); }
        \\  static has(obj) { return #val in obj; }
        \\}
        \\var sec = new Secret(3);
        \\var ok_priv = sec.run(5) === 25;
        \\
        \\// 3. #private brand check (TypeError on foreign object) + `#x in obj`
        \\var brand_err = false;
        \\try { sec.run.call({}, 1); } catch (e) { brand_err = e instanceof TypeError; }
        \\var ok_brand = brand_err && Secret.has(sec) && !Secret.has({});
        \\
        \\// 4. static { ... } block reading & mutating enclosing scope (top-level)
        \\var ext = 5;
        \\class WithStatic {
        \\  static total = 0;
        \\  static {
        \\    WithStatic.total = ext * 4;
        \\    ext = 99;
        \\  }
        \\}
        \\var ok_static_blk = WithStatic.total === 20 && ext === 99;
        \\
        \\// 5. Stage 3 class decorator
        \\function tag(cls, ctx) {
        \\  cls.decorated = ctx.kind === "class" && ctx.name === "Dec";
        \\  return cls;
        \\}
        \\@tag
        \\class Dec {}
        \\var ok_dec = Dec.decorated === true;
        \\
        \\// 6. fields + #private + static block inside a bytecode function
        \\function makeInside() {
        \\  var base = 7;
        \\  class Local {
        \\    #x = base;
        \\    static out = 0;
        \\    static {
        \\      Local.out = base + 3;
        \\      base = 100;
        \\    }
        \\    read() { return this.#x; }
        \\  }
        \\  return Local.out + new Local().read();
        \\}
        \\var ok_fn_3b2 = makeInside() === 110;
        \\
        \\!ok_fields ? 611 : !ok_priv ? 612 : !ok_brand ? 613 : !ok_static_blk ? 614 : !ok_dec ? 615 : !ok_fn_3b2 ? 616 : 1;
    ;
    try testing.expectEqual(@as(f64, 1), try runNumber(script, false));
    try testing.expectEqual(@as(f64, 1), try runNumber(script, true));
}

test "phase 3C-1: VmGeneratorFrame GC save/load/cycle-break and sync generator parity" {
    // 1. Direct VmGeneratorFrame GC tracing + save/load + cycle break (0 leaks, 0 write-after-free)
    {
        var out = std.Io.Writer.Allocating.init(testing.allocator);
        defer out.deinit();
        var interp = try zinterpreter.Interpreter.init(testing.allocator, &out.writer);
        defer interp.deinit();
        const abi_rt = @import("abi_rt");
        const JSValue = @import("zvalue").JSValue;
        const rt: *abi_rt.RtHandle = @ptrCast(&interp);

        const g_cr = abi_rt.zrt_vm_gen_new(rt, 2, null, JSValue.UNDEFINED.bits, null, 0);
        try testing.expectEqual(@backingInt(abi_rt.ErrCode.ok), g_cr.err_code);
        const g: JSValue = .{ .bits = g_cr.val };

        const regs_in = [_]abi_rt.JsBits{ JSValue.fromNumber(11).bits, JSValue.fromNumber(22).bits };
        const fake_env: ?*abi_rt.EnvHandle = null;
        try testing.expectEqual(@backingInt(abi_rt.ErrCode.ok), abi_rt.zrt_vm_gen_save(g.bits, 7, 1, JSValue.fromNumber(99).bits, fake_env, 3, 2, &regs_in, regs_in.len));

        var out_pc: u32 = 0;
        var out_state: u8 = 0;
        var out_pending: abi_rt.JsBits = 0;
        var out_this: abi_rt.JsBits = 0;
        var out_env: ?*abi_rt.EnvHandle = @ptrFromInt(0x10);
        var out_dst_reg: u16 = 0;
        var out_env_depth: u8 = 0;
        var regs_out = [_]abi_rt.JsBits{ 0, 0 };
        try testing.expectEqual(@backingInt(abi_rt.ErrCode.ok), abi_rt.zrt_vm_gen_load(g.bits, &out_pc, &out_state, &out_pending, &out_this, &out_env, &out_dst_reg, &out_env_depth, &regs_out, regs_out.len));
        try testing.expectEqual(@as(u32, 7), out_pc);
        try testing.expectEqual(@as(u8, 1), out_state);
        try testing.expectEqual(JSValue.UNDEFINED.bits, out_this);
        try testing.expectEqual(fake_env, out_env);
        try testing.expectEqual(@as(u16, 3), out_dst_reg);
        try testing.expectEqual(@as(u8, 2), out_env_depth);
        try testing.expectEqual(@as(f64, 99), (JSValue{ .bits = out_pending }).asNumber());
        try testing.expectEqual(@as(f64, 11), (JSValue{ .bits = regs_out[0] }).asNumber());
        try testing.expectEqual(@as(f64, 22), (JSValue{ .bits = regs_out[1] }).asNumber());
        (JSValue{ .bits = out_pending }).deinit();
        (JSValue{ .bits = out_this }).deinit();
        (JSValue{ .bits = regs_out[0] }).deinit();
        (JSValue{ .bits = regs_out[1] }).deinit();

        // Self-cycle in pending_val must be collected cleanly with 0 leaks
        try testing.expectEqual(@backingInt(abi_rt.ErrCode.ok), abi_rt.zrt_vm_gen_save(g.bits, 8, 1, g.bits, null, 0, 0, null, 0));
        g.deinit();
        interp.collectGarbage();
    }

    // 2. Sync generators parity: yield + .next(v), yield*, .return(v)+finally, .throw(e)+catch, for..of/spread, GC of suspended gen
    const script =
        \\// 701: yield + passing values via .next(x)
        \\function* echo() {
        \\  var a = yield 1;
        \\  var b = yield a + 2;
        \\  return b * 3;
        \\}
        \\var g1 = echo();
        \\var ok_next = g1.next().value === 1 && g1.next(10).value === 12 && g1.next(5).value === 15;
        \\
        \\// 702: yield* delegating to another generator and array iterable
        \\function* inner() { yield 2; yield 3; }
        \\function* outer() { yield 1; yield* inner(); yield* [4, 5]; }
        \\var outArr = [...outer()];
        \\var ok_delegate = outArr.length === 5 && outArr[0] === 1 && outArr[2] === 3 && outArr[4] === 5;
        \\
        \\// 703: .return(v) triggers finally
        \\var finRan = false;
        \\function* withFin() {
        \\  try { yield 10; yield 20; } finally { finRan = true; }
        \\}
        \\var g3 = withFin();
        \\var r3a = g3.next();
        \\var r3b = g3.return(99);
        \\var ok_ret = r3a.value === 10 && r3b.value === 99 && r3b.done && finRan;
        \\
        \\// 704: .throw(e) caught inside generator try/catch
        \\function* withCatch() {
        \\  try { yield 1; } catch (e) { return e + "!"; }
        \\}
        \\var g4 = withCatch();
        \\g4.next();
        \\var r4 = g4.throw("err");
        \\var ok_throw = r4.value === "err!" && r4.done;
        \\
        \\// 705: for..of consuming generator
        \\var sum = 0;
        \\for (const v of inner()) sum += v;
        \\var ok_for_of = sum === 5;
        \\
        \\// 706: suspended generator dropped without completing
        \\var g6 = echo();
        \\g6.next();
        \\g6 = null;
        \\var ok_drop = true;
        \\
        \\!ok_next ? 701 : !ok_delegate ? 702 : !ok_ret ? 703 : !ok_throw ? 704 : !ok_for_of ? 705 : !ok_drop ? 706 : 1;
    ;
    try testing.expectEqual(@as(f64, 1), try runNumber(script, false));
    try testing.expectEqual(@as(f64, 1), try runNumber(script, true));
}

test "phase 3C-2 parity: async/await, async arrow, async function*, for await..of" {
    const setup =
        \\var code = 0;
        \\(async function() {
        \\  // 711: async function + await + try/catch/finally with rejected promise
        \\  var finRan = false;
        \\  var caught = "";
        \\  async function compute() {
        \\    const a = await Promise.resolve(20);
        \\    const b = await 22;
        \\    return a + b;
        \\  }
        \\  const sum = await compute();
        \\  try {
        \\    await Promise.reject("boom");
        \\  } catch (e) {
        \\    caught = e;
        \\  } finally {
        \\    finRan = true;
        \\  }
        \\  if (!(sum === 42 && caught === "boom" && finRan)) { code = 711; return; }
        \\
        \\  // 712: async arrow preserving `this` and captured variable
        \\  var outer = 10;
        \\  var holder = {
        \\    base: 5,
        \\    run() {
        \\      const arrow = async () => (await Promise.resolve(outer)) + this.base;
        \\      return arrow();
        \\    }
        \\  };
        \\  if ((await holder.run()) !== 15) { code = 712; return; }
        \\
        \\  // 713: async function* with yield and await
        \\  async function* genAsync() {
        \\    yield await Promise.resolve(1);
        \\    yield await Promise.resolve(2);
        \\    yield 3;
        \\  }
        \\  const ag = genAsync();
        \\  const a1 = (await ag.next()).value;
        \\  const a2 = (await ag.next()).value;
        \\  const a3 = (await ag.next()).value;
        \\  const a4 = (await ag.next()).done;
        \\  if (!(a1 === 1 && a2 === 2 && a3 === 3 && a4 === true)) { code = 713; return; }
        \\
        \\  // 714: for await..of over sync iterable and async generator (normal + break)
        \\  var syncSum = 0;
        \\  for await (const v of [Promise.resolve(10), 20, Promise.resolve(12)]) {
        \\    syncSum += v;
        \\  }
        \\  var asyncSum = 0;
        \\  for await (const x of genAsync()) {
        \\    asyncSum += x;
        \\    if (x === 2) break;
        \\  }
        \\  if (!(syncSum === 42 && asyncSum === 3)) { code = 714; return; }
        \\
        \\  code = 1;
        \\})();
    ;
    for ([_]bool{ false, true }) |use_vm| {
        var out = std.Io.Writer.Allocating.init(testing.allocator);
        defer out.deinit();
        var interp = try zinterpreter.Interpreter.init(testing.allocator, &out.writer);
        defer interp.deinit();
        interp.compile_options.use_bytecode_vm = use_vm;
        const r1 = try interp.run(setup);
        defer r1.deinit();
        try interp.runEventLoop();
        const r2 = try interp.run("code;");
        defer r2.deinit();
        try testing.expect(r2.isNumber());
        try testing.expectEqual(@as(f64, 1), r2.asNumber());
    }
}

test "phase 3C-3 parity: using (LIFO, null/undef, return, SuppressedError, TypeError) and await using" {
    const setup =
        \\var code = 0;
        \\(async function() {
        \\  // 721: using LIFO order
        \\  var log = "";
        \\  function mk(tag) { return { [Symbol.dispose]() { log += tag; } }; }
        \\  {
        \\    using a = mk("A");
        \\    using b = mk("B");
        \\    log += "X";
        \\  }
        \\  if (log !== "XBA") { code = 721; return; }
        \\
        \\  // 722: null / undefined ignored
        \\  {
        \\    using n = null;
        \\    using u = undefined;
        \\  }
        \\
        \\  // 723: abrupt return still disposes
        \\  var rlog = "";
        \\  function withReturn() {
        \\    {
        \\      using r = { [Symbol.dispose]() { rlog += "D"; } };
        \\      return 42;
        \\    }
        \\  }
        \\  if (withReturn() !== 42 || rlog !== "D") { code = 723; return; }
        \\
        \\  // 724: SuppressedError when body and [Symbol.dispose] both throw
        \\  var supOk = false;
        \\  try {
        \\    {
        \\      using bad = { [Symbol.dispose]() { throw new Error("disp"); } };
        \\      throw new Error("body");
        \\    }
        \\  } catch (e) {
        \\    supOk = (e instanceof SuppressedError) && e.error.message === "disp" && e.suppressed.message === "body";
        \\  }
        \\  if (!supOk) { code = 724; return; }
        \\
        \\  // 725: non-disposable resource throws TypeError
        \\  var typeErr = false;
        \\  try {
        \\    { using x = {}; }
        \\  } catch (e) {
        \\    typeErr = e instanceof TypeError;
        \\  }
        \\  if (!typeErr) { code = 725; return; }
        \\
        \\  // 726: await using with Symbol.asyncDispose + fallback to Symbol.dispose
        \\  var alog = "";
        \\  {
        \\    await using s1 = { [Symbol.dispose]() { alog += "S"; } };
        \\    await using a1 = { [Symbol.asyncDispose]() { alog += "A"; return Promise.resolve(); } };
        \\    alog += "B";
        \\  }
        \\  if (alog !== "BAS") { code = 726; return; }
        \\
        \\  code = 1;
        \\})();
    ;
    for ([_]bool{ false, true }) |use_vm| {
        var out = std.Io.Writer.Allocating.init(testing.allocator);
        defer out.deinit();
        var interp = try zinterpreter.Interpreter.init(testing.allocator, &out.writer);
        defer interp.deinit();
        interp.compile_options.use_bytecode_vm = use_vm;
        const r1 = try interp.run(setup);
        defer r1.deinit();
        try interp.runEventLoop();
        const r2 = try interp.run("code;");
        defer r2.deinit();
        try testing.expect(r2.isNumber());
        try testing.expectEqual(@as(f64, 1), r2.asNumber());
    }
}

test "phase 3D-1 parity: dynamic import() promise rejection and sync specifier throw" {
    const setup =
        \\var code = 0;
        \\(async function() {
        \\  // 801: import(missing) returns a Promise that rejects cleanly
        \\  var p = import("./does-not-exist-3d1.js");
        \\  var isPromise = p instanceof Promise;
        \\  var rej1 = false;
        \\  try { await p; } catch (e) { rej1 = true; }
        \\  if (!(isPromise && rej1)) { code = 801; return; }
        \\
        \\  // 802: non-object import options rejects with TypeError
        \\  var rej2 = false;
        \\  try { await import("./x.js", 123); } catch (e) { rej2 = e instanceof TypeError; }
        \\  if (!rej2) { code = 802; return; }
        \\
        \\  // 803: synchronous throw inside specifier expression propagates synchronously
        \\  var syncErr = false;
        \\  function boom() { throw new RangeError("spec"); }
        \\  try { import(boom()); } catch (e) { syncErr = e instanceof RangeError; }
        \\  if (!syncErr) { code = 803; return; }
        \\
        \\  code = 1;
        \\})();
    ;
    for ([_]bool{ false, true }) |use_vm| {
        var out = std.Io.Writer.Allocating.init(testing.allocator);
        defer out.deinit();
        var interp = try zinterpreter.Interpreter.init(testing.allocator, &out.writer);
        defer interp.deinit();
        interp.compile_options.use_bytecode_vm = use_vm;
        const r1 = try interp.run(setup);
        defer r1.deinit();
        try interp.runEventLoop();
        const r2 = try interp.run("code;");
        defer r2.deinit();
        try testing.expect(r2.isNumber());
        try testing.expectEqual(@as(f64, 1), r2.asNumber());
    }
}

test "phase 3D-2 parity: register_native_module synthetic modules and GC safety" {
    const abi_rt = @import("abi_rt");
    const JSValue = @import("zvalue").JSValue;
    const setup =
        \\var code = 0;
        \\(async function() {
        \\  // 811: dynamic import() resolves registered native module namespace
        \\  var m1 = await import("z:test");
        \\  if (m1.answer !== 42) { code = 811; return; }
        \\
        \\  // 812: default export is accessible
        \\  if (m1.default !== "hello-native") { code = 812; return; }
        \\
        \\  // 813: repeated dynamic import() returns exact cached namespace object
        \\  var m2 = await import("z:test");
        \\  if (m1 !== m2) { code = 813; return; }
        \\
        \\  // 814: missing module still rejects cleanly
        \\  var rejected = false;
        \\  try { await import("z:missing"); } catch (e) { rejected = true; }
        \\  if (!rejected) { code = 814; return; }
        \\
        \\  code = 1;
        \\})();
    ;
    for ([_]bool{ false, true }) |use_vm| {
        var out = std.Io.Writer.Allocating.init(testing.allocator);
        defer out.deinit();
        var interp = try zinterpreter.Interpreter.init(testing.allocator, &out.writer);
        defer interp.deinit();
        interp.compile_options.use_bytecode_vm = use_vm;

        const api = abi_rt.zrt_host_api();
        const rt: *abi_rt.RtHandle = @ptrCast(&interp);
        {
            const ns = try interp.gcNewObject();
            defer ns.deinit();
            const ans_val = JSValue.fromNumber(42);
            const def_val = try interp.gcNewString("hello-native");
            defer def_val.deinit();
            try testing.expectEqual(@as(u32, 0), api.set_prop(rt, ns.bits, "answer", "answer".len, ans_val.bits));
            try testing.expectEqual(@as(u32, 0), api.set_prop(rt, ns.bits, "default", "default".len, def_val.bits));
            try testing.expectEqual(@as(u32, 0), api.register_native_module(rt, "z:test", "z:test".len, ns.bits));
        }

        // Verify GC keeps the registered native module alive even before import()
        // and with zero local Zig references to `ns`/`def_val`.
        interp.collectGarbage();

        {
            const r1 = try interp.run(setup);
            defer r1.deinit();
            try interp.runEventLoop();
            const r2 = try interp.run("code;");
            defer r2.deinit();
            try testing.expect(r2.isNumber());
            try testing.expectEqual(@as(f64, 1), r2.asNumber());
        }
        interp.collectGarbage();
    }
}

test "phase 3D-3 parity: unified bytecode entrypoints and ESM native imports + live bindings" {
    const abi_rt = @import("abi_rt");
    const JSValue = @import("zvalue").JSValue;
    const MemLoader = struct {
        fn load(_: *anyopaque, arena: std.mem.Allocator, specifier: []const u8, _: ?[]const u8) anyerror!?zinterpreter.LoadedModule {
            if (std.mem.eql(u8, specifier, "mem:counter")) {
                return .{
                    .path = try arena.dupe(u8, "mem:counter"),
                    .source = try arena.dupe(u8,
                        \\export let count = 10;
                        \\export function inc() { count += 5; return count; }
                    ),
                };
            }
            if (std.mem.eql(u8, specifier, "mem:entry")) {
                return .{
                    .path = try arena.dupe(u8, "mem:entry"),
                    .source = try arena.dupe(u8,
                        \\import { answer } from "z:native";
                        \\import * as ns from "z:native";
                        \\import { count, inc } from "mem:counter";
                        \\export { count, inc } from "mem:counter";
                        \\export const sum = answer + ns.default + count + inc();
                        \\export const hasMeta = typeof import.meta === "object" && import.meta !== null;
                    ),
                };
            }
            return null;
        }
    };

    for ([_]bool{ false, true }) |use_vm| {
        var out = std.Io.Writer.Allocating.init(testing.allocator);
        defer out.deinit();
        var interp = try zinterpreter.Interpreter.init(testing.allocator, &out.writer);
        defer interp.deinit();
        interp.compile_options.use_bytecode_vm = use_vm;
        var dummy_ctx: u8 = 0;
        interp.module_loader = .{ .ctx = &dummy_ctx, .load = MemLoader.load };

        const api = abi_rt.zrt_host_api();
        const rt: *abi_rt.RtHandle = @ptrCast(&interp);
        {
            const ns = try interp.gcNewObject();
            defer ns.deinit();
            try testing.expectEqual(@as(u32, 0), api.set_prop(rt, ns.bits, "answer", "answer".len, JSValue.fromNumber(40).bits));
            try testing.expectEqual(@as(u32, 0), api.set_prop(rt, ns.bits, "default", "default".len, JSValue.fromNumber(2).bits));
            try testing.expectEqual(@as(u32, 0), api.register_native_module(rt, "z:native", "z:native".len, ns.bits));
        }

        // 821: runPreload + runScriptFile via unified bytecode entrypoint
        {
            const p_val = try interp.runPreload("var preload_base = 7;");
            defer p_val.deinit();
            const s_val = try interp.runScriptFile("entry.js", "function addBase(x) { return x + preload_base; } addBase(3);");
            defer s_val.deinit();
            try testing.expect(s_val.isNumber());
            try testing.expectEqual(@as(f64, 10), s_val.asNumber());
        }

        // 822: evalSource (strict) via unified bytecode entrypoint
        {
            const e_val = try interp.evalSource(interp.script_env.?, "const k = 12; k * 3;");
            defer e_val.deinit();
            try testing.expect(e_val.isNumber());
            try testing.expectEqual(@as(f64, 36), e_val.asNumber());
        }

        // 823: ESM importing synthetic native module + re-exports + live bindings + import.meta
        {
            const rec = try interp.loadModule("mem:entry", null);
            const sum_v = rec.env.?.get("sum").?;
            try testing.expect(sum_v.isNumber());
            // 40 (answer) + 2 (default) + 10 (initial count) + 15 (after inc()) = 67
            try testing.expectEqual(@as(f64, 67), sum_v.asNumber());
            const meta_v = rec.env.?.get("hasMeta").?;
            try testing.expect(meta_v.isBool());
            try testing.expect(meta_v.asBool());
        }

        // 824: GC safety with 0 leaks / 0 write-after-free
        interp.collectGarbage();
    }
}

test "phase 3D-4 parity: import.defer(), import.source(), and multi-realm CallFrame" {
    const abi_rt = @import("abi_rt");
    const JSValue = @import("zvalue").JSValue;
    const setup =
        \\var code = 0;
        \\(async function() {
        \\  // 831: import.defer() resolves synthetic native module namespace
        \\  var d = await import.defer("z:defer-test");
        \\  if (d.val !== 99) { code = 831; return; }
        \\
        \\  // 832: import.source() resolves <module source> synthetic object
        \\  var s = await import.source("<module source>");
        \\  if (typeof s !== "object" || s === null) { code = 832; return; }
        \\
        \\  // 833: cross-realm call via ShadowRealm preserves caller realm
        \\  var sr = new ShadowRealm();
        \\  var fn = sr.evaluate("x => x * 2 + 1");
        \\  if (fn(20) !== 41) { code = 833; return; }
        \\
        \\  code = 1;
        \\})();
    ;
    for ([_]bool{ false, true }) |use_vm| {
        var out = std.Io.Writer.Allocating.init(testing.allocator);
        defer out.deinit();
        var interp = try zinterpreter.Interpreter.init(testing.allocator, &out.writer);
        defer interp.deinit();
        interp.compile_options.use_bytecode_vm = use_vm;

        const api = abi_rt.zrt_host_api();
        const rt: *abi_rt.RtHandle = @ptrCast(&interp);
        {
            const ns = try interp.gcNewObject();
            defer ns.deinit();
            try testing.expectEqual(@as(u32, 0), api.set_prop(rt, ns.bits, "val", "val".len, JSValue.fromNumber(99).bits));
            try testing.expectEqual(@as(u32, 0), api.register_native_module(rt, "z:defer-test", "z:defer-test".len, ns.bits));
        }

        {
            const r1 = try interp.run(setup);
            defer r1.deinit();
            try interp.runEventLoop();
            const r2 = try interp.run("code;");
            defer r2.deinit();
            try testing.expect(r2.isNumber());
            try testing.expectEqual(@as(f64, 1), r2.asNumber());
        }
        interp.collectGarbage();
    }
}

test "phase 3D-5 parity: ESM module top-level body in bytecode with live bindings" {
    const MemLoader = struct {
        fn load(_: *anyopaque, arena: std.mem.Allocator, specifier: []const u8, _: ?[]const u8) anyerror!?zinterpreter.LoadedModule {
            if (std.mem.eql(u8, specifier, "esm:counter")) {
                return .{
                    .path = try arena.dupe(u8, "esm:counter"),
                    .source = try arena.dupe(u8,
                        \\export let count = 1;
                        \\count = count + 4;
                        \\export function bump(n) { count = count + n; return count; }
                        \\export default 100;
                    ),
                };
            }
            if (std.mem.eql(u8, specifier, "esm:entry")) {
                return .{
                    .path = try arena.dupe(u8, "esm:entry"),
                    .source = try arena.dupe(u8,
                        \\import def, { count, bump } from "esm:counter";
                        \\export { count, bump } from "esm:counter";
                        \\export const isThisUndef = (this === undefined);
                        \\export const hasMeta = (typeof import.meta === "object" && import.meta !== null);
                        \\export const before = count;
                        \\export const bumped = bump(10);
                        \\export const after = count;
                        \\export const defVal = def;
                    ),
                };
            }
            return null;
        }
    };

    for ([_]bool{ false, true }) |use_vm| {
        var out = std.Io.Writer.Allocating.init(testing.allocator);
        defer out.deinit();
        var interp = try zinterpreter.Interpreter.init(testing.allocator, &out.writer);
        defer interp.deinit();
        interp.compile_options.use_bytecode_vm = use_vm;
        var dummy_ctx: u8 = 0;
        interp.module_loader = .{ .ctx = &dummy_ctx, .load = MemLoader.load };

        const rec = try interp.loadModule("esm:entry", null);
        const env = rec.env.?;
        // 841: this === undefined at module top-level
        try testing.expect(env.get("isThisUndef").?.asBool());
        // 842: import.meta in module top-level
        try testing.expect(env.get("hasMeta").?.asBool());
        // 843: non-hoistable export default expression
        try testing.expectEqual(@as(f64, 100), env.get("defVal").?.asNumber());
        // 844: export let live binding mutated at top-level (1 -> 5) and via exported fn (5 -> 15)
        try testing.expectEqual(@as(f64, 5), env.get("before").?.asNumber());
        try testing.expectEqual(@as(f64, 15), env.get("bumped").?.asNumber());
        try testing.expectEqual(@as(f64, 15), env.get("after").?.asNumber());

        // 845: GC safety with 0 leaks / 0 write-after-free
        interp.collectGarbage();
    }
}

test "phase 3 close criterion: zero tree-walker fallbacks on core, closure, and ESM flows" {
    const MemLoader = struct {
        fn load(_: *anyopaque, arena: std.mem.Allocator, specifier: []const u8, _: ?[]const u8) anyerror!?zinterpreter.LoadedModule {
            if (std.mem.eql(u8, specifier, "p3:dep")) {
                return .{
                    .path = try arena.dupe(u8, "p3:dep"),
                    .source = try arena.dupe(u8,
                        \\export let val = 10;
                        \\export function add(n) { val += n; return val; }
                        \\export default 5;
                    ),
                };
            }
            if (std.mem.eql(u8, specifier, "p3:entry")) {
                return .{
                    .path = try arena.dupe(u8, "p3:entry"),
                    .source = try arena.dupe(u8,
                        \\import d, { val, add } from "p3:dep";
                        \\export const total = d + val + add(7);
                    ),
                };
            }
            return null;
        }
    };

    var out = std.Io.Writer.Allocating.init(testing.allocator);
    defer out.deinit();
    var interp = try zinterpreter.Interpreter.init(testing.allocator, &out.writer);
    defer interp.deinit();
    interp.compile_options.use_bytecode_vm = true;
    var dummy_ctx: u8 = 0;
    interp.module_loader = .{ .ctx = &dummy_ctx, .load = MemLoader.load };

    // 1. Preload + script file + evalSource
    {
        const p = try interp.runPreload("var base = 3;");
        defer p.deinit();
        try testing.expectEqual(@as(usize, 0), interp.tw_fallbacks.unsupported_syntax);
        try testing.expectEqual(@as(usize, 0), interp.tw_fallbacks.unknown_local);
        try testing.expectEqual(@as(usize, 0), interp.tw_fallbacks.unsupported_opcode);
        try testing.expectEqual(@as(usize, 0), interp.tw_fallbacks.fn_class_context);

        const s = try interp.runScriptFile("main.js",
            \\function makeAdder(x) { return function(y) { return x + y + base; }; }
            \\var f = makeAdder(4);
            \\var sum = 0;
            \\for (let i = 0; i < 5; i++) { sum += f(i); }
            \\sum;
        );
        defer s.deinit();
        try testing.expectEqual(@as(f64, 45), s.asNumber());
        try testing.expectEqual(@as(usize, 0), interp.tw_fallbacks.unsupported_syntax);
        try testing.expectEqual(@as(usize, 0), interp.tw_fallbacks.unknown_local);
        try testing.expectEqual(@as(usize, 0), interp.tw_fallbacks.unsupported_opcode);
        try testing.expectEqual(@as(usize, 0), interp.tw_fallbacks.fn_class_context);

        const e = try interp.evalSource(interp.script_env.?, "const k = 6; k * 7;");
        defer e.deinit();
        try testing.expectEqual(@as(f64, 42), e.asNumber());
        try testing.expectEqual(@as(usize, 0), interp.tw_fallbacks.unsupported_syntax);
        try testing.expectEqual(@as(usize, 0), interp.tw_fallbacks.unknown_local);
        try testing.expectEqual(@as(usize, 0), interp.tw_fallbacks.unsupported_opcode);
        try testing.expectEqual(@as(usize, 0), interp.tw_fallbacks.fn_class_context);
    }

    // 2. Synchronous ESM module with live bindings + default export
    {
        const rec = try interp.loadModule("p3:entry", null);
        // 5 (d) + 10 (initial val) + 17 (after add(7)) = 32
        try testing.expectEqual(@as(f64, 32), rec.env.?.get("total").?.asNumber());
        try testing.expectEqual(@as(usize, 0), interp.tw_fallbacks.unsupported_syntax);
        try testing.expectEqual(@as(usize, 0), interp.tw_fallbacks.unknown_local);
        try testing.expectEqual(@as(usize, 0), interp.tw_fallbacks.unsupported_opcode);
        try testing.expectEqual(@as(usize, 0), interp.tw_fallbacks.module_tla);
        try testing.expectEqual(@as(usize, 0), interp.tw_fallbacks.fn_class_context);
    }

    // 3. Zero fallbacks to the AST Tree-Walker across all executed flows
    try testing.expectEqual(@as(usize, 0), interp.tw_fallbacks.total());
    interp.collectGarbage();
}
