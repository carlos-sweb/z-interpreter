//! Minimal stackful-coroutine wrapper over std.Io.fiber's raw
//! context-switch primitives -- the suspension mechanism behind
//! generators and async/await. The tree-walking evaluator runs
//! UNCHANGED on the fiber's stack; `yield`/`await` switch back to the
//! scheduler side and `next()`/promise-resumption switch back in.
//!
//! Deliberately NOT std.Io.Evented (experimental, opaque scheduling):
//! one fiber runs at a time, cooperatively -- JS run-to-completion
//! semantics fall out of the design. Mechanism mirrors how the stdlib's
//! own Uring backend creates fibers: a context struct placed at the top
//! of the fresh stack, an initial Context whose pc targets a naked
//! trampoline that recovers that struct from the stack pointer, and the
//! `Switch` message arriving in the second-argument register.
//! Validated by a standalone spike before this file existed.
const std = @import("std");
const builtin = @import("builtin");
const iofiber = std.Io.fiber;
const Allocator = std.mem.Allocator;

pub const supported = switch (builtin.cpu.arch) {
    .x86_64, .aarch64, .riscv64 => true,
    else => false,
};

/// 8 MiB of virtual address space per fiber (lazily paged by the OS --
/// untouched pages cost nothing), matching a typical main-thread stack
/// so the interpreter's stack-depth guard behaves the same on and off
/// fibers. Freed individually via `deinit()` (GC roadmap item 15) once
/// the embedder's collector determines nothing can resume this fiber
/// anymore -- not tied to the whole run's lifetime.
const stack_size = 8 * 1024 * 1024;

pub const Fiber = struct {
    /// How to resume this fiber (valid while suspended; initially aims
    /// at the trampoline).
    resume_ctx: iofiber.Context,
    /// Where suspendSelf returns to (the resumer's saved state).
    return_ctx: iofiber.Context,
    entry_fn: *const fn (arg: *anyopaque) void,
    arg: *anyopaque,
    /// Set by the entry wrapper when entry_fn returns. Switching into a
    /// finished fiber is illegal (asserted).
    finished: bool,
    /// Lowest usable stack address -- the interpreter's stack-depth
    /// guard refuses to recurse past `stack_floor + margin` while this
    /// fiber runs (stacks grow down).
    stack_floor: usize,

    /// Allocates the stack, places the Fiber struct at its top, and arms
    /// the initial context. `entry(arg)` starts running on the first
    /// switchTo; when it returns, the fiber marks itself finished and
    /// switches back one final time.
    pub fn init(arena: Allocator, entry: *const fn (arg: *anyopaque) void, arg: *anyopaque) !*Fiber {
        comptime std.debug.assert(supported);
        const stack = try arena.alignedAlloc(u8, .fromByteUnits(16), stack_size);
        const top = @intFromPtr(stack.ptr) + stack.len;
        const self_addr = std.mem.alignBackward(usize, top - @sizeOf(Fiber), 16);
        const self: *Fiber = @ptrFromInt(self_addr);
        if (comptime builtin.cpu.arch == .x86_64) {
            // Terminate DWARF / frame-pointer stack unwinding cleanly at fiber entry.
            @as(*usize, @ptrFromInt(self_addr - 8)).* = 0;
        }
        self.* = .{
            .resume_ctx = switch (builtin.cpu.arch) {
                .x86_64 => .{ .rsp = self_addr - 8, .rbp = 0, .rip = @intFromPtr(&trampoline) },
                .aarch64, .riscv64 => .{ .sp = self_addr, .fp = 0, .pc = @intFromPtr(&trampoline) },
                else => comptime unreachable,
            },
            .return_ctx = undefined,
            .entry_fn = entry,
            .arg = arg,
            .finished = false,
            .stack_floor = @intFromPtr(stack.ptr),
        };
        return self;
    }

    /// Frees the stack allocation this Fiber struct itself lives inside
    /// (see `init`'s doc comment -- the struct is placed at the top of
    /// the same slice). Must be called with the SAME allocator `init`
    /// used, and only once nothing will ever `switchTo()` this fiber
    /// again (GC roadmap item 15: a fiber whose generator/async object
    /// became unreachable, finished or not, gets torn down this way
    /// instead of leaking until the whole run ends).
    pub fn deinit(self: *Fiber, allocator: Allocator) void {
        const stack_ptr: [*]align(16) u8 = @ptrFromInt(self.stack_floor);
        const stack: []align(16) u8 = stack_ptr[0..stack_size];
        allocator.free(stack);
    }

    inline fn doContextSwitch(s: *const iofiber.Switch) void {
        // Work around Zig 0.17 std.Io.fiber.contextSwitch omitting x18 from its
        // AArch64 clobber list: on Linux AArch64 x18 is an allocatable caller-saved
        // register, so LLVM in ReleaseFast otherwise keeps live values (like `self`)
        // in x18 across the switch while the resumed fiber clobbers x18.
        if (comptime builtin.cpu.arch == .aarch64 and builtin.os.tag == .linux) {
            asm volatile ("" ::: .{ .x18 = true, .memory = true });
        }
        _ = iofiber.contextSwitch(s);
        if (comptime builtin.cpu.arch == .aarch64 and builtin.os.tag == .linux) {
            asm volatile ("" ::: .{ .x18 = true, .memory = true });
        }
    }

    /// Scheduler -> fiber. Returns when the fiber suspends or finishes.
    pub noinline fn switchTo(self: *Fiber) void {
        std.debug.assert(!self.finished);
        doContextSwitch(&.{ .old = &self.return_ctx, .new = &self.resume_ctx });
    }

    /// Fiber -> scheduler. Only legal from code running ON this fiber.
    pub noinline fn suspendSelf(self: *Fiber) void {
        doContextSwitch(&.{ .old = &self.resume_ctx, .new = &self.return_ctx });
    }

    fn trampoline() callconv(.naked) void {
        switch (builtin.cpu.arch) {
            .x86_64 => asm volatile (
                \\ leaq 8(%%rsp), %%rdi
                \\ jmp %[call:P]
                :
                : [call] "X" (&start),
            ),
            .aarch64 => asm volatile (
                \\ mov x0, sp
                \\ mov x30, #0
                \\ b %[call]
                :
                : [call] "X" (&start),
            ),
            .riscv64 => asm volatile (
                \\ mv a0, sp
                \\ li ra, 0
                \\ tail %[call]
                :
                : [call] "X" (&start),
            ),
            else => comptime unreachable,
        }
    }

    fn start(self: *Fiber, message: *const iofiber.Switch) callconv(.withStackAlign(.c, 16)) noreturn {
        _ = message;
        self.entry_fn(self.arg);
        self.finished = true;
        _ = iofiber.contextSwitch(&.{ .old = &self.resume_ctx, .new = &self.return_ctx });
        unreachable; // switched into a finished fiber
    }
};

test "a fiber suspends with state and resumes to completion" {
    const Counter = struct {
        fiber: *Fiber = undefined,
        value: u32 = 0,

        fn entry(arg: *anyopaque) void {
            const c: *@This() = @ptrCast(@alignCast(arg));
            var i: u32 = 1;
            while (i <= 3) : (i += 1) {
                c.value = i;
                c.fiber.suspendSelf();
            }
        }
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var counter: Counter = .{};
    const f = try Fiber.init(arena_state.allocator(), Counter.entry, &counter);
    counter.fiber = f;

    var total: u32 = 0;
    while (!f.finished) {
        f.switchTo();
        if (!f.finished) total += counter.value;
    }
    try std.testing.expectEqual(@as(u32, 6), total);
}
