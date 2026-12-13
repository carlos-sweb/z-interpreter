//! Full TC39 Temporal builtin C-ABI provider (`libztemporal_builtin.{a,lib,so}`).
//! Links alongside `libzrun-core` when `temporal = true` (4,611/4,611 Test262).

const std = @import("std");
const zvalue = @import("zvalue");
const ztemporal = @import("ztemporal");
const Interpreter = @import("interpreter.zig").Interpreter;
const temporal_builtins = @import("temporal_builtins.zig");

const gpa = std.heap.smp_allocator;

export fn zrun_temporal_install(interp_ptr: *anyopaque) c_int {
    const self: *Interpreter = @ptrCast(@alignCast(interp_ptr));
    temporal_builtins.install(self) catch return -1;
    return 0;
}

export fn zrun_temporal_install_tags(interp_ptr: *anyopaque, tag_ptr: [*]const u8, tag_len: usize) c_int {
    const self: *Interpreter = @ptrCast(@alignCast(interp_ptr));
    temporal_builtins.installTags(self, tag_ptr[0..tag_len]) catch return -1;
    return 0;
}

export fn zrun_temporal_from_epoch_ms(interp_ptr: *anyopaque, ms: i64, out_bits: *u64) c_int {
    const self: *Interpreter = @ptrCast(@alignCast(interp_ptr));
    const instant = ztemporal.Instant.fromEpochMilliseconds(ms) catch return -1;
    const val = self.gcNewTemporal(.{ .instant = instant }) catch return -1;
    out_bits.* = @bitCast(val);
    return 0;
}

export fn zrun_temporal_format_inspect(tv_ptr: *const anyopaque, buf: [*]u8, cap: usize) usize {
    const tv: *const zvalue.TemporalValue = @ptrCast(@alignCast(tv_ptr));
    const s_opt: ?[]u8 = switch (tv.*) {
        .plain_date => |v| v.toString(gpa, .{}) catch null,
        .plain_time => |v| v.toString(gpa, .{}) catch null,
        .plain_date_time => |v| v.toString(gpa, .{}) catch null,
        .plain_year_month => |v| v.toString(gpa, .{}) catch null,
        .plain_month_day => |v| v.toString(gpa, .{}) catch null,
        .instant => |v| v.toString(gpa, .{}) catch null,
        .duration => |v| v.toString(gpa, .{}) catch null,
        .zoned_date_time => null,
    };
    if (s_opt) |s| {
        defer gpa.free(s);
        const n = @min(s.len, cap);
        @memcpy(buf[0..n], s[0..n]);
        return n;
    }
    const fallback = if (tv.* == .zoned_date_time) "<unsupported>" else "<invalid>";
    const n = @min(fallback.len, cap);
    @memcpy(buf[0..n], fallback[0..n]);
    return n;
}
