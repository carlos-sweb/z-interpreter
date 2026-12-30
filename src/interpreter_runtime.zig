//! The runtime/execution-loop cluster: script entry points (`run`/
//! `evalSource`/`defineGlobal`), the Promise state machine
//! (`resolvePromise`..`rejectedPromise`), the fiber/generator/async
//! machinery (`resumeFiber`..`makeAsyncGeneratorObject` plus their
//! private free-function helpers: `fiberEntry`/`iteratorSelf`/
//! `generatorNext`/`asyncGeneratorNext`/`iterResult`/
//! `awaitOnFulfilled`/`awaitOnRejected`, used ONLY here, so they move
//! along instead of staying behind), and `setTimeout` macrotasks
//! (`addTimer`/`clearTimer`/`runEventLoop`). These four sub-clusters
//! (`entry`+`promise`+`async`+`timers`) were NOT contiguous in the
//! original file -- the RegExp/array-extra/primitive-boxing section
//! (a future "support" batch) and the just-extracted module-loading
//! section both sit between them -- so this file is assembled from
//! four separate line ranges, same "multiple disjoint pieces, one new
//! file" shape as several Phase A batches. All struct-method pieces
//! made `pub` regardless of original visibility (batch 1/2's
//! confirmed lesson); the 7 free-function helpers stay non-`pub` since
//! nothing outside this file ever references them.
//! `invokeFunctionNode` (used by `fiberEntry` here, but ALSO by the
//! not-yet-extracted class cluster) stays in `interpreter.zig`, made
//! `pub` there instead of moving.
//! z-interpreter-refactor.md, Step 5 Phase C batch 3.

const std = @import("std");
const Allocator = std.mem.Allocator;
const zparser = @import("zparser");
const zstatements = @import("zstatements");
const zfunctions = @import("zfunctions");
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;
const abi_rt = @import("abi_rt");
const fiber_mod = @import("fiber.zig");

const interpreter_mod = @import("interpreter.zig");
const Interpreter = interpreter_mod.Interpreter;
const Environment = interpreter_mod.Environment;
const Completion = interpreter_mod.Completion;
const FiberState = interpreter_mod.FiberState;
const invokeFunctionNode = interpreter_mod.invokeFunctionNode;
const prepareCallEnv = interpreter_mod.prepareCallEnv;
const evalPreparedFunctionBody = interpreter_mod.evalPreparedFunctionBody;
const native_helpers = @import("native_helpers.zig");
const interp = native_helpers.interp;
const abi_jit = @import("abi_jit");

/// TODO(Fase 4): temporary AST Tree-Walker helper (mirrors scope_analyzer.hasUseStrict).
pub fn hasUseStrict(statements: anytype) bool {
    for (statements) |stmt| {
        switch (stmt.data) {
            .expr_stmt => |expr| {
                if (expr.data == .string_literal) {
                    if (std.mem.eql(u8, expr.data.string_literal, "use strict")) return true;
                } else break;
            },
            else => break,
        }
    }
    return false;
}

/// Single authoritative global shape ID counter for multi-`.o` builds.
/// Matches `z-object/src/zobject.zig::nextGlobalShapeId` (initial value 2, bit 31 = 1).
var g_shape_id_counter = std.atomic.Value(u32).init(2);

pub export fn zobject_next_shape_id() callconv(.c) u32 {
    const id = g_shape_id_counter.fetchAdd(1, .monotonic);
    return 0x8000_0000 | (id & 0x7FFF_FFFF);
}

fn zrtErrCode(err: anyerror) abi_rt.ErrCode {
    return switch (err) {
        error.JsThrow, error.UncaughtException => .js_throw,
        error.OutOfMemory => .out_of_memory,
        error.StackOverflow => .stack_overflow,
        else => .unsupported,
    };
}

/// Populates builtin function pointers for `bytecode.o` without coupling it to `*_builtins.zig`.
/// Preserves exact pointer identity (no `&` on `pub const` `NativeFn`, `&` on `pub fn`).
pub export fn zrt_fill_builtin_ptrs(out: *abi_rt.ZrtBuiltinPtrs) callconv(.c) void {
    const math_builtins = @import("math_builtins.zig");
    const string_builtins = @import("string_builtins.zig");
    const globals_builtins = @import("globals_builtins.zig");
    out.* = .{
        .math_sqrt = @ptrCast(math_builtins.mathSqrt),
        .math_abs = @ptrCast(math_builtins.mathAbs),
        .math_floor = @ptrCast(math_builtins.mathFloor),
        .math_ceil = @ptrCast(math_builtins.mathCeil),
        .math_trunc = @ptrCast(math_builtins.mathTrunc),
        .math_imul = @ptrCast(math_builtins.mathImul),
        .math_min = @ptrCast(&math_builtins.mathMin),
        .math_max = @ptrCast(&math_builtins.mathMax),
        .str_char_code_at = @ptrCast(&string_builtins.stringCharCodeAt),
        .str_code_point_at = @ptrCast(&string_builtins.stringCodePointAt),
        .str_from_char_code = @ptrCast(&string_builtins.stringFromCharCode),
        .global_decode_uri = @ptrCast(&globals_builtins.globalDecodeURI),
        .global_decode_uri_component = @ptrCast(&globals_builtins.globalDecodeURIComponent),
        .global_encode_uri = @ptrCast(&globals_builtins.globalEncodeURI),
        .global_encode_uri_component = @ptrCast(&globals_builtins.globalEncodeURIComponent),
    };
}

pub export fn zrt_math_pow(a: f64, b: f64) callconv(.c) f64 {
    return @import("zmath").pow(a, b);
}

pub export fn zrt_eval_binary_op(
    rt: *abi_rt.RtHandle,
    op: abi_rt.ZrtBinOp,
    lhs_bits: abi_rt.JsBits,
    rhs_bits: abi_rt.JsBits,
) callconv(.c) abi_rt.CallResult {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const bop: zparser.BinaryOp = switch (op) {
        .add => .add,
        .sub => .sub,
        .mul => .mul,
        .div => .div,
        .mod => .mod,
        .pow => .pow,
        .lt => .lt,
        .gt => .gt,
        .le => .le,
        .ge => .ge,
        .eq => .eqeqeq,
        .ne => .noteqeq,
        .bit_and => .bitand,
        .bit_or => .bitor,
        .bit_xor => .bitxor,
        .shl => .shl,
        .shr => .shr,
        .ushr => .ushr,
    };
    const res = it.applyBinaryOp(bop, .{ .bits = lhs_bits }, .{ .bits = rhs_bits }) catch |err| {
        return .{ .err_code = @backingInt(zrtErrCode(err)) };
    };
    return .{ .val = res.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

pub export fn zrt_to_display_string(
    rt: *abi_rt.RtHandle,
    val_bits: abi_rt.JsBits,
) callconv(.c) abi_rt.CallResult {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const s = it.toDisplayStringJS(it.gc_allocator, .{ .bits = val_bits }) catch |err| {
        return .{ .err_code = @backingInt(zrtErrCode(err)) };
    };
    defer it.gc_allocator.free(s);
    const sv = it.gcNewString(s) catch |err| {
        return .{ .err_code = @backingInt(zrtErrCode(err)) };
    };
    return .{ .val = sv.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

pub export fn zrt_env_struct_version_ptr_global() callconv(.c) *u64 {
    return &@import("environment.zig").env_struct_version;
}

pub export fn zrt_env_resolve_binding(
    env_h: *abi_rt.EnvHandle,
    name_ptr: [*]const u8,
    name_len: usize,
    out: *abi_rt.ZrtGlobalSlot,
) callconv(.c) u8 {
    const environment_mod = @import("environment.zig");
    const env: *Environment = @ptrCast(@alignCast(env_h));
    const name = name_ptr[0..name_len];
    var cur: ?*Environment = env;
    while (cur) |e| : (cur = e.parent) {
        if (e.tdz.contains(name)) return 1;
        if (e.indirect_bindings.count() > 0 and e.indirect_bindings.contains(name)) return 1;
        if (e.bindingIndex(name)) |idx| {
            out.* = .{
                .value_ptr = @ptrCast(&e.bindings.items[idx].value.bits),
                .struct_version = environment_mod.env_struct_version,
                .is_mutable = @intFromBool(!e.consts.contains(name)),
            };
            return 0;
        }
    }
    return 1;
}

pub export fn zrt_env_lookup(
    env_h: *abi_rt.EnvHandle,
    name_ptr: [*]const u8,
    name_len: usize,
    out: *abi_rt.ZrtEnvLookupResult,
) callconv(.c) void {
    const env: *Environment = @ptrCast(@alignCast(env_h));
    const name = name_ptr[0..name_len];
    var cur: ?*Environment = env;
    while (cur) |e| : (cur = e.parent) {
        if (e.tdz.contains(name)) {
            out.* = .{ .kind = @backingInt(abi_rt.ZrtEnvLookupKind.tdz) };
            return;
        }
        if (e.indirect_bindings.count() > 0) {
            if (e.indirect_bindings.get(name)) |ib| {
                switch (ib.target_env.lookupLocal(ib.target_name)) {
                    .tdz => {
                        out.* = .{ .kind = @backingInt(abi_rt.ZrtEnvLookupKind.tdz) };
                        return;
                    },
                    .value => |v| {
                        out.* = .{
                            .val = v.bits,
                            .kind = @backingInt(abi_rt.ZrtEnvLookupKind.found),
                            .is_indirect = 1,
                        };
                        return;
                    },
                    .not_found => {},
                }
            }
        }
        if (e.bindingIndex(name)) |idx| {
            out.* = .{
                .val = e.bindings.items[idx].value.bits,
                .kind = @backingInt(abi_rt.ZrtEnvLookupKind.found),
                .is_indirect = 0,
            };
            return;
        }
    }
    out.* = .{ .kind = @backingInt(abi_rt.ZrtEnvLookupKind.not_found) };
}

pub export fn zrt_env_store(
    rt_opt: ?*abi_rt.RtHandle,
    env_h: *abi_rt.EnvHandle,
    name_ptr: [*]const u8,
    name_len: usize,
    val_bits: abi_rt.JsBits,
    init_mode: u8,
    out_slot: *abi_rt.ZrtGlobalSlot,
) callconv(.c) u32 {
    const environment_mod = @import("environment.zig");
    const env: *Environment = @ptrCast(@alignCast(env_h));
    const it_opt: ?*Interpreter = if (rt_opt) |r| @ptrCast(@alignCast(r)) else null;
    const alloc: Allocator = if (it_opt) |it| it.gc_allocator else return @backingInt(abi_rt.ErrCode.unsupported);
    const name = name_ptr[0..name_len];
    const val: JSValue = .{ .bits = val_bits };
    if (init_mode == 3) {
        // Grab the stable key BEFORE `define` removes it from `tdz` (`name` may
        // live inside a temporary bytecode CodeBlock freed right after `zvm_call`).
        const key = if (env.tdz.getKey(name)) |k| k else if (it_opt) |it| (it.arena_state.allocator().dupe(u8, name) catch |err| return @backingInt(zrtErrCode(err))) else name;
        env.define(alloc, key, val.retain()) catch |err| return @backingInt(zrtErrCode(err));
        const idx = env.bindingIndex(key).?;
        environment_mod.env_struct_version +%= 1;
        out_slot.* = .{
            .value_ptr = @ptrCast(&env.bindings.items[idx].value.bits),
            .struct_version = environment_mod.env_struct_version,
            .is_mutable = @intFromBool(!env.consts.contains(key)),
        };
        return @backingInt(abi_rt.ErrCode.ok);
    }
    var cur: ?*Environment = env;
    while (cur) |e| : (cur = e.parent) {
        if (e.tdz.contains(name)) {
            if (init_mode != 0 and e.bindingIndex(name) == null) {
                const key = e.tdz.getKey(name) orelse name;
                e.define(alloc, key, val.retain()) catch |err| return @backingInt(zrtErrCode(err));
                if (init_mode == 2) e.markConst(alloc, key) catch |err| return @backingInt(zrtErrCode(err));
                const idx = e.bindingIndex(key).?;
                environment_mod.env_struct_version +%= 1;
                out_slot.* = .{
                    .value_ptr = @ptrCast(&e.bindings.items[idx].value.bits),
                    .struct_version = environment_mod.env_struct_version,
                    .is_mutable = @intFromBool(!e.consts.contains(key)),
                };
                return @backingInt(abi_rt.ErrCode.ok);
            }
            if (it_opt) |it| {
                const err = it.throwError(.reference_error, "Cannot access '{s}' before initialization", .{name});
                return @backingInt(zrtErrCode(err));
            }
            return @backingInt(abi_rt.ErrCode.unsupported);
        }
        if (e.indirect_bindings.count() > 0 and e.indirect_bindings.contains(name)) {
            if (it_opt) |it| {
                const err = it.throwError(.type_error, "Assignment to constant variable.", .{});
                return @backingInt(zrtErrCode(err));
            }
            return @backingInt(abi_rt.ErrCode.unsupported);
        }
        if (e.bindingIndex(name)) |idx| {
            if (e.consts.contains(name)) {
                if (it_opt) |it| {
                    const err = it.throwError(.type_error, "Assignment to constant variable.", .{});
                    return @backingInt(zrtErrCode(err));
                }
                return @backingInt(abi_rt.ErrCode.unsupported);
            }
            const slot = &e.bindings.items[idx].value;
            const old = slot.*;
            slot.* = val.retain();
            old.deinit();
            out_slot.* = .{
                .value_ptr = @ptrCast(&slot.bits),
                .struct_version = environment_mod.env_struct_version,
                .is_mutable = 1,
            };
            return @backingInt(abi_rt.ErrCode.ok);
        }
    }
    if (it_opt) |it| {
        if (init_mode == 0) {
            if (!it.strict_mode) {
                const stable_key = it.arena_state.allocator().dupe(u8, name) catch |err| return @backingInt(zrtErrCode(err));
                it.global_env.define(alloc, stable_key, val.retain()) catch |err| return @backingInt(zrtErrCode(err));
                return @backingInt(abi_rt.ErrCode.ok);
            }
            if (it.global_object) |go| {
                if (go.isObject()) {
                    var gcur: ?*const @TypeOf(go.asObject().value) = &go.asObject().value;
                    while (gcur) |gobj| : (gcur = gobj.getPrototype()) {
                        if (gobj.getOwnRecord(name) != null) {
                            const stable_key = it.arena_state.allocator().dupe(u8, name) catch |err| return @backingInt(zrtErrCode(err));
                            it.setPropertyOnValue(go, stable_key, val) catch |err| return @backingInt(zrtErrCode(err));
                            return @backingInt(abi_rt.ErrCode.ok);
                        }
                    }
                }
            }
        }
        const err = it.throwError(.reference_error, "{s} is not defined", .{name});
        return @backingInt(zrtErrCode(err));
    }
    return @backingInt(abi_rt.ErrCode.unsupported);
}

pub const TDZ_THIS_BITS: abi_rt.JsBits = 0xFFF9_0000_0000_00FF;

pub export fn zrt_alloc_captured_env(
    rt: *abi_rt.RtHandle,
    parent_h: *abi_rt.EnvHandle,
    has_this: u8,
    this_val_bits: abi_rt.JsBits,
    names_ptr: ?[*]const abi_rt.SliceView,
    is_lex_ptr: ?[*]const u8,
    is_lex_len: usize,
    count: usize,
    out_env: *?*abi_rt.EnvHandle,
) callconv(.c) u32 {
    const itp: *Interpreter = @ptrCast(@alignCast(rt));
    const parent: *Environment = @ptrCast(@alignCast(parent_h));
    const child_env = itp.gcChildEnv(parent) catch |err| return @backingInt(zrtErrCode(err));
    const is_script_env = has_this == 1 and itp.pending_script_env and itp.construct_new_target == null;
    if (has_this != 0) {
        if (has_this == 1) itp.pending_script_env = false;
        if (this_val_bits == TDZ_THIS_BITS) {
            child_env.this_value = if (parent.this_value) |ptv| ptv.retain() else JSValue.UNDEFINED;
            child_env.this_initialized = false;
            if (parent.super_ctor) |sc| child_env.super_ctor = sc.retain();
        } else {
            const tv: JSValue = .{ .bits = this_val_bits };
            child_env.this_value = tv.retain();
        }
        if (!is_script_env) {
            child_env.new_target = (itp.construct_new_target orelse JSValue.UNDEFINED).retain();
            if (parent.home_object) |ho| child_env.home_object = ho.retain();
            if (parent.super_proto) |sp| child_env.super_proto = sp.retain();
        }
    }
    if (count > 0 and names_ptr != null) {
        const names = names_ptr.?[0..count];
        for (names, 0..) |sv, i| {
            const name = if (sv.ptr) |p| p[0..sv.len] else "";
            const is_lex = if (i < is_lex_len and is_lex_ptr != null) is_lex_ptr.?[i] != 0 else false;
            if (is_lex) {
                if (!child_env.containsBinding(name)) {
                    child_env.markTDZ(itp.gc_allocator, name) catch |err| return @backingInt(zrtErrCode(err));
                }
            } else if (!child_env.containsBinding(name)) {
                child_env.define(itp.gc_allocator, name, JSValue.UNDEFINED) catch |err| return @backingInt(zrtErrCode(err));
            }
        }
    }
    out_env.* = @ptrCast(child_env);
    return @backingInt(abi_rt.ErrCode.ok);
}

pub export fn zrt_inspect_closure(
    callee_bits: abi_rt.JsBits,
    out: *abi_rt.ZrtClosureInfo,
) callconv(.c) u8 {
    const interpreter_class = @import("interpreter_class.zig");
    const callee: JSValue = .{ .bits = callee_bits };
    if (!callee.isFunction()) return 0;
    if (callee.asFunction().value.call != interpreter_class.closureCall) return 0;
    const cc: *interpreter_mod.ClosureCtx = @ptrCast(@alignCast(callee.asFunction().value.ctx));
    if (cc.function_node.is_generator or cc.function_node.is_async) return 0;
    if (cc.private_ctx != null or cc.super_proto != null or cc.home_object != null or cc.closure_env.resolvePrivateCtx() != null) return 0;
    if (!cc.interp.compile_options.use_bytecode_vm) return 0;
    if (cc.interp.realms.items.len > 1) return 0;
    // Sloppy closures (e.g. `Function("return this;")`) called from strict/module
    // code must route through `closureCall` for ECMA-262 `this` coercion to `global_object`.
    if (!cc.is_strict and cc.interp.strict_mode) return 0;
    const cb = interpreter_class.getOrCompileBytecodeWithStrict(cc.interp, cc.function_node, cc.is_strict) orelse return 0;
    abi_rt.zvm_block_set_jit_interp(cb, @ptrCast(cc.interp));
    out.* = .{
        .block_ptr = @ptrCast(cb),
        .closure_env = @ptrCast(cc.closure_env),
        .rt = @ptrCast(cc.interp),
    };
    return 1;
}

pub export fn zrt_make_closure(
    rt: *abi_rt.RtHandle,
    env_h: *abi_rt.EnvHandle,
    fn_node: *anyopaque,
) callconv(.c) abi_rt.CallResult {
    const interpreter_class = @import("interpreter_class.zig");
    const vm_interp: *Interpreter = @ptrCast(@alignCast(rt));
    const env: *Environment = @ptrCast(@alignCast(env_h));
    const closure = interpreter_class.makeClosure(vm_interp, env, @ptrCast(@alignCast(fn_node))) catch |err| {
        return .{ .err_code = @backingInt(zrtErrCode(err)) };
    };
    return .{ .val = closure.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

pub export fn zrt_set_fn_name(
    rt: *abi_rt.RtHandle,
    val_bits: abi_rt.JsBits,
    name_ptr: [*]const u8,
    name_len: usize,
) callconv(.c) void {
    const interpreter_class = @import("interpreter_class.zig");
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const v: JSValue = .{ .bits = val_bits };
    if (!v.isFunction() or v.asFunction().value.name.len != 0) return;
    if (v.asFunction().value.statics) |bag| {
        if (bag.asObject().value.hasOwnProperty("name")) return;
    }
    interpreter_class.setFunctionName(it, v, name_ptr[0..name_len], null) catch {};
}

pub export fn zrt_get_strict_mode(rt: *const abi_rt.RtHandle) callconv(.c) u8 {
    const it: *const Interpreter = @ptrCast(@alignCast(rt));
    return @intFromBool(it.strict_mode);
}

pub export fn zrt_set_strict_mode(rt: *abi_rt.RtHandle, strict: u8) callconv(.c) void {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    it.strict_mode = strict != 0;
}

pub export fn zrt_is_any_global_object(rt: *const abi_rt.RtHandle, obj_bits: abi_rt.JsBits) callconv(.c) u8 {
    const it: *const Interpreter = @ptrCast(@alignCast(rt));
    return @intFromBool(@constCast(it).isAnyGlobalObject(.{ .bits = obj_bits }));
}

pub export fn zrt_is_function_prototype(rt: *const abi_rt.RtHandle, val_bits: abi_rt.JsBits) callconv(.c) u8 {
    const it: *const Interpreter = @ptrCast(@alignCast(rt));
    return @intFromBool(@constCast(it).isFunctionPrototype(.{ .bits = val_bits }));
}

pub export fn zrt_has_array_props(rt: *const abi_rt.RtHandle, box_addr: usize) callconv(.c) u8 {
    const it: *const Interpreter = @ptrCast(@alignCast(rt));
    return @intFromBool(it.array_props.get(box_addr) != null);
}

pub export fn zrt_has_proto_refs(rt: *const abi_rt.RtHandle, box_addr: usize) callconv(.c) u8 {
    const it: *const Interpreter = @ptrCast(@alignCast(rt));
    return @intFromBool(it.proto_refs.get(box_addr) != null);
}

pub export fn zrt_has_host_box_destroy(rt: *const abi_rt.RtHandle) callconv(.c) u8 {
    const it: *const Interpreter = @ptrCast(@alignCast(rt));
    return @intFromBool(it.host_box_destroy_fn != null);
}

pub export fn zrt_string_proto_obj(rt: *const abi_rt.RtHandle) callconv(.c) abi_rt.JsBits {
    const it: *const Interpreter = @ptrCast(@alignCast(rt));
    return it.protos.string.bits;
}

pub export fn zrt_array_proto_obj(rt: *const abi_rt.RtHandle) callconv(.c) abi_rt.JsBits {
    const it: *const Interpreter = @ptrCast(@alignCast(rt));
    return it.protos.array.bits;
}

pub export fn zrt_object_proto_obj(rt: *const abi_rt.RtHandle) callconv(.c) abi_rt.JsBits {
    const it: *const Interpreter = @ptrCast(@alignCast(rt));
    return it.protos.object.bits;
}

pub export fn zrt_ordinary_object(rt: *abi_rt.RtHandle) callconv(.c) abi_rt.CallResult {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const obj = it.ordinaryObject() catch |err| return .{ .err_code = @backingInt(zrtErrCode(err)) };
    return .{ .val = obj.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

pub export fn zrt_gc_new_array(rt: *abi_rt.RtHandle) callconv(.c) abi_rt.CallResult {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const arr = it.gcNewArray() catch |err| return .{ .err_code = @backingInt(zrtErrCode(err)) };
    return .{ .val = arr.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

pub export fn zrt_intern_prop_key(
    rt: *abi_rt.RtHandle,
    key_ptr: [*]const u8,
    key_len: usize,
    out_view: *abi_rt.SliceView,
) callconv(.c) u32 {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const interned = it.internPropKey(key_ptr[0..key_len]) catch |err| return @backingInt(zrtErrCode(err));
    out_view.* = .{ .ptr = interned.ptr, .len = interned.len };
    return @backingInt(abi_rt.ErrCode.ok);
}

pub export fn zrt_global_object_get_own(
    rt: *abi_rt.RtHandle,
    name_ptr: [*]const u8,
    name_len: usize,
    out: *abi_rt.JsBits,
) callconv(.c) u8 {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const name = name_ptr[0..name_len];
    if (it.global_object) |go| {
        if (go.isObject()) {
            var cur: ?*const @TypeOf(go.asObject().value) = &go.asObject().value;
            while (cur) |obj| : (cur = obj.getPrototype()) {
                if (obj.getOwnRecord(name)) |rec| {
                    if (rec.isAccessor()) {
                        const getter = rec.getter orelse {
                            out.* = JSValue.UNDEFINED.bits;
                            return 1;
                        };
                        const res = it.invokeFunction(getter, go, &.{}) catch return 0;
                        out.* = res.bits;
                        return 1;
                    }
                    out.* = rec.value.bits;
                    return 1;
                }
            }
        }
    }
    return 0;
}

pub export fn zrt_gc_track(rt: *abi_rt.RtHandle, val_bits: abi_rt.JsBits) callconv(.c) u32 {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    it.gcTrack(.{ .bits = val_bits }) catch |err| return @backingInt(zrtErrCode(err));
    return @backingInt(abi_rt.ErrCode.ok);
}

pub export fn zrt_gc_new_bigint_negate(rt: *abi_rt.RtHandle, val_bits: abi_rt.JsBits) callconv(.c) abi_rt.CallResult {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const n: JSValue = .{ .bits = val_bits };
    const neg = n.asBigInt().value.negate() catch |err| return .{ .err_code = @backingInt(zrtErrCode(err)) };
    const res = it.gcNewBigIntValue(neg) catch |err| return .{ .err_code = @backingInt(zrtErrCode(err)) };
    return .{ .val = res.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

pub export fn zrt_to_numeric(rt: *abi_rt.RtHandle, val_bits: abi_rt.JsBits) callconv(.c) abi_rt.CallResult {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const res = it.toNumericJS(.{ .bits = val_bits }) catch |err| return .{ .err_code = @backingInt(zrtErrCode(err)) };
    return .{ .val = res.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

pub export fn zrt_to_int32(rt: *abi_rt.RtHandle, val_bits: abi_rt.JsBits, out: *i32) callconv(.c) u32 {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    out.* = it.toInt32JS(.{ .bits = val_bits }) catch |err| return @backingInt(zrtErrCode(err));
    return @backingInt(abi_rt.ErrCode.ok);
}

pub export fn zrt_to_primitive_string(rt: *abi_rt.RtHandle, val_bits: abi_rt.JsBits) callconv(.c) abi_rt.CallResult {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const res = it.toPrimitive(.{ .bits = val_bits }, .string) catch |err| return .{ .err_code = @backingInt(zrtErrCode(err)) };
    return .{ .val = res.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

pub export fn zrt_loose_eq(rt: *abi_rt.RtHandle, lhs_bits: abi_rt.JsBits, rhs_bits: abi_rt.JsBits, is_ne: u8) callconv(.c) abi_rt.CallResult {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const bop: zparser.BinaryOp = if (is_ne != 0) .ne else .eq;
    const res = it.applyBinaryOp(bop, .{ .bits = lhs_bits }, .{ .bits = rhs_bits }) catch |err| {
        return .{ .err_code = @backingInt(zrtErrCode(err)) };
    };
    return .{ .val = res.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

pub export fn zrt_get_prop_key(
    rt: *abi_rt.RtHandle,
    obj_bits: abi_rt.JsBits,
    key_ptr: [*]const u8,
    key_len: usize,
) callconv(.c) abi_rt.CallResult {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const res = it.getProperty(.{ .bits = obj_bits }, key_ptr[0..key_len]) catch |err| {
        return .{ .err_code = @backingInt(zrtErrCode(err)) };
    };
    return .{ .val = res.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

pub export fn zrt_get_elem_slow(
    rt: *abi_rt.RtHandle,
    obj_bits: abi_rt.JsBits,
    key_bits: abi_rt.JsBits,
) callconv(.c) abi_rt.CallResult {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const key = it.encodeKey(.{ .bits = key_bits }) catch |err| return .{ .err_code = @backingInt(zrtErrCode(err)) };
    defer it.gc_allocator.free(key);
    const res = it.getProperty(.{ .bits = obj_bits }, key) catch |err| {
        return .{ .err_code = @backingInt(zrtErrCode(err)) };
    };
    return .{ .val = res.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

pub export fn zrt_set_prop_key(
    rt: *abi_rt.RtHandle,
    obj_bits: abi_rt.JsBits,
    key_ptr: [*]const u8,
    key_len: usize,
    val_bits: abi_rt.JsBits,
) callconv(.c) u32 {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    it.setPropertyOnValue(.{ .bits = obj_bits }, key_ptr[0..key_len], .{ .bits = val_bits }) catch |err| {
        return @backingInt(zrtErrCode(err));
    };
    return @backingInt(abi_rt.ErrCode.ok);
}

pub export fn zrt_set_elem_slow(
    rt: *abi_rt.RtHandle,
    obj_bits: abi_rt.JsBits,
    key_bits: abi_rt.JsBits,
    val_bits: abi_rt.JsBits,
) callconv(.c) u32 {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const key = it.encodeKey(.{ .bits = key_bits }) catch |err| return @backingInt(zrtErrCode(err));
    defer it.gc_allocator.free(key);
    it.setPropertyOnValue(.{ .bits = obj_bits }, key, .{ .bits = val_bits }) catch |err| {
        return @backingInt(zrtErrCode(err));
    };
    return @backingInt(abi_rt.ErrCode.ok);
}

pub export fn zrt_call_value(
    rt: *abi_rt.RtHandle,
    callee_bits: abi_rt.JsBits,
    this_val_bits: abi_rt.JsBits,
    args_ptr: ?[*]const abi_rt.JsBits,
    argc: usize,
    ctx_kind: u8,
) callconv(.c) abi_rt.CallResult {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const args: []const JSValue = if (argc > 0 and args_ptr != null)
        @as([*]const JSValue, @ptrCast(args_ptr.?))[0..argc]
    else
        &.{};
    const res = (if (ctx_kind == 1)
        it.callValue(.{ .bits = callee_bits }, .{ .bits = this_val_bits }, args, "proxy")
    else
        it.invokeFunctionAlloc(.{ .bits = callee_bits }, it.gc_allocator, .{ .bits = this_val_bits }, args)) catch |err| {
        return .{ .err_code = @backingInt(zrtErrCode(err)) };
    };
    return .{ .val = res.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

pub export fn zrt_construct_value(
    rt: *abi_rt.RtHandle,
    callee_bits: abi_rt.JsBits,
    args_ptr: ?[*]const abi_rt.JsBits,
    argc: usize,
) callconv(.c) abi_rt.CallResult {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const args: []const JSValue = if (argc > 0 and args_ptr != null)
        @as([*]const JSValue, @ptrCast(args_ptr.?))[0..argc]
    else
        &.{};
    const res = it.constructValue(.{ .bits = callee_bits }, args, "expression") catch |err| {
        return .{ .err_code = @backingInt(zrtErrCode(err)) };
    };
    return .{ .val = res.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

pub export fn zrt_throw_err(
    rt: *abi_rt.RtHandle,
    err_kind: u8,
    msg_ptr: [*]const u8,
    msg_len: usize,
) callconv(.c) u32 {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const msg = msg_ptr[0..msg_len];
    const kind: zvalue.ErrorKind = switch (err_kind) {
        1 => .reference_error,
        2 => .range_error,
        3 => .syntax_error,
        else => .type_error,
    };
    const err = it.throwError(kind, "{s}", .{msg});
    return @backingInt(zrtErrCode(err));
}

pub export fn zrt_set_pending_exception(rt: *abi_rt.RtHandle, thrown_bits: abi_rt.JsBits) callconv(.c) void {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    if (it.pending_exception) |old| old.deinit();
    it.pending_exception = .{ .bits = thrown_bits };
}

pub export fn zrt_take_pending_exception(rt: *abi_rt.RtHandle, out: *abi_rt.JsBits) callconv(.c) u8 {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    if (it.pending_exception) |thrown| {
        it.pending_exception = null;
        out.* = thrown.bits;
        return 1;
    }
    return 0;
}

pub export fn zrt_throw_if_gap(rt: *abi_rt.RtHandle, is_not_implemented: u8) callconv(.c) u32 {
    if (is_not_implemented == 0) return @backingInt(abi_rt.ErrCode.unsupported);
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const err = it.throwIfGap(error.NotImplemented);
    return @backingInt(zrtErrCode(err));
}

pub export fn zrt_new_bigint(rt: *abi_rt.RtHandle, raw_ptr: [*]const u8, raw_len: usize) callconv(.c) abi_rt.CallResult {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const val = it.gcNewBigInt(raw_ptr[0..raw_len]) catch |err| {
        return .{ .val = JSValue.UNDEFINED.bits, .err_code = @backingInt(zrtErrCode(err)) };
    };
    return .{ .val = val.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

pub export fn zrt_new_regex(rt: *abi_rt.RtHandle, pat_ptr: [*]const u8, pat_len: usize, flags_ptr: [*]const u8, flags_len: usize) callconv(.c) abi_rt.CallResult {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const val = it.makeRegex(pat_ptr[0..pat_len], flags_ptr[0..flags_len]) catch |err| {
        return .{ .val = JSValue.UNDEFINED.bits, .err_code = @backingInt(zrtErrCode(err)) };
    };
    return .{ .val = val.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

pub export fn zrt_delete_prop(rt: *abi_rt.RtHandle, obj_bits: abi_rt.JsBits, key_ptr: [*]const u8, key_len: usize) callconv(.c) u32 {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const obj: JSValue = .{ .bits = obj_bits };
    if (obj.isNull() or obj.isUndefined()) {
        const err = it.throwError(.type_error, "Cannot convert undefined or null to object", .{});
        return @backingInt(zrtErrCode(err));
    }
    const key = key_ptr[0..key_len];
    const ok = it.deletePropertyOnValue(obj, key) catch |err| return @backingInt(zrtErrCode(err));
    if (!ok) {
        const err = it.throwError(.type_error, "Cannot delete property '{s}'", .{key});
        return @backingInt(zrtErrCode(err));
    }
    return @backingInt(abi_rt.ErrCode.ok);
}

pub export fn zrt_delete_elem(rt: *abi_rt.RtHandle, obj_bits: abi_rt.JsBits, key_bits: abi_rt.JsBits) callconv(.c) u32 {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const obj: JSValue = .{ .bits = obj_bits };
    if (obj.isNull() or obj.isUndefined()) {
        const err = it.throwError(.type_error, "Cannot convert undefined or null to object", .{});
        return @backingInt(zrtErrCode(err));
    }
    const key_val: JSValue = .{ .bits = key_bits };
    const pk = it.encodeKey(key_val) catch |err| return @backingInt(zrtErrCode(err));
    defer it.gc_allocator.free(pk);
    const ok = it.deletePropertyOnValue(obj, pk) catch |err| return @backingInt(zrtErrCode(err));
    if (!ok) {
        const err = it.throwError(.type_error, "Cannot delete property '{s}'", .{pk});
        return @backingInt(zrtErrCode(err));
    }
    return @backingInt(abi_rt.ErrCode.ok);
}

pub export fn zrt_instanceof(rt: *abi_rt.RtHandle, lhs_bits: abi_rt.JsBits, rhs_bits: abi_rt.JsBits) callconv(.c) abi_rt.CallResult {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const res = it.evalInstanceof(.{ .bits = lhs_bits }, .{ .bits = rhs_bits }) catch |err| {
        return .{ .val = JSValue.UNDEFINED.bits, .err_code = @backingInt(zrtErrCode(err)) };
    };
    return .{ .val = res.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

pub export fn zrt_in_op(rt: *abi_rt.RtHandle, lhs_bits: abi_rt.JsBits, rhs_bits: abi_rt.JsBits) callconv(.c) abi_rt.CallResult {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const res = it.evalIn(.{ .bits = lhs_bits }, .{ .bits = rhs_bits }) catch |err| {
        return .{ .val = JSValue.UNDEFINED.bits, .err_code = @backingInt(zrtErrCode(err)) };
    };
    return .{ .val = res.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

fn getTemplateObjectFromPacked(it: *Interpreter, site_key: usize, buf: []const u8) !JSValue {
    if (it.template_objects.get(site_key)) |cached| {
        return cached.retain();
    }
    if (buf.len < 4) return error.InvalidArgument;
    const count = std.mem.readInt(u32, buf[0..4], .little);
    var pos: usize = 4;

    var template_arr = try it.gcNewArray();
    errdefer template_arr.deinit();
    var raw_arr = try it.gcNewArray();
    errdefer raw_arr.deinit();

    var i: u32 = 0;
    while (i < count) : (i += 1) {
        if (pos >= buf.len) return error.InvalidArgument;
        const has_cooked = buf[pos];
        pos += 1;
        const c_val: JSValue = if (has_cooked != 0) blk: {
            if (pos + 4 > buf.len) return error.InvalidArgument;
            const clen = std.mem.readInt(u32, buf[pos..][0..4], .little);
            pos += 4;
            if (pos + clen > buf.len) return error.InvalidArgument;
            const s = buf[pos .. pos + clen];
            pos += clen;
            break :blk try it.gcNewString(s);
        } else JSValue.UNDEFINED;
        _ = template_arr.asArray().value.push(c_val) catch |err| {
            c_val.deinit();
            return err;
        };

        if (pos + 4 > buf.len) return error.InvalidArgument;
        const rlen = std.mem.readInt(u32, buf[pos..][0..4], .little);
        pos += 4;
        if (pos + rlen > buf.len) return error.InvalidArgument;
        const rstr = buf[pos .. pos + rlen];
        pos += rlen;
        const r_val = try it.gcNewString(rstr);
        _ = raw_arr.asArray().value.push(r_val) catch |err| {
            r_val.deinit();
            return err;
        };
    }

    raw_arr.asArray().value.setLengthWritable(false) catch {};
    (try it.arrayPropsObject(raw_arr)).asObject().value.freeze();

    const tmpl_bag = try it.arrayPropsObject(template_arr);
    try tmpl_bag.objectDefine("raw", raw_arr, .{ .writable = false, .enumerable = false, .configurable = false });
    template_arr.asArray().value.setLengthWritable(false) catch {};
    tmpl_bag.asObject().value.freeze();

    try it.template_objects.put(it.gc_allocator, site_key, template_arr.retain());
    return template_arr;
}

pub export fn zrt_get_template_object(rt: *abi_rt.RtHandle, site_key: usize, packed_ptr: [*]const u8, packed_len: usize) callconv(.c) abi_rt.CallResult {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const res = getTemplateObjectFromPacked(it, site_key, packed_ptr[0..packed_len]) catch |err| {
        return .{ .val = JSValue.UNDEFINED.bits, .err_code = @backingInt(zrtErrCode(err)) };
    };
    return .{ .val = res.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

pub export fn zrt_array_push_hole(rt: *abi_rt.RtHandle, arr_bits: abi_rt.JsBits) callconv(.c) u32 {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const arr: JSValue = .{ .bits = arr_bits };
    if (!arr.isArray()) return @backingInt(abi_rt.ErrCode.invalid_argument);
    arr.asArray().value.appendHole() catch |err| return @backingInt(zrtErrCode(err));
    _ = it;
    return @backingInt(abi_rt.ErrCode.ok);
}

fn arrayPushSpreadInner(it: *Interpreter, arr: JSValue, iterable: JSValue) !void {
    if (!arr.isArray()) return error.InvalidArgument;
    const items = try it.iterableItems(iterable);
    defer it.gc_allocator.free(items);
    for (items) |item| {
        _ = try arr.asArray().value.push(item.retain());
    }
}

pub export fn zrt_array_push_spread(rt: *abi_rt.RtHandle, arr_bits: abi_rt.JsBits, iterable_bits: abi_rt.JsBits) callconv(.c) u32 {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    arrayPushSpreadInner(it, .{ .bits = arr_bits }, .{ .bits = iterable_bits }) catch |err| {
        return @backingInt(zrtErrCode(err));
    };
    return @backingInt(abi_rt.ErrCode.ok);
}

fn copyDataPropsInner(it: *Interpreter, target: JSValue, source: JSValue, excluded_val: JSValue) !void {
    const binding = @import("interpreter_binding.zig");
    if (excluded_val.isArray()) {
        const exc_slice = excluded_val.asArray().value.toSlice();
        var excluded: std.ArrayListUnmanaged([]const u8) = .empty;
        defer excluded.deinit(it.gc_allocator);
        var owned_keys: std.ArrayListUnmanaged([]const u8) = .empty;
        defer {
            for (owned_keys.items) |k| it.gc_allocator.free(k);
            owned_keys.deinit(it.gc_allocator);
        }
        for (exc_slice) |ev| {
            if (ev.isString()) {
                try excluded.append(it.gc_allocator, ev.asString().value.data);
            } else {
                const enc = try it.encodeKey(ev);
                owned_keys.append(it.gc_allocator, enc) catch |err| {
                    it.gc_allocator.free(enc);
                    return err;
                };
                try excluded.append(it.gc_allocator, enc);
            }
        }
        try binding.copyDataProperties(it, it.gc_allocator, target, source, excluded.items);
    } else {
        try binding.copyDataProperties(it, it.gc_allocator, target, source, &.{});
    }
}

pub export fn zrt_copy_data_props(rt: *abi_rt.RtHandle, target_bits: abi_rt.JsBits, source_bits: abi_rt.JsBits, excluded_bits: abi_rt.JsBits) callconv(.c) u32 {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    copyDataPropsInner(it, .{ .bits = target_bits }, .{ .bits = source_bits }, .{ .bits = excluded_bits }) catch |err| {
        return @backingInt(zrtErrCode(err));
    };
    return @backingInt(abi_rt.ErrCode.ok);
}

fn defineAccessorInner(it: *Interpreter, obj: JSValue, key_val: JSValue, fn_val: JSValue, is_setter: bool) !void {
    if (!obj.isObject()) return error.InvalidArgument;
    const pk = try it.encodeKey(key_val);
    defer it.gc_allocator.free(pk);
    const f_retained = fn_val.retain();
    errdefer f_retained.deinit();
    try @import("interpreter_class.zig").setFunctionName(it, f_retained, pk, if (is_setter) "set" else "get");
    try obj.asObject().value.defineAccessor(
        pk,
        if (!is_setter) f_retained else null,
        if (is_setter) f_retained else null,
        JSValue.UNDEFINED,
    );
}

pub export fn zrt_define_accessor(rt: *abi_rt.RtHandle, obj_bits: abi_rt.JsBits, key_bits: abi_rt.JsBits, fn_bits: abi_rt.JsBits, is_setter: u8) callconv(.c) u32 {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    defineAccessorInner(it, .{ .bits = obj_bits }, .{ .bits = key_bits }, .{ .bits = fn_bits }, is_setter != 0) catch |err| {
        return @backingInt(zrtErrCode(err));
    };
    return @backingInt(abi_rt.ErrCode.ok);
}

pub export fn zrt_set_proto(rt: *abi_rt.RtHandle, obj_bits: abi_rt.JsBits, proto_bits: abi_rt.JsBits) callconv(.c) u32 {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const obj: JSValue = .{ .bits = obj_bits };
    const proto: JSValue = .{ .bits = proto_bits };
    if (!obj.isObject()) return @backingInt(abi_rt.ErrCode.ok);
    if (proto.isObject()) {
        it.setOwnedPrototype(obj, proto) catch |err| return @backingInt(zrtErrCode(err));
    } else if (proto.isNull()) {
        obj.asObject().value.setPrototype(null) catch |err| return @backingInt(zrtErrCode(err));
        if (it.proto_refs.fetchRemove(@intFromPtr(obj.asObject()))) |kv| kv.value.deinit();
    }
    return @backingInt(abi_rt.ErrCode.ok);
}

fn arraySliceFromInner(it: *Interpreter, arr: JSValue, start_idx: usize) !JSValue {
    if (!arr.isArray()) return error.InvalidArgument;
    const out = try it.gcNewArray();
    errdefer out.deinit();
    const slice = arr.asArray().value.toSlice();
    if (start_idx < slice.len) {
        for (slice[start_idx..]) |item| {
            _ = try out.asArray().value.push(item.retain());
        }
    }
    return out;
}

pub export fn zrt_array_slice_from(rt: *abi_rt.RtHandle, arr_bits: abi_rt.JsBits, start_idx: usize) callconv(.c) abi_rt.CallResult {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const res = arraySliceFromInner(it, .{ .bits = arr_bits }, start_idx) catch |err| {
        return .{ .val = JSValue.UNDEFINED.bits, .err_code = @backingInt(zrtErrCode(err)) };
    };
    return .{ .val = res.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

fn defineDataPropInner(it: *Interpreter, obj: JSValue, key_val: JSValue, val: JSValue) !void {
    if (!obj.isObject()) return error.InvalidArgument;
    const pk = try it.encodeKey(key_val);
    defer it.gc_allocator.free(pk);
    if (key_val.isSymbol() and val.isFunction() and val.asFunction().value.name.len == 0) {
        if (val.asFunction().value.statics == null or !val.asFunction().value.statics.?.asObject().value.hasOwnProperty("name")) {
            @import("interpreter_class.zig").setFunctionName(it, val, pk, null) catch {};
        }
    }
    try obj.objectDefine(pk, val.retain(), .{ .writable = true, .enumerable = true, .configurable = true });
}

pub export fn zrt_define_data_prop(rt: *abi_rt.RtHandle, obj_bits: abi_rt.JsBits, key_bits: abi_rt.JsBits, val_bits: abi_rt.JsBits) callconv(.c) u32 {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    defineDataPropInner(it, .{ .bits = obj_bits }, .{ .bits = key_bits }, .{ .bits = val_bits }) catch |err| {
        return @backingInt(zrtErrCode(err));
    };
    return @backingInt(abi_rt.ErrCode.ok);
}

pub export fn zrt_set_home_object(obj_bits: abi_rt.JsBits, fn_bits: abi_rt.JsBits) callconv(.c) void {
    const obj: JSValue = .{ .bits = obj_bits };
    const fn_val: JSValue = .{ .bits = fn_bits };
    if (!obj.isObject() or !fn_val.isFunction()) return;
    const f = fn_val.asFunction().value;
    const iclass = @import("interpreter_class.zig");
    if (f.call == iclass.closureCall) {
        const cc: *interpreter_mod.ClosureCtx = @ptrCast(@alignCast(f.ctx));
        if (cc.home_object) |old| old.deinit();
        cc.home_object = obj.retain();
    }
}

fn iterInitInner(it: *Interpreter, iterable: JSValue) !JSValue {
    const binding = @import("interpreter_binding.zig");
    const res = try binding.resolveIterator(it, iterable);
    errdefer res.deinit();
    if (res.isObject()) {
        const next_fn = try it.getProperty(res, "next");
        errdefer next_fn.deinit();
        if (try it.iter_next_cache.fetchPut(it.gc_allocator, @intFromPtr(res.asObject()), next_fn)) |old| {
            old.value.deinit();
        }
    }
    return res;
}

pub export fn zrt_iter_init(rt: *abi_rt.RtHandle, iterable_bits: abi_rt.JsBits) callconv(.c) abi_rt.CallResult {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const res = iterInitInner(it, .{ .bits = iterable_bits }) catch |err| {
        return .{ .val = JSValue.UNDEFINED.bits, .err_code = @backingInt(zrtErrCode(err)) };
    };
    return .{ .val = res.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

fn iterNextInner(it: *Interpreter, iterator: JSValue, out_done: *u8) !JSValue {
    const next_fn = if (iterator.isObject())
        (if (it.iter_next_cache.get(@intFromPtr(iterator.asObject()))) |cached|
            cached.retain()
        else
            try it.getProperty(iterator, "next"))
    else
        try it.getProperty(iterator, "next");
    defer next_fn.deinit();
    const step_res = try it.callValue(next_fn, iterator, &.{}, "iterator.next");
    defer step_res.deinit();
    if (!@import("builtin_helpers.zig").isObjectLike(step_res)) {
        return it.throwError(.type_error, "Iterator result is not an object", .{});
    }
    const done_val = try it.getProperty(step_res, "done");
    defer done_val.deinit();
    if (@import("coercion.zig").isTruthy(done_val)) {
        out_done.* = 1;
        return JSValue.UNDEFINED;
    }
    out_done.* = 0;
    return it.getProperty(step_res, "value");
}

pub export fn zrt_iter_next(rt: *abi_rt.RtHandle, iterator_bits: abi_rt.JsBits, out_done: *u8) callconv(.c) abi_rt.CallResult {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const res = iterNextInner(it, .{ .bits = iterator_bits }, out_done) catch |err| {
        return .{ .val = JSValue.UNDEFINED.bits, .err_code = @backingInt(zrtErrCode(err)) };
    };
    return .{ .val = res.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

fn asyncFromSyncRejectClose(ctx_ptr: *anyopaque, _: Allocator, _: JSValue, _: []const JSValue) anyerror!JSValue {
    const ctx: *@import("interpreter_gc.zig").AsyncFromSyncCtx = @ptrCast(@alignCast(ctx_ptr));
    const self = ctx.interp;
    const binding = @import("interpreter_binding.zig");
    binding.closeIterator(self, ctx.iter) catch {};
    return JSValue.UNDEFINED;
}

fn asyncFromSyncRejectCloseRethrow(ctx_ptr: *anyopaque, _: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const ctx: *@import("interpreter_gc.zig").AsyncFromSyncCtx = @ptrCast(@alignCast(ctx_ptr));
    const self = ctx.interp;
    const binding = @import("interpreter_binding.zig");
    const reason = if (args.len > 0) args[0] else JSValue.UNDEFINED;
    binding.closeIterator(self, ctx.iter) catch {};
    if (self.pending_exception) |old| old.deinit();
    self.pending_exception = reason.retain();
    return error.JsThrow;
}

fn asyncFromSyncNextNative(ctx_ptr: *anyopaque, _: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const ctx: *@import("interpreter_gc.zig").AsyncFromSyncCtx = @ptrCast(@alignCast(ctx_ptr));
    const self = ctx.interp;
    const binding = @import("interpreter_binding.zig");
    var close_on_reject = false;
    const call_args: []const JSValue = if (args.len > 0) args[0..1] else &.{};
    const step_p = try binding.asyncFromSyncNextPromise(self, ctx.iter, ctx.next_fn, call_args, &close_on_reject);
    if (close_on_reject) {
        errdefer step_p.deinit();
        const on_r = try self.gcNewFunction(.{ .ctx = ctx, .name = "", .call = asyncFromSyncRejectClose });
        defer on_r.deinit();
        try self.subscribePromise(step_p, null, on_r, null);
    }
    return step_p;
}

fn asyncFromSyncWrapDoneTrue(ctx_ptr: *anyopaque, _: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self: *Interpreter = @ptrCast(@alignCast(ctx_ptr));
    const v = if (args.len > 0) args[0] else JSValue.UNDEFINED;
    return iterResult(self, v, true);
}

fn asyncFromSyncWrapDoneFalse(ctx_ptr: *anyopaque, _: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self: *Interpreter = @ptrCast(@alignCast(ctx_ptr));
    const v = if (args.len > 0) args[0] else JSValue.UNDEFINED;
    return iterResult(self, v, false);
}

fn asyncFromSyncReturnNative(ctx_ptr: *anyopaque, _: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const ctx: *@import("interpreter_gc.zig").AsyncFromSyncCtx = @ptrCast(@alignCast(ctx_ptr));
    const self = ctx.interp;
    const val = if (args.len > 0) args[0] else JSValue.UNDEFINED;
    const ret_fn = self.getProperty(ctx.iter, "return") catch |err0| {
        const err = self.throwIfGap(err0);
        if (err == error.JsThrow) {
            const ex = self.pending_exception orelse JSValue.UNDEFINED;
            self.pending_exception = null;
            defer ex.deinit();
            const p = try self.gcNewPromise();
            try self.rejectPromiseValue(p, ex);
            return p;
        }
        return err;
    };
    defer ret_fn.deinit();
    if (ret_fn.isUndefined() or ret_fn.isNull()) {
        const res = try iterResult(self, val, true);
        defer res.deinit();
        const p = try self.gcNewPromise();
        try self.resolvePromise(p, res);
        return p;
    }
    const ret_res = self.callValue(ret_fn, ctx.iter, if (args.len > 0) &.{val} else &.{}, "return") catch |err0| {
        const err = self.throwIfGap(err0);
        if (err == error.JsThrow) {
            const ex = self.pending_exception orelse JSValue.UNDEFINED;
            self.pending_exception = null;
            defer ex.deinit();
            const p = try self.gcNewPromise();
            try self.rejectPromiseValue(p, ex);
            return p;
        }
        return err;
    };
    defer ret_res.deinit();
    if (!@import("builtin_helpers.zig").isObjectLike(ret_res)) {
        const msg = try std.fmt.allocPrint(self.gc_allocator, "Iterator result {s} is not an object", .{ret_res.typeOf()});
        defer self.gc_allocator.free(msg);
        const ex = try self.gcNewError(.type_error, msg);
        defer ex.deinit();
        const p = try self.gcNewPromise();
        try self.rejectPromiseValue(p, ex);
        return p;
    }
    const done_val = self.getProperty(ret_res, "done") catch |err0| {
        const err = self.throwIfGap(err0);
        if (err == error.JsThrow) {
            const ex = self.pending_exception orelse JSValue.UNDEFINED;
            self.pending_exception = null;
            defer ex.deinit();
            const p = try self.gcNewPromise();
            try self.rejectPromiseValue(p, ex);
            return p;
        }
        return err;
    };
    const done = @import("coercion.zig").isTruthy(done_val);
    done_val.deinit();
    const value = self.getProperty(ret_res, "value") catch |err0| {
        const err = self.throwIfGap(err0);
        if (err == error.JsThrow) {
            const ex = self.pending_exception orelse JSValue.UNDEFINED;
            self.pending_exception = null;
            defer ex.deinit();
            const p = try self.gcNewPromise();
            try self.rejectPromiseValue(p, ex);
            return p;
        }
        return err;
    };
    defer value.deinit();
    const inner_p = try self.gcNewPromise();
    defer inner_p.deinit();
    self.resolvePromise(inner_p, value) catch |err0| {
        const err = self.throwIfGap(err0);
        if (err == error.JsThrow) {
            const ex = self.pending_exception orelse JSValue.UNDEFINED;
            self.pending_exception = null;
            defer ex.deinit();
            const p = try self.gcNewPromise();
            try self.rejectPromiseValue(p, ex);
            return p;
        }
        return err;
    };
    const out_p = try self.gcNewPromise();
    errdefer out_p.deinit();
    const on_f = try self.gcNewFunction(.{ .ctx = self, .name = "", .call = if (done) asyncFromSyncWrapDoneTrue else asyncFromSyncWrapDoneFalse });
    defer on_f.deinit();
    try self.subscribePromise(inner_p, on_f, null, out_p);
    return out_p;
}

fn asyncFromSyncThrowNative(ctx_ptr: *anyopaque, _: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const ctx: *@import("interpreter_gc.zig").AsyncFromSyncCtx = @ptrCast(@alignCast(ctx_ptr));
    const self = ctx.interp;
    const binding = @import("interpreter_binding.zig");
    const throw_fn = self.getProperty(ctx.iter, "throw") catch |err0| {
        const err = self.throwIfGap(err0);
        if (err == error.JsThrow) {
            const ex = self.pending_exception orelse JSValue.UNDEFINED;
            self.pending_exception = null;
            defer ex.deinit();
            const p = try self.gcNewPromise();
            try self.rejectPromiseValue(p, ex);
            return p;
        }
        return err;
    };
    defer throw_fn.deinit();
    if (throw_fn.isUndefined() or throw_fn.isNull()) {
        binding.closeIterator(self, ctx.iter) catch |err0| {
            const err = self.throwIfGap(err0);
            if (err == error.JsThrow) {
                const ex = self.pending_exception orelse JSValue.UNDEFINED;
                self.pending_exception = null;
                defer ex.deinit();
                const p = try self.gcNewPromise();
                try self.rejectPromiseValue(p, ex);
                return p;
            }
            return err;
        };
        const ex = try self.gcNewError(.type_error, "The iterator does not provide a 'throw' method.");
        defer ex.deinit();
        const p = try self.gcNewPromise();
        try self.rejectPromiseValue(p, ex);
        return p;
    }
    const call_args: []const JSValue = if (args.len > 0) args[0..1] else &.{};
    const throw_res = self.callValue(throw_fn, ctx.iter, call_args, "throw") catch |err0| {
        const err = self.throwIfGap(err0);
        if (err == error.JsThrow) {
            const ex = self.pending_exception orelse JSValue.UNDEFINED;
            self.pending_exception = null;
            defer ex.deinit();
            const p = try self.gcNewPromise();
            try self.rejectPromiseValue(p, ex);
            return p;
        }
        return err;
    };
    defer throw_res.deinit();
    if (!@import("builtin_helpers.zig").isObjectLike(throw_res)) {
        const msg = try std.fmt.allocPrint(self.gc_allocator, "Iterator result {s} is not an object", .{throw_res.typeOf()});
        defer self.gc_allocator.free(msg);
        const ex = try self.gcNewError(.type_error, msg);
        defer ex.deinit();
        const p = try self.gcNewPromise();
        try self.rejectPromiseValue(p, ex);
        return p;
    }
    const done_val = self.getProperty(throw_res, "done") catch |err0| {
        const err = self.throwIfGap(err0);
        if (err == error.JsThrow) {
            const ex = self.pending_exception orelse JSValue.UNDEFINED;
            self.pending_exception = null;
            defer ex.deinit();
            const p = try self.gcNewPromise();
            try self.rejectPromiseValue(p, ex);
            return p;
        }
        return err;
    };
    const done = @import("coercion.zig").isTruthy(done_val);
    done_val.deinit();
    const value = self.getProperty(throw_res, "value") catch |err0| {
        const err = self.throwIfGap(err0);
        if (err == error.JsThrow) {
            const ex = self.pending_exception orelse JSValue.UNDEFINED;
            self.pending_exception = null;
            defer ex.deinit();
            const p = try self.gcNewPromise();
            try self.rejectPromiseValue(p, ex);
            return p;
        }
        return err;
    };
    defer value.deinit();
    const inner_p = try self.gcNewPromise();
    defer inner_p.deinit();
    self.resolvePromise(inner_p, value) catch |err0| {
        const err = self.throwIfGap(err0);
        if (err == error.JsThrow) {
            const ex = self.pending_exception orelse JSValue.UNDEFINED;
            self.pending_exception = null;
            defer ex.deinit();
            if (!done) {
                binding.closeIterator(self, ctx.iter) catch {};
                if (self.pending_exception) |ce| {
                    self.pending_exception = null;
                    ce.deinit();
                }
            }
            const p = try self.gcNewPromise();
            try self.rejectPromiseValue(p, ex);
            return p;
        }
        return err;
    };
    const out_p = try self.gcNewPromise();
    errdefer out_p.deinit();
    const on_f = try self.gcNewFunction(.{ .ctx = self, .name = "", .call = if (done) asyncFromSyncWrapDoneTrue else asyncFromSyncWrapDoneFalse });
    defer on_f.deinit();
    const on_r = if (!done) try self.gcNewFunction(.{ .ctx = ctx, .name = "", .call = asyncFromSyncRejectCloseRethrow }) else null;
    defer if (on_r) |rf| rf.deinit();
    try self.subscribePromise(inner_p, on_f, on_r, out_p);
    return out_p;
}

fn wrapAsyncFromSyncIterator(it: *Interpreter, sync_iter: JSValue) !JSValue {
    const gc = @import("interpreter_gc.zig");
    const next_fn = try it.getProperty(sync_iter, "next");
    defer next_fn.deinit();
    const ctx = try gc.gcNewAsyncFromSyncCtx(it, sync_iter, next_fn);
    var wrapper = try it.ordinaryObject();
    errdefer wrapper.deinit();
    const nf = try it.gcNewFunction(.{ .ctx = ctx, .name = "next", .call = asyncFromSyncNextNative });
    errdefer nf.deinit();
    const rf = try it.gcNewFunction(.{ .ctx = ctx, .name = "return", .call = asyncFromSyncReturnNative });
    errdefer rf.deinit();
    const tf = try it.gcNewFunction(.{ .ctx = ctx, .name = "throw", .call = asyncFromSyncThrowNative });
    errdefer tf.deinit();
    try wrapper.asObject().value.set("next", nf);
    try wrapper.asObject().value.set("return", rf);
    try wrapper.asObject().value.set("throw", tf);
    return wrapper;
}

pub export fn zrt_async_iter_init(rt: *abi_rt.RtHandle, iterable_bits: abi_rt.JsBits) callconv(.c) abi_rt.CallResult {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const binding = @import("interpreter_binding.zig");
    const resolved = binding.resolveAsyncIteratorDetail(it, .{ .bits = iterable_bits }) catch |err| {
        return .{ .val = JSValue.UNDEFINED.bits, .err_code = @backingInt(zrtErrCode(err)) };
    };
    if (resolved.is_async) {
        return .{ .val = resolved.iter.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
    }
    defer resolved.iter.deinit();
    const wrapped = wrapAsyncFromSyncIterator(it, resolved.iter) catch |err| {
        return .{ .val = JSValue.UNDEFINED.bits, .err_code = @backingInt(zrtErrCode(err)) };
    };
    return .{ .val = wrapped.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

fn asyncIterCloseInner(it: *Interpreter, iterator: JSValue, is_abrupt: bool) !JSValue {
    const ret_fn = it.getProperty(iterator, "return") catch |err0| {
        const err = it.throwIfGap(err0);
        if (is_abrupt and err == error.JsThrow) {
            if (it.pending_exception) |pe| {
                it.pending_exception = null;
                pe.deinit();
            }
            return JSValue.UNDEFINED;
        }
        return err;
    };
    defer ret_fn.deinit();
    if (ret_fn.isUndefined() or ret_fn.isNull()) {
        return JSValue.UNDEFINED;
    }
    const pdesc = @import("property_desc.zig");
    if (!pdesc.isCallableWithInterp(it, ret_fn)) {
        if (is_abrupt) return JSValue.UNDEFINED;
        return it.throwError(.type_error, "Iterator return is not a function", .{});
    }
    const ret_res = it.callValue(ret_fn, iterator, &.{}, "return") catch |err0| {
        const err = it.throwIfGap(err0);
        if (is_abrupt and err == error.JsThrow) {
            if (it.pending_exception) |pe| {
                it.pending_exception = null;
                pe.deinit();
            }
            return JSValue.UNDEFINED;
        }
        return err;
    };
    defer ret_res.deinit();
    const is_native_promise = if (ret_res.isPromise()) blk: {
        const ctor_prop = it.getProperty(ret_res, "constructor") catch |err0| {
            const err = it.throwIfGap(err0);
            if (is_abrupt and err == error.JsThrow) {
                if (it.pending_exception) |pe| {
                    it.pending_exception = null;
                    pe.deinit();
                }
                return JSValue.UNDEFINED;
            }
            return err;
        };
        defer ctor_prop.deinit();
        break :blk builtins.isPromiseConstructor(ctor_prop);
    } else false;
    if (is_native_promise) return ret_res.retain();
    const fresh = try it.gcNewPromise();
    try it.resolvePromise(fresh, ret_res);
    return fresh;
}

pub export fn zrt_async_iter_close(rt: *abi_rt.RtHandle, iterator_bits: abi_rt.JsBits, is_abrupt: u8) callconv(.c) abi_rt.CallResult {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const res = asyncIterCloseInner(it, .{ .bits = iterator_bits }, is_abrupt != 0) catch |err| {
        return .{ .val = JSValue.UNDEFINED.bits, .err_code = @backingInt(zrtErrCode(err)) };
    };
    return .{ .val = res.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

pub export fn zrt_iter_close(rt: *abi_rt.RtHandle, iterator_bits: abi_rt.JsBits) callconv(.c) u32 {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const binding = @import("interpreter_binding.zig");
    const iterator: JSValue = .{ .bits = iterator_bits };
    defer if (iterator.isObject()) {
        if (it.iter_next_cache.fetchRemove(@intFromPtr(iterator.asObject()))) |kv| {
            kv.value.deinit();
        }
    };
    binding.closeIterator(it, iterator) catch |err| {
        return @backingInt(zrtErrCode(err));
    };
    // Release any GC-tracked ArrayIterCtx backing source immediately once the
    // iterator is closed (e.g. array destructuring) instead of holding it until GC.
    if (iterator.isObject()) {
        if (it.iter_slots.get(@intFromPtr(iterator.asObject()))) |ic| {
            ic.exhausted = true;
            const old_src = ic.source;
            ic.source = JSValue.UNDEFINED;
            old_src.deinit();
            if (ic.items.len > 0) {
                for (ic.items) |v| v.deinit();
                it.gc_allocator.free(ic.items);
                ic.items = &.{};
            }
        }
    }
    return @backingInt(abi_rt.ErrCode.ok);
}

fn forInKeysInner(it: *Interpreter, target: JSValue) !JSValue {
    const arena = it.gc_allocator;
    var out = try it.gcNewArray();
    errdefer out.deinit();
    if (target.isNull() or target.isUndefined()) return out;

    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(arena);

    if (target.isArray()) {
        const object_builtins = @import("object_builtins.zig");
        const arr_val = &target.asArray().value;
        const len = arr_val.length();
        const check_desc = if (arr_val.holey) |h| h.has_element_descriptors else false;
        var buf: [32]u8 = undefined;
        for (0..len) |i| {
            if (arr_val.isHole(i)) continue;
            const k = try std.fmt.bufPrint(&buf, "{d}", .{i});
            if (check_desc) {
                if (try object_builtins.ownPropertyEnumerable(it, target, k)) |en| {
                    if (!en) {
                        try seen.put(arena, try arena.dupe(u8, k), {});
                        continue;
                    }
                }
            }
            const owned = try it.gcNewString(k);
            _ = out.asArray().value.push(owned) catch |err| {
                owned.deinit();
                return err;
            };
            try seen.put(arena, owned.asString().value.data, {});
        }
        if (it.array_props.get(@intFromPtr(target.asArray()))) |bag| {
            var iter = bag.asObject().value.properties.iterator();
            while (iter.next()) |entry| {
                const k = entry.key_ptr.*;
                if (@import("builtin_helpers.zig").isSymbolKey(k)) continue;
                if (seen.contains(k)) continue;
                try seen.put(arena, k, {});
                if (!entry.value_ptr.descriptor.enumerable) continue;
                const ks = try it.gcNewString(k);
                _ = out.asArray().value.push(ks) catch |err| {
                    ks.deinit();
                    return err;
                };
            }
        }
        return out;
    }

    if (target.isTypedArray()) {
        const len = target.asTypedArray().value.length();
        var buf: [32]u8 = undefined;
        for (0..len) |i| {
            const k = try std.fmt.bufPrint(&buf, "{d}", .{i});
            const ks = try it.gcNewString(k);
            _ = out.asArray().value.push(ks) catch |err| {
                ks.deinit();
                return err;
            };
            try seen.put(arena, ks.asString().value.data, {});
        }
        if (it.extraProps(target)) |bag| {
            var iter = bag.asObject().value.properties.iterator();
            while (iter.next()) |entry| {
                const k = entry.key_ptr.*;
                if (@import("builtin_helpers.zig").isSymbolKey(k)) continue;
                if (seen.contains(k)) continue;
                try seen.put(arena, k, {});
                if (!entry.value_ptr.descriptor.enumerable) continue;
                const ks = try it.gcNewString(k);
                _ = out.asArray().value.push(ks) catch |err| {
                    ks.deinit();
                    return err;
                };
            }
        }
        return out;
    }

    if (target.isFunction()) {
        if (target.asFunction().value.statics) |bag| {
            var iter = bag.asObject().value.properties.iterator();
            while (iter.next()) |entry| {
                const k = entry.key_ptr.*;
                if (@import("builtin_helpers.zig").isSymbolKey(k)) continue;
                if (seen.contains(k)) continue;
                try seen.put(arena, k, {});
                if (!entry.value_ptr.descriptor.enumerable) continue;
                const ks = try it.gcNewString(k);
                _ = out.asArray().value.push(ks) catch |err| {
                    ks.deinit();
                    return err;
                };
            }
        }
        const object_builtins = @import("object_builtins.zig");
        var proto = try object_builtins.objectGetPrototypeOf(it, arena, JSValue.UNDEFINED, &.{target});
        defer proto.deinit();
        if (proto.isObject()) {
            var cur: ?*zvalue.ZObject(JSValue) = &proto.asObject().value;
            while (cur) |obj| : (cur = obj.getPrototype()) {
                var iter = obj.properties.iterator();
                while (iter.next()) |entry| {
                    const k = entry.key_ptr.*;
                    if (@import("builtin_helpers.zig").isSymbolKey(k)) continue;
                    if (seen.contains(k)) continue;
                    try seen.put(arena, k, {});
                    if (!entry.value_ptr.descriptor.enumerable) continue;
                    const ks = try it.gcNewString(k);
                    _ = out.asArray().value.push(ks) catch |err| {
                        ks.deinit();
                        return err;
                    };
                }
            }
        }
        return out;
    }

    if (target.isString()) {
        const s = target.asString().value.data;
        var buf: [32]u8 = undefined;
        for (0..s.len) |i| {
            const k = try std.fmt.bufPrint(&buf, "{d}", .{i});
            const ks = try it.gcNewString(k);
            _ = out.asArray().value.push(ks) catch |err| {
                ks.deinit();
                return err;
            };
        }
        return out;
    }

    if (target.isProxy() or @import("module_namespace.zig").record(it, target) != null) {
        const object_builtins = @import("object_builtins.zig");
        const property_desc = @import("property_desc.zig");
        const keys = try object_builtins.ownPropertyKeyList(it, arena, target);
        defer object_builtins.freeOwnedKeys(arena, keys);
        for (keys) |k| {
            if (@import("builtin_helpers.zig").isSymbolKey(k)) continue;
            if (seen.contains(k)) continue;
            try seen.put(arena, k, {});
            const kv = try property_desc.keyToValue(it, k);
            defer kv.deinit();
            const desc = try object_builtins.objectGetOwnPropertyDescriptor(it, arena, JSValue.UNDEFINED, &.{ target, kv });
            defer desc.deinit();
            if (desc.isObject()) {
                if (desc.asObject().value.get("enumerable")) |en| {
                    if (@import("coercion.zig").isTruthy(en)) {
                        const ks = try it.gcNewString(k);
                        _ = out.asArray().value.push(ks) catch |err| {
                            ks.deinit();
                            return err;
                        };
                    }
                }
            }
        }
        return out;
    }

    if (target.isObject()) {
        var cur: ?*zvalue.ZObject(JSValue) = &target.asObject().value;
        while (cur) |obj| : (cur = obj.getPrototype()) {
            const IdxKey = struct { idx: u32, key: []const u8 };
            var idx_keys: std.ArrayListUnmanaged(IdxKey) = .empty;
            defer idx_keys.deinit(arena);
            var str_keys: std.ArrayListUnmanaged([]const u8) = .empty;
            defer str_keys.deinit(arena);
            var iter = obj.properties.iterator();
            while (iter.next()) |entry| {
                const k = entry.key_ptr.*;
                if (@import("builtin_helpers.zig").isSymbolKey(k)) continue;
                if (seen.contains(k)) continue;
                try seen.put(arena, k, {});
                if (!entry.value_ptr.descriptor.enumerable) continue;
                if (k.len > 0 and (k.len == 1 or k[0] != '0') and k[0] >= '0' and k[0] <= '9') {
                    if (std.fmt.parseInt(u32, k, 10)) |idx| {
                        if (idx < std.math.maxInt(u32)) {
                            try idx_keys.append(arena, .{ .idx = idx, .key = k });
                            continue;
                        }
                    } else |_| {}
                }
                try str_keys.append(arena, k);
            }
            if (idx_keys.items.len > 1) {
                std.mem.sort(IdxKey, idx_keys.items, {}, struct {
                    fn lessThan(_: void, a: IdxKey, b: IdxKey) bool {
                        return a.idx < b.idx;
                    }
                }.lessThan);
            }
            for (idx_keys.items) |ik| {
                const ks = try it.gcNewString(ik.key);
                _ = out.asArray().value.push(ks) catch |err| {
                    ks.deinit();
                    return err;
                };
            }
            for (str_keys.items) |k| {
                const ks = try it.gcNewString(k);
                _ = out.asArray().value.push(ks) catch |err| {
                    ks.deinit();
                    return err;
                };
            }
            const maybe_gr: ?*interpreter_mod.Realm = blk: {
                if (obj == &target.asObject().value) break :blk it.realmOfGlobalObject(target);
                if (it.global_object) |go| {
                    if (obj == &go.asObject().value) {
                        it.syncCurrentRealm();
                        break :blk it.current_realm;
                    }
                }
                break :blk null;
            };
            if (maybe_gr) |gr| {
                const v_env = gr.global_var_env orelse gr.global_env;
                var gv_it = gr.global_var_names.iterator();
                while (gv_it.next()) |entry| {
                    const k = entry.key_ptr.*;
                    if (seen.contains(k)) continue;
                    if (v_env.getLocalBinding(k) == null) continue;
                    try seen.put(arena, k, {});
                    const ks = try it.gcNewString(k);
                    _ = out.asArray().value.push(ks) catch |err| {
                        ks.deinit();
                        return err;
                    };
                }
                var ev_it = gr.eval_var_names.iterator();
                while (ev_it.next()) |entry| {
                    const k = entry.key_ptr.*;
                    if (seen.contains(k)) continue;
                    if (v_env.getLocalBinding(k) == null) continue;
                    try seen.put(arena, k, {});
                    const ks = try it.gcNewString(k);
                    _ = out.asArray().value.push(ks) catch |err| {
                        ks.deinit();
                        return err;
                    };
                }
                for (gr.global_env.bindings.items) |b| {
                    const k = b.name;
                    if (seen.contains(k)) continue;
                    if (gr.global_builtin_names.contains(k)) continue;
                    if (std.mem.eql(u8, k, "undefined") or std.mem.eql(u8, k, "NaN") or std.mem.eql(u8, k, "Infinity")) continue;
                    try seen.put(arena, k, {});
                    const ks = try it.gcNewString(k);
                    _ = out.asArray().value.push(ks) catch |err| {
                        ks.deinit();
                        return err;
                    };
                }
            }
        }
    } else {
        // Walk prototype chain for RegExp, Date, Error, Map, Set, Promise, etc.
        if (it.extraProps(target)) |bag| {
            var iter = bag.asObject().value.properties.iterator();
            while (iter.next()) |entry| {
                const k = entry.key_ptr.*;
                if (@import("builtin_helpers.zig").isSymbolKey(k)) continue;
                if (seen.contains(k)) continue;
                try seen.put(arena, k, {});
                if (!entry.value_ptr.descriptor.enumerable) continue;
                const ks = try it.gcNewString(k);
                _ = out.asArray().value.push(ks) catch |err| {
                    ks.deinit();
                    return err;
                };
            }
        }
        const object_builtins = @import("object_builtins.zig");
        var proto = try object_builtins.objectGetPrototypeOf(it, arena, JSValue.UNDEFINED, &.{target});
        defer proto.deinit();
        if (proto.isObject()) {
            var cur: ?*zvalue.ZObject(JSValue) = &proto.asObject().value;
            while (cur) |obj| : (cur = obj.getPrototype()) {
                var iter = obj.properties.iterator();
                while (iter.next()) |entry| {
                    const k = entry.key_ptr.*;
                    if (@import("builtin_helpers.zig").isSymbolKey(k)) continue;
                    if (seen.contains(k)) continue;
                    try seen.put(arena, k, {});
                    if (!entry.value_ptr.descriptor.enumerable) continue;
                    const ks = try it.gcNewString(k);
                    _ = out.asArray().value.push(ks) catch |err| {
                        ks.deinit();
                        return err;
                    };
                }
            }
        }
    }
    return out;
}

pub export fn zrt_for_in_keys(rt: *abi_rt.RtHandle, obj_bits: abi_rt.JsBits) callconv(.c) abi_rt.CallResult {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const res = forInKeysInner(it, .{ .bits = obj_bits }) catch |err| {
        return .{ .val = JSValue.UNDEFINED.bits, .err_code = @backingInt(zrtErrCode(err)) };
    };
    return .{ .val = res.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

fn makeArgumentsInner(it: *Interpreter, args_ptr: ?[*]const abi_rt.JsBits, args_len: usize) !JSValue {
    var arguments = try it.gcNewArray();
    errdefer arguments.deinit();
    if (args_len > 0 and args_ptr != null) {
        const slice = args_ptr.?[0..args_len];
        for (slice) |ab| {
            const v: JSValue = .{ .bits = ab };
            _ = try arguments.asArray().value.push(v.retain());
        }
    }
    try it.arguments_arrays.put(it.gc_allocator, @intFromPtr(arguments.asArray()), {});
    if (it.protos.object.isObject()) {
        try it.setOwnedPrototype(arguments, it.protos.object);
    }
    const bag = it.array_props.get(@intFromPtr(arguments.asArray())) orelse blk: {
        const b = try it.gcNewObject();
        try it.array_props.put(it.gc_allocator, @intFromPtr(arguments.asArray()), b);
        break :blk b;
    };
    try bag.asObject().value.defineProperty("length", JSValue.fromNumber(@floatFromInt(args_len)), .{
        .writable = true,
        .enumerable = false,
        .configurable = true,
    });
    if (it.symbol_iterator) |sym_iter| {
        if (it.protos.array.isObject()) {
            const enc_key = try it.encodeKey(sym_iter);
            defer it.gc_allocator.free(enc_key);
            const arr_iter_fn = try it.getProperty(it.protos.array, enc_key);
            defer arr_iter_fn.deinit();
            if (!arr_iter_fn.isUndefined()) {
                try bag.asObject().value.defineProperty(enc_key, arr_iter_fn.retain(), .{
                    .writable = true,
                    .enumerable = false,
                    .configurable = true,
                });
            }
        }
    }
    if (it.strict_mode) {
        if (it.throw_type_error) |tte| {
            try bag.asObject().value.defineAccessor("callee", tte.retain(), tte.retain(), JSValue.UNDEFINED);
            if (bag.asObject().value.getOwnRecordMut("callee")) |rec| {
                rec.descriptor.enumerable = false;
                rec.descriptor.configurable = false;
            }
        }
    }
    return arguments;
}

pub export fn zrt_make_arguments(rt: *abi_rt.RtHandle, args_ptr: ?[*]const abi_rt.JsBits, args_len: usize) callconv(.c) abi_rt.CallResult {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const res = makeArgumentsInner(it, args_ptr, args_len) catch |err| {
        return .{ .val = JSValue.UNDEFINED.bits, .err_code = @backingInt(zrtErrCode(err)) };
    };
    return .{ .val = res.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

pub export fn zrt_get_construct_new_target(rt: *const abi_rt.RtHandle) callconv(.c) abi_rt.JsBits {
    const it: *const Interpreter = @ptrCast(@alignCast(rt));
    return if (it.construct_new_target) |nt| nt.bits else JSValue.UNDEFINED.bits;
}

pub export fn zrt_env_resolve_new_target(env_h: *abi_rt.EnvHandle) callconv(.c) abi_rt.JsBits {
    const env: *Environment = @ptrCast(@alignCast(env_h));
    return env.resolveNewTarget().bits;
}

pub export fn zrt_with_check(rt: *abi_rt.RtHandle, obj_bits: abi_rt.JsBits, is_empty: u8) callconv(.c) u32 {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const allow_empty_with = !it.strict_mode or
        (it.current_source != null and std.mem.startsWith(u8, it.current_source.?, "#!"));
    if (allow_empty_with and is_empty != 0) {
        const obj: JSValue = .{ .bits = obj_bits };
        if (obj.isNull() or obj.isUndefined()) {
            const err = it.throwError(.type_error, "Cannot convert undefined or null to object", .{});
            return @backingInt(zrtErrCode(err));
        }
        return @backingInt(abi_rt.ErrCode.ok);
    }
    const err = it.throwError(.syntax_error, "Strict mode code may not include a with statement", .{});
    return @backingInt(zrtErrCode(err));
}

fn directEvalInner(it: *Interpreter, env_h: ?*abi_rt.EnvHandle, callee: JSValue, args_ptr: ?[*]const abi_rt.JsBits, args_len: usize) !JSValue {
    const env: *Environment = if (env_h) |eh| @ptrCast(@alignCast(eh)) else it.script_env orelse return error.InvalidArgument;
    if (callee.isFunction()) {
        if (it.eval_fn) |ev| {
            if (callee.asFunction() == ev.asFunction()) {
                if (args_len == 0 or args_ptr == null) return JSValue.UNDEFINED;
                const arg0: JSValue = .{ .bits = args_ptr.?[0] };
                if (!arg0.isString()) return arg0.retain();
                return it.evalSource(env, arg0.asString().value.data);
            }
        }
    }
    if (args_len == 0 or args_ptr == null) {
        return it.callValue(callee, JSValue.UNDEFINED, &.{}, "eval");
    }
    const args: []const JSValue = @as([*]const JSValue, @ptrCast(args_ptr.?))[0..args_len];
    return it.callValue(callee, JSValue.UNDEFINED, args, "eval");
}

pub export fn zrt_direct_eval(rt: *abi_rt.RtHandle, env_h: ?*abi_rt.EnvHandle, callee_bits: abi_rt.JsBits, args_ptr: ?[*]const abi_rt.JsBits, args_len: usize) callconv(.c) abi_rt.CallResult {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const res = directEvalInner(it, env_h, .{ .bits = callee_bits }, args_ptr, args_len) catch |err| {
        return .{ .val = JSValue.UNDEFINED.bits, .err_code = @backingInt(zrtErrCode(err)) };
    };
    return .{ .val = res.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

fn newUpvalueInner(it: *Interpreter, init_val: JSValue) !JSValue {
    const cell = try @import("interpreter_gc.zig").gcNewUpvalueCell(it, init_val);
    const obj = try it.ordinaryObject();
    errdefer obj.deinit();
    const zobj = &obj.asObject().value;
    const ext = try zobj.allocator.create(@import("zobject").NativeExternal);
    ext.* = .{
        .ptr = @ptrCast(cell),
        .type_tag = @import("interpreter_gc.zig").UPVALUE_TYPE_TAG,
        .fin = null,
        .fin_ctx = null,
    };
    zobj.native_external = ext;
    return obj;
}

pub export fn zrt_new_upvalue(rt: *abi_rt.RtHandle, init_val_bits: abi_rt.JsBits) callconv(.c) abi_rt.CallResult {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const res = newUpvalueInner(it, .{ .bits = init_val_bits }) catch |err| {
        return .{ .val = JSValue.UNDEFINED.bits, .err_code = @backingInt(zrtErrCode(err)) };
    };
    return .{ .val = res.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

fn unwrapUpvalueCell(cell_obj_bits: abi_rt.JsBits) ?*@import("interpreter_gc.zig").UpvalueCell {
    const obj: JSValue = .{ .bits = cell_obj_bits };
    if (!obj.isObject()) return null;
    const ext = obj.asObject().value.native_external orelse return null;
    if (ext.type_tag != @import("interpreter_gc.zig").UPVALUE_TYPE_TAG) return null;
    const p = ext.ptr orelse return null;
    return @ptrCast(@alignCast(p));
}

pub export fn zrt_load_upvalue(cell_obj_bits: abi_rt.JsBits) callconv(.c) abi_rt.JsBits {
    const cell = unwrapUpvalueCell(cell_obj_bits) orelse return JSValue.UNDEFINED.bits;
    return cell.val.retain().bits;
}

pub export fn zrt_store_upvalue(rt: *abi_rt.RtHandle, cell_obj_bits: abi_rt.JsBits, new_val_bits: abi_rt.JsBits) callconv(.c) void {
    _ = rt;
    const cell = unwrapUpvalueCell(cell_obj_bits) orelse return;
    const old = cell.val;
    cell.val = (JSValue{ .bits = new_val_bits }).retain();
    old.deinit();
}

pub export fn zrt_clone_upvalue(rt: *abi_rt.RtHandle, cell_obj_bits: abi_rt.JsBits) callconv(.c) abi_rt.CallResult {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const old_cell = unwrapUpvalueCell(cell_obj_bits) orelse {
        return .{ .val = JSValue.UNDEFINED.bits, .err_code = @backingInt(abi_rt.ErrCode.invalid_argument) };
    };
    const res = newUpvalueInner(it, old_cell.val) catch |err| {
        return .{ .val = JSValue.UNDEFINED.bits, .err_code = @backingInt(zrtErrCode(err)) };
    };
    return .{ .val = res.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

pub export fn zrt_push_env_var(
    rt: *abi_rt.RtHandle,
    parent_h: *abi_rt.EnvHandle,
    name_ptr: [*]const u8,
    name_len: usize,
    init_val_bits: abi_rt.JsBits,
    is_const: u8,
    out_env: *?*abi_rt.EnvHandle,
) callconv(.c) u32 {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const parent: *Environment = @ptrCast(@alignCast(parent_h));
    const child_env = it.gcChildEnv(parent) catch |err| return @backingInt(zrtErrCode(err));
    const name = name_ptr[0..name_len];
    if (is_const & 2 != 0) {
        child_env.markTDZ(it.gc_allocator, name) catch |err| return @backingInt(zrtErrCode(err));
    } else {
        const init_val: JSValue = .{ .bits = init_val_bits };
        child_env.define(it.gc_allocator, name, init_val.retain()) catch |err| return @backingInt(zrtErrCode(err));
    }
    if (is_const & 1 != 0) {
        child_env.markConst(it.gc_allocator, name) catch |err| return @backingInt(zrtErrCode(err));
    }
    zrt_env_struct_version_ptr_global().* +%= 1;
    out_env.* = @ptrCast(child_env);
    return @backingInt(abi_rt.ErrCode.ok);
}

pub export fn zrt_pop_env(env_h: *abi_rt.EnvHandle) callconv(.c) ?*abi_rt.EnvHandle {
    const env: *Environment = @ptrCast(@alignCast(env_h));
    zrt_env_struct_version_ptr_global().* +%= 1;
    return if (env.parent) |p| @ptrCast(p) else null;
}

pub export fn zrt_define_class(rt: *abi_rt.RtHandle, env_h: *abi_rt.EnvHandle, class_node_ptr: *anyopaque, name_ptr: ?[*]const u8, name_len: usize) callconv(.c) abi_rt.CallResult {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const env: *Environment = @ptrCast(@alignCast(env_h));
    const cnode = zfunctions.asClassNode(class_node_ptr);
    const prev_pending = it.pending_class_name;
    if (name_ptr) |np| {
        if (name_len > 0) it.pending_class_name = np[0..name_len];
    }
    defer it.pending_class_name = prev_pending;
    const res = @import("interpreter_class.zig").evalClass(it, env, cnode) catch |err| {
        return .{ .val = JSValue.UNDEFINED.bits, .err_code = @backingInt(zrtErrCode(err)) };
    };
    return .{ .val = res.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

pub export fn zrt_define_class_vals(rt: *abi_rt.RtHandle, env_h: *abi_rt.EnvHandle, class_node_ptr: *anyopaque, name_ptr: ?[*]const u8, name_len: usize, vals_arr_bits: abi_rt.JsBits) callconv(.c) abi_rt.CallResult {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const env: *Environment = @ptrCast(@alignCast(env_h));
    const cnode = zfunctions.asClassNode(class_node_ptr);
    const prev_pending = it.pending_class_name;
    if (name_ptr) |np| {
        if (name_len > 0) it.pending_class_name = np[0..name_len];
    }
    defer it.pending_class_name = prev_pending;
    const vals_arr: JSValue = .{ .bits = vals_arr_bits };
    const pre_evaled: []const JSValue = if (vals_arr.isArray()) vals_arr.asArray().value.items.items else &.{};
    const res = @import("interpreter_class.zig").evalClassWithVals(it, env, cnode, pre_evaled) catch |err| {
        return .{ .val = JSValue.UNDEFINED.bits, .err_code = @backingInt(zrtErrCode(err)) };
    };
    return .{ .val = res.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

fn resolveSuperBaseRt(it: *Interpreter, env: *Environment) anyerror!JSValue {
    if (env.resolveThisEnv()) |te| {
        if (!te.this_initialized) {
            return it.throwError(.reference_error, "Must call super constructor in derived class before accessing 'this' or returning from derived constructor", .{});
        }
    }
    if (env.resolveSuperHome()) |home| {
        defer home.deinit();
        const object_builtins = @import("object_builtins.zig");
        return object_builtins.objectGetPrototypeOf(@ptrCast(it), it.gc_allocator, JSValue.UNDEFINED, &.{home});
    }
    return env.resolveSuperProto() orelse
        return it.throwError(.syntax_error, "'super' keyword unexpected here", .{});
}

fn superCallInner(it: *Interpreter, env: *Environment, args_ptr: ?[*]const abi_rt.JsBits, args_len: usize) anyerror!JSValue {
    const iclass = @import("interpreter_class.zig");
    const sctor: JSValue = blk_sctor: {
        if (env.resolvePrivateCtx()) |p| {
            const cctx = interpreter_mod.classCtxFromOpaque(p);
            if (cctx.class_fn_box) |cfb| {
                if (it.proto_refs.get(@intFromPtr(cfb))) |dyn| {
                    break :blk_sctor dyn.retain();
                }
            }
        }
        break :blk_sctor env.resolveSuperCtor() orelse
            return it.throwError(.syntax_error, "'super' keyword unexpected here", .{});
    };
    defer sctor.deinit();
    const args: []const JSValue = if (args_len > 0 and args_ptr != null)
        @as([*]const JSValue, @ptrCast(args_ptr.?))[0..args_len]
    else
        &.{};
    if (!it.isConstructor(sctor)) {
        return it.throwError(.type_error, "Super constructor is not a constructor", .{});
    }
    const prev_target = it.construct_target;
    const prev_new_target = it.construct_new_target;
    const cur_nt = env.resolveNewTarget();
    defer cur_nt.deinit();
    it.construct_target = if (sctor.isFunction()) sctor.asFunction().value.ctx else null;
    it.construct_new_target = cur_nt.retain();
    defer {
        it.construct_target = prev_target;
        if (it.construct_new_target) |nt| nt.deinit();
        it.construct_new_target = prev_new_target;
    }
    const this_env = env.resolveThisEnv();
    const this_v = if (this_env) |te| (te.this_value orelse JSValue.UNDEFINED).retain() else env.resolveThis();
    defer this_v.deinit();
    const result = if (sctor.isFunction())
        try it.invokeFunctionAlloc(sctor, it.gc_allocator, this_v, args)
    else
        try it.constructValue(sctor, args, "super");
    if (this_env) |te| {
        if (te.this_initialized) {
            result.deinit();
            return it.throwError(.reference_error, "Super constructor may only be called once", .{});
        }
        const sctor_is_js = sctor.isProxy() or (sctor.isFunction() and (sctor.asFunction().value.call == iclass.closureCall or sctor.asFunction().value.call == iclass.classConstructorCall));
        const should_adopt = (sctor_is_js and @import("builtin_helpers.zig").isObjectLike(result)) or
            result.isFunction() or result.isArray() or result.isRegex() or
            (result.isTemporal() and it.temporal_protos.contains(@intFromPtr(result.asTemporal()))) or
            result.isTypedArray() or result.isArrayBuffer() or result.isDataView() or result.isSet() or result.isMap() or
            result.isPromise() or result.isDate();
        if (should_adopt) {
            if ((result.isFunction() or result.isArray() or result.isRegex() or result.isPromise() or result.isDate()) and this_v.isObject()) {
                if (this_v.asObject().value.getPrototype()) |pp| {
                    const Box = @TypeOf(this_v.asObject().*);
                    const box: *Box = @fieldParentPtr("value", pp);
                    try it.setOwnedPrototype(result, JSValue.fromObject(box));
                }
            }
            if (te.this_value) |previous| previous.deinit();
            te.this_value = result.retain();
            if (it.adopted_super_this) |previous| previous.deinit();
            it.adopted_super_this = result.retain();
        }
        te.this_initialized = true;
        if (te.parent) |tp| {
            if (tp.super_ctor != null and !tp.this_initialized) {
                if (should_adopt) {
                    if (tp.this_value) |prev_tp| prev_tp.deinit();
                    tp.this_value = result.retain();
                }
                tp.this_initialized = true;
            }
        }
    }
    if (it.pending_field_init) |p| {
        it.pending_field_init = null;
        const pc: *interpreter_mod.ClassCtx = @ptrCast(@alignCast(p));
        const this_v2 = if (this_env) |te| (te.this_value orelse JSValue.UNDEFINED).retain() else env.resolveThis();
        defer this_v2.deinit();
        try it.runInstanceFields(pc, this_v2);
    }
    if (this_env) |te| {
        if (!zvalue.equality.strictEquals(result, this_v)) result.deinit();
        return (te.this_value orelse JSValue.UNDEFINED).retain();
    }
    return result;
}

pub export fn zrt_super_call(rt: *abi_rt.RtHandle, env_h: *abi_rt.EnvHandle, args_ptr: ?[*]const abi_rt.JsBits, args_len: usize) callconv(.c) abi_rt.CallResult {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const env: *Environment = @ptrCast(@alignCast(env_h));
    const res = superCallInner(it, env, args_ptr, args_len) catch |err| {
        return .{ .val = JSValue.UNDEFINED.bits, .err_code = @backingInt(zrtErrCode(err)) };
    };
    return .{ .val = res.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

pub export fn zrt_super_get_prop(rt: *abi_rt.RtHandle, env_h: *abi_rt.EnvHandle, key_bits: abi_rt.JsBits) callconv(.c) abi_rt.CallResult {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const env: *Environment = @ptrCast(@alignCast(env_h));
    const sproto = resolveSuperBaseRt(it, env) catch |err| {
        return .{ .val = JSValue.UNDEFINED.bits, .err_code = @backingInt(zrtErrCode(err)) };
    };
    defer sproto.deinit();
    const key = it.encodeKey(.{ .bits = key_bits }) catch |err| {
        return .{ .val = JSValue.UNDEFINED.bits, .err_code = @backingInt(zrtErrCode(err)) };
    };
    defer it.gc_allocator.free(key);
    const this_v = env.resolveThis();
    defer this_v.deinit();
    if (sproto.isNull() or sproto.isUndefined()) {
        const err = it.throwError(.type_error, "Cannot read properties of null (reading '{s}')", .{key});
        return .{ .val = JSValue.UNDEFINED.bits, .err_code = @backingInt(zrtErrCode(err)) };
    }
    const prev_cnt = it.construct_new_target;
    const prev_pcnt = it.pending_call_new_target;
    it.construct_new_target = null;
    it.pending_call_new_target = null;
    defer {
        it.construct_new_target = prev_cnt;
        it.pending_call_new_target = prev_pcnt;
    }
    const res = it.getPropertyWithReceiver(sproto, key, this_v) catch |err| {
        return .{ .val = JSValue.UNDEFINED.bits, .err_code = @backingInt(zrtErrCode(err)) };
    };
    return .{ .val = res.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

pub export fn zrt_super_set_prop(rt: *abi_rt.RtHandle, env_h: *abi_rt.EnvHandle, key_bits: abi_rt.JsBits, val_bits: abi_rt.JsBits, strict: u8) callconv(.c) u32 {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const env: *Environment = @ptrCast(@alignCast(env_h));
    const sproto = resolveSuperBaseRt(it, env) catch |err| {
        return @backingInt(zrtErrCode(err));
    };
    defer sproto.deinit();
    const key = it.encodeKey(.{ .bits = key_bits }) catch |err| {
        return @backingInt(zrtErrCode(err));
    };
    defer it.gc_allocator.free(key);
    const this_v = env.resolveThis();
    defer this_v.deinit();
    if (sproto.isNull() or sproto.isUndefined()) {
        const err = it.throwError(.type_error, "Cannot set properties of null (setting '{s}')", .{key});
        return @backingInt(zrtErrCode(err));
    }
    const prev_cnt = it.construct_new_target;
    const prev_pcnt = it.pending_call_new_target;
    it.construct_new_target = null;
    it.pending_call_new_target = null;
    defer {
        it.construct_new_target = prev_cnt;
        it.pending_call_new_target = prev_pcnt;
    }
    const ok = it.setPropertyWithReceiver(sproto, key, .{ .bits = val_bits }, this_v) catch |err| {
        return @backingInt(zrtErrCode(err));
    };
    if (!ok and strict != 0) {
        const err = it.throwError(.type_error, "Cannot assign to read only property '{s}'", .{key});
        return @backingInt(zrtErrCode(err));
    }
    return @backingInt(abi_rt.ErrCode.ok);
}

pub export fn zrt_get_private(rt: *abi_rt.RtHandle, env_h: *abi_rt.EnvHandle, obj_bits: abi_rt.JsBits, name_ptr: [*]const u8, name_len: usize) callconv(.c) abi_rt.CallResult {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const env: *Environment = @ptrCast(@alignCast(env_h));
    const res = @import("interpreter_class.zig").privateGet(it, env, .{ .bits = obj_bits }, name_ptr[0..name_len]) catch |err| {
        return .{ .val = JSValue.UNDEFINED.bits, .err_code = @backingInt(zrtErrCode(err)) };
    };
    return .{ .val = res.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

pub export fn zrt_set_private(rt: *abi_rt.RtHandle, env_h: *abi_rt.EnvHandle, obj_bits: abi_rt.JsBits, name_ptr: [*]const u8, name_len: usize, val_bits: abi_rt.JsBits) callconv(.c) u32 {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const env: *Environment = @ptrCast(@alignCast(env_h));
    @import("interpreter_class.zig").privateSet(it, env, .{ .bits = obj_bits }, name_ptr[0..name_len], .{ .bits = val_bits }) catch |err| {
        return @backingInt(zrtErrCode(err));
    };
    return @backingInt(abi_rt.ErrCode.ok);
}

pub export fn zrt_in_private(rt: *abi_rt.RtHandle, env_h: *abi_rt.EnvHandle, obj_bits: abi_rt.JsBits, name_ptr: [*]const u8, name_len: usize) callconv(.c) abi_rt.CallResult {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const env: *Environment = @ptrCast(@alignCast(env_h));
    const found = @import("interpreter_class.zig").privateHas(it, env, .{ .bits = obj_bits }, name_ptr[0..name_len]) catch |err| {
        return .{ .val = JSValue.UNDEFINED.bits, .err_code = @backingInt(zrtErrCode(err)) };
    };
    return .{ .val = JSValue.fromBool(found).bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

fn newVmGenInner(it: *Interpreter, reg_count: usize, env_h: ?*abi_rt.EnvHandle, this_bits: abi_rt.JsBits, code_block_ptr: ?*anyopaque, is_async: bool) !JSValue {
    const gc = @import("interpreter_gc.zig");
    const env: ?*Environment = if (env_h) |eh| @ptrCast(@alignCast(eh)) else null;
    const f = try gc.gcNewVmGenFrame(it, reg_count, env, .{ .bits = this_bits }, code_block_ptr, is_async);
    const obj = try it.ordinaryObject();
    errdefer obj.deinit();
    const zobj = &obj.asObject().value;
    const ext = try zobj.allocator.create(@import("zobject").NativeExternal);
    ext.* = .{
        .ptr = @ptrCast(f),
        .type_tag = gc.VM_GEN_TYPE_TAG,
        .fin = null,
        .fin_ctx = null,
    };
    zobj.native_external = ext;
    return obj;
}

fn unwrapVmGenFrame(gen_obj_bits: abi_rt.JsBits) ?*@import("interpreter_gc.zig").VmGeneratorFrame {
    const obj: JSValue = .{ .bits = gen_obj_bits };
    if (!obj.isObject()) return null;
    const ext = obj.asObject().value.native_external orelse return null;
    if (ext.type_tag != @import("interpreter_gc.zig").VM_GEN_TYPE_TAG) return null;
    const p = ext.ptr orelse return null;
    return @ptrCast(@alignCast(p));
}

pub export fn zrt_vm_gen_new(rt: *abi_rt.RtHandle, reg_count: usize, env_h: ?*abi_rt.EnvHandle, this_bits: abi_rt.JsBits, code_block_ptr: ?*anyopaque, is_async: u8) callconv(.c) abi_rt.CallResult {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const res = newVmGenInner(it, reg_count, env_h, this_bits, code_block_ptr, is_async != 0) catch |err| {
        return .{ .val = JSValue.UNDEFINED.bits, .err_code = @backingInt(zrtErrCode(err)) };
    };
    return .{ .val = res.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

pub export fn zrt_vm_gen_save(
    gen_obj_bits: abi_rt.JsBits,
    pc: u32,
    state: u8,
    pending_bits: abi_rt.JsBits,
    env_h: ?*abi_rt.EnvHandle,
    dst_reg: u16,
    env_depth: u8,
    regs_ptr: ?[*]const abi_rt.JsBits,
    regs_len: usize,
) callconv(.c) u32 {
    const f = unwrapVmGenFrame(gen_obj_bits) orelse return @backingInt(abi_rt.ErrCode.invalid_argument);
    f.pc = pc;
    f.dst_reg = dst_reg;
    f.env_depth = env_depth;
    f.env = if (env_h) |eh| @ptrCast(@alignCast(eh)) else null;
    f.state = @fromBackingInt(state);
    const old_pending = f.pending_val;
    f.pending_val = (JSValue{ .bits = pending_bits }).retain();
    old_pending.deinit();
    if (regs_len > 0 and regs_ptr != null) {
        const count = @min(regs_len, f.regs.len);
        const src = regs_ptr.?[0..count];
        for (src, 0..) |rb, i| {
            const old_r = f.regs[i];
            f.regs[i] = (JSValue{ .bits = rb }).retain();
            old_r.deinit();
        }
    }
    return @backingInt(abi_rt.ErrCode.ok);
}

pub export fn zrt_vm_gen_load(
    gen_obj_bits: abi_rt.JsBits,
    out_pc: *u32,
    out_state: *u8,
    out_pending_bits: *abi_rt.JsBits,
    out_this_bits: *abi_rt.JsBits,
    out_env: *?*abi_rt.EnvHandle,
    out_dst_reg: *u16,
    out_env_depth: *u8,
    regs_ptr: ?[*]abi_rt.JsBits,
    regs_len: usize,
) callconv(.c) u32 {
    const f = unwrapVmGenFrame(gen_obj_bits) orelse return @backingInt(abi_rt.ErrCode.invalid_argument);
    out_pc.* = f.pc;
    out_state.* = @backingInt(f.state);
    out_pending_bits.* = f.pending_val.retain().bits;
    out_this_bits.* = f.this_value.retain().bits;
    out_env.* = if (f.env) |e| @ptrCast(e) else null;
    out_dst_reg.* = f.dst_reg;
    out_env_depth.* = f.env_depth;
    if (regs_len > 0 and regs_ptr != null) {
        const count = @min(regs_len, f.regs.len);
        const dst = regs_ptr.?[0..count];
        for (0..count) |i| {
            dst[i] = f.regs[i].retain().bits;
        }
    }
    return @backingInt(abi_rt.ErrCode.ok);
}

fn finishAsyncVmCtx(ctx: *@import("interpreter_gc.zig").AsyncVmCtx) void {
    if (ctx.settled) return;
    ctx.settled = true;
    const old_gen = ctx.gen_obj;
    const old_p = ctx.promise;
    ctx.gen_obj = JSValue.UNDEFINED;
    ctx.promise = JSValue.UNDEFINED;
    old_gen.deinit();
    old_p.deinit();
    if (ctx.owns_block) {
        ctx.owns_block = false;
        abi_rt.zvm_block_deinit(ctx.interp.gcZIntAlloc(), @constCast(ctx.block));
    }
}

fn asyncVmOnFulfilled(ctx_ptr: *anyopaque, _: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const ctx: *@import("interpreter_gc.zig").AsyncVmCtx = @ptrCast(@alignCast(ctx_ptr));
    const v = if (args.len > 0) args[0] else JSValue.UNDEFINED;
    try stepAsyncVm(ctx, 0, v);
    return JSValue.UNDEFINED;
}

fn asyncVmOnRejected(ctx_ptr: *anyopaque, _: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const ctx: *@import("interpreter_gc.zig").AsyncVmCtx = @ptrCast(@alignCast(ctx_ptr));
    const reason = if (args.len > 0) args[0] else JSValue.UNDEFINED;
    try stepAsyncVm(ctx, 1, reason);
    return JSValue.UNDEFINED;
}

fn stepAsyncVm(ctx: *@import("interpreter_gc.zig").AsyncVmCtx, resume_kind: u8, sent_val: JSValue) anyerror!void {
    if (ctx.settled) return;
    const self = ctx.interp;
    const za = self.gcZIntAlloc();
    var out_status: u8 = 0;
    const cr = abi_rt.zvm_resume_generator(za, ctx.gen_obj.bits, ctx.block, resume_kind, sent_val.bits, @ptrCast(self), &out_status);
    if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) {
        const err_code: abi_rt.ErrCode = @fromBackingInt(cr.err_code);
        if (err_code == .js_throw or out_status == 2) {
            const ex = self.pending_exception orelse JSValue.UNDEFINED;
            self.pending_exception = null;
            defer ex.deinit();
            const p = ctx.promise.retain();
            defer p.deinit();
            finishAsyncVmCtx(ctx);
            try self.rejectPromiseValue(p, ex);
            return;
        }
        finishAsyncVmCtx(ctx);
        return switch (err_code) {
            .out_of_memory => error.OutOfMemory,
            .not_implemented => error.NotImplemented,
            .stack_overflow => error.StackOverflow,
            else => error.UnsupportedOpcode,
        };
    }
    const res_val: JSValue = .{ .bits = cr.val };
    defer res_val.deinit();
    if (out_status == 0) {
        const p = ctx.promise.retain();
        defer p.deinit();
        finishAsyncVmCtx(ctx);
        try self.resolvePromise(p, res_val);
        return;
    }
    if (out_status == 2) {
        const ex = self.pending_exception orelse res_val;
        self.pending_exception = null;
        const p = ctx.promise.retain();
        defer p.deinit();
        finishAsyncVmCtx(ctx);
        try self.rejectPromiseValue(p, ex);
        return;
    }
    if (out_status != 4) {
        finishAsyncVmCtx(ctx);
        return error.UnsupportedOpcode;
    }
    // Suspended at `await`: PromiseResolve(res_val) and subscribe reactions.
    const is_native_promise = if (res_val.isPromise()) blk: {
        const ctor_prop = self.getProperty(res_val, "constructor") catch |err0| {
            const err = self.throwIfGap(err0);
            if (err == error.JsThrow) {
                const ex = self.pending_exception orelse JSValue.UNDEFINED;
                self.pending_exception = null;
                defer ex.deinit();
                try stepAsyncVm(ctx, 1, ex);
                return;
            }
            finishAsyncVmCtx(ctx);
            return err;
        };
        defer ctor_prop.deinit();
        break :blk builtins.isPromiseConstructor(ctor_prop);
    } else false;
    const awaited_p = if (is_native_promise)
        res_val.retain()
    else blk: {
        const fresh = try self.gcNewPromise();
        try self.resolvePromise(fresh, res_val);
        break :blk fresh;
    };
    defer awaited_p.deinit();
    const on_f = try self.gcNewFunction(.{ .ctx = ctx, .name = "", .call = asyncVmOnFulfilled });
    defer on_f.deinit();
    const on_r = try self.gcNewFunction(.{ .ctx = ctx, .name = "", .call = asyncVmOnRejected });
    defer on_r.deinit();
    try self.subscribePromise(awaited_p, on_f, on_r, null);
}

pub export fn zrt_vm_gen_args(
    gen_obj_bits: abi_rt.JsBits,
    out_ptr: *?[*]const abi_rt.JsBits,
    out_len: *usize,
) callconv(.c) u32 {
    const f = unwrapVmGenFrame(gen_obj_bits) orelse {
        out_ptr.* = null;
        out_len.* = 0;
        return @backingInt(abi_rt.ErrCode.invalid_argument);
    };
    if (f.args.len > 0) {
        out_ptr.* = @ptrCast(f.args.ptr);
        out_len.* = f.args.len;
    } else {
        out_ptr.* = null;
        out_len.* = 0;
    }
    return @backingInt(abi_rt.ErrCode.ok);
}

fn storeVmGenArgs(self: *Interpreter, gen_obj: JSValue, args: []const JSValue) !void {
    if (args.len == 0) return;
    const f = unwrapVmGenFrame(gen_obj.bits) orelse return;
    const copy = try self.gc_allocator.alloc(JSValue, args.len);
    for (args, 0..) |a, i| copy[i] = a.retain();
    if (f.args.len > 0) {
        for (f.args) |a| a.deinit();
        self.gc_allocator.free(f.args);
    }
    f.args = copy;
}

fn genHasComplexParams(fnode: *zfunctions.FunctionNode) bool {
    if (fnode.params.rest != null) return true;
    for (fnode.params.items) |p| {
        if (p.default != null or p.pattern.* != .identifier) return true;
    }
    return false;
}

fn runGeneratorPrologueBytecode(self: *Interpreter, gen_obj: JSValue, cb: *const abi_rt.VmBlockHandle) anyerror!void {
    const za = self.gcZIntAlloc();
    var out_status: u8 = 0;
    const cr = abi_rt.zvm_resume_generator(za, gen_obj.bits, cb, 0, JSValue.UNDEFINED.bits, @ptrCast(self), &out_status);
    if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) {
        return switch (@as(abi_rt.ErrCode, @fromBackingInt(cr.err_code))) {
            .js_throw => error.JsThrow,
            .out_of_memory => error.OutOfMemory,
            .not_implemented => error.NotImplemented,
            .stack_overflow => error.StackOverflow,
            else => error.UnsupportedOpcode,
        };
    }
    const res_val: JSValue = .{ .bits = cr.val };
    defer res_val.deinit();
    if (unwrapVmGenFrame(gen_obj.bits)) |f| {
        if (out_status == 1) {
            f.state = .suspended_start;
        }
    }
}

fn prepareBytecodeClassEnv(
    self: *Interpreter,
    closure_env: *Environment,
    this_value: ?JSValue,
    actual_this: JSValue,
    super_proto: ?JSValue,
    private_ctx: ?*anyopaque,
    home_object: ?JSValue,
) !*Environment {
    const has_class_ctx = private_ctx != null or super_proto != null or home_object != null or closure_env.resolvePrivateCtx() != null;
    if (!has_class_ctx) return closure_env;
    const ce = try self.gcChildEnv(closure_env);
    ce.escaping = true;
    if (this_value != null) {
        ce.this_value = actual_this.retain();
        ce.new_target = (self.pending_call_new_target orelse JSValue.UNDEFINED).retain();
    }
    if (super_proto) |sp| ce.super_proto = sp.retain();
    if (private_ctx) |pc| ce.private_ctx = pc;
    if (home_object) |ho| ce.home_object = ho.retain();
    return ce;
}

pub fn runAsyncFunctionBytecode(
    self: *Interpreter,
    fnode: *zfunctions.FunctionNode,
    closure_env: *Environment,
    this_value: ?JSValue,
    super_proto: ?JSValue,
    private_ctx: ?*anyopaque,
    args: []const JSValue,
    home_object: ?JSValue,
) anyerror!?JSValue {
    if (!self.compile_options.use_bytecode_vm) return null;
    if (fnode.is_generator) return null;
    const iclass = @import("interpreter_class.zig");
    const cb = iclass.getOrCompileBytecode(self, fnode) orelse return null;
    var resolved_this = false;
    const actual_this = if (this_value) |tv| tv else blk: {
        resolved_this = true;
        break :blk closure_env.resolveThis();
    };
    defer if (resolved_this) actual_this.deinit();
    const vm_env = try prepareBytecodeClassEnv(self, closure_env, this_value, actual_this, super_proto, private_ctx, home_object);
    const reg_count: usize = abi_rt.zvm_block_register_count(cb);
    const p = try self.gcNewPromise();
    errdefer p.deinit();
    const gen_obj = try newVmGenInner(self, reg_count, @ptrCast(vm_env), actual_this.bits, @ptrCast(@constCast(cb)), true);
    defer gen_obj.deinit();
    try storeVmGenArgs(self, gen_obj, args);
    const init_n = @min(args.len, reg_count);
    if (init_n > 0) {
        const regs_bits: [*]const abi_rt.JsBits = @ptrCast(args.ptr);
        const save_ec = zrt_vm_gen_save(gen_obj.bits, 0, 0, JSValue.UNDEFINED.bits, @ptrCast(vm_env), 0, 0, regs_bits, init_n);
        if (save_ec != @backingInt(abi_rt.ErrCode.ok)) return error.OutOfMemory;
    }
    const gc = @import("interpreter_gc.zig");
    const ctx = try gc.gcNewAsyncVmCtx(self, gen_obj, p, cb);
    try stepAsyncVm(ctx, 0, JSValue.UNDEFINED);
    return p;
}

pub export fn zrt_add_disposable(rt: *abi_rt.RtHandle, env_h: *abi_rt.EnvHandle, val_bits: abi_rt.JsBits, is_async: u8) callconv(.c) u32 {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const env: *Environment = @ptrCast(@alignCast(env_h));
    const stmt = @import("interpreter_stmt.zig");
    stmt.addDisposableResource(it, env, .{ .bits = val_bits }, is_async != 0) catch |err| {
        return @backingInt(zrtErrCode(err));
    };
    return @backingInt(abi_rt.ErrCode.ok);
}

pub export fn zrt_dispose_scope(rt: *abi_rt.RtHandle, env_h: *abi_rt.EnvHandle, has_throw: u8, thrown_bits: abi_rt.JsBits, out_thrown_bits: *abi_rt.JsBits) callconv(.c) u32 {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const env: *Environment = @ptrCast(@alignCast(env_h));
    const stmt = @import("interpreter_stmt.zig");
    const init_outcome: stmt.Outcome = if (has_throw != 0)
        .{ .thrown = (JSValue{ .bits = thrown_bits }).retain() }
    else
        .{ .completion = .{ .type = .normal, .value = JSValue.UNDEFINED } };
    const comp = stmt.disposeResources(it, env, init_outcome) catch |err| {
        if (err == error.JsThrow) {
            if (it.pending_exception) |pe| {
                it.pending_exception = null;
                out_thrown_bits.* = pe.bits;
            } else {
                out_thrown_bits.* = JSValue.UNDEFINED.bits;
            }
            return @backingInt(abi_rt.ErrCode.js_throw);
        }
        return @backingInt(zrtErrCode(err));
    };
    comp.value.deinit();
    out_thrown_bits.* = JSValue.UNDEFINED.bits;
    return @backingInt(abi_rt.ErrCode.ok);
}

fn recordAsyncDisposeError(ctx: *@import("interpreter_gc.zig").AsyncDisposeCtx, caught: JSValue) anyerror!void {
    const self = ctx.interp;
    if (ctx.has_err) {
        const error_builtins = @import("error_builtins.zig");
        const prev = ctx.err_val;
        const sup = error_builtins.newSuppressedError(self, caught, prev, "An error was suppressed during disposal") catch |alloc_err| {
            caught.deinit();
            return alloc_err;
        };
        caught.deinit();
        prev.deinit();
        ctx.err_val = sup;
    } else {
        ctx.has_err = true;
        ctx.err_val = caught;
    }
}

fn finishAsyncDisposeCtx(ctx: *@import("interpreter_gc.zig").AsyncDisposeCtx) void {
    if (ctx.settled) return;
    ctx.settled = true;
    const old_p = ctx.promise;
    const old_e = ctx.err_val;
    ctx.promise = JSValue.UNDEFINED;
    ctx.err_val = JSValue.UNDEFINED;
    ctx.has_err = false;
    for (ctx.items.items) |entry| {
        entry.value.deinit();
        entry.method.deinit();
    }
    ctx.items.clearRetainingCapacity();
    old_p.deinit();
    old_e.deinit();
}

fn asyncDisposeOnFulfilled(ctx_ptr: *anyopaque, _: Allocator, _: JSValue, _: []const JSValue) anyerror!JSValue {
    const ctx: *@import("interpreter_gc.zig").AsyncDisposeCtx = @ptrCast(@alignCast(ctx_ptr));
    try stepAsyncDispose(ctx);
    return JSValue.UNDEFINED;
}

fn asyncDisposeOnRejected(ctx_ptr: *anyopaque, _: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const ctx: *@import("interpreter_gc.zig").AsyncDisposeCtx = @ptrCast(@alignCast(ctx_ptr));
    const reason = if (args.len > 0) args[0].retain() else JSValue.UNDEFINED;
    try recordAsyncDisposeError(ctx, reason);
    try stepAsyncDispose(ctx);
    return JSValue.UNDEFINED;
}

fn subscribeAsyncDisposeValue(ctx: *@import("interpreter_gc.zig").AsyncDisposeCtx, val: JSValue) anyerror!void {
    const self = ctx.interp;
    const is_native_promise = if (val.isPromise()) blk: {
        const ctor_prop = self.getProperty(val, "constructor") catch |err0| {
            const err = self.throwIfGap(err0);
            if (err == error.JsThrow) {
                const caught = self.pending_exception orelse JSValue.UNDEFINED;
                self.pending_exception = null;
                try recordAsyncDisposeError(ctx, caught);
                try stepAsyncDispose(ctx);
                return;
            }
            return err;
        };
        defer ctor_prop.deinit();
        break :blk builtins.isPromiseConstructor(ctor_prop);
    } else false;
    const awaited_p = if (is_native_promise)
        val.retain()
    else blk: {
        const fresh = try self.gcNewPromise();
        try self.resolvePromise(fresh, val);
        break :blk fresh;
    };
    defer awaited_p.deinit();
    const on_f = try self.gcNewFunction(.{ .ctx = ctx, .name = "", .call = asyncDisposeOnFulfilled });
    defer on_f.deinit();
    const on_r = try self.gcNewFunction(.{ .ctx = ctx, .name = "", .call = asyncDisposeOnRejected });
    defer on_r.deinit();
    try self.subscribePromise(awaited_p, on_f, on_r, null);
}

fn stepAsyncDispose(ctx: *@import("interpreter_gc.zig").AsyncDisposeCtx) anyerror!void {
    if (ctx.settled) return;
    const self = ctx.interp;
    while (ctx.items.pop()) |entry| {
        defer {
            entry.value.deinit();
            entry.method.deinit();
        }
        switch (entry.hint) {
            .dummy => {
                ctx.needs_await = true;
            },
            .sync => {
                const call_res = self.callValue(entry.method, entry.value, &.{}, "dispose");
                if (call_res) |r| {
                    r.deinit();
                } else |err0| {
                    const err = self.throwIfGap(err0);
                    if (err != error.JsThrow) {
                        finishAsyncDisposeCtx(ctx);
                        return err;
                    }
                    const caught = self.pending_exception orelse JSValue.UNDEFINED;
                    self.pending_exception = null;
                    try recordAsyncDisposeError(ctx, caught);
                }
            },
            .sync_fallback => {
                ctx.needs_await = true;
                const call_res = self.callValue(entry.method, entry.value, &.{}, "dispose");
                if (call_res) |r| {
                    r.deinit();
                    ctx.has_awaited = true;
                    try subscribeAsyncDisposeValue(ctx, JSValue.UNDEFINED);
                    return;
                } else |err0| {
                    const err = self.throwIfGap(err0);
                    if (err != error.JsThrow) {
                        finishAsyncDisposeCtx(ctx);
                        return err;
                    }
                    const caught = self.pending_exception orelse JSValue.UNDEFINED;
                    self.pending_exception = null;
                    try recordAsyncDisposeError(ctx, caught);
                }
            },
            .async_method => {
                ctx.needs_await = true;
                const call_res = self.callValue(entry.method, entry.value, &.{}, "asyncDispose");
                if (call_res) |r| {
                    defer r.deinit();
                    ctx.has_awaited = true;
                    try subscribeAsyncDisposeValue(ctx, r);
                    return;
                } else |err0| {
                    const err = self.throwIfGap(err0);
                    if (err != error.JsThrow) {
                        finishAsyncDisposeCtx(ctx);
                        return err;
                    }
                    const caught = self.pending_exception orelse JSValue.UNDEFINED;
                    self.pending_exception = null;
                    try recordAsyncDisposeError(ctx, caught);
                }
            },
        }
    }
    if (ctx.needs_await and !ctx.has_awaited) {
        ctx.has_awaited = true;
        try subscribeAsyncDisposeValue(ctx, JSValue.UNDEFINED);
        return;
    }
    const p = ctx.promise.retain();
    defer p.deinit();
    const had_err = ctx.has_err;
    const final_err = if (had_err) ctx.err_val.retain() else JSValue.UNDEFINED;
    defer if (had_err) final_err.deinit();
    finishAsyncDisposeCtx(ctx);
    if (had_err) {
        try self.rejectPromiseValue(p, final_err);
    } else {
        try self.resolvePromise(p, JSValue.UNDEFINED);
    }
}

fn disposeScopeAsyncInner(it: *Interpreter, env: *Environment, has_throw: bool, thrown_val: JSValue) !JSValue {
    if (env.disposables.items.len == 0) {
        if (has_throw) return it.throwValue(thrown_val.retain());
        return JSValue.UNDEFINED;
    }
    const gc = @import("interpreter_gc.zig");
    const p = try it.gcNewPromise();
    errdefer p.deinit();
    // Detach disposables synchronously so the scope stack is empty immediately.
    const items = env.disposables;
    env.disposables = .empty;
    const ctx = try gc.gcNewAsyncDisposeCtx(it, p, has_throw, thrown_val, items);
    try stepAsyncDispose(ctx);
    return p;
}

pub export fn zrt_dispose_scope_async(rt: *abi_rt.RtHandle, env_h: *abi_rt.EnvHandle, has_throw: u8, thrown_bits: abi_rt.JsBits) callconv(.c) abi_rt.CallResult {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const env: *Environment = @ptrCast(@alignCast(env_h));
    const res = disposeScopeAsyncInner(it, env, has_throw != 0, .{ .bits = thrown_bits }) catch |err| {
        return .{ .val = JSValue.UNDEFINED.bits, .err_code = @backingInt(zrtErrCode(err)) };
    };
    return .{ .val = res.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

pub export fn zrt_eval_import_meta(rt: *abi_rt.RtHandle, env_h: *abi_rt.EnvHandle) callconv(.c) abi_rt.CallResult {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const env: *Environment = @ptrCast(@alignCast(env_h));
    const res = @import("interpreter_module.zig").evalImportMeta(it, env) catch |err| {
        return .{ .val = JSValue.UNDEFINED.bits, .err_code = @backingInt(zrtErrCode(err)) };
    };
    return .{ .val = res.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

pub export fn zrt_eval_import_call(rt: *abi_rt.RtHandle, env_h: *abi_rt.EnvHandle, spec_bits: abi_rt.JsBits, opts_bits: abi_rt.JsBits, phase_raw: u8) callconv(.c) abi_rt.CallResult {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const env: *Environment = @ptrCast(@alignCast(env_h));
    const phase: zparser.ImportPhase = switch (phase_raw) {
        0 => .evaluation,
        1 => .defer_phase,
        2 => .source,
        else => return .{ .val = JSValue.UNDEFINED.bits, .err_code = @backingInt(abi_rt.ErrCode.invalid_argument) },
    };
    const res = @import("interpreter_module.zig").evalImportCallValues(it, env, .{ .bits = spec_bits }, .{ .bits = opts_bits }, phase) catch |err| {
        return .{ .val = JSValue.UNDEFINED.bits, .err_code = @backingInt(zrtErrCode(err)) };
    };
    return .{ .val = res.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

pub export fn zrt_enter_fn_realm(rt: *abi_rt.RtHandle, fn_bits: abi_rt.JsBits) callconv(.c) ?*anyopaque {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const fn_val: JSValue = .{ .bits = fn_bits };
    const target_realm = if (fn_val.isFunction()) it.fnRealm(fn_val) else return null;
    const prev = it.switchRealm(target_realm);
    return if (prev) |p| @ptrCast(p) else null;
}

pub export fn zrt_restore_realm(rt: *abi_rt.RtHandle, prev_realm: ?*anyopaque) callconv(.c) void {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    const prev: ?*interpreter_mod.Realm = if (prev_realm) |p| @ptrCast(@alignCast(p)) else null;
    it.restoreRealm(prev);
}

pub export fn zrt_vm_roots_push(rt: *abi_rt.RtHandle, node: *abi_rt.ZvmActiveRoots) callconv(.c) void {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    node.prev = it.vm_roots_head;
    it.vm_roots_head = node;
}

pub export fn zrt_vm_roots_pop(rt: *abi_rt.RtHandle, node: *abi_rt.ZvmActiveRoots) callconv(.c) void {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    if (it.vm_roots_head == node) {
        it.vm_roots_head = node.prev;
    } else {
        var cur = it.vm_roots_head;
        while (cur) |c| : (cur = c.prev) {
            if (c.prev == node) {
                c.prev = node.prev;
                break;
            }
        }
    }
    node.prev = null;
}

fn numericStepInner(it: *Interpreter, raw_val: JSValue, is_inc: bool, out_old: *JSValue) !JSValue {
    const prim = try it.toPrimitive(raw_val, .number);
    if (prim.isBigInt()) {
        out_old.* = prim;
        const one = try it.gcNewBigInt("1");
        defer one.deinit();
        const op: abi_rt.ZrtBinOp = if (is_inc) .add else .sub;
        const cr = zrt_eval_binary_op(@ptrCast(it), op, prim.bits, one.bits);
        if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) return error.JsThrow;
        return .{ .bits = cr.val };
    }
    defer prim.deinit();
    const num = try @import("coercion.zig").toNumber(prim);
    out_old.* = JSValue.fromNumber(num);
    return JSValue.fromNumber(if (is_inc) num + 1.0 else num - 1.0);
}

pub export fn zrt_numeric_step(rt: *abi_rt.RtHandle, val_bits: abi_rt.JsBits, is_inc: u8, out_old_bits: *abi_rt.JsBits) callconv(.c) abi_rt.CallResult {
    const it: *Interpreter = @ptrCast(@alignCast(rt));
    var old_val: JSValue = JSValue.UNDEFINED;
    const new_val = numericStepInner(it, .{ .bits = val_bits }, is_inc != 0, &old_val) catch |err| {
        return .{ .val = JSValue.UNDEFINED.bits, .err_code = @backingInt(zrtErrCode(err)) };
    };
    out_old_bits.* = old_val.bits;
    return .{ .val = new_val.bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
}

pub export fn zrt_env_resolve_this(env_h: ?*abi_rt.EnvHandle) callconv(.c) abi_rt.JsBits {
    var cur: ?*Environment = if (env_h) |h| @ptrCast(@alignCast(h)) else null;
    while (cur) |e| : (cur = e.parent) {
        if (e.this_value) |v| {
            if (!e.this_initialized) return TDZ_THIS_BITS;
            return v.bits;
        }
    }
    return JSValue.UNDEFINED.bits;
}

pub export fn zrt_global_object_box_ptr(rt: *const abi_rt.RtHandle) callconv(.c) usize {
    const it: *const Interpreter = @ptrCast(@alignCast(rt));
    const go = it.global_object orelse return 0;
    return if (go.isObject()) @intFromPtr(go.asObject()) else 0;
}

/// Populates `JitLayoutTable` once at startup using `comptime @offsetOf`
/// so `jit.o` never needs to import `zvalue`, `zobject`, `zarray`, `zstring`,
/// `Environment`, `CallFrame`, or `CodeBlock`.
pub export fn zrt_fill_jit_layout(out: *abi_jit.JitLayoutTable) callconv(.c) void {
    const zstring = @import("zstring");
    const StringBox = zvalue.Rc(zstring.ZString);
    const ZStr = zstring.ZString;
    const ObjectBox = zvalue.Rc(zvalue.ZObject(JSValue));
    const ZObj = zvalue.ZObject(JSValue);
    const PropMap = @TypeOf(@as(ZObj, undefined).properties);
    const PropDataList = PropMap.DataList;
    const PropEntry = PropMap.Data;
    const Prop = @TypeOf(@as(PropEntry, undefined).value);
    const KeySlice = @TypeOf(@as(PropEntry, undefined).key);
    const ArrayBox = zvalue.Rc(zvalue.ZArray(JSValue));
    const ZArr = zvalue.ZArray(JSValue);
    const ArrList = @FieldType(ZArr, "items");
    const HoleyState = ZArr.HoleyState;
    const HoleMaskList = @FieldType(HoleyState, "hole_mask");
    const CallableBox = zvalue.Rc(zvalue.Callable);

    const str_val_off: i32 = @intCast(@offsetOf(StringBox, "value"));
    const str_data_ptr_off: i32 = str_val_off + @as(i32, @intCast(@offsetOf(ZStr, "data")));
    const box_val_off: i32 = @intCast(@offsetOf(ObjectBox, "value"));
    const zobj_entries_off: i32 = box_val_off + @as(i32, @intCast(@offsetOf(ZObj, "properties") + @offsetOf(PropMap, "entries")));
    const arr_val_off: i32 = @intCast(@offsetOf(ArrayBox, "value"));
    const arr_list_off: i32 = arr_val_off + @as(i32, @intCast(@offsetOf(ZArr, "items")));
    const arr_items_ptr_off: i32 = arr_list_off + @as(i32, @intCast(@offsetOf(ArrList, "items")));
    const h_mask_off: i32 = @intCast(@offsetOf(HoleyState, "hole_mask"));
    const h_mask_ptr_off: i32 = h_mask_off + @as(i32, @intCast(@offsetOf(HoleMaskList, "items")));

    const key_byte_mul: usize = blk: {
        var dummy: PropDataList = .empty;
        dummy.capacity = 1;
        dummy.len = 1;
        dummy.bytes = @ptrFromInt(0x1000);
        break :blk @intFromPtr(dummy.items(.key).ptr) - 0x1000;
    };
    const val_byte_mul: usize = blk: {
        var dummy: PropDataList = .empty;
        dummy.capacity = 1;
        dummy.len = 1;
        dummy.bytes = @ptrFromInt(0x1000);
        break :blk @intFromPtr(dummy.items(.value).ptr) - 0x1000;
    };
    const key_ptr_off: i32 = blk: {
        const dummy_key: *KeySlice = @ptrFromInt(0x1000);
        break :blk @intCast(@intFromPtr(&dummy_key.ptr) - 0x1000);
    };

    var vm_off: abi_rt.ZvmJitOffsets = .{};
    abi_rt.zvm_jit_offsets(&vm_off);
    out.* = .{
        .rc_value_off = str_val_off,
        .rc_count_off = @intCast(@offsetOf(StringBox, "_count")),
        .str_data_ptr_off = str_data_ptr_off,
        .str_data_len_off = str_data_ptr_off + @as(i32, @intCast(@sizeOf(usize))),
        .obj_rc_off = @intCast(@offsetOf(ObjectBox, "_count")),
        .obj_val_off = box_val_off,
        .obj_shape_id_off = box_val_off + @as(i32, @intCast(@offsetOf(ZObj, "shape_id"))),
        .obj_cached_shape_id_off = box_val_off + @as(i32, @intCast(@offsetOf(ZObj, "cached_shape_id"))),
        .obj_cached_len_off = box_val_off + @as(i32, @intCast(@offsetOf(ZObj, "cached_len"))),
        .obj_active_len_off = box_val_off + @as(i32, @intCast(@offsetOf(ZObj, "active_len"))),
        .obj_is_frozen_off = box_val_off + @as(i32, @intCast(@offsetOf(ZObj, "is_frozen"))),
        .obj_is_sealed_off = box_val_off + @as(i32, @intCast(@offsetOf(ZObj, "is_sealed"))),
        .obj_is_error_data_off = box_val_off + @as(i32, @intCast(@offsetOf(ZObj, "is_error_data"))),
        .obj_is_extensible_off = box_val_off + @as(i32, @intCast(@offsetOf(ZObj, "is_extensible"))),
        .obj_proto_off = box_val_off + @as(i32, @intCast(@offsetOf(ZObj, "prototype"))),
        .obj_native_external_off = box_val_off + @as(i32, @intCast(@offsetOf(ZObj, "native_external"))),
        .obj_entries_bytes_off = zobj_entries_off + @as(i32, @intCast(@offsetOf(PropDataList, "bytes"))),
        .obj_entries_len_off = zobj_entries_off + @as(i32, @intCast(@offsetOf(PropDataList, "len"))),
        .obj_entries_cap_off = zobj_entries_off + @as(i32, @intCast(@offsetOf(PropDataList, "capacity"))),
        .raw_obj_shape_id_off = @intCast(@offsetOf(ZObj, "shape_id")),
        .raw_obj_cached_len_off = @intCast(@offsetOf(ZObj, "cached_len")),
        .raw_obj_entries_bytes_off = @intCast(@offsetOf(ZObj, "properties") + @offsetOf(PropMap, "entries") + @offsetOf(PropDataList, "bytes")),
        .prop_entry_stride = @intCast(@sizeOf(Prop)),
        .prop_value_off = @intCast(@offsetOf(Prop, "value")),
        .prop_desc_off = @intCast(@offsetOf(Prop, "descriptor")),
        .key_stride = @intCast(@sizeOf(KeySlice)),
        .key_ptr_off = key_ptr_off,
        .key_len_off = key_ptr_off + @as(i32, @intCast(@sizeOf(usize))),
        .key_byte_offset_mul = key_byte_mul,
        .value_byte_offset_mul = val_byte_mul,
        .arr_rc_off = @intCast(@offsetOf(ArrayBox, "_count")),
        .arr_val_off = arr_val_off,
        .arr_holey_off = arr_val_off + @as(i32, @intCast(@offsetOf(ZArr, "holey"))),
        .arr_frozen_off = if (@hasField(ZArr, "is_frozen")) arr_val_off + @as(i32, @intCast(@offsetOf(ZArr, "is_frozen"))) else -1,
        .arr_items_ptr_off = arr_items_ptr_off,
        .arr_items_len_off = arr_items_ptr_off + @as(i32, @intCast(@sizeOf(usize))),
        .arr_items_cap_off = arr_list_off + @as(i32, @intCast(@offsetOf(ArrList, "capacity"))),
        .h_mask_ptr_off = h_mask_ptr_off,
        .h_mask_len_off = h_mask_ptr_off + @as(i32, @intCast(@sizeOf(usize))),
        .h_is_holey_off = @intCast(@offsetOf(HoleyState, "is_holey")),
        .h_log_len_off = @intCast(@offsetOf(HoleyState, "logical_length")),
        .h_log_len_size = @intCast(@sizeOf(@FieldType(HoleyState, "logical_length"))),
        .callable_rc_off = @intCast(@offsetOf(CallableBox, "_count")),
        .frame_closure_env_off = vm_off.frame_closure_env_off,
        .frame_has_rc_off = vm_off.frame_has_rc_off,
        .cb_jit_fn_off = vm_off.cb_jit_fn_off,
        .cs_closure_env_off = vm_off.cs_closure_env_off,
        .cs_global_version_off = vm_off.cs_global_version_off,
        .osr_ic_shape_off = vm_off.osr_ic_shape_off,
        .osr_ic_slot_off = vm_off.osr_ic_slot_off,
        .osr_ic_slot_byte_off = vm_off.osr_ic_slot_byte_off,
        .osr_ic_next_shape_off = vm_off.osr_ic_next_shape_off,
        .osr_ic_cached_shape_off = vm_off.osr_ic_cached_shape_off,
        .typed_kind_f64 = @backingInt(zvalue.TypedKind.f64),
        .typed_kind_i32 = @backingInt(zvalue.TypedKind.i32),
        .typed_kind_u8 = @backingInt(zvalue.TypedKind.u8),
    };
}
const builtins = @import("builtins.zig");

/// Runs the whole function body on the fiber's stack. A generator (sync or
/// async) records its outcome for whoever reads it next (generatorNext
/// synchronously, or resumeFiber's post-switch check for async generators);
/// a plain async function settles its one-shot promise directly here
/// (resolvePromise/rejectPromiseValue only enqueue jobs, never switch, so
/// calling them from ON the fiber is safe).
fn fiberEntry(arg: *anyopaque) void {
    const fs: *FiberState = @ptrCast(@alignCast(arg));
    const self = fs.interp;
    const arena = self.gc_allocator;
    const res_or_err = if (fs.is_generator)
        evalPreparedFunctionBody(self, fs.fnode, fs.closure_env)
    else
        invokeFunctionNode(self, fs.fnode, fs.closure_env, arena, fs.this_value, fs.super_proto, null, fs.private_ctx, fs.args, fs.home_object);
    const result = res_or_err catch |err0| {
        if (err0 == error.JsReturn) {
            const rv = self.pending_return orelse JSValue.UNDEFINED;
            self.pending_return = null;
            if (fs.is_generator) {
                fs.completion = rv;
            } else {
                self.resolvePromise(fs.promise.?, rv) catch |e2| {
                    fs.fatal_error = e2;
                };
            }
            return;
        }
        const err = self.throwIfGap(err0);
        if (err == error.JsThrow) {
            const ex = self.pending_exception.?;
            self.pending_exception = null;
            if (fs.is_generator) {
                fs.completed_throw = ex;
            } else {
                self.rejectPromiseValue(fs.promise.?, ex) catch |e2| {
                    fs.fatal_error = e2;
                };
            }
        } else {
            fs.fatal_error = err;
        }
        return;
    };
    if (fs.is_generator) {
        fs.completion = result;
    } else {
        self.resolvePromise(fs.promise.?, result) catch |e2| {
            fs.fatal_error = e2;
        };
    }
}

/// A `[Symbol.iterator]()` method that returns the receiver (generator
/// objects are their own iterators).
fn iteratorSelf(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = ctx;
    _ = allocator;
    _ = args;
    return this_value.retain();
}

/// `gen.next(v)` -- native with ctx = *FiberState.
fn generatorNext(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    _ = this_value;
    const fs: *FiberState = @ptrCast(@alignCast(ctx));
    const self = fs.interp;
    if (self.current_fiber == fs) return self.throwError(.type_error, "Generator is already running", .{});
    if (fs.fiber.finished) return iterResult(self, JSValue.UNDEFINED, true);

    fs.has_started = true;
    fs.setResumeValue(if (args.len > 0) args[0].retain() else JSValue.UNDEFINED);
    fs.resume_is_throw = false;
    fs.resume_is_return = false;
    fs.yielded = null;
    try self.resumeFiber(fs);

    if (fs.yielded) |y| {
        fs.yielded = null;
        if (fs.yielded_raw_result) {
            fs.yielded_raw_result = false;
            return y;
        }
        return iterResult(self, y, false);
    }
    if (fs.completed_throw) |ex| {
        fs.completed_throw = null;
        return self.throwValue(ex);
    }
    const c = fs.completion orelse JSValue.UNDEFINED;
    fs.completion = null;
    return iterResult(self, c, true);
}

fn generatorReturn(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    _ = this_value;
    const fs: *FiberState = @ptrCast(@alignCast(ctx));
    const self = fs.interp;
    if (self.current_fiber == fs) return self.throwError(.type_error, "Generator is already running", .{});
    const val = if (args.len > 0) args[0] else JSValue.UNDEFINED;
    if (!fs.has_started or fs.fiber.finished) {
        fs.fiber.finished = true;
        return iterResult(self, val, true);
    }
    fs.setResumeValue(val.retain());
    fs.resume_is_return = true;
    fs.resume_is_throw = false;
    fs.yielded = null;
    try self.resumeFiber(fs);

    if (fs.yielded) |y| {
        fs.yielded = null;
        if (fs.yielded_raw_result) {
            fs.yielded_raw_result = false;
            return y;
        }
        return iterResult(self, y, false);
    }
    if (fs.completed_throw) |ex| {
        fs.completed_throw = null;
        return self.throwValue(ex);
    }
    const c = fs.completion orelse JSValue.UNDEFINED;
    fs.completion = null;
    return iterResult(self, c, true);
}

fn generatorThrow(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    _ = this_value;
    const fs: *FiberState = @ptrCast(@alignCast(ctx));
    const self = fs.interp;
    if (self.current_fiber == fs) return self.throwError(.type_error, "Generator is already running", .{});
    const val = if (args.len > 0) args[0] else JSValue.UNDEFINED;
    if (!fs.has_started or fs.fiber.finished) {
        fs.fiber.finished = true;
        return self.throwValue(val.retain());
    }
    fs.setResumeValue(val.retain());
    fs.resume_is_throw = true;
    fs.resume_is_return = false;
    fs.yielded = null;
    try self.resumeFiber(fs);

    if (fs.yielded) |y| {
        fs.yielded = null;
        if (fs.yielded_raw_result) {
            fs.yielded_raw_result = false;
            return y;
        }
        return iterResult(self, y, false);
    }
    if (fs.completed_throw) |ex| {
        fs.completed_throw = null;
        return self.throwValue(ex);
    }
    const c = fs.completion orelse JSValue.UNDEFINED;
    fs.completion = null;
    return iterResult(self, c, true);
}

fn asyncGenReturnOnFulfilled(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    _ = this_value;
    const fs: *FiberState = @ptrCast(@alignCast(ctx));
    const self = fs.interp;
    const v = if (args.len > 0) args[0] else JSValue.UNDEFINED;
    if (fs.pending_result_promise) |p| {
        fs.pending_result_promise = null;
        try self.resolvePromise(p, try iterResult(self, v, true));
        p.deinit();
    }
    try drainAsyncGenQueue(self, fs);
    return JSValue.UNDEFINED;
}

fn asyncGenReturnOnRejected(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    _ = this_value;
    const fs: *FiberState = @ptrCast(@alignCast(ctx));
    const self = fs.interp;
    const reason = if (args.len > 0) args[0] else JSValue.UNDEFINED;
    if (fs.pending_result_promise) |p| {
        fs.pending_result_promise = null;
        try self.rejectPromiseValue(p, reason);
        p.deinit();
    }
    try drainAsyncGenQueue(self, fs);
    return JSValue.UNDEFINED;
}

fn awaitReturnForClosedAsyncGen(self: *Interpreter, fs: *FiberState, req_promise: JSValue, val: JSValue) anyerror!void {
    fs.pending_result_promise = req_promise;
    const is_native_promise = if (val.isPromise()) blk: {
        const ctor_prop = self.getProperty(val, "constructor") catch |err0| {
            const err = self.throwIfGap(err0);
            if (err == error.JsThrow) {
                const ex = self.pending_exception.?;
                self.pending_exception = null;
                fs.pending_result_promise = null;
                try self.rejectPromiseValue(req_promise, ex);
                req_promise.deinit();
                try drainAsyncGenQueue(self, fs);
                return;
            }
            return err;
        };
        defer ctor_prop.deinit();
        break :blk builtins.isPromiseConstructor(ctor_prop);
    } else false;
    const awaited_p = if (is_native_promise)
        val
    else blk: {
        const fresh = try self.gcNewPromise();
        try self.resolvePromise(fresh, val);
        break :blk fresh;
    };
    const on_f = try self.gcNewFunction(.{ .ctx = fs, .name = "", .call = asyncGenReturnOnFulfilled });
    const on_r = try self.gcNewFunction(.{ .ctx = fs, .name = "", .call = asyncGenReturnOnRejected });
    try self.subscribePromise(awaited_p, on_f, on_r, null);
}

fn drainAsyncGenQueue(self: *Interpreter, fs: *FiberState) anyerror!void {
    if (fs.pending_result_promise != null) return;
    while (fs.async_queue.items.len > 0) {
        const req = fs.async_queue.orderedRemove(0);
        if (fs.fiber.finished or (req.kind != .next and !fs.has_started)) {
            fs.fiber.finished = true;
            switch (req.kind) {
                .next => {
                    defer {
                        req.promise.deinit();
                        req.value.deinit();
                    }
                    try self.resolvePromise(req.promise, try iterResult(self, JSValue.UNDEFINED, true));
                    continue;
                },
                .throw => {
                    defer {
                        req.promise.deinit();
                        req.value.deinit();
                    }
                    try self.rejectPromiseValue(req.promise, req.value);
                    continue;
                },
                .ret => {
                    defer req.value.deinit();
                    try awaitReturnForClosedAsyncGen(self, fs, req.promise, req.value);
                    break;
                },
            }
        }
        fs.has_started = true;
        fs.pending_result_promise = req.promise;
        fs.setResumeValue(req.value);
        fs.resume_is_return = (req.kind == .ret);
        fs.resume_is_throw = (req.kind == .throw);
        try self.resumeFiber(fs);
        break;
    }
}

fn asyncGeneratorEnqueue(fs: *FiberState, kind: interpreter_mod.AsyncGenReqKind, val: JSValue) anyerror!JSValue {
    const self = fs.interp;
    const p = try self.gcNewPromise();
    errdefer p.deinit();

    if (fs.pending_result_promise != null or self.current_fiber == fs) {
        try fs.async_queue.append(self.gc_allocator, .{
            .promise = p.retain(),
            .value = val.retain(),
            .kind = kind,
        });
        return p;
    }

    if (fs.fiber.finished or (kind != .next and !fs.has_started)) {
        fs.fiber.finished = true;
        switch (kind) {
            .next => try self.resolvePromise(p, try iterResult(self, JSValue.UNDEFINED, true)),
            .ret => try awaitReturnForClosedAsyncGen(self, fs, p.retain(), val),
            .throw => try self.rejectPromiseValue(p, val),
        }
        return p;
    }

    fs.has_started = true;
    fs.pending_result_promise = p.retain();
    fs.setResumeValue(val.retain());
    fs.resume_is_return = (kind == .ret);
    fs.resume_is_throw = (kind == .throw);
    try self.resumeFiber(fs);
    return p;
}

fn asyncGeneratorReturn(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    _ = this_value;
    const fs: *FiberState = @ptrCast(@alignCast(ctx));
    return asyncGeneratorEnqueue(fs, .ret, if (args.len > 0) args[0] else JSValue.UNDEFINED);
}

fn asyncGeneratorThrow(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    _ = this_value;
    const fs: *FiberState = @ptrCast(@alignCast(ctx));
    return asyncGeneratorEnqueue(fs, .throw, if (args.len > 0) args[0] else JSValue.UNDEFINED);
}

/// `asyncGen.next(v)` -- native with ctx = *FiberState (is_generator AND
/// is_async both true). Unlike the sync generatorNext, this must itself
/// return a PROMISE synchronously: resumeFiber may settle it right away (a
/// yield/completion reached before any pending await) or leave it pending
/// (the fiber suspended at an intermediate await) -- resumeFiber's
/// post-switch check (see its doc comment) settles it either way, possibly
/// after further await-driven resumptions.
fn asyncGeneratorNext(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    _ = this_value;
    const fs: *FiberState = @ptrCast(@alignCast(ctx));
    return asyncGeneratorEnqueue(fs, .next, if (args.len > 0) args[0] else JSValue.UNDEFINED);
}

/// A `{ value, done }` iterator-result object, chained to Object.prototype
/// like any ordinary object -- confirmed against real Node that
/// `Object.getPrototypeOf(gen().next())` is Object.prototype, not null.
pub fn iterResult(self: *Interpreter, value: JSValue, done: bool) anyerror!JSValue {
    var obj = try self.ordinaryObject();
    try obj.asObject().value.set("value", value.retain());
    try obj.asObject().value.set("done", JSValue.fromBool(done));
    return obj;
}

/// The awaited promise settled -- refill the resume slots and switch
/// back into the async function's fiber. Runs inside runPendingJob.
fn awaitOnFulfilled(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    _ = this_value;
    const fs: *FiberState = @ptrCast(@alignCast(ctx));
    fs.setResumeValue(if (args.len > 0) args[0].retain() else JSValue.UNDEFINED);
    fs.resume_is_throw = false;
    try fs.interp.resumeFiber(fs);
    return JSValue.UNDEFINED;
}

fn awaitOnRejected(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = allocator;
    _ = this_value;
    const fs: *FiberState = @ptrCast(@alignCast(ctx));
    fs.setResumeValue(if (args.len > 0) args[0].retain() else JSValue.UNDEFINED);
    fs.resume_is_throw = true;
    try fs.interp.resumeFiber(fs);
    return JSValue.UNDEFINED;
}

pub fn evalExprBytecode(
    self: *Interpreter,
    env: *Environment,
    expr: *zparser.Node,
    this_val: JSValue,
    force_strict: bool,
    reset_new_target: bool,
) anyerror!JSValue {
    if (self.compile_options.use_bytecode_vm) {
        var stmt: zstatements.Statement = .{
            .start = expr.start,
            .end = expr.end,
            .data = .{ .expr_stmt = expr },
        };
        const prev_strict = self.strict_mode;
        if (force_strict) self.strict_mode = true;
        defer if (force_strict) {
            self.strict_mode = prev_strict;
        };
        const prev_cnt = if (reset_new_target) self.construct_new_target else null;
        const prev_pcnt = if (reset_new_target) self.pending_call_new_target else null;
        if (reset_new_target) {
            self.construct_new_target = null;
            self.pending_call_new_target = null;
        }
        defer if (reset_new_target) {
            self.construct_new_target = prev_cnt;
            self.pending_call_new_target = prev_pcnt;
        };
        if (try tryRunProgramBytecode(self, env, &.{&stmt}, this_val, false, false)) |val| {
            return val;
        }
        return error.UnsupportedSyntax;
    }
    return self.evalExpression(env, expr);
}

/// Compiles and executes a top-level statement list on `env` via the bytecode VM
/// when `self.compile_options.use_bytecode_vm` is enabled.
/// Returns `null` when bytecode is disabled or compilation/execution falls back
/// to the tree-walker (`UnsupportedSyntax` / `UnsupportedOpcode`).
/// Throws `error.JsThrow` (with `self.pending_exception` set) or fatal errors.
pub fn tryRunProgramBytecode(
    self: *Interpreter,
    env: *Environment,
    program: []const *zstatements.Statement,
    this_val: JSValue,
    validate_global_decls: bool,
    hoist_env: bool,
) anyerror!?JSValue {
    if (!self.compile_options.use_bytecode_vm) return null;
    if (validate_global_decls) {
        try globalValidateScriptDecls(self, env, program);
    }
    const za = self.gcZIntAlloc();
    var compiled: ?*abi_rt.VmBlockHandle = null;
    const status = abi_rt.zvm_compile_script_ast(za, @ptrCast(program.ptr), program.len, &compiled);
    switch (status) {
        .ok => {},
        .unsupported_syntax => {
            self.tw_fallbacks.unsupported_syntax += 1;
            if (self.compile_options.disasm) {
                _ = self.console_error_writer.writeAll("warning: bytecode compilation fallback to tree-walker (unsupported syntax)\n") catch {};
            }
            return null;
        },
        .unknown_local => {
            self.tw_fallbacks.unknown_local += 1;
            if (self.compile_options.disasm) {
                _ = self.console_error_writer.writeAll("warning: bytecode compilation fallback to tree-walker (unknown local)\n") catch {};
            }
            return null;
        },
        .out_of_memory => return error.OutOfMemory,
        .too_many_registers => return error.TooManyRegisters,
        .other_error => return error.UnsupportedSyntax,
    }
    const block = compiled orelse return null;
    if (self.strict_mode) abi_rt.zvm_block_set_strict(block, 1);
    defer abi_rt.zvm_block_deinit(za, block);

    if (hoist_env) {
        try self.hoistVarScope(env, program);
        try self.hoistLexical(env, program);
    }
    if (self.compile_options.disasm) {
        var sv: abi_rt.SliceView = .{};
        if (abi_rt.zvm_block_disassemble(za, block, &sv) == @backingInt(abi_rt.ErrCode.ok)) {
            if (sv.ptr) |p| {
                const t = p[0..sv.len];
                defer self.gc_allocator.free(t);
                _ = self.console_error_writer.writeAll(t) catch {};
            }
        }
    }
    const prev_pse = self.pending_script_env;
    self.pending_script_env = true;
    defer self.pending_script_env = prev_pse;
    const cr = abi_rt.zvm_call(za, block, @ptrCast(env), this_val.bits, null, 0, @ptrCast(self));
    if (cr.err_code == @backingInt(abi_rt.ErrCode.ok)) {
        return .{ .bits = cr.val };
    }
    const err0: anyerror = switch (@as(abi_rt.ErrCode, @fromBackingInt(cr.err_code))) {
        .js_throw => error.JsThrow,
        .out_of_memory => error.OutOfMemory,
        .not_implemented => error.NotImplemented,
        .stack_overflow => error.StackOverflow,
        else => error.UnsupportedOpcode,
    };
    const err = self.throwIfGap(err0);
    if (err == error.UnsupportedOpcode) {
        self.tw_fallbacks.unsupported_opcode += 1;
        return null;
    }
    return err;
}

/// Compiles and executes a synchronous ES Module top-level body directly
/// against its linked `ModuleEnvironment` (`env`) when `use_bytecode_vm` is
/// enabled. Returns `true` if executed in bytecode, `false` to fall back to
/// the tree-walker statement loop.
pub fn tryRunAsyncModuleBytecode(
    self: *Interpreter,
    env: *Environment,
    program: []const *zstatements.Statement,
    capability: JSValue,
) anyerror!bool {
    if (!self.compile_options.use_bytecode_vm) return false;
    const za = self.gcZIntAlloc();
    var compiled: ?*abi_rt.VmBlockHandle = null;
    const status = abi_rt.zvm_compile_module_ast(za, @ptrCast(program.ptr), program.len, &compiled);
    switch (status) {
        .ok => {},
        .unsupported_syntax => {
            self.tw_fallbacks.unsupported_syntax += 1;
            return false;
        },
        .unknown_local => {
            self.tw_fallbacks.unknown_local += 1;
            return false;
        },
        .out_of_memory => return error.OutOfMemory,
        .too_many_registers => return error.TooManyRegisters,
        .other_error => return false,
    }
    const block = compiled orelse return false;
    abi_rt.zvm_block_set_strict(block, 1);
    const reg_count: usize = abi_rt.zvm_block_register_count(block);
    const gen_obj = newVmGenInner(self, reg_count, @ptrCast(env), JSValue.UNDEFINED.bits, @ptrCast(block), true) catch |err| {
        abi_rt.zvm_block_deinit(za, block);
        return err;
    };
    defer gen_obj.deinit();
    const gc = @import("interpreter_gc.zig");
    const ctx = gc.gcNewAsyncVmCtx(self, gen_obj, capability, block) catch |err| {
        abi_rt.zvm_block_deinit(za, block);
        return err;
    };
    ctx.owns_block = true;
    try stepAsyncVm(ctx, 0, JSValue.UNDEFINED);
    return true;
}

pub fn tryRunModuleBytecode(
    self: *Interpreter,
    env: *Environment,
    program: []const *zstatements.Statement,
) anyerror!bool {
    if (!self.compile_options.use_bytecode_vm) return false;
    const za = self.gcZIntAlloc();
    var compiled: ?*abi_rt.VmBlockHandle = null;
    const status = abi_rt.zvm_compile_module_ast(za, @ptrCast(program.ptr), program.len, &compiled);
    switch (status) {
        .ok => {},
        .unsupported_syntax => {
            self.tw_fallbacks.unsupported_syntax += 1;
            return false;
        },
        .unknown_local => {
            self.tw_fallbacks.unknown_local += 1;
            return false;
        },
        .out_of_memory => return error.OutOfMemory,
        .too_many_registers => return error.TooManyRegisters,
        .other_error => return false,
    }
    const block = compiled orelse return false;
    abi_rt.zvm_block_set_strict(block, 1);
    defer abi_rt.zvm_block_deinit(za, block);

    if (self.compile_options.disasm) {
        var sv: abi_rt.SliceView = .{};
        if (abi_rt.zvm_block_disassemble(za, block, &sv) == @backingInt(abi_rt.ErrCode.ok)) {
            if (sv.ptr) |p| {
                const t = p[0..sv.len];
                defer self.gc_allocator.free(t);
                _ = self.console_error_writer.writeAll(t) catch {};
            }
        }
    }

    const cr = abi_rt.zvm_call(za, block, @ptrCast(env), JSValue.UNDEFINED.bits, null, 0, @ptrCast(self));
    if (cr.err_code == @backingInt(abi_rt.ErrCode.ok)) {
        const val: JSValue = .{ .bits = cr.val };
        val.deinit();
        return true;
    }
    const err0: anyerror = switch (@as(abi_rt.ErrCode, @fromBackingInt(cr.err_code))) {
        .js_throw => error.JsThrow,
        .out_of_memory => error.OutOfMemory,
        .not_implemented => error.NotImplemented,
        .stack_overflow => error.StackOverflow,
        else => error.UnsupportedOpcode,
    };
    const err = self.throwIfGap(err0);
    if (err == error.UnsupportedOpcode) {
        self.tw_fallbacks.unsupported_opcode += 1;
        return false;
    }
    return err;
}

/// Parses + evaluates a whole script; returns the completion value of
/// the last top-level statement (UNDEFINED if the program is empty or
/// ends on a non-value-producing statement). An uncaught JS exception
/// surfaces as `error.UncaughtException` with the thrown value left in
/// `pending_exception` for inspection -- `error.JsThrow` is a private
/// signal that never escapes this module's public API.
pub fn run(self: *Interpreter, source: []const u8) anyerror!JSValue {
    self.pending_exception = null; // stale state from a previous run()
    self.stack_limit = @frameAddress() -| Interpreter.main_stack_budget;
    if (!self.globals_ready) {
        try builtins.setupGlobals(self);
        self.globals_ready = true;
    }
    if (self.script_env == null) {
        self.script_env = try self.gcChildEnv(self.global_env);
        // Real spec: a classic Script's top-level `this` is globalThis
        // -- run() IS the classic-script entry point (eval/REPL/embed),
        // unlike runModule(), so there's no module-vs-script ambiguity
        // to resolve here at all. Confirmed against real Node this was
        // simply missing (this === undefined before this fix).
        if (self.global_object) |go| self.script_env.?.this_value = go.retain();
    }
    if (self.global_var_env == null) self.global_var_env = self.script_env;
    // AST nodes stay on the arena (immutable, bulk-freed with the
    // whole run -- never GC-tracked); everything else this function
    // creates goes through gc_allocator.
    const ast_arena = self.arena_state.allocator();
    const prev_source = self.current_source;
    defer self.current_source = prev_source;
    const parsed = try @import("interpreter_class.zig").parseProgramWithAsi(ast_arena, source, self.stack_limit, null);
    self.current_source = parsed.source;
    const program = parsed.program;
    if (hasUseStrict(program)) self.strict_mode = true;
    interpreter_mod.normalizePrivateInProgramMode(ast_arena, parsed.source, program, self.strict_mode) catch |err| switch (err) {
        error.InvalidOctalLiteral => {
            _ = self.throwError(.syntax_error, "Octal literals are not allowed in strict mode", .{}) catch {};
            return error.UncaughtException;
        },
        error.InvalidStrictAssignment => {
            _ = self.throwError(.syntax_error, "Unexpected eval or arguments in strict mode", .{}) catch {};
            return error.UncaughtException;
        },
        else => return err,
    };
    const this_val = if (self.global_object) |go| go else JSValue.UNDEFINED;
    const maybe_vm_result = tryRunProgramBytecode(self, self.script_env.?, program, this_val, true, true) catch |err0| {
        const err = self.throwIfGap(err0);
        if (err == error.JsThrow) return error.UncaughtException;
        return err;
    };
    if (maybe_vm_result) |value| {
        try self.runEventLoop();
        return value;
    }
    if (self.compile_options.use_bytecode_vm) return error.UnsupportedSyntax;
    globalValidateScriptDecls(self, self.script_env.?, program) catch |err0| {
        const err = self.throwIfGap(err0);
        if (err != error.JsThrow) return err;
        return error.UncaughtException;
    };
    const c = self.evalBody(self.script_env.?, program) catch |err0| {
        const err = self.throwIfGap(err0);
        if (err != error.JsThrow) return err;
        return error.UncaughtException;
    };
    // Script done -> drain the queues (microtasks, then timers), the
    // js_std_loop shape. Hosts that own their loop drive
    // hasPendingJobs/runPendingJob themselves instead.
    try self.runEventLoop();
    return c.value;
}

const EvalValidFlags = struct {
    allow_arguments: bool,
    allow_super_call: bool,
    allow_super_property: bool,
    allow_new_target: bool = true,
};

const EvalValidError = error{
    InvalidArguments,
    InvalidSuperCall,
    InvalidSuperProperty,
    InvalidNewTarget,
};

fn validateEvalPattern(pattern: *const zstatements.BindingPattern, flags: EvalValidFlags) EvalValidError!void {
    switch (pattern.*) {
        .identifier => {},
        .array => |arr| {
            for (arr.elements) |maybe_el| if (maybe_el) |el| {
                try validateEvalPattern(el.pattern, flags);
                if (el.default) |d| try validateEvalNode(d, flags);
            };
            if (arr.rest) |r| try validateEvalPattern(r, flags);
        },
        .object => |obj| {
            for (obj.properties) |p| {
                if (p.computed_key) |ck| try validateEvalNode(ck, flags);
                try validateEvalPattern(p.value, flags);
                if (p.default) |d| try validateEvalNode(d, flags);
            }
        },
    }
}

fn validateEvalFunction(fnode: *const zfunctions.FunctionNode, outer_flags: EvalValidFlags, force_super_call: bool, force_super_prop: bool) EvalValidError!void {
    const inner_flags: EvalValidFlags = if (fnode.kind == .arrow)
        outer_flags
    else
        .{
            .allow_arguments = true,
            .allow_super_call = force_super_call,
            .allow_super_property = force_super_prop or fnode.kind == .method,
        };
    for (fnode.params.items) |param| {
        try validateEvalPattern(param.pattern, inner_flags);
        if (param.default) |d| try validateEvalNode(d, inner_flags);
    }
    if (fnode.params.rest) |r| try validateEvalPattern(r, inner_flags);
    switch (fnode.body) {
        .block => |b| try validateEvalStatement(b, inner_flags),
        .expression => |e| try validateEvalNode(e, inner_flags),
    }
}

fn validateEvalClass(cnode: *const zfunctions.ClassNode, outer_flags: EvalValidFlags) EvalValidError!void {
    for (cnode.decorators) |dec| try validateEvalNode(dec, outer_flags);
    if (cnode.superclass) |sc| try validateEvalNode(sc, outer_flags);
    for (cnode.elements) |el| {
        for (el.decorators) |dec| try validateEvalNode(dec, outer_flags);
        if (el.key == .computed) try validateEvalNode(el.key.computed, outer_flags);
        if (el.kind == .static_block) {
            if (el.function) |fn_node| {
                const sb_flags = EvalValidFlags{ .allow_arguments = false, .allow_super_call = false, .allow_super_property = true };
                switch (fn_node.body) {
                    .block => |b| try validateEvalStatement(b, sb_flags),
                    .expression => |e| try validateEvalNode(e, sb_flags),
                }
            }
        } else if (el.kind == .field) {
            if (el.value) |vexpr| {
                try validateEvalNode(vexpr, .{ .allow_arguments = false, .allow_super_call = false, .allow_super_property = true });
            }
        } else if (el.function) |fn_node| {
            const is_ctor = !el.is_static and el.kind == .method and el.key == .ident and std.mem.eql(u8, el.key.ident, "constructor");
            try validateEvalFunction(fn_node, outer_flags, is_ctor and cnode.superclass != null, true);
        }
    }
}

fn validateEvalStatement(stmt: *const zstatements.Statement, flags: EvalValidFlags) EvalValidError!void {
    switch (stmt.data) {
        .empty, .continue_stmt, .break_stmt, .debugger, .import_decl => {},
        .expr_stmt, .throw_stmt => |e| try validateEvalNode(e, flags),
        .return_stmt => |maybe_e| if (maybe_e) |e| try validateEvalNode(e, flags),
        .block => |stmts| for (stmts) |s| try validateEvalStatement(s, flags),
        .variable => |v| for (v.declarators) |decl| {
            try validateEvalPattern(decl.pattern, flags);
            if (decl.init) |init| try validateEvalNode(init, flags);
        },
        .if_stmt => |s| {
            try validateEvalNode(s.test_expr, flags);
            try validateEvalStatement(s.consequent, flags);
            if (s.alternate) |alt| try validateEvalStatement(alt, flags);
        },
        .while_stmt => |s| {
            try validateEvalNode(s.test_expr, flags);
            try validateEvalStatement(s.body, flags);
        },
        .do_while => |s| {
            try validateEvalStatement(s.body, flags);
            try validateEvalNode(s.test_expr, flags);
        },
        .for_stmt => |s| {
            switch (s.head) {
                .c_style => |h| {
                    if (h.init) |ic| switch (ic) {
                        .decl => |d| for (d.declarators) |decl| {
                            try validateEvalPattern(decl.pattern, flags);
                            if (decl.init) |init| try validateEvalNode(init, flags);
                        },
                        .expr => |e| try validateEvalNode(e, flags),
                    };
                    if (h.test_expr) |te| try validateEvalNode(te, flags);
                    if (h.update) |up| try validateEvalNode(up, flags);
                },
                .for_in => |h| {
                    switch (h.binding) {
                        .declared => |d| try validateEvalPattern(d.pattern, flags),
                        .existing => |bn| if (!flags.allow_arguments and std.mem.eql(u8, bn.name, "arguments")) return error.InvalidArguments,
                        .existing_pattern => |e| try validateEvalNode(e, flags),
                    }
                    try validateEvalNode(h.object, flags);
                },
                .for_of => |h| {
                    switch (h.binding) {
                        .declared => |d| try validateEvalPattern(d.pattern, flags),
                        .existing => |bn| if (!flags.allow_arguments and std.mem.eql(u8, bn.name, "arguments")) return error.InvalidArguments,
                        .existing_pattern => |e| try validateEvalNode(e, flags),
                    }
                    try validateEvalNode(h.iterable, flags);
                },
            }
            try validateEvalStatement(s.body, flags);
        },
        .labelled => |s| try validateEvalStatement(s.body, flags),
        .try_stmt => |s| {
            try validateEvalStatement(s.block, flags);
            if (s.handler) |h| {
                if (h.param) |p| try validateEvalPattern(p, flags);
                try validateEvalStatement(h.body, flags);
            }
            if (s.finalizer) |fin| try validateEvalStatement(fin, flags);
        },
        .switch_stmt => |s| {
            try validateEvalNode(s.discriminant, flags);
            for (s.cases) |c| {
                if (c.test_expr) |te| try validateEvalNode(te, flags);
                for (c.consequent) |cs| try validateEvalStatement(cs, flags);
            }
        },
        .with_stmt => |s| {
            try validateEvalNode(s.object, flags);
            try validateEvalStatement(s.body, flags);
        },
        .function_declaration => |ptr| try validateEvalFunction(zfunctions.asFunctionNode(ptr), flags, false, false),
        .class_declaration => |ptr| try validateEvalClass(zfunctions.asClassNode(ptr), flags),
        .export_decl => |e| switch (e) {
            .declaration => |inner| try validateEvalStatement(inner, flags),
            .default => |expr| try validateEvalNode(expr, flags),
            .named, .all => {},
        },
    }
}

fn validateEvalNode(node: *const zparser.Node, flags: EvalValidFlags) EvalValidError!void {
    switch (node.data) {
        .identifier => |name| {
            if (!flags.allow_arguments and std.mem.eql(u8, name, "arguments")) {
                return error.InvalidArguments;
            }
        },
        .super_expr => {
            if (!flags.allow_super_property and !flags.allow_super_call) {
                return error.InvalidSuperProperty;
            }
        },
        .template_literal => |t| for (t.expressions) |e| try validateEvalNode(e, flags),
        .tagged_template => |t| {
            try validateEvalNode(t.tag, flags);
            for (t.expressions) |e| try validateEvalNode(e, flags);
        },
        .array_literal => |items| for (items) |maybe_e| if (maybe_e) |e| try validateEvalNode(e, flags),
        .object_literal => |items| for (items) |item| switch (item) {
            .spread => |e| try validateEvalNode(e, flags),
            .property => |p| {
                if (p.computed) try validateEvalNode(p.key, flags);
                try validateEvalNode(p.value, flags);
            },
        },
        .spread, .paren, .await_expr => |op| try validateEvalNode(op, flags),
        .unary => |u| try validateEvalNode(u.operand, flags),
        .binary => |b| {
            try validateEvalNode(b.left, flags);
            try validateEvalNode(b.right, flags);
        },
        .logical => |l| {
            try validateEvalNode(l.left, flags);
            try validateEvalNode(l.right, flags);
        },
        .assignment => |a| {
            try validateEvalNode(a.target, flags);
            try validateEvalNode(a.value, flags);
        },
        .conditional => |c| {
            try validateEvalNode(c.test_expr, flags);
            try validateEvalNode(c.consequent, flags);
            try validateEvalNode(c.alternate, flags);
        },
        .sequence => |items| for (items) |e| try validateEvalNode(e, flags),
        .call => |c| {
            if (c.callee.data == .super_expr) {
                if (!flags.allow_super_call) return error.InvalidSuperCall;
            } else {
                try validateEvalNode(c.callee, flags);
            }
            for (c.args) |a| try validateEvalNode(a, flags);
        },
        .new_expr => |n| {
            try validateEvalNode(n.callee, flags);
            if (n.args) |args| for (args) |a| try validateEvalNode(a, flags);
        },
        .member => |m| {
            if (m.object.data == .super_expr) {
                if (!flags.allow_super_property) return error.InvalidSuperProperty;
            } else {
                try validateEvalNode(m.object, flags);
            }
            if (m.computed) try validateEvalNode(m.property, flags);
        },
        .function_like => |ptr| try validateEvalFunction(zfunctions.asFunctionNode(ptr), flags, false, false),
        .class_like => |ptr| try validateEvalClass(zfunctions.asClassNode(ptr), flags),
        .yield_expr => |y| if (y.argument) |a| try validateEvalNode(a, flags),
        .import_call => |ic| {
            try validateEvalNode(ic.specifier, flags);
            if (ic.options) |o| try validateEvalNode(o, flags);
        },
        .new_target => if (!flags.allow_new_target) return error.InvalidNewTarget,
        .number_literal, .bigint_literal, .string_literal, .boolean_literal, .null_literal, .regex_literal, .this_expr, .import_meta => {},
    }
}

/// Parse and run `src` (an `eval` string) as a program in a fresh child of
/// `scope`. Always-strict, so eval gets its own scope and declarations
/// don't leak. A parse error becomes a catchable SyntaxError; a thrown
/// exception from the code propagates. Returns eval's completion value.
pub fn evalSource(self: *Interpreter, scope: *Environment, src: []const u8) anyerror!JSValue {
    return evalSourceImpl(self, scope, src, true);
}

pub fn evalSourceIndirect(self: *Interpreter, scope: *Environment, src: []const u8) anyerror!JSValue {
    return evalSourceImpl(self, scope, src, false);
}

fn evalIndirectParsed(self: *Interpreter, scope: *Environment, program: []const *zstatements.Statement, is_eval_strict: bool) anyerror!JSValue {
    const prev_strict = self.strict_mode;
    const prev_sloppy_eval = self.in_sloppy_eval;
    self.strict_mode = is_eval_strict;
    self.in_sloppy_eval = !is_eval_strict;
    defer {
        self.strict_mode = prev_strict;
        self.in_sloppy_eval = prev_sloppy_eval;
    }

    const var_env = self.global_var_env orelse self.script_env orelse scope;
    if (!is_eval_strict) {
        try evalValidateGlobalDecls(self, var_env, program);
        try evalHoistVarScope(self, var_env, program);
        // Hoist top-level function declarations onto global var_env (CreateGlobalFunctionBinding(fn, V, true))
        for (program) |stmt| {
            if (stmt.data == .function_declaration) {
                const fnode = zfunctions.asFunctionNode(stmt.data.function_declaration);
                const name = fnode.kind.function_decl.name;
                const value = try self.makeClosure(var_env, fnode);
                try evalCreateGlobalFunctionBinding(self, var_env, name, value);
            }
        }
        const lex_scope = try self.gcChildEnv(var_env);
        // Hoist only lexical declarations (let/const/class) in lex_scope
        for (program) |stmt| {
            switch (stmt.data) {
                .variable => |v| if (v.kind != .@"var") {
                    for (v.declarators) |decl| try self.markPatternTDZ(lex_scope, decl.pattern);
                    if (v.kind == .@"const" or v.kind == .using or v.kind == .await_using) {
                        for (v.declarators) |decl| try self.markPatternConst(lex_scope, decl.pattern);
                    }
                },
                .class_declaration => |ptr| {
                    const cnode = zfunctions.asClassNode(ptr);
                    const name = cnode.name.?;
                    if (lex_scope.declaresLocally(name)) {
                        return self.throwError(.syntax_error, "Identifier '{s}' has already been declared", .{name});
                    }
                    try lex_scope.markTDZ(self.gc_allocator, name);
                },
                else => {},
            }
        }
        const this_val = if (self.global_object) |go| go else JSValue.UNDEFINED;
        var last: JSValue = JSValue.UNDEFINED;
        errdefer last.deinit();
        for (program) |stmt| {
            if (stmt.data == .function_declaration) continue;
            if (try tryRunProgramBytecode(self, lex_scope, &.{stmt}, this_val, false, false)) |val| {
                if (stmt.data != .variable and stmt.data != .empty and stmt.data != .class_declaration) {
                    last.deinit();
                    last = val;
                } else {
                    val.deinit();
                }
                continue;
            }
            if (self.compile_options.use_bytecode_vm) return error.UnsupportedSyntax;
            const c = try self.evalStatement(lex_scope, stmt);
            if (c.type != .normal) {
                last.deinit();
                return c.value;
            }
            if (!c.empty and stmt.data != .variable and stmt.data != .empty and stmt.data != .class_declaration) {
                last.deinit();
                last = c.value;
            } else {
                c.value.deinit();
            }
        }
        return last;
    }
    const eval_scope = try self.gcChildEnv(var_env);
    const this_val = if (self.global_object) |go| go else JSValue.UNDEFINED;
    if (try tryRunProgramBytecode(self, eval_scope, program, this_val, false, true)) |val| {
        return val;
    }
    if (self.compile_options.use_bytecode_vm) return error.UnsupportedSyntax;
    const c = try self.evalBody(eval_scope, program);
    return c.value;
}

/// PerformShadowRealmEval (ECMA-262 ShadowRealm Stage 3):
/// Phase 1 (parse & early errors) throws `SyntaxError` in `caller_realm`.
/// Phase 2 (evaluation in `target_realm`) catches any abrupt completion and
/// throws a fresh `TypeError` in `caller_realm`.
pub fn evalShadowRealmSource(
    self: *Interpreter,
    target_realm: *interpreter_mod.Realm,
    caller_realm: *interpreter_mod.Realm,
    src: []const u8,
) anyerror!JSValue {
    const ast_arena = self.arena_state.allocator();
    const owned_src = try ast_arena.dupe(u8, src);
    const prev_source = self.current_source;
    defer self.current_source = prev_source;

    // Phase 1: parse & early-error validation in caller_realm.
    const prev_caller = self.switchRealm(caller_realm);
    defer self.restoreRealm(prev_caller);

    const parsed = @import("interpreter_class.zig").parseProgramWithAsi(
        ast_arena,
        owned_src,
        self.stack_limit,
        false,
    ) catch |err| switch (err) {
        error.MaxNestingDepthExceeded => return self.throwError(.range_error, "Maximum call stack size exceeded", .{}),
        else => return self.throwError(.syntax_error, "Invalid or unexpected token in ShadowRealm.prototype.evaluate", .{}),
    };
    self.current_source = parsed.source;
    const program = parsed.program;
    const is_eval_strict = hasUseStrict(program);

    interpreter_mod.normalizePrivateInProgramMode(ast_arena, parsed.source, program, is_eval_strict) catch |err| switch (err) {
        error.InvalidOctalLiteral => return self.throwError(.syntax_error, "Octal literals are not allowed in strict mode", .{}),
        error.InvalidStrictAssignment => return self.throwError(.syntax_error, "Unexpected eval or arguments in strict mode", .{}),
        else => return err,
    };
    {
        var declared_privates: std.StringHashMapUnmanaged(void) = .empty;
        defer declared_privates.deinit(ast_arena);
        for (program) |stmt| {
            if (!try @import("interpreter_class.zig").validatePrivateInStatement(ast_arena, stmt, &declared_privates)) {
                return self.throwError(.syntax_error, "Private field must be declared in an enclosing class", .{});
            }
        }
    }
    for (program) |stmt| {
        validateTopLevelFlow(stmt, false, false) catch {
            return self.throwError(.syntax_error, "Illegal return, break, or continue statement in ShadowRealm.prototype.evaluate", .{});
        };
    }
    const flags = EvalValidFlags{
        .allow_arguments = true,
        .allow_super_call = false,
        .allow_super_property = false,
        .allow_new_target = false,
    };
    for (program) |stmt| {
        validateEvalStatement(stmt, flags) catch |err| switch (err) {
            error.InvalidArguments => return self.throwError(.syntax_error, "'arguments' is not allowed here", .{}),
            error.InvalidSuperCall => return self.throwError(.syntax_error, "'super' call unexpected here", .{}),
            error.InvalidSuperProperty => return self.throwError(.syntax_error, "'super' keyword unexpected here", .{}),
            error.InvalidNewTarget => return self.throwError(.syntax_error, "'new.target' expression is not allowed here", .{}),
        };
    }

    // Phase 2: evaluate inside target_realm; any abrupt completion becomes caller_realm.TypeError.
    const prev_target = self.switchRealm(target_realm);
    const scope = self.global_var_env orelse self.script_env orelse self.global_env;
    const result = evalIndirectParsed(self, scope, program, is_eval_strict) catch |err0| {
        self.restoreRealm(prev_target);
        const err = self.throwIfGap(err0);
        if (err == error.JsThrow) {
            if (self.pending_exception) |ex| {
                ex.deinit();
                self.pending_exception = null;
            }
            return self.throwError(.type_error, "ShadowRealm evaluation threw an error", .{});
        }
        return err;
    };
    self.restoreRealm(prev_target);
    return result;
}

fn evalSourceImpl(self: *Interpreter, scope: *Environment, src: []const u8, is_direct: bool) anyerror!JSValue {
    const ast_arena = self.arena_state.allocator();
    // The AST points into its source text (identifiers, string bodies),
    // and `src` belongs to the caller's string, which can die as soon as
    // eval() returns -- while functions defined in the code live on. The
    // arena copy lives as long as the AST.
    const owned_src = try ast_arena.dupe(u8, src);
    const prev_source = self.current_source;
    defer self.current_source = prev_source;
    const parsed = @import("interpreter_class.zig").parseProgramWithAsi(
        ast_arena,
        owned_src,
        self.stack_limit,
        is_direct and scope.allowsNewTarget(),
    ) catch |err| switch (err) {
        error.MaxNestingDepthExceeded => return self.throwError(.range_error, "Maximum call stack size exceeded", .{}),
        else => return self.throwError(.syntax_error, "Invalid or unexpected token in eval", .{}),
    };
    self.current_source = parsed.source;
    const program = parsed.program;
    const eval_is_strict = (is_direct and (self.strict_mode or !self.in_sloppy_eval)) or hasUseStrict(program);
    interpreter_mod.normalizePrivateInProgramMode(ast_arena, parsed.source, program, eval_is_strict) catch |err| switch (err) {
        error.InvalidOctalLiteral => return self.throwError(.syntax_error, "Octal literals are not allowed in strict mode", .{}),
        error.InvalidStrictAssignment => return self.throwError(.syntax_error, "Unexpected eval or arguments in strict mode", .{}),
        else => return err,
    };
    {
        var declared_privates: std.StringHashMapUnmanaged(void) = .empty;
        defer declared_privates.deinit(ast_arena);
        if (is_direct) {
            var cur: ?*interpreter_mod.ClassCtx = if (scope.resolvePrivateCtx()) |p| interpreter_mod.classCtxFromOpaque(p) else null;
            while (cur) |cctx| : (cur = cctx.outer_private_ctx) {
                for (cctx.private_names) |pn| {
                    const with_hash = if (pn.len > 0 and pn[0] == '#') pn else try std.fmt.allocPrint(ast_arena, "#{s}", .{pn});
                    try declared_privates.put(ast_arena, with_hash, {});
                }
            }
        }
        for (program) |stmt| {
            if (!try @import("interpreter_class.zig").validatePrivateInStatement(ast_arena, stmt, &declared_privates)) {
                return self.throwError(.syntax_error, "Private field must be declared in an enclosing class", .{});
            }
        }
    }
    const flags = EvalValidFlags{
        .allow_arguments = !is_direct or !scope.isInFieldInitializer(),
        .allow_super_call = is_direct and scope.allowsSuperCall(),
        .allow_super_property = is_direct and scope.allowsSuperProperty(),
        .allow_new_target = is_direct and scope.allowsNewTarget(),
    };
    for (program) |stmt| {
        validateTopLevelFlow(stmt, false, false) catch {
            return self.throwError(.syntax_error, "Illegal return, break, or continue statement in eval", .{});
        };
    }
    if (!flags.allow_arguments or !flags.allow_super_call or !flags.allow_super_property or !flags.allow_new_target) {
        for (program) |stmt| {
            validateEvalStatement(stmt, flags) catch |err| switch (err) {
                error.InvalidArguments => return self.throwError(.syntax_error, "'arguments' is not allowed in class field initializer", .{}),
                error.InvalidSuperCall => return self.throwError(.syntax_error, "'super' call unexpected here", .{}),
                error.InvalidSuperProperty => return self.throwError(.syntax_error, "'super' keyword unexpected here", .{}),
                error.InvalidNewTarget => return self.throwError(.syntax_error, "'new.target' expression is not allowed here", .{}),
            };
        }
    }
    if (!is_direct) {
        return evalIndirectParsed(self, scope, program, hasUseStrict(program));
    }
    const eval_scope = try self.gcChildEnv(scope);
    const this_val = eval_scope.resolveThis();
    defer this_val.deinit();
    if (try tryRunProgramBytecode(self, eval_scope, program, this_val, false, true)) |val| {
        return val;
    }
    if (self.compile_options.use_bytecode_vm) return error.UnsupportedSyntax;
    const c = try self.evalBody(eval_scope, program);
    return c.value;
}

fn validateTopLevelFlow(stmt: *const zstatements.Statement, in_loop: bool, in_switch: bool) error{InvalidFlow}!void {
    switch (stmt.data) {
        .return_stmt => return error.InvalidFlow,
        .continue_stmt => if (!in_loop) return error.InvalidFlow,
        .break_stmt => |label| if (!in_loop and !in_switch and label == null) return error.InvalidFlow,
        .block => |stmts| for (stmts) |s| try validateTopLevelFlow(s, in_loop, in_switch),
        .if_stmt => |s| {
            try validateTopLevelFlow(s.consequent, in_loop, in_switch);
            if (s.alternate) |alt| try validateTopLevelFlow(alt, in_loop, in_switch);
        },
        .while_stmt => |s| try validateTopLevelFlow(s.body, true, in_switch),
        .do_while => |s| try validateTopLevelFlow(s.body, true, in_switch),
        .for_stmt => |s| try validateTopLevelFlow(s.body, true, in_switch),
        .switch_stmt => |s| for (s.cases) |c| for (c.consequent) |cs| try validateTopLevelFlow(cs, in_loop, true),
        .try_stmt => |s| {
            try validateTopLevelFlow(s.block, in_loop, in_switch);
            if (s.handler) |h| try validateTopLevelFlow(h.body, in_loop, in_switch);
            if (s.finalizer) |fin| try validateTopLevelFlow(fin, in_loop, in_switch);
        },
        .labelled => |s| try validateTopLevelFlow(s.body, in_loop, in_switch),
        .with_stmt => |s| try validateTopLevelFlow(s.body, in_loop, in_switch),
        else => {},
    }
}

fn evalCreateGlobalVarBinding(self: *Interpreter, var_env: *Environment, name: []const u8) anyerror!void {
    if (var_env.containsBinding(name)) return;
    if (self.global_object) |go| {
        const go_obj = &go.asObject().value;
        if (go_obj.getOwnRecord(name)) |rec| {
            const init_val = if (rec.isAccessor()) JSValue.UNDEFINED else rec.value.retain();
            try var_env.define(self.gc_allocator, name, init_val);
            if (!self.global_var_names.contains(name)) {
                try self.eval_var_names.put(self.gc_allocator, name, {});
            }
            return;
        }
    }
    if (self.global_env.getLocalBinding(name)) |gv| {
        try var_env.define(self.gc_allocator, name, gv.retain());
        if (!self.global_var_names.contains(name)) {
            try self.eval_var_names.put(self.gc_allocator, name, {});
        }
        return;
    }
    try var_env.define(self.gc_allocator, name, JSValue.UNDEFINED);
    if (!self.global_var_names.contains(name)) {
        try self.eval_var_names.put(self.gc_allocator, name, {});
    }
}

fn evalCreateGlobalFunctionBinding(self: *Interpreter, var_env: *Environment, name: []const u8, value: JSValue) anyerror!void {
    if (self.global_object) |go| {
        const go_obj = &go.asObject().value;
        if (go_obj.getOwnRecordMut(name)) |rec| {
            if (rec.descriptor.configurable) {
                if (rec.isAccessor()) {
                    const og = rec.getter;
                    const os = rec.setter;
                    rec.getter = null;
                    rec.setter = null;
                    if (og) |x| x.deinit();
                    if (os) |x| x.deinit();
                    rec.descriptor.is_accessor = false;
                }
                const old = rec.value;
                rec.value = value.retain();
                old.deinit();
                rec.descriptor.writable = true;
                rec.descriptor.enumerable = true;
                rec.descriptor.configurable = true;
            } else {
                const old = rec.value;
                rec.value = value.retain();
                old.deinit();
            }
        }
    }
    if (self.global_env.containsBinding(name) and !self.global_var_names.contains(name)) {
        _ = self.global_builtin_names.remove(name);
    }
    try var_env.define(self.gc_allocator, name, value);
    if (!self.global_var_names.contains(name)) {
        try self.eval_var_names.put(self.gc_allocator, name, {});
    }
}

fn evalHoistVarPattern(self: *Interpreter, var_env: *Environment, pat: *const zstatements.BindingPattern) anyerror!void {
    switch (pat.*) {
        .identifier => |id| try evalCreateGlobalVarBinding(self, var_env, id.name),
        .array => |arr| {
            for (arr.elements) |maybe_el| if (maybe_el) |el| try evalHoistVarPattern(self, var_env, el.pattern);
            if (arr.rest) |r| try evalHoistVarPattern(self, var_env, r);
        },
        .object => |obj| {
            for (obj.properties) |p| try evalHoistVarPattern(self, var_env, p.value);
            if (obj.rest) |r| try evalCreateGlobalVarBinding(self, var_env, r.name);
        },
    }
}

fn evalHoistVarScope(self: *Interpreter, var_env: *Environment, stmts: []const *zstatements.Statement) anyerror!void {
    for (stmts) |stmt| {
        switch (stmt.data) {
            .variable => |v| if (v.kind == .@"var") {
                for (v.declarators) |d| try evalHoistVarPattern(self, var_env, d.pattern);
            },
            .block => |inner| try evalHoistVarScope(self, var_env, inner),
            .if_stmt => |i| {
                try evalHoistVarScope(self, var_env, &.{i.consequent});
                if (i.alternate) |alt| try evalHoistVarScope(self, var_env, &.{alt});
            },
            .while_stmt => |w| try evalHoistVarScope(self, var_env, &.{w.body}),
            .do_while => |d| try evalHoistVarScope(self, var_env, &.{d.body}),
            .for_stmt => |f| {
                switch (f.head) {
                    .c_style => |cs| if (cs.init) |init| switch (init) {
                        .decl => |d| if (d.kind == .@"var") for (d.declarators) |decl| try evalHoistVarPattern(self, var_env, decl.pattern),
                        else => {},
                    },
                    .for_in => |fi| switch (fi.binding) {
                        .declared => |d| if (d.kind == .@"var") try evalHoistVarPattern(self, var_env, d.pattern),
                        else => {},
                    },
                    .for_of => |fo| switch (fo.binding) {
                        .declared => |d| if (d.kind == .@"var") try evalHoistVarPattern(self, var_env, d.pattern),
                        else => {},
                    },
                }
                try evalHoistVarScope(self, var_env, &.{f.body});
            },
            .try_stmt => |t| {
                try evalHoistVarScope(self, var_env, &.{t.block});
                if (t.handler) |h| try evalHoistVarScope(self, var_env, &.{h.body});
                if (t.finalizer) |fin| try evalHoistVarScope(self, var_env, &.{fin});
            },
            .switch_stmt => |s| for (s.cases) |sc| try evalHoistVarScope(self, var_env, sc.consequent),
            .labelled => |l| try evalHoistVarScope(self, var_env, &.{l.body}),
            else => {},
        }
    }
}

fn isLexicallyDeclaredInGlobal(self: *Interpreter, var_env: *Environment, name: []const u8) bool {
    return var_env.declaresLocally(name) and !self.global_var_names.contains(name) and !self.eval_var_names.contains(name);
}

fn hasRestrictedGlobalProperty(self: *Interpreter, name: []const u8) bool {
    if (std.mem.eql(u8, name, "NaN") or std.mem.eql(u8, name, "Infinity") or std.mem.eql(u8, name, "undefined")) return true;
    if (self.global_var_names.contains(name)) return true;
    if (self.global_object) |go| {
        if (go.asObject().value.getOwnRecord(name)) |rec| {
            return !rec.descriptor.configurable;
        }
    }
    return false;
}

pub fn globalValidateScriptDecls(self: *Interpreter, var_env: *Environment, stmts: []const *zstatements.Statement) anyerror!void {
    const arena = self.gc_allocator;
    var lex_names: std.StringHashMapUnmanaged(void) = .empty;
    defer lex_names.deinit(arena);
    var var_names: std.ArrayList([]const u8) = .empty;
    defer var_names.deinit(arena);
    var fn_names: std.ArrayList([]const u8) = .empty;
    defer fn_names.deinit(arena);

    for (stmts) |stmt| {
        validateTopLevelFlow(stmt, false, false) catch {
            return self.throwError(.syntax_error, "Illegal return, break, or continue statement in script", .{});
        };
        switch (stmt.data) {
            .variable => |v| if (v.kind != .@"var") {
                for (v.declarators) |d| try collectLexPatternNames(self, arena, d.pattern, &lex_names);
            },
            .class_declaration => |ptr| {
                const name = zfunctions.asClassNode(ptr).name.?;
                if (lex_names.contains(name)) {
                    return self.throwError(.syntax_error, "Identifier '{s}' has already been declared", .{name});
                }
                try lex_names.put(arena, name, {});
            },
            .function_declaration => |ptr| {
                const name = zfunctions.asFunctionNode(ptr).kind.function_decl.name;
                try fn_names.append(arena, name);
                try var_names.append(arena, name);
            },
            else => {},
        }
    }
    try collectHoistedVarNames(arena, stmts, &var_names);

    var lex_it = lex_names.keyIterator();
    while (lex_it.next()) |k| {
        const name = k.*;
        if (self.global_var_names.contains(name)) {
            return self.throwError(.syntax_error, "Identifier '{s}' has already been declared", .{name});
        }
        if (isLexicallyDeclaredInGlobal(self, var_env, name)) {
            return self.throwError(.syntax_error, "Identifier '{s}' has already been declared", .{name});
        }
        if (hasRestrictedGlobalProperty(self, name)) {
            return self.throwError(.syntax_error, "Identifier '{s}' has already been declared", .{name});
        }
    }
    for (var_names.items) |name| {
        if (lex_names.contains(name) or isLexicallyDeclaredInGlobal(self, var_env, name)) {
            return self.throwError(.syntax_error, "Identifier '{s}' has already been declared", .{name});
        }
    }
    for (fn_names.items) |name| {
        try evalCheckGlobalBinding(self, var_env, name, true);
    }
    for (var_names.items) |name| {
        try evalCheckGlobalBinding(self, var_env, name, false);
    }
}

fn collectLexPatternNames(self: *Interpreter, arena: Allocator, pat: *const zstatements.BindingPattern, set: *std.StringHashMapUnmanaged(void)) anyerror!void {
    switch (pat.*) {
        .identifier => |id| {
            if (set.contains(id.name)) {
                return self.throwError(.syntax_error, "Identifier '{s}' has already been declared", .{id.name});
            }
            try set.put(arena, id.name, {});
        },
        .array => |arr| {
            for (arr.elements) |maybe_el| if (maybe_el) |el| try collectLexPatternNames(self, arena, el.pattern, set);
            if (arr.rest) |r| try collectLexPatternNames(self, arena, r, set);
        },
        .object => |obj| {
            for (obj.properties) |p| try collectLexPatternNames(self, arena, p.value, set);
            if (obj.rest) |r| {
                if (set.contains(r.name)) {
                    return self.throwError(.syntax_error, "Identifier '{s}' has already been declared", .{r.name});
                }
                try set.put(arena, r.name, {});
            }
        },
    }
}

fn collectVarPatternNames(arena: Allocator, pat: *const zstatements.BindingPattern, list: *std.ArrayList([]const u8)) !void {
    switch (pat.*) {
        .identifier => |id| try list.append(arena, id.name),
        .array => |arr| {
            for (arr.elements) |maybe_el| if (maybe_el) |el| try collectVarPatternNames(arena, el.pattern, list);
            if (arr.rest) |r| try collectVarPatternNames(arena, r, list);
        },
        .object => |obj| {
            for (obj.properties) |p| try collectVarPatternNames(arena, p.value, list);
            if (obj.rest) |r| try list.append(arena, r.name);
        },
    }
}

fn collectHoistedVarNames(arena: Allocator, stmts: []const *zstatements.Statement, list: *std.ArrayList([]const u8)) !void {
    for (stmts) |stmt| {
        switch (stmt.data) {
            .variable => |v| if (v.kind == .@"var") {
                for (v.declarators) |d| try collectVarPatternNames(arena, d.pattern, list);
            },
            .block => |inner| try collectHoistedVarNames(arena, inner, list),
            .if_stmt => |i| {
                try collectHoistedVarNames(arena, &.{i.consequent}, list);
                if (i.alternate) |alt| try collectHoistedVarNames(arena, &.{alt}, list);
            },
            .while_stmt => |w| try collectHoistedVarNames(arena, &.{w.body}, list),
            .do_while => |d| try collectHoistedVarNames(arena, &.{d.body}, list),
            .for_stmt => |f| {
                switch (f.head) {
                    .c_style => |cs| if (cs.init) |init| switch (init) {
                        .decl => |d| if (d.kind == .@"var") for (d.declarators) |decl| try collectVarPatternNames(arena, decl.pattern, list),
                        else => {},
                    },
                    .for_in => |fi| switch (fi.binding) {
                        .declared => |d| if (d.kind == .@"var") try collectVarPatternNames(arena, d.pattern, list),
                        else => {},
                    },
                    .for_of => |fo| switch (fo.binding) {
                        .declared => |d| if (d.kind == .@"var") try collectVarPatternNames(arena, d.pattern, list),
                        else => {},
                    },
                }
                try collectHoistedVarNames(arena, &.{f.body}, list);
            },
            .try_stmt => |t| {
                try collectHoistedVarNames(arena, &.{t.block}, list);
                if (t.handler) |h| try collectHoistedVarNames(arena, &.{h.body}, list);
                if (t.finalizer) |fin| try collectHoistedVarNames(arena, &.{fin}, list);
            },
            .switch_stmt => |s| for (s.cases) |sc| try collectHoistedVarNames(arena, sc.consequent, list),
            .labelled => |l| try collectHoistedVarNames(arena, &.{l.body}, list),
            else => {},
        }
    }
}

pub fn evalScriptSource(self: *Interpreter, src: []const u8) anyerror!JSValue {
    const ast_arena = self.arena_state.allocator();
    const owned_src = try ast_arena.dupe(u8, src);
    const prev_source = self.current_source;
    defer self.current_source = prev_source;
    const parsed = @import("interpreter_class.zig").parseProgramWithAsi(
        ast_arena,
        owned_src,
        self.stack_limit,
        false,
    ) catch |err| switch (err) {
        error.MaxNestingDepthExceeded => return self.throwError(.range_error, "Maximum call stack size exceeded", .{}),
        else => return self.throwError(.syntax_error, "Invalid or unexpected token in evalScript", .{}),
    };
    self.current_source = parsed.source;
    const program = parsed.program;
    const prev_strict = self.strict_mode;
    self.strict_mode = hasUseStrict(program);
    defer self.strict_mode = prev_strict;

    interpreter_mod.normalizePrivateInProgramMode(ast_arena, parsed.source, program, self.strict_mode) catch |err| switch (err) {
        error.InvalidOctalLiteral => return self.throwError(.syntax_error, "Octal literals are not allowed in strict mode", .{}),
        error.InvalidStrictAssignment => return self.throwError(.syntax_error, "Unexpected eval or arguments in strict mode", .{}),
        else => return err,
    };

    const var_env = self.global_var_env orelse self.script_env orelse self.global_env;
    globalValidateScriptDecls(self, var_env, program) catch |err| switch (err) {
        error.InvalidFlow => return self.throwError(.syntax_error, "Illegal return, break, or continue statement in script", .{}),
        else => return err,
    };
    const this_val = if (self.global_object) |go| go else JSValue.UNDEFINED;
    if (try tryRunProgramBytecode(self, var_env, program, this_val, true, true)) |val| {
        return val;
    }
    if (self.compile_options.use_bytecode_vm) return error.UnsupportedSyntax;
    const c = try self.evalBody(var_env, program);
    return c.value;
}

fn evalCheckGlobalBinding(self: *Interpreter, var_env: *Environment, name: []const u8, is_func: bool) anyerror!void {
    if (isLexicallyDeclaredInGlobal(self, var_env, name)) {
        return self.throwError(.syntax_error, "Identifier '{s}' has already been declared", .{name});
    }
    if (is_func and (std.mem.eql(u8, name, "NaN") or std.mem.eql(u8, name, "Infinity") or std.mem.eql(u8, name, "undefined"))) {
        return self.throwError(.type_error, "Cannot redefine property: {s}", .{name});
    }
    if (self.global_object) |go| {
        const go_obj = &go.asObject().value;
        if (go_obj.getOwnRecord(name)) |rec| {
            if (is_func and !rec.descriptor.configurable) {
                if (rec.isAccessor() or !rec.descriptor.writable or !rec.descriptor.enumerable) {
                    return self.throwError(.type_error, "Cannot redefine property: {s}", .{name});
                }
            }
        } else if (!go_obj.is_extensible and !var_env.declaresLocally(name) and !self.global_env.declaresLocally(name)) {
            return self.throwError(.type_error, "Cannot define property {s}, object is not extensible", .{name});
        }
    }
}

fn evalCheckPatternGlobal(self: *Interpreter, var_env: *Environment, pat: *const zstatements.BindingPattern) anyerror!void {
    switch (pat.*) {
        .identifier => |id| try evalCheckGlobalBinding(self, var_env, id.name, false),
        .array => |arr| {
            for (arr.elements) |maybe_el| if (maybe_el) |el| try evalCheckPatternGlobal(self, var_env, el.pattern);
            if (arr.rest) |r| try evalCheckPatternGlobal(self, var_env, r);
        },
        .object => |obj| {
            for (obj.properties) |p| try evalCheckPatternGlobal(self, var_env, p.value);
            if (obj.rest) |r| try evalCheckGlobalBinding(self, var_env, r.name, false);
        },
    }
}

fn evalValidateGlobalDecls(self: *Interpreter, var_env: *Environment, stmts: []const *zstatements.Statement) anyerror!void {
    for (stmts) |stmt| {
        switch (stmt.data) {
            .function_declaration => |ptr| {
                const name = zfunctions.asFunctionNode(ptr).kind.function_decl.name;
                try evalCheckGlobalBinding(self, var_env, name, true);
            },
            .variable => |v| if (v.kind == .@"var") {
                for (v.declarators) |d| try evalCheckPatternGlobal(self, var_env, d.pattern);
            },
            .block => |inner| try evalValidateGlobalDecls(self, var_env, inner),
            .if_stmt => |i| {
                try evalValidateGlobalDecls(self, var_env, &.{i.consequent});
                if (i.alternate) |alt| try evalValidateGlobalDecls(self, var_env, &.{alt});
            },
            .while_stmt => |w| try evalValidateGlobalDecls(self, var_env, &.{w.body}),
            .do_while => |d| try evalValidateGlobalDecls(self, var_env, &.{d.body}),
            .for_stmt => |f| {
                switch (f.head) {
                    .c_style => |cs| if (cs.init) |init| switch (init) {
                        .decl => |d| if (d.kind == .@"var") for (d.declarators) |decl| try evalCheckPatternGlobal(self, var_env, decl.pattern),
                        else => {},
                    },
                    .for_in => |fi| switch (fi.binding) {
                        .declared => |d| if (d.kind == .@"var") try evalCheckPatternGlobal(self, var_env, d.pattern),
                        else => {},
                    },
                    .for_of => |fo| switch (fo.binding) {
                        .declared => |d| if (d.kind == .@"var") try evalCheckPatternGlobal(self, var_env, d.pattern),
                        else => {},
                    },
                }
                try evalValidateGlobalDecls(self, var_env, &.{f.body});
            },
            .try_stmt => |t| {
                try evalValidateGlobalDecls(self, var_env, &.{t.block});
                if (t.handler) |h| try evalValidateGlobalDecls(self, var_env, &.{h.body});
                if (t.finalizer) |fin| try evalValidateGlobalDecls(self, var_env, &.{fin});
            },
            .switch_stmt => |s| for (s.cases) |sc| try evalValidateGlobalDecls(self, var_env, sc.consequent),
            .labelled => |l| try evalValidateGlobalDecls(self, var_env, &.{l.body}),
            else => {},
        }
    }
}

/// Installs a host-provided global binding (QuickJS-libc-style: the
/// engine stays free of any runtime concern; hosts like z-run add
/// their `os`/`std` objects through this). Retains the value. Define
/// BEFORE the first run() if user code must see it from the first
/// statement (globals land in global_env, above the script scope, so
/// user `let`/`const` may shadow them -- exactly like `console`).
pub fn defineGlobal(self: *Interpreter, name: []const u8, value: JSValue) !void {
    try self.global_env.define(self.gc_allocator, name, value.retain());
}

// ===== Promise jobs and timers (the engine side of the event loop) =====
//
// The QuickJS contract: the engine owns the MICROTASK queue and
// exposes it (hasPendingJobs/runPendingJob) for the host to drain;
// run() drains it itself as a convenience for script-shaped usage.
// Handlers are ordinary Callables -- JS closures and native functions
// (Promise.all's bookkeeping) go through the exact same path.

pub fn hasPendingJobs(self: *Interpreter) bool {
    return self.pending_jobs.items.len != 0;
}

/// Runs ONE pending promise job (FIFO). A handler that throws rejects
/// the job's derived promise -- the exception never escapes here; a
/// rejection nobody subscribed to is silently dropped (unhandled-
/// rejection tracking is a documented gap).
pub fn runPendingJob(self: *Interpreter) anyerror!void {
    if (self.pending_jobs.items.len == 0) return;
    const job = self.pending_jobs.orderedRemove(0);
    const arena = self.gc_allocator;
    // The job holds its own reference to its argument and handler (the
    // promise that queued it may be gone by now); dropped once it ran.
    defer {
        job.argument.deinit();
        if (job.handler) |h| h.deinit();
    }

    const handler = job.handler orelse {
        // Pass-through: adoption and the missing side of .then/.catch.
        if (job.derived) |d| {
            if (job.rejected) {
                try self.settlePromise(d, .rejected, job.argument);
            } else {
                try self.resolvePromise(d, job.argument);
            }
        }
        return;
    };
    const result = self.invokeFunctionAlloc(handler, arena, JSValue.UNDEFINED, &.{job.argument}) catch |err0| {
        const err = self.throwIfGap(err0);
        if (err != error.JsThrow) return err;
        const ex = self.pending_exception.?;
        self.pending_exception = null;
        if (job.derived) |d| try self.settlePromise(d, .rejected, ex);
        return;
    };
    if (job.derived) |d| try self.resolvePromise(d, result);
}

fn thenableJobCall(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    _ = this_value;
    const c: *builtins.FinallyCtx = @ptrCast(@alignCast(ctx));
    const self = c.interp;
    const thenable = if (args.len > 0) args[0] else JSValue.UNDEFINED;
    const cap = try allocator.create(builtins.PromiseCapCtx);
    cap.* = .{ .interp = self, .promise = c.aux.retain() };
    try self.gcTrackPromiseCapCtx(cap);
    const resolve_fn = try self.gcNewFunction(.{ .ctx = cap, .name = "", .arity = 1, .call = builtins.capResolve });
    const reject_fn = try self.gcNewFunction(.{ .ctx = cap, .name = "", .arity = 1, .call = builtins.capReject });
    const res = self.invokeFunctionAlloc(c.handler, allocator, thenable, &.{ resolve_fn, reject_fn }) catch |err0| {
        const err = self.throwIfGap(err0);
        if (err != error.JsThrow) return err;
        const ex = self.pending_exception.?;
        self.pending_exception = null;
        if (!cap.already_resolved) {
            cap.already_resolved = true;
            try self.rejectPromiseValue(c.aux, ex);
        } else {
            ex.deinit();
        }
        return JSValue.UNDEFINED;
    };
    res.deinit();
    return JSValue.UNDEFINED;
}

/// ECMA-262 27.2.1.3.2 resolve: resolving with itself is the spec's
/// chaining-cycle TypeError; resolving with an object/promise checks
/// for a callable `then` property (enqueueing a PromiseResolveThenableJob
/// if custom, or fast-subscribing if native Promise); anything else fulfills.
pub fn resolvePromise(self: *Interpreter, p: JSValue, value: JSValue) anyerror!void {
    if (value.isPromise()) {
        if (value.asPromise() == p.asPromise()) {
            const cycle = try self.gcNewError(.type_error, "Chaining cycle detected for promise");
            return self.settlePromise(p, .rejected, cycle);
        }
    }
    if (builtins.isObjectLike(value)) {
        const then_val = self.getProperty(value, "then") catch |err0| {
            const err = self.throwIfGap(err0);
            if (err != error.JsThrow) return err;
            const ex = self.pending_exception.?;
            self.pending_exception = null;
            return self.settlePromise(p, .rejected, ex);
        };
        if (then_val.isFunction()) {
            const c = try self.gc_allocator.create(builtins.FinallyCtx);
            c.* = .{ .interp = self, .handler = then_val, .aux = p.retain() };
            try self.gcTrackFinallyCtx(c);
            const job_fn = try self.gcNewFunction(.{ .ctx = c, .name = "", .call = thenableJobCall });
            try self.pending_jobs.append(self.gc_allocator, .{
                .handler = job_fn,
                .argument = value.retain(),
                .rejected = false,
                .derived = null,
            });
            return;
        }
        then_val.deinit();
    }
    try self.settlePromise(p, .fulfilled, value);
}

/// Rejects an EXISTING promise with a reason (executor's reject,
/// Promise.all's fail-fast). Public for builtins.
pub fn rejectPromiseValue(self: *Interpreter, p: JSValue, reason: JSValue) anyerror!void {
    try self.settlePromise(p, .rejected, reason);
}

/// Settles (idempotently -- a second settle is the spec's no-op) and
/// enqueues every stored reaction with the settlement.
pub fn settlePromise(self: *Interpreter, p: JSValue, state: zvalue.PromiseState, value: JSValue) anyerror!void {
    const arena = self.gc_allocator;
    const reactions = try p.asPromise().value.settle(arena, state, value.retain());
    defer arena.free(reactions);
    for (reactions) |r| {
        try self.pending_jobs.append(arena, .{
            .handler = if (state == .fulfilled) r.on_fulfilled else r.on_rejected,
            .argument = value.retain(),
            .rejected = state == .rejected,
            .derived = r.derived,
        });
    }
}

/// Registers interest in `p`'s settlement: stores the reaction while
/// pending, or enqueues the job immediately if already settled (a
/// .then on a settled promise still runs asynchronously -- through
/// the queue, never inline).
pub fn subscribePromise(self: *Interpreter, p: JSValue, on_fulfilled: ?JSValue, on_rejected: ?JSValue, derived: ?JSValue) anyerror!void {
    const arena = self.gc_allocator;
    const settled = try p.asPromise().value.subscribe(arena, .{
        .on_fulfilled = if (on_fulfilled) |h| h.retain() else null,
        .on_rejected = if (on_rejected) |h| h.retain() else null,
        .derived = if (derived) |d| d.retain() else null,
    }) orelse return;
    try self.pending_jobs.append(arena, .{
        .handler = if (settled.state == .fulfilled) (if (on_fulfilled) |h| h.retain() else null) else (if (on_rejected) |h| h.retain() else null),
        .argument = settled.result.retain(),
        .rejected = settled.state == .rejected,
        // Same double-ownership shape as the pending branch above
        // (which already retains): `derived` is also promiseThen's own
        // return value, so this job needs its own copy too.
        .derived = if (derived) |d| d.retain() else null,
    });
}

/// `p.then(onF, onR)` -- creates and returns the derived promise.
/// Non-callable handlers are ignored (the spec's pass-through).
/// Public for builtins (then/catch/finally/all/race are thin wrappers).
pub fn promiseThen(self: *Interpreter, p: JSValue, on_fulfilled: ?JSValue, on_rejected: ?JSValue) anyerror!JSValue {
    const derived = try self.gcNewPromise();
    try self.subscribePromise(p, on_fulfilled, on_rejected, derived);
    return derived;
}

/// Freshly-fulfilled promise (Promise.resolve on a non-promise).
pub fn fulfilledPromise(self: *Interpreter, value: JSValue) anyerror!JSValue {
    const p = try self.gcNewPromise();
    try self.settlePromise(p, .fulfilled, value);
    return p;
}

pub fn rejectedPromise(self: *Interpreter, reason: JSValue) anyerror!JSValue {
    const p = try self.gcNewPromise();
    try self.settlePromise(p, .rejected, reason);
    return p;
}

// ===== Fibers (generators / async functions) =====

/// Scheduler -> fiber, with current_fiber bookkeeping and fatal
/// (non-JS) error propagation. Returns when the fiber suspends or
/// finishes.
///
/// For an async generator with a request in flight (pending_result_
/// promise != null), ALSO settles that promise once the fiber actually
/// produces something: a yield (resolve with {value,done:false}), a
/// throw (reject), or a normal completion (resolve with
/// {value,done:true}). If the fiber suspended at a plain `await`
/// instead -- nothing produced yet -- the promise stays pending; a
/// later resumeFiber call (driven by that await's own promise settling,
/// via awaitOnFulfilled/awaitOnRejected) will reach this same check
/// again and eventually settle it. This centralizes the settling logic
/// so it doesn't matter whether asyncGeneratorNext or an await-
/// resumption job is the one calling resumeFiber for a given leg.
pub fn resumeFiber(self: *Interpreter, fs: *FiberState) anyerror!void {
    const prev = self.current_fiber;
    const prev_limit = self.stack_limit;
    const prev_in_async_gen = self.in_async_gen_fn;
    self.current_fiber = fs;
    self.stack_limit = fs.fiber.stack_floor + Interpreter.fiber_stack_margin;
    self.in_async_gen_fn = fs.is_generator and fs.is_async;
    fs.fiber.switchTo();
    self.current_fiber = prev;
    self.stack_limit = prev_limit;
    self.in_async_gen_fn = prev_in_async_gen;
    if (fs.is_generator and fs.is_async) {
        if (fs.pending_result_promise) |p| {
            if (fs.yielded) |y| {
                fs.yielded = null;
                fs.pending_result_promise = null;
                try self.resolvePromise(p, try iterResult(self, y, false));
                p.deinit();
            } else if (fs.completed_throw) |ex| {
                fs.completed_throw = null;
                fs.pending_result_promise = null;
                try self.rejectPromiseValue(p, ex);
                p.deinit();
            } else if (fs.completion) |c| {
                fs.completion = null;
                fs.pending_result_promise = null;
                try self.resolvePromise(p, try iterResult(self, c, true));
                p.deinit();
            }
            // Else: suspended at a plain await mid-body -- nothing to
            // settle yet, leave pending_result_promise as-is.
        }
        if (fs.pending_result_promise == null) {
            try drainAsyncGenQueue(self, fs);
        }
    }
    if (fs.fatal_error) |err| {
        fs.fatal_error = null;
        return err;
    }
}

/// The suspend/resume mechanics of ONE `await`: subscribe to the
/// operand's settlement (wrapping a non-promise in an already-fulfilled
/// one, so `await 5` still takes a real trip through the microtask
/// queue -- real semantics), suspend the fiber, and once resumed either
/// return the settled value or re-throw it. Shared by the `.await_expr`
/// evaluator, AsyncGeneratorYield's implicit Await of a yielded value,
/// and `for await`'s per-value Await.
pub fn awaitValue(self: *Interpreter, fs: *FiberState, operand: JSValue) anyerror!JSValue {
    const is_native_promise = if (operand.isPromise()) blk: {
        const ctor_prop = try self.getProperty(operand, "constructor");
        defer ctor_prop.deinit();
        break :blk builtins.isPromiseConstructor(ctor_prop);
    } else false;
    const p = if (is_native_promise)
        operand
    else blk: {
        const fresh = try self.gcNewPromise();
        try self.resolvePromise(fresh, operand);
        break :blk fresh;
    };
    const on_f = try self.gcNewFunction(.{ .ctx = fs, .name = "", .call = awaitOnFulfilled });
    const on_r = try self.gcNewFunction(.{ .ctx = fs, .name = "", .call = awaitOnRejected });
    try self.subscribePromise(p, on_f, on_r, null);
    fs.fiber.suspendSelf();
    if (fs.resume_is_throw) {
        fs.resume_is_throw = false;
        return self.throwValue(fs.takeResumeValue());
    }
    return fs.takeResumeValue();
}

/// A fiber's own copy of its call arguments: the caller releases its
/// references once the call returns, but the body may only bind them
/// later (a generator runs nothing until the first next()), so the
/// FiberState holds a reference to each -- released when it is swept.
fn retainedCopy(allocator: std.mem.Allocator, args: []const JSValue) ![]JSValue {
    const copy = try allocator.dupe(JSValue, args);
    for (copy) |a| _ = a.retain();
    return copy;
}

fn requireSyncGenFiber(self: *Interpreter, this_value: JSValue, comptime method: []const u8) anyerror!*FiberState {
    if (this_value.isObject()) {
        if (self.generator_fibers.get(@intFromPtr(this_value.asObject()))) |fs| {
            if (!fs.is_async) return fs;
        }
    }
    return self.throwError(.type_error, "Method Generator.prototype.{s} called on incompatible receiver", .{method});
}

fn vmGeneratorStep(self: *Interpreter, gen_obj: JSValue, f: *@import("interpreter_gc.zig").VmGeneratorFrame, resume_kind: u8, val: JSValue) anyerror!JSValue {
    if (f.executing) return self.throwError(.type_error, "Generator is already running", .{});
    if (f.state == .suspended_start) {
        if (resume_kind == 2) {
            f.state = .completed;
            return iterResult(self, val, true);
        }
        if (resume_kind == 1) {
            f.state = .completed;
            return self.throwValue(val.retain());
        }
    }
    if (f.state == .completed) {
        if (resume_kind == 2) return iterResult(self, val, true);
        if (resume_kind == 1) return self.throwValue(val.retain());
        return iterResult(self, JSValue.UNDEFINED, true);
    }
    const cb: *const abi_rt.VmBlockHandle = @ptrCast(@alignCast(f.code_block_ptr orelse return error.UnsupportedOpcode));
    f.executing = true;
    defer f.executing = false;
    var out_status: u8 = 0;
    const cr = abi_rt.zvm_resume_generator(self.gcZIntAlloc(), gen_obj.bits, cb, resume_kind, val.bits, @ptrCast(self), &out_status);
    if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) {
        f.state = .completed;
        const err_code: abi_rt.ErrCode = @fromBackingInt(cr.err_code);
        return switch (err_code) {
            .js_throw => error.JsThrow,
            .out_of_memory => error.OutOfMemory,
            .not_implemented => error.NotImplemented,
            .stack_overflow => error.StackOverflow,
            else => error.UnsupportedOpcode,
        };
    }
    const res_val: JSValue = .{ .bits = cr.val };
    if (out_status == 3) {
        // Raw yield* IteratorResult: transfer ownership directly without wrapping.
        return res_val;
    }
    defer res_val.deinit();
    if (out_status == 1) {
        return iterResult(self, res_val, false);
    }
    if (out_status == 2) {
        f.state = .completed;
        return self.throwValue(res_val.retain());
    }
    f.state = .completed;
    return iterResult(self, res_val, true);
}

pub fn generatorProtoNext(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    if (this_value.isObject()) {
        if (unwrapVmGenFrame(this_value.bits)) |f| {
            if (!f.is_async) {
                const v = if (args.len > 0) args[0] else JSValue.UNDEFINED;
                return vmGeneratorStep(self, this_value, f, 0, v);
            }
        }
    }
    const fs = try requireSyncGenFiber(self, this_value, "next");
    return generatorNext(fs, allocator, this_value, args);
}

pub fn generatorProtoReturn(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    if (this_value.isObject()) {
        if (unwrapVmGenFrame(this_value.bits)) |f| {
            if (!f.is_async) {
                const v = if (args.len > 0) args[0] else JSValue.UNDEFINED;
                return vmGeneratorStep(self, this_value, f, 2, v);
            }
        }
    }
    const fs = try requireSyncGenFiber(self, this_value, "return");
    return generatorReturn(fs, allocator, this_value, args);
}

pub fn generatorProtoThrow(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    if (this_value.isObject()) {
        if (unwrapVmGenFrame(this_value.bits)) |f| {
            if (!f.is_async) {
                const v = if (args.len > 0) args[0] else JSValue.UNDEFINED;
                return vmGeneratorStep(self, this_value, f, 1, v);
            }
        }
    }
    const fs = try requireSyncGenFiber(self, this_value, "throw");
    return generatorThrow(fs, allocator, this_value, args);
}

fn rejectIncompatibleAsyncGen(self: *Interpreter, comptime method: []const u8) anyerror!JSValue {
    const p = try self.gcNewPromise();
    errdefer p.deinit();
    const err_obj = try self.gcNewError(.type_error, "Method AsyncGenerator.prototype." ++ method ++ " called on incompatible receiver");
    defer err_obj.deinit();
    try self.settlePromise(p, .rejected, err_obj);
    return p;
}

pub fn asyncGeneratorProtoNext(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    if (this_value.isObject()) {
        if (unwrapVmGenFrame(this_value.bits)) |f| {
            if (f.is_async) {
                if (f.async_gen_ctx) |actx| {
                    const v = if (args.len > 0) args[0] else JSValue.UNDEFINED;
                    return asyncVmGenEnqueue(self, this_value, actx, 0, v);
                }
            }
        }
        if (self.generator_fibers.get(@intFromPtr(this_value.asObject()))) |fs| {
            if (fs.is_async) return asyncGeneratorNext(fs, allocator, this_value, args);
        }
    }
    return rejectIncompatibleAsyncGen(self, "next");
}

pub fn asyncGeneratorProtoReturn(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    if (this_value.isObject()) {
        if (unwrapVmGenFrame(this_value.bits)) |f| {
            if (f.is_async) {
                if (f.async_gen_ctx) |actx| {
                    const v = if (args.len > 0) args[0] else JSValue.UNDEFINED;
                    return asyncVmGenEnqueue(self, this_value, actx, 2, v);
                }
            }
        }
        if (self.generator_fibers.get(@intFromPtr(this_value.asObject()))) |fs| {
            if (fs.is_async) return asyncGeneratorReturn(fs, allocator, this_value, args);
        }
    }
    return rejectIncompatibleAsyncGen(self, "return");
}

pub fn asyncGeneratorProtoThrow(ctx: *anyopaque, allocator: Allocator, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const self: *Interpreter = @ptrCast(@alignCast(ctx));
    if (this_value.isObject()) {
        if (unwrapVmGenFrame(this_value.bits)) |f| {
            if (f.is_async) {
                if (f.async_gen_ctx) |actx| {
                    const v = if (args.len > 0) args[0] else JSValue.UNDEFINED;
                    return asyncVmGenEnqueue(self, this_value, actx, 1, v);
                }
            }
        }
        if (self.generator_fibers.get(@intFromPtr(this_value.asObject()))) |fs| {
            if (fs.is_async) return asyncGeneratorThrow(fs, allocator, this_value, args);
        }
    }
    return rejectIncompatibleAsyncGen(self, "throw");
}

fn asyncVmGenFinishHead(ctx: *@import("interpreter_gc.zig").AsyncVmGenCtx, is_reject: bool, value: JSValue) anyerror!void {
    if (ctx.queue.items.len == 0) return;
    const req = ctx.queue.orderedRemove(0);
    defer req.val.deinit();
    defer req.promise.deinit();
    if (ctx.queue.items.len == 0 and !ctx.gen_obj.isUndefined()) {
        const old_g = ctx.gen_obj;
        ctx.gen_obj = JSValue.UNDEFINED;
        old_g.deinit();
    }
    if (is_reject) {
        try ctx.interp.rejectPromiseValue(req.promise, value);
    } else {
        try ctx.interp.resolvePromise(req.promise, value);
    }
}

fn asyncVmGenAwaitFulfilled(ctx_ptr: *anyopaque, _: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const ctx: *@import("interpreter_gc.zig").AsyncVmGenCtx = @ptrCast(@alignCast(ctx_ptr));
    const v = if (args.len > 0) args[0] else JSValue.UNDEFINED;
    try asyncVmGenRunVm(ctx, 0, v);
    return JSValue.UNDEFINED;
}

fn asyncVmGenAwaitRejected(ctx_ptr: *anyopaque, _: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const ctx: *@import("interpreter_gc.zig").AsyncVmGenCtx = @ptrCast(@alignCast(ctx_ptr));
    const reason = if (args.len > 0) args[0] else JSValue.UNDEFINED;
    try asyncVmGenRunVm(ctx, 1, reason);
    return JSValue.UNDEFINED;
}

fn asyncVmGenYieldReturnFulfilled(ctx_ptr: *anyopaque, _: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const ctx: *@import("interpreter_gc.zig").AsyncVmGenCtx = @ptrCast(@alignCast(ctx_ptr));
    const v = if (args.len > 0) args[0] else JSValue.UNDEFINED;
    try asyncVmGenRunVm(ctx, 2, v);
    return JSValue.UNDEFINED;
}

fn asyncVmGenYieldReturnRejected(ctx_ptr: *anyopaque, _: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const ctx: *@import("interpreter_gc.zig").AsyncVmGenCtx = @ptrCast(@alignCast(ctx_ptr));
    const reason = if (args.len > 0) args[0] else JSValue.UNDEFINED;
    try asyncVmGenRunVm(ctx, 1, reason);
    return JSValue.UNDEFINED;
}

fn asyncVmGenReturnFulfilled(ctx_ptr: *anyopaque, _: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const ctx: *@import("interpreter_gc.zig").AsyncVmGenCtx = @ptrCast(@alignCast(ctx_ptr));
    const self = ctx.interp;
    const v = if (args.len > 0) args[0] else JSValue.UNDEFINED;
    ctx.state = .completed;
    const iter_res = try iterResult(self, v, true);
    defer iter_res.deinit();
    try asyncVmGenFinishHead(ctx, false, iter_res);
    try asyncVmGenResumeNext(ctx);
    return JSValue.UNDEFINED;
}

fn asyncVmGenReturnRejected(ctx_ptr: *anyopaque, _: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const ctx: *@import("interpreter_gc.zig").AsyncVmGenCtx = @ptrCast(@alignCast(ctx_ptr));
    const reason = if (args.len > 0) args[0] else JSValue.UNDEFINED;
    ctx.state = .completed;
    try asyncVmGenFinishHead(ctx, true, reason);
    try asyncVmGenResumeNext(ctx);
    return JSValue.UNDEFINED;
}

fn asyncVmGenPromiseResolve(
    ctx: *@import("interpreter_gc.zig").AsyncVmGenCtx,
    val: JSValue,
    on_f_fn: *const fn (*anyopaque, Allocator, JSValue, []const JSValue) anyerror!JSValue,
    on_r_fn: *const fn (*anyopaque, Allocator, JSValue, []const JSValue) anyerror!JSValue,
    on_sync_throw: *const fn (*@import("interpreter_gc.zig").AsyncVmGenCtx, JSValue) anyerror!void,
) anyerror!void {
    const self = ctx.interp;
    const is_native_promise = if (val.isPromise()) blk: {
        const ctor_prop = self.getProperty(val, "constructor") catch |err0| {
            const err = self.throwIfGap(err0);
            if (err == error.JsThrow) {
                const ex = self.pending_exception orelse JSValue.UNDEFINED;
                self.pending_exception = null;
                defer ex.deinit();
                try on_sync_throw(ctx, ex);
                return;
            }
            return err;
        };
        defer ctor_prop.deinit();
        break :blk builtins.isPromiseConstructor(ctor_prop);
    } else false;
    const awaited_p = if (is_native_promise)
        val.retain()
    else blk: {
        const fresh = try self.gcNewPromise();
        self.resolvePromise(fresh, val) catch |err0| {
            fresh.deinit();
            const err = self.throwIfGap(err0);
            if (err == error.JsThrow) {
                const ex = self.pending_exception orelse JSValue.UNDEFINED;
                self.pending_exception = null;
                defer ex.deinit();
                try on_sync_throw(ctx, ex);
                return;
            }
            return err;
        };
        break :blk fresh;
    };
    defer awaited_p.deinit();
    const on_f = try self.gcNewFunction(.{ .ctx = ctx, .name = "", .call = on_f_fn });
    defer on_f.deinit();
    const on_r = try self.gcNewFunction(.{ .ctx = ctx, .name = "", .call = on_r_fn });
    defer on_r.deinit();
    try self.subscribePromise(awaited_p, on_f, on_r, null);
}

fn asyncVmGenSyncThrowAwait(ctx: *@import("interpreter_gc.zig").AsyncVmGenCtx, ex: JSValue) anyerror!void {
    try asyncVmGenRunVm(ctx, 1, ex);
}

fn asyncVmGenSyncThrowReturn(ctx: *@import("interpreter_gc.zig").AsyncVmGenCtx, ex: JSValue) anyerror!void {
    ctx.state = .completed;
    try asyncVmGenFinishHead(ctx, true, ex);
    try asyncVmGenResumeNext(ctx);
}

fn asyncVmGenAwaitReturn(ctx: *@import("interpreter_gc.zig").AsyncVmGenCtx, val: JSValue) anyerror!void {
    ctx.state = .awaiting_return;
    try asyncVmGenPromiseResolve(ctx, val, asyncVmGenReturnFulfilled, asyncVmGenReturnRejected, asyncVmGenSyncThrowReturn);
}

fn asyncVmGenRunVm(ctx: *@import("interpreter_gc.zig").AsyncVmGenCtx, resume_kind: u8, sent_val: JSValue) anyerror!void {
    const self = ctx.interp;
    ctx.state = .executing;
    const za = self.gcZIntAlloc();
    var out_status: u8 = 0;
    const cr = abi_rt.zvm_resume_generator(za, ctx.gen_obj.bits, ctx.block, resume_kind, sent_val.bits, @ptrCast(self), &out_status);
    if (cr.err_code != @backingInt(abi_rt.ErrCode.ok)) {
        const err_code: abi_rt.ErrCode = @fromBackingInt(cr.err_code);
        ctx.state = .completed;
        if (err_code == .js_throw or out_status == 2) {
            const ex = self.pending_exception orelse JSValue.UNDEFINED;
            self.pending_exception = null;
            defer ex.deinit();
            try asyncVmGenFinishHead(ctx, true, ex);
            try asyncVmGenResumeNext(ctx);
            return;
        }
        return switch (err_code) {
            .out_of_memory => error.OutOfMemory,
            .not_implemented => error.NotImplemented,
            .stack_overflow => error.StackOverflow,
            else => error.UnsupportedOpcode,
        };
    }
    const res_val: JSValue = .{ .bits = cr.val };
    defer res_val.deinit();
    if (out_status == 0) {
        ctx.state = .completed;
        const iter_res = try iterResult(self, res_val, true);
        defer iter_res.deinit();
        try asyncVmGenFinishHead(ctx, false, iter_res);
        try asyncVmGenResumeNext(ctx);
        return;
    }
    if (out_status == 2) {
        ctx.state = .completed;
        const ex = self.pending_exception orelse res_val;
        self.pending_exception = null;
        try asyncVmGenFinishHead(ctx, true, ex);
        try asyncVmGenResumeNext(ctx);
        return;
    }
    if (out_status == 1 or out_status == 3) {
        ctx.state = .suspended_yield;
        const iter_res = try iterResult(self, res_val, false);
        defer iter_res.deinit();
        try asyncVmGenFinishHead(ctx, false, iter_res);
        try asyncVmGenResumeNext(ctx);
        return;
    }
    if (out_status == 4) {
        try asyncVmGenPromiseResolve(ctx, res_val, asyncVmGenAwaitFulfilled, asyncVmGenAwaitRejected, asyncVmGenSyncThrowAwait);
        return;
    }
    ctx.state = .completed;
    return error.UnsupportedOpcode;
}

fn asyncVmGenResumeNext(ctx: *@import("interpreter_gc.zig").AsyncVmGenCtx) anyerror!void {
    const self = ctx.interp;
    while (ctx.queue.items.len > 0) {
        const head = ctx.queue.items[0];
        switch (ctx.state) {
            .executing, .awaiting_return => return,
            .completed => switch (head.kind) {
                0 => {
                    const iter_res = try iterResult(self, JSValue.UNDEFINED, true);
                    defer iter_res.deinit();
                    try asyncVmGenFinishHead(ctx, false, iter_res);
                },
                1 => {
                    const ex = head.val.retain();
                    defer ex.deinit();
                    try asyncVmGenFinishHead(ctx, true, ex);
                },
                else => {
                    const rv = head.val.retain();
                    defer rv.deinit();
                    try asyncVmGenAwaitReturn(ctx, rv);
                    return;
                },
            },
            .suspended_start => switch (head.kind) {
                1 => {
                    ctx.state = .completed;
                    const ex = head.val.retain();
                    defer ex.deinit();
                    try asyncVmGenFinishHead(ctx, true, ex);
                },
                2 => {
                    ctx.state = .completed;
                    const rv = head.val.retain();
                    defer rv.deinit();
                    try asyncVmGenAwaitReturn(ctx, rv);
                    return;
                },
                else => {
                    try asyncVmGenRunVm(ctx, 0, JSValue.UNDEFINED);
                    return;
                },
            },
            .suspended_yield => switch (head.kind) {
                2 => {
                    const rv = head.val.retain();
                    defer rv.deinit();
                    ctx.state = .awaiting_return;
                    try asyncVmGenPromiseResolve(ctx, rv, asyncVmGenYieldReturnFulfilled, asyncVmGenYieldReturnRejected, asyncVmGenSyncThrowAwait);
                    return;
                },
                else => {
                    const sv = head.val.retain();
                    defer sv.deinit();
                    try asyncVmGenRunVm(ctx, head.kind, sv);
                    return;
                },
            },
        }
    }
}

fn asyncVmGenEnqueue(
    self: *Interpreter,
    gen_obj: JSValue,
    ctx: *@import("interpreter_gc.zig").AsyncVmGenCtx,
    kind: u8,
    val: JSValue,
) anyerror!JSValue {
    const p = try self.gcNewPromise();
    errdefer p.deinit();
    try ctx.queue.append(self.gc_allocator, .{
        .kind = kind,
        .val = val.retain(),
        .promise = p.retain(),
    });
    if (ctx.queue.items.len == 1) {
        ctx.gen_obj = gen_obj.retain();
    }
    if (ctx.state != .executing and ctx.state != .awaiting_return) {
        try asyncVmGenResumeNext(ctx);
    }
    return p;
}

pub fn makeAsyncGeneratorObjectBytecode(
    self: *Interpreter,
    fnode: *zfunctions.FunctionNode,
    closure_env: *Environment,
    this_value: ?JSValue,
    super_proto: ?JSValue,
    private_ctx: ?*anyopaque,
    args: []const JSValue,
    home_object: ?JSValue,
    generator_fn: ?JSValue,
) anyerror!?JSValue {
    if (!self.compile_options.use_bytecode_vm) return null;
    if (!fnode.is_async or !fnode.is_generator) return null;
    const iclass = @import("interpreter_class.zig");
    const cb = iclass.getOrCompileBytecode(self, fnode) orelse return null;
    var resolved_this = false;
    const actual_this = if (this_value) |tv| tv else blk: {
        resolved_this = true;
        break :blk closure_env.resolveThis();
    };
    defer if (resolved_this) actual_this.deinit();
    const vm_env = try prepareBytecodeClassEnv(self, closure_env, this_value, actual_this, super_proto, private_ctx, home_object);
    const reg_count: usize = abi_rt.zvm_block_register_count(cb);
    var gen_obj = try newVmGenInner(self, reg_count, @ptrCast(vm_env), actual_this.bits, @ptrCast(@constCast(cb)), true);
    errdefer gen_obj.deinit();
    try storeVmGenArgs(self, gen_obj, args);
    const init_n = @min(args.len, reg_count);
    if (init_n > 0) {
        const regs_bits: [*]const abi_rt.JsBits = @ptrCast(args.ptr);
        const save_ec = zrt_vm_gen_save(gen_obj.bits, 0, 0, JSValue.UNDEFINED.bits, @ptrCast(vm_env), 0, 0, regs_bits, init_n);
        if (save_ec != @backingInt(abi_rt.ErrCode.ok)) return error.OutOfMemory;
    }
    if (genHasComplexParams(fnode)) {
        try runGeneratorPrologueBytecode(self, gen_obj, cb);
    }
    var instance_proto: ?JSValue = null;
    defer if (instance_proto) |ip| ip.deinit();
    if (generator_fn) |fn_val| {
        instance_proto = try self.getProperty(fn_val, "prototype");
    }
    const gc = @import("interpreter_gc.zig");
    const actx = try gc.gcNewAsyncVmGenCtx(self, cb);
    if (unwrapVmGenFrame(gen_obj.bits)) |f| {
        f.async_gen_ctx = actx;
    }
    if (instance_proto) |ip| {
        if (builtins.isObjectLike(ip)) {
            try self.setOwnedPrototype(gen_obj, ip);
        } else if (self.protos.async_generator_proto.isObject()) {
            try gen_obj.asObject().value.setPrototype(&self.protos.async_generator_proto.asObject().value);
        }
    } else if (self.protos.async_generator_proto.isObject()) {
        try gen_obj.asObject().value.setPrototype(&self.protos.async_generator_proto.asObject().value);
    }
    return gen_obj;
}

/// Calling `function*` builds the generator object -- a plain object
/// whose `next` native drives the (not-yet-started) fiber. Parameter
/// binding runs synchronously at call time (ECMA-262 GeneratorStart);
/// the body runs nothing until the first next().
pub fn makeGeneratorObjectBytecode(
    self: *Interpreter,
    fnode: *zfunctions.FunctionNode,
    closure_env: *Environment,
    this_value: ?JSValue,
    super_proto: ?JSValue,
    private_ctx: ?*anyopaque,
    args: []const JSValue,
    home_object: ?JSValue,
    generator_fn: ?JSValue,
) anyerror!?JSValue {
    if (!self.compile_options.use_bytecode_vm) return null;
    if (fnode.is_async) return null;
    const iclass = @import("interpreter_class.zig");
    const cb = iclass.getOrCompileBytecode(self, fnode) orelse return null;
    var resolved_this = false;
    const actual_this = if (this_value) |tv| tv else blk: {
        resolved_this = true;
        break :blk closure_env.resolveThis();
    };
    defer if (resolved_this) actual_this.deinit();
    const vm_env = try prepareBytecodeClassEnv(self, closure_env, this_value, actual_this, super_proto, private_ctx, home_object);
    const reg_count: usize = abi_rt.zvm_block_register_count(cb);
    var gen_obj = try newVmGenInner(self, reg_count, @ptrCast(vm_env), actual_this.bits, @ptrCast(@constCast(cb)), false);
    errdefer gen_obj.deinit();
    try storeVmGenArgs(self, gen_obj, args);
    const init_n = @min(args.len, reg_count);
    if (init_n > 0) {
        const regs_bits: [*]const abi_rt.JsBits = @ptrCast(args.ptr);
        const save_ec = zrt_vm_gen_save(gen_obj.bits, 0, 0, JSValue.UNDEFINED.bits, @ptrCast(vm_env), 0, 0, regs_bits, init_n);
        if (save_ec != @backingInt(abi_rt.ErrCode.ok)) return error.OutOfMemory;
    }
    if (genHasComplexParams(fnode)) {
        try runGeneratorPrologueBytecode(self, gen_obj, cb);
    }
    var instance_proto: ?JSValue = null;
    defer if (instance_proto) |ip| ip.deinit();
    if (generator_fn) |fn_val| {
        instance_proto = try self.getProperty(fn_val, "prototype");
    }
    if (instance_proto) |ip| {
        if (builtins.isObjectLike(ip)) {
            try self.setOwnedPrototype(gen_obj, ip);
        } else if (self.protos.generator_proto.isObject()) {
            try gen_obj.asObject().value.setPrototype(&self.protos.generator_proto.asObject().value);
        }
    } else if (self.protos.generator_proto.isObject()) {
        try gen_obj.asObject().value.setPrototype(&self.protos.generator_proto.asObject().value);
    } else if (self.iterator_prototype) |p| {
        try gen_obj.asObject().value.setPrototype(&p.asObject().value);
    }
    return gen_obj;
}

pub fn makeGeneratorObject(
    self: *Interpreter,
    fnode: *zfunctions.FunctionNode,
    closure_env: *Environment,
    this_value: ?JSValue,
    super_proto: ?JSValue,
    private_ctx: ?*anyopaque,
    args: []const JSValue,
    home_object: ?JSValue,
    generator_fn: ?JSValue,
) anyerror!JSValue {
    const arena = self.gc_allocator;
    const call_env = try prepareCallEnv(self, fnode, closure_env, arena, this_value, super_proto, null, private_ctx, args, home_object, true);
    var instance_proto: ?JSValue = null;
    defer if (instance_proto) |ip| ip.deinit();
    if (generator_fn) |fn_val| {
        instance_proto = try self.getProperty(fn_val, "prototype");
    }
    const fs = try arena.create(FiberState);
    fs.* = .{
        .is_generator = true,
        .is_async = false,
        .interp = self,
        .fiber = undefined,
        .fnode = fnode,
        .closure_env = call_env,
        .this_value = null,
        .private_ctx = private_ctx,
        .args = try arena.alloc(JSValue, 0),
    };
    fs.fiber = try fiber_mod.Fiber.init(arena, fiberEntry, fs);
    try self.gcTrackFiberState(fs);
    var obj = try self.gcNewObject();
    if (instance_proto) |ip| {
        if (builtins.isObjectLike(ip)) {
            try self.setOwnedPrototype(obj, ip);
        } else if (self.protos.generator_proto.isObject()) {
            try obj.asObject().value.setPrototype(&self.protos.generator_proto.asObject().value);
        }
    } else if (self.protos.generator_proto.isObject()) {
        try obj.asObject().value.setPrototype(&self.protos.generator_proto.asObject().value);
    } else if (self.iterator_prototype) |p| {
        try obj.asObject().value.setPrototype(&p.asObject().value);
    }
    try self.generator_fibers.put(self.gc_allocator, @intFromPtr(obj.asObject()), fs);
    return obj;
}

/// Calling `async function` starts the body IMMEDIATELY on its fiber
/// (synchronous until the first await -- real semantics) and returns
/// the promise; completion settles it from inside the entry.
pub fn runAsyncFunction(self: *Interpreter, fnode: *zfunctions.FunctionNode, closure_env: *Environment, this_value: ?JSValue, super_proto: ?JSValue, private_ctx: ?*anyopaque, args: []const JSValue, home_object: ?JSValue) anyerror!JSValue {
    const arena = self.gc_allocator;
    const fs = try arena.create(FiberState);
    fs.* = .{
        .is_generator = false,
        .is_async = true,
        .interp = self,
        .fiber = undefined,
        .fnode = fnode,
        .closure_env = closure_env,
        .this_value = if (this_value) |tv| tv.retain() else null,
        .super_proto = if (super_proto) |sp| sp.retain() else null,
        .home_object = if (home_object) |ho| ho.retain() else null,
        .private_ctx = private_ctx,
        .args = try retainedCopy(arena, args),
        .promise = try self.gcNewPromise(),
    };
    fs.fiber = try fiber_mod.Fiber.init(arena, fiberEntry, fs);
    try self.gcTrackFiberState(fs);
    try self.resumeFiber(fs);
    // `fs` keeps its own reference (used later by resolvePromise/
    // rejectPromiseValue when the body settles) -- the caller gets an
    // independent one. Before uniform-ownership-contract.md's Etapa 1,
    // this call's result was implicitly borrowed by convention (nobody
    // freed a discarded call result), so aliasing the same box was
    // invisible; now that discarded values are freed, this needs its
    // own copy like every other "producer" in the migration.
    return fs.promise.?.retain();
}

/// Calling `async function*`/`async *method(){}` builds an async
/// generator object: like makeGeneratorObject, but `next` is
/// asyncGeneratorNext (returns a promise per call) and the
/// self-iterator hook is keyed by Symbol.asyncIterator, not
/// Symbol.iterator (spec: AsyncGenerator.prototype[Symbol.asyncIterator]
/// returns `this`). Parameter binding runs synchronously at call time;
/// the body runs nothing until the first next(), same as a sync generator.
pub fn makeAsyncGeneratorObject(
    self: *Interpreter,
    fnode: *zfunctions.FunctionNode,
    closure_env: *Environment,
    this_value: ?JSValue,
    super_proto: ?JSValue,
    private_ctx: ?*anyopaque,
    args: []const JSValue,
    home_object: ?JSValue,
    generator_fn: ?JSValue,
) anyerror!JSValue {
    const arena = self.gc_allocator;
    const call_env = try prepareCallEnv(self, fnode, closure_env, arena, this_value, super_proto, null, private_ctx, args, home_object, true);
    var instance_proto: ?JSValue = null;
    defer if (instance_proto) |ip| ip.deinit();
    if (generator_fn) |fn_val| {
        instance_proto = try self.getProperty(fn_val, "prototype");
    }
    const fs = try arena.create(FiberState);
    fs.* = .{
        .is_generator = true,
        .is_async = true,
        .interp = self,
        .fiber = undefined,
        .fnode = fnode,
        .closure_env = call_env,
        .this_value = null,
        .private_ctx = private_ctx,
        .args = try arena.alloc(JSValue, 0),
    };
    fs.fiber = try fiber_mod.Fiber.init(arena, fiberEntry, fs);
    try self.gcTrackFiberState(fs);
    var obj = try self.gcNewObject();
    if (instance_proto) |ip| {
        if (builtins.isObjectLike(ip)) {
            try self.setOwnedPrototype(obj, ip);
        } else if (self.protos.async_generator_proto.isObject()) {
            try obj.asObject().value.setPrototype(&self.protos.async_generator_proto.asObject().value);
        }
    } else if (self.protos.async_generator_proto.isObject()) {
        try obj.asObject().value.setPrototype(&self.protos.async_generator_proto.asObject().value);
    }
    try self.generator_fibers.put(self.gc_allocator, @intFromPtr(obj.asObject()), fs);
    return obj;
}

fn asyncCloseOnError(self: *Interpreter, fs: *FiberState, iter: JSValue) void {
    const saved = self.pending_exception;
    self.pending_exception = null;
    defer self.pending_exception = saved;
    const ret_fn = self.getProperty(iter, "return") catch {
        if (self.pending_exception) |ie| ie.deinit();
        self.pending_exception = null;
        return;
    };
    defer ret_fn.deinit();
    if (ret_fn.isFunction()) {
        const res = self.invokeFunction(ret_fn, iter, &.{}) catch {
            if (self.pending_exception) |ie| ie.deinit();
            self.pending_exception = null;
            return;
        };
        defer res.deinit();
        const awaited = self.awaitValue(fs, res) catch {
            if (self.pending_exception) |ie| ie.deinit();
            self.pending_exception = null;
            return;
        };
        awaited.deinit();
    }
}

fn syncCloseOnError(self: *Interpreter, iter: JSValue) void {
    const saved = self.pending_exception;
    self.pending_exception = null;
    defer self.pending_exception = saved;
    self.closeIterator(iter) catch {
        if (self.pending_exception) |ie| ie.deinit();
        self.pending_exception = null;
    };
}

fn createDataPropOnFromAsyncTarget(self: *Interpreter, target: JSValue, index: usize, value: JSValue) anyerror!void {
    if (target.isArray()) {
        var arr = &target.asArray().value;
        if (index == arr.length() and !arr.isHoley() and !arr.isSparse() and !arr.hasElementDescriptors()) {
            _ = try arr.push(value.retain());
            return;
        }
    }
    var buf: [32]u8 = undefined;
    const pk = std.fmt.bufPrint(&buf, "{d}", .{index}) catch unreachable;
    var d = @import("property_desc.zig").ParsedDesc{
        .has_value = true,
        .value = value,
        .has_writable = true,
        .writable = true,
        .has_enumerable = true,
        .enumerable = true,
        .has_configurable = true,
        .configurable = true,
    };
    if (!try @import("property_desc.zig").defineOwnProperty(self, target, pk, &d)) {
        return self.throwError(.type_error, "Cannot define property {s}", .{pk});
    }
}

fn fromAsyncBody(self: *Interpreter, fs: *FiberState) anyerror!JSValue {
    const arena = self.gc_allocator;
    const c_val = fs.this_value orelse JSValue.UNDEFINED;
    const items = if (fs.args.len > 0) fs.args[0] else JSValue.UNDEFINED;
    const mapfn = if (fs.args.len > 1) fs.args[1] else JSValue.UNDEFINED;
    const this_arg = if (fs.args.len > 2) fs.args[2] else JSValue.UNDEFINED;

    const property_desc = @import("property_desc.zig");
    const has_map = !mapfn.isUndefined();
    if (has_map and !property_desc.isCallableWithInterp(self, mapfn)) {
        return self.throwError(.type_error, "Array.fromAsync mapper is not a function", .{});
    }
    if (items.isUndefined() or items.isNull()) {
        return self.throwError(.type_error, "Cannot convert undefined or null to object", .{});
    }

    var using_async: JSValue = JSValue.UNDEFINED;
    if (self.symbol_async_iterator) |sym| {
        const key = try self.encodeKey(sym);
        defer arena.free(key);
        using_async = try self.getProperty(items, key);
        if (!using_async.isUndefined() and !using_async.isNull() and !property_desc.isCallableWithInterp(self, using_async)) {
            using_async.deinit();
            return self.throwError(.type_error, "Symbol.asyncIterator is not a function", .{});
        }
    }
    defer using_async.deinit();

    var using_sync: JSValue = JSValue.UNDEFINED;
    if (using_async.isUndefined() or using_async.isNull()) {
        if (self.symbol_iterator) |sym| {
            const key = try self.encodeKey(sym);
            defer arena.free(key);
            using_sync = try self.getProperty(items, key);
            if (!using_sync.isUndefined() and !using_sync.isNull() and !property_desc.isCallableWithInterp(self, using_sync)) {
                using_sync.deinit();
                return self.throwError(.type_error, "Symbol.iterator is not a function", .{});
            }
        }
    }
    defer using_sync.deinit();

    const coercion = @import("coercion.zig");
    const has_async_iter = !using_async.isUndefined() and !using_async.isNull();
    const has_sync_iter = !using_sync.isUndefined() and !using_sync.isNull();
    if (has_async_iter or has_sync_iter) {
        const is_async_iter = has_async_iter;
        const method = if (is_async_iter) using_async else using_sync;
        const iter = try self.callValue(method, items, &.{}, "[Symbol.asyncIterator]");
        defer iter.deinit();
        if (!builtins.isObjectLike(iter)) {
            return self.throwError(.type_error, "Iterator is not an object", .{});
        }
        const next_fn = try self.getProperty(iter, "next");
        defer next_fn.deinit();
        if (!property_desc.isCallableWithInterp(self, next_fn)) {
            return self.throwError(.type_error, "iterator.next is not a function", .{});
        }

        const result_arr = if (self.isConstructor(c_val))
            try self.constructValue(c_val, &.{}, "")
        else
            try self.gcNewArray();
        errdefer result_arr.deinit();

        var k: usize = 0;
        while (true) : (k += 1) {
            if (k >= 9007199254740991) {
                _ = self.throwError(.type_error, "Array length exceeded maximum safe integer", .{}) catch {};
                if (is_async_iter) asyncCloseOnError(self, fs, iter) else syncCloseOnError(self, iter);
                return error.JsThrow;
            }
            const raw_step = try self.callValue(next_fn, iter, &.{}, "next");
            const step = if (is_async_iter) blk: {
                defer raw_step.deinit();
                break :blk try self.awaitValue(fs, raw_step);
            } else raw_step;
            defer step.deinit();

            if (!builtins.isObjectLike(step)) {
                return self.throwError(.type_error, "Iterator result is not an object", .{});
            }
            const done_val = try self.getProperty(step, "done");
            const done = coercion.isTruthy(done_val);
            done_val.deinit();
            if (done) {
                if (result_arr.isArray()) {
                    try self.setArrayProperty(result_arr, "length", JSValue.fromNumber(@floatFromInt(k)));
                } else {
                    try self.setPropertyOnValue(result_arr, "length", JSValue.fromNumber(@floatFromInt(k)));
                }
                return result_arr;
            }

            const raw_val = try self.getProperty(step, "value");
            const next_val = if (!is_async_iter) blk: {
                defer raw_val.deinit();
                break :blk self.awaitValue(fs, raw_val) catch |err| {
                    syncCloseOnError(self, iter);
                    return err;
                };
            } else raw_val;
            defer next_val.deinit();

            const mapped_val = if (has_map) blk: {
                const m = self.callValue(mapfn, this_arg, &.{ next_val, JSValue.fromNumber(@floatFromInt(k)) }, "mapfn") catch |err| {
                    if (is_async_iter) asyncCloseOnError(self, fs, iter) else syncCloseOnError(self, iter);
                    return err;
                };
                defer m.deinit();
                break :blk self.awaitValue(fs, m) catch |err| {
                    if (is_async_iter) asyncCloseOnError(self, fs, iter) else syncCloseOnError(self, iter);
                    return err;
                };
            } else next_val.retain();
            defer mapped_val.deinit();

            createDataPropOnFromAsyncTarget(self, result_arr, k, mapped_val) catch |err| {
                if (is_async_iter) asyncCloseOnError(self, fs, iter) else syncCloseOnError(self, iter);
                return err;
            };
        }
    }

    const len_val = try self.getProperty(items, "length");
    defer len_val.deinit();
    const raw_len = try @import("builtin_helpers.zig").toNumberStrict(self, len_val);
    const clamped_len_f = if (std.math.isNan(raw_len) or raw_len <= 0)
        0.0
    else
        @min(@trunc(raw_len), 9007199254740991.0);

    const result_arr = if (self.isConstructor(c_val))
        try self.constructValue(c_val, &.{JSValue.fromNumber(clamped_len_f)}, "")
    else blk: {
        if (clamped_len_f > 4294967295.0) {
            return self.throwError(.range_error, "Invalid array length", .{});
        }
        break :blk try self.gcNewArray();
    };
    errdefer result_arr.deinit();

    if (clamped_len_f > 4294967295.0) {
        return self.throwError(.range_error, "Invalid array length", .{});
    }
    const len: usize = @intFromFloat(clamped_len_f);
    var k: usize = 0;
    while (k < len) : (k += 1) {
        var buf: [32]u8 = undefined;
        const pk = std.fmt.bufPrint(&buf, "{d}", .{k}) catch unreachable;
        const k_val = try self.getProperty(items, pk);
        const awaited_k = blk: {
            defer k_val.deinit();
            break :blk try self.awaitValue(fs, k_val);
        };
        defer awaited_k.deinit();

        const mapped_val = if (has_map) blk: {
            const m = try self.callValue(mapfn, this_arg, &.{ awaited_k, JSValue.fromNumber(@floatFromInt(k)) }, "mapfn");
            defer m.deinit();
            break :blk try self.awaitValue(fs, m);
        } else awaited_k.retain();
        defer mapped_val.deinit();

        try createDataPropOnFromAsyncTarget(self, result_arr, k, mapped_val);
    }
    if (result_arr.isArray()) {
        try self.setArrayProperty(result_arr, "length", JSValue.fromNumber(@floatFromInt(len)));
    } else {
        try self.setPropertyOnValue(result_arr, "length", JSValue.fromNumber(@floatFromInt(len)));
    }
    return result_arr;
}

fn fromAsyncFiberEntry(arg: *anyopaque) void {
    const fs: *FiberState = @ptrCast(@alignCast(arg));
    const self = fs.interp;
    const result = fromAsyncBody(self, fs) catch |err0| {
        const err = self.throwIfGap(err0);
        if (err == error.JsThrow) {
            const ex = self.pending_exception.?;
            self.pending_exception = null;
            self.rejectPromiseValue(fs.promise.?, ex) catch |e2| {
                fs.fatal_error = e2;
            };
        } else {
            fs.fatal_error = err;
        }
        return;
    };
    self.resolvePromise(fs.promise.?, result) catch |e2| {
        fs.fatal_error = e2;
    };
}

pub fn runFromAsync(self: *Interpreter, this_value: JSValue, args: []const JSValue) anyerror!JSValue {
    const arena = self.gc_allocator;
    const fs = try arena.create(FiberState);
    fs.* = .{
        .is_generator = false,
        .is_async = true,
        .interp = self,
        .fiber = undefined,
        .fnode = undefined,
        .closure_env = self.global_env,
        .this_value = this_value.retain(),
        .private_ctx = null,
        .args = try retainedCopy(arena, args),
        .promise = try self.gcNewPromise(),
    };
    fs.fiber = try fiber_mod.Fiber.init(arena, fromAsyncFiberEntry, fs);
    try self.gcTrackFiberState(fs);
    try self.resumeFiber(fs);
    return fs.promise.?.retain();
}

// ===== Timers (setTimeout macrotasks) =====

pub fn addTimer(self: *Interpreter, callback: JSValue, delay_ms: f64) !f64 {
    const arena = self.gc_allocator;
    const id = self.next_timer_id;
    self.next_timer_id += 1;
    const delay: i64 = if (delay_ms > 0) @intFromFloat(delay_ms) else 0;
    try self.timers.append(arena, .{
        .id = id,
        .due_ms = builtins.nowMs() + delay,
        .callback = callback.retain(),
    });
    return id;
}

pub fn clearTimer(self: *Interpreter, id: f64) void {
    for (self.timers.items, 0..) |t, i| {
        if (t.id == id) {
            _ = self.timers.swapRemove(i);
            return;
        }
    }
}

pub fn ensureAgentCluster(self: *Interpreter) !*@import("agent_cluster.zig").AgentCluster {
    if (self.agent_cluster) |c| return c;
    const c = try @import("agent_cluster.zig").AgentCluster.create();
    self.agent_cluster = c;
    self.owns_agent_cluster = true;
    return c;
}

pub fn flushAsyncWaiters(self: *Interpreter) anyerror!bool {
    if (self.async_waiters.items.len == 0) return false;
    const cluster = self.agent_cluster orelse return false;
    const ac = @import("agent_cluster.zig");
    const now_ns = ac.monotonicNowNs();
    var any_resolved = false;
    var i: usize = 0;
    while (i < self.async_waiters.items.len) {
        const aw = self.async_waiters.items[i];
        if (cluster.pollAsyncWaiter(aw.waiter, now_ns)) |status| {
            _ = self.async_waiters.orderedRemove(i);
            defer aw.promise.deinit();
            const outcome = try self.gcNewString(if (status == .ok) "ok" else "timed-out");
            defer outcome.deinit();
            try self.resolvePromise(aw.promise, outcome);
            any_resolved = true;
        } else {
            i += 1;
        }
    }
    return any_resolved;
}

/// The convenience event loop qjs calls js_std_loop: drain microtasks,
/// flush resolved/timed-out Atomics.waitAsync waiters, fire due timers,
/// and sleep on the cluster condvar (waking immediately on cross-thread
/// Atomics.notify or worker exit) until all queues are empty.
pub fn runEventLoop(self: *Interpreter) anyerror!void {
    const arena = self.gc_allocator;
    const ac = @import("agent_cluster.zig");
    while (true) {
        while (true) {
            const drained_host = self.drainHostLoopTasks();
            const flushed = try self.flushAsyncWaiters();
            if (self.hasPendingJobs()) {
                try self.runPendingJob();
                continue;
            }
            if (flushed or drained_host) continue;
            break;
        }

        const now_ms = builtins.nowMs();
        var fired_timer = false;
        if (self.timers.items.len > 0) {
            var earliest: usize = 0;
            for (self.timers.items, 0..) |t, i| {
                if (t.due_ms < self.timers.items[earliest].due_ms) earliest = i;
            }
            if (self.timers.items[earliest].due_ms <= now_ms) {
                const timer = self.timers.items[earliest];
                _ = self.timers.swapRemove(earliest);
                _ = self.invokeFunctionAlloc(timer.callback, arena, JSValue.UNDEFINED, &.{}) catch |err0| {
                    const err = self.throwIfGap(err0);
                    if (err != error.JsThrow) return err;
                    return error.UncaughtException;
                };
                fired_timer = true;
            }
        }
        if (fired_timer) continue;

        const has_timers = self.timers.items.len > 0;
        const has_async_waiters = self.async_waiters.items.len > 0;
        if (!has_timers and !has_async_waiters) return;

        var min_wait_ns: ?i128 = null;
        if (has_timers) {
            var earliest_ms: i64 = self.timers.items[0].due_ms;
            for (self.timers.items[1..]) |t| {
                if (t.due_ms < earliest_ms) earliest_ms = t.due_ms;
            }
            const rem_ms: i64 = earliest_ms - builtins.nowMs();
            const rem_ns: i128 = if (rem_ms > 0) @as(i128, rem_ms) * std.time.ns_per_ms else 0;
            min_wait_ns = rem_ns;
        }
        const now_ns = ac.monotonicNowNs();
        var has_infinite_waiter = false;
        for (self.async_waiters.items) |aw| {
            if (aw.waiter.deadline_ns) |dl| {
                const rem_ns = dl - now_ns;
                const clamped: i128 = if (rem_ns > 0) rem_ns else 0;
                min_wait_ns = if (min_wait_ns) |cur| @min(cur, clamped) else clamped;
            } else {
                has_infinite_waiter = true;
            }
        }

        if (min_wait_ns == null) {
            if (!has_infinite_waiter) return;
            const cluster = self.agent_cluster orelse return;
            if (cluster.isShuttingDown()) return;
            if (self.owns_agent_cluster and !cluster.hasActiveWorkers()) return;
            cluster.waitForEventLoop(null, self.async_waiters.items, self.owns_agent_cluster);
            continue;
        }

        if (min_wait_ns.? <= 0) continue;

        if (self.agent_cluster) |cluster| {
            cluster.waitForEventLoop(min_wait_ns.?, self.async_waiters.items, self.owns_agent_cluster);
        } else {
            @import("agent_cluster.zig").rawSleepNs(min_wait_ns.?);
        }
    }
}
