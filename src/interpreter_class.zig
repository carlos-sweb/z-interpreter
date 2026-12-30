//! Step 5 Phase C batch 4: the class+private+closures cluster --
//! class evaluation, private-field machinery, and closure creation.
//! Split out of interpreter.zig; see z-interpreter-refactor.md.

const std = @import("std");
const Allocator = std.mem.Allocator;
const zparser = @import("zparser");
const zfunctions = @import("zfunctions");
const zstatements = @import("zstatements");
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;

const coercion = @import("coercion.zig");
const abi_rt = @import("abi_rt");

const interpreter_mod = @import("interpreter.zig");
const Interpreter = interpreter_mod.Interpreter;
const Environment = interpreter_mod.Environment;
const ClassCtx = interpreter_mod.ClassCtx;
const ClosureCtx = interpreter_mod.ClosureCtx;
const FieldDef = interpreter_mod.FieldDef;

/// ECMA-262 15.1.3 ExpectedArgumentCount: leading parameters up to (not
/// including) the first one with a default -- NOT `params.items.len`,
/// which counts every declared parameter regardless of defaults. A rest
/// parameter (`params.rest`, tracked separately from `.items` in this
/// AST) never adds to the count either way, so it needs no special
/// case here.
fn expectedArgumentCount(params: zfunctions.Params) usize {
    var count: usize = 0;
    for (params.items) |p| {
        if (p.default != null) break;
        count += 1;
    }
    return count;
}

/// Unwraps `(expr)` nodes -- real spec's `IsAnonymousFunctionDefinition`
/// looks through parenthesization (`let x = (() => {})` still names `x`,
/// confirmed against real Node), but this AST keeps `paren` as its own
/// node (semantically load-bearing elsewhere, e.g. `(-2) ** 2`), so
/// every syntactic check below has to see past it explicitly.
fn unwrapParen(node: *const zparser.Node) *const zparser.Node {
    var n = node;
    while (n.data == .paren) n = n.data.paren;
    return n;
}

/// ECMA-262 `IsAnonymousFunctionDefinition`: true only for a
/// FunctionExpression/GeneratorExpression/AsyncFunctionExpression/
/// AsyncGeneratorExpression with no BindingIdentifier, or an
/// ArrowFunction/AsyncArrowFunction (always anonymous by grammar) --
/// NOT "any expression that happens to evaluate to a function" (e.g.
/// `let x = make()` never triggers this, even if `make()` returns an
/// anonymous arrow). Generator/async-ness is an orthogonal flag on the
/// same `FunctionNode`, so no separate check is needed for those.
fn isAnonFnNode(node: *const zparser.Node) bool {
    const n = unwrapParen(node);
    if (n.data != .function_like) return false;
    const fnode = zfunctions.asFunctionNode(n.data.function_like);
    return switch (fnode.kind) {
        .arrow => true,
        .function_expr => |e| e.name == null,
        .function_decl, .method => false,
    };
}

/// Same idea as `isAnonFnNode`, for `ClassExpression` with no
/// `BindingIdentifier`.
pub fn isAnonClassNode(node: *const zparser.Node) bool {
    const n = unwrapParen(node);
    if (n.data != .class_like) return false;
    return zfunctions.asClassNode(n.data.class_like).name == null;
}

/// ECMA-262 NamedEvaluation: if `init_node` is syntactically one of the
/// anonymous-function-definition productions above, and the value it
/// evaluated to is a nameless `.function`, gives it `name` -- the
/// SetFunctionName step every named binding/assignment/property-value/
/// default/class-field context has to run. `name` is always dupe'd
/// rather than trusted to outlive the call (some callers -- e.g. a
/// computed object-literal property key -- free their copy before this
/// returns) -- onto `arena_state`, NOT `gc_allocator`: `Callable.name`
/// is never freed by `Callable.deinit()` (every existing name is an
/// AST-borrowed slice, permanent for the parse tree's lifetime), so a
/// `gc_allocator` dupe here would leak on every rename (confirmed: it
/// did, before this fix, showing up as a real leaked-allocation in
/// nearly every test that declares a named const/let arrow). `arena_
/// state` is the same "AST-adjacent, freed once at shutdown, never
/// individually freed" category this codebase already uses for exactly
/// this kind of permanent-but-not-GC-traced string.
pub fn setFunctionName(self: *Interpreter, value: JSValue, key_str: []const u8, prefix: ?[]const u8) anyerror!void {
    if (!value.isFunction()) return;
    const alloc = self.arena_state.allocator();
    var base: []const u8 = key_str;
    if (key_str.len >= 2 and key_str[0] == 0 and key_str[1] == 'S') {
        if (self.symbol_keys.get(key_str)) |sym| {
            if (sym.asSymbol().value.description) |desc| {
                base = try std.fmt.allocPrint(alloc, "[{s}]", .{desc});
            } else {
                base = "";
            }
        } else {
            base = "";
        }
    } else if (key_str.len > 0 and key_str[0] == 0) {
        base = fieldDisplayName(key_str);
    }
    if (prefix) |p| {
        value.asFunction().value.name = try std.fmt.allocPrint(alloc, "{s} {s}", .{ p, base });
    } else {
        value.asFunction().value.name = try alloc.dupe(u8, base);
    }
}

pub fn maybeNameAnonymousValue(self: *Interpreter, init_node: *const zparser.Node, value: JSValue, name: []const u8) anyerror!void {
    if (!isAnonFnNode(init_node) and !isAnonClassNode(init_node)) return;
    if (!value.isFunction() or value.asFunction().value.name.len != 0) return;
    if (value.asFunction().value.statics) |bag| {
        if (bag.asObject().value.hasOwnProperty("name")) return;
    }
    try setFunctionName(self, value, name, null);
}

/// Recovers a class-field key's readable source name for NamedEvaluation:
/// a private key is encoded as `\x00P<hex>|#name` (see `encodePrivateKey`
/// -- the source lexeme already includes its own `#`, so the part after
/// the last `|` matches real spec's "#name" PrivateName display exactly).
/// A plain (public) key is used as-is.
fn fieldDisplayName(key: []const u8) []const u8 {
    if (key.len == 0 or key[0] != 0) return key;
    if (std.mem.lastIndexOfScalar(u8, key, '|')) |i| return key[i + 1 ..];
    return key;
}

/// A deliberately conservative lexical scan. Returning true for syntax we do
/// not traverse preserves the old eager behavior; only a proven absence of an
/// `arguments` identifier skips allocation. Nested ordinary functions own
/// their arguments, while nested arrows inherit the enclosing binding.
fn functionNeedsArguments(self: *Interpreter, fnode: *zfunctions.FunctionNode) bool {
    if (fnode.kind == .arrow) return false;
    const key = @intFromPtr(fnode);
    if (self.function_needs_arguments.get(key)) |cached| return cached;
    const needs = functionBodyUsesArguments(fnode);
    self.function_needs_arguments.put(self.gc_allocator, key, needs) catch return true;
    return needs;
}

fn functionBodyUsesArguments(fnode: *const zfunctions.FunctionNode) bool {
    for (fnode.params.items) |param| {
        if (bindingPatternBindsName(param.pattern, "arguments")) return false;
    }
    if (fnode.params.rest) |rest| {
        if (bindingPatternBindsName(rest, "arguments")) return false;
    }
    for (fnode.params.items) |param| {
        if (bindingPatternUsesArguments(param.pattern)) return true;
        if (param.default) |default_value| if (nodeUsesArguments(default_value)) return true;
    }
    if (fnode.params.rest) |rest| if (bindingPatternUsesArguments(rest)) return true;
    return switch (fnode.body) {
        .block => |body| statementUsesArguments(body),
        .expression => |body| nodeUsesArguments(body),
    };
}

fn bindingPatternBindsName(pattern: *const zstatements.BindingPattern, target: []const u8) bool {
    return switch (pattern.*) {
        .identifier => |id| std.mem.eql(u8, id.name, target),
        .array => |array| blk: {
            for (array.elements) |element| if (element) |item| {
                if (bindingPatternBindsName(item.pattern, target)) break :blk true;
            };
            if (array.rest) |rest| if (bindingPatternBindsName(rest, target)) break :blk true;
            break :blk false;
        },
        .object => |object| blk: {
            for (object.properties) |property| {
                if (bindingPatternBindsName(property.value, target)) break :blk true;
            }
            if (object.rest) |rest| if (std.mem.eql(u8, rest.name, target)) break :blk true;
            break :blk false;
        },
    };
}

fn markParamPatternTDZ(env: *Environment, allocator: Allocator, pattern: *const zstatements.BindingPattern) !void {
    switch (pattern.*) {
        .identifier => |id| if (!env.containsBinding(id.name)) try env.markTDZ(allocator, id.name),
        .array => |array| {
            for (array.elements) |element| if (element) |item| {
                try markParamPatternTDZ(env, allocator, item.pattern);
            };
            if (array.rest) |rest| try markParamPatternTDZ(env, allocator, rest);
        },
        .object => |object| {
            for (object.properties) |property| {
                try markParamPatternTDZ(env, allocator, property.value);
            }
            if (object.rest) |rest| if (!env.containsBinding(rest.name)) try env.markTDZ(allocator, rest.name);
        },
    }
}

fn bindingPatternUsesArguments(pattern: *const zstatements.BindingPattern) bool {
    return switch (pattern.*) {
        .identifier => false,
        .array => |array| blk: {
            for (array.elements) |element| if (element) |item| {
                if (bindingPatternUsesArguments(item.pattern)) break :blk true;
                if (item.default) |default_value| if (nodeUsesArguments(default_value)) break :blk true;
            };
            if (array.rest) |rest| if (bindingPatternUsesArguments(rest)) break :blk true;
            break :blk false;
        },
        .object => |object| blk: {
            for (object.properties) |property| {
                if (property.computed_key) |ck| if (nodeUsesArguments(ck)) break :blk true;
                if (bindingPatternUsesArguments(property.value)) break :blk true;
                if (property.default) |default_value| if (nodeUsesArguments(default_value)) break :blk true;
            }
            break :blk false;
        },
    };
}

fn nodeUsesArguments(node: *const zparser.Node) bool {
    return switch (node.data) {
        .identifier => |name| std.mem.eql(u8, name, "arguments"),
        .template_literal => |template| blk: {
            for (template.expressions) |expression| if (nodeUsesArguments(expression)) break :blk true;
            break :blk false;
        },
        .tagged_template => |template| blk: {
            if (nodeUsesArguments(template.tag)) break :blk true;
            for (template.expressions) |expression| if (nodeUsesArguments(expression)) break :blk true;
            break :blk false;
        },
        .array_literal => |items| blk: {
            for (items) |item| if (item) |expression| if (nodeUsesArguments(expression)) break :blk true;
            break :blk false;
        },
        .object_literal => |items| blk: {
            for (items) |item| switch (item) {
                .spread => |expression| if (nodeUsesArguments(expression)) break :blk true,
                .property => |property| {
                    if (property.computed and nodeUsesArguments(property.key)) break :blk true;
                    if (nodeUsesArguments(property.value)) break :blk true;
                },
            };
            break :blk false;
        },
        .spread, .paren, .await_expr => |operand| nodeUsesArguments(operand),
        .unary => |unary| nodeUsesArguments(unary.operand),
        .binary => |binary| nodeUsesArguments(binary.left) or nodeUsesArguments(binary.right),
        .logical => |logical| nodeUsesArguments(logical.left) or nodeUsesArguments(logical.right),
        .assignment => |assignment| nodeUsesArguments(assignment.target) or nodeUsesArguments(assignment.value),
        .conditional => |conditional| nodeUsesArguments(conditional.test_expr) or nodeUsesArguments(conditional.consequent) or nodeUsesArguments(conditional.alternate),
        .sequence => |items| blk: {
            for (items) |item| if (nodeUsesArguments(item)) break :blk true;
            break :blk false;
        },
        .call => |call| blk: {
            if (nodeUsesArguments(call.callee)) break :blk true;
            for (call.args) |argument| if (nodeUsesArguments(argument)) break :blk true;
            break :blk false;
        },
        .new_expr => |new_expr| blk: {
            if (nodeUsesArguments(new_expr.callee)) break :blk true;
            if (new_expr.args) |args| for (args) |argument| if (nodeUsesArguments(argument)) break :blk true;
            break :blk false;
        },
        .member => |member| nodeUsesArguments(member.object) or (member.computed and nodeUsesArguments(member.property)),
        .function_like => |function_ptr| blk: {
            const nested = zfunctions.asFunctionNode(function_ptr);
            break :blk nested.kind == .arrow and functionBodyUsesArguments(nested);
        },
        // A class can evaluate an outer lexical `arguments` in heritage,
        // computed names, or field initializers. Keep the eager path until
        // that AST has a dedicated scanner.
        .class_like => true,
        .yield_expr => |yield_expr| if (yield_expr.argument) |argument| nodeUsesArguments(argument) else false,
        .import_call => |ic| nodeUsesArguments(ic.specifier) or (ic.options != null and nodeUsesArguments(ic.options.?)),
        .number_literal, .bigint_literal, .string_literal, .boolean_literal, .null_literal, .regex_literal, .this_expr, .super_expr, .new_target, .import_meta => false,
    };
}

fn statementUsesArguments(statement: *const zstatements.Statement) bool {
    return switch (statement.data) {
        .empty, .continue_stmt, .break_stmt, .debugger, .import_decl, .function_declaration => false,
        .expr_stmt, .throw_stmt => |expression| nodeUsesArguments(expression),
        .block => |statements| blk: {
            for (statements) |child| if (statementUsesArguments(child)) break :blk true;
            break :blk false;
        },
        .variable => |variable| blk: {
            for (variable.declarators) |declarator| {
                if (bindingPatternUsesArguments(declarator.pattern)) break :blk true;
                if (declarator.init) |init| if (nodeUsesArguments(init)) break :blk true;
            }
            break :blk false;
        },
        .if_stmt => |if_stmt| nodeUsesArguments(if_stmt.test_expr) or statementUsesArguments(if_stmt.consequent) or (if_stmt.alternate != null and statementUsesArguments(if_stmt.alternate.?)),
        .while_stmt => |loop| nodeUsesArguments(loop.test_expr) or statementUsesArguments(loop.body),
        .do_while => |loop| statementUsesArguments(loop.body) or nodeUsesArguments(loop.test_expr),
        .for_stmt, .try_stmt, .switch_stmt, .labelled, .with_stmt, .class_declaration, .export_decl => true,
        .return_stmt => |value| if (value) |expression| nodeUsesArguments(expression) else false,
    };
}

fn functionMayEscape(fnode: *const zfunctions.FunctionNode) bool {
    if (fnode.is_generator or fnode.is_async) return true;
    if (fnode.params.rest != null) return true;
    for (fnode.params.items) |param| {
        if (param.default != null) return true;
        if (param.pattern.* != .identifier) return true;
    }
    return switch (fnode.body) {
        .block => |body| statementMayEscape(body),
        .expression => |body| nodeMayEscape(body),
    };
}

fn nodeMayEscape(node: *const zparser.Node) bool {
    return switch (node.data) {
        .function_like, .class_like, .yield_expr, .await_expr => true,
        .identifier => |name| std.mem.eql(u8, name, "eval") or std.mem.eql(u8, name, "arguments"),
        .unary => |u| nodeMayEscape(u.operand),
        .binary => |b| nodeMayEscape(b.left) or nodeMayEscape(b.right),
        .logical => |l| nodeMayEscape(l.left) or nodeMayEscape(l.right),
        .assignment => |a| nodeMayEscape(a.target) or nodeMayEscape(a.value),
        .conditional => |c| nodeMayEscape(c.test_expr) or nodeMayEscape(c.consequent) or nodeMayEscape(c.alternate),
        .paren, .spread => |op| nodeMayEscape(op),
        .call => |c| blk: {
            if (nodeMayEscape(c.callee)) break :blk true;
            for (c.args) |arg| if (nodeMayEscape(arg)) break :blk true;
            break :blk false;
        },
        .member => |m| nodeMayEscape(m.object) or (m.computed and nodeMayEscape(m.property)),
        else => false,
    };
}

fn statementMayEscape(stmt: *const zstatements.Statement) bool {
    return switch (stmt.data) {
        .function_declaration, .class_declaration => true,
        .expr_stmt, .throw_stmt => |e| nodeMayEscape(e),
        .return_stmt => |v| if (v) |e| nodeMayEscape(e) else false,
        .block => |stmts| blk: {
            for (stmts) |s| if (statementMayEscape(s)) break :blk true;
            break :blk false;
        },
        .if_stmt => |s| nodeMayEscape(s.test_expr) or statementMayEscape(s.consequent) or (s.alternate != null and statementMayEscape(s.alternate.?)),
        .while_stmt => |s| nodeMayEscape(s.test_expr) or statementMayEscape(s.body),
        .do_while => |s| statementMayEscape(s.body) or nodeMayEscape(s.test_expr),
        else => true,
    };
}

pub fn makeClosure(self: *Interpreter, env: *Environment, fnode: *zfunctions.FunctionNode) anyerror!JSValue {
    const arena = self.gc_allocator;
    // A named function expression's own name is visible inside its own
    // body (for self-recursion) even though it isn't bound in the
    // enclosing scope -- bind it in a thin wrapper env between `env`
    // and the closure's actual defining environment.
    const self_name: ?[]const u8 = switch (fnode.kind) {
        .function_expr => |e| e.name,
        else => null,
    };
    const closure_env = if (self_name != null) try self.gcChildEnv(env) else env;
    closure_env.escaping = true;
    try self.gcTrackEnvironment(closure_env);

    const body_strict = fnode.body == .block and @import("interpreter_runtime.zig").hasUseStrict(fnode.body.block.data.block);
    const ctx = try arena.create(ClosureCtx);
    ctx.* = .{
        .interp = self,
        .function_node = fnode,
        .closure_env = closure_env,
        .source_full = self.current_source,
        .is_strict = self.strict_mode or body_strict,
    };
    try self.gcTrackClosureCtx(ctx);
    const name: []const u8 = switch (fnode.kind) {
        .function_decl => |d| d.name,
        .function_expr => |e| e.name orelse "",
        .method => |m| m.name,
        .arrow => "",
    };
    const fn_value = try self.gcNewFunction(.{
        .ctx = ctx,
        .name = name,
        .arity = expectedArgumentCount(fnode.params),
        .call = closureCall,
        // Arrows and object-literal methods are not constructors
        // (spec); natives keep the default false via their own
        // newFunction call sites.
        .constructable = switch (fnode.kind) {
            .arrow, .method => false,
            .function_decl, .function_expr => !fnode.is_generator and !fnode.is_async,
        },
    });
    if (fnode.is_generator) {
        _ = try self.functionPrototype(fn_value);
    }
    ctx.fn_box = fn_value.asFunction();
    if (self_name) |n| {
        try closure_env.define(arena, n, fn_value.retain());
        // immutable-bindings.md: a named function expression's own
        // self-reference is a CreateImmutableBinding (ECMA-262
        // InstantiateOrdinaryFunctionExpression) -- `(function g(){
        // g = 1; })()` is a real TypeError, confirmed against Node.
        try closure_env.markConst(arena, n);
    }
    return fn_value;
}

/// A class-body method closure: an ordinary makeClosure whose
/// ClosureCtx additionally carries the parent prototype (so `super.m()`
/// resolves inside the body) and the declaring class's private identity
/// (so `this.#x` resolves). Safe cast: makeClosure always installs a
/// ClosureCtx as the ctx of the closures it creates.
pub fn makeMethodClosure(self: *Interpreter, env: *Environment, fnode: *zfunctions.FunctionNode, super_proto: ?JSValue, private_ctx: ?*anyopaque, home_object: ?JSValue) anyerror!JSValue {
    const v = try self.makeClosure(env, fnode);
    const cc: *ClosureCtx = @ptrCast(@alignCast(v.asFunction().value.ctx));
    // Etapa 2 de uniform-ownership-contract.md: ClosureCtx lives as
    // long as the function value itself, same "no dedicated release"
    // shape as Environment's this_value/super_proto -- needs its own
    // retained copy now that a discarded value can actually be freed.
    if (super_proto) |sp| cc.super_proto = sp.retain();
    if (home_object) |ho| cc.home_object = ho.retain();
    cc.private_ctx = private_ctx;
    cc.is_strict = true;
    return v;
}

/// An object-literal method/getter/setter closure: an ordinary
/// makeClosure whose ClosureCtx additionally carries the object literal
/// itself as [[HomeObject]] (see Environment.home_object's doc comment
/// for why this is a distinct mechanism from makeMethodClosure's
/// super_proto -- dynamic prototype lookup vs. a class's fixed
/// snapshot). `home` must be the `.object` JSValue being built by the
/// enclosing object-literal evaluation.
pub fn makeObjectMethodClosure(self: *Interpreter, env: *Environment, fnode: *zfunctions.FunctionNode, home: JSValue) anyerror!JSValue {
    const v = try self.makeClosure(env, fnode);
    const cc: *ClosureCtx = @ptrCast(@alignCast(v.asFunction().value.ctx));
    cc.home_object = home.retain();
    return v;
}

// ===== Private (`#name`) member machinery =====
//
// ECMA-262's PrivateEnvironment/PrivateName pair, collapsed onto the
// existing property model: each class's ClassCtx pointer IS its private
// identity, and `#name` members are stored as ordinary properties under
// the reserved key `\x00P{ctx}|{name}` -- the `\x00` prefix is already
// invisible to every enumeration path (Object.keys, for-in, JSON,
// getOwnPropertyNames all skip it), so privates are non-reflective for
// free. The BRAND CHECK falls out of key mismatch: another class's
// `#name` encodes to a different key, and a miss is the spec TypeError.

/// Encodes a private member's storage key for a given class identity.
pub fn encodePrivateKey(self: *Interpreter, class_id: *anyopaque, name: []const u8) ![]const u8 {
    const bare = if (name.len > 0 and name[0] == '#') name[1..] else name;
    return std.fmt.allocPrint(self.gc_allocator, "\x00P{x}|#{s}", .{ @intFromPtr(class_id), bare });
}

pub fn normalizePrivateInProgram(allocator: Allocator, source: []const u8, stmts: []const *zstatements.Statement) anyerror!void {
    const strict = @import("interpreter_runtime.zig").hasUseStrict(stmts);
    return normalizePrivateInProgramMode(allocator, source, stmts, strict);
}

fn isStrictReservedWord(name: []const u8) bool {
    return std.mem.eql(u8, name, "implements") or
        std.mem.eql(u8, name, "interface") or
        std.mem.eql(u8, name, "let") or
        std.mem.eql(u8, name, "package") or
        std.mem.eql(u8, name, "private") or
        std.mem.eql(u8, name, "protected") or
        std.mem.eql(u8, name, "public") or
        std.mem.eql(u8, name, "static") or
        std.mem.eql(u8, name, "yield");
}

pub fn normalizePrivateInProgramMode(allocator: Allocator, source: []const u8, stmts: []const *zstatements.Statement, strict: bool) anyerror!void {
    for (stmts) |stmt| try normalizePrivateInStatementMode(allocator, source, stmt, strict);
}

fn normalizePrivateInPattern(allocator: Allocator, source: []const u8, pattern: *const zstatements.BindingPattern, strict: bool) anyerror!void {
    switch (pattern.*) {
        .identifier => |id| {
            if (strict and (isStrictReservedWord(id.name) or std.mem.eql(u8, id.name, "eval") or std.mem.eql(u8, id.name, "arguments"))) {
                return error.InvalidStrictAssignment;
            }
        },
        .array => |arr| {
            for (arr.elements) |maybe_el| if (maybe_el) |el| {
                try normalizePrivateInPattern(allocator, source, el.pattern, strict);
                if (el.default) |d| try normalizePrivateInNodeMode(allocator, source, d, strict);
            };
            if (arr.rest) |r| try normalizePrivateInPattern(allocator, source, r, strict);
        },
        .object => |obj| {
            for (obj.properties) |p| {
                if (p.computed_key) |ck| try normalizePrivateInNodeMode(allocator, source, ck, strict);
                try normalizePrivateInPattern(allocator, source, p.value, strict);
                if (p.default) |d| try normalizePrivateInNodeMode(allocator, source, d, strict);
            }
            if (obj.rest) |r| {
                if (strict and (isStrictReservedWord(r.name) or std.mem.eql(u8, r.name, "eval") or std.mem.eql(u8, r.name, "arguments"))) {
                    return error.InvalidStrictAssignment;
                }
            }
        },
    }
}

fn normalizePrivateInFunction(allocator: Allocator, source: []const u8, fnode: *zfunctions.FunctionNode, outer_strict: bool) anyerror!void {
    const body_strict = fnode.body == .block and @import("interpreter_runtime.zig").hasUseStrict(fnode.body.block.data.block);
    const strict = outer_strict or body_strict;
    if (strict) {
        const fn_name: ?[]const u8 = switch (fnode.kind) {
            .function_decl => |d| d.name,
            .function_expr => |e| e.name,
            else => null,
        };
        if (fn_name) |n| {
            if (isStrictReservedWord(n) or std.mem.eql(u8, n, "eval") or std.mem.eql(u8, n, "arguments")) {
                return error.InvalidStrictAssignment;
            }
        }
    }
    for (fnode.params.items) |param| {
        try normalizePrivateInPattern(allocator, source, param.pattern, strict);
        if (param.default) |d| try normalizePrivateInNodeMode(allocator, source, d, strict);
    }
    if (fnode.params.rest) |r| try normalizePrivateInPattern(allocator, source, r, strict);
    switch (fnode.body) {
        .block => |b| try normalizePrivateInStatementMode(allocator, source, b, strict),
        .expression => |e| try normalizePrivateInNodeMode(allocator, source, e, strict),
    }
}

fn normalizePrivateInClass(allocator: Allocator, source: []const u8, cnode: *zfunctions.ClassNode) anyerror!void {
    for (cnode.decorators) |dec| try normalizePrivateInNodeMode(allocator, source, dec, true);
    if (cnode.superclass) |sc| try normalizePrivateInNodeMode(allocator, source, sc, true);
    for (cnode.elements) |el| {
        for (el.decorators) |dec| try normalizePrivateInNodeMode(allocator, source, dec, true);
        switch (el.key) {
            .private => |n| {
                if ((n.len == 0 or n[0] != '#') and el.function != null) {
                    const fn_node = el.function.?;
                    if (fn_node.kind == .method) {
                        fn_node.kind = .{ .method = .{ .name = try std.fmt.allocPrint(allocator, "#{s}", .{n}) } };
                    }
                }
            },
            .computed => |expr| try normalizePrivateInNodeMode(allocator, source, expr, true),
            .ident => {},
        }
        if (el.function) |fn_node| try normalizePrivateInFunction(allocator, source, fn_node, true);
        if (el.value) |vexpr| try normalizePrivateInNodeMode(allocator, source, vexpr, true);
    }
}

fn normalizePrivateInStatementMode(allocator: Allocator, source: []const u8, stmt: *const zstatements.Statement, strict: bool) anyerror!void {
    switch (stmt.data) {
        .continue_stmt, .break_stmt => |label_opt| {
            if (strict) {
                if (label_opt) |lbl| {
                    if (isStrictReservedWord(lbl)) return error.InvalidStrictAssignment;
                }
            }
        },
        .empty, .debugger, .import_decl => {},
        .expr_stmt, .throw_stmt => |e| try normalizePrivateInNodeMode(allocator, source, e, strict),
        .return_stmt => |maybe_e| if (maybe_e) |e| try normalizePrivateInNodeMode(allocator, source, e, strict),
        .block => |stmts| try normalizePrivateInProgramMode(allocator, source, stmts, strict),
        .variable => |v| for (v.declarators) |decl| {
            try normalizePrivateInPattern(allocator, source, decl.pattern, strict);
            if (decl.init) |init| try normalizePrivateInNodeMode(allocator, source, init, strict);
        },
        .if_stmt => |s| {
            try normalizePrivateInNodeMode(allocator, source, s.test_expr, strict);
            try normalizePrivateInStatementMode(allocator, source, s.consequent, strict);
            if (s.alternate) |alt| try normalizePrivateInStatementMode(allocator, source, alt, strict);
        },
        .while_stmt => |s| {
            try normalizePrivateInNodeMode(allocator, source, s.test_expr, strict);
            try normalizePrivateInStatementMode(allocator, source, s.body, strict);
        },
        .do_while => |s| {
            try normalizePrivateInStatementMode(allocator, source, s.body, strict);
            try normalizePrivateInNodeMode(allocator, source, s.test_expr, strict);
        },
        .for_stmt => |s| {
            switch (s.head) {
                .c_style => |h| {
                    if (h.init) |ic| switch (ic) {
                        .decl => |d| for (d.declarators) |decl| {
                            try normalizePrivateInPattern(allocator, source, decl.pattern, strict);
                            if (decl.init) |init| try normalizePrivateInNodeMode(allocator, source, init, strict);
                        },
                        .expr => |e| try normalizePrivateInNodeMode(allocator, source, e, strict),
                    };
                    if (h.test_expr) |te| try normalizePrivateInNodeMode(allocator, source, te, strict);
                    if (h.update) |up| try normalizePrivateInNodeMode(allocator, source, up, strict);
                },
                .for_in => |h| {
                    switch (h.binding) {
                        .declared => |d| try normalizePrivateInPattern(allocator, source, d.pattern, strict),
                        .existing => |bn| if (strict and (isStrictReservedWord(bn.name) or std.mem.eql(u8, bn.name, "eval") or std.mem.eql(u8, bn.name, "arguments"))) return error.InvalidStrictAssignment,
                        .existing_pattern => |e| try normalizePrivateInNodeMode(allocator, source, e, strict),
                    }
                    try normalizePrivateInNodeMode(allocator, source, h.object, strict);
                },
                .for_of => |h| {
                    switch (h.binding) {
                        .declared => |d| try normalizePrivateInPattern(allocator, source, d.pattern, strict),
                        .existing => |bn| if (strict and (isStrictReservedWord(bn.name) or std.mem.eql(u8, bn.name, "eval") or std.mem.eql(u8, bn.name, "arguments"))) return error.InvalidStrictAssignment,
                        .existing_pattern => |e| try normalizePrivateInNodeMode(allocator, source, e, strict),
                    }
                    try normalizePrivateInNodeMode(allocator, source, h.iterable, strict);
                },
            }
            try normalizePrivateInStatementMode(allocator, source, s.body, strict);
        },
        .labelled => |s| {
            if (strict and isStrictReservedWord(s.label)) return error.InvalidStrictAssignment;
            try normalizePrivateInStatementMode(allocator, source, s.body, strict);
        },
        .try_stmt => |s| {
            try normalizePrivateInStatementMode(allocator, source, s.block, strict);
            if (s.handler) |h| {
                if (h.param) |p| try normalizePrivateInPattern(allocator, source, p, strict);
                try normalizePrivateInStatementMode(allocator, source, h.body, strict);
            }
            if (s.finalizer) |fin| try normalizePrivateInStatementMode(allocator, source, fin, strict);
        },
        .switch_stmt => |s| {
            try normalizePrivateInNodeMode(allocator, source, s.discriminant, strict);
            for (s.cases) |c| {
                if (c.test_expr) |te| try normalizePrivateInNodeMode(allocator, source, te, strict);
                try normalizePrivateInProgramMode(allocator, source, c.consequent, strict);
            }
        },
        .with_stmt => |s| {
            if (strict) return error.InvalidStrictAssignment;
            try normalizePrivateInNodeMode(allocator, source, s.object, strict);
            try normalizePrivateInStatementMode(allocator, source, s.body, strict);
        },
        .function_declaration => |ptr| try normalizePrivateInFunction(allocator, source, zfunctions.asFunctionNode(ptr), strict),
        .class_declaration => |ptr| try normalizePrivateInClass(allocator, source, zfunctions.asClassNode(ptr)),
        .export_decl => |e| switch (e) {
            .declaration => |inner| try normalizePrivateInStatementMode(allocator, source, inner, strict),
            .default => |expr| try normalizePrivateInNodeMode(allocator, source, expr, strict),
            .named, .all => {},
        },
    }
}

pub fn validatePrivateIdentifiersInFunction(allocator: Allocator, fnode: *const zfunctions.FunctionNode) anyerror!bool {
    var declared: std.StringHashMapUnmanaged(void) = .empty;
    defer declared.deinit(allocator);
    for (fnode.params.items) |param| {
        if (!try validatePrivateInPattern(allocator, param.pattern, &declared)) return false;
        if (param.default) |d| if (!try validatePrivateInNode(allocator, d, &declared)) return false;
    }
    if (fnode.params.rest) |r| if (!try validatePrivateInPattern(allocator, r, &declared)) return false;
    return switch (fnode.body) {
        .block => |b| validatePrivateInStatement(allocator, b, &declared),
        .expression => |e| validatePrivateInNode(allocator, e, &declared),
    };
}

fn validatePrivateInPattern(allocator: Allocator, pattern: *const zstatements.BindingPattern, declared: *const std.StringHashMapUnmanaged(void)) anyerror!bool {
    switch (pattern.*) {
        .identifier => return true,
        .array => |arr| {
            for (arr.elements) |maybe_el| if (maybe_el) |el| {
                if (!try validatePrivateInPattern(allocator, el.pattern, declared)) return false;
                if (el.default) |d| if (!try validatePrivateInNode(allocator, d, declared)) return false;
            };
            if (arr.rest) |r| if (!try validatePrivateInPattern(allocator, r, declared)) return false;
            return true;
        },
        .object => |obj| {
            for (obj.properties) |p| {
                if (p.computed_key) |ck| if (!try validatePrivateInNode(allocator, ck, declared)) return false;
                if (!try validatePrivateInPattern(allocator, p.value, declared)) return false;
                if (p.default) |d| if (!try validatePrivateInNode(allocator, d, declared)) return false;
            }
            return true;
        },
    }
}

fn validatePrivateInClass(allocator: Allocator, cnode: *const zfunctions.ClassNode, outer_declared: *const std.StringHashMapUnmanaged(void)) anyerror!bool {
    for (cnode.decorators) |dec| if (!try validatePrivateInNode(allocator, dec, outer_declared)) return false;
    if (cnode.superclass) |sc| if (!try validatePrivateInNode(allocator, sc, outer_declared)) return false;
    var inner_declared = try outer_declared.clone(allocator);
    defer inner_declared.deinit(allocator);
    for (cnode.elements) |el| {
        if (el.key == .private) {
            const raw = el.key.private;
            const with_hash = if (raw.len > 0 and raw[0] == '#') raw else try std.fmt.allocPrint(allocator, "#{s}", .{raw});
            try inner_declared.put(allocator, with_hash, {});
        }
    }
    for (cnode.elements) |el| {
        for (el.decorators) |dec| if (!try validatePrivateInNode(allocator, dec, &inner_declared)) return false;
        if (el.key == .computed) {
            if (!try validatePrivateInNode(allocator, el.key.computed, &inner_declared)) return false;
        }
        if (el.function) |fn_node| {
            for (fn_node.params.items) |param| {
                if (!try validatePrivateInPattern(allocator, param.pattern, &inner_declared)) return false;
                if (param.default) |d| if (!try validatePrivateInNode(allocator, d, &inner_declared)) return false;
            }
            if (fn_node.params.rest) |r| if (!try validatePrivateInPattern(allocator, r, &inner_declared)) return false;
            switch (fn_node.body) {
                .block => |b| if (!try validatePrivateInStatement(allocator, b, &inner_declared)) return false,
                .expression => |e| if (!try validatePrivateInNode(allocator, e, &inner_declared)) return false,
            }
        }
        if (el.value) |vexpr| if (!try validatePrivateInNode(allocator, vexpr, &inner_declared)) return false;
    }
    return true;
}

pub fn validatePrivateInStatement(allocator: Allocator, stmt: *const zstatements.Statement, declared: *const std.StringHashMapUnmanaged(void)) anyerror!bool {
    switch (stmt.data) {
        .empty, .continue_stmt, .break_stmt, .debugger, .import_decl => return true,
        .expr_stmt, .throw_stmt => |e| return validatePrivateInNode(allocator, e, declared),
        .return_stmt => |maybe_e| return if (maybe_e) |e| validatePrivateInNode(allocator, e, declared) else true,
        .block => |stmts| {
            for (stmts) |s| if (!try validatePrivateInStatement(allocator, s, declared)) return false;
            return true;
        },
        .variable => |v| {
            for (v.declarators) |decl| {
                if (!try validatePrivateInPattern(allocator, decl.pattern, declared)) return false;
                if (decl.init) |init| if (!try validatePrivateInNode(allocator, init, declared)) return false;
            }
            return true;
        },
        .if_stmt => |s| {
            if (!try validatePrivateInNode(allocator, s.test_expr, declared)) return false;
            if (!try validatePrivateInStatement(allocator, s.consequent, declared)) return false;
            if (s.alternate) |alt| if (!try validatePrivateInStatement(allocator, alt, declared)) return false;
            return true;
        },
        .while_stmt => |s| return (try validatePrivateInNode(allocator, s.test_expr, declared)) and (try validatePrivateInStatement(allocator, s.body, declared)),
        .do_while => |s| return (try validatePrivateInStatement(allocator, s.body, declared)) and (try validatePrivateInNode(allocator, s.test_expr, declared)),
        .for_stmt => |s| {
            switch (s.head) {
                .c_style => |h| {
                    if (h.init) |ic| switch (ic) {
                        .decl => |d| for (d.declarators) |decl| {
                            if (!try validatePrivateInPattern(allocator, decl.pattern, declared)) return false;
                            if (decl.init) |init| if (!try validatePrivateInNode(allocator, init, declared)) return false;
                        },
                        .expr => |e| if (!try validatePrivateInNode(allocator, e, declared)) return false,
                    };
                    if (h.test_expr) |te| if (!try validatePrivateInNode(allocator, te, declared)) return false;
                    if (h.update) |up| if (!try validatePrivateInNode(allocator, up, declared)) return false;
                },
                .for_in => |h| {
                    switch (h.binding) {
                        .declared => |d| if (!try validatePrivateInPattern(allocator, d.pattern, declared)) return false,
                        .existing => {},
                        .existing_pattern => |e| if (!try validatePrivateInNode(allocator, e, declared)) return false,
                    }
                    if (!try validatePrivateInNode(allocator, h.object, declared)) return false;
                },
                .for_of => |h| {
                    switch (h.binding) {
                        .declared => |d| if (!try validatePrivateInPattern(allocator, d.pattern, declared)) return false,
                        .existing => {},
                        .existing_pattern => |e| if (!try validatePrivateInNode(allocator, e, declared)) return false,
                    }
                    if (!try validatePrivateInNode(allocator, h.iterable, declared)) return false;
                },
            }
            return validatePrivateInStatement(allocator, s.body, declared);
        },
        .labelled => |s| return validatePrivateInStatement(allocator, s.body, declared),
        .try_stmt => |s| {
            if (!try validatePrivateInStatement(allocator, s.block, declared)) return false;
            if (s.handler) |h| {
                if (h.param) |p| if (!try validatePrivateInPattern(allocator, p, declared)) return false;
                if (!try validatePrivateInStatement(allocator, h.body, declared)) return false;
            }
            if (s.finalizer) |fin| if (!try validatePrivateInStatement(allocator, fin, declared)) return false;
            return true;
        },
        .switch_stmt => |s| {
            if (!try validatePrivateInNode(allocator, s.discriminant, declared)) return false;
            for (s.cases) |c| {
                if (c.test_expr) |te| if (!try validatePrivateInNode(allocator, te, declared)) return false;
                for (c.consequent) |cs| if (!try validatePrivateInStatement(allocator, cs, declared)) return false;
            }
            return true;
        },
        .with_stmt => |s| return (try validatePrivateInNode(allocator, s.object, declared)) and (try validatePrivateInStatement(allocator, s.body, declared)),
        .function_declaration => |ptr| {
            const fn_node = zfunctions.asFunctionNode(ptr);
            for (fn_node.params.items) |param| {
                if (!try validatePrivateInPattern(allocator, param.pattern, declared)) return false;
                if (param.default) |d| if (!try validatePrivateInNode(allocator, d, declared)) return false;
            }
            if (fn_node.params.rest) |r| if (!try validatePrivateInPattern(allocator, r, declared)) return false;
            return switch (fn_node.body) {
                .block => |b| validatePrivateInStatement(allocator, b, declared),
                .expression => |e| validatePrivateInNode(allocator, e, declared),
            };
        },
        .class_declaration => |ptr| return validatePrivateInClass(allocator, zfunctions.asClassNode(ptr), declared),
        .export_decl => |e| return switch (e) {
            .declaration => |inner| validatePrivateInStatement(allocator, inner, declared),
            .default => |expr| validatePrivateInNode(allocator, expr, declared),
            .named, .all => true,
        },
    }
}

fn validatePrivateInNode(allocator: Allocator, node: *const zparser.Node, declared: *const std.StringHashMapUnmanaged(void)) anyerror!bool {
    switch (node.data) {
        .identifier => |name| {
            if (name.len > 0 and name[0] == '#') {
                return declared.contains(name);
            }
            return true;
        },
        .template_literal => |t| {
            for (t.expressions) |e| if (!try validatePrivateInNode(allocator, e, declared)) return false;
            return true;
        },
        .tagged_template => |t| {
            if (!try validatePrivateInNode(allocator, t.tag, declared)) return false;
            for (t.expressions) |e| if (!try validatePrivateInNode(allocator, e, declared)) return false;
            return true;
        },
        .array_literal => |items| {
            for (items) |maybe_e| if (maybe_e) |e| if (!try validatePrivateInNode(allocator, e, declared)) return false;
            return true;
        },
        .object_literal => |items| {
            for (items) |item| switch (item) {
                .spread => |e| if (!try validatePrivateInNode(allocator, e, declared)) return false,
                .property => |p| {
                    if (p.computed) if (!try validatePrivateInNode(allocator, p.key, declared)) return false;
                    if (!try validatePrivateInNode(allocator, p.value, declared)) return false;
                },
            };
            return true;
        },
        .spread, .paren, .await_expr => |op| return validatePrivateInNode(allocator, op, declared),
        .unary => |u| return validatePrivateInNode(allocator, u.operand, declared),
        .binary => |b| return (try validatePrivateInNode(allocator, b.left, declared)) and (try validatePrivateInNode(allocator, b.right, declared)),
        .logical => |l| return (try validatePrivateInNode(allocator, l.left, declared)) and (try validatePrivateInNode(allocator, l.right, declared)),
        .assignment => |a| return (try validatePrivateInNode(allocator, a.target, declared)) and (try validatePrivateInNode(allocator, a.value, declared)),
        .conditional => |c| return (try validatePrivateInNode(allocator, c.test_expr, declared)) and (try validatePrivateInNode(allocator, c.consequent, declared)) and (try validatePrivateInNode(allocator, c.alternate, declared)),
        .sequence => |items| {
            for (items) |e| if (!try validatePrivateInNode(allocator, e, declared)) return false;
            return true;
        },
        .call => |c| {
            if (!try validatePrivateInNode(allocator, c.callee, declared)) return false;
            for (c.args) |a| if (!try validatePrivateInNode(allocator, a, declared)) return false;
            return true;
        },
        .new_expr => |n| {
            if (!try validatePrivateInNode(allocator, n.callee, declared)) return false;
            if (n.args) |args| for (args) |a| if (!try validatePrivateInNode(allocator, a, declared)) return false;
            return true;
        },
        .member => |m| {
            if (!try validatePrivateInNode(allocator, m.object, declared)) return false;
            return validatePrivateInNode(allocator, m.property, declared);
        },
        .function_like => |ptr| {
            const fn_node = zfunctions.asFunctionNode(ptr);
            for (fn_node.params.items) |param| {
                if (!try validatePrivateInPattern(allocator, param.pattern, declared)) return false;
                if (param.default) |d| if (!try validatePrivateInNode(allocator, d, declared)) return false;
            }
            if (fn_node.params.rest) |r| if (!try validatePrivateInPattern(allocator, r, declared)) return false;
            return switch (fn_node.body) {
                .block => |b| validatePrivateInStatement(allocator, b, declared),
                .expression => |e| validatePrivateInNode(allocator, e, declared),
            };
        },
        .class_like => |ptr| return validatePrivateInClass(allocator, zfunctions.asClassNode(ptr), declared),
        .yield_expr => |y| return if (y.argument) |a| validatePrivateInNode(allocator, a, declared) else true,
        .import_call => |ic| return (try validatePrivateInNode(allocator, ic.specifier, declared)) and (if (ic.options) |o| try validatePrivateInNode(allocator, o, declared) else true),
        .number_literal, .bigint_literal, .string_literal, .boolean_literal, .null_literal, .regex_literal, .this_expr, .super_expr, .new_target, .import_meta => return true,
    }
}

pub fn normalizePrivateInNode(allocator: Allocator, source: []const u8, node: *zparser.Node) anyerror!void {
    return normalizePrivateInNodeMode(allocator, source, node, false);
}

pub fn normalizePrivateInNodeMode(allocator: Allocator, source: []const u8, node: *zparser.Node, strict: bool) anyerror!void {
    switch (node.data) {
        .identifier => |*name| {
            if (node.start < source.len and source[node.start] == '#' and (name.len == 0 or name.*[0] != '#')) {
                name.* = try std.fmt.allocPrint(allocator, "#{s}", .{name.*});
            } else if (strict and isStrictReservedWord(name.*)) {
                return error.InvalidStrictAssignment;
            }
        },
        .template_literal => |t| for (t.expressions) |e| try normalizePrivateInNodeMode(allocator, source, e, strict),
        .tagged_template => |t| {
            try normalizePrivateInNodeMode(allocator, source, t.tag, strict);
            for (t.expressions) |e| try normalizePrivateInNodeMode(allocator, source, e, strict);
        },
        .array_literal => |items| for (items) |maybe_e| if (maybe_e) |e| try normalizePrivateInNodeMode(allocator, source, e, strict),
        .object_literal => |items| for (items) |item| switch (item) {
            .spread => |e| try normalizePrivateInNodeMode(allocator, source, e, strict),
            .property => |p| {
                if (p.computed) try normalizePrivateInNodeMode(allocator, source, p.key, strict);
                try normalizePrivateInNodeMode(allocator, source, p.value, strict);
            },
        },
        .spread, .paren, .await_expr => |op| try normalizePrivateInNodeMode(allocator, source, op, strict),
        .unary => |u| {
            if (strict and (u.op == .pre_inc or u.op == .pre_dec or u.op == .post_inc or u.op == .post_dec)) {
                var t = u.operand;
                while (t.data == .paren) t = t.data.paren;
                if (t.data == .identifier and (std.mem.eql(u8, t.data.identifier, "arguments") or std.mem.eql(u8, t.data.identifier, "eval"))) {
                    return error.InvalidStrictAssignment;
                }
            }
            try normalizePrivateInNodeMode(allocator, source, u.operand, strict);
        },
        .binary => |b| {
            try normalizePrivateInNodeMode(allocator, source, b.left, strict);
            try normalizePrivateInNodeMode(allocator, source, b.right, strict);
        },
        .logical => |l| {
            try normalizePrivateInNodeMode(allocator, source, l.left, strict);
            try normalizePrivateInNodeMode(allocator, source, l.right, strict);
        },
        .assignment => |a| {
            if (strict) {
                var t = a.target;
                while (t.data == .paren) t = t.data.paren;
                if (t.data == .identifier and (std.mem.eql(u8, t.data.identifier, "arguments") or std.mem.eql(u8, t.data.identifier, "eval"))) {
                    return error.InvalidStrictAssignment;
                }
            }
            try normalizePrivateInNodeMode(allocator, source, a.target, strict);
            try normalizePrivateInNodeMode(allocator, source, a.value, strict);
        },
        .conditional => |c| {
            try normalizePrivateInNodeMode(allocator, source, c.test_expr, strict);
            try normalizePrivateInNodeMode(allocator, source, c.consequent, strict);
            try normalizePrivateInNodeMode(allocator, source, c.alternate, strict);
        },
        .sequence => |items| for (items) |e| try normalizePrivateInNodeMode(allocator, source, e, strict),
        .call => |c| {
            try normalizePrivateInNodeMode(allocator, source, c.callee, strict);
            for (c.args) |a| try normalizePrivateInNodeMode(allocator, source, a, strict);
        },
        .new_expr => |n| {
            try normalizePrivateInNodeMode(allocator, source, n.callee, strict);
            if (n.args) |args| for (args) |a| try normalizePrivateInNodeMode(allocator, source, a, strict);
        },
        .member => |m| {
            try normalizePrivateInNodeMode(allocator, source, m.object, strict);
            if (m.computed) {
                try normalizePrivateInNodeMode(allocator, source, m.property, strict);
            } else {
                try normalizePrivateInNodeMode(allocator, source, m.property, false);
            }
        },
        .function_like => |ptr| try normalizePrivateInFunction(allocator, source, zfunctions.asFunctionNode(ptr), strict),
        .class_like => |ptr| try normalizePrivateInClass(allocator, source, zfunctions.asClassNode(ptr)),
        .yield_expr => |y| if (y.argument) |a| try normalizePrivateInNodeMode(allocator, source, a, strict),
        .import_call => |ic| {
            try normalizePrivateInNodeMode(allocator, source, ic.specifier, strict);
            if (ic.options) |o| try normalizePrivateInNodeMode(allocator, source, o, strict);
        },
        .number_literal => {
            if (node.end > node.start + 1 and node.end <= source.len and
                source[node.start] == '0' and source[node.start + 1] >= '0' and source[node.start + 1] <= '9')
            {
                return error.InvalidOctalLiteral;
            }
        },
        .bigint_literal, .string_literal, .boolean_literal, .null_literal, .regex_literal, .this_expr, .super_expr, .new_target, .import_meta => {},
    }
}

/// Pre-normalizes source text for two ECMAScript lexical/ASI rules that the
/// upstream pinned z-lexer/z-statements releases do not handle natively:
///   1. Single-line `//` comments terminated by U+2028 (LS) or U+2029 (PS).
///   2. Same-line ASI after `do ... while (expr) stmt` (ECMA-262 12.10.1).
pub fn preprocessSource(allocator: Allocator, source: []const u8) ![]const u8 {
    if (std.mem.indexOf(u8, source, "\u{2028}") == null and std.mem.indexOf(u8, source, "\u{2029}") == null) {
        return source;
    }
    const out = try allocator.dupe(u8, source);
    var i: usize = 0;
    var state: enum { normal, single_quote, double_quote, template, line_comment, block_comment } = .normal;
    if (out.len >= 2 and out[0] == '#' and out[1] == '!') {
        state = .line_comment;
        i = 2;
    }
    while (i < out.len) {
        const c = out[i];
        switch (state) {
            .normal => {
                if (c == '\'') {
                    state = .single_quote;
                    i += 1;
                } else if (c == '"') {
                    state = .double_quote;
                    i += 1;
                } else if (c == '`') {
                    state = .template;
                    i += 1;
                } else if (c == '/' and i + 1 < out.len and out[i + 1] == '/') {
                    state = .line_comment;
                    i += 2;
                } else if (c == '/' and i + 1 < out.len and out[i + 1] == '*') {
                    state = .block_comment;
                    i += 2;
                } else {
                    i += 1;
                }
            },
            .single_quote => {
                if (c == '\\' and i + 1 < out.len) {
                    i += 2;
                } else if (c == '\'') {
                    state = .normal;
                    i += 1;
                } else {
                    i += 1;
                }
            },
            .double_quote => {
                if (c == '\\' and i + 1 < out.len) {
                    i += 2;
                } else if (c == '"') {
                    state = .normal;
                    i += 1;
                } else {
                    i += 1;
                }
            },
            .template => {
                if (c == '\\' and i + 1 < out.len) {
                    i += 2;
                } else if (c == '`') {
                    state = .normal;
                    i += 1;
                } else {
                    i += 1;
                }
            },
            .line_comment => {
                if (c == '\n' or c == '\r') {
                    state = .normal;
                    i += 1;
                } else if (c == 0xE2 and i + 2 < out.len and out[i + 1] == 0x80 and (out[i + 2] == 0xA8 or out[i + 2] == 0xA9)) {
                    out[i] = '\n';
                    out[i + 1] = ' ';
                    out[i + 2] = ' ';
                    state = .normal;
                    i += 3;
                } else {
                    i += 1;
                }
            },
            .block_comment => {
                if (c == '*' and i + 1 < out.len and out[i + 1] == '/') {
                    state = .normal;
                    i += 2;
                } else if (c == 0xE2 and i + 2 < out.len and out[i + 1] == 0x80 and (out[i + 2] == 0xA8 or out[i + 2] == 0xA9)) {
                    out[i] = '\n';
                    out[i + 1] = ' ';
                    out[i + 2] = ' ';
                    i += 3;
                } else {
                    i += 1;
                }
            },
        }
    }
    return out;
}

/// If `parseProgram` failed with `error.MissingSemicolon` right after a
/// `do ... while (expr)` closing `)` on the same line (ECMA-262 12.10.1 third
/// bullet), inserts `;` after that `)` and returns the updated source slice.
pub fn tryInsertDoWhileAsi(allocator: Allocator, source: []const u8, offending_start: usize) !?[]const u8 {
    if (offending_start == 0 or offending_start > source.len) return null;
    if (std.mem.indexOf(u8, source[0..offending_start], "do") == null) return null;
    var p = offending_start;
    while (p > 0 and (source[p - 1] == ' ' or source[p - 1] == '\t' or source[p - 1] == 0x0B or source[p - 1] == 0x0C)) : (p -= 1) {}
    if (p == 0 or source[p - 1] != ')') return null;
    const rparen_idx = p - 1;
    // Walk backwards to matching '('
    var depth: usize = 1;
    var q = rparen_idx;
    while (q > 0 and depth > 0) {
        q -= 1;
        if (source[q] == ')') depth += 1 else if (source[q] == '(') depth -= 1;
    }
    if (depth != 0) return null;
    while (q > 0 and (source[q - 1] == ' ' or source[q - 1] == '\t' or source[q - 1] == '\n' or source[q - 1] == '\r')) : (q -= 1) {}
    if (q < 5 or !std.mem.eql(u8, source[q - 5 .. q], "while")) return null;
    if (q > 5) {
        const prev = source[q - 6];
        if (std.ascii.isAlphanumeric(prev) or prev == '_' or prev == '$' or prev == '.') return null;
    }
    var buf = try allocator.alloc(u8, source.len + 1);
    @memcpy(buf[0 .. rparen_idx + 1], source[0 .. rparen_idx + 1]);
    buf[rparen_idx + 1] = ';';
    @memcpy(buf[rparen_idx + 2 ..], source[rparen_idx + 1 ..]);
    return buf;
}

pub const ParsedProgram = struct {
    source: []const u8,
    program: []const *zstatements.Statement,
};

pub fn parseProgramWithAsi(allocator: Allocator, source_in: []const u8, stack_limit: usize, new_target_allowed: ?bool) !ParsedProgram {
    return parseProgramWithOptions(allocator, source_in, stack_limit, new_target_allowed, false);
}

pub fn parseProgramWithOptions(allocator: Allocator, source_in: []const u8, stack_limit: usize, new_target_allowed: ?bool, is_module: bool) !ParsedProgram {
    var cur_src = try preprocessSource(allocator, source_in);
    var attempts: usize = 0;
    while (true) : (attempts += 1) {
        var parser = try zfunctions.Parser.init(allocator, cur_src);
        parser.setStackLimit(stack_limit);
        if (is_module) parser.setModuleMode(true);
        if (new_target_allowed) |nta| parser.stmt_parser.expr_parser.new_target_allowed = nta;
        const program = parser.parseProgram() catch |err| {
            if (err == error.MissingSemicolon and attempts < 16) {
                const off = parser.stmt_parser.expr_parser.current.start;
                if (try tryInsertDoWhileAsi(allocator, cur_src, off)) |patched| {
                    cur_src = patched;
                    continue;
                }
            }
            return err;
        };
        return .{ .source = cur_src, .program = program };
    }
}

/// The object that actually stores a receiver's private members:
/// the object itself, or a function's statics bag (`C.#staticField`).
/// Null for primitives (they can never carry a brand).
pub fn privateHolder(self: *Interpreter, obj: JSValue) !?JSValue {
    return switch (obj.unpack()) {
        .object => obj,
        .function => try self.functionStatics(obj),
        .array => try self.arrayPropsObject(obj),
        .temporal => try self.temporalPropsObject(obj),
        .regex => try self.regexPropsObject(obj),
        .typed_array, .array_buffer, .data_view, .proxy, .date, .promise, .map, .set, .@"error" => try self.extraPropsObject(obj),
        else => null,
    };
}

fn classDeclaresPrivate(cctx: *const ClassCtx, bare: []const u8) bool {
    for (cctx.private_names) |pn| {
        if (std.mem.eql(u8, pn, bare)) return true;
    }
    return false;
}

fn resolvePrivateCtxForName(env: *Environment, name: []const u8) ?*anyopaque {
    const bare = if (name.len > 0 and name[0] == '#') name[1..] else name;
    const start_ptr = env.resolvePrivateCtx() orelse return null;
    var cur: ?*ClassCtx = interpreter_mod.classCtxFromOpaque(start_ptr);
    while (cur) |cctx| : (cur = cctx.outer_private_ctx) {
        if (classDeclaresPrivate(cctx, bare)) return cctx;
    }
    return start_ptr;
}

pub fn privateGet(self: *Interpreter, env: *Environment, obj: JSValue, name: []const u8) anyerror!JSValue {
    const ctx = resolvePrivateCtxForName(env, name) orelse
        return self.throwError(.syntax_error, "Private field '{s}' must be declared in an enclosing class", .{name});
    const key = try self.encodePrivateKey(ctx, name);
    defer self.gc_allocator.free(key);
    const holder = (try self.privateHolder(obj)) orelse
        return self.throwError(.type_error, "Cannot read private member {s} from an object whose class did not declare it", .{name});
    if (holder.asObject().value.getOwnRecord(key)) |rec| {
        if (rec.isAccessor()) {
            const g = rec.getter orelse
                return self.throwError(.type_error, "'{s}' was defined without a getter", .{name});
            return try self.invokeFunction(g, obj, &.{});
        }
        return rec.value.retain();
    }
    return self.throwError(.type_error, "Cannot read private member {s} from an object whose class did not declare it", .{name});
}

pub fn privateSet(self: *Interpreter, env: *Environment, obj: JSValue, name: []const u8, value: JSValue) anyerror!void {
    const ctx = resolvePrivateCtxForName(env, name) orelse
        return self.throwError(.syntax_error, "Private field '{s}' must be declared in an enclosing class", .{name});
    const key = try self.encodePrivateKey(ctx, name);
    defer self.gc_allocator.free(key);
    const holder = (try self.privateHolder(obj)) orelse
        return self.throwError(.type_error, "Cannot write private member {s} to an object whose class did not declare it", .{name});
    const hv = &holder.asObject().value;
    if (hv.getOwnRecord(key)) |rec| {
        if (rec.isAccessor()) {
            const s = rec.setter orelse
                return self.throwError(.type_error, "'{s}' was defined without a setter", .{name});
            _ = try self.invokeFunction(s, obj, &.{value});
            return;
        }
        if (isPrivateMethodKey(ctx, key)) {
            return self.throwError(.type_error, "Cannot assign to private method {s}", .{name});
        }
        const saved_frozen = hv.is_frozen;
        const saved_ext = hv.is_extensible;
        hv.is_frozen = false;
        hv.is_extensible = true;
        defer {
            hv.is_frozen = saved_frozen;
            hv.is_extensible = saved_ext;
        }
        hv.set(key, value.retain()) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => unreachable,
        };
        return;
    }
    return self.throwError(.type_error, "Cannot write private member {s} to an object whose class did not declare it", .{name});
}

fn isPrivateMethodKey(ctx: *anyopaque, key: []const u8) bool {
    const cctx = interpreter_mod.classCtxFromOpaque(ctx);
    for (cctx.private_method_keys) |k| {
        if (std.mem.eql(u8, k, key)) return true;
    }
    for (cctx.private_static_method_keys) |k| {
        if (std.mem.eql(u8, k, key)) return true;
    }
    return false;
}

/// `#name in obj` -- true iff obj carries this class's brand for the
/// name (an own-or-prototype private entry under the encoded key).
pub fn privateHas(self: *Interpreter, env: *Environment, obj: JSValue, name: []const u8) anyerror!bool {
    const ctx = resolvePrivateCtxForName(env, name) orelse
        return self.throwError(.syntax_error, "Private field '{s}' must be declared in an enclosing class", .{name});
    const key = try self.encodePrivateKey(ctx, name);
    defer self.gc_allocator.free(key);
    const holder = (try self.privateHolder(obj)) orelse
        return self.throwError(.type_error, "Cannot use 'in' operator to search for '{s}' in non-object", .{name});
    return holder.asObject().value.getOwnRecord(key) != null;
}

fn evalClassExprBytecode(
    self: *Interpreter,
    env: *Environment,
    expr: *zparser.Node,
    this_val: JSValue,
    reset_new_target: bool,
) anyerror!JSValue {
    return @import("interpreter_runtime.zig").evalExprBytecode(self, env, expr, this_val, true, reset_new_target);
}

pub fn runInstanceFields(self: *Interpreter, cctx: *ClassCtx, instance: JSValue) anyerror!void {
    if (cctx.instance_fields.len == 0 and cctx.private_method_keys.len == 0 and cctx.instance_extra_initializers.len == 0) return;
    if (!@import("builtin_helpers.zig").isObjectLike(instance)) return;
    try installPrivateMethods(self, cctx, instance);
    if (cctx.instance_fields.len > 0) {
        const field_env = try self.gcChildEnv(cctx.closure_env);
        field_env.this_value = instance.retain();
        if (cctx.super_proto) |sp|
            field_env.super_proto = sp.retain()
        else if (self.protos.object.isObject())
            field_env.super_proto = self.protos.object.retain();
        field_env.private_ctx = cctx;
        field_env.in_field_initializer = true;
        field_env.new_target = JSValue.UNDEFINED;
        const field_attrs = zvalue.PropertyDescriptor{ .writable = true, .enumerable = true, .configurable = true };
        for (cctx.instance_fields) |fd| {
            var v = if (fd.value) |vexpr| try evalClassExprBytecode(self, field_env, vexpr, instance, true) else JSValue.UNDEFINED;
            {
                errdefer v.deinit();
                if (fd.value) |vexpr| try self.maybeNameAnonymousValue(vexpr, v, fieldDisplayName(fd.key));
                for (fd.initializers) |init_fn| {
                    const next_v = try self.invokeFunction(init_fn, instance, &.{v});
                    v.deinit();
                    v = next_v;
                }
            }
            const is_private = fd.key.len >= 2 and fd.key[0] == 0 and fd.key[1] == 'P';
            if (is_private) {
                const target_obj = blk: {
                    errdefer v.deinit();
                    break :blk (try self.privateHolder(instance)).?;
                };
                const target = &target_obj.asObject().value;
                if (target.getOwnRecord(fd.key) != null) {
                    v.deinit();
                    return self.throwError(.type_error, "Cannot initialize private field twice on the same object", .{});
                }
                if (!target.is_extensible) {
                    v.deinit();
                    return self.throwError(.type_error, "Cannot add private field to a non-extensible object", .{});
                }
                const saved_frozen = target.is_frozen;
                const saved_ext = target.is_extensible;
                target.is_frozen = false;
                target.is_extensible = true;
                defer {
                    target.is_frozen = saved_frozen;
                    target.is_extensible = saved_ext;
                }
                try target_obj.objectDefine(fd.key, v, field_attrs);
            } else {
                defer v.deinit();
                var d = @import("property_desc.zig").ParsedDesc{
                    .has_value = true,
                    .value = v,
                    .has_writable = true,
                    .writable = true,
                    .has_enumerable = true,
                    .enumerable = true,
                    .has_configurable = true,
                    .configurable = true,
                };
                if (!try @import("property_desc.zig").defineOwnProperty(self, instance, fd.key, &d)) {
                    return self.throwError(.type_error, "Cannot define property {s}, object is not extensible", .{fd.key});
                }
            }
        }
    }
    for (cctx.instance_extra_initializers) |init_fn| {
        const res = try self.invokeFunction(init_fn, instance, &.{});
        res.deinit();
    }
}

fn installPrivateMethods(self: *Interpreter, cctx: *ClassCtx, instance: JSValue) anyerror!void {
    const bag_v = cctx.private_methods orelse return;
    if (cctx.private_method_keys.len == 0) return;
    const target_obj = (try self.privateHolder(instance)) orelse return;
    const target = &target_obj.asObject().value;
    for (cctx.private_method_keys) |key| {
        if (target.getOwnRecord(key) != null) {
            return self.throwError(.type_error, "Cannot initialize private methods of class {s} twice on the same object", .{cctx.name});
        }
    }
    if (!target.is_extensible) {
        return self.throwError(.type_error, "Cannot add private method to a non-extensible object", .{});
    }
    const saved_frozen = target.is_frozen;
    const saved_ext = target.is_extensible;
    target.is_frozen = false;
    target.is_extensible = true;
    defer {
        target.is_frozen = saved_frozen;
        target.is_extensible = saved_ext;
    }
    const bag = &bag_v.asObject().value;
    for (cctx.private_method_keys) |key| {
        const rec = bag.getOwnRecord(key) orelse continue;
        if (rec.isAccessor()) {
            const g: ?JSValue = if (rec.getter) |gv| gv.retain() else null;
            const st: ?JSValue = if (rec.setter) |sv| sv.retain() else null;
            target.defineAccessor(key, g, st, JSValue.UNDEFINED) catch |err| {
                if (g) |gv| gv.deinit();
                if (st) |sv| sv.deinit();
                return err;
            };
            if (target.getOwnRecordMut(key)) |r| {
                r.descriptor.enumerable = false;
                r.descriptor.configurable = false;
            }
        } else {
            const mv = rec.value.retain();
            target_obj.objectDefine(key, mv, .{ .writable = false, .enumerable = false, .configurable = false }) catch |err| {
                mv.deinit();
                return err;
            };
        }
    }
}

const DecoratorInitList = struct {
    interp: *Interpreter,
    items: std.ArrayList(JSValue) = .empty,
    finished: bool = false,

    fn deinitItems(self: *DecoratorInitList) void {
        for (self.items.items) |v| v.deinit();
        self.items.deinit(self.interp.gc_allocator);
        self.items = .empty;
    }
};

fn decoratorAddInitializerCall(ctx: *anyopaque, _: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const list: *DecoratorInitList = @ptrCast(@alignCast(ctx));
    const self = list.interp;
    if (list.finished) {
        return self.throwError(.type_error, "Cannot call addInitializer after decoration has finished", .{});
    }
    const cb = if (args.len > 0) args[0] else JSValue.UNDEFINED;
    if (!@import("property_desc.zig").isCallableWithInterp(self, cb)) {
        return self.throwError(.type_error, "addInitializer argument must be a function", .{});
    }
    try list.items.append(self.gc_allocator, cb.retain());
    return JSValue.UNDEFINED;
}

fn evalDecoratorList(self: *Interpreter, eval_env: *Environment, nodes: []const *zparser.Node) anyerror!std.ArrayList(JSValue) {
    var out: std.ArrayList(JSValue) = .empty;
    errdefer {
        for (out.items) |v| v.deinit();
        out.deinit(self.gc_allocator);
    }
    const pdesc = @import("property_desc.zig");
    for (nodes) |node| {
        const cur_this = eval_env.resolveThis();
        defer cur_this.deinit();
        const v = try evalClassExprBytecode(self, eval_env, node, cur_this, false);
        if (!pdesc.isCallableWithInterp(self, v)) {
            v.deinit();
            return self.throwError(.type_error, "Decorator expression did not evaluate to a function", .{});
        }
        try out.append(self.gc_allocator, v);
    }
    return out;
}

fn decoratorNameValue(self: *Interpreter, key: []const u8) anyerror!JSValue {
    if (key.len >= 2 and key[0] == 0 and key[1] == 'S') {
        if (self.symbol_keys.get(key)) |sym| return sym.retain();
    }
    return try self.gcNewString(fieldDisplayName(key));
}

fn makeDecoratorContext(
    self: *Interpreter,
    kind: []const u8,
    name_val: JSValue,
    is_class: bool,
    is_static: bool,
    is_private: bool,
    init_list: *DecoratorInitList,
) anyerror!JSValue {
    const ctx_obj = try self.gcNewObject();
    errdefer ctx_obj.deinit();
    const desc = zvalue.PropertyDescriptor{ .writable = true, .enumerable = true, .configurable = true };
    try ctx_obj.objectDefine("kind", try self.gcNewString(kind), desc);
    try ctx_obj.objectDefine("name", name_val.retain(), desc);
    if (!is_class) {
        try ctx_obj.objectDefine("static", JSValue.fromBool(is_static), desc);
        try ctx_obj.objectDefine("private", JSValue.fromBool(is_private), desc);
    }
    const add_init_fn = try self.gcNewFunction(.{
        .ctx = init_list,
        .name = "addInitializer",
        .arity = 1,
        .call = decoratorAddInitializerCall,
        .constructable = false,
    });
    try ctx_obj.objectDefine("addInitializer", add_init_fn, desc);
    return ctx_obj;
}

const StaticInit = union(enum) {
    field: struct {
        key: []const u8,
        is_private: bool,
        value: ?*zparser.Node,
        initializers: []const JSValue = &.{},
    },
    block: *zfunctions.FunctionNode,
};

fn deinitValueList(alloc: Allocator, list: *std.ArrayList(JSValue)) void {
    for (list.items) |v| v.deinit();
    list.deinit(alloc);
}

fn deinitInstanceFields(alloc: Allocator, list: *std.ArrayList(FieldDef)) void {
    for (list.items) |fd| {
        for (fd.initializers) |init_fn| init_fn.deinit();
        if (fd.initializers.len > 0) alloc.free(fd.initializers);
    }
    list.deinit(alloc);
}

fn deinitStaticInits(alloc: Allocator, list: *std.ArrayList(StaticInit)) void {
    for (list.items) |si| {
        if (si == .field) {
            for (si.field.initializers) |init_fn| init_fn.deinit();
            if (si.field.initializers.len > 0) alloc.free(si.field.initializers);
        }
    }
    list.deinit(alloc);
}

fn finishInitList(opt_list: ?*DecoratorInitList) void {
    if (opt_list) |l| {
        l.finished = true;
        l.deinitItems();
    }
}

/// ECMA-262 15.7 ClassDefinitionEvaluation + TC39 Stage 3 Decorators:
/// a constructable function (classConstructorCall) whose prototype object
/// holds the instance methods/accessors and chains to the parent's prototype;
/// statics live in the function's bag, chained to the parent's bag.
pub fn evalClass(self: *Interpreter, env: *Environment, cnode: *zfunctions.ClassNode) anyerror!JSValue {
    return evalClassWithVals(self, env, cnode, null);
}

pub fn evalClassWithVals(self: *Interpreter, env: *Environment, cnode: *zfunctions.ClassNode, pre_evaled: ?[]const JSValue) anyerror!JSValue {
    const arena = self.gc_allocator;
    const pdesc = @import("property_desc.zig");
    const inferred_name = self.pending_class_name;
    self.pending_class_name = null;
    var pre_idx: usize = 0;

    // Evaluate Stage 3 class decorators in the enclosing scope before
    // entering the class body's own scope.
    var class_decs: std.ArrayList(JSValue) = blk: {
        if (cnode.decorators.len == 0) break :blk .empty;
        if (pre_evaled) |pe| {
            var out: std.ArrayList(JSValue) = .empty;
            errdefer deinitValueList(arena, &out);
            for (cnode.decorators) |_| {
                const v = (if (pre_idx < pe.len) pe[pre_idx] else JSValue.UNDEFINED).retain();
                pre_idx += 1;
                if (!pdesc.isCallableWithInterp(self, v)) {
                    v.deinit();
                    return self.throwError(.type_error, "Decorator is not a function", .{});
                }
                try out.append(arena, v);
            }
            break :blk out;
        }
        break :blk try evalDecoratorList(self, env, cnode.decorators);
    };
    defer deinitValueList(arena, &class_decs);

    // Named classes (or classes with private elements) get a classScope child
    // environment so className is in TDZ + immutable and private_ctx is visible
    // inside computed property keys and method bodies.
    const closure_env = try self.gcChildEnv(env);
    if (cnode.name) |n| {
        try closure_env.markTDZ(arena, n);
        try closure_env.markConst(arena, n);
    }

    var super_ctor: ?JSValue = null;
    // Owned (evalExpression's): ClassCtx retains its own copy below.
    defer if (super_ctor) |sc| sc.deinit();
    var super_proto: ?JSValue = null;
    defer if (super_proto) |sp| sp.deinit();
    const is_derived = cnode.superclass != null;
    if (cnode.superclass) |sc_expr| {
        const sc = if (pre_evaled) |pe| sc_blk: {
            const v = (if (pre_idx < pe.len) pe[pre_idx] else JSValue.UNDEFINED).retain();
            pre_idx += 1;
            break :sc_blk v;
        } else sc_blk: {
            const cur_this = closure_env.resolveThis();
            defer cur_this.deinit();
            break :sc_blk try evalClassExprBytecode(self, closure_env, sc_expr, cur_this, false);
        };
        if (sc.isNull()) {
            super_proto = JSValue.NULL;
            if (self.protos.function.isObject()) {
                super_ctor = self.protos.function.retain();
            }
        } else {
            if (!self.isConstructor(sc)) {
                defer sc.deinit();
                if (coercion.toDisplayString(arena, sc)) |shown| {
                    defer arena.free(shown);
                    return self.throwError(.type_error, "Class extends value {s} is not a constructor or null", .{shown});
                } else |_| {
                    return self.throwError(.type_error, "Class extends value {s} is not a constructor or null", .{sc.typeOf()});
                }
            }
            super_ctor = sc;
            const parent_proto = try self.getProperty(sc, "prototype");
            if (!parent_proto.isObject() and !parent_proto.isNull()) {
                parent_proto.deinit();
                return self.throwError(.type_error, "Class extends value does not have a valid prototype property", .{});
            }
            super_proto = parent_proto;
        }
    }

    var proto = try self.gcNewObject();
    // The parent's prototype/statics are held by this class's own
    // references, not only by the ClassCtx (which only the collector frees).
    if (super_proto) |sp| {
        if (!sp.isNull()) try self.setOwnedPrototype(proto, sp);
    } else if (self.protos.object.isObject()) {
        try proto.asObject().value.setPrototype(&self.protos.object.asObject().value);
    }

    var ctor_fnode: ?*zfunctions.FunctionNode = null;
    for (cnode.elements) |el| {
        if (!el.is_static and el.kind == .method and el.key == .ident and std.mem.eql(u8, el.key.ident, "constructor")) {
            ctor_fnode = el.function;
        }
    }

    var private_names_list: std.ArrayList([]const u8) = .empty;
    for (cnode.elements) |el| {
        if (el.key == .private) {
            const raw = el.key.private;
            const bare = if (raw.len > 0 and raw[0] == '#') raw[1..] else raw;
            var dup = false;
            for (private_names_list.items) |existing| {
                if (std.mem.eql(u8, existing, bare)) {
                    dup = true;
                    break;
                }
            }
            if (!dup) try private_names_list.append(self.arena_state.allocator(), try self.arena_state.allocator().dupe(u8, bare));
        }
    }
    const outer_private_ctx: ?*ClassCtx = if (env.resolvePrivateCtx()) |p| interpreter_mod.classCtxFromOpaque(p) else null;

    const cctx = try arena.create(ClassCtx);
    const class_src_text: ?[]const u8 = if (self.current_source) |s|
        if (cnode.end <= s.len and cnode.start <= cnode.end) s[cnode.start..cnode.end] else null
    else
        null;
    cctx.* = .{
        .interp = self,
        .ctor_fnode = ctor_fnode,
        .closure_env = closure_env,
        .name = cnode.name orelse (inferred_name orelse ""),
        .super_ctor = if (super_ctor) |sc| sc.retain() else null,
        .super_proto = if (super_proto) |sp| sp.retain() else null,
        .is_derived = is_derived,
        .private_names = private_names_list.items,
        .outer_private_ctx = outer_private_ctx,
        .source_text = class_src_text,
    };
    closure_env.private_ctx = cctx;
    try self.gcTrackClassCtx(cctx);
    const class_fn = try self.gcNewFunction(.{
        .ctx = cctx,
        .name = cnode.name orelse (inferred_name orelse ""),
        .arity = if (ctor_fnode) |f| expectedArgumentCount(f.params) else 0,
        .call = classConstructorCall,
        .constructable = true,
    });
    cctx.class_fn_box = class_fn.asFunction();
    // Real spec (MakeConstructor): `constructor` is installed with
    // [[Enumerable]]: false, same as every class method/accessor below.
    try proto.asObject().value.defineProperty("constructor", class_fn.retain(), .{ .writable = true, .enumerable = false, .configurable = true });
    class_fn.asFunction().value.prototype = proto;
    const class_bag = try self.functionStatics(class_fn);
    try class_bag.asObject().value.defineProperty("prototype", proto.retain(), .{ .writable = false, .enumerable = false, .configurable = false });

    // A derived class chains [[Prototype]] of the constructor to its superclass
    // (or Function.prototype for `extends null`), and chains its statics bag
    // to the parent's bag for static inheritance.
    if (super_ctor) |parent| {
        if (parent.isFunction()) {
            const parent_bag = try self.functionStatics(parent);
            const bag = try self.functionStatics(class_fn);
            try self.setOwnedPrototype(bag, parent_bag);
        }
    }

    // The class's own name binds BEFORE static elements run (spec:
    // ClassDefinitionEvaluation initializes the inner binding before
    // static fields/blocks execute, so `static { C.x = 1 }` works).
    // immutable-bindings.md: this binds ONLY the class's internal
    // self-reference (visible inside the class body) as immutable --
    // NOT the outer binding a `class C {}` DECLARATION creates in the
    // enclosing scope (interpreter_stmt.zig's `.class_declaration`
    // case, untouched): confirmed against Node that `class C {} C =
    // 5;` does NOT throw (IsConstantDeclaration is false for
    // ClassDeclaration), only the inner self-reference does.
    if (cnode.name) |n| {
        try closure_env.define(arena, n, class_fn.retain());
        try closure_env.markConst(arena, n);
    }

    // One pass, in declaration order (the spec's order matters for
    // computed-key evaluation, static field initializers, and static
    // blocks, which all run interleaved right here).
    const inst_super_proto: ?JSValue = if (super_proto) |sp| sp else if (self.protos.object.isObject()) self.protos.object else null;
    const static_super_proto: ?JSValue = if (super_ctor) |sc| sc else if (self.protos.function.isObject()) self.protos.function else null;
    const field_attrs = zvalue.PropertyDescriptor{ .writable = true, .enumerable = true, .configurable = true };

    var instance_fields: std.ArrayList(FieldDef) = .empty;
    errdefer deinitInstanceFields(arena, &instance_fields);
    var static_inits: std.ArrayList(StaticInit) = .empty;
    defer deinitStaticInits(arena, &static_inits);
    var inst_extra_inits: ?*DecoratorInitList = null;
    defer finishInitList(inst_extra_inits);
    var static_extra_inits: ?*DecoratorInitList = null;
    defer finishInitList(static_extra_inits);
    var private_method_keys: std.ArrayList([]const u8) = .empty;
    var private_static_method_keys: std.ArrayList([]const u8) = .empty;
    for (cnode.elements) |el| {
        if (el.kind == .static_block) {
            try static_inits.append(arena, .{ .block = el.function.? });
            continue;
        }

        // Stage 3: element decorators evaluate before computed property keys.
        var el_decs: std.ArrayList(JSValue) = blk: {
            if (el.decorators.len == 0) break :blk .empty;
            if (pre_evaled) |pe| {
                var out: std.ArrayList(JSValue) = .empty;
                errdefer deinitValueList(arena, &out);
                for (el.decorators) |_| {
                    const v = (if (pre_idx < pe.len) pe[pre_idx] else JSValue.UNDEFINED).retain();
                    pre_idx += 1;
                    if (!pdesc.isCallableWithInterp(self, v)) {
                        v.deinit();
                        return self.throwError(.type_error, "Decorator is not a function", .{});
                    }
                    try out.append(arena, v);
                }
                break :blk out;
            }
            break :blk try evalDecoratorList(self, closure_env, el.decorators);
        };
        defer deinitValueList(arena, &el_decs);

        // Computed/private keys are temporary; property storage copies them.
        var key_owned = false;
        const key: []const u8 = switch (el.key) {
            .ident => |n| blk: {
                if (n.len > 0 and ((n[0] >= '0' and n[0] <= '9') or (n.len > 1 and n[0] == '.' and n[1] >= '0' and n[1] <= '9'))) {
                    if (std.fmt.parseFloat(f64, n)) |num| {
                        key_owned = true;
                        break :blk try @import("znumber").FormattingMethods.toString(num, self.gc_allocator, null);
                    } else |_| {}
                }
                break :blk n;
            },
            .private => |n| blk: {
                key_owned = true;
                break :blk try self.encodePrivateKey(cctx, n);
            },
            .computed => |expr| blk: {
                const kv = if (pre_evaled) |pe| kv_blk: {
                    const v = (if (pre_idx < pe.len) pe[pre_idx] else JSValue.UNDEFINED).retain();
                    pre_idx += 1;
                    break :kv_blk v;
                } else kv_blk: {
                    const cur_this = closure_env.resolveThis();
                    defer cur_this.deinit();
                    break :kv_blk try evalClassExprBytecode(self, closure_env, expr, cur_this, false);
                };
                defer kv.deinit();
                key_owned = true;
                break :blk try self.encodeKey(kv);
            },
        };
        defer if (key_owned) self.gc_allocator.free(key);

        if (el.is_static and std.mem.eql(u8, key, "prototype")) {
            return self.throwError(.type_error, "Classes may not have a static property named 'prototype'", .{});
        }

        if (el.kind == .field) {
            const dup_key = try self.arena_state.allocator().dupe(u8, key);
            var field_inits_slice: []const JSValue = &.{};
            if (el_decs.items.len > 0) {
                const list_ptr = if (el.is_static) blk: {
                    if (static_extra_inits == null) {
                        const l = try self.arena_state.allocator().create(DecoratorInitList);
                        l.* = .{ .interp = self };
                        static_extra_inits = l;
                    }
                    break :blk static_extra_inits.?;
                } else blk: {
                    if (inst_extra_inits == null) {
                        const l = try self.arena_state.allocator().create(DecoratorInitList);
                        l.* = .{ .interp = self };
                        inst_extra_inits = l;
                    }
                    break :blk inst_extra_inits.?;
                };
                const name_val = try decoratorNameValue(self, key);
                defer name_val.deinit();
                var field_inits: std.ArrayList(JSValue) = .empty;
                errdefer deinitValueList(arena, &field_inits);
                var di: usize = el_decs.items.len;
                while (di > 0) {
                    di -= 1;
                    const ctx_obj = try makeDecoratorContext(self, "field", name_val, false, el.is_static, el.key == .private, list_ptr);
                    defer ctx_obj.deinit();
                    const ret = try self.invokeFunction(el_decs.items[di], JSValue.UNDEFINED, &.{ JSValue.UNDEFINED, ctx_obj });
                    if (ret.isUndefined()) continue;
                    if (!pdesc.isCallableWithInterp(self, ret)) {
                        ret.deinit();
                        return self.throwError(.type_error, "Field decorator must return a function or undefined", .{});
                    }
                    try field_inits.append(arena, ret);
                }
                field_inits_slice = try field_inits.toOwnedSlice(arena);
            }
            if (el.is_static) {
                try static_inits.append(arena, .{ .field = .{
                    .key = dup_key,
                    .is_private = el.key == .private,
                    .value = el.value,
                    .initializers = field_inits_slice,
                } });
            } else {
                try instance_fields.append(arena, .{ .key = dup_key, .value = el.value, .initializers = field_inits_slice });
            }
            continue;
        }

        // Methods / accessors.
        if (!el.is_static and el.kind == .method and el.key == .ident and std.mem.eql(u8, el.key.ident, "constructor")) continue;
        const m_super = if (el.is_static) static_super_proto else inst_super_proto;
        const m_home = if (el.is_static) try self.functionStatics(class_fn) else proto;
        var m = try self.makeMethodClosure(closure_env, el.function.?, m_super, cctx, m_home);
        const name_prefix: ?[]const u8 = switch (el.kind) {
            .method => null,
            .get => "get",
            .set => "set",
            else => unreachable,
        };
        {
            errdefer m.deinit();
            try setFunctionName(self, m, key, name_prefix);
            if (el_decs.items.len > 0) {
                const list_ptr = if (el.is_static) blk: {
                    if (static_extra_inits == null) {
                        const l = try self.arena_state.allocator().create(DecoratorInitList);
                        l.* = .{ .interp = self };
                        static_extra_inits = l;
                    }
                    break :blk static_extra_inits.?;
                } else blk: {
                    if (inst_extra_inits == null) {
                        const l = try self.arena_state.allocator().create(DecoratorInitList);
                        l.* = .{ .interp = self };
                        inst_extra_inits = l;
                    }
                    break :blk inst_extra_inits.?;
                };
                const name_val = try decoratorNameValue(self, key);
                defer name_val.deinit();
                const kind_str: []const u8 = switch (el.kind) {
                    .method => "method",
                    .get => "getter",
                    .set => "setter",
                    else => unreachable,
                };
                var di: usize = el_decs.items.len;
                while (di > 0) {
                    di -= 1;
                    const ctx_obj = try makeDecoratorContext(self, kind_str, name_val, false, el.is_static, el.key == .private, list_ptr);
                    defer ctx_obj.deinit();
                    const ret = try self.invokeFunction(el_decs.items[di], JSValue.UNDEFINED, &.{ m, ctx_obj });
                    if (ret.isUndefined()) continue;
                    if (!pdesc.isCallableWithInterp(self, ret)) {
                        ret.deinit();
                        return self.throwError(.type_error, "Method/accessor decorator must return a function or undefined", .{});
                    }
                    m.deinit();
                    m = ret;
                }
            }
        }
        const is_private = el.key == .private;
        if (is_private and el.is_static and el.kind == .method) {
            errdefer m.deinit();
            try private_static_method_keys.append(self.arena_state.allocator(), try self.arena_state.allocator().dupe(u8, key));
        }
        const target = if (el.is_static)
            try self.functionStatics(class_fn)
        else if (is_private) blk: {
            errdefer m.deinit();
            if (cctx.private_methods == null) cctx.private_methods = try self.gcNewObject();
            var seen = false;
            for (private_method_keys.items) |k| {
                if (std.mem.eql(u8, k, key)) {
                    seen = true;
                    break;
                }
            }
            if (!seen) try private_method_keys.append(self.arena_state.allocator(), try self.arena_state.allocator().dupe(u8, key));
            break :blk cctx.private_methods.?;
        } else proto;
        const method_attrs = zvalue.PropertyDescriptor{ .writable = !is_private, .enumerable = false, .configurable = true };
        switch (el.kind) {
            .method => {
                try target.objectDefine(key, m, method_attrs);
            },
            .get => {
                try target.asObject().value.defineAccessor(key, m, null, JSValue.UNDEFINED);
                const rec = target.asObject().value.getOwnRecordMut(key).?;
                rec.descriptor.enumerable = false;
                rec.descriptor.configurable = true;
            },
            .set => {
                try target.asObject().value.defineAccessor(key, null, m, JSValue.UNDEFINED);
                const rec = target.asObject().value.getOwnRecordMut(key).?;
                rec.descriptor.enumerable = false;
                rec.descriptor.configurable = true;
            },
            .field, .static_block => unreachable,
        }
    }
    cctx.instance_fields = try instance_fields.toOwnedSlice(arena);
    cctx.private_method_keys = private_method_keys.items;
    cctx.private_static_method_keys = private_static_method_keys.items;
    if (inst_extra_inits) |l| {
        l.finished = true;
        cctx.instance_extra_initializers = try l.items.toOwnedSlice(arena);
        l.items = .empty;
    }

    var cur_class = class_fn;
    var class_extra_inits: ?*DecoratorInitList = null;
    defer finishInitList(class_extra_inits);
    if (class_decs.items.len > 0) {
        const l = try self.arena_state.allocator().create(DecoratorInitList);
        l.* = .{ .interp = self };
        class_extra_inits = l;
        const class_name_val: JSValue = if (cnode.name orelse inferred_name) |cn|
            try self.gcNewString(cn)
        else
            JSValue.UNDEFINED;
        defer class_name_val.deinit();
        var di: usize = class_decs.items.len;
        while (di > 0) {
            di -= 1;
            const ctx_obj = try makeDecoratorContext(self, "class", class_name_val, true, false, false, l);
            defer ctx_obj.deinit();
            const ret = try self.invokeFunction(class_decs.items[di], JSValue.UNDEFINED, &.{ cur_class, ctx_obj });
            if (ret.isUndefined()) continue;
            if (!self.isConstructor(ret)) {
                ret.deinit();
                return self.throwError(.type_error, "Class decorator must return a constructor or undefined", .{});
            }
            cur_class.deinit();
            cur_class = ret;
            if (cnode.name) |n| {
                if (closure_env.bindingIndex(n)) |idx| {
                    closure_env.bindings.items[idx].value.deinit();
                    closure_env.bindings.items[idx].value = cur_class.retain();
                }
            }
        }
        l.finished = true;
    }

    if (static_extra_inits) |l| {
        l.finished = true;
        for (l.items.items) |init_fn| {
            const r = try self.invokeFunction(init_fn, cur_class, &.{});
            r.deinit();
        }
    }

    for (static_inits.items) |si| {
        switch (si) {
            .block => |fn_node| {
                const sb_env = try self.gcChildEnv(closure_env);
                sb_env.this_value = cur_class.retain();
                if (static_super_proto) |sp| sb_env.super_proto = sp.retain();
                sb_env.private_ctx = cctx;
                sb_env.in_field_initializer = true;
                sb_env.new_target = JSValue.UNDEFINED;
                var ran_vm = false;
                if (self.compile_options.use_bytecode_vm) {
                    if (getOrCompileBytecodeWithStrict(self, fn_node, true)) |cb| {
                        const prev_strict = self.strict_mode;
                        self.strict_mode = true;
                        defer self.strict_mode = prev_strict;
                        const prev_cnt = self.construct_new_target;
                        const prev_pcnt = self.pending_call_new_target;
                        self.construct_new_target = null;
                        self.pending_call_new_target = null;
                        defer {
                            self.construct_new_target = prev_cnt;
                            self.pending_call_new_target = prev_pcnt;
                        }
                        const za = self.gcZIntAlloc();
                        const cr = abi_rt.zvm_call(za, cb, @ptrCast(sb_env), cur_class.bits, null, 0, @ptrCast(self));
                        if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) {
                            return switch (@as(abi_rt.ErrCode, @fromBackingInt(cr.err_code))) {
                                .js_throw => error.JsThrow,
                                .out_of_memory => error.OutOfMemory,
                                .not_implemented => error.NotImplemented,
                                .stack_overflow => error.StackOverflow,
                                else => blk_err: {
                                    self.tw_fallbacks.unsupported_opcode += 1;
                                    break :blk_err error.UnsupportedOpcode;
                                },
                            };
                        }
                        const ret_v: JSValue = .{ .bits = cr.val };
                        ret_v.deinit();
                        ran_vm = true;
                    }
                }
                if (!ran_vm) switch (fn_node.body) {
                    .block => |b| {
                        const comp = try self.evalBody(sb_env, b.data.block);
                        comp.value.deinit();
                    },
                    .expression => |e| {
                        const v = try self.evalExpression(sb_env, e);
                        v.deinit();
                    },
                };
            },
            .field => |sf| {
                const field_env = try self.gcChildEnv(closure_env);
                field_env.this_value = cur_class.retain();
                if (static_super_proto) |sp| field_env.super_proto = sp.retain();
                field_env.private_ctx = cctx;
                field_env.in_field_initializer = true;
                field_env.new_target = JSValue.UNDEFINED;
                var v = if (sf.value) |vexpr| try evalClassExprBytecode(self, field_env, vexpr, cur_class, true) else JSValue.UNDEFINED;
                defer v.deinit();
                if (sf.value) |vexpr| try self.maybeNameAnonymousValue(vexpr, v, fieldDisplayName(sf.key));
                for (sf.initializers) |init_fn| {
                    const next_v = try self.invokeFunction(init_fn, cur_class, &.{v});
                    v.deinit();
                    v = next_v;
                }
                if (sf.is_private) {
                    const bag = try self.functionStatics(cur_class);
                    if (!bag.asObject().value.is_extensible) {
                        return self.throwError(.type_error, "Cannot add private field to a non-extensible object", .{});
                    }
                    try bag.objectDefine(sf.key, v.retain(), field_attrs);
                } else {
                    var d = @import("property_desc.zig").ParsedDesc{
                        .has_value = true,
                        .value = v,
                        .has_writable = true,
                        .writable = true,
                        .has_enumerable = true,
                        .enumerable = true,
                        .has_configurable = true,
                        .configurable = true,
                    };
                    if (!try @import("property_desc.zig").defineOwnProperty(self, cur_class, sf.key, &d)) {
                        return self.throwError(.type_error, "Cannot define property {s}, object is not extensible", .{sf.key});
                    }
                }
            },
        }
    }
    if (class_extra_inits) |l| {
        for (l.items.items) |init_fn| {
            const r = try self.invokeFunction(init_fn, cur_class, &.{});
            r.deinit();
        }
    }
    return cur_class;
}

pub fn getOrCompileBytecode(self: *Interpreter, fnode: *const zfunctions.FunctionNode) ?*abi_rt.VmBlockHandle {
    return getOrCompileBytecodeWithStrict(self, fnode, self.strict_mode);
}

pub fn getOrCompileBytecodeWithStrict(self: *Interpreter, fnode: *const zfunctions.FunctionNode, is_strict: bool) ?*abi_rt.VmBlockHandle {
    if (self.compiled_bytecode.get(fnode)) |cached| {
        return cached;
    }
    const za = self.gcZIntAlloc();
    var compiled: ?*abi_rt.VmBlockHandle = null;
    const fn_ptr: *const anyopaque = @ptrFromInt(@intFromPtr(fnode) | @as(usize, @intFromBool(is_strict)));
    const status = abi_rt.zvm_compile_fn_ast(za, fn_ptr, &compiled);
    if (status != .ok) {
        if (status == .unsupported_syntax) {
            self.tw_fallbacks.unsupported_syntax += 1;
            self.compiled_bytecode.put(self.gc_allocator, fnode, null) catch {};
        } else if (status == .unknown_local) {
            self.tw_fallbacks.unknown_local += 1;
            self.compiled_bytecode.put(self.gc_allocator, fnode, null) catch {};
        }
        return null;
    }
    const cb = compiled orelse return null;
    if (is_strict or self.strict_mode) abi_rt.zvm_block_set_strict(cb, 1);
    if (self.compile_options.disasm) {
        var sv: abi_rt.SliceView = .{};
        if (abi_rt.zvm_block_disassemble(za, cb, &sv) == @backingInt(abi_rt.ErrCode.ok)) {
            if (sv.ptr) |p| {
                const t = p[0..sv.len];
                defer self.gc_allocator.free(t);
                _ = self.console_error_writer.writeAll(t) catch {};
            }
        }
    }
    self.compiled_bytecode.put(self.gc_allocator, fnode, cb) catch {};
    return cb;
}

pub fn prepareCallEnv(
    self: *Interpreter,
    fnode: *zfunctions.FunctionNode,
    closure_env: *Environment,
    allocator: Allocator,
    this_value: ?JSValue,
    super_proto: ?JSValue,
    super_ctor: ?JSValue,
    private_ctx: ?*anyopaque,
    args: []const JSValue,
    home_object: ?JSValue,
    force_escaping: bool,
) anyerror!*Environment {
    const escaping = force_escaping or functionMayEscape(fnode);
    const call_env = if (escaping)
        try self.gcChildEnv(closure_env)
    else
        try closure_env.child(self.gc_allocator);
    call_env.escaping = escaping;
    errdefer if (!call_env.escaping) {
        call_env.destroy(self.gc_allocator);
    };
    if (this_value) |tv| {
        call_env.this_value = tv.retain();
        call_env.new_target = (self.pending_call_new_target orelse JSValue.UNDEFINED).retain();
    }
    if (super_proto) |sp| call_env.super_proto = sp.retain();
    if (super_ctor) |sc| call_env.super_ctor = sc.retain();
    call_env.private_ctx = private_ctx;
    if (home_object) |ho| call_env.home_object = ho.retain();

    if (functionNeedsArguments(self, fnode)) {
        var arguments = try self.gcNewArray();
        for (args) |a| _ = try arguments.asArray().value.push(a.retain());
        try self.arguments_arrays.put(self.gc_allocator, @intFromPtr(arguments.asArray()), {});
        if (self.current_realm != self.root_realm and self.protos.object.isObject()) {
            try self.setOwnedPrototype(arguments, self.protos.object);
        }
        const bag = self.array_props.get(@intFromPtr(arguments.asArray())) orelse blk: {
            const b = try self.gcNewObject();
            try self.array_props.put(self.gc_allocator, @intFromPtr(arguments.asArray()), b);
            break :blk b;
        };
        try bag.asObject().value.defineProperty("length", JSValue.fromNumber(@floatFromInt(args.len)), .{
            .writable = true,
            .enumerable = false,
            .configurable = true,
        });
        if (self.throw_type_error) |tte| {
            try bag.asObject().value.defineAccessor("callee", tte.retain(), tte.retain(), JSValue.UNDEFINED);
            if (bag.asObject().value.getOwnRecordMut("callee")) |rec| {
                rec.descriptor.enumerable = false;
                rec.descriptor.configurable = false;
            }
        }
        try call_env.define(allocator, "arguments", arguments);
    } else if (fnode.kind != .arrow) {
        try call_env.retainLazyArguments(allocator, args);
    }

    for (fnode.params.items) |param| {
        try markParamPatternTDZ(call_env, allocator, param.pattern);
    }
    if (fnode.params.rest) |rest| {
        try markParamPatternTDZ(call_env, allocator, rest);
    }

    for (fnode.params.items, 0..) |param, i| {
        var value = if (i < args.len) args[i] else JSValue.UNDEFINED;
        // `args[i]` is borrowed; a default is owned (evalExpression's)
        // and bindPattern retains what it binds, so only a default is
        // released here.
        var from_default = false;
        defer if (from_default) value.deinit();
        if (value.isUndefined()) {
            if (param.default) |def| {
                value = try self.evalExpression(call_env, def);
                from_default = true;
                // NamedEvaluation: `function f(x = AnonFn)` names it "x".
                if (param.pattern.* == .identifier) {
                    try self.maybeNameAnonymousValue(def, value, param.pattern.identifier.name);
                }
            }
        }
        try self.bindPattern(call_env, param.pattern, value, .define);
    }
    if (fnode.params.rest) |rest| {
        var rest_arr = try self.gcNewArray();
        // bindPattern retains what it binds.
        defer rest_arr.deinit();
        const start = fnode.params.items.len;
        if (start < args.len) {
            for (args[start..]) |a| _ = try rest_arr.asArray().value.push(a.retain());
        }
        try self.bindPattern(call_env, rest, rest_arr, .define);
    }
    return call_env;
}

pub fn evalPreparedFunctionBody(
    self: *Interpreter,
    fnode: *zfunctions.FunctionNode,
    call_env: *Environment,
) anyerror!JSValue {
    switch (fnode.body) {
        .block => |body_stmt| {
            // ECMA-262 10.2.11 step 28: with parameter expressions, the
            // body's `var`s live in a SEPARATE varEnv (child of the
            // parameter env), each seeded with the same-named parameter's
            // current value -- so a body `var x = ...` never clobbers the
            // binding a closure in a default initializer captured.
            const body_env = if (hasParameterExpressions(fnode)) blk: {
                const var_env = try self.gcChildEnv(call_env);
                try self.hoistVarScope(var_env, body_stmt.data.block);
                var i: usize = 0;
                while (i < var_env.bindings.items.len) {
                    const name = var_env.bindings.items[i].name;
                    if (call_env.getLocalBinding(name)) |pv| {
                        var_env.bindings.items[i].value = pv.retain();
                        i += 1;
                    } else if (std.mem.eql(u8, name, "arguments") and call_env.lazy_arguments != null) {
                        // Lazily materialized `arguments` stays reachable
                        // through the parameter env.
                        _ = var_env.removeBinding(name);
                    } else {
                        i += 1;
                    }
                }
                break :blk var_env;
            } else call_env;
            const c = try self.evalBody(body_env, body_stmt.data.block);
            if (c.type == .return_completion) return c.value;
            return JSValue.UNDEFINED;
        },
        .expression => |expr| return if (self.tail_call_allowed)
            try self.evalTailExpression(call_env, expr)
        else
            try self.evalExpression(call_env, expr),
    }
}

/// True when the formal parameter list contains expressions (default
/// initializers or destructuring patterns, which may hold defaults or
/// computed keys) -- the spec's `hasParameterExpressions`.
fn hasParameterExpressions(fnode: *zfunctions.FunctionNode) bool {
    for (fnode.params.items) |param| {
        if (param.default != null) return true;
        if (param.pattern.* != .identifier) return true;
    }
    if (fnode.params.rest) |rest| {
        if (rest.* != .identifier) return true;
    }
    return false;
}

/// The shared body of every user-code invocation: fresh call env off the
/// closure env, this/super bindings, parameter binding (defaults, rest,
/// destructuring via bindPattern), then the body. `this_value` null =
/// don't bind (arrows -- resolveThis walks up instead).
pub fn invokeFunctionNode(
    self: *Interpreter,
    fnode: *zfunctions.FunctionNode,
    closure_env: *Environment,
    allocator: Allocator,
    this_value: ?JSValue,
    super_proto: ?JSValue,
    super_ctor: ?JSValue,
    private_ctx: ?*anyopaque,
    args: []const JSValue,
    home_object: ?JSValue,
) anyerror!JSValue {
    const prev_in_async_gen = self.in_async_gen_fn;
    self.in_async_gen_fn = false;
    defer self.in_async_gen_fn = prev_in_async_gen;
    const prev_tc = self.tail_call_allowed;
    defer self.tail_call_allowed = prev_tc;
    const prev_source = self.current_source;
    defer self.current_source = prev_source;

    var cur_fnode = fnode;
    var cur_closure_env = closure_env;
    var cur_this = this_value;
    var cur_super_proto = super_proto;
    var cur_super_ctor = super_ctor;
    var cur_private_ctx = private_ctx;
    var cur_args = args;
    var cur_home_object = home_object;
    var owned_tc: ?interpreter_mod.PendingTailCall = null;
    defer if (owned_tc) |tc| tc.deinit(self.gc_allocator);
    var coerced_tc_this: ?JSValue = null;
    defer if (coerced_tc_this) |ct| ct.deinit();

    while (true) {
        if (self.compile_options.use_bytecode_vm) {
            const has_class_ctx = cur_private_ctx != null or cur_super_proto != null or cur_super_ctor != null or cur_home_object != null or cur_closure_env.resolvePrivateCtx() != null;
            if (if (!cur_fnode.is_async and !cur_fnode.is_generator) getOrCompileBytecode(self, cur_fnode) else null) |cb| {
                var resolved_this = false;
                const actual_this = if (cur_this) |tv| tv else blk: {
                    resolved_this = true;
                    break :blk cur_closure_env.resolveThis();
                };
                defer if (resolved_this) actual_this.deinit();

                var vm_env: *Environment = cur_closure_env;
                if (has_class_ctx) {
                    const ce = try self.gcChildEnv(cur_closure_env);
                    ce.escaping = true;
                    if (cur_this != null) {
                        ce.this_value = actual_this.retain();
                        ce.new_target = (self.pending_call_new_target orelse JSValue.UNDEFINED).retain();
                    }
                    if (cur_super_proto) |sp| ce.super_proto = sp.retain();
                    if (cur_super_ctor) |sc| {
                        ce.super_ctor = sc.retain();
                        ce.this_initialized = false;
                        if (ce.this_value == null) {
                            ce.this_value = actual_this.retain();
                            ce.new_target = (self.pending_call_new_target orelse JSValue.UNDEFINED).retain();
                        }
                    }
                    if (cur_private_ctx) |pc| ce.private_ctx = pc;
                    if (cur_home_object) |ho| ce.home_object = ho.retain();
                    vm_env = ce;
                }

                const za = self.gcZIntAlloc();
                const cr = abi_rt.zvm_call(
                    za,
                    cb,
                    @ptrCast(vm_env),
                    actual_this.bits,
                    if (cur_args.len > 0) @ptrCast(cur_args.ptr) else null,
                    cur_args.len,
                    @ptrCast(self),
                );
                if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) {
                    return switch (@as(abi_rt.ErrCode, @fromBackingInt(cr.err_code))) {
                        .js_throw => error.JsThrow,
                        .out_of_memory => error.OutOfMemory,
                        .not_implemented => error.NotImplemented,
                        .stack_overflow => error.StackOverflow,
                        else => blk_err: {
                            self.tw_fallbacks.unsupported_opcode += 1;
                            break :blk_err error.UnsupportedOpcode;
                        },
                    };
                }
                return .{ .bits = cr.val };
            } else if (has_class_ctx) {
                self.tw_fallbacks.fn_class_context += 1;
            }
        }
        const iter_res: anyerror!JSValue = blk_iter: {
            const call_env = try prepareCallEnv(self, cur_fnode, cur_closure_env, allocator, cur_this, cur_super_proto, cur_super_ctor, cur_private_ctx, cur_args, cur_home_object, false);
            defer if (!call_env.escaping) {
                call_env.destroy(self.gc_allocator);
            };
            self.tail_call_allowed = !cur_fnode.is_async and !cur_fnode.is_generator and cur_super_ctor == null and self.construct_target == null and !self.in_async_gen_fn;
            break :blk_iter evalPreparedFunctionBody(self, cur_fnode, call_env);
        };
        if (iter_res) |val| {
            return val;
        } else |err| {
            if (err != error.JsTailCall) return err;
            const tc = self.pending_tail_call orelse return error.JsTailCall;
            self.pending_tail_call = null;
            if (coerced_tc_this) |ct| {
                ct.deinit();
                coerced_tc_this = null;
            }
            if (owned_tc) |prev_owned| prev_owned.deinit(self.gc_allocator);
            owned_tc = tc;

            if (tc.callee.isFunction() and tc.callee.asFunction().value.call == closureCall) {
                const cc: *ClosureCtx = @ptrCast(@alignCast(tc.callee.asFunction().value.ctx));
                const same_realm = if (self.realms.items.len <= 1) true else blk_r: {
                    const target_realm = self.fn_realms.get(@intFromPtr(tc.callee.asFunction())) orelse self.root_realm;
                    break :blk_r target_realm == self.current_realm;
                };
                if (cc.interp == self and same_realm and !cc.function_node.is_async and !cc.function_node.is_generator) {
                    if (cc.source_full) |sf| self.current_source = sf;
                    const next_fnode = cc.function_node;
                    const next_this: ?JSValue = if (next_fnode.kind != .arrow) blk_this: {
                        if (!cc.is_strict) {
                            if (tc.this_value.isUndefined() or tc.this_value.isNull()) {
                                if (self.global_object) |go| break :blk_this go;
                            } else if (!@import("builtin_helpers.zig").isObjectLike(tc.this_value)) {
                                coerced_tc_this = try @import("property_desc.zig").toObject(self, tc.this_value);
                                break :blk_this coerced_tc_this.?;
                            }
                        }
                        break :blk_this tc.this_value;
                    } else null;
                    if (next_fnode.kind != .arrow) {
                        self.pending_call_new_target = JSValue.UNDEFINED;
                    }
                    cur_fnode = next_fnode;
                    cur_closure_env = cc.closure_env;
                    cur_this = next_this;
                    cur_super_proto = cc.super_proto;
                    cur_super_ctor = null;
                    cur_private_ctx = cc.private_ctx;
                    cur_args = tc.args;
                    cur_home_object = cc.home_object;
                    continue;
                }
            }
            self.tail_call_allowed = false;
            return try self.callValue(tc.callee, tc.this_value, tc.args, "expression");
        }
    }
}

pub fn closureCall(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const closure_ctx: *ClosureCtx = @ptrCast(@alignCast(ctx));
    const prev_source = closure_ctx.interp.current_source;
    if (closure_ctx.source_full) |sf| closure_ctx.interp.current_source = sf;
    defer closure_ctx.interp.current_source = prev_source;
    const fnode = closure_ctx.function_node;
    // Arrows have no own `this` binding -- passing null makes
    // `resolveThis()` walk up to closure_env's, matching real lexical
    // `this` inheritance.
    var coerced_this: ?JSValue = null;
    defer if (coerced_this) |ct| ct.deinit();
    const this: ?JSValue = if (fnode.kind != .arrow) blk_this: {
        if (!closure_ctx.is_strict) {
            if (this_value.isUndefined() or this_value.isNull()) {
                if (closure_ctx.interp.global_object) |go| break :blk_this go;
            } else if (!@import("builtin_helpers.zig").isObjectLike(this_value)) {
                coerced_this = try @import("property_desc.zig").toObject(closure_ctx.interp, this_value);
                break :blk_this coerced_this.?;
            }
        }
        break :blk_this this_value;
    } else null;
    const prev_nt = closure_ctx.interp.pending_call_new_target;
    const prev_cnt = closure_ctx.interp.construct_new_target;
    const prev_pse = closure_ctx.interp.pending_script_env;
    closure_ctx.interp.pending_script_env = false;
    if (fnode.kind != .arrow) {
        if (closure_ctx.interp.construct_target == ctx) {
            closure_ctx.interp.construct_target = null;
            closure_ctx.interp.pending_call_new_target = closure_ctx.interp.construct_new_target orelse JSValue.UNDEFINED;
        } else {
            closure_ctx.interp.pending_call_new_target = JSValue.UNDEFINED;
            closure_ctx.interp.construct_new_target = null;
        }
    }
    defer {
        closure_ctx.interp.pending_call_new_target = prev_nt;
        closure_ctx.interp.construct_new_target = prev_cnt;
        closure_ctx.interp.pending_script_env = prev_pse;
    }
    if (closure_ctx.interp.compile_options.use_bytecode_vm and !fnode.is_generator and !fnode.is_async) {
        _ = getOrCompileBytecodeWithStrict(closure_ctx.interp, fnode, closure_ctx.is_strict);
    }
    if (fnode.is_generator and fnode.is_async) {
        const gen_fn: ?JSValue = if (closure_ctx.fn_box) |b| JSValue.fromFunction(@ptrCast(@alignCast(b))) else null;
        if (try @import("interpreter_runtime.zig").makeAsyncGeneratorObjectBytecode(closure_ctx.interp, fnode, closure_ctx.closure_env, this, closure_ctx.super_proto, closure_ctx.private_ctx, args, closure_ctx.home_object, gen_fn)) |g| {
            return g;
        }
        if (closure_ctx.interp.compile_options.use_bytecode_vm) return error.UnsupportedSyntax;
        return closure_ctx.interp.makeAsyncGeneratorObject(fnode, closure_ctx.closure_env, this, closure_ctx.super_proto, closure_ctx.private_ctx, args, closure_ctx.home_object, gen_fn);
    }
    if (fnode.is_generator) {
        const gen_fn: ?JSValue = if (closure_ctx.fn_box) |b| JSValue.fromFunction(@ptrCast(@alignCast(b))) else null;
        if (try @import("interpreter_runtime.zig").makeGeneratorObjectBytecode(closure_ctx.interp, fnode, closure_ctx.closure_env, this, closure_ctx.super_proto, closure_ctx.private_ctx, args, closure_ctx.home_object, gen_fn)) |g| {
            return g;
        }
        if (closure_ctx.interp.compile_options.use_bytecode_vm) return error.UnsupportedSyntax;
        return closure_ctx.interp.makeGeneratorObject(fnode, closure_ctx.closure_env, this, closure_ctx.super_proto, closure_ctx.private_ctx, args, closure_ctx.home_object, gen_fn);
    }
    if (fnode.is_async) {
        if (try @import("interpreter_runtime.zig").runAsyncFunctionBytecode(closure_ctx.interp, fnode, closure_ctx.closure_env, this, closure_ctx.super_proto, closure_ctx.private_ctx, args, closure_ctx.home_object)) |p| {
            return p;
        }
        if (closure_ctx.interp.compile_options.use_bytecode_vm) return error.UnsupportedSyntax;
        return closure_ctx.interp.runAsyncFunction(fnode, closure_ctx.closure_env, this, closure_ctx.super_proto, closure_ctx.private_ctx, args, closure_ctx.home_object);
    }
    return invokeFunctionNode(closure_ctx.interp, fnode, closure_ctx.closure_env, allocator, this, closure_ctx.super_proto, null, closure_ctx.private_ctx, args, closure_ctx.home_object);
}

pub fn classConstructorCall(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const cctx: *ClassCtx = @ptrCast(@alignCast(ctx));
    const self = cctx.interp;
    if (self.construct_target != ctx) {
        return self.throwError(.type_error, "Class constructor {s} cannot be invoked without 'new'", .{cctx.name});
    }
    // Consume the token: plain calls made inside the constructor body
    // must not look like constructions (evalNew's defer restores it for
    // its own caller either way).
    const ctor_nt = if (self.construct_new_target) |nt| nt.retain() else JSValue.UNDEFINED;
    defer ctor_nt.deinit();
    const prev_nt = self.pending_call_new_target;
    self.pending_call_new_target = ctor_nt;
    defer self.pending_call_new_target = prev_nt;
    self.construct_target = null;

    // Instance fields: a BASE class initializes them before its ctor body
    // (spec: right after this-creation); a DERIVED class defers them until
    // super() returns -- armed here, consumed by evalCall's super() branch
    // (save/restore keeps nested constructions inside the body correct).
    if (!cctx.is_derived) {
        try self.runInstanceFields(cctx, this_value);
    }

    if (cctx.ctor_fnode) |fnode| {
        if (cctx.is_derived) {
            const dyn_super: ?JSValue = if (cctx.class_fn_box) |cfb|
                if (self.proto_refs.get(@intFromPtr(cfb))) |p| p else cctx.super_ctor
            else
                cctx.super_ctor;
            const prev_pending = self.pending_field_init;
            const prev_adopted = self.adopted_super_this;
            self.pending_field_init = cctx;
            self.adopted_super_this = null;
            defer {
                self.pending_field_init = prev_pending;
                if (self.adopted_super_this) |value| value.deinit();
                self.adopted_super_this = prev_adopted;
            }
            const iruntime = @import("interpreter_runtime.zig");
            const cb = getOrCompileBytecodeWithStrict(self, fnode, true) orelse return error.UnsupportedSyntax;
            const ce = try self.gcChildEnv(cctx.closure_env);
            ce.escaping = true;
            try self.gcTrackEnvironment(ce);
            ce.this_value = this_value.retain();
            ce.this_initialized = false;
            ce.new_target = (self.pending_call_new_target orelse JSValue.UNDEFINED).retain();
            if (cctx.super_proto) |sp| ce.super_proto = sp.retain();
            if (dyn_super) |sc| ce.super_ctor = sc.retain();
            ce.private_ctx = cctx;
            const za = self.gcZIntAlloc();
            const cr = abi_rt.zvm_call(
                za,
                cb,
                @ptrCast(ce),
                iruntime.TDZ_THIS_BITS,
                if (args.len > 0) @ptrCast(args.ptr) else null,
                args.len,
                @ptrCast(self),
            );
            if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) {
                return switch (@as(abi_rt.ErrCode, @fromBackingInt(cr.err_code))) {
                    .js_throw => error.JsThrow,
                    .out_of_memory => error.OutOfMemory,
                    .not_implemented => error.NotImplemented,
                    .stack_overflow => error.StackOverflow,
                    else => error.UnsupportedOpcode,
                };
            }
            const result: JSValue = .{ .bits = cr.val };
            if (result.isUndefined()) {
                if (!ce.this_initialized) {
                    const prev_r = self.switchRealm(self.construct_caller_realm);
                    defer self.restoreRealm(prev_r);
                    return self.throwError(.reference_error, "Must call super constructor in derived class before accessing 'this' or returning from derived constructor", .{});
                }
                if (self.adopted_super_this) |value| return value.retain();
                return ce.this_value.?.retain();
            } else if (!@import("builtin_helpers.zig").isObjectLike(result)) {
                result.deinit();
                const prev_r = self.switchRealm(self.construct_caller_realm);
                defer self.restoreRealm(prev_r);
                return self.throwError(.type_error, "Derived constructors may only return object or undefined", .{});
            }
            return result;
        }
        const base_super: ?JSValue = cctx.super_proto orelse if (self.protos.object.isObject()) self.protos.object else null;
        const base_home: ?JSValue = if (cctx.class_fn_box) |cfb| JSValue.fromFunction(@ptrCast(@alignCast(@constCast(cfb)))).asFunction().value.prototype else null;
        return invokeFunctionNode(self, fnode, cctx.closure_env, allocator, this_value, base_super, cctx.super_ctor, cctx, args, base_home);
    }
    // Implicit constructor: a derived class forwards this + args to its
    // parent (`constructor(...args) { super(...args) }`) and then runs its
    // own field initializers; a base class is a no-op.
    if (cctx.is_derived) {
        const dyn_parent: ?JSValue = if (cctx.class_fn_box) |cfb|
            if (self.proto_refs.get(@intFromPtr(cfb))) |p| p else cctx.super_ctor
        else
            cctx.super_ctor;
        const parent = dyn_parent orelse return self.throwError(.type_error, "Super constructor is not a constructor", .{});
        if (!self.isConstructor(parent)) {
            return self.throwError(.type_error, "Super constructor is not a constructor", .{});
        }
        self.construct_target = if (parent.isFunction()) parent.asFunction().value.ctx else null;
        defer self.construct_target = null;
        const parent_result = if (parent.isFunction())
            try self.invokeFunctionAlloc(parent, allocator, this_value, args)
        else
            try self.constructValue(parent, args, "super");
        const parent_is_js = parent.isProxy() or (parent.isFunction() and (parent.asFunction().value.call == closureCall or parent.asFunction().value.call == classConstructorCall));
        const should_adopt = (parent_is_js and @import("builtin_helpers.zig").isObjectLike(parent_result)) or
            parent_result.isFunction() or parent_result.isArray() or parent_result.isRegex() or
            (parent_result.isTemporal() and self.temporal_protos.contains(@intFromPtr(parent_result.asTemporal()))) or
            parent_result.isTypedArray() or parent_result.isArrayBuffer() or parent_result.isDataView() or parent_result.isSet() or parent_result.isMap() or
            parent_result.isPromise() or parent_result.isDate();
        if (should_adopt) {
            errdefer parent_result.deinit();
            if ((parent_result.isFunction() or parent_result.isArray() or parent_result.isRegex() or parent_result.isPromise() or parent_result.isDate()) and this_value.isObject()) {
                if (this_value.asObject().value.getPrototype()) |pp| {
                    const Box = @TypeOf(this_value.asObject().*);
                    const box: *Box = @fieldParentPtr("value", pp);
                    try self.setOwnedPrototype(parent_result, JSValue.fromObject(box));
                }
            }
            try self.runInstanceFields(cctx, parent_result);
            return parent_result;
        }
        // Ordinary parent constructors return the provisional instance without
        // transferring ownership here (e.g. boxPrimitiveIfConstructed).
        try self.runInstanceFields(cctx, this_value);
        return JSValue.UNDEFINED;
    }
    return JSValue.UNDEFINED;
}
