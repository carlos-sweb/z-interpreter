//! Standalone Frontend Inspection & Parsing ABI (`abi_fe`).
//!
//! Leaf ABI module shared ONLY by `ast_compiler.o` and `runtime.o`
//! (`jit.o`, `bytecode.o`, and `bridges.o` do NOT import this module).
//! Imports ONLY `abi_value` (`ZIntAlloc`) — zero AST or runtime crate imports.

const std = @import("std");
const abi_value = @import("abi_value");

pub const ZIntAlloc = abi_value.ZIntAlloc;

/// Opaque handle to a parsed function AST node owned by `Interpreter.zint_ast_alloc` (`arena_state`).
pub const FeFn = opaque {};
/// Opaque handle to a parsed program (`ProgramBox`) owned by `Interpreter.zint_ast_alloc` (`arena_state`).
pub const FeProgram = opaque {};
/// Opaque handle to a parsed class AST node owned by `Interpreter.zint_ast_alloc` (`arena_state`).
pub const FeClass = opaque {};
/// Opaque handle to a parsed expression AST node owned by `Interpreter.zint_ast_alloc` (`arena_state`).
pub const FeExpr = opaque {};

pub const FeSlice = extern struct {
    ptr: ?[*]const u8 = null,
    len: usize = 0,

    pub inline fn fromSlice(s: []const u8) FeSlice {
        return .{ .ptr = if (s.len > 0) s.ptr else null, .len = s.len };
    }

    pub inline fn slice(self: FeSlice) []const u8 {
        return if (self.ptr) |p| p[0..self.len] else "";
    }
};

/// Opaque statement-pointer array slice accepted by `zvm_compile_script_ast` / `zvm_compile_module_ast`.
pub const FeStmtSlice = extern struct {
    ptr: [*]const u8,
    len: usize,
};

/// Byte range inside `source_full` for `Function.prototype.toString()`.
pub const FeSpan = extern struct {
    start: usize = 0,
    end: usize = 0,
    valid: u8 = 0,
};

/// Packed static properties of a `FeFn` queried by `runtime.o`.
pub const FeFnFlags = packed struct(u8) {
    is_async: bool = false,
    is_generator: bool = false,
    is_arrow: bool = false,
    is_method: bool = false,
    has_complex_params: bool = false,
    body_is_strict: bool = false,
    has_self_expr_name: bool = false,
    _pad: u1 = 0,
};

/// Flat C-ABI summary of a parsed function node (`zfe_fn_info`).
pub const FeFnInfo = extern struct {
    name_ptr: ?[*]const u8 = null,
    name_len: usize = 0,
    self_expr_name_ptr: ?[*]const u8 = null,
    self_expr_name_len: usize = 0,
    arity: usize = 0,
    flags_bits: u8 = 0,

    pub inline fn flags(self: FeFnInfo) FeFnFlags {
        return @bitCast(self.flags_bits);
    }

    pub inline fn name(self: FeFnInfo) []const u8 {
        return if (self.name_ptr) |p| p[0..self.name_len] else "";
    }

    pub inline fn selfExprName(self: FeFnInfo) ?[]const u8 {
        if (!self.flags().has_self_expr_name) return null;
        return if (self.self_expr_name_ptr) |p| p[0..self.self_expr_name_len] else "";
    }
};

/// Result codes for `zfe_parse_dynamic_function` (`new Function` / `AsyncFunction` / `GeneratorFunction`).
pub const FeDynFnStatus = enum(u8) {
    ok = 0,
    out_of_memory = 1,
    invalid_source = 2,
    parse_error = 3,
    octal_literal = 4,
    strict_assignment = 5,
    invalid_private = 6,
};

/// Configuration for `zfe_parse_program`.
pub const FeParseOptions = extern struct {
    stack_limit: usize = 0,
    /// `0` = `null` (default parser behavior), `1` = `false`, `2` = `true`.
    new_target_mode: u8 = 0,
    is_module: u8 = 0,
    auto_detect_module: u8 = 0,
    outer_strict: u8 = 0,
    validate_privates: u8 = 0,
    validate_top_flow: u8 = 0,
    validate_eval_flags: u8 = 0,
    allow_arguments: u8 = 1,
    allow_super_call: u8 = 0,
    allow_super_property: u8 = 0,
    allow_new_target: u8 = 1,
    allowed_privates_ptr: ?[*]const FeSlice = null,
    allowed_privates_len: usize = 0,
};

/// Result codes for `zfe_parse_program`.
pub const FeParseStatus = enum(u8) {
    ok = 0,
    out_of_memory = 1,
    max_nesting_depth = 2,
    unexpected_token = 3,
    missing_semicolon = 4,
    syntax_error = 5,
    octal_literal = 6,
    strict_assignment = 7,
    undeclared_private = 8,
    illegal_flow = 9,
    invalid_arguments = 10,
    invalid_super_call = 11,
    invalid_super_property = 12,
    invalid_new_target = 13,
};

/// Metadata populated by `zfe_parse_program` immediately upon successful parse.
pub const FeProgramInfo = extern struct {
    source_ptr: ?[*]const u8 = null,
    source_len: usize = 0,
    stmts: FeStmtSlice = .{ .ptr = undefined, .len = 0 },
    has_use_strict: u8 = 0,
    is_module: u8 = 0,

    pub inline fn source(self: FeProgramInfo) []const u8 {
        return if (self.source_ptr) |p| p[0..self.source_len] else "";
    }
};

/// Per-statement completion category for sloppy indirect `eval` (`evalIndirectParsed`).
pub const FeStmtEvalKind = enum(u8) {
    skip_fn_decl = 0,
    empty_completion = 1,
    value_completion = 2,
};

pub const FeHoistedVar = extern struct {
    name_ptr: ?[*]const u8 = null,
    name_len: usize = 0,
    is_obj_rest: u8 = 0,
    in_with_or_export: u8 = 0,

    pub inline fn name(self: FeHoistedVar) []const u8 {
        return if (self.name_ptr) |p| p[0..self.name_len] else "";
    }
};

pub const FeDirectDeclKind = enum(u8) {
    func_decl = 0,
    lex_binding = 1,
    class_decl = 2,
    var_check = 3,
};

pub const FeDirectDecl = extern struct {
    name_ptr: ?[*]const u8 = null,
    name_len: usize = 0,
    fn_handle: ?*const FeFn = null,
    kind: FeDirectDeclKind = .var_check,
    is_const_like: u8 = 0,
    is_export: u8 = 0,

    pub inline fn name(self: FeDirectDecl) []const u8 {
        return if (self.name_ptr) |p| p[0..self.name_len] else "";
    }
};

pub const FeEvalGlobalCheck = extern struct {
    name_ptr: ?[*]const u8 = null,
    name_len: usize = 0,
    is_func: u8 = 0,

    pub inline fn name(self: FeEvalGlobalCheck) []const u8 {
        return if (self.name_ptr) |p| p[0..self.name_len] else "";
    }
};

pub const FeEarlyDeclErr = enum(u8) {
    none = 0,
    illegal_flow = 1,
    duplicate_lex = 2,
};

/// Flat POD summary of hoisted declarations for a `FeProgram` (allocated in `scratch_za`).
pub const FeProgramDecls = extern struct {
    hoisted_vars_ptr: ?[*]FeHoistedVar = null,
    hoisted_vars_len: usize = 0,
    direct_decls_ptr: ?[*]FeDirectDecl = null,
    direct_decls_len: usize = 0,
    eval_checks_ptr: ?[*]FeEvalGlobalCheck = null,
    eval_checks_len: usize = 0,
    early_err_kind: FeEarlyDeclErr = .none,
    early_err_name_ptr: ?[*]const u8 = null,
    early_err_name_len: usize = 0,

    pub inline fn hoistedVars(self: *const FeProgramDecls) []const FeHoistedVar {
        return if (self.hoisted_vars_ptr) |p| p[0..self.hoisted_vars_len] else &.{};
    }

    pub inline fn directDecls(self: *const FeProgramDecls) []const FeDirectDecl {
        return if (self.direct_decls_ptr) |p| p[0..self.direct_decls_len] else &.{};
    }

    pub inline fn evalGlobalChecks(self: *const FeProgramDecls) []const FeEvalGlobalCheck {
        return if (self.eval_checks_ptr) |p| p[0..self.eval_checks_len] else &.{};
    }

    pub inline fn earlyErrName(self: *const FeProgramDecls) []const u8 {
        return if (self.early_err_name_ptr) |p| p[0..self.early_err_name_len] else "";
    }
};

pub const FeClassKeyKind = enum(u8) {
    ident = 0,
    private = 1,
    computed = 2,
};

pub const FeClassElementKind = enum(u8) {
    method = 0,
    get = 1,
    set = 2,
    field = 3,
    static_block = 4,
};

pub const FeClassElementDesc = extern struct {
    kind: FeClassElementKind = .method,
    is_static: u8 = 0,
    key_kind: FeClassKeyKind = .ident,
    init_is_anon_fn_def: u8 = 0,
    key_name_ptr: ?[*]const u8 = null,
    key_name_len: usize = 0,
    key_expr: ?*const FeExpr = null,
    fn_handle: ?*const FeFn = null,
    init_expr: ?*const FeExpr = null,
    decorators_ptr: ?[*]const *const FeExpr = null,
    decorators_len: usize = 0,

    pub inline fn keyName(self: *const FeClassElementDesc) []const u8 {
        return if (self.key_name_ptr) |p| p[0..self.key_name_len] else "";
    }

    pub inline fn decorators(self: *const FeClassElementDesc) []const *const FeExpr {
        return if (self.decorators_ptr) |p| p[0..self.decorators_len] else &.{};
    }
};

/// Flat POD summary of a `FeClass` (slices allocated in `scratch_za`; handles live in `ast_za`).
pub const FeClassDesc = extern struct {
    name_ptr: ?[*]const u8 = null,
    name_len: usize = 0,
    has_name: u8 = 0,
    source_start: usize = 0,
    source_end: usize = 0,
    super_expr: ?*const FeExpr = null,
    ctor_fn: ?*const FeFn = null,
    ctor_arity: usize = 0,
    decorators_ptr: ?[*]const *const FeExpr = null,
    decorators_len: usize = 0,
    elements_ptr: ?[*]FeClassElementDesc = null,
    elements_len: usize = 0,
    private_names_ptr: ?[*]FeSlice = null,
    private_names_len: usize = 0,

    pub inline fn name(self: *const FeClassDesc) ?[]const u8 {
        if (self.has_name == 0) return null;
        return if (self.name_ptr) |p| p[0..self.name_len] else "";
    }

    pub inline fn decorators(self: *const FeClassDesc) []const *const FeExpr {
        return if (self.decorators_ptr) |p| p[0..self.decorators_len] else &.{};
    }

    pub inline fn elements(self: *const FeClassDesc) []const FeClassElementDesc {
        return if (self.elements_ptr) |p| p[0..self.elements_len] else &.{};
    }

    pub inline fn privateNames(self: *const FeClassDesc) []const FeSlice {
        return if (self.private_names_ptr) |p| p[0..self.private_names_len] else &.{};
    }
};

pub const FeImportAttr = extern struct {
    key: FeSlice = .{},
    value: FeSlice = .{},
};

pub const FeImportNamed = extern struct {
    imported: FeSlice = .{},
    local: FeSlice = .{},
};

pub const FeModuleImport = extern struct {
    source: FeSlice = .{},
    /// 0 = evaluation, 1 = source, 2 = defer_phase
    phase: u8 = 0,
    has_default_local: u8 = 0,
    has_namespace_local: u8 = 0,
    default_local: FeSlice = .{},
    namespace_local: FeSlice = .{},
    named_ptr: ?[*]FeImportNamed = null,
    named_len: usize = 0,
    attrs_ptr: ?[*]FeImportAttr = null,
    attrs_len: usize = 0,

    pub inline fn named(self: *const FeModuleImport) []const FeImportNamed {
        return if (self.named_ptr) |p| p[0..self.named_len] else &.{};
    }

    pub inline fn attrs(self: *const FeModuleImport) []const FeImportAttr {
        return if (self.attrs_ptr) |p| p[0..self.attrs_len] else &.{};
    }
};

pub const FeModuleRequest = extern struct {
    source: FeSlice = .{},
    /// 0 = evaluation, 1 = source, 2 = defer_phase
    phase: u8 = 0,
    attrs_ptr: ?[*]FeImportAttr = null,
    attrs_len: usize = 0,

    pub inline fn attrs(self: *const FeModuleRequest) []const FeImportAttr {
        return if (self.attrs_ptr) |p| p[0..self.attrs_len] else &.{};
    }
};

pub const FeModuleExportKind = enum(u8) {
    declaration = 0,
    default = 1,
    named = 2,
    all = 3,
};

pub const FeModuleExport = extern struct {
    kind: FeModuleExportKind = .declaration,
    has_source: u8 = 0,
    has_alias: u8 = 0,
    default_is_anon_fn_def: u8 = 0,
    local_name: FeSlice = .{},
    exported_name: FeSlice = .{},
    source: FeSlice = .{},
    attrs_ptr: ?[*]FeImportAttr = null,
    attrs_len: usize = 0,
    default_fn: ?*const FeFn = null,

    pub inline fn attrs(self: *const FeModuleExport) []const FeImportAttr {
        return if (self.attrs_ptr) |p| p[0..self.attrs_len] else &.{};
    }
};

/// Flat POD summary of an ES Module `FeProgram`.
pub const FeModuleDesc = extern struct {
    has_tla: u8 = 0,
    has_dup_lex: u8 = 0,
    dup_lex_name: FeSlice = .{},
    requests_ptr: ?[*]FeModuleRequest = null,
    requests_len: usize = 0,
    imports_ptr: ?[*]FeModuleImport = null,
    imports_len: usize = 0,
    exports_ptr: ?[*]FeModuleExport = null,
    exports_len: usize = 0,
    local_decls_ptr: ?[*]FeSlice = null,
    local_decls_len: usize = 0,

    pub inline fn requests(self: *const FeModuleDesc) []const FeModuleRequest {
        return if (self.requests_ptr) |p| p[0..self.requests_len] else &.{};
    }

    pub inline fn imports(self: *const FeModuleDesc) []const FeModuleImport {
        return if (self.imports_ptr) |p| p[0..self.imports_len] else &.{};
    }

    pub inline fn exports(self: *const FeModuleDesc) []const FeModuleExport {
        return if (self.exports_ptr) |p| p[0..self.exports_len] else &.{};
    }

    pub inline fn localDecls(self: *const FeModuleDesc) []const FeSlice {
        return if (self.local_decls_ptr) |p| p[0..self.local_decls_len] else &.{};
    }
};

pub extern fn zfe_fn_info(
    fn_h: *const FeFn,
    out: *FeFnInfo,
) callconv(.c) void;

pub extern fn zfe_fn_source_span(
    fn_h: *const FeFn,
    src_ptr: ?[*]const u8,
    src_len: usize,
    fn_name_ptr: ?[*]const u8,
    fn_name_len: usize,
) callconv(.c) FeSpan;

pub extern fn zfe_parse_dynamic_function(
    ast_za: *const ZIntAlloc,
    scratch_za: *const ZIntAlloc,
    src_ptr: [*]const u8,
    src_len: usize,
    out_fn: *?*const FeFn,
    out_err_ptr: *?[*]const u8,
    out_err_len: *usize,
) callconv(.c) FeDynFnStatus;

pub extern fn zfe_parse_program(
    ast_za: *const ZIntAlloc,
    scratch_za: *const ZIntAlloc,
    src_ptr: ?[*]const u8,
    src_len: usize,
    opts: *const FeParseOptions,
    out_prog: *?*const FeProgram,
    out_info: *FeProgramInfo,
) callconv(.c) FeParseStatus;

pub extern fn zfe_program_stmts(
    prog_h: *const FeProgram,
) callconv(.c) FeStmtSlice;

pub extern fn zfe_program_stmt_count(
    prog_h: *const FeProgram,
) callconv(.c) usize;

pub extern fn zfe_program_stmt_slice(
    prog_h: *const FeProgram,
    idx: usize,
    out_kind: *FeStmtEvalKind,
) callconv(.c) FeStmtSlice;

pub extern fn zfe_init_expr_stmt_buf(
    expr_h: *const FeExpr,
    buf_ptr: [*]u8,
    buf_len: usize,
) callconv(.c) FeStmtSlice;

pub extern fn zfe_extract_program_decls(
    scratch_za: *const ZIntAlloc,
    prog_h: *const FeProgram,
    out: *FeProgramDecls,
) callconv(.c) u8;

pub extern fn zfe_free_program_decls(
    scratch_za: *const ZIntAlloc,
    decls: *FeProgramDecls,
) callconv(.c) void;

pub extern fn zfe_expr_is_anon_fn_def(
    expr_h: *const FeExpr,
) callconv(.c) u8;

pub extern fn zfe_inspect_class(
    scratch_za: *const ZIntAlloc,
    class_h: *const FeClass,
    out: *FeClassDesc,
) callconv(.c) u8;

pub extern fn zfe_free_class_desc(
    scratch_za: *const ZIntAlloc,
    desc: *FeClassDesc,
) callconv(.c) void;

pub extern fn zfe_inspect_module(
    scratch_za: *const ZIntAlloc,
    prog_h: *const FeProgram,
    out: *FeModuleDesc,
) callconv(.c) u8;

pub extern fn zfe_free_module_desc(
    scratch_za: *const ZIntAlloc,
    desc: *FeModuleDesc,
) callconv(.c) void;

comptime {
    std.debug.assert(@sizeOf(FeFnFlags) == 1);
    std.debug.assert(@sizeOf(FeDynFnStatus) == 1);
    std.debug.assert(@sizeOf(FeParseStatus) == 1);
    std.debug.assert(@sizeOf(FeDirectDeclKind) == 1);
    std.debug.assert(@sizeOf(FeClassKeyKind) == 1);
    std.debug.assert(@sizeOf(FeClassElementKind) == 1);
    std.debug.assert(@sizeOf(FeModuleExportKind) == 1);
}

test "FeFnInfo flag helpers round-trip" {
    const flags = FeFnFlags{
        .is_async = true,
        .has_self_expr_name = true,
    };
    const fn_name = "myFn";
    const info = FeFnInfo{
        .name_ptr = fn_name.ptr,
        .name_len = fn_name.len,
        .self_expr_name_ptr = fn_name.ptr,
        .self_expr_name_len = fn_name.len,
        .arity = 2,
        .flags_bits = @bitCast(flags),
    };
    try std.testing.expectEqualStrings("myFn", info.name());
    try std.testing.expectEqualStrings("myFn", info.selfExprName().?);
    try std.testing.expect(info.flags().is_async);
    try std.testing.expect(!info.flags().is_generator);
}
