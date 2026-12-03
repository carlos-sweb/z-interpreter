//! Shared agent cluster, thread-safe FIFO WaiterList (`Atomics.wait`,
//! `Atomics.waitAsync`, `Atomics.notify`), and `$262.agent` worker threads.
//!
//! Ownership & thread-safety contract:
//! - Each agent (main or worker) runs its own completely isolated `Interpreter`.
//!   No `JSValue` or refcounted `Box` ever crosses thread boundaries.
//! - Shared memory between agents is strictly the raw `[]u8` backing slice of
//!   broadcast `SharedArrayBuffer`s: the main `Interpreter` retains every
//!   broadcast SAB in `broadcast_sabs` (GC-rooted), workers wrap the raw slice
//!   with `noop_free_allocator` so worker teardown never frees shared bytes,
//!   and `main_interp.deinit()` calls `shutdownAndJoin()` BEFORE `freeAllGcNodes()`
//!   so every worker thread has exited before any SAB storage is freed.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;

const interpreter_mod = @import("interpreter.zig");
const Interpreter = interpreter_mod.Interpreter;

fn futexWait(ptr: *const u32, expected: u32) void {
    switch (builtin.os.tag) {
        .linux => {
            const op: std.os.linux.FUTEX_OP = .{ .cmd = .WAIT, .private = true };
            _ = std.os.linux.futex_4arg(ptr, op, expected, null);
        },
        .macos, .ios => {
            _ = std.c.__ulock_wait2(
                .{ .op = .COMPARE_AND_WAIT, .NO_ERRNO = true },
                ptr,
                expected,
                0,
                0,
            );
        },
        .windows => {
            var cmp = expected;
            _ = std.os.windows.ntdll.RtlWaitOnAddress(ptr, &cmp, @sizeOf(u32), null);
        },
        else => std.atomic.spinLoopHint(),
    }
}

fn futexTimedWait(ptr: *const u32, expected: u32, timeout_ns: i128) void {
    const capped: i128 = @min(timeout_ns, 3600 * std.time.ns_per_s);
    switch (builtin.os.tag) {
        .linux => {
            const op: std.os.linux.FUTEX_OP = .{ .cmd = .WAIT, .private = true };
            const ts: std.os.linux.timespec = .{
                .sec = @intCast(@divFloor(capped, std.time.ns_per_s)),
                .nsec = @intCast(@mod(capped, std.time.ns_per_s)),
            };
            _ = std.os.linux.futex_4arg(ptr, op, expected, &ts);
        },
        .macos, .ios => {
            const ns_u64: u64 = @intCast(@max(capped, 1));
            _ = std.c.__ulock_wait2(
                .{ .op = .COMPARE_AND_WAIT, .NO_ERRNO = true },
                ptr,
                expected,
                ns_u64,
                0,
            );
        },
        .windows => {
            var cmp = expected;
            // Negative LARGE_INTEGER = relative timeout in 100ns units.
            const ticks_100ns: i64 = @intCast(@max(@divTrunc(capped, 100), 1));
            const rel_timeout: i64 = -ticks_100ns;
            _ = std.os.windows.ntdll.RtlWaitOnAddress(ptr, &cmp, @sizeOf(u32), &rel_timeout);
        },
        else => rawSleepNs(capped),
    }
}

fn futexWakeOne(ptr: *const u32) void {
    switch (builtin.os.tag) {
        .linux => {
            const op: std.os.linux.FUTEX_OP = .{ .cmd = .WAKE, .private = true };
            _ = std.os.linux.futex_3arg(ptr, op, 1);
        },
        .macos, .ios => {
            _ = std.c.__ulock_wake(.{ .op = .COMPARE_AND_WAIT, .NO_ERRNO = true }, ptr, 0);
        },
        .windows => {
            std.os.windows.ntdll.RtlWakeAddressSingle(ptr);
        },
        else => {},
    }
}

fn futexWakeAll(ptr: *const u32) void {
    switch (builtin.os.tag) {
        .linux => {
            const op: std.os.linux.FUTEX_OP = .{ .cmd = .WAKE, .private = true };
            _ = std.os.linux.futex_3arg(ptr, op, std.math.maxInt(i32));
        },
        .macos, .ios => {
            _ = std.c.__ulock_wake(.{ .op = .COMPARE_AND_WAIT, .WAKE_ALL = true, .NO_ERRNO = true }, ptr, 0);
        },
        .windows => {
            std.os.windows.ntdll.RtlWakeAddressAll(ptr);
        },
        else => {},
    }
}

pub const FutexMutex = struct {
    state: std.atomic.Value(u32) = .init(0),

    pub fn lock(self: *FutexMutex) void {
        if (self.state.cmpxchgWeak(0, 1, .acquire, .monotonic) == null) return;
        while (self.state.swap(2, .acquire) != 0) {
            futexWait(&self.state.raw, 2);
        }
    }

    pub fn unlock(self: *FutexMutex) void {
        if (self.state.fetchSub(1, .release) != 1) {
            self.state.store(0, .release);
            futexWakeOne(&self.state.raw);
        }
    }
};

pub const FutexCond = struct {
    seq: std.atomic.Value(u32) = .init(0),

    pub fn wait(self: *FutexCond, mutex: *FutexMutex) void {
        const s = self.seq.load(.acquire);
        mutex.unlock();
        futexWait(&self.seq.raw, s);
        mutex.lock();
    }

    pub fn timedWait(self: *FutexCond, mutex: *FutexMutex, timeout_ns: i128) void {
        if (timeout_ns <= 0) return;
        const s = self.seq.load(.acquire);
        mutex.unlock();
        futexTimedWait(&self.seq.raw, s, timeout_ns);
        mutex.lock();
    }

    pub fn signal(self: *FutexCond) void {
        _ = self.seq.fetchAdd(1, .release);
        futexWakeOne(&self.seq.raw);
    }

    pub fn broadcast(self: *FutexCond) void {
        _ = self.seq.fetchAdd(1, .release);
        futexWakeAll(&self.seq.raw);
    }
};

pub fn monotonicNowNs() i128 {
    switch (builtin.os.tag) {
        .linux => {
            var ts: std.os.linux.timespec = undefined;
            _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
            return @as(i128, ts.sec) * std.time.ns_per_s + @as(i128, ts.nsec);
        },
        .macos, .ios, .freebsd, .openbsd, .netbsd, .dragonfly => {
            const posix_c = struct {
                extern "c" fn clock_gettime(clk_id: std.c.clockid_t, tp: *std.c.timespec) c_int;
            };
            var ts: std.c.timespec = undefined;
            _ = posix_c.clock_gettime(.MONOTONIC, &ts);
            return @as(i128, ts.sec) * std.time.ns_per_s + @as(i128, ts.nsec);
        },
        .windows => {
            const win = struct {
                extern "kernel32" fn QueryPerformanceCounter(lpPerformanceCount: *i64) callconv(.winapi) c_int;
                extern "kernel32" fn QueryPerformanceFrequency(lpFrequency: *i64) callconv(.winapi) c_int;
            };
            var counter: i64 = 0;
            var freq: i64 = 1;
            _ = win.QueryPerformanceCounter(&counter);
            _ = win.QueryPerformanceFrequency(&freq);
            if (freq <= 0) return 0;
            return @divTrunc(@as(i128, counter) * std.time.ns_per_s, @as(i128, freq));
        },
        else => return 0,
    }
}

pub fn monotonicNowMs() f64 {
    return @as(f64, @floatFromInt(monotonicNowNs())) / 1_000_000.0;
}

pub fn rawSleepNs(ns_total: i128) void {
    if (ns_total <= 0) return;
    const capped: i128 = @min(ns_total, 3600 * std.time.ns_per_s);
    switch (builtin.os.tag) {
        .linux => {
            var req: std.os.linux.timespec = .{
                .sec = @intCast(@divFloor(capped, std.time.ns_per_s)),
                .nsec = @intCast(@mod(capped, std.time.ns_per_s)),
            };
            while (true) {
                var rem: std.os.linux.timespec = undefined;
                const rc = std.os.linux.nanosleep(&req, &rem);
                if (rc == 0) return;
                req = rem;
            }
        },
        .macos, .ios, .freebsd, .openbsd, .netbsd, .dragonfly => {
            const posix_c = struct {
                extern "c" fn nanosleep(rqtp: *const std.c.timespec, rmtp: ?*std.c.timespec) c_int;
            };
            var req: std.c.timespec = .{
                .sec = @intCast(@divFloor(capped, std.time.ns_per_s)),
                .nsec = @intCast(@mod(capped, std.time.ns_per_s)),
            };
            while (true) {
                var rem: std.c.timespec = undefined;
                const rc = posix_c.nanosleep(&req, &rem);
                if (rc == 0) return;
                req = rem;
            }
        },
        .windows => {
            const win = struct {
                extern "kernel32" fn Sleep(dwMilliseconds: u32) callconv(.winapi) void;
            };
            const ms: u32 = @intCast(@max(@divTrunc(capped + std.time.ns_per_ms - 1, std.time.ns_per_ms), 1));
            win.Sleep(ms);
        },
        else => {},
    }
}

pub fn rawSleepMs(ms_val: f64) void {
    if (std.math.isNan(ms_val) or ms_val <= 0) return;
    const clamped: f64 = @min(ms_val, 3600_000.0);
    const ns_total: i128 = @intFromFloat(clamped * std.time.ns_per_ms);
    rawSleepNs(ns_total);
}

/// Allocator whose `free` is a no-op, used by worker-side SharedArrayBuffer
/// wrappers that borrow the main agent's SAB backing slice.
fn noopAlloc(_: *anyopaque, _: usize, _: Alignment, _: usize) ?[*]u8 {
    return null;
}
fn noopResize(_: *anyopaque, _: []u8, _: Alignment, _: usize, _: usize) bool {
    return false;
}
fn noopRemap(_: *anyopaque, _: []u8, _: Alignment, _: usize, _: usize) ?[*]u8 {
    return null;
}
fn noopFree(_: *anyopaque, _: []u8, _: Alignment, _: usize) void {}

const noop_vtable: Allocator.VTable = .{
    .alloc = noopAlloc,
    .resize = noopResize,
    .remap = noopRemap,
    .free = noopFree,
};

pub const noop_free_allocator: Allocator = .{
    .ptr = undefined,
    .vtable = &noop_vtable,
};

pub const WaiterStatus = enum {
    waiting,
    notified,
    timed_out,
};

pub const Waiter = struct {
    addr: usize,
    is_async: bool,
    status: WaiterStatus = .waiting,
    owner_agent_id: u64 = 0,
    waiter_id: u64 = 0,
    deadline_ns: ?i128 = null,
    sync_cond: FutexCond = .{},
};

/// Local per-Interpreter record tracking a pending `Atomics.waitAsync` Promise.
pub const PendingAsyncWaiter = struct {
    waiter_id: u64,
    promise: JSValue,
    waiter: *Waiter,
};

pub const WorkerSlot = struct {
    agent_id: u64,
    thread: ?std.Thread = null,
    next_broadcast_idx: usize = 0,
    left: bool = false,
};

pub const SyncWaitResult = enum {
    not_equal,
    timed_out,
    ok,
};

pub const AsyncWaitResult = union(enum) {
    not_equal,
    timed_out,
    waiting: *Waiter,
};

pub const NotifyResult = struct {
    woken: usize,
    woke_same_thread_async: bool,
};

pub const AsyncPollResult = enum {
    ok,
    timed_out,
};

pub const AgentCluster = struct {
    allocator: Allocator,
    mutex: FutexMutex = .{},
    broadcast_cond: FutexCond = .{},
    event_cond: FutexCond = .{},
    waiters: std.ArrayListUnmanaged(*Waiter) = .empty,
    broadcasts: std.ArrayListUnmanaged([]u8) = .empty,
    /// Retained SAB JSValues owned by the main Interpreter (GC-rooted via
    /// markRoots). Keeps backing `[]u8` valid until after `shutdownAndJoin()`.
    broadcast_sabs: std.ArrayListUnmanaged(JSValue) = .empty,
    reports: std.ArrayListUnmanaged([]u8) = .empty,
    workers: std.ArrayListUnmanaged(*WorkerSlot) = .empty,
    next_agent_id: u64 = 1,
    next_waiter_id: u64 = 1,
    active_workers: usize = 0,
    shutting_down: bool = false,

    pub fn create() !*AgentCluster {
        const alloc = std.heap.smp_allocator;
        const self = try alloc.create(AgentCluster);
        self.* = .{ .allocator = alloc };
        return self;
    }

    /// Signals shutdown, wakes every blocked worker/waiter, and joins all OS
    /// worker threads. Must run BEFORE `main_interp.freeAllGcNodes()`.
    pub fn shutdownAndJoin(self: *AgentCluster) void {
        self.mutex.lock();
        self.shutting_down = true;
        self.broadcast_cond.broadcast();
        self.event_cond.broadcast();
        for (self.waiters.items) |w| {
            if (!w.is_async) w.sync_cond.broadcast();
        }
        self.mutex.unlock();

        for (self.workers.items) |slot| {
            if (slot.thread) |t| {
                t.join();
                slot.thread = null;
            }
        }
    }

    pub fn destroy(self: *AgentCluster) void {
        const alloc = self.allocator;
        for (self.waiters.items) |w| alloc.destroy(w);
        self.waiters.deinit(alloc);
        self.broadcasts.deinit(alloc);
        self.broadcast_sabs.deinit(alloc);
        for (self.reports.items) |msg| alloc.free(msg);
        self.reports.deinit(alloc);
        for (self.workers.items) |slot| alloc.destroy(slot);
        self.workers.deinit(alloc);
        alloc.destroy(self);
    }

    fn removeWaiterLocked(self: *AgentCluster, target: *Waiter) void {
        for (self.waiters.items, 0..) |w, i| {
            if (w == target) {
                _ = self.waiters.orderedRemove(i);
                return;
            }
        }
    }

    pub fn hasActiveWorkers(self: *AgentCluster) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.active_workers > 0;
    }

    pub fn isShuttingDown(self: *AgentCluster) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.shutting_down;
    }

    pub fn waitSync(
        self: *AgentCluster,
        comptime T: type,
        ptr: *align(@alignOf(T)) T,
        expected: T,
        timeout_ns: ?i128,
        clamp_uncontended_inf: bool,
    ) !SyncWaitResult {
        self.mutex.lock();
        const cur = @atomicLoad(T, ptr, .seq_cst);
        if (cur != expected) {
            self.mutex.unlock();
            return .not_equal;
        }
        if (timeout_ns) |ns| {
            if (ns <= 0) {
                self.mutex.unlock();
                return .timed_out;
            }
        }

        const effective_timeout_ns: ?i128 = if (timeout_ns == null and clamp_uncontended_inf and self.active_workers == 0)
            2 * std.time.ns_per_s
        else
            timeout_ns;

        const w = self.allocator.create(Waiter) catch |err| {
            self.mutex.unlock();
            return err;
        };
        w.* = .{
            .addr = @intFromPtr(ptr),
            .is_async = false,
            .deadline_ns = if (effective_timeout_ns) |ns| monotonicNowNs() + ns else null,
        };
        self.waiters.append(self.allocator, w) catch |err| {
            self.allocator.destroy(w);
            self.mutex.unlock();
            return err;
        };

        while (w.status == .waiting and !self.shutting_down) {
            if (w.deadline_ns) |dl| {
                const rem = dl - monotonicNowNs();
                if (rem <= 0) {
                    self.removeWaiterLocked(w);
                    w.status = .timed_out;
                    break;
                }
                w.sync_cond.timedWait(&self.mutex, rem);
            } else {
                w.sync_cond.wait(&self.mutex);
            }
        }

        if (w.status == .waiting) {
            self.removeWaiterLocked(w);
            w.status = .timed_out;
        }
        const res: SyncWaitResult = if (w.status == .notified) .ok else .timed_out;
        self.allocator.destroy(w);
        self.mutex.unlock();
        return res;
    }

    pub fn registerAsyncWaiter(
        self: *AgentCluster,
        comptime T: type,
        ptr: *align(@alignOf(T)) T,
        expected: T,
        timeout_ns: ?i128,
        owner_agent_id: u64,
    ) !AsyncWaitResult {
        self.mutex.lock();
        defer self.mutex.unlock();

        const cur = @atomicLoad(T, ptr, .seq_cst);
        if (cur != expected) return .not_equal;
        if (timeout_ns) |ns| {
            if (ns <= 0) return .timed_out;
        }

        const w = try self.allocator.create(Waiter);
        errdefer self.allocator.destroy(w);
        const wid = self.next_waiter_id;
        self.next_waiter_id += 1;
        w.* = .{
            .addr = @intFromPtr(ptr),
            .is_async = true,
            .owner_agent_id = owner_agent_id,
            .waiter_id = wid,
            .deadline_ns = if (timeout_ns) |ns| monotonicNowNs() + ns else null,
        };
        try self.waiters.append(self.allocator, w);
        return .{ .waiting = w };
    }

    pub fn cancelAsyncWaiter(self: *AgentCluster, w: *Waiter) void {
        self.mutex.lock();
        self.removeWaiterLocked(w);
        self.allocator.destroy(w);
        self.mutex.unlock();
    }

    pub fn pollAsyncWaiter(self: *AgentCluster, w: *Waiter, now_ns: i128) ?AsyncPollResult {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (w.status == .notified) {
            self.allocator.destroy(w);
            return .ok;
        }
        if (w.deadline_ns) |dl| {
            if (now_ns >= dl) {
                self.removeWaiterLocked(w);
                self.allocator.destroy(w);
                return .timed_out;
            }
        }
        return null;
    }

    pub fn notify(self: *AgentCluster, addr: usize, count_limit: usize, caller_agent_id: u64) NotifyResult {
        if (count_limit == 0) return .{ .woken = 0, .woke_same_thread_async = false };
        self.mutex.lock();
        defer self.mutex.unlock();

        var woken: usize = 0;
        var woke_any_async = false;
        var woke_same_thread_async = false;
        var i: usize = 0;
        while (i < self.waiters.items.len and woken < count_limit) {
            const w = self.waiters.items[i];
            if (w.addr == addr and w.status == .waiting) {
                _ = self.waiters.orderedRemove(i);
                w.status = .notified;
                woken += 1;
                if (!w.is_async) {
                    w.sync_cond.signal();
                } else {
                    woke_any_async = true;
                    if (w.owner_agent_id == caller_agent_id) {
                        woke_same_thread_async = true;
                    }
                }
            } else {
                i += 1;
            }
        }
        if (woke_any_async) self.event_cond.broadcast();
        return .{ .woken = woken, .woke_same_thread_async = woke_same_thread_async };
    }

    /// Sleeps `runEventLoop()` up to `wait_ns` (or indefinitely if null), waking
    /// immediately on any cross-thread `Atomics.notify`, worker exit, or shutdown.
    pub fn waitForEventLoop(
        self: *AgentCluster,
        wait_ns: ?i128,
        check_waiters: []const PendingAsyncWaiter,
        is_main_agent: bool,
    ) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        const now_ns = monotonicNowNs();
        for (check_waiters) |aw| {
            if (aw.waiter.status == .notified) return;
            if (aw.waiter.deadline_ns) |dl| {
                if (now_ns >= dl) return;
            }
        }
        if (wait_ns) |ns| {
            if (ns <= 0) return;
            self.event_cond.timedWait(&self.mutex, ns);
        } else {
            if (self.shutting_down) return;
            if (is_main_agent and self.active_workers == 0) return;
            self.event_cond.wait(&self.mutex);
        }
    }

    pub fn broadcast(self: *AgentCluster, sab_val: JSValue) !void {
        const bytes = sab_val.asArrayBuffer().value.bytes;
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.broadcast_sabs.append(self.allocator, sab_val.retain());
        try self.broadcasts.append(self.allocator, bytes);
        self.broadcast_cond.broadcast();
    }

    pub fn receiveBroadcast(self: *AgentCluster, slot: *WorkerSlot) ?[]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (slot.next_broadcast_idx >= self.broadcasts.items.len and !self.shutting_down) {
            self.broadcast_cond.wait(&self.mutex);
        }
        if (slot.next_broadcast_idx >= self.broadcasts.items.len) return null;
        const bytes = self.broadcasts.items[slot.next_broadcast_idx];
        slot.next_broadcast_idx += 1;
        return bytes;
    }

    pub fn pushReport(self: *AgentCluster, msg: []const u8) !void {
        const copy = try self.allocator.dupe(u8, msg);
        errdefer self.allocator.free(copy);
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.reports.append(self.allocator, copy);
        self.event_cond.broadcast();
    }

    pub fn popReport(self: *AgentCluster) ?[]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.reports.items.len == 0) return null;
        return self.reports.orderedRemove(0);
    }

    pub fn startWorker(self: *AgentCluster, script: []const u8) !void {
        const script_copy = try self.allocator.dupe(u8, script);
        errdefer self.allocator.free(script_copy);

        const slot = try self.allocator.create(WorkerSlot);
        errdefer self.allocator.destroy(slot);

        self.mutex.lock();
        const aid = self.next_agent_id;
        self.next_agent_id += 1;
        slot.* = .{ .agent_id = aid };
        self.workers.append(self.allocator, slot) catch |err| {
            self.mutex.unlock();
            return err;
        };
        self.active_workers += 1;
        self.mutex.unlock();

        const thread = std.Thread.spawn(.{ .stack_size = 2 * 1024 * 1024 }, workerThreadMain, .{ self, slot, script_copy }) catch |err| {
            self.mutex.lock();
            self.active_workers -= 1;
            self.event_cond.broadcast();
            self.mutex.unlock();
            return err;
        };

        self.mutex.lock();
        slot.thread = thread;
        self.mutex.unlock();
    }
};

fn workerThreadMain(cluster: *AgentCluster, slot: *WorkerSlot, script: []u8) void {
    defer {
        cluster.allocator.free(script);
        cluster.mutex.lock();
        slot.left = true;
        cluster.active_workers -= 1;
        cluster.event_cond.broadcast();
        cluster.mutex.unlock();
    }

    var discard_buf: [256]u8 = undefined;
    var discarding: std.Io.Writer.Discarding = .init(&discard_buf);
    var worker = Interpreter.init(std.heap.smp_allocator, &discarding.writer) catch return;
    defer worker.deinit();

    worker.agent_cluster = cluster;
    worker.owns_agent_cluster = false;
    worker.agent_slot = slot;
    worker.agent_id = slot.agent_id;

    const r = worker.run(script) catch return;
    r.deinit();
}
