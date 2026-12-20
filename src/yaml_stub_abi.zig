//! Minimal (~1.2 KB) stub provider (`libzyaml_stub.{a,lib,so}`) linked when
//! `yaml = false` in `zrun.toml` or when testing `-Dyaml-external=true` without
//! an external `libzyaml.a`.
//!
//! Exports the exact 17 `z-yaml v1.0.0` C-ABI symbols referenced by
//! `yaml_bridge.zig`. Returning `0` from `zyaml_abi_version()` tells
//! `yaml_bridge.isEnabled()` (`== 1`) that YAML is disabled so `globalThis.YAML`
//! is not installed.

const std = @import("std");

const ZYamlDocument = opaque {};
const ZYamlStr = extern struct {
    ptr: ?[*]const u8,
    len: usize,
};
const ZYamlErrorInfo = extern struct {
    code: u32,
    name: [*:0]const u8,
    message: [*:0]const u8,
    offset: usize,
    line: u32,
    column: u32,
};

const INVALID_INDEX: usize = std.math.maxInt(usize);
const INVALID_TAG: u32 = std.math.maxInt(u32);
const null_str: ZYamlStr = .{ .ptr = null, .len = 0 };

export fn zyaml_abi_version() callconv(.c) u32 {
    return 0;
}

export fn zyaml_last_error_code() callconv(.c) u32 {
    return 0;
}

export fn zyaml_error_name(_: u32) callconv(.c) [*:0]const u8 {
    return "";
}

export fn zyaml_last_error_message() callconv(.c) [*:0]const u8 {
    return "";
}

export fn zyaml_last_error_info(_: ?*ZYamlErrorInfo) callconv(.c) bool {
    return false;
}

export fn zyaml_validate(_: ?[*]const u8, _: usize) callconv(.c) bool {
    return false;
}

export fn zyaml_parse(_: ?[*]const u8, _: usize) callconv(.c) ?*ZYamlDocument {
    return null;
}

export fn zyaml_parse_all(_: ?[*]const u8, _: usize) callconv(.c) ?*ZYamlDocument {
    return null;
}

export fn zyaml_free(_: ?*ZYamlDocument) callconv(.c) void {}

export fn zyaml_doc_count(_: ?*const ZYamlDocument) callconv(.c) usize {
    return 0;
}

export fn zyaml_doc_root(_: ?*const ZYamlDocument) callconv(.c) usize {
    return INVALID_INDEX;
}

export fn zyaml_doc_root_at(_: ?*const ZYamlDocument, _: usize) callconv(.c) usize {
    return INVALID_INDEX;
}

export fn zyaml_node_tag(_: ?*const ZYamlDocument, _: usize) callconv(.c) u32 {
    return INVALID_TAG;
}

export fn zyaml_node_bool(_: ?*const ZYamlDocument, _: usize) callconv(.c) bool {
    return false;
}

export fn zyaml_node_i64(_: ?*const ZYamlDocument, _: usize) callconv(.c) i64 {
    return 0;
}

export fn zyaml_node_f64(_: ?*const ZYamlDocument, _: usize) callconv(.c) f64 {
    return 0.0;
}

export fn zyaml_node_str(_: ?*const ZYamlDocument, _: usize) callconv(.c) ZYamlStr {
    return null_str;
}

export fn zyaml_node_len(_: ?*const ZYamlDocument, _: usize) callconv(.c) usize {
    return 0;
}

export fn zyaml_seq_at(_: ?*const ZYamlDocument, _: usize, _: usize) callconv(.c) usize {
    return INVALID_INDEX;
}

export fn zyaml_map_key_at(_: ?*const ZYamlDocument, _: usize, _: usize) callconv(.c) ZYamlStr {
    return null_str;
}

export fn zyaml_map_val_at(_: ?*const ZYamlDocument, _: usize, _: usize) callconv(.c) usize {
    return INVALID_INDEX;
}
