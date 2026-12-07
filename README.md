# Z-Interpreter

[![Zig Version](https://img.shields.io/badge/zig-0.17.0-orange.svg)](https://ziglang.org/)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

A minimal **tree-walking interpreter** for the z-* ECMAScript engine — the fifth repo, and the first that actually *executes* code instead of only tokenizing/parsing it. Ties together [z-parser](https://github.com/carlos-sweb/z-parser) (§13 expressions), [z-statements](https://github.com/carlos-sweb/z-statements) (§14 statements), [z-functions](https://github.com/carlos-sweb/z-functions) (§15 functions/arrows), and [z-value](https://github.com/carlos-sweb/z-value) (`JSValue`) into something that produces observable behavior — including a real `console.log("Hello World")`. Part of the [z-*](https://github.com/carlos-sweb) micro-library family.

## Release 0.2.1

Uses z-temporal v0.2.0, fixing four PlainTime calendar-annotation failures and
three Instant rounding-increment failures in Test262. The build gives z-value
and the interpreter the same Temporal module so their payload types agree.

On `master`, z-temporal v0.2.1 also preserves the reference year when
`PlainMonthDay.toString({ calendarName: "never" })` formats a non-ISO calendar.
The `PlainMonthDay` constructor now passes its optional calendar and
`referenceISOYear` arguments to z-temporal. Non-ISO calendars require
`zig build test -Dtemporal-intl=true` (and installed ICU development libraries);
the default build remains ISO-only. No z-interpreter release includes this change yet.
Other Temporal binding limitations remain unchanged.

## Scope: enough to make closures, loops, and console output actually work

Not spec completeness — validating the whole pipeline end-to-end for the first time. In scope: all literals, identifiers, template literals, array/object literals (including spread), every non-bitwise operator, member access (`.`/`[]`/`?.`), call expressions with correct `this`-binding for method calls, function declarations/expressions/arrows (with closures that genuinely capture and mutate variables across calls), default/rest parameters, `if`/`while`/`do-while`/C-style `for` with correct `break`/`continue`/`return` semantics across arbitrarily nested blocks, and a `console` global. See [Known gaps](#known-gaps-deferred-to-future-phases) for what's deliberately not wired up yet (each raises `error.NotImplemented`, not a crash or silent wrong answer).

## Design

- **`JSValue` gained a `.function` variant** (in `z-value`, not here) — see that repo's own changelog. The payload, `Callable` (`ctx: *anyopaque` + `call: *const fn(...) anyerror!JSValue`), is z-value's own type, deliberately independent of this repo — this repo supplies two kinds of `ctx`/`call` pairs: native functions (`console.log`) and user closures (`ClosureCtx { function_node, closure_env, interp }`).
- **Memory ownership**: the interpreter arena keeps parsed source, ASTs and durable names alive until `Interpreter.deinit()`. Runtime values use reference counting and cycle collection; environments and fiber states are tracked by the collector. Callers own values returned by `run()` and must release them with `deinit()` before destroying the interpreter.
- **Real ECMA-262 Completion Records** (`{ type, value, target }` in `completion.zig`), not naive Zig `break`/`continue`/`return` — those can't express "unwind through arbitrarily nested blocks/`if`s to the nearest loop/function boundary," which is exactly what JS's control-flow statements need. Every statement-evaluation function returns a `Completion`; blocks/loops/function-call boundaries each catch the completion types relevant to them and propagate the rest unchanged.
- **A narrow coercion layer** (`coercion.zig`) supplies ToBoolean/ToNumber/ToString/a subset of Abstract Equality — none of which exist anywhere upstream (`JSValue` deliberately has none of this). Scoped to exactly what this phase's operators need; anything requiring real ToPrimitive (object/array/function on the left of `+`'s numeric branch, `==` against a mismatched non-primitive tag, etc.) is `error.NotImplemented`.
- **`console.log`'s formatter (`inspect.zig`) is standalone, not `z-json`** — `JSON.stringify`'s rules (omits `undefined`/functions, quotes every string) are wrong for `console.log` (top-level strings shouldn't be quoted; `undefined` should still print something). Legible, not spec-exact.
- **Named function expressions can reference themselves recursively by name** (`const f = function fact(n) { return fact(n-1); }`) via a thin wrapper environment binding the name to the closure itself — the name is visible only inside the function's own body, not in the enclosing scope.
- **`console_writer: *std.Io.Writer` is injected**, never hardcoded to real stdout — tests point it at `std.Io.Writer.Allocating` instead of touching the process's actual stdout.
- **Hosts extend the engine via `defineGlobal(name, value)`** (QuickJS-style split: the engine stays free of any runtime concern) — [z-run](https://github.com/carlos-sweb/z-run) uses it to install its `os` global (synchronous fs, script args) without this repo knowing files exist.

## Exceptions

`throw`/`try`/`catch`/`finally` are fully implemented per ECMA-262 §14.15.3, including the classic finally-override semantics (`try { return 1 } finally { return 2 }` → 2; a finally-throw drops the original exception) — each gotcha cross-checked against real Node.js. Exceptions travel as a module-private Zig error signal (`error.JsThrow`) plus a `pending_exception: ?JSValue` side channel on `Interpreter`, **not** as a `Completion` variant — they must unwind through *expression* evaluation too (any call can throw), and `evalExpression` returns `JSValue`, not `Completion`; the Zig error channel crosses every frame including the `Callable.call` vtable boundary. Engine errors (`ReferenceError`/`TypeError`) are real catchable JS values with Node-matching messages, and `e.name`/`e.message` work in catch bodies. Interpreter feature gaps (`error.NotImplemented`) are deliberately **not** catchable from JS — a `catch` swallowing "the interpreter doesn't support this yet" would produce silently-wrong programs. Uncaught exceptions surface as `error.UncaughtException` with the thrown value inspectable via `pending_exception`.

## Constructors and prototypes

`new F(args)` implements a narrowed ECMA-262 10.2.2 [[Construct]]: a fresh object wired (via `ZObject`'s existing prototype-chain machinery) to `F.prototype` — created lazily with `constructor` pointing back at `F` — becomes `this` inside the constructor body, and an object-like return value overrides the instance while a primitive return is ignored. Method lookup through the chain is live (methods added to `F.prototype` *after* an instance was constructed still resolve). Arrows and native functions are not constructors (`constructable: false` on `Callable`) — `new` on them is a real TypeError. `instanceof` walks the LHS prototype chain by pointer identity against `F.prototype`; `in` checks own + inherited properties (plus numeric indices/`length` on arrays), with the spec's TypeError on primitive receivers. All Node-verified.

## Switch and labels

`switch` implements ECMA-262 §14.12 CaseBlockEvaluation faithfully: the discriminant is evaluated once, selectors are evaluated in order only until the first strict-equality match, fallthrough is natural (including *through* a mid-list `default`'s statements when the match came before it), and the whole CaseBlock is one lexical scope. Labelled `break`/`continue` implement §14.13 via label sets passed as a parameter to each loop evaluator (the spec's own labelSet, not mutable interpreter state) — chains (`a: b: for(...)`) attach every label in the chain, labelled breaks travel correctly through intervening `switch`/`try-finally` frames, and non-loop labelled statements (`a: { break a; }`, `a: if (...) break a;`) convert a matching break to normal at the labelled wrapper. All cross-checked against real Node.js.

## Built-ins

The z-* ecosystem's already-implemented methods are exposed to JS as native functions: **Array.prototype** (`push`/`pop`/`shift`/`unshift`/`indexOf`/`includes`/`join`/`slice`/`concat`/`reverse` plus the callback-taking `map`/`filter`/`forEach`/`reduce`/`find`/`some`/`every`, which invoke JS callables from native code), **String.prototype** (`toUpperCase`/`toLowerCase`/`charAt`/`indexOf`/`includes`/`startsWith`/`endsWith`/`slice`/`repeat`/`split`/`trim` — direct reuse of z-string's standalone method modules), **Math** (z-math's spec-exact functions + `PI`/`E`/`random`), **JSON** (`stringify`/`parse` via z-json, with parse failures as catchable SyntaxErrors), **Object** statics (`keys`/`values`/`entries`/`assign`), `Array.isArray`, and loose globals (`parseInt`/`parseFloat`/`isNaN`/`isFinite`/`String`/`Number`/`Boolean`). Methods are shared per (type, name) and cached, so `a.push === b.push` holds like real prototype methods; `evalCall` already passes the receiver as `this`, so no per-receiver binding exists and a detached call (`const f = a.push; f()`) is a TypeError like real JS. `Object`/`Array`/`Math`/`JSON` are plain objects, not constructor functions (`typeof Object === "object"`, no `new Object()`) — functions here have no property bag.

## Dates

`z-date` (mature, ECMA-262 §21.4-conformant) is wired in as the `.date` `JSValue` variant. `new Date()` (now, via a raw Linux `clock_gettime` syscall — this Zig's portable clock API needs an `std.Io` the interpreter doesn't thread yet), `new Date(ms)`, and `new Date(isoString)` all work through `evalNew`'s object-like-return-overrides rule; `getTime`/`getFullYear`/`getMonth`/`getDate`/`getDay`/`getHours`/`getMinutes`/`getSeconds`/`toISOString` dispatch through the same method-table mechanism as arrays/strings. `Number(date)` is its millisecond timestamp, `JSON.stringify(date)` is its quoted ISO string, and the local zone defaults to UTC (z-date's documented host-environment model). Gaps: `Date.now()` (functions have no property bag — use `new Date().getTime()`), `Date()` without `new` returns a `.date` rather than real JS's string, and `toString`'s long format (ISO is used for display).

## Temporal

The interpreter uses z-temporal v0.2.0 for typed values and algorithms. It exposes
all eight Temporal constructors and `Temporal.Now`, including ZonedDateTime
arithmetic, rounding, differences, calendar/zone changes, and Plain conversions.
Prototype accessors, constructor descriptors, `Symbol.toStringTag`, `toJSON`, and
`valueOf` are installed as JavaScript properties. `toLocaleString` uses Temporal's
basic text fallback because this engine does not implement ECMA-402/Intl.

`Date.prototype.toTemporalInstant` converts valid Date timestamps exactly, and
`Object.getOwnPropertyDescriptors` supports reflection used by Temporal helpers.
The bindings use the existing lazy I/O handle for named IANA zones.
Epoch nanoseconds cross the JS/native boundary as exact `BigInt`/`i128` values;
nanosecond constructors reject `Number` inputs, while `epochNanoseconds` accessors return
JavaScript `BigInt`. The conversion uses z-bigint v0.1.1.

This is not full Temporal conformance. Remaining gaps include some property-bag
coercions and instance property operations, formatting options, and native
algorithm edge cases. See the [Temporal nanosecond verification](docs/analysis/temporal-nanoseconds-2026-10-15/README.md)
and the earlier [surface verification report](docs/analysis/temporal-surface-2026-10-14/README.md)
for the measured scope and remaining failures.

## Iteration

`for-of` iterates the built-in iterables natively: arrays (elements), strings (**Unicode code points**, surrogate pairs together — the real spec behavior), maps (`[key, value]` pair arrays), and sets (values); everything else — plain objects included — is a real TypeError, exactly like Node. `for-in` yields enumerable string keys, own **and inherited** (walking the prototype chain, shadowed keys seen once), array/string indices as strings, and — per spec — zero iterations without error over `null`/`undefined`. Declared bindings (`let`/`const`) get a fresh environment per iteration, so closures created in the body capture that iteration's value. All Node-verified.

## Destructuring

One recursive `bindPattern` (ECMA-262 8.6.2 BindingInitialization, define mode) serves every binding position: `var`/`let`/`const` declarators, function/arrow parameters, `catch` bindings, and `for-in`/`for-of` declared bindings — `for (const [k, v] of Object.entries(o))` works. Array patterns destructure arrays and strings (by code point, same as for-of); anything else is the real catchable `TypeError`. Object patterns look properties up through `getProperty`, so `const {length} = 'abc'` and `catch ({message})` work for free; destructuring `null`/`undefined` throws Node's exact `Cannot destructure property 'x' of 'null' as it is null.` Defaults fire only on `undefined` (not `null`), are evaluated left-to-right in the binding environment (`[a, b = a]` sees `a`), holes skip, and rests collect the remainder (array rest recursively, object rest as a fresh object of the un-destructured own keys). All Node-verified.

Destructuring **assignment** (§13.15.5 — `[a, b] = [b, a]`, `({x: o.y} = obj)`, no declaration keyword) is its mirror, `destructuringAssign`: z-parser validates the array/object literal as a pattern at parse time (the spec's cover-grammar reinterpretation as a post-hoc check), and the interpreter walks the literal AST directly in assign mode — every leaf goes through the ordinary assignment path, which is exactly what makes **member-expression targets** (`[o.x, o.y] = [1, 2]`) work; binding patterns can't even represent those. The expression's value is the RHS (`([a] = [7])[0]` is `7`), computed keys are allowed (they ride the expression AST), and `for ([k, v] of pairs)` / `for ([a, b] in obj)` destructure into existing bindings per iteration — a for-in key like `'xy'` splits by code point into `a='x', b='y'`, exactly like Node. Same source semantics as binding mode (`iterableItems`, `getProperty`, defaults only on `undefined`), same Node-verified error messages, and an undeclared identifier inside a pattern is the same `ReferenceError` a plain assignment raises (no implicit globals).

## Methods and accessors

Object-literal method shorthand (`{ m() { return this.x; } }`) evaluates to ordinary named closures — `o.m.name === "m"`, `typeof o.m === "function"`, `this` bound at the call site like any method call, and **not constructable** (`new o.m()` is the real TypeError). Getters/setters (`{ get v() {}, set v(x) {} }`) are stored as typed accessor slots on z-object's `Property` records (`defineAccessor` merges a get and set clause for the same key into one property) and dispatched by the interpreter: `getProperty` and member assignment walk the prototype chain over property *records*, invoking the getter/setter with `this` = the original receiver — so accessors inherited via `F.prototype = { get g() {...} }` work on instances, assigning through a getter-only accessor is sloppy-mode's silent no-op, and a setter-only accessor reads as `undefined`. Because destructuring and `Object.values`/`entries` route through `getProperty`, getters fire there too (`const {x} = { get x() { return 3; } }` → 3). Computed keys work in all three forms (`{ [k]() {} }`). All Node-verified.

## Classes

`class` declarations and expressions (named ones self-reference like named function expressions) evaluate to constructable functions with real semantics, all Node-verified: `new P('ana')` binds `this` and wires the instance to the class prototype; instance methods/getters/setters land on that prototype (the phase-9 accessor machinery, reused); **statics** live in the function's new property bag (see below), including static accessors with working setter dispatch; `extends` chains both the prototypes (method inheritance/override, `instanceof` across levels) *and* the static bags (`B.staticOfA` works); `super(args)` invokes the parent constructor with the current `this` (and a derived class without a constructor gets the implicit forwarding one), while `super.m()` resolves on the parent prototype but runs with the current `this` — three-level chains behave (`E>B/A:2`). Calling a class without `new` is the real `TypeError: Class constructor P cannot be invoked without 'new'` (detected via a construct-token the interpreter arms around `evalNew`/`super()`), `class Z extends 5` throws Node's exact message, `typeof C === "function"`, and `C.name` works.

The class work also removed a long-documented gap: **functions now have a property bag** (`Callable.statics`, lazy) — `F.myProp = 1` works on every function, with accessor dispatch on reads and writes.

## Hoisting, TDZ, and strict mode

Declarations behave like real JS now, via two pre-passes over the (already-built) AST — no parser changes. At function/script entry, a recursive walk collects every `var` name (through blocks, if arms, loop bodies *and heads*, switch cases, try/catch/finally — never into nested function/class bodies) and pre-defines it as `undefined` (parameters win: `function h(a) { var a; return a; }` keeps the argument, and an initializer-less `var a;` is a no-op at execution). At *every* StatementList entry, function declarations become callable immediately (call-before-declaration and mutual recursion work) and `let`/`const`/`class` names enter their **temporal dead zone** — touching one before its declaration executes, even via `typeof`, is the real `Cannot access 'x' before initialization`, and an inner dead `let` correctly shadows an initialized outer binding. Duplicate declarations in one scope (`let x; let x;`, `let x; var x;`, `let f; function f(){}`) raise the real `Identifier 'x' has already been declared` — at scope-entry runtime, since this engine has no parse-time scope analysis. `var` assignment writes to the hoisted function-scope binding, so `if (true) { var x = 5; } x` and `for (var k of ...)`'s shared binding behave like Node. User code runs in a script scope *below* the builtins, so `let console = 5` is legal exactly as in real JS.

**This engine is always-strict** (like ES modules): no implicit globals, `this === undefined` in plain calls, and `"use strict"` is an accepted no-op. Sloppy mode is deliberately not implemented.

## Promises, the microtask queue, and timers

Full Promise semantics without any coroutine machinery — `then`-callbacks are stored `Callable`s the **job queue** invokes later. The queue is a public host contract (QuickJS's `JS_ExecutePendingJob` architecture): the engine enqueues reaction jobs, `hasPendingJobs()`/`runPendingJob()` let a host drain them, and `run()` drains as a convenience — script, then microtasks, then `setTimeout` timers (sleeping to the next due time, the `js_std_loop` shape), until both queues are empty. The promise *state machine* itself lives in [z-promise](https://github.com/carlos-sweb/z-promise) (storage and transitions, generic over T); this repo owns all scheduling and calling.

Everything Node-ordering-verified: executors run synchronously, settled-promise `.then` still fires async, all microtasks drain before any timer (including microtasks scheduled *from* a timer, before the next timer), chains flow values / reject on throw / recover through `catch`, `finally` passes settlements through and its own throw replaces them (implemented as `then` with native wrappers — no special job kind), resolving with a promise adopts it, double-resolve is the spec's no-op, self-resolution is the chaining-cycle TypeError. `Promise.resolve/reject/all/race` ride the phase-10 function property bag; `all` preserves index order, mixes plain values, fails fast; `race`'s first-settlement-wins falls out of settle idempotence. `new Error/TypeError/RangeError/SyntaxError/ReferenceError(msg)` are real constructable globals now. `console.log` renders Node-style: `Promise { 3 }` / `Promise { <pending> }` / `Promise { <rejected> reason }`.

Narrowings: thenable adoption detects real `.promise` values only (not arbitrary objects with `.then`); unhandled rejections are silently dropped (no tracking yet); `Promise.all/race` take arrays (general iterables need Symbol.iterator); `Promise()` without `new` works (real JS requires new); timers are Linux-only (raw `nanosleep`, same note as Date's clock).

## Generators and async/await (fibers)

The tree-walker suspends via **stackful fibers** — a ~150-line wrapper (`src/fiber.zig`) over `std.Io.fiber`'s raw context-switch primitives (x86_64/aarch64), the mechanism QuickJS gets from its bytecode VM's heap-saved frames and we get from a stack switch instead. The recursive evaluator runs **unchanged** on the fiber's stack; `yield`/`await` switch back to the scheduler, `next()`/promise-settlement switch back in. One mechanism, both features, and JS run-to-completion falls out of the design (one fiber active at a time, cooperatively).

Generators: `function*` calls build a generator object without running the body; `next(v)` drives it (`v` becomes the yield's value), the body's `return` lands on `done: true` — which for-of correctly excludes, via the **iterator protocol** (duck-typed on a callable `next`, so hand-written iterator objects work in for-of too). Independent instances, state across resumptions, throws surfacing from `next()`, `yield` inside try/finally — all Node-verified. Async: calling an async function runs it **synchronously until the first await** (real semantics) on its own fiber and returns a promise settled from within; `await` subscribes to the operand (non-promises still take one queue trip) and suspends — resumption arrives through the ordinary 13a microtask queue, so `await new Promise(res => setTimeout(res, 5))` composes fibers, promises, and timers end-to-end. try/catch around rejected awaits, sequential awaits in loops, async-calling-async, `Promise.all` of async results, and generators driven from inside async bodies (nested fibers) all behave exactly like Node.

## Modules

ES modules with the QuickJS host split: the engine never reads files — a host-installed **module loader** (`setModuleLoader`, the `JS_SetModuleLoaderFunc` shape: resolve specifier against referrer, return path + source or null) feeds `runModule(entry)`, which loads the graph depth-first (dependencies evaluate before importers), evaluates each module exactly once (cache by resolved path), and drains the event loop like `run()`. Modules get their own scope under the globals, full hoisting (`export function` is callable before its line; `export { x }` before the declaration works — exports are collected after the body runs), and all the import/export forms: side-effect, default, namespace (the exports object itself), named with renames, re-exports, and `export *` (minus `default`, the real rule). Missing modules and missing exports are catchable errors with Node's messages; `import` under plain `run()` (no loader) is the real "Cannot use import statement outside a module".

**The headline narrowing**: imported bindings are **snapshots** taken when the source module finishes evaluating, not live bindings — so a module mutating its `export let` *after* evaluation (async) won't be seen by importers, and **import cycles are a catchable "Circular dependency" error** instead of working like real ESM (live bindings would need indirection in every Environment lookup). Also deferred: dynamic `import()`, `import.meta`, top-level `await`.

## Symbols

`Symbol(desc)` is a real callable-but-not-constructable global (`new Symbol()` throws) producing unique `.symbol` primitives with `.description`/`.toString()`/`String(sym)`; `Symbol.for`/`keyFor` back a cross-run registry, and the well-known symbols (`Symbol.iterator` and friends) exist as identities. **Symbol-keyed properties** work — `obj[sym] = v`, `{ [sym]: v }`, `Object.getOwnPropertySymbols` — stored under a reserved encoded key (`\x00S<ptr>`) that is invisible to `for-in`/`Object.keys`/`values`/`entries`/`getOwnPropertyNames`/`JSON.stringify`. **`Symbol.iterator` is wired into the real iteration protocol**: an object with a `[Symbol.iterator]()` method is a first-class iterable in `for-of`, array/call spread, `Array.from`, and array destructuring (`const [a, b] = it`); generators are their own iterable (`gen()[Symbol.iterator]() === gen()`). `Array.from` also handles array-likes (numeric `length` + indices). All Node-verified.

Narrowings: only `Symbol.iterator` is consulted in real behavior (`toPrimitive`/`toStringTag`/`hasInstance` exist as identities but aren't wired into coercion/toString/instanceof); implicit `sym + ''` is `NotImplemented` rather than the TypeError (`String(sym)` and `sym.toString()` work); the symbol-key encoding could theoretically collide with a user computed key containing a `\x00` byte (pathological).

## Array and String method coverage

Near-complete `Array.prototype` and `String.prototype`, reusing z-array/z-string (which already implement the algorithms) and adding the callback-taking ones inline. **Arrays**: the mutators `push`/`pop`/`shift`/`unshift`/`splice`/`sort` (default lexicographic or a JS comparator)/`fill`/`copyWithin`/`reverse`, the searches `indexOf`/`lastIndexOf`/`includes`/`find`/`findIndex`/`findLast`/`findLastIndex`, the iterators `map`/`filter`/`forEach`/`reduce`/`reduceRight`/`some`/`every`/`flatMap` (callbacks get the `(item, index, array)` triple), `flat` (depth), `at`, `slice`/`concat`/`join`/`toString`, and `keys`/`values`/`entries` (real iterator objects). **Index and length assignment** finally work: `arr[i] = x` (growing with `undefined` holes past the end), `arr.length = n` (truncate/extend), and `arr[i] += 1`. **Strings**: `charCodeAt`/`codePointAt`/`at`, `padStart`/`padEnd`, `substring`/`substr`/`slice`, `lastIndexOf`/`indexOf`/`includes`/`startsWith`/`endsWith`, `trim`/`trimStart`/`trimEnd`, `concat`/`repeat`/`split`, `toUpperCase`/`toLowerCase`, `replace`/`replaceAll` (string patterns, function replacers), `localeCompare`, `toString`/`valueOf`, plus `String.fromCharCode`/`fromCodePoint`. All Node-verified (z-string handles UTF-16 indexing).

Narrowings: `replace`/`replaceAll`/`match`/`search` with **regex** patterns are deferred (zregexp isn't wired — a phase of its own); arrays aren't truly sparse (holes are `undefined`) and have no general property bag (`arr.foo = 1` is NotImplemented); `localeCompare` is byte order, not Unicode collation; `$`-substitution in `replace` isn't supported.

## Map and Set

Full JS API over the existing z-map/z-set backing (whose SameValueZero key comparison is already the spec's Map/Set semantics — object keys by identity, `NaN` as a usable key). `new Map(iterable?)`/`new Set(iterable?)` are constructable (require `new` — `Map()` throws), accepting any iterable of entries/values. **Map**: `get`/`set` (chainable)/`has`/`delete`/`clear`/`size`/`forEach` (`(value, key, map)`, insertion order)/`keys`/`values`/`entries` (real iterator objects). **Set**: `add` (chainable)/`has`/`delete`/`clear`/`size`/`forEach`/`values`/`keys`/`entries`. Both are iterable everywhere — `for-of`, spread (`[...map]` yields `[k,v]` pairs, `[...set]` yields values), `Array.from`, destructuring. All Node-verified. Gaps: WeakMap/WeakSet (need weak refs), `Map.groupBy`, the ES2024/2025 Set operations.

## Regular expressions

[z-regex](https://github.com/carlos-sweb/z-regex) (a full regex engine — bytecode compiler, captures, named groups, `$`-substitution) is wired in. Regex literals (`/…/flags`) and `new RegExp(source, flags)` produce `.regex` values; JS-level state (the mutable `lastIndex`, the flags, the boolean flag set) lives in an interpreter side-table (z-regex stays a pure engine). Flags `g`/`i`/`m`/`s`/`y`/`u` map to compile options. Properties: `source`, `flags`, `global`, `ignoreCase`, `multiline`, `dotAll`, `sticky`, `unicode`, and a writable `lastIndex`. Methods: `test` and `exec` (both advance `lastIndex` on global/sticky regexes; `exec` returns the JS match array with `[0]`=whole match, `[i]`=capture, and own `index`/`input`/`groups`), `toString`. String methods take regex patterns: `match` (global → all matches, else a match array), `matchAll` (an iterator), `search`, `replace`/`replaceAll` (string replacements delegate to z-regex's `$`-substitution; function replacers get `(match, ...captures, offset, input)`), and `split`. A bad pattern is a catchable `SyntaxError`. All Node-verified (against strict-mode ES modules).

Gaps: `console.log(regex)` and `String(regex)` differ — the latter includes flags (`/x/g`), console rendering shows the source only; no `Symbol.match`/`replace`/`search`/`split` custom-object protocol (dispatch keys off the real `.regex`); the `d` (indices) flag is accepted but not honored; exotic patterns z-regex doesn't support fail (never crash).

## Property descriptors and object introspection

Real `Object.defineProperty`/`Object.getOwnPropertyDescriptor` (data or accessor descriptors, partial-merge semantics via z-object's `getOwnPropertyMut`; `define` bypasses `writable`, matching spec; accessor defaults are all `false`), plus `getOwnPropertyNames`/`getOwnPropertySymbols`/`create`/`freeze`/`isFrozen`/`seal`/`isSealed`/`preventExtensions`/`isExtensible`/`setPrototypeOf`. Enforcement is real: writing a non-writable/frozen property, or `delete`-ing a non-configurable one, is the actual `TypeError`, not a silent no-op. Every plain object answers `hasOwnProperty`/`propertyIsEnumerable`/`isPrototypeOf`/`toString`/`valueOf` (an `object_methods` table playing the role of `Object.prototype`, since these engine objects don't carry a real prototype link to it internally); constructor functions (`Object`/`Array`/`Function`/`String`/`Number`/`Boolean`) expose `.constructor` with a stable global identity, which is what `assert.throws`-style patterns actually compare. `new Function(...)` parses and evaluates its body through a bounded internal `eval`. All Node-verified.

## Stack-depth guard

Deep recursion is a real, catchable `RangeError` (`Maximum call stack size exceeded`) instead of a native segfault — checked at `evalExpression`'s entry via `@frameAddress()` against a budget set once per `run()`/`runModule()`/fiber-resume (6 MiB for the main stack, 8 MiB with a 1 MiB floor for fiber stacks). Practical depth is roughly ~1000 release-build frames (native interpreter frames are comparatively large — a target for future optimization, not a correctness gap). An async function rejects instead of crashing when it overflows.

## BigInt

`123n` literals (already tokenized/parsed) evaluate to a real `.bigint` `JSValue` (`z-bigint`'s arbitrary-precision integers, wired in via `z-value`). All arithmetic/comparison/bitwise operators handle bigint operands per spec (`+`/`-`/`*`/`/`/`%`/`**`, `<`/`>`/`<=`/`>=` exact-compare against a mixed `number` operand without float precision loss, `&`/`|`/`^`/`~`/`<<`/`>>` two's-complement); **mixing a BigInt with a Number in arithmetic is the real spec `TypeError`** (`1n + 1` throws, matching Node — no implicit coercion). `typeof 1n === "bigint"`. `BigInt(value)` converts (a safe-integer Number, a numeric String, or a Boolean); `toString(radix)` and the wrapper's `valueOf` work. Compared/hashed **by value**, not by box identity (`1n === 1n` is `true` across independently-parsed instances) — see z-value's own README for the equality-model detail.

## Proxy and Reflect

`new Proxy(target, handler)` implements the full ECMA-262 trap set this engine's own property model can express: `get`/`set`/`has`/`deleteProperty`/`ownKeys`/`getPrototypeOf`/`defineProperty`/`getOwnPropertyDescriptor`/`apply`/`construct`. A trap absent from `handler` falls through to the target's own behavior (real spec's default-trap semantics), and `typeof`/`instanceof` on a proxy wrapping a callable correctly report `"function"` (recursing through `target`, `z-value`'s own `typeOf()` logic). `Reflect` mirrors the same operation set (`get`/`set`/`has`/`deleteProperty`/`ownKeys`/`getPrototypeOf`/`defineProperty`/`getOwnPropertyDescriptor`/`apply`/`construct`) as the un-trapped, spec-primitive versions traps are meant to forward to. Narrowing: a proxy's `target`/`handler` are plain `.object`/`.array`/`.function` values (no proxy-of-proxy trap re-entrancy edge cases specifically hardened, though chains do work via recursion).

## ArrayBuffer, DataView, and TypedArrays

The full storage layer lives in the general-purpose sibling repo [z-buffer](https://github.com/carlos-sweb/z-buffer) (no `JSValue` coupling there at all); this repo wires it to real JS semantics. `new ArrayBuffer(byteLength)` / `new DataView(buffer, byteOffset?, byteLength?)` (both require `new`, real spec TypeError otherwise) — `DataView`'s 20 `getXxx`/`setXxx` methods span `Int8`/`Uint8`/`Int16`/`Uint16`/`Int32`/`Uint32`/`Float32`/`Float64`/`BigInt64`/`BigUint64`, with explicit per-call endianness (8-bit kinds take none, matching real spec exactly — a single byte has no byte order). The 10 concrete TypedArray constructors (`Int8Array`…`BigUint64Array`) support all 3 real construction overloads (`new XArray(length)`, `new XArray(buffer, byteOffset?, length?)`, `new XArray(iterable)` — element VALUES copied and per-kind coerced, never a raw byte reinterpretation), correct `instanceof`/`Object.getPrototypeOf` identity through a shared, non-exposed `%TypedArray%.prototype` base every concrete `XArray.prototype` chains to, and integer-indexed exotic access (`ta[i]`/`ta[i]=v` — an out-of-range numeric index reads `undefined` and writes are a silent no-op, **never** a throw, exactly like real spec, even though everything else here is always-strict). The real `%TypedArray%.prototype` method surface is wired too: `map`/`filter`/`forEach`/`find*`/`some`/`every`/`reduce*`/`indexOf`/`includes`/`lastIndexOf`/`at`/`join`/`toString`/`fill`/`copyWithin`/`reverse`/`sort` (numeric-ascending default, NOT string order like `Array.prototype`'s default; `NaN` sorts last)/`set`/`subarray` (a view, sharing the same buffer)/`slice` (a copy, into a new buffer)/`keys`/`values`/`entries` — installed once on the shared prototype base, so one implementation covers all 11 kinds. `Uint8ClampedArray` clamps (`ToUint8Clamp`, round-half-to-even at the boundary) where every other integer kind wraps modulo 2^n. All Node-verified, including the value-conversion-before-bounds-check write ordering (a `valueOf` that throws fires even for an out-of-range index).

Narrowings (documented gaps, not oversights): **non-iterable array-like construction** (`new Int32Array({length:3, 0:1, ...})`, no `Symbol.iterator`) isn't supported — the same gap `Array.from` already has, and currently the single biggest blocker to TypedArray-area Test262 conformance (most of test262's own harness constructs typed arrays exactly this way as one of several styles it tries per test). Also deferred: `TypedArray.from`/`TypedArray.of`, `ArrayBuffer.isView`, resizable ArrayBuffers (`maxByteLength`/`.resize()`/`.transfer()`), `@@toStringTag`, and `JSON.stringify(typedArray)` (currently the same `{}` placeholder as every other object-shaped type this engine doesn't fully serialize — real Node gives `{"0":1,"1":2,...}`).

## Known gaps (deferred to future phases)

- **`with`**.
- **`constructor` shows up in `for-in`**: our narrowed model stores it as an ordinary (enumerable) property; real JS marks it non-enumerable.
- **Fiber narrowings**: no `gen.return()`/`gen.throw()` or top-level await. Generator and async activations use an 8 MiB virtual stack owned by their fiber state; unreachable fibers and their stacks are reclaimed by cycle collection.
- **`arguments` is a real array snapshot**, not the exotic Arguments object: every non-arrow call gets one (arrows inherit lexically); it has length, indexing, iteration, spread, and `Array.from` support for free, and is unmapped (always-strict — mutating a parameter doesn't change `arguments[i]`). Divergences: `Array.isArray(arguments)` is `true` (real JS: `false`), it carries array methods, and there's no `[object Arguments]` tag or `callee`.
- **Class narrowings**: instance/static fields (`x = 1` / `static x = 1`), `#private` fields/methods/statics (with real brand-check `TypeError`s on cross-class access), and computed method/field keys are all implemented — what's still missing is `new.target` (a SyntaxError today) and decorators; a static accessor's `this` is the statics bag (so `this.otherStatic` works but `this === C` doesn't); `super` misuse is a runtime error here, not a parse-time SyntaxError; `prototype`/`name`/`length` still shadow anything with those names in a function's property bag.
- **`({a = 1} = {})`** (CoverInitializedName — shorthand-with-default in an object *assignment* pattern): doesn't parse as an object literal; `({a: a = 1} = {})` works. And `{a} = obj` at statement level opens a block exactly like real JS — `({a} = obj)` is the correct form.
- **Hoisting narrowings**: no Annex B (block-level function declarations don't escape to function scope in sloppy mode — this engine has no sloppy mode); redeclaration errors are raised at scope-entry *runtime* (catchable), not parse time, and only among declarations of the same StatementList plus the function-scope bindings visible there (`let x; { var x; }` is not detected); C-style `for (let i...)` uses one binding for the whole loop (no per-iteration copying — closures in the body share `i`).
- **Data-only consumers don't invoke getters**: `JSON.stringify` omits accessor properties (real JS calls the getter and serializes the result), and `Object.assign`/spread (`{...o}`) copy them as `undefined` — they go through z-object's raw storage, which can't call functions. `Object.values`/`entries`/member access/destructuring DO invoke getters (interpreter dispatch).
- **Prototype references (debt)**: z-object's `ZObject.prototype` is a raw pointer with no refcount, so an object doesn't keep its prototype alive. The interpreter works around it with a side table (`proto_refs`, filled by `setOwnedPrototype` for prototypes that come from JS: `Object.create`, `Object.setPrototypeOf`, the `__proto__` setter; for instances made by `new`; and for class prototype/statics chains) that holds a reference until the object dies. If z-object gets a refcounted prototype, the table goes away.
- **Audit `evalExpression(...).retain()` across the codebase**: Etapa 1 changed the ownership contract of `evalExpression` (every result is now an owned reference), but some consumers still retain it again, leaking one reference each. The object-literal, static-field and `export default` sites are fixed; the rest of the codebase has not been audited.
- **`iterableItems` has mixed ownership**: it borrows for array/set sources and creates new values for string/iterator sources. Fixing it is a block of its own; it also fixes the same use-after-free that already exists for arrays (`a.pop()` during `Array.from`). Until then `Set.prototype.delete`/`clear` do not release what they remove (releasing it would leave that borrowed list dangling).

## Usage

```zig
const std = @import("std");
const zinterpreter = @import("zinterpreter");

var allocating = std.Io.Writer.Allocating.init(allocator);
defer allocating.deinit();

var interp = try zinterpreter.Interpreter.init(allocator, &allocating.writer);
defer interp.deinit();

const result = try interp.run("console.log(\"Hello World\");");
defer result.deinit();
// allocating.written() == "Hello World\n"
```

## Optional Built-ins

Non-ECMA-262 host utilities can be enabled at build time (all default `false` so standard builds and Test262 stay 100% pure ECMA-262, with `.lazy = true` dependencies in `build.zig.zon`):

- **`-Dtoml=true`** — `TOML.parse` / `TOML.stringify` (TOML 1.0.0 via `z-toml`).
- **`-Dyaml=true`** — `YAML.parse` / `YAML.parseAll` / `YAML.stringify` (YAML 1.2 via `z-yaml`).
- **`-Dargs=true`** — `ParseArgs` class/namespace covering all 4 tiers of `z-args` (Simple, Builder, Schema, Commands). See [docs/PARSE_ARGS.md](docs/PARSE_ARGS.md) for the full specification and examples.
- **`-Dvoca=true`** — `Voca` namespace (68 string utilities across all 10 `voca.js` chapters + `Voca.chain()` + `Voca.version`, powered by `z-voca` v0.2.0).

Want to add your own native Zig functions, namespace objects, or constructable JS classes? See [docs/NATIVE_EXTENSIONS.md](docs/NATIVE_EXTENSIONS.md).

## Testing

Requires Zig 0.17.0. Dependencies are fetched from GitHub releases with pinned
package hashes. z-statements and z-functions use v0.2.0 and share the canonical
z-parser v0.1.0 module; no sibling checkouts are required.

```bash
zig build test
```

## License

MIT
