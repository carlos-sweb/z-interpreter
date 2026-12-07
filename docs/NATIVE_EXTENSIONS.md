# Creating Native Functions, Objects, and Classes in Zig

This guide explains how to expose custom Zig functions, namespace objects, and constructable JavaScript classes to **z-interpreter** (and hosts embedding it, such as **z-run**).

---

## Why Native Zig Bindings Beat C-ABI FFI

Traditional JavaScript FFI (`dlopen`, `ctypes`, `bun:ffi`, Deno FFI) forces every call across a C-ABI boundary: strings must be null-terminated and copied to raw pointers, structs must be packed into byte buffers, memory must be manually freed, and the native library cannot inspect JS objects, invoke JS callbacks, or throw JS exceptions directly.

With **z-interpreter**, your Zig code compiles into the same binary and speaks **`JSValue` directly**:

- **Zero marshaling overhead:** Direct in-process function call with `[]const JSValue` arguments.
- **First-class JavaScript return values:** Returning `try interp.gcNewString(...)`, `try interp.ordinaryObject()`, or `try interp.gcNewArray()` produces real, GC-tracked JS values wired to `String.prototype`, `Object.prototype`, and `Array.prototype`.
  - Calling `hello("carlos").split(":")` works out of the box — nothing is lost!
- **Full engine interop:** Read JS object properties (`interp.getProperty`), call JS callbacks (`interp.callValue`), and throw catchable `TypeError`/`RangeError` or custom `Error` objects (`interp.throwError` / `interp.throwValue`).
- **Safe memory management:** Zig's `allocator` + `defer` cleans up temporary native buffers while `z-interpreter`'s reference counter + cycle collector manages the returned JS values.

---

## Choosing Where to Inject: Host (`defineGlobal`) vs. Engine (`*_builtins.zig`)

There are **two** ways to add native Zig APIs. Both return first-class JS values (so **`hello("carlos").split(":")` works identically in both!**):

| Aspect | Path A — Host Injection (`interp.defineGlobal`) | Path B — Engine Built-in (`src/*_builtins.zig`) |
|---|---|---|
| Where it lives | External host binary (e.g. `z-run` or your own app) | Inside `z-interpreter`, wired in `src/builtins.zig` |
| Works with `hello(name).split(":")`? | **Yes** (`gcNewString` returns a real JS string) | **Yes** |
| Access to `Object.prototype` / `Function.prototype` at install time | Not yet (engine runs `setupGlobals()` lazily on first `run()`), though available **inside** native calls at runtime | **Yes** — full access via `installBuiltin`, `functionPrototype`, `protos`, `Symbol.toStringTag` |
| Constructable JS Classes (`new MyClass()`) & `instanceof` | Awkward before `setupGlobals()` | **First-class** (exact pattern used by `ParseArgs`) |
| Optional compile-time flag (`-Dfoo=true`, `.lazy = true`) | Host's own `build.zig` | Built into `z-interpreter` (`-Dtoml`, `-Dyaml`, `-Dargs`) |
| Best for | App-specific / OS / I/O bindings (`os.readFile`, DB handles, quick functions) | Reusable language-level globals, namespaces, and Classes |

> **Why did a value lose methods in a naive harness?**
> Only if a wrapper converts values through text/stdout (e.g. piping strings outside the JS engine) or allocates a bare `JSValue.newObject` without `Object.prototype`. As long as your Zig native function returns `interp.gcNewString(...)`, `interp.ordinaryObject()`, or `interp.gcNewArray()`, JS prototype methods like `.split(":")`, `.map(...)`, and `.hasOwnProperty(...)` work 100% natively — in both Path A and Path B.

---

## Native Function Signature

Every native JS function in `z-interpreter` uses this exact signature:

```zig
const NativeFn = *const fn (
    ctx: *anyopaque,          // Pointer you passed when registering (usually `*Interpreter` or a host ctx struct)
    allocator: std.mem.Allocator, // General-purpose allocator for temporary scratch work
    this_value: JSValue,      // Receiver (`this`) at the JS call site
    args: []const JSValue,    // Positional arguments passed from JS
) anyerror!JSValue;
```

---

## Example 1: A Global Function — `hello(name)`

Suppose you have a pure Zig function:

```zig
const std = @import("std");

fn helloZig(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    return std.mem.concat(allocator, u8, &.{ "hola:", name });
}
```

### Path A: Injecting from a Zig Host (`interp.defineGlobal`)

Use this when embedding `z-interpreter` (for example inside `z-run` or your own executable):

```zig
const std = @import("std");
const zinterpreter = @import("zinterpreter");
const zvalue = @import("zvalue");
const Interpreter = zinterpreter.Interpreter;
const JSValue = zvalue.JSValue;

fn helloNative(
    ctx: *anyopaque,
    allocator: std.mem.Allocator,
    _: JSValue,
    args: []const JSValue,
) anyerror!JSValue {
    const interp: *Interpreter = @ptrCast(@alignCast(ctx));

    // 1. Validate / extract JS arguments
    const name_val = if (args.len > 0) args[0] else JSValue.UNDEFINED;
    if (!name_val.isString()) {
        return interp.throwError(.type_error, "hello(name): name must be a string", .{});
    }
    const name = name_val.asString().value.data;

    // 2. Call your pure Zig logic using temporary scratch memory
    const result = try std.mem.concat(allocator, u8, &.{ "hola:", name });
    defer allocator.free(result);

    // 3. Return a GC-tracked JS string (full String.prototype support!)
    return interp.gcNewString(result);
}

pub fn installHello(interp: *Interpreter) !void {
    const arena = interp.arena_state.allocator();
    const fn_val = try JSValue.newFunction(arena, .{
        .ctx = interp,
        .name = "hello",
        .arity = 1,
        .call = helloNative,
    });
    try interp.defineGlobal("hello", fn_val);
}
```

Usage from JavaScript:

```js
hello("carlos");                // "hola:carlos"
hello("carlos").split(":");     // ["hola", "carlos"]
hello("carlos").toUpperCase();  // "HOLA:CARLOS"
```

### Path B: Installing Directly Inside `z-interpreter` (`src/hello_builtins.zig`)

Inside `z-interpreter`, use `native_helpers` and `gcNewFunction` during `setupGlobals()` so the global is also recorded in `global_builtin_names` and has full prototype wiring:

```zig
const std = @import("std");
const Allocator = std.mem.Allocator;
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;
const Interpreter = @import("interpreter.zig").Interpreter;
const native_helpers = @import("native_helpers.zig");

const interp = native_helpers.interp;
const arg = native_helpers.arg;

pub fn install(self: *Interpreter) !void {
    const fn_val = try native_helpers.native(self, "hello", 1, helloNative);
    try self.global_env.define(self.gc_allocator, "hello", fn_val);
}

fn helloNative(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    const name_val = arg(args, 0);
    if (!name_val.isString()) {
        return self.throwError(.type_error, "hello(name): name must be a string", .{});
    }
    const result = try std.mem.concat(allocator, u8, &.{ "hola:", name_val.asString().value.data });
    defer allocator.free(result);
    return self.gcNewString(result);
}
```

Then call `try hello_builtins.install(self);` inside `setupGlobals` in `src/builtins.zig` (right next to `toml_builtins`, `yaml_builtins`, and `args_builtins`).

---

## Example 2: A Namespace Object (Like `TOML`, `YAML`, `Math`)

When you want a static namespace object with methods and constants (`MyUtils.hello(name)`, `MyUtils.VERSION`), use `builtin_helpers.installBuiltin` inside `z-interpreter` with `.ctor = null`:

```zig
const std = @import("std");
const Allocator = std.mem.Allocator;
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;
const Interpreter = @import("interpreter.zig").Interpreter;
const builtin_helpers = @import("builtin_helpers.zig");
const native_helpers = @import("native_helpers.zig");
const regex_builtins = @import("regex_builtins.zig");

const interp = native_helpers.interp;
const arg = native_helpers.arg;

pub fn install(self: *Interpreter) !void {
    const obj = try builtin_helpers.installBuiltin(self, .{
        .name = "MyUtils",
        .ctor = null, // plain namespace object, not callable
        .statics = &.{
            .{ .name = "hello", .value = .{ .method = .{ .call = helloFn, .arity = 1 } } },
            .{ .name = "VERSION", .value = .{ .constant = JSValue.fromNumber(1) } },
        },
    });

    // Optional: make Object.prototype.toString.call(MyUtils) return "[object MyUtils]"
    const tag_key = try regex_builtins.wellKnownKey(self, "toStringTag");
    defer self.gc_allocator.free(tag_key);
    try obj.asObject().value.defineProperty(
        tag_key,
        try self.gcNewString("MyUtils"),
        .{ .writable = false, .enumerable = false, .configurable = true },
    );
}

fn helloFn(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    const s = try self.toDisplayStringJS(allocator, arg(args, 0));
    defer allocator.free(s);
    const out = try std.mem.concat(allocator, u8, &.{ "hola:", s });
    defer allocator.free(out);
    return self.gcNewString(out);
}
```

`installBuiltin` automatically defines methods as `{ writable: true, enumerable: false, configurable: true }` and constants as `{ writable: false, enumerable: false, configurable: false }`, matching ECMA-262 built-in conventions.

---

## Example 3: A Constructable JS Class with State (`new Greeter("hola")`)

This is the exact pattern used by [`ParseArgs`](../src/args_builtins.zig) inside `z-interpreter`.

Key techniques:
1. Pass `.ctor = .{ .arity = 1, .call = greeterCtor, .constructable = true }` to `installBuiltin`.
2. Enforce `new` by checking `self.construct_target != ctx or this_value.tag() != .object`.
3. Store private instance state in **`\x00`-prefixed hidden properties** (non-enumerable, non-configurable) — `Object.keys(g)` and `for..in` skip them automatically, and the GC traces them with zero changes to `Interpreter`.
4. Attach prototype methods onto `try self.functionPrototype(ctor)`.

```zig
const std = @import("std");
const Allocator = std.mem.Allocator;
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;
const Interpreter = @import("interpreter.zig").Interpreter;
const builtin_helpers = @import("builtin_helpers.zig");
const native_helpers = @import("native_helpers.zig");
const regex_builtins = @import("regex_builtins.zig");

const interp = native_helpers.interp;
const arg = native_helpers.arg;

const method_attrs = zvalue.PropertyDescriptor{ .writable = true, .enumerable = false, .configurable = true };
const slot_attrs = zvalue.PropertyDescriptor{ .writable = true, .enumerable = false, .configurable = false };
const KEY_PREFIX = "\x00greeter_prefix";

pub fn install(self: *Interpreter) !void {
    const ctor = try builtin_helpers.installBuiltin(self, .{
        .name = "Greeter",
        .ctor = .{ .arity = 1, .call = greeterCtor, .constructable = true },
        .statics = &.{
            .{ .name = "quick", .value = .{ .method = .{ .call = greeterQuick, .arity = 1 } } },
        },
    });

    const proto = try self.functionPrototype(ctor);
    if (self.protos.object.tag() == .object) {
        try proto.asObject().value.setPrototype(&self.protos.object.asObject().value);
    }
    try proto.asObject().value.defineProperty("constructor", ctor.retain(), method_attrs);
    try proto.asObject().value.defineProperty(
        "greet",
        try native_helpers.native(self, "greet", 1, greeterGreet),
        method_attrs,
    );

    const tag_key = try regex_builtins.wellKnownKey(self, "toStringTag");
    defer self.gc_allocator.free(tag_key);
    try proto.asObject().value.defineProperty(
        tag_key,
        try self.gcNewString("Greeter"),
        .{ .writable = false, .enumerable = false, .configurable = true },
    );
}

fn greeterCtor(ctx: *anyopaque, _: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    if (self.construct_target != ctx or this_value.tag() != .object) {
        return self.throwError(.type_error, "Constructor Greeter requires 'new'", .{});
    }
    const prefix_v = arg(args, 0);
    const prefix = if (prefix_v.isString()) prefix_v.asString().value.data else "hola";
    try this_value.asObject().value.defineProperty(KEY_PREFIX, try self.gcNewString(prefix), slot_attrs);
    return this_value.retain();
}

fn greeterGreet(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    if (this_value.tag() != .object or this_value.asObject().value.getOwnRecord(KEY_PREFIX) == null) {
        return self.throwError(.type_error, "Method called on incompatible Greeter receiver", .{});
    }
    const name_v = arg(args, 0);
    if (!name_v.isString()) return self.throwError(.type_error, "name must be a string", .{});

    const prefix = this_value.asObject().value.get(KEY_PREFIX).?.asString().value.data;
    const out = try std.fmt.allocPrint(allocator, "{s}:{s}", .{ prefix, name_v.asString().value.data });
    defer allocator.free(out);
    return self.gcNewString(out);
}

fn greeterQuick(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    const name_v = arg(args, 0);
    if (!name_v.isString()) return self.throwError(.type_error, "name must be a string", .{});
    const out = try std.mem.concat(allocator, u8, &.{ "hola:", name_v.asString().value.data });
    defer allocator.free(out);
    return self.gcNewString(out);
}
```

Usage from JavaScript:

```js
const g = new Greeter("hola");
g instanceof Greeter;              // true
g.greet("carlos").split(":");      // ["hola", "carlos"]
Greeter.quick("carlos").split(":"); // ["hola", "carlos"]
Object.keys(g);                    // [] (hidden slot is invisible)
```

---

## Returning Complex Objects, Arrays, and Invoking Callbacks

### Returning Objects and Arrays

Always create returned objects with `self.ordinaryObject()` (so `Object.prototype` is attached) and arrays with `self.gcNewArray()`:

```zig
var out = try self.ordinaryObject();
errdefer out.deinit();

try out.asObject().value.set("greeting", try self.gcNewString("hola:carlos"));
try out.asObject().value.set("ok", JSValue.fromBool(true));
try out.asObject().value.set("count", JSValue.fromNumber(2));

var parts = try self.gcNewArray();
// Attach to `out` BEFORE populating so `out`'s errdefer cleans it up on OOM:
out.asObject().value.set("parts", parts) catch |err| {
    parts.deinit();
    return err;
};
_ = try parts.asArray().value.push(try self.gcNewString("hola"));
_ = try parts.asArray().value.push(try self.gcNewString("carlos"));

return out;
```

### Invoking a JS Callback from Zig

```zig
const cb = arg(args, 0);
const payload = try self.gcNewString("hola:carlos");
defer payload.deinit();

// Returns an owned JSValue (caller must return it or call `.deinit()`):
return self.callValue(cb, JSValue.UNDEFINED, &.{payload}, "callback");
```

---

## Throwing Catchable JS Exceptions

### Standard Errors (`TypeError`, `RangeError`, `SyntaxError`, `ReferenceError`, `Error`)

```zig
return self.throwError(.type_error, "expected a string, got {s}", .{val.typeOf()});
```

### Custom / Structured `Error` Objects (with `.code` or extra properties)

> **CRITICAL OWNERSHIP RULE:** `self.throwValue(o)` moves `o` into `self.pending_exception` and **always returns `error.JsThrow`**. Never write a bare `errdefer o.deinit();` before `return self.throwValue(o);` — that would free `o` while `pending_exception` still points to it (use-after-free!). Always guard `errdefer` with an `owned` flag:

```zig
fn throwCustomError(self: *Interpreter, code: []const u8, msg: []const u8) anyerror {
    var o = try self.gcNewObject();
    var owned = true;
    errdefer if (owned) o.deinit();

    if (self.protos.@"error".tag() == .object) {
        try o.asObject().value.setPrototype(&self.protos.@"error".asObject().value);
    }
    o.asObject().value.is_error_data = true;
    const msg_attrs = zvalue.PropertyDescriptor{ .writable = true, .enumerable = false, .configurable = true };
    try o.asObject().value.defineProperty("message", try self.gcNewString(msg), msg_attrs);
    try o.asObject().value.set("code", try self.gcNewString(code));

    owned = false; // ownership transfers to `self.pending_exception`
    return self.throwValue(o);
}
```

---

## Gating an Engine Built-in Behind a Build Flag (`-Dmyfeature=true`)

To keep `z-interpreter`'s default build pure ECMA-262 (zero Test262 impact), follow the same pattern used by `TOML`, `YAML`, and `ParseArgs`:

1. **`build.zig.zon`:** Add any external Zig package with `.lazy = true` so it is never fetched when disabled.
2. **`build.zig`:**
   ```zig
   const enable_myfeature = b.option(bool, "myfeature", "Enable the MyFeature global (default false)") orelse false;
   build_options.addOption(bool, "enable_myfeature", enable_myfeature);

   if (enable_myfeature) {
       if (b.lazyDependency("mydep", .{ .target = target, .optimize = optimize })) |dep| {
           module.addImport("mydep", dep.module("mydep"));
       }
   }
   ```
3. **`src/myfeature_builtins.zig`:**
   ```zig
   const build_options = @import("build_options");
   const mydep = if (build_options.enable_myfeature) @import("mydep") else void;

   pub fn install(self: *Interpreter) !void {
       if (comptime !build_options.enable_myfeature) return;
       // ... install builtin ...
   }
   ```
4. **`src/builtins.zig`:** Call `try myfeature_builtins.install(self);` inside `setupGlobals`.
5. **Tests (`tests/myfeature_test.zig`):** Verify both modes:
   - When `-Dmyfeature=false`: `typeof MyFeature === "undefined"`.
   - When `-Dmyfeature=true`: full behavior + error paths + zero leaks under `std.testing.allocator`.

---

## Real-World Performance Case Study (`fibZig` in `z-run`)

A runnable benchmark in `z-run` ([`examples/native_fib/main.zig`](https://github.com/carlos-sweb/z-run/blob/master/examples/native_fib/main.zig)) injects both `fibZig(n)` (naive recursive Fibonacci) and `hello(name)` via `interp.defineGlobal(...)` and compares against pure Zig (same `ReleaseFast` binary), Bun, Node, and pure JS in `z-run` (median of 7 runs after warmup):

| Runtime / Mode | `5 × fib(30)` | `fib(35)` | Speedup vs. JS |
|---|---:|---:|---|
| **`pure-zig`** (`ReleaseFast`, no JS) | `10.795 ms` | `24.074 ms` | baseline (`1.00×`) |
| **`z-run + fibZig()`** (JS → native Zig) | **`10.554 ms`** | **`24.004 ms`** | **~100% native Zig** (`2.65×` vs Bun, `4.04×` vs Node) |
| `bun` (pure JS) | `28.196 ms` | `63.630 ms` | — |
| `z-run` (pure JS) | `29.000 ms` | `65.000 ms` | — |
| `node` v26.5 (pure JS) | `43.884 ms` | `96.948 ms` | — |

The ~0.07 ms delta between `pure-zig` and `z-run + fibZig()` is normal CPU frequency/cache variance: a single JS → Zig boundary crossing costs ~30–80 ns and `JSValue.fromNumber(...)` requires zero heap allocations. Meanwhile `hello("carlos").split(":")` in the same script evaluates to `["hola", "carlos"]` using full `String.prototype` dispatch.

**Rule of thumb:** Do coarse-grained compute work inside Zig (few JS → Zig crossings, heavy work per call) rather than calling a trivial native Zig function millions of times from a tight JS loop.

---

## Memory & Ownership Checklist

Follow these six rules to guarantee zero memory leaks and zero use-after-frees under `std.testing.allocator`:

1. **Always allocate JS return values through `Interpreter`'s `gcNew*` / `ordinaryObject` helpers** — never return raw `JSValue.newString(arena, ...)` from a native call (arena-allocated values are invisible to GC and accumulate until `Interpreter.deinit()`).
2. **Use `self.ordinaryObject()`, not bare `self.gcNewObject()`**, for any object exposed to user JS (unless you immediately set its prototype yourself, as in `throwCustomError`).
3. **Always `defer v.deinit()`** on values obtained from `self.getProperty(...)` or `self.callValue(...)` if you don't return or move them.
4. **Understand ownership transfer on `.set()` / `.push()`:** `obj.asObject().value.set(k, v)` and `arr.asArray().value.push(v)` consume `v` on success. If `.set()` or `.push()` fails (OOM), `v` is *not* consumed, so deinit it in the `catch` branch.
5. **Guard `errdefer` before `self.throwValue(o)`** using `var owned = true; errdefer if (owned) o.deinit(); ... owned = false; return self.throwValue(o);`.
6. **Use a local `ArenaAllocator` for scratch Zig buffers** (`var scratch = std.heap.ArenaAllocator.init(allocator); defer scratch.deinit();`), then materialize the final JS result with `gcNewString` / `ordinaryObject` / `gcNewArray` before returning.
