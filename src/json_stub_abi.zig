//! Minimal (~1.2 KB) stub provider (`libzjson_stub.{a,lib,so}`) linked when
//! `json = false` in `zrun.toml` or `-Djson=false`.
//! Excludes `json_builtins.zig` and `z-json` from the final binary.

export fn zrun_json_install(ctx: *anyopaque, vtable: *const anyopaque) callconv(.c) c_int {
    _ = ctx;
    _ = vtable;
    return 0;
}

export fn zrun_json_parse_module(
    ctx: *anyopaque,
    vtable: *const anyopaque,
    src_ptr: [*]const u8,
    src_len: usize,
    out_bits: *u64,
) callconv(.c) c_int {
    _ = ctx;
    _ = vtable;
    _ = src_ptr;
    _ = src_len;
    out_bits.* = 0;
    return -2; // signals ReferenceError("JSON is disabled (set json = true in zrun.toml)")
}
