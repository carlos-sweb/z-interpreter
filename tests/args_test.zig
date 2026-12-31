const std = @import("std");
const testing = std.testing;
const build_options = @import("build_options");
const helpers = @import("helpers.zig");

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

test "ParseArgs global respects -Dargs compile-time flag" {
    if (!build_options.enable_args) {
        try expectString("typeof ParseArgs", "undefined");
        try expectBool("'ParseArgs' in globalThis", false);
        return;
    }

    try expectString("typeof ParseArgs", "function");
    try expectString("Object.prototype.toString.call(new ParseArgs())", "[object ParseArgs]");
    try expectBool("Object.getOwnPropertyDescriptor(globalThis, 'ParseArgs').enumerable", false);
    try expectString("try { ParseArgs(); 'ok'; } catch (e) { e.name; }", "TypeError");
}

test "Tier 1: ParseArgs.simple POSIX/GNU getopt_long tokenizer" {
    if (!build_options.enable_args) return;

    try expectString(
        \\const tokens = ParseArgs.simple(
        \\  ['-voout.txt', '--verbose=x', '--nope', '--', '-v', 'pos'],
        \\  [
        \\    { short: 'v', long: 'verbose' },
        \\    { short: 'o', long: 'output', kind: 'value' },
        \\  ]
        \\);
        \\tokens.map(t => [t.type, t.short ?? '', t.long ?? '', t.value ?? ''].join(':')).join('|');
    ,
        "flag:v:verbose:|option:o:output:out.txt|unexpectedValue:v:verbose:x|unknownOption::nope:|positional:::-v|positional:::pos",
    );
}

test "Tier 2: new ParseArgs() fluent Builder, requires/conflicts, stopAtPositional, usage()" {
    if (!build_options.enable_args) return;

    try expectString(
        \\const cli = new ParseArgs("Usage: myapp [options] [files...]")
        \\  .flag("verbose", { short: "v", long: "verbose", help: "Verbose mode" })
        \\  .flag("quiet", { short: "q", long: "quiet", help: "Quiet mode" })
        \\  .option("output", { short: "o", long: "output", help: "Output file", valueName: "FILE" })
        \\  .requires("output", "verbose")
        \\  .conflicts("quiet", "verbose");
        \\const res = cli.parse(["-v", "--output=out.txt", "a.txt"]);
        \\const help = cli.usage();
        \\[res.flags.verbose, res.flags.quiet, res.options.output, res.positionals[0], help.includes("Usage: myapp"), help.includes("-o FILE, --output=FILE")].join("|");
    ,
        "true|false|out.txt|a.txt|true|true",
    );

    // Requires & conflicts structured errors with .code and .related
    try expectString(
        \\const cli = new ParseArgs()
        \\  .flag("verbose", { short: "v" })
        \\  .flag("quiet", { short: "q" })
        \\  .option("output", { short: "o" })
        \\  .requires("output", "verbose")
        \\  .conflicts("quiet", "verbose");
        \\let c1 = "", c2 = "";
        \\try { cli.parse(["-o", "x"]); } catch (e) { c1 = `${e.code}:${e.field}:${e.related}`; }
        \\try { cli.parse(["-qv"]); } catch (e) { c2 = `${e.code}:${e.field}:${e.related}`; }
        \\`${c1}|${c2}`;
    ,
        "MISSING_REQUIREMENT:output:verbose|CONFLICTING_OPTIONS:quiet:verbose",
    );

    // stopAtPositional
    try expectString(
        \\const cli = new ParseArgs({ stopAtPositional: true }).flag("v", { short: "v" });
        \\const r = cli.parse(["-v", "script.js", "--for-script", "-x"]);
        \\[r.flags.v, r.positionals.join(",")].join("|");
    ,
        "true|script.js,--for-script,-x",
    );
}

test "Tier 3: ParseArgs.parse & ParseArgs.usage declarative runtime schema" {
    if (!build_options.enable_args) return;

    try expectString(
        \\const schema = {
        \\  banner: "Usage: tool [options] <input> [extra...]",
        \\  flags: {
        \\    verbose: { type: "boolean", short: "v", default: false, help: "Verbose" },
        \\    color:   { type: "boolean", short: "c", default: true,  help: "Color" },
        \\    dryRun:  { type: "boolean", default: false },
        \\    retries: { type: "int", short: "r", default: 3 },
        \\    rate:    { type: "number", default: 1.5 },
        \\    mode:    { type: "enum", choices: ["fast", "slow"], default: "fast" },
        \\    output:  { type: "string", short: "o", required: true, valueName: "FILE" },
        \\    tag:     { type: "string", short: "t", multiple: true },
        \\  },
        \\  positionals: [
        \\    { name: "input", type: "string", required: true, help: "Input file" },
        \\    { name: "extra", type: "string", rest: true, help: "More files" },
        \\  ],
        \\  requires: [["dryRun", "verbose"]],
        \\};
        \\const r = ParseArgs.parse(
        \\  ["-v", "--no-color", "--dry-run", "-r", "7", "--rate=2.25", "--mode", "slow", "-o", "out.txt", "-t", "a", "-t", "b", "in.txt", "x", "y"],
        \\  schema
        \\);
        \\const u = ParseArgs.usage(schema);
        \\[
        \\  r.values.verbose, r.values.color, r.values.dryRun, r.values.retries, r.values.rate,
        \\  r.values.mode, r.values.output, r.values.tag.join("+"),
        \\  r.positionals.input, r.positionals.extra.join("+"),
        \\  u.includes("--dry-run"), u.includes("[fast|slow]"), u.includes("(required)")
        \\].join("|");
    ,
        "true|false|true|7|2.25|slow|out.txt|a+b|in.txt|x+y|true|true|true",
    );

    // Schema validation errors vs user argument errors
    try expectString(
        \\let a = "", b = "", c = "";
        \\try { ParseArgs.parse([], { flags: { x: { type: "string", required: true } } }); } catch (e) { a = e.code + ":" + e.field; }
        \\try { ParseArgs.parse(["--n", "abc"], { flags: { n: { type: "int" } } }); } catch (e) { b = e.code + ":" + e.raw; }
        \\try { ParseArgs.parse([], { flags: { m: { type: "enum" } } }); } catch (e) { c = e.name; }
        \\[a, b, c].join("|");
    ,
        "MISSING_REQUIRED_FLAG:x|INVALID_VALUE:abc|TypeError",
    );
}

test "Tier 4: ParseArgs.resolve, ParseArgs.run, and ParseArgs.commandUsage" {
    if (!build_options.enable_args) return;

    try expectString(
        \\const app = {
        \\  name: "myapp",
        \\  banner: "Usage: myapp <command>",
        \\  commands: [
        \\    {
        \\      name: "status",
        \\      alias: "st",
        \\      help: "Show status",
        \\      flags: { short: { type: "boolean", short: "s", default: false } },
        \\      action(ctx) {
        \\        return `status:${ctx.path.join("/")}:${ctx.values.short}`;
        \\      },
        \\    },
        \\    {
        \\      name: "remote",
        \\      help: "Manage remotes",
        \\      commands: [
        \\        {
        \\          name: "add",
        \\          alias: "a",
        \\          help: "Add remote",
        \\          positionals: [
        \\            { name: "name", type: "string", required: true },
        \\            { name: "url", type: "string", required: true },
        \\          ],
        \\          action(ctx) {
        \\            return `add:${ctx.path.join("/")}:${ctx.positionals.name}=${ctx.positionals.url}`;
        \\          },
        \\        },
        \\      ],
        \\    },
        \\  ],
        \\};
        \\const r1 = ParseArgs.run(["st", "-s"], app);
        \\const r2 = ParseArgs.run(["remote", "a", "origin", "https://example.com"], app);
        \\const m  = ParseArgs.resolve(["remote", "add", "up"], app);
        \\const u1 = ParseArgs.commandUsage(app);
        \\const u2 = ParseArgs.commandUsage(app, ["remote"]);
        \\let errCode = "";
        \\try { ParseArgs.run(["remote"], app); } catch (e) { errCode = e.code; }
        \\[r1, r2, m.command, m.path.join("/"), m.args[0], u1.includes("status, st"), u2.includes("add, a"), errCode].join("|");
    ,
        "status:status:true|add:remote/add:origin=https://example.com|add|remote/add|up|true|true|MISSING_SUBCOMMAND",
    );
}
