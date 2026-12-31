//! Stage 3 `ShadowRealm` and `WrappedFunction` specification tests.
const std = @import("std");
const testing = std.testing;
const zinterpreter = @import("zinterpreter");
const helpers = @import("helpers.zig");

fn expectBool(source: []const u8, expected: bool) !void {
    try helpers.runAndCheck(source, expected, struct {
        fn check(want: bool, result: helpers.Result) !void {
            try testing.expect(result.value.isBool());
            try testing.expectEqual(want, result.value.asBool());
        }
    }.check);
}

test "ShadowRealm: constructor, prototype, descriptors, and @@toStringTag" {
    try expectBool(
        \\var dSR = Object.getOwnPropertyDescriptor(globalThis, "ShadowRealm");
        \\var dProto = Object.getOwnPropertyDescriptor(ShadowRealm, "prototype");
        \\var dCtor = Object.getOwnPropertyDescriptor(ShadowRealm.prototype, "constructor");
        \\var dTag = Object.getOwnPropertyDescriptor(ShadowRealm.prototype, Symbol.toStringTag);
        \\var dEval = Object.getOwnPropertyDescriptor(ShadowRealm.prototype, "evaluate");
        \\var dImp = Object.getOwnPropertyDescriptor(ShadowRealm.prototype, "importValue");
        \\var noNew = false;
        \\try { ShadowRealm(); } catch (e) { noNew = e instanceof TypeError; }
        \\var evalCtor = false;
        \\try { new ShadowRealm.prototype.evaluate(); } catch (e) { evalCtor = e instanceof TypeError; }
        \\var impCtor = false;
        \\try { new ShadowRealm.prototype.importValue(); } catch (e) { impCtor = e instanceof TypeError; }
        \\var r = new ShadowRealm();
        \\typeof ShadowRealm === "function" &&
        \\ShadowRealm.length === 0 &&
        \\ShadowRealm.name === "ShadowRealm" &&
        \\Object.getPrototypeOf(ShadowRealm) === Function.prototype &&
        \\dSR.writable === true && dSR.enumerable === false && dSR.configurable === true &&
        \\dProto.writable === false && dProto.enumerable === false && dProto.configurable === false &&
        \\dCtor.value === ShadowRealm && dCtor.writable === true && dCtor.enumerable === false && dCtor.configurable === true &&
        \\dTag.value === "ShadowRealm" && dTag.writable === false && dTag.enumerable === false && dTag.configurable === true &&
        \\dEval.writable === true && dEval.enumerable === false && dEval.configurable === true &&
        \\ShadowRealm.prototype.evaluate.length === 1 &&
        \\ShadowRealm.prototype.evaluate.name === "evaluate" &&
        \\dImp.writable === true && dImp.enumerable === false && dImp.configurable === true &&
        \\ShadowRealm.prototype.importValue.length === 2 &&
        \\ShadowRealm.prototype.importValue.name === "importValue" &&
        \\noNew && evalCtor && impCtor &&
        \\Object.getPrototypeOf(r) === ShadowRealm.prototype &&
        \\Object.prototype.toString.call(r) === "[object ShadowRealm]"
    , true);
}

test "ShadowRealm.prototype.evaluate: primitives, symbols, scoping, sloppy vs strict, globalThis" {
    try helpers.runAndCheck(
        \\var r = new ShadowRealm();
        \\var fails = [];
        \\function chk(name, cond) { if (!cond) fails.push(name); }
        \\chk("sym", r.evaluate('Symbol.for("sr_sym")') === Symbol.for("sr_sym"));
        \\chk("num", r.evaluate('1 + 2') === 3);
        \\chk("str", r.evaluate('"hi"') === "hi");
        \\chk("bool", r.evaluate('true') === true);
        \\chk("null", r.evaluate('null') === null);
        \\chk("undef", r.evaluate('undefined') === undefined);
        \\chk("bigint", r.evaluate('10n') === 10n);
        \\chk("r1", r.evaluate('var x = 10; let y = 5; x + y') === 15);
        \\chk("r2", r.evaluate('let y = 20; x + y') === 30);
        \\var sloppyFn = r.evaluate('function lol() { arguments = 42; return arguments; } lol');
        \\chk("sloppyFn", sloppyFn() === 42);
        \\chk("sloppyVar", r.evaluate('var public = 1; 42') === 42);
        \\chk("proto", r.evaluate(`
        \\  var p = { protoProp: 77 };
        \\  globalThis.__proto__ = p;
        \\  Object.getPrototypeOf(globalThis) === p && globalThis.protoProp === 77
        \\`) === true);
        \\var syntaxErr = false;
        \\try { r.evaluate('...'); } catch (e) { syntaxErr = e instanceof SyntaxError; }
        \\chk("syntaxErr", syntaxErr);
        \\var strictSyntaxErr = false;
        \\try { r.evaluate('"use strict"; throw "nope"; var public = 1;'); } catch (e) { strictSyntaxErr = e instanceof SyntaxError; }
        \\chk("strictSyntaxErr", strictSyntaxErr);
        \\var runtimeWrapped = false;
        \\try { r.evaluate('throw new ReferenceError("boom")'); } catch (e) { runtimeWrapped = e instanceof TypeError; }
        \\chk("runtimeWrapped", runtimeWrapped);
        \\var innerEvalSyntax = false;
        \\try { r.evaluate('eval("...")'); } catch (e) { innerEvalSyntax = e instanceof TypeError; }
        \\chk("innerEvalSyntax", innerEvalSyntax);
        \\var nonStr = false;
        \\try { r.evaluate(123); } catch (e) { nonStr = e instanceof TypeError; }
        \\chk("nonStr", nonStr);
        \\var nonPrim = false;
        \\try { r.evaluate('({})'); } catch (e) { nonPrim = e instanceof TypeError; }
        \\chk("nonPrim", nonPrim);
        \\var badThis = false;
        \\try { ShadowRealm.prototype.evaluate.call({}, '1'); } catch (e) { badThis = e instanceof TypeError; }
        \\chk("badThis", badThis);
        \\fails.join(",")
    , @as([]const u8, ""), struct {
        fn check(want: []const u8, result: helpers.Result) !void {
            try testing.expect(result.value.isString());
            try testing.expectEqualStrings(want, result.value.asString().value.slice());
        }
    }.check);
}

test "WrappedFunction: name, length, revoked proxy, throwing traps, and boundary enforcement" {
    try expectBool(
        \\var r = new ShadowRealm();
        \\var w1 = r.evaluate('function add(a, b) { return a + b; } add.secret = 99; add');
        \\var w2 = r.evaluate('add');
        \\var wDel = r.evaluate('function f(a) {} delete f.length; f');
        \\var wInf = r.evaluate('function g() {} Object.defineProperty(g, "length", { get: () => Infinity, configurable: true }); g');
        \\var wNeg = r.evaluate('function h() {} Object.defineProperty(h, "length", { get: () => -5, configurable: true }); h');
        \\var wNameAcc = r.evaluate('function k() {} Object.defineProperty(k, "name", { get: () => "custom", configurable: true }); k');
        \\var wNameNonStr = r.evaluate('function m() {} Object.defineProperty(m, "name", { value: 123, configurable: true }); m');
        \\var dLen = Object.getOwnPropertyDescriptor(w1, "length");
        \\var dName = Object.getOwnPropertyDescriptor(w1, "name");
        \\var delLenOk = delete w2.length && !Object.prototype.hasOwnProperty.call(w2, "length") && Object.getOwnPropertyDescriptor(w2, "length") === undefined;
        \\var delNameOk = delete w2.name && !Object.prototype.hasOwnProperty.call(w2, "name") && Object.getOwnPropertyDescriptor(w2, "name") === undefined;
        \\var wrapThrowName = false;
        \\try { r.evaluate('const fn = () => {}; Object.defineProperty(fn, "name", { get() { throw new Error(); } }); fn;'); } catch (e) { wrapThrowName = e instanceof TypeError; }
        \\var wrapThrowLen = false;
        \\try { r.evaluate('const fn = () => {}; Object.defineProperty(fn, "length", { get() { throw new Error(); } }); fn;'); } catch (e) { wrapThrowLen = e instanceof TypeError; }
        \\var wrapThrowProxy = false;
        \\try { r.evaluate('new Proxy(() => {}, { getOwnPropertyDescriptor() { throw new Error(); } })'); } catch (e) { wrapThrowProxy = e instanceof TypeError; }
        \\var wRev = r.evaluate('globalThis.rev = Proxy.revocable(() => 1, {}); globalThis.rev.proxy');
        \\r.evaluate('globalThis.rev.revoke()');
        \\var callRev = false;
        \\try { wRev(); } catch (e) { callRev = e instanceof TypeError; }
        \\var callCtor = false;
        \\try { new w1(); } catch (e) { callCtor = e instanceof TypeError; }
        \\var badArg = false;
        \\try { w1({}); } catch (e) { badArg = e instanceof TypeError; }
        \\var retObj = r.evaluate('() => ({})');
        \\var badRet = false;
        \\try { retObj(); } catch (e) { badRet = e instanceof TypeError; }
        \\var proxied = new Proxy(w1, { apply(t, _, a) { return t({ x: 1 }); } });
        \\var proxiedBad = false;
        \\try { proxied(1); } catch (e) { proxiedBad = e instanceof TypeError; }
        \\w1 !== w2 &&
        \\w1(3, 4) === 7 &&
        \\w1.secret === undefined &&
        \\dLen.value === 2 && dLen.writable === false && dLen.enumerable === false && dLen.configurable === true &&
        \\dName.value === "add" && dName.writable === false && dName.enumerable === false && dName.configurable === true &&
        \\delLenOk && delNameOk &&
        \\wDel.length === 0 &&
        \\wInf.length === Infinity &&
        \\wNeg.length === 0 &&
        \\wNameAcc.name === "custom" &&
        \\wNameNonStr.name === "" &&
        \\wrapThrowName && wrapThrowLen && wrapThrowProxy && callRev && callCtor && badArg && badRet && proxiedBad
    , true);
}

test "ShadowRealm: cross-realm constructor, caller-realm errors/protos, sibling & nested realms" {
    try expectBool(
        \\var other = $262.createRealm().global;
        \\var yetAnother = $262.createRealm().global;
        \\var sr = Reflect.construct(other.ShadowRealm, []);
        \\var errObj = false;
        \\try { sr.evaluate('globalThis'); } catch (e) { errObj = e instanceof other.TypeError; }
        \\var errSyn = false;
        \\try { sr.evaluate('...'); } catch (e) { errSyn = e instanceof other.SyntaxError; }
        \\var fnOther = sr.evaluate('() => () => 1');
        \\var fnYet = yetAnother.ShadowRealm.prototype.evaluate.call(sr, '() => () => 2');
        \\var argErrYet = false;
        \\try { fnYet({}); } catch (e) { argErrYet = e instanceof yetAnother.TypeError; }
        \\var r1 = new ShadowRealm();
        \\var r2 = new ShadowRealm();
        \\var inc1 = r1.evaluate('globalThis.n = 0; () => ++globalThis.n');
        \\var pass2 = r2.evaluate('globalThis.saved = null; (fn) => (globalThis.saved = fn)');
        \\var rewrapped = pass2(inc1);
        \\var from2 = r2.evaluate('globalThis.saved');
        \\var c1 = from2();
        \\var c2 = rewrapped();
        \\var n1 = r1.evaluate('globalThis.n');
        \\$262.gc();
        \\Object.getPrototypeOf(sr) === other.ShadowRealm.prototype &&
        \\errObj && errSyn && argErrYet &&
        \\Object.getPrototypeOf(fnOther) === other.Function.prototype &&
        \\Object.getPrototypeOf(fnOther()) === other.Function.prototype &&
        \\Object.getPrototypeOf(fnYet) === yetAnother.Function.prototype &&
        \\Object.getPrototypeOf(fnYet()) === yetAnother.Function.prototype &&
        \\rewrapped !== inc1 && from2 !== inc1 && from2 !== rewrapped &&
        \\c1 === 1 && c2 === 2 && n1 === 2
    , true);
}

test "ShadowRealm.prototype.importValue: validation, specifier ToString, and module loader" {
    try expectBool(
        \\var r = new ShadowRealm();
        \\var called = 0;
        \\var badSpec = Object.create(null);
        \\badSpec.valueOf = function() { called++; throw new RangeError("spec"); };
        \\var specThrew = false;
        \\try { r.importValue(badSpec); } catch (e) { specThrew = e instanceof RangeError; }
        \\var expCalled = 0;
        \\var badExp = { toString() { expCalled++; throw new RangeError("exp"); } };
        \\var expThrew = false;
        \\try { r.importValue("", badExp); } catch (e) { expThrew = e instanceof TypeError; }
        \\var badThis = false;
        \\try { ShadowRealm.prototype.importValue.call({}, "a", "b"); } catch (e) { badThis = e instanceof TypeError; }
        \\var rejOk = false;
        \\r.importValue("./missing.js", "x").catch(e => { rejOk = e instanceof TypeError; });
        \\specThrew && called === 1 && expThrew && expCalled === 0 && badThis
    , true);

    const Loader = struct {
        fn load(_: *anyopaque, arena: std.mem.Allocator, specifier: []const u8, _: ?[]const u8) anyerror!?zinterpreter.LoadedModule {
            if (std.mem.eql(u8, specifier, "./ok.js")) {
                return .{
                    .path = try arena.dupe(u8, "/ok.js"),
                    .source = try arena.dupe(u8, "export const x = 42; export function mul(a, b) { return a * b; } export const obj = {};"),
                };
            }
            if (std.mem.eql(u8, specifier, "./bad.js")) {
                return .{
                    .path = try arena.dupe(u8, "/bad.js"),
                    .source = try arena.dupe(u8, "export const = ;"),
                };
            }
            return null;
        }
    };
    var dummy: u8 = 0;
    var out_buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&out_buf);
    var interp_inst = try zinterpreter.Interpreter.init(testing.allocator, &w);
    defer interp_inst.deinit();
    interp_inst.setModuleLoader(.{ .ctx = &dummy, .load = Loader.load });

    const res = try interp_inst.run(
        \\globalThis.out = [];
        \\var r = new ShadowRealm();
        \\r.importValue("./ok.js", "x").then(v => out.push("x:" + v));
        \\r.importValue("./ok.js", "mul").then(fn => out.push("mul:" + fn(6, 7)));
        \\r.importValue("./ok.js", "obj").catch(e => out.push("obj:" + (e instanceof TypeError)));
        \\r.importValue("./ok.js", "missing").catch(e => out.push("missing:" + (e instanceof TypeError)));
        \\r.importValue("./bad.js", "x").catch(e => out.push("bad:" + (e instanceof TypeError)));
        \\r.importValue("./nope.js", "x").catch(e => out.push("nope:" + (e instanceof TypeError)));
        \\true
    );
    res.deinit();

    const check = try interp_inst.run("out.join(',')");
    defer check.deinit();
    try testing.expect(check.isString());
    try testing.expectEqualStrings(
        "x:42,mul:42,obj:true,missing:true,bad:true,nope:true",
        check.asString().value.slice(),
    );
}
