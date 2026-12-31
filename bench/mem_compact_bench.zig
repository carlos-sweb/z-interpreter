//! Phase 5 compact-memory benchmark (baseline vs Cuts 5A–5D).
//!
//! Measures allocation count, peak live bytes, total allocated bytes, and
//! wall-clock milliseconds using a CountingAllocator wrapping smp_allocator.
const std = @import("std");
const zinterpreter = @import("zinterpreter");
const abi_rt = @import("abi_rt");
const zvalue = @import("zvalue");

const CountingAllocator = struct {
    child: std.mem.Allocator,
    alloc_count: usize = 0,
    total_bytes: usize = 0,
    live_bytes: usize = 0,
    peak_live_bytes: usize = 0,

    fn reset(self: *CountingAllocator) void {
        self.alloc_count = 0;
        self.total_bytes = 0;
        self.live_bytes = 0;
        self.peak_live_bytes = 0;
    }

    fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = allocFn,
        .resize = resizeFn,
        .remap = remapFn,
        .free = freeFn,
    };

    fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.alloc_count += 1;
        self.total_bytes += len;
        self.live_bytes += len;
        if (self.live_bytes > self.peak_live_bytes) self.peak_live_bytes = self.live_bytes;
        return ptr;
    }

    fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
        if (new_len >= memory.len) {
            const delta = new_len - memory.len;
            self.total_bytes += delta;
            self.live_bytes += delta;
            if (self.live_bytes > self.peak_live_bytes) self.peak_live_bytes = self.live_bytes;
        } else {
            self.live_bytes -|= (memory.len - new_len);
        }
        return true;
    }

    fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        if (new_len >= memory.len) {
            const delta = new_len - memory.len;
            self.total_bytes += delta;
            self.live_bytes += delta;
            if (self.live_bytes > self.peak_live_bytes) self.peak_live_bytes = self.live_bytes;
        } else {
            self.live_bytes -|= (memory.len - new_len);
        }
        return ptr;
    }

    fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.live_bytes -|= memory.len;
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

fn printRow(name: []const u8, ca: *const CountingAllocator, elapsed_ns: u64) void {
    std.debug.print("{s: <30} {d: >10} {d: >12.2} {d: >12.2} {d: >9.2}\n", .{
        name,
        ca.alloc_count,
        @as(f64, @floatFromInt(ca.peak_live_bytes)) / (1024.0 * 1024.0),
        @as(f64, @floatFromInt(ca.total_bytes)) / (1024.0 * 1024.0),
        @as(f64, @floatFromInt(elapsed_ns)) / @as(f64, std.time.ns_per_ms),
    });
}

fn benchRowsJs(io: std.Io, ca: *CountingAllocator) !void {
    ca.reset();
    var output = std.Io.Writer.Allocating.init(std.heap.page_allocator);
    defer output.deinit();
    var interp = try zinterpreter.Interpreter.init(ca.allocator(), &output.writer);
    defer interp.deinit();

    const start = std.Io.Clock.awake.now(io);
    const res = try interp.run(
        \\const rows = new Array(100000);
        \\for (let i = 0; i < 100000; i++) {
        \\    rows[i] = { id: i, code: "USR_" + i, active: true, total: i * 1.5 };
        \\}
        \\rows.length;
    );
    const elapsed_ns: u64 = @intCast(start.untilNow(io, .awake).nanoseconds);
    defer res.deinit();
    if (!res.isNumber() or res.asNumber() != 100000.0) return error.UnexpectedResult;
    printRow("rows_100k_js_literal", ca, elapsed_ns);
}

fn benchRowsTemplateHostApi(io: std.Io, ca: *CountingAllocator) !void {
    ca.reset();
    var output = std.Io.Writer.Allocating.init(std.heap.page_allocator);
    defer output.deinit();
    var interp = try zinterpreter.Interpreter.init(ca.allocator(), &output.writer);
    defer interp.deinit();

    const rt: *abi_rt.RtHandle = @ptrCast(&interp);
    const api = abi_rt.zrt_host_api();
    const keys = [_]abi_rt.SliceView{
        .{ .ptr = "id", .len = 2 },
        .{ .ptr = "code", .len = 4 },
        .{ .ptr = "active", .len = 6 },
        .{ .ptr = "total", .len = 5 },
    };
    const tmpl = api.new_object_template(rt, &keys, keys.len) orelse return error.OutOfMemory;

    const start = std.Io.Clock.awake.now(io);
    const rows = try std.heap.page_allocator.alloc(abi_rt.JsBits, 100_000);
    defer std.heap.page_allocator.free(rows);
    var sbuf: [24]u8 = undefined;
    for (rows, 0..) |*slot, i| {
        const code_slice = try std.fmt.bufPrint(&sbuf, "USR_{d}", .{i});
        const code_res = api.new_string_utf8(rt, code_slice.ptr, code_slice.len);
        if (code_res.err_code != @backingInt(abi_rt.ErrCode.ok)) return error.OutOfMemory;
        const vals = [_]abi_rt.JsBits{
            @bitCast(@as(f64, @floatFromInt(i))),
            code_res.val,
            0xFFF9_0000_0000_0003, // TAG_TRUE
            @bitCast(@as(f64, @floatFromInt(i)) * 1.5),
        };
        const obj_res = api.new_object_from_template_move(rt, tmpl, &vals, vals.len);
        if (obj_res.err_code != @backingInt(abi_rt.ErrCode.ok)) return error.OutOfMemory;
        slot.* = obj_res.val;
    }
    const arr_res = api.new_array_with_elems_move(rt, rows.ptr, rows.len);
    if (arr_res.err_code != @backingInt(abi_rt.ErrCode.ok)) return error.OutOfMemory;
    const elapsed_ns: u64 = @intCast(start.untilNow(io, .awake).nanoseconds);
    const arr_val: zvalue.JSValue = .{ .bits = arr_res.val };
    defer arr_val.deinit();
    printRow("rows_100k_template_move", ca, elapsed_ns);
}

fn benchShortStrings(io: std.Io, ca: *CountingAllocator) !void {
    ca.reset();
    var output = std.Io.Writer.Allocating.init(std.heap.page_allocator);
    defer output.deinit();
    var interp = try zinterpreter.Interpreter.init(ca.allocator(), &output.writer);
    defer interp.deinit();

    const sso_probe = try interp.run("\"k_199999_val\"");
    defer sso_probe.deinit();
    if (!sso_probe.isString() or !sso_probe.asString().value.isInline()) return error.UnexpectedResult;

    ca.reset();
    const start = std.Io.Clock.awake.now(io);
    const res = try interp.run(
        \\let totalLen = 0;
        \\for (let i = 0; i < 200000; i++) {
        \\    const s = ("  k_" + i + "_val  ").trim().slice(0, 12);
        \\    totalLen += s.length;
        \\}
        \\totalLen;
    );
    const elapsed_ns: u64 = @intCast(start.untilNow(io, .awake).nanoseconds);
    defer res.deinit();
    if (!res.isNumber() or res.asNumber() <= 0) return error.UnexpectedResult;
    printRow("short_strings_200k_sso", ca, elapsed_ns);
}

fn benchExternalStrings(io: std.Io, ca: *CountingAllocator) !void {
    const ExtCounter = struct {
        finalized: usize = 0,
        fn fin(_: [*]const u8, _: usize, ctx: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.finalized += 1;
        }
    };

    var output = std.Io.Writer.Allocating.init(std.heap.page_allocator);
    defer output.deinit();
    var interp = try zinterpreter.Interpreter.init(ca.allocator(), &output.writer);
    defer interp.deinit();

    const rt: *abi_rt.RtHandle = @ptrCast(&interp);
    const api = abi_rt.zrt_host_api();
    const sample = "EXT_ROW_PAYLOAD_ZERO_COPY_36_BYTES!!";
    var counter: ExtCounter = .{};

    ca.reset();
    const start = std.Io.Clock.awake.now(io);
    var total_bytes: usize = 0;
    for (0..200_000) |_| {
        const res = api.new_external_string_utf8(rt, sample.ptr, sample.len, ExtCounter.fin, @ptrCast(&counter));
        if (res.err_code != @backingInt(abi_rt.ErrCode.ok)) return error.OutOfMemory;
        var sv: abi_rt.SliceView = .{};
        if (!api.string_slice(res.val, &sv) or sv.ptr != sample.ptr) return error.UnexpectedResult;
        total_bytes += sv.len;
        (zvalue.JSValue{ .bits = res.val }).deinit();
    }
    const elapsed_ns: u64 = @intCast(start.untilNow(io, .awake).nanoseconds);
    if (total_bytes != 200_000 * sample.len or counter.finalized != 200_000) return error.UnexpectedResult;
    printRow("external_strings_200k", ca, elapsed_ns);
}

fn benchGcSweep(io: std.Io, ca: *CountingAllocator) !void {
    ca.reset();
    var output = std.Io.Writer.Allocating.init(std.heap.page_allocator);
    defer output.deinit();
    var interp = try zinterpreter.Interpreter.init(ca.allocator(), &output.writer);
    defer interp.deinit();

    const setup = try interp.run(
        \\const __objs = new Array(100000);
        \\const __strs = new Array(500000);
        \\for (let i = 0; i < 100000; i++) {
        \\    __objs[i] = { a: i, b: i + 1 };
        \\}
        \\for (let i = 0; i < 500000; i++) {
        \\    __strs[i] = "s_" + i;
        \\}
        \\__objs.length + __strs.length;
    );
    defer setup.deinit();

    ca.reset();
    const start = std.Io.Clock.awake.now(io);
    interp.collectGarbage();
    const elapsed_ns: u64 = @intCast(start.untilNow(io, .awake).nanoseconds);
    printRow("gc_sweep_100k_obj_500k_str", ca, elapsed_ns);
}

pub fn main() !void {
    var threaded = std.Io.Threaded.init(std.heap.page_allocator, .{
        .async_limit = .nothing,
        .concurrent_limit = .nothing,
    });
    defer threaded.deinit();
    const io = threaded.io();

    var ca = CountingAllocator{ .child = std.heap.smp_allocator };
    std.debug.print("{s: <30} {s: >10} {s: >12} {s: >12} {s: >9}\n", .{
        "benchmark",
        "allocs",
        "peak_MiB",
        "total_MiB",
        "ms",
    });
    try benchRowsJs(io, &ca);
    try benchRowsTemplateHostApi(io, &ca);
    try benchShortStrings(io, &ca);
    try benchExternalStrings(io, &ca);
    try benchGcSweep(io, &ca);
}
