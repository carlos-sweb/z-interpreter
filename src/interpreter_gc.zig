//! GC subsystem: the "all live GC objects" registry (`GcNode`/
//! `GcRegistry`), the mark-sweep cycle collector (`Marker`/`Sweeper`/
//! `markRoots`/`freeGarbageNode`/`collectGarbage`), every `gcTrack*`/
//! `gcNew*` allocation-site helper, `traceValueChildren`, and
//! `Interpreter.init`/`deinit`. Also carries `throwValue`/`throwError`
//! (the exception-raising machinery): tiny (2 methods) but universally
//! called, and its only outbound dependency is `gcNewError` here, so it
//! rides along in the same file rather than getting its own.
//!
//! The ONLY cluster (of 21 identified by the call-graph analysis, see
//! z-interpreter-refactor.md's Phase C section) with ZERO outbound calls
//! into any other cluster -- confirmed mechanically, not just plausible
//! by inspection. Every method here is `pub` (even ones that were
//! `fn`-private inside the `Interpreter` struct) because
//! `interpreter.zig`'s `pub const foo = interpreter_gc.foo;` /
//! `const foo = interpreter_gc.foo;` alias declarations need to reach
//! them from a different file; the alias's OWN pub/private status (not
//! this file's) is what actually gates external visibility, exactly as
//! before the split. `GcNode` holds `*ClosureCtx`/`*FiberState`/
//! `*ClassCtx` pointers (types that stay in `interpreter.zig`, owned by
//! future Phase C batches) -- those three types plus
//! `classCtxFromOpaque` and their `traceChildren` methods were made
//! `pub` in `interpreter.zig` for this file to reach across.
//! z-interpreter-refactor.md, Step 5 Phase C batch 1.

const std = @import("std");
const Allocator = std.mem.Allocator;
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;
const zregex = @import("zregex");
const zarray = @import("zarray");
const zobject = @import("zobject");
const zmap = @import("zmap");
const zset = @import("zset");
const zerror = @import("zerror");
const zdate = @import("zdate");
const zbigint = @import("zbigint");
const zbuffer = @import("zbuffer");

const interpreter_mod = @import("interpreter.zig");
const Interpreter = interpreter_mod.Interpreter;
const Environment = interpreter_mod.Environment;
const Protos = interpreter_mod.Protos;
const RegexState = interpreter_mod.RegexState;
const ClosureCtx = interpreter_mod.ClosureCtx;
const FiberState = interpreter_mod.FiberState;
const ClassCtx = interpreter_mod.ClassCtx;
const builtins = @import("builtins.zig");
const fiber_mod = @import("fiber.zig");

pub const UPVALUE_TYPE_TAG: u64 = 0x5550_5641_4C55_4531;
pub const VM_GEN_TYPE_TAG: u64 = 0x564D_4745_4E5F_4631;

pub const UpvalueCell = struct {
    gc_link: zvalue.GcLink = .{},
    val: JSValue = JSValue.UNDEFINED,
};

pub const VmGenState = enum(u8) {
    suspended_start = 0,
    suspended_yield = 1,
    executing = 2,
    completed = 3,
};

pub const VmGeneratorFrame = struct {
    gc_link: zvalue.GcLink = .{},
    code_block_ptr: ?*anyopaque = null,
    env: ?*Environment = null,
    this_value: JSValue = JSValue.UNDEFINED,
    pending_val: JSValue = JSValue.UNDEFINED,
    regs: []JSValue = &.{},
    args: []JSValue = &.{},
    pc: u32 = 0,
    dst_reg: u16 = 0,
    env_depth: u8 = 0,
    state: VmGenState = .suspended_start,
    is_async: bool = false,
    executing: bool = false,
    async_gen_ctx: ?*AsyncVmGenCtx = null,
};

pub const AsyncVmCtx = struct {
    gc_link: zvalue.GcLink = .{},
    interp: *Interpreter,
    gen_obj: JSValue = JSValue.UNDEFINED,
    promise: JSValue = JSValue.UNDEFINED,
    block: *const @import("abi_rt").VmBlockHandle,
    settled: bool = false,
    owns_block: bool = false,
};

pub const AsyncDisposeCtx = struct {
    gc_link: zvalue.GcLink = .{},
    interp: *Interpreter,
    promise: JSValue = JSValue.UNDEFINED,
    has_err: bool = false,
    err_val: JSValue = JSValue.UNDEFINED,
    needs_await: bool = false,
    has_awaited: bool = false,
    settled: bool = false,
    items: std.ArrayListUnmanaged(@import("environment.zig").DisposableResource) = .empty,
};

pub const AsyncFromSyncCtx = struct {
    gc_link: zvalue.GcLink = .{},
    interp: *Interpreter,
    iter: JSValue = JSValue.UNDEFINED,
    next_fn: JSValue = JSValue.UNDEFINED,
};

pub const AsyncVmGenReq = struct {
    kind: u8, // 0 = next, 1 = throw, 2 = return
    val: JSValue = JSValue.UNDEFINED,
    promise: JSValue = JSValue.UNDEFINED,
};

pub const AsyncVmGenState = enum(u8) {
    suspended_start,
    executing,
    suspended_yield,
    awaiting_return,
    completed,
};

pub const AsyncVmGenCtx = struct {
    gc_link: zvalue.GcLink = .{},
    interp: *Interpreter,
    gen_obj: JSValue = JSValue.UNDEFINED,
    block: *const @import("abi_rt").VmBlockHandle,
    state: AsyncVmGenState = .suspended_start,
    queue: std.ArrayListUnmanaged(AsyncVmGenReq) = .empty,
};

/// Sentinel `GcLink.mark` value assigned to condemned nodes during a sweep or
/// shutdown teardown so `Sweeper.value` skips already-condemned containers in
/// O(1) without allocating a `garbage` hash set. Live mark epochs cycle in
/// `1..254` (`0` = never marked).
pub const DEAD_MARK: u8 = 0xFF;

/// Discriminator stored in `GcLink.tag` (for every intrusive GC node) and in
/// `Callable.ctx_kind` (`0` = `.none` for untracked host/native contexts).
pub const GcTag = enum(u8) {
    none = 0,
    // Tracked Rc(T) container boxes:
    array = 1,
    object = 2,
    regex = 3,
    map = 4,
    set = 5,
    @"error" = 6,
    function = 7,
    promise = 8,
    date = 9,
    proxy = 10,
    array_buffer = 11,
    data_view = 12,
    typed_array = 13,
    temporal = 14,
    // Non-Rc tracked runtime nodes & Callable.ctx kinds:
    environment = 15,
    closure_ctx = 16,
    fiber_state = 17,
    class_ctx = 18,
    promise_cap_ctx = 19,
    bound_ctx = 20,
    finally_ctx = 21,
    all_ctx = 22,
    all_elem_ctx = 23,
    race_ctx = 24,
    revoke_ctx = 25,
    upvalue_cell = 26,
    vm_gen_frame = 27,
    async_vm_ctx = 28,
    async_dispose_ctx = 29,
    async_from_sync_ctx = 30,
    async_vm_gen_ctx = 31,
    array_iter_ctx = 32,
    wrapped_fn_ctx = 33,
};

/// The box address of a heap-boxed JSValue, or null for the 4 inline/leaf
/// variants (undefined/null/boolean/number).
pub fn heapBoxAddress(v: JSValue) ?usize {
    return switch (v.unpack()) {
        .undefined, .null, .boolean, .number => null,
        .array => |box| @intFromPtr(box),
        .object => |box| @intFromPtr(box),
        .regex => |box| @intFromPtr(box),
        .map => |box| @intFromPtr(box),
        .set => |box| @intFromPtr(box),
        .@"error" => |box| @intFromPtr(box),
        .function => |box| @intFromPtr(box),
        .promise => |box| @intFromPtr(box),
        .symbol => |box| @intFromPtr(box),
        .string => |box| @intFromPtr(box),
        .date => |box| @intFromPtr(box),
        .bigint => |box| @intFromPtr(box),
        .proxy => |box| @intFromPtr(box),
        .array_buffer => |box| @intFromPtr(box),
        .data_view => |box| @intFromPtr(box),
        .typed_array => |box| @intFromPtr(box),
        .temporal => |box| @intFromPtr(box),
    };
}

/// Returns a pointer to the intrusive `GcLink` embedded in a tracked `Rc(T)`
/// container box, or `null` for inline primitives and `LeafRc` leaves
/// (`.string`, `.symbol`, `.bigint`).
pub inline fn boxGcLink(v: JSValue) ?*zvalue.GcLink {
    return switch (v.unpack()) {
        .undefined, .null, .boolean, .number, .string, .symbol, .bigint => null,
        .array => |box| &box.gc_link,
        .object => |box| &box.gc_link,
        .regex => |box| &box.gc_link,
        .map => |box| &box.gc_link,
        .set => |box| &box.gc_link,
        .@"error" => |box| &box.gc_link,
        .function => |box| &box.gc_link,
        .promise => |box| &box.gc_link,
        .date => |box| &box.gc_link,
        .proxy => |box| &box.gc_link,
        .array_buffer => |box| &box.gc_link,
        .data_view => |box| &box.gc_link,
        .typed_array => |box| &box.gc_link,
        .temporal => |box| &box.gc_link,
    };
}

/// Iterative mark-phase visitor backed by `GcLink.mark` epochs and a reusable
/// `gc_worklist` on `Interpreter` (zero `AutoHashMap` allocations or lookups).
const Marker = struct {
    interp: *Interpreter,
    epoch: u8,

    inline fn pushLink(self: *Marker, link: *zvalue.GcLink) void {
        if (link.tag == 0 or link.mark == self.epoch) return;
        link.mark = self.epoch;
        self.interp.gc_worklist.append(self.interp.gc_allocator, link) catch {
            // OOM fallback: trace synchronously so live children are never mis-swept.
            self.traceLink(link);
        };
    }

    pub fn drain(self: *Marker) void {
        while (self.interp.gc_worklist.pop()) |link| {
            self.traceLink(link);
        }
    }

    pub fn value(self: *Marker, v: JSValue) void {
        if (!v.needsDeinit() or v.isString() or v.isSymbol() or v.isBigInt()) return;
        const link = boxGcLink(v) orelse return;
        self.pushLink(link);
    }

    pub fn environment(self: *Marker, e: *Environment) void {
        self.pushLink(&e.gc_link);
    }

    pub fn arrayIterCtx(self: *Marker, ic: *builtins.ArrayIterCtx) void {
        self.pushLink(&ic.gc_link);
    }

    pub fn contextKind(self: *Marker, kind: u8, ptr: *anyopaque) void {
        if (kind == 0) return;
        switch (@as(GcTag, @fromBackingInt(@intCast(kind)))) {
            .closure_ctx => self.pushLink(&@as(*ClosureCtx, @ptrCast(@alignCast(ptr))).gc_link),
            .fiber_state => self.pushLink(&@as(*FiberState, @ptrCast(@alignCast(ptr))).gc_link),
            .class_ctx => self.pushLink(&@as(*ClassCtx, @ptrCast(@alignCast(ptr))).gc_link),
            .promise_cap_ctx => self.pushLink(&@as(*builtins.PromiseCapCtx, @ptrCast(@alignCast(ptr))).gc_link),
            .bound_ctx => self.pushLink(&@as(*builtins.BoundCtx, @ptrCast(@alignCast(ptr))).gc_link),
            .finally_ctx => self.pushLink(&@as(*builtins.FinallyCtx, @ptrCast(@alignCast(ptr))).gc_link),
            .all_ctx => self.pushLink(&@as(*builtins.AllCtx, @ptrCast(@alignCast(ptr))).gc_link),
            .all_elem_ctx => self.pushLink(&@as(*builtins.AllElemCtx, @ptrCast(@alignCast(ptr))).gc_link),
            .race_ctx => self.pushLink(&@as(*builtins.RaceCtx, @ptrCast(@alignCast(ptr))).gc_link),
            .revoke_ctx => self.pushLink(&@as(*builtins.RevokeCtx, @ptrCast(@alignCast(ptr))).gc_link),
            .upvalue_cell => self.pushLink(&@as(*UpvalueCell, @ptrCast(@alignCast(ptr))).gc_link),
            .vm_gen_frame => self.pushLink(&@as(*VmGeneratorFrame, @ptrCast(@alignCast(ptr))).gc_link),
            .async_vm_ctx => self.pushLink(&@as(*AsyncVmCtx, @ptrCast(@alignCast(ptr))).gc_link),
            .async_dispose_ctx => self.pushLink(&@as(*AsyncDisposeCtx, @ptrCast(@alignCast(ptr))).gc_link),
            .async_from_sync_ctx => self.pushLink(&@as(*AsyncFromSyncCtx, @ptrCast(@alignCast(ptr))).gc_link),
            .async_vm_gen_ctx => self.pushLink(&@as(*AsyncVmGenCtx, @ptrCast(@alignCast(ptr))).gc_link),
            .array_iter_ctx => self.pushLink(&@as(*builtins.ArrayIterCtx, @ptrCast(@alignCast(ptr))).gc_link),
            .wrapped_fn_ctx => self.pushLink(&@as(*interpreter_mod.WrappedFnCtx, @ptrCast(@alignCast(ptr))).gc_link),
            else => {},
        }
    }

    fn markFiberState(self: *Marker, fs: *FiberState) void {
        self.pushLink(&fs.gc_link);
    }

    fn traceLink(self: *Marker, link: *zvalue.GcLink) void {
        switch (@as(GcTag, @fromBackingInt(@intCast(link.tag)))) {
            .none => {},
            .array => {
                const box: *zvalue.Rc(zarray.ZArray(JSValue)) = @fieldParentPtr("gc_link", link);
                self.interp.traceValueChildren(JSValue.fromArray(box), self);
            },
            .object => {
                const box: *zvalue.Rc(zobject.ZObject(JSValue)) = @fieldParentPtr("gc_link", link);
                self.interp.traceValueChildren(JSValue.fromObject(box), self);
                if (self.interp.generator_fibers.get(@intFromPtr(box))) |fs| self.pushLink(&fs.gc_link);
                if (box.value.native_external) |ext| {
                    if (ext.type_tag == UPVALUE_TYPE_TAG) {
                        if (ext.ptr) |p| self.pushLink(&@as(*UpvalueCell, @ptrCast(@alignCast(p))).gc_link);
                    } else if (ext.type_tag == VM_GEN_TYPE_TAG) {
                        if (ext.ptr) |p| self.pushLink(&@as(*VmGeneratorFrame, @ptrCast(@alignCast(p))).gc_link);
                    }
                }
            },
            .regex => {
                const box: *zvalue.Rc(zregex.Regex) = @fieldParentPtr("gc_link", link);
                self.interp.traceValueChildren(JSValue.fromRegexBox(box), self);
            },
            .map => {
                const box: *zvalue.Rc(zmap.ZMap(JSValue, JSValue)) = @fieldParentPtr("gc_link", link);
                self.interp.traceValueChildren(JSValue.fromMap(box), self);
            },
            .set => {
                const box: *zvalue.Rc(zset.ZSet(JSValue)) = @fieldParentPtr("gc_link", link);
                self.interp.traceValueChildren(JSValue.fromSet(box), self);
            },
            .@"error" => {
                const box: *zvalue.Rc(zerror.ZError(JSValue)) = @fieldParentPtr("gc_link", link);
                self.interp.traceValueChildren(JSValue.fromError(box), self);
            },
            .function => {
                const box: *zvalue.Rc(zvalue.Callable) = @fieldParentPtr("gc_link", link);
                self.interp.traceValueChildren(JSValue.fromFunction(box), self);
            },
            .promise => {
                const box: *zvalue.Rc(zvalue.ZPromise(JSValue)) = @fieldParentPtr("gc_link", link);
                self.interp.traceValueChildren(JSValue.fromPromise(box), self);
            },
            .date => {
                const box: *zvalue.Rc(zdate.ZDate) = @fieldParentPtr("gc_link", link);
                self.interp.traceValueChildren(JSValue.fromDate(box), self);
            },
            .proxy => {
                const box: *zvalue.Rc(zvalue.Proxy) = @fieldParentPtr("gc_link", link);
                self.interp.traceValueChildren(JSValue.fromProxy(box), self);
            },
            .array_buffer => {
                const box: *zvalue.Rc(zvalue.ArrayBuffer) = @fieldParentPtr("gc_link", link);
                self.interp.traceValueChildren(JSValue.fromArrayBuffer(box), self);
            },
            .data_view => {
                const box: *zvalue.Rc(zvalue.DataViewBox) = @fieldParentPtr("gc_link", link);
                self.interp.traceValueChildren(JSValue.fromDataView(box), self);
            },
            .typed_array => {
                const box: *zvalue.Rc(zvalue.TypedArrayBox) = @fieldParentPtr("gc_link", link);
                self.interp.traceValueChildren(JSValue.fromTypedArray(box), self);
            },
            .temporal => {
                const box: *zvalue.Rc(zvalue.TemporalValue) = @alignCast(@fieldParentPtr("gc_link", link));
                self.interp.traceValueChildren(JSValue.fromTemporal(box), self);
            },
            .environment => {
                const e: *Environment = @fieldParentPtr("gc_link", link);
                e.traceChildren(self);
                if (e.private_ctx) |pc| self.pushLink(&interpreter_mod.classCtxFromOpaque(pc).gc_link);
            },
            .closure_ctx => {
                const cc: *ClosureCtx = @fieldParentPtr("gc_link", link);
                cc.traceChildren(self);
                if (cc.private_ctx) |pc| self.pushLink(&interpreter_mod.classCtxFromOpaque(pc).gc_link);
            },
            .fiber_state => {
                const fs: *FiberState = @fieldParentPtr("gc_link", link);
                fs.traceChildren(self);
                if (fs.private_ctx) |pc| self.pushLink(&interpreter_mod.classCtxFromOpaque(pc).gc_link);
            },
            .class_ctx => {
                const cx: *ClassCtx = @fieldParentPtr("gc_link", link);
                cx.traceChildren(self);
                if (cx.outer_private_ctx) |opc| self.pushLink(&opc.gc_link);
            },
            .promise_cap_ctx => {
                const cap: *builtins.PromiseCapCtx = @fieldParentPtr("gc_link", link);
                self.value(cap.promise);
            },
            .bound_ctx => {
                const bc: *builtins.BoundCtx = @fieldParentPtr("gc_link", link);
                self.value(bc.target);
                self.value(bc.bound_this);
                for (bc.pre_args) |a| self.value(a);
            },
            .finally_ctx => {
                const c: *builtins.FinallyCtx = @fieldParentPtr("gc_link", link);
                self.value(c.handler);
                self.value(c.aux);
            },
            .all_ctx => {
                const c: *builtins.AllCtx = @fieldParentPtr("gc_link", link);
                for (c.results) |r| self.value(r);
                self.value(c.derived);
                self.value(c.resolve_fn);
                self.value(c.reject_fn);
            },
            .all_elem_ctx => {
                const c: *builtins.AllElemCtx = @fieldParentPtr("gc_link", link);
                self.pushLink(&c.all.gc_link);
            },
            .race_ctx => {
                const c: *builtins.RaceCtx = @fieldParentPtr("gc_link", link);
                self.value(c.derived);
                self.value(c.resolve_fn);
                self.value(c.reject_fn);
            },
            .revoke_ctx => {
                const c: *builtins.RevokeCtx = @fieldParentPtr("gc_link", link);
                self.value(c.proxy);
            },
            .upvalue_cell => {
                const c: *UpvalueCell = @fieldParentPtr("gc_link", link);
                self.value(c.val);
            },
            .vm_gen_frame => {
                const f: *VmGeneratorFrame = @fieldParentPtr("gc_link", link);
                if (f.env) |e| self.environment(e);
                if (f.async_gen_ctx) |ag| self.pushLink(&ag.gc_link);
                self.value(f.this_value);
                self.value(f.pending_val);
                for (f.regs) |r| self.value(r);
                for (f.args) |a| self.value(a);
            },
            .async_vm_ctx => {
                const c: *AsyncVmCtx = @fieldParentPtr("gc_link", link);
                self.value(c.gen_obj);
                self.value(c.promise);
            },
            .async_dispose_ctx => {
                const c: *AsyncDisposeCtx = @fieldParentPtr("gc_link", link);
                self.value(c.promise);
                self.value(c.err_val);
                for (c.items.items) |entry| {
                    self.value(entry.value);
                    self.value(entry.method);
                }
            },
            .async_from_sync_ctx => {
                const c: *AsyncFromSyncCtx = @fieldParentPtr("gc_link", link);
                self.value(c.iter);
                self.value(c.next_fn);
            },
            .async_vm_gen_ctx => {
                const c: *AsyncVmGenCtx = @fieldParentPtr("gc_link", link);
                self.value(c.gen_obj);
                for (c.queue.items) |req| {
                    self.value(req.val);
                    self.value(req.promise);
                }
            },
            .array_iter_ctx => {
                const c: *builtins.ArrayIterCtx = @fieldParentPtr("gc_link", link);
                self.value(c.source);
                for (c.items) |item| self.value(item);
            },
            .wrapped_fn_ctx => {
                const c: *interpreter_mod.WrappedFnCtx = @fieldParentPtr("gc_link", link);
                self.value(c.target);
            },
        }
    }
};

/// O(1) sweep-phase visitor: checks `boxGcLink(v).mark == DEAD_MARK` directly
/// on the child box's intrusive `GcLink` instead of looking up a `garbage`
/// hash set. Pure `LeafRc` values (`.string`, `.symbol`, `.bigint`) have no
/// `GcLink` and are always released via `v.deinit()`.
const Sweeper = struct {
    pub fn value(self: *Sweeper, v: JSValue) void {
        _ = self;
        if (!v.needsDeinit()) return;
        if (boxGcLink(v)) |link| {
            if (link.mark == DEAD_MARK) return;
        }
        v.deinit();
    }

    pub fn environment(self: *Sweeper, e: *Environment) void {
        _ = self;
        _ = e;
    }
};

pub fn init(backing_allocator: Allocator, console_writer: *std.Io.Writer) !Interpreter {
    var self: Interpreter = .{
        .arena_state = std.heap.ArenaAllocator.init(backing_allocator),
        .gc_allocator = backing_allocator,
        .global_env = undefined,
        .console_writer = console_writer,
        .console_error_writer = console_writer,
    };
    const pin = try self.gc_allocator.create(zobject.ShapeCachePin);
    pin.* = .{};
    pin.activate(self.gc_allocator);
    self.shape_pin = pin;
    errdefer {
        pin.deactivateAndRelease();
        self.gc_allocator.destroy(pin);
    }
    const global_env = try self.gc_allocator.create(Environment);
    global_env.* = .{ .parent = null };
    try self.gcTrackEnvironment(global_env);
    self.global_env = global_env;
    return self;
}

/// Frees every value/environment/closure this interpreter ever
/// allocated. AST-adjacent/scratch data goes in one shot via the
/// arena as before; everything GC-tracked (roadmap item 15) goes
/// through `freeAllGcNodes` first -- unlike `collectGarbage()`'s
/// normal sweep (which only frees what's unreachable), this frees
/// the WHOLE registry unconditionally, live or not, since the
/// interpreter itself is going away. Once that's done every JSValue
/// this interpreter ever created is gone, so the side-tables below
/// only need their OWN backing storage freed (gc_allocator-allocated
/// key strings, then each map/list's internal array) -- touching any
/// JSValue still stored in them again would be a double-free.
pub fn deinit(self: *Interpreter) void {
    // Join all `$262.agent` worker threads BEFORE freeing any GC-tracked
    // SharedArrayBuffer backing storage so workers never observe freed memory.
    if (self.owns_agent_cluster) {
        if (self.agent_cluster) |cluster| {
            cluster.shutdownAndJoin();
        }
    }
    if (self.agent_cluster) |cluster| {
        for (self.async_waiters.items) |aw| {
            cluster.cancelAsyncWaiter(aw.waiter);
        }
    }

    self.tearing_down = true;
    self.syncCurrentRealm();

    const abi_rt = @import("abi_rt");
    const za = self.gcZIntAlloc();
    var bcit = self.compiled_bytecode.valueIterator();
    while (bcit.next()) |maybe_cb| {
        if (maybe_cb.*) |cb| {
            abi_rt.zvm_block_deinit(za, cb);
        }
    }
    self.compiled_bytecode.deinit(self.gc_allocator);

    var hrit = self.host_roots.keyIterator();
    while (hrit.next()) |slot_ptr| {
        const slot = slot_ptr.*;
        slot.val.deinit();
        self.gc_allocator.destroy(slot);
    }
    self.host_roots.deinit(self.gc_allocator);
    for (self.host_scope_values.items) |v| v.deinit();
    self.host_scope_values.deinit(self.gc_allocator);
    for (self.host_templates.items) |tmpl| {
        if (tmpl.fast_shape) |shape| shape.release();
        for (tmpl.keys) |k| self.gc_allocator.free(k);
        self.gc_allocator.free(tmpl.keys);
        self.gc_allocator.destroy(tmpl);
    }
    self.host_templates.deinit(self.gc_allocator);
    self.host_loop_mutex.lock();
    self.host_loop_tasks.deinit(self.gc_allocator);
    self.host_loop_mutex.unlock();
    for (self.host_fast_fns.items) |fc| self.gc_allocator.destroy(fc);
    self.host_fast_fns.deinit(self.gc_allocator);

    self.freeAllGcNodes();
    self.gc_worklist.deinit(self.gc_allocator);
    if (self.shape_pin) |pin| {
        pin.deactivateAndRelease();
        self.gc_allocator.destroy(pin);
        self.shape_pin = null;
    }

    if (self.realms.items.len > 0) {
        for (self.realms.items) |r| {
            r.deinitStorage(self.gc_allocator);
            self.gc_allocator.destroy(r);
        }
        self.realms.deinit(self.gc_allocator);
    } else {
        var mcit = self.method_cache.keyIterator();
        while (mcit.next()) |k| self.gc_allocator.free(k.*);
        self.method_cache.deinit(self.gc_allocator);
        self.global_var_names.deinit(self.gc_allocator);
        self.eval_var_names.deinit(self.gc_allocator);
        self.global_builtin_names.deinit(self.gc_allocator);
    }
    self.fn_realms.deinit(self.gc_allocator);
    self.global_object_realms.deinit(self.gc_allocator);
    self.ctor_intrinsics.deinit(self.gc_allocator);
    self.template_objects.deinit(self.gc_allocator);
    var nmit = self.native_modules.keyIterator();
    while (nmit.next()) |k| self.gc_allocator.free(k.*);
    self.native_modules.deinit(self.gc_allocator);
    self.iter_slots.deinit(self.gc_allocator);

    var skit = self.symbol_keys.keyIterator();
    while (skit.next()) |k| self.gc_allocator.free(k.*);
    self.symbol_keys.deinit(self.gc_allocator);

    var srit = self.symbol_registry.keyIterator();
    while (srit.next()) |k| self.gc_allocator.free(k.*);
    self.symbol_registry.deinit(self.gc_allocator);

    // modules' keys (loaded.path) are arena-allocated (the loader
    // gets the arena, not gc_allocator -- see loadModule), freed in
    // bulk by arena_state.deinit() below. The *ModuleRecord VALUES
    // are gc_allocator's, though (gc.create(ModuleRecord) in
    // loadModule) -- freeAllGcNodes() above already tore down each
    // record's `.exports` JSValue (it's a GC root via markRoots, see
    // collectGarbage), so only the record struct itself (the pointer
    // container) needs destroying here, not its fields.
    var mod_it = self.modules.valueIterator();
    while (mod_it.next()) |rec| {
        rec.*.deinitStorage(self.gc_allocator);
        self.gc_allocator.destroy(rec.*);
    }
    self.modules.deinit(self.gc_allocator);
    self.regex_state.deinit(self.gc_allocator);
    self.regexp_string_iters.deinit(self.gc_allocator);
    // Entries left at teardown: their JSValues went with freeAllGcNodes,
    // only their storage remains.
    var osd = self.object_slots.valueIterator();
    while (osd.next()) |slots| slots.freeStorage(self.gc_allocator);
    self.object_slots.deinit(self.gc_allocator);
    self.proto_refs.deinit(self.gc_allocator);
    self.array_props.deinit(self.gc_allocator);
    self.arguments_arrays.deinit(self.gc_allocator);
    self.deleted_arguments_length.deinit(self.gc_allocator);
    self.immutable_array_buffers.deinit(self.gc_allocator);

    var ctit = self.console_timers.keyIterator();
    while (ctit.next()) |k| self.gc_allocator.free(k.*);
    self.console_timers.deinit(self.gc_allocator);

    var ccit = self.console_counts.keyIterator();
    while (ccit.next()) |k| self.gc_allocator.free(k.*);
    self.console_counts.deinit(self.gc_allocator);
    self.interned_prop_keys.deinit(self.gc_allocator);
    self.temporal_props.deinit(self.gc_allocator);
    self.temporal_protos.deinit(self.gc_allocator);
    self.primitive_wrapper_data.deinit(self.gc_allocator);
    self.iter_next_cache.deinit(self.gc_allocator);
    self.deleted_fn_props.deinit(self.gc_allocator);
    self.generator_fibers.deinit(self.gc_allocator);
    self.raw_json_objects.deinit(self.gc_allocator);
    self.pending_jobs.deinit(self.gc_allocator);
    self.timers.deinit(self.gc_allocator);
    self.async_waiters.deinit(self.gc_allocator);
    if (self.owns_agent_cluster) {
        if (self.agent_cluster) |cluster| {
            cluster.destroy();
            self.agent_cluster = null;
        }
    }

    self.arena_state.deinit();
}

// ---- GC (roadmap item 15, phases 3+4) --------------------------------

/// Fired by `Rc(T).destroy()` (via the GC hook set in `gcTrack`)
/// whenever a tracked box's refcount naturally reaches zero mid-run --
/// the common case for acyclic garbage. Keeps the registry from ever
/// holding a dangling entry.
fn releaseValue(_: void, v: JSValue) void {
    v.deinit();
}

fn markValue(marker: *Marker, v: JSValue) void {
    marker.value(v);
}

fn sweepValue(sweeper: *Sweeper, v: JSValue) void {
    sweeper.value(v);
}

fn gcCleanupBoxSideTables(self: *Interpreter, addr: usize) void {
    _ = self.iter_slots.remove(addr);
    // A destroyed box might be a `.regex` with its own entry in
    // regex_state (source/flags duped separately from whatever the
    // Regex engine itself owns, for `.source`/`.flags` reflection --
    // see makeRegex) -- a no-op lookup for every other box kind,
    // real cleanup only for regex boxes.
    if (self.regex_state.fetchRemove(addr)) |kv| {
        self.gc_allocator.free(kv.value.source);
        self.gc_allocator.free(kv.value.flags);
        // During deinit's freeAllGcNodes every registered box (these
        // included) is freed by the sweep itself.
        if (!self.tearing_down) {
            kv.value.last_index.deinit();
            if (kv.value.props) |bag| bag.deinit();
        }
    }
    // The reference an object held to a JS-supplied prototype.
    if (self.proto_refs.fetchRemove(addr)) |kv| {
        if (!self.tearing_down) kv.value.deinit();
    }
    // Per-address side tables: an entry left behind would leak its value
    // and be inherited by the next box allocated at the same address.
    if (self.array_props.fetchRemove(addr)) |kv| {
        if (!self.tearing_down) kv.value.deinit();
    }
    if (self.temporal_props.fetchRemove(addr)) |kv| {
        if (!self.tearing_down) kv.value.deinit();
    }
    if (self.temporal_protos.fetchRemove(addr)) |kv| {
        if (!self.tearing_down) kv.value.deinit();
    }
    if (self.primitive_wrapper_data.fetchRemove(addr)) |kv| {
        if (!self.tearing_down) kv.value.deinit();
    }
    if (self.iter_next_cache.fetchRemove(addr)) |kv| {
        if (!self.tearing_down) kv.value.deinit();
    }
    _ = self.deleted_fn_props.remove(addr);
    _ = self.fn_realms.remove(addr);
    _ = self.ctor_intrinsics.remove(addr);
    _ = self.global_object_realms.remove(addr);
    _ = self.generator_fibers.remove(addr);
    _ = self.raw_json_objects.remove(addr);
    _ = self.immutable_array_buffers.remove(addr);
    // A builtin instance's internal slots (WeakMap & co., Iterator helpers).
    if (self.object_slots.fetchRemove(addr)) |kv| {
        var slots = kv.value;
        if (!self.tearing_down) slots.eachValue({}, releaseValue);
        slots.freeStorage(self.gc_allocator);
    }
    // Same for a %RegExpStringIterator%'s slots.
    if (self.regexp_string_iters.fetchRemove(addr)) |kv| {
        if (!self.tearing_down) {
            kv.value.r.deinit();
            kv.value.s.deinit();
        }
    }
    if (!self.tearing_down) {
        if (self.host_box_destroy_fn) |hook| {
            if (self.host_box_destroy_ctx) |hctx| {
                hook(hctx, addr);
            }
        }
    }
}

fn makeBoxDestroyHook(comptime BoxType: type) *const fn (ctx: *anyopaque, box: *anyopaque) void {
    return &struct {
        fn onDestroy(ctx: *anyopaque, raw_box: *anyopaque) void {
            const self: *Interpreter = @ptrCast(@alignCast(ctx));
            const typed_box: *BoxType = @ptrCast(@alignCast(raw_box));
            if (typed_box.gc_link.isLinked()) {
                typed_box.gc_link.unlink(&self.gc_head);
                self.gc_count -= 1;
            }
            gcCleanupBoxSideTables(self, @intFromPtr(raw_box));
        }
    }.onDestroy;
}

inline fn gcRegisterLink(self: *Interpreter, link: *zvalue.GcLink, tag: GcTag) void {
    link.tag = @backingInt(tag);
    if (!link.isLinked()) {
        link.link(&self.gc_head);
        self.gc_count += 1;
    }
}

inline fn gcRegisterBox(self: *Interpreter, box: anytype, comptime tag: GcTag) void {
    const BoxType = @TypeOf(box.*);
    if (box.gc_hook == null) {
        _ = box.setGcHook(self, makeBoxDestroyHook(BoxType));
    }
    gcRegisterLink(self, &box.gc_link, tag);
}

/// Registers a container-shaped JSValue (leaves are silently ignored) into
/// the intrusive GC list in O(1) with 0 allocations, wiring the typed GC
/// hook so natural Rc teardown unlinks `box.gc_link` in O(1).
pub fn gcTrack(self: *Interpreter, v: JSValue) !void {
    self.assertNotInNoGc();
    switch (v.unpack()) {
        // Pure primitive leaves: never hold outgoing JSValue references,
        // proto_refs, or side-tables, so they rely solely on LeafRc.
        .undefined, .null, .boolean, .number, .string, .symbol, .bigint => return,
        .array => |box| gcRegisterBox(self, box, .array),
        .object => |box| gcRegisterBox(self, box, .object),
        .regex => |box| gcRegisterBox(self, box, .regex),
        .map => |box| gcRegisterBox(self, box, .map),
        .set => |box| gcRegisterBox(self, box, .set),
        .@"error" => |box| gcRegisterBox(self, box, .@"error"),
        .function => |box| gcRegisterBox(self, box, .function),
        .promise => |box| gcRegisterBox(self, box, .promise),
        .date => |box| gcRegisterBox(self, box, .date),
        .proxy => |box| gcRegisterBox(self, box, .proxy),
        .array_buffer => |box| gcRegisterBox(self, box, .array_buffer),
        .data_view => |box| gcRegisterBox(self, box, .data_view),
        .typed_array => |box| gcRegisterBox(self, box, .typed_array),
        .temporal => |box| gcRegisterBox(self, box, .temporal),
    }
}

/// Registers every container node of a JSValue tree built OUTSIDE the
/// gcNew*/gcTrack path -- namely JSON.parse/YAML.parse, which construct
/// their result via z-value's raw constructors (JSValue.newObject/
/// newArray/newString) one level at a time, with no call back into the
/// interpreter that would normally register each node. Without this,
/// the whole tree (root AND every nested node) is invisible to
/// freeAllGcNodes()/collectGarbage() and only survives via correct Rc
/// bookkeeping, if at all -- an unassigned or later-orphaned
/// JSON.parse() result leaks unconditionally otherwise. Scoped to the
/// node kinds a JSON/YAML parser can actually produce (object/array/
/// string); a plain recursive walk with no cycle guard is safe because
/// freshly parsed text can never encode a back-reference.
pub fn gcAdoptTree(self: *Interpreter, v: JSValue) !void {
    switch (v.unpack()) {
        .object => |box| {
            try self.gcTrack(v);
            if (box.value.getPrototype() == null and self.protos.object.isObject()) {
                try box.value.setPrototype(&self.protos.object.asObject().value);
            }
            var vit = box.value.ownValuesIterator();
            while (vit.next()) |child| try self.gcAdoptTree(child);
        },
        .array => |box| {
            try self.gcTrack(v);
            if (self.current_realm != self.root_realm and self.protos.array.isObject()) {
                try self.setOwnedPrototype(v, self.protos.array);
            }
            for (box.value.toSliceMut()) |child| try self.gcAdoptTree(child);
        },
        else => {},
    }
}

/// Registers a non-Rc GC node (Environment/ClosureCtx/FiberState/ClassCtx/etc.)
/// into the intrusive doubly-linked list in O(1) with 0 allocations.
pub fn gcTrackLink(self: *Interpreter, link: *zvalue.GcLink, tag: GcTag) !void {
    gcRegisterLink(self, link, tag);
}
pub fn gcTrackEnvironment(self: *Interpreter, e: *Environment) !void {
    gcRegisterLink(self, &e.gc_link, .environment);
}
pub fn gcTrackClosureCtx(self: *Interpreter, cc: *ClosureCtx) !void {
    gcRegisterLink(self, &cc.gc_link, .closure_ctx);
}
pub fn gcTrackFiberState(self: *Interpreter, fs: *FiberState) !void {
    gcRegisterLink(self, &fs.gc_link, .fiber_state);
}
pub fn gcTrackClassCtx(self: *Interpreter, cx: *ClassCtx) !void {
    gcRegisterLink(self, &cx.gc_link, .class_ctx);
}
pub fn gcTrackPromiseCapCtx(self: *Interpreter, cap: *builtins.PromiseCapCtx) !void {
    gcRegisterLink(self, &cap.gc_link, .promise_cap_ctx);
}
pub fn gcTrackBoundCtx(self: *Interpreter, bc: *builtins.BoundCtx) !void {
    gcRegisterLink(self, &bc.gc_link, .bound_ctx);
}
pub fn gcTrackFinallyCtx(self: *Interpreter, c: *builtins.FinallyCtx) !void {
    gcRegisterLink(self, &c.gc_link, .finally_ctx);
}
pub fn gcTrackAllCtx(self: *Interpreter, c: *builtins.AllCtx) !void {
    gcRegisterLink(self, &c.gc_link, .all_ctx);
}
pub fn gcTrackAllElemCtx(self: *Interpreter, c: *builtins.AllElemCtx) !void {
    gcRegisterLink(self, &c.gc_link, .all_elem_ctx);
}
pub fn gcTrackRaceCtx(self: *Interpreter, c: *builtins.RaceCtx) !void {
    gcRegisterLink(self, &c.gc_link, .race_ctx);
}
pub fn gcTrackRevokeCtx(self: *Interpreter, c: *builtins.RevokeCtx) !void {
    gcRegisterLink(self, &c.gc_link, .revoke_ctx);
}
pub fn gcNewUpvalueCell(self: *Interpreter, init_val: JSValue) !*UpvalueCell {
    const cell = try self.gc_allocator.create(UpvalueCell);
    cell.* = .{ .val = init_val.retain() };
    gcRegisterLink(self, &cell.gc_link, .upvalue_cell);
    return cell;
}
pub fn gcNewVmGenFrame(self: *Interpreter, reg_count: usize, env: ?*Environment, this_val: JSValue, code_block_ptr: ?*anyopaque, is_async: bool) !*VmGeneratorFrame {
    const f = try self.gc_allocator.create(VmGeneratorFrame);
    errdefer self.gc_allocator.destroy(f);
    const regs: []JSValue = if (reg_count > 0) try self.gc_allocator.alloc(JSValue, reg_count) else &.{};
    errdefer if (regs.len > 0) self.gc_allocator.free(regs);
    if (regs.len > 0) @memset(regs, JSValue.UNDEFINED);
    f.* = .{
        .code_block_ptr = code_block_ptr,
        .env = env,
        .this_value = this_val.retain(),
        .pending_val = JSValue.UNDEFINED,
        .regs = regs,
        .pc = 0,
        .state = .suspended_start,
        .is_async = is_async,
    };
    gcRegisterLink(self, &f.gc_link, .vm_gen_frame);
    return f;
}
pub fn gcNewAsyncVmCtx(
    self: *Interpreter,
    gen_obj: JSValue,
    promise: JSValue,
    block: *const @import("abi_rt").VmBlockHandle,
) !*AsyncVmCtx {
    const c = try self.gc_allocator.create(AsyncVmCtx);
    errdefer self.gc_allocator.destroy(c);
    c.* = .{
        .interp = self,
        .gen_obj = gen_obj.retain(),
        .promise = promise.retain(),
        .block = block,
        .settled = false,
    };
    gcRegisterLink(self, &c.gc_link, .async_vm_ctx);
    return c;
}
pub fn gcNewAsyncDisposeCtx(
    self: *Interpreter,
    promise: JSValue,
    has_err: bool,
    err_val: JSValue,
    items: std.ArrayListUnmanaged(@import("environment.zig").DisposableResource),
) !*AsyncDisposeCtx {
    const c = try self.gc_allocator.create(AsyncDisposeCtx);
    errdefer self.gc_allocator.destroy(c);
    c.* = .{
        .interp = self,
        .promise = promise.retain(),
        .has_err = has_err,
        .err_val = if (has_err) err_val.retain() else JSValue.UNDEFINED,
        .items = items,
    };
    gcRegisterLink(self, &c.gc_link, .async_dispose_ctx);
    return c;
}
pub fn gcNewAsyncFromSyncCtx(
    self: *Interpreter,
    iter: JSValue,
    next_fn: JSValue,
) !*AsyncFromSyncCtx {
    const c = try self.gc_allocator.create(AsyncFromSyncCtx);
    errdefer self.gc_allocator.destroy(c);
    c.* = .{
        .interp = self,
        .iter = iter.retain(),
        .next_fn = next_fn.retain(),
    };
    gcRegisterLink(self, &c.gc_link, .async_from_sync_ctx);
    return c;
}
pub fn gcNewAsyncVmGenCtx(
    self: *Interpreter,
    block: *const @import("abi_rt").VmBlockHandle,
) !*AsyncVmGenCtx {
    const c = try self.gc_allocator.create(AsyncVmGenCtx);
    errdefer self.gc_allocator.destroy(c);
    c.* = .{
        .interp = self,
        .block = block,
    };
    gcRegisterLink(self, &c.gc_link, .async_vm_gen_ctx);
    return c;
}
pub fn gcTrackArrayIterCtx(self: *Interpreter, c: *builtins.ArrayIterCtx) !void {
    gcRegisterLink(self, &c.gc_link, .array_iter_ctx);
}
pub fn gcTrackWrappedFnCtx(self: *Interpreter, c: *interpreter_mod.WrappedFnCtx) !void {
    gcRegisterLink(self, &c.gc_link, .wrapped_fn_ctx);
}

/// `Environment.child()` over `gc_allocator`, tracked. Every call site
/// that used to do `env.child(self.gc_allocator)` should
/// use this instead.
pub fn gcChildEnv(self: *Interpreter, parent: *Environment) !*Environment {
    const child_env = try parent.child(self.gc_allocator);
    try self.gcTrackEnvironment(child_env);
    return child_env;
}

pub fn gcNewObject(self: *Interpreter) !JSValue {
    const v = try JSValue.newObject(self.gc_allocator);
    errdefer v.deinit();
    try self.gcTrack(v);
    return v;
}
pub fn gcNewArray(self: *Interpreter) !JSValue {
    const v = try JSValue.newArray(self.gc_allocator);
    errdefer v.deinit();
    try self.gcTrack(v);
    if (self.current_realm != self.root_realm and self.protos.array.isObject()) {
        try self.setOwnedPrototype(v, self.protos.array);
    }
    return v;
}
pub fn gcNewMap(self: *Interpreter) !JSValue {
    const v = try JSValue.newMap(self.gc_allocator);
    errdefer v.deinit();
    try self.gcTrack(v);
    if (self.current_realm != self.root_realm and self.protos.map.isObject()) {
        try self.setOwnedPrototype(v, self.protos.map);
    }
    return v;
}
pub fn gcNewSet(self: *Interpreter) !JSValue {
    const v = try JSValue.newSet(self.gc_allocator);
    errdefer v.deinit();
    try self.gcTrack(v);
    if (self.current_realm != self.root_realm and self.protos.set.isObject()) {
        try self.setOwnedPrototype(v, self.protos.set);
    }
    return v;
}
pub fn gcNewFunction(self: *Interpreter, callable: zvalue.Callable) !JSValue {
    const v = try JSValue.newFunction(self.gc_allocator, callable);
    errdefer v.deinit();
    try self.gcTrack(v);
    if (self.current_realm != self.root_realm) {
        if (self.current_realm) |cr| {
            try self.fn_realms.put(self.gc_allocator, @intFromPtr(v.asFunction()), cr);
        }
    }
    return v;
}
pub fn gcNewPromise(self: *Interpreter) !JSValue {
    const v = try JSValue.newPromise(self.gc_allocator);
    errdefer v.deinit();
    try self.gcTrack(v);
    if (self.current_realm != self.root_realm and self.protos.promise.isObject()) {
        try self.setOwnedPrototype(v, self.protos.promise);
    }
    return v;
}
pub fn gcNewError(self: *Interpreter, kind: zvalue.ErrorKind, message: []const u8) !JSValue {
    const v = try JSValue.newError(self.gc_allocator, kind, message);
    errdefer v.deinit();
    try self.gcTrack(v);
    if (self.current_realm != self.root_realm) {
        const ep = self.protos.errorProtoFor(kind);
        if (ep.isObject()) try self.setOwnedPrototype(v, ep);
    }
    return v;
}
pub fn gcNewAggregateError(self: *Interpreter, message: []const u8, errs: []const JSValue) !JSValue {
    const v = try JSValue.newAggregateError(self.gc_allocator, message, errs);
    errdefer v.deinit();
    try self.gcTrack(v);
    if (self.current_realm != self.root_realm and self.protos.aggregate_error.isObject()) {
        try self.setOwnedPrototype(v, self.protos.aggregate_error);
    }
    return v;
}
pub fn gcNewSymbol(self: *Interpreter, description: ?[]const u8) !JSValue {
    return try JSValue.newSymbol(self.gc_allocator, description);
}
pub fn gcNewString(self: *Interpreter, content: []const u8) !JSValue {
    return try JSValue.newString(self.gc_allocator, content);
}
pub fn gcNewDate(self: *Interpreter, ms: i64) !JSValue {
    const v = try JSValue.newDate(self.gc_allocator, ms);
    errdefer v.deinit();
    try self.gcTrack(v);
    if (self.current_realm != self.root_realm and self.protos.date.isObject()) {
        try self.setOwnedPrototype(v, self.protos.date);
    }
    return v;
}
pub fn gcNewTemporal(self: *Interpreter, value: zvalue.TemporalValue) !JSValue {
    const v = try JSValue.newTemporal(self.gc_allocator, value);
    errdefer v.deinit();
    try self.gcTrack(v);
    if (self.current_realm != self.root_realm) {
        const tp = self.protos.temporalProtoFor(value);
        if (tp.isObject()) try self.setTemporalPrototype(v, tp);
    }
    return v;
}
pub fn gcNewBigInt(self: *Interpreter, raw_digit_text: []const u8) !JSValue {
    return try JSValue.newBigInt(self.gc_allocator, raw_digit_text);
}
/// For a `ZBigInt` already computed by an arithmetic op (`.add`/
/// `.mul`/etc.), not parsed from literal digit text.
pub fn gcNewBigIntValue(self: *Interpreter, v: zbigint.ZBigInt) !JSValue {
    return try JSValue.newBigIntFromValue(self.gc_allocator, v);
}
pub fn gcNewProxy(self: *Interpreter, target: JSValue, handler: JSValue) !JSValue {
    const v = try JSValue.newProxy(self.gc_allocator, target, handler);
    errdefer v.deinit();
    try self.gcTrack(v);
    return v;
}
pub fn gcNewArrayBuffer(self: *Interpreter, byte_length: usize) !JSValue {
    const v = try JSValue.newArrayBuffer(self.gc_allocator, byte_length);
    errdefer v.deinit();
    try self.gcTrack(v);
    if (self.current_realm != self.root_realm and self.protos.array_buffer.isObject()) {
        try self.setOwnedPrototype(v, self.protos.array_buffer);
    }
    return v;
}
pub fn gcNewResizableArrayBuffer(self: *Interpreter, byte_length: usize, max_byte_length: usize) !JSValue {
    const v = try JSValue.newResizableArrayBuffer(self.gc_allocator, byte_length, max_byte_length);
    errdefer v.deinit();
    try self.gcTrack(v);
    if (self.current_realm != self.root_realm and self.protos.array_buffer.isObject()) {
        try self.setOwnedPrototype(v, self.protos.array_buffer);
    }
    return v;
}
pub fn gcNewSharedArrayBuffer(self: *Interpreter, byte_length: usize) !JSValue {
    const v = try JSValue.newSharedArrayBuffer(self.gc_allocator, byte_length);
    errdefer v.deinit();
    try self.gcTrack(v);
    if (self.current_realm != self.root_realm and self.protos.shared_array_buffer.isObject()) {
        try self.setOwnedPrototype(v, self.protos.shared_array_buffer);
    }
    return v;
}
pub fn gcNewGrowableSharedArrayBuffer(self: *Interpreter, byte_length: usize, max_byte_length: usize) !JSValue {
    const v = try JSValue.newGrowableSharedArrayBuffer(self.gc_allocator, byte_length, max_byte_length);
    errdefer v.deinit();
    try self.gcTrack(v);
    if (self.current_realm != self.root_realm and self.protos.shared_array_buffer.isObject()) {
        try self.setOwnedPrototype(v, self.protos.shared_array_buffer);
    }
    return v;
}
/// For an `ArrayBuffer` already computed by an operation (e.g.
/// `ArrayBuffer.prototype.slice`'s copy), not freshly zero-allocated
/// -- same shape as `gcNewBigIntValue` for an already-computed
/// `ZBigInt`.
/// Takes ownership of `v`, also on failure (like z-value's constructors).
pub fn gcNewArrayBufferFromValue(self: *Interpreter, v: zbuffer.ArrayBuffer) !JSValue {
    var payload = v;
    const box = zvalue.Rc(zvalue.ArrayBuffer).create(self.gc_allocator, payload) catch |err| {
        payload.deinit();
        return err;
    };
    const jv: JSValue = JSValue.fromArrayBuffer(box);
    errdefer jv.deinit();
    try self.gcTrack(jv);
    if (self.current_realm != self.root_realm) {
        const p = self.arrayBufferProto(box.value.is_shared);
        if (p.isObject()) try self.setOwnedPrototype(jv, p);
    }
    return jv;
}
/// `owner` must already be a retained `.array_buffer` JSValue handed
/// off to this call (see `JSValue.newDataView`'s doc comment) --
/// callers pass `owner.retain()` at the call site, not a bare
/// `owner`.
pub fn gcNewDataView(self: *Interpreter, owner: JSValue, byte_offset: usize, byte_length: ?usize) zbuffer.BufferError!JSValue {
    const v = try JSValue.newDataView(self.gc_allocator, owner, byte_offset, byte_length);
    errdefer v.deinit();
    try self.gcTrack(v);
    if (self.current_realm != self.root_realm and self.protos.data_view.isObject()) {
        self.setOwnedPrototype(v, self.protos.data_view) catch return error.OutOfMemory;
    }
    return v;
}
/// `owner` must already be a retained `.array_buffer` JSValue (see
/// `gcNewDataView`'s doc comment -- same convention).
pub fn gcNewTypedArray(self: *Interpreter, owner: JSValue, byte_offset: usize, len: ?usize, kind: zvalue.TypedKind) zbuffer.BufferError!JSValue {
    const v = try JSValue.newTypedArray(self.gc_allocator, owner, byte_offset, len, kind);
    errdefer v.deinit();
    try self.gcTrack(v);
    if (self.current_realm != self.root_realm) {
        const tp = self.typedArrayProto(kind);
        if (tp.isObject()) self.setOwnedPrototype(v, tp) catch return error.OutOfMemory;
    }
    return v;
}

/// GC prep (phase 4): visits every JSValue directly held by a
/// container-shaped box, mirroring `JSValue.deinit()`'s own recursive
/// structure (zvalue.zig) but for marking/sweeping instead of
/// releasing -- see `Marker`/`Sweeper`. `.function`'s `ctx` is resolved
/// back to a ClosureCtx/FiberState/ClassCtx (if it is one) via a plain
/// registry lookup on its address -- natives whose ctx is `*Interpreter`
/// (or anything else untracked) just miss the lookup and stop there.
pub fn traceValueChildren(self: *Interpreter, v: JSValue, visitor: anytype) void {
    switch (v.unpack()) {
        // "No children" here is a DIFFERENT axis than heapBoxAddress's
        // leaf/boxed split (Step 1b/1c) -- don't expect the two lists to
        // match. heapBoxAddress asks "does this variant live in the GC
        // registry at all" (4 inline variants: no); this switch asks
        // "does this variant hold any JSValue to recurse into" --
        // string/regex/symbol/date/bigint/array_buffer are heap-boxed
        // but have no JSValue children. Temporal's native value is also
        // pure, while its optional own-property bag is an edge. This switch has no
        // `else`, so Zig already forces a case for any newly-added
        // JSValue variant (unlike gcTrack's old bug) -- the audit here
        // (z-interpreter-refactor.md, Step 1d) is confirming *this*
        // leaf group is genuinely correct, not just present.
        .undefined, .null, .boolean, .number, .string, .symbol, .bigint => {},
        .regex, .date, .array_buffer => {
            const addr = heapBoxAddress(v).?;
            if (self.array_props.get(addr)) |bag| visitor.value(bag);
            if (self.proto_refs.get(addr)) |p| visitor.value(p);
        },
        .temporal => |box| {
            if (self.temporal_props.get(@intFromPtr(box))) |bag| visitor.value(bag);
            if (self.temporal_protos.get(@intFromPtr(box))) |proto| visitor.value(proto);
        },
        .array => |box| {
            for (box.value.toSliceMut()) |*child| visitor.value(child.*);
            if (box.value.getSparse()) |sp| {
                var spit = sp.valueIterator();
                while (spit.next()) |child| visitor.value(child.*);
            }
            // The array's named-property bag hangs off the array, like
            // proto_refs below: a cycle through it (`r.self = r`) is still
            // collectable.
            if (self.array_props.get(@intFromPtr(box))) |bag| visitor.value(bag);
            if (self.proto_refs.get(@intFromPtr(box))) |p| visitor.value(p);
        },
        .object => |box| {
            var vit = box.value.ownValuesIterator();
            while (vit.next()) |child| {
                visitor.value(child);
            }
            if (self.proto_refs.get(@intFromPtr(box))) |p| visitor.value(p);
            // A wrapper object's boxed primitive (`new String("x")`).
            if (self.primitive_wrapper_data.get(@intFromPtr(box))) |prim| visitor.value(prim);
            if (self.iter_next_cache.get(@intFromPtr(box))) |nf| visitor.value(nf);
            if (self.iter_slots.get(@intFromPtr(box))) |ic| {
                if (@hasDecl(@TypeOf(visitor.*), "arrayIterCtx")) visitor.arrayIterCtx(ic);
            }
        },
        .map => |box| {
            for (box.value.keys()) |*key| visitor.value(key.*);
            for (box.value.values()) |*val| visitor.value(val.*);
            if (self.array_props.get(@intFromPtr(box))) |bag| visitor.value(bag);
            if (self.proto_refs.get(@intFromPtr(box))) |p| visitor.value(p);
        },
        .set => |box| {
            for (box.value.values()) |*val| visitor.value(val.*);
            if (self.array_props.get(@intFromPtr(box))) |bag| visitor.value(bag);
            if (self.proto_refs.get(@intFromPtr(box))) |p| visitor.value(p);
        },
        .@"error" => |box| {
            if (box.value.errors) |errs| for (errs) |*e| visitor.value(e.*);
            if (self.array_props.get(@intFromPtr(box))) |bag| visitor.value(bag);
            if (self.proto_refs.get(@intFromPtr(box))) |p| visitor.value(p);
        },
        .function => |box| {
            if (box.value.prototype) |p| visitor.value(p);
            if (box.value.statics) |s| visitor.value(s);
            if (self.proto_refs.get(@intFromPtr(box))) |p| visitor.value(p);
            if (box.value.ctx_kind != 0) {
                if (@hasDecl(@TypeOf(visitor.*), "contextKind")) {
                    visitor.contextKind(box.value.ctx_kind, box.value.ctx);
                }
            }
        },
        .promise => |box| {
            if (box.value.result) |r| visitor.value(r);
            for (box.value.reactions.items) |reaction| {
                if (reaction.on_fulfilled) |h| visitor.value(h);
                if (reaction.on_rejected) |h| visitor.value(h);
                if (reaction.derived) |d| visitor.value(d);
            }
            if (self.array_props.get(@intFromPtr(box))) |bag| visitor.value(bag);
            if (self.proto_refs.get(@intFromPtr(box))) |p| visitor.value(p);
        },
        .proxy => |box| {
            visitor.value(box.value.target);
            visitor.value(box.value.handler);
        },
        .data_view => |box| {
            visitor.value(box.value.owner);
            if (self.array_props.get(@intFromPtr(box))) |bag| visitor.value(bag);
            if (self.proto_refs.get(@intFromPtr(box))) |p| visitor.value(p);
        },
        .typed_array => |box| {
            visitor.value(box.value.owner);
            if (self.array_props.get(@intFromPtr(box))) |bag| visitor.value(bag);
            if (self.proto_refs.get(@intFromPtr(box))) |p| visitor.value(p);
        },
    }
}

/// GC prep (phase 4): the root set. Everything reachable from here
/// (via traceChildren/traceValueChildren) survives a sweep.
pub fn markRoots(self: *Interpreter, marker: *Marker) void {
    self.syncCurrentRealm();
    if (self.realms.items.len > 0) {
        for (self.realms.items) |r| r.mark(marker);
    } else {
        marker.environment(self.global_env);
        if (self.script_env) |se| marker.environment(se);
        var mcit = self.method_cache.valueIterator();
        while (mcit.next()) |v| marker.value(v.*);
        if (self.global_object) |v| marker.value(v);
        if (self.eval_fn) |v| marker.value(v);
        if (self.regexp_ctor) |v| marker.value(v);
        if (self.regexp_string_iterator_proto) |v| marker.value(v);
        if (self.iterator_prototype) |v| marker.value(v);
        if (self.iterator_ctor) |v| marker.value(v);
        if (self.iterator_helper_proto) |v| marker.value(v);
        if (self.wrap_for_valid_iterator_proto) |v| marker.value(v);
        if (self.throw_type_error) |v| marker.value(v);
        if (self.object_ctor) |v| marker.value(v);
        if (self.error_ctor) |v| marker.value(v);
        if (self.function_ctor) |v| marker.value(v);
        if (self.abstract_module_source_ctor) |v| marker.value(v);
        if (self.abstract_module_source_proto) |v| marker.value(v);
        inline for (@typeInfo(Protos).@"struct".field_names) |name| marker.value(@field(self.protos, name));
    }
    if (self.pending_exception) |ex| marker.value(ex);
    if (self.pending_tail_call) |tc| {
        marker.value(tc.callee);
        marker.value(tc.this_value);
        for (tc.args) |a| marker.value(a);
    }
    if (self.construct_new_target) |target| marker.value(target);
    if (self.construct_proto) |proto| marker.value(proto);
    if (self.adopted_super_this) |value| marker.value(value);
    if (self.current_fiber) |fs| marker.markFiberState(fs);
    for (self.pending_jobs.items) |job| {
        if (job.handler) |h| marker.value(h);
        marker.value(job.argument);
        if (job.derived) |d| marker.value(d);
    }
    for (self.timers.items) |timer| marker.value(timer.callback);
    for (self.async_waiters.items) |aw| marker.value(aw.promise);
    var hrit = self.host_roots.keyIterator();
    while (hrit.next()) |slot_ptr| marker.value(slot_ptr.*.val);
    for (self.host_scope_values.items) |v| marker.value(v);
    if (self.owns_agent_cluster) {
        if (self.agent_cluster) |cluster| {
            for (cluster.broadcast_sabs.items) |sab| marker.value(sab);
        }
    }
    var mit = self.modules.valueIterator();
    while (mit.next()) |m| {
        if (m.*.env) |e| marker.environment(e);
        if (m.*.namespace) |ns| marker.value(ns);
        if (m.*.deferred_namespace) |dns| marker.value(dns);
        if (m.*.module_source_obj) |ms| marker.value(ms);
        if (m.*.import_meta) |im| marker.value(im);
        if (m.*.eval_error) |ee| marker.value(ee);
        if (m.*.top_level_capability) |tlc| marker.value(tlc);
    }
    var skit = self.symbol_keys.valueIterator();
    while (skit.next()) |v| marker.value(v.*);
    var srit = self.symbol_registry.valueIterator();
    while (srit.next()) |v| marker.value(v.*);
    var rsit = self.regex_state.valueIterator();
    while (rsit.next()) |st| {
        marker.value(st.last_index);
        if (st.props) |bag| marker.value(bag);
    }
    var toit = self.template_objects.valueIterator();
    while (toit.next()) |v| marker.value(v.*);
    var nmit = self.native_modules.valueIterator();
    while (nmit.next()) |v| marker.value(v.*);
    var osi = self.object_slots.valueIterator();
    while (osi.next()) |slots| slots.eachValue(marker, markValue);
    var rsi = self.regexp_string_iters.valueIterator();
    while (rsi.next()) |st| {
        marker.value(st.r);
        marker.value(st.s);
    }
    for (self.well_known_symbols) |maybe_sym| {
        if (maybe_sym) |v| marker.value(v);
    }
    if (self.symbol_iterator) |v| marker.value(v);
    if (self.symbol_async_iterator) |v| marker.value(v);
    if (self.symbol_to_string_tag) |v| marker.value(v);
    if (self.symbol_to_primitive) |v| marker.value(v);
    if (self.symbol_has_instance) |v| marker.value(v);
    if (self.symbol_dispose) |v| marker.value(v);
    if (self.symbol_async_dispose) |v| marker.value(v);
    const abi_rt = @import("abi_rt");
    const VmRootCb = struct {
        fn markVal(ctx: ?*anyopaque, bits: abi_rt.JsBits) callconv(.c) void {
            const m: *Marker = @ptrCast(@alignCast(ctx.?));
            m.value(.{ .bits = bits });
        }
        fn markEnv(ctx: ?*anyopaque, env_h: *abi_rt.EnvHandle) callconv(.c) void {
            const m: *Marker = @ptrCast(@alignCast(ctx.?));
            const env: *Environment = @ptrCast(@alignCast(env_h));
            m.environment(env);
        }
    };
    var vm_node = self.vm_roots_head;
    while (vm_node) |node| : (vm_node = node.prev) {
        node.walk_fn(node, marker, VmRootCb.markVal, VmRootCb.markEnv);
    }
}

/// Pass A of garbage teardown: sweeps all outgoing `JSValue` references via
/// `sweeper` and releases internal payload buffers (`box.value.deinit()`, etc.)
/// WITHOUT freeing the `Rc(T)` box or context struct memory itself yet.
/// Keeping all condemned nodes allocated until Pass B guarantees that
/// `boxGcLink(v).mark == DEAD_MARK` never reads freed/poisoned memory when two
/// condemned nodes reference each other in a cycle.
pub fn sweepGarbagePayload(self: *Interpreter, link: *zvalue.GcLink, sweeper: *Sweeper) void {
    switch (@as(GcTag, @fromBackingInt(@intCast(link.tag)))) {
        .none => {},
        .array => {
            const box: *zvalue.Rc(zarray.ZArray(JSValue)) = @fieldParentPtr("gc_link", link);
            for (box.value.toSliceMut()) |*child| sweeper.value(child.*);
            if (box.value.getSparse()) |sp| {
                var spit = sp.valueIterator();
                while (spit.next()) |child| sweeper.value(child.*);
            }
            if (self.array_props.fetchRemove(@intFromPtr(box))) |kv| sweeper.value(kv.value);
            _ = self.arguments_arrays.remove(@intFromPtr(box));
            _ = self.deleted_arguments_length.remove(@intFromPtr(box));
            if (self.proto_refs.fetchRemove(@intFromPtr(box))) |kv| sweeper.value(kv.value);
            box.value.deinit();
        },
        .object => {
            const box: *zvalue.Rc(zobject.ZObject(JSValue)) = @fieldParentPtr("gc_link", link);
            var vit = box.value.ownValuesIterator();
            while (vit.next()) |child| {
                sweeper.value(child);
            }
            if (self.proto_refs.fetchRemove(@intFromPtr(box))) |kv| sweeper.value(kv.value);
            if (self.primitive_wrapper_data.fetchRemove(@intFromPtr(box))) |kv| sweeper.value(kv.value);
            if (self.iter_next_cache.fetchRemove(@intFromPtr(box))) |kv| sweeper.value(kv.value);
            if (!self.tearing_down) {
                if (self.object_slots.fetchRemove(@intFromPtr(box))) |kv| {
                    var slots = kv.value;
                    slots.eachValue(sweeper, sweepValue);
                    slots.freeStorage(self.gc_allocator);
                }
                if (self.regexp_string_iters.fetchRemove(@intFromPtr(box))) |kv| {
                    sweeper.value(kv.value.r);
                    sweeper.value(kv.value.s);
                }
            }
            _ = self.global_object_realms.remove(@intFromPtr(box));
            box.value.deinit();
        },
        .map => {
            const box: *zvalue.Rc(zmap.ZMap(JSValue, JSValue)) = @fieldParentPtr("gc_link", link);
            for (box.value.keys()) |*key| sweeper.value(key.*);
            for (box.value.values()) |*val| sweeper.value(val.*);
            if (self.array_props.fetchRemove(@intFromPtr(box))) |kv| sweeper.value(kv.value);
            _ = self.arguments_arrays.remove(@intFromPtr(box));
            _ = self.deleted_arguments_length.remove(@intFromPtr(box));
            if (self.proto_refs.fetchRemove(@intFromPtr(box))) |kv| sweeper.value(kv.value);
            box.value.deinit();
        },
        .set => {
            const box: *zvalue.Rc(zset.ZSet(JSValue)) = @fieldParentPtr("gc_link", link);
            for (box.value.values()) |*val| sweeper.value(val.*);
            if (self.array_props.fetchRemove(@intFromPtr(box))) |kv| sweeper.value(kv.value);
            _ = self.arguments_arrays.remove(@intFromPtr(box));
            _ = self.deleted_arguments_length.remove(@intFromPtr(box));
            if (self.proto_refs.fetchRemove(@intFromPtr(box))) |kv| sweeper.value(kv.value);
            box.value.deinit();
        },
        .@"error" => {
            const box: *zvalue.Rc(zerror.ZError(JSValue)) = @fieldParentPtr("gc_link", link);
            if (box.value.errors) |errs| for (errs) |*e| sweeper.value(e.*);
            if (self.array_props.fetchRemove(@intFromPtr(box))) |kv| sweeper.value(kv.value);
            _ = self.arguments_arrays.remove(@intFromPtr(box));
            _ = self.deleted_arguments_length.remove(@intFromPtr(box));
            if (self.proto_refs.fetchRemove(@intFromPtr(box))) |kv| sweeper.value(kv.value);
            box.value.deinit();
        },
        .function => {
            const box: *zvalue.Rc(zvalue.Callable) = @fieldParentPtr("gc_link", link);
            if (box.value.prototype) |p| sweeper.value(p);
            if (box.value.statics) |s| sweeper.value(s);
            if (self.proto_refs.fetchRemove(@intFromPtr(box))) |kv| sweeper.value(kv.value);
            _ = self.deleted_fn_props.remove(@intFromPtr(box));
            _ = self.fn_realms.remove(@intFromPtr(box));
            _ = self.ctor_intrinsics.remove(@intFromPtr(box));
            _ = self.generator_fibers.remove(@intFromPtr(box));
            _ = self.raw_json_objects.remove(@intFromPtr(box));
            _ = self.immutable_array_buffers.remove(@intFromPtr(box));
        },
        .promise => {
            const box: *zvalue.Rc(zvalue.ZPromise(JSValue)) = @fieldParentPtr("gc_link", link);
            if (box.value.result) |r| sweeper.value(r);
            for (box.value.reactions.items) |reaction| {
                if (reaction.on_fulfilled) |h| sweeper.value(h);
                if (reaction.on_rejected) |h| sweeper.value(h);
                if (reaction.derived) |d| sweeper.value(d);
            }
            if (self.array_props.fetchRemove(@intFromPtr(box))) |kv| sweeper.value(kv.value);
            _ = self.arguments_arrays.remove(@intFromPtr(box));
            _ = self.deleted_arguments_length.remove(@intFromPtr(box));
            if (self.proto_refs.fetchRemove(@intFromPtr(box))) |kv| sweeper.value(kv.value);
            box.value.deinit(box.allocator);
        },
        .regex => {
            const box: *zvalue.Rc(zregex.Regex) = @fieldParentPtr("gc_link", link);
            if (self.array_props.fetchRemove(@intFromPtr(box))) |kv| sweeper.value(kv.value);
            _ = self.arguments_arrays.remove(@intFromPtr(box));
            _ = self.deleted_arguments_length.remove(@intFromPtr(box));
            if (self.proto_refs.fetchRemove(@intFromPtr(box))) |kv| sweeper.value(kv.value);
            if (!self.tearing_down) {
                if (self.regex_state.fetchRemove(@intFromPtr(box))) |kv| {
                    self.gc_allocator.free(kv.value.source);
                    self.gc_allocator.free(kv.value.flags);
                    sweeper.value(kv.value.last_index);
                    if (kv.value.props) |bag| sweeper.value(bag);
                }
            }
            box.value.deinit();
        },
        .date => {
            const box: *zvalue.Rc(zdate.ZDate) = @fieldParentPtr("gc_link", link);
            if (self.array_props.fetchRemove(@intFromPtr(box))) |kv| sweeper.value(kv.value);
            _ = self.arguments_arrays.remove(@intFromPtr(box));
            _ = self.deleted_arguments_length.remove(@intFromPtr(box));
            if (self.proto_refs.fetchRemove(@intFromPtr(box))) |kv| sweeper.value(kv.value);
        },
        .temporal => {
            const box: *zvalue.Rc(zvalue.TemporalValue) = @alignCast(@fieldParentPtr("gc_link", link));
            if (self.temporal_props.fetchRemove(@intFromPtr(box))) |kv| sweeper.value(kv.value);
            if (self.temporal_protos.fetchRemove(@intFromPtr(box))) |kv| sweeper.value(kv.value);
        },
        .proxy => {
            const box: *zvalue.Rc(zvalue.Proxy) = @fieldParentPtr("gc_link", link);
            sweeper.value(box.value.target);
            sweeper.value(box.value.handler);
        },
        .array_buffer => {
            const box: *zvalue.Rc(zvalue.ArrayBuffer) = @fieldParentPtr("gc_link", link);
            if (self.array_props.fetchRemove(@intFromPtr(box))) |kv| sweeper.value(kv.value);
            _ = self.arguments_arrays.remove(@intFromPtr(box));
            _ = self.deleted_arguments_length.remove(@intFromPtr(box));
            _ = self.immutable_array_buffers.remove(@intFromPtr(box));
            if (self.proto_refs.fetchRemove(@intFromPtr(box))) |kv| sweeper.value(kv.value);
            box.value.deinit();
        },
        .data_view => {
            const box: *zvalue.Rc(zvalue.DataViewBox) = @fieldParentPtr("gc_link", link);
            sweeper.value(box.value.owner);
            if (self.array_props.fetchRemove(@intFromPtr(box))) |kv| sweeper.value(kv.value);
            _ = self.arguments_arrays.remove(@intFromPtr(box));
            _ = self.deleted_arguments_length.remove(@intFromPtr(box));
            if (self.proto_refs.fetchRemove(@intFromPtr(box))) |kv| sweeper.value(kv.value);
        },
        .typed_array => {
            const box: *zvalue.Rc(zvalue.TypedArrayBox) = @fieldParentPtr("gc_link", link);
            sweeper.value(box.value.owner);
            if (self.array_props.fetchRemove(@intFromPtr(box))) |kv| sweeper.value(kv.value);
            _ = self.arguments_arrays.remove(@intFromPtr(box));
            _ = self.deleted_arguments_length.remove(@intFromPtr(box));
            if (self.proto_refs.fetchRemove(@intFromPtr(box))) |kv| sweeper.value(kv.value);
        },
        .environment => {
            const e: *Environment = @fieldParentPtr("gc_link", link);
            for (e.bindings.items) |binding| sweeper.value(binding.value);
            if (e.lazy_arguments) |args| {
                for (args) |arg| sweeper.value(arg);
                self.gc_allocator.free(args);
            }
            if (e.this_value) |v| sweeper.value(v);
            if (e.super_proto) |v| sweeper.value(v);
            if (e.super_ctor) |v| sweeper.value(v);
            if (e.new_target) |v| sweeper.value(v);
            if (e.home_object) |v| sweeper.value(v);
            for (e.disposables.items) |d| {
                sweeper.value(d.value);
                sweeper.value(d.method);
            }
            e.disposables.deinit(self.gc_allocator);
            e.indirect_bindings.deinit(self.gc_allocator);
            e.bindings.deinit(self.gc_allocator);
            e.tdz.deinit(self.gc_allocator);
            e.consts.deinit(self.gc_allocator);
        },
        .closure_ctx => {
            const cc: *ClosureCtx = @fieldParentPtr("gc_link", link);
            if (cc.super_proto) |v| sweeper.value(v);
            if (cc.home_object) |v| sweeper.value(v);
        },
        .fiber_state => {
            const fs: *FiberState = @fieldParentPtr("gc_link", link);
            if (fs.this_value) |v| sweeper.value(v);
            if (fs.super_proto) |v| sweeper.value(v);
            if (fs.home_object) |v| sweeper.value(v);
            for (fs.args) |a| sweeper.value(a);
            sweeper.value(fs.resume_value);
            if (fs.yielded) |v| sweeper.value(v);
            if (fs.completion) |v| sweeper.value(v);
            if (fs.completed_throw) |v| sweeper.value(v);
            if (fs.promise) |v| sweeper.value(v);
            if (fs.pending_result_promise) |v| sweeper.value(v);
            for (fs.async_queue.items) |req| {
                sweeper.value(req.promise);
                sweeper.value(req.value);
            }
            fs.async_queue.deinit(self.gc_allocator);
            self.gc_allocator.free(fs.args);
            fs.fiber.deinit(self.gc_allocator);
        },
        .class_ctx => {
            const cx: *ClassCtx = @fieldParentPtr("gc_link", link);
            if (cx.super_ctor) |v| sweeper.value(v);
            if (cx.super_proto) |v| sweeper.value(v);
            if (cx.private_methods) |v| sweeper.value(v);
            for (cx.instance_fields) |fd| {
                for (fd.initializers) |init_fn| sweeper.value(init_fn);
                if (fd.initializers.len > 0) self.gc_allocator.free(fd.initializers);
            }
            for (cx.instance_extra_initializers) |init_fn| sweeper.value(init_fn);
            if (cx.instance_extra_initializers.len > 0) self.gc_allocator.free(cx.instance_extra_initializers);
            self.gc_allocator.free(cx.instance_fields);
        },
        .promise_cap_ctx => {
            const cap: *builtins.PromiseCapCtx = @fieldParentPtr("gc_link", link);
            sweeper.value(cap.promise);
        },
        .bound_ctx => {
            const bc: *builtins.BoundCtx = @fieldParentPtr("gc_link", link);
            sweeper.value(bc.target);
            sweeper.value(bc.bound_this);
            for (bc.pre_args) |a| sweeper.value(a);
            self.gc_allocator.free(bc.pre_args);
            self.gc_allocator.free(bc.name);
        },
        .finally_ctx => {
            const c: *builtins.FinallyCtx = @fieldParentPtr("gc_link", link);
            sweeper.value(c.handler);
            sweeper.value(c.aux);
        },
        .all_ctx => {
            const c: *builtins.AllCtx = @fieldParentPtr("gc_link", link);
            for (c.results) |r| sweeper.value(r);
            sweeper.value(c.derived);
            sweeper.value(c.resolve_fn);
            sweeper.value(c.reject_fn);
            self.gc_allocator.free(c.results);
            for (c.keys) |k| self.gc_allocator.free(k);
            if (c.keys.len > 0) self.gc_allocator.free(c.keys);
        },
        .all_elem_ctx => {},
        .race_ctx => {
            const c: *builtins.RaceCtx = @fieldParentPtr("gc_link", link);
            sweeper.value(c.derived);
            sweeper.value(c.resolve_fn);
            sweeper.value(c.reject_fn);
        },
        .revoke_ctx => {
            const c: *builtins.RevokeCtx = @fieldParentPtr("gc_link", link);
            sweeper.value(c.proxy);
        },
        .upvalue_cell => {
            const c: *UpvalueCell = @fieldParentPtr("gc_link", link);
            const old = c.val;
            c.val = JSValue.UNDEFINED;
            sweeper.value(old);
        },
        .vm_gen_frame => {
            const f: *VmGeneratorFrame = @fieldParentPtr("gc_link", link);
            const old_this = f.this_value;
            const old_pending = f.pending_val;
            f.this_value = JSValue.UNDEFINED;
            f.pending_val = JSValue.UNDEFINED;
            f.env = null;
            sweeper.value(old_this);
            sweeper.value(old_pending);
            for (f.regs) |*r| {
                const rv = r.*;
                r.* = JSValue.UNDEFINED;
                sweeper.value(rv);
            }
            if (f.regs.len > 0) self.gc_allocator.free(f.regs);
            for (f.args) |*a| {
                const av = a.*;
                a.* = JSValue.UNDEFINED;
                sweeper.value(av);
            }
            if (f.args.len > 0) self.gc_allocator.free(f.args);
        },
        .async_vm_ctx => {
            const c: *AsyncVmCtx = @fieldParentPtr("gc_link", link);
            const old_gen = c.gen_obj;
            const old_p = c.promise;
            c.gen_obj = JSValue.UNDEFINED;
            c.promise = JSValue.UNDEFINED;
            sweeper.value(old_gen);
            sweeper.value(old_p);
            if (c.owns_block) {
                c.owns_block = false;
                @import("abi_rt").zvm_block_deinit(self.gcZIntAlloc(), @constCast(c.block));
            }
        },
        .async_dispose_ctx => {
            const c: *AsyncDisposeCtx = @fieldParentPtr("gc_link", link);
            const old_p = c.promise;
            const old_e = c.err_val;
            c.promise = JSValue.UNDEFINED;
            c.err_val = JSValue.UNDEFINED;
            sweeper.value(old_p);
            sweeper.value(old_e);
            for (c.items.items) |entry| {
                sweeper.value(entry.value);
                sweeper.value(entry.method);
            }
            c.items.deinit(self.gc_allocator);
        },
        .async_from_sync_ctx => {
            const c: *AsyncFromSyncCtx = @fieldParentPtr("gc_link", link);
            const old_i = c.iter;
            const old_n = c.next_fn;
            c.iter = JSValue.UNDEFINED;
            c.next_fn = JSValue.UNDEFINED;
            sweeper.value(old_i);
            sweeper.value(old_n);
        },
        .async_vm_gen_ctx => {
            const c: *AsyncVmGenCtx = @fieldParentPtr("gc_link", link);
            const old_g = c.gen_obj;
            c.gen_obj = JSValue.UNDEFINED;
            sweeper.value(old_g);
            for (c.queue.items) |req| {
                sweeper.value(req.val);
                sweeper.value(req.promise);
            }
            c.queue.deinit(self.gc_allocator);
        },
        .array_iter_ctx => {
            const c: *builtins.ArrayIterCtx = @fieldParentPtr("gc_link", link);
            sweeper.value(c.source);
            for (c.items) |v| sweeper.value(v);
            if (c.items.len > 0) self.gc_allocator.free(c.items);
        },
        .wrapped_fn_ctx => {
            const c: *interpreter_mod.WrappedFnCtx = @fieldParentPtr("gc_link", link);
            sweeper.value(c.target);
        },
    }
}

/// Pass B of garbage teardown: frees the `Rc(T)` box or runtime context struct
/// memory after all `Sweeper.value` inspections across `dead_head` have finished.
pub fn destroyGarbageMemory(self: *Interpreter, link: *zvalue.GcLink) void {
    switch (@as(GcTag, @fromBackingInt(@intCast(link.tag)))) {
        .none => {},
        .array => @as(*zvalue.Rc(zarray.ZArray(JSValue)), @fieldParentPtr("gc_link", link)).destroy(),
        .object => @as(*zvalue.Rc(zobject.ZObject(JSValue)), @fieldParentPtr("gc_link", link)).destroy(),
        .map => @as(*zvalue.Rc(zmap.ZMap(JSValue, JSValue)), @fieldParentPtr("gc_link", link)).destroy(),
        .set => @as(*zvalue.Rc(zset.ZSet(JSValue)), @fieldParentPtr("gc_link", link)).destroy(),
        .@"error" => @as(*zvalue.Rc(zerror.ZError(JSValue)), @fieldParentPtr("gc_link", link)).destroy(),
        .function => @as(*zvalue.Rc(zvalue.Callable), @fieldParentPtr("gc_link", link)).destroy(),
        .promise => @as(*zvalue.Rc(zvalue.ZPromise(JSValue)), @fieldParentPtr("gc_link", link)).destroy(),
        .regex => @as(*zvalue.Rc(zregex.Regex), @fieldParentPtr("gc_link", link)).destroy(),
        .date => @as(*zvalue.Rc(zdate.ZDate), @fieldParentPtr("gc_link", link)).destroy(),
        .temporal => @as(*zvalue.Rc(zvalue.TemporalValue), @alignCast(@fieldParentPtr("gc_link", link))).destroy(),
        .proxy => @as(*zvalue.Rc(zvalue.Proxy), @fieldParentPtr("gc_link", link)).destroy(),
        .array_buffer => @as(*zvalue.Rc(zvalue.ArrayBuffer), @fieldParentPtr("gc_link", link)).destroy(),
        .data_view => @as(*zvalue.Rc(zvalue.DataViewBox), @fieldParentPtr("gc_link", link)).destroy(),
        .typed_array => @as(*zvalue.Rc(zvalue.TypedArrayBox), @fieldParentPtr("gc_link", link)).destroy(),
        .environment => self.gc_allocator.destroy(@as(*Environment, @fieldParentPtr("gc_link", link))),
        .closure_ctx => self.gc_allocator.destroy(@as(*ClosureCtx, @fieldParentPtr("gc_link", link))),
        .fiber_state => self.gc_allocator.destroy(@as(*FiberState, @fieldParentPtr("gc_link", link))),
        .class_ctx => self.gc_allocator.destroy(@as(*ClassCtx, @fieldParentPtr("gc_link", link))),
        .promise_cap_ctx => self.gc_allocator.destroy(@as(*builtins.PromiseCapCtx, @fieldParentPtr("gc_link", link))),
        .bound_ctx => self.gc_allocator.destroy(@as(*builtins.BoundCtx, @fieldParentPtr("gc_link", link))),
        .finally_ctx => self.gc_allocator.destroy(@as(*builtins.FinallyCtx, @fieldParentPtr("gc_link", link))),
        .all_ctx => self.gc_allocator.destroy(@as(*builtins.AllCtx, @fieldParentPtr("gc_link", link))),
        .all_elem_ctx => self.gc_allocator.destroy(@as(*builtins.AllElemCtx, @fieldParentPtr("gc_link", link))),
        .race_ctx => self.gc_allocator.destroy(@as(*builtins.RaceCtx, @fieldParentPtr("gc_link", link))),
        .revoke_ctx => self.gc_allocator.destroy(@as(*builtins.RevokeCtx, @fieldParentPtr("gc_link", link))),
        .upvalue_cell => self.gc_allocator.destroy(@as(*UpvalueCell, @fieldParentPtr("gc_link", link))),
        .vm_gen_frame => self.gc_allocator.destroy(@as(*VmGeneratorFrame, @fieldParentPtr("gc_link", link))),
        .async_vm_ctx => self.gc_allocator.destroy(@as(*AsyncVmCtx, @fieldParentPtr("gc_link", link))),
        .async_dispose_ctx => self.gc_allocator.destroy(@as(*AsyncDisposeCtx, @fieldParentPtr("gc_link", link))),
        .async_from_sync_ctx => self.gc_allocator.destroy(@as(*AsyncFromSyncCtx, @fieldParentPtr("gc_link", link))),
        .async_vm_gen_ctx => self.gc_allocator.destroy(@as(*AsyncVmGenCtx, @fieldParentPtr("gc_link", link))),
        .array_iter_ctx => self.gc_allocator.destroy(@as(*builtins.ArrayIterCtx, @fieldParentPtr("gc_link", link))),
        .wrapped_fn_ctx => self.gc_allocator.destroy(@as(*interpreter_mod.WrappedFnCtx, @fieldParentPtr("gc_link", link))),
    }
}

pub fn freeGarbageLink(self: *Interpreter, link: *zvalue.GcLink, sweeper: *Sweeper) void {
    sweepGarbagePayload(self, link, sweeper);
    destroyGarbageMemory(self, link);
}

/// Intrusive stop-the-world mark-and-sweep cycle collector (0 `AutoHashMap`
/// allocations in mark and sweep). Marks reachable nodes iteratively using a
/// rolling `gc_mark_epoch` (`1..254`) and reusable `gc_worklist`, then walks
/// `gc_head` linearly to unlink unreachable nodes in O(1) into a local
/// `dead_head` list (`mark = DEAD_MARK`) and tears them down in two passes
/// (payload sweep first, box memory destruction second).
pub fn collectGarbage(self: *Interpreter) void {
    self.assertNotInNoGc();
    if (self.vm_roots_head == null) {
        const abi_rt = @import("abi_rt");
        var bcit = self.compiled_bytecode.valueIterator();
        while (bcit.next()) |maybe_cb| {
            if (maybe_cb.*) |cb| {
                abi_rt.zvm_clear_call_target_caches(cb);
            }
        }
    }

    self.gc_mark_epoch += 1;
    if (self.gc_mark_epoch == DEAD_MARK) {
        var cur_reset = self.gc_head;
        while (cur_reset) |link| : (cur_reset = link.next) {
            link.mark = 0;
        }
        self.gc_mark_epoch = 1;
    }
    const epoch = self.gc_mark_epoch;

    self.gc_worklist.clearRetainingCapacity();
    var marker = Marker{ .interp = self, .epoch = epoch };
    self.markRoots(&marker);
    marker.drain();

    var dead_head: ?*zvalue.GcLink = null;
    var cur = self.gc_head;
    while (cur) |link| {
        const next = link.next;
        if (link.mark != epoch) {
            link.unlink(&self.gc_head);
            self.gc_count -= 1;
            link.mark = DEAD_MARK;
            link.next = dead_head;
            dead_head = link;
        }
        cur = next;
    }

    var sweeper = Sweeper{};
    var pass_a = dead_head;
    while (pass_a) |link| : (pass_a = link.next) {
        sweepGarbagePayload(self, link, &sweeper);
    }
    var pass_b = dead_head;
    while (pass_b) |link| {
        const next_dead = link.next;
        link.next = null;
        destroyGarbageMemory(self, link);
        pass_b = next_dead;
    }
}

/// [[SetPrototypeOf]] with an owned reference (`proto` is an `.object`
/// or `.null`): sets ZObject's raw pointer and keeps a reference to the
/// new prototype in `proto_refs`, releasing the previous one. Used for
/// every prototype that is not an intrinsic: JS-supplied ones
/// (Object.create, Object.setPrototypeOf, __proto__), instances made by
/// `new`, and class prototype/statics chains.
///
/// The table slot is reserved BEFORE the raw pointer changes: on out of
/// memory nothing changes (the object keeps its previous prototype),
/// never a raw pointer to a prototype nothing retains. On a refused
/// change (a cycle) nothing is retained or released either.
pub fn setOwnedPrototype(self: *Interpreter, obj: JSValue, proto: JSValue) !void {
    if (obj.isObject()) {
        const p: ?*@TypeOf(obj.asObject().value) = if (proto.isObject()) @constCast(&proto.asObject().value) else null;
        if (!proto.isNull()) try self.proto_refs.ensureUnusedCapacity(self.gc_allocator, 1);
        try obj.asObject().value.setPrototype(p);
        const key = @intFromPtr(obj.asObject());
        if (!proto.isNull()) {
            const gop = self.proto_refs.getOrPutAssumeCapacity(key);
            const old: ?JSValue = if (gop.found_existing) gop.value_ptr.* else null;
            gop.value_ptr.* = proto.retain();
            if (old) |o| o.deinit();
        } else if (self.proto_refs.fetchRemove(key)) |kv| {
            kv.value.deinit();
        }
        return;
    }
    if (obj.tag() == .temporal) {
        try self.setTemporalPrototype(obj, proto);
        return;
    }
    const key = heapBoxAddress(obj) orelse return;
    try self.proto_refs.ensureUnusedCapacity(self.gc_allocator, 1);
    const gop = self.proto_refs.getOrPutAssumeCapacity(key);
    const old: ?JSValue = if (gop.found_existing) gop.value_ptr.* else null;
    gop.value_ptr.* = proto.retain();
    if (old) |o| o.deinit();
}

pub fn freeAllGcNodes(self: *Interpreter) void {
    // Detach all currently registered nodes and mark every one `DEAD_MARK`
    // up front (0 allocations!) so `Sweeper.value` skips already-condemned
    // containers and only `.deinit()`s pure `LeafRc` values.
    var dead_head: ?*zvalue.GcLink = null;
    while (self.gc_head) |link| {
        link.unlink(&self.gc_head);
        self.gc_count -= 1;
        link.mark = DEAD_MARK;
        link.next = dead_head;
        dead_head = link;
    }

    var sweeper = Sweeper{};
    // Pass A1: sweep side-tables whose values are skipped by
    // gcCleanupBoxSideTables during teardown.
    var osit2 = self.object_slots.valueIterator();
    while (osit2.next()) |slots| slots.eachValue(&sweeper, sweepValue);
    var rsiit2 = self.regexp_string_iters.valueIterator();
    while (rsiit2.next()) |st| {
        sweeper.value(st.r);
        sweeper.value(st.s);
    }
    var rsit2 = self.regex_state.valueIterator();
    while (rsit2.next()) |st| {
        sweeper.value(st.last_index);
        if (st.props) |bag| sweeper.value(bag);
    }

    // Pass A2: sweep all condemned payloads while every box header in
    // `dead_head` remains allocated with `mark == DEAD_MARK`.
    var pass_a = dead_head;
    while (pass_a) |link| : (pass_a = link.next) {
        sweepGarbagePayload(self, link, &sweeper);
    }

    // Pass A3: release pure `LeafRc` values (symbols, strings, bigints)
    // reachable directly from `Interpreter` root tables BEFORE Pass B frees
    // any container `Rc` boxes, so `sweeper.value` never inspects freed box
    // memory.
    var skit2 = self.symbol_keys.valueIterator();
    while (skit2.next()) |v| sweeper.value(v.*);
    var srit2 = self.symbol_registry.valueIterator();
    while (srit2.next()) |v| sweeper.value(v.*);
    var apit2 = self.array_props.valueIterator();
    while (apit2.next()) |v| sweeper.value(v.*);
    var tpit2 = self.temporal_props.valueIterator();
    while (tpit2.next()) |v| sweeper.value(v.*);
    var tprotit2 = self.temporal_protos.valueIterator();
    while (tprotit2.next()) |v| sweeper.value(v.*);
    var pwit2 = self.primitive_wrapper_data.valueIterator();
    while (pwit2.next()) |v| sweeper.value(v.*);
    var toit2 = self.template_objects.valueIterator();
    while (toit2.next()) |v| sweeper.value(v.*);
    var nmit2 = self.native_modules.valueIterator();
    while (nmit2.next()) |v| sweeper.value(v.*);
    var prit2 = self.proto_refs.valueIterator();
    while (prit2.next()) |v| sweeper.value(v.*);
    var incit2 = self.iter_next_cache.valueIterator();
    while (incit2.next()) |v| sweeper.value(v.*);
    for (self.pending_jobs.items) |job| {
        if (job.handler) |h| sweeper.value(h);
        sweeper.value(job.argument);
        if (job.derived) |d| sweeper.value(d);
    }
    for (self.timers.items) |timer| sweeper.value(timer.callback);
    for (self.async_waiters.items) |aw| sweeper.value(aw.promise);
    if (self.pending_exception) |v| sweeper.value(v);
    if (self.pending_tail_call) |tc| {
        sweeper.value(tc.callee);
        sweeper.value(tc.this_value);
        for (tc.args) |a| sweeper.value(a);
        self.gc_allocator.free(tc.args);
        self.pending_tail_call = null;
    }
    if (self.realms.items.len > 0) {
        for (self.realms.items) |r| r.sweep(&sweeper);
    } else {
        var mcit2 = self.method_cache.valueIterator();
        while (mcit2.next()) |v| sweeper.value(v.*);
        if (self.global_object) |v| sweeper.value(v);
        if (self.eval_fn) |v| sweeper.value(v);
        if (self.regexp_ctor) |v| sweeper.value(v);
        if (self.regexp_string_iterator_proto) |v| sweeper.value(v);
        if (self.iterator_prototype) |v| sweeper.value(v);
        if (self.iterator_ctor) |v| sweeper.value(v);
        if (self.iterator_helper_proto) |v| sweeper.value(v);
        if (self.wrap_for_valid_iterator_proto) |v| sweeper.value(v);
        if (self.throw_type_error) |v| sweeper.value(v);
        if (self.object_ctor) |v| sweeper.value(v);
        if (self.error_ctor) |v| sweeper.value(v);
        if (self.function_ctor) |v| sweeper.value(v);
        if (self.abstract_module_source_ctor) |v| sweeper.value(v);
        if (self.abstract_module_source_proto) |v| sweeper.value(v);
        inline for (@typeInfo(Protos).@"struct".field_names) |name| sweeper.value(@field(self.protos, name));
    }
    for (self.well_known_symbols) |maybe_sym| {
        if (maybe_sym) |v| sweeper.value(v);
    }
    if (self.symbol_iterator) |v| sweeper.value(v);
    if (self.symbol_async_iterator) |v| sweeper.value(v);
    if (self.symbol_to_string_tag) |v| sweeper.value(v);
    if (self.symbol_to_primitive) |v| sweeper.value(v);
    if (self.symbol_has_instance) |v| sweeper.value(v);
    if (self.symbol_dispose) |v| sweeper.value(v);
    if (self.symbol_async_dispose) |v| sweeper.value(v);

    // Pass B: destroy every condemned `Rc(T)` box and context struct memory.
    var pass_b = dead_head;
    while (pass_b) |link| {
        const next_dead = link.next;
        link.next = null;
        destroyGarbageMemory(self, link);
        pass_b = next_dead;
    }
}

// ===== Exception machinery =====

/// Raise an arbitrary JSValue as a JS exception (throw statement,
/// rethrow). See the invariant on `pending_exception`. Public so
/// builtins.zig's natives can raise catchable errors too.
pub fn throwValue(self: *Interpreter, value: JSValue) anyerror {
    self.pending_exception = value;
    return error.JsThrow;
}

/// Build an engine error (ReferenceError/TypeError/...) and raise it.
/// allocPrint's OOM propagates as OOM, never as JsThrow.
/// A feature gap (`error.NotImplemented`, raised by this interpreter or a
/// z-* library) that reaches a point where JS can observe exceptions
/// (try/catch, a promise rejection, an async/generator body, the top
/// level) becomes a catchable TypeError there instead of aborting the
/// whole run. Every other error passes through unchanged.
pub fn throwIfGap(self: *Interpreter, err: anyerror) anyerror {
    if (err != error.NotImplemented) return err;
    return self.throwError(.type_error, "This operation is not supported by this engine yet", .{});
}

pub fn throwError(self: *Interpreter, kind: zvalue.ErrorKind, comptime fmt: []const u8, args: anytype) anyerror {
    const msg = try std.fmt.allocPrint(self.gc_allocator, fmt, args);
    // ZError.init() (zerror.zig) dupes `message` into its own storage --
    // this formatted copy is only scratch space for that call.
    defer self.gc_allocator.free(msg);
    return self.throwValue(try self.gcNewError(kind, msg));
}
