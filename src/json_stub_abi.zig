//! Minimal (~1.5 KB) stub provider (`libzjson_stub.{a,lib,so}`) linked when
//! `json = false` in `zrun.toml` or `-Djson=false`.
//! Excludes `json_builtins.zig` and `z-json` from the final binary.

export fn zrun_json_install(interp_ptr: *anyopaque) c_int {
    _ = interp_ptr;
    return 0;
}

export fn zrun_json_parse_module(
    interp_ptr: *anyopaque,
    src_ptr: [*]const u8,
    src_len: usize,
    out_bits: *u64,
) c_int {
    _ = interp_ptr;
    _ = src_ptr;
    _ = src_len;
    out_bits.* = 0;
    return -2; // signals ReferenceError("JSON is disabled (set json = true in zrun.toml)")
}
