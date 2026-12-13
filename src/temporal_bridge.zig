//! Link-time boundary for TC39 Temporal (`temporal-external` build option).
//!
//! When `build_options.temporal_external == false` (default for direct builds &
//! `z-interpreter` unit tests), calls `temporal_builtins` / `ztemporal` directly.
//! When `build_options.temporal_external == true` (used by `libzrun-core`), calls
//! 4 `extern "c"` symbols satisfied at link time by either:
//!   - `libztemporal_builtin.{a,lib,so}` (full 4,611/4,611 Test262 Temporal + TZDB), or
//!   - `libztemporal_stub.{a,lib,so}` (~2 KB stub with 0 Temporal/TZDB weight).

const std = @import("std");
const Allocator = std.mem.Allocator;
const build_options = @import("build_options");
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;
const Interpreter = @import("interpreter.zig").Interpreter;

extern "c" fn zrun_temporal_install(interp_ptr: *anyopaque) c_int;
extern "c" fn zrun_temporal_install_tags(interp_ptr: *anyopaque, tag_ptr: [*]const u8, tag_len: usize) c_int;
extern "c" fn zrun_temporal_from_epoch_ms(interp_ptr: *anyopaque, ms: i64, out_bits: *u64) c_int;
extern "c" fn zrun_temporal_format_inspect(tv_ptr: *const anyopaque, buf: [*]u8, cap: usize) usize;

pub fn install(self: *Interpreter) !void {
    if (comptime build_options.temporal_external) {
        if (zrun_temporal_install(@ptrCast(self)) != 0) return error.OutOfMemory;
    } else {
        try @import("temporal_builtins.zig").install(self);
    }
}

pub fn installTags(self: *Interpreter, tag_key: []const u8) !void {
    if (comptime build_options.temporal_external) {
        if (zrun_temporal_install_tags(@ptrCast(self), tag_key.ptr, tag_key.len) != 0) return error.OutOfMemory;
    } else {
        try @import("temporal_builtins.zig").installTags(self, tag_key);
    }
}

pub fn dateToTemporalInstant(self: *Interpreter, ms: i64) anyerror!JSValue {
    if (comptime build_options.temporal_external) {
        var bits: u64 = 0;
        const rc = zrun_temporal_from_epoch_ms(@ptrCast(self), ms, &bits);
        return switch (rc) {
            0 => @bitCast(bits),
            -2 => self.throwError(.reference_error, "Temporal is disabled (set temporal = true in zrun.toml)", .{}),
            else => self.throwError(.range_error, "Invalid Date", .{}),
        };
    } else {
        const instant = @import("ztemporal").Instant.fromEpochMilliseconds(ms) catch
            return self.throwError(.range_error, "Invalid Date", .{});
        return self.gcNewTemporal(.{ .instant = instant });
    }
}

pub fn formatInspect(allocator: Allocator, buf: *std.ArrayList(u8), tv: zvalue.TemporalValue) !void {
    if (comptime build_options.temporal_external) {
        var tmp: [256]u8 = undefined;
        const n = zrun_temporal_format_inspect(@ptrCast(&tv), &tmp, tmp.len);
        if (n > 0) {
            try buf.appendSlice(allocator, tmp[0..@min(n, tmp.len)]);
        } else {
            try buf.appendSlice(allocator, "<invalid>");
        }
    } else {
        switch (tv) {
            .plain_date => |v| try appendIso(allocator, buf, v.toString(allocator, .{})),
            .plain_time => |v| try appendIso(allocator, buf, v.toString(allocator, .{})),
            .plain_date_time => |v| try appendIso(allocator, buf, v.toString(allocator, .{})),
            .plain_year_month => |v| try appendIso(allocator, buf, v.toString(allocator, .{})),
            .plain_month_day => |v| try appendIso(allocator, buf, v.toString(allocator, .{})),
            .instant => |v| try appendIso(allocator, buf, v.toString(allocator, .{})),
            .duration => |v| try appendIso(allocator, buf, v.toString(allocator, .{})),
            .zoned_date_time => try buf.appendSlice(allocator, "<unsupported>"),
        }
    }
}

fn appendIso(allocator: Allocator, buf: *std.ArrayList(u8), res: anyerror![]u8) !void {
    if (res) |s| {
        defer allocator.free(s);
        try buf.appendSlice(allocator, s);
    } else |_| {
        try buf.appendSlice(allocator, "<invalid>");
    }
}
