//! Full ECMA-262 JSON builtin C-ABI provider (`libzjson_builtin.{a,lib,so}`).
//! Links alongside `libzrun-core` when `json = true`.

const zjson = @import("zjson");
const Interpreter = @import("interpreter.zig").Interpreter;
const json_builtins = @import("json_builtins.zig");

export fn zrun_json_install(interp_ptr: *anyopaque) c_int {
    const self: *Interpreter = @ptrCast(@alignCast(interp_ptr));
    json_builtins.install(self) catch return -1;
    return 0;
}

export fn zrun_json_parse_module(
    interp_ptr: *anyopaque,
    src_ptr: [*]const u8,
    src_len: usize,
    out_bits: *u64,
) c_int {
    const self: *Interpreter = @ptrCast(@alignCast(interp_ptr));
    const gc = self.gc_allocator;
    const parsed = zjson.parse(gc, src_ptr[0..src_len]) catch |err| switch (err) {
        error.OutOfMemory => return -3,
        else => return -1,
    };
    self.gcAdoptTree(parsed) catch return -3;
    out_bits.* = parsed.bits;
    return 0;
}
