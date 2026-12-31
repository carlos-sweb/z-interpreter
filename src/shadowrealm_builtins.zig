//! Stage 3 `ShadowRealm` and `WrappedFunction` exotic objects.
//!
//! Reuses `src/realm.zig`'s per-realm active-swap architecture:
//! - Each `ShadowRealm` instance stores its `*Realm` in `ObjectSlots.shadow_realm`.
//! - Each `WrappedFunction` is a non-constructable native function whose
//!   GC-tracked `WrappedFnCtx` holds `{ interp, caller_realm, target }`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;

const interpreter_mod = @import("interpreter.zig");
const Interpreter = interpreter_mod.Interpreter;
const Realm = interpreter_mod.Realm;
const WrappedFnCtx = interpreter_mod.WrappedFnCtx;
const native_helpers = @import("native_helpers.zig");
const builtin_helpers = @import("builtin_helpers.zig");
const property_desc = @import("property_desc.zig");
const object_builtins = @import("object_builtins.zig");

const interp = native_helpers.interp;
const arg = native_helpers.arg;
const method_attrs = zvalue.PropertyDescriptor{ .writable = true, .enumerable = false, .configurable = true };
const tag_attrs = zvalue.PropertyDescriptor{ .writable = false, .enumerable = false, .configurable = true };
const fn_prop_attrs = zvalue.PropertyDescriptor{ .writable = false, .enumerable = false, .configurable = true };

fn isPrimitive(v: JSValue) bool {
    return switch (v.tag()) {
        .undefined, .null, .boolean, .number, .string, .symbol, .bigint => true,
        else => false,
    };
}

fn requireShadowRealm(self: *Interpreter, this_value: JSValue) anyerror!*Realm {
    if (this_value.tag() != .object) {
        return self.throwError(.type_error, "Method called on incompatible receiver", .{});
    }
    const slots = self.object_slots.get(@intFromPtr(this_value.asObject())) orelse {
        return self.throwError(.type_error, "Method called on incompatible receiver", .{});
    };
    return switch (slots) {
        .shadow_realm => |r| r,
        else => self.throwError(.type_error, "Method called on incompatible receiver", .{}),
    };
}

fn discardPendingException(self: *Interpreter) void {
    if (self.pending_exception) |ex| {
        ex.deinit();
        self.pending_exception = null;
    }
}

/// ECMA-262 CopyNameAndLength ( F, Target, prefix="", argCount=0 )
fn copyNameAndLength(self: *Interpreter, wf: JSValue, target: JSValue) anyerror!void {
    var length_val: f64 = 0;
    const len_key = try self.gcNewString("length");
    defer len_key.deinit();

    const desc = try object_builtins.objectGetOwnPropertyDescriptor(
        self,
        self.gc_allocator,
        JSValue.UNDEFINED,
        &.{ target, len_key },
    );
    defer desc.deinit();

    if (!desc.isUndefined()) {
        const target_len = try self.getProperty(target, "length");
        defer target_len.deinit();
        if (target_len.isNumber()) {
            const n = target_len.asNumber();
            if (std.math.isPositiveInf(n)) {
                length_val = std.math.inf(f64);
            } else if (std.math.isNegativeInf(n) or std.math.isNan(n)) {
                length_val = 0;
            } else {
                const t = @trunc(n);
                length_val = if (t <= 0) 0 else t;
            }
        }
    }

    const target_name = try self.getProperty(target, "name");
    defer target_name.deinit();
    const name_js = if (target_name.isString()) target_name.retain() else try self.gcNewString("");
    errdefer name_js.deinit();

    const bag = try self.functionStatics(wf);
    try bag.asObject().value.defineProperty("length", JSValue.fromNumber(length_val), fn_prop_attrs);
    try bag.asObject().value.defineProperty("name", name_js, fn_prop_attrs);
}

/// ECMA-262 WrappedFunctionCreate ( callerRealm, Target )
pub fn wrappedFunctionCreate(self: *Interpreter, caller_realm: *Realm, target: JSValue) anyerror!JSValue {
    const prev = self.switchRealm(caller_realm);
    defer self.restoreRealm(prev);

    const wctx = try self.gc_allocator.create(WrappedFnCtx);
    wctx.* = .{
        .interp = self,
        .caller_realm = caller_realm,
        .target = target.retain(),
    };
    self.gcTrackWrappedFnCtx(wctx) catch |err| {
        wctx.target.deinit();
        self.gc_allocator.destroy(wctx);
        return err;
    };

    const wf = try self.gcNewFunction(.{
        .ctx = wctx,
        .ctx_kind = @backingInt(interpreter_mod.GcTag.wrapped_fn_ctx),
        .name = "",
        .arity = 0,
        .call = wrappedFnCall,
        .constructable = false,
    });
    errdefer wf.deinit();

    copyNameAndLength(self, wf, target) catch |err0| {
        const err = self.throwIfGap(err0);
        if (err == error.JsThrow) {
            discardPendingException(self);
            return self.throwError(.type_error, "Cannot wrap function across ShadowRealm boundary", .{});
        }
        return err;
    };

    return wf;
}

/// ECMA-262 GetWrappedValue ( callerRealm, value )
pub fn getWrappedValue(self: *Interpreter, caller_realm: *Realm, value: JSValue) anyerror!JSValue {
    if (isPrimitive(value)) return value.retain();
    if (property_desc.isCallableWithInterp(self, value)) {
        return wrappedFunctionCreate(self, caller_realm, value);
    }
    const prev = self.switchRealm(caller_realm);
    defer self.restoreRealm(prev);
    return self.throwError(.type_error, "Value cannot cross ShadowRealm boundary", .{});
}

/// ECMA-262 Wrapped Function Exotic Object [[Call]]
fn wrappedFnCall(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    _ = this_value;
    const wctx: *WrappedFnCtx = @ptrCast(@alignCast(ctx));
    const self = wctx.interp;
    const caller_realm = wctx.caller_realm;

    const prev_caller = self.switchRealm(caller_realm);
    defer self.restoreRealm(prev_caller);

    try self.checkStack();

    // Step 5: Let targetRealm be ? GetFunctionRealm(target).
    const target_realm = (self.getFunctionRealm(wctx.target) catch |err0| {
        const err = self.throwIfGap(err0);
        if (err == error.JsThrow) {
            discardPendingException(self);
            return self.throwError(.type_error, "Cannot call wrapped revoked proxy", .{});
        }
        return err;
    }) orelse caller_realm;

    // Steps 7-8: Wrap each argument into targetRealm; any failure throws callerRealm.TypeError.
    const wrapped_args = try self.gc_allocator.alloc(JSValue, args.len);
    var wrapped_count: usize = 0;
    defer {
        for (wrapped_args[0..wrapped_count]) |v| v.deinit();
        self.gc_allocator.free(wrapped_args);
    }

    for (args) |a| {
        const wrapped_arg = getWrappedValue(self, target_realm, a) catch |err0| {
            const err = self.throwIfGap(err0);
            if (err == error.JsThrow) {
                discardPendingException(self);
                return self.throwError(.type_error, "Argument cannot cross ShadowRealm boundary", .{});
            }
            return err;
        };
        wrapped_args[wrapped_count] = wrapped_arg;
        wrapped_count += 1;
    }

    // Step 10: Call(target, undefined, wrappedArgs) inside targetRealm.
    const prev_target = self.switchRealm(target_realm);
    const result = self.callValue(wctx.target, JSValue.UNDEFINED, wrapped_args, "wrapped") catch |err0| {
        self.restoreRealm(prev_target);
        const err = self.throwIfGap(err0);
        if (err == error.JsThrow) {
            discardPendingException(self);
            return self.throwError(.type_error, "Wrapped function threw an error", .{});
        }
        return err;
    };
    self.restoreRealm(prev_target);
    defer result.deinit();

    // Step 12: Return ? GetWrappedValue(callerRealm, result).
    return getWrappedValue(self, caller_realm, result);
}

/// ECMA-262 ShadowRealm ( )
fn shadowRealmConstructor(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    _ = args;
    const self = interp(ctx);
    if (self.construct_target != ctx or this_value.tag() != .object) {
        return self.throwError(.type_error, "Constructor ShadowRealm requires 'new'", .{});
    }
    const realm_rec = try self.createRealmRecord();
    try self.object_slots.put(self.gc_allocator, @intFromPtr(this_value.asObject()), .{ .shadow_realm = realm_rec });
    return this_value.retain();
}

/// ECMA-262 ShadowRealm.prototype.evaluate ( sourceText )
fn shadowRealmEvaluate(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    const self = interp(ctx);
    try self.ensureRootRealm();
    const caller_realm = self.current_realm.?;
    const target_realm = try requireShadowRealm(self, this_value);

    const source_val = arg(args, 0);
    if (!source_val.isString()) {
        return self.throwError(.type_error, "ShadowRealm.prototype.evaluate requires a string argument", .{});
    }
    const src = source_val.asString().value.slice();
    const raw_result = try self.evalShadowRealmSource(target_realm, caller_realm, src);
    defer raw_result.deinit();
    return getWrappedValue(self, caller_realm, raw_result);
}

fn rejectCallerTypeError(self: *Interpreter, p: JSValue, msg: []const u8) anyerror!JSValue {
    const err_val = try self.gcNewError(.type_error, msg);
    defer err_val.deinit();
    try self.rejectPromiseValue(p, err_val);
    return p;
}

/// ECMA-262 ShadowRealm.prototype.importValue ( specifier, exportName )
fn shadowRealmImportValue(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    const self = interp(ctx);
    try self.ensureRootRealm();
    const caller_realm = self.current_realm.?;
    const target_realm = try requireShadowRealm(self, this_value);

    // Step 3: Let specifierString be ? ToString(specifier) (synchronous, before exportName check).
    const specifier_str = try self.toDisplayStringJS(self.gc_allocator, arg(args, 0));
    defer self.gc_allocator.free(specifier_str);

    // Step 4: If exportName is not a String, throw a TypeError exception.
    const export_name_val = arg(args, 1);
    if (!export_name_val.isString()) {
        return self.throwError(.type_error, "ShadowRealm.prototype.importValue exportName must be a string", .{});
    }
    const export_name = export_name_val.asString().value.slice();

    const p = try self.gcNewPromise();
    errdefer p.deinit();

    const referrer = self.current_module_path orelse self.entry_module_path;

    const prev_target = self.switchRealm(target_realm);
    const mod_rec = self.loadModule(specifier_str, referrer) catch |err0| {
        self.restoreRealm(prev_target);
        if (err0 == error.OutOfMemory) return error.OutOfMemory;
        discardPendingException(self);
        return rejectCallerTypeError(self, p, "ShadowRealm.prototype.importValue failed to load module");
    };
    const export_opt = @import("interpreter_module.zig").getModuleExport(self, mod_rec, export_name) catch |err0| {
        self.restoreRealm(prev_target);
        if (err0 == error.OutOfMemory) return error.OutOfMemory;
        discardPendingException(self);
        return rejectCallerTypeError(self, p, "ShadowRealm.prototype.importValue failed to read export");
    };
    self.restoreRealm(prev_target);

    const export_val = export_opt orelse {
        return rejectCallerTypeError(self, p, "ShadowRealm.prototype.importValue export not found");
    };
    defer export_val.deinit();

    const wrapped = getWrappedValue(self, caller_realm, export_val) catch |err0| {
        const err = self.throwIfGap(err0);
        if (err == error.JsThrow) {
            if (self.pending_exception) |ex| {
                self.pending_exception = null;
                defer ex.deinit();
                try self.rejectPromiseValue(p, ex);
                return p;
            }
            return rejectCallerTypeError(self, p, "Export value cannot cross ShadowRealm boundary");
        }
        return err;
    };
    defer wrapped.deinit();

    try self.resolvePromise(p, wrapped);
    return p;
}

pub fn install(self: *Interpreter) !void {
    const ctor = try builtin_helpers.installBuiltin(self, .{
        .name = "ShadowRealm",
        .ctor = .{ .arity = 0, .call = shadowRealmConstructor, .constructable = true },
    });
    const proto = try self.functionPrototype(ctor);
    if (self.protos.object.tag() == .object) {
        try proto.asObject().value.setPrototype(&self.protos.object.asObject().value);
    }
    try proto.asObject().value.defineProperty("constructor", ctor.retain(), method_attrs);
    try proto.asObject().value.defineProperty("evaluate", try self.nativeMethod("shadow_realm", "evaluate", 1, shadowRealmEvaluate), method_attrs);
    try proto.asObject().value.defineProperty("importValue", try self.nativeMethod("shadow_realm", "importValue", 2, shadowRealmImportValue), method_attrs);
    if (self.symbol_to_string_tag) |tag_sym| {
        const tag_key = try self.encodeKey(tag_sym);
        defer self.gc_allocator.free(tag_key);
        try proto.asObject().value.defineProperty(tag_key, try self.gcNewString("ShadowRealm"), tag_attrs);
    }
    self.protos.shadow_realm = proto;
    try self.registerIntrinsicCtor(ctor, .shadow_realm);
}
