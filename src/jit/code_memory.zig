//! Portable W^X executable code memory manager for the JIT.
//!
//! Design:
//! - Uses `std.heap.pageSize()` at runtime (safe on 4 KiB, 16 KiB, and 64 KiB
//!   page kernels such as Apple Silicon and ARM64 Linux).
//! - Sub-allocates small JIT functions / OSR loops from thread-local 64 KiB
//!   W^X slabs so we avoid 1 `mmap` VMA per compiled snippet while guaranteeing
//!   another thread can never execute from a slab being flipped to RW.
//! - Tracks `live_count` per slab and immediately `munmap`s empty slabs so
//!   worker teardown and unit tests leave zero lingering mappings.
//! - Provides OS/architecture-specific W^X protection and I-cache invalidation
//!   hooks for Linux, macOS (x86_64 & Apple Silicon MAP_JIT), and Windows.

const std = @import("std");
const builtin = @import("builtin");

pub const is_supported_os = switch (builtin.os.tag) {
    .linux, .macos, .windows => true,
    else => false,
};

pub const CODE_ALIGN: usize = 16;

pub const CodeAllocation = struct {
    ptr: [*]align(CODE_ALIGN) u8,
    len: usize,
    /// Non-zero iff this allocation owns a dedicated OS mapping (not slab-backed).
    mapped_len: usize = 0,
    /// Index into the thread-local slab table when slab-backed, or `DEDICATED`.
    slab_idx: u16 = DEDICATED,

    pub const DEDICATED: u16 = std.math.maxInt(u16);

    pub inline fn slice(self: CodeAllocation) []const u8 {
        return self.ptr[0..self.len];
    }
};

const SLAB_TARGET_BYTES: usize = 64 * 1024;
const MAX_TL_SLABS: usize = 64;
const TRAP_BYTE: u8 = if (builtin.cpu.arch == .x86_64) 0xCC else 0x00;

const Slab = struct {
    base: ?[*]align(std.heap.page_size_min) u8 = null,
    len: usize = 0,
    used: usize = 0,
    live_count: u32 = 0,
};

threadlocal var tl_slabs: [MAX_TL_SLABS]Slab = @splat(.{});

pub inline fn runtimePageSize() usize {
    return std.heap.pageSize();
}

pub fn activeSlabCount() usize {
    var count: usize = 0;
    for (tl_slabs) |s| {
        if (s.base != null) count += 1;
    }
    return count;
}

pub fn activeSlabLiveAllocations() usize {
    var total: usize = 0;
    for (tl_slabs) |s| {
        if (s.base != null) total += s.live_count;
    }
    return total;
}

pub noinline fn allocExecutable(code: []const u8) !CodeAllocation {
    if (!comptime is_supported_os) return error.UnsupportedPlatform;
    if (code.len == 0) return error.EmptyCode;

    const page_size = runtimePageSize();
    const aligned_len = std.mem.alignForward(usize, code.len, CODE_ALIGN);
    const slab_bytes = std.mem.alignForward(usize, SLAB_TARGET_BYTES, page_size);

    if (aligned_len <= slab_bytes) {
        var free_idx: ?usize = null;
        for (&tl_slabs, 0..) |*s, idx| {
            if (s.base) |base| {
                if (s.used + aligned_len <= s.len) {
                    const mem = base[0..s.len];
                    const offset = s.used;
                    try beginWrite(mem);
                    @memcpy(mem[offset .. offset + code.len], code);
                    if (aligned_len > code.len) {
                        @memset(mem[offset + code.len .. offset + aligned_len], TRAP_BYTE);
                    }
                    try endWriteAndProtectExec(mem, mem[offset .. offset + aligned_len]);
                    s.used = offset + aligned_len;
                    s.live_count += 1;
                    return .{
                        .ptr = @alignCast(base + offset),
                        .len = code.len,
                        .mapped_len = 0,
                        .slab_idx = @intCast(idx),
                    };
                }
            } else if (free_idx == null) {
                free_idx = idx;
            }
        }

        if (free_idx) |idx| {
            const mem = try mapCodePages(slab_bytes);
            errdefer unmapCodePages(mem);
            try beginInitialWrite(mem);
            @memcpy(mem[0..code.len], code);
            if (aligned_len > code.len) {
                @memset(mem[code.len..aligned_len], TRAP_BYTE);
            }
            try endWriteAndProtectExec(mem, mem[0..aligned_len]);
            tl_slabs[idx] = .{
                .base = mem.ptr,
                .len = mem.len,
                .used = aligned_len,
                .live_count = 1,
            };
            return .{
                .ptr = mem.ptr,
                .len = code.len,
                .mapped_len = 0,
                .slab_idx = @intCast(idx),
            };
        }
    }

    // Dedicated mapping fallback for oversized functions or when all TLS slabs are full.
    const alloc_len = std.mem.alignForward(usize, code.len, page_size);
    const mem = try mapCodePages(alloc_len);
    errdefer unmapCodePages(mem);
    try beginInitialWrite(mem);
    @memcpy(mem[0..code.len], code);
    try endWriteAndProtectExec(mem, mem[0..code.len]);
    return .{
        .ptr = mem.ptr,
        .len = code.len,
        .mapped_len = mem.len,
        .slab_idx = CodeAllocation.DEDICATED,
    };
}

pub noinline fn freeExecutable(alloc: CodeAllocation) void {
    if (!comptime is_supported_os) return;
    if (alloc.slab_idx == CodeAllocation.DEDICATED) {
        const aligned_ptr: [*]align(std.heap.page_size_min) u8 = @alignCast(alloc.ptr);
        unmapCodePages(aligned_ptr[0..alloc.mapped_len]);
        return;
    }
    const s = &tl_slabs[alloc.slab_idx];
    std.debug.assert(s.base != null and s.live_count > 0);
    s.live_count -= 1;
    if (s.live_count == 0) {
        unmapCodePages(s.base.?[0..s.len]);
        s.* = .{};
    }
}

pub export fn zjit_free_code(handle: @import("abi_jit").JitCodeAllocation) callconv(.c) void {
    if (handle.ptr == 0) return;
    freeExecutable(.{
        .ptr = @ptrFromInt(handle.ptr),
        .len = handle.len,
        .mapped_len = handle.mapped_len,
        .slab_idx = handle.slab_idx,
    });
}

pub export fn zjit_active_slab_count() callconv(.c) usize {
    return activeSlabCount();
}

pub export fn zjit_active_slab_live_allocations() callconv(.c) usize {
    return activeSlabLiveAllocations();
}

fn mapCodePages(len: usize) ![]align(std.heap.page_size_min) u8 {
    switch (builtin.os.tag) {
        .linux => {
            return std.posix.mmap(
                null,
                len,
                .{ .READ = true, .WRITE = true },
                .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
                -1,
                0,
            );
        },
        .macos => {
            if (comptime builtin.cpu.arch == .aarch64) {
                const MAP_PRIVATE: u32 = 0x0002;
                const MAP_ANON: u32 = 0x1000;
                const MAP_JIT: u32 = 0x0800;
                const flags: std.c.MAP = @bitCast(MAP_PRIVATE | MAP_ANON | MAP_JIT);
                const prot: std.c.PROT = .{ .READ = true, .WRITE = true, .EXEC = true };
                const raw = std.c.mmap(null, len, prot, flags, -1, 0);
                if (raw == std.c.MAP_FAILED) return error.OutOfMemory;
                const ptr: [*]align(std.heap.page_size_min) u8 = @ptrCast(@alignCast(raw));
                return ptr[0..len];
            }
            return std.posix.mmap(
                null,
                len,
                .{ .READ = true, .WRITE = true },
                .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
                -1,
                0,
            );
        },
        .windows => {
            const win = struct {
                const MEM_COMMIT: u32 = 0x00001000;
                const MEM_RESERVE: u32 = 0x00002000;
                const PAGE_READWRITE: u32 = 0x04;
                extern "kernel32" fn VirtualAlloc(
                    lpAddress: ?*anyopaque,
                    dwSize: usize,
                    flAllocationType: u32,
                    flProtect: u32,
                ) callconv(.winapi) ?*anyopaque;
            };
            const raw = win.VirtualAlloc(null, len, win.MEM_COMMIT | win.MEM_RESERVE, win.PAGE_READWRITE) orelse
                return error.OutOfMemory;
            const ptr: [*]align(std.heap.page_size_min) u8 = @ptrCast(@alignCast(raw));
            return ptr[0..len];
        },
        else => return error.UnsupportedPlatform,
    }
}

fn unmapCodePages(mem: []align(std.heap.page_size_min) u8) void {
    switch (builtin.os.tag) {
        .linux, .macos => std.posix.munmap(mem),
        .windows => {
            const win = struct {
                const MEM_RELEASE: u32 = 0x00008000;
                extern "kernel32" fn VirtualFree(
                    lpAddress: *anyopaque,
                    dwSize: usize,
                    dwFreeType: u32,
                ) callconv(.winapi) c_int;
            };
            _ = win.VirtualFree(mem.ptr, 0, win.MEM_RELEASE);
        },
        else => {},
    }
}

fn beginInitialWrite(mem: []align(std.heap.page_size_min) u8) !void {
    if (comptime builtin.os.tag == .macos and builtin.cpu.arch == .aarch64) {
        const darwin = struct {
            extern "c" fn pthread_jit_write_protect_np(enabled: c_int) void;
        };
        darwin.pthread_jit_write_protect_np(0);
    }
    _ = mem;
}

fn beginWrite(mem: []align(std.heap.page_size_min) u8) !void {
    switch (builtin.os.tag) {
        .linux => {
            if (std.os.linux.mprotect(mem.ptr, mem.len, .{ .READ = true, .WRITE = true }) != 0) {
                return error.MProtectFailed;
            }
        },
        .macos => {
            if (comptime builtin.cpu.arch == .aarch64) {
                const darwin = struct {
                    extern "c" fn pthread_jit_write_protect_np(enabled: c_int) void;
                };
                darwin.pthread_jit_write_protect_np(0);
            } else {
                if (std.c.mprotect(mem.ptr, mem.len, .{ .READ = true, .WRITE = true }) != 0) {
                    return error.MProtectFailed;
                }
            }
        },
        .windows => {
            const win = struct {
                const PAGE_READWRITE: u32 = 0x04;
                extern "kernel32" fn VirtualProtect(
                    lpAddress: *anyopaque,
                    dwSize: usize,
                    flNewProtect: u32,
                    lpflOldProtect: *u32,
                ) callconv(.winapi) c_int;
            };
            var old_prot: u32 = 0;
            if (win.VirtualProtect(mem.ptr, mem.len, win.PAGE_READWRITE, &old_prot) == 0) {
                return error.MProtectFailed;
            }
        },
        else => return error.UnsupportedPlatform,
    }
}

fn endWriteAndProtectExec(mem: []align(std.heap.page_size_min) u8, written: []const u8) !void {
    switch (builtin.os.tag) {
        .linux => {
            if (std.os.linux.mprotect(mem.ptr, mem.len, .{ .READ = true, .EXEC = true }) != 0) {
                return error.MProtectFailed;
            }
        },
        .macos => {
            if (comptime builtin.cpu.arch == .aarch64) {
                const darwin = struct {
                    extern "c" fn pthread_jit_write_protect_np(enabled: c_int) void;
                };
                darwin.pthread_jit_write_protect_np(1);
            } else {
                if (std.c.mprotect(mem.ptr, mem.len, .{ .READ = true, .EXEC = true }) != 0) {
                    return error.MProtectFailed;
                }
            }
        },
        .windows => {
            const win = struct {
                const PAGE_EXECUTE_READ: u32 = 0x20;
                extern "kernel32" fn VirtualProtect(
                    lpAddress: *anyopaque,
                    dwSize: usize,
                    flNewProtect: u32,
                    lpflOldProtect: *u32,
                ) callconv(.winapi) c_int;
            };
            var old_prot: u32 = 0;
            if (win.VirtualProtect(mem.ptr, mem.len, win.PAGE_EXECUTE_READ, &old_prot) == 0) {
                return error.MProtectFailed;
            }
        },
        else => return error.UnsupportedPlatform,
    }
    flushICache(written);
}

pub fn flushICache(code: []const u8) void {
    if (code.len == 0) return;
    switch (builtin.cpu.arch) {
        .x86_64 => {
            // x86-64 maintains hardware I-cache coherence with D-cache writes.
        },
        .aarch64 => {
            if (comptime builtin.os.tag == .macos) {
                const darwin = struct {
                    extern "c" fn sys_icache_invalidate(start: *const anyopaque, len: usize) void;
                };
                darwin.sys_icache_invalidate(code.ptr, code.len);
            } else if (comptime builtin.os.tag == .linux) {
                const start = @intFromPtr(code.ptr);
                const end = start + code.len;
                // Clean D-cache to PoU and invalidate I-cache to PoU (64-byte conservative stride).
                var addr = start & ~@as(usize, 63);
                while (addr < end) : (addr += 64) {
                    asm volatile ("dc cvau, %[a]"
                        :
                        : [a] "r" (addr),
                        : .{ .memory = true });
                }
                asm volatile ("dsb ish" ::: .{ .memory = true });
                addr = start & ~@as(usize, 63);
                while (addr < end) : (addr += 64) {
                    asm volatile ("ic ivau, %[a]"
                        :
                        : [a] "r" (addr),
                        : .{ .memory = true });
                }
                asm volatile ("dsb ish\nisb" ::: .{ .memory = true });
            } else if (comptime builtin.os.tag == .windows) {
                flushWindowsICache(code);
            }
        },
        .riscv64 => {
            if (comptime builtin.os.tag == .linux) {
                asm volatile ("fence.i" ::: .{ .memory = true });
            }
        },
        else => {},
    }
}

fn flushWindowsICache(code: []const u8) void {
    const win = struct {
        extern "kernel32" fn GetCurrentProcess() callconv(.winapi) *anyopaque;
        extern "kernel32" fn FlushInstructionCache(
            hProcess: *anyopaque,
            lpBaseAddress: *const anyopaque,
            dwSize: usize,
        ) callconv(.winapi) c_int;
    };
    _ = win.FlushInstructionCache(win.GetCurrentProcess(), code.ptr, code.len);
}

test "code_memory sub-allocates into shared slab and unmaps when empty" {
    if (!comptime (builtin.cpu.arch == .x86_64 and (builtin.os.tag == .linux or builtin.os.tag == .macos))) return;

    const before_slabs = activeSlabCount();
    // x86-64: mov eax, 7; ret  /  mov eax, 42; ret
    const fn1_bytes = [_]u8{ 0xB8, 0x07, 0x00, 0x00, 0x00, 0xC3 };
    const fn2_bytes = [_]u8{ 0xB8, 0x2A, 0x00, 0x00, 0x00, 0xC3 };

    const a1 = try allocExecutable(&fn1_bytes);
    const a2 = try allocExecutable(&fn2_bytes);
    try std.testing.expectEqual(a1.slab_idx, a2.slab_idx);
    try std.testing.expect(a1.slab_idx != CodeAllocation.DEDICATED);
    try std.testing.expectEqual(before_slabs + 1, activeSlabCount());

    const Fn = *const fn () callconv(.c) u32;
    const f1: Fn = @ptrCast(a1.ptr);
    const f2: Fn = @ptrCast(a2.ptr);
    try std.testing.expectEqual(@as(u32, 7), f1());
    try std.testing.expectEqual(@as(u32, 42), f2());

    freeExecutable(a1);
    try std.testing.expectEqual(before_slabs + 1, activeSlabCount());
    freeExecutable(a2);
    try std.testing.expectEqual(before_slabs, activeSlabCount());
}

test "code_memory handles oversized dedicated executable mapping" {
    if (!comptime (builtin.cpu.arch == .x86_64 and (builtin.os.tag == .linux or builtin.os.tag == .macos))) return;

    const big_len = SLAB_TARGET_BYTES + 128;
    const buf = try std.testing.allocator.alloc(u8, big_len);
    defer std.testing.allocator.free(buf);
    @memset(buf, 0x90); // NOP sled
    // End with: mov eax, 99; ret
    buf[big_len - 6] = 0xB8;
    buf[big_len - 5] = 99;
    buf[big_len - 4] = 0;
    buf[big_len - 3] = 0;
    buf[big_len - 2] = 0;
    buf[big_len - 1] = 0xC3;

    const alloc = try allocExecutable(buf);
    defer freeExecutable(alloc);
    try std.testing.expectEqual(CodeAllocation.DEDICATED, alloc.slab_idx);
    try std.testing.expect(alloc.mapped_len >= big_len);

    const Fn = *const fn () callconv(.c) u32;
    const f: Fn = @ptrCast(alloc.ptr);
    try std.testing.expectEqual(@as(u32, 99), f());
}

test "code_memory executes AArch64 W^X slab and I-cache flush" {
    if (!comptime (builtin.cpu.arch == .aarch64 and (builtin.os.tag == .linux or builtin.os.tag == .macos))) return;

    const before_slabs = activeSlabCount();
    // AArch64 little-endian:
    //   MOV w0, #7  (0x528000E0); RET (0xD65F03C0)
    //   MOV w0, #42 (0x52800540); RET (0xD65F03C0)
    const fn1_bytes = [_]u8{ 0xE0, 0x00, 0x80, 0x52, 0xC0, 0x03, 0x5F, 0xD6 };
    const fn2_bytes = [_]u8{ 0x40, 0x05, 0x80, 0x52, 0xC0, 0x03, 0x5F, 0xD6 };

    const a1 = try allocExecutable(&fn1_bytes);
    const a2 = try allocExecutable(&fn2_bytes);
    try std.testing.expectEqual(a1.slab_idx, a2.slab_idx);
    try std.testing.expect(a1.slab_idx != CodeAllocation.DEDICATED);
    try std.testing.expectEqual(before_slabs + 1, activeSlabCount());

    const Fn = *const fn () callconv(.c) u32;
    const f1: Fn = @ptrCast(a1.ptr);
    const f2: Fn = @ptrCast(a2.ptr);
    try std.testing.expectEqual(@as(u32, 7), f1());
    try std.testing.expectEqual(@as(u32, 42), f2());

    freeExecutable(a1);
    try std.testing.expectEqual(before_slabs + 1, activeSlabCount());
    freeExecutable(a2);
    try std.testing.expectEqual(before_slabs, activeSlabCount());
}

test "code_memory executes RISC-V 64 W^X slab and fence.i flush" {
    if (!comptime (builtin.cpu.arch == .riscv64 and builtin.os.tag == .linux)) return;

    const before_slabs = activeSlabCount();
    // RV64 little-endian:
    //   addi a0, zero, 7  (0x00700513); ret (0x00008067)
    //   addi a0, zero, 42 (0x02A00513); ret (0x00008067)
    const fn1_bytes = [_]u8{ 0x13, 0x05, 0x70, 0x00, 0x67, 0x80, 0x00, 0x00 };
    const fn2_bytes = [_]u8{ 0x13, 0x05, 0xA0, 0x02, 0x67, 0x80, 0x00, 0x00 };

    const a1 = try allocExecutable(&fn1_bytes);
    const a2 = try allocExecutable(&fn2_bytes);
    try std.testing.expectEqual(a1.slab_idx, a2.slab_idx);
    try std.testing.expect(a1.slab_idx != CodeAllocation.DEDICATED);
    try std.testing.expectEqual(before_slabs + 1, activeSlabCount());

    const Fn = *const fn () callconv(.c) u32;
    const f1: Fn = @ptrCast(a1.ptr);
    const f2: Fn = @ptrCast(a2.ptr);
    try std.testing.expectEqual(@as(u32, 7), f1());
    try std.testing.expectEqual(@as(u32, 42), f2());

    freeExecutable(a1);
    try std.testing.expectEqual(before_slabs + 1, activeSlabCount());
    freeExecutable(a2);
    try std.testing.expectEqual(before_slabs, activeSlabCount());
}
