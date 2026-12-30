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

// ===== Program parsing, ASI preprocessing, early-error validation & hoisting extraction =====

const ProgramBox = struct {
    source: []const u8,
    stmts: []const *zstatements.Statement,
    has_use_strict: bool,
    is_module: bool,
};

fn preprocessSource(allocator: Allocator, source: []const u8) ![]const u8 {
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

fn tryInsertDoWhileAsi(allocator: Allocator, source: []const u8, offending_start: usize) !?[]const u8 {
    if (offending_start == 0 or offending_start > source.len) return null;
    if (std.mem.indexOf(u8, source[0..offending_start], "do") == null) return null;
    var p = offending_start;
    while (p > 0 and (source[p - 1] == ' ' or source[p - 1] == '\t' or source[p - 1] == 0x0B or source[p - 1] == 0x0C)) : (p -= 1) {}
    if (p == 0 or source[p - 1] != ')') return null;
    const rparen_idx = p - 1;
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

const ParsedRaw = struct {
    source: []const u8,
    program: []const *zstatements.Statement,
};

fn parseProgramInternal(allocator: Allocator, source_in: []const u8, stack_limit: usize, new_target_allowed: ?bool, is_module: bool) !ParsedRaw {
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

fn validateTopLevelFlow(stmt: *const zstatements.Statement, in_loop: bool, in_switch: bool) error{InvalidFlow}!void {
    switch (stmt.data) {
        .return_stmt => return error.InvalidFlow,
        .continue_stmt => if (!in_loop) return error.InvalidFlow,
        .break_stmt => |label| if (!in_loop and !in_switch and label == null) return error.InvalidFlow,
        .block => |stmts| for (stmts) |s| try validateTopLevelFlow(s, in_loop, in_switch),
        .if_stmt => |s| {
            try validateTopLevelFlow(s.consequent, in_loop, in_switch);
            if (s.alternate) |alt| try validateTopLevelFlow(alt, in_loop, in_switch);
        },
        .while_stmt => |s| try validateTopLevelFlow(s.body, true, in_switch),
        .do_while => |s| try validateTopLevelFlow(s.body, true, in_switch),
        .for_stmt => |s| try validateTopLevelFlow(s.body, true, in_switch),
        .switch_stmt => |s| for (s.cases) |c| for (c.consequent) |cs| try validateTopLevelFlow(cs, in_loop, true),
        .try_stmt => |s| {
            try validateTopLevelFlow(s.block, in_loop, in_switch);
            if (s.handler) |h| try validateTopLevelFlow(h.body, in_loop, in_switch);
            if (s.finalizer) |fin| try validateTopLevelFlow(fin, in_loop, in_switch);
        },
        .labelled => |s| try validateTopLevelFlow(s.body, in_loop, in_switch),
        .with_stmt => |s| try validateTopLevelFlow(s.body, in_loop, in_switch),
        else => {},
    }
}

const EvalValidFlags = struct {
    allow_arguments: bool,
    allow_super_call: bool,
    allow_super_property: bool,
    allow_new_target: bool = true,
};

const EvalValidError = error{
    InvalidArguments,
    InvalidSuperCall,
    InvalidSuperProperty,
    InvalidNewTarget,
};

fn validateEvalPattern(pattern: *const zstatements.BindingPattern, flags: EvalValidFlags) EvalValidError!void {
    switch (pattern.*) {
        .identifier => {},
        .array => |arr| {
            for (arr.elements) |maybe_el| if (maybe_el) |el| {
                try validateEvalPattern(el.pattern, flags);
                if (el.default) |d| try validateEvalNode(d, flags);
            };
            if (arr.rest) |r| try validateEvalPattern(r, flags);
        },
        .object => |obj| {
            for (obj.properties) |p| {
                if (p.computed_key) |ck| try validateEvalNode(ck, flags);
                try validateEvalPattern(p.value, flags);
                if (p.default) |d| try validateEvalNode(d, flags);
            }
        },
    }
}

fn validateEvalFunction(fnode: *const zfunctions.FunctionNode, outer_flags: EvalValidFlags, force_super_call: bool, force_super_prop: bool) EvalValidError!void {
    const inner_flags: EvalValidFlags = if (fnode.kind == .arrow)
        outer_flags
    else
        .{
            .allow_arguments = true,
            .allow_super_call = force_super_call,
            .allow_super_property = force_super_prop or fnode.kind == .method,
        };
    for (fnode.params.items) |param| {
        try validateEvalPattern(param.pattern, inner_flags);
        if (param.default) |d| try validateEvalNode(d, inner_flags);
    }
    if (fnode.params.rest) |r| try validateEvalPattern(r, inner_flags);
    switch (fnode.body) {
        .block => |b| try validateEvalStatement(b, inner_flags),
        .expression => |e| try validateEvalNode(e, inner_flags),
    }
}

fn validateEvalClass(cnode: *const zfunctions.ClassNode, outer_flags: EvalValidFlags) EvalValidError!void {
    for (cnode.decorators) |dec| try validateEvalNode(dec, outer_flags);
    if (cnode.superclass) |sc| try validateEvalNode(sc, outer_flags);
    for (cnode.elements) |el| {
        for (el.decorators) |dec| try validateEvalNode(dec, outer_flags);
        if (el.key == .computed) try validateEvalNode(el.key.computed, outer_flags);
        if (el.kind == .static_block) {
            if (el.function) |fn_node| {
                const sb_flags = EvalValidFlags{ .allow_arguments = false, .allow_super_call = false, .allow_super_property = true };
                switch (fn_node.body) {
                    .block => |b| try validateEvalStatement(b, sb_flags),
                    .expression => |e| try validateEvalNode(e, sb_flags),
                }
            }
        } else if (el.kind == .field) {
            if (el.value) |vexpr| {
                try validateEvalNode(vexpr, .{ .allow_arguments = false, .allow_super_call = false, .allow_super_property = true });
            }
        } else if (el.function) |fn_node| {
            const is_ctor = !el.is_static and el.kind == .method and el.key == .ident and std.mem.eql(u8, el.key.ident, "constructor");
            try validateEvalFunction(fn_node, outer_flags, is_ctor and cnode.superclass != null, true);
        }
    }
}

fn validateEvalStatement(stmt: *const zstatements.Statement, flags: EvalValidFlags) EvalValidError!void {
    switch (stmt.data) {
        .empty, .continue_stmt, .break_stmt, .debugger, .import_decl => {},
        .expr_stmt, .throw_stmt => |e| try validateEvalNode(e, flags),
        .return_stmt => |maybe_e| if (maybe_e) |e| try validateEvalNode(e, flags),
        .block => |stmts| for (stmts) |s| try validateEvalStatement(s, flags),
        .variable => |v| for (v.declarators) |decl| {
            try validateEvalPattern(decl.pattern, flags);
            if (decl.init) |init| try validateEvalNode(init, flags);
        },
        .if_stmt => |s| {
            try validateEvalNode(s.test_expr, flags);
            try validateEvalStatement(s.consequent, flags);
            if (s.alternate) |alt| try validateEvalStatement(alt, flags);
        },
        .while_stmt => |s| {
            try validateEvalNode(s.test_expr, flags);
            try validateEvalStatement(s.body, flags);
        },
        .do_while => |s| {
            try validateEvalStatement(s.body, flags);
            try validateEvalNode(s.test_expr, flags);
        },
        .for_stmt => |s| {
            switch (s.head) {
                .c_style => |h| {
                    if (h.init) |ic| switch (ic) {
                        .decl => |d| for (d.declarators) |decl| {
                            try validateEvalPattern(decl.pattern, flags);
                            if (decl.init) |init| try validateEvalNode(init, flags);
                        },
                        .expr => |e| try validateEvalNode(e, flags),
                    };
                    if (h.test_expr) |te| try validateEvalNode(te, flags);
                    if (h.update) |up| try validateEvalNode(up, flags);
                },
                .for_in => |h| {
                    switch (h.binding) {
                        .declared => |d| try validateEvalPattern(d.pattern, flags),
                        .existing => |bn| if (!flags.allow_arguments and std.mem.eql(u8, bn.name, "arguments")) return error.InvalidArguments,
                        .existing_pattern => |e| try validateEvalNode(e, flags),
                    }
                    try validateEvalNode(h.object, flags);
                },
                .for_of => |h| {
                    switch (h.binding) {
                        .declared => |d| try validateEvalPattern(d.pattern, flags),
                        .existing => |bn| if (!flags.allow_arguments and std.mem.eql(u8, bn.name, "arguments")) return error.InvalidArguments,
                        .existing_pattern => |e| try validateEvalNode(e, flags),
                    }
                    try validateEvalNode(h.iterable, flags);
                },
            }
            try validateEvalStatement(s.body, flags);
        },
        .labelled => |s| try validateEvalStatement(s.body, flags),
        .try_stmt => |s| {
            try validateEvalStatement(s.block, flags);
            if (s.handler) |h| {
                if (h.param) |p| try validateEvalPattern(p, flags);
                try validateEvalStatement(h.body, flags);
            }
            if (s.finalizer) |fin| try validateEvalStatement(fin, flags);
        },
        .switch_stmt => |s| {
            try validateEvalNode(s.discriminant, flags);
            for (s.cases) |c| {
                if (c.test_expr) |te| try validateEvalNode(te, flags);
                for (c.consequent) |cs| try validateEvalStatement(cs, flags);
            }
        },
        .with_stmt => |s| {
            try validateEvalNode(s.object, flags);
            try validateEvalStatement(s.body, flags);
        },
        .function_declaration => |ptr| try validateEvalFunction(zfunctions.asFunctionNode(ptr), flags, false, false),
        .class_declaration => |ptr| try validateEvalClass(zfunctions.asClassNode(ptr), flags),
        .export_decl => |e| switch (e) {
            .declaration => |inner| try validateEvalStatement(inner, flags),
            .default => |expr| try validateEvalNode(expr, flags),
            .named, .all => {},
        },
    }
}

fn validateEvalNode(node: *const zparser.Node, flags: EvalValidFlags) EvalValidError!void {
    switch (node.data) {
        .identifier => |name| {
            if (!flags.allow_arguments and std.mem.eql(u8, name, "arguments")) {
                return error.InvalidArguments;
            }
        },
        .super_expr => {
            if (!flags.allow_super_property and !flags.allow_super_call) {
                return error.InvalidSuperProperty;
            }
        },
        .template_literal => |t| for (t.expressions) |e| try validateEvalNode(e, flags),
        .tagged_template => |t| {
            try validateEvalNode(t.tag, flags);
            for (t.expressions) |e| try validateEvalNode(e, flags);
        },
        .array_literal => |items| for (items) |maybe_e| if (maybe_e) |e| try validateEvalNode(e, flags),
        .object_literal => |items| for (items) |item| switch (item) {
            .spread => |e| try validateEvalNode(e, flags),
            .property => |p| {
                if (p.computed) try validateEvalNode(p.key, flags);
                try validateEvalNode(p.value, flags);
            },
        },
        .spread, .paren, .await_expr => |op| try validateEvalNode(op, flags),
        .unary => |u| try validateEvalNode(u.operand, flags),
        .binary => |b| {
            try validateEvalNode(b.left, flags);
            try validateEvalNode(b.right, flags);
        },
        .logical => |l| {
            try validateEvalNode(l.left, flags);
            try validateEvalNode(l.right, flags);
        },
        .assignment => |a| {
            try validateEvalNode(a.target, flags);
            try validateEvalNode(a.value, flags);
        },
        .conditional => |c| {
            try validateEvalNode(c.test_expr, flags);
            try validateEvalNode(c.consequent, flags);
            try validateEvalNode(c.alternate, flags);
        },
        .sequence => |items| for (items) |e| try validateEvalNode(e, flags),
        .call => |c| {
            if (c.callee.data == .super_expr) {
                if (!flags.allow_super_call) return error.InvalidSuperCall;
            } else {
                try validateEvalNode(c.callee, flags);
            }
            for (c.args) |a| try validateEvalNode(a, flags);
        },
        .new_expr => |n| {
            try validateEvalNode(n.callee, flags);
            if (n.args) |args| for (args) |a| try validateEvalNode(a, flags);
        },
        .member => |m| {
            if (m.object.data == .super_expr) {
                if (!flags.allow_super_property) return error.InvalidSuperProperty;
            } else {
                try validateEvalNode(m.object, flags);
            }
            if (m.computed) try validateEvalNode(m.property, flags);
        },
        .function_like => |ptr| try validateEvalFunction(zfunctions.asFunctionNode(ptr), flags, false, false),
        .class_like => |ptr| try validateEvalClass(zfunctions.asClassNode(ptr), flags),
        .yield_expr => |y| if (y.argument) |a| try validateEvalNode(a, flags),
        .import_call => |ic| {
            try validateEvalNode(ic.specifier, flags);
            if (ic.options) |o| try validateEvalNode(o, flags);
        },
        .new_target => if (!flags.allow_new_target) return error.InvalidNewTarget,
        .number_literal, .bigint_literal, .string_literal, .boolean_literal, .null_literal, .regex_literal, .this_expr, .import_meta => {},
    }
}

pub export fn zfe_parse_program(
    ast_za: *const abi_value.ZIntAlloc,
    scratch_za: *const abi_value.ZIntAlloc,
    src_ptr: ?[*]const u8,
    src_len: usize,
    opts: *const abi_fe.FeParseOptions,
    out_prog: *?*const abi_fe.FeProgram,
    out_info: *abi_fe.FeProgramInfo,
) callconv(.c) abi_fe.FeParseStatus {
    const ast_alloc = allocatorFromZInt(ast_za);
    const scratch_alloc = allocatorFromZInt(scratch_za);
    const src_in: []const u8 = if (src_ptr) |p| p[0..src_len] else "";
    const nta: ?bool = switch (opts.new_target_mode) {
        1 => false,
        2 => true,
        else => null,
    };
    const parsed = parseProgramInternal(ast_alloc, src_in, opts.stack_limit, nta, opts.is_module != 0) catch |err| {
        return switch (err) {
            error.OutOfMemory => .out_of_memory,
            error.MaxNestingDepthExceeded => .max_nesting_depth,
            error.UnexpectedToken => .unexpected_token,
            error.MissingSemicolon => .missing_semicolon,
            else => .syntax_error,
        };
    };

    const has_use_strict = scope_analyzer.hasUseStrict(parsed.program);
    var has_mod_syntax = false;
    for (parsed.program) |stmt| {
        if (stmt.data == .import_decl or stmt.data == .export_decl) {
            has_mod_syntax = true;
            break;
        }
    }
    const effective_is_module = (opts.is_module != 0) or (opts.auto_detect_module != 0 and has_mod_syntax);
    out_info.* = .{
        .source_ptr = if (parsed.source.len > 0) parsed.source.ptr else null,
        .source_len = parsed.source.len,
        .stmts = .{
            .ptr = @ptrCast(parsed.program.ptr),
            .len = parsed.program.len,
        },
        .has_use_strict = @intFromBool(has_use_strict),
        .is_module = @intFromBool(effective_is_module),
    };

    const effective_strict = (opts.outer_strict != 0) or effective_is_module or has_use_strict;
    normalizePrivateInProgramMode(ast_alloc, parsed.source, parsed.program, effective_strict) catch |err| {
        return switch (err) {
            error.InvalidOctalLiteral => .octal_literal,
            error.InvalidStrictAssignment => .strict_assignment,
            error.OutOfMemory => .out_of_memory,
            else => .syntax_error,
        };
    };

    if (opts.validate_privates != 0 or (opts.auto_detect_module != 0 and effective_is_module)) {
        var declared_privates: std.StringHashMapUnmanaged(void) = .empty;
        defer declared_privates.deinit(scratch_alloc);
        if (opts.allowed_privates_ptr) |ap_ptr| {
            for (ap_ptr[0..opts.allowed_privates_len]) |fs| {
                const pn = fs.slice();
                const with_hash = if (pn.len > 0 and pn[0] == '#')
                    pn
                else
                    std.fmt.allocPrint(ast_alloc, "#{s}", .{pn}) catch return .out_of_memory;
                declared_privates.put(scratch_alloc, with_hash, {}) catch return .out_of_memory;
            }
        }
        for (parsed.program) |stmt| {
            const ok = validatePrivateInStatement(ast_alloc, scratch_alloc, stmt, &declared_privates) catch |err| {
                return if (err == error.OutOfMemory) .out_of_memory else .undeclared_private;
            };
            if (!ok) return .undeclared_private;
        }
    }

    if (opts.validate_top_flow != 0) {
        for (parsed.program) |stmt| {
            validateTopLevelFlow(stmt, false, false) catch return .illegal_flow;
        }
    }

    if (opts.validate_eval_flags != 0) {
        const flags = EvalValidFlags{
            .allow_arguments = opts.allow_arguments != 0,
            .allow_super_call = opts.allow_super_call != 0,
            .allow_super_property = opts.allow_super_property != 0,
            .allow_new_target = opts.allow_new_target != 0,
        };
        for (parsed.program) |stmt| {
            validateEvalStatement(stmt, flags) catch |err| {
                return switch (err) {
                    error.InvalidArguments => .invalid_arguments,
                    error.InvalidSuperCall => .invalid_super_call,
                    error.InvalidSuperProperty => .invalid_super_property,
                    error.InvalidNewTarget => .invalid_new_target,
                };
            };
        }
    }

    const box = ast_alloc.create(ProgramBox) catch return .out_of_memory;
    box.* = .{
        .source = parsed.source,
        .stmts = parsed.program,
        .has_use_strict = has_use_strict,
        .is_module = effective_is_module,
    };
    out_prog.* = @ptrCast(box);
    return .ok;
}

pub export fn zfe_program_stmts(prog_h: *const abi_fe.FeProgram) callconv(.c) abi_fe.FeStmtSlice {
    const box: *const ProgramBox = @ptrCast(@alignCast(prog_h));
    return .{
        .ptr = @ptrCast(box.stmts.ptr),
        .len = box.stmts.len,
    };
}

pub export fn zfe_program_stmt_count(prog_h: *const abi_fe.FeProgram) callconv(.c) usize {
    const box: *const ProgramBox = @ptrCast(@alignCast(prog_h));
    return box.stmts.len;
}

pub export fn zfe_program_stmt_slice(
    prog_h: *const abi_fe.FeProgram,
    idx: usize,
    out_kind: *abi_fe.FeStmtEvalKind,
) callconv(.c) abi_fe.FeStmtSlice {
    const box: *const ProgramBox = @ptrCast(@alignCast(prog_h));
    const stmt = box.stmts[idx];
    out_kind.* = switch (stmt.data) {
        .function_declaration => .skip_fn_decl,
        .variable, .empty, .class_declaration => .empty_completion,
        else => .value_completion,
    };
    const sub = box.stmts[idx .. idx + 1];
    return .{
        .ptr = @ptrCast(sub.ptr),
        .len = 1,
    };
}

const ExprStmtBuf = struct {
    stmt: zstatements.Statement,
    arr: [1]*const zstatements.Statement,
};

pub export fn zfe_init_expr_stmt_buf(
    expr_h: *const abi_fe.FeExpr,
    buf_ptr: [*]u8,
    buf_len: usize,
) callconv(.c) abi_fe.FeStmtSlice {
    comptime std.debug.assert(@sizeOf(ExprStmtBuf) <= 128 and @alignOf(ExprStmtBuf) <= 16);
    std.debug.assert(buf_len >= @sizeOf(ExprStmtBuf));
    const expr: *zparser.Node = @ptrCast(@alignCast(@constCast(expr_h)));
    const es: *ExprStmtBuf = @ptrCast(@alignCast(buf_ptr));
    es.stmt = .{
        .start = expr.start,
        .end = expr.end,
        .data = .{ .expr_stmt = expr },
    };
    es.arr = .{&es.stmt};
    return .{
        .ptr = @ptrCast(&es.arr),
        .len = 1,
    };
}

fn appendHoistedVarPattern(
    alloc: Allocator,
    pat: *const zstatements.BindingPattern,
    in_we: bool,
    list: *std.ArrayList(abi_fe.FeHoistedVar),
) !void {
    switch (pat.*) {
        .identifier => |id| try list.append(alloc, .{
            .name_ptr = if (id.name.len > 0) id.name.ptr else null,
            .name_len = id.name.len,
            .is_obj_rest = 0,
            .in_with_or_export = @intFromBool(in_we),
        }),
        .array => |arr| {
            for (arr.elements) |maybe_el| if (maybe_el) |el| try appendHoistedVarPattern(alloc, el.pattern, in_we, list);
            if (arr.rest) |r| try appendHoistedVarPattern(alloc, r, in_we, list);
        },
        .object => |obj| {
            for (obj.properties) |p| try appendHoistedVarPattern(alloc, p.value, in_we, list);
            if (obj.rest) |r| try list.append(alloc, .{
                .name_ptr = if (r.name.len > 0) r.name.ptr else null,
                .name_len = r.name.len,
                .is_obj_rest = 1,
                .in_with_or_export = @intFromBool(in_we),
            });
        },
    }
}

fn collectHoistedVarsInStmt(
    alloc: Allocator,
    stmt: *const zstatements.Statement,
    in_we: bool,
    list: *std.ArrayList(abi_fe.FeHoistedVar),
) !void {
    switch (stmt.data) {
        .variable => |v| if (v.kind == .@"var") {
            for (v.declarators) |d| try appendHoistedVarPattern(alloc, d.pattern, in_we, list);
        },
        .block => |stmts| for (stmts) |s| try collectHoistedVarsInStmt(alloc, s, in_we, list),
        .if_stmt => |s| {
            try collectHoistedVarsInStmt(alloc, s.consequent, in_we, list);
            if (s.alternate) |alt| try collectHoistedVarsInStmt(alloc, alt, in_we, list);
        },
        .while_stmt => |s| try collectHoistedVarsInStmt(alloc, s.body, in_we, list),
        .do_while => |s| try collectHoistedVarsInStmt(alloc, s.body, in_we, list),
        .for_stmt => |s| {
            switch (s.head) {
                .c_style => |head| if (head.init) |ic| switch (ic) {
                    .decl => |d| if (d.kind == .@"var") for (d.declarators) |decl| try appendHoistedVarPattern(alloc, decl.pattern, in_we, list),
                    .expr => {},
                },
                .for_in => |head| switch (head.binding) {
                    .declared => |d| if (d.kind == .@"var") try appendHoistedVarPattern(alloc, d.pattern, in_we, list),
                    .existing, .existing_pattern => {},
                },
                .for_of => |head| switch (head.binding) {
                    .declared => |d| if (d.kind == .@"var") try appendHoistedVarPattern(alloc, d.pattern, in_we, list),
                    .existing, .existing_pattern => {},
                },
            }
            try collectHoistedVarsInStmt(alloc, s.body, in_we, list);
        },
        .labelled => |s| try collectHoistedVarsInStmt(alloc, s.body, in_we, list),
        .try_stmt => |s| {
            try collectHoistedVarsInStmt(alloc, s.block, in_we, list);
            if (s.handler) |h| try collectHoistedVarsInStmt(alloc, h.body, in_we, list);
            if (s.finalizer) |fin| try collectHoistedVarsInStmt(alloc, fin, in_we, list);
        },
        .switch_stmt => |s| for (s.cases) |case| for (case.consequent) |cs| try collectHoistedVarsInStmt(alloc, cs, in_we, list),
        .with_stmt => |s| try collectHoistedVarsInStmt(alloc, s.body, true, list),
        .export_decl => |e| switch (e) {
            .declaration => |inner| try collectHoistedVarsInStmt(alloc, inner, true, list),
            else => {},
        },
        else => {},
    }
}

fn appendDirectPatternDecls(
    alloc: Allocator,
    pat: *const zstatements.BindingPattern,
    kind: abi_fe.FeDirectDeclKind,
    is_const_like: bool,
    is_export: bool,
    list: *std.ArrayList(abi_fe.FeDirectDecl),
) !void {
    switch (pat.*) {
        .identifier => |id| try list.append(alloc, .{
            .name_ptr = if (id.name.len > 0) id.name.ptr else null,
            .name_len = id.name.len,
            .kind = kind,
            .is_const_like = @intFromBool(is_const_like),
            .is_export = @intFromBool(is_export),
        }),
        .array => |arr| {
            for (arr.elements) |maybe_el| if (maybe_el) |el| try appendDirectPatternDecls(alloc, el.pattern, kind, is_const_like, is_export, list);
            if (arr.rest) |r| try appendDirectPatternDecls(alloc, r, kind, is_const_like, is_export, list);
        },
        .object => |obj| {
            for (obj.properties) |p| try appendDirectPatternDecls(alloc, p.value, kind, is_const_like, is_export, list);
            if (obj.rest) |r| try list.append(alloc, .{
                .name_ptr = if (r.name.len > 0) r.name.ptr else null,
                .name_len = r.name.len,
                .kind = kind,
                .is_const_like = @intFromBool(is_const_like),
                .is_export = @intFromBool(is_export),
            });
        },
    }
}

fn collectDirectDeclsInStmt(
    alloc: Allocator,
    stmt: *const zstatements.Statement,
    is_export: bool,
    list: *std.ArrayList(abi_fe.FeDirectDecl),
) !void {
    switch (stmt.data) {
        .function_declaration => |ptr| {
            const fnode = zfunctions.asFunctionNode(ptr);
            const fname = fnode.kind.function_decl.name;
            try list.append(alloc, .{
                .name_ptr = if (fname.len > 0) fname.ptr else null,
                .name_len = fname.len,
                .fn_handle = @ptrCast(fnode),
                .kind = .func_decl,
                .is_export = @intFromBool(is_export),
            });
        },
        .variable => |v| {
            if (v.kind == .@"var") {
                for (v.declarators) |d| try appendDirectPatternDecls(alloc, d.pattern, .var_check, false, is_export, list);
            } else {
                const is_const_like = v.kind == .@"const" or v.kind == .using or v.kind == .await_using;
                for (v.declarators) |d| try appendDirectPatternDecls(alloc, d.pattern, .lex_binding, is_const_like, is_export, list);
            }
        },
        .class_declaration => |ptr| {
            const cname = zfunctions.asClassNode(ptr).name.?;
            try list.append(alloc, .{
                .name_ptr = if (cname.len > 0) cname.ptr else null,
                .name_len = cname.len,
                .kind = .class_decl,
                .is_export = @intFromBool(is_export),
            });
        },
        .export_decl => |e| switch (e) {
            .declaration => |inner| try collectDirectDeclsInStmt(alloc, inner, true, list),
            else => {},
        },
        else => {},
    }
}

fn appendEvalVarChecks(
    alloc: Allocator,
    pat: *const zstatements.BindingPattern,
    list: *std.ArrayList(abi_fe.FeEvalGlobalCheck),
) !void {
    switch (pat.*) {
        .identifier => |id| try list.append(alloc, .{
            .name_ptr = if (id.name.len > 0) id.name.ptr else null,
            .name_len = id.name.len,
            .is_func = 0,
        }),
        .array => |arr| {
            for (arr.elements) |maybe_el| if (maybe_el) |el| try appendEvalVarChecks(alloc, el.pattern, list);
            if (arr.rest) |r| try appendEvalVarChecks(alloc, r, list);
        },
        .object => |obj| {
            for (obj.properties) |p| try appendEvalVarChecks(alloc, p.value, list);
            if (obj.rest) |r| try list.append(alloc, .{
                .name_ptr = if (r.name.len > 0) r.name.ptr else null,
                .name_len = r.name.len,
                .is_func = 0,
            });
        },
    }
}

fn collectEvalGlobalChecksInStmt(
    alloc: Allocator,
    stmt: *const zstatements.Statement,
    list: *std.ArrayList(abi_fe.FeEvalGlobalCheck),
) !void {
    switch (stmt.data) {
        .function_declaration => |ptr| {
            const fname = zfunctions.asFunctionNode(ptr).kind.function_decl.name;
            try list.append(alloc, .{
                .name_ptr = if (fname.len > 0) fname.ptr else null,
                .name_len = fname.len,
                .is_func = 1,
            });
        },
        .variable => |v| if (v.kind == .@"var") {
            for (v.declarators) |d| try appendEvalVarChecks(alloc, d.pattern, list);
        },
        .block => |inner| for (inner) |s| try collectEvalGlobalChecksInStmt(alloc, s, list),
        .if_stmt => |i| {
            try collectEvalGlobalChecksInStmt(alloc, i.consequent, list);
            if (i.alternate) |alt| try collectEvalGlobalChecksInStmt(alloc, alt, list);
        },
        .while_stmt => |w| try collectEvalGlobalChecksInStmt(alloc, w.body, list),
        .do_while => |d| try collectEvalGlobalChecksInStmt(alloc, d.body, list),
        .for_stmt => |f| {
            switch (f.head) {
                .c_style => |cs| if (cs.init) |init| switch (init) {
                    .decl => |d| if (d.kind == .@"var") for (d.declarators) |decl| try appendEvalVarChecks(alloc, decl.pattern, list),
                    else => {},
                },
                .for_in => |fi| switch (fi.binding) {
                    .declared => |d| if (d.kind == .@"var") try appendEvalVarChecks(alloc, d.pattern, list),
                    else => {},
                },
                .for_of => |fo| switch (fo.binding) {
                    .declared => |d| if (d.kind == .@"var") try appendEvalVarChecks(alloc, d.pattern, list),
                    else => {},
                },
            }
            try collectEvalGlobalChecksInStmt(alloc, f.body, list);
        },
        .try_stmt => |t| {
            try collectEvalGlobalChecksInStmt(alloc, t.block, list);
            if (t.handler) |h| try collectEvalGlobalChecksInStmt(alloc, h.body, list);
            if (t.finalizer) |fin| try collectEvalGlobalChecksInStmt(alloc, fin, list);
        },
        .switch_stmt => |s| for (s.cases) |sc| for (sc.consequent) |cs| try collectEvalGlobalChecksInStmt(alloc, cs, list),
        .labelled => |l| try collectEvalGlobalChecksInStmt(alloc, l.body, list),
        else => {},
    }
}

fn checkDupLexPattern(
    alloc: Allocator,
    pat: *const zstatements.BindingPattern,
    set: *std.StringHashMapUnmanaged(void),
) !?[]const u8 {
    switch (pat.*) {
        .identifier => |id| {
            if (set.contains(id.name)) return id.name;
            try set.put(alloc, id.name, {});
            return null;
        },
        .array => |arr| {
            for (arr.elements) |maybe_el| if (maybe_el) |el| {
                if (try checkDupLexPattern(alloc, el.pattern, set)) |dup| return dup;
            };
            if (arr.rest) |r| return checkDupLexPattern(alloc, r, set);
            return null;
        },
        .object => |obj| {
            for (obj.properties) |p| {
                if (try checkDupLexPattern(alloc, p.value, set)) |dup| return dup;
            }
            if (obj.rest) |r| {
                if (set.contains(r.name)) return r.name;
                try set.put(alloc, r.name, {});
            }
            return null;
        },
    }
}

pub export fn zfe_extract_program_decls(
    scratch_za: *const abi_value.ZIntAlloc,
    prog_h: *const abi_fe.FeProgram,
    out: *abi_fe.FeProgramDecls,
) callconv(.c) u8 {
    const alloc = allocatorFromZInt(scratch_za);
    const box: *const ProgramBox = @ptrCast(@alignCast(prog_h));

    var hoisted_vars: std.ArrayList(abi_fe.FeHoistedVar) = .empty;
    errdefer hoisted_vars.deinit(alloc);
    var direct_decls: std.ArrayList(abi_fe.FeDirectDecl) = .empty;
    errdefer direct_decls.deinit(alloc);
    var eval_checks: std.ArrayList(abi_fe.FeEvalGlobalCheck) = .empty;
    errdefer eval_checks.deinit(alloc);

    var early_kind: abi_fe.FeEarlyDeclErr = .none;
    var early_name: []const u8 = "";
    {
        var lex_set: std.StringHashMapUnmanaged(void) = .empty;
        defer lex_set.deinit(alloc);
        for (box.stmts) |stmt| {
            validateTopLevelFlow(stmt, false, false) catch {
                early_kind = .illegal_flow;
                break;
            };
            switch (stmt.data) {
                .variable => |v| if (v.kind != .@"var") {
                    for (v.declarators) |d| {
                        const maybe_dup = checkDupLexPattern(alloc, d.pattern, &lex_set) catch return 0;
                        if (maybe_dup) |dup| {
                            early_kind = .duplicate_lex;
                            early_name = dup;
                            break;
                        }
                    }
                    if (early_kind != .none) break;
                },
                .class_declaration => |ptr| {
                    const cname = zfunctions.asClassNode(ptr).name.?;
                    if (lex_set.contains(cname)) {
                        early_kind = .duplicate_lex;
                        early_name = cname;
                        break;
                    }
                    lex_set.put(alloc, cname, {}) catch return 0;
                },
                else => {},
            }
        }
    }

    for (box.stmts) |stmt| {
        collectHoistedVarsInStmt(alloc, stmt, false, &hoisted_vars) catch return 0;
        collectDirectDeclsInStmt(alloc, stmt, false, &direct_decls) catch return 0;
        collectEvalGlobalChecksInStmt(alloc, stmt, &eval_checks) catch return 0;
    }

    const hv_slice = hoisted_vars.toOwnedSlice(alloc) catch return 0;
    const dd_slice = direct_decls.toOwnedSlice(alloc) catch {
        alloc.free(hv_slice);
        return 0;
    };
    const ec_slice = eval_checks.toOwnedSlice(alloc) catch {
        alloc.free(dd_slice);
        alloc.free(hv_slice);
        return 0;
    };

    out.* = .{
        .hoisted_vars_ptr = if (hv_slice.len > 0) hv_slice.ptr else null,
        .hoisted_vars_len = hv_slice.len,
        .direct_decls_ptr = if (dd_slice.len > 0) dd_slice.ptr else null,
        .direct_decls_len = dd_slice.len,
        .eval_checks_ptr = if (ec_slice.len > 0) ec_slice.ptr else null,
        .eval_checks_len = ec_slice.len,
        .early_err_kind = early_kind,
        .early_err_name_ptr = if (early_name.len > 0) early_name.ptr else null,
        .early_err_name_len = early_name.len,
    };
    return 1;
}

pub export fn zfe_free_program_decls(
    scratch_za: *const abi_value.ZIntAlloc,
    decls: *abi_fe.FeProgramDecls,
) callconv(.c) void {
    const alloc = allocatorFromZInt(scratch_za);
    if (decls.hoisted_vars_ptr) |p| alloc.free(p[0..decls.hoisted_vars_len]);
    if (decls.direct_decls_ptr) |p| alloc.free(p[0..decls.direct_decls_len]);
    if (decls.eval_checks_ptr) |p| alloc.free(p[0..decls.eval_checks_len]);
    decls.* = .{};
}

// ===== Class inspection & anonymous definition checks =====

fn unwrapParen(node: *const zparser.Node) *const zparser.Node {
    var n = node;
    while (n.data == .paren) n = n.data.paren;
    return n;
}

fn isAnonFnOrClassNode(node: *const zparser.Node) bool {
    const n = unwrapParen(node);
    return switch (n.data) {
        .function_like => |ptr| blk: {
            const fnode = zfunctions.asFunctionNode(ptr);
            break :blk switch (fnode.kind) {
                .arrow => true,
                .function_expr => |e| e.name == null,
                .function_decl, .method => false,
            };
        },
        .class_like => |ptr| zfunctions.asClassNode(ptr).name == null,
        else => false,
    };
}

pub export fn zfe_expr_is_anon_fn_def(expr_h: *const abi_fe.FeExpr) callconv(.c) u8 {
    const node: *const zparser.Node = @ptrCast(@alignCast(expr_h));
    return @intFromBool(isAnonFnOrClassNode(node));
}

pub export fn zfe_inspect_class(
    scratch_za: *const abi_value.ZIntAlloc,
    class_h: *const abi_fe.FeClass,
    out: *abi_fe.FeClassDesc,
) callconv(.c) u8 {
    const alloc = allocatorFromZInt(scratch_za);
    const cnode: *const zfunctions.ClassNode = @ptrCast(@alignCast(class_h));

    const class_decs = alloc.alloc(*const abi_fe.FeExpr, cnode.decorators.len) catch return 0;
    errdefer alloc.free(class_decs);
    for (cnode.decorators, 0..) |dec, i| class_decs[i] = @ptrCast(dec);

    const elements = alloc.alloc(abi_fe.FeClassElementDesc, cnode.elements.len) catch return 0;
    var filled_elems: usize = 0;
    errdefer {
        for (elements[0..filled_elems]) |el| {
            if (el.decorators_ptr) |p| alloc.free(p[0..el.decorators_len]);
        }
        alloc.free(elements);
    }

    var ctor_fn: ?*const abi_fe.FeFn = null;
    var ctor_arity: usize = 0;
    var private_names: std.ArrayList(abi_fe.FeSlice) = .empty;
    errdefer private_names.deinit(alloc);

    for (cnode.elements, 0..) |el, i| {
        const el_decs = alloc.alloc(*const abi_fe.FeExpr, el.decorators.len) catch return 0;
        for (el.decorators, 0..) |dec, di| el_decs[di] = @ptrCast(dec);

        var key_kind: abi_fe.FeClassKeyKind = .ident;
        var key_name: []const u8 = "";
        var key_expr: ?*const abi_fe.FeExpr = null;
        switch (el.key) {
            .ident => |n| {
                key_kind = .ident;
                key_name = n;
            },
            .private => |raw| {
                key_kind = .private;
                key_name = raw;
                const bare = if (raw.len > 0 and raw[0] == '#') raw[1..] else raw;
                var dup = false;
                for (private_names.items) |existing| {
                    if (std.mem.eql(u8, existing.slice(), bare)) {
                        dup = true;
                        break;
                    }
                }
                if (!dup) {
                    private_names.append(alloc, abi_fe.FeSlice.fromSlice(bare)) catch {
                        alloc.free(el_decs);
                        return 0;
                    };
                }
            },
            .computed => |expr| {
                key_kind = .computed;
                key_expr = @ptrCast(expr);
            },
        }

        const kind: abi_fe.FeClassElementKind = switch (el.kind) {
            .method => .method,
            .get => .get,
            .set => .set,
            .field => .field,
            .static_block => .static_block,
        };
        if (!el.is_static and el.kind == .method and el.key == .ident and std.mem.eql(u8, el.key.ident, "constructor")) {
            if (el.function) |f| {
                ctor_fn = @ptrCast(f);
                ctor_arity = expectedArgumentCount(f.params);
            } else {
                ctor_fn = null;
                ctor_arity = 0;
            }
        }
        const init_expr: ?*const abi_fe.FeExpr = if (el.value) |v| @ptrCast(v) else null;
        const init_is_anon = if (el.value) |v| isAnonFnOrClassNode(v) else false;

        elements[i] = .{
            .kind = kind,
            .is_static = @intFromBool(el.is_static),
            .key_kind = key_kind,
            .init_is_anon_fn_def = @intFromBool(init_is_anon),
            .key_name_ptr = if (key_name.len > 0) key_name.ptr else null,
            .key_name_len = key_name.len,
            .key_expr = key_expr,
            .fn_handle = if (el.function) |f| @ptrCast(f) else null,
            .init_expr = init_expr,
            .decorators_ptr = if (el_decs.len > 0) el_decs.ptr else null,
            .decorators_len = el_decs.len,
        };
        if (el_decs.len == 0) alloc.free(el_decs);
        filled_elems += 1;
    }

    const pn_slice = private_names.toOwnedSlice(alloc) catch return 0;

    out.* = .{
        .name_ptr = if (cnode.name) |n| (if (n.len > 0) n.ptr else null) else null,
        .name_len = if (cnode.name) |n| n.len else 0,
        .has_name = @intFromBool(cnode.name != null),
        .source_start = cnode.start,
        .source_end = cnode.end,
        .super_expr = if (cnode.superclass) |sc| @ptrCast(sc) else null,
        .ctor_fn = ctor_fn,
        .ctor_arity = ctor_arity,
        .decorators_ptr = if (class_decs.len > 0) class_decs.ptr else null,
        .decorators_len = class_decs.len,
        .elements_ptr = if (elements.len > 0) elements.ptr else null,
        .elements_len = elements.len,
        .private_names_ptr = if (pn_slice.len > 0) pn_slice.ptr else null,
        .private_names_len = pn_slice.len,
    };
    if (class_decs.len == 0) alloc.free(class_decs);
    if (elements.len == 0) alloc.free(elements);
    return 1;
}

pub export fn zfe_free_class_desc(
    scratch_za: *const abi_value.ZIntAlloc,
    desc: *abi_fe.FeClassDesc,
) callconv(.c) void {
    const alloc = allocatorFromZInt(scratch_za);
    if (desc.decorators_ptr) |p| alloc.free(p[0..desc.decorators_len]);
    if (desc.elements_ptr) |elems| {
        for (elems[0..desc.elements_len]) |el| {
            if (el.decorators_ptr) |dp| alloc.free(dp[0..el.decorators_len]);
        }
        alloc.free(elems[0..desc.elements_len]);
    }
    if (desc.private_names_ptr) |p| alloc.free(p[0..desc.private_names_len]);
    desc.* = .{};
}

// ===== ES Module inspection & Top-Level Await scanner =====

fn patternHasTopLevelAwait(pat: *const zstatements.BindingPattern) bool {
    return switch (pat.*) {
        .identifier => false,
        .array => |arr| blk: {
            for (arr.elements) |maybe_el| {
                if (maybe_el) |el| {
                    if (patternHasTopLevelAwait(el.pattern)) break :blk true;
                    if (el.default) |def| if (nodeHasTopLevelAwait(def)) break :blk true;
                }
            }
            if (arr.rest) |r| if (patternHasTopLevelAwait(r)) break :blk true;
            break :blk false;
        },
        .object => |obj| blk: {
            for (obj.properties) |p| {
                if (p.computed_key) |ck| if (nodeHasTopLevelAwait(ck)) break :blk true;
                if (patternHasTopLevelAwait(p.value)) break :blk true;
                if (p.default) |def| if (nodeHasTopLevelAwait(def)) break :blk true;
            }
            break :blk false;
        },
    };
}

fn classHasTopLevelAwait(cls: *const zfunctions.ClassNode) bool {
    for (cls.decorators) |dec| if (nodeHasTopLevelAwait(dec)) return true;
    if (cls.superclass) |sc| if (nodeHasTopLevelAwait(sc)) return true;
    for (cls.elements) |el| {
        for (el.decorators) |dec| if (nodeHasTopLevelAwait(dec)) return true;
        switch (el.key) {
            .computed => |ck| if (nodeHasTopLevelAwait(ck)) return true,
            else => {},
        }
    }
    return false;
}

fn nodeHasTopLevelAwait(node: *const zparser.Node) bool {
    return switch (node.data) {
        .await_expr => true,
        .function_like => false,
        .class_like => |ptr| classHasTopLevelAwait(zfunctions.asClassNode(ptr)),
        .unary => |u| nodeHasTopLevelAwait(u.operand),
        .binary => |b| nodeHasTopLevelAwait(b.left) or nodeHasTopLevelAwait(b.right),
        .logical => |l| nodeHasTopLevelAwait(l.left) or nodeHasTopLevelAwait(l.right),
        .assignment => |a| nodeHasTopLevelAwait(a.target) or nodeHasTopLevelAwait(a.value),
        .conditional => |c| nodeHasTopLevelAwait(c.test_expr) or nodeHasTopLevelAwait(c.consequent) or nodeHasTopLevelAwait(c.alternate),
        .sequence => |items| blk: {
            for (items) |e| if (nodeHasTopLevelAwait(e)) break :blk true;
            break :blk false;
        },
        .call => |c| blk: {
            if (nodeHasTopLevelAwait(c.callee)) break :blk true;
            for (c.args) |a| if (nodeHasTopLevelAwait(a)) break :blk true;
            break :blk false;
        },
        .new_expr => |n| blk: {
            if (nodeHasTopLevelAwait(n.callee)) break :blk true;
            if (n.args) |args| for (args) |a| if (nodeHasTopLevelAwait(a)) break :blk true;
            break :blk false;
        },
        .member => |m| nodeHasTopLevelAwait(m.object) or (m.computed and nodeHasTopLevelAwait(m.property)),
        .array_literal => |items| blk: {
            for (items) |maybe_e| if (maybe_e) |e| if (nodeHasTopLevelAwait(e)) break :blk true;
            break :blk false;
        },
        .object_literal => |items| blk: {
            for (items) |item| switch (item) {
                .spread => |e| if (nodeHasTopLevelAwait(e)) break :blk true,
                .property => |p| {
                    if (p.computed and nodeHasTopLevelAwait(p.key)) break :blk true;
                    if (nodeHasTopLevelAwait(p.value)) break :blk true;
                },
            };
            break :blk false;
        },
        .spread, .paren => |op| nodeHasTopLevelAwait(op),
        .template_literal => |t| blk: {
            for (t.expressions) |e| if (nodeHasTopLevelAwait(e)) break :blk true;
            break :blk false;
        },
        .tagged_template => |t| blk: {
            if (nodeHasTopLevelAwait(t.tag)) break :blk true;
            for (t.expressions) |e| if (nodeHasTopLevelAwait(e)) break :blk true;
            break :blk false;
        },
        .import_call => |ic| nodeHasTopLevelAwait(ic.specifier) or (ic.options != null and nodeHasTopLevelAwait(ic.options.?)),
        .yield_expr => |y| if (y.argument) |a| nodeHasTopLevelAwait(a) else false,
        .identifier, .number_literal, .bigint_literal, .string_literal, .boolean_literal, .null_literal, .regex_literal, .this_expr, .super_expr, .new_target, .import_meta => false,
    };
}

fn stmtHasTopLevelAwait(stmt: *const zstatements.Statement) bool {
    return switch (stmt.data) {
        .expr_stmt, .throw_stmt => |e| nodeHasTopLevelAwait(e),
        .return_stmt => |maybe_e| if (maybe_e) |e| nodeHasTopLevelAwait(e) else false,
        .block => |stmts| blk: {
            for (stmts) |s| if (stmtHasTopLevelAwait(s)) break :blk true;
            break :blk false;
        },
        .variable => |v| blk: {
            if (v.kind == .await_using) break :blk true;
            for (v.declarators) |d| {
                if (patternHasTopLevelAwait(d.pattern)) break :blk true;
                if (d.init) |init| if (nodeHasTopLevelAwait(init)) break :blk true;
            }
            break :blk false;
        },
        .if_stmt => |s| nodeHasTopLevelAwait(s.test_expr) or stmtHasTopLevelAwait(s.consequent) or (s.alternate != null and stmtHasTopLevelAwait(s.alternate.?)),
        .while_stmt => |s| nodeHasTopLevelAwait(s.test_expr) or stmtHasTopLevelAwait(s.body),
        .do_while => |s| stmtHasTopLevelAwait(s.body) or nodeHasTopLevelAwait(s.test_expr),
        .for_stmt => |s| blk: {
            switch (s.head) {
                .c_style => |h| {
                    if (h.init) |init| switch (init) {
                        .expr => |e| if (nodeHasTopLevelAwait(e)) break :blk true,
                        .decl => |d| {
                            if (d.kind == .await_using) break :blk true;
                            for (d.declarators) |decl| {
                                if (patternHasTopLevelAwait(decl.pattern)) break :blk true;
                                if (decl.init) |di| if (nodeHasTopLevelAwait(di)) break :blk true;
                            }
                        },
                    };
                    if (h.test_expr) |te| if (nodeHasTopLevelAwait(te)) break :blk true;
                    if (h.update) |up| if (nodeHasTopLevelAwait(up)) break :blk true;
                },
                .for_in => |h| {
                    switch (h.binding) {
                        .existing => {},
                        .existing_pattern => |ep| if (nodeHasTopLevelAwait(ep)) break :blk true,
                        .declared => |d| if (patternHasTopLevelAwait(d.pattern)) break :blk true,
                    }
                    if (nodeHasTopLevelAwait(h.object)) break :blk true;
                },
                .for_of => |h| {
                    if (h.is_await) break :blk true;
                    switch (h.binding) {
                        .existing => {},
                        .existing_pattern => |ep| if (nodeHasTopLevelAwait(ep)) break :blk true,
                        .declared => |d| {
                            if (d.kind == .await_using) break :blk true;
                            if (patternHasTopLevelAwait(d.pattern)) break :blk true;
                        },
                    }
                    if (nodeHasTopLevelAwait(h.iterable)) break :blk true;
                },
            }
            break :blk stmtHasTopLevelAwait(s.body);
        },
        .switch_stmt => |s| blk: {
            if (nodeHasTopLevelAwait(s.discriminant)) break :blk true;
            for (s.cases) |c| {
                if (c.test_expr) |te| if (nodeHasTopLevelAwait(te)) break :blk true;
                for (c.consequent) |cs| if (stmtHasTopLevelAwait(cs)) break :blk true;
            }
            break :blk false;
        },
        .try_stmt => |s| blk: {
            if (stmtHasTopLevelAwait(s.block)) break :blk true;
            if (s.handler) |h| {
                if (h.param) |p| if (patternHasTopLevelAwait(p)) break :blk true;
                if (stmtHasTopLevelAwait(h.body)) break :blk true;
            }
            if (s.finalizer) |f| if (stmtHasTopLevelAwait(f)) break :blk true;
            break :blk false;
        },
        .labelled => |s| stmtHasTopLevelAwait(s.body),
        .with_stmt => |s| nodeHasTopLevelAwait(s.object) or stmtHasTopLevelAwait(s.body),
        .class_declaration => |ptr| classHasTopLevelAwait(zfunctions.asClassNode(ptr)),
        .export_decl => |e| switch (e) {
            .declaration => |inner| stmtHasTopLevelAwait(inner),
            .default => |expr| nodeHasTopLevelAwait(expr),
            .named, .all => false,
        },
        .function_declaration, .import_decl, .empty, .break_stmt, .continue_stmt, .debugger => false,
    };
}

fn programHasTopLevelAwait(stmts: []const *zstatements.Statement) bool {
    for (stmts) |s| if (stmtHasTopLevelAwait(s)) return true;
    return false;
}

fn modImportPhaseCode(phase: zstatements.ImportPhase) u8 {
    return switch (phase) {
        .evaluation => 0,
        .source => 1,
        .defer_phase => 2,
    };
}

fn copyImportAttrs(alloc: Allocator, attrs: []const zstatements.ImportAttribute) ![]abi_fe.FeImportAttr {
    if (attrs.len == 0) return &.{};
    const out = try alloc.alloc(abi_fe.FeImportAttr, attrs.len);
    for (attrs, 0..) |a, i| {
        out[i] = .{
            .key = abi_fe.FeSlice.fromSlice(a.key),
            .value = abi_fe.FeSlice.fromSlice(a.value),
        };
    }
    return out;
}

fn collectPatternNameSlices(alloc: Allocator, pat: *const zstatements.BindingPattern, list: *std.ArrayList(abi_fe.FeSlice)) !void {
    switch (pat.*) {
        .identifier => |id| try list.append(alloc, abi_fe.FeSlice.fromSlice(id.name)),
        .array => |arr| {
            for (arr.elements) |el| if (el) |e| try collectPatternNameSlices(alloc, e.pattern, list);
            if (arr.rest) |r| try collectPatternNameSlices(alloc, r, list);
        },
        .object => |obj| {
            for (obj.properties) |p| try collectPatternNameSlices(alloc, p.value, list);
            if (obj.rest) |r| try list.append(alloc, abi_fe.FeSlice.fromSlice(r.name));
        },
    }
}

fn collectDeclaredNameSlices(alloc: Allocator, stmt: *const zstatements.Statement, list: *std.ArrayList(abi_fe.FeSlice)) !void {
    switch (stmt.data) {
        .variable => |v| for (v.declarators) |d| try collectPatternNameSlices(alloc, d.pattern, list),
        .function_declaration => |ptr| {
            try list.append(alloc, abi_fe.FeSlice.fromSlice(zfunctions.asFunctionNode(ptr).kind.function_decl.name));
        },
        .class_declaration => |ptr| {
            if (zfunctions.asClassNode(ptr).name) |cn| {
                try list.append(alloc, abi_fe.FeSlice.fromSlice(cn));
            }
        },
        else => {},
    }
}

fn collectNestedVarNameSlices(alloc: Allocator, stmt: *const zstatements.Statement, list: *std.ArrayList(abi_fe.FeSlice)) !void {
    switch (stmt.data) {
        .variable => |v| if (v.kind == .@"var") {
            for (v.declarators) |d| try collectPatternNameSlices(alloc, d.pattern, list);
        },
        .block => |stmts| for (stmts) |s| try collectNestedVarNameSlices(alloc, s, list),
        .if_stmt => |s| {
            try collectNestedVarNameSlices(alloc, s.consequent, list);
            if (s.alternate) |a| try collectNestedVarNameSlices(alloc, a, list);
        },
        .while_stmt => |s| try collectNestedVarNameSlices(alloc, s.body, list),
        .do_while => |s| try collectNestedVarNameSlices(alloc, s.body, list),
        .for_stmt => |s| {
            switch (s.head) {
                .c_style => |h| if (h.init) |init| switch (init) {
                    .decl => |d| if (d.kind == .@"var") {
                        for (d.declarators) |decl| try collectPatternNameSlices(alloc, decl.pattern, list);
                    },
                    .expr => {},
                },
                .for_in => |h| switch (h.binding) {
                    .declared => |d| if (d.kind == .@"var") try collectPatternNameSlices(alloc, d.pattern, list),
                    else => {},
                },
                .for_of => |h| switch (h.binding) {
                    .declared => |d| if (d.kind == .@"var") try collectPatternNameSlices(alloc, d.pattern, list),
                    else => {},
                },
            }
            try collectNestedVarNameSlices(alloc, s.body, list);
        },
        .try_stmt => |s| {
            try collectNestedVarNameSlices(alloc, s.block, list);
            if (s.handler) |h| try collectNestedVarNameSlices(alloc, h.body, list);
            if (s.finalizer) |f| try collectNestedVarNameSlices(alloc, f, list);
        },
        .switch_stmt => |s| for (s.cases) |c| for (c.consequent) |cs| try collectNestedVarNameSlices(alloc, cs, list),
        .labelled => |s| try collectNestedVarNameSlices(alloc, s.body, list),
        else => {},
    }
}

fn isHoistableDefaultFn(expr: *zparser.Node) bool {
    if (expr.data != .function_like) return false;
    const fnode = zfunctions.asFunctionNode(expr.data.function_like);
    return fnode.kind == .function_expr or fnode.kind == .function_decl;
}

fn defaultLocalName(expr: *zparser.Node) []const u8 {
    switch (expr.data) {
        .function_like => |ptr| {
            const fnode = zfunctions.asFunctionNode(ptr);
            return switch (fnode.kind) {
                .function_decl => |d| d.name,
                .function_expr => |e| e.name orelse "*default*",
                else => "*default*",
            };
        },
        .class_like => |ptr| {
            const cnode = zfunctions.asClassNode(ptr);
            return cnode.name orelse "*default*";
        },
        else => return "*default*",
    }
}

fn addUniqueLexMod(alloc: Allocator, set: *std.StringHashMapUnmanaged(void), name: []const u8) !?[]const u8 {
    const res = try set.getOrPut(alloc, name);
    if (res.found_existing) return name;
    return null;
}

pub export fn zfe_inspect_module(
    scratch_za: *const abi_value.ZIntAlloc,
    prog_h: *const abi_fe.FeProgram,
    out: *abi_fe.FeModuleDesc,
) callconv(.c) u8 {
    const alloc = allocatorFromZInt(scratch_za);
    const box: *const ProgramBox = @ptrCast(@alignCast(prog_h));

    var requests: std.ArrayList(abi_fe.FeModuleRequest) = .empty;
    var imports: std.ArrayList(abi_fe.FeModuleImport) = .empty;
    var exports: std.ArrayList(abi_fe.FeModuleExport) = .empty;
    var local_decls: std.ArrayList(abi_fe.FeSlice) = .empty;
    var lex_names: std.StringHashMapUnmanaged(void) = .empty;
    defer lex_names.deinit(alloc);
    var var_names: std.ArrayList(abi_fe.FeSlice) = .empty;
    defer var_names.deinit(alloc);
    var tmp_names: std.ArrayList(abi_fe.FeSlice) = .empty;
    defer tmp_names.deinit(alloc);

    var dup_lex_name: ?[]const u8 = null;

    for (box.stmts) |stmt| {
        switch (stmt.data) {
            .import_decl => |imp| {
                const req_attrs = copyImportAttrs(alloc, imp.attributes) catch return 0;
                const imp_attrs = copyImportAttrs(alloc, imp.attributes) catch return 0;
                const phase_code = modImportPhaseCode(imp.phase);
                requests.append(alloc, .{
                    .source = abi_fe.FeSlice.fromSlice(imp.source),
                    .phase = phase_code,
                    .attrs_ptr = if (req_attrs.len > 0) req_attrs.ptr else null,
                    .attrs_len = req_attrs.len,
                }) catch return 0;

                const named_slice = alloc.alloc(abi_fe.FeImportNamed, imp.named.len) catch return 0;
                for (imp.named, 0..) |spec, i| {
                    named_slice[i] = .{
                        .imported = abi_fe.FeSlice.fromSlice(spec.imported),
                        .local = abi_fe.FeSlice.fromSlice(spec.local),
                    };
                    if (dup_lex_name == null) dup_lex_name = addUniqueLexMod(alloc, &lex_names, spec.local) catch return 0;
                    local_decls.append(alloc, abi_fe.FeSlice.fromSlice(spec.local)) catch return 0;
                }
                if (imp.default_local) |dl| {
                    if (dup_lex_name == null) dup_lex_name = addUniqueLexMod(alloc, &lex_names, dl) catch return 0;
                    local_decls.append(alloc, abi_fe.FeSlice.fromSlice(dl)) catch return 0;
                }
                if (imp.namespace_local) |ns| {
                    if (dup_lex_name == null) dup_lex_name = addUniqueLexMod(alloc, &lex_names, ns) catch return 0;
                    local_decls.append(alloc, abi_fe.FeSlice.fromSlice(ns)) catch return 0;
                }
                imports.append(alloc, .{
                    .source = abi_fe.FeSlice.fromSlice(imp.source),
                    .phase = phase_code,
                    .has_default_local = @intFromBool(imp.default_local != null),
                    .has_namespace_local = @intFromBool(imp.namespace_local != null),
                    .default_local = if (imp.default_local) |dl| abi_fe.FeSlice.fromSlice(dl) else .{},
                    .namespace_local = if (imp.namespace_local) |ns| abi_fe.FeSlice.fromSlice(ns) else .{},
                    .named_ptr = if (named_slice.len > 0) named_slice.ptr else null,
                    .named_len = named_slice.len,
                    .attrs_ptr = if (imp_attrs.len > 0) imp_attrs.ptr else null,
                    .attrs_len = imp_attrs.len,
                }) catch return 0;
                if (named_slice.len == 0) alloc.free(named_slice);
            },
            .function_declaration => |ptr| {
                const fname = zfunctions.asFunctionNode(ptr).kind.function_decl.name;
                if (dup_lex_name == null) dup_lex_name = addUniqueLexMod(alloc, &lex_names, fname) catch return 0;
                local_decls.append(alloc, abi_fe.FeSlice.fromSlice(fname)) catch return 0;
            },
            .class_declaration => |ptr| {
                if (zfunctions.asClassNode(ptr).name) |cn| {
                    if (dup_lex_name == null) dup_lex_name = addUniqueLexMod(alloc, &lex_names, cn) catch return 0;
                    local_decls.append(alloc, abi_fe.FeSlice.fromSlice(cn)) catch return 0;
                }
            },
            .variable => |v| {
                tmp_names.clearRetainingCapacity();
                for (v.declarators) |d| collectPatternNameSlices(alloc, d.pattern, &tmp_names) catch return 0;
                if (v.kind == .@"var") {
                    for (tmp_names.items) |n| {
                        var_names.append(alloc, n) catch return 0;
                        local_decls.append(alloc, n) catch return 0;
                    }
                } else {
                    for (tmp_names.items) |n| {
                        if (dup_lex_name == null) dup_lex_name = addUniqueLexMod(alloc, &lex_names, n.slice()) catch return 0;
                        local_decls.append(alloc, n) catch return 0;
                    }
                }
            },
            .export_decl => |e| switch (e) {
                .declaration => |inner| {
                    tmp_names.clearRetainingCapacity();
                    collectDeclaredNameSlices(alloc, inner, &tmp_names) catch return 0;
                    for (tmp_names.items) |n| {
                        local_decls.append(alloc, n) catch return 0;
                        exports.append(alloc, .{
                            .kind = .declaration,
                            .local_name = n,
                            .exported_name = n,
                        }) catch return 0;
                    }
                    switch (inner.data) {
                        .function_declaration => |ptr| {
                            const fname = zfunctions.asFunctionNode(ptr).kind.function_decl.name;
                            if (dup_lex_name == null) dup_lex_name = addUniqueLexMod(alloc, &lex_names, fname) catch return 0;
                        },
                        .class_declaration => |ptr| {
                            if (zfunctions.asClassNode(ptr).name) |cn| {
                                if (dup_lex_name == null) dup_lex_name = addUniqueLexMod(alloc, &lex_names, cn) catch return 0;
                            }
                        },
                        .variable => |v| {
                            if (v.kind == .@"var") {
                                for (tmp_names.items) |n| var_names.append(alloc, n) catch return 0;
                            } else {
                                for (tmp_names.items) |n| {
                                    if (dup_lex_name == null) dup_lex_name = addUniqueLexMod(alloc, &lex_names, n.slice()) catch return 0;
                                }
                            }
                        },
                        else => {},
                    }
                },
                .default => |expr| {
                    const ln = defaultLocalName(expr);
                    if (!std.mem.eql(u8, ln, "*default*")) {
                        if (dup_lex_name == null) dup_lex_name = addUniqueLexMod(alloc, &lex_names, ln) catch return 0;
                    }
                    local_decls.append(alloc, abi_fe.FeSlice.fromSlice(ln)) catch return 0;
                    var default_fn: ?*const abi_fe.FeFn = null;
                    if (isHoistableDefaultFn(expr)) {
                        const fnode = zfunctions.asFunctionNode(expr.data.function_like);
                        if (fnode.kind == .function_expr) {
                            if (fnode.kind.function_expr.name) |fname| {
                                fnode.kind = .{ .function_decl = .{ .name = fname } };
                            }
                        }
                        default_fn = @ptrCast(fnode);
                    }
                    exports.append(alloc, .{
                        .kind = .default,
                        .default_is_anon_fn_def = @intFromBool(isAnonFnOrClassNode(expr)),
                        .local_name = abi_fe.FeSlice.fromSlice(ln),
                        .exported_name = abi_fe.FeSlice.fromSlice("default"),
                        .default_fn = default_fn,
                    }) catch return 0;
                },
                .named => |n| {
                    if (n.source) |src| {
                        const req_attrs = copyImportAttrs(alloc, n.attributes) catch return 0;
                        requests.append(alloc, .{
                            .source = abi_fe.FeSlice.fromSlice(src),
                            .phase = 0,
                            .attrs_ptr = if (req_attrs.len > 0) req_attrs.ptr else null,
                            .attrs_len = req_attrs.len,
                        }) catch return 0;
                    }
                    for (n.specifiers) |spec| {
                        const exp_attrs: []abi_fe.FeImportAttr = if (n.source != null) (copyImportAttrs(alloc, n.attributes) catch return 0) else &.{};
                        exports.append(alloc, .{
                            .kind = .named,
                            .has_source = @intFromBool(n.source != null),
                            .local_name = abi_fe.FeSlice.fromSlice(spec.local),
                            .exported_name = abi_fe.FeSlice.fromSlice(spec.exported),
                            .source = if (n.source) |src| abi_fe.FeSlice.fromSlice(src) else .{},
                            .attrs_ptr = if (exp_attrs.len > 0) exp_attrs.ptr else null,
                            .attrs_len = exp_attrs.len,
                        }) catch return 0;
                    }
                },
                .all => |a| {
                    const req_attrs = copyImportAttrs(alloc, a.attributes) catch return 0;
                    const exp_attrs = copyImportAttrs(alloc, a.attributes) catch return 0;
                    requests.append(alloc, .{
                        .source = abi_fe.FeSlice.fromSlice(a.source),
                        .phase = 0,
                        .attrs_ptr = if (req_attrs.len > 0) req_attrs.ptr else null,
                        .attrs_len = req_attrs.len,
                    }) catch return 0;
                    exports.append(alloc, .{
                        .kind = .all,
                        .has_source = 1,
                        .has_alias = @intFromBool(a.alias != null),
                        .exported_name = if (a.alias) |alias| abi_fe.FeSlice.fromSlice(alias) else .{},
                        .source = abi_fe.FeSlice.fromSlice(a.source),
                        .attrs_ptr = if (exp_attrs.len > 0) exp_attrs.ptr else null,
                        .attrs_len = exp_attrs.len,
                    }) catch return 0;
                },
            },
            else => {
                tmp_names.clearRetainingCapacity();
                collectNestedVarNameSlices(alloc, stmt, &tmp_names) catch return 0;
                for (tmp_names.items) |n| {
                    var_names.append(alloc, n) catch return 0;
                    local_decls.append(alloc, n) catch return 0;
                }
            },
        }
    }

    if (dup_lex_name == null) {
        for (var_names.items) |vn| {
            if (lex_names.contains(vn.slice())) {
                dup_lex_name = vn.slice();
                break;
            }
        }
    }

    const req_slice = requests.toOwnedSlice(alloc) catch return 0;
    const imp_slice = imports.toOwnedSlice(alloc) catch return 0;
    const exp_slice = exports.toOwnedSlice(alloc) catch return 0;
    const ld_slice = local_decls.toOwnedSlice(alloc) catch return 0;

    out.* = .{
        .has_tla = @intFromBool(programHasTopLevelAwait(box.stmts)),
        .has_dup_lex = @intFromBool(dup_lex_name != null),
        .dup_lex_name = if (dup_lex_name) |dn| abi_fe.FeSlice.fromSlice(dn) else .{},
        .requests_ptr = if (req_slice.len > 0) req_slice.ptr else null,
        .requests_len = req_slice.len,
        .imports_ptr = if (imp_slice.len > 0) imp_slice.ptr else null,
        .imports_len = imp_slice.len,
        .exports_ptr = if (exp_slice.len > 0) exp_slice.ptr else null,
        .exports_len = exp_slice.len,
        .local_decls_ptr = if (ld_slice.len > 0) ld_slice.ptr else null,
        .local_decls_len = ld_slice.len,
    };
    return 1;
}

pub export fn zfe_free_module_desc(
    scratch_za: *const abi_value.ZIntAlloc,
    desc: *abi_fe.FeModuleDesc,
) callconv(.c) void {
    const alloc = allocatorFromZInt(scratch_za);
    if (desc.requests_ptr) |reqs| {
        for (reqs[0..desc.requests_len]) |r| {
            if (r.attrs_ptr) |ap| alloc.free(ap[0..r.attrs_len]);
        }
        alloc.free(reqs[0..desc.requests_len]);
    }
    if (desc.imports_ptr) |imps| {
        for (imps[0..desc.imports_len]) |imp| {
            if (imp.named_ptr) |np| alloc.free(np[0..imp.named_len]);
            if (imp.attrs_ptr) |ap| alloc.free(ap[0..imp.attrs_len]);
        }
        alloc.free(imps[0..desc.imports_len]);
    }
    if (desc.exports_ptr) |exps| {
        for (exps[0..desc.exports_len]) |exp| {
            if (exp.attrs_ptr) |ap| alloc.free(ap[0..exp.attrs_len]);
        }
        alloc.free(exps[0..desc.exports_len]);
    }
    if (desc.local_decls_ptr) |p| alloc.free(p[0..desc.local_decls_len]);
    desc.* = .{};
}
