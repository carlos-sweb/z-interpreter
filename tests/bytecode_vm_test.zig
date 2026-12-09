const std = @import("std");
const testing = std.testing;
const zinterpreter = @import("zinterpreter");
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;
const nan_box = @import("zinterpreter").nan_box;
const NaNBoxedValue = nan_box.NaNBoxedValue;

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

test "NaNBoxedValue layout and size" {
    try testing.expectEqual(@as(usize, 8), @sizeOf(NaNBoxedValue));
    try testing.expectEqual(@as(usize, 8), @alignOf(NaNBoxedValue));
}

test "NaNBoxedValue roundtrip and helpers" {
    // 5. Roundtrip .number = 42.5
    {
        const v = JSValue.fromNumber(42.5);
        const nb = try NaNBoxedValue.fromJSValue(v, null);
        try testing.expect(nb.isNumber());
        try testing.expectEqual(@as(f64, 42.5), nb.asNumber());
        const back = nb.toJSValue();
        try testing.expect(back.isNumber());
        try testing.expectEqual(@as(f64, 42.5), back.asNumber());
    }

    // .number = nan (positive)
    {
        const v = JSValue.fromNumber(std.math.nan(f64));
        const nb = try NaNBoxedValue.fromJSValue(v, null);
        try testing.expect(nb.isNumber());
        try testing.expect(std.math.isNan(nb.asNumber()));
        try testing.expectEqual(NaNBoxedValue.CANONICAL_NAN, nb.bits);
        const back = nb.toJSValue();
        try testing.expect(back.isNumber());
        try testing.expect(std.math.isNan(back.asNumber()));
    }

    // .number = -nan (canonicalized to positive)
    {
        const neg_nan: f64 = @bitCast(@as(u64, 0xFFF8_0000_0000_0000));
        const v = JSValue.fromNumber(neg_nan);
        const nb = try NaNBoxedValue.fromJSValue(v, null);
        try testing.expect(nb.isNumber());
        try testing.expect(std.math.isNan(nb.asNumber()));
        try testing.expectEqual(NaNBoxedValue.CANONICAL_NAN, nb.bits);
        const back = nb.toJSValue();
        try testing.expect(back.isNumber());
        try testing.expect(std.math.isNan(back.asNumber()));
    }

    // .boolean = true / false
    {
        const v_true = JSValue.fromBool(true);
        const nb_true = try NaNBoxedValue.fromJSValue(v_true, null);
        try testing.expect(!nb_true.isNumber());
        const back_true = nb_true.toJSValue();
        try testing.expect(back_true.isBool() and back_true.asBool() == true);

        const v_false = JSValue.fromBool(false);
        const nb_false = try NaNBoxedValue.fromJSValue(v_false, null);
        try testing.expect(!nb_false.isNumber());
        const back_false = nb_false.toJSValue();
        try testing.expect(back_false.isBool() and back_false.asBool() == false);
    }

    // .null, .undefined
    {
        const v_null = JSValue.NULL;
        const nb_null = try NaNBoxedValue.fromJSValue(v_null, null);
        try testing.expect(!nb_null.isNumber());
        const back_null = nb_null.toJSValue();
        try testing.expect(back_null.isNull());

        const v_undef = JSValue.UNDEFINED;
        const nb_undef = try NaNBoxedValue.fromJSValue(v_undef, null);
        try testing.expect(!nb_undef.isNumber());
        const back_undef = nb_undef.toJSValue();
        try testing.expect(back_undef.isUndefined());
    }

    // .string = "hello" (pointer equality)
    {
        const str = try JSValue.newString(testing.allocator, "hello");
        defer str.deinit();
        const nb = try NaNBoxedValue.fromJSValue(str, null);
        try testing.expect(!nb.isNumber());
        const back = nb.toJSValueNoRetain();
        try testing.expect(back.isString());
        try testing.expectEqual(str.asString(), back.asString());
    }

    // .array = [...] (pointer equality)
    {
        const arr = try JSValue.newArray(testing.allocator);
        defer arr.deinit();
        const nb = try NaNBoxedValue.fromJSValue(arr, null);
        try testing.expect(!nb.isNumber());
        const back = nb.toJSValueNoRetain();
        try testing.expect(back.isArray());
        try testing.expectEqual(arr.asArray(), back.asArray());
    }

    // .object = {...} (pointer equality)
    {
        const obj = try JSValue.newObject(testing.allocator);
        defer obj.deinit();
        const nb = try NaNBoxedValue.fromJSValue(obj, null);
        try testing.expect(!nb.isNumber());
        const back = nb.toJSValueNoRetain();
        try testing.expect(back.isObject());
        try testing.expectEqual(obj.asObject(), back.asObject());
    }

    // TAG_OTHER variants roundtrip
    // 1. set
    {
        const val = try JSValue.newSet(testing.allocator);
        defer val.deinit();
        const nb = try NaNBoxedValue.fromJSValue(val, testing.allocator);
        defer nb.deinit();
        try testing.expect(!nb.isNumber());
        const back = nb.toJSValueNoRetain();
        try testing.expect(back.isSet());
        try testing.expectEqual(val.asSet(), back.asSet());

        // toJSValue() creates an owned JSValue reference
        const owned_back = nb.toJSValue();
        defer owned_back.deinit();
        try testing.expect(owned_back.isSet());
        try testing.expectEqual(val.asSet(), owned_back.asSet());
    }

    // 2. @"error"
    {
        const val = try JSValue.newError(testing.allocator, .type_error, "test error");
        defer val.deinit();
        const nb = try NaNBoxedValue.fromJSValue(val, testing.allocator);
        defer nb.deinit();
        try testing.expect(!nb.isNumber());
        const back = nb.toJSValueNoRetain();
        try testing.expect(back.isError());
        try testing.expectEqual(val.asError(), back.asError());
    }

    // 3. date
    {
        const val = try JSValue.newDate(testing.allocator, 1700000000000);
        defer val.deinit();
        const nb = try NaNBoxedValue.fromJSValue(val, testing.allocator);
        defer nb.deinit();
        try testing.expect(!nb.isNumber());
        const back = nb.toJSValueNoRetain();
        try testing.expect(back.isDate());
        try testing.expectEqual(val.asDate(), back.asDate());
    }

    // 4. promise
    {
        const val = try JSValue.newPromise(testing.allocator);
        defer val.deinit();
        const nb = try NaNBoxedValue.fromJSValue(val, testing.allocator);
        defer nb.deinit();
        try testing.expect(!nb.isNumber());
        const back = nb.toJSValueNoRetain();
        try testing.expect(back.isPromise());
        try testing.expectEqual(val.asPromise(), back.asPromise());
    }

    // 5. proxy
    {
        const target = try JSValue.newObject(testing.allocator);
        const handler = try JSValue.newObject(testing.allocator);
        const val = try JSValue.newProxy(testing.allocator, target, handler);
        defer val.deinit();
        const nb = try NaNBoxedValue.fromJSValue(val, testing.allocator);
        defer nb.deinit();
        try testing.expect(!nb.isNumber());
        const back = nb.toJSValueNoRetain();
        try testing.expect(back.isProxy());
        try testing.expectEqual(val.asProxy(), back.asProxy());
    }

    // 6. array_buffer
    {
        const val = try JSValue.newArrayBuffer(testing.allocator, 32);
        defer val.deinit();
        const nb = try NaNBoxedValue.fromJSValue(val, testing.allocator);
        defer nb.deinit();
        try testing.expect(!nb.isNumber());
        const back = nb.toJSValueNoRetain();
        try testing.expect(back.isArrayBuffer());
        try testing.expectEqual(val.asArrayBuffer(), back.asArrayBuffer());
    }

    // 7. data_view
    {
        const buf = try JSValue.newArrayBuffer(testing.allocator, 32);
        const val = try JSValue.newDataView(testing.allocator, buf, 0, null);
        defer val.deinit();
        const nb = try NaNBoxedValue.fromJSValue(val, testing.allocator);
        defer nb.deinit();
        try testing.expect(!nb.isNumber());
        const back = nb.toJSValueNoRetain();
        try testing.expect(back.isDataView());
        try testing.expectEqual(val.asDataView(), back.asDataView());
    }

    // 8. typed_array
    {
        const buf = try JSValue.newArrayBuffer(testing.allocator, 32);
        const val = try JSValue.newTypedArray(testing.allocator, buf, 0, null, .u8);
        defer val.deinit();
        const nb = try NaNBoxedValue.fromJSValue(val, testing.allocator);
        defer nb.deinit();
        try testing.expect(!nb.isNumber());
        const back = nb.toJSValueNoRetain();
        try testing.expect(back.isTypedArray());
        try testing.expectEqual(val.asTypedArray(), back.asTypedArray());
    }

    // TAG_OTHER requires allocator: error.UnsupportedValue when null
    {
        const val = try JSValue.newSet(testing.allocator);
        defer val.deinit();
        try testing.expectError(error.UnsupportedValue, NaNBoxedValue.fromJSValue(val, null));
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
