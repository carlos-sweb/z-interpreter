//! Link-time boundary for ECMA-262 JSON (`json-external` build option).
//!
//! When `build_options.json_external == false` (default for direct builds &
//! `z-interpreter` unit tests / Test262), calls `json_builtins` / `zjson` directly.
//! When `build_options.json_external == true` (used by `libzrun-core`), calls
//! 2 `extern` C-ABI symbols satisfied at link time by either:
//!   - `libzjson_builtin.{a,lib,so}` (full ECMA-262 JSON + `z-json` module parser), or
//!   - `libzjson_stub.{a,lib,so}` (~1.5 KB stub with 0 `z-json` / `json_builtins` weight).

const build_options = @import("build_options");
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;
const Interpreter = @import("interpreter.zig").Interpreter;

extern fn zrun_json_install(interp_ptr: *anyopaque) c_int;
extern fn zrun_json_parse_module(
    interp_ptr: *anyopaque,
    src_ptr: [*]const u8,
    src_len: usize,
    out_bits: *u64,
) c_int;

pub fn install(self: *Interpreter) !void {
    if (comptime build_options.json_external) {
        if (zrun_json_install(@ptrCast(self)) != 0) return error.OutOfMemory;
    } else {
        try @import("json_builtins.zig").install(self);
    }
}

pub fn parseModule(self: *Interpreter, source: []const u8, specifier: []const u8) !JSValue {
    if (comptime build_options.json_external) {
        var bits: u64 = 0;
        const rc = zrun_json_parse_module(@ptrCast(self), source.ptr, source.len, &bits);
        return switch (rc) {
            0 => JSValue{ .bits = bits },
            -2 => self.throwError(.reference_error, "JSON is disabled (set json = true in zrun.toml)", .{}),
            -3 => error.OutOfMemory,
            else => self.throwError(.syntax_error, "Unexpected token in JSON module '{s}'", .{specifier}),
        };
    } else {
        const gc = self.gc_allocator;
        const parsed = @import("zjson").parse(gc, source) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return self.throwError(.syntax_error, "Unexpected token in JSON module '{s}'", .{specifier}),
        };
        try self.gcAdoptTree(parsed);
        return parsed;
    }
}
