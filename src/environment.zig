const std = @import("std");
const Allocator = std.mem.Allocator;
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;

pub const EnvError = error{ReferenceError};
pub const AssignError = error{ ReferenceError, BeforeInitialization, ImmutableBinding };

pub threadlocal var env_struct_version: u64 = 1;

/// Result of a chain lookup: a live value, a binding that exists but is
/// still in its temporal dead zone (`x; let x = 1;`), or nothing at all.
pub const Lookup = union(enum) { value: JSValue, tdz, not_found };

/// A local binding. Environments usually contain only a handful of these,
/// so a linear scan avoids the hash-map overhead on ordinary function calls.
pub const Binding = struct {
    name: []const u8,
    value: JSValue,
};

pub const IndirectBinding = struct {
    target_env: *Environment,
    target_name: []const u8,
};

pub const DisposableHint = enum {
    sync,
    async_method,
    sync_fallback,
    dummy,
};

pub const DisposableResource = struct {
    value: JSValue,
    method: JSValue,
    hint: DisposableHint,
};

/// A lexical scope. Environments are arena-allocated for the whole
/// interpreter run and never individually freed -- see Interpreter's own
/// doc comment for why (closures need their defining environment to
/// outlive the call that created them; proper GC/refcounting of the
/// environment graph is out of scope for a first interpreter).
pub const Environment = struct {
    gc_link: zvalue.GcLink = .{},
    parent: ?*Environment,
    bindings: std.ArrayListUnmanaged(Binding) = .empty,
    /// Retained call arguments for a function whose body has no syntactic
    /// use of `arguments`. This keeps call ownership independent of the
    /// heavyweight array snapshot; the GC node releases the slice.
    lazy_arguments: ?[]JSValue = null,
    /// Names declared (let/const/class) in this scope but not yet
    /// initialized -- the temporal dead zone. Marked by the lexical
    /// hoisting pre-pass at scope entry; cleared by `define` when the
    /// declaration actually executes.
    tdz: std.StringHashMapUnmanaged(void) = .empty,
    /// Names bound as immutable in this scope (`const`, a named
    /// function/class expression's own self-reference, `import`
    /// bindings) -- same parallel-set shape as `tdz`, checked by
    /// `assign()` before overwriting. immutable-bindings.md.
    consts: std.StringHashMapUnmanaged(void) = .empty,
    /// Non-null only at a function-call boundary -- see Interpreter's
    /// this-binding handling. Falls through to JSValue.UNDEFINED at the
    /// global environment via `resolveThis`.
    this_value: ?JSValue = null,
    /// The `super` bindings, non-null only at a class method/constructor
    /// call boundary: the parent class's prototype object (for
    /// `super.m()`) and constructor function (for `super(...)`). Resolved
    /// by chain walk like `this` -- arrows nested in methods inherit.
    super_proto: ?JSValue = null,
    super_ctor: ?JSValue = null,
    new_target: ?JSValue = null,
    /// Non-null only at an object-literal method/getter/setter call
    /// boundary: the object literal itself (real spec's [[HomeObject]]).
    /// Unlike `super_proto` (a class method's parent prototype, captured
    /// ONCE at class-definition time), `super.x` here must resolve the
    /// home object's CURRENT prototype at every access -- real spec's
    /// GetSuperBase reads home.[[GetPrototypeOf]]() fresh each time, so
    /// e.g. `Object.setPrototypeOf(obj, proto)` called after `obj`'s
    /// literal finished evaluating still changes what `super.m()` finds
    /// inside its methods (confirmed against real Node; test262 exercises
    /// exactly this). `resolveSuperHome` is checked BEFORE `super_proto`
    /// at the one `super.x` resolution site, so class semantics (which
    /// never set this field) are completely unaffected.
    home_object: ?JSValue = null,
    /// The enclosing class's identity (an opaque `*ClassCtx` pointer),
    /// non-null only at a class method/constructor/field-initializer call
    /// boundary -- ECMA-262's PrivateEnvironment, collapsed to a single
    /// class identity. `this.#x` resolves the private name against it.
    /// Chain-walked like `this`/super, so arrows in methods inherit it.
    private_ctx: ?*anyopaque = null,
    escaping: bool = false,
    in_field_initializer: bool = false,
    /// False only inside a derived class constructor before `super()` completes
    /// (ECMA-262 Function Environment Record [[ThisBindingStatus]] == uninitialized).
    this_initialized: bool = true,
    /// LIFO stack of resources registered via `using` / `await using` in this
    /// lexical scope (ECMA-262 EnvironmentRecord.[[DisposeCapability]]).
    disposables: std.ArrayListUnmanaged(DisposableResource) = .empty,
    /// Live import bindings (`import { x } from './dep'`) pointing directly
    /// to the exporting module's `ModuleEnvironment` and local binding name.
    indirect_bindings: std.StringHashMapUnmanaged(IndirectBinding) = .empty,
    /// Owning `*ModuleRecord` (opaque) for `ModuleEnvironment`s so
    /// `import.meta` resolves lexically via chain walk.
    module_record: ?*anyopaque = null,

    pub fn destroy(self: *Environment, allocator: Allocator) void {
        env_struct_version +%= 1;
        for (self.bindings.items) |binding| binding.value.deinit();
        self.bindings.deinit(allocator);
        if (self.lazy_arguments) |args| {
            for (args) |arg| arg.deinit();
            allocator.free(args);
        }
        if (self.this_value) |v| v.deinit();
        if (self.super_proto) |v| v.deinit();
        if (self.super_ctor) |v| v.deinit();
        if (self.new_target) |v| v.deinit();
        if (self.home_object) |v| v.deinit();
        for (self.disposables.items) |d| {
            d.value.deinit();
            d.method.deinit();
        }
        self.disposables.deinit(allocator);
        self.indirect_bindings.deinit(allocator);
        self.tdz.deinit(allocator);
        self.consts.deinit(allocator);
        allocator.destroy(self);
    }

    pub fn child(self: *Environment, arena: Allocator) !*Environment {
        const env = try arena.create(Environment);
        env.* = .{ .parent = self };
        return env;
    }

    /// Declarations and function parameters all land here. Always defines
    /// in THIS environment (never walks up). Clears any TDZ mark on the
    /// name -- an executing declaration IS the initialization.
    pub fn bindingIndex(self: *const Environment, name: []const u8) ?usize {
        for (self.bindings.items, 0..) |binding, index| {
            if (std.mem.eql(u8, binding.name, name)) return index;
        }
        return null;
    }

    pub fn containsBinding(self: *const Environment, name: []const u8) bool {
        return self.bindingIndex(name) != null;
    }

    pub fn getLocalBinding(self: *const Environment, name: []const u8) ?JSValue {
        const index = self.bindingIndex(name) orelse return null;
        return self.bindings.items[index].value;
    }

    pub fn getLocalBindingPtr(self: *Environment, name: []const u8) ?*JSValue {
        const index = self.bindingIndex(name) orelse return null;
        return &self.bindings.items[index].value;
    }

    pub fn removeBinding(self: *Environment, name: []const u8) ?Binding {
        const index = self.bindingIndex(name) orelse return null;
        env_struct_version +%= 1;
        return self.bindings.orderedRemove(index);
    }

    pub fn define(self: *Environment, arena: Allocator, name: []const u8, value: JSValue) !void {
        env_struct_version +%= 1;
        _ = self.tdz.remove(name);
        if (self.bindingIndex(name)) |index| {
            self.bindings.items[index].value = value;
            return;
        }
        try self.bindings.append(arena, .{ .name = name, .value = value });
    }

    pub fn retainLazyArguments(self: *Environment, allocator: Allocator, args: []const JSValue) !void {
        if (args.len == 0) return;
        std.debug.assert(self.lazy_arguments == null);
        const retained = try allocator.alloc(JSValue, args.len);
        for (args, retained) |arg, *slot| slot.* = arg.retain();
        self.lazy_arguments = retained;
    }

    /// Marks a lexically-declared name as existing-but-uninitialized in
    /// this scope. Set by the hoisting pre-pass at scope entry.
    pub fn markTDZ(self: *Environment, arena: Allocator, name: []const u8) !void {
        env_struct_version +%= 1;
        try self.tdz.put(arena, name, {});
    }

    /// Marks `name` as an immutable binding in this scope -- any later
    /// `assign()` to it is a real TypeError (ECMA-262's
    /// SetMutableBinding step 5b, always-strict in this engine).
    pub fn markConst(self: *Environment, arena: Allocator, name: []const u8) !void {
        env_struct_version +%= 1;
        try self.consts.put(arena, name, {});
    }

    pub fn defineIndirect(self: *Environment, arena: Allocator, local_name: []const u8, target_env: *Environment, target_name: []const u8) !void {
        env_struct_version +%= 1;
        try self.indirect_bindings.put(arena, local_name, .{ .target_env = target_env, .target_name = target_name });
    }

    /// True when this environment itself already declares the name (as a
    /// live binding, an indirect import binding, or a TDZ mark) -- the redeclaration check.
    pub fn declaresLocally(self: *Environment, name: []const u8) bool {
        return self.containsBinding(name) or self.tdz.contains(name) or self.indirect_bindings.contains(name);
    }

    /// Walks the parent chain. Returns null if the name isn't bound
    /// anywhere. TDZ-blind -- prefer `lookup` in evaluation paths; this
    /// stays for callers that only care about presence (typeof's
    /// undeclared case, globals setup).
    pub fn get(self: *Environment, name: []const u8) ?JSValue {
        var env: ?*Environment = self;
        while (env) |e| : (env = e.parent) {
            if (e.getLocalBinding(name)) |v| return v;
            if (e.indirect_bindings.count() > 0) {
                if (e.indirect_bindings.get(name)) |ib| {
                    return switch (ib.target_env.lookupLocal(ib.target_name)) {
                        .value => |v| v,
                        else => null,
                    };
                }
            }
        }
        return null;
    }

    /// Resolves a binding strictly in `self` (following indirect import links
    /// without walking `parent` lexical scopes), preserving TDZ semantics.
    pub fn lookupLocal(self: *const Environment, name: []const u8) Lookup {
        var cur: *const Environment = self;
        var cur_name = name;
        var depth: usize = 0;
        while (depth < 64) : (depth += 1) {
            if (cur.tdz.contains(cur_name)) return .tdz;
            if (cur.getLocalBinding(cur_name)) |v| return .{ .value = v };
            if (cur.indirect_bindings.count() > 0) {
                if (cur.indirect_bindings.get(cur_name)) |ib| {
                    cur = ib.target_env;
                    cur_name = ib.target_name;
                    continue;
                }
            }
            return .not_found;
        }
        return .not_found;
    }

    /// Chain lookup with TDZ awareness. The TDZ mark is consulted BEFORE
    /// the bindings at each level, and the walk stops at the first scope
    /// that knows the name either way -- so an inner `let x` in its dead
    /// zone correctly shadows an initialized outer `x`
    /// (`let x = 1; { x; let x = 2; }` is the real ReferenceError).
    pub fn lookup(self: *Environment, name: []const u8) Lookup {
        var env: ?*Environment = self;
        while (env) |e| : (env = e.parent) {
            if (e.tdz.contains(name)) return .tdz;
            if (e.getLocalBinding(name)) |v| return .{ .value = v };
            if (e.indirect_bindings.count() > 0) {
                if (e.indirect_bindings.get(name)) |ib| {
                    return ib.target_env.lookupLocal(ib.target_name);
                }
            }
        }
        return .not_found;
    }

    /// Walks the parent chain to find the OWNING environment and
    /// overwrites the binding there (does not create a new binding in the
    /// current environment -- that's `define`'s job). No implicit global
    /// creation: an undeclared name is a hard error, and assigning to a
    /// binding still in its dead zone (`x = 1; let x;`) is its own error.
    ///
    /// Ownership: takes `value` (the caller must already own/have retained
    /// it, same contract as `define`), and releases whatever was
    /// previously in the slot -- every call site now retains before
    /// calling, so the displaced value is safe to release here.
    pub fn assign(self: *Environment, name: []const u8, value: JSValue) AssignError!void {
        var env: ?*Environment = self;
        while (env) |e| : (env = e.parent) {
            if (e.tdz.contains(name)) return AssignError.BeforeInitialization;
            if (e.indirect_bindings.count() > 0 and e.indirect_bindings.contains(name)) {
                return AssignError.ImmutableBinding;
            }
            if (e.getLocalBindingPtr(name)) |slot| {
                if (e.consts.contains(name)) return AssignError.ImmutableBinding;
                slot.deinit();
                slot.* = value;
                return;
            }
        }
        return AssignError.ReferenceError;
    }

    /// Walks up until a non-null this_value is found; falls through to
    /// JSValue.UNDEFINED at the global environment.
    pub fn resolveThis(self: *Environment) JSValue {
        var env: ?*Environment = self;
        while (env) |e| : (env = e.parent) {
            // Etapa 1 de uniform-ownership-contract.md: todo productor
            // entrega una referencia propia (antes prestaba `this_value`
            // crudo).
            if (e.this_value) |v| return v.retain();
        }
        return JSValue.UNDEFINED;
    }

    /// Walks up until a non-null super_proto is found -- null means
    /// `super` is not legal here (not inside a class method).
    pub fn resolveSuperProto(self: *Environment) ?JSValue {
        var env: ?*Environment = self;
        while (env) |e| : (env = e.parent) {
            // Etapa 1 de uniform-ownership-contract.md: mismo tratamiento
            // que resolveThis.
            if (e.super_proto) |v| return v.retain();
        }
        return null;
    }

    /// Walks up until a non-null home_object is found -- see its own
    /// doc comment. Checked BEFORE resolveSuperProto at the `super.x`
    /// resolution site (object-literal methods never set super_proto,
    /// class methods never set home_object -- the two are mutually
    /// exclusive in practice, but checking home_object first is what
    /// makes that ordering-independent).
    pub fn resolveSuperHome(self: *Environment) ?JSValue {
        var env: ?*Environment = self;
        while (env) |e| : (env = e.parent) {
            if (e.home_object) |v| return v.retain();
        }
        return null;
    }

    pub fn resolveThisEnv(self: *Environment) ?*Environment {
        var env: ?*Environment = self;
        while (env) |e| : (env = e.parent) {
            if (e.this_value != null) return e;
        }
        return null;
    }

    /// Walks up until a non-null private_ctx is found -- null means no
    /// enclosing class (a `#x` access there is an error).
    pub fn resolvePrivateCtx(self: *Environment) ?*anyopaque {
        var env: ?*Environment = self;
        while (env) |e| : (env = e.parent) {
            if (e.private_ctx) |v| return v;
        }
        return null;
    }

    /// Walks up until a non-null super_ctor is found -- null means
    /// `super(...)` is not legal here (not inside a derived constructor).
    pub fn resolveSuperCtor(self: *Environment) ?JSValue {
        var env: ?*Environment = self;
        while (env) |e| : (env = e.parent) {
            if (e.super_ctor) |v| return v.retain();
        }
        return null;
    }

    /// True if the nearest non-arrow function / initializer boundary is a
    /// class field initializer or static block (where direct eval forbids
    /// `arguments` and `super()`).
    pub fn isInFieldInitializer(self: *Environment) bool {
        var env: ?*Environment = self;
        while (env) |e| : (env = e.parent) {
            if (e.in_field_initializer) return true;
            if (e.this_value != null) return false;
        }
        return false;
    }

    /// True if direct `eval` here may contain `super()` (nearest non-arrow
    /// boundary is a derived class constructor).
    pub fn allowsSuperCall(self: *Environment) bool {
        var env: ?*Environment = self;
        while (env) |e| : (env = e.parent) {
            if (e.super_ctor != null) return true;
            if (e.this_value != null) return false;
        }
        return false;
    }

    /// True if direct `eval` here may contain `super.x` / `super[x]` (nearest
    /// non-arrow boundary is a method, constructor, field initializer, or
    /// static block).
    pub fn allowsSuperProperty(self: *Environment) bool {
        var env: ?*Environment = self;
        while (env) |e| : (env = e.parent) {
            if (e.super_proto != null or e.home_object != null) return true;
            if (e.this_value != null) return false;
        }
        return false;
    }

    /// Walks up to the nearest non-arrow function / class field / static block
    /// environment and returns its `new.target` binding (retained).
    pub fn resolveNewTarget(self: *Environment) JSValue {
        var env: ?*Environment = self;
        while (env) |e| : (env = e.parent) {
            if (e.new_target) |v| return v.retain();
        }
        return JSValue.UNDEFINED;
    }

    /// True if direct `eval` here is inside a function, method, constructor,
    /// class field initializer, or static block (where `new.target` is legal).
    pub fn allowsNewTarget(self: *Environment) bool {
        var env: ?*Environment = self;
        while (env) |e| : (env = e.parent) {
            if (e.new_target != null) return true;
        }
        return false;
    }

    pub fn resolveModuleRecord(self: *const Environment) ?*anyopaque {
        var env: ?*const Environment = self;
        while (env) |e| : (env = e.parent) {
            if (e.module_record) |mr| return mr;
        }
        return null;
    }

    /// GC prep (roadmap item 15, phase 2): enumerates every node directly
    /// reachable from this environment, for a future mark-phase to recurse
    /// through. `visitor` is duck-typed with `value(JSValue) void` (a
    /// binding/this/super value) and `environment(*Environment) void`
    /// (the parent link -- environments aren't JSValues, so they get their
    /// own visit method). `tdz` holds only names, nothing to trace.
    ///
    /// Deliberately does NOT touch `private_ctx`: it's a `*ClassCtx` in
    /// disguise (`*anyopaque` here so this file doesn't need to know about
    /// the interpreter's class machinery) -- the caller special-cases it
    /// after calling this, once it has the real type back.
    pub fn traceChildren(self: *const Environment, visitor: anytype) void {
        if (self.parent) |p| visitor.environment(p);
        for (self.bindings.items) |binding| visitor.value(binding.value);
        if (self.lazy_arguments) |args| for (args) |arg| visitor.value(arg);
        if (self.this_value) |v| visitor.value(v);
        if (self.super_proto) |v| visitor.value(v);
        if (self.super_ctor) |v| visitor.value(v);
        if (self.new_target) |v| visitor.value(v);
        if (self.home_object) |v| visitor.value(v);
        for (self.disposables.items) |d| {
            visitor.value(d.value);
            visitor.value(d.method);
        }
        if (self.indirect_bindings.count() > 0) {
            var ib_it = self.indirect_bindings.valueIterator();
            while (ib_it.next()) |ib| visitor.environment(ib.target_env);
        }
    }
};

const MockVisitor = struct {
    values: std.ArrayList(JSValue) = .empty,
    environments: std.ArrayList(*Environment) = .empty,

    fn value(self: *MockVisitor, v: JSValue) void {
        self.values.append(std.testing.allocator, v) catch unreachable;
    }
    fn environment(self: *MockVisitor, e: *Environment) void {
        self.environments.append(std.testing.allocator, e) catch unreachable;
    }
    fn deinit(self: *MockVisitor) void {
        self.values.deinit(std.testing.allocator);
        self.environments.deinit(std.testing.allocator);
    }
};

test "traceChildren visits the parent, every binding, this/super, but not tdz names or private_ctx" {
    const testing = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var parent = Environment{ .parent = null };
    var child_env = try parent.child(arena);
    try child_env.define(arena, "x", JSValue.fromNumber(1));
    try child_env.define(arena, "y", JSValue.fromNumber(2));
    try child_env.markTDZ(arena, "z"); // TDZ-only: no value to visit
    child_env.this_value = JSValue.fromNumber(3);
    child_env.super_proto = JSValue.fromNumber(4);
    child_env.super_ctor = JSValue.fromNumber(5);
    child_env.private_ctx = @ptrFromInt(0xdead); // must NOT be visited (opaque here)

    var mock: MockVisitor = .{};
    defer mock.deinit();
    child_env.traceChildren(&mock);

    try testing.expectEqual(@as(usize, 1), mock.environments.items.len);
    try testing.expectEqual(&parent, mock.environments.items[0]);
    // x, y, this_value, super_proto, super_ctor -- exactly 5 values, nothing
    // from tdz-only "z" and no trace of private_ctx's opaque pointer.
    try testing.expectEqual(@as(usize, 5), mock.values.items.len);
    var sum: f64 = 0;
    for (mock.values.items) |v| sum += v.asNumber();
    try testing.expectEqual(@as(f64, 1 + 2 + 3 + 4 + 5), sum);
}

test "traceChildren on the root environment (no parent) visits zero environments" {
    const testing = std.testing;
    var root = Environment{ .parent = null };
    var mock: MockVisitor = .{};
    defer mock.deinit();
    root.traceChildren(&mock);
    try testing.expectEqual(@as(usize, 0), mock.environments.items.len);
    try testing.expectEqual(@as(usize, 0), mock.values.items.len);
}
