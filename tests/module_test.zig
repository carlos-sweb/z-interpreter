//! ES modules at runtime, driven by an in-memory mock loader. The
//! headline narrowing (documented): bindings snapshot at the end of the
//! source module's evaluation (no live bindings), so import cycles are a
//! catchable error instead of working like real ESM.
const std = @import("std");
const testing = std.testing;
const zinterpreter = @import("zinterpreter");

/// specifier -> source. Specifiers double as resolved paths (no
/// resolution logic in the mock).
const MockFs = std.StaticStringMap([]const u8);

fn mockLoad(ctx: *anyopaque, arena: std.mem.Allocator, specifier: []const u8, referrer: ?[]const u8) anyerror!?zinterpreter.LoadedModule {
    _ = referrer;
    const fs: *const MockFs = @ptrCast(@alignCast(ctx));
    const source = fs.get(specifier) orelse return null;
    return .{ .path = try arena.dupe(u8, specifier), .source = source };
}

const Run = struct {
    interp: zinterpreter.Interpreter,
    allocating: std.Io.Writer.Allocating,

    fn init(fs: *const MockFs) !*Run {
        const self = try testing.allocator.create(Run);
        self.allocating = std.Io.Writer.Allocating.init(testing.allocator);
        self.interp = try zinterpreter.Interpreter.init(testing.allocator, &self.allocating.writer);
        self.interp.setModuleLoader(.{ .ctx = @constCast(fs), .load = mockLoad });
        return self;
    }

    fn deinit(self: *Run) void {
        self.interp.deinit();
        self.allocating.deinit();
        testing.allocator.destroy(self);
    }
};

fn expectModuleStdout(fs: *const MockFs, entry: []const u8, expected: []const u8) !void {
    var r = try Run.init(fs);
    defer r.deinit();
    _ = try r.interp.runModule(entry);
    try testing.expectEqualStrings(expected, r.allocating.written());
}

test "named/renamed/default/namespace imports across a dependency chain" {
    const fs = MockFs.initComptime(.{
        .{ "util", "export function doblar(n) { return n * 2; } export const PI2 = 6.28;" },
        .{
            "lib",
            \\import { doblar } from 'util';
            \\export function cuadruplicar(n) { return doblar(doblar(n)); }
            \\export { doblar as x2 } from 'util';
            \\export default 'soy lib';
        },
        .{
            "main",
            \\import etiqueta, { cuadruplicar, x2 } from 'lib';
            \\import * as util from 'util';
            \\console.log(etiqueta);
            \\console.log(cuadruplicar(5), x2(3), util.PI2);
        },
    });
    try expectModuleStdout(&fs, "main", "soy lib\n20 6 6.28\n");
}

test "a module evaluates once even with two importers; deps run first (DFS)" {
    const fs = MockFs.initComptime(.{
        .{ "shared", "console.log('shared eval'); export const v = 1;" },
        .{ "a", "import { v } from 'shared'; console.log('a', v);" },
        .{ "b", "import { v } from 'shared'; console.log('b', v);" },
        .{ "main", "import 'a'; import 'b'; console.log('main');" },
    });
    try expectModuleStdout(&fs, "main", "shared eval\na 1\nb 1\nmain\n");
}

test "export { x } before its declaration; export let snapshots its final value" {
    const fs = MockFs.initComptime(.{
        .{ "m", "export { x }; let x = 1; x = 99;" },
        .{ "main", "import { x } from 'm'; console.log(x);" },
    });
    try expectModuleStdout(&fs, "main", "99\n");
}

test "export function hoists inside its module (call before declaration)" {
    const fs = MockFs.initComptime(.{
        .{ "m", "export const r = f(); export function f() { return 7; }" },
        .{ "main", "import { r } from 'm'; console.log(r);" },
    });
    try expectModuleStdout(&fs, "main", "7\n");
}

test "export * re-exports everything except default" {
    const fs = MockFs.initComptime(.{
        .{ "base", "export const a = 1; export const b = 2; export default 'D';" },
        .{ "hub", "export * from 'base';" },
        .{
            "main",
            \\import * as hub from 'hub';
            \\console.log(hub.a, hub.b, hub.default);
        },
    });
    try expectModuleStdout(&fs, "main", "1 2 undefined\n");
}

test "missing module and missing export are catchable with Node-style messages" {
    const fs = MockFs.initComptime(.{
        .{ "main", "import { x } from 'nope';" },
        .{ "m2", "export const a = 1;" },
        .{ "main2", "import { zeta } from 'm2';" },
    });
    var r = try Run.init(&fs);
    defer r.deinit();
    try testing.expectError(error.UncaughtException, r.interp.runModule("main"));
    const ex = r.interp.pending_exception.?;
    try testing.expect(std.mem.startsWith(u8, ex.asError().value.message, "Cannot find module 'nope'"));

    var r2 = try Run.init(&fs);
    defer r2.deinit();
    try testing.expectError(error.UncaughtException, r2.interp.runModule("main2"));
    const ex2 = r2.interp.pending_exception.?;
    try testing.expectEqualStrings("The requested module 'm2' does not provide an export named 'zeta'", ex2.asError().value.message);
}

test "import cycles with live bindings and hoisted functions" {
    const fs = MockFs.initComptime(.{
        .{
            "a",
            \\import { b, getB } from 'b';
            \\export let a = 1;
            \\export function getA() { return a; }
            \\console.log('a_sees_b:' + b + ':' + getB());
            \\a = 10;
            \\console.log('after_update:' + getB());
        },
        .{
            "b",
            \\import { getA } from 'a';
            \\export let b = 2;
            \\export function getB() { return b; }
            \\let tdz = false;
            \\try { getA(); } catch (e) { tdz = e instanceof ReferenceError; }
            \\console.log('b_tdz:' + tdz);
            \\b = 20;
        },
    });
    try expectModuleStdout(&fs, "a", "b_tdz:true\na_sees_b:20:20\nafter_update:20\n");
}

test "async work inside modules drains through runModule's loop" {
    const fs = MockFs.initComptime(.{
        .{
            "m",
            \\export async function tarde(v) { await new Promise(res => setTimeout(res, 3)); return v; }
        },
        .{
            "main",
            \\import { tarde } from 'm';
            \\tarde('llego').then(v => console.log(v));
            \\console.log('sync');
        },
    });
    try expectModuleStdout(&fs, "main", "sync\nllego\n");
}

test "import in a classic run() without a loader is a catchable SyntaxError" {
    var allocating = std.Io.Writer.Allocating.init(testing.allocator);
    defer allocating.deinit();
    var interp = try zinterpreter.Interpreter.init(testing.allocator, &allocating.writer);
    defer interp.deinit();
    try testing.expectError(error.UncaughtException, interp.run("import { x } from 'm';"));
    try testing.expectEqualStrings("Cannot use import statement outside a module", interp.pending_exception.?.asError().value.message);
}

/// Refcount of the object module `module` binds as `name`, after `entry` ran.
fn exportRefcountAfter(fs: *const MockFs, entry: []const u8, module: []const u8, name: []const u8) !usize {
    var r = try Run.init(fs);
    defer r.deinit();
    _ = try r.interp.runModule(entry);
    const rec = r.interp.modules.get(module).?;
    const v = rec.env.?.getLocalBinding(name).?;
    try testing.expect(v.isObject());
    return v.asObject().refCount();
}

test "a local export over an `export *` name releases the re-exported value" {
    const fs = MockFs.initComptime(.{
        .{ "dep", "export const x = {};" },
        .{ "plain", "import 'dep'; export const x = 1;" },
        .{ "clash", "export * from 'dep'; export const x = 1;" },
    });
    try testing.expectEqual(try exportRefcountAfter(&fs, "plain", "dep", "x"), try exportRefcountAfter(&fs, "clash", "dep", "x"));
}

test "a named re-export over an `export *` name releases the re-exported value" {
    const fs = MockFs.initComptime(.{
        .{ "dep", "export const x = {};" },
        .{ "dep2", "export const y = 1;" },
        .{ "plain", "import 'dep'; export { y as x } from 'dep2';" },
        .{ "clash", "export * from 'dep'; export { y as x } from 'dep2';" },
    });
    try testing.expectEqual(try exportRefcountAfter(&fs, "plain", "dep", "x"), try exportRefcountAfter(&fs, "clash", "dep", "x"));
}

test "export default holds exactly one reference to its value" {
    // `default` and `y` hold the same object: `*default*` holds 1 ref, while
    // `export { o as y }` is a pure metadata entry pointing to `o`.
    const with_default = MockFs.initComptime(.{.{ "dep", "const o = {}; export const x = o; export default o;" }});
    const with_named = MockFs.initComptime(.{.{ "dep", "const o = {}; export const x = o; export { o as y };" }});
    try testing.expectEqual(try exportRefcountAfter(&with_named, "dep", "dep", "x") + 1, try exportRefcountAfter(&with_default, "dep", "dep", "x"));
}

test "Module Namespace Exotic Object, export * as ns, ambiguous exports, and import.meta" {
    const fs = MockFs.initComptime(.{
        .{ "sub1", "export let x = 1; export const dup = 'a'; export function inc() { x++; } export const m = import.meta;" },
        .{ "sub2", "export const dup = 'b'; export const y = 2;" },
        .{ "ambig", "export * from 'sub1'; export * from 'sub2';" },
        .{
            "main",
            \\import * as ns from 'sub1';
            \\import * as amb from 'ambig';
            \\import { inc } from 'sub1';
            \\export * as subNs from 'sub1';
            \\export default function F() { return 7; }
            \\import selfDef from 'main';
            \\const m1 = import.meta;
            \\function getMeta() { return import.meta; }
            \\inc();
            \\const ok =
            \\  Object.getPrototypeOf(ns) === null &&
            \\  Object.isExtensible(ns) === false &&
            \\  Reflect.setPrototypeOf(ns, null) === true &&
            \\  Reflect.setPrototypeOf(ns, {}) === false &&
            \\  ns[Symbol.toStringTag] === 'Module' &&
            \\  Object.prototype.toString.call(ns) === '[object Module]' &&
            \\  ns.x === 2 &&
            \\  Reflect.set(ns, 'x', 99) === false &&
            \\  Reflect.deleteProperty(ns, 'x') === false &&
            \\  Reflect.deleteProperty(ns, 'nonexistent') === true &&
            \\  ('x' in ns) === true &&
            \\  ('dup' in amb) === false &&
            \\  ('y' in amb) === true &&
            \\  Object.getOwnPropertyNames(ns).join(',') === 'dup,inc,m,x' &&
            \\  selfDef === F && F() === 7 &&
            \\  m1 === getMeta() && m1 !== ns.m &&
            \\  Object.getPrototypeOf(m1) === null;
            \\console.log(ok);
        },
    });
    var r = try Run.init(&fs);
    defer r.deinit();
    _ = try r.interp.runModuleStrict("main");
    try testing.expectEqualStrings("true\n", r.allocating.written());
}

test "runModuleStrict: this is undefined and import.meta works without import/export syntax" {
    const fs = MockFs.initComptime(.{
        .{ "plain_mod", "console.log(this === undefined && typeof import.meta === 'object' && import.meta !== null);" },
    });
    var r = try Run.init(&fs);
    defer r.deinit();
    _ = try r.interp.runModuleStrict("plain_mod");
    try testing.expectEqualStrings("true\n", r.allocating.written());
}

test "dynamic import(): namespace reuse, sync GetValue throw, ToString reject, errored cache, JSON" {
    const fs = MockFs.initComptime(.{
        .{ "dep", "export let v = 1; export function bump() { v += 1; } export default 42;" },
        .{ "boom", "throw new Error('boom-once');" },
        .{ "bad_syntax", "export const = ;" },
        .{ "data.json", "{\"a\":10,\"b\":[1,2]}" },
        .{
            "main",
            \\import * as staticDep from 'dep';
            \\let syncThrew = false;
            \\try { import({ get x() { throw new Error('sync'); } }.x); } catch (e) { syncThrew = (e.message === 'sync'); }
            \\async function run() {
            \\  const p1 = import('dep');
            \\  const p2 = import('dep',);
            \\  const sameProm = (p1 === p2);
            \\  const [ns1, ns2] = await Promise.all([p1, p2]);
            \\  ns1.bump();
            \\  let symRejected = false;
            \\  try { await import(Symbol('x')); } catch (e) { symRejected = (e instanceof TypeError); }
            \\  let synRejected = false;
            \\  try { await import('bad_syntax'); } catch (e) { synRejected = (e instanceof SyntaxError); }
            \\  let e1 = null, e2 = null;
            \\  try { await import('boom'); } catch (e) { e1 = e; }
            \\  try { await import('boom'); } catch (e) { e2 = e; }
            \\  let badAttr = false;
            \\  try { await import('dep', { with: { type: 'bogus' } }); } catch (e) { badAttr = (e instanceof TypeError); }
            \\  const j = await import('data.json', { with: { type: 'json' } });
            \\  const t = await import('data.json', { with: { type: 'text' } });
            \\  console.log(
            \\    syncThrew && !sameProm && ns1 === ns2 && ns1 === staticDep &&
            \\    ns1.v === 2 && ns1.default === 42 && symRejected && synRejected &&
            \\    e1 !== null && e1 === e2 && e1.message === 'boom-once' && badAttr &&
            \\    j.default.a === 10 && j.default.b.length === 2 &&
            \\    t.default === '{"a":10,"b":[1,2]}'
            \\  );
            \\}
            \\run();
        },
    });
    var r = try Run.init(&fs);
    defer r.deinit();
    _ = try r.interp.runModuleStrict("main");
    try testing.expectEqualStrings("true\n", r.allocating.written());
}

test "top-level await: ticks, non-blocking sibling, cycles, cpn, for-await, dynamic import" {
    const fs = MockFs.initComptime(.{
        .{
            "async_dep",
            \\(globalThis.log = globalThis.log || []).push('dep-start');
            \\export const val = await Promise.resolve(41) + 1;
            \\globalThis.log.push('dep-end');
        },
        .{
            "sibling",
            \\(globalThis.log = globalThis.log || []).push('sibling');
            \\export const s = 'ok';
        },
        .{
            "main",
            \\import { val } from 'async_dep';
            \\import { s } from 'sibling';
            \\globalThis.log.push('main:' + val + ':' + s);
            \\class C {
            \\  [await Promise.resolve('m')]() { return 99; }
            \\}
            \\let sum = 0;
            \\for await (const n of [1, 2, 3]) sum += n;
            \\const d = await import('async_dep');
            \\console.log(
            \\  globalThis.log.join(',') === 'dep-start,sibling,dep-end,main:42:ok' &&
            \\  new C().m() === 99 && sum === 6 && d.val === 42
            \\);
        },
    });
    var r = try Run.init(&fs);
    defer r.deinit();
    _ = try r.interp.runModuleStrict("main");
    try testing.expectEqualStrings("true\n", r.allocating.written());
}

test "M4: static import attributes (json/text/bytes), import defer, import.defer, import source, AbstractModuleSource" {
    const fs = MockFs.initComptime(.{
        .{ "data.json", "{\"x\":7}" },
        .{ "raw.txt", "ABC" },
        .{
            "dep_defer",
            \\(globalThis.evals = globalThis.evals || []).push('dep_defer');
            \\export const v = 123;
            \\export function then() { return 'nope'; }
        },
        .{
            "reexp_src",
            \\import source mod from '<module source>';
            \\export { mod };
        },
        .{
            "main",
            \\import j from 'data.json' with { type: 'json' };
            \\import t from 'raw.txt' with { type: 'text' };
            \\import b from 'raw.txt' with { type: 'bytes' };
            \\import defer * as d from 'dep_defer';
            \\import { mod } from 'reexp_src';
            \\
            \\const beforeCount = (globalThis.evals || []).length;
            \\const tag = d[Symbol.toStringTag];
            \\const thenVal = d.then;
            \\const afterThenCount = (globalThis.evals || []).length;
            \\const v = d.v;
            \\const afterGetCount = (globalThis.evals || []).length;
            \\const d2 = await import.defer('dep_defer');
            \\const j2 = await import('data.json', { with: { type: 'json' } });
            \\let srcErrName = '';
            \\await import.source('dep_defer').catch((e) => { srcErrName = e.name; });
            \\
            \\console.log(
            \\  j.x === 7 && j === j2.default &&
            \\  t === 'ABC' &&
            \\  b instanceof Uint8Array && b.length === 3 && b[0] === 65 && b.buffer.immutable === true &&
            \\  beforeCount === 0 && tag === 'Deferred Module' && thenVal === undefined &&
            \\  afterThenCount === 0 && v === 123 && afterGetCount === 1 && d === d2 &&
            \\  mod instanceof $262.AbstractModuleSource && srcErrName === 'SyntaxError'
            \\);
        },
    });
    var r = try Run.init(&fs);
    defer r.deinit();
    _ = try r.interp.runModuleStrict("main");
    try testing.expectEqualStrings("true\n", r.allocating.written());
}
