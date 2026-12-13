//! Minimal (~2 KB) stub provider (`libztemporal_stub.{a,lib,so}`) linked when
//! `temporal = false` in `zrun.toml` or `-Dtemporal=false`.
//! Excludes all 4,044 lines of `temporal_builtins.zig`, `z-temporal`, and the
//! 2.4 MB IANA TZDB (`z-date/src/zones/`) from the final binary.

export fn zrun_temporal_install(interp_ptr: *anyopaque) c_int {
    _ = interp_ptr;
    return 0;
}

export fn zrun_temporal_install_tags(interp_ptr: *anyopaque, tag_ptr: [*]const u8, tag_len: usize) c_int {
    _ = interp_ptr;
    _ = tag_ptr;
    _ = tag_len;
    return 0;
}

export fn zrun_temporal_from_epoch_ms(interp_ptr: *anyopaque, ms: i64, out_bits: *u64) c_int {
    _ = interp_ptr;
    _ = ms;
    out_bits.* = 0;
    return -2; // signals ReferenceError("Temporal is disabled...")
}

export fn zrun_temporal_format_inspect(tv_ptr: *const anyopaque, buf: [*]u8, cap: usize) usize {
    _ = tv_ptr;
    const msg = "<Temporal disabled>";
    const n = @min(msg.len, cap);
    @memcpy(buf[0..n], msg[0..n]);
    return n;
}
