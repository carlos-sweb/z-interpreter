//! Minimal (~1.2 KB) stub provider (`libztoml_stub.{a,lib,so}`) linked when
//! `toml = false` in `zrun.toml` or when testing `-Dtoml-external=true` without
//! an external `libztoml.a`.
//!
//! Exports the exact 15 `z-toml v1.0.0` C-ABI symbols referenced by
//! `toml_bridge.zig`. Returning `0` from `ztoml_abi_version()` tells
//! `toml_bridge.isEnabled()` (`== 1`) that TOML is disabled so `globalThis.TOML`
//! is not installed.

const std = @import("std");

const ZTomlDocument = opaque {};
const ZTomlStr = extern struct {
    ptr: ?[*]const u8,
    len: usize,
};
const ZTomlDateTime = extern struct {
    kind: u8,
    month: u8,
    day: u8,
    hour: u8,
    minute: u8,
    second: u8,
    frac_digits: u8,
    is_utc_z: bool,
    year: u16,
    offset_minutes: i16,
    nanosecond: u32,
};
const ZTomlErrorInfo = extern struct {
    code: u32,
    name: [*:0]const u8,
    message: [*:0]const u8,
    offset: usize,
    line: u32,
    column: u32,
};

const INVALID_INDEX: usize = std.math.maxInt(usize);
const INVALID_TAG: u32 = std.math.maxInt(u32);
const null_str: ZTomlStr = .{ .ptr = null, .len = 0 };

export fn ztoml_abi_version() callconv(.c) u32 {
    return 0;
}

export fn ztoml_last_error_code() callconv(.c) u32 {
    return 0;
}

export fn ztoml_error_name(_: u32) callconv(.c) [*:0]const u8 {
    return "";
}

export fn ztoml_last_error_message() callconv(.c) [*:0]const u8 {
    return "";
}

export fn ztoml_last_error_info(_: ?*ZTomlErrorInfo) callconv(.c) bool {
    return false;
}

export fn ztoml_validate(_: ?[*]const u8, _: usize) callconv(.c) bool {
    return false;
}

export fn ztoml_parse(_: ?[*]const u8, _: usize) callconv(.c) ?*ZTomlDocument {
    return null;
}

export fn ztoml_free(_: ?*ZTomlDocument) callconv(.c) void {}

export fn ztoml_doc_root(_: ?*const ZTomlDocument) callconv(.c) usize {
    return INVALID_INDEX;
}

export fn ztoml_node_tag(_: ?*const ZTomlDocument, _: usize) callconv(.c) u32 {
    return INVALID_TAG;
}

export fn ztoml_node_bool(_: ?*const ZTomlDocument, _: usize) callconv(.c) bool {
    return false;
}

export fn ztoml_node_i64(_: ?*const ZTomlDocument, _: usize) callconv(.c) i64 {
    return 0;
}

export fn ztoml_node_f64(_: ?*const ZTomlDocument, _: usize) callconv(.c) f64 {
    return 0.0;
}

export fn ztoml_node_str(_: ?*const ZTomlDocument, _: usize) callconv(.c) ZTomlStr {
    return null_str;
}

export fn ztoml_node_datetime(_: ?*const ZTomlDocument, _: usize, _: ?*ZTomlDateTime) callconv(.c) bool {
    return false;
}

export fn ztoml_node_len(_: ?*const ZTomlDocument, _: usize) callconv(.c) usize {
    return 0;
}

export fn ztoml_array_at(_: ?*const ZTomlDocument, _: usize, _: usize) callconv(.c) usize {
    return INVALID_INDEX;
}

export fn ztoml_table_key_at(_: ?*const ZTomlDocument, _: usize, _: usize) callconv(.c) ZTomlStr {
    return null_str;
}

export fn ztoml_table_val_at(_: ?*const ZTomlDocument, _: usize, _: usize) callconv(.c) usize {
    return INVALID_INDEX;
}
