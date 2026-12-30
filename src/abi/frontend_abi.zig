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

comptime {
    std.debug.assert(@sizeOf(FeFnFlags) == 1);
    std.debug.assert(@sizeOf(FeDynFnStatus) == 1);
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
