# `ParseArgs` — Native CLI Argument Parser Built-in

`ParseArgs` is an optional, native global class/namespace in **z-interpreter** powered by [z-args](https://github.com/carlos-sweb/z-args) (`v0.2.0+`). It exposes all four argument-parsing tiers of `z-args` directly to JavaScript without external JS dependencies, while keeping the default `z-interpreter` build 100% pure ECMA-262.

---

## Enabling `ParseArgs`

`ParseArgs` is compiled in **only** when `-Dargs=true` is passed to Zig's build system. By default (`-Dargs=false`), `z-args` is marked `.lazy = true` in `build.zig.zon` — it is neither fetched nor linked, and `ParseArgs` is not defined on `globalThis`.

```bash
# In z-interpreter directly:
zig build test -Dargs=true

# From a host project's build.zig (e.g. z-run, where -Dargs defaults to true):
const zinterpreter_dep = b.dependency("zinterpreter", .{
    .target = target,
    .optimize = optimize,
    .args = true,
});
```

---

## Design Overview

`ParseArgs` is a constructable class (`typeof ParseArgs === "function"`) that serves both as:

1. **A static namespace** for stateless tiers (`ParseArgs.simple`, `ParseArgs.parse`, `ParseArgs.usage`, `ParseArgs.resolve`, `ParseArgs.run`, `ParseArgs.commandUsage`).
2. **A fluent builder constructor** (`new ParseArgs(...)`) for Tier 2 stateful parsers.

| Property / Behavior | Details |
|---|---|
| Calling without `new` | `ParseArgs()` throws `TypeError: Constructor ParseArgs requires 'new'`. |
| `Object.prototype.toString.call(new ParseArgs())` | `"[object ParseArgs]"` (`Symbol.toStringTag`). |
| Instance isolation | Builder state is stored in internal non-configurable slots; calling prototype methods on a non-`ParseArgs` receiver throws `TypeError`. |
| Input `argv` | Always an explicit JavaScript `Array` of `string`s (e.g. `os.args` in `z-run`, or a literal array in tests). `ParseArgs` never reads process argv implicitly. |

### Choosing a Tier

| Tier | Entry Point | Best For |
|---|---|---|
| **Tier 1 — Simple** | `ParseArgs.simple(argv, specs)` | Low-level `getopt_long`-style token stream, custom loops, continue-on-error inspection. |
| **Tier 2 — Builder** | `new ParseArgs(...).flag(...).option(...).parse(argv)` | Imperative/fluent CLI definitions with `requires`/`conflicts` and generated `.usage()`. |
| **Tier 3 — Schema** | `ParseArgs.parse(argv, schema)` / `ParseArgs.usage(schema)` | Typed declarative parsing (`boolean`, `string`, `int`, `number`, `enum`), defaults, `--no-*` negation, `multiple`, ordered positionals + `rest`. |
| **Tier 4 — Commands** | `ParseArgs.run(argv, tree)` / `resolve` / `commandUsage` | Nested subcommand trees (like `git` or `docker`), aliases, per-subcommand Tier 3 auto-parsing, and hierarchical help. |

---

## Tier 1 — `ParseArgs.simple(argv, specs)`

POSIX/GNU `getopt_long`-style pull tokenizer backed by `zargs.Simple.SliceParser`. It drains `argv` into an array of tagged token objects and **never throws on CLI syntax issues** (unknown flags, missing values, unexpected values are emitted as tokens so the caller can decide how to handle them).

### Signature

```ts
ParseArgs.simple(
  argv: string[],
  specs: Array<{
    short?: string;          // Single ASCII character, e.g. 'v'
    long?: string;           // Long option name without '--', e.g. 'verbose'
    kind?: 'flag' | 'value'; // Defaults to 'flag'
  }>
): SimpleToken[]
```

Each spec must provide at least one of `short` or `long` (otherwise throws `TypeError`). Invalid `short` length throws `RangeError`; unknown `kind` throws `RangeError`.

### Token Variants

Absent properties are omitted (`undefined`, not `null`):

| `token.type` | Fields present | Meaning |
|---|---|---|
| `'flag'` | `short?`, `long?` | Matched boolean flag (`-v`, `--verbose`). |
| `'option'` | `short?`, `long?`, `value` | Matched value option (`-o out`, `-oout`, `--output=out`, `--output out`). |
| `'positional'` | `value` | Positional argument (including everything after `--`, and bare `'-'`). |
| `'unknownOption'` | `short?`, `long?` | Unrecognized flag/option; tokenizer continues scanning subsequent args. |
| `'missingValue'` | `short?`, `long?` | Value option appeared at the end of `argv` with no following argument. |
| `'unexpectedValue'` | `short?`, `long?`, `value` | Inline `=value` supplied to a boolean flag (e.g. `--verbose=yes`). |

### Parsing Rules

- Short flag clustering: `-abc` emits three flags (`a`, `b`, `c`). If a clustered option takes a value (`-voout.txt` when `-o` has `kind: 'value'`), the remainder of the token (`out.txt`) is its value.
- `--` terminates option scanning; every subsequent element becomes a `'positional'` token.
- Single `'-'` is treated as a `'positional'` (standard stdin/stdout convention).

### Example

```js
const tokens = ParseArgs.simple(
  ['-vo', 'out.txt', '--', '-not-a-flag'],
  [
    { short: 'v', long: 'verbose' },
    { short: 'o', long: 'output', kind: 'value' },
  ]
);
// [
//   { type: 'flag', short: 'v', long: 'verbose' },
//   { type: 'option', short: 'o', long: 'output', value: 'out.txt' },
//   { type: 'positional', value: '-not-a-flag' }
// ]
```

---

## Tier 2 — `new ParseArgs(bannerOrOpts?)` (Fluent Builder)

Stateful builder backed by `zargs.Builder.Parser`. Every configuration method mutates the instance and returns `this` for chaining. A configured instance can call `.parse(argv)` and `.usage()` multiple times cleanly.

### Constructor

```ts
new ParseArgs()
new ParseArgs(banner: string)
new ParseArgs(options: {
  banner?: string;
  stopAtPositional?: boolean; // Default: false
})
```

### Prototype Methods

- **`.banner(text: string): this`** — Sets the usage header line shown at the top of `.usage()`.
- **`.stopAtPositional(enabled?: boolean): this`** — Defaults to `true` when called with no argument. When enabled, the first positional argument stops option parsing and every following token (even `-x` or `--flag`) is collected as a positional.
- **`.flag(name: string, opts?: FlagBuilderOpts): this`** — Registers a boolean flag stored under `result.flags[name]`.
- **`.option(name: string, opts?: OptionBuilderOpts): this`** — Registers a string value option stored under `result.options[name]`.
  - `opts`: `{ short?: string, long?: string, help?: string, valueName?: string }` (`valueName` defaults to `'VALUE'`).
  - If **neither** `short` nor `long` is provided, `long` is automatically derived as the kebab-case of `name` (e.g. `dryRun` → `--dry-run`, `log_level` → `--log-level`).
- **`.requires(optionName: string, requiredName: string): this`** — Enforces that if `optionName` is present, `requiredName` must also be present (else throws `MISSING_REQUIREMENT`).
- **`.conflicts(a: string, b: string): this`** — Enforces that `a` and `b` cannot both be present (else throws `CONFLICTING_OPTIONS`).
- **`.parse(argv: string[]): { flags: Record<string, boolean>, options: Record<string, string>, positionals: string[] }`**
  - Every registered flag appears in `flags` (`true` or `false`).
  - Options that were provided appear in `options` as strings; unprovided options are omitted (`undefined`). If an option is supplied multiple times, the last value wins.
- **`.usage(): string`** — Returns a formatted help string listing the banner and all registered flags/options.

### Example

```js
const cli = new ParseArgs('Usage: deploy [options] <target>')
  .flag('dryRun', { short: 'n', help: 'Preview without executing' })
  .flag('force',  { short: 'f', help: 'Skip confirmation prompt' })
  .option('env',  { short: 'e', valueName: 'ENV', help: 'Target environment' })
  .requires('force', 'env')
  .conflicts('dryRun', 'force');

const parsed = cli.parse(['-e', 'staging', '-f', 'web-01']);
// parsed.flags       -> { dryRun: false, force: true }
// parsed.options     -> { env: 'staging' }
// parsed.positionals -> ['web-01']
```

---

## Tier 3 — `ParseArgs.parse(argv, schema)` & `ParseArgs.usage(schema)`

Runtime declarative schema engine backed by `zargs.Schema`. Parses, validates, and converts flags and positional arguments into typed JavaScript values.

### Schema Object

```ts
interface Schema {
  banner?: string;
  stopAtPositional?: boolean;                 // Default: false
  flags?: Record<string, FlagSchema>;         // Alias: `options`
  options?: Record<string, FlagSchema>;       // Used if `flags` is omitted/null
  positionals?: PositionalSchema[];
  requires?: Array<[string, string]>;         // [a, b]: if `a` set, `b` must be set
  conflicts?: Array<[string, string]>;        // [a, b]: `a` and `b` are mutually exclusive
}
```

#### `FlagSchema`

| Field | Type | Default | Description |
|---|---|---|---|
| `type` | `'boolean' \| 'bool' \| 'string' \| 'int' \| 'integer' \| 'number' \| 'float' \| 'enum'` | `'boolean'` | Target value type and parser. |
| `short` | `string` (1 ASCII char) | none | Short flag (e.g. `'p'` for `-p`). |
| `long` | `string` | auto kebab-case | Long flag name without `'--'`. If neither `short` nor `long` is set, derived automatically from the key name (`outDir` / `out_dir` → `out-dir`). |
| `help` | `string` | `""` | Description shown by `ParseArgs.usage(schema)`. |
| `valueName` | `string` | `"VALUE"` | Placeholder shown in usage for value-taking flags. |
| `default` | matches `type` | none | Default value used when the flag is not passed. |
| `required` | `boolean` | `false` | Throws `MISSING_REQUIRED_FLAG` if omitted (and no `default`). |
| `multiple` | `boolean` | `false` | Collects every occurrence into an array (`values[name]` is always an array, `[]` if not passed). |
| `choices` | `string[]` | `[]` | Allowed string values (required when `type: 'enum'`; otherwise throws `TypeError`). |

#### `PositionalSchema`

| Field | Type | Default | Description |
|---|---|---|---|
| `name` | `string` | *(required)* | Key under `result.positionals[name]`. |
| `type` | same value types as `FlagSchema` | `'string'` | Target value type and parser. |
| `help` | `string` | `""` | Description shown in usage. |
| `required` | `boolean` | `false` | Throws `MISSING_REQUIRED_POSITIONAL` if missing. |
| `default` | matches `type` | none | Fallback value when omitted. |
| `rest` | `boolean` | `false` | Greedy tail: must be the **last** positional spec; collects all remaining positionals into a typed array (and also populates `result.rest`). |
| `choices` | `string[]` | `[]` | Allowed string values when `type: 'enum'`. |

### Type Parsing & Negation Rules

- **`boolean` / `bool`:**
  - Passing `--flag` or `-f` sets the value to `true`.
  - Every boolean flag with a long name automatically accepts **`--no-<long>`** to set the value to `false` (e.g. `color: { type: 'boolean', default: true }` accepts `--no-color`).
  - Defaults to `false` if omitted and no explicit `default` is given (unless `required: true`).
- **`int` / `integer`:** Base-10 signed 64-bit integer (`std.fmt.parseInt(i64, s, 10)`). Non-integers (e.g. `'3.14'`, `'abc'`) throw `INVALID_VALUE`.
- **`number` / `float`:** Finite IEEE-754 `f64` (`NaN` and `Infinity` are rejected with `INVALID_VALUE`).
- **`enum`:** Exact string match against `choices`; any other value throws `INVALID_VALUE`.
- **Negative numbers as option values:** `-n -5` or `--offset -10` passes `'-5'` / `'-10'` as the value to `-n` / `--offset`.
- **Extra positionals:** If `positionals` is non-empty and does **not** end with a `rest: true` entry, supplying more positional arguments than declared throws `TOO_MANY_POSITIONALS`. If `positionals` is omitted/empty, extra positionals are accepted in `rest` and `rawPositionals`.

### Return Value of `ParseArgs.parse(argv, schema)`

```ts
{
  values: Record<string, any>;       // Parsed flags (typed values or arrays if `multiple: true`)
  positionals: Record<string, any>;  // Parsed named positionals (typed values or array for `rest`)
  rest: string[];                    // Unclaimed / `rest` raw positional strings
  rawPositionals: string[];          // Every positional string in order of appearance
}
```

### Example

```js
const schema = {
  banner: 'Usage: build [options] <entry> [files...]',
  flags: {
    port:    { type: 'int', short: 'p', default: 8080, help: 'Dev server port' },
    minify:  { type: 'boolean', default: true, help: 'Minify output' },
    format:  { type: 'enum', choices: ['esm', 'cjs'], default: 'esm' },
    define:  { type: 'string', short: 'D', multiple: true, valueName: 'K=V' },
  },
  positionals: [
    { name: 'entry', type: 'string', required: true, help: 'Entry file' },
    { name: 'files', type: 'string', rest: true, help: 'Extra input files' },
  ],
};

const { values, positionals, rest } = ParseArgs.parse(
  ['-p', '3000', '--no-minify', '-D', 'A=1', '-D', 'B=2', 'main.js', 'a.js', 'b.js'],
  schema
);
// values      -> { port: 3000, minify: false, format: 'esm', define: ['A=1', 'B=2'] }
// positionals -> { entry: 'main.js', files: ['a.js', 'b.js'] }
// rest        -> ['a.js', 'b.js']
```

---

## Tier 4 — Subcommand Trees (`resolve`, `run`, `commandUsage`)

Hierarchical subcommand routing backed by `zargs.Commands` with optional Tier 3 schema auto-parsing on the matched command node.

### Command Node Shape

```ts
interface CommandNode {
  name?: string;                        // Command name (root or subcommand)
  alias?: string;                       // Optional shorthand alias (e.g. 'b' for 'build')
  help?: string;                        // Short one-line description
  banner?: string;                      // Optional explicit usage header
  commands?: CommandNode[];             // Nested subcommands (alias: `children`)
  children?: CommandNode[];             // Alias for `commands`

  // Optional Tier 3 schema fields (auto-parsed by `ParseArgs.run`):
  stopAtPositional?: boolean;
  flags?: Record<string, FlagSchema>;   // Alias: `options`
  options?: Record<string, FlagSchema>;
  positionals?: PositionalSchema[];
  requires?: Array<[string, string]>;
  conflicts?: Array<[string, string]>;

  // Handler invoked by `ParseArgs.run`:
  action?: (ctx: CommandContext) => any;
}
```

Maximum nesting depth is 64 levels (exceeding it throws `RangeError`).

### `ParseArgs.resolve(argv, tree)`

Walks `tree` matching leading non-flag tokens against child `name` or `alias` without executing any action:

```ts
{
  command: string;     // Matched node's `name`
  path: string[];      // Canonical command path matched (e.g. ['remote', 'add'])
  args: string[];      // Remaining unconsumed arguments after the subcommand path
  node: CommandNode;   // Reference to the matched JS command node
  usage: string;       // Formatted usage string for the matched node
}
```

### `ParseArgs.run(argv, tree)`

1. Resolves the target command node via `zargs.Commands.resolveSliceWithPath`.
2. Checks that `matchedNode.action` is callable — if missing, throws a structured CLI error with `code: 'MISSING_SUBCOMMAND'`.
3. If the matched node defines any schema fields (`flags`/`options`/`positionals`/`requires`/`conflicts`), automatically parses `resolved.remaining` with Tier 3 `zargs.Schema.parseSlice`.
4. Calls `matchedNode.action.call(matchedNode, ctx)` and returns whatever `action` returns.

`ctx` passed to `action(ctx)`:

```ts
{
  command: string;                   // Matched node's `name`
  path: string[];                    // Canonical matched path
  args: string[];                    // Raw arguments after the subcommand path
  usage: string;                     // Generated help text for this command
  values: Record<string, any>;       // Parsed flags (or `{}` if no schema)
  positionals: Record<string, any>;  // Parsed named positionals (or `{}` if no schema)
  rest: string[];                    // Unclaimed / `rest` positionals
  rawPositionals: string[];          // All positional strings
}
```

### `ParseArgs.commandUsage(tree, path?)`

Generates formatted help text for the root command (when `path` is omitted) or for any nested subcommand identified by `path: string[]` (supports names and aliases):

```js
ParseArgs.commandUsage(tree);                    // Root help listing subcommands
ParseArgs.commandUsage(tree, ['remote']);        // Help for `remote` listing its subcommands
ParseArgs.commandUsage(tree, ['remote', 'add']); // Tier 3 flag/positional usage for `remote add`
```

### Example

```js
const tree = {
  name: 'git',
  commands: [
    {
      name: 'remote',
      help: 'Manage tracked repositories',
      commands: [
        {
          name: 'add',
          alias: 'a',
          help: 'Add a new remote',
          flags: {
            fetch: { type: 'boolean', short: 'f', default: false },
          },
          positionals: [
            { name: 'name', type: 'string', required: true },
            { name: 'url',  type: 'string', required: true },
          ],
          action(ctx) {
            return {
              path: ctx.path,
              fetch: ctx.values.fetch,
              name: ctx.positionals.name,
              url: ctx.positionals.url,
            };
          },
        },
      ],
    },
  ],
};

const result = ParseArgs.run(['remote', 'a', '-f', 'origin', 'https://example.com/repo.git'], tree);
// { path: ['remote', 'add'], fetch: true, name: 'origin', url: 'https://example.com/repo.git' }
```

---

## Error Handling

`ParseArgs` distinguishes between two categories of exceptions:

1. **Programmer / API misuse** (invalid schema, non-array `argv`, non-string array element, multi-char `short`, invalid `type`, missing `choices` on `enum`, calling without `new`) → throws standard **`TypeError`** or **`RangeError`**.
2. **CLI input errors** (Tiers 2, 3, and 4) → throws an **`Error`** instance (`e instanceof Error === true`, `Error.isError(e) === true`) with a stable machine-readable `e.code` and diagnostic metadata:

| `e.code` | Tiers | Metadata properties | When thrown |
|---|---|---|---|
| `'UNKNOWN_OPTION'` | 2, 3, 4 | `option`, `raw?`, `field?` | Unrecognized `-x` or `--foo`. |
| `'MISSING_VALUE'` | 2, 3, 4 | `option`, `raw?`, `field?` | Value option at end of `argv` with no argument. |
| `'UNEXPECTED_VALUE'` | 2, 3, 4 | `option`, `raw?`, `field?` | `--flag=value` passed to a boolean flag. |
| `'INVALID_VALUE'` | 3, 4 | `field`, `raw`, `option?` | Value failed `int`, `float`/`number`, or `enum` validation. |
| `'MISSING_REQUIRED_FLAG'` | 3, 4 | `field`, `option?` | Flag with `required: true` was not supplied. |
| `'MISSING_REQUIRED_POSITIONAL'` | 3, 4 | `field` | Positional with `required: true` was not supplied. |
| `'TOO_MANY_POSITIONALS'` | 3, 4 | `raw` | Extra positional supplied when schema has no `rest: true` tail. |
| `'MISSING_REQUIREMENT'` | 2, 3, 4 | `field`, `related` | Option `field` was passed without its required `related` option. |
| `'CONFLICTING_OPTIONS'` | 2, 3, 4 | `field`, `related` | Mutually exclusive options `field` and `related` were both passed. |
| `'MISSING_SUBCOMMAND'` | 4 | `field`, `raw?` | Resolved command node has no callable `action`. |

```js
try {
  ParseArgs.parse(os.args, schema);
} catch (e) {
  if (e.code) {
    console.log(`Error [${e.code}]: ${e.message}\n`);
    console.log(ParseArgs.usage(schema));
    os.exit(1);
  }
  throw e;
}
```

---

## Using `ParseArgs` in `z-run`

- `z-run` builds `z-interpreter` with `-Dargs=true` by default (`-Dargs=false` strips both `ParseArgs` and `os.argsParser`).
- Pass `os.args` directly as the `argv` parameter (`ParseArgs.parse(os.args, schema)`).
- When invoking a script via `z-run script.js -- -v --port 8080`, use `--` to separate `z-run`'s own CLI flags from the script's arguments (standalone binaries built via `z-run compile` or `-Dscript` pass all argv directly to `os.args` without needing `--`).
- `os.argsParser.simple(argv, specs)` remains available in `z-run` as a backwards-compatible shim delegating directly to `ParseArgs.simple`.
