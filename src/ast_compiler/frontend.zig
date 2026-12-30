//! C-ABI frontend inspection and dynamic-function parsing exports for `ast_compiler.o`.
//!
//! Imports ONLY `std`, `abi_value`, `abi_fe`, `zparser`, `zstatements`, `zfunctions`,
//! and `scope_analyzer.zig`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const abi_value = @import("abi_value");
const abi_fe = @import("abi_fe");
const zparser = @import("zparser");
const zstatements = @import("zstatements");
const zfunctions = @import("zfunctions");
const scope_analyzer = @import("scope_analyzer.zig");

fn allocatorFromZInt(za: *const abi_value.ZIntAlloc) Allocator {
    const S = struct {
        fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
            const a: *const abi_value.ZIntAlloc = @ptrCast(@alignCast(ctx));
            return a.alloc(a.ctx, len, @backingInt(alignment));
        }
        fn freeFn(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, _: usize) void {
            const a: *const abi_value.ZIntAlloc = @ptrCast(@alignCast(ctx));
            a.free(a.ctx, buf.ptr, buf.len, @backingInt(alignment));
        }
        const vtable: Allocator.VTable = .{
            .alloc = allocFn,
            .resize = Allocator.noResize,
            .remap = Allocator.noRemap,
            .free = freeFn,
        };
    };
    return .{
        .ptr = @ptrCast(@constCast(za)),
        .vtable = &S.vtable,
    };
}

fn expectedArgumentCount(params: zfunctions.Params) usize {
    var count: usize = 0;
    for (params.items) |p| {
        if (p.default != null) break;
        count += 1;
    }
    return count;
}

fn hasComplexParams(fnode: *const zfunctions.FunctionNode) bool {
    if (fnode.params.rest != null) return true;
    for (fnode.params.items) |p| {
        if (p.default != null or p.pattern.* != .identifier) return true;
    }
    return false;
}

pub export fn zfe_fn_info(
    fn_h: *const abi_fe.FeFn,
    out: *abi_fe.FeFnInfo,
) callconv(.c) void {
    const fnode: *const zfunctions.FunctionNode = @ptrCast(@alignCast(fn_h));
    const name: []const u8 = switch (fnode.kind) {
        .function_decl => |d| d.name,
        .function_expr => |e| e.name orelse "",
        .method => |m| m.name,
        .arrow => "",
    };
    const self_name: ?[]const u8 = switch (fnode.kind) {
        .function_expr => |e| e.name,
        else => null,
    };
    const body_strict = fnode.body == .block and scope_analyzer.hasUseStrict(fnode.body.block.data.block);
    const flags = abi_fe.FeFnFlags{
        .is_async = fnode.is_async,
        .is_generator = fnode.is_generator,
        .is_arrow = fnode.kind == .arrow,
        .is_method = fnode.kind == .method,
        .has_complex_params = hasComplexParams(fnode),
        .body_is_strict = body_strict,
        .has_self_expr_name = self_name != null,
    };
    out.* = .{
        .name_ptr = if (name.len > 0) name.ptr else null,
        .name_len = name.len,
        .self_expr_name_ptr = if (self_name) |sn| (if (sn.len > 0) sn.ptr else null) else null,
        .self_expr_name_len = if (self_name) |sn| sn.len else 0,
        .arity = expectedArgumentCount(fnode.params),
        .flags_bits = @bitCast(flags),
    };
}

fn skipWsCommentsBackward(src: []const u8, pos_in: usize) usize {
    var p = pos_in;
    while (p > 0) {
        const c = src[p - 1];
        if (c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0B or c == 0x0C) {
            p -= 1;
            continue;
        }
        if (p >= 2 and src[p - 2] == '*' and src[p - 1] == '/') {
            var q = p - 2;
            while (q >= 2) : (q -= 1) {
                if (src[q - 2] == '/' and src[q - 1] == '*') {
                    p = q - 2;
                    break;
                }
            } else break;
            continue;
        }
        break;
    }
    return p;
}

fn isIdentOrNumByte(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or
        c == '_' or c == '$' or c == '#' or c == '.' or c >= 0x80;
}

fn hasWordBefore(src: []const u8, end_pos: usize, word: []const u8) bool {
    if (end_pos < word.len) return false;
    const start_pos = end_pos - word.len;
    if (!std.mem.eql(u8, src[start_pos..end_pos], word)) return false;
    if (start_pos > 0 and isIdentOrNumByte(src[start_pos - 1])) return false;
    return true;
}

fn findMethodStart(src: []const u8, paren_pos: usize, fnode: *const zfunctions.FunctionNode, fn_name: []const u8) usize {
    var p = skipWsCommentsBackward(src, paren_pos);
    if (p == 0) return paren_pos;
    if (src[p - 1] == ']') {
        var depth: i32 = 1;
        p -= 1;
        while (p > 0 and depth > 0) {
            p -= 1;
            const c = src[p];
            if (c == '"' or c == '\'') {
                const quote = c;
                while (p > 0) {
                    p -= 1;
                    if (src[p] == quote) {
                        var bs: usize = 0;
                        var k = p;
                        while (k > 0 and src[k - 1] == '\\') {
                            bs += 1;
                            k -= 1;
                        }
                        if (bs % 2 == 0) break;
                    }
                }
            } else if (c == '/' and p > 0 and src[p - 1] == '*') {
                p -= 1;
                while (p >= 2) : (p -= 1) {
                    if (src[p - 2] == '/' and src[p - 1] == '*') {
                        p -= 2;
                        break;
                    }
                }
            } else if (c == ']') {
                depth += 1;
            } else if (c == '[') {
                depth -= 1;
            }
        }
    } else if (src[p - 1] == '"' or src[p - 1] == '\'') {
        const quote = src[p - 1];
        p -= 1;
        while (p > 0) {
            p -= 1;
            if (src[p] == quote) {
                var bs: usize = 0;
                var k = p;
                while (k > 0 and src[k - 1] == '\\') {
                    bs += 1;
                    k -= 1;
                }
                if (bs % 2 == 0) break;
            }
        }
    } else {
        while (p > 0 and isIdentOrNumByte(src[p - 1])) {
            p -= 1;
        }
    }

    if (fnode.is_generator) {
        const q = skipWsCommentsBackward(src, p);
        if (q > 0 and src[q - 1] == '*') p = q - 1;
    }
    if (fnode.is_async) {
        const q = skipWsCommentsBackward(src, p);
        if (hasWordBefore(src, q, "async")) p = q - 5;
    }
    if (!fnode.is_generator and !fnode.is_async) {
        if (std.mem.startsWith(u8, fn_name, "get ")) {
            const q = skipWsCommentsBackward(src, p);
            if (hasWordBefore(src, q, "get")) p = q - 3;
        } else if (std.mem.startsWith(u8, fn_name, "set ")) {
            const q = skipWsCommentsBackward(src, p);
            if (hasWordBefore(src, q, "set")) p = q - 3;
        }
    }
    return p;
}

pub export fn zfe_fn_source_span(
    fn_h: *const abi_fe.FeFn,
    src_ptr: ?[*]const u8,
    src_len: usize,
    fn_name_ptr: ?[*]const u8,
    fn_name_len: usize,
) callconv(.c) abi_fe.FeSpan {
    const fnode: *const zfunctions.FunctionNode = @ptrCast(@alignCast(fn_h));
    const src: []const u8 = if (src_ptr) |p| p[0..src_len] else "";
    const fn_name: []const u8 = if (fn_name_ptr) |p| p[0..fn_name_len] else "";
    if (fnode.end <= src.len and fnode.start <= fnode.end) {
        var start_pos = fnode.start;
        if (fnode.kind == .method and start_pos < src.len and src[start_pos] == '(') {
            start_pos = findMethodStart(src, start_pos, fnode, fn_name);
        } else if (fnode.is_async and !std.mem.startsWith(u8, src[start_pos..], "async")) {
            const q = skipWsCommentsBackward(src, start_pos);
            if (hasWordBefore(src, q, "async")) start_pos = q - 5;
        }
        return .{ .start = start_pos, .end = fnode.end, .valid = 1 };
    }
    return .{};
}

// ===== Private identifier & strict mode early-error normalization =====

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

fn normalizePrivateInProgramMode(allocator: Allocator, source: []const u8, stmts: []const *zstatements.Statement, strict: bool) anyerror!void {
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
    const body_strict = fnode.body == .block and scope_analyzer.hasUseStrict(fnode.body.block.data.block);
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

fn normalizePrivateInNodeMode(allocator: Allocator, source: []const u8, node: *zparser.Node, strict: bool) anyerror!void {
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

fn validatePrivateIdentifiersInFunction(ast_alloc: Allocator, scratch_alloc: Allocator, fnode: *const zfunctions.FunctionNode) anyerror!bool {
    var declared: std.StringHashMapUnmanaged(void) = .empty;
    defer declared.deinit(scratch_alloc);
    for (fnode.params.items) |param| {
        if (!try validatePrivateInPattern(ast_alloc, scratch_alloc, param.pattern, &declared)) return false;
        if (param.default) |d| if (!try validatePrivateInNode(ast_alloc, scratch_alloc, d, &declared)) return false;
    }
    if (fnode.params.rest) |r| if (!try validatePrivateInPattern(ast_alloc, scratch_alloc, r, &declared)) return false;
    return switch (fnode.body) {
        .block => |b| validatePrivateInStatement(ast_alloc, scratch_alloc, b, &declared),
        .expression => |e| validatePrivateInNode(ast_alloc, scratch_alloc, e, &declared),
    };
}

fn validatePrivateInPattern(ast_alloc: Allocator, scratch_alloc: Allocator, pattern: *const zstatements.BindingPattern, declared: *const std.StringHashMapUnmanaged(void)) anyerror!bool {
    switch (pattern.*) {
        .identifier => return true,
        .array => |arr| {
            for (arr.elements) |maybe_el| if (maybe_el) |el| {
                if (!try validatePrivateInPattern(ast_alloc, scratch_alloc, el.pattern, declared)) return false;
                if (el.default) |d| if (!try validatePrivateInNode(ast_alloc, scratch_alloc, d, declared)) return false;
            };
            if (arr.rest) |r| if (!try validatePrivateInPattern(ast_alloc, scratch_alloc, r, declared)) return false;
            return true;
        },
        .object => |obj| {
            for (obj.properties) |p| {
                if (p.computed_key) |ck| if (!try validatePrivateInNode(ast_alloc, scratch_alloc, ck, declared)) return false;
                if (!try validatePrivateInPattern(ast_alloc, scratch_alloc, p.value, declared)) return false;
                if (p.default) |d| if (!try validatePrivateInNode(ast_alloc, scratch_alloc, d, declared)) return false;
            }
            return true;
        },
    }
}

fn validatePrivateInClass(ast_alloc: Allocator, scratch_alloc: Allocator, cnode: *const zfunctions.ClassNode, outer_declared: *const std.StringHashMapUnmanaged(void)) anyerror!bool {
    for (cnode.decorators) |dec| if (!try validatePrivateInNode(ast_alloc, scratch_alloc, dec, outer_declared)) return false;
    if (cnode.superclass) |sc| if (!try validatePrivateInNode(ast_alloc, scratch_alloc, sc, outer_declared)) return false;
    var inner_declared = try outer_declared.clone(scratch_alloc);
    defer inner_declared.deinit(scratch_alloc);
    for (cnode.elements) |el| {
        if (el.key == .private) {
            const raw = el.key.private;
            const with_hash = if (raw.len > 0 and raw[0] == '#') raw else try std.fmt.allocPrint(ast_alloc, "#{s}", .{raw});
            try inner_declared.put(scratch_alloc, with_hash, {});
        }
    }
    for (cnode.elements) |el| {
        for (el.decorators) |dec| if (!try validatePrivateInNode(ast_alloc, scratch_alloc, dec, &inner_declared)) return false;
        if (el.key == .computed) {
            if (!try validatePrivateInNode(ast_alloc, scratch_alloc, el.key.computed, &inner_declared)) return false;
        }
        if (el.function) |fn_node| {
            for (fn_node.params.items) |param| {
                if (!try validatePrivateInPattern(ast_alloc, scratch_alloc, param.pattern, &inner_declared)) return false;
                if (param.default) |d| if (!try validatePrivateInNode(ast_alloc, scratch_alloc, d, &inner_declared)) return false;
            }
            if (fn_node.params.rest) |r| if (!try validatePrivateInPattern(ast_alloc, scratch_alloc, r, &inner_declared)) return false;
            switch (fn_node.body) {
                .block => |b| if (!try validatePrivateInStatement(ast_alloc, scratch_alloc, b, &inner_declared)) return false,
                .expression => |e| if (!try validatePrivateInNode(ast_alloc, scratch_alloc, e, &inner_declared)) return false,
            }
        }
        if (el.value) |vexpr| if (!try validatePrivateInNode(ast_alloc, scratch_alloc, vexpr, &inner_declared)) return false;
    }
    return true;
}

fn validatePrivateInStatement(ast_alloc: Allocator, scratch_alloc: Allocator, stmt: *const zstatements.Statement, declared: *const std.StringHashMapUnmanaged(void)) anyerror!bool {
    switch (stmt.data) {
        .empty, .continue_stmt, .break_stmt, .debugger, .import_decl => return true,
        .expr_stmt, .throw_stmt => |e| return validatePrivateInNode(ast_alloc, scratch_alloc, e, declared),
        .return_stmt => |maybe_e| return if (maybe_e) |e| validatePrivateInNode(ast_alloc, scratch_alloc, e, declared) else true,
        .block => |stmts| {
            for (stmts) |s| if (!try validatePrivateInStatement(ast_alloc, scratch_alloc, s, declared)) return false;
            return true;
        },
        .variable => |v| {
            for (v.declarators) |decl| {
                if (!try validatePrivateInPattern(ast_alloc, scratch_alloc, decl.pattern, declared)) return false;
                if (decl.init) |init| if (!try validatePrivateInNode(ast_alloc, scratch_alloc, init, declared)) return false;
            }
            return true;
        },
        .if_stmt => |s| {
            if (!try validatePrivateInNode(ast_alloc, scratch_alloc, s.test_expr, declared)) return false;
            if (!try validatePrivateInStatement(ast_alloc, scratch_alloc, s.consequent, declared)) return false;
            if (s.alternate) |alt| if (!try validatePrivateInStatement(ast_alloc, scratch_alloc, alt, declared)) return false;
            return true;
        },
        .while_stmt => |s| return (try validatePrivateInNode(ast_alloc, scratch_alloc, s.test_expr, declared)) and (try validatePrivateInStatement(ast_alloc, scratch_alloc, s.body, declared)),
        .do_while => |s| return (try validatePrivateInStatement(ast_alloc, scratch_alloc, s.body, declared)) and (try validatePrivateInNode(ast_alloc, scratch_alloc, s.test_expr, declared)),
        .for_stmt => |s| {
            switch (s.head) {
                .c_style => |h| {
                    if (h.init) |ic| switch (ic) {
                        .decl => |d| for (d.declarators) |decl| {
                            if (!try validatePrivateInPattern(ast_alloc, scratch_alloc, decl.pattern, declared)) return false;
                            if (decl.init) |init| if (!try validatePrivateInNode(ast_alloc, scratch_alloc, init, declared)) return false;
                        },
                        .expr => |e| if (!try validatePrivateInNode(ast_alloc, scratch_alloc, e, declared)) return false,
                    };
                    if (h.test_expr) |te| if (!try validatePrivateInNode(ast_alloc, scratch_alloc, te, declared)) return false;
                    if (h.update) |up| if (!try validatePrivateInNode(ast_alloc, scratch_alloc, up, declared)) return false;
                },
                .for_in => |h| {
                    switch (h.binding) {
                        .declared => |d| if (!try validatePrivateInPattern(ast_alloc, scratch_alloc, d.pattern, declared)) return false,
                        .existing => {},
                        .existing_pattern => |e| if (!try validatePrivateInNode(ast_alloc, scratch_alloc, e, declared)) return false,
                    }
                    if (!try validatePrivateInNode(ast_alloc, scratch_alloc, h.object, declared)) return false;
                },
                .for_of => |h| {
                    switch (h.binding) {
                        .declared => |d| if (!try validatePrivateInPattern(ast_alloc, scratch_alloc, d.pattern, declared)) return false,
                        .existing => {},
                        .existing_pattern => |e| if (!try validatePrivateInNode(ast_alloc, scratch_alloc, e, declared)) return false,
                    }
                    if (!try validatePrivateInNode(ast_alloc, scratch_alloc, h.iterable, declared)) return false;
                },
            }
            return validatePrivateInStatement(ast_alloc, scratch_alloc, s.body, declared);
        },
        .labelled => |s| return validatePrivateInStatement(ast_alloc, scratch_alloc, s.body, declared),
        .try_stmt => |s| {
            if (!try validatePrivateInStatement(ast_alloc, scratch_alloc, s.block, declared)) return false;
            if (s.handler) |h| {
                if (h.param) |p| if (!try validatePrivateInPattern(ast_alloc, scratch_alloc, p, declared)) return false;
                if (!try validatePrivateInStatement(ast_alloc, scratch_alloc, h.body, declared)) return false;
            }
            if (s.finalizer) |fin| if (!try validatePrivateInStatement(ast_alloc, scratch_alloc, fin, declared)) return false;
            return true;
        },
        .switch_stmt => |s| {
            if (!try validatePrivateInNode(ast_alloc, scratch_alloc, s.discriminant, declared)) return false;
            for (s.cases) |c| {
                if (c.test_expr) |te| if (!try validatePrivateInNode(ast_alloc, scratch_alloc, te, declared)) return false;
                for (c.consequent) |cs| if (!try validatePrivateInStatement(ast_alloc, scratch_alloc, cs, declared)) return false;
            }
            return true;
        },
        .with_stmt => |s| return (try validatePrivateInNode(ast_alloc, scratch_alloc, s.object, declared)) and (try validatePrivateInStatement(ast_alloc, scratch_alloc, s.body, declared)),
        .function_declaration => |ptr| {
            const fn_node = zfunctions.asFunctionNode(ptr);
            for (fn_node.params.items) |param| {
                if (!try validatePrivateInPattern(ast_alloc, scratch_alloc, param.pattern, declared)) return false;
                if (param.default) |d| if (!try validatePrivateInNode(ast_alloc, scratch_alloc, d, declared)) return false;
            }
            if (fn_node.params.rest) |r| if (!try validatePrivateInPattern(ast_alloc, scratch_alloc, r, declared)) return false;
            return switch (fn_node.body) {
                .block => |b| validatePrivateInStatement(ast_alloc, scratch_alloc, b, declared),
                .expression => |e| validatePrivateInNode(ast_alloc, scratch_alloc, e, declared),
            };
        },
        .class_declaration => |ptr| return validatePrivateInClass(ast_alloc, scratch_alloc, zfunctions.asClassNode(ptr), declared),
        .export_decl => |e| return switch (e) {
            .declaration => |inner| validatePrivateInStatement(ast_alloc, scratch_alloc, inner, declared),
            .default => |expr| validatePrivateInNode(ast_alloc, scratch_alloc, expr, declared),
            .named, .all => true,
        },
    }
}

fn validatePrivateInNode(ast_alloc: Allocator, scratch_alloc: Allocator, node: *const zparser.Node, declared: *const std.StringHashMapUnmanaged(void)) anyerror!bool {
    switch (node.data) {
        .identifier => |name| {
            if (name.len > 0 and name[0] == '#') {
                return declared.contains(name);
            }
            return true;
        },
        .template_literal => |t| {
            for (t.expressions) |e| if (!try validatePrivateInNode(ast_alloc, scratch_alloc, e, declared)) return false;
            return true;
        },
        .tagged_template => |t| {
            if (!try validatePrivateInNode(ast_alloc, scratch_alloc, t.tag, declared)) return false;
            for (t.expressions) |e| if (!try validatePrivateInNode(ast_alloc, scratch_alloc, e, declared)) return false;
            return true;
        },
        .array_literal => |items| {
            for (items) |maybe_e| if (maybe_e) |e| if (!try validatePrivateInNode(ast_alloc, scratch_alloc, e, declared)) return false;
            return true;
        },
        .object_literal => |items| {
            for (items) |item| switch (item) {
                .spread => |e| if (!try validatePrivateInNode(ast_alloc, scratch_alloc, e, declared)) return false,
                .property => |p| {
                    if (p.computed) if (!try validatePrivateInNode(ast_alloc, scratch_alloc, p.key, declared)) return false;
                    if (!try validatePrivateInNode(ast_alloc, scratch_alloc, p.value, declared)) return false;
                },
            };
            return true;
        },
        .spread, .paren, .await_expr => |op| return validatePrivateInNode(ast_alloc, scratch_alloc, op, declared),
        .unary => |u| return validatePrivateInNode(ast_alloc, scratch_alloc, u.operand, declared),
        .binary => |b| return (try validatePrivateInNode(ast_alloc, scratch_alloc, b.left, declared)) and (try validatePrivateInNode(ast_alloc, scratch_alloc, b.right, declared)),
        .logical => |l| return (try validatePrivateInNode(ast_alloc, scratch_alloc, l.left, declared)) and (try validatePrivateInNode(ast_alloc, scratch_alloc, l.right, declared)),
        .assignment => |a| return (try validatePrivateInNode(ast_alloc, scratch_alloc, a.target, declared)) and (try validatePrivateInNode(ast_alloc, scratch_alloc, a.value, declared)),
        .conditional => |c| return (try validatePrivateInNode(ast_alloc, scratch_alloc, c.test_expr, declared)) and (try validatePrivateInNode(ast_alloc, scratch_alloc, c.consequent, declared)) and (try validatePrivateInNode(ast_alloc, scratch_alloc, c.alternate, declared)),
        .sequence => |items| {
            for (items) |e| if (!try validatePrivateInNode(ast_alloc, scratch_alloc, e, declared)) return false;
            return true;
        },
        .call => |c| {
            if (!try validatePrivateInNode(ast_alloc, scratch_alloc, c.callee, declared)) return false;
            for (c.args) |a| if (!try validatePrivateInNode(ast_alloc, scratch_alloc, a, declared)) return false;
            return true;
        },
        .new_expr => |n| {
            if (!try validatePrivateInNode(ast_alloc, scratch_alloc, n.callee, declared)) return false;
            if (n.args) |args| for (args) |a| if (!try validatePrivateInNode(ast_alloc, scratch_alloc, a, declared)) return false;
            return true;
        },
        .member => |m| {
            if (!try validatePrivateInNode(ast_alloc, scratch_alloc, m.object, declared)) return false;
            return validatePrivateInNode(ast_alloc, scratch_alloc, m.property, declared);
        },
        .function_like => |ptr| {
            const fn_node = zfunctions.asFunctionNode(ptr);
            for (fn_node.params.items) |param| {
                if (!try validatePrivateInPattern(ast_alloc, scratch_alloc, param.pattern, declared)) return false;
                if (param.default) |d| if (!try validatePrivateInNode(ast_alloc, scratch_alloc, d, declared)) return false;
            }
            if (fn_node.params.rest) |r| if (!try validatePrivateInPattern(ast_alloc, scratch_alloc, r, declared)) return false;
            return switch (fn_node.body) {
                .block => |b| validatePrivateInStatement(ast_alloc, scratch_alloc, b, declared),
                .expression => |e| validatePrivateInNode(ast_alloc, scratch_alloc, e, declared),
            };
        },
        .class_like => |ptr| return validatePrivateInClass(ast_alloc, scratch_alloc, zfunctions.asClassNode(ptr), declared),
        .yield_expr => |y| return if (y.argument) |a| validatePrivateInNode(ast_alloc, scratch_alloc, a, declared) else true,
        .import_call => |ic| return (try validatePrivateInNode(ast_alloc, scratch_alloc, ic.specifier, declared)) and (if (ic.options) |o| try validatePrivateInNode(ast_alloc, scratch_alloc, o, declared) else true),
        .number_literal, .bigint_literal, .string_literal, .boolean_literal, .null_literal, .regex_literal, .this_expr, .super_expr, .new_target, .import_meta => return true,
    }
}

pub export fn zfe_parse_dynamic_function(
    ast_za: *const abi_value.ZIntAlloc,
    scratch_za: *const abi_value.ZIntAlloc,
    src_ptr: [*]const u8,
    src_len: usize,
    out_fn: *?*const abi_fe.FeFn,
    out_err_ptr: *?[*]const u8,
    out_err_len: *usize,
) callconv(.c) abi_fe.FeDynFnStatus {
    const ast_alloc = allocatorFromZInt(ast_za);
    const scratch_alloc = allocatorFromZInt(scratch_za);
    const src = src_ptr[0..src_len];

    const parser = zfunctions.Parser.init(ast_alloc, src) catch |err| {
        if (err == error.OutOfMemory) return .out_of_memory;
        return .invalid_source;
    };
    const node = parser.parseExpression() catch |err| {
        if (err == error.OutOfMemory) return .out_of_memory;
        const ename = @errorName(err);
        out_err_ptr.* = ename.ptr;
        out_err_len.* = ename.len;
        return .parse_error;
    };
    normalizePrivateInNodeMode(ast_alloc, src, node, false) catch |err| switch (err) {
        error.InvalidOctalLiteral => return .octal_literal,
        error.InvalidStrictAssignment => return .strict_assignment,
        error.OutOfMemory => return .out_of_memory,
        else => return .invalid_source,
    };
    const fnode_ptr = switch (node.data) {
        .paren => |inner| switch (inner.data) {
            .function_like => |ptr| ptr,
            else => return .invalid_source,
        },
        else => return .invalid_source,
    };
    const fnode = zfunctions.asFunctionNode(fnode_ptr);
    const valid_priv = validatePrivateIdentifiersInFunction(ast_alloc, scratch_alloc, fnode) catch |err| {
        if (err == error.OutOfMemory) return .out_of_memory;
        return .invalid_private;
    };
    if (!valid_priv) return .invalid_private;

    out_fn.* = @ptrCast(fnode);
    return .ok;
}
