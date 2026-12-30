//! AST-to-bytecode emission for the initial control-flow and call subset.

const std = @import("std");
const Allocator = std.mem.Allocator;
const zfunctions = @import("zfunctions");
const zparser = @import("zparser");
const zstatements = @import("zstatements");
const abi_ir = @import("abi_ir");
const abi_value = @import("abi_value");
const scope_analyzer = @import("scope_analyzer.zig");

/// Pure local IR facade backed 100% by `abi_ir` and `scope_analyzer.zig`
/// (zero `codeblock.zig`, `vm.zig`, `zvalue`, `zstring`, `zobject`, `abi_jit`, or `interpreter*`).
const codeblock = struct {
    pub const Opcode = abi_ir.Opcode;
    pub const Op = abi_ir.Op;
    pub const Flags = scope_analyzer.Flags;
    pub const LocalKind = scope_analyzer.LocalKind;
    pub const Local = scope_analyzer.Local;
    pub const ScopeAnalysis = scope_analyzer.ScopeAnalysis;
    pub const ScopeAnalyzer = scope_analyzer.ScopeAnalyzer;

    pub const Constant = union(enum) {
        number: f64,
        string: []const u8,
        boolean: bool,
        bigint: []const u8,
        property_key: []const u8,
        function_node: *zfunctions.FunctionNode,
        template_obj: struct {
            site_key: usize,
            packed_data: []const u8,
        },
    };

    pub const CallSiteCache = struct {
        arg_count: u8 = 0,
        this_reg: ?u8 = null,
        global_name: ?[]const u8 = null,
    };

    pub const CodeBlock = struct {
        ops: []Op,
        constants: []Constant,
        exception_ranges: []abi_ir.ExceptionRange = &.{},
        call_target_cache: []CallSiteCache = &.{},
        captured_names: []const []const u8 = &.{},
        captured_is_lexical: []const bool = &.{},
        local_count: u16 = 0,
        register_count: u16 = 0,
        param_count: u16 = 0,
        capture_count: u16 = 0,
        flags: Flags = .{},
        name: ?[]const u8 = null,
    };

    pub inline fn jumpTarget(op: Op) usize {
        return (@as(usize, op.b) << 8) | op.c;
    }
};

pub const CompiledCodeBlock = struct {
    block: codeblock.CodeBlock,

    pub fn deinit(self: *CompiledCodeBlock, allocator: Allocator) void {
        allocator.free(self.block.ops);
        for (self.block.constants) |c| {
            if (c == .template_obj) allocator.free(c.template_obj.packed_data);
        }
        allocator.free(self.block.constants);
        allocator.free(self.block.exception_ranges);
        for (self.block.captured_names) |name| {
            allocator.free(name);
        }
        allocator.free(self.block.captured_names);
        allocator.free(self.block.captured_is_lexical);
        allocator.free(self.block.call_target_cache);
        abi_ir.zvm_clear_prop_ic();
        self.* = undefined;
    }
};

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

fn fillIrBlock(allocator: Allocator, compiled: *CompiledCodeBlock, out: *abi_ir.IrCompiledBlock) !void {
    const b = &compiled.block;
    const ops = try allocator.alloc(abi_ir.Op, b.ops.len);
    errdefer allocator.free(ops);
    @memcpy(ops, b.ops);

    const consts = try allocator.alloc(abi_ir.ConstantDesc, b.constants.len);
    errdefer allocator.free(consts);
    var filled_consts: usize = 0;
    errdefer for (consts[0..filled_consts]) |sc| {
        if (sc.kind == .template_obj) {
            if (sc.ptr) |p| allocator.free(@constCast(p[0..sc.len]));
        }
    };
    for (b.constants, 0..) |c, i| {
        consts[i] = switch (c) {
            .number => |n| .{ .kind = .number, .num_val = n },
            .boolean => |bv| .{ .kind = .boolean, .bool_val = bv },
            .string => |s| .{ .kind = .string, .ptr = s.ptr, .len = s.len },
            .bigint => |s| .{ .kind = .bigint, .ptr = s.ptr, .len = s.len },
            .property_key => |s| .{ .kind = .property_key, .ptr = s.ptr, .len = s.len },
            .function_node => |fn_ptr| .{ .kind = .func_index, .func_node_handle = @ptrCast(fn_ptr) },
            .template_obj => |to| blk: {
                const copy = try allocator.dupe(u8, to.packed_data);
                break :blk .{
                    .kind = .template_obj,
                    .ptr = if (copy.len > 0) copy.ptr else null,
                    .len = copy.len,
                    .func_node_handle = @ptrFromInt(to.site_key),
                };
            },
        };
        filled_consts += 1;
    }

    const cs = try allocator.alloc(abi_ir.IrCallSite, b.call_target_cache.len);
    errdefer allocator.free(cs);
    for (b.call_target_cache, 0..) |c, i| {
        cs[i] = .{
            .arg_count = c.arg_count,
            .this_reg = c.this_reg orelse 0,
            .has_this_reg = c.this_reg != null,
            .global_name_ptr = if (c.global_name) |gn| gn.ptr else null,
            .global_name_len = if (c.global_name) |gn| gn.len else 0,
        };
    }

    const cap_names = try allocator.alloc(abi_ir.IrSlice, b.captured_names.len);
    errdefer allocator.free(cap_names);
    var duped: usize = 0;
    errdefer for (cap_names[0..duped]) |sn| {
        if (sn.ptr) |p| allocator.free(@constCast(p[0..sn.len]));
    };
    for (b.captured_names, 0..) |n, i| {
        const copy = try allocator.dupe(u8, n);
        cap_names[i] = .{ .ptr = copy.ptr, .len = copy.len };
        duped += 1;
    }

    const cap_lex = try allocator.alloc(bool, b.captured_is_lexical.len);
    errdefer allocator.free(cap_lex);
    @memcpy(cap_lex, b.captured_is_lexical);

    const exc_ranges = try allocator.alloc(abi_ir.ExceptionRange, b.exception_ranges.len);
    errdefer allocator.free(exc_ranges);
    @memcpy(exc_ranges, b.exception_ranges);

    out.* = .{
        .ops_ptr = if (ops.len > 0) ops.ptr else null,
        .ops_len = ops.len,
        .constants_ptr = if (consts.len > 0) consts.ptr else null,
        .constants_len = consts.len,
        .call_sites_ptr = if (cs.len > 0) cs.ptr else null,
        .call_sites_len = cs.len,
        .captured_names_ptr = if (cap_names.len > 0) cap_names.ptr else null,
        .captured_names_len = cap_names.len,
        .captured_is_lexical_ptr = if (cap_lex.len > 0) cap_lex.ptr else null,
        .captured_is_lexical_len = cap_lex.len,
        .exception_ranges_ptr = if (exc_ranges.len > 0) exc_ranges.ptr else null,
        .exception_ranges_len = exc_ranges.len,
        .name_ptr = if (b.name) |n| n.ptr else null,
        .name_len = if (b.name) |n| n.len else 0,
        .local_count = b.local_count,
        .register_count = b.register_count,
        .param_count = b.param_count,
        .capture_count = b.capture_count,
        .flags_bits = @bitCast(b.flags),
    };
}

fn statusForError(err: anyerror) abi_ir.IrCompileStatus {
    return switch (err) {
        error.UnsupportedSyntax, error.TooManyConstants, error.TooManyInstructions => .unsupported_syntax,
        error.UnknownLocal => .unknown_local,
        error.OutOfMemory => .out_of_memory,
        error.TooManyRegisters => .too_many_registers,
        else => .other_error,
    };
}

pub export fn zint_compile_fn_ast(
    alloc_za: *const abi_value.ZIntAlloc,
    fn_node_ptr: *const anyopaque,
    out: *abi_ir.IrCompiledBlock,
) callconv(.c) abi_ir.IrCompileStatus {
    const allocator = allocatorFromZInt(alloc_za);
    const raw_ptr = @intFromPtr(fn_node_ptr);
    const parent_strict = (raw_ptr & 1) != 0;
    const fnode: *const zfunctions.FunctionNode = @ptrFromInt(raw_ptr & ~@as(usize, 1));
    var compiled = BytecodeEmitter.emitWithStrict(allocator, fnode, parent_strict) catch |err| return statusForError(err);
    defer compiled.deinit(allocator);
    fillIrBlock(allocator, &compiled, out) catch |err| return statusForError(err);
    return .ok;
}

pub export fn zint_compile_script_ast(
    alloc_za: *const abi_value.ZIntAlloc,
    stmts_ptr: [*]const u8,
    stmts_len: usize,
    out: *abi_ir.IrCompiledBlock,
) callconv(.c) abi_ir.IrCompileStatus {
    const allocator = allocatorFromZInt(alloc_za);
    const stmts: []const *const zstatements.Statement = @as([*]const *const zstatements.Statement, @ptrCast(@alignCast(stmts_ptr)))[0..stmts_len];
    var compiled = BytecodeEmitter.emitScript(allocator, stmts) catch |err| return statusForError(err);
    defer compiled.deinit(allocator);
    fillIrBlock(allocator, &compiled, out) catch |err| return statusForError(err);
    return .ok;
}

pub export fn zint_compile_module_ast(
    alloc_za: *const abi_value.ZIntAlloc,
    stmts_ptr: [*]const u8,
    stmts_len: usize,
    out: *abi_ir.IrCompiledBlock,
) callconv(.c) abi_ir.IrCompileStatus {
    const allocator = allocatorFromZInt(alloc_za);
    const stmts: []const *const zstatements.Statement = @as([*]const *const zstatements.Statement, @ptrCast(@alignCast(stmts_ptr)))[0..stmts_len];
    var compiled = BytecodeEmitter.emitModule(allocator, stmts) catch |err| return statusForError(err);
    defer compiled.deinit(allocator);
    fillIrBlock(allocator, &compiled, out) catch |err| return statusForError(err);
    return .ok;
}

pub export fn zint_free_chunk(
    alloc_za: *const abi_value.ZIntAlloc,
    chunk: *abi_ir.IrCompiledBlock,
) callconv(.c) void {
    const allocator = allocatorFromZInt(alloc_za);
    if (chunk.captured_names_ptr) |p| {
        const names = p[0..chunk.captured_names_len];
        for (names) |sn| {
            if (sn.ptr) |np| allocator.free(@constCast(np[0..sn.len]));
        }
        allocator.free(names);
    }
    if (chunk.exception_ranges_ptr) |p| allocator.free(p[0..chunk.exception_ranges_len]);
    if (chunk.captured_is_lexical_ptr) |p| allocator.free(p[0..chunk.captured_is_lexical_len]);
    if (chunk.call_sites_ptr) |p| allocator.free(p[0..chunk.call_sites_len]);
    if (chunk.constants_ptr) |p| {
        const cs = p[0..chunk.constants_len];
        for (cs) |sc| {
            if (sc.kind == .template_obj) {
                if (sc.ptr) |tp| allocator.free(@constCast(tp[0..sc.len]));
            }
        }
        allocator.free(cs);
    }
    if (chunk.ops_ptr) |p| allocator.free(p[0..chunk.ops_len]);
    chunk.* = .{};
}

/// Lowers the arithmetic, branch, and bare-call subset. Unsupported syntax is
/// reported during compilation; it still executes through the AST walker.
pub const BytecodeEmitter = struct {
    const LoopCtx = struct {
        breaks: std.ArrayListUnmanaged(usize) = .empty,
        continues: std.ArrayListUnmanaged(usize) = .empty,
        try_depth: u16,
        finally_depth: usize,
        label: ?[]const u8 = null,
        extra_labels: [8][]const u8 = undefined,
        extra_labels_len: u8 = 0,
        is_loop: bool = true,
        prev: ?*LoopCtx = null,

        fn hasLabel(self: *const @This(), target: []const u8) bool {
            if (self.label) |l| if (std.mem.eql(u8, l, target)) return true;
            for (self.extra_labels[0..self.extra_labels_len]) |el| {
                if (std.mem.eql(u8, el, target)) return true;
            }
            return false;
        }
    };

    const PendingTarget = struct {
        code: f64,
        lctx: *LoopCtx,
        is_continue: bool,
    };

    const FinallyCtx = struct {
        kind_reg: u8,
        val_reg: u8,
        jumps: std.ArrayListUnmanaged(usize) = .empty,
        pending_targets: std.ArrayListUnmanaged(PendingTarget) = .empty,
        has_return: bool = false,
        has_break: bool = false,
        has_continue: bool = false,

        fn deinit(self: *FinallyCtx, allocator: Allocator) void {
            self.jumps.deinit(allocator);
            self.pending_targets.deinit(allocator);
        }

        fn registerTarget(self: *FinallyCtx, allocator: Allocator, lctx: *LoopCtx, is_continue: bool) !f64 {
            for (self.pending_targets.items) |pt| {
                if (pt.lctx == lctx and pt.is_continue == is_continue) return pt.code;
            }
            const code: f64 = 5.0 + @as(f64, @floatFromInt(self.pending_targets.items.len));
            try self.pending_targets.append(allocator, .{
                .code = code,
                .lctx = lctx,
                .is_continue = is_continue,
            });
            return code;
        }
    };

    const IterCloseCtx = struct {
        iter_reg: u8,
        done_reg: u8,
    };

    const EmitterBinding = struct {
        name: []const u8,
        slot: u16,
        kind: codeblock.LocalKind,
        depth: u16,
        captured: bool,
        initialized: bool,
        assigned: bool = false,
        known_number: bool = false,
        prebound_tdz: bool = false,
    };

    allocator: Allocator,
    scope: codeblock.ScopeAnalysis,
    ops: std.ArrayListUnmanaged(codeblock.Op) = .empty,
    constants: std.ArrayListUnmanaged(codeblock.Constant) = .empty,
    exception_ranges: std.ArrayListUnmanaged(abi_ir.ExceptionRange) = .empty,
    finally_stack: std.ArrayListUnmanaged(FinallyCtx) = .empty,
    free_registers: std.ArrayListUnmanaged(u8) = .empty,
    call_sites: std.ArrayListUnmanaged(codeblock.CallSiteCache) = .empty,
    bindings: std.ArrayListUnmanaged(EmitterBinding) = .empty,
    next_register: u16,
    max_register: u16,
    scope_depth: u16 = 0,
    block_env_depth: u16 = 0,
    try_depth: u16 = 0,
    iter_close_stack: std.ArrayListUnmanaged(IterCloseCtx) = .empty,
    current_loop: ?*LoopCtx = null,
    pending_label: ?[]const u8 = null,
    pending_extra_labels: [8][]const u8 = undefined,
    pending_extra_labels_len: u8 = 0,
    is_module: bool = false,
    is_script: bool = false,
    script_completion_reg: ?u8 = null,

    pub fn emit(allocator: Allocator, function: *const zfunctions.FunctionNode) !CompiledCodeBlock {
        return emitWithStrict(allocator, function, false);
    }

    pub fn emitWithStrict(allocator: Allocator, function: *const zfunctions.FunctionNode, parent_strict: bool) !CompiledCodeBlock {
        const scope = try codeblock.ScopeAnalyzer.analyzeWithStrict(allocator, function, parent_strict);
        var self = BytecodeEmitter{
            .allocator = allocator,
            .scope = scope,
            .next_register = scope.local_count,
            .max_register = scope.local_count,
        };
        defer self.scope.deinit(allocator);
        defer self.free_registers.deinit(allocator);
        defer self.call_sites.deinit(allocator);
        defer self.bindings.deinit(allocator);
        defer {
            for (self.finally_stack.items) |*fc| fc.deinit(allocator);
            self.finally_stack.deinit(allocator);
            self.iter_close_stack.deinit(allocator);
        }
        errdefer self.ops.deinit(allocator);
        errdefer {
            for (self.constants.items) |c| {
                if (c == .template_obj) allocator.free(c.template_obj.packed_data);
            }
            self.constants.deinit(allocator);
        }
        errdefer self.exception_ranges.deinit(allocator);

        try self.initRootBindings();
        if (function.body == .block and function.body.block.data == .block) {
            try self.prebindBlockLexicals(function.body.block.data.block);
        }

        // Materialize `arguments` BEFORE parameter defaults so `function(a = arguments[0]) {}` works.
        if (self.scope.flags.needs_arguments and !self.scope.flags.is_arrow and self.resolveBinding("arguments") == null) {
            const args_reg = try self.emitSimple(.load_arguments);
            try self.emitStoreGlobalKey("arguments", args_reg, 3);
            self.freeRegister(args_reg);
        }

        // Emit prologue ONLY when defaults, rest, or destructuring params exist.
        var has_complex_params = (function.params.rest != null);
        if (!has_complex_params) {
            for (function.params.items) |param| {
                if (param.default != null or param.pattern.* != .identifier) {
                    has_complex_params = true;
                    break;
                }
            }
        }
        // Track whether any parameter default contains a function/closure so we
        // can isolate `paramEnv` from body `var` bindings (ECMA-262 10.2.11).
        var has_default_fn = false;
        if (has_complex_params) {
            for (function.params.items) |param| {
                if (param.default) |def_expr| {
                    if (exprContainsFunction(def_expr)) {
                        has_default_fn = true;
                        break;
                    }
                }
            }
            var has_pattern = false;
            for (function.params.items) |param| {
                if (param.pattern.* != .identifier) {
                    has_pattern = true;
                    break;
                }
            }
            if (has_pattern) {
                const raw_args = try self.allocRegister();
                try self.emitOp(.{ .opcode = .load_rest_args, .a = raw_args, .b = 0 });
                for (function.params.items, 0..) |param, i| {
                    const idx_const = try self.addConstant(.{ .number = @floatFromInt(i) });
                    const val_reg = try self.allocRegister();
                    try self.emitOp(.{ .opcode = .get_elem_const, .a = val_reg, .b = raw_args, .c = idx_const });
                    if (param.default) |def_expr| {
                        const def_name: ?[]const u8 = if (param.pattern.* == .identifier) param.pattern.identifier.name else null;
                        try self.emitDefaultIfUndefinedNamed(val_reg, def_expr, def_name);
                    }
                    try self.emitBindPattern(param.pattern, val_reg, .@"var");
                    self.freeRegister(val_reg);
                }
                self.freeRegister(raw_args);
            } else {
                for (function.params.items, 0..) |param, i| {
                    if (param.default) |def_expr| {
                        const slot = try small(@intCast(i));
                        const param_name: ?[]const u8 = if (param.pattern.* == .identifier) param.pattern.identifier.name else null;
                        // Reference to self or any later parameter in a default is a TDZ ReferenceError.
                        var refs_tdz_param = false;
                        for (function.params.items[i..]) |later| {
                            if (later.pattern.* == .identifier and exprReferencesIdent(def_expr, later.pattern.identifier.name)) {
                                refs_tdz_param = true;
                                break;
                            }
                        }
                        if (refs_tdz_param) {
                            const undef_reg = try self.emitSimple(.load_undefined);
                            const cmp_reg = try self.allocRegister();
                            try self.emitOp(.{ .opcode = .eq, .a = cmp_reg, .b = slot, .c = undef_reg });
                            self.freeRegister(undef_reg);
                            const skip_jump = try self.emitJump(.jump_if_false, cmp_reg);
                            self.freeRegister(cmp_reg);
                            try self.emitOp(.{ .opcode = .throw_value, .a = 0, .b = 2 });
                            try self.patchJump(skip_jump, self.ops.items.len);
                            continue;
                        }
                        try self.emitDefaultIfUndefinedNamed(slot, def_expr, param_name);
                    }
                }
            }
            if (function.params.rest) |rest_pat| {
                const rest_reg = try self.allocRegister();
                const start_idx = try small(@intCast(function.params.items.len));
                try self.emitOp(.{ .opcode = .load_rest_args, .a = rest_reg, .b = start_idx });
                try self.emitBindPattern(rest_pat, rest_reg, .@"var");
                self.freeRegister(rest_reg);
            }
        }

        // Copy captured identifier parameters from their incoming register slot
        // into the function's captured Environment so inner closures share the
        // live binding with the outer function body.
        for (function.params.items, 0..) |param, i| {
            if (param.pattern.* == .identifier) {
                const name = param.pattern.identifier.name;
                if (self.scope.capturesLocal(name)) {
                    const slot = try small(@intCast(i));
                    try self.emitStoreGlobalKey(name, slot, 0);
                }
            }
        }

        // For generators with non-simple parameters (defaults/destructuring/rest),
        // `make*GeneratorObjectBytecode` runs the prologue synchronously at call time
        // and suspends at this initial `.yield_value` before entering the body.
        if (function.is_generator and (has_complex_params or function.params.rest != null)) {
            const init_y = try self.emitSimple(.load_undefined);
            try self.emitOp(.{ .opcode = .yield_value, .a = init_y, .b = init_y, .c = 0 });
            self.freeRegister(init_y);
        }

        // If a parameter default contained a closure, push captured parameters
        // into `paramEnv` so default closures keep observing the parameter binding
        // even if the body re-declares a `var` with the same name (ECMA-262 10.2.11).
        var param_env_pushed: usize = 0;
        var has_body_only_cap_var = false;
        if (has_default_fn) {
            for (function.params.items, 0..) |param, i| {
                if (param.pattern.* == .identifier) {
                    const name = param.pattern.identifier.name;
                    if (self.scope.capturesLocal(name)) {
                        const slot = try small(@intCast(i));
                        const constant = try self.addConstantWide(.{ .property_key = name });
                        try self.emitOpWide(.push_env_var, constant, 0, slot);
                        self.block_env_depth += 1;
                        param_env_pushed += 1;
                    }
                }
            }
            for (scope.captured_locals) |n| {
                const kind = self.rootBindingKind(n);
                if (kind == .@"var" or kind == .function) {
                    var is_param = false;
                    for (function.params.items) |p| {
                        if (p.pattern.* == .identifier and std.mem.eql(u8, p.pattern.identifier.name, n)) {
                            is_param = true;
                            break;
                        }
                    }
                    if (!is_param) {
                        has_body_only_cap_var = true;
                        break;
                    }
                }
            }
            if (has_body_only_cap_var) {
                const undef_r = try self.emitSimple(.load_undefined);
                for (scope.captured_locals) |n| {
                    const kind = self.rootBindingKind(n);
                    if (kind != .@"var" and kind != .function) continue;
                    var is_param = false;
                    for (function.params.items) |p| {
                        if (p.pattern.* == .identifier and std.mem.eql(u8, p.pattern.identifier.name, n)) {
                            is_param = true;
                            break;
                        }
                    }
                    if (!is_param) {
                        const constant = try self.addConstantWide(.{ .property_key = n });
                        try self.emitOpWide(.push_env_var, constant, 0, undef_r);
                        self.block_env_depth += 1;
                        param_env_pushed += 1;
                    }
                }
                self.freeRegister(undef_r);
            }
        }
        try self.emitBody(function.body);
        while (param_env_pushed > 0) : (param_env_pushed -= 1) {
            self.block_env_depth -= 1;
        }
        try self.fuseCmpJumps();
        const ops = try self.ops.toOwnedSlice(allocator);
        errdefer allocator.free(ops);
        const constants = try self.constants.toOwnedSlice(allocator);
        errdefer allocator.free(constants);
        const exception_ranges = try self.exception_ranges.toOwnedSlice(allocator);
        errdefer allocator.free(exception_ranges);
        const call_target_cache = try self.call_sites.toOwnedSlice(allocator);
        errdefer allocator.free(call_target_cache);
        var cap_out_count: usize = 0;
        for (scope.captured_locals) |n| {
            if (has_default_fn) {
                const kind = self.rootBindingKind(n);
                if (kind == .@"var" or kind == .function) {
                    var is_param = false;
                    for (function.params.items) |p| {
                        if (p.pattern.* == .identifier and std.mem.eql(u8, p.pattern.identifier.name, n)) {
                            is_param = true;
                            break;
                        }
                    }
                    if (!is_param) continue;
                }
            }
            cap_out_count += 1;
        }
        const captured_names = try allocator.alloc([]const u8, cap_out_count);
        errdefer allocator.free(captured_names);
        const captured_is_lexical = try allocator.alloc(bool, cap_out_count);
        errdefer allocator.free(captured_is_lexical);
        var duped_count: usize = 0;
        errdefer for (captured_names[0..duped_count]) |n| allocator.free(n);
        for (scope.captured_locals) |n| {
            if (has_default_fn) {
                const kind = self.rootBindingKind(n);
                if (kind == .@"var" or kind == .function) {
                    var is_param = false;
                    for (function.params.items) |p| {
                        if (p.pattern.* == .identifier and std.mem.eql(u8, p.pattern.identifier.name, n)) {
                            is_param = true;
                            break;
                        }
                    }
                    if (!is_param) continue;
                }
            }
            captured_names[duped_count] = try allocator.dupe(u8, n);
            const kind = self.rootBindingKind(n);
            captured_is_lexical[duped_count] = (kind == .let or kind == .@"const");
            duped_count += 1;
        }
        return .{ .block = .{
            .ops = ops,
            .constants = constants,
            .exception_ranges = exception_ranges,
            .call_target_cache = call_target_cache,
            .captured_names = captured_names,
            .captured_is_lexical = captured_is_lexical,
            .local_count = scope.local_count,
            .register_count = self.max_register,
            .param_count = scope.param_count,
            .capture_count = @intCast(cap_out_count),
            .flags = self.scope.flags,
            .name = functionName(function),
        } };
    }

    fn isEmptyCompletionBlock(items: []const *zstatements.Statement) bool {
        for (items) |s| {
            switch (s.data) {
                .empty, .variable, .function_declaration, .class_declaration => {},
                .block => |nested| if (!isEmptyCompletionBlock(nested)) return false,
                else => return false,
            }
        }
        return true;
    }

    pub fn emitScript(allocator: Allocator, statements: anytype) !CompiledCodeBlock {
        const scope = try codeblock.ScopeAnalyzer.analyzeStatements(allocator, statements);
        var self = BytecodeEmitter{
            .allocator = allocator,
            .scope = scope,
            .next_register = scope.local_count,
            .max_register = scope.local_count,
            .is_script = true,
        };
        // Top-level scripts execute directly inside `script_env`; avoid
        // wrapping it in a throwaway child env via `vmCallDispatch.needs_env`.
        self.scope.flags.has_nested_fn = false;
        defer self.scope.deinit(allocator);
        defer self.free_registers.deinit(allocator);
        defer self.call_sites.deinit(allocator);
        defer self.bindings.deinit(allocator);
        defer {
            for (self.finally_stack.items) |*fc| fc.deinit(allocator);
            self.finally_stack.deinit(allocator);
            self.iter_close_stack.deinit(allocator);
        }
        errdefer self.ops.deinit(allocator);
        errdefer {
            for (self.constants.items) |c| {
                if (c == .template_obj) allocator.free(c.template_obj.packed_data);
            }
            self.constants.deinit(allocator);
        }
        errdefer self.exception_ranges.deinit(allocator);

        try self.initRootBindings();
        try self.prebindBlockLexicals(statements);

        // Hoist top-level function declarations before running the script body
        // so `const r = f(); function f() { return 7; } r;` matches ECMA-262.
        for (statements) |statement| {
            if (statement.data == .function_declaration) {
                try self.emitStatement(statement);
            }
        }

        var needs_comp_reg = false;
        for (statements) |statement| {
            switch (statement.data) {
                .empty, .variable, .function_declaration, .class_declaration, .import_decl, .export_decl, .debugger => {},
                else => {
                    needs_comp_reg = true;
                    break;
                },
            }
        }
        const comp_reg_opt: ?u8 = if (needs_comp_reg) blk_cr: {
            const cr = try self.allocRegister();
            try self.emitOp(.{ .opcode = .load_undefined, .a = cr });
            break :blk_cr cr;
        } else null;
        self.script_completion_reg = comp_reg_opt;
        defer self.script_completion_reg = null;
        for (statements) |statement| {
            switch (statement.data) {
                .function_declaration => {},
                .import_decl => {
                    const msg_reg = try self.emitConstant(.{ .string = "Cannot use import statement outside a module" });
                    try self.emitOp(.{ .opcode = .throw_value, .a = msg_reg, .b = 5 });
                    self.freeRegister(msg_reg);
                },
                .export_decl => {
                    const msg_reg = try self.emitConstant(.{ .string = "Unexpected token 'export'" });
                    try self.emitOp(.{ .opcode = .throw_value, .a = msg_reg, .b = 5 });
                    self.freeRegister(msg_reg);
                },
                .if_stmt, .switch_stmt, .while_stmt, .do_while, .for_stmt, .try_stmt => {
                    if (comp_reg_opt) |cr| try self.emitOp(.{ .opcode = .load_undefined, .a = cr });
                    try self.emitStatement(statement);
                },
                else => {
                    try self.emitStatement(statement);
                },
            }
        }
        // Persist top-level bindings that were assigned in this script into the
        // Realm/script Environment without penalizing loop registers or
        // overwriting prior bindings on bare `var x;`.
        for (self.bindings.items) |b| {
            if (b.depth == 0 and !b.captured and b.assigned and b.slot <= 255) {
                const init_mode: u8 = if (b.kind == .@"const") 2 else if (b.kind == .let or b.kind == .class) 1 else 0;
                try self.emitStoreGlobalKey(b.name, @intCast(b.slot), init_mode);
            }
        }
        if (comp_reg_opt) |cr| {
            try self.emitOp(.{ .opcode = .return_value, .a = cr });
            self.freeRegister(cr);
        } else {
            try self.emitOp(.{ .opcode = .return_undefined });
        }

        try self.fuseCmpJumps();
        const ops = try self.ops.toOwnedSlice(allocator);
        errdefer allocator.free(ops);
        const constants = try self.constants.toOwnedSlice(allocator);
        errdefer allocator.free(constants);
        const exception_ranges = try self.exception_ranges.toOwnedSlice(allocator);
        errdefer allocator.free(exception_ranges);
        const call_target_cache = try self.call_sites.toOwnedSlice(allocator);
        errdefer allocator.free(call_target_cache);
        return .{ .block = .{
            .ops = ops,
            .constants = constants,
            .exception_ranges = exception_ranges,
            .call_target_cache = call_target_cache,
            .captured_names = &.{},
            .local_count = scope.local_count,
            .register_count = self.max_register,
            .param_count = 0,
            .capture_count = 0,
            .flags = self.scope.flags,
            .name = null,
        } };
    }

    fn isHoistableDefaultFn(expr: *const zparser.Node) bool {
        if (expr.data != .function_like) return false;
        const fnode = zfunctions.asFunctionNode(expr.data.function_like);
        return fnode.kind == .function_expr or fnode.kind == .function_decl;
    }

    fn moduleDefaultLocalName(expr: *const zparser.Node) []const u8 {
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

    /// Compiles a synchronous ES Module top-level body directly against its
    /// linked `ModuleEnvironment` (`env`), preserving live bindings across
    /// imports/exports (`load_global` / `store_global` on depth-0 bindings).
    fn exprContainsTopLevelAwait(node: *const zparser.Node) bool {
        return switch (node.data) {
            .await_expr => true,
            .function_like => false,
            .class_like => |ptr| classHasSuspendInHeader(zfunctions.asClassNode(ptr), true, false),
            .paren, .spread => |inner| exprContainsTopLevelAwait(inner),
            .unary => |u| exprContainsTopLevelAwait(u.operand),
            .binary => |b| exprContainsTopLevelAwait(b.left) or exprContainsTopLevelAwait(b.right),
            .logical => |l| exprContainsTopLevelAwait(l.left) or exprContainsTopLevelAwait(l.right),
            .assignment => |a| exprContainsTopLevelAwait(a.target) or exprContainsTopLevelAwait(a.value),
            .conditional => |c| exprContainsTopLevelAwait(c.test_expr) or exprContainsTopLevelAwait(c.consequent) or exprContainsTopLevelAwait(c.alternate),
            .sequence => |items| blk: {
                for (items) |it| if (exprContainsTopLevelAwait(it)) break :blk true;
                break :blk false;
            },
            .call => |c| blk: {
                if (exprContainsTopLevelAwait(c.callee)) break :blk true;
                for (c.args) |a| if (exprContainsTopLevelAwait(a)) break :blk true;
                break :blk false;
            },
            .new_expr => |ne| blk: {
                if (exprContainsTopLevelAwait(ne.callee)) break :blk true;
                if (ne.args) |args| for (args) |a| if (exprContainsTopLevelAwait(a)) break :blk true;
                break :blk false;
            },
            .member => |m| exprContainsTopLevelAwait(m.object) or (m.computed and exprContainsTopLevelAwait(m.property)),
            .array_literal => |items| blk: {
                for (items) |maybe_it| if (maybe_it) |it| if (exprContainsTopLevelAwait(it)) break :blk true;
                break :blk false;
            },
            .object_literal => |items| blk: {
                for (items) |it| switch (it) {
                    .spread => |s| if (exprContainsTopLevelAwait(s)) break :blk true,
                    .property => |p| {
                        if (p.computed and exprContainsTopLevelAwait(p.key)) break :blk true;
                        if (exprContainsTopLevelAwait(p.value)) break :blk true;
                    },
                };
                break :blk false;
            },
            else => false,
        };
    }

    fn patternContainsTopLevelAwait(pattern: *const zstatements.BindingPattern) bool {
        return switch (pattern.*) {
            .identifier => false,
            .array => |array| blk: {
                for (array.elements) |maybe_el| if (maybe_el) |el| {
                    if (patternContainsTopLevelAwait(el.pattern)) break :blk true;
                    if (el.default) |def| if (exprContainsTopLevelAwait(def)) break :blk true;
                };
                if (array.rest) |rest| if (patternContainsTopLevelAwait(rest)) break :blk true;
                break :blk false;
            },
            .object => |object| blk: {
                for (object.properties) |prop| {
                    if (prop.computed_key) |ck| if (exprContainsTopLevelAwait(ck)) break :blk true;
                    if (patternContainsTopLevelAwait(prop.value)) break :blk true;
                    if (prop.default) |def| if (exprContainsTopLevelAwait(def)) break :blk true;
                }
                break :blk false;
            },
        };
    }

    fn exprContainsTopLevelYield(node: *const zparser.Node) bool {
        return switch (node.data) {
            .yield_expr => true,
            .function_like => false,
            .class_like => |ptr| classHasSuspendInHeader(zfunctions.asClassNode(ptr), false, true),
            .paren, .spread => |inner| exprContainsTopLevelYield(inner),
            .unary => |u| exprContainsTopLevelYield(u.operand),
            .binary => |b| exprContainsTopLevelYield(b.left) or exprContainsTopLevelYield(b.right),
            .logical => |l| exprContainsTopLevelYield(l.left) or exprContainsTopLevelYield(l.right),
            .assignment => |a| exprContainsTopLevelYield(a.target) or exprContainsTopLevelYield(a.value),
            .conditional => |c| exprContainsTopLevelYield(c.test_expr) or exprContainsTopLevelYield(c.consequent) or exprContainsTopLevelYield(c.alternate),
            .sequence => |items| blk: {
                for (items) |it| if (exprContainsTopLevelYield(it)) break :blk true;
                break :blk false;
            },
            .call => |c| blk: {
                if (exprContainsTopLevelYield(c.callee)) break :blk true;
                for (c.args) |a| if (exprContainsTopLevelYield(a)) break :blk true;
                break :blk false;
            },
            .new_expr => |ne| blk: {
                if (exprContainsTopLevelYield(ne.callee)) break :blk true;
                if (ne.args) |args| for (args) |a| if (exprContainsTopLevelYield(a)) break :blk true;
                break :blk false;
            },
            .member => |m| exprContainsTopLevelYield(m.object) or (m.computed and exprContainsTopLevelYield(m.property)),
            .array_literal => |items| blk: {
                for (items) |maybe_it| if (maybe_it) |it| if (exprContainsTopLevelYield(it)) break :blk true;
                break :blk false;
            },
            .object_literal => |items| blk: {
                for (items) |it| switch (it) {
                    .spread => |s| if (exprContainsTopLevelYield(s)) break :blk true,
                    .property => |p| {
                        if (p.computed and exprContainsTopLevelYield(p.key)) break :blk true;
                        if (exprContainsTopLevelYield(p.value)) break :blk true;
                    },
                };
                break :blk false;
            },
            else => false,
        };
    }

    fn stmtContainsTopLevelAwait(stmt: *const zstatements.Statement) bool {
        return switch (stmt.data) {
            .expr_stmt => |e| exprContainsTopLevelAwait(e),
            .variable => |v| blk: {
                if (v.kind == .await_using) break :blk true;
                for (v.declarators) |d| if (d.init) |init| if (exprContainsTopLevelAwait(init)) break :blk true;
                break :blk false;
            },
            .block => |items| blk: {
                for (items) |s| if (stmtContainsTopLevelAwait(s)) break :blk true;
                break :blk false;
            },
            .if_stmt => |s| exprContainsTopLevelAwait(s.test_expr) or stmtContainsTopLevelAwait(s.consequent) or (if (s.alternate) |alt| stmtContainsTopLevelAwait(alt) else false),
            .while_stmt => |s| exprContainsTopLevelAwait(s.test_expr) or stmtContainsTopLevelAwait(s.body),
            .do_while => |s| stmtContainsTopLevelAwait(s.body) or exprContainsTopLevelAwait(s.test_expr),
            .for_stmt => |s| blk: {
                switch (s.head) {
                    .c_style => |cs| {
                        if (cs.init) |init| switch (init) {
                            .decl => |v| {
                                if (v.kind == .await_using) break :blk true;
                                for (v.declarators) |d| if (d.init) |e| if (exprContainsTopLevelAwait(e)) break :blk true;
                            },
                            .expr => |e| if (exprContainsTopLevelAwait(e)) break :blk true,
                        };
                        if (cs.test_expr) |t| if (exprContainsTopLevelAwait(t)) break :blk true;
                        if (cs.update) |u| if (exprContainsTopLevelAwait(u)) break :blk true;
                    },
                    .for_in => |fi| if (exprContainsTopLevelAwait(fi.object)) break :blk true,
                    .for_of => |fo| {
                        if (fo.is_await) break :blk true;
                        if (fo.binding == .declared and fo.binding.declared.kind == .await_using) break :blk true;
                        if (exprContainsTopLevelAwait(fo.iterable)) break :blk true;
                    },
                }
                break :blk stmtContainsTopLevelAwait(s.body);
            },
            .switch_stmt => |s| blk: {
                if (exprContainsTopLevelAwait(s.discriminant)) break :blk true;
                for (s.cases) |c| {
                    if (c.test_expr) |t| if (exprContainsTopLevelAwait(t)) break :blk true;
                    for (c.consequent) |st| if (stmtContainsTopLevelAwait(st)) break :blk true;
                }
                break :blk false;
            },
            .try_stmt => |s| blk: {
                if (stmtContainsTopLevelAwait(s.block)) break :blk true;
                if (s.handler) |h| {
                    if (h.param) |p| if (patternContainsTopLevelAwait(p)) break :blk true;
                    if (stmtContainsTopLevelAwait(h.body)) break :blk true;
                }
                if (s.finalizer) |f| if (stmtContainsTopLevelAwait(f)) break :blk true;
                break :blk false;
            },
            .class_declaration => |ptr| classHasSuspendInHeader(zfunctions.asClassNode(ptr), true, false),
            .throw_stmt => |e| exprContainsTopLevelAwait(e),
            .labelled => |l| stmtContainsTopLevelAwait(l.body),
            .export_decl => |es| switch (es) {
                .default => |e| exprContainsTopLevelAwait(e),
                .declaration => |d| stmtContainsTopLevelAwait(d),
                else => false,
            },
            else => false,
        };
    }

    pub fn emitModule(allocator: Allocator, statements: anytype) !CompiledCodeBlock {
        const scope = try codeblock.ScopeAnalyzer.analyzeStatements(allocator, statements);
        var self = BytecodeEmitter{
            .allocator = allocator,
            .scope = scope,
            .next_register = scope.local_count,
            .max_register = scope.local_count,
            .is_module = true,
        };
        self.scope.flags.is_strict = true;
        for (statements) |s| {
            if (stmtContainsTopLevelAwait(s)) {
                self.scope.flags.is_async = true;
                break;
            }
        }
        // Execute directly inside the linked `ModuleEnvironment` instead of
        // wrapping it in a throwaway child env via `vmCallDispatch.needs_env`.
        self.scope.flags.has_nested_fn = false;
        self.scope.flags.has_dynamic_scope = false;
        defer self.scope.deinit(allocator);
        defer self.free_registers.deinit(allocator);
        defer self.call_sites.deinit(allocator);
        defer self.bindings.deinit(allocator);
        defer {
            for (self.finally_stack.items) |*fc| fc.deinit(allocator);
            self.finally_stack.deinit(allocator);
            self.iter_close_stack.deinit(allocator);
        }
        errdefer self.ops.deinit(allocator);
        errdefer {
            for (self.constants.items) |c| {
                if (c == .template_obj) allocator.free(c.template_obj.packed_data);
            }
            self.constants.deinit(allocator);
        }
        errdefer self.exception_ranges.deinit(allocator);

        // Do NOT bind depth-0 module variables to local registers: every read/write
        // at module top-level must go directly through `ModuleEnvironment` so
        // cross-module live bindings work with 100% ECMA-262 parity.
        for (statements) |statement| {
            switch (statement.data) {
                .import_decl => {},
                .function_declaration => {}, // hoisted in linkModuleGraph
                .export_decl => |e| switch (e) {
                    .declaration => |inner| {
                        if (inner.data == .function_declaration) continue;
                        try self.emitStatement(inner);
                    },
                    .default => |expr| {
                        if (isHoistableDefaultFn(expr)) continue;
                        const local_name = moduleDefaultLocalName(expr);
                        const val_reg = try self.emitNamedExpression(expr, "default");
                        // init_mode = 3 defines the default binding directly in ModuleEnvironment.
                        try self.emitStoreGlobalKey(local_name, val_reg, 3);
                        self.freeRegister(val_reg);
                    },
                    .named, .all => {},
                },
                else => try self.emitStatement(statement),
            }
        }
        try self.emitOp(.{ .opcode = .return_undefined });

        try self.fuseCmpJumps();
        const ops = try self.ops.toOwnedSlice(allocator);
        errdefer allocator.free(ops);
        const constants = try self.constants.toOwnedSlice(allocator);
        errdefer allocator.free(constants);
        const exception_ranges = try self.exception_ranges.toOwnedSlice(allocator);
        errdefer allocator.free(exception_ranges);
        const call_target_cache = try self.call_sites.toOwnedSlice(allocator);
        errdefer allocator.free(call_target_cache);
        return .{ .block = .{
            .ops = ops,
            .constants = constants,
            .exception_ranges = exception_ranges,
            .call_target_cache = call_target_cache,
            .captured_names = &.{},
            .local_count = scope.local_count,
            .register_count = self.max_register,
            .param_count = 0,
            .capture_count = 0,
            .flags = self.scope.flags,
            .name = null,
        } };
    }

    fn functionName(function: *const zfunctions.FunctionNode) ?[]const u8 {
        return switch (function.kind) {
            .function_decl => |kind| kind.name,
            .function_expr => |kind| kind.name,
            .method => |kind| kind.name,
            .arrow => null,
        };
    }

    fn emitPopEnvIfNotThrow(self: *BytecodeEmitter, env_mark: u16, kind_reg: u8) anyerror!void {
        if (self.block_env_depth <= env_mark) return;
        const pop_cmp = try self.allocRegister();
        const pop_one = try self.allocRegister();
        try self.emitLoadSmallInt(pop_one, 1.0);
        try self.emitOp(.{ .opcode = .eq, .a = pop_cmp, .b = kind_reg, .c = pop_one });
        const skip_pops = try self.emitJump(.jump_if_true, pop_cmp);
        self.freeRegister(pop_one);
        self.freeRegister(pop_cmp);
        while (self.block_env_depth > env_mark) {
            try self.emitOp(.{ .opcode = .pop_env });
            self.block_env_depth -= 1;
        }
        try self.patchJump(skip_pops, self.ops.items.len);
    }

    fn emitAsyncDisposeScope(self: *BytecodeEmitter, err_val_reg: u8, kind_reg: u8) anyerror!void {
        const saved_val = try self.allocRegister();
        try self.emitOp(.{ .opcode = .move, .a = saved_val, .b = err_val_reg });
        try self.emitOp(.{ .opcode = .dispose_scope, .a = err_val_reg, .b = kind_reg, .c = 1 });
        const undef_reg = try self.emitSimple(.load_undefined);
        const cmp_reg = try self.allocRegister();
        try self.emitOp(.{ .opcode = .eq, .a = cmp_reg, .b = err_val_reg, .c = undef_reg });
        self.freeRegister(undef_reg);
        const skip_await = try self.emitJump(.jump_if_true, cmp_reg);
        self.freeRegister(cmp_reg);
        try self.emitOp(.{ .opcode = .await_value, .a = err_val_reg, .b = err_val_reg });
        try self.patchJump(skip_await, self.ops.items.len);
        try self.emitOp(.{ .opcode = .move, .a = err_val_reg, .b = saved_val });
        try self.emitOp(.{ .opcode = .load_undefined, .a = saved_val });
        self.freeRegister(saved_val);
    }

    fn emitBody(self: *BytecodeEmitter, body: zfunctions.FunctionBody) !void {
        switch (body) {
            .expression => |expression| {
                try self.emitTailReturn(expression);
            },
            .block => |block| {
                const items = block.data.block;
                var has_using = false;
                var has_await_using = false;
                for (items) |item| {
                    if (item.data == .variable and (item.data.variable.kind == .using or item.data.variable.kind == .await_using)) {
                        has_using = true;
                        if (item.data.variable.kind == .await_using) has_await_using = true;
                    }
                }
                for (items) |statement| {
                    if (statement.data == .function_declaration) {
                        try self.emitStatement(statement);
                    }
                }
                if (!has_using) {
                    for (items) |statement| {
                        if (statement.data == .function_declaration) continue;
                        try self.emitStatement(statement);
                    }
                    try self.emitOp(.{ .opcode = .return_undefined });
                } else {
                    const env_mark = self.block_env_depth;
                    const kind_reg = try self.allocRegister();
                    const err_val_reg = try self.allocRegister();
                    const ctx_idx = self.finally_stack.items.len;
                    try self.finally_stack.append(self.allocator, .{
                        .kind_reg = kind_reg,
                        .val_reg = err_val_reg,
                    });
                    errdefer {
                        if (self.finally_stack.items.len > ctx_idx) {
                            var fc = self.finally_stack.pop().?;
                            fc.deinit(self.allocator);
                        }
                    }
                    const try_start: u32 = @intCast(self.ops.items.len);
                    for (items) |statement| {
                        if (statement.data == .function_declaration) continue;
                        try self.emitStatement(statement);
                    }
                    const try_end: u32 = @intCast(self.ops.items.len);
                    try self.emitLoadSmallInt(kind_reg, 0.0);
                    const normal_to_fin = try self.emitJump(.jump, 0);
                    const throw_handler_pc: u32 = @intCast(self.ops.items.len);
                    try self.exception_ranges.append(self.allocator, .{
                        .start_pc = try_start,
                        .end_pc = try_end,
                        .handler_pc = throw_handler_pc,
                        .target_reg = err_val_reg,
                        .kind = .finally_block,
                        .env_depth = std.math.cast(u8, env_mark) orelse return error.UnsupportedSyntax,
                    });
                    try self.emitLoadSmallInt(kind_reg, 1.0);
                    const finally_pc = self.ops.items.len;
                    try self.patchJump(normal_to_fin, finally_pc);
                    var ctx = self.finally_stack.pop().?;
                    defer ctx.deinit(self.allocator);
                    for (ctx.jumps.items) |j| try self.patchJump(j, finally_pc);
                    try self.emitPopEnvIfNotThrow(env_mark, kind_reg);
                    if (has_await_using and self.scope.flags.is_async) {
                        try self.emitAsyncDisposeScope(err_val_reg, kind_reg);
                    } else {
                        try self.emitOp(.{ .opcode = .dispose_scope, .a = err_val_reg, .b = kind_reg });
                    }
                    const cmp_reg = try self.allocRegister();
                    const code_reg = try self.allocRegister();
                    try self.emitLoadSmallInt(code_reg, 0.0);
                    try self.emitOp(.{ .opcode = .eq, .a = cmp_reg, .b = kind_reg, .c = code_reg });
                    const normal_exit = try self.emitJump(.jump_if_true, cmp_reg);
                    try self.emitLoadSmallInt(code_reg, 1.0);
                    try self.emitOp(.{ .opcode = .eq, .a = cmp_reg, .b = kind_reg, .c = code_reg });
                    const not_throw = try self.emitJump(.jump_if_false, cmp_reg);
                    try self.emitOp(.{ .opcode = .throw_value, .a = err_val_reg });
                    try self.patchJump(not_throw, self.ops.items.len);
                    if (ctx.has_return) {
                        try self.emitLoadSmallInt(code_reg, 2.0);
                        try self.emitOp(.{ .opcode = .eq, .a = cmp_reg, .b = kind_reg, .c = code_reg });
                        const not_ret = try self.emitJump(.jump_if_false, cmp_reg);
                        try self.emitOp(.{ .opcode = .return_value, .a = err_val_reg });
                        try self.patchJump(not_ret, self.ops.items.len);
                    }
                    try self.emitFinallyPendingTargets(&ctx, kind_reg, cmp_reg, code_reg);
                    self.freeRegister(code_reg);
                    self.freeRegister(cmp_reg);
                    try self.patchJump(normal_exit, self.ops.items.len);
                    self.freeRegister(err_val_reg);
                    self.freeRegister(kind_reg);
                    try self.emitOp(.{ .opcode = .return_undefined });
                }
            },
        }
    }

    fn initRootBindings(self: *BytecodeEmitter) !void {
        for (self.scope.locals) |local| {
            switch (local.kind) {
                .parameter, .@"var", .function => {
                    try self.bindings.append(self.allocator, .{
                        .name = local.name,
                        .slot = local.slot,
                        .kind = local.kind,
                        .depth = 0,
                        .captured = self.scope.capturesLocal(local.name),
                        .initialized = true,
                    });
                },
                else => {},
            }
        }
    }

    fn rootBindingKind(self: *const BytecodeEmitter, name: []const u8) ?codeblock.LocalKind {
        for (self.bindings.items) |b| {
            if (b.depth == 0 and std.mem.eql(u8, b.name, name)) return b.kind;
        }
        return self.scope.localKind(name);
    }

    fn prebindPatternLexical(self: *BytecodeEmitter, pattern: *const zstatements.BindingPattern, lkind: codeblock.LocalKind) anyerror!void {
        switch (pattern.*) {
            .identifier => |ident| {
                const slot = self.scope.patternSlot(pattern) orelse return error.UnsupportedSyntax;
                try self.bindings.append(self.allocator, .{
                    .name = ident.name,
                    .slot = slot,
                    .kind = lkind,
                    .depth = self.scope_depth,
                    .captured = self.scope.capturesLocal(ident.name),
                    .initialized = false,
                });
            },
            .array => |arr| {
                for (arr.elements) |maybe_el| {
                    if (maybe_el) |el| try self.prebindPatternLexical(el.pattern, lkind);
                }
                if (arr.rest) |rest| try self.prebindPatternLexical(rest, lkind);
            },
            .object => |obj| {
                for (obj.properties) |prop| try self.prebindPatternLexical(prop.value, lkind);
                if (obj.rest) |rest| {
                    const slot = self.scope.decl_slots.get(@ptrCast(&pattern.object.rest.?)) orelse return error.UnsupportedSyntax;
                    try self.bindings.append(self.allocator, .{
                        .name = rest.name,
                        .slot = slot,
                        .kind = lkind,
                        .depth = self.scope_depth,
                        .captured = self.scope.capturesLocal(rest.name),
                        .initialized = false,
                    });
                }
            },
        }
    }

    fn prebindVariableLexical(self: *BytecodeEmitter, variable: anytype) !void {
        const lkind: codeblock.LocalKind = if (variable.kind == .@"const" or variable.kind == .using or variable.kind == .await_using) .@"const" else .let;
        for (variable.declarators) |declarator| {
            try self.prebindPatternLexical(declarator.pattern, lkind);
        }
    }

    fn preEmitBlockCapturedTdzAll(self: *BytecodeEmitter, mark: usize) anyerror!void {
        var has_cap = false;
        for (self.bindings.items[mark..]) |b| {
            if (b.captured and !b.prebound_tdz and (b.kind == .let or b.kind == .@"const" or b.kind == .class)) {
                has_cap = true;
                break;
            }
        }
        if (!has_cap) return;
        const undef_reg = try self.emitSimple(.load_undefined);
        for (self.bindings.items[mark..]) |*b| {
            if (b.captured and !b.prebound_tdz and (b.kind == .let or b.kind == .@"const" or b.kind == .class)) {
                const is_const: u8 = if (b.kind == .@"const") 1 else 0;
                const constant = try self.addConstantWide(.{ .property_key = b.name });
                try self.emitOpWide(.push_env_var, constant, 2 | is_const, undef_reg);
                self.block_env_depth += 1;
                b.prebound_tdz = true;
            }
        }
        self.freeRegister(undef_reg);
    }

    fn prebindBlockLexicals(self: *BytecodeEmitter, stmts: anytype) anyerror!void {
        for (stmts) |stmt| {
            switch (stmt.data) {
                .variable => |variable| {
                    if (variable.kind != .@"var") {
                        try self.prebindVariableLexical(variable);
                    }
                },
                .class_declaration => |ptr| {
                    const cnode = zfunctions.asClassNode(ptr);
                    if (cnode.name) |name| {
                        const slot = self.scope.localSlot(name) orelse return error.UnsupportedSyntax;
                        try self.bindings.append(self.allocator, .{
                            .name = name,
                            .slot = slot,
                            .kind = .class,
                            .depth = self.scope_depth,
                            .captured = self.scope.capturesLocal(name),
                            .initialized = false,
                        });
                    }
                },
                .function_declaration => |ptr| {
                    if (self.scope_depth > 0) {
                        const fnode = zfunctions.asFunctionNode(ptr);
                        const name = fnode.kind.function_decl.name;
                        const slot = self.scope.decl_slots.get(@ptrCast(ptr)) orelse self.scope.localSlot(name) orelse return error.UnsupportedSyntax;
                        try self.bindings.append(self.allocator, .{
                            .name = name,
                            .slot = slot,
                            .kind = .let,
                            .depth = self.scope_depth,
                            .captured = self.scope.capturesLocal(name),
                            .initialized = false,
                        });
                    }
                },
                else => {},
            }
        }
    }

    fn resolveBinding(self: *const BytecodeEmitter, name: []const u8) ?EmitterBinding {
        var i = self.bindings.items.len;
        while (i > 0) {
            i -= 1;
            const b = self.bindings.items[i];
            if (std.mem.eql(u8, b.name, name)) return b;
        }
        return null;
    }

    fn findBindingIndexBySlot(self: *const BytecodeEmitter, slot: u16) ?usize {
        var i = self.bindings.items.len;
        while (i > 0) {
            i -= 1;
            if (self.bindings.items[i].slot == slot) return i;
        }
        return null;
    }

    fn emitConstAssignTypeError(self: *BytecodeEmitter) !void {
        try self.emitOp(.{ .opcode = .throw_value, .a = 0, .b = 1 });
    }

    fn emitStatement(self: *BytecodeEmitter, statement: *const zstatements.Statement) anyerror!void {
        switch (statement.data) {
            .block => |items| {
                var has_using = false;
                var has_await_using = false;
                for (items) |item| {
                    if (item.data == .variable and (item.data.variable.kind == .using or item.data.variable.kind == .await_using)) {
                        has_using = true;
                        if (item.data.variable.kind == .await_using) has_await_using = true;
                    }
                }
                const mark = self.bindings.items.len;
                const env_mark = self.block_env_depth;
                self.scope_depth += 1;
                defer {
                    self.bindings.items.len = mark;
                    self.scope_depth -= 1;
                }
                try self.prebindBlockLexicals(items);
                if (!has_using) {
                    try self.preEmitBlockCapturedTdzAll(mark);
                    for (items) |item| {
                        if (item.data == .function_declaration) try self.emitStatement(item);
                    }
                    for (items) |item| {
                        if (item.data == .function_declaration) continue;
                        try self.emitStatement(item);
                    }
                    while (self.block_env_depth > env_mark) {
                        try self.emitOp(.{ .opcode = .pop_env });
                        self.block_env_depth -= 1;
                    }
                } else {
                    const outer_env_mark = self.block_env_depth;
                    try self.preEmitBlockCapturedTdzAll(mark);
                    const dispose_env_mark = self.block_env_depth;
                    const kind_reg = try self.allocRegister();
                    const err_val_reg = try self.allocRegister();
                    const ctx_idx = self.finally_stack.items.len;
                    try self.finally_stack.append(self.allocator, .{
                        .kind_reg = kind_reg,
                        .val_reg = err_val_reg,
                    });
                    errdefer {
                        if (self.finally_stack.items.len > ctx_idx) {
                            var fc = self.finally_stack.pop().?;
                            fc.deinit(self.allocator);
                        }
                    }
                    const try_start: u32 = @intCast(self.ops.items.len);
                    for (items) |item| {
                        if (item.data == .function_declaration) try self.emitStatement(item);
                    }
                    for (items) |item| {
                        if (item.data == .function_declaration) continue;
                        try self.emitStatement(item);
                    }
                    const try_end: u32 = @intCast(self.ops.items.len);
                    try self.emitLoadSmallInt(kind_reg, 0.0);
                    const normal_to_fin = try self.emitJump(.jump, 0);
                    const throw_handler_pc: u32 = @intCast(self.ops.items.len);
                    try self.exception_ranges.append(self.allocator, .{
                        .start_pc = try_start,
                        .end_pc = try_end,
                        .handler_pc = throw_handler_pc,
                        .target_reg = err_val_reg,
                        .kind = .finally_block,
                        .env_depth = std.math.cast(u8, dispose_env_mark) orelse return error.UnsupportedSyntax,
                    });
                    try self.emitLoadSmallInt(kind_reg, 1.0);
                    const finally_pc = self.ops.items.len;
                    try self.patchJump(normal_to_fin, finally_pc);
                    var ctx = self.finally_stack.pop().?;
                    defer ctx.deinit(self.allocator);
                    for (ctx.jumps.items) |j| try self.patchJump(j, finally_pc);
                    try self.emitPopEnvIfNotThrow(dispose_env_mark, kind_reg);
                    if (has_await_using and self.scope.flags.is_async) {
                        try self.emitAsyncDisposeScope(err_val_reg, kind_reg);
                    } else {
                        try self.emitOp(.{ .opcode = .dispose_scope, .a = err_val_reg, .b = kind_reg });
                    }
                    while (self.block_env_depth > outer_env_mark) {
                        try self.emitOp(.{ .opcode = .pop_env });
                        self.block_env_depth -= 1;
                    }
                    const cmp_reg = try self.allocRegister();
                    const code_reg = try self.allocRegister();
                    try self.emitLoadSmallInt(code_reg, 0.0);
                    try self.emitOp(.{ .opcode = .eq, .a = cmp_reg, .b = kind_reg, .c = code_reg });
                    const normal_exit = try self.emitJump(.jump_if_true, cmp_reg);
                    try self.emitLoadSmallInt(code_reg, 1.0);
                    try self.emitOp(.{ .opcode = .eq, .a = cmp_reg, .b = kind_reg, .c = code_reg });
                    const not_throw = try self.emitJump(.jump_if_false, cmp_reg);
                    try self.emitOp(.{ .opcode = .throw_value, .a = err_val_reg });
                    try self.patchJump(not_throw, self.ops.items.len);
                    if (ctx.has_return) {
                        try self.emitLoadSmallInt(code_reg, 2.0);
                        try self.emitOp(.{ .opcode = .eq, .a = cmp_reg, .b = kind_reg, .c = code_reg });
                        const not_ret = try self.emitJump(.jump_if_false, cmp_reg);
                        if (self.finally_stack.items.len > 0) {
                            const outer = &self.finally_stack.items[self.finally_stack.items.len - 1];
                            if (err_val_reg != outer.val_reg) {
                                try self.emitOp(.{ .opcode = .move, .a = outer.val_reg, .b = err_val_reg });
                            }
                            try self.emitLoadSmallInt(outer.kind_reg, 2.0);
                            outer.has_return = true;
                            const j = try self.emitJump(.jump, 0);
                            try outer.jumps.append(self.allocator, j);
                        } else {
                            try self.emitOp(.{ .opcode = .return_value, .a = err_val_reg });
                        }
                        try self.patchJump(not_ret, self.ops.items.len);
                    }
                    try self.emitFinallyPendingTargets(&ctx, kind_reg, cmp_reg, code_reg);
                    self.freeRegister(code_reg);
                    self.freeRegister(cmp_reg);
                    try self.patchJump(normal_exit, self.ops.items.len);
                    self.freeRegister(err_val_reg);
                    self.freeRegister(kind_reg);
                }
            },
            .return_stmt => |value| {
                const await_ret = self.scope.flags.is_async and self.scope.flags.is_generator;
                if (self.finally_stack.items.len > 0) {
                    const ctx = &self.finally_stack.items[self.finally_stack.items.len - 1];
                    if (value) |expression| {
                        const register = try self.emitReadOperand(expression);
                        if (await_ret) {
                            try self.emitOp(.{ .opcode = .await_value, .a = ctx.val_reg, .b = register });
                        } else if (register != ctx.val_reg) {
                            try self.emitOp(.{ .opcode = .move, .a = ctx.val_reg, .b = register });
                        }
                        self.freeRegister(register);
                    } else {
                        try self.emitOp(.{ .opcode = .load_undefined, .a = ctx.val_reg });
                    }
                    try self.emitLoadSmallInt(ctx.kind_reg, 2);
                    ctx.has_return = true;
                    const j = try self.emitJump(.jump, 0);
                    try ctx.jumps.append(self.allocator, j);
                } else if (value) |expression| {
                    if (await_ret) {
                        const register = try self.emitReadOperand(expression);
                        const dst = try self.allocRegister();
                        try self.emitOp(.{ .opcode = .await_value, .a = dst, .b = register });
                        self.freeRegister(register);
                        try self.emitOp(.{ .opcode = .return_value, .a = dst });
                        self.freeRegister(dst);
                    } else if (self.try_depth == 0) {
                        try self.emitTailReturn(expression);
                    } else {
                        const register = try self.emitReadOperand(expression);
                        try self.emitOp(.{ .opcode = .return_value, .a = register });
                        self.freeRegister(register);
                    }
                } else try self.emitOp(.{ .opcode = .return_undefined });
            },
            .expr_stmt => |expression| {
                if (self.script_completion_reg) |comp_reg| {
                    const r = try self.emitExpression(expression);
                    if (r != comp_reg) {
                        try self.emitOp(.{ .opcode = .move, .a = comp_reg, .b = r });
                    }
                    self.freeRegister(r);
                } else {
                    try self.emitEffectExpression(expression);
                }
            },
            .variable => |variable| try self.emitVariable(variable),
            .if_stmt => |item| try self.emitIf(item),
            .while_stmt => |item| try self.emitWhile(item),
            .do_while => |item| try self.emitDoWhile(item),
            .for_stmt => |item| try self.emitFor(item.head, item.body),
            .function_declaration => |ptr| {
                if (!(self.is_module and self.scope_depth == 0)) {
                    try self.emitFunctionDeclaration(ptr);
                }
            },
            .class_declaration => |ptr| try self.emitClassDeclaration(ptr),
            .try_stmt => |item| try self.emitTry(item),
            .throw_stmt => |arg| try self.emitThrow(arg),
            .switch_stmt => |item| try self.emitSwitch(item),
            .labelled => |item| try self.emitLabelled(item),
            .with_stmt => |item| {
                const is_empty: u8 = if (item.body.data == .block and item.body.data.block.len == 0) 1 else 0;
                const obj_reg = if (is_empty != 0) try self.emitExpression(item.object) else try self.emitSimple(.load_undefined);
                try self.emitOp(.{ .opcode = .push_with_env, .a = obj_reg, .b = is_empty });
                self.freeRegister(obj_reg);
            },
            .debugger => {},
            .empty => {},
            .break_stmt => |label| {
                const lctx = self.findBreakTarget(label) orelse return error.UnsupportedSyntax;
                if (self.finally_stack.items.len > lctx.finally_depth) {
                    const ctx = &self.finally_stack.items[self.finally_stack.items.len - 1];
                    if (label == null and lctx == self.current_loop) {
                        try self.emitLoadSmallInt(ctx.kind_reg, 3);
                        ctx.has_break = true;
                    } else {
                        const target_code = try ctx.registerTarget(self.allocator, lctx, false);
                        try self.emitLoadSmallInt(ctx.kind_reg, target_code);
                    }
                    const j = try self.emitJump(.jump, 0);
                    try ctx.jumps.append(self.allocator, j);
                } else {
                    const j = try self.emitJump(.jump, 0);
                    try lctx.breaks.append(self.allocator, j);
                }
            },
            .continue_stmt => |label| {
                const lctx = self.findContinueTarget(label) orelse return error.UnsupportedSyntax;
                if (self.finally_stack.items.len > lctx.finally_depth) {
                    const ctx = &self.finally_stack.items[self.finally_stack.items.len - 1];
                    if (label == null and lctx == self.current_loop) {
                        try self.emitLoadSmallInt(ctx.kind_reg, 4);
                        ctx.has_continue = true;
                    } else {
                        const target_code = try ctx.registerTarget(self.allocator, lctx, true);
                        try self.emitLoadSmallInt(ctx.kind_reg, target_code);
                    }
                    const j = try self.emitJump(.jump, 0);
                    try ctx.jumps.append(self.allocator, j);
                } else {
                    const j = try self.emitJump(.jump, 0);
                    try lctx.continues.append(self.allocator, j);
                }
            },
            else => return error.UnsupportedSyntax,
        }
    }

    fn emitTdzRefError(self: *BytecodeEmitter, name: []const u8) anyerror!u8 {
        const name_reg = try self.emitConstant(.{ .string = name });
        try self.emitOp(.{ .opcode = .throw_value, .a = name_reg, .b = 2 });
        self.freeRegister(name_reg);
        return self.emitSimple(.load_undefined);
    }

    fn emitStore(self: *BytecodeEmitter, name: []const u8, reg: u8) !void {
        if (!self.is_script and std.mem.eql(u8, name, "arguments") and self.resolveBinding("arguments") == null) {
            return error.UnsupportedSyntax;
        }
        if (self.resolveBinding(name)) |b| {
            if (!b.initialized) {
                const dummy = try self.emitTdzRefError(name);
                self.freeRegister(dummy);
                return;
            }
            if (b.kind == .@"const") return self.emitConstAssignTypeError();
            if (!b.captured) {
                if (self.findBindingIndexBySlot(b.slot)) |b_idx| self.bindings.items[b_idx].assigned = true;
                return self.emitOp(.{ .opcode = .store_local, .a = try small(b.slot), .b = reg });
            }
        }
        return self.emitStoreGlobalKey(name, reg, 0);
    }

    fn emitBindIdentifierSlot(self: *BytecodeEmitter, name: []const u8, slot: u16, val_reg: u8, var_kind: zstatements.VariableKind) !void {
        if (var_kind == .@"var") {
            if (!self.scope.capturesLocal(name)) {
                const local_slot = try small(slot);
                if (val_reg != local_slot) {
                    try self.emitOp(.{ .opcode = .store_local, .a = local_slot, .b = val_reg });
                }
                if (self.findBindingIndexBySlot(slot)) |b_idx| self.bindings.items[b_idx].assigned = true;
            } else {
                try self.emitStoreGlobalKey(name, val_reg, 0);
            }
            return;
        }
        const b_idx = self.findBindingIndexBySlot(slot) orelse return error.UnsupportedSyntax;
        const is_captured = self.bindings.items[b_idx].captured;
        if (!is_captured) {
            const local_slot = try small(slot);
            if (val_reg != local_slot) {
                try self.emitOp(.{ .opcode = .store_local, .a = local_slot, .b = val_reg });
            }
            self.bindings.items[b_idx].initialized = true;
            self.bindings.items[b_idx].assigned = true;
        } else if (self.scope_depth > 0 and !self.bindings.items[b_idx].prebound_tdz) {
            self.bindings.items[b_idx].initialized = true;
            const is_const_flag: u8 = if (var_kind == .@"const" or var_kind == .using or var_kind == .await_using) 1 else 0;
            const constant = try self.addConstantWide(.{ .property_key = name });
            try self.emitOpWide(.push_env_var, constant, is_const_flag, val_reg);
            self.block_env_depth += 1;
        } else {
            self.bindings.items[b_idx].initialized = true;
            const init_mode: u8 = if (var_kind == .@"const" or var_kind == .using or var_kind == .await_using) 2 else 1;
            try self.emitStoreGlobalKey(name, val_reg, init_mode);
        }
    }

    fn emitDefaultIfUndefinedNamed(self: *BytecodeEmitter, val_reg: u8, default_expr: *const zparser.Node, inferred_name: ?[]const u8) anyerror!void {
        const undef_reg = try self.emitSimple(.load_undefined);
        const cmp_reg = try self.allocRegister();
        try self.emitOp(.{ .opcode = .eq, .a = cmp_reg, .b = val_reg, .c = undef_reg });
        self.freeRegister(undef_reg);
        const skip_jump = try self.emitJump(.jump_if_false, cmp_reg);
        self.freeRegister(cmp_reg);
        const def_reg = if (inferred_name) |n|
            try self.emitNamedExpression(default_expr, n)
        else
            try self.emitExpression(default_expr);
        if (def_reg != val_reg) {
            try self.emitOp(.{ .opcode = .move, .a = val_reg, .b = def_reg });
            if (def_reg >= self.scope.local_count) {
                try self.emitOp(.{ .opcode = .load_undefined, .a = def_reg });
            }
        }
        self.freeRegister(def_reg);
        try self.patchJump(skip_jump, self.ops.items.len);
    }

    fn emitDefaultIfUndefined(self: *BytecodeEmitter, val_reg: u8, default_expr: *const zparser.Node) anyerror!void {
        return self.emitDefaultIfUndefinedNamed(val_reg, default_expr, null);
    }

    fn emitIterDestrStep(self: *BytecodeEmitter, iter_reg: u8, done_reg: u8, val_reg: u8) anyerror!void {
        try self.emitOp(.{ .opcode = .load_undefined, .a = val_reg });
        const already_done = try self.emitJump(.jump_if_true, done_reg);
        // Mark done before iter_next so a throw inside next() skips IteratorClose.
        try self.emitOp(.{ .opcode = .load_true, .a = done_reg });
        try self.emitOp(.{ .opcode = .iter_next, .a = val_reg, .b = done_reg, .c = iter_reg });
        const not_done = try self.emitJump(.jump_if_false, done_reg);
        try self.emitOp(.{ .opcode = .load_undefined, .a = val_reg });
        try self.patchJump(not_done, self.ops.items.len);
        try self.patchJump(already_done, self.ops.items.len);
    }

    fn emitIterDestrRest(self: *BytecodeEmitter, iter_reg: u8, done_reg: u8, rest_reg: u8) anyerror!void {
        try self.emitOp(.{ .opcode = .new_array, .a = rest_reg, .b = 0 });
        const rest_val = try self.allocRegister();
        const rest_loop = self.ops.items.len;
        const rest_done = try self.emitJump(.jump_if_true, done_reg);
        try self.emitOp(.{ .opcode = .load_true, .a = done_reg });
        try self.emitOp(.{ .opcode = .iter_next, .a = rest_val, .b = done_reg, .c = iter_reg });
        const rest_break = try self.emitJump(.jump_if_true, done_reg);
        try self.emitOp(.{ .opcode = .array_push, .a = rest_reg, .b = rest_val });
        const back = try self.emitJump(.jump, 0);
        try self.patchJump(back, rest_loop);
        const rest_end = self.ops.items.len;
        try self.patchJump(rest_done, rest_end);
        try self.patchJump(rest_break, rest_end);
        self.freeRegister(rest_val);
    }

    fn emitIterDestrClose(self: *BytecodeEmitter, iter_reg: u8, done_reg: u8, err_val_reg: u8, try_start: u32, try_end: u32) anyerror!void {
        // Normal completion: close iterator if not exhausted.
        const skip_close = try self.emitJump(.jump_if_true, done_reg);
        try self.emitOp(.{ .opcode = .iter_close, .a = iter_reg });
        try self.patchJump(skip_close, self.ops.items.len);
        const end_jump = try self.emitJump(.jump, 0);

        // Abrupt throw during default/binding/assignment/rest: close if not done, then rethrow.
        const handler_pc: u32 = @intCast(self.ops.items.len);
        try self.exception_ranges.append(self.allocator, .{
            .start_pc = try_start,
            .end_pc = try_end,
            .handler_pc = handler_pc,
            .target_reg = err_val_reg,
            .kind = .finally_block,
            .env_depth = std.math.cast(u8, self.block_env_depth) orelse return error.UnsupportedSyntax,
        });
        const skip_close_err = try self.emitJump(.jump_if_true, done_reg);
        try self.emitOp(.{ .opcode = .iter_close, .a = iter_reg, .b = 1 });
        try self.patchJump(skip_close_err, self.ops.items.len);
        try self.emitOp(.{ .opcode = .throw_value, .a = err_val_reg });

        try self.patchJump(end_jump, self.ops.items.len);
    }

    fn emitBindPattern(self: *BytecodeEmitter, pattern: *const zstatements.BindingPattern, src_reg: u8, var_kind: zstatements.VariableKind) anyerror!void {
        switch (pattern.*) {
            .identifier => |ident| {
                if (self.is_module and self.scope_depth == 0) {
                    const init_mode: u8 = if (var_kind == .@"const" or var_kind == .using or var_kind == .await_using) 2 else if (var_kind == .let) 1 else 0;
                    try self.emitStoreGlobalKey(ident.name, src_reg, init_mode);
                    return;
                }
                const slot = self.scope.patternSlot(pattern) orelse return error.UnsupportedSyntax;
                try self.emitBindIdentifierSlot(ident.name, slot, src_reg, var_kind);
            },
            .array => |arr| {
                const iter_reg = try self.allocRegister();
                try self.emitOp(.{ .opcode = .iter_init, .a = iter_reg, .b = src_reg });
                const done_reg = try self.allocRegister();
                try self.emitOp(.{ .opcode = .load_false, .a = done_reg });
                const err_val_reg = try self.allocRegister();
                const try_start: u32 = @intCast(self.ops.items.len);
                {
                    try self.iter_close_stack.append(self.allocator, .{ .iter_reg = iter_reg, .done_reg = done_reg });
                    defer _ = self.iter_close_stack.pop();

                    for (arr.elements) |maybe_el| {
                        const val_reg = try self.allocRegister();
                        try self.emitIterDestrStep(iter_reg, done_reg, val_reg);
                        if (maybe_el) |el| {
                            if (el.default) |def_expr| {
                                const def_name: ?[]const u8 = if (el.pattern.* == .identifier) el.pattern.identifier.name else null;
                                try self.emitDefaultIfUndefinedNamed(val_reg, def_expr, def_name);
                            }
                            try self.emitBindPattern(el.pattern, val_reg, var_kind);
                        }
                        try self.emitOp(.{ .opcode = .load_undefined, .a = val_reg });
                        self.freeRegister(val_reg);
                    }
                    if (arr.rest) |rest| {
                        const rest_reg = try self.allocRegister();
                        try self.emitIterDestrRest(iter_reg, done_reg, rest_reg);
                        try self.emitBindPattern(rest, rest_reg, var_kind);
                        try self.emitOp(.{ .opcode = .load_undefined, .a = rest_reg });
                        self.freeRegister(rest_reg);
                    }
                }

                const try_end: u32 = @intCast(self.ops.items.len);
                try self.emitIterDestrClose(iter_reg, done_reg, err_val_reg, try_start, try_end);
                try self.emitOp(.{ .opcode = .load_undefined, .a = err_val_reg });
                try self.emitOp(.{ .opcode = .load_undefined, .a = iter_reg });
                self.freeRegister(err_val_reg);
                self.freeRegister(done_reg);
                self.freeRegister(iter_reg);
            },
            .object => |obj| {
                // ECMA-262: RequireObjectCoercible(src) must always run before
                // reading properties or evaluating computed keys.
                const check_reg = try self.emitConstant(.{ .string = "" });
                try self.emitOp(.{ .opcode = .to_prop_key, .a = check_reg, .b = src_reg });
                self.freeRegister(check_reg);
                const excl_reg: ?u8 = if (obj.rest != null) blk: {
                    const er = try self.allocRegister();
                    try self.emitOp(.{ .opcode = .new_array, .a = er, .b = 0 });
                    break :blk er;
                } else null;
                for (obj.properties) |prop| {
                    const val_reg = try self.allocRegister();
                    if (prop.computed_key) |ck| {
                        const key_reg = try self.emitExpression(ck);
                        try self.emitOp(.{ .opcode = .to_prop_key, .a = key_reg, .b = src_reg });
                        if (excl_reg) |er| {
                            try self.emitOp(.{ .opcode = .array_push, .a = er, .b = key_reg });
                        }
                        try self.emitOp(.{ .opcode = .get_elem, .a = val_reg, .b = src_reg, .c = key_reg });
                        self.freeRegister(key_reg);
                    } else {
                        if (excl_reg) |er| {
                            const k_reg = try self.emitConstant(.{ .string = prop.key });
                            try self.emitOp(.{ .opcode = .array_push, .a = er, .b = k_reg });
                            self.freeRegister(k_reg);
                        }
                        try self.emitGetPropKey(val_reg, src_reg, prop.key);
                    }
                    if (prop.default) |def_expr| {
                        const def_name: ?[]const u8 = if (prop.value.* == .identifier) prop.value.identifier.name else null;
                        try self.emitDefaultIfUndefinedNamed(val_reg, def_expr, def_name);
                    }
                    try self.emitBindPattern(prop.value, val_reg, var_kind);
                    self.freeRegister(val_reg);
                }
                if (obj.rest) |rest| {
                    const rest_reg = try self.allocRegister();
                    try self.emitOp(.{ .opcode = .new_object, .a = rest_reg });
                    try self.emitOp(.{ .opcode = .copy_data_props, .a = rest_reg, .b = src_reg, .c = excl_reg.? });
                    const slot = self.scope.decl_slots.get(@ptrCast(&pattern.object.rest.?)) orelse return error.UnsupportedSyntax;
                    try self.emitBindIdentifierSlot(rest.name, slot, rest_reg, var_kind);
                    self.freeRegister(rest_reg);
                }
                if (excl_reg) |er| self.freeRegister(er);
            },
        }
    }

    fn emitVariable(self: *BytecodeEmitter, variable: anytype) !void {
        const is_using = (variable.kind == .using or variable.kind == .await_using);
        const is_async_using: u8 = if (variable.kind == .await_using) 1 else 0;
        if (is_using and variable.kind == .await_using and !self.scope.flags.is_async) return error.UnsupportedSyntax;
        for (variable.declarators) |declarator| {
            if (declarator.pattern.* != .identifier) {
                const init = declarator.init orelse return error.UnsupportedSyntax;
                const val_reg = try self.emitExpression(init);
                if (is_using) try self.emitOp(.{ .opcode = .add_disposable, .a = val_reg, .b = is_async_using });
                try self.emitBindPattern(declarator.pattern, val_reg, variable.kind);
                if (val_reg >= self.scope.local_count) {
                    try self.emitOp(.{ .opcode = .load_undefined, .a = val_reg });
                }
                self.freeRegister(val_reg);
                continue;
            }
            const name = declarator.pattern.identifier.name;
            if (self.is_module and (self.scope_depth == 0 or variable.kind == .@"var")) {
                if (variable.kind == .@"var" and declarator.init == null) continue;
                const val_reg = if (declarator.init) |init|
                    try self.emitExpression(init)
                else
                    try self.emitSimple(.load_undefined);
                if (is_using) try self.emitOp(.{ .opcode = .add_disposable, .a = val_reg, .b = is_async_using });
                const init_mode: u8 = if (variable.kind == .@"const" or is_using) 2 else if (variable.kind == .let) 1 else 0;
                try self.emitStoreGlobalKey(name, val_reg, init_mode);
                self.freeRegister(val_reg);
                continue;
            }
            const slot = self.scope.patternSlot(declarator.pattern) orelse return error.UnsupportedSyntax;
            if (variable.kind == .@"var") {
                if (declarator.init == null) continue;
                const init = declarator.init.?;
                if (!self.scope.capturesLocal(name)) {
                    const local_slot = try small(slot);
                    try self.emitExprInto(init, local_slot, name);
                    if (self.findBindingIndexBySlot(slot)) |b_idx| {
                        self.bindings.items[b_idx].assigned = true;
                        self.bindings.items[b_idx].known_number = isGuaranteedNumberExpr(init);
                    }
                } else {
                    const val_reg = try self.emitNamedExpression(init, name);
                    try self.emitStoreGlobalKey(name, val_reg, 0);
                    self.freeRegister(val_reg);
                }
                continue;
            }
            const b_idx = self.findBindingIndexBySlot(slot) orelse return error.UnsupportedSyntax;
            const is_captured = self.bindings.items[b_idx].captured;
            if (!is_captured) {
                const local_slot = try small(slot);
                if (declarator.init) |init| {
                    try self.emitExprInto(init, local_slot, name);
                    self.bindings.items[b_idx].known_number = isGuaranteedNumberExpr(init);
                } else {
                    try self.emitOp(.{ .opcode = .load_undefined, .a = local_slot });
                }
                if (is_using) try self.emitOp(.{ .opcode = .add_disposable, .a = local_slot, .b = is_async_using });
                self.bindings.items[b_idx].initialized = true;
                self.bindings.items[b_idx].assigned = true;
            } else if (self.scope_depth > 0 and !self.bindings.items[b_idx].prebound_tdz) {
                const val_reg = if (declarator.init) |init|
                    try self.emitNamedExpression(init, name)
                else
                    try self.emitSimple(.load_undefined);
                if (is_using) try self.emitOp(.{ .opcode = .add_disposable, .a = val_reg, .b = is_async_using });
                self.bindings.items[b_idx].initialized = true;
                self.bindings.items[b_idx].assigned = true;
                const is_const_flag: u8 = if (variable.kind == .@"const" or is_using) 1 else 0;
                const constant = try self.addConstantWide(.{ .property_key = name });
                try self.emitOpWide(.push_env_var, constant, is_const_flag, val_reg);
                self.block_env_depth += 1;
                self.freeRegister(val_reg);
            } else {
                const val_reg = if (declarator.init) |init|
                    try self.emitNamedExpression(init, name)
                else
                    try self.emitSimple(.load_undefined);
                if (is_using) try self.emitOp(.{ .opcode = .add_disposable, .a = val_reg, .b = is_async_using });
                self.bindings.items[b_idx].initialized = true;
                self.bindings.items[b_idx].assigned = true;
                const init_mode: u8 = if (variable.kind == .@"const" or is_using) 2 else 1;
                try self.emitStoreGlobalKey(name, val_reg, init_mode);
                self.freeRegister(val_reg);
            }
        }
    }

    fn emitExprInto(self: *BytecodeEmitter, expression: *const zparser.Node, target_slot: u8, target_name: []const u8) anyerror!void {
        const cur = unwrapParen(expression);
        if (cur.data == .object_literal and !exprReferencesIdent(cur, target_name)) {
            try self.emitObjectLiteralInto(cur.data.object_literal, target_slot);
            return;
        }
        if (cur.data == .array_literal and !exprReferencesIdent(cur, target_name)) {
            try self.emitArrayLiteralInto(cur.data.array_literal, target_slot);
            if (self.findBindingIndexBySlot(target_slot)) |b_idx| self.bindings.items[b_idx].assigned = true;
            return;
        }
        const val_reg = try self.emitNamedExpression(cur, target_name);
        if (self.findBindingIndexBySlot(target_slot)) |b_idx| self.bindings.items[b_idx].assigned = true;
        if (val_reg == target_slot) return;
        if (isSingleDefExpr(cur) and val_reg >= self.scope.local_count and self.ops.items.len > 0 and self.ops.items[self.ops.items.len - 1].a == val_reg and isRegisterDefOpcode(self.ops.items[self.ops.items.len - 1].opcode)) {
            self.ops.items[self.ops.items.len - 1].a = target_slot;
            self.freeRegister(val_reg);
            return;
        }
        try self.emitOp(.{ .opcode = .store_local, .a = target_slot, .b = val_reg });
        self.freeRegister(val_reg);
    }

    fn emitIf(self: *BytecodeEmitter, item: anytype) anyerror!void {
        if (self.script_completion_reg) |cr| try self.emitOp(.{ .opcode = .load_undefined, .a = cr });
        const condition = try self.emitExpression(item.test_expr);
        const false_jump = try self.emitJump(.jump_if_false, condition);
        self.freeRegister(condition);
        try self.emitStatement(item.consequent);
        if (item.alternate) |alternate| {
            const end_jump = try self.emitJump(.jump, 0);
            try self.patchJump(false_jump, self.ops.items.len);
            try self.emitStatement(alternate);
            try self.patchJump(end_jump, self.ops.items.len);
        } else try self.patchJump(false_jump, self.ops.items.len);
    }

    fn emitWhile(self: *BytecodeEmitter, item: anytype) anyerror!void {
        if (self.script_completion_reg) |cr| try self.emitOp(.{ .opcode = .load_undefined, .a = cr });
        var lctx = LoopCtx{
            .try_depth = self.try_depth,
            .finally_depth = self.finally_stack.items.len,
            .label = self.consumePendingLabel(),
            .extra_labels = self.pending_extra_labels,
            .extra_labels_len = blk_lbl: {
                const n = self.pending_extra_labels_len;
                self.pending_extra_labels_len = 0;
                break :blk_lbl n;
            },
            .is_loop = true,
            .prev = self.current_loop,
        };
        const prev_loop = self.current_loop;
        self.current_loop = &lctx;
        defer {
            self.current_loop = prev_loop;
            lctx.breaks.deinit(self.allocator);
            lctx.continues.deinit(self.allocator);
        }
        const start = self.ops.items.len;
        const condition = try self.emitExpression(item.test_expr);
        const end_jump = try self.emitJump(.jump_if_false, condition);
        self.freeRegister(condition);
        try self.emitStatement(item.body);
        for (lctx.continues.items) |cj| try self.patchJump(cj, start);
        const back = try self.emitJump(.jump, 0);
        try self.patchJump(back, start);
        const after = self.ops.items.len;
        try self.patchJump(end_jump, after);
        for (lctx.breaks.items) |bj| try self.patchJump(bj, after);
    }

    fn emitDoWhile(self: *BytecodeEmitter, item: anytype) anyerror!void {
        var lctx = LoopCtx{
            .try_depth = self.try_depth,
            .finally_depth = self.finally_stack.items.len,
            .label = self.consumePendingLabel(),
            .extra_labels = self.pending_extra_labels,
            .extra_labels_len = blk_lbl: {
                const n = self.pending_extra_labels_len;
                self.pending_extra_labels_len = 0;
                break :blk_lbl n;
            },
            .is_loop = true,
            .prev = self.current_loop,
        };
        const prev_loop = self.current_loop;
        self.current_loop = &lctx;
        defer {
            self.current_loop = prev_loop;
            lctx.breaks.deinit(self.allocator);
            lctx.continues.deinit(self.allocator);
        }
        const start = self.ops.items.len;
        try self.emitStatement(item.body);
        const cond_pc = self.ops.items.len;
        for (lctx.continues.items) |cj| try self.patchJump(cj, cond_pc);
        const condition = try self.emitExpression(item.test_expr);
        const back = try self.emitJump(.jump_if_true, condition);
        self.freeRegister(condition);
        try self.patchJump(back, start);
        const after = self.ops.items.len;
        for (lctx.breaks.items) |bj| try self.patchJump(bj, after);
    }

    fn emitFor(self: *BytecodeEmitter, head: zstatements.ForHead, body: *const zstatements.Statement) anyerror!void {
        switch (head) {
            .c_style => |c_style| {
                const is_using_init = if (c_style.init) |init| (init == .decl and (init.decl.kind == .using or init.decl.kind == .await_using)) else false;
                const is_await_using_init = is_using_init and c_style.init.?.decl.kind == .await_using;
                if (is_await_using_init and !self.scope.flags.is_async) return error.UnsupportedSyntax;
                const outer_env_mark_for = self.block_env_depth;
                var dispose_env_mark_for = outer_env_mark_for;
                var u_kind_reg: u8 = 0;
                var u_err_reg: u8 = 0;
                var u_try_start: u32 = 0;
                const u_ctx_idx = self.finally_stack.items.len;
                if (is_using_init) {
                    u_kind_reg = try self.allocRegister();
                    u_err_reg = try self.allocRegister();
                    try self.finally_stack.append(self.allocator, .{
                        .kind_reg = u_kind_reg,
                        .val_reg = u_err_reg,
                    });
                }
                errdefer if (is_using_init) {
                    if (self.finally_stack.items.len > u_ctx_idx) {
                        var fc = self.finally_stack.pop().?;
                        fc.deinit(self.allocator);
                    }
                };
                const has_lex_init = if (c_style.init) |init| (init == .decl and init.decl.kind != .@"var") else false;
                const lex_mark = self.bindings.items.len;
                if (has_lex_init) self.scope_depth += 1;
                defer if (has_lex_init) {
                    self.bindings.items.len = lex_mark;
                    self.scope_depth -= 1;
                };
                const CapturedLoopVar = struct {
                    b_idx: usize,
                    name: []const u8,
                    slot: u8,
                    is_const: u8,
                    const_idx: u16,
                };
                var cap_vars: std.ArrayListUnmanaged(CapturedLoopVar) = .empty;
                defer cap_vars.deinit(self.allocator);
                var init_has_fn = false;
                if (has_lex_init) {
                    if (c_style.init) |init| switch (init) {
                        .decl => |v| for (v.declarators) |d| {
                            if (d.init) |e| if (exprContainsFunction(e)) {
                                init_has_fn = true;
                            };
                        },
                        .expr => |e| if (exprContainsFunction(e)) {
                            init_has_fn = true;
                        },
                    };
                    try self.prebindVariableLexical(c_style.init.?.decl);
                    var bi = lex_mark;
                    while (bi < self.bindings.items.len) : (bi += 1) {
                        if (self.bindings.items[bi].captured) {
                            const b = &self.bindings.items[bi];
                            try cap_vars.append(self.allocator, .{
                                .b_idx = bi,
                                .name = b.name,
                                .slot = try small(b.slot),
                                .is_const = if (b.kind == .@"const") 1 else 0,
                                .const_idx = try self.addConstantWide(.{ .property_key = b.name }),
                            });
                            if (init_has_fn or is_using_init) {
                                b.prebound_tdz = true;
                            } else {
                                b.captured = false;
                            }
                        }
                    }
                }
                const use_init_env = (init_has_fn or is_using_init) and cap_vars.items.len > 0;
                if (use_init_env) {
                    const undef_init = try self.emitSimple(.load_undefined);
                    for (cap_vars.items) |cv| {
                        try self.emitOpWide(.push_env_var, cv.const_idx, 2 | cv.is_const, undef_init);
                        self.block_env_depth += 1;
                    }
                    self.freeRegister(undef_init);
                }
                if (is_using_init) {
                    dispose_env_mark_for = self.block_env_depth;
                    u_try_start = @intCast(self.ops.items.len);
                }
                if (c_style.init) |init| switch (init) {
                    .decl => |variable| {
                        try self.emitVariable(variable);
                    },
                    .expr => |expression| {
                        const reg = try self.emitExpression(expression);
                        self.freeRegister(reg);
                    },
                };
                if (use_init_env) {
                    for (cap_vars.items) |cv| {
                        try self.emitOpWide(.load_global, cv.slot, cv.const_idx, 0);
                        self.bindings.items[cv.b_idx].prebound_tdz = false;
                    }
                }
                if (self.script_completion_reg) |cr| try self.emitOp(.{ .opcode = .load_undefined, .a = cr });
                var lctx = LoopCtx{
                    .try_depth = self.try_depth,
                    .finally_depth = self.finally_stack.items.len,
                    .label = self.consumePendingLabel(),
                    .extra_labels = self.pending_extra_labels,
                    .extra_labels_len = blk_lbl: {
                        const n = self.pending_extra_labels_len;
                        self.pending_extra_labels_len = 0;
                        break :blk_lbl n;
                    },
                    .is_loop = true,
                    .prev = self.current_loop,
                };
                const prev_loop = self.current_loop;
                self.current_loop = &lctx;
                defer {
                    self.current_loop = prev_loop;
                    lctx.breaks.deinit(self.allocator);
                    lctx.continues.deinit(self.allocator);
                }
                // ECMA-262 14.7.4.3 CreatePerIterationEnvironment: push iteration-0
                // env after `init`, so `test_expr` and `body` run in the iteration's
                // own environment. Before `update`, clone current values into a fresh
                // environment so `update` never mutates closures captured by `body`.
                for (cap_vars.items) |cv| {
                    try self.emitOpWide(.push_env_var, cv.const_idx, cv.is_const, cv.slot);
                    self.block_env_depth += 1;
                    self.bindings.items[cv.b_idx].captured = true;
                }
                const start = self.ops.items.len;
                var end_jump: ?usize = null;
                if (c_style.test_expr) |test_expr| {
                    const condition = try self.emitExpression(test_expr);
                    end_jump = try self.emitJump(.jump_if_false, condition);
                    self.freeRegister(condition);
                }
                try self.emitStatement(body);
                const update_pc = self.ops.items.len;
                for (lctx.continues.items) |cj| try self.patchJump(cj, update_pc);
                var ci = cap_vars.items.len;
                while (ci > 0) {
                    ci -= 1;
                    const cv = cap_vars.items[ci];
                    try self.emitOpWide(.load_global, cv.slot, cv.const_idx, 0);
                    try self.emitOp(.{ .opcode = .pop_env });
                }
                for (cap_vars.items) |cv| {
                    try self.emitOpWide(.push_env_var, cv.const_idx, cv.is_const, cv.slot);
                }
                if (c_style.update) |update| {
                    try self.emitEffectExpression(update);
                }
                const back = try self.emitJump(.jump, 0);
                try self.patchJump(back, start);
                const exit_pop_pc = self.ops.items.len;
                if (end_jump) |jump| try self.patchJump(jump, exit_pop_pc);
                for (lctx.breaks.items) |bj| try self.patchJump(bj, exit_pop_pc);
                var ep = cap_vars.items.len;
                while (ep > 0) {
                    ep -= 1;
                    try self.emitOp(.{ .opcode = .pop_env });
                    self.block_env_depth -= 1;
                    self.bindings.items[cap_vars.items[ep].b_idx].captured = false;
                }
                if (use_init_env and !is_using_init) {
                    var ipop = cap_vars.items.len;
                    while (ipop > 0) {
                        ipop -= 1;
                        try self.emitOp(.{ .opcode = .pop_env });
                        self.block_env_depth -= 1;
                    }
                }
                if (is_using_init) {
                    const u_try_end: u32 = @intCast(self.ops.items.len);
                    try self.emitLoadSmallInt(u_kind_reg, 0.0);
                    const u_normal_to_fin = try self.emitJump(.jump, 0);
                    const u_throw_pc: u32 = @intCast(self.ops.items.len);
                    try self.exception_ranges.append(self.allocator, .{
                        .start_pc = u_try_start,
                        .end_pc = u_try_end,
                        .handler_pc = u_throw_pc,
                        .target_reg = u_err_reg,
                        .kind = .finally_block,
                        .env_depth = std.math.cast(u8, dispose_env_mark_for) orelse return error.UnsupportedSyntax,
                    });
                    try self.emitLoadSmallInt(u_kind_reg, 1.0);
                    const u_fin_pc = self.ops.items.len;
                    try self.patchJump(u_normal_to_fin, u_fin_pc);
                    var u_ctx = self.finally_stack.pop().?;
                    defer u_ctx.deinit(self.allocator);
                    for (u_ctx.jumps.items) |j| try self.patchJump(j, u_fin_pc);
                    try self.emitPopEnvIfNotThrow(dispose_env_mark_for, u_kind_reg);
                    if (is_await_using_init) {
                        try self.emitAsyncDisposeScope(u_err_reg, u_kind_reg);
                    } else {
                        try self.emitOp(.{ .opcode = .dispose_scope, .a = u_err_reg, .b = u_kind_reg });
                    }
                    while (self.block_env_depth > outer_env_mark_for) {
                        try self.emitOp(.{ .opcode = .pop_env });
                        self.block_env_depth -= 1;
                    }
                    const u_cmp = try self.allocRegister();
                    const u_code = try self.allocRegister();
                    try self.emitLoadSmallInt(u_code, 0.0);
                    try self.emitOp(.{ .opcode = .eq, .a = u_cmp, .b = u_kind_reg, .c = u_code });
                    const u_normal_exit = try self.emitJump(.jump_if_true, u_cmp);
                    try self.emitLoadSmallInt(u_code, 1.0);
                    try self.emitOp(.{ .opcode = .eq, .a = u_cmp, .b = u_kind_reg, .c = u_code });
                    const u_not_throw = try self.emitJump(.jump_if_false, u_cmp);
                    try self.emitOp(.{ .opcode = .throw_value, .a = u_err_reg });
                    try self.patchJump(u_not_throw, self.ops.items.len);
                    if (u_ctx.has_return) {
                        try self.emitLoadSmallInt(u_code, 2.0);
                        try self.emitOp(.{ .opcode = .eq, .a = u_cmp, .b = u_kind_reg, .c = u_code });
                        const u_not_ret = try self.emitJump(.jump_if_false, u_cmp);
                        if (self.finally_stack.items.len > 0) {
                            const outer = &self.finally_stack.items[self.finally_stack.items.len - 1];
                            if (u_err_reg != outer.val_reg) {
                                try self.emitOp(.{ .opcode = .move, .a = outer.val_reg, .b = u_err_reg });
                            }
                            try self.emitLoadSmallInt(outer.kind_reg, 2.0);
                            outer.has_return = true;
                            const j = try self.emitJump(.jump, 0);
                            try outer.jumps.append(self.allocator, j);
                        } else {
                            try self.emitOp(.{ .opcode = .return_value, .a = u_err_reg });
                        }
                        try self.patchJump(u_not_ret, self.ops.items.len);
                    }
                    try self.emitFinallyPendingTargets(&u_ctx, u_kind_reg, u_cmp, u_code);
                    self.freeRegister(u_code);
                    self.freeRegister(u_cmp);
                    try self.patchJump(u_normal_exit, self.ops.items.len);
                    self.freeRegister(u_err_reg);
                    self.freeRegister(u_kind_reg);
                }
            },
            .for_of => |item| try self.emitForOf(item, body),
            .for_in => |item| try self.emitForIn(item, body),
        }
    }

    fn emitForBindingValue(self: *BytecodeEmitter, binding: zstatements.ForBinding, val_reg: u8) anyerror!void {
        switch (binding) {
            .existing => |ident| {
                try self.emitStore(ident.name, val_reg);
            },
            .existing_pattern => |pat_node| {
                try self.emitAssignTarget(pat_node, val_reg);
            },
            .declared => |decl| {
                try self.emitBindPattern(decl.pattern, val_reg, decl.kind);
            },
        }
    }

    fn emitForIn(self: *BytecodeEmitter, item: anytype, body: *const zstatements.Statement) anyerror!void {
        const has_lex = (item.binding == .declared and item.binding.declared.kind != .@"var");
        const mark = self.bindings.items.len;
        if (has_lex) self.scope_depth += 1;
        defer if (has_lex) {
            self.bindings.items.len = mark;
            self.scope_depth -= 1;
        };
        if (has_lex) {
            const d = item.binding.declared;
            const lkind: codeblock.LocalKind = if (d.kind == .@"const" or d.kind == .using or d.kind == .await_using) .@"const" else .let;
            try self.prebindPatternLexical(d.pattern, lkind);
        }

        var tdz_pushed: usize = 0;
        if (has_lex and exprContainsFunction(item.object)) {
            const undef_r = try self.emitSimple(.load_undefined);
            for (self.bindings.items[mark..]) |b| {
                if (b.captured) {
                    const is_const: u8 = if (b.kind == .@"const") 1 else 0;
                    const constant = try self.addConstantWide(.{ .property_key = b.name });
                    try self.emitOpWide(.push_env_var, constant, 2 | is_const, undef_r);
                    self.block_env_depth += 1;
                    tdz_pushed += 1;
                }
            }
            self.freeRegister(undef_r);
        }
        const obj_reg = try self.emitExpression(item.object);
        const keys_reg = try self.allocRegister();
        try self.emitOp(.{ .opcode = .for_in_keys, .a = keys_reg, .b = obj_reg });
        if (self.script_completion_reg) |cr| try self.emitOp(.{ .opcode = .load_undefined, .a = cr });
        while (tdz_pushed > 0) : (tdz_pushed -= 1) {
            try self.emitOp(.{ .opcode = .pop_env });
            self.block_env_depth -= 1;
        }

        const len_reg = try self.allocRegister();
        try self.emitGetPropKey(len_reg, keys_reg, "length");

        const idx_reg = try self.allocRegister();
        try self.emitLoadSmallInt(idx_reg, 0.0);

        var lctx = LoopCtx{
            .try_depth = self.try_depth,
            .finally_depth = self.finally_stack.items.len,
            .label = self.consumePendingLabel(),
            .extra_labels = self.pending_extra_labels,
            .extra_labels_len = blk_lbl: {
                const n = self.pending_extra_labels_len;
                self.pending_extra_labels_len = 0;
                break :blk_lbl n;
            },
            .is_loop = true,
            .prev = self.current_loop,
        };
        const prev_loop = self.current_loop;
        self.current_loop = &lctx;
        defer {
            self.current_loop = prev_loop;
            lctx.breaks.deinit(self.allocator);
            lctx.continues.deinit(self.allocator);
        }

        const loop_start = self.ops.items.len;
        const cmp_reg = try self.allocRegister();
        try self.emitOp(.{ .opcode = .lt_num, .a = cmp_reg, .b = idx_reg, .c = len_reg });
        const end_jump = try self.emitJump(.jump_if_false, cmp_reg);
        self.freeRegister(cmp_reg);

        const iter_env_mark = self.block_env_depth;
        const key_reg = try self.allocRegister();
        try self.emitOp(.{ .opcode = .get_elem, .a = key_reg, .b = keys_reg, .c = idx_reg });
        const t_reg = try self.allocRegister();
        try self.emitOp(.{ .opcode = .typeof, .a = t_reg, .b = obj_reg });
        const obj_str = try self.emitConstant(.{ .string = "object" });
        const is_obj_reg = try self.allocRegister();
        try self.emitOp(.{ .opcode = .eq, .a = is_obj_reg, .b = t_reg, .c = obj_str });
        self.freeRegister(obj_str);
        self.freeRegister(t_reg);
        const skip_check = try self.emitJump(.jump_if_false, is_obj_reg);
        const has_reg = try self.allocRegister();
        try self.emitOp(.{ .opcode = .in_op, .a = has_reg, .b = key_reg, .c = obj_reg });
        const skip_deleted = try self.emitJump(.jump_if_false, has_reg);
        self.freeRegister(has_reg);
        self.freeRegister(is_obj_reg);
        try self.patchJump(skip_check, self.ops.items.len);
        try self.emitForBindingValue(item.binding, key_reg);
        self.freeRegister(key_reg);

        try self.emitStatement(body);

        const cont_pc = self.ops.items.len;
        for (lctx.continues.items) |cj| try self.patchJump(cj, cont_pc);
        while (self.block_env_depth > iter_env_mark) {
            try self.emitOp(.{ .opcode = .pop_env });
            self.block_env_depth -= 1;
        }
        try self.patchJump(skip_deleted, self.ops.items.len);
        const one_reg = try self.allocRegister();
        try self.emitLoadSmallInt(one_reg, 1.0);
        try self.emitOp(.{ .opcode = .add_num, .a = idx_reg, .b = idx_reg, .c = one_reg });
        self.freeRegister(one_reg);
        const back_jump = try self.emitJump(.jump, 0);
        try self.patchJump(back_jump, loop_start);

        const after = self.ops.items.len;
        try self.patchJump(end_jump, after);
        for (lctx.breaks.items) |bj| try self.patchJump(bj, after);

        self.freeRegister(idx_reg);
        self.freeRegister(len_reg);
        self.freeRegister(keys_reg);
        self.freeRegister(obj_reg);
    }

    fn emitForOf(self: *BytecodeEmitter, item: anytype, body: *const zstatements.Statement) anyerror!void {
        if (item.is_await) {
            if (!self.scope.flags.is_async) return error.UnsupportedSyntax;
            return self.emitForAwaitOf(item, body);
        }

        const has_lex = (item.binding == .declared and item.binding.declared.kind != .@"var");
        const mark = self.bindings.items.len;
        if (has_lex) self.scope_depth += 1;
        defer if (has_lex) {
            self.bindings.items.len = mark;
            self.scope_depth -= 1;
        };
        if (has_lex) {
            const d = item.binding.declared;
            const lkind: codeblock.LocalKind = if (d.kind == .@"const" or d.kind == .using or d.kind == .await_using) .@"const" else .let;
            try self.prebindPatternLexical(d.pattern, lkind);
        }

        var tdz_pushed: usize = 0;
        if (has_lex and exprContainsFunction(item.iterable)) {
            const undef_r = try self.emitSimple(.load_undefined);
            for (self.bindings.items[mark..]) |b| {
                if (b.captured) {
                    const is_const: u8 = if (b.kind == .@"const") 1 else 0;
                    const constant = try self.addConstantWide(.{ .property_key = b.name });
                    try self.emitOpWide(.push_env_var, constant, 2 | is_const, undef_r);
                    self.block_env_depth += 1;
                    tdz_pushed += 1;
                }
            }
            self.freeRegister(undef_r);
        }
        const iterable_reg = try self.emitExpression(item.iterable);
        const iter_reg = try self.allocRegister();
        try self.emitOp(.{ .opcode = .iter_init, .a = iter_reg, .b = iterable_reg });
        self.freeRegister(iterable_reg);
        if (self.script_completion_reg) |cr| try self.emitOp(.{ .opcode = .load_undefined, .a = cr });
        while (tdz_pushed > 0) : (tdz_pushed -= 1) {
            try self.emitOp(.{ .opcode = .pop_env });
            self.block_env_depth -= 1;
        }

        const done_reg = try self.allocRegister();
        try self.emitOp(.{ .opcode = .load_false, .a = done_reg });

        // Wrap loop in FinallyCtx + ExceptionRange so break/return/throw call IteratorClose!
        const kind_reg = try self.allocRegister();
        const err_val_reg = try self.allocRegister();
        const ctx_idx = self.finally_stack.items.len;
        try self.finally_stack.append(self.allocator, .{
            .kind_reg = kind_reg,
            .val_reg = err_val_reg,
        });
        errdefer {
            if (self.finally_stack.items.len > ctx_idx) {
                var fc = self.finally_stack.pop().?;
                fc.deinit(self.allocator);
            }
        }

        var lctx = LoopCtx{
            .try_depth = self.try_depth,
            .finally_depth = self.finally_stack.items.len,
            .label = self.consumePendingLabel(),
            .extra_labels = self.pending_extra_labels,
            .extra_labels_len = blk_lbl: {
                const n = self.pending_extra_labels_len;
                self.pending_extra_labels_len = 0;
                break :blk_lbl n;
            },
            .is_loop = true,
            .prev = self.current_loop,
        };
        const prev_loop = self.current_loop;
        self.current_loop = &lctx;
        defer {
            self.current_loop = prev_loop;
            lctx.breaks.deinit(self.allocator);
            lctx.continues.deinit(self.allocator);
        }

        const try_start: u32 = @intCast(self.ops.items.len);
        const loop_start = self.ops.items.len;
        const val_reg = try self.allocRegister();
        // Mark done before iter_next so a throw inside next() skips IteratorClose (ECMA-262 7.4.5).
        try self.emitOp(.{ .opcode = .load_true, .a = done_reg });
        try self.emitOp(.{ .opcode = .iter_next, .a = val_reg, .b = done_reg, .c = iter_reg });
        const done_jump = try self.emitJump(.jump_if_true, done_reg);

        const iter_env_mark = self.block_env_depth;
        const is_using_hdr = item.binding == .declared and (item.binding.declared.kind == .using or item.binding.declared.kind == .await_using);
        const is_await_using_hdr = is_using_hdr and item.binding.declared.kind == .await_using;
        if (is_using_hdr) {
            if (is_await_using_hdr and !self.scope.flags.is_async) return error.UnsupportedSyntax;
            const u_kind_reg = try self.allocRegister();
            const u_err_reg = try self.allocRegister();
            const u_ctx_idx = self.finally_stack.items.len;
            try self.finally_stack.append(self.allocator, .{
                .kind_reg = u_kind_reg,
                .val_reg = u_err_reg,
            });
            errdefer {
                if (self.finally_stack.items.len > u_ctx_idx) {
                    var fc = self.finally_stack.pop().?;
                    fc.deinit(self.allocator);
                }
            }
            const u_try_start: u32 = @intCast(self.ops.items.len);
            try self.emitOp(.{ .opcode = .add_disposable, .a = val_reg, .b = @intFromBool(is_await_using_hdr) });
            try self.emitForBindingValue(item.binding, val_reg);
            self.freeRegister(val_reg);
            try self.emitStatement(body);

            const cont_pc = self.ops.items.len;
            for (lctx.continues.items) |cj| try self.patchJump(cj, cont_pc);
            const u_try_end: u32 = @intCast(self.ops.items.len);
            try self.emitLoadSmallInt(u_kind_reg, 0.0);
            const u_normal_to_fin = try self.emitJump(.jump, 0);

            const u_throw_pc: u32 = @intCast(self.ops.items.len);
            try self.exception_ranges.append(self.allocator, .{
                .start_pc = u_try_start,
                .end_pc = u_try_end,
                .handler_pc = u_throw_pc,
                .target_reg = u_err_reg,
                .kind = .finally_block,
                .env_depth = std.math.cast(u8, iter_env_mark) orelse return error.UnsupportedSyntax,
            });
            try self.emitLoadSmallInt(u_kind_reg, 1.0);

            const u_fin_pc = self.ops.items.len;
            try self.patchJump(u_normal_to_fin, u_fin_pc);
            var u_ctx = self.finally_stack.pop().?;
            defer u_ctx.deinit(self.allocator);
            for (u_ctx.jumps.items) |j| try self.patchJump(j, u_fin_pc);
            try self.emitPopEnvIfNotThrow(iter_env_mark, u_kind_reg);
            if (is_await_using_hdr) {
                try self.emitAsyncDisposeScope(u_err_reg, u_kind_reg);
            } else {
                try self.emitOp(.{ .opcode = .dispose_scope, .a = u_err_reg, .b = u_kind_reg });
            }
            const u_cmp = try self.allocRegister();
            const u_code = try self.allocRegister();
            try self.emitLoadSmallInt(u_code, 0.0);
            try self.emitOp(.{ .opcode = .eq, .a = u_cmp, .b = u_kind_reg, .c = u_code });
            const u_normal_exit = try self.emitJump(.jump_if_true, u_cmp);
            try self.emitLoadSmallInt(u_code, 1.0);
            try self.emitOp(.{ .opcode = .eq, .a = u_cmp, .b = u_kind_reg, .c = u_code });
            const u_not_throw = try self.emitJump(.jump_if_false, u_cmp);
            try self.emitOp(.{ .opcode = .throw_value, .a = u_err_reg });
            try self.patchJump(u_not_throw, self.ops.items.len);
            if (u_ctx.has_return) {
                try self.emitLoadSmallInt(u_code, 2.0);
                try self.emitOp(.{ .opcode = .eq, .a = u_cmp, .b = u_kind_reg, .c = u_code });
                const u_not_ret = try self.emitJump(.jump_if_false, u_cmp);
                const outer = &self.finally_stack.items[self.finally_stack.items.len - 1];
                if (u_err_reg != outer.val_reg) {
                    try self.emitOp(.{ .opcode = .move, .a = outer.val_reg, .b = u_err_reg });
                }
                try self.emitLoadSmallInt(outer.kind_reg, 2.0);
                outer.has_return = true;
                const j = try self.emitJump(.jump, 0);
                try outer.jumps.append(self.allocator, j);
                try self.patchJump(u_not_ret, self.ops.items.len);
            }
            try self.emitFinallyPendingTargets(&u_ctx, u_kind_reg, u_cmp, u_code);
            self.freeRegister(u_code);
            self.freeRegister(u_cmp);
            try self.patchJump(u_normal_exit, self.ops.items.len);
            self.freeRegister(u_err_reg);
            self.freeRegister(u_kind_reg);
        } else {
            try self.emitForBindingValue(item.binding, val_reg);
            self.freeRegister(val_reg);

            try self.emitStatement(body);

            const cont_pc = self.ops.items.len;
            for (lctx.continues.items) |cj| try self.patchJump(cj, cont_pc);
            while (self.block_env_depth > iter_env_mark) {
                try self.emitOp(.{ .opcode = .pop_env });
                self.block_env_depth -= 1;
            }
        }
        const back_jump = try self.emitJump(.jump, 0);
        try self.patchJump(back_jump, loop_start);

        const normal_done_pc = self.ops.items.len;
        try self.patchJump(done_jump, normal_done_pc);
        for (lctx.breaks.items) |bj| try self.patchJump(bj, normal_done_pc);
        const try_end: u32 = @intCast(self.ops.items.len);

        // Normal exit: kind = 0
        try self.emitLoadSmallInt(kind_reg, 0.0);
        const normal_to_fin = try self.emitJump(.jump, 0);

        // Abrupt throw handler: kind = 1
        const throw_handler_pc: u32 = @intCast(self.ops.items.len);
        try self.exception_ranges.append(self.allocator, .{
            .start_pc = try_start,
            .end_pc = try_end,
            .handler_pc = throw_handler_pc,
            .target_reg = err_val_reg,
            .kind = .finally_block,
            .env_depth = std.math.cast(u8, self.block_env_depth) orelse return error.UnsupportedSyntax,
        });
        try self.emitLoadSmallInt(kind_reg, 1.0);

        // Finally body: close iterator if not done
        const finally_pc = self.ops.items.len;
        try self.patchJump(normal_to_fin, finally_pc);
        var ctx = self.finally_stack.pop().?;
        defer ctx.deinit(self.allocator);
        for (ctx.jumps.items) |j| try self.patchJump(j, finally_pc);

        const skip_close = try self.emitJump(.jump_if_true, done_reg);
        try self.emitOp(.{ .opcode = .iter_close, .a = iter_reg, .b = 2, .c = kind_reg });
        try self.patchJump(skip_close, self.ops.items.len);

        // Epilogue: dispatch on completion kind
        const cmp_reg = try self.allocRegister();
        const code_reg = try self.allocRegister();

        // kind == 0 -> normal exit
        try self.emitLoadSmallInt(code_reg, 0.0);
        try self.emitOp(.{ .opcode = .eq, .a = cmp_reg, .b = kind_reg, .c = code_reg });
        const normal_exit = try self.emitJump(.jump_if_true, cmp_reg);

        // kind == 1 -> rethrow err_val_reg
        try self.emitLoadSmallInt(code_reg, 1.0);
        try self.emitOp(.{ .opcode = .eq, .a = cmp_reg, .b = kind_reg, .c = code_reg });
        const not_throw = try self.emitJump(.jump_if_false, cmp_reg);
        try self.emitOp(.{ .opcode = .throw_value, .a = err_val_reg });
        try self.patchJump(not_throw, self.ops.items.len);

        // kind == 2 -> return err_val_reg
        if (ctx.has_return) {
            try self.emitLoadSmallInt(code_reg, 2.0);
            try self.emitOp(.{ .opcode = .eq, .a = cmp_reg, .b = kind_reg, .c = code_reg });
            const not_ret = try self.emitJump(.jump_if_false, cmp_reg);
            if (self.finally_stack.items.len > 0) {
                const outer = &self.finally_stack.items[self.finally_stack.items.len - 1];
                if (err_val_reg != outer.val_reg) {
                    try self.emitOp(.{ .opcode = .move, .a = outer.val_reg, .b = err_val_reg });
                }
                try self.emitLoadSmallInt(outer.kind_reg, 2.0);
                outer.has_return = true;
                const j = try self.emitJump(.jump, 0);
                try outer.jumps.append(self.allocator, j);
            } else {
                try self.emitOp(.{ .opcode = .return_value, .a = err_val_reg });
            }
            try self.patchJump(not_ret, self.ops.items.len);
        }

        // kind == 3 -> break (already exited this loop!)
        if (ctx.has_break) {
            try self.emitLoadSmallInt(code_reg, 3.0);
            try self.emitOp(.{ .opcode = .eq, .a = cmp_reg, .b = kind_reg, .c = code_reg });
            const not_brk = try self.emitJump(.jump_if_false, cmp_reg);
            const brk_done = try self.emitJump(.jump, 0);
            try self.patchJump(not_brk, self.ops.items.len);
            try self.patchJump(brk_done, self.ops.items.len);
        }

        try self.emitFinallyPendingTargets(&ctx, kind_reg, cmp_reg, code_reg);
        self.freeRegister(code_reg);
        self.freeRegister(cmp_reg);
        try self.patchJump(normal_exit, self.ops.items.len);
        self.freeRegister(err_val_reg);
        self.freeRegister(kind_reg);
        self.freeRegister(done_reg);
        self.freeRegister(iter_reg);
    }

    fn emitForAwaitOf(self: *BytecodeEmitter, item: anytype, body: *const zstatements.Statement) anyerror!void {
        const has_lex = (item.binding == .declared and item.binding.declared.kind != .@"var");
        const mark = self.bindings.items.len;
        if (has_lex) self.scope_depth += 1;
        defer if (has_lex) {
            self.bindings.items.len = mark;
            self.scope_depth -= 1;
        };
        if (has_lex) {
            const d = item.binding.declared;
            const lkind: codeblock.LocalKind = if (d.kind == .@"const" or d.kind == .using or d.kind == .await_using) .@"const" else .let;
            try self.prebindPatternLexical(d.pattern, lkind);
        }
        const iterable_reg = try self.emitExpression(item.iterable);
        const iter_reg = try self.allocRegister();
        try self.emitOp(.{ .opcode = .iter_init, .a = iter_reg, .b = iterable_reg, .c = 1 });
        self.freeRegister(iterable_reg);

        // Fetch `iter.next` once before the loop.
        const next_fn_reg = try self.allocRegister();
        try self.emitGetPropKey(next_fn_reg, iter_reg, "next");

        const done_reg = try self.allocRegister();
        try self.emitOp(.{ .opcode = .load_false, .a = done_reg });

        const kind_reg = try self.allocRegister();
        const err_val_reg = try self.allocRegister();
        const ctx_idx = self.finally_stack.items.len;
        try self.finally_stack.append(self.allocator, .{
            .kind_reg = kind_reg,
            .val_reg = err_val_reg,
        });
        errdefer {
            if (self.finally_stack.items.len > ctx_idx) {
                var fc = self.finally_stack.pop().?;
                fc.deinit(self.allocator);
            }
        }

        var lctx = LoopCtx{
            .try_depth = self.try_depth,
            .finally_depth = self.finally_stack.items.len,
            .label = self.consumePendingLabel(),
            .extra_labels = self.pending_extra_labels,
            .extra_labels_len = blk_lbl: {
                const n = self.pending_extra_labels_len;
                self.pending_extra_labels_len = 0;
                break :blk_lbl n;
            },
            .is_loop = true,
            .prev = self.current_loop,
        };
        const prev_loop = self.current_loop;
        self.current_loop = &lctx;
        defer {
            self.current_loop = prev_loop;
            lctx.breaks.deinit(self.allocator);
            lctx.continues.deinit(self.allocator);
        }

        const try_start: u32 = @intCast(self.ops.items.len);
        const loop_start = self.ops.items.len;
        const step_res = try self.allocRegister();
        // Mark done before `next()` so a throw inside `next()` skips AsyncIteratorClose.
        try self.emitOp(.{ .opcode = .load_true, .a = done_reg });
        try self.emitYieldStarCall0(next_fn_reg, iter_reg, step_res);
        try self.emitOp(.{ .opcode = .await_value, .a = step_res, .b = step_res });
        try self.emitIsObjectCheck(step_res);
        const step_done = try self.allocRegister();
        try self.emitGetPropKey(step_done, step_res, "done");
        const done_jump = try self.emitJump(.jump_if_true, step_done);
        self.freeRegister(step_done);
        const val_reg = try self.allocRegister();
        try self.emitGetPropKey(val_reg, step_res, "value");
        try self.emitOp(.{ .opcode = .load_undefined, .a = step_res });
        self.freeRegister(step_res);
        // Only enable AsyncIteratorClose once `next()`, `await`, `done`, and `value` succeeded.
        try self.emitOp(.{ .opcode = .load_false, .a = done_reg });

        const iter_env_mark = self.block_env_depth;
        const is_using_hdr = item.binding == .declared and (item.binding.declared.kind == .using or item.binding.declared.kind == .await_using);
        const is_await_using_hdr = is_using_hdr and item.binding.declared.kind == .await_using;
        if (is_using_hdr) {
            if (is_await_using_hdr and !self.scope.flags.is_async) return error.UnsupportedSyntax;
            const u_kind_reg = try self.allocRegister();
            const u_err_reg = try self.allocRegister();
            const u_ctx_idx = self.finally_stack.items.len;
            try self.finally_stack.append(self.allocator, .{
                .kind_reg = u_kind_reg,
                .val_reg = u_err_reg,
            });
            errdefer {
                if (self.finally_stack.items.len > u_ctx_idx) {
                    var fc = self.finally_stack.pop().?;
                    fc.deinit(self.allocator);
                }
            }
            const u_try_start: u32 = @intCast(self.ops.items.len);
            try self.emitOp(.{ .opcode = .add_disposable, .a = val_reg, .b = @intFromBool(is_await_using_hdr) });
            try self.emitForBindingValue(item.binding, val_reg);
            self.freeRegister(val_reg);
            try self.emitStatement(body);

            const cont_pc = self.ops.items.len;
            for (lctx.continues.items) |cj| try self.patchJump(cj, cont_pc);
            const u_try_end: u32 = @intCast(self.ops.items.len);
            try self.emitLoadSmallInt(u_kind_reg, 0.0);
            const u_normal_to_fin = try self.emitJump(.jump, 0);

            const u_throw_pc: u32 = @intCast(self.ops.items.len);
            try self.exception_ranges.append(self.allocator, .{
                .start_pc = u_try_start,
                .end_pc = u_try_end,
                .handler_pc = u_throw_pc,
                .target_reg = u_err_reg,
                .kind = .finally_block,
                .env_depth = std.math.cast(u8, iter_env_mark) orelse return error.UnsupportedSyntax,
            });
            try self.emitLoadSmallInt(u_kind_reg, 1.0);

            const u_fin_pc = self.ops.items.len;
            try self.patchJump(u_normal_to_fin, u_fin_pc);
            var u_ctx = self.finally_stack.pop().?;
            defer u_ctx.deinit(self.allocator);
            for (u_ctx.jumps.items) |j| try self.patchJump(j, u_fin_pc);
            try self.emitPopEnvIfNotThrow(iter_env_mark, u_kind_reg);
            if (is_await_using_hdr) {
                try self.emitAsyncDisposeScope(u_err_reg, u_kind_reg);
            } else {
                try self.emitOp(.{ .opcode = .dispose_scope, .a = u_err_reg, .b = u_kind_reg });
            }
            const u_cmp = try self.allocRegister();
            const u_code = try self.allocRegister();
            try self.emitLoadSmallInt(u_code, 0.0);
            try self.emitOp(.{ .opcode = .eq, .a = u_cmp, .b = u_kind_reg, .c = u_code });
            const u_normal_exit = try self.emitJump(.jump_if_true, u_cmp);
            try self.emitLoadSmallInt(u_code, 1.0);
            try self.emitOp(.{ .opcode = .eq, .a = u_cmp, .b = u_kind_reg, .c = u_code });
            const u_not_throw = try self.emitJump(.jump_if_false, u_cmp);
            try self.emitOp(.{ .opcode = .throw_value, .a = u_err_reg });
            try self.patchJump(u_not_throw, self.ops.items.len);
            if (u_ctx.has_return) {
                try self.emitLoadSmallInt(u_code, 2.0);
                try self.emitOp(.{ .opcode = .eq, .a = u_cmp, .b = u_kind_reg, .c = u_code });
                const u_not_ret = try self.emitJump(.jump_if_false, u_cmp);
                const outer = &self.finally_stack.items[self.finally_stack.items.len - 1];
                if (u_err_reg != outer.val_reg) {
                    try self.emitOp(.{ .opcode = .move, .a = outer.val_reg, .b = u_err_reg });
                }
                try self.emitLoadSmallInt(outer.kind_reg, 2.0);
                outer.has_return = true;
                const j = try self.emitJump(.jump, 0);
                try outer.jumps.append(self.allocator, j);
                try self.patchJump(u_not_ret, self.ops.items.len);
            }
            try self.emitFinallyPendingTargets(&u_ctx, u_kind_reg, u_cmp, u_code);
            self.freeRegister(u_code);
            self.freeRegister(u_cmp);
            try self.patchJump(u_normal_exit, self.ops.items.len);
            self.freeRegister(u_err_reg);
            self.freeRegister(u_kind_reg);
        } else {
            try self.emitForBindingValue(item.binding, val_reg);
            self.freeRegister(val_reg);

            try self.emitStatement(body);

            const cont_pc = self.ops.items.len;
            for (lctx.continues.items) |cj| try self.patchJump(cj, cont_pc);
            while (self.block_env_depth > iter_env_mark) {
                try self.emitOp(.{ .opcode = .pop_env });
                self.block_env_depth -= 1;
            }
        }
        const back_jump = try self.emitJump(.jump, 0);
        try self.patchJump(back_jump, loop_start);

        const normal_done_pc = self.ops.items.len;
        try self.patchJump(done_jump, normal_done_pc);
        for (lctx.breaks.items) |bj| try self.patchJump(bj, normal_done_pc);
        const try_end: u32 = @intCast(self.ops.items.len);

        try self.emitLoadSmallInt(kind_reg, 0.0);
        const normal_to_fin = try self.emitJump(.jump, 0);

        const throw_handler_pc: u32 = @intCast(self.ops.items.len);
        try self.exception_ranges.append(self.allocator, .{
            .start_pc = try_start,
            .end_pc = try_end,
            .handler_pc = throw_handler_pc,
            .target_reg = err_val_reg,
            .kind = .finally_block,
            .env_depth = std.math.cast(u8, self.block_env_depth) orelse return error.UnsupportedSyntax,
        });
        try self.emitLoadSmallInt(kind_reg, 1.0);

        // Finally body: AsyncIteratorClose if not done
        const finally_pc = self.ops.items.len;
        try self.patchJump(normal_to_fin, finally_pc);
        var ctx = self.finally_stack.pop().?;
        defer ctx.deinit(self.allocator);
        for (ctx.jumps.items) |j| try self.patchJump(j, finally_pc);

        const cmp_reg = try self.allocRegister();
        const code_reg = try self.allocRegister();
        const skip_close = try self.emitJump(.jump_if_true, done_reg);

        // Check if kind == 1 (abrupt throw) vs non-throw.
        try self.emitLoadSmallInt(code_reg, 1.0);
        try self.emitOp(.{ .opcode = .eq, .a = cmp_reg, .b = kind_reg, .c = code_reg });
        const not_abrupt_close = try self.emitJump(.jump_if_false, cmp_reg);

        // Abrupt throw close: ignore return() rejection so original err_val_reg wins.
        const close_res = try self.allocRegister();
        try self.emitOp(.{ .opcode = .iter_close, .a = iter_reg, .b = 4, .c = close_res });
        const undef_a = try self.emitSimple(.load_undefined);
        try self.emitOp(.{ .opcode = .eq, .a = cmp_reg, .b = close_res, .c = undef_a });
        self.freeRegister(undef_a);
        const skip_aw_a = try self.emitJump(.jump_if_true, cmp_reg);
        const aw_start: u32 = @intCast(self.ops.items.len);
        try self.emitOp(.{ .opcode = .await_value, .a = close_res, .b = close_res });
        const aw_end: u32 = @intCast(self.ops.items.len);
        const aw_ok = try self.emitJump(.jump, 0);
        const aw_catch_pc: u32 = @intCast(self.ops.items.len);
        const disc_err = try self.allocRegister();
        try self.exception_ranges.append(self.allocator, .{
            .start_pc = aw_start,
            .end_pc = aw_end,
            .handler_pc = aw_catch_pc,
            .target_reg = disc_err,
            .kind = .catch_block,
            .env_depth = std.math.cast(u8, self.block_env_depth) orelse return error.UnsupportedSyntax,
        });
        try self.emitOp(.{ .opcode = .load_undefined, .a = disc_err });
        self.freeRegister(disc_err);
        try self.patchJump(aw_ok, self.ops.items.len);
        try self.patchJump(skip_aw_a, self.ops.items.len);
        const after_close_a = try self.emitJump(.jump, 0);

        // Non-throw close: await result (if != undefined) and validate object.
        try self.patchJump(not_abrupt_close, self.ops.items.len);
        try self.emitOp(.{ .opcode = .iter_close, .a = iter_reg, .b = 3, .c = close_res });
        const undef_n = try self.emitSimple(.load_undefined);
        try self.emitOp(.{ .opcode = .eq, .a = cmp_reg, .b = close_res, .c = undef_n });
        self.freeRegister(undef_n);
        const skip_aw_n = try self.emitJump(.jump_if_true, cmp_reg);
        try self.emitOp(.{ .opcode = .await_value, .a = close_res, .b = close_res });
        try self.emitIsObjectCheck(close_res);
        try self.patchJump(skip_aw_n, self.ops.items.len);
        try self.emitOp(.{ .opcode = .load_undefined, .a = close_res });
        self.freeRegister(close_res);

        try self.patchJump(after_close_a, self.ops.items.len);
        try self.patchJump(skip_close, self.ops.items.len);

        // Epilogue: dispatch on completion kind
        try self.emitLoadSmallInt(code_reg, 0.0);
        try self.emitOp(.{ .opcode = .eq, .a = cmp_reg, .b = kind_reg, .c = code_reg });
        const normal_exit = try self.emitJump(.jump_if_true, cmp_reg);

        try self.emitLoadSmallInt(code_reg, 1.0);
        try self.emitOp(.{ .opcode = .eq, .a = cmp_reg, .b = kind_reg, .c = code_reg });
        const not_throw = try self.emitJump(.jump_if_false, cmp_reg);
        try self.emitOp(.{ .opcode = .throw_value, .a = err_val_reg });
        try self.patchJump(not_throw, self.ops.items.len);

        if (ctx.has_return) {
            try self.emitLoadSmallInt(code_reg, 2.0);
            try self.emitOp(.{ .opcode = .eq, .a = cmp_reg, .b = kind_reg, .c = code_reg });
            const not_ret = try self.emitJump(.jump_if_false, cmp_reg);
            if (self.finally_stack.items.len > 0) {
                const outer = &self.finally_stack.items[self.finally_stack.items.len - 1];
                if (err_val_reg != outer.val_reg) {
                    try self.emitOp(.{ .opcode = .move, .a = outer.val_reg, .b = err_val_reg });
                }
                try self.emitLoadSmallInt(outer.kind_reg, 2.0);
                outer.has_return = true;
                const j = try self.emitJump(.jump, 0);
                try outer.jumps.append(self.allocator, j);
            } else {
                try self.emitOp(.{ .opcode = .return_value, .a = err_val_reg });
            }
            try self.patchJump(not_ret, self.ops.items.len);
        }

        if (ctx.has_break) {
            try self.emitLoadSmallInt(code_reg, 3.0);
            try self.emitOp(.{ .opcode = .eq, .a = cmp_reg, .b = kind_reg, .c = code_reg });
            const not_brk = try self.emitJump(.jump_if_false, cmp_reg);
            const brk_done = try self.emitJump(.jump, 0);
            try self.patchJump(not_brk, self.ops.items.len);
            try self.patchJump(brk_done, self.ops.items.len);
        }

        try self.emitFinallyPendingTargets(&ctx, kind_reg, cmp_reg, code_reg);
        self.freeRegister(code_reg);
        self.freeRegister(cmp_reg);
        try self.patchJump(normal_exit, self.ops.items.len);
        self.freeRegister(err_val_reg);
        self.freeRegister(kind_reg);
        self.freeRegister(done_reg);
        try self.emitOp(.{ .opcode = .load_undefined, .a = next_fn_reg });
        self.freeRegister(next_fn_reg);
        try self.emitOp(.{ .opcode = .load_undefined, .a = iter_reg });
        self.freeRegister(iter_reg);
    }

    fn emitFunctionDeclaration(self: *BytecodeEmitter, ptr: anytype) anyerror!void {
        const function = zfunctions.asFunctionNode(ptr);
        const name = switch (function.kind) {
            .function_decl => |d| d.name,
            else => return error.UnsupportedSyntax,
        };
        const const_idx = try self.addConstantWide(.{ .function_node = function });
        const fn_reg = try self.allocRegister();
        try self.emitOpWide(.make_closure, fn_reg, const_idx, 0);
        if (self.scope_depth > 0) {
            if (self.resolveBinding(name)) |b| {
                const b_idx = self.findBindingIndexBySlot(b.slot) orelse return error.UnsupportedSyntax;
                self.bindings.items[b_idx].initialized = true;
                self.bindings.items[b_idx].assigned = true;
                if (!b.captured) {
                    const local_slot = try small(b.slot);
                    try self.emitOp(.{ .opcode = .store_local, .a = local_slot, .b = fn_reg });
                } else if (!self.bindings.items[b_idx].prebound_tdz) {
                    const constant = try self.addConstantWide(.{ .property_key = name });
                    try self.emitOpWide(.push_env_var, constant, 0, fn_reg);
                    self.block_env_depth += 1;
                } else {
                    try self.emitStoreGlobalKey(name, fn_reg, 1);
                }
                self.freeRegister(fn_reg);
                return;
            }
        }
        try self.emitStore(name, fn_reg);
        self.freeRegister(fn_reg);
    }

    fn classHasSuspendInHeader(cnode: *const zfunctions.ClassNode, is_async: bool, is_generator: bool) bool {
        if (!is_async and !is_generator) return false;
        for (cnode.decorators) |dec| {
            if ((is_async and exprContainsTopLevelAwait(dec)) or (is_generator and exprContainsTopLevelYield(dec))) return true;
        }
        if (cnode.superclass) |sc| {
            if ((is_async and exprContainsTopLevelAwait(sc)) or (is_generator and exprContainsTopLevelYield(sc))) return true;
        }
        for (cnode.elements) |el| {
            for (el.decorators) |dec| {
                if ((is_async and exprContainsTopLevelAwait(dec)) or (is_generator and exprContainsTopLevelYield(dec))) return true;
            }
            if (el.key == .computed) {
                if ((is_async and exprContainsTopLevelAwait(el.key.computed)) or (is_generator and exprContainsTopLevelYield(el.key.computed))) return true;
            }
        }
        return false;
    }

    fn emitClassHeaderVals(self: *BytecodeEmitter, cnode: *const zfunctions.ClassNode) anyerror!u8 {
        const arr_reg = try self.allocRegister();
        try self.emitOp(.{ .opcode = .new_array, .a = arr_reg, .b = 0 });
        for (cnode.decorators) |dec| {
            const v = try self.emitExpression(dec);
            try self.emitOp(.{ .opcode = .array_push, .a = arr_reg, .b = v });
            self.freeRegister(v);
        }
        if (cnode.superclass) |sc| {
            const v = try self.emitExpression(sc);
            try self.emitOp(.{ .opcode = .array_push, .a = arr_reg, .b = v });
            self.freeRegister(v);
        }
        for (cnode.elements) |el| {
            for (el.decorators) |dec| {
                const v = try self.emitExpression(dec);
                try self.emitOp(.{ .opcode = .array_push, .a = arr_reg, .b = v });
                self.freeRegister(v);
            }
            if (el.key == .computed) {
                const v = try self.emitExpression(el.key.computed);
                try self.emitOp(.{ .opcode = .array_push, .a = arr_reg, .b = v });
                self.freeRegister(v);
            }
        }
        return arr_reg;
    }

    fn emitClassDeclaration(self: *BytecodeEmitter, ptr: anytype) anyerror!void {
        const cnode = zfunctions.asClassNode(ptr);
        const const_idx = try self.addConstantWide(.{ .function_node = @ptrCast(cnode) });
        const cls_reg = if (classHasSuspendInHeader(cnode, self.scope.flags.is_async, self.scope.flags.is_generator)) blk: {
            const vals_reg = try self.emitClassHeaderVals(cnode);
            try self.emitOpWide(.define_class, vals_reg, const_idx, 255);
            break :blk vals_reg;
        } else blk: {
            const r = try self.allocRegister();
            try self.emitOpWide(.define_class, r, const_idx, 0);
            break :blk r;
        };
        if (cnode.name) |name| {
            if (self.is_module and self.scope_depth == 0) {
                try self.emitStoreGlobalKey(name, cls_reg, 1);
            } else if (self.resolveBinding(name)) |b| {
                const b_idx = self.findBindingIndexBySlot(b.slot) orelse return error.UnsupportedSyntax;
                if (!b.captured) {
                    const local_slot = try small(b.slot);
                    try self.emitOp(.{ .opcode = .store_local, .a = local_slot, .b = cls_reg });
                    self.bindings.items[b_idx].initialized = true;
                    self.bindings.items[b_idx].assigned = true;
                } else if (self.scope_depth > 0 and !self.bindings.items[b_idx].prebound_tdz) {
                    self.bindings.items[b_idx].initialized = true;
                    self.bindings.items[b_idx].assigned = true;
                    const constant = try self.addConstantWide(.{ .property_key = name });
                    try self.emitOpWide(.push_env_var, constant, 0, cls_reg);
                    self.block_env_depth += 1;
                } else {
                    self.bindings.items[b_idx].initialized = true;
                    self.bindings.items[b_idx].assigned = true;
                    try self.emitStoreGlobalKey(name, cls_reg, 1);
                }
            } else {
                try self.emitStore(name, cls_reg);
            }
        }
        self.freeRegister(cls_reg);
    }

    fn emitClassLikeNamed(self: *BytecodeEmitter, ptr: anytype, inferred_name: ?[]const u8) anyerror!u8 {
        const cnode = zfunctions.asClassNode(ptr);
        const const_idx = try self.addConstantWide(.{ .function_node = @ptrCast(cnode) });
        if (classHasSuspendInHeader(cnode, self.scope.flags.is_async, self.scope.flags.is_generator)) {
            const vals_reg = try self.emitClassHeaderVals(cnode);
            try self.emitOpWide(.define_class, vals_reg, const_idx, 255);
            return vals_reg;
        }
        const cls_reg = try self.allocRegister();
        var name_enc: u16 = 0;
        if (inferred_name) |n| {
            if (cnode.name == null and n.len > 0) {
                const name_const = try self.addConstantWide(.{ .property_key = n });
                if (name_const < 254) name_enc = name_const + 1;
            }
        }
        try self.emitOpWide(.define_class, cls_reg, const_idx, name_enc);
        return cls_reg;
    }

    fn emitClassLike(self: *BytecodeEmitter, ptr: anytype) anyerror!u8 {
        return self.emitClassLikeNamed(ptr, null);
    }

    fn emitFunctionLikeNamed(self: *BytecodeEmitter, ptr: anytype, inferred_name: ?[]const u8) anyerror!u8 {
        const function = zfunctions.asFunctionNode(ptr);
        const const_idx = try self.addConstantWide(.{ .function_node = function });
        const fn_reg = try self.allocRegister();
        var name_enc: u16 = 0;
        if (inferred_name) |n| {
            const is_anon = switch (function.kind) {
                .function_expr => |e| e.name == null,
                .arrow => true,
                else => false,
            };
            if (is_anon and n.len > 0) {
                const name_const = try self.addConstantWide(.{ .property_key = n });
                if (name_const < std.math.maxInt(u16)) name_enc = name_const + 1;
            }
        }
        try self.emitOpWide(.make_closure, fn_reg, const_idx, name_enc);
        return fn_reg;
    }

    fn emitNamedExpression(self: *BytecodeEmitter, expression: *const zparser.Node, name: []const u8) anyerror!u8 {
        const cur = unwrapParen(expression);
        if (cur.data == .function_like) {
            return self.emitFunctionLikeNamed(cur.data.function_like, name);
        }
        if (cur.data == .class_like) {
            return self.emitClassLikeNamed(cur.data.class_like, name);
        }
        return self.emitExpression(cur);
    }

    fn emitFunctionLike(self: *BytecodeEmitter, ptr: anytype) anyerror!u8 {
        return self.emitFunctionLikeNamed(ptr, null);
    }

    fn emitLoadSmallInt(self: *BytecodeEmitter, reg: u8, value: f64) !void {
        const idx = try self.addConstantWide(.{ .number = value });
        return self.emitOpWide(.load_const, reg, idx, 0);
    }

    fn emitIfScriptCompletion(self: *BytecodeEmitter, item: anytype) anyerror!u8 {
        const result_reg = try self.allocRegister();
        try self.emitOp(.{ .opcode = .load_undefined, .a = result_reg });
        const cond = try self.emitExpression(item.test_expr);
        const false_jump = try self.emitJump(.jump_if_false, cond);
        self.freeRegister(cond);
        try self.emitCompletionBlock(item.consequent, result_reg);
        if (item.alternate) |alt| {
            const end_jump = try self.emitJump(.jump, 0);
            try self.patchJump(false_jump, self.ops.items.len);
            try self.emitCompletionBlock(alt, result_reg);
            try self.patchJump(end_jump, self.ops.items.len);
        } else {
            try self.patchJump(false_jump, self.ops.items.len);
        }
        return result_reg;
    }

    fn emitCompletionBlock(self: *BytecodeEmitter, stmt: *const zstatements.Statement, result_reg: u8) anyerror!void {
        try self.emitOp(.{ .opcode = .load_undefined, .a = result_reg });
        switch (stmt.data) {
            .block => |items| {
                const mark = self.bindings.items.len;
                self.scope_depth += 1;
                defer {
                    self.bindings.items.len = mark;
                    self.scope_depth -= 1;
                }
                try self.prebindBlockLexicals(items);
                for (items, 0..) |item, i| {
                    if (i + 1 == items.len and item.data == .expr_stmt) {
                        const r = try self.emitExpression(item.data.expr_stmt);
                        if (r != result_reg) {
                            try self.emitOp(.{ .opcode = .move, .a = result_reg, .b = r });
                        }
                        self.freeRegister(r);
                    } else {
                        try self.emitStatement(item);
                    }
                }
            },
            .expr_stmt => |expr| {
                const r = try self.emitExpression(expr);
                if (r != result_reg) {
                    try self.emitOp(.{ .opcode = .move, .a = result_reg, .b = r });
                }
                self.freeRegister(r);
            },
            .if_stmt => |item| {
                const cond = try self.emitExpression(item.test_expr);
                const false_jump = try self.emitJump(.jump_if_false, cond);
                self.freeRegister(cond);
                try self.emitCompletionBlock(item.consequent, result_reg);
                if (item.alternate) |alt| {
                    const end_jump = try self.emitJump(.jump, 0);
                    try self.patchJump(false_jump, self.ops.items.len);
                    try self.emitCompletionBlock(alt, result_reg);
                    try self.patchJump(end_jump, self.ops.items.len);
                } else {
                    try self.patchJump(false_jump, self.ops.items.len);
                }
            },
            else => try self.emitStatement(stmt),
        }
    }

    fn emitCatchBindingAndBody(self: *BytecodeEmitter, handler: anytype, err_reg: u8, completion_reg: ?u8) anyerror!void {
        const catch_mark = self.bindings.items.len;
        const catch_env_mark = self.block_env_depth;
        self.scope_depth += 1;
        defer {
            self.bindings.items.len = catch_mark;
            self.scope_depth -= 1;
        }
        if (handler.param) |param| {
            if (param.* == .identifier) {
                const p_slot = self.scope.patternSlot(param) orelse return error.UnsupportedSyntax;
                const p_name = param.identifier.name;
                const p_captured = self.scope.capturesLocal(p_name);
                try self.bindings.append(self.allocator, .{
                    .name = p_name,
                    .slot = p_slot,
                    .kind = .catch_binding,
                    .depth = self.scope_depth,
                    .captured = p_captured,
                    .initialized = true,
                });
                if (p_captured) {
                    const constant = try self.addConstantWide(.{ .property_key = p_name });
                    try self.emitOpWide(.push_env_var, constant, 0, err_reg);
                    self.block_env_depth += 1;
                } else {
                    try self.emitStore(p_name, err_reg);
                }
            } else {
                try self.prebindPatternLexical(param, .catch_binding);
                try self.emitBindPattern(param, err_reg, .let);
            }
        }
        if (self.script_completion_reg) |cr| try self.emitOp(.{ .opcode = .load_undefined, .a = cr });
        if (completion_reg) |res_reg| {
            try self.emitCompletionBlock(handler.body, res_reg);
        } else {
            try self.emitStatement(handler.body);
        }
        while (self.block_env_depth > catch_env_mark) {
            try self.emitOp(.{ .opcode = .pop_env });
            self.block_env_depth -= 1;
        }
    }

    fn emitFlushScriptTopLevelVars(self: *BytecodeEmitter) !void {
        if (!self.is_script or self.is_module) return;
        for (self.bindings.items) |b| {
            if (b.depth == 0 and !b.captured and b.assigned and b.initialized and b.kind == .@"var" and b.slot <= 255) {
                try self.emitStoreGlobalKey(b.name, @intCast(b.slot), 0);
            }
        }
    }

    fn emitReloadScriptTopLevelVars(self: *BytecodeEmitter) !void {
        if (!self.is_script or self.is_module) return;
        for (self.bindings.items) |b| {
            if (b.depth == 0 and !b.captured and !b.assigned and b.kind == .@"var" and b.slot <= 255) {
                try self.emitLoadGlobalKey(@intCast(b.slot), b.name);
            }
        }
    }

    fn emitTryScriptCompletion(self: *BytecodeEmitter, item: anytype) anyerror!u8 {
        const result_reg = try self.allocRegister();
        try self.emitTryInner(item, result_reg);
        return result_reg;
    }

    fn emitTry(self: *BytecodeEmitter, item: anytype) anyerror!void {
        return self.emitTryInner(item, null);
    }

    fn emitTryInner(self: *BytecodeEmitter, item: anytype, completion_reg: ?u8) anyerror!void {
        const handler = item.handler;
        const finalizer = item.finalizer;
        if (handler == null and finalizer == null) return error.UnsupportedSyntax;

        if (finalizer == null) {
            const h = handler.?;
            const err_reg = try self.allocRegister();
            const try_start: u32 = @intCast(self.ops.items.len);
            {
                self.try_depth += 1;
                defer self.try_depth -= 1;
                if (completion_reg) |res_reg| {
                    try self.emitCompletionBlock(item.block, res_reg);
                } else {
                    try self.emitStatement(item.block);
                }
            }
            const try_end: u32 = @intCast(self.ops.items.len);
            const end_jump = try self.emitJump(.jump, 0);
            const handler_pc: u32 = @intCast(self.ops.items.len);
            try self.exception_ranges.append(self.allocator, .{
                .start_pc = try_start,
                .end_pc = try_end,
                .handler_pc = handler_pc,
                .target_reg = err_reg,
                .kind = .catch_block,
                .env_depth = std.math.cast(u8, self.block_env_depth) orelse return error.UnsupportedSyntax,
            });
            try self.emitCatchBindingAndBody(h, err_reg, completion_reg);
            self.freeRegister(err_reg);
            try self.patchJump(end_jump, self.ops.items.len);
            return;
        }

        // try [catch] finally
        const fin_stmt = finalizer.?;
        const kind_reg = try self.allocRegister();
        const val_reg = try self.allocRegister();
        const ctx_idx = self.finally_stack.items.len;
        try self.finally_stack.append(self.allocator, .{
            .kind_reg = kind_reg,
            .val_reg = val_reg,
        });
        errdefer {
            if (self.finally_stack.items.len > ctx_idx) {
                var fc = self.finally_stack.pop().?;
                fc.deinit(self.allocator);
            }
        }

        const outer_start: u32 = @intCast(self.ops.items.len);
        if (handler) |h| {
            const err_reg = try self.allocRegister();
            const try_start: u32 = @intCast(self.ops.items.len);
            {
                self.try_depth += 1;
                defer self.try_depth -= 1;
                if (completion_reg) |res_reg| {
                    try self.emitCompletionBlock(item.block, res_reg);
                } else {
                    try self.emitStatement(item.block);
                }
            }
            const try_end: u32 = @intCast(self.ops.items.len);
            const catch_skip = try self.emitJump(.jump, 0);
            const catch_pc: u32 = @intCast(self.ops.items.len);
            try self.exception_ranges.append(self.allocator, .{
                .start_pc = try_start,
                .end_pc = try_end,
                .handler_pc = catch_pc,
                .target_reg = err_reg,
                .kind = .catch_block,
                .env_depth = std.math.cast(u8, self.block_env_depth) orelse return error.UnsupportedSyntax,
            });
            try self.emitCatchBindingAndBody(h, err_reg, completion_reg);
            self.freeRegister(err_reg);
            try self.patchJump(catch_skip, self.ops.items.len);
        } else {
            self.try_depth += 1;
            defer self.try_depth -= 1;
            if (completion_reg) |res_reg| {
                try self.emitCompletionBlock(item.block, res_reg);
            } else {
                try self.emitStatement(item.block);
            }
        }
        const outer_end: u32 = @intCast(self.ops.items.len);

        // Normal completion: kind = 0, jump to finally body.
        try self.emitLoadSmallInt(kind_reg, 0);
        const normal_to_fin = try self.emitJump(.jump, 0);

        // Abrupt throw handler: VM places thrown value in val_reg.
        const throw_handler_pc: u32 = @intCast(self.ops.items.len);
        try self.exception_ranges.append(self.allocator, .{
            .start_pc = outer_start,
            .end_pc = outer_end,
            .handler_pc = throw_handler_pc,
            .target_reg = val_reg,
            .kind = .finally_block,
            .env_depth = std.math.cast(u8, self.block_env_depth) orelse return error.UnsupportedSyntax,
        });
        try self.emitLoadSmallInt(kind_reg, 1);

        // Finally body entry.
        const finally_pc = self.ops.items.len;
        try self.patchJump(normal_to_fin, finally_pc);
        var ctx = self.finally_stack.pop().?;
        defer ctx.deinit(self.allocator);
        for (ctx.jumps.items) |j| {
            try self.patchJump(j, finally_pc);
        }

        var saved_comp: ?u8 = null;
        if (self.script_completion_reg) |comp_reg| {
            const sc = try self.allocRegister();
            try self.emitOp(.{ .opcode = .move, .a = sc, .b = comp_reg });
            try self.emitOp(.{ .opcode = .load_undefined, .a = comp_reg });
            saved_comp = sc;
        }
        try self.emitStatement(fin_stmt);
        if (saved_comp) |sc| {
            try self.emitOp(.{ .opcode = .move, .a = self.script_completion_reg.?, .b = sc });
            self.freeRegister(sc);
        }

        // Epilogue: dispatch on pending completion in kind_reg.
        const cmp_reg = try self.allocRegister();
        const code_reg = try self.allocRegister();

        // kind == 0 -> normal exit
        try self.emitLoadSmallInt(code_reg, 0);
        try self.emitOp(.{ .opcode = .eq, .a = cmp_reg, .b = kind_reg, .c = code_reg });
        const normal_exit = try self.emitJump(.jump_if_true, cmp_reg);

        // kind == 1 -> rethrow val_reg
        try self.emitLoadSmallInt(code_reg, 1);
        try self.emitOp(.{ .opcode = .eq, .a = cmp_reg, .b = kind_reg, .c = code_reg });
        const not_throw = try self.emitJump(.jump_if_false, cmp_reg);
        try self.emitOp(.{ .opcode = .throw_value, .a = val_reg });
        try self.patchJump(not_throw, self.ops.items.len);

        // kind == 2 -> return val_reg (propagate to outer finally if any)
        if (ctx.has_return) {
            try self.emitLoadSmallInt(code_reg, 2);
            try self.emitOp(.{ .opcode = .eq, .a = cmp_reg, .b = kind_reg, .c = code_reg });
            const not_ret = try self.emitJump(.jump_if_false, cmp_reg);
            if (self.finally_stack.items.len > 0) {
                const outer = &self.finally_stack.items[self.finally_stack.items.len - 1];
                if (val_reg != outer.val_reg) {
                    try self.emitOp(.{ .opcode = .move, .a = outer.val_reg, .b = val_reg });
                }
                try self.emitLoadSmallInt(outer.kind_reg, 2);
                outer.has_return = true;
                const j = try self.emitJump(.jump, 0);
                try outer.jumps.append(self.allocator, j);
            } else {
                try self.emitOp(.{ .opcode = .return_value, .a = val_reg });
            }
            try self.patchJump(not_ret, self.ops.items.len);
        }

        // kind == 3 -> break (propagate to outer finally if still inside loop)
        if (ctx.has_break) {
            const lctx = self.current_loop orelse return error.UnsupportedSyntax;
            try self.emitLoadSmallInt(code_reg, 3);
            try self.emitOp(.{ .opcode = .eq, .a = cmp_reg, .b = kind_reg, .c = code_reg });
            const not_brk = try self.emitJump(.jump_if_false, cmp_reg);
            if (self.finally_stack.items.len > lctx.finally_depth) {
                const outer = &self.finally_stack.items[self.finally_stack.items.len - 1];
                try self.emitLoadSmallInt(outer.kind_reg, 3);
                outer.has_break = true;
                const j = try self.emitJump(.jump, 0);
                try outer.jumps.append(self.allocator, j);
            } else {
                const j = try self.emitJump(.jump, 0);
                try lctx.breaks.append(self.allocator, j);
            }
            try self.patchJump(not_brk, self.ops.items.len);
        }

        // kind == 4 -> continue (propagate to outer finally if still inside loop)
        if (ctx.has_continue) {
            const lctx = self.current_loop orelse return error.UnsupportedSyntax;
            try self.emitLoadSmallInt(code_reg, 4);
            try self.emitOp(.{ .opcode = .eq, .a = cmp_reg, .b = kind_reg, .c = code_reg });
            const not_cont = try self.emitJump(.jump_if_false, cmp_reg);
            if (self.finally_stack.items.len > lctx.finally_depth) {
                const outer = &self.finally_stack.items[self.finally_stack.items.len - 1];
                try self.emitLoadSmallInt(outer.kind_reg, 4);
                outer.has_continue = true;
                const j = try self.emitJump(.jump, 0);
                try outer.jumps.append(self.allocator, j);
            } else {
                const j = try self.emitJump(.jump, 0);
                try lctx.continues.append(self.allocator, j);
            }
            try self.patchJump(not_cont, self.ops.items.len);
        }

        try self.emitFinallyPendingTargets(&ctx, kind_reg, cmp_reg, code_reg);
        self.freeRegister(code_reg);
        self.freeRegister(cmp_reg);
        self.freeRegister(val_reg);
        self.freeRegister(kind_reg);
        try self.patchJump(normal_exit, self.ops.items.len);
    }

    fn emitFinallyPendingTargets(
        self: *BytecodeEmitter,
        ctx: *const FinallyCtx,
        kind_reg: u8,
        cmp_reg: u8,
        code_reg: u8,
    ) anyerror!void {
        for (ctx.pending_targets.items) |pt| {
            try self.emitLoadSmallInt(code_reg, pt.code);
            try self.emitOp(.{ .opcode = .eq, .a = cmp_reg, .b = kind_reg, .c = code_reg });
            const not_match = try self.emitJump(.jump_if_false, cmp_reg);
            if (self.finally_stack.items.len > pt.lctx.finally_depth) {
                const outer = &self.finally_stack.items[self.finally_stack.items.len - 1];
                const outer_code = try outer.registerTarget(self.allocator, pt.lctx, pt.is_continue);
                try self.emitLoadSmallInt(outer.kind_reg, outer_code);
                const j = try self.emitJump(.jump, 0);
                try outer.jumps.append(self.allocator, j);
            } else {
                const j = try self.emitJump(.jump, 0);
                if (pt.is_continue) {
                    try pt.lctx.continues.append(self.allocator, j);
                } else {
                    try pt.lctx.breaks.append(self.allocator, j);
                }
            }
            try self.patchJump(not_match, self.ops.items.len);
        }
    }

    fn consumeExtraLabels(self: *BytecodeEmitter) struct { [8][]const u8, u8 } {
        const res = .{ self.pending_extra_labels, self.pending_extra_labels_len };
        self.pending_extra_labels_len = 0;
        return res;
    }

    fn consumePendingLabel(self: *BytecodeEmitter) ?[]const u8 {
        const lbl = self.pending_label;
        self.pending_label = null;
        return lbl;
    }

    fn takeExtraLabels(self: *BytecodeEmitter, lctx: *LoopCtx) void {
        lctx.extra_labels_len = self.pending_extra_labels_len;
        if (self.pending_extra_labels_len > 0) {
            @memcpy(lctx.extra_labels[0..self.pending_extra_labels_len], self.pending_extra_labels[0..self.pending_extra_labels_len]);
        }
        self.pending_extra_labels_len = 0;
    }

    fn findBreakTarget(self: *const BytecodeEmitter, label: ?[]const u8) ?*LoopCtx {
        var cur = self.current_loop;
        while (cur) |ctx| : (cur = ctx.prev) {
            if (label) |l| {
                if (ctx.hasLabel(l)) return ctx;
            } else {
                return ctx;
            }
        }
        return null;
    }

    fn findContinueTarget(self: *const BytecodeEmitter, label: ?[]const u8) ?*LoopCtx {
        var cur = self.current_loop;
        while (cur) |ctx| : (cur = ctx.prev) {
            if (!ctx.is_loop) continue;
            if (label) |l| {
                if (ctx.hasLabel(l)) return ctx;
            } else {
                return ctx;
            }
        }
        return null;
    }

    fn isChainedLoopTarget(stmt: *const zstatements.Statement) bool {
        var cur = stmt;
        while (true) {
            switch (cur.data) {
                .while_stmt, .do_while, .for_stmt, .switch_stmt => return true,
                .labelled => |inner| cur = inner.body,
                else => return false,
            }
        }
    }

    fn emitLabelled(self: *BytecodeEmitter, item: anytype) anyerror!void {
        if (isChainedLoopTarget(item.body)) {
            if (self.pending_label == null) {
                self.pending_label = item.label;
                defer {
                    self.pending_label = null;
                    self.pending_extra_labels_len = 0;
                }
                return self.emitStatement(item.body);
            } else if (self.pending_extra_labels_len < self.pending_extra_labels.len) {
                self.pending_extra_labels[self.pending_extra_labels_len] = item.label;
                self.pending_extra_labels_len += 1;
                return self.emitStatement(item.body);
            }
        }
        var lctx = LoopCtx{
            .try_depth = self.try_depth,
            .finally_depth = self.finally_stack.items.len,
            .label = item.label,
            .is_loop = false,
            .prev = self.current_loop,
        };
        const prev_loop = self.current_loop;
        self.current_loop = &lctx;
        defer {
            self.current_loop = prev_loop;
            lctx.breaks.deinit(self.allocator);
            lctx.continues.deinit(self.allocator);
        }
        try self.emitStatement(item.body);
        const after = self.ops.items.len;
        for (lctx.breaks.items) |bj| try self.patchJump(bj, after);
    }

    fn emitSwitch(self: *BytecodeEmitter, item: anytype) anyerror!void {
        var has_using = false;
        var has_await_using = false;
        for (item.cases) |case_item| {
            for (case_item.consequent) |stmt| {
                if (stmt.data == .variable) {
                    if (stmt.data.variable.kind == .await_using) {
                        if (!self.scope.flags.is_async) return error.UnsupportedSyntax;
                        has_using = true;
                        has_await_using = true;
                    } else if (stmt.data.variable.kind == .using) {
                        has_using = true;
                    }
                }
            }
        }
        var lctx = LoopCtx{
            .try_depth = self.try_depth,
            .finally_depth = self.finally_stack.items.len,
            .label = self.consumePendingLabel(),
            .extra_labels = self.pending_extra_labels,
            .extra_labels_len = blk_lbl: {
                const n = self.pending_extra_labels_len;
                self.pending_extra_labels_len = 0;
                break :blk_lbl n;
            },
            .is_loop = false,
            .prev = self.current_loop,
        };
        const prev_loop = self.current_loop;
        self.current_loop = &lctx;
        defer {
            self.current_loop = prev_loop;
            lctx.breaks.deinit(self.allocator);
            lctx.continues.deinit(self.allocator);
        }

        const mark = self.bindings.items.len;
        self.scope_depth += 1;
        defer {
            self.bindings.items.len = mark;
            self.scope_depth -= 1;
        }
        for (item.cases) |c| {
            try self.prebindBlockLexicals(c.consequent);
        }
        var has_captured_lex = false;
        for (self.bindings.items[mark..]) |b| {
            if (b.captured) {
                has_captured_lex = true;
                break;
            }
        }
        const need_case_env = has_using or has_captured_lex;

        // ECMA-262: evaluate discriminant before entering the CaseBlockEnv / `using` scope.
        const disc_reg = try self.emitExpression(item.discriminant);
        const env_mark = self.block_env_depth;
        var kind_reg: u8 = 0;
        var err_val_reg: u8 = 0;
        var fin_ctx_idx: usize = 0;
        var try_start: u32 = 0;
        if (need_case_env) {
            kind_reg = try self.allocRegister();
            err_val_reg = try self.allocRegister();
            fin_ctx_idx = self.finally_stack.items.len;
            try self.finally_stack.append(self.allocator, .{
                .kind_reg = kind_reg,
                .val_reg = err_val_reg,
            });
            try_start = @intCast(self.ops.items.len);
            if (has_captured_lex) {
                const undef_reg = try self.emitSimple(.load_undefined);
                for (self.bindings.items[mark..]) |*b| {
                    if (b.captured) {
                        const is_const_flag: u8 = 2 | @as(u8, if (b.kind == .@"const") 1 else 0);
                        const constant = try self.addConstantWide(.{ .property_key = b.name });
                        try self.emitOpWide(.push_env_var, constant, is_const_flag, undef_reg);
                        self.block_env_depth += 1;
                        b.prebound_tdz = true;
                        b.initialized = true;
                    }
                }
                self.freeRegister(undef_reg);
            }
        }
        errdefer if (need_case_env) {
            if (self.finally_stack.items.len > fin_ctx_idx) {
                var fc = self.finally_stack.pop().?;
                fc.deinit(self.allocator);
            }
        };

        const case_jumps = try self.allocator.alloc(?usize, item.cases.len);
        defer self.allocator.free(case_jumps);
        @memset(case_jumps, null);
        var default_idx: ?usize = null;

        for (item.cases, 0..) |c, i| {
            if (c.test_expr) |te| {
                const test_reg = try self.emitReadOperand(te);
                const cmp_reg = try self.allocRegister();
                try self.emitOp(.{ .opcode = .eq, .a = cmp_reg, .b = disc_reg, .c = test_reg });
                self.freeRegister(test_reg);
                case_jumps[i] = try self.emitJump(.jump_if_true, cmp_reg);
                self.freeRegister(cmp_reg);
            } else {
                default_idx = i;
            }
        }
        self.freeRegister(disc_reg);

        const no_match_jump = try self.emitJump(.jump, 0);
        for (item.cases, 0..) |c, i| {
            // Reset initialization state at each case entry so cross-case reads
            // that might skip an earlier case's initializer preserve TDZ semantics
            // (falling back to UnsupportedSyntax instead of reading stale/undefined).
            if (i > 0) {
                for (self.bindings.items[mark..]) |*b| {
                    if (!b.prebound_tdz) b.initialized = false;
                }
            }
            const pc = self.ops.items.len;
            if (case_jumps[i]) |cj| try self.patchJump(cj, pc);
            if (default_idx != null and default_idx.? == i) {
                try self.patchJump(no_match_jump, pc);
            }
            for (c.consequent) |stmt| {
                try self.emitStatement(stmt);
            }
        }
        if (default_idx == null) {
            try self.patchJump(no_match_jump, self.ops.items.len);
        }
        if (need_case_env) {
            const try_end: u32 = @intCast(self.ops.items.len);
            try self.emitLoadSmallInt(kind_reg, 0.0);
            const normal_to_fin = try self.emitJump(.jump, 0);
            const throw_handler_pc: u32 = @intCast(self.ops.items.len);
            try self.exception_ranges.append(self.allocator, .{
                .start_pc = try_start,
                .end_pc = try_end,
                .handler_pc = throw_handler_pc,
                .target_reg = err_val_reg,
                .kind = .finally_block,
                .env_depth = std.math.cast(u8, env_mark) orelse return error.UnsupportedSyntax,
            });
            try self.emitLoadSmallInt(kind_reg, 1.0);
            const finally_pc = self.ops.items.len;
            try self.patchJump(normal_to_fin, finally_pc);
            var ctx = self.finally_stack.pop().?;
            defer ctx.deinit(self.allocator);
            for (ctx.jumps.items) |j| try self.patchJump(j, finally_pc);
            try self.emitPopEnvIfNotThrow(env_mark, kind_reg);
            if (has_using) {
                if (has_await_using and self.scope.flags.is_async) {
                    try self.emitAsyncDisposeScope(err_val_reg, kind_reg);
                } else {
                    try self.emitOp(.{ .opcode = .dispose_scope, .a = err_val_reg, .b = kind_reg });
                }
            }
            const cmp_reg = try self.allocRegister();
            const code_reg = try self.allocRegister();
            try self.emitLoadSmallInt(code_reg, 0.0);
            try self.emitOp(.{ .opcode = .eq, .a = cmp_reg, .b = kind_reg, .c = code_reg });
            const normal_exit = try self.emitJump(.jump_if_true, cmp_reg);
            try self.emitLoadSmallInt(code_reg, 1.0);
            try self.emitOp(.{ .opcode = .eq, .a = cmp_reg, .b = kind_reg, .c = code_reg });
            const not_throw = try self.emitJump(.jump_if_false, cmp_reg);
            try self.emitOp(.{ .opcode = .throw_value, .a = err_val_reg });
            try self.patchJump(not_throw, self.ops.items.len);
            if (ctx.has_return) {
                try self.emitLoadSmallInt(code_reg, 2.0);
                try self.emitOp(.{ .opcode = .eq, .a = cmp_reg, .b = kind_reg, .c = code_reg });
                const not_ret = try self.emitJump(.jump_if_false, cmp_reg);
                if (self.finally_stack.items.len > 0) {
                    const outer = &self.finally_stack.items[self.finally_stack.items.len - 1];
                    if (err_val_reg != outer.val_reg) {
                        try self.emitOp(.{ .opcode = .move, .a = outer.val_reg, .b = err_val_reg });
                    }
                    try self.emitLoadSmallInt(outer.kind_reg, 2.0);
                    outer.has_return = true;
                    const j = try self.emitJump(.jump, 0);
                    try outer.jumps.append(self.allocator, j);
                } else {
                    try self.emitOp(.{ .opcode = .return_value, .a = err_val_reg });
                }
                try self.patchJump(not_ret, self.ops.items.len);
            }
            if (ctx.has_break) {
                try self.emitLoadSmallInt(code_reg, 3.0);
                try self.emitOp(.{ .opcode = .eq, .a = cmp_reg, .b = kind_reg, .c = code_reg });
                const not_brk = try self.emitJump(.jump_if_false, cmp_reg);
                const brk_done = try self.emitJump(.jump, 0);
                try self.patchJump(not_brk, self.ops.items.len);
                try self.patchJump(brk_done, self.ops.items.len);
            }
            try self.emitFinallyPendingTargets(&ctx, kind_reg, cmp_reg, code_reg);
            self.freeRegister(code_reg);
            self.freeRegister(cmp_reg);
            try self.patchJump(normal_exit, self.ops.items.len);
            self.freeRegister(err_val_reg);
            self.freeRegister(kind_reg);
        }
        const after = self.ops.items.len;
        for (lctx.breaks.items) |bj| try self.patchJump(bj, after);
    }

    fn emitDelete(self: *BytecodeEmitter, operand: *const zparser.Node) anyerror!u8 {
        const cur = unwrapParen(operand);
        if (cur.data == .identifier) {
            // Unqualified identifier delete is a SyntaxError in strict mode (always-strict here).
            try self.emitOp(.{ .opcode = .throw_value, .a = 0, .b = 3 });
            return self.emitSimple(.load_undefined);
        }
        if (cur.data == .member) {
            const m = cur.data.member;
            if (m.object.data == .super_expr) {
                try self.emitOp(.{ .opcode = .throw_value, .a = 0, .b = 2 });
                return self.emitSimple(.load_undefined);
            }
            if (!m.computed and m.property.data == .identifier) {
                const prop_name = m.property.data.identifier;
                if (prop_name.len > 0 and prop_name[0] == '#') {
                    const name_reg = try self.emitConstant(.{ .string = prop_name });
                    try self.emitOp(.{ .opcode = .throw_value, .a = name_reg, .b = 4 });
                    self.freeRegister(name_reg);
                    return self.emitSimple(.load_undefined);
                }
                const obj_reg = try self.emitReadOperand(m.object);
                const key_const = try self.addConstantWide(.{ .property_key = prop_name });
                const dst = try self.allocRegister();
                try self.emitOpWide(.delete_prop, dst, obj_reg, key_const);
                self.freeRegister(obj_reg);
                return dst;
            }
            const obj_reg = try self.emitExpression(m.object);
            var safe_obj = obj_reg;
            if (obj_reg < self.scope.local_count) {
                safe_obj = try self.allocRegister();
                try self.emitOp(.{ .opcode = .load_local, .a = safe_obj, .b = obj_reg });
            }
            const key_reg = try self.emitExpression(m.property);
            const dst = try self.allocRegister();
            try self.emitOp(.{ .opcode = .delete_elem, .a = dst, .b = safe_obj, .c = key_reg });
            self.freeRegister(key_reg);
            self.freeRegister(safe_obj);
            return dst;
        }
        const evaluated = try self.emitExpression(cur);
        self.freeRegister(evaluated);
        return self.emitSimple(.load_true);
    }

    fn emitTemplateLiteral(self: *BytecodeEmitter, tl: anytype) anyerror!u8 {
        if (tl.expressions.len == 0) {
            return self.emitConstant(.{ .string = tl.quasis[0] });
        }
        var acc: ?u8 = null;
        for (tl.expressions, 0..) |expr, i| {
            const q = tl.quasis[i];
            if (q.len > 0) {
                const q_reg = try self.emitConstant(.{ .string = q });
                if (acc) |a| {
                    const next = try self.allocRegister();
                    try self.emitOp(.{ .opcode = .add, .a = next, .b = a, .c = q_reg });
                    self.freeRegister(q_reg);
                    self.freeRegister(a);
                    acc = next;
                } else {
                    acc = q_reg;
                }
            }
            const raw_reg = try self.emitReadOperand(expr);
            const expr_reg = try self.allocRegister();
            // Force ToPrimitive(expr, "string") -> ToString before concatenation.
            try self.emitOp(.{ .opcode = .to_string, .a = expr_reg, .b = raw_reg });
            self.freeRegister(raw_reg);
            if (acc) |a| {
                const next = try self.allocRegister();
                try self.emitOp(.{ .opcode = .add, .a = next, .b = a, .c = expr_reg });
                self.freeRegister(expr_reg);
                self.freeRegister(a);
                acc = next;
            } else {
                acc = expr_reg;
            }
        }
        const last_q = tl.quasis[tl.expressions.len];
        if (last_q.len > 0) {
            const q_reg = try self.emitConstant(.{ .string = last_q });
            const next = try self.allocRegister();
            try self.emitOp(.{ .opcode = .add, .a = next, .b = acc.?, .c = q_reg });
            self.freeRegister(q_reg);
            self.freeRegister(acc.?);
            acc = next;
        }
        return acc.?;
    }

    fn packTemplateStrings(allocator: Allocator, cooked: []const ?[]const u8, raw: []const []const u8) ![]u8 {
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buf.deinit(allocator);
        var u32_bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &u32_bytes, @intCast(cooked.len), .little);
        try buf.appendSlice(allocator, &u32_bytes);
        for (cooked, raw) |c_opt, r_str| {
            if (c_opt) |s| {
                try buf.append(allocator, 1);
                std.mem.writeInt(u32, &u32_bytes, @intCast(s.len), .little);
                try buf.appendSlice(allocator, &u32_bytes);
                try buf.appendSlice(allocator, s);
            } else {
                try buf.append(allocator, 0);
            }
            std.mem.writeInt(u32, &u32_bytes, @intCast(r_str.len), .little);
            try buf.appendSlice(allocator, &u32_bytes);
            try buf.appendSlice(allocator, r_str);
        }
        return buf.toOwnedSlice(allocator);
    }

    fn emitTaggedTemplate(self: *BytecodeEmitter, node: *const zparser.Node, tt: anytype) anyerror!u8 {
        return self.emitTaggedTemplateImpl(node, tt, false);
    }

    fn emitTaggedTemplateImpl(self: *BytecodeEmitter, node: *const zparser.Node, tt: anytype, is_tail: bool) anyerror!u8 {
        const tag = unwrapParen(tt.tag);

        const total_args: u16 = std.math.cast(u16, 1 + tt.expressions.len) orelse return error.TooManyRegisters;
        const arg_count = try small(total_args);

        var this_reg: ?u8 = null;
        var callee_val: u8 = undefined;
        if (tag.data == .member) {
            const m = tag.data.member;
            if (m.object.data == .super_expr) {
                const key_reg = try self.emitSuperKeyReg(m);
                const tr = try self.allocTopRegister();
                try self.emitOp(.{ .opcode = .load_this, .a = tr });
                this_reg = tr;
                callee_val = try self.allocTopRegister();
                try self.emitOp(.{ .opcode = .super_get_prop, .a = callee_val, .b = key_reg });
                self.freeRegister(key_reg);
            } else {
                const obj_reg = try self.emitExpression(m.object);
                this_reg = obj_reg;
                callee_val = try self.allocTopRegister();
                if (!m.computed) {
                    if (m.property.data != .identifier) return error.UnsupportedSyntax;
                    const prop_name = m.property.data.identifier;
                    if (prop_name.len > 0 and prop_name[0] == '#') {
                        const key_const = try self.addConstant(.{ .property_key = prop_name });
                        try self.emitOp(.{ .opcode = .get_private, .a = callee_val, .b = obj_reg, .c = key_const });
                    } else {
                        try self.emitGetPropKey(callee_val, obj_reg, prop_name);
                    }
                } else {
                    const key_reg = try self.emitReadOperand(m.property);
                    try self.emitOp(.{ .opcode = .get_elem, .a = callee_val, .b = obj_reg, .c = key_reg });
                    self.freeRegister(key_reg);
                }
            }
        } else {
            const raw_callee = try self.emitExpression(tag);
            if (raw_callee < self.scope.local_count) {
                callee_val = try self.allocTopRegister();
                try self.emitOp(.{ .opcode = .load_local, .a = callee_val, .b = raw_callee });
            } else {
                callee_val = raw_callee;
            }
        }

        const callee_slot = try self.allocTopRegister();
        if (callee_val != callee_slot) {
            try self.emitOp(.{ .opcode = .move, .a = callee_slot, .b = callee_val });
        }
        const arg_base = self.next_register;
        self.next_register = arg_base + total_args;
        self.max_register = @max(self.max_register, self.next_register);

        // arg 0: cached template object
        const packed_data = try packTemplateStrings(self.allocator, tt.cooked, tt.raw);
        var owns_packed = true;
        errdefer if (owns_packed) self.allocator.free(packed_data);
        const tmpl_const = try self.addConstant(.{ .template_obj = .{
            .site_key = @intFromPtr(node),
            .packed_data = packed_data,
        } });
        owns_packed = false;
        const tmpl_slot = try small(arg_base);
        try self.emitOp(.{ .opcode = .get_template_obj, .a = tmpl_slot, .b = tmpl_const });

        // args 1..N: interpolated expressions
        for (tt.expressions, 0..) |expr, i| {
            const target_slot = try small(arg_base + 1 + @as(u16, @intCast(i)));
            const v = try self.emitExpression(expr);
            if (v != target_slot) {
                try self.emitOp(.{ .opcode = .move, .a = target_slot, .b = v });
                self.freeRegister(v);
            }
        }

        for (0..total_args) |i| self.freeRegister(@intCast(arg_base + total_args - 1 - i));
        const slot = std.math.cast(u16, self.call_sites.items.len) orelse return error.UnsupportedSyntax;
        try self.call_sites.append(self.allocator, .{ .arg_count = arg_count, .this_reg = this_reg, .global_name = null });
        const call_op: codeblock.Opcode = if (is_tail) .tail_call else .call;
        try self.emitOpWide(call_op, callee_slot, callee_slot, slot);
        if (this_reg) |r| self.freeRegister(r);
        self.freeRegister(callee_val);
        return callee_slot;
    }

    fn stmtContainsIdent(stmt: *const zstatements.Statement, target: []const u8) bool {
        return switch (stmt.data) {
            .expr_stmt => |e| exprReferencesIdent(e, target),
            .return_stmt => |e_opt| if (e_opt) |e| exprReferencesIdent(e, target) else false,
            .throw_stmt => |e| exprReferencesIdent(e, target),
            .block => |stmts| blk: {
                for (stmts) |s| if (stmtContainsIdent(s, target)) break :blk true;
                break :blk false;
            },
            .if_stmt => |s| exprReferencesIdent(s.test_expr, target) or stmtContainsIdent(s.consequent, target) or (if (s.alternate) |alt| stmtContainsIdent(alt, target) else false),
            .variable => |v| blk: {
                for (v.declarators) |d| if (d.init) |init| if (exprReferencesIdent(init, target)) break :blk true;
                break :blk false;
            },
            else => false,
        };
    }

    fn functionContainsIdent(fnode: *const zfunctions.FunctionNode, target: []const u8) bool {
        return switch (fnode.body) {
            .expression => |e| exprReferencesIdent(e, target),
            .block => |b| stmtContainsIdent(b, target),
        };
    }

    fn exprContainsFunction(node: *const zparser.Node) bool {
        return switch (node.data) {
            .function_like, .class_like => true,
            .paren, .spread, .await_expr => |inner| exprContainsFunction(inner),
            .unary => |u| exprContainsFunction(u.operand),
            .binary => |b| exprContainsFunction(b.left) or exprContainsFunction(b.right),
            .logical => |l| exprContainsFunction(l.left) or exprContainsFunction(l.right),
            .assignment => |a| exprContainsFunction(a.target) or exprContainsFunction(a.value),
            .conditional => |c| exprContainsFunction(c.test_expr) or exprContainsFunction(c.consequent) or exprContainsFunction(c.alternate),
            .sequence => |items| blk: {
                for (items) |it| if (exprContainsFunction(it)) break :blk true;
                break :blk false;
            },
            .call => |c| blk: {
                if (exprContainsFunction(c.callee)) break :blk true;
                for (c.args) |a| if (exprContainsFunction(a)) break :blk true;
                break :blk false;
            },
            .new_expr => |ne| blk: {
                if (exprContainsFunction(ne.callee)) break :blk true;
                if (ne.args) |args| for (args) |a| if (exprContainsFunction(a)) break :blk true;
                break :blk false;
            },
            .member => |m| exprContainsFunction(m.object) or (m.computed and exprContainsFunction(m.property)),
            .array_literal => |items| blk: {
                for (items) |maybe_it| if (maybe_it) |it| if (exprContainsFunction(it)) break :blk true;
                break :blk false;
            },
            .object_literal => |items| blk: {
                for (items) |it| switch (it) {
                    .spread => |s| if (exprContainsFunction(s)) break :blk true,
                    .property => |p| if ((p.computed and exprContainsFunction(p.key)) or exprContainsFunction(p.value)) break :blk true,
                };
                break :blk false;
            },
            .yield_expr => |y| if (y.argument) |a| exprContainsFunction(a) else false,
            else => false,
        };
    }

    fn isOptionalChain(node: *const zparser.Node) bool {
        var cur = node;
        while (true) {
            switch (cur.data) {
                .paren => |inner| cur = inner,
                .member => |m| {
                    if (m.optional) return true;
                    cur = m.object;
                },
                .call => |c| {
                    if (c.optional) return true;
                    cur = c.callee;
                },
                else => return false,
            }
        }
    }

    fn emitOptionalChain(self: *BytecodeEmitter, root: *const zparser.Node) anyerror!u8 {
        var steps: std.ArrayListUnmanaged(*const zparser.Node) = .empty;
        defer steps.deinit(self.allocator);
        var cur = root;
        while (true) {
            switch (cur.data) {
                .paren => |inner| cur = inner,
                .member => |m| {
                    try steps.append(self.allocator, cur);
                    cur = m.object;
                },
                .call => |c| {
                    if (unwrapParen(c.callee).data == .super_expr) break;
                    try steps.append(self.allocator, cur);
                    cur = c.callee;
                },
                else => break,
            }
        }
        std.mem.reverse(*const zparser.Node, steps.items);

        var short_jumps: std.ArrayListUnmanaged(usize) = .empty;
        defer short_jumps.deinit(self.allocator);

        var val_reg = try self.emitExpression(cur);
        var this_reg: ?u8 = null;
        if (val_reg < self.scope.local_count) {
            const tmp = try self.allocRegister();
            try self.emitOp(.{ .opcode = .load_local, .a = tmp, .b = val_reg });
            val_reg = tmp;
        }

        for (steps.items) |step| {
            switch (step.data) {
                .member => |m| {
                    if (m.optional) {
                        const ok_jump = try self.emitJump(.jump_if_not_nullish, val_reg);
                        const nil_jump = try self.emitJump(.jump, 0);
                        try short_jumps.append(self.allocator, nil_jump);
                        try self.patchJump(ok_jump, self.ops.items.len);
                    }
                    if (this_reg) |tr| {
                        if (tr != val_reg) self.freeRegister(tr);
                    }
                    this_reg = val_reg;
                    const next_reg = try self.allocRegister();
                    if (!m.computed) {
                        if (m.property.data != .identifier) return error.UnsupportedSyntax;
                        const prop_name = m.property.data.identifier;
                        if (prop_name.len > 0 and prop_name[0] == '#') {
                            const key_const = try self.addConstant(.{ .property_key = prop_name });
                            try self.emitOp(.{ .opcode = .get_private, .a = next_reg, .b = val_reg, .c = key_const });
                        } else {
                            try self.emitGetPropKey(next_reg, val_reg, prop_name);
                        }
                    } else if (asIntegerIndex(m.property)) |num| {
                        if (self.constants.items.len < std.math.maxInt(u8)) {
                            const const_idx = try self.addConstant(.{ .number = num });
                            try self.emitOp(.{ .opcode = .get_elem_const, .a = next_reg, .b = val_reg, .c = const_idx });
                        } else {
                            const key_reg = try self.emitReadOperand(m.property);
                            try self.emitOp(.{ .opcode = .get_elem, .a = next_reg, .b = val_reg, .c = key_reg });
                            self.freeRegister(key_reg);
                        }
                    } else {
                        const key_reg = try self.emitReadOperand(m.property);
                        try self.emitOp(.{ .opcode = .get_elem, .a = next_reg, .b = val_reg, .c = key_reg });
                        self.freeRegister(key_reg);
                    }
                    val_reg = next_reg;
                },
                .call => |c| {
                    if (c.optional) {
                        const ok_jump = try self.emitJump(.jump_if_not_nullish, val_reg);
                        const nil_jump = try self.emitJump(.jump, 0);
                        try short_jumps.append(self.allocator, nil_jump);
                        try self.patchJump(ok_jump, self.ops.items.len);
                    }
                    const callee_slot = try self.allocTopRegister();
                    if (val_reg != callee_slot) {
                        try self.emitOp(.{ .opcode = .move, .a = callee_slot, .b = val_reg });
                    }
                    var has_spread = false;
                    for (c.args) |arg| {
                        if (arg.data == .spread) {
                            has_spread = true;
                            break;
                        }
                    }
                    if (has_spread) {
                        const args_arr = try self.allocTopRegister();
                        try self.emitOp(.{ .opcode = .new_array, .a = args_arr, .b = 0 });
                        for (c.args) |arg| {
                            if (arg.data == .spread) {
                                const sp_reg = try self.emitExpression(arg.data.spread);
                                try self.emitOp(.{ .opcode = .array_push_spread, .a = args_arr, .b = sp_reg });
                                self.freeRegister(sp_reg);
                            } else {
                                const v_reg = try self.emitExpression(arg);
                                try self.emitOp(.{ .opcode = .array_push, .a = args_arr, .b = v_reg });
                                self.freeRegister(v_reg);
                            }
                        }
                        const slot = std.math.cast(u16, self.call_sites.items.len) orelse return error.UnsupportedSyntax;
                        try self.call_sites.append(self.allocator, .{ .arg_count = 0, .this_reg = this_reg, .global_name = null });
                        try self.emitOpWide(.call_spread, callee_slot, callee_slot, slot);
                        self.freeRegister(args_arr);
                    } else {
                        const argument_slots: u16 = std.math.cast(u16, c.args.len) orelse return error.TooManyRegisters;
                        const arg_count = try small(argument_slots);
                        const arg_base = self.next_register;
                        self.next_register = arg_base + argument_slots;
                        self.max_register = @max(self.max_register, self.next_register);
                        for (c.args, 0..) |arg, idx| {
                            const target_slot = try small(arg_base + @as(u16, @intCast(idx)));
                            const v = try self.emitExpression(arg);
                            if (v != target_slot) {
                                try self.emitOp(.{ .opcode = .move, .a = target_slot, .b = v });
                                self.freeRegister(v);
                            }
                        }
                        for (0..argument_slots) |i| self.freeRegister(@intCast(arg_base + argument_slots - 1 - i));
                        const slot = std.math.cast(u16, self.call_sites.items.len) orelse return error.UnsupportedSyntax;
                        try self.call_sites.append(self.allocator, .{ .arg_count = arg_count, .this_reg = this_reg, .global_name = null });
                        try self.emitOpWide(.call, callee_slot, callee_slot, slot);
                    }
                    if (this_reg) |tr| {
                        self.freeRegister(tr);
                        this_reg = null;
                    }
                    self.freeRegister(val_reg);
                    val_reg = callee_slot;
                },
                else => unreachable,
            }
        }

        const res_reg = try self.allocRegister();
        if (val_reg != res_reg) {
            try self.emitOp(.{ .opcode = .move, .a = res_reg, .b = val_reg });
        }
        if (this_reg) |tr| self.freeRegister(tr);
        self.freeRegister(val_reg);
        const end_jump = try self.emitJump(.jump, 0);
        const nil_pc = self.ops.items.len;
        for (short_jumps.items) |sj| try self.patchJump(sj, nil_pc);
        try self.emitOp(.{ .opcode = .load_undefined, .a = res_reg });
        try self.patchJump(end_jump, self.ops.items.len);
        return res_reg;
    }

    fn emitThrow(self: *BytecodeEmitter, arg: *const zparser.Node) anyerror!void {
        const val = try self.emitExpression(arg);
        try self.emitOp(.{ .opcode = .throw_value, .a = val });
        self.freeRegister(val);
    }

    fn emitExpression(self: *BytecodeEmitter, expression: *const zparser.Node) anyerror!u8 {
        switch (expression.data) {
            .number_literal => |number| return self.emitConstant(.{ .number = number }),
            .string_literal => |string| return self.emitConstant(.{ .string = string }),
            .boolean_literal => |boolean| return self.emitConstant(.{ .boolean = boolean }),
            .null_literal => return self.emitSimple(.load_null),
            .identifier => |name| return self.emitIdentifier(name),
            .paren => |inner| return self.emitExpression(inner),
            .sequence => |items| {
                if (items.len == 0) return self.emitSimple(.load_undefined);
                for (items[0 .. items.len - 1]) |item| {
                    const reg = try self.emitExpression(item);
                    self.freeRegister(reg);
                }
                return self.emitExpression(items[items.len - 1]);
            },
            .unary => |unary| return self.emitUnary(unary),
            .binary => |binary| return self.emitBinary(binary),
            .assignment => |assignment| {
                const target_unwrapped = unwrapParen(assignment.target);
                if (assignment.op == .assign) {
                    if (target_unwrapped.data == .identifier) {
                        const name = target_unwrapped.data.identifier;
                        if (!self.is_script and std.mem.eql(u8, name, "arguments") and self.resolveBinding("arguments") == null) {
                            return error.UnsupportedSyntax;
                        }
                        if (self.resolveBinding(name)) |b| {
                            if (!b.initialized) return self.emitTdzRefError(name);
                        } else if (unwrapParen(assignment.value).data == .assignment) {
                            // ECMA-262 13.15.2: resolve LHS reference before RHS so
                            // `undeclared = (globalThis.undeclared = 5)` throws ReferenceError
                            // without breaking sloppy `(0, eval)("x = 123;")`.
                            const lhs_check = try self.allocRegister();
                            try self.emitLoadGlobalKey(lhs_check, name);
                            self.freeRegister(lhs_check);
                        }
                        const value = if (assignment.target.data == .identifier)
                            try self.emitNamedExpression(assignment.value, name)
                        else
                            try self.emitReadOperand(assignment.value);
                        try self.emitStore(name, value);
                        return value;
                    } else if (target_unwrapped.data == .member) {
                        const m = target_unwrapped.data.member;
                        if (m.optional) return error.UnsupportedSyntax;
                        if (m.object.data == .super_expr) {
                            const key_reg = try self.emitSuperKeyReg(m);
                            const val_reg = try self.emitExpression(assignment.value);
                            try self.emitOp(.{ .opcode = .super_set_prop, .a = key_reg, .b = val_reg, .c = @intFromBool(self.scope.flags.is_strict) });
                            self.freeRegister(key_reg);
                            return val_reg;
                        }
                        const rhs_mutates = exprMayMutateLocal(assignment.value);
                        if (!m.computed) {
                            if (m.property.data != .identifier) return error.UnsupportedSyntax;
                            const prop_name = m.property.data.identifier;
                            var obj_reg = if (!rhs_mutates)
                                try self.emitReadOperand(m.object)
                            else
                                try self.emitExpression(m.object);
                            if (rhs_mutates and obj_reg < self.scope.local_count) {
                                const tmp = try self.allocRegister();
                                try self.emitOp(.{ .opcode = .load_local, .a = tmp, .b = obj_reg });
                                obj_reg = tmp;
                            }
                            const key_const = try self.addConstant(.{ .property_key = prop_name });
                            const val_reg = try self.emitExpression(assignment.value);
                            if (prop_name.len > 0 and prop_name[0] == '#') {
                                try self.emitOp(.{ .opcode = .set_private, .a = obj_reg, .b = val_reg, .c = key_const });
                            } else {
                                try self.emitSetPropKey(obj_reg, prop_name, val_reg);
                            }
                            self.freeRegister(obj_reg);
                            return val_reg;
                        } else {
                            const prop_mutates = exprMayMutateLocal(m.property);
                            var obj_reg = if (!prop_mutates and !rhs_mutates)
                                try self.emitReadOperand(m.object)
                            else
                                try self.emitExpression(m.object);
                            if ((prop_mutates or rhs_mutates) and obj_reg < self.scope.local_count) {
                                const tmp = try self.allocRegister();
                                try self.emitOp(.{ .opcode = .load_local, .a = tmp, .b = obj_reg });
                                obj_reg = tmp;
                            }
                            var key_reg = if (!rhs_mutates)
                                try self.emitReadOperand(m.property)
                            else
                                try self.emitExpression(m.property);
                            if (rhs_mutates and key_reg < self.scope.local_count) {
                                const tmp = try self.allocRegister();
                                try self.emitOp(.{ .opcode = .load_local, .a = tmp, .b = key_reg });
                                key_reg = tmp;
                            }
                            const val_reg = try self.emitExpression(assignment.value);
                            try self.emitOp(.{ .opcode = .set_elem, .a = obj_reg, .b = key_reg, .c = val_reg });
                            const obj_u = unwrapParen(m.object);
                            if (obj_u.data == .this_expr or (obj_u.data == .identifier and std.mem.eql(u8, obj_u.data.identifier, "globalThis"))) {
                                try self.emitReloadScriptTopLevelVars();
                            }
                            self.freeRegister(key_reg);
                            self.freeRegister(obj_reg);
                            return val_reg;
                        }
                    } else if (target_unwrapped.data == .array_literal or target_unwrapped.data == .object_literal) {
                        const rhs_reg = try self.emitExpression(assignment.value);
                        try self.emitAssignTarget(target_unwrapped, rhs_reg);
                        return rhs_reg;
                    } else {
                        return error.UnsupportedSyntax;
                    }
                } else if (switch (assignment.op) {
                    .add, .sub, .mul, .div, .mod, .pow, .bitand, .bitor, .bitxor, .shl, .shr, .ushr => true,
                    else => false,
                }) {
                    const opcode: codeblock.Opcode = switch (assignment.op) {
                        .add => .add,
                        .sub => .sub_num,
                        .mul => .mul_num,
                        .div => .div_num,
                        .mod => .mod_num,
                        .pow => .pow_num,
                        .bitand => .and_bits,
                        .bitor => .or_bits,
                        .bitxor => .xor_bits,
                        .shl => .shl,
                        .shr => .shr,
                        .ushr => .ushr,
                        else => unreachable,
                    };
                    if (target_unwrapped.data == .identifier) {
                        const name = target_unwrapped.data.identifier;
                        if (self.resolveBinding(name)) |b| {
                            if (!b.initialized) return self.emitTdzRefError(name);
                            if (b.kind == .@"const") {
                                const old_val = try self.emitIdentifier(name);
                                const right_val = try self.emitReadOperand(assignment.value);
                                const res_reg = try self.allocRegister();
                                try self.emitOp(.{ .opcode = opcode, .a = res_reg, .b = old_val, .c = right_val });
                                self.freeRegister(right_val);
                                self.freeRegister(old_val);
                                try self.emitConstAssignTypeError();
                                return res_reg;
                            }
                        }
                        if (self.getLocalSlot(target_unwrapped)) |local_slot| {
                            if (!exprMayMutateLocal(assignment.value)) {
                                const right_val = try self.emitReadOperand(assignment.value);
                                try self.emitOp(.{ .opcode = opcode, .a = local_slot, .b = local_slot, .c = right_val });
                                self.freeRegister(right_val);
                                return local_slot;
                            }
                        }
                        const old_val = try self.emitIdentifier(name);
                        const right_val = try self.emitReadOperand(assignment.value);
                        const res_reg = try self.allocRegister();
                        try self.emitOp(.{ .opcode = opcode, .a = res_reg, .b = old_val, .c = right_val });
                        self.freeRegister(right_val);
                        self.freeRegister(old_val);
                        try self.emitStore(name, res_reg);
                        return res_reg;
                    } else if (target_unwrapped.data == .member) {
                        const m = target_unwrapped.data.member;
                        if (m.optional) return error.UnsupportedSyntax;
                        if (m.object.data == .super_expr) {
                            const res_reg = try self.allocRegister();
                            const key_reg = try self.emitSuperKeyReg(m);
                            const cur_reg = try self.allocRegister();
                            try self.emitOp(.{ .opcode = .super_get_prop, .a = cur_reg, .b = key_reg });
                            const rhs_reg = try self.emitReadOperand(assignment.value);
                            try self.emitOp(.{ .opcode = opcode, .a = res_reg, .b = cur_reg, .c = rhs_reg });
                            self.freeRegister(rhs_reg);
                            self.freeRegister(cur_reg);
                            try self.emitOp(.{ .opcode = .super_set_prop, .a = key_reg, .b = res_reg, .c = @intFromBool(self.scope.flags.is_strict) });
                            self.freeRegister(key_reg);
                            return res_reg;
                        }
                        if (!m.computed) {
                            if (m.property.data != .identifier) return error.UnsupportedSyntax;
                            const prop_name = m.property.data.identifier;
                            const is_priv = prop_name.len > 0 and prop_name[0] == '#';
                            const res_reg = try self.allocRegister();
                            var obj_reg = try self.emitExpression(m.object);
                            if (obj_reg < self.scope.local_count) {
                                const tmp = try self.allocRegister();
                                try self.emitOp(.{ .opcode = .load_local, .a = tmp, .b = obj_reg });
                                obj_reg = tmp;
                            }
                            const key_const = try self.addConstant(.{ .property_key = prop_name });
                            const cur_reg = try self.allocRegister();
                            if (is_priv) {
                                try self.emitOp(.{ .opcode = .get_private, .a = cur_reg, .b = obj_reg, .c = key_const });
                            } else {
                                try self.emitGetPropKey(cur_reg, obj_reg, prop_name);
                            }
                            const rhs_reg = try self.emitReadOperand(assignment.value);
                            try self.emitOp(.{ .opcode = opcode, .a = res_reg, .b = cur_reg, .c = rhs_reg });
                            self.freeRegister(rhs_reg);
                            self.freeRegister(cur_reg);
                            if (is_priv) {
                                try self.emitOp(.{ .opcode = .set_private, .a = obj_reg, .b = res_reg, .c = key_const });
                            } else {
                                try self.emitSetPropKey(obj_reg, prop_name, res_reg);
                            }
                            self.freeRegister(obj_reg);
                            return res_reg;
                        } else {
                            const res_reg = try self.allocRegister();
                            var obj_reg = try self.emitExpression(m.object);
                            if (obj_reg < self.scope.local_count) {
                                const tmp = try self.allocRegister();
                                try self.emitOp(.{ .opcode = .load_local, .a = tmp, .b = obj_reg });
                                obj_reg = tmp;
                            }
                            var key_reg = try self.emitExpression(m.property);
                            if (key_reg < self.scope.local_count) {
                                const tmp = try self.allocRegister();
                                try self.emitOp(.{ .opcode = .load_local, .a = tmp, .b = key_reg });
                                key_reg = tmp;
                            }
                            try self.emitOp(.{ .opcode = .to_prop_key, .a = key_reg, .b = obj_reg });
                            const cur_reg = try self.allocRegister();
                            try self.emitOp(.{ .opcode = .get_elem, .a = cur_reg, .b = obj_reg, .c = key_reg });
                            const rhs_reg = try self.emitReadOperand(assignment.value);
                            try self.emitOp(.{ .opcode = opcode, .a = res_reg, .b = cur_reg, .c = rhs_reg });
                            self.freeRegister(rhs_reg);
                            self.freeRegister(cur_reg);
                            try self.emitOp(.{ .opcode = .set_elem, .a = obj_reg, .b = key_reg, .c = res_reg });
                            self.freeRegister(key_reg);
                            self.freeRegister(obj_reg);
                            return res_reg;
                        }
                    } else return error.UnsupportedSyntax;
                } else if (switch (assignment.op) {
                    .logical_and, .logical_or, .nullish => true,
                    else => false,
                }) {
                    const short_op: codeblock.Opcode = switch (assignment.op) {
                        .logical_and => .jump_if_false,
                        .logical_or => .jump_if_true,
                        .nullish => .jump_if_not_nullish,
                        else => unreachable,
                    };
                    if (target_unwrapped.data == .identifier) {
                        const name = target_unwrapped.data.identifier;
                        if (self.resolveBinding(name)) |b| {
                            if (!b.initialized) return self.emitTdzRefError(name);
                        } else if (unwrapParen(assignment.value).data == .assignment) {
                            // ECMA-262 13.15.2: resolve LHS reference before RHS so
                            // `undeclared = (globalThis.undeclared = 5)` throws ReferenceError
                            // without breaking sloppy `(0, eval)("x = 123;")`.
                            const lhs_check = try self.allocRegister();
                            try self.emitLoadGlobalKey(lhs_check, name);
                            self.freeRegister(lhs_check);
                        }
                        const res_reg = try self.emitExpression(target_unwrapped);
                        const skip_jump = try self.emitJump(short_op, res_reg);
                        const rhs_reg = try self.emitNamedExpression(assignment.value, name);
                        if (self.resolveBinding(name)) |b| {
                            if (b.kind == .@"const") {
                                self.freeRegister(rhs_reg);
                                try self.emitConstAssignTypeError();
                                try self.patchJump(skip_jump, self.ops.items.len);
                                return res_reg;
                            }
                        }
                        if (rhs_reg != res_reg) {
                            try self.emitOp(.{ .opcode = .move, .a = res_reg, .b = rhs_reg });
                        }
                        self.freeRegister(rhs_reg);
                        try self.emitStore(name, res_reg);
                        try self.patchJump(skip_jump, self.ops.items.len);
                        return res_reg;
                    } else if (target_unwrapped.data == .member) {
                        const m = target_unwrapped.data.member;
                        if (m.optional) return error.UnsupportedSyntax;
                        if (m.object.data == .super_expr) {
                            const key_reg = try self.emitSuperKeyReg(m);
                            const res_reg = try self.allocRegister();
                            try self.emitOp(.{ .opcode = .super_get_prop, .a = res_reg, .b = key_reg });
                            const skip_jump = try self.emitJump(short_op, res_reg);
                            const rhs_reg = try self.emitReadOperand(assignment.value);
                            if (rhs_reg != res_reg) {
                                try self.emitOp(.{ .opcode = .move, .a = res_reg, .b = rhs_reg });
                            }
                            self.freeRegister(rhs_reg);
                            try self.emitOp(.{ .opcode = .super_set_prop, .a = key_reg, .b = res_reg, .c = @intFromBool(self.scope.flags.is_strict) });
                            try self.patchJump(skip_jump, self.ops.items.len);
                            self.freeRegister(key_reg);
                            return res_reg;
                        }
                        var obj_reg = try self.emitExpression(m.object);
                        if (obj_reg < self.scope.local_count) {
                            const tmp = try self.allocRegister();
                            try self.emitOp(.{ .opcode = .load_local, .a = tmp, .b = obj_reg });
                            obj_reg = tmp;
                        }
                        const res_reg = try self.allocRegister();
                        if (!m.computed) {
                            if (m.property.data != .identifier) return error.UnsupportedSyntax;
                            const prop_name = m.property.data.identifier;
                            const is_priv = prop_name.len > 0 and prop_name[0] == '#';
                            if (is_priv) {
                                const key_const = try self.addConstant(.{ .property_key = prop_name });
                                try self.emitOp(.{ .opcode = .get_private, .a = res_reg, .b = obj_reg, .c = key_const });
                            } else {
                                try self.emitGetPropKey(res_reg, obj_reg, prop_name);
                            }
                            const skip_jump = try self.emitJump(short_op, res_reg);
                            const rhs_reg = try self.emitReadOperand(assignment.value);
                            if (rhs_reg != res_reg) {
                                try self.emitOp(.{ .opcode = .move, .a = res_reg, .b = rhs_reg });
                            }
                            self.freeRegister(rhs_reg);
                            if (is_priv) {
                                const key_const = try self.addConstant(.{ .property_key = prop_name });
                                try self.emitOp(.{ .opcode = .set_private, .a = obj_reg, .b = res_reg, .c = key_const });
                            } else {
                                try self.emitSetPropKey(obj_reg, prop_name, res_reg);
                            }
                            try self.patchJump(skip_jump, self.ops.items.len);
                            self.freeRegister(obj_reg);
                            return res_reg;
                        } else {
                            var key_reg = try self.emitExpression(m.property);
                            if (key_reg < self.scope.local_count) {
                                const tmp = try self.allocRegister();
                                try self.emitOp(.{ .opcode = .load_local, .a = tmp, .b = key_reg });
                                key_reg = tmp;
                            }
                            try self.emitOp(.{ .opcode = .to_prop_key, .a = key_reg, .b = obj_reg });
                            try self.emitOp(.{ .opcode = .get_elem, .a = res_reg, .b = obj_reg, .c = key_reg });
                            const skip_jump = try self.emitJump(short_op, res_reg);
                            const rhs_reg = try self.emitReadOperand(assignment.value);
                            if (rhs_reg != res_reg) {
                                try self.emitOp(.{ .opcode = .move, .a = res_reg, .b = rhs_reg });
                            }
                            self.freeRegister(rhs_reg);
                            try self.emitOp(.{ .opcode = .set_elem, .a = obj_reg, .b = key_reg, .c = res_reg });
                            try self.patchJump(skip_jump, self.ops.items.len);
                            self.freeRegister(key_reg);
                            self.freeRegister(obj_reg);
                            return res_reg;
                        }
                    } else return error.UnsupportedSyntax;
                } else return error.UnsupportedSyntax;
            },
            .conditional => |conditional| return self.emitConditional(conditional),
            .logical => |logical| return self.emitLogical(logical),
            .call => |call| return if (isOptionalChain(expression)) self.emitOptionalChain(expression) else self.emitCall(call),
            .new_expr => |ne| return self.emitNewExpr(ne),
            .object_literal => |items| return self.emitObjectLiteral(items),
            .array_literal => |items| return self.emitArrayLiteral(items),
            .member => |member| return if (isOptionalChain(expression)) self.emitOptionalChain(expression) else self.emitMember(member),
            .bigint_literal => |raw| {
                const idx = try self.addConstantWide(.{ .bigint = raw });
                const dst = try self.allocRegister();
                try self.emitOpWide(.load_bigint, dst, idx, 0);
                return dst;
            },
            .regex_literal => |r| {
                const pat_idx = try self.addConstantWide(.{ .string = r.pattern });
                const flags_idx = try self.addConstantWide(.{ .string = r.flags });
                const dst = try self.allocRegister();
                try self.emitOpWide(.new_regex, dst, pat_idx, flags_idx);
                return dst;
            },
            .template_literal => |tl| return self.emitTemplateLiteral(tl),
            .tagged_template => |tt| return self.emitTaggedTemplate(expression, tt),
            .this_expr => return self.emitSimple(.load_this),
            .new_target => return self.emitSimple(.load_new_target),
            .import_meta => return self.emitSimple(.load_import_meta),
            .import_call => |ic| {
                const opcode: codeblock.Opcode = switch (ic.phase) {
                    .evaluation => .import_call,
                    .defer_phase => .import_call_defer,
                    .source => .import_call_source,
                };
                const spec_reg = try self.emitExpression(ic.specifier);
                const opts_reg = if (ic.options) |o| try self.emitExpression(o) else try self.emitSimple(.load_undefined);
                const dst = try self.allocRegister();
                try self.emitOp(.{ .opcode = opcode, .a = dst, .b = spec_reg, .c = opts_reg });
                self.freeRegister(opts_reg);
                self.freeRegister(spec_reg);
                return dst;
            },
            .function_like => |ptr| return self.emitFunctionLike(ptr),
            .class_like => |ptr| return self.emitClassLike(ptr),
            .yield_expr => |y| {
                if (!self.scope.flags.is_generator) {
                    return error.UnsupportedSyntax;
                }
                if (y.delegate) {
                    const arg = y.argument orelse return error.UnsupportedSyntax;
                    return try self.emitYieldStar(arg);
                }
                const val_reg = if (y.argument) |arg|
                    try self.emitExpression(arg)
                else
                    try self.emitSimple(.load_undefined);
                if (self.scope.flags.is_async) {
                    try self.emitOp(.{ .opcode = .await_value, .a = val_reg, .b = val_reg });
                }
                if (self.finally_stack.items.len == 0 and self.iter_close_stack.items.len == 0) {
                    const dst = try self.allocRegister();
                    try self.emitOp(.{ .opcode = .yield_value, .a = dst, .b = val_reg, .c = 0 });
                    self.freeRegister(val_reg);
                    return dst;
                }
                // Return-intercept mode (op.c == 1): allocate consecutive (dst, kind)
                // so `gen.return(v)` delivers (v, 2) instead of bypassing cleanup.
                const dst = try self.allocTopRegister();
                const kind_reg = try self.allocTopRegister();
                try self.emitOp(.{ .opcode = .yield_value, .a = dst, .b = val_reg, .c = 1 });
                self.freeRegister(val_reg);

                const code_reg = try self.allocRegister();
                const cmp_reg = try self.allocRegister();
                try self.emitLoadSmallInt(code_reg, 0.0);
                try self.emitOp(.{ .opcode = .eq, .a = cmp_reg, .b = kind_reg, .c = code_reg });
                const normal_jump = try self.emitJump(.jump_if_true, cmp_reg);
                self.freeRegister(cmp_reg);
                self.freeRegister(code_reg);

                try self.emitYieldReturnDispatch(dst);
                try self.patchJump(normal_jump, self.ops.items.len);
                self.freeRegister(kind_reg);
                return dst;
            },
            .await_expr => |inner| {
                if (!self.scope.flags.is_async) return error.UnsupportedSyntax;
                const val_reg = try self.emitExpression(inner);
                const dst = try self.allocRegister();
                try self.emitOp(.{ .opcode = .await_value, .a = dst, .b = val_reg });
                self.freeRegister(val_reg);
                return dst;
            },
            else => return error.UnsupportedSyntax,
        }
    }

    fn emitYieldReturnDispatch(self: *BytecodeEmitter, val_reg: u8) anyerror!void {
        // Close active array-destructuring iterators in LIFO order before exiting.
        var ic_idx = self.iter_close_stack.items.len;
        while (ic_idx > 0) {
            ic_idx -= 1;
            const ic = self.iter_close_stack.items[ic_idx];
            const skip_close = try self.emitJump(.jump_if_true, ic.done_reg);
            try self.emitOp(.{ .opcode = .load_true, .a = ic.done_reg });
            try self.emitOp(.{ .opcode = .iter_close, .a = ic.iter_reg, .b = 0 });
            try self.patchJump(skip_close, self.ops.items.len);
        }
        if (self.finally_stack.items.len > 0) {
            const outer = &self.finally_stack.items[self.finally_stack.items.len - 1];
            if (val_reg != outer.val_reg) {
                try self.emitOp(.{ .opcode = .move, .a = outer.val_reg, .b = val_reg });
            }
            try self.emitLoadSmallInt(outer.kind_reg, 2.0);
            outer.has_return = true;
            const j = try self.emitJump(.jump, 0);
            try outer.jumps.append(self.allocator, j);
        } else {
            try self.emitOp(.{ .opcode = .return_value, .a = val_reg });
        }
    }

    fn emitIsObjectCheck(self: *BytecodeEmitter, val_reg: u8) anyerror!void {
        const ty_reg = try self.allocRegister();
        try self.emitOp(.{ .opcode = .typeof, .a = ty_reg, .b = val_reg });
        const fn_str = try self.emitConstant(.{ .string = "function" });
        const cmp_reg = try self.allocRegister();
        try self.emitOp(.{ .opcode = .eq, .a = cmp_reg, .b = ty_reg, .c = fn_str });
        self.freeRegister(fn_str);
        const ok_fn = try self.emitJump(.jump_if_true, cmp_reg);

        const obj_str = try self.emitConstant(.{ .string = "object" });
        try self.emitOp(.{ .opcode = .eq, .a = cmp_reg, .b = ty_reg, .c = obj_str });
        self.freeRegister(obj_str);
        const not_obj = try self.emitJump(.jump_if_false, cmp_reg);

        const null_reg = try self.emitSimple(.load_null);
        try self.emitOp(.{ .opcode = .eq, .a = cmp_reg, .b = val_reg, .c = null_reg });
        self.freeRegister(null_reg);
        const ok_obj = try self.emitJump(.jump_if_false, cmp_reg);

        try self.patchJump(not_obj, self.ops.items.len);
        try self.emitOp(.{ .opcode = .throw_value, .a = 0, .b = 1 });
        const ok_pc = self.ops.items.len;
        try self.patchJump(ok_fn, ok_pc);
        try self.patchJump(ok_obj, ok_pc);
        self.freeRegister(cmp_reg);
        self.freeRegister(ty_reg);
    }

    fn emitYieldStarCall1(self: *BytecodeEmitter, fn_reg: u8, this_reg: u8, arg_reg: u8, dst_reg: u8) anyerror!void {
        const callee_slot = try self.allocTopRegister();
        const arg_slot = try self.allocTopRegister();
        if (fn_reg != callee_slot) try self.emitOp(.{ .opcode = .move, .a = callee_slot, .b = fn_reg });
        if (arg_reg != arg_slot) try self.emitOp(.{ .opcode = .move, .a = arg_slot, .b = arg_reg });
        const slot = std.math.cast(u16, self.call_sites.items.len) orelse return error.UnsupportedSyntax;
        try self.call_sites.append(self.allocator, .{ .arg_count = 1, .this_reg = this_reg, .global_name = null });
        try self.emitOpWide(.call, callee_slot, callee_slot, slot);
        if (callee_slot != dst_reg) try self.emitOp(.{ .opcode = .move, .a = dst_reg, .b = callee_slot });
        try self.emitOp(.{ .opcode = .load_undefined, .a = arg_slot });
        try self.emitOp(.{ .opcode = .load_undefined, .a = callee_slot });
        self.freeRegister(arg_slot);
        self.freeRegister(callee_slot);
    }

    fn emitYieldStarCall0(self: *BytecodeEmitter, fn_reg: u8, this_reg: u8, dst_reg: u8) anyerror!void {
        const callee_slot = try self.allocTopRegister();
        if (fn_reg != callee_slot) try self.emitOp(.{ .opcode = .move, .a = callee_slot, .b = fn_reg });
        const slot = std.math.cast(u16, self.call_sites.items.len) orelse return error.UnsupportedSyntax;
        try self.call_sites.append(self.allocator, .{ .arg_count = 0, .this_reg = this_reg, .global_name = null });
        try self.emitOpWide(.call, callee_slot, callee_slot, slot);
        if (callee_slot != dst_reg) try self.emitOp(.{ .opcode = .move, .a = dst_reg, .b = callee_slot });
        try self.emitOp(.{ .opcode = .load_undefined, .a = callee_slot });
        self.freeRegister(callee_slot);
    }

    fn emitYieldStarMethodCheck(self: *BytecodeEmitter, fn_reg: u8) anyerror!usize {
        // Returns jump index taken when fn_reg is null or undefined (GetMethod -> undefined).
        const cmp_reg = try self.allocRegister();
        const undef_reg = try self.emitSimple(.load_undefined);
        try self.emitOp(.{ .opcode = .eq, .a = cmp_reg, .b = fn_reg, .c = undef_reg });
        self.freeRegister(undef_reg);
        const is_undef = try self.emitJump(.jump_if_true, cmp_reg);

        const null_reg = try self.emitSimple(.load_null);
        try self.emitOp(.{ .opcode = .eq, .a = cmp_reg, .b = fn_reg, .c = null_reg });
        self.freeRegister(null_reg);
        const is_null = try self.emitJump(.jump_if_true, cmp_reg);

        // Non-nullish: must be callable (`typeof === "function"`), else TypeError.
        const ty_reg = try self.allocRegister();
        try self.emitOp(.{ .opcode = .typeof, .a = ty_reg, .b = fn_reg });
        const fn_str = try self.emitConstant(.{ .string = "function" });
        try self.emitOp(.{ .opcode = .eq, .a = cmp_reg, .b = ty_reg, .c = fn_str });
        self.freeRegister(fn_str);
        self.freeRegister(ty_reg);
        const is_callable = try self.emitJump(.jump_if_true, cmp_reg);
        self.freeRegister(cmp_reg);
        try self.emitOp(.{ .opcode = .throw_value, .a = 0, .b = 1 });
        const callable_pc = self.ops.items.len;
        try self.patchJump(is_callable, callable_pc);

        // Emit a dedicated skip-to-absent trampoline patched by caller.
        const skip_absent = try self.emitJump(.jump, 0);
        const absent_pc = self.ops.items.len;
        try self.patchJump(is_undef, absent_pc);
        try self.patchJump(is_null, absent_pc);
        return skip_absent;
    }

    fn emitYieldStar(self: *BytecodeEmitter, arg_node: *const zparser.Node) anyerror!u8 {
        const is_async = self.scope.flags.is_async;
        const iterable_reg = try self.emitExpression(arg_node);
        const iter_reg = try self.allocRegister();
        try self.emitOp(.{ .opcode = .iter_init, .a = iter_reg, .b = iterable_reg, .c = @intFromBool(is_async) });
        self.freeRegister(iterable_reg);

        // Fetch `iter.next` once before the loop (ECMA-262 15.5.5).
        const next_fn_reg = try self.allocRegister();
        try self.emitGetPropKey(next_fn_reg, iter_reg, "next");
        const inner_res = try self.allocRegister();
        const last_kind = try self.allocRegister();
        try self.emitLoadSmallInt(last_kind, 0.0);

        // Consecutive pair `(recv_reg, kind_reg)` for raw `.yield_value` (op.c == 2).
        const recv_reg = try self.allocTopRegister();
        const kind_reg = try self.allocTopRegister();

        // Initial call: `innerResult = next.call(iter, undefined)` (ECMA-262 15.5.5.3 step 7.a.i)
        try self.emitOp(.{ .opcode = .load_undefined, .a = recv_reg });
        try self.emitYieldStarCall1(next_fn_reg, iter_reg, recv_reg, inner_res);
        if (is_async) try self.emitOp(.{ .opcode = .await_value, .a = inner_res, .b = inner_res });

        const check_result_pc = self.ops.items.len;
        try self.emitIsObjectCheck(inner_res);
        const done_reg = try self.allocRegister();
        try self.emitGetPropKey(done_reg, inner_res, "done");
        const done_jump = try self.emitJump(.jump_if_true, done_reg);
        self.freeRegister(done_reg);

        // Not done: sync yields `inner_res` raw; async yields `inner_res.value` without unwrapping.
        if (is_async) {
            const yval_reg = try self.allocRegister();
            try self.emitGetPropKey(yval_reg, inner_res, "value");
            try self.emitOp(.{ .opcode = .yield_value, .a = recv_reg, .b = yval_reg, .c = 2 });
            try self.emitOp(.{ .opcode = .load_undefined, .a = yval_reg });
            self.freeRegister(yval_reg);
        } else {
            try self.emitOp(.{ .opcode = .yield_value, .a = recv_reg, .b = inner_res, .c = 2 });
        }

        // Dispatch resumed `(recv_reg, kind_reg)`: 0=next, 1=throw, 2=return.
        const cmp_reg = try self.allocRegister();
        const code_reg = try self.allocRegister();
        try self.emitLoadSmallInt(code_reg, 0.0);
        try self.emitOp(.{ .opcode = .eq, .a = cmp_reg, .b = kind_reg, .c = code_reg });
        const not_next = try self.emitJump(.jump_if_false, cmp_reg);
        try self.emitLoadSmallInt(last_kind, 0.0);
        try self.emitYieldStarCall1(next_fn_reg, iter_reg, recv_reg, inner_res);
        if (is_async) try self.emitOp(.{ .opcode = .await_value, .a = inner_res, .b = inner_res });
        const back_from_next = try self.emitJump(.jump, 0);
        try self.patchJump(back_from_next, check_result_pc);
        try self.patchJump(not_next, self.ops.items.len);

        try self.emitLoadSmallInt(code_reg, 1.0);
        try self.emitOp(.{ .opcode = .eq, .a = cmp_reg, .b = kind_reg, .c = code_reg });
        const not_throw = try self.emitJump(.jump_if_false, cmp_reg);
        self.freeRegister(cmp_reg);
        self.freeRegister(code_reg);

        // `resume_kind == 1` (`gen.throw(e)`): GetMethod(iter, "throw").
        try self.emitLoadSmallInt(last_kind, 0.0);
        const throw_fn_reg = try self.allocRegister();
        try self.emitGetPropKey(throw_fn_reg, iter_reg, "throw");
        const throw_skip_absent = try self.emitYieldStarMethodCheck(throw_fn_reg);
        // Absent `throw` method: close iterator then throw TypeError.
        if (is_async) {
            const close_res = try self.allocRegister();
            const close_cmp = try self.allocRegister();
            try self.emitOp(.{ .opcode = .iter_close, .a = iter_reg, .b = 3, .c = close_res });
            const undef_r = try self.emitSimple(.load_undefined);
            try self.emitOp(.{ .opcode = .eq, .a = close_cmp, .b = close_res, .c = undef_r });
            self.freeRegister(undef_r);
            const skip_aw = try self.emitJump(.jump_if_true, close_cmp);
            try self.emitOp(.{ .opcode = .await_value, .a = close_res, .b = close_res });
            try self.emitIsObjectCheck(close_res);
            try self.patchJump(skip_aw, self.ops.items.len);
            try self.emitOp(.{ .opcode = .load_undefined, .a = close_res });
            self.freeRegister(close_cmp);
            self.freeRegister(close_res);
        } else {
            try self.emitOp(.{ .opcode = .iter_close, .a = iter_reg, .b = 0 });
        }
        try self.emitOp(.{ .opcode = .throw_value, .a = 0, .b = 1 });
        try self.patchJump(throw_skip_absent, self.ops.items.len);
        try self.emitYieldStarCall1(throw_fn_reg, iter_reg, recv_reg, inner_res);
        if (is_async) try self.emitOp(.{ .opcode = .await_value, .a = inner_res, .b = inner_res });
        self.freeRegister(throw_fn_reg);
        const back_from_throw = try self.emitJump(.jump, 0);
        try self.patchJump(back_from_throw, check_result_pc);

        // `resume_kind == 2` (`gen.return(v)`): GetMethod(iter, "return").
        try self.patchJump(not_throw, self.ops.items.len);
        try self.emitLoadSmallInt(last_kind, 2.0);
        const ret_fn_reg = try self.allocRegister();
        try self.emitGetPropKey(ret_fn_reg, iter_reg, "return");
        const ret_skip_absent = try self.emitYieldStarMethodCheck(ret_fn_reg);
        // Absent `return` method: propagate ReturnCompletion(recv_reg).
        if (is_async) try self.emitOp(.{ .opcode = .await_value, .a = recv_reg, .b = recv_reg });
        try self.emitYieldReturnDispatch(recv_reg);
        try self.patchJump(ret_skip_absent, self.ops.items.len);
        try self.emitYieldStarCall1(ret_fn_reg, iter_reg, recv_reg, inner_res);
        if (is_async) try self.emitOp(.{ .opcode = .await_value, .a = inner_res, .b = inner_res });
        self.freeRegister(ret_fn_reg);
        const back_from_ret = try self.emitJump(.jump, 0);
        try self.patchJump(back_from_ret, check_result_pc);

        // Loop exit (`done` is truthy): read `innerResult.value` once.
        try self.patchJump(done_jump, self.ops.items.len);
        const out_reg = try self.allocRegister();
        try self.emitGetPropKey(out_reg, inner_res, "value");
        const d_cmp = try self.allocRegister();
        const d_code = try self.allocRegister();
        try self.emitLoadSmallInt(d_code, 2.0);
        try self.emitOp(.{ .opcode = .eq, .a = d_cmp, .b = last_kind, .c = d_code });
        const normal_done = try self.emitJump(.jump_if_false, d_cmp);
        self.freeRegister(d_code);
        self.freeRegister(d_cmp);
        if (is_async) try self.emitOp(.{ .opcode = .await_value, .a = out_reg, .b = out_reg });
        try self.emitYieldReturnDispatch(out_reg);
        try self.patchJump(normal_done, self.ops.items.len);

        // Release internal registers (keep `out_reg`!).
        try self.emitOp(.{ .opcode = .load_undefined, .a = kind_reg });
        try self.emitOp(.{ .opcode = .load_undefined, .a = recv_reg });
        try self.emitOp(.{ .opcode = .load_undefined, .a = inner_res });
        try self.emitOp(.{ .opcode = .load_undefined, .a = next_fn_reg });
        try self.emitOp(.{ .opcode = .load_undefined, .a = iter_reg });
        return out_reg;
    }

    fn emitIdentifier(self: *BytecodeEmitter, name: []const u8) !u8 {
        if (std.mem.eql(u8, name, "arguments") and self.resolveBinding("arguments") == null) {
            // Prologue materializes a single per-call `arguments` object into env;
            // arrows inherit it lexically via the same load_global lookup.
            const destination = try self.allocRegister();
            try self.emitLoadGlobalKey(destination, name);
            return destination;
        }
        if (self.resolveBinding(name)) |b| {
            if (!b.initialized) {
                return self.emitTdzRefError(name);
            }
            const destination = try self.allocRegister();
            if (b.captured) {
                try self.emitLoadGlobalKey(destination, name);
            } else {
                try self.emitOp(.{ .opcode = .load_local, .a = destination, .b = try small(b.slot) });
            }
            return destination;
        }
        const destination = try self.allocRegister();
        try self.emitLoadGlobalKey(destination, name);
        return destination;
    }

    fn emitEffectExpression(self: *BytecodeEmitter, expression: *const zparser.Node) anyerror!void {
        const cur = unwrapParen(expression);
        if (cur.data == .unary) {
            const unary = cur.data.unary;
            if (unary.op == .post_inc or unary.op == .post_dec or unary.op == .pre_inc or unary.op == .pre_dec) {
                if (self.getLocalSlot(unary.operand)) |local_slot| {
                    const unwrap = unwrapParen(unary.operand);
                    const is_const = if (unwrap.data == .identifier)
                        (if (self.resolveBinding(unwrap.data.identifier)) |b| b.kind == .@"const" else false)
                    else
                        false;
                    if (!is_const) {
                        const is_inc = (unary.op == .post_inc or unary.op == .pre_inc);
                        const is_known_num = if (unwrap.data == .identifier)
                            (if (self.resolveBinding(unwrap.data.identifier)) |b| b.known_number else false)
                        else
                            false;
                        if (is_known_num) {
                            if (self.addConstant(.{ .number = 1.0 })) |one_idx| {
                                const super_op: codeblock.Opcode = if (is_inc) .add_local_const else .sub_local_const;
                                try self.emitOp(.{ .opcode = super_op, .a = local_slot, .b = local_slot, .c = one_idx });
                                return;
                            } else |_| {}
                        }
                        const old_reg = try self.allocRegister();
                        try self.emitOp(.{ .opcode = .update_step, .a = old_reg, .b = local_slot, .c = @intFromBool(is_inc) });
                        self.freeRegister(old_reg);
                        return;
                    }
                }
            }
        }
        const reg = try self.emitExpression(expression);
        self.freeRegister(reg);
    }

    fn isGuaranteedNumberExpr(node: *const zparser.Node) bool {
        const cur = unwrapParen(node);
        return switch (cur.data) {
            .number_literal => true,
            .unary => |u| switch (u.op) {
                .plus, .minus, .bitnot => isGuaranteedNumberExpr(u.operand),
                else => false,
            },
            .binary => |b| switch (b.op) {
                .sub, .mul, .div, .mod, .pow, .bitand, .bitor, .bitxor, .shl, .shr, .ushr => isGuaranteedNumberExpr(b.left) or isGuaranteedNumberExpr(b.right),
                .add => isGuaranteedNumberExpr(b.left) and isGuaranteedNumberExpr(b.right),
                else => false,
            },
            .member => |m| !m.computed and m.property.data == .identifier and std.mem.eql(u8, m.property.data.identifier, "length"),
            else => false,
        };
    }

    fn emitReadOperand(self: *BytecodeEmitter, node: *const zparser.Node) anyerror!u8 {
        if (self.getLocalSlot(node)) |slot| return slot;
        return self.emitExpression(node);
    }

    fn emitUnary(self: *BytecodeEmitter, unary: anytype) anyerror!u8 {
        switch (unary.op) {
            .plus => {
                const operand = try self.emitReadOperand(unary.operand);
                const destination = try self.allocRegister();
                try self.emitOp(.{ .opcode = .to_number, .a = destination, .b = operand });
                self.freeRegister(operand);
                return destination;
            },
            .minus => {
                const operand = try self.emitReadOperand(unary.operand);
                const destination = try self.allocRegister();
                try self.emitOp(.{ .opcode = .neg, .a = destination, .b = operand });
                self.freeRegister(operand);
                return destination;
            },
            .not => {
                const operand = try self.emitReadOperand(unary.operand);
                const destination = try self.allocRegister();
                try self.emitOp(.{ .opcode = .not, .a = destination, .b = operand });
                self.freeRegister(operand);
                return destination;
            },
            .bitnot => {
                const operand = try self.emitReadOperand(unary.operand);
                const destination = try self.allocRegister();
                try self.emitOp(.{ .opcode = .not_bits, .a = destination, .b = operand });
                self.freeRegister(operand);
                return destination;
            },
            .void_op => {
                const operand = try self.emitExpression(unary.operand);
                try self.emitOp(.{ .opcode = .load_undefined, .a = operand });
                return operand;
            },
            .delete => return self.emitDelete(unary.operand),
            .typeof => {
                const unwrap = unwrapParen(unary.operand);
                if (unwrap.data == .identifier) {
                    const name = unwrap.data.identifier;
                    if (self.resolveBinding(name)) |b| {
                        if (!b.initialized) return self.emitTdzRefError(name);
                    } else {
                        if (std.mem.eql(u8, name, "arguments")) {
                            if (self.scope.flags.is_arrow) return error.UnsupportedSyntax;
                            if (!self.is_script and !self.is_module) {
                                const arg_reg = try self.allocRegister();
                                try self.emitOp(.{ .opcode = .load_arguments, .a = arg_reg });
                                const destination = try self.allocRegister();
                                try self.emitOp(.{ .opcode = .typeof, .a = destination, .b = arg_reg });
                                self.freeRegister(arg_reg);
                                return destination;
                            }
                        }
                        const name_const = try self.addConstantWide(.{ .property_key = name });
                        const destination = try self.allocRegister();
                        try self.emitOpWide(.typeof_global, destination, name_const, 0);
                        return destination;
                    }
                }
                const operand = try self.emitReadOperand(unary.operand);
                const destination = try self.allocRegister();
                try self.emitOp(.{ .opcode = .typeof, .a = destination, .b = operand });
                self.freeRegister(operand);
                return destination;
            },
            .post_inc, .post_dec, .pre_inc, .pre_dec => {
                const op_unwrap = unwrapParen(unary.operand);
                const is_inc = (unary.op == .post_inc or unary.op == .pre_inc);
                const is_post = (unary.op == .post_inc or unary.op == .post_dec);
                if (op_unwrap.data == .member) {
                    const m = op_unwrap.data.member;
                    if (m.optional) return error.UnsupportedSyntax;
                    if (m.object.data == .super_expr) {
                        const key_reg = try self.emitSuperKeyReg(m);
                        const old_reg = try self.allocRegister();
                        try self.emitOp(.{ .opcode = .super_get_prop, .a = old_reg, .b = key_reg });
                        const num_reg = try self.allocRegister();
                        const new_reg = old_reg;
                        try self.emitOp(.{ .opcode = .update_step, .a = num_reg, .b = new_reg, .c = @intFromBool(is_inc) });
                        try self.emitOp(.{ .opcode = .super_set_prop, .a = key_reg, .b = new_reg, .c = @intFromBool(self.scope.flags.is_strict) });
                        self.freeRegister(key_reg);
                        const ret = if (is_post) num_reg else new_reg;
                        self.freeRegister(if (ret == num_reg) new_reg else num_reg);
                        return ret;
                    }
                    var obj_reg = try self.emitExpression(m.object);
                    if (obj_reg < self.scope.local_count) {
                        const tmp = try self.allocRegister();
                        try self.emitOp(.{ .opcode = .load_local, .a = tmp, .b = obj_reg });
                        obj_reg = tmp;
                    }
                    const old_reg = try self.allocRegister();
                    var key_const: u8 = 0;
                    var key_reg: ?u8 = null;
                    var is_priv = false;
                    if (!m.computed) {
                        if (m.property.data != .identifier) return error.UnsupportedSyntax;
                        const prop_name = m.property.data.identifier;
                        is_priv = prop_name.len > 0 and prop_name[0] == '#';
                        if (is_priv) {
                            key_const = try self.addConstant(.{ .property_key = prop_name });
                            try self.emitOp(.{ .opcode = .get_private, .a = old_reg, .b = obj_reg, .c = key_const });
                        } else {
                            try self.emitGetPropKey(old_reg, obj_reg, prop_name);
                        }
                    } else {
                        var kr = try self.emitExpression(m.property);
                        if (kr < self.scope.local_count) {
                            const tmp = try self.allocRegister();
                            try self.emitOp(.{ .opcode = .load_local, .a = tmp, .b = kr });
                            kr = tmp;
                        }
                        try self.emitOp(.{ .opcode = .to_prop_key, .a = kr, .b = obj_reg });
                        try self.emitOp(.{ .opcode = .get_elem, .a = old_reg, .b = obj_reg, .c = kr });
                        key_reg = kr;
                    }
                    const num_reg = try self.allocRegister();
                    const new_reg = old_reg;
                    try self.emitOp(.{ .opcode = .update_step, .a = num_reg, .b = new_reg, .c = @intFromBool(is_inc) });
                    if (key_reg) |kr| {
                        try self.emitOp(.{ .opcode = .set_elem, .a = obj_reg, .b = kr, .c = new_reg });
                        self.freeRegister(kr);
                    } else if (is_priv) {
                        try self.emitOp(.{ .opcode = .set_private, .a = obj_reg, .b = new_reg, .c = key_const });
                    } else {
                        try self.emitSetPropKey(obj_reg, m.property.data.identifier, new_reg);
                    }
                    self.freeRegister(obj_reg);
                    const ret = if (is_post) num_reg else new_reg;
                    self.freeRegister(if (ret == num_reg) new_reg else num_reg);
                    return ret;
                }
                if (op_unwrap.data != .identifier) return error.UnsupportedSyntax;
                const name = op_unwrap.data.identifier;
                if (self.resolveBinding(name)) |b| {
                    if (!b.initialized) return self.emitTdzRefError(name);
                    if (b.kind == .@"const") {
                        const old_reg = try self.emitIdentifier(name);
                        const one_reg = try self.emitConstant(.{ .number = 1.0 });
                        const new_reg = try self.allocRegister();
                        const opcode: codeblock.Opcode = if (is_inc) .add_num else .sub_num;
                        try self.emitOp(.{ .opcode = opcode, .a = new_reg, .b = old_reg, .c = one_reg });
                        self.freeRegister(one_reg);
                        self.freeRegister(old_reg);
                        try self.emitConstAssignTypeError();
                        return new_reg;
                    }
                }
                if (self.getLocalSlot(op_unwrap)) |local_slot| {
                    const dst = try self.allocRegister();
                    try self.emitOp(.{ .opcode = .update_step, .a = dst, .b = local_slot, .c = @intFromBool(is_inc) });
                    if (!is_post) {
                        try self.emitOp(.{ .opcode = .load_local, .a = dst, .b = local_slot });
                    }
                    return dst;
                }
                const old_reg = try self.emitIdentifier(name);
                const num_reg = try self.allocRegister();
                try self.emitOp(.{ .opcode = .update_step, .a = num_reg, .b = old_reg, .c = @intFromBool(is_inc) });
                try self.emitStore(name, old_reg);
                const ret = if (is_post) num_reg else old_reg;
                self.freeRegister(if (ret == num_reg) old_reg else num_reg);
                return ret;
            },
        }
    }

    fn getLocalSlot(self: *BytecodeEmitter, node: *const zparser.Node) ?u8 {
        const unwrap = unwrapParen(node);
        if (unwrap.data == .identifier) {
            const name = unwrap.data.identifier;
            if (self.resolveBinding(name)) |b| {
                if (!b.initialized or b.captured) return null;
                return small(b.slot) catch null;
            }
        }
        return null;
    }

    fn emitBinary(self: *BytecodeEmitter, binary: anytype) anyerror!u8 {
        if (self.getLocalSlot(binary.left)) |local_slot| {
            if (asConstant(binary.right)) |const_val| {
                const super_opcode: ?codeblock.Opcode = switch (binary.op) {
                    .add => .add_local_const,
                    .sub => .sub_local_const,
                    .lt => .lt_local_const,
                    .gt => .gt_local_const,
                    .le => .le_local_const,
                    .ge => .ge_local_const,
                    .eqeqeq => .eq_local_const,
                    else => null,
                };
                if (super_opcode) |opc| {
                    if (self.addConstant(const_val)) |const_idx| {
                        const destination = try self.allocRegister();
                        try self.emitOp(.{ .opcode = opc, .a = destination, .b = local_slot, .c = const_idx });
                        return destination;
                    } else |_| {}
                }
            }
        } else if (self.getLocalSlot(binary.right)) |local_slot| {
            if (binary.op == .eqeqeq) {
                if (asConstant(binary.left)) |const_val| {
                    if (self.addConstant(const_val)) |const_idx| {
                        const destination = try self.allocRegister();
                        try self.emitOp(.{ .opcode = .eq_local_const, .a = destination, .b = local_slot, .c = const_idx });
                        return destination;
                    } else |_| {}
                }
            }
        } else if (binary.op == .add or binary.op == .sub) {
            if (asConstant(binary.right)) |const_val| {
                if (const_val == .number) {
                    if (self.addConstant(const_val)) |const_idx| {
                        const left = try self.emitReadOperand(binary.left);
                        const destination = try self.allocRegister();
                        const opc: codeblock.Opcode = if (binary.op == .add) .add_local_const else .sub_local_const;
                        try self.emitOp(.{ .opcode = opc, .a = destination, .b = left, .c = const_idx });
                        self.freeRegister(left);
                        return destination;
                    } else |_| {}
                }
            }
        }

        const opcode: codeblock.Opcode = switch (binary.op) {
            .add => .add,
            .sub => .sub_num,
            .mul => .mul_num,
            .div => .div_num,
            .mod => .mod_num,
            .pow => .pow_num,
            .lt => .lt_num,
            .gt => .gt_num,
            .le => .le_num,
            .ge => .ge_num,
            .eq => .loose_eq,
            .ne => .loose_ne,
            .eqeqeq => .eq,
            .noteqeq => .ne,
            .bitand => .and_bits,
            .bitor => .or_bits,
            .bitxor => .xor_bits,
            .shl => .shl,
            .shr => .shr,
            .ushr => .ushr,
            .instanceof => .instanceof_op,
            .in => blk: {
                if (binary.left.data == .identifier and binary.left.data.identifier.len > 0 and binary.left.data.identifier[0] == '#') {
                    const obj_reg = try self.emitReadOperand(binary.right);
                    const key_const = try self.addConstant(.{ .property_key = binary.left.data.identifier });
                    const dst = try self.allocRegister();
                    try self.emitOp(.{ .opcode = .in_private, .a = dst, .b = obj_reg, .c = key_const });
                    self.freeRegister(obj_reg);
                    return dst;
                }
                break :blk .in_op;
            },
        };
        const rhs_mutates = exprMayMutateLocal(binary.right);
        var left = if (!rhs_mutates)
            try self.emitReadOperand(binary.left)
        else
            try self.emitExpression(binary.left);
        if (rhs_mutates and left < self.scope.local_count) {
            const tmp = try self.allocRegister();
            try self.emitOp(.{ .opcode = .load_local, .a = tmp, .b = left });
            left = tmp;
        }
        const right = try self.emitReadOperand(binary.right);
        const destination = try self.allocRegister();
        try self.emitOp(.{ .opcode = opcode, .a = destination, .b = left, .c = right });
        self.freeRegister(right);
        self.freeRegister(left);
        return destination;
    }

    fn emitConditional(self: *BytecodeEmitter, conditional: anytype) anyerror!u8 {
        const destination = try self.allocRegister();
        const condition = try self.emitExpression(conditional.test_expr);
        const false_jump = try self.emitJump(.jump_if_false, condition);
        self.freeRegister(condition);
        const consequent = try self.emitExpression(conditional.consequent);
        try self.emitOp(.{ .opcode = .move, .a = destination, .b = consequent });
        self.freeRegister(consequent);
        const end_jump = try self.emitJump(.jump, 0);
        try self.patchJump(false_jump, self.ops.items.len);
        const alternate = try self.emitExpression(conditional.alternate);
        try self.emitOp(.{ .opcode = .move, .a = destination, .b = alternate });
        self.freeRegister(alternate);
        try self.patchJump(end_jump, self.ops.items.len);
        return destination;
    }

    fn emitLogical(self: *BytecodeEmitter, logical: anytype) anyerror!u8 {
        const destination = try self.allocRegister();
        const left = try self.emitExpression(logical.left);
        try self.emitOp(.{ .opcode = .move, .a = destination, .b = left });
        self.freeRegister(left);

        const jump_opcode: codeblock.Opcode = switch (logical.op) {
            .and_op => .jump_if_false,
            .or_op => .jump_if_true,
            .nullish => .jump_if_not_nullish,
        };
        const jump = try self.emitJump(jump_opcode, destination);

        const right = try self.emitExpression(logical.right);
        try self.emitOp(.{ .opcode = .move, .a = destination, .b = right });
        self.freeRegister(right);

        try self.patchJump(jump, self.ops.items.len);
        return destination;
    }

    fn isRegisterDefOpcode(opcode: codeblock.Opcode) bool {
        return switch (opcode) {
            .load_const,
            .load_local,
            .load_global,
            .load_undefined,
            .load_null,
            .load_true,
            .load_false,
            .load_this,
            .move,
            .neg,
            .not,
            .not_bits,
            .typeof,
            .add,
            .sub_num,
            .mul_num,
            .div_num,
            .mod_num,
            .pow_num,
            .lt_num,
            .gt_num,
            .le_num,
            .ge_num,
            .eq,
            .ne,
            .loose_eq,
            .loose_ne,
            .typeof_global,
            .and_bits,
            .or_bits,
            .xor_bits,
            .shl,
            .shr,
            .ushr,
            .call,
            .call_global,
            .new_value,
            .new_object,
            .new_array,
            .get_prop,
            .get_elem,
            .make_closure,
            .iter_init,
            .iter_next,
            .add_local_const,
            .sub_local_const,
            .lt_local_const,
            .gt_local_const,
            .le_local_const,
            .ge_local_const,
            .eq_local_const,
            .get_elem_const,
            => true,
            else => false,
        };
    }

    /// ECMA-262 15.10 HasCallInTailPosition: emits a return from a tail-position
    /// expression, propagating tail position through parens, sequences,
    /// conditionals, and logical right-hand operands, and lowering eligible
    /// calls to `.tail_call` / `.tail_call_global`.
    fn emitTailReturn(self: *BytecodeEmitter, expression: *const zparser.Node) anyerror!void {
        switch (expression.data) {
            .paren => |inner| return self.emitTailReturn(inner),
            .sequence => |items| {
                if (items.len == 0) {
                    try self.emitOp(.{ .opcode = .return_undefined });
                    return;
                }
                for (items[0 .. items.len - 1]) |item| {
                    try self.emitEffectExpression(item);
                }
                return self.emitTailReturn(items[items.len - 1]);
            },
            .conditional => |c| {
                const cond = try self.emitExpression(c.test_expr);
                const false_jump = try self.emitJump(.jump_if_false, cond);
                self.freeRegister(cond);
                try self.emitTailReturn(c.consequent);
                try self.patchJump(false_jump, self.ops.items.len);
                return self.emitTailReturn(c.alternate);
            },
            .logical => |l| {
                const left_reg = try self.emitExpression(l.left);
                const short_op: codeblock.Opcode = switch (l.op) {
                    .and_op => .jump_if_false,
                    .or_op => .jump_if_true,
                    .nullish => .jump_if_not_nullish,
                };
                const short_jump = try self.emitJump(short_op, left_reg);
                try self.emitTailReturn(l.right);
                try self.patchJump(short_jump, self.ops.items.len);
                try self.emitOp(.{ .opcode = .return_value, .a = left_reg });
                self.freeRegister(left_reg);
            },
            .tagged_template => |tt| {
                const reg = try self.emitTaggedTemplateImpl(expression, tt, true);
                self.freeRegister(reg);
                return;
            },
            .call => |call| {
                const unwrapped = unwrapParen(call.callee);
                if (!call.optional and unwrapped.data != .super_expr and !(unwrapped.data == .identifier and std.mem.eql(u8, unwrapped.data.identifier, "eval"))) {
                    const reg = try self.emitCallImpl(call, true);
                    self.freeRegister(reg);
                    return;
                }
                const register = try self.emitReadOperand(expression);
                try self.emitOp(.{ .opcode = .return_value, .a = register });
                self.freeRegister(register);
            },
            else => {
                const register = try self.emitReadOperand(expression);
                try self.emitOp(.{ .opcode = .return_value, .a = register });
                self.freeRegister(register);
            },
        }
    }

    fn emitCall(self: *BytecodeEmitter, call: anytype) anyerror!u8 {
        return self.emitCallImpl(call, false);
    }

    fn emitCallImpl(self: *BytecodeEmitter, call: anytype, is_tail: bool) anyerror!u8 {
        if (call.optional) return error.UnsupportedSyntax;
        try self.emitFlushScriptTopLevelVars();
        var this_reg: ?u8 = null;
        const unwrapped = unwrapParen(call.callee);
        if (unwrapped.data == .identifier and std.mem.eql(u8, unwrapped.data.identifier, "eval")) {
            const callee_reg = try self.emitIdentifier("eval");
            const args_arr = try self.allocRegister();
            try self.emitOp(.{ .opcode = .new_array, .a = args_arr, .b = 0 });
            for (call.args) |arg| {
                if (arg.data == .spread) {
                    const sp_reg = try self.emitExpression(arg.data.spread);
                    try self.emitOp(.{ .opcode = .array_push_spread, .a = args_arr, .b = sp_reg });
                    self.freeRegister(sp_reg);
                } else {
                    const v_reg = try self.emitExpression(arg);
                    try self.emitOp(.{ .opcode = .array_push, .a = args_arr, .b = v_reg });
                    self.freeRegister(v_reg);
                }
            }
            const dst = try self.allocRegister();
            try self.emitOp(.{ .opcode = .direct_eval, .a = dst, .b = args_arr, .c = callee_reg });
            self.freeRegister(args_arr);
            self.freeRegister(callee_reg);
            return dst;
        }
        if (unwrapped.data == .super_expr) {
            var has_spread = false;
            for (call.args) |arg| {
                if (arg.data == .spread) {
                    has_spread = true;
                    break;
                }
            }
            if (has_spread) {
                const args_arr = try self.allocTopRegister();
                try self.emitOp(.{ .opcode = .new_array, .a = args_arr, .b = 0 });
                for (call.args) |arg| {
                    if (arg.data == .spread) {
                        const sp_reg = try self.emitExpression(arg.data.spread);
                        try self.emitOp(.{ .opcode = .array_push_spread, .a = args_arr, .b = sp_reg });
                        self.freeRegister(sp_reg);
                    } else {
                        const v_reg = try self.emitExpression(arg);
                        try self.emitOp(.{ .opcode = .array_push, .a = args_arr, .b = v_reg });
                        self.freeRegister(v_reg);
                    }
                }
                try self.emitOp(.{ .opcode = .super_call, .a = args_arr, .b = args_arr, .c = 255 });
                return args_arr;
            }
            if (call.args.len >= 255) return error.TooManyRegisters;
            const argument_slots: u16 = @intCast(call.args.len);
            const arg_count: u8 = @intCast(argument_slots);
            const arg_base = self.next_register;
            self.next_register = arg_base + argument_slots;
            self.max_register = @max(self.max_register, self.next_register);
            for (call.args, 0..) |arg, idx| {
                const target_slot = try small(arg_base + @as(u16, @intCast(idx)));
                const v = try self.emitExpression(arg);
                if (v != target_slot) {
                    try self.emitOp(.{ .opcode = .move, .a = target_slot, .b = v });
                    self.freeRegister(v);
                }
            }
            for (0..argument_slots) |i| self.freeRegister(@intCast(arg_base + argument_slots - 1 - i));
            const dst = try self.allocTopRegister();
            try self.emitOp(.{ .opcode = .super_call, .a = dst, .b = try small(arg_base), .c = arg_count });
            return dst;
        }
        var global_call_name: ?[]const u8 = null;
        var callee = if (unwrapped.data == .member) blk: {
            const m = unwrapped.data.member;
            if (m.optional) return error.UnsupportedSyntax;
            if (m.object.data == .super_expr) {
                const key_reg = try self.emitSuperKeyReg(m);
                const tr = try self.allocTopRegister();
                try self.emitOp(.{ .opcode = .load_this, .a = tr });
                this_reg = tr;
                const dst = try self.allocTopRegister();
                try self.emitOp(.{ .opcode = .super_get_prop, .a = dst, .b = key_reg });
                self.freeRegister(key_reg);
                break :blk dst;
            }
            const obj_reg = try self.emitExpression(m.object);
            this_reg = obj_reg;
            const dst = try self.allocTopRegister();
            if (!m.computed) {
                if (m.property.data != .identifier) return error.UnsupportedSyntax;
                const prop_name = m.property.data.identifier;
                if (prop_name.len > 0 and prop_name[0] == '#') {
                    const key_const = try self.addConstant(.{ .property_key = prop_name });
                    try self.emitOp(.{ .opcode = .get_private, .a = dst, .b = obj_reg, .c = key_const });
                } else {
                    try self.emitGetPropKey(dst, obj_reg, prop_name);
                }
            } else if (asIntegerIndex(m.property)) |num| {
                if (self.constants.items.len < std.math.maxInt(u8)) {
                    const const_idx = try self.addConstant(.{ .number = num });
                    try self.emitOp(.{ .opcode = .get_elem_const, .a = dst, .b = obj_reg, .c = const_idx });
                } else {
                    const key_reg = try self.emitExpression(m.property);
                    try self.emitOp(.{ .opcode = .get_elem, .a = dst, .b = obj_reg, .c = key_reg });
                    self.freeRegister(key_reg);
                }
            } else {
                const key_reg = try self.emitExpression(m.property);
                try self.emitOp(.{ .opcode = .get_elem, .a = dst, .b = obj_reg, .c = key_reg });
                self.freeRegister(key_reg);
            }
            break :blk dst;
        } else if (unwrapped.data == .identifier) blk: {
            const name = unwrapped.data.identifier;
            if (self.resolveBinding(name)) |b| {
                if (!b.initialized) {
                    break :blk try self.emitTdzRefError(name);
                }
                if (b.captured) {
                    global_call_name = name;
                    break :blk try self.allocTopRegister();
                }
                break :blk try self.emitExpression(call.callee);
            }
            if (std.mem.eql(u8, name, "arguments")) {
                const dst = try self.allocTopRegister();
                try self.emitOp(.{ .opcode = .load_arguments, .a = dst });
                break :blk dst;
            }
            global_call_name = name;
            break :blk try self.allocTopRegister();
        } else try self.emitExpression(call.callee);
        if (self.next_register != @as(u16, callee) + 1) {
            const top = try self.allocTopRegister();
            try self.emitOp(.{ .opcode = .move, .a = top, .b = callee });
            self.freeRegister(callee);
            callee = top;
        }
        var has_spread = false;
        for (call.args) |arg| {
            if (arg.data == .spread) {
                has_spread = true;
                break;
            }
        }
        if (has_spread) {
            if (global_call_name) |gname| {
                try self.emitLoadGlobalKey(callee, gname);
                global_call_name = null;
            }
            const args_arr = try self.allocTopRegister();
            try self.emitOp(.{ .opcode = .new_array, .a = args_arr, .b = 0 });
            for (call.args) |arg| {
                if (arg.data == .spread) {
                    const sp_reg = try self.emitExpression(arg.data.spread);
                    try self.emitOp(.{ .opcode = .array_push_spread, .a = args_arr, .b = sp_reg });
                    self.freeRegister(sp_reg);
                } else {
                    const v_reg = try self.emitExpression(arg);
                    try self.emitOp(.{ .opcode = .array_push, .a = args_arr, .b = v_reg });
                    self.freeRegister(v_reg);
                }
            }
            const slot = std.math.cast(u16, self.call_sites.items.len) orelse return error.UnsupportedSyntax;
            try self.call_sites.append(self.allocator, .{ .arg_count = 0, .this_reg = this_reg, .global_name = global_call_name });
            try self.emitOpWide(.call_spread, callee, callee, slot);
            self.freeRegister(args_arr);
            if (this_reg) |r| {
                if (r >= self.scope.local_count) {
                    try self.emitOp(.{ .opcode = .load_undefined, .a = r });
                }
                self.freeRegister(r);
            }
            if (is_tail) {
                try self.emitOp(.{ .opcode = .return_value, .a = callee });
            }
            return callee;
        }
        const argument_slots: u16 = std.math.cast(u16, call.args.len) orelse return error.TooManyRegisters;
        const arg_count = try small(argument_slots);
        const arg_base = self.next_register;
        self.next_register += argument_slots;
        self.max_register = @max(self.max_register, self.next_register);
        for (call.args, 0..) |argument, index| {
            const target_slot = try small(arg_base + @as(u16, @intCast(index)));
            const value = try self.emitExpression(argument);
            if (value == target_slot) {
                // Already in target slot
            } else if (isSingleDefExpr(argument) and value >= self.scope.local_count and self.ops.items.len > 0 and self.ops.items[self.ops.items.len - 1].a == value and isRegisterDefOpcode(self.ops.items[self.ops.items.len - 1].opcode)) {
                self.ops.items[self.ops.items.len - 1].a = target_slot;
                self.freeRegister(value);
            } else {
                try self.emitOp(.{ .opcode = .move, .a = target_slot, .b = value });
                self.freeRegister(value);
            }
        }
        for (0..argument_slots) |i| self.freeRegister(@intCast(arg_base + argument_slots - 1 - i));
        const destination = callee;
        const slot = std.math.cast(u16, self.call_sites.items.len) orelse return error.UnsupportedSyntax;
        try self.call_sites.append(self.allocator, .{ .arg_count = arg_count, .this_reg = this_reg, .global_name = global_call_name });
        const call_op: codeblock.Opcode = if (is_tail)
            (if (global_call_name != null) .tail_call_global else .tail_call)
        else
            (if (global_call_name != null) .call_global else .call);
        try self.emitOpWide(call_op, destination, callee, slot);
        if (this_reg) |r| {
            if (r >= self.scope.local_count) {
                try self.emitOp(.{ .opcode = .load_undefined, .a = r });
            }
            self.freeRegister(r);
        }
        return destination;
    }

    fn emitNewExpr(self: *BytecodeEmitter, ne: anytype) anyerror!u8 {
        const args_slice = ne.args orelse &.{};
        var has_spread = false;
        for (args_slice) |arg| {
            if (arg.data == .spread) {
                has_spread = true;
                break;
            }
        }
        if (has_spread) {
            const callee_val = try self.emitReadOperand(ne.callee);
            const args_arr = try self.allocRegister();
            try self.emitOp(.{ .opcode = .new_array, .a = args_arr, .b = 0 });
            for (args_slice) |arg| {
                if (arg.data == .spread) {
                    const sp_reg = try self.emitExpression(arg.data.spread);
                    try self.emitOp(.{ .opcode = .array_push_spread, .a = args_arr, .b = sp_reg });
                    self.freeRegister(sp_reg);
                } else {
                    const v_reg = try self.emitExpression(arg);
                    try self.emitOp(.{ .opcode = .array_push, .a = args_arr, .b = v_reg });
                    self.freeRegister(v_reg);
                }
            }
            const dst = try self.allocRegister();
            try self.emitOp(.{ .opcode = .new_spread, .a = dst, .b = callee_val, .c = args_arr });
            self.freeRegister(args_arr);
            self.freeRegister(callee_val);
            return dst;
        }
        const argument_slots: u16 = std.math.cast(u16, args_slice.len) orelse return error.TooManyRegisters;
        const arg_count = try small(argument_slots);
        const callee_val = try self.emitReadOperand(ne.callee);
        const base_slot = self.next_register;
        const callee_slot = try small(base_slot);
        self.next_register = base_slot + 1 + argument_slots;
        self.max_register = @max(self.max_register, self.next_register);
        if (callee_val != callee_slot) {
            try self.emitOp(.{ .opcode = .move, .a = callee_slot, .b = callee_val });
        }
        for (args_slice, 0..) |argument, index| {
            const target_slot = try small(base_slot + 1 + @as(u16, @intCast(index)));
            const value = try self.emitExpression(argument);
            if (value == target_slot) {
                // Already in target slot
            } else if (isSingleDefExpr(argument) and value >= self.scope.local_count and self.ops.items.len > 0 and self.ops.items[self.ops.items.len - 1].a == value and isRegisterDefOpcode(self.ops.items[self.ops.items.len - 1].opcode)) {
                self.ops.items[self.ops.items.len - 1].a = target_slot;
                self.freeRegister(value);
            } else {
                try self.emitOp(.{ .opcode = .move, .a = target_slot, .b = value });
                self.freeRegister(value);
            }
        }
        for (0..argument_slots) |i| self.freeRegister(@intCast(base_slot + 1 + argument_slots - 1 - i));
        self.freeRegister(callee_val);
        try self.emitOp(.{ .opcode = .new_value, .a = callee_slot, .b = callee_slot, .c = arg_count });
        return callee_slot;
    }

    fn emitObjectLiteral(self: *BytecodeEmitter, items: anytype) anyerror!u8 {
        const dst = try self.allocRegister();
        try self.emitObjectLiteralInto(items, dst);
        return dst;
    }

    fn emitAssignTarget(self: *BytecodeEmitter, target: *const zparser.Node, src_reg: u8) anyerror!void {
        const cur = unwrapParen(target);
        switch (cur.data) {
            .identifier => |name| {
                try self.emitStore(name, src_reg);
            },
            .member => |m| {
                if (m.optional) return error.UnsupportedSyntax;
                if (m.object.data == .super_expr) {
                    const key_reg = try self.emitSuperKeyReg(m);
                    try self.emitOp(.{ .opcode = .super_set_prop, .a = key_reg, .b = src_reg, .c = @intFromBool(self.scope.flags.is_strict) });
                    self.freeRegister(key_reg);
                    return;
                }
                const obj_reg = try self.emitExpression(m.object);
                if (!m.computed and m.property.data == .identifier) {
                    const prop_name = m.property.data.identifier;
                    if (prop_name.len > 0 and prop_name[0] == '#') {
                        const key_const = try self.addConstant(.{ .property_key = prop_name });
                        try self.emitOp(.{ .opcode = .set_private, .a = obj_reg, .b = src_reg, .c = key_const });
                    } else {
                        try self.emitSetPropKey(obj_reg, prop_name, src_reg);
                    }
                } else {
                    const key_reg = try self.emitExpression(m.property);
                    try self.emitOp(.{ .opcode = .to_prop_key, .a = key_reg, .b = obj_reg });
                    try self.emitOp(.{ .opcode = .set_elem, .a = obj_reg, .b = key_reg, .c = src_reg });
                    self.freeRegister(key_reg);
                }
                self.freeRegister(obj_reg);
            },
            .assignment => |a| {
                if (a.op != .assign) return error.UnsupportedSyntax;
                const tmp = try self.allocRegister();
                if (src_reg != tmp) try self.emitOp(.{ .opcode = .move, .a = tmp, .b = src_reg });
                const target_name: ?[]const u8 = if (unwrapParen(a.target).data == .identifier) unwrapParen(a.target).data.identifier else null;
                try self.emitDefaultIfUndefinedNamed(tmp, a.value, target_name);
                try self.emitAssignTarget(a.target, tmp);
                try self.emitOp(.{ .opcode = .load_undefined, .a = tmp });
                self.freeRegister(tmp);
            },
            .array_literal => |items| {
                const iter_reg = try self.allocRegister();
                try self.emitOp(.{ .opcode = .iter_init, .a = iter_reg, .b = src_reg });
                const done_reg = try self.allocRegister();
                try self.emitOp(.{ .opcode = .load_false, .a = done_reg });
                const err_val_reg = try self.allocRegister();
                const try_start: u32 = @intCast(self.ops.items.len);
                {
                    try self.iter_close_stack.append(self.allocator, .{ .iter_reg = iter_reg, .done_reg = done_reg });
                    defer _ = self.iter_close_stack.pop();

                    for (items) |maybe_el| {
                        const el = maybe_el orelse {
                            const skip_reg = try self.allocRegister();
                            try self.emitIterDestrStep(iter_reg, done_reg, skip_reg);
                            try self.emitOp(.{ .opcode = .load_undefined, .a = skip_reg });
                            self.freeRegister(skip_reg);
                            continue;
                        };
                        if (el.data == .spread) {
                            const st = unwrapParen(el.data.spread);
                            if (st.data == .member and st.data.member.computed and !st.data.member.optional and st.data.member.object.data != .super_expr) {
                                const m = st.data.member;
                                const obj_reg = try self.emitExpression(m.object);
                                const key_reg = try self.emitExpression(m.property);
                                try self.emitOp(.{ .opcode = .to_prop_key, .a = key_reg, .b = obj_reg });
                                const rest_reg = try self.allocRegister();
                                try self.emitIterDestrRest(iter_reg, done_reg, rest_reg);
                                try self.emitOp(.{ .opcode = .set_elem, .a = obj_reg, .b = key_reg, .c = rest_reg });
                                try self.emitOp(.{ .opcode = .load_undefined, .a = rest_reg });
                                try self.emitOp(.{ .opcode = .load_undefined, .a = key_reg });
                                try self.emitOp(.{ .opcode = .load_undefined, .a = obj_reg });
                                self.freeRegister(rest_reg);
                                self.freeRegister(key_reg);
                                self.freeRegister(obj_reg);
                            } else {
                                const rest_reg = try self.allocRegister();
                                try self.emitIterDestrRest(iter_reg, done_reg, rest_reg);
                                try self.emitAssignTarget(el.data.spread, rest_reg);
                                try self.emitOp(.{ .opcode = .load_undefined, .a = rest_reg });
                                self.freeRegister(rest_reg);
                            }
                            break;
                        }
                        const t = unwrapParen(el);
                        if (t.data == .member and t.data.member.computed and !t.data.member.optional and t.data.member.object.data != .super_expr) {
                            // ECMA-262: evaluate computed member LHS reference before calling iter.next(),
                            // but defer ToPropertyKey until after IteratorStep (PutValue).
                            const m = t.data.member;
                            const obj_reg = try self.emitExpression(m.object);
                            const key_reg = try self.emitExpression(m.property);
                            const val_reg = try self.allocRegister();
                            try self.emitIterDestrStep(iter_reg, done_reg, val_reg);
                            try self.emitOp(.{ .opcode = .to_prop_key, .a = key_reg, .b = obj_reg });
                            try self.emitOp(.{ .opcode = .set_elem, .a = obj_reg, .b = key_reg, .c = val_reg });
                            try self.emitOp(.{ .opcode = .load_undefined, .a = val_reg });
                            try self.emitOp(.{ .opcode = .load_undefined, .a = key_reg });
                            try self.emitOp(.{ .opcode = .load_undefined, .a = obj_reg });
                            self.freeRegister(val_reg);
                            self.freeRegister(key_reg);
                            self.freeRegister(obj_reg);
                        } else if (t.data == .assignment and t.data.assignment.op == .assign) {
                            const a = t.data.assignment;
                            const at = unwrapParen(a.target);
                            if (at.data == .member and at.data.member.computed and !at.data.member.optional and at.data.member.object.data != .super_expr) {
                                const m = at.data.member;
                                const obj_reg = try self.emitExpression(m.object);
                                const key_reg = try self.emitExpression(m.property);
                                const val_reg = try self.allocRegister();
                                try self.emitIterDestrStep(iter_reg, done_reg, val_reg);
                                try self.emitDefaultIfUndefinedNamed(val_reg, a.value, null);
                                try self.emitOp(.{ .opcode = .to_prop_key, .a = key_reg, .b = obj_reg });
                                try self.emitOp(.{ .opcode = .set_elem, .a = obj_reg, .b = key_reg, .c = val_reg });
                                try self.emitOp(.{ .opcode = .load_undefined, .a = val_reg });
                                try self.emitOp(.{ .opcode = .load_undefined, .a = key_reg });
                                try self.emitOp(.{ .opcode = .load_undefined, .a = obj_reg });
                                self.freeRegister(val_reg);
                                self.freeRegister(key_reg);
                                self.freeRegister(obj_reg);
                            } else {
                                const val_reg = try self.allocRegister();
                                try self.emitIterDestrStep(iter_reg, done_reg, val_reg);
                                try self.emitAssignTarget(el, val_reg);
                                try self.emitOp(.{ .opcode = .load_undefined, .a = val_reg });
                                self.freeRegister(val_reg);
                            }
                        } else {
                            const val_reg = try self.allocRegister();
                            try self.emitIterDestrStep(iter_reg, done_reg, val_reg);
                            try self.emitAssignTarget(el, val_reg);
                            try self.emitOp(.{ .opcode = .load_undefined, .a = val_reg });
                            self.freeRegister(val_reg);
                        }
                    }
                }

                const try_end: u32 = @intCast(self.ops.items.len);
                try self.emitIterDestrClose(iter_reg, done_reg, err_val_reg, try_start, try_end);
                try self.emitOp(.{ .opcode = .load_undefined, .a = err_val_reg });
                try self.emitOp(.{ .opcode = .load_undefined, .a = iter_reg });
                self.freeRegister(err_val_reg);
                self.freeRegister(done_reg);
                self.freeRegister(iter_reg);
            },
            .object_literal => |items| {
                // ECMA-262: RequireObjectCoercible(src) must always run before
                // reading properties or evaluating computed keys.
                const check_reg = try self.emitConstant(.{ .string = "" });
                try self.emitOp(.{ .opcode = .to_prop_key, .a = check_reg, .b = src_reg });
                self.freeRegister(check_reg);
                var has_rest = false;
                for (items) |item| {
                    if (item == .spread) {
                        has_rest = true;
                        break;
                    }
                }
                const excl_reg: ?u8 = if (has_rest) blk: {
                    const er = try self.allocRegister();
                    try self.emitOp(.{ .opcode = .new_array, .a = er, .b = 0 });
                    break :blk er;
                } else null;
                for (items) |item| {
                    switch (item) {
                        .property => |prop| {
                            const val_reg = try self.allocRegister();
                            const prop_key_reg: ?u8 = if (prop.computed) blk_k: {
                                const kr = try self.emitExpression(prop.key);
                                try self.emitOp(.{ .opcode = .to_prop_key, .a = kr, .b = src_reg });
                                if (excl_reg) |er| {
                                    try self.emitOp(.{ .opcode = .array_push, .a = er, .b = kr });
                                }
                                break :blk_k kr;
                            } else null;

                            // ECMA-262 KeyedDestructuringAssignmentEvaluation: evaluate computed
                            // member LHS target (obj & key) before reading the source property.
                            const pt = unwrapParen(prop.value);
                            var pre_tgt_obj: ?u8 = null;
                            var pre_tgt_key: ?u8 = null;
                            var pre_default: ?*const zparser.Node = null;
                            if (pt.data == .member and pt.data.member.computed and !pt.data.member.optional and pt.data.member.object.data != .super_expr) {
                                const m = pt.data.member;
                                const obj_r = try self.emitExpression(m.object);
                                const key_r = try self.emitExpression(m.property);
                                pre_tgt_obj = obj_r;
                                pre_tgt_key = key_r;
                            } else if (pt.data == .assignment and pt.data.assignment.op == .assign) {
                                const a = pt.data.assignment;
                                const at = unwrapParen(a.target);
                                if (at.data == .member and at.data.member.computed and !at.data.member.optional and at.data.member.object.data != .super_expr) {
                                    const m = at.data.member;
                                    const obj_r = try self.emitExpression(m.object);
                                    const key_r = try self.emitExpression(m.property);
                                    pre_tgt_obj = obj_r;
                                    pre_tgt_key = key_r;
                                    pre_default = a.value;
                                }
                            }

                            if (prop_key_reg) |kr| {
                                try self.emitOp(.{ .opcode = .get_elem, .a = val_reg, .b = src_reg, .c = kr });
                                self.freeRegister(kr);
                            } else if (prop.key.data == .number_literal) {
                                const kr = try self.emitConstant(.{ .number = prop.key.data.number_literal });
                                try self.emitOp(.{ .opcode = .to_prop_key, .a = kr, .b = src_reg });
                                if (excl_reg) |er| {
                                    try self.emitOp(.{ .opcode = .array_push, .a = er, .b = kr });
                                }
                                try self.emitOp(.{ .opcode = .get_elem, .a = val_reg, .b = src_reg, .c = kr });
                                self.freeRegister(kr);
                            } else {
                                const key_name = switch (prop.key.data) {
                                    .identifier => |n| n,
                                    .string_literal => |s| s,
                                    else => return error.UnsupportedSyntax,
                                };
                                const key_const = try self.addConstantWide(.{ .property_key = key_name });
                                if (excl_reg) |er| {
                                    const k_reg = try self.emitConstant(.{ .string = key_name });
                                    try self.emitOp(.{ .opcode = .array_push, .a = er, .b = k_reg });
                                    self.freeRegister(k_reg);
                                }
                                try self.emitOpWide(.get_prop, val_reg, src_reg, key_const);
                            }

                            if (pre_tgt_obj != null and pre_tgt_key != null) {
                                if (pre_default) |def_node| {
                                    try self.emitDefaultIfUndefinedNamed(val_reg, def_node, null);
                                }
                                try self.emitOp(.{ .opcode = .to_prop_key, .a = pre_tgt_key.?, .b = pre_tgt_obj.? });
                                try self.emitOp(.{ .opcode = .set_elem, .a = pre_tgt_obj.?, .b = pre_tgt_key.?, .c = val_reg });
                                try self.emitOp(.{ .opcode = .load_undefined, .a = pre_tgt_key.? });
                                try self.emitOp(.{ .opcode = .load_undefined, .a = pre_tgt_obj.? });
                                self.freeRegister(pre_tgt_key.?);
                                self.freeRegister(pre_tgt_obj.?);
                            } else {
                                try self.emitAssignTarget(prop.value, val_reg);
                            }
                            self.freeRegister(val_reg);
                        },
                        .spread => |sp_node| {
                            const rest_reg = try self.allocRegister();
                            try self.emitOp(.{ .opcode = .new_object, .a = rest_reg });
                            try self.emitOp(.{ .opcode = .copy_data_props, .a = rest_reg, .b = src_reg, .c = excl_reg.? });
                            try self.emitAssignTarget(sp_node.data.spread, rest_reg);
                            self.freeRegister(rest_reg);
                        },
                    }
                }
                if (excl_reg) |er| self.freeRegister(er);
            },
            else => return error.UnsupportedSyntax,
        }
    }

    fn emitObjectLiteralInto(self: *BytecodeEmitter, items: anytype, dst: u8) anyerror!void {
        try self.emitOp(.{ .opcode = .new_object, .a = dst });
        for (items) |item| {
            switch (item) {
                .spread => |sp_node| {
                    const src_reg = try self.emitExpression(sp_node.data.spread);
                    const undef_reg = try self.emitSimple(.load_undefined);
                    try self.emitOp(.{ .opcode = .copy_data_props, .a = dst, .b = src_reg, .c = undef_reg });
                    self.freeRegister(undef_reg);
                    self.freeRegister(src_reg);
                },
                .property => |prop| {
                    switch (prop.kind) {
                        .init => {
                            if (prop.computed) {
                                const key_reg = try self.emitExpression(prop.key);
                                try self.emitOp(.{ .opcode = .to_prop_key, .a = key_reg, .b = dst });
                                const val_reg = try self.emitReadOperand(prop.value);
                                try self.emitOp(.{ .opcode = .define_data_prop, .a = dst, .b = key_reg, .c = val_reg });
                                self.freeRegister(val_reg);
                                self.freeRegister(key_reg);
                            } else switch (prop.key.data) {
                                .identifier => |name| {
                                    const val_reg = if (!prop.shorthand and std.mem.eql(u8, name, "__proto__"))
                                        try self.emitReadOperand(prop.value)
                                    else
                                        try self.emitNamedExpression(prop.value, name);
                                    if (!prop.shorthand and std.mem.eql(u8, name, "__proto__")) {
                                        try self.emitOp(.{ .opcode = .set_proto, .a = dst, .b = val_reg });
                                    } else {
                                        const key_reg = try self.emitConstant(.{ .string = name });
                                        try self.emitOp(.{ .opcode = .define_data_prop, .a = dst, .b = key_reg, .c = val_reg });
                                        self.freeRegister(key_reg);
                                    }
                                    self.freeRegister(val_reg);
                                },
                                .string_literal => |s| {
                                    const val_reg = if (!prop.shorthand and std.mem.eql(u8, s, "__proto__"))
                                        try self.emitReadOperand(prop.value)
                                    else
                                        try self.emitNamedExpression(prop.value, s);
                                    if (!prop.shorthand and std.mem.eql(u8, s, "__proto__")) {
                                        try self.emitOp(.{ .opcode = .set_proto, .a = dst, .b = val_reg });
                                    } else {
                                        const key_reg = try self.emitConstant(.{ .string = s });
                                        try self.emitOp(.{ .opcode = .define_data_prop, .a = dst, .b = key_reg, .c = val_reg });
                                        self.freeRegister(key_reg);
                                    }
                                    self.freeRegister(val_reg);
                                },
                                .number_literal => |num| {
                                    const key_reg = try self.emitConstant(.{ .number = num });
                                    const val_reg = try self.emitReadOperand(prop.value);
                                    try self.emitOp(.{ .opcode = .define_data_prop, .a = dst, .b = key_reg, .c = val_reg });
                                    self.freeRegister(val_reg);
                                    self.freeRegister(key_reg);
                                },
                                else => return error.UnsupportedSyntax,
                            }
                        },
                        .method => {
                            if (prop.computed) {
                                const key_reg = try self.emitExpression(prop.key);
                                try self.emitOp(.{ .opcode = .to_prop_key, .a = key_reg, .b = dst });
                                const fn_reg = try self.emitFunctionLike(prop.value.data.function_like);
                                try self.emitOp(.{ .opcode = .wide, .a = 0xFF, .b = 0, .c = 0 });
                                try self.emitOp(.{ .opcode = .define_data_prop, .a = dst, .b = key_reg, .c = fn_reg });
                                self.freeRegister(fn_reg);
                                self.freeRegister(key_reg);
                            } else {
                                switch (prop.key.data) {
                                    .identifier => |name| {
                                        const fn_reg = try self.emitFunctionLikeNamed(prop.value.data.function_like, name);
                                        const key_reg = try self.emitConstant(.{ .string = name });
                                        try self.emitOp(.{ .opcode = .wide, .a = 0xFF, .b = 0, .c = 0 });
                                        try self.emitOp(.{ .opcode = .define_data_prop, .a = dst, .b = key_reg, .c = fn_reg });
                                        self.freeRegister(key_reg);
                                        self.freeRegister(fn_reg);
                                    },
                                    .string_literal => |s| {
                                        const fn_reg = try self.emitFunctionLikeNamed(prop.value.data.function_like, s);
                                        const key_reg = try self.emitConstant(.{ .string = s });
                                        try self.emitOp(.{ .opcode = .wide, .a = 0xFF, .b = 0, .c = 0 });
                                        try self.emitOp(.{ .opcode = .define_data_prop, .a = dst, .b = key_reg, .c = fn_reg });
                                        self.freeRegister(key_reg);
                                        self.freeRegister(fn_reg);
                                    },
                                    .number_literal => |num| {
                                        const fn_reg = try self.emitFunctionLike(prop.value.data.function_like);
                                        const key_reg = try self.emitConstant(.{ .number = num });
                                        try self.emitOp(.{ .opcode = .wide, .a = 0xFF, .b = 0, .c = 0 });
                                        try self.emitOp(.{ .opcode = .define_data_prop, .a = dst, .b = key_reg, .c = fn_reg });
                                        self.freeRegister(key_reg);
                                        self.freeRegister(fn_reg);
                                    },
                                    else => return error.UnsupportedSyntax,
                                }
                            }
                        },
                        .get, .set => {
                            const acc_op: codeblock.Opcode = if (prop.kind == .get) .define_getter else .define_setter;
                            if (prop.computed) {
                                const key_reg = try self.emitExpression(prop.key);
                                try self.emitOp(.{ .opcode = .to_prop_key, .a = key_reg, .b = dst });
                                const fn_reg = try self.emitFunctionLike(prop.value.data.function_like);
                                try self.emitOp(.{ .opcode = acc_op, .a = dst, .b = key_reg, .c = fn_reg });
                                self.freeRegister(fn_reg);
                                self.freeRegister(key_reg);
                            } else {
                                const key_reg = switch (prop.key.data) {
                                    .identifier => |name| try self.emitConstant(.{ .string = name }),
                                    .string_literal => |s| try self.emitConstant(.{ .string = s }),
                                    .number_literal => |num| try self.emitConstant(.{ .number = num }),
                                    else => return error.UnsupportedSyntax,
                                };
                                const fn_reg = try self.emitFunctionLike(prop.value.data.function_like);
                                try self.emitOp(.{ .opcode = acc_op, .a = dst, .b = key_reg, .c = fn_reg });
                                self.freeRegister(fn_reg);
                                self.freeRegister(key_reg);
                            }
                        },
                    }
                },
            }
        }
    }

    fn emitArrayLiteral(self: *BytecodeEmitter, items: anytype) anyerror!u8 {
        const dst = try self.allocRegister();
        try self.emitArrayLiteralInto(items, dst);
        return dst;
    }

    fn emitArrayLiteralInto(self: *BytecodeEmitter, items: anytype, dst: u8) anyerror!void {
        var needs_dynamic = items.len > std.math.maxInt(u8);
        if (!needs_dynamic) {
            for (items) |maybe_item| {
                const item = maybe_item orelse {
                    needs_dynamic = true;
                    break;
                };
                if (item.data == .spread) {
                    needs_dynamic = true;
                    break;
                }
            }
        }
        if (needs_dynamic) {
            try self.emitOp(.{ .opcode = .new_array, .a = dst, .b = 0 });
            for (items) |maybe_item| {
                const item = maybe_item orelse {
                    try self.emitOp(.{ .opcode = .array_push_hole, .a = dst });
                    continue;
                };
                if (item.data == .spread) {
                    const sp_reg = try self.emitExpression(item.data.spread);
                    try self.emitOp(.{ .opcode = .array_push_spread, .a = dst, .b = sp_reg });
                    self.freeRegister(sp_reg);
                } else {
                    const val_reg = try self.emitReadOperand(item);
                    try self.emitOp(.{ .opcode = .array_push, .a = dst, .b = val_reg });
                    self.freeRegister(val_reg);
                }
            }
            return;
        }
        const len: u8 = @intCast(items.len);
        try self.emitOp(.{ .opcode = .new_array, .a = dst, .b = len });
        for (items, 0..) |maybe_item, index| {
            const item = maybe_item.?;
            const val_reg = try self.emitReadOperand(item);
            if (index <= std.math.maxInt(u8)) {
                try self.emitOp(.{ .opcode = .set_elem_const, .a = dst, .b = @intCast(index), .c = val_reg });
            } else {
                const idx_reg = try self.emitConstant(.{ .number = @floatFromInt(index) });
                try self.emitOp(.{ .opcode = .set_elem, .a = dst, .b = idx_reg, .c = val_reg });
                self.freeRegister(idx_reg);
            }
            self.freeRegister(val_reg);
        }
    }

    fn emitSuperKeyReg(self: *BytecodeEmitter, member: anytype) anyerror!u8 {
        const this_check = try self.emitSimple(.load_this);
        self.freeRegister(this_check);
        if (!member.computed) {
            if (member.property.data != .identifier) return error.UnsupportedSyntax;
            return self.emitConstant(.{ .string = member.property.data.identifier });
        }
        return self.emitReadOperand(member.property);
    }

    fn emitMember(self: *BytecodeEmitter, member: anytype) anyerror!u8 {
        if (member.optional) return error.UnsupportedSyntax;
        if (member.object.data == .super_expr) {
            const key_reg = try self.emitSuperKeyReg(member);
            const dst = try self.allocRegister();
            try self.emitOp(.{ .opcode = .super_get_prop, .a = dst, .b = key_reg });
            self.freeRegister(key_reg);
            return dst;
        }
        const prop_safe = !member.computed or asIntegerIndex(member.property) != null or !exprMayMutateLocal(member.property);
        var obj_reg = if (prop_safe)
            try self.emitReadOperand(member.object)
        else
            try self.emitExpression(member.object);
        if (!prop_safe and obj_reg < self.scope.local_count) {
            const tmp = try self.allocRegister();
            try self.emitOp(.{ .opcode = .load_local, .a = tmp, .b = obj_reg });
            obj_reg = tmp;
        }
        const dst = try self.allocRegister();
        if (!member.computed) {
            if (member.property.data != .identifier) return error.UnsupportedSyntax;
            const prop_name = member.property.data.identifier;
            if (prop_name.len > 0 and prop_name[0] == '#') {
                const key_const = try self.addConstant(.{ .property_key = prop_name });
                try self.emitOp(.{ .opcode = .get_private, .a = dst, .b = obj_reg, .c = key_const });
            } else {
                try self.emitGetPropKey(dst, obj_reg, prop_name);
            }
        } else if (asIntegerIndex(member.property)) |num| {
            if (self.constants.items.len < std.math.maxInt(u8)) {
                const const_idx = try self.addConstant(.{ .number = num });
                try self.emitOp(.{ .opcode = .get_elem_const, .a = dst, .b = obj_reg, .c = const_idx });
            } else {
                const key_reg = try self.emitReadOperand(member.property);
                try self.emitOp(.{ .opcode = .get_elem, .a = dst, .b = obj_reg, .c = key_reg });
                self.freeRegister(key_reg);
            }
        } else {
            const key_reg = try self.emitReadOperand(member.property);
            try self.emitOp(.{ .opcode = .get_elem, .a = dst, .b = obj_reg, .c = key_reg });
            self.freeRegister(key_reg);
        }
        self.freeRegister(obj_reg);
        return dst;
    }

    fn emitSimple(self: *BytecodeEmitter, opcode: codeblock.Opcode) !u8 {
        const destination = try self.allocRegister();
        try self.emitOp(.{ .opcode = opcode, .a = destination });
        return destination;
    }

    fn emitConstant(self: *BytecodeEmitter, constant: codeblock.Constant) !u8 {
        const index = try self.addConstantWide(constant);
        const destination = try self.allocRegister();
        try self.emitOpWide(.load_const, destination, index, 0);
        return destination;
    }

    fn emitLoadGlobalKey(self: *BytecodeEmitter, dst: u8, name: []const u8) !void {
        const constant = try self.addConstantWide(.{ .property_key = name });
        try self.emitOpWide(.load_global, dst, constant, 0);
    }

    fn emitStoreGlobalKey(self: *BytecodeEmitter, name: []const u8, val_reg: u8, init_mode: u8) !void {
        const constant = try self.addConstantWide(.{ .property_key = name });
        try self.emitOpWide(.store_global, constant, val_reg, init_mode);
    }

    fn emitGetPropKey(self: *BytecodeEmitter, dst: u8, obj_reg: u8, name: []const u8) !void {
        const constant = try self.addConstantWide(.{ .property_key = name });
        try self.emitOpWide(.get_prop, dst, obj_reg, constant);
    }

    fn emitSetPropKey(self: *BytecodeEmitter, obj_reg: u8, name: []const u8, val_reg: u8) !void {
        const constant = try self.addConstantWide(.{ .property_key = name });
        try self.emitOpWide(.set_prop, obj_reg, constant, val_reg);
    }

    fn constantsEqual(a: codeblock.Constant, b: codeblock.Constant) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .number => |n| @as(u64, @bitCast(n)) == @as(u64, @bitCast(b.number)),
            .boolean => |bv| bv == b.boolean,
            .string => |s| std.mem.eql(u8, s, b.string),
            .property_key => |s| std.mem.eql(u8, s, b.property_key),
            .bigint => |s| std.mem.eql(u8, s, b.bigint),
            .function_node => |p| p == b.function_node,
            .template_obj => false,
        };
    }

    fn findExistingConstant(self: *const BytecodeEmitter, constant: codeblock.Constant) ?usize {
        if (constant == .template_obj) return null;
        for (self.constants.items, 0..) |existing, i| {
            if (constantsEqual(existing, constant)) return i;
        }
        return null;
    }

    fn addConstantWide(self: *BytecodeEmitter, constant: codeblock.Constant) !u16 {
        if (self.findExistingConstant(constant)) |idx| {
            if (idx <= std.math.maxInt(u16)) return @intCast(idx);
        }
        if (self.constants.items.len > std.math.maxInt(u16)) return error.TooManyConstants;
        const index: u16 = @intCast(self.constants.items.len);
        try self.constants.append(self.allocator, constant);
        return index;
    }

    fn addConstant(self: *BytecodeEmitter, constant: codeblock.Constant) !u8 {
        if (self.findExistingConstant(constant)) |idx| {
            if (idx <= std.math.maxInt(u8)) return @intCast(idx);
        }
        if (self.constants.items.len > std.math.maxInt(u8)) return error.TooManyConstants;
        const index: u8 = @intCast(self.constants.items.len);
        try self.constants.append(self.allocator, constant);
        return index;
    }

    fn emitOpWide(self: *BytecodeEmitter, opcode: codeblock.Opcode, a: u16, b: u16, c: u16) !void {
        if (a <= 255 and b <= 255 and c <= 255) {
            try self.emitOp(.{
                .opcode = opcode,
                .a = @intCast(a),
                .b = @intCast(b),
                .c = @intCast(c),
            });
            return;
        }
        try self.emitOp(.{
            .opcode = .wide,
            .a = @intCast(a >> 8),
            .b = @intCast(b >> 8),
            .c = @intCast(c >> 8),
        });
        try self.emitOp(.{
            .opcode = opcode,
            .a = @truncate(a),
            .b = @truncate(b),
            .c = @truncate(c),
        });
    }

    fn emitJumpWide(self: *BytecodeEmitter) !usize {
        try self.emitOp(.{ .opcode = .jump_wide });
        return self.ops.items.len - 1;
    }

    fn patchJumpWide(self: *BytecodeEmitter, instruction: usize, target: usize) !void {
        if (target > 0xFF_FFFF) return error.TooManyInstructions;
        self.ops.items[instruction].a = @truncate(target >> 16);
        self.ops.items[instruction].b = @truncate(target >> 8);
        self.ops.items[instruction].c = @truncate(target);
    }

    fn emitJump(self: *BytecodeEmitter, opcode: codeblock.Opcode, condition: u8) !usize {
        try self.emitOp(.{ .opcode = opcode, .a = condition });
        return self.ops.items.len - 1;
    }

    fn patchJump(self: *BytecodeEmitter, instruction: usize, target: usize) !void {
        if (target > std.math.maxInt(u16)) return error.TooManyInstructions;
        self.ops.items[instruction].b = @intCast(target >> 8);
        self.ops.items[instruction].c = @intCast(target & 0xFF);
    }

    fn fusedCmpOpcode(op: codeblock.Opcode) ?codeblock.Opcode {
        return switch (op) {
            .eq_local_const => .jeq_local_const_false,
            .lt_local_const => .jlt_local_const_false,
            .le_local_const => .jle_local_const_false,
            .gt_local_const => .jgt_local_const_false,
            .ge_local_const => .jge_local_const_false,
            else => null,
        };
    }

    fn isJumpWithTarget(op: codeblock.Opcode) bool {
        return switch (op) {
            .jump, .jump_if_true, .jump_if_false, .jump_if_not_nullish, .setup_catch => true,
            else => false,
        };
    }

    fn isCmpRegLiveAtTarget(ops: []const codeblock.Op, target: usize, reg: u8) bool {
        if (target >= ops.len) return false;
        const top = ops[target];
        return switch (top.opcode) {
            .return_value, .throw_value, .jump_if_true, .jump_if_false, .jump_if_not_nullish => top.a == reg,
            .move, .load_local, .store_local, .neg, .not, .not_bits, .typeof => top.b == reg,
            else => false,
        };
    }

    fn fuseCmpJumps(self: *BytecodeEmitter) !void {
        const len = self.ops.items.len;
        if (len < 2) return;

        const is_target = try self.allocator.alloc(bool, len + 1);
        defer self.allocator.free(is_target);
        @memset(is_target, false);
        for (self.ops.items) |op| {
            if (isJumpWithTarget(op.opcode)) {
                const t = codeblock.jumpTarget(op);
                if (t <= len) is_target[t] = true;
            }
        }
        for (self.exception_ranges.items) |er| {
            if (er.start_pc <= len) is_target[er.start_pc] = true;
            if (er.end_pc <= len) is_target[er.end_pc] = true;
            if (er.handler_pc <= len) is_target[er.handler_pc] = true;
        }

        const pc_map = try self.allocator.alloc(u16, len + 1);
        defer self.allocator.free(pc_map);

        var new_len: u16 = 0;
        var i: usize = 0;
        while (i < len) {
            pc_map[i] = new_len;
            if (i + 1 < len and !is_target[i + 1] and self.ops.items[i + 1].opcode == .jump_if_false and self.ops.items[i + 1].a == self.ops.items[i].a and self.ops.items[i].a >= self.scope.local_count and fusedCmpOpcode(self.ops.items[i].opcode) != null) {
                const target = codeblock.jumpTarget(self.ops.items[i + 1]);
                if (target > i + 1 and target - i <= 255 and !isCmpRegLiveAtTarget(self.ops.items, target, self.ops.items[i].a)) {
                    pc_map[i + 1] = new_len + 1;
                    new_len += 1;
                    i += 2;
                    continue;
                }
            }
            new_len += 1;
            i += 1;
        }
        pc_map[len] = new_len;
        if (new_len == len) return;

        var r: usize = 0;
        var w: usize = 0;
        while (r < len) {
            if (r + 1 < len and !is_target[r + 1] and self.ops.items[r + 1].opcode == .jump_if_false and self.ops.items[r + 1].a == self.ops.items[r].a and self.ops.items[r].a >= self.scope.local_count) {
                if (fusedCmpOpcode(self.ops.items[r].opcode)) |fused_op| {
                    const target = codeblock.jumpTarget(self.ops.items[r + 1]);
                    if (target > r + 1 and target - r <= 255 and !isCmpRegLiveAtTarget(self.ops.items, target, self.ops.items[r].a)) {
                        const new_target = pc_map[target];
                        const old_op = self.ops.items[r];
                        self.ops.items[w] = .{
                            .opcode = fused_op,
                            .a = old_op.b,
                            .b = old_op.c,
                            .c = @intCast(new_target - w),
                        };
                        w += 1;
                        r += 2;
                        continue;
                    }
                }
            }
            var op = self.ops.items[r];
            if (isJumpWithTarget(op.opcode)) {
                const new_target = pc_map[codeblock.jumpTarget(op)];
                op.b = @intCast(new_target >> 8);
                op.c = @intCast(new_target & 0xFF);
            }
            self.ops.items[w] = op;
            w += 1;
            r += 1;
        }
        self.ops.items.len = w;
        for (self.exception_ranges.items) |*er| {
            er.start_pc = pc_map[er.start_pc];
            er.end_pc = pc_map[er.end_pc];
            er.handler_pc = pc_map[er.handler_pc];
        }
    }

    fn allocTopRegister(self: *BytecodeEmitter) !u8 {
        const register = try small(self.next_register);
        self.next_register += 1;
        self.max_register = @max(self.max_register, self.next_register);
        return register;
    }

    fn allocRegister(self: *BytecodeEmitter) !u8 {
        if (self.free_registers.items.len > 0) {
            var min_idx: usize = 0;
            for (self.free_registers.items[1..], 1..) |reg, i| {
                if (reg < self.free_registers.items[min_idx]) min_idx = i;
            }
            return self.free_registers.swapRemove(min_idx);
        }
        const register = try small(self.next_register);
        self.next_register += 1;
        self.max_register = @max(self.max_register, self.next_register);
        return register;
    }

    fn freeRegister(self: *BytecodeEmitter, reg: u8) void {
        if (reg < self.scope.local_count) return;
        for (self.free_registers.items) |r| {
            if (r == reg) return;
        }
        self.free_registers.append(self.allocator, reg) catch return;
        while (self.next_register > self.scope.local_count) {
            const top: u8 = @intCast(self.next_register - 1);
            const idx = for (self.free_registers.items, 0..) |r, i| {
                if (r == top) break i;
            } else break;
            _ = self.free_registers.swapRemove(idx);
            self.next_register -= 1;
        }
    }

    fn emitOp(self: *BytecodeEmitter, op: codeblock.Op) !void {
        try self.ops.append(self.allocator, op);
    }
};

fn exprMayMutateLocal(node: *const zparser.Node) bool {
    const cur = unwrapParen(node);
    return switch (cur.data) {
        .number_literal, .string_literal, .boolean_literal, .null_literal, .identifier, .this_expr, .function_like => false,
        .assignment, .yield_expr, .await_expr => true,
        .unary => |u| switch (u.op) {
            .post_inc, .post_dec, .pre_inc, .pre_dec => true,
            else => exprMayMutateLocal(u.operand),
        },
        .binary => |b| exprMayMutateLocal(b.left) or exprMayMutateLocal(b.right),
        .logical => |l| exprMayMutateLocal(l.left) or exprMayMutateLocal(l.right),
        .conditional => |c| exprMayMutateLocal(c.test_expr) or exprMayMutateLocal(c.consequent) or exprMayMutateLocal(c.alternate),
        .member => |m| exprMayMutateLocal(m.object) or (m.computed and exprMayMutateLocal(m.property)),
        .sequence => |items| blk: {
            for (items) |it| if (exprMayMutateLocal(it)) break :blk true;
            break :blk false;
        },
        .array_literal => |items| blk: {
            for (items) |maybe_it| if (maybe_it) |it| if (exprMayMutateLocal(it)) break :blk true;
            break :blk false;
        },
        .object_literal => |items| blk: {
            for (items) |it| switch (it) {
                .spread => |s| if (exprMayMutateLocal(s)) break :blk true,
                .property => |p| if ((p.computed and exprMayMutateLocal(p.key)) or exprMayMutateLocal(p.value)) break :blk true,
            };
            break :blk false;
        },
        .call => |c| blk: {
            if (exprMayMutateLocal(c.callee)) break :blk true;
            for (c.args) |arg| if (exprMayMutateLocal(arg)) break :blk true;
            break :blk false;
        },
        else => true,
    };
}

fn isSingleDefExpr(node: *const zparser.Node) bool {
    const cur = unwrapParen(node);
    return switch (cur.data) {
        .number_literal,
        .string_literal,
        .boolean_literal,
        .null_literal,
        .this_expr,
        .function_like,
        .identifier,
        .binary,
        .member,
        .call,
        => !BytecodeEmitter.isOptionalChain(cur),
        .unary => |u| switch (u.op) {
            .minus, .not, .bitnot, .typeof => true,
            else => false,
        },
        else => false,
    };
}

fn exprReferencesIdent(node: *const zparser.Node, target_name: []const u8) bool {
    const cur = unwrapParen(node);
    return switch (cur.data) {
        .number_literal, .string_literal, .boolean_literal, .null_literal, .this_expr, .super_expr, .new_target, .import_meta, .bigint_literal, .regex_literal, .function_like => false,
        .identifier => |name| std.mem.eql(u8, name, target_name),
        .unary => |u| exprReferencesIdent(u.operand, target_name),
        .binary => |b| exprReferencesIdent(b.left, target_name) or exprReferencesIdent(b.right, target_name),
        .logical => |l| exprReferencesIdent(l.left, target_name) or exprReferencesIdent(l.right, target_name),
        .conditional => |c| exprReferencesIdent(c.test_expr, target_name) or exprReferencesIdent(c.consequent, target_name) or exprReferencesIdent(c.alternate, target_name),
        .member => |m| exprReferencesIdent(m.object, target_name) or (m.computed and exprReferencesIdent(m.property, target_name)),
        .assignment => |a| exprReferencesIdent(a.target, target_name) or exprReferencesIdent(a.value, target_name),
        .sequence => |items| blk: {
            for (items) |it| if (exprReferencesIdent(it, target_name)) break :blk true;
            break :blk false;
        },
        .array_literal => |items| blk: {
            for (items) |maybe_it| if (maybe_it) |it| if (exprReferencesIdent(it, target_name)) break :blk true;
            break :blk false;
        },
        .object_literal => |items| blk: {
            for (items) |it| switch (it) {
                .spread => |s| if (exprReferencesIdent(s, target_name)) break :blk true,
                .property => |p| if ((p.computed and exprReferencesIdent(p.key, target_name)) or exprReferencesIdent(p.value, target_name)) break :blk true,
            };
            break :blk false;
        },
        .call => |c| blk: {
            if (exprReferencesIdent(c.callee, target_name)) break :blk true;
            for (c.args) |arg| if (exprReferencesIdent(arg, target_name)) break :blk true;
            break :blk false;
        },
        else => true,
    };
}

fn unwrapParen(node: *const zparser.Node) *const zparser.Node {
    var cur = node;
    while (cur.data == .paren) {
        cur = cur.data.paren;
    }
    return cur;
}

fn asConstant(node: *const zparser.Node) ?codeblock.Constant {
    const unwrap = unwrapParen(node);
    return switch (unwrap.data) {
        .number_literal => |num| .{ .number = num },
        .string_literal => |str| .{ .string = str },
        .boolean_literal => |b| .{ .boolean = b },
        else => null,
    };
}

fn asIntegerIndex(node: *const zparser.Node) ?f64 {
    const unwrap = unwrapParen(node);
    if (unwrap.data == .number_literal) {
        const n = unwrap.data.number_literal;
        if (n >= 0 and n <= 255 and @as(f64, @floatFromInt(@as(usize, @intFromFloat(n)))) == n) {
            return n;
        }
    }
    return null;
}

fn small(value: u16) !u8 {
    if (value > std.math.maxInt(u8)) return error.TooManyRegisters;
    return @intCast(value);
}

test "emitter emits add function opcodes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const parser = try zfunctions.Parser.init(arena_state.allocator(), "function add(a, b) { return a + b; }");
    const statement = try parser.parseStatement();
    const function = zfunctions.asFunctionNode(statement.data.function_declaration);
    var compiled = try BytecodeEmitter.emit(std.testing.allocator, function);
    defer compiled.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 3), compiled.block.ops.len);
    try std.testing.expectEqual(abi_ir.Opcode.add, compiled.block.ops[0].opcode);
    try std.testing.expectEqual(@as(u8, 2), compiled.block.ops[0].a);
    try std.testing.expectEqual(@as(u8, 0), compiled.block.ops[0].b);
    try std.testing.expectEqual(@as(u8, 1), compiled.block.ops[0].c);
    try std.testing.expectEqual(abi_ir.Opcode.return_value, compiled.block.ops[1].opcode);
    try std.testing.expectEqual(@as(u8, 2), compiled.block.ops[1].a);
    try std.testing.expectEqual(abi_ir.Opcode.return_undefined, compiled.block.ops[2].opcode);
}

test "emitter wide and jump_wide helpers encode 16-bit and 24-bit operands" {
    var emitter = BytecodeEmitter{
        .allocator = std.testing.allocator,
        .scope = .{
            .locals = &.{},
            .captured_locals = &.{},
            .free_names = &.{},
            .local_count = 0,
            .register_count = 0,
            .param_count = 0,
            .flags = .{},
        },
        .next_register = 0,
        .max_register = 0,
    };
    defer emitter.ops.deinit(std.testing.allocator);
    try emitter.emitOpWide(.load_const, 5, 3, 0);
    try std.testing.expectEqual(@as(usize, 1), emitter.ops.items.len);
    try emitter.emitOpWide(.load_const, 300, 513, 0);
    try std.testing.expectEqual(@as(usize, 3), emitter.ops.items.len);
    try std.testing.expectEqual(abi_ir.Opcode.wide, emitter.ops.items[1].opcode);
    try std.testing.expectEqual(@as(u8, 1), emitter.ops.items[1].a);
    try std.testing.expectEqual(@as(u8, 2), emitter.ops.items[1].b);
    try std.testing.expectEqual(abi_ir.Opcode.load_const, emitter.ops.items[2].opcode);
    try std.testing.expectEqual(@as(u8, 44), emitter.ops.items[2].a);
    try std.testing.expectEqual(@as(u8, 1), emitter.ops.items[2].b);

    const j = try emitter.emitJumpWide();
    try emitter.patchJumpWide(j, 0x01_02_03);
    try std.testing.expectEqual(abi_ir.Opcode.jump_wide, emitter.ops.items[j].opcode);
    try std.testing.expectEqual(@as(u8, 0x01), emitter.ops.items[j].a);
    try std.testing.expectEqual(@as(u8, 0x02), emitter.ops.items[j].b);
    try std.testing.expectEqual(@as(u8, 0x03), emitter.ops.items[j].c);
}
