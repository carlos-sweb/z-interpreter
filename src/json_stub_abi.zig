//! Minimal (~1.2 KB) stub provider (`libzjson_stub.{a,lib,so}`) linked when
//! `json = false` in `zrun.toml` or `-Djson=false`.
//!
//! Exports the exact subset of `z-json v1.0.0` C-ABI symbols referenced by
//! `json_bridge.zig` when `json_external = true`. Returning `0` from
//! `zjson_abi_version()` tells `json_bridge` that JSON is disabled so
//! `globalThis.JSON` is not installed and `.json` modules throw `ReferenceError`.

const std = @import("std");

const ZJsonDocument = opaque {};
const ZJsonStr = extern struct {
    ptr: ?[*]const u8,
    len: usize,
};

const INVALID_INDEX: usize = std.math.maxInt(usize);
const INVALID_TAG: u32 = std.math.maxInt(u32);
const null_str: ZJsonStr = .{ .ptr = null, .len = 0 };

export fn zjson_abi_version() callconv(.c) u32 {
    return 0;
}

export fn zjson_parse_opts(_: ?[*]const u8, _: usize, _: u32, _: bool) callconv(.c) ?*ZJsonDocument {
    return null;
}

export fn zjson_free(_: ?*ZJsonDocument) callconv(.c) void {}

export fn zjson_doc_root(_: ?*const ZJsonDocument) callconv(.c) usize {
    return INVALID_INDEX;
}

export fn zjson_node_tag(_: ?*const ZJsonDocument, _: usize) callconv(.c) u32 {
    return INVALID_TAG;
}

export fn zjson_node_i64(_: ?*const ZJsonDocument, _: usize) callconv(.c) i64 {
    return 0;
}

export fn zjson_node_u64(_: ?*const ZJsonDocument, _: usize) callconv(.c) u64 {
    return 0;
}

export fn zjson_node_f64(_: ?*const ZJsonDocument, _: usize) callconv(.c) f64 {
    return 0.0;
}

export fn zjson_node_str(_: ?*const ZJsonDocument, _: usize) callconv(.c) ZJsonStr {
    return null_str;
}

export fn zjson_array_first(_: ?*const ZJsonDocument, _: usize) callconv(.c) usize {
    return INVALID_INDEX;
}

export fn zjson_array_next(_: ?*const ZJsonDocument, _: usize, _: usize) callconv(.c) usize {
    return INVALID_INDEX;
}

export fn zjson_object_first(_: ?*const ZJsonDocument, _: usize) callconv(.c) usize {
    return INVALID_INDEX;
}

export fn zjson_object_next(_: ?*const ZJsonDocument, _: usize, _: usize) callconv(.c) usize {
    return INVALID_INDEX;
}

export fn zjson_object_key(_: ?*const ZJsonDocument, _: usize) callconv(.c) ZJsonStr {
    return null_str;
}

export fn zjson_object_val(_: ?*const ZJsonDocument, _: usize) callconv(.c) usize {
    return INVALID_INDEX;
}
