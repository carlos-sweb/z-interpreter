//! Multi-realm execution & `$262.createRealm()` specification tests.
const std = @import("std");
const testing = std.testing;
const helpers = @import("helpers.zig");

fn expectBool(source: []const u8, expected: bool) !void {
    try helpers.runAndCheck(source, expected, struct {
        fn check(want: bool, result: helpers.Result) !void {
            try testing.expect(result.value.isBool());
            try testing.expectEqual(want, result.value.asBool());
        }
    }.check);
}

test "createRealm: distinct globals, intrinsics, and nested realms" {
    try expectBool(
        \\var r1 = $262.createRealm();
        \\var g1 = r1.global;
        \\var r2 = r1.createRealm();
        \\var g2 = r2.global;
        \\$262.global === globalThis &&
        \\g1 !== globalThis &&
        \\g2 !== globalThis &&
        \\g1 !== g2 &&
        \\g1.globalThis === g1 &&
        \\g1.Object !== Object &&
        \\g1.Object.prototype !== Object.prototype &&
        \\g1.Array !== Array &&
        \\g1.Array.prototype !== Array.prototype &&
        \\g1.Function !== Function &&
        \\g1.Function.prototype !== Function.prototype &&
        \\g1.Error !== Error &&
        \\g1.TypeError !== TypeError &&
        \\g2.Array !== g1.Array
    , true);
}

test "createRealm: evalScript and global property isolation" {
    try expectBool(
        \\var r = $262.createRealm();
        \\var other = r.global;
        \\r.evalScript("var x = 42; let y = 7; function add(a) { return a + x + y; }");
        \\other.z = 99;
        \\var descArr = Object.getOwnPropertyDescriptor(other, "Array");
        \\var descX = Object.getOwnPropertyDescriptor(other, "x");
        \\var descZ = Object.getOwnPropertyDescriptor(other, "z");
        \\var deletedZ = delete other.z;
        \\var deletedX = false;
        \\try { deletedX = delete other.x; } catch (e) {}
        \\typeof x === "undefined" &&
        \\other.x === 42 &&
        \\other.add(1) === 50 &&
        \\"Array" in other &&
        \\"x" in other &&
        \\!("y" in other) &&
        \\descArr.value === other.Array &&
        \\descArr.enumerable === false &&
        \\descX.value === 42 &&
        \\descX.configurable === false &&
        \\descZ.value === 99 &&
        \\descZ.enumerable === true &&
        \\deletedZ === true &&
        \\!("z" in other) &&
        \\deletedX === false &&
        \\other.x === 42
    , true);
}

test "createRealm: agent-wide well-known symbols and Symbol.for registry" {
    try expectBool(
        \\var other = $262.createRealm().global;
        \\Symbol.iterator === other.Symbol.iterator &&
        \\Symbol.asyncIterator === other.Symbol.asyncIterator &&
        \\Symbol.hasInstance === other.Symbol.hasInstance &&
        \\Symbol.toPrimitive === other.Symbol.toPrimitive &&
        \\Symbol.toStringTag === other.Symbol.toStringTag &&
        \\Symbol.species === other.Symbol.species &&
        \\Symbol.isConcatSpreadable === other.Symbol.isConcatSpreadable &&
        \\Symbol.match === other.Symbol.match &&
        \\Symbol.matchAll === other.Symbol.matchAll &&
        \\Symbol.replace === other.Symbol.replace &&
        \\Symbol.search === other.Symbol.search &&
        \\Symbol.split === other.Symbol.split &&
        \\Symbol.unscopables === other.Symbol.unscopables &&
        \\Symbol.dispose === other.Symbol.dispose &&
        \\Symbol.asyncDispose === other.Symbol.asyncDispose &&
        \\Symbol.for("shared-key") === other.Symbol.for("shared-key") &&
        \\other.Symbol.keyFor(Symbol.for("shared-key")) === "shared-key"
    , true);
}

test "createRealm: bidirectional Object.getPrototypeOf across all built-in types" {
    try expectBool(
        \\var r = $262.createRealm();
        \\var other = r.global;
        \\var rootArr = [1, 2];
        \\var otherArr = other.eval("[1, 2]");
        \\var otherJsonArr = other.JSON.parse("[1, 2]");
        \\var otherDate = new other.Date(0);
        \\var otherRe = other.eval("/abc/g");
        \\var otherMap = new other.Map();
        \\var otherSet = new other.Set();
        \\var otherProm = new other.Promise(function(res) { res(1); });
        \\var otherAB = new other.ArrayBuffer(8);
        \\var otherDV = new other.DataView(otherAB);
        \\var otherTA = new other.Int8Array(4);
        \\var otherFn = other.eval("function f() {}; f");
        \\var otherGen = other.eval("function* g() {}; g");
        \\var otherAsync = other.eval("async function a() {}; a");
        \\var otherErr = new other.TypeError("boom");
        \\var otherPD = new other.Temporal.PlainDate(2026, 1, 2);
        \\other.Object.getPrototypeOf(rootArr) === Array.prototype &&
        \\Object.getPrototypeOf(otherArr) === other.Array.prototype &&
        \\Object.getPrototypeOf(otherJsonArr) === other.Array.prototype &&
        \\Object.getPrototypeOf(otherDate) === other.Date.prototype &&
        \\Object.getPrototypeOf(otherRe) === other.RegExp.prototype &&
        \\Object.getPrototypeOf(otherMap) === other.Map.prototype &&
        \\Object.getPrototypeOf(otherSet) === other.Set.prototype &&
        \\Object.getPrototypeOf(otherProm) === other.Promise.prototype &&
        \\Object.getPrototypeOf(otherAB) === other.ArrayBuffer.prototype &&
        \\Object.getPrototypeOf(otherDV) === other.DataView.prototype &&
        \\Object.getPrototypeOf(otherTA) === other.Int8Array.prototype &&
        \\Object.getPrototypeOf(otherFn) === other.Function.prototype &&
        \\Object.getPrototypeOf(otherFn.prototype) === other.Object.prototype &&
        \\Object.getPrototypeOf(otherGen) === other.Object.getPrototypeOf(other.eval("(function*(){})")) &&
        \\Object.getPrototypeOf(otherAsync) === other.Object.getPrototypeOf(other.eval("(async function(){})")) &&
        \\Object.getPrototypeOf(otherErr) === other.TypeError.prototype &&
        \\Object.getPrototypeOf(other.TypeError) === other.Error &&
        \\Object.getPrototypeOf(otherPD) === other.Temporal.PlainDate.prototype &&
        \\Array.isArray(otherArr) &&
        \\other.Array.isArray(rootArr) &&
        \\Error.isError(otherErr) &&
        \\ArrayBuffer.isView(otherTA) &&
        \\ArrayBuffer.isView(otherDV)
    , true);
}

test "createRealm: Reflect.construct proto-from-ctor-realm across builtins" {
    try expectBool(
        \\var other = $262.createRealm().global;
        \\var C = new other.Function();
        \\C.prototype = null;
        \\var savedArrProto = other.Array.prototype;
        \\var savedTypeErrProto = other.TypeError.prototype;
        \\// Even if global bindings in `other` are overwritten, intrinsic protos persist:
        \\other.Array = null;
        \\other.TypeError = null;
        \\var oObj = Reflect.construct(Object, [], C);
        \\var oArr = Reflect.construct(Array, [1, 2], C);
        \\var oDate = Reflect.construct(Date, [0], C);
        \\var oRe = Reflect.construct(RegExp, ["a"], C);
        \\var oMap = Reflect.construct(Map, [], C);
        \\var oSet = Reflect.construct(Set, [], C);
        \\var oProm = Reflect.construct(Promise, [function() {}], C);
        \\var oErr = Reflect.construct(Error, ["e"], C);
        \\var oTErr = Reflect.construct(TypeError, ["te"], C);
        \\var oAErr = Reflect.construct(AggregateError, [[], "ae"], C);
        \\var oSErr = Reflect.construct(SuppressedError, [1, 2, "se"], C);
        \\var oAB = Reflect.construct(ArrayBuffer, [4], C);
        \\var oDV = Reflect.construct(DataView, [oAB], C);
        \\var oTA = Reflect.construct(Uint8Array, [4], C);
        \\var oWM = Reflect.construct(WeakMap, [], C);
        \\var oWS = Reflect.construct(WeakSet, [], C);
        \\var oWR = Reflect.construct(WeakRef, [{}], C);
        \\var oFR = Reflect.construct(FinalizationRegistry, [function() {}], C);
        \\var oDS = Reflect.construct(DisposableStack, [], C);
        \\var oADS = Reflect.construct(AsyncDisposableStack, [], C);
        \\var oFn = Reflect.construct(Function, ["return 1"], C);
        \\var oPD = Reflect.construct(Temporal.PlainDate, [2026, 3, 4], C);
        \\function UserCtor() {}
        \\var oUser = Reflect.construct(UserCtor, [], C);
        \\Object.getPrototypeOf(oObj) === other.Object.prototype &&
        \\Object.getPrototypeOf(oArr) === savedArrProto &&
        \\Object.getPrototypeOf(oDate) === other.Date.prototype &&
        \\Object.getPrototypeOf(oRe) === other.RegExp.prototype &&
        \\Object.getPrototypeOf(oMap) === other.Map.prototype &&
        \\Object.getPrototypeOf(oSet) === other.Set.prototype &&
        \\Object.getPrototypeOf(oProm) === other.Promise.prototype &&
        \\Object.getPrototypeOf(oErr) === other.Error.prototype &&
        \\Object.getPrototypeOf(oTErr) === savedTypeErrProto &&
        \\Object.getPrototypeOf(oAErr) === other.AggregateError.prototype &&
        \\Object.getPrototypeOf(oSErr) === other.SuppressedError.prototype &&
        \\Object.getPrototypeOf(oAB) === other.ArrayBuffer.prototype &&
        \\Object.getPrototypeOf(oDV) === other.DataView.prototype &&
        \\Object.getPrototypeOf(oTA) === other.Uint8Array.prototype &&
        \\Object.getPrototypeOf(oWM) === other.WeakMap.prototype &&
        \\Object.getPrototypeOf(oWS) === other.WeakSet.prototype &&
        \\Object.getPrototypeOf(oWR) === other.WeakRef.prototype &&
        \\Object.getPrototypeOf(oFR) === other.FinalizationRegistry.prototype &&
        \\Object.getPrototypeOf(oDS) === other.DisposableStack.prototype &&
        \\Object.getPrototypeOf(oADS) === other.AsyncDisposableStack.prototype &&
        \\Object.getPrototypeOf(oFn) === other.Function.prototype &&
        \\Object.getPrototypeOf(oPD) === other.Temporal.PlainDate.prototype &&
        \\Object.getPrototypeOf(oUser) === other.Object.prototype
    , true);
}

test "createRealm: 4-realm recursive Proxy/BoundFunction GetFunctionRealm and Proxy current realm" {
    try expectBool(
        \\var r1 = $262.createRealm().global;
        \\var r2 = $262.createRealm().global;
        \\var r3 = $262.createRealm().global;
        \\var f3 = new r3.Function();
        \\f3.prototype = null;
        \\var bf = r2.Function.prototype.bind.call(f3);
        \\var p = new r1.Proxy(bf, {});
        \\var arr = Reflect.construct(Array, [], p);
        \\
        \\// Proxy has no [[Realm]]: apply trap returning args array uses caller's realm,
        \\// and construct trap returning non-object throws caller's TypeError.
        \\var applyArgsProto = null;
        \\var otherProxy = new r1.Proxy(function() {}, {
        \\  apply(t, th, args) { applyArgsProto = Object.getPrototypeOf(args); return 1; },
        \\  construct() { return 42; }
        \\});
        \\otherProxy(1, 2);
        \\var constructErrIsRoot = false;
        \\try { new otherProxy(); } catch (e) { constructErrIsRoot = (e instanceof TypeError) && !(e instanceof r1.TypeError); }
        \\
        \\// Revoked Proxy in GetFunctionRealm throws target constructor's realm TypeError:
        \\var rev = Proxy.revocable(function() {}, {
        \\  get(t, k) { if (k === "prototype") { rev.revoke(); return null; } return t[k]; }
        \\});
        \\var revErrIsR1 = false;
        \\try { Reflect.construct(r1.Array, [], rev.proxy); } catch (e) { revErrIsR1 = (e instanceof r1.TypeError) && !(e instanceof TypeError); }
        \\
        \\Object.getPrototypeOf(arr) === r3.Array.prototype &&
        \\applyArgsProto === Array.prototype &&
        \\constructErrIsRoot &&
        \\revErrIsR1
    , true);
}

test "createRealm: cross-realm errors, ArraySpeciesCreate, Function.prototype, and GC" {
    try expectBool(
        \\var other = $262.createRealm().global;
        \\var errFromOther = null;
        \\try { other.eval("1()"); } catch (e) { errFromOther = e; }
        \\var otherArr = other.eval("[1, 2, 3]");
        \\var slicedInRoot = Array.prototype.slice.call(otherArr, 1);
        \\var slicedInOther = other.Array.prototype.slice.call([1, 2, 3], 1);
        \\var mappedInRoot = Array.prototype.map.call(otherArr, other.eval("(x => x * 2)"));
        \\var immProtoOk = !Reflect.setPrototypeOf(other.Object.prototype, {});
        \\// Run GC with cyclic cross-realm objects to verify markRoots + sweep safety:
        \\(function() {
        \\  var a = {};
        \\  var b = other.eval("({})");
        \\  a.b = b;
        \\  b.a = a;
        \\})();
        \\$262.gc();
        \\(errFromOther instanceof other.TypeError) &&
        \\!(errFromOther instanceof TypeError) &&
        \\errFromOther.constructor === other.TypeError &&
        \\Object.getPrototypeOf(slicedInRoot) === Array.prototype &&
        \\Object.getPrototypeOf(slicedInOther) === other.Array.prototype &&
        \\Object.getPrototypeOf(mappedInRoot) === Array.prototype &&
        \\mappedInRoot[2] === 6 &&
        \\typeof other.Function.prototype === "function" &&
        \\other.Function.prototype() === undefined &&
        \\Function.prototype.toString.call(other.Function.prototype).indexOf("function") === 0 &&
        \\immProtoOk
    , true);
}

test "createRealm: derived constructor post-body errors, subclass restricted props, and revoked proxy realm" {
    try expectBool(
        \\// 1. Subclass inherits restricted caller/arguments accessors from Function.prototype
        \\class Base {}
        \\class Sub extends Base {}
        \\var subCallerSet = false;
        \\var subArgsSet = false;
        \\try { Sub.caller = {}; } catch (e) { subCallerSet = e instanceof TypeError; }
        \\try { Sub.arguments = {}; } catch (e) { subArgsSet = e instanceof TypeError; }
        \\
        \\// 2. Derived constructor post-body errors use CALLER realm (ECMA-262 10.2.2 steps 11-15)
        \\var other = $262.createRealm();
        \\var C1 = other.global.eval("(class extends Object { constructor() { return null; } })");
        \\var C2 = other.global.eval("(class extends Object { constructor() {} })");
        \\var retErrIsRoot = false;
        \\var uninitErrIsRoot = false;
        \\try { new C1(); } catch (e) { retErrIsRoot = (e instanceof TypeError) && !(e instanceof other.global.TypeError); }
        \\try { new C2(); } catch (e) { uninitErrIsRoot = (e instanceof ReferenceError) && !(e instanceof other.global.ReferenceError); }
        \\
        \\// 3. Revoked Proxy called inside cross-realm function throws that function's realm TypeError
        \\var F = other.evalScript("(function() { var p = Proxy.revocable(function(){}, {}); p.revoke(); return p.proxy(); })");
        \\var tcoErrIsOther = false;
        \\try { F(); } catch (e) { tcoErrIsOther = (e instanceof other.global.TypeError) && !(e instanceof TypeError); }
        \\
        \\subCallerSet && subArgsSet && retErrIsRoot && uninitErrIsRoot && tcoErrIsOther
    , true);
}
