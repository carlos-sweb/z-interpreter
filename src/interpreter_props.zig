//! Step 5 Phase C batch 5: the propaccess+protos cluster --
//! property get/set/delete dispatch by receiver type, and materializing
//! the builtin prototype objects. Split out of interpreter.zig; see
//! z-interpreter-refactor.md.

const std = @import("std");
const regex_builtins = @import("regex_builtins.zig");
const accessor_builtins = @import("accessor_builtins.zig");
const weak_builtins = @import("weak_builtins.zig");
const disposable_builtins = @import("disposable_builtins.zig");
const error_builtins = @import("error_builtins.zig");
const iterator_builtins = @import("iterator_builtins.zig");
const zvalue = @import("zvalue");
const zstring = @import("zstring");
const zarray = @import("zarray");
const property_desc = @import("property_desc.zig");
const object_builtins = @import("object_builtins.zig");
const JSValue = zvalue.JSValue;

const coercion = @import("coercion.zig");
const builtins = @import("builtins.zig");
const builtin_helpers = @import("builtin_helpers.zig");
const native_helpers = @import("native_helpers.zig");
const date_builtins = @import("date_builtins.zig");
const function_builtins = @import("function_builtins.zig");

const interpreter_mod = @import("interpreter.zig");
const Interpreter = interpreter_mod.Interpreter;

pub const NumericIndexClass = union(enum) {
    not_numeric,
    invalid_index,
    valid_index: usize,
};

pub const CanonicalNumeric = union(enum) {
    not_numeric,
    invalid_index,
    integer_index: usize,
};

/// ECMA-262 7.1.21 CanonicalNumericIndexString without length check, so
/// TypedArray [[Set]] can coerce `value` (which may resize the backing buffer)
/// before checking bounds against live `ta.length()`.
pub fn parseCanonicalNumericIndex(allocator: std.mem.Allocator, key: []const u8) CanonicalNumeric {
    if (key.len == 0 or key[0] == 0) return .not_numeric;
    if (std.mem.eql(u8, key, "-0") or std.mem.eql(u8, key, "NaN") or std.mem.eql(u8, key, "Infinity") or std.mem.eql(u8, key, "-Infinity")) {
        return .invalid_index;
    }
    if (zarray.CanonicalNumericIndexString(key)) |idx| {
        return .{ .integer_index = idx };
    }
    const n = std.fmt.parseFloat(f64, key) catch return .not_numeric;
    if (std.math.isNan(n)) return .not_numeric;
    const s = coercion.toDisplayString(allocator, JSValue.fromNumber(n)) catch return .not_numeric;
    defer allocator.free(s);
    if (!std.mem.eql(u8, s, key)) return .not_numeric;
    if (!std.math.isFinite(n) or @trunc(n) != n or n < 0) return .invalid_index;
    if (n >= @as(f64, @floatFromInt(std.math.maxInt(usize)))) return .invalid_index;
    return .{ .integer_index = @intFromFloat(n) };
}

/// ECMA-262 7.1.21 CanonicalNumericIndexString + 10.4.5.9 IsValidIntegerIndex.
pub fn canonicalNumericIndex(allocator: std.mem.Allocator, key: []const u8, len: usize) NumericIndexClass {
    return switch (parseCanonicalNumericIndex(allocator, key)) {
        .not_numeric => .not_numeric,
        .invalid_index => .invalid_index,
        .integer_index => |idx| if (idx < len) .{ .valid_index = idx } else .invalid_index,
    };
}

pub fn typedArrayInstanceProto(self: *Interpreter, obj: JSValue) JSValue {
    if (Interpreter.heapBoxAddress(obj)) |addr| {
        if (self.proto_refs.get(addr)) |p| return p;
    }
    const rp = self.rootProtos();
    return switch (obj.asTypedArray().value.kind) {
        .i8 => rp.int8_array,
        .u8 => rp.uint8_array,
        .u8_clamped => rp.uint8_clamped_array,
        .i16 => rp.int16_array,
        .u16 => rp.uint16_array,
        .i32 => rp.int32_array,
        .u32 => rp.uint32_array,
        .f32 => rp.float32_array,
        .f64 => rp.float64_array,
        .i64 => rp.bigint64_array,
        .u64 => rp.biguint64_array,
    };
}

pub fn getExtraPropsOrProto(self: *Interpreter, obj: JSValue, default_proto: JSValue, key: []const u8) anyerror!JSValue {
    return self.getExtraPropsOrProtoWithReceiver(obj, obj, default_proto, key);
}

pub fn getExtraPropsOrProtoWithReceiver(self: *Interpreter, obj: JSValue, receiver: JSValue, default_proto: JSValue, key: []const u8) anyerror!JSValue {
    if (self.extraProps(obj)) |bag| {
        if (bag.asObject().value.getOwnRecord(key)) |rec| {
            if (!rec.isAccessor()) return rec.value.retain();
            const g = rec.getter orelse return JSValue.UNDEFINED;
            return try self.invokeFunction(g, receiver, &.{});
        }
    }
    const proto = if (Interpreter.heapBoxAddress(obj)) |addr| (self.proto_refs.get(addr) orelse default_proto) else default_proto;
    if (try self.getFromProto(receiver, proto, key)) |m| return m;
    return JSValue.UNDEFINED;
}

pub fn getProperty(self: *Interpreter, obj: JSValue, key: []const u8) anyerror!JSValue {
    return self.getPropertyWithReceiver(obj, key, obj);
}

pub fn getPropertyWithReceiver(self: *Interpreter, obj: JSValue, key: []const u8, receiver: JSValue) anyerror!JSValue {
    return switch (obj.unpack()) {
        // Own-then-chain walk over property *records* (not values), so
        // accessor properties dispatch: a getter is invoked with
        // this = the original receiver (not the prototype that holds
        // it), a setter-only accessor reads as undefined. Data
        // properties behave exactly as the old ZObject.get did.
        .object => |box| blk: {
            if (@import("module_namespace.zig").info(self, obj)) |ns| {
                break :blk try @import("module_namespace.zig").get(self, ns, key);
            }
            const arena = self.gc_allocator;
            // `globalThis`: a global binding (Object, a top-level `var`,
            // ...) shadows its own props; a miss falls through to the
            // normal own->chain walk (defineProperty'd props, then
            // Object.prototype methods). Top-level `var`/function names
            // live in global_var_env (a child of global_env, kept
            // separate so `let console = 5` can shadow the builtin) --
            // its `.get` walks its own parent chain, so this still finds
            // global_env's builtins too; must start from global_var_env,
            // not global_env directly, or every script-level var/function
            // would be invisible through globalThis (confirmed against
            // real Node this must resolve, e.g. `var x=1; globalThis.x
            // === 1`).
            if (self.realmOfGlobalObject(obj)) |gr| {
                if (box.value.getOwnRecord(key) == null) {
                    if (gr.global_var_names.contains(key) or gr.eval_var_names.contains(key)) {
                        const gve = gr.global_var_env orelse gr.global_env;
                        if (gve.getLocalBinding(key)) |v| break :blk v.retain();
                    }
                    if (gr.global_env.getLocalBinding(key)) |v| break :blk v.retain();
                }
            }
            const Box = @TypeOf(obj.asObject().*);
            var last_obj: *const @TypeOf(box.value) = &box.value;
            var current: ?*const @TypeOf(box.value) = &box.value;
            while (current) |o| : (current = o.getPrototype()) {
                last_obj = o;
                if (o != &box.value) {
                    const cur_box: *const Box = @fieldParentPtr("value", o);
                    if (@import("module_namespace.zig").info(self, JSValue.fromObject(@constCast(cur_box)))) |ns| {
                        break :blk try @import("module_namespace.zig").get(self, ns, key);
                    }
                }
                const rec = o.getOwnRecord(key) orelse continue;
                if (rec.isAccessor()) {
                    const g = rec.getter orelse break :blk JSValue.UNDEFINED;
                    break :blk try self.invokeFunctionAlloc(g, arena, receiver, &.{});
                }
                break :blk rec.value.retain();
            }
            const last_box: *const Box = @fieldParentPtr("value", last_obj);
            if (self.proto_refs.get(@intFromPtr(last_box))) |ext_proto| {
                if (ext_proto.isTypedArray()) {
                    const tbox = ext_proto.asTypedArray();
                    switch (canonicalNumericIndex(self.gc_allocator, key, tbox.value.length())) {
                        .valid_index => |idx| break :blk try builtin_helpers.typedElemGetBox(self, &tbox.value, idx),
                        .invalid_index => break :blk JSValue.UNDEFINED,
                        .not_numeric => {
                            if (self.extraProps(ext_proto)) |bag| {
                                if (try self.getFromProto(receiver, bag, key)) |m| break :blk m;
                            }
                            if (try self.getFromProto(receiver, typedArrayInstanceProto(self, ext_proto), key)) |m| break :blk m;
                            break :blk JSValue.UNDEFINED;
                        },
                    }
                } else if (!ext_proto.isObject() and !ext_proto.isNull()) {
                    break :blk try self.getPropertyWithReceiver(ext_proto, key, receiver);
                }
            }
            // Chain miss: ordinary objects chain to the real
            // Object.prototype (which carries hasOwnProperty & co as own
            // properties), so a genuine miss here is `undefined`. Objects
            // with a null prototype (Object.create(null)) correctly
            // inherit nothing.
            break :blk JSValue.UNDEFINED;
        },
        .array => |box| blk: {
            if (self.array_props.get(@intFromPtr(box))) |bag| {
                if (bag.asObject().value.getOwnRecord(key)) |rec| {
                    if (!rec.isAccessor()) break :blk rec.value.retain();
                    const g = rec.getter orelse break :blk JSValue.UNDEFINED;
                    break :blk try self.invokeFunction(g, receiver, &.{});
                }
            }
            if (std.mem.eql(u8, key, "length") and !self.deleted_arguments_length.contains(@intFromPtr(box))) break :blk JSValue.fromNumber(@floatFromInt(box.value.length()));
            const rp = self.rootProtos();
            const default_arr_proto = if (self.arguments_arrays.contains(@intFromPtr(box))) rp.object else rp.array;
            const arr_proto = self.proto_refs.get(@intFromPtr(box)) orelse default_arr_proto;
            const idx = zarray.CanonicalNumericIndexString(key) orelse {
                if (try self.getFromProto(receiver, arr_proto, key)) |m| break :blk m;
                break :blk JSValue.UNDEFINED;
            };
            if (idx < box.value.length() and !box.value.isHole(idx)) {
                if (box.value.getOpt(idx)) |v| break :blk v.retain();
            }
            if (try self.getFromProto(receiver, arr_proto, key)) |m| break :blk m;
            break :blk JSValue.UNDEFINED;
        },
        .string => |box| blk: {
            if (std.mem.eql(u8, key, "length")) break :blk JSValue.fromNumber(@floatFromInt(box.value.length()));
            if (std.fmt.parseInt(usize, key, 10)) |idx| {
                const ch = zstring.access.charAt(self.gc_allocator, box.value.data, @intCast(idx)) catch break :blk JSValue.UNDEFINED;
                defer self.gc_allocator.free(ch);
                if (ch.len == 0) break :blk JSValue.UNDEFINED;
                break :blk try self.gcNewString(ch);
            } else |_| {}
            if (try self.getFromProto(receiver, self.protos.string, key)) |m| break :blk m;
            break :blk JSValue.UNDEFINED;
        },
        .@"error" => |box| blk: {
            if (self.extraProps(obj)) |bag| {
                if (bag.asObject().value.getOwnRecord(key)) |rec| {
                    if (!rec.isAccessor()) break :blk rec.value.retain();
                    const g = rec.getter orelse break :blk JSValue.UNDEFINED;
                    break :blk try self.invokeFunction(g, receiver, &.{});
                }
            }
            if (std.mem.eql(u8, key, "name")) break :blk try self.gcNewString(box.value.kind.name());
            if (std.mem.eql(u8, key, "message")) break :blk try self.gcNewString(box.value.message);
            const err_proto = self.proto_refs.get(@intFromPtr(box)) orelse self.rootProtos().errorProtoFor(box.value.kind);
            if (try self.getFromProto(receiver, err_proto, key)) |m| break :blk m;
            break :blk JSValue.UNDEFINED;
        },
        .function => |box| blk: {
            if (std.mem.eql(u8, key, "prototype")) {
                if (property_desc.isProxyConstructor(self, obj)) break :blk JSValue.UNDEFINED;
                if (box.value.statics) |bag| {
                    if (bag.asObject().value.hasOwnProperty(key)) {
                        if (try self.getFromProto(receiver, bag, key)) |v| break :blk v;
                    }
                }
                if (box.value.prototype) |p| break :blk p.retain();
                if (!box.value.constructable or function_builtins.boundContext(obj) != null) break :blk JSValue.UNDEFINED;
                break :blk (try self.functionPrototype(obj)).retain();
            }
            if (box.value.statics) |bag| {
                if (bag.asObject().value.has(key)) {
                    if (try self.getFromProto(receiver, bag, key)) |v| break :blk v;
                }
            }
            const deleted = self.deletedFnProps(obj);
            if (std.mem.eql(u8, key, "name") and !deleted.name) break :blk try self.gcNewString(box.value.name);
            if (std.mem.eql(u8, key, "length") and !deleted.length) break :blk JSValue.fromNumber(@floatFromInt(box.value.arity));
            var fn_proto = self.proto_refs.get(@intFromPtr(box)) orelse self.defaultFunctionProto(obj);
            var fp_depth: usize = 0;
            while (!fn_proto.isNull() and fp_depth < 64) : (fp_depth += 1) {
                if (try self.getFromProto(receiver, fn_proto, key)) |m| break :blk m;
                if (fn_proto.isFunction()) {
                    fn_proto = self.proto_refs.get(@intFromPtr(fn_proto.asFunction())) orelse self.defaultFunctionProto(fn_proto);
                    continue;
                }
                break;
            }
            break :blk JSValue.UNDEFINED;
        },
        .number => blk: {
            if (try self.getFromProto(receiver, self.protos.number, key)) |m| break :blk m;
            break :blk JSValue.UNDEFINED;
        },
        .boolean => blk: {
            if (try self.getFromProto(receiver, self.protos.boolean, key)) |m| break :blk m;
            break :blk JSValue.UNDEFINED;
        },
        .date => try self.getExtraPropsOrProtoWithReceiver(obj, receiver, self.rootProtos().date, key),
        .bigint => blk: {
            if (try self.getFromProto(receiver, self.protos.bigint, key)) |m| break :blk m;
            break :blk JSValue.UNDEFINED;
        },
        .temporal => |box| blk: {
            if (self.temporal_props.get(@intFromPtr(box))) |bag| {
                if (bag.asObject().value.getOwnRecord(key)) |rec| {
                    if (!rec.isAccessor()) break :blk rec.value.retain();
                    const getter = rec.getter orelse break :blk JSValue.UNDEFINED;
                    break :blk try self.invokeFunction(getter, receiver, &.{});
                }
            }
            const proto = self.temporalPrototype(obj);
            if (proto.isObject()) {
                if (try self.getFromProto(receiver, proto, key)) |m| break :blk m;
            }
            break :blk JSValue.UNDEFINED;
        },
        .proxy => |box| blk: {
            try self.checkStack();
            if (try self.proxyTrap(box, "get")) |trap_fn| {
                defer trap_fn.deinit();
                const key_val = try property_desc.keyToValue(self, key);
                defer key_val.deinit();
                const trap_result = try self.callValue(trap_fn, box.value.handler, &.{ box.value.target, key_val, receiver }, "get");
                errdefer trap_result.deinit();
                const target_desc = try object_builtins.objectGetOwnPropertyDescriptor(self, self.gc_allocator, JSValue.UNDEFINED, &.{ box.value.target, key_val });
                defer target_desc.deinit();
                if (target_desc.isObject()) {
                    const td_obj = &target_desc.asObject().value;
                    const cfg = if (td_obj.get("configurable")) |c| coercion.isTruthy(c) else false;
                    if (!cfg) {
                        if (td_obj.hasOwnProperty("value")) {
                            const w = if (td_obj.get("writable")) |wv| coercion.isTruthy(wv) else false;
                            if (!w) {
                                const tv = td_obj.get("value") orelse JSValue.UNDEFINED;
                                if (!property_desc.sameValue(trap_result, tv)) {
                                    return self.throwError(.type_error, "'get' on proxy: property '{s}' is a read-only and non-configurable data property on the proxy target but the proxy did not return its actual value", .{property_desc.displayKey(key)});
                                }
                            }
                        } else if (td_obj.hasOwnProperty("get")) {
                            const gv = td_obj.get("get") orelse JSValue.UNDEFINED;
                            if (gv.isUndefined() and !trap_result.isUndefined()) {
                                return self.throwError(.type_error, "'get' on proxy: property '{s}' is a non-configurable accessor property on the proxy target and does not have a getter function, but the trap did not return 'undefined'", .{property_desc.displayKey(key)});
                            }
                        }
                    }
                }
                break :blk trap_result;
            }
            break :blk try self.getPropertyWithReceiver(box.value.target, key, receiver);
        },
        .promise => |box| try self.getExtraPropsOrProtoWithReceiver(obj, receiver, self.proto_refs.get(@intFromPtr(box)) orelse self.rootProtos().promise, key),
        .map => |box| try self.getExtraPropsOrProtoWithReceiver(obj, receiver, self.proto_refs.get(@intFromPtr(box)) orelse self.rootProtos().map, key),
        .set => |box| try self.getExtraPropsOrProtoWithReceiver(obj, receiver, self.proto_refs.get(@intFromPtr(box)) orelse self.rootProtos().set, key),
        .array_buffer => |box| try self.getExtraPropsOrProtoWithReceiver(obj, receiver, if (box.value.is_shared) self.rootProtos().shared_array_buffer else self.rootProtos().array_buffer, key),
        .data_view => try self.getExtraPropsOrProtoWithReceiver(obj, receiver, self.rootProtos().data_view, key),
        .typed_array => |box| blk: {
            switch (canonicalNumericIndex(self.gc_allocator, key, box.value.length())) {
                .valid_index => |idx| break :blk try builtin_helpers.typedElemGetBox(self, &box.value, idx),
                .invalid_index => break :blk JSValue.UNDEFINED,
                .not_numeric => break :blk try self.getExtraPropsOrProtoWithReceiver(obj, receiver, typedArrayInstanceProto(self, obj), key),
            }
        },
        .symbol => blk: {
            if (try self.getFromProto(receiver, self.protos.symbol, key)) |m| break :blk m;
            break :blk JSValue.UNDEFINED;
        },
        .regex => |box| blk: {
            if (std.mem.eql(u8, key, "lastIndex")) break :blk self.regexState(obj).last_index.retain();
            if (self.regexProps(obj)) |bag| {
                if (try self.getFromProto(receiver, bag, key)) |m| break :blk m;
            }
            const rx_proto = self.proto_refs.get(@intFromPtr(box)) orelse self.rootProtos().regex;
            if (try self.getFromProto(receiver, rx_proto, key)) |m| break :blk m;
            break :blk JSValue.UNDEFINED;
        },
        // Spec says TypeError here (not ReferenceError). The optional
        // chaining guards short-circuit BEFORE getProperty, so `a?.b`
        // on null still yields undefined without ever reaching this.
        .undefined, .null => self.throwError(.type_error, "Cannot read properties of {s} (reading '{s}')", .{ if (obj.isNull()) "null" else "undefined", key }),
    };
}

/// Writing to an array: numeric indices (grow with undefined holes
/// past the end -- narrowing vs true sparse arrays) and `length`
/// (truncate/extend). Any other key is NotImplemented (arrays have no
/// general property bag here).
pub fn setArrayProperty(self: *Interpreter, obj: JSValue, key: []const u8, value: JSValue) anyerror!void {
    const arr = &obj.asArray().value;
    if (std.mem.eql(u8, key, "length")) {
        if (self.arguments_arrays.contains(@intFromPtr(obj.asArray()))) {
            return self.setObjectProperty(try self.arrayPropsObject(obj), key, value);
        }
        const n = try self.toUint32JS(value);
        const num = try self.toNumberJS(value);
        if (@as(f64, @floatFromInt(n)) != num) return self.throwError(.range_error, "Invalid array length", .{});
        if (!arr.isLengthWritable()) return self.throwError(.type_error, "Cannot assign to read only property 'length' of array", .{});
        if (!try property_desc.arraySetLengthRaw(self, obj, n)) {
            return self.throwError(.type_error, "Cannot delete non-configurable array element", .{});
        }
        return;
    }
    const idx = zarray.CanonicalNumericIndexString(key) orelse {
        if (self.proto_refs.get(@intFromPtr(obj.asArray()))) |ext_proto| {
            if (ext_proto.isTypedArray()) {
                switch (canonicalNumericIndex(self.gc_allocator, key, ext_proto.asTypedArray().value.length())) {
                    .invalid_index => return,
                    else => {},
                }
            }
        }
        if (self.array_props.get(@intFromPtr(obj.asArray()))) |bag| {
            if (bag.asObject().value.getOwnRecord(key)) |rec| {
                if (rec.isAccessor()) {
                    const s = rec.setter orelse return self.throwError(.type_error, "Cannot set property {s} of array which has only a getter", .{key});
                    _ = try self.invokeFunction(s, obj, &.{value});
                    return;
                }
                return self.setObjectProperty(bag, key, value);
            }
        }
        const rp = self.rootProtos();
        const arr_proto = self.proto_refs.get(@intFromPtr(obj.asArray())) orelse
            if (self.arguments_arrays.contains(@intFromPtr(obj.asArray()))) rp.object else rp.array;
        if (arr_proto.isObject()) {
            var last_obj: *const @TypeOf(arr_proto.asObject().value) = &arr_proto.asObject().value;
            var current: ?*const @TypeOf(arr_proto.asObject().value) = &arr_proto.asObject().value;
            var found = false;
            while (current) |o| : (current = o.getPrototype()) {
                last_obj = o;
                const rec = o.getOwnRecord(key) orelse continue;
                found = true;
                if (rec.isAccessor()) {
                    const s = rec.setter orelse return self.throwError(.type_error, "Cannot set property {s} of array which has only a getter", .{key});
                    _ = try self.invokeFunction(s, obj, &.{value});
                    return;
                }
                if (!rec.descriptor.writable) {
                    return self.throwError(.type_error, "Cannot assign to read only property '{s}' of array", .{key});
                }
                break;
            }
            if (!found) {
                const Box = @TypeOf(arr_proto.asObject().*);
                const last_box: *const Box = @fieldParentPtr("value", last_obj);
                if (self.proto_refs.get(@intFromPtr(last_box))) |ext_proto| {
                    if (!ext_proto.isObject() and !ext_proto.isNull()) {
                        if (!try self.setPropertyWithReceiver(ext_proto, key, value, obj)) {
                            return self.throwError(.type_error, "Cannot set property '{s}' of array", .{property_desc.displayKey(key)});
                        }
                        return;
                    }
                }
            }
        } else if (!arr_proto.isNull()) {
            if (!try self.setPropertyWithReceiver(arr_proto, key, value, obj)) {
                return self.throwError(.type_error, "Cannot set property '{s}' of array", .{property_desc.displayKey(key)});
            }
            return;
        }
        return self.setObjectProperty(try self.arrayPropsObject(obj), key, value);
    };
    const has_own_elem = idx < arr.length() and !arr.isHole(idx);
    if (!has_own_elem) {
        const rp = self.rootProtos();
        const arr_proto = self.proto_refs.get(@intFromPtr(obj.asArray())) orelse
            if (self.arguments_arrays.contains(@intFromPtr(obj.asArray()))) rp.object else rp.array;
        if (arr_proto.isTypedArray() and (arr_proto.asTypedArray().value.isOutOfBounds() or idx >= arr_proto.asTypedArray().value.length())) {
            return;
        }
        if (arr_proto.isObject()) {
            var last_obj: *const @TypeOf(arr_proto.asObject().value) = &arr_proto.asObject().value;
            var current: ?*const @TypeOf(arr_proto.asObject().value) = &arr_proto.asObject().value;
            var found = false;
            while (current) |o| : (current = o.getPrototype()) {
                last_obj = o;
                const rec = o.getOwnRecord(key) orelse continue;
                found = true;
                if (rec.isAccessor()) {
                    const s = rec.setter orelse return self.throwError(.type_error, "Cannot set property {s} of array which has only a getter", .{key});
                    _ = try self.invokeFunction(s, obj, &.{value});
                    return;
                }
                if (!rec.descriptor.writable) {
                    return self.throwError(.type_error, "Cannot assign to read only property '{s}' of array", .{key});
                }
                break;
            }
            if (!found) {
                const Box = @TypeOf(arr_proto.asObject().*);
                const last_box: *const Box = @fieldParentPtr("value", last_obj);
                if (self.proto_refs.get(@intFromPtr(last_box))) |ext_proto| {
                    if (!ext_proto.isObject() and !ext_proto.isNull()) {
                        if (!try self.setPropertyWithReceiver(ext_proto, key, value, obj)) {
                            return self.throwError(.type_error, "Cannot set property '{s}' of array", .{property_desc.displayKey(key)});
                        }
                        return;
                    }
                }
            }
        } else if (!arr_proto.isNull()) {
            if (!try self.setPropertyWithReceiver(arr_proto, key, value, obj)) {
                return self.throwError(.type_error, "Cannot set property '{s}' of array", .{property_desc.displayKey(key)});
            }
            return;
        }
    }
    if (idx >= arr.length() and !arr.isLengthWritable()) {
        return self.throwError(.type_error, "Cannot add property to array: length is not writable", .{});
    }
    if (self.array_props.get(@intFromPtr(obj.asArray()))) |bag| {
        if (bag.asObject().value.getOwnRecordMut(key)) |rec| {
            if (rec.isAccessor()) {
                const s = rec.setter orelse return self.throwError(.type_error, "Cannot set property {s} of array which has only a getter", .{key});
                _ = try self.invokeFunction(s, obj, &.{value});
                return;
            }
            if (!rec.descriptor.writable) {
                return self.throwError(.type_error, "Cannot assign to read only property '{s}' of array", .{key});
            }
            rec.value.deinit();
            rec.value = value.retain();
        } else if (bag.asObject().value.is_frozen) {
            return self.throwError(.type_error, "Cannot assign to read only property '{s}' of array", .{key});
        } else if ((idx >= arr.length() or arr.isHole(idx)) and !bag.asObject().value.is_extensible) {
            return self.throwError(.type_error, "Cannot add property {s}, object is not extensible", .{key});
        }
    }
    const old = arr.getOpt(idx);
    try arr.set(idx, value.retain());
    if (old) |o| o.deinit();
}

/// Integer-indexed exotic [[Set]]: a canonical numeric index writes
/// through `typedElemSet` (which itself coerces the value BEFORE
/// checking bounds and silently no-ops if out of range -- matches
/// real spec exactly, verified against real Node). Non-numeric keys
/// delegate to OrdinarySet (extraProps bag + prototype chain).
pub fn setTypedArrayProperty(self: *Interpreter, obj: JSValue, key: []const u8, value: JSValue) anyerror!void {
    const box = obj.asTypedArray();
    switch (parseCanonicalNumericIndex(self.gc_allocator, key)) {
        .integer_index => |idx| {
            if (self.isTypedArrayImmutable(obj)) {
                return self.throwError(.type_error, "Cannot modify an immutable TypedArray", .{});
            }
            try builtin_helpers.typedElemSetBox(self, &box.value, idx, value);
            return;
        },
        .invalid_index => {
            if (self.isTypedArrayImmutable(obj)) {
                return self.throwError(.type_error, "Cannot modify an immutable TypedArray", .{});
            }
            try builtin_helpers.typedElemSetBox(self, &box.value, null, value);
            return;
        },
        .not_numeric => {
            if (self.extraProps(obj)) |bag| {
                if (bag.asObject().value.getOwnRecord(key)) |rec| {
                    if (rec.isAccessor()) {
                        const setter = rec.setter orelse return self.throwError(.type_error, "Cannot set property {s} of TypedArray which has only a getter", .{key});
                        _ = try self.invokeFunction(setter, obj, &.{value});
                        return;
                    }
                    return self.setObjectProperty(bag, key, value);
                }
            }
            const proto = typedArrayInstanceProto(self, obj);
            if (proto.isObject()) {
                var current: ?*const @TypeOf(proto.asObject().value) = &proto.asObject().value;
                while (current) |o| : (current = o.getPrototype()) {
                    const rec = o.getOwnRecord(key) orelse continue;
                    if (rec.isAccessor()) {
                        const setter = rec.setter orelse return self.throwError(.type_error, "Cannot set property {s} of TypedArray which has only a getter", .{key});
                        _ = try self.invokeFunction(setter, obj, &.{value});
                        return;
                    }
                    if (!rec.descriptor.writable) {
                        return self.throwError(.type_error, "Cannot assign to read only property '{s}' of TypedArray", .{key});
                    }
                    break;
                }
            }
            return self.setObjectProperty(try self.extraPropsObject(obj), key, value);
        },
    }
}

/// [[Set]] on an `.object` JSValue with accessor dispatch: a setter
/// anywhere on the chain is invoked with this = the receiver; a
/// getter-only accessor has no setter to invoke, which is a [[Set]]
/// failure -- this engine is always-strict (no non-strict mode at
/// all), so that failure is a TypeError, not the sloppy-mode silent
/// no-op real JS would do without "use strict" (confirmed against
/// real Node: `"use strict"; o.getterOnly = 1;` throws TypeError
/// there too). The first *data* record found stops the walk and the
/// write shadows it as an own property, exactly like real JS.
pub fn setObjectProperty(self: *Interpreter, obj: JSValue, key: []const u8, value: JSValue) anyerror!void {
    var last_obj: *const @TypeOf(obj.asObject().value) = &obj.asObject().value;
    var current: ?*const @TypeOf(obj.asObject().value) = &obj.asObject().value;
    var found = false;
    while (current) |o| : (current = o.getPrototype()) {
        last_obj = o;
        const rec = o.getOwnRecord(key) orelse continue;
        found = true;
        if (rec.isAccessor()) {
            const s = rec.setter orelse return self.throwError(.type_error, "Cannot set property {s} of #<Object> which has only a getter", .{key});
            _ = try self.invokeFunction(s, obj, &.{value});
            return;
        }
        if (current != &obj.asObject().value and !rec.descriptor.writable) {
            return self.throwError(.type_error, "Cannot assign to read only property '{s}' of object", .{key});
        }
        break;
    }
    if (!found) {
        const Box = @TypeOf(obj.asObject().*);
        const last_box: *const Box = @fieldParentPtr("value", last_obj);
        if (self.proto_refs.get(@intFromPtr(last_box))) |ext_proto| {
            if (ext_proto.isProxy()) {
                if (!try self.setPropertyWithReceiver(ext_proto, key, value, obj)) {
                    return self.throwError(.type_error, "Cannot set property '{s}' of object", .{property_desc.displayKey(key)});
                }
                return;
            }
            if (ext_proto.isTypedArray()) {
                switch (canonicalNumericIndex(self.gc_allocator, key, ext_proto.asTypedArray().value.length())) {
                    .invalid_index => return,
                    .valid_index => {},
                    .not_numeric => {
                        if (self.extraProps(ext_proto)) |bag| {
                            if (bag.asObject().value.getOwnRecord(key)) |rec| {
                                if (rec.isAccessor()) {
                                    const s = rec.setter orelse return self.throwError(.type_error, "Cannot set property {s} of #<Object> which has only a getter", .{key});
                                    _ = try self.invokeFunction(s, obj, &.{value});
                                    return;
                                }
                                if (!rec.descriptor.writable) {
                                    return self.throwError(.type_error, "Cannot assign to read only property '{s}' of object", .{key});
                                }
                            }
                        }
                        const ta_proto = typedArrayInstanceProto(self, ext_proto);
                        if (ta_proto.isObject()) {
                            var cur: ?*const @TypeOf(ta_proto.asObject().value) = &ta_proto.asObject().value;
                            while (cur) |p| : (cur = p.getPrototype()) {
                                const rec = p.getOwnRecord(key) orelse continue;
                                if (rec.isAccessor()) {
                                    const s = rec.setter orelse return self.throwError(.type_error, "Cannot set property {s} of #<Object> which has only a getter", .{key});
                                    _ = try self.invokeFunction(s, obj, &.{value});
                                    return;
                                }
                                if (!rec.descriptor.writable) {
                                    return self.throwError(.type_error, "Cannot assign to read only property '{s}' of object", .{key});
                                }
                                break;
                            }
                        }
                    },
                }
            } else if (!ext_proto.isObject() and !ext_proto.isNull()) {
                if (!try self.setPropertyWithReceiver(ext_proto, key, value, obj)) {
                    return self.throwError(.type_error, "Cannot set property '{s}' of object", .{property_desc.displayKey(key)});
                }
                return;
            }
        }
    }
    // Always-strict [[Set]] failures are real TypeErrors, not raw
    // Zig errors (the descriptor flags finally bite here).
    // getOwn (NOT get): get() walks the prototype chain, which would
    // capture an INHERITED value here and wrongly release something
    // the prototype object still owns -- set() only ever touches own
    // properties, so the displaced value must come from getOwn().
    const old = obj.asObject().value.getOwn(key);
    obj.asObject().value.set(key, value.retain()) catch |err| return switch (err) {
        error.PropertyNotWritable => self.throwError(.type_error, "Cannot assign to read only property '{s}' of object", .{key}),
        error.ObjectIsFrozen => self.throwError(.type_error, "Cannot assign to read only property '{s}' of object", .{key}),
        error.ObjectNotExtensible => self.throwError(.type_error, "Cannot add property {s}, object is not extensible", .{key}),
        else => err,
    };
    // The property write above just overwrote (or shadowed) whatever
    // was there -- release the value it displaced (ZObject.set doesn't
    // know about JSValue/refcounting, so this is the interpreter's job).
    if (old) |o| o.deinit();
    if (zvalue.equality.strictEquals(obj, self.protos.array)) {
        if (zarray.CanonicalNumericIndexString(key)) |idx| {
            const cur_len_v = obj.asObject().value.getOwn("length") orelse JSValue.fromNumber(0);
            const cur_len: usize = if (cur_len_v.isNumber()) @intFromFloat(cur_len_v.asNumber()) else 0;
            if (idx >= cur_len) {
                try obj.asObject().value.set("length", JSValue.fromNumber(@floatFromInt(idx + 1)));
            }
        }
    }
}

/// Deletes `obj`'s own `key`, releasing the displaced value/getter/
/// setter (ZObject.delete() frees the key string but knows nothing
/// about JSValue/refcounting). ALWAYS returns true on this path --
/// matches real spec [[Delete]]: removing a missing key is still a
/// "successful" delete; the only failure case (non-configurable/
/// frozen) throws instead of returning false, same as before this
/// was factored out of `evalUnary`'s `.delete` case (now shared with
/// a Proxy's `deleteProperty` trap fallback, when absent).
pub fn deleteObjectProperty(self: *Interpreter, obj: JSValue, key: []const u8) anyerror!bool {
    _ = self;
    const old_rec = obj.asObject().value.getOwnRecord(key);
    const old_value = if (old_rec) |r| r.value else null;
    const old_getter = if (old_rec) |r| r.getter else null;
    const old_setter = if (old_rec) |r| r.setter else null;
    const removed = obj.asObject().value.delete(key) catch |err| return switch (err) {
        error.PropertyNotConfigurable, error.ObjectIsFrozen => false,
        else => err,
    };
    if (removed) {
        if (old_value) |v| v.deinit();
        if (old_getter) |g| g.deinit();
        if (old_setter) |s| s.deinit();
    }
    return true;
}

fn setOnReceiver(self: *Interpreter, receiver: JSValue, key: []const u8, value: JSValue) anyerror!bool {
    if (!builtin_helpers.isObjectLike(receiver)) return false;
    var has_existing = false;
    switch (receiver.unpack()) {
        .object => |box| {
            if (box.value.getOwnRecord(key)) |rec| {
                if (rec.isAccessor() or !rec.descriptor.writable) return false;
                has_existing = true;
            }
        },
        .typed_array => |box| {
            switch (canonicalNumericIndex(self.gc_allocator, key, box.value.length())) {
                .valid_index => {
                    if (box.value.isOutOfBounds()) return false;
                    has_existing = true;
                },
                .invalid_index => return false,
                .not_numeric => {
                    if (self.extraProps(receiver)) |bag| {
                        if (bag.asObject().value.getOwnRecord(key)) |rec| {
                            if (rec.isAccessor() or !rec.descriptor.writable) return false;
                            has_existing = true;
                        }
                    }
                },
            }
        },
        else => {
            const key_val = try property_desc.keyToValue(self, key);
            defer key_val.deinit();
            const existing = try object_builtins.objectGetOwnPropertyDescriptor(self, self.gc_allocator, JSValue.UNDEFINED, &.{ receiver, key_val });
            defer existing.deinit();
            if (existing.isObject()) {
                const ex_obj = &existing.asObject().value;
                if (ex_obj.hasOwnProperty("get") or ex_obj.hasOwnProperty("set")) return false;
                const w = if (ex_obj.get("writable")) |wv| coercion.isTruthy(wv) else false;
                if (!w) return false;
                has_existing = true;
            }
        },
    }
    if (has_existing) {
        const d: property_desc.ParsedDesc = .{
            .has_value = true,
            .value = value,
        };
        return property_desc.defineOwnProperty(self, receiver, key, &d);
    }
    const d: property_desc.ParsedDesc = .{
        .has_value = true,
        .value = value,
        .has_writable = true,
        .writable = true,
        .has_enumerable = true,
        .enumerable = true,
        .has_configurable = true,
        .configurable = true,
    };
    return property_desc.defineOwnProperty(self, receiver, key, &d);
}

/// ECMA-262 [[Set]](O, P, V, Receiver) returning `bool` (for `Reflect.set`
/// and Proxy prototype chains), without throwing TypeError on non-writable /
/// non-extensible / getter-only failures.
pub fn setPropertyWithReceiver(self: *Interpreter, obj: JSValue, key: []const u8, value: JSValue, receiver: JSValue) anyerror!bool {
    switch (obj.unpack()) {
        .typed_array => |box| {
            switch (parseCanonicalNumericIndex(self.gc_allocator, key)) {
                .integer_index => |idx| {
                    if (self.isTypedArrayImmutable(obj)) return false;
                    if (property_desc.sameValue(obj, receiver)) {
                        try builtin_helpers.typedElemSetBox(self, &box.value, idx, value);
                        return true;
                    }
                    if (box.value.isOutOfBounds() or idx >= box.value.length()) return true;
                    return setOnReceiver(self, receiver, key, value);
                },
                .invalid_index => {
                    if (self.isTypedArrayImmutable(obj)) return false;
                    if (property_desc.sameValue(obj, receiver)) {
                        try builtin_helpers.typedElemSetBox(self, &box.value, null, value);
                        return true;
                    }
                    return true;
                },
                .not_numeric => {
                    if (self.extraProps(obj)) |bag| {
                        if (bag.asObject().value.getOwnRecord(key)) |rec| {
                            if (rec.isAccessor()) {
                                const setter = rec.setter orelse return false;
                                const res = try self.invokeFunction(setter, receiver, &.{value});
                                res.deinit();
                                return true;
                            }
                            if (!rec.descriptor.writable) return false;
                            return setOnReceiver(self, receiver, key, value);
                        }
                    }
                    const proto = typedArrayInstanceProto(self, obj);
                    if (proto.isObject()) {
                        var current: ?*const @TypeOf(proto.asObject().value) = &proto.asObject().value;
                        while (current) |o| : (current = o.getPrototype()) {
                            const rec = o.getOwnRecord(key) orelse continue;
                            if (rec.isAccessor()) {
                                const setter = rec.setter orelse return false;
                                const res = try self.invokeFunction(setter, receiver, &.{value});
                                res.deinit();
                                return true;
                            }
                            if (!rec.descriptor.writable) return false;
                            break;
                        }
                    }
                    return setOnReceiver(self, receiver, key, value);
                },
            }
        },
        .object => |box| {
            if (@import("module_namespace.zig").record(self, obj) != null) return false;
            var last_obj: *const @TypeOf(box.value) = &box.value;
            var current: ?*const @TypeOf(box.value) = &box.value;
            var found = false;
            var hit_proxy_parent: ?JSValue = null;
            while (current) |o| : (current = o.getPrototype()) {
                last_obj = o;
                const Box = @TypeOf(obj.asObject().*);
                const cur_box: *const Box = @fieldParentPtr("value", o);
                if (o != &box.value and @import("module_namespace.zig").info(self, JSValue.fromObject(@constCast(cur_box))) != null) {
                    // Module Namespace Exotic Object [[Set]] returns false without triggering evaluation.
                    return false;
                }
                if (o.getOwnRecord(key)) |rec| {
                    found = true;
                    if (rec.isAccessor()) {
                        const s = rec.setter orelse return false;
                        const res = try self.invokeFunction(s, receiver, &.{value});
                        res.deinit();
                        return true;
                    }
                    if (!rec.descriptor.writable) return false;
                    break;
                }
                if (self.proto_refs.get(@intFromPtr(cur_box))) |ext_proto| {
                    if (!ext_proto.isObject() and !ext_proto.isNull()) {
                        hit_proxy_parent = ext_proto;
                        break;
                    }
                }
            }
            if (hit_proxy_parent) |ext_proto| {
                return self.setPropertyWithReceiver(ext_proto, key, value, receiver);
            }
            if (!found) {
                const Box = @TypeOf(obj.asObject().*);
                const last_box: *const Box = @fieldParentPtr("value", last_obj);
                if (self.proto_refs.get(@intFromPtr(last_box))) |ext_proto| {
                    if (!ext_proto.isObject() and !ext_proto.isNull()) {
                        return self.setPropertyWithReceiver(ext_proto, key, value, receiver);
                    }
                }
            }
            return setOnReceiver(self, receiver, key, value);
        },
        .proxy => |box| {
            try self.checkStack();
            if (try self.proxyTrap(box, "set")) |trap_fn| {
                defer trap_fn.deinit();
                const key_val = try property_desc.keyToValue(self, key);
                defer key_val.deinit();
                const result = try self.callValue(trap_fn, box.value.handler, &.{ box.value.target, key_val, value, receiver }, "set");
                defer result.deinit();
                if (!coercion.isTruthy(result)) return false;
                try validateProxySetInvariant(self, box.value.target, key, key_val, value);
                return true;
            }
            return self.setPropertyWithReceiver(box.value.target, key, value, receiver);
        },
        .array => |box| {
            if (std.mem.eql(u8, key, "length") and !self.arguments_arrays.contains(@intFromPtr(box))) {
                if (property_desc.sameValue(obj, receiver)) {
                    var d = property_desc.ParsedDesc{ .has_value = true, .value = value };
                    return property_desc.arraySetLengthDesc(self, obj, &d);
                }
                if (!box.value.isLengthWritable()) return false;
                return setOnReceiver(self, receiver, key, value);
            }
            if (property_desc.sameValue(obj, receiver)) {
                try self.setPropertyOnValue(obj, key, value);
                return true;
            }
            return setOnReceiver(self, receiver, key, value);
        },
        .regex => |box| {
            if (std.mem.eql(u8, key, "lastIndex")) {
                if (!self.regexState(obj).last_index_writable) return false;
                if (property_desc.sameValue(obj, receiver)) {
                    try @import("regex_builtins.zig").setLastIndex(self, obj, value.retain());
                    return true;
                }
                return setOnReceiver(self, receiver, key, value);
            }
            if (self.regexProps(obj)) |bag| {
                if (bag.asObject().value.getOwnRecord(key)) |rec| {
                    if (rec.isAccessor()) {
                        const s = rec.setter orelse return false;
                        const res = try self.invokeFunction(s, receiver, &.{value});
                        res.deinit();
                        return true;
                    }
                    if (!rec.descriptor.writable) return false;
                    return setOnReceiver(self, receiver, key, value);
                }
            }
            const rx_proto = self.proto_refs.get(@intFromPtr(box)) orelse self.rootProtos().regex;
            if (rx_proto.isObject()) {
                var current: ?*const @TypeOf(rx_proto.asObject().value) = &rx_proto.asObject().value;
                while (current) |o| : (current = o.getPrototype()) {
                    const rec = o.getOwnRecord(key) orelse continue;
                    if (rec.isAccessor()) {
                        const s = rec.setter orelse return false;
                        const res = try self.invokeFunction(s, receiver, &.{value});
                        res.deinit();
                        return true;
                    }
                    if (!rec.descriptor.writable) return false;
                    break;
                }
            } else if (!rx_proto.isNull()) {
                return self.setPropertyWithReceiver(rx_proto, key, value, receiver);
            }
            return setOnReceiver(self, receiver, key, value);
        },
        else => {
            if (property_desc.sameValue(obj, receiver)) {
                try self.setPropertyOnValue(obj, key, value);
                return true;
            }
            return setOnReceiver(self, receiver, key, value);
        },
    }
}

fn validateProxySetInvariant(self: *Interpreter, target: JSValue, key: []const u8, key_val: JSValue, value: JSValue) anyerror!void {
    const target_desc = try object_builtins.objectGetOwnPropertyDescriptor(self, self.gc_allocator, JSValue.UNDEFINED, &.{ target, key_val });
    defer target_desc.deinit();
    if (!target_desc.isObject()) return;
    const td_obj = &target_desc.asObject().value;
    const cfg = if (td_obj.get("configurable")) |c| coercion.isTruthy(c) else false;
    if (cfg) return;
    if (td_obj.hasOwnProperty("value")) {
        const w = if (td_obj.get("writable")) |wv| coercion.isTruthy(wv) else false;
        if (!w) {
            const tv = td_obj.get("value") orelse JSValue.UNDEFINED;
            if (!property_desc.sameValue(value, tv)) {
                return self.throwError(.type_error, "'set' on proxy: trap returned truish for property '{s}' which exists in the proxy target as a non-configurable and non-writable data property with a different value", .{property_desc.displayKey(key)});
            }
        }
    } else if (td_obj.hasOwnProperty("set")) {
        const sv = td_obj.get("set") orelse JSValue.UNDEFINED;
        if (sv.isUndefined()) {
            return self.throwError(.type_error, "'set' on proxy: trap returned truish for property '{s}' which exists in the proxy target as a non-configurable and non-writable accessor property without a setter", .{property_desc.displayKey(key)});
        }
    }
}

/// Full `obj[key] = value` dispatch by receiver type -- factored out
/// of `assignTo`'s `.member` case (which now just resolves `obj`/
/// `key` from the AST and delegates here) so `Reflect.set` can reuse
/// the exact same logic. Split, not a blanket conversion:
/// null/undefined is a real spec TypeError, but every other
/// non-object receiver this doesn't special-case (arrays/strings/
/// numbers already have their own arms above) is a genuine feature
/// gap -- NotImplemented is the honest answer, and a JS `catch` must
/// never swallow it.
pub fn setPropertyOnValue(self: *Interpreter, obj: JSValue, key: []const u8, value: JSValue) anyerror!void {
    if (obj.isUndefined() or obj.isNull()) {
        return self.throwError(.type_error, "Cannot set properties of {s} (setting '{s}')", .{ if (obj.isNull()) "null" else "undefined", key });
    }
    if (obj.tag() == .temporal) {
        const bag = try self.temporalPropsObject(obj);
        if (bag.asObject().value.getOwnRecord(key)) |rec| {
            if (rec.isAccessor()) {
                const setter = rec.setter orelse return self.throwError(.type_error, "Cannot set getter-only Temporal property {s}", .{key});
                const result = try self.invokeFunction(setter, obj, &.{value});
                result.deinit();
                return;
            }
        } else {
            const proto = self.temporalPrototype(obj);
            if (proto.isObject()) {
                var current: ?*const @TypeOf(proto.asObject().value) = &proto.asObject().value;
                while (current) |p| : (current = p.getPrototype()) {
                    const rec = p.getOwnRecord(key) orelse continue;
                    if (rec.isAccessor()) {
                        const setter = rec.setter orelse return self.throwError(.type_error, "Cannot set getter-only Temporal property {s}", .{key});
                        const result = try self.invokeFunction(setter, obj, &.{value});
                        result.deinit();
                        return;
                    }
                    break;
                }
            }
        }
        return self.setObjectProperty(bag, key, value);
    }
    if (obj.isFunction()) {
        // `F.prototype = {...}` overwrites the callable's slot;
        // everything else goes into the statics bag (class statics,
        // F.myProp = 1 -- the old "functions have no property bag"
        // gap is gone).
        if (std.mem.eql(u8, key, "prototype") and (obj.asFunction().value.prototype != null or obj.asFunction().value.constructable)) {
            if (obj.asFunction().value.ctx == @as(*anyopaque, @ptrCast(self))) return self.throwError(.type_error, "Cannot assign to read only property 'prototype' of function '{s}'", .{obj.asFunction().value.name});
            if (obj.asFunction().value.statics) |bag| {
                if (bag.asObject().value.getOwnRecord("prototype")) |rec| {
                    if (!rec.isAccessor() and !rec.descriptor.writable) {
                        return self.throwError(.type_error, "Cannot assign to read only property 'prototype' of function '{s}'", .{obj.asFunction().value.name});
                    }
                    return self.setObjectProperty(bag, key, value);
                }
            }
            // Old one released only after the new one is stored, so
            // `F.prototype = F.prototype` never drops it to zero midway.
            // Instances made from the old one hold their own reference.
            const old = obj.asFunction().value.prototype;
            obj.asFunction().value.prototype = value.retain();
            if (old) |o| o.deinit();
            return;
        }
        // `.name`/`.length` start life as virtual (writable: false)
        // properties backed by the Callable struct, not a real bag
        // entry -- a bare assignment (unlike a `static name(){}`
        // class member or `Object.defineProperty`, both of which use
        // [[DefineOwnProperty]] and bypass writability) must respect
        // that and fail, same as assigning any other non-writable
        // own data property. Once something HAS put an own record in
        // the bag (either of those two paths), plain assignment falls
        // through below and is governed by that record's own writable
        // flag, like any ordinary object property.
        if (std.mem.eql(u8, key, "name") or std.mem.eql(u8, key, "length")) {
            const already_own = if (obj.asFunction().value.statics) |bag| bag.asObject().value.has(key) else false;
            if (!already_own) {
                return self.throwError(.type_error, "Cannot assign to read only property '{s}' of function", .{key});
            }
        }
        if (obj.asFunction().value.statics) |bag| {
            if (bag.asObject().value.has(key)) {
                return self.setObjectProperty(bag, key, value);
            }
        }
        // Real [[Set]]: an inherited ACCESSOR (e.g.
        // `Object.defineProperty(Function.prototype, "x", {get,set})`)
        // must invoke the setter with `this` = this function, not
        // silently create an own property in the statics bag -- same
        // walk `setObjectProperty` already does for plain objects,
        // applied to the function's own prototype chain (getProperty's
        // `.function` case reads from this same `self.protos.function`
        // chain for inherited lookups).
        var fn_proto = self.proto_refs.get(@intFromPtr(obj.asFunction())) orelse self.defaultFunctionProto(obj);
        var fp_depth: usize = 0;
        while (fn_proto.isFunction() and fp_depth < 64) : (fp_depth += 1) {
            if (fn_proto.asFunction().value.statics) |sbag| {
                if (sbag.asObject().value.getOwnRecord(key)) |rec| {
                    if (rec.isAccessor()) {
                        const s = rec.setter orelse return self.throwError(.type_error, "Cannot set property {s} of #<Function> which has only a getter", .{key});
                        _ = try self.invokeFunction(s, obj, &.{value});
                        return;
                    }
                    if (!rec.descriptor.writable) {
                        return self.throwError(.type_error, "Cannot assign to read only property '{s}' of function", .{key});
                    }
                    break;
                }
            }
            fn_proto = self.proto_refs.get(@intFromPtr(fn_proto.asFunction())) orelse self.defaultFunctionProto(fn_proto);
        }
        if (fn_proto.isObject()) {
            var current: ?*const @TypeOf(fn_proto.asObject().value) = &fn_proto.asObject().value;
            while (current) |o| : (current = o.getPrototype()) {
                const rec = o.getOwnRecord(key) orelse continue;
                if (rec.isAccessor()) {
                    const s = rec.setter orelse return self.throwError(.type_error, "Cannot set property {s} of #<Function> which has only a getter", .{key});
                    _ = try self.invokeFunction(s, obj, &.{value});
                    return;
                }
                break;
            }
        }
        const bag = try self.functionStatics(obj);
        return self.setObjectProperty(bag, key, value);
    }
    if (obj.isArray()) return self.setArrayProperty(obj, key, value);
    if (obj.isTypedArray()) return self.setTypedArrayProperty(obj, key, value);
    if (obj.isArrayBuffer() or obj.isDataView() or obj.isDate() or obj.isPromise() or obj.isMap() or obj.isSet() or obj.isError()) {
        if (obj.isError() and std.mem.eql(u8, key, "message") and self.extraProps(obj) == null) {
            const s = try self.toDisplayStringJS(self.gc_allocator, value);
            defer self.gc_allocator.free(s);
            const box = obj.asError();
            box.value.allocator.free(box.value.message);
            box.value.message = try box.value.allocator.dupe(u8, s);
            return;
        }
        if (self.extraProps(obj)) |bag| {
            if (bag.asObject().value.getOwnRecord(key)) |rec| {
                if (rec.isAccessor()) {
                    const setter = rec.setter orelse return self.throwError(.type_error, "Cannot set getter-only property {s}", .{key});
                    const res = try self.invokeFunction(setter, obj, &.{value});
                    res.deinit();
                    return;
                }
                return self.setObjectProperty(bag, key, value);
            }
        }
        const rp = self.rootProtos();
        const default_proto = switch (obj.tag()) {
            .array_buffer => if (obj.asArrayBuffer().value.is_shared) rp.shared_array_buffer else rp.array_buffer,
            .data_view => rp.data_view,
            .date => rp.date,
            .promise => rp.promise,
            .map => rp.map,
            .set => rp.set,
            .@"error" => rp.errorProtoFor(obj.asError().value.kind),
            else => unreachable,
        };
        const proto = if (Interpreter.heapBoxAddress(obj)) |addr| (self.proto_refs.get(addr) orelse default_proto) else default_proto;
        if (proto.isObject()) {
            var current: ?*const @TypeOf(proto.asObject().value) = &proto.asObject().value;
            while (current) |p| : (current = p.getPrototype()) {
                const rec = p.getOwnRecord(key) orelse continue;
                if (rec.isAccessor()) {
                    const setter = rec.setter orelse return self.throwError(.type_error, "Cannot set getter-only property {s}", .{key});
                    const res = try self.invokeFunction(setter, obj, &.{value});
                    res.deinit();
                    return;
                }
                if (!rec.descriptor.writable) return self.throwError(.type_error, "Cannot assign to read only property '{s}'", .{key});
                break;
            }
        }
        const bag = try self.extraPropsObject(obj);
        return self.setObjectProperty(bag, key, value);
    }
    if (obj.isRegex()) {
        if (std.mem.eql(u8, key, "lastIndex")) {
            return regex_builtins.setLastIndex(self, obj, value.retain());
        }
        if (self.regexProps(obj)) |bag| {
            if (bag.asObject().value.getOwnRecord(key)) |rec| {
                if (rec.isAccessor()) {
                    const setter = rec.setter orelse return self.throwError(.type_error, "Cannot set property {s} of [object RegExp] which has only a getter", .{key});
                    _ = try self.invokeFunction(setter, obj, &.{value});
                    return;
                }
                return self.setObjectProperty(bag, key, value);
            }
        }
        const rx_proto = self.proto_refs.get(@intFromPtr(obj.asRegex())) orelse self.rootProtos().regex;
        if (rx_proto.isObject()) {
            var current: ?*const @TypeOf(rx_proto.asObject().value) = &rx_proto.asObject().value;
            while (current) |o| : (current = o.getPrototype()) {
                const rec = o.getOwnRecord(key) orelse continue;
                if (!rec.isAccessor()) break;
                const setter = rec.setter orelse return self.throwError(.type_error, "Cannot set property {s} of [object RegExp] which has only a getter", .{key});
                _ = try self.invokeFunction(setter, obj, &.{value});
                return;
            }
        }
        return self.setObjectProperty(try self.regexPropsObject(obj), key, value);
    }
    if (obj.isProxy()) {
        try self.checkStack();
        const box = obj.asProxy();
        if (try self.proxyTrap(box, "set")) |trap_fn| {
            defer trap_fn.deinit();
            const key_val = try property_desc.keyToValue(self, key);
            defer key_val.deinit();
            const result = try self.callValue(trap_fn, box.value.handler, &.{ box.value.target, key_val, value, obj }, "set");
            defer result.deinit();
            if (!coercion.isTruthy(result)) {
                return self.throwError(.type_error, "'set' on proxy: trap returned falsish for property '{s}'", .{property_desc.displayKey(key)});
            }
            try validateProxySetInvariant(self, box.value.target, key, key_val, value);
            return;
        }
        if (!try self.setPropertyWithReceiver(box.value.target, key, value, obj)) {
            return self.throwError(.type_error, "Cannot set property '{s}' on proxy target", .{property_desc.displayKey(key)});
        }
        return;
    }
    if (!obj.isObject()) {
        const prim_proto: ?JSValue = switch (obj.tag()) {
            .number => self.protos.number,
            .string => self.protos.string,
            .boolean => self.protos.boolean,
            .symbol => self.protos.symbol,
            .bigint => self.protos.bigint,
            else => null,
        };
        if (prim_proto) |pp| {
            if (!try self.setPropertyWithReceiver(pp, key, value, obj)) {
                return self.throwError(.type_error, "Cannot add property {s} to a {s}: not supported yet", .{ key, @tagName(obj.tag()) });
            }
            return;
        }
        return self.throwError(.type_error, "Cannot add property {s} to a {s}: not supported yet", .{ key, @tagName(obj.tag()) });
    }
    // Writing a property on `globalThis` creates/updates a global
    // binding (`globalThis.foo = 1` makes `foo` a global) -- UNLESS
    // `key` already names one (`undefined`/`NaN`/`Infinity`, marked
    // `consts` in setupGlobals): then this must go through `assign()`
    // so the immutable-binding check fires (real TypeError, matching
    // Node's "Cannot assign to read only property ... of object
    // '#<Object>'"), same as delete's own already-existing hardcoded
    // non-configurable check for these same 3 names just above.
    // Blindly `define`-ing over an existing binding was a real bug:
    // `globalThis.undefined = 5` silently succeeded (test262
    // built-ins/undefined+NaN+Infinity/prop-desc.js).
    if (obj.isObject() and @import("module_namespace.zig").record(self, obj) != null) {
        return self.throwError(.type_error, "Cannot assign to read only property '{s}' of module namespace", .{property_desc.displayKey(key)});
    }
    if (self.realmOfGlobalObject(obj)) |gr| {
        const go_obj = &obj.asObject().value;
        if (go_obj.getOwnRecord(key) != null) {
            try self.setObjectProperty(obj, key, value);
            if (go_obj.getOwnRecord(key)) |rec| {
                if (!rec.isAccessor()) {
                    if (gr.global_var_names.contains(key) or gr.eval_var_names.contains(key)) {
                        const gve = gr.global_var_env orelse gr.global_env;
                        if (gve.containsBinding(key)) {
                            try gve.define(self.gc_allocator, key, rec.value.retain());
                        }
                    } else if (gr.global_env.containsBinding(key)) {
                        try gr.global_env.define(self.gc_allocator, key, rec.value.retain());
                    }
                }
            }
            return;
        }
        if (gr.global_var_names.contains(key) or gr.eval_var_names.contains(key)) {
            const gve = gr.global_var_env orelse gr.global_env;
            if (gve.containsBinding(key)) {
                gve.assign(key, value.retain()) catch |e| switch (e) {
                    error.ImmutableBinding => return self.throwError(.type_error, "Cannot assign to read only property '{s}' of object '#<Object>'", .{key}),
                    else => return e,
                };
                return;
            }
        }
        if (gr.global_env.containsBinding(key)) {
            gr.global_env.assign(key, value.retain()) catch |e| switch (e) {
                error.ImmutableBinding => return self.throwError(.type_error, "Cannot assign to read only property '{s}' of object '#<Object>'", .{key}),
                else => return e,
            };
            return;
        }
        var last_obj: *const @TypeOf(go_obj.*) = go_obj;
        var proto_cur: ?*const @TypeOf(go_obj.*) = go_obj.getPrototype();
        while (proto_cur) |p| : (proto_cur = p.getPrototype()) {
            last_obj = p;
            const rec = p.getOwnRecord(key) orelse continue;
            if (rec.isAccessor()) {
                return self.setObjectProperty(obj, key, value);
            }
            if (!rec.descriptor.writable) {
                return self.throwError(.type_error, "Cannot assign to read only property '{s}' of object", .{key});
            }
            break;
        }
        if (proto_cur == null) {
            const Box = @TypeOf(obj.asObject().*);
            const last_box: *const Box = @fieldParentPtr("value", last_obj);
            if (self.proto_refs.get(@intFromPtr(last_box))) |ext_proto| {
                if (!ext_proto.isObject() and !ext_proto.isNull()) {
                    if (!try self.setPropertyWithReceiver(ext_proto, key, value, obj)) {
                        return self.throwError(.type_error, "Cannot set property '{s}' of object", .{property_desc.displayKey(key)});
                    }
                    return;
                }
            }
        }
        if (!go_obj.is_extensible) {
            return self.throwError(.type_error, "Cannot add property {s}, object is not extensible", .{key});
        }
        try gr.global_env.define(self.gc_allocator, try self.arena_state.allocator().dupe(u8, key), value.retain());
        return;
    }
    try self.setObjectProperty(obj, key, value);
}

/// Full `delete obj[key]` dispatch by receiver type (proxy's
/// `deleteProperty` trap or no-trap delegation, plain object via
/// `deleteObjectProperty`, anything else a spec-matching no-op
/// `true`) -- factored out of `evalUnary`'s `.delete` case so
/// `Reflect.deleteProperty` can reuse the exact same logic.
pub fn deletePropertyOnValue(self: *Interpreter, obj: JSValue, key: []const u8) anyerror!bool {
    if (obj.isProxy()) {
        try self.checkStack();
        const box = obj.asProxy();
        if (try self.proxyTrap(box, "deleteProperty")) |trap_fn| {
            defer trap_fn.deinit();
            const key_val = try property_desc.keyToValue(self, key);
            defer key_val.deinit();
            const result = try self.callValue(trap_fn, box.value.handler, &.{ box.value.target, key_val }, "deleteProperty");
            defer result.deinit();
            if (!coercion.isTruthy(result)) return false;
            const target_desc = try object_builtins.objectGetOwnPropertyDescriptor(self, self.gc_allocator, JSValue.UNDEFINED, &.{ box.value.target, key_val });
            defer target_desc.deinit();
            if (target_desc.isObject()) {
                const cfg = if (target_desc.asObject().value.get("configurable")) |c| coercion.isTruthy(c) else false;
                if (!cfg) {
                    return self.throwError(.type_error, "'deleteProperty' on proxy: trap returned truish for property '{s}' which is non-configurable in the proxy target", .{property_desc.displayKey(key)});
                }
                if (!try object_builtins.isExtensibleInternal(self, box.value.target)) {
                    return self.throwError(.type_error, "'deleteProperty' on proxy: trap returned truish for property '{s}' but the proxy target is not extensible", .{property_desc.displayKey(key)});
                }
            }
            return true;
        }
        return self.deletePropertyOnValue(box.value.target, key);
    }
    if (obj.tag() == .temporal) {
        if (self.temporalProps(obj)) |bag| return self.deleteObjectProperty(bag, key);
        return true;
    }
    if (obj.isFunction()) {
        // name/length are configurable (spec) but aren't backed by a
        // real ZObject bag entry -- they're read straight off the
        // Callable struct (see getProperty's `.function` case), so
        // "deleting" them just flips a side-table flag that
        // hasOwnProperty/getOwnPropertyDescriptor/getProperty all
        // consult instead of actually clearing Callable.name/.arity
        // (which stay intact -- other machinery, e.g. stack traces,
        // still needs the real name).
        if (std.mem.eql(u8, key, "name")) {
            if (obj.asFunction().value.statics) |bag| {
                if (bag.asObject().value.hasOwnProperty("name")) {
                    if (!try self.deleteObjectProperty(bag, "name")) return false;
                }
            }
            try self.markFnPropDeleted(obj, "name");
            return true;
        }
        if (std.mem.eql(u8, key, "length")) {
            if (obj.asFunction().value.statics) |bag| {
                if (bag.asObject().value.hasOwnProperty("length")) {
                    if (!try self.deleteObjectProperty(bag, "length")) return false;
                }
            }
            try self.markFnPropDeleted(obj, "length");
            return true;
        }
        // Real spec: `.prototype` is non-configurable on an ordinary
        // constructable function/class -- always-strict (see README),
        // so a failed [[Delete]] here must throw, not silently return
        // false (confirmed against real Node). Functions with no
        // `.prototype` at all (arrows, methods) have nothing to delete,
        // so fall through to the bag lookup below like any other miss.
        if (std.mem.eql(u8, key, "prototype") and !property_desc.isProxyConstructor(self, obj) and function_builtins.boundContext(obj) == null and (obj.asFunction().value.prototype != null or obj.asFunction().value.constructable)) {
            return false;
        }
        // Everything else (class statics, ad-hoc `F.x = 1` properties)
        // lives in the statics bag -- this used to just `return true`
        // unconditionally without ever touching it, so `delete` claimed
        // success while the property silently stayed put (confirmed
        // against real Node: `delete C.staticMethod` must actually
        // remove it). No bag yet means nothing was ever defined, so
        // there's genuinely nothing to delete.
        if (obj.asFunction().value.statics) |bag| return self.deleteObjectProperty(bag, key);
        return true;
    }
    // `globalThis`: reads/writes/hasOwnProperty/getOwnPropertyDescriptor/
    // getOwnPropertyNames/for-in are already redirected to global_env
    // elsewhere (see getProperty/setPropertyOnValue/objHasOwnProperty/
    // globalPropertyDescriptor/evalForIn) -- delete never was, so
    // `delete this.y` (this being globalThis) claimed success without
    // ever touching global_env, same bug class as the `.function` fix
    // just above. var/function declarations and undefined/NaN/Infinity
    // are non-configurable (confirmed against real Node: `"use strict";
    // delete globalThis.topVar` throws TypeError there too, this engine
    // being always-strict); every other global (builtins, ad-hoc
    // `globalThis.x = 1` writes) is configurable and actually removed.
    if (obj.isObject()) {
        if (@import("module_namespace.zig").info(self, obj)) |ns| {
            return try @import("module_namespace.zig").delete(self, ns, key);
        }
        if (self.realmOfGlobalObject(obj)) |gr| {
            if (std.mem.eql(u8, key, "undefined") or std.mem.eql(u8, key, "NaN") or std.mem.eql(u8, key, "Infinity") or gr.global_var_names.contains(key)) {
                return false;
            }
            const go_obj = &obj.asObject().value;
            if (go_obj.getOwnRecord(key)) |rec| {
                if (!rec.descriptor.configurable) return false;
                _ = try self.deleteObjectProperty(obj, key);
            }
            const removed_eval = if (gr == self.current_realm) self.eval_var_names.remove(key) else gr.eval_var_names.remove(key);
            if (removed_eval) {
                if (gr == self.current_realm) gr.eval_var_names = self.eval_var_names;
                if (gr.global_var_env) |gve| {
                    if (gve.removeBinding(key)) |binding| binding.value.deinit();
                }
            }
            if (gr.global_env.removeBinding(key)) |binding| {
                binding.value.deinit();
                return true;
            }
            return true;
        }
    }
    // Same bug class as the `.function` fix above, now reachable for
    // real since `setArrayProperty` started routing named keys into
    // array_props: `delete arr.foo` on a sealed/frozen array must
    // actually consult that bag's configurability, not vacuously
    // succeed. No bag yet means nothing was ever defined there.
    if (obj.isArray()) {
        if (std.mem.eql(u8, key, "length")) {
            if (self.arguments_arrays.contains(@intFromPtr(obj.asArray()))) {
                if (self.array_props.get(@intFromPtr(obj.asArray()))) |bag| {
                    if (!try self.deleteObjectProperty(bag, "length")) return false;
                }
                try self.deleted_arguments_length.put(self.gc_allocator, @intFromPtr(obj.asArray()), {});
                return true;
            }
            return false;
        }
        const bag_opt = self.array_props.get(@intFromPtr(obj.asArray()));
        if (zarray.CanonicalNumericIndexString(key)) |idx| {
            if (bag_opt) |bag| {
                if (bag.asObject().value.getOwnRecord(key)) |rec| {
                    if (!rec.descriptor.configurable) return false;
                    _ = try self.deleteObjectProperty(bag, key);
                } else if (bag.asObject().value.is_frozen or bag.asObject().value.is_sealed) {
                    if (idx < obj.asArray().value.length() and !obj.asArray().value.isHole(idx)) return false;
                }
            }
            if (idx < obj.asArray().value.length() and !obj.asArray().value.isHole(idx)) {
                if (obj.asArray().value.getOpt(idx)) |old| old.deinit();
                obj.asArray().value.delete(idx);
            }
            return true;
        }
        if (bag_opt) |bag| return self.deleteObjectProperty(bag, key);
        return true;
    }
    // A RegExp: `lastIndex` is non-configurable; anything else lives in
    // its own-property bag.
    if (obj.isRegex()) {
        if (std.mem.eql(u8, key, "lastIndex")) return false;
        if (self.regexProps(obj)) |bag| return self.deleteObjectProperty(bag, key);
        return true;
    }
    if (obj.isTypedArray()) {
        const box = obj.asTypedArray();
        return switch (canonicalNumericIndex(self.gc_allocator, key, box.value.length())) {
            .valid_index => box.value.isOutOfBounds(),
            .invalid_index => true,
            .not_numeric => if (self.extraProps(obj)) |bag| try self.deleteObjectProperty(bag, key) else true,
        };
    }
    if (!obj.isObject()) {
        if (self.extraProps(obj)) |bag| return self.deleteObjectProperty(bag, key);
        return true;
    }
    return self.deleteObjectProperty(obj, key);
}

/// The function's statics/property bag, created lazily on first touch
/// (same contract as functionPrototype).
pub fn functionStatics(self: *Interpreter, fn_val: JSValue) anyerror!JSValue {
    if (fn_val.asFunction().value.statics) |s| return s;
    const bag = try self.gcNewObject();
    fn_val.asFunction().value.statics = bag;
    return bag;
}

/// F.prototype, created lazily on first touch: a fresh `{}` whose
/// `constructor` points back at the function (real
/// `F.prototype.constructor === F` behavior). Chains to Object.prototype
/// once it exists (every ordinary object's [[Prototype]]).
pub fn functionPrototype(self: *Interpreter, fn_val: JSValue) anyerror!JSValue {
    const fn_protos = self.fnRealmProtos(fn_val);
    if (fn_val.asFunction().value.prototype) |p| {
        if (@import("builtin_helpers.zig").isObjectLike(p)) return p;
        return fn_protos.object;
    }
    var proto = try self.gcNewObject();
    const iclass = @import("interpreter_class.zig");
    if (fn_val.asFunction().value.call == iclass.closureCall) {
        const cctx: *interpreter_mod.ClosureCtx = @ptrCast(@alignCast(fn_val.asFunction().value.ctx));
        if (cctx.function_node.is_generator and cctx.function_node.is_async and fn_protos.async_generator_proto.isObject()) {
            try proto.asObject().value.setPrototype(&fn_protos.async_generator_proto.asObject().value);
            fn_val.asFunction().value.prototype = proto;
            return proto;
        }
        if (cctx.function_node.is_generator and !cctx.function_node.is_async and fn_protos.generator_proto.isObject()) {
            try proto.asObject().value.setPrototype(&fn_protos.generator_proto.asObject().value);
            fn_val.asFunction().value.prototype = proto;
            return proto;
        }
    }
    if (fn_protos.object.isObject()) try proto.asObject().value.setPrototype(&fn_protos.object.asObject().value);
    try proto.asObject().value.defineProperty("constructor", fn_val.retain(), .{ .writable = true, .enumerable = false, .configurable = true });
    fn_val.asFunction().value.prototype = proto;
    return proto;
}

/// A plain object whose [[Prototype]] is the real `Object.prototype` --
/// what every ordinary object (literal, result object, ...) must have so
/// `Object.getPrototypeOf({}) === Object.prototype` and inherited
/// methods resolve through the chain rather than a side table.
pub fn ordinaryObject(self: *Interpreter) !JSValue {
    const obj = try self.gcNewObject();
    if (self.protos.object.isObject()) try obj.asObject().value.setPrototype(&self.protos.object.asObject().value);
    return obj;
}

/// The specific `XArray.prototype` for a given `TypedKind` -- `u8`
/// and `u8_clamped` deliberately resolve to DIFFERENT prototypes
/// despite sharing storage (real JS: `Uint8Array.prototype !==
/// Uint8ClampedArray.prototype`).
/// `ArrayBuffer.prototype` or `SharedArrayBuffer.prototype`, dispatched
/// on the single `.array_buffer` tag's `is_shared` flag -- same pattern
/// as `typedArrayProto` (one JSValue tag, several JS-visible
/// prototypes), see atomics-sharedarraybuffer.md.
pub fn arrayBufferProto(self: *Interpreter, is_shared: bool) JSValue {
    return if (is_shared) self.protos.shared_array_buffer else self.protos.array_buffer;
}

pub fn typedArrayProto(self: *Interpreter, kind: zvalue.TypedKind) JSValue {
    return switch (kind) {
        .i8 => self.protos.int8_array,
        .u8 => self.protos.uint8_array,
        .u8_clamped => self.protos.uint8_clamped_array,
        .i16 => self.protos.int16_array,
        .u16 => self.protos.uint16_array,
        .i32 => self.protos.int32_array,
        .u32 => self.protos.uint32_array,
        .f32 => self.protos.float32_array,
        .f64 => self.protos.float64_array,
        .i64 => self.protos.bigint64_array,
        .u64 => self.protos.biguint64_array,
    };
}

/// Walk a builtin prototype object's own->chain records for `key`,
/// dispatching an accessor's getter with `this = receiver`. Returns null
/// on a full miss. This is how the primitive types (array/string/date/...)
/// resolve their methods now that those live on real prototype objects.
pub fn getFromProto(self: *Interpreter, receiver: JSValue, proto: JSValue, key: []const u8) anyerror!?JSValue {
    if (!proto.isObject()) {
        if (proto.isNull() or proto.isUndefined()) return null;
        if (proto.isFunction()) {
            if (proto.asFunction().value.statics) |bag| {
                if (try self.getFromProto(receiver, bag, key)) |m| return m;
            }
            const fp = self.proto_refs.get(@intFromPtr(proto.asFunction())) orelse self.defaultFunctionProto(proto);
            return self.getFromProto(receiver, fp, key);
        }
        const v = try self.getPropertyWithReceiver(proto, key, receiver);
        if (v.isUndefined()) return null;
        return v;
    }
    const obj_proto = proto;
    const arena = self.gc_allocator;
    const Box = @TypeOf(obj_proto.asObject().*);
    var last_obj: *const @TypeOf(obj_proto.asObject().value) = &obj_proto.asObject().value;
    var current: ?*const @TypeOf(obj_proto.asObject().value) = &obj_proto.asObject().value;
    while (current) |o| : (current = o.getPrototype()) {
        last_obj = o;
        const cur_box: *const Box = @fieldParentPtr("value", o);
        if (@import("module_namespace.zig").info(self, JSValue.fromObject(@constCast(cur_box)))) |ns| {
            return try @import("module_namespace.zig").get(self, ns, key);
        }
        const rec = o.getOwnRecord(key) orelse continue;
        if (rec.isAccessor()) {
            const gtr = rec.getter orelse return JSValue.UNDEFINED;
            return try self.invokeFunctionAlloc(gtr, arena, receiver, &.{});
        }
        return rec.value.retain();
    }
    const last_box: *const Box = @fieldParentPtr("value", last_obj);
    if (self.proto_refs.get(@intFromPtr(last_box))) |ext_proto| {
        if (!ext_proto.isObject() and !ext_proto.isNull()) {
            return self.getFromProto(receiver, ext_proto, key);
        }
    }
    return null;
}

/// Populate a builtin prototype with its method table as real own data
/// properties carrying the spec attributes for builtin methods
/// (writable, NON-enumerable, configurable), plus a non-enumerable
/// `constructor` back-reference. The functions come from `nativeMethod`,
/// which caches by identity so `[].push === Array.prototype.push` holds.
pub fn installProto(self: *Interpreter, proto: JSValue, comptime type_prefix: []const u8, methods: std.StaticStringMap(native_helpers.MethodSpec), ctor: JSValue) !void {
    const attrs = zvalue.PropertyDescriptor{ .writable = true, .enumerable = false, .configurable = true };
    for (methods.keys()) |k| {
        const spec = methods.get(k).?;
        const f = try self.nativeMethod(type_prefix, k, spec.arity, spec.call);
        try proto.asObject().value.defineProperty(k, f, attrs);
    }
    try proto.asObject().value.defineProperty("constructor", ctor.retain(), attrs);
}

/// Installs `proto[Symbol.iterator]` as an alias for an already-
/// installed method -- real spec: `Array.prototype[Symbol.iterator]
/// === Array.prototype.values` (SAME identity, not just same
/// behavior; ditto `Map.prototype`/entries, `Set.prototype`/values,
/// `%TypedArray%.prototype`/values). Reuses `nativeMethod`'s cache
/// (the same (type_prefix, name) key `installProto` used for the
/// string-named method), so this returns the identical JSValue.
pub fn aliasSymbolIterator(self: *Interpreter, proto: JSValue, comptime type_prefix: []const u8, methods: std.StaticStringMap(native_helpers.MethodSpec), method_name: []const u8) !void {
    const sym = self.symbol_iterator orelse return;
    const key = try self.encodeKey(sym);
    defer self.gc_allocator.free(key);
    const aliased = methods.get(method_name).?;
    const f = try self.nativeMethod(type_prefix, method_name, aliased.arity, aliased.call);
    const attrs = zvalue.PropertyDescriptor{ .writable = true, .enumerable = false, .configurable = true };
    try proto.asObject().value.defineProperty(key, f, attrs);
}

/// Materialize the real builtin prototype objects (Object.prototype,
/// Array.prototype, ...) from the method tables in builtins.zig. Called
/// once at the end of setupGlobals, after every constructor exists.
/// Object.prototype is the chain end ([[Prototype]] = null); every other
/// prototype chains to it.
pub fn materializeProtos(self: *Interpreter) !void {
    const g = self.global_env;

    const object_ctor = g.get("Object").?;
    self.object_ctor = object_ctor.retain();
    try self.registerIntrinsicCtor(object_ctor, .object);
    const object_proto = try self.functionPrototype(object_ctor);
    self.protos.object = object_proto;
    try self.installProto(object_proto, "object", builtins.object_methods, object_ctor);

    inline for (.{
        .{ "array", "Array", builtins.array_methods, interpreter_mod.IntrinsicProto.array },
        .{ "string", "String", builtins.string_methods, interpreter_mod.IntrinsicProto.string },
        .{ "date", "Date", builtins.date_methods, interpreter_mod.IntrinsicProto.date },
        .{ "function", "Function", builtins.function_methods, interpreter_mod.IntrinsicProto.function },
        .{ "regex", "RegExp", builtins.regex_methods, interpreter_mod.IntrinsicProto.regex },
        .{ "map", "Map", builtins.map_methods, interpreter_mod.IntrinsicProto.map },
        .{ "set", "Set", builtins.set_methods, interpreter_mod.IntrinsicProto.set },
        .{ "symbol", "Symbol", builtins.symbol_methods, interpreter_mod.IntrinsicProto.symbol },
        .{ "promise", "Promise", builtins.promise_methods, interpreter_mod.IntrinsicProto.promise },
        .{ "number", "Number", builtins.number_methods, interpreter_mod.IntrinsicProto.number },
        .{ "boolean", "Boolean", builtins.boolean_methods, interpreter_mod.IntrinsicProto.boolean },
        .{ "bigint", "BigInt", builtins.bigint_methods, interpreter_mod.IntrinsicProto.bigint },
        .{ "array_buffer", "ArrayBuffer", builtins.array_buffer_methods, interpreter_mod.IntrinsicProto.array_buffer },
        .{ "shared_array_buffer", "SharedArrayBuffer", builtins.shared_array_buffer_methods, interpreter_mod.IntrinsicProto.shared_array_buffer },
        .{ "data_view", "DataView", builtins.dataview_methods, interpreter_mod.IntrinsicProto.data_view },
    }) |e| {
        const ctor = g.get(e[1]).?;
        try self.registerIntrinsicCtor(ctor, e[3]);
        if (comptime std.mem.eql(u8, e[0], "function")) self.function_ctor = ctor.retain();
        const proto = try self.functionPrototype(ctor);
        try proto.asObject().value.setPrototype(&object_proto.asObject().value);
        if (comptime std.mem.eql(u8, e[0], "function")) {
            _ = try self.deleteObjectProperty(proto, "constructor");
            const fn_meta_attrs = zvalue.PropertyDescriptor{ .writable = false, .enumerable = false, .configurable = true };
            try proto.asObject().value.defineProperty("length", JSValue.fromNumber(0), fn_meta_attrs);
            try proto.asObject().value.defineProperty("name", try self.gcNewString(""), fn_meta_attrs);
        } else if (comptime std.mem.eql(u8, e[0], "array")) {
            try proto.asObject().value.defineProperty("length", JSValue.fromNumber(0), .{ .writable = true, .enumerable = false, .configurable = false });
        } else if (comptime std.mem.eql(u8, e[0], "string")) {
            try proto.asObject().value.defineProperty("length", JSValue.fromNumber(0), .{ .writable = false, .enumerable = false, .configurable = false });
        }
        try self.installProto(proto, e[0], e[2], ctor);
        @field(self.protos, e[0]) = proto;
    }

    // Real spec: Number.prototype/Boolean.prototype/String.prototype
    // each carry their own internal slot ([[NumberData]]=+0,
    // [[BooleanData]]=false, [[StringData]]="") -- confirmed against
    // real Node that `Number.prototype.toString()` (called with no
    // `new Number()` receiver at all) returns "0", not a TypeError.
    // These 3 prototypes are ordinary `.object`s with nothing in
    // primitive_wrapper_data (only `new Number()`/etc via
    // boxPrimitiveIfConstructed register there), so every
    // requirePrimitive-gated method (toString/valueOf/toFixed/...)
    // was rejecting them outright. Registering the ambient primitive
    // here, once, makes them unbox exactly like a real boxed instance.
    try self.primitive_wrapper_data.put(self.gc_allocator, @intFromPtr(self.protos.number.asObject()), JSValue.fromNumber(0));
    try self.primitive_wrapper_data.put(self.gc_allocator, @intFromPtr(self.protos.boolean.asObject()), JSValue.fromBool(false));
    try self.primitive_wrapper_data.put(self.gc_allocator, @intFromPtr(self.protos.string.asObject()), try self.gcNewString(""));

    if (self.symbol_iterator) |sym| {
        const key = try self.encodeKey(sym);
        defer self.gc_allocator.free(key);
        const str_iter_fn = try self.gcNewFunction(.{
            .ctx = self,
            .name = "[Symbol.iterator]",
            .arity = 0,
            .call = @import("string_builtins.zig").stringSymbolIterator,
            .constructable = false,
        });
        const iter_attrs = zvalue.PropertyDescriptor{ .writable = true, .enumerable = false, .configurable = true };
        try self.protos.string.asObject().value.defineProperty(key, str_iter_fn, iter_attrs);
    }

    // Real spec: Map.prototype/Set.prototype/Promise.prototype/Symbol.
    // prototype/BigInt.prototype[Symbol.toStringTag] are real own
    // properties ("Map"/"Set"/"Promise"/"Symbol"/"BigInt") --
    // Object.prototype.toString's fallback for types not in its
    // hardcoded internal-slot list reads through here (see objToString's
    // own `.map`/`.set`/`.promise`/`.symbol`/`.bigint` cases, which --
    // narrowing -- hardcode the same strings directly rather than
    // consulting this property generically, so overriding it here
    // would NOT change what Object.prototype.toString.call reports,
    // only a direct property read of it).
    // Real spec (21.4.4.45): Date.prototype[Symbol.toPrimitive] is a real
    // own method; `toPrimitive` finds it like any user-defined one.
    if (self.symbol_to_primitive) |tp_sym| {
        const tp_key = try self.encodeKey(tp_sym);
        defer self.gc_allocator.free(tp_key);
        const tp_fn = try native_helpers.native(self, "[Symbol.toPrimitive]", 1, date_builtins.dateToPrimitive);
        try self.protos.date.asObject().value.defineProperty(tp_key, tp_fn, .{ .writable = false, .enumerable = false, .configurable = true });
        const sym_tp_fn = try native_helpers.native(self, "[Symbol.toPrimitive]", 1, @import("symbol_builtins.zig").symbolToPrimitive);
        try self.protos.symbol.asObject().value.defineProperty(tp_key, sym_tp_fn, .{ .writable = false, .enumerable = false, .configurable = true });
    }
    if (self.symbol_has_instance) |hi_sym| {
        const hi_key = try self.encodeKey(hi_sym);
        defer self.gc_allocator.free(hi_key);
        const hi_fn = try native_helpers.native(self, "[Symbol.hasInstance]", 1, function_builtins.fnSymbolHasInstance);
        try self.protos.function.asObject().value.defineProperty(hi_key, hi_fn, .{ .writable = false, .enumerable = false, .configurable = false });
    }
    try regex_builtins.installProtoExtras(self);
    if (self.symbol_to_string_tag) |tag_sym| {
        const tag_key = try self.encodeKey(tag_sym);
        defer self.gc_allocator.free(tag_key);
        try @import("temporal_bridge.zig").installTags(self, tag_key);
        const tag_attrs = zvalue.PropertyDescriptor{ .writable = false, .enumerable = false, .configurable = true };
        try self.protos.map.asObject().value.defineProperty(tag_key, try self.gcNewString("Map"), tag_attrs);
        try self.protos.set.asObject().value.defineProperty(tag_key, try self.gcNewString("Set"), tag_attrs);
        try self.protos.promise.asObject().value.defineProperty(tag_key, try self.gcNewString("Promise"), tag_attrs);
        try self.protos.symbol.asObject().value.defineProperty(tag_key, try self.gcNewString("Symbol"), tag_attrs);
        try self.protos.bigint.asObject().value.defineProperty(tag_key, try self.gcNewString("BigInt"), tag_attrs);
        // Math/JSON are plain namespace objects (no dedicated proto
        // slot) -- unlike the 5 above, objToString's `.object` case
        // does a real dynamic Get for these (no internal-slot builtinTag
        // entry exists for a plain object at all), so this one DOES
        // take effect on Object.prototype.toString.call(Math/JSON).
        if (self.global_env.get("Math")) |math_obj| try math_obj.asObject().value.defineProperty(tag_key, try self.gcNewString("Math"), tag_attrs);
        if (self.global_env.get("JSON")) |json_obj| try json_obj.asObject().value.defineProperty(tag_key, try self.gcNewString("JSON"), tag_attrs);
        if (self.global_env.get("Reflect")) |reflect_obj| try reflect_obj.asObject().value.defineProperty(tag_key, try self.gcNewString("Reflect"), tag_attrs);
        // Atomics: plain namespace object, same as Math/JSON above.
        // SharedArrayBuffer.prototype: real own accessor per spec
        // (25.1.5.4-equivalent, 25.2.5.6) -- same shape as Map/Set/etc.
        if (self.global_env.get("Atomics")) |atomics_obj| try atomics_obj.asObject().value.defineProperty(tag_key, try self.gcNewString("Atomics"), tag_attrs);
        // ArrayBuffer.prototype's own toStringTag was a pre-existing
        // gap (objToString's `.array_buffer` case fell to a hardcoded
        // "Object" before this) -- fixed alongside SharedArrayBuffer's
        // since both now go through the same dynamic-Get case.
        try self.protos.array_buffer.asObject().value.defineProperty(tag_key, try self.gcNewString("ArrayBuffer"), tag_attrs);
        try self.protos.shared_array_buffer.asObject().value.defineProperty(tag_key, try self.gcNewString("SharedArrayBuffer"), tag_attrs);
        try self.protos.data_view.asObject().value.defineProperty(tag_key, try self.gcNewString("DataView"), tag_attrs);
    }

    // Real spec: Array.prototype/Map.prototype/Set.prototype's
    // [Symbol.iterator] own property aliases an already-installed
    // string-named method (verified via real Node identity checks) --
    // structural iteration (spread/for-of/Array.from, iterableItems in
    // this file) never consulted this property and still doesn't need
    // to; this only fixes explicit `arr[Symbol.iterator]` access and
    // any user/harness code (e.g. test262's own testTypedArray.js
    // `makeIterable`) that does the same.
    try self.aliasSymbolIterator(self.protos.array, "array", builtins.array_methods, "values");
    try self.aliasSymbolIterator(self.protos.map, "map", builtins.map_methods, "entries");
    try self.aliasSymbolIterator(self.protos.set, "set", builtins.set_methods, "values");
    {
        const set_values_spec = builtins.set_methods.get("values").?;
        const set_values_fn = try self.nativeMethod("set", "values", set_values_spec.arity, set_values_spec.call);
        try self.protos.set.asObject().value.defineProperty("keys", set_values_fn, .{ .writable = true, .enumerable = false, .configurable = true });
    }

    if (self.global_env.get("Symbol")) |sym_ctor| {
        const uns_sym = try self.getProperty(sym_ctor, "unscopables");
        defer uns_sym.deinit();
        if (uns_sym.isSymbol()) {
            const uns_key = try self.encodeKey(uns_sym);
            defer self.gc_allocator.free(uns_key);
            const uns_obj = try self.gcNewObject();
            const uns_prop_attrs = zvalue.PropertyDescriptor{ .writable = true, .enumerable = true, .configurable = true };
            inline for (.{ "at", "copyWithin", "entries", "fill", "find", "findIndex", "findLast", "findLastIndex", "flat", "flatMap", "includes", "keys", "toReversed", "toSorted", "toSpliced", "values" }) |mname| {
                try uns_obj.asObject().value.defineProperty(mname, JSValue.fromBool(true), uns_prop_attrs);
            }
            try self.protos.array.asObject().value.defineProperty(uns_key, uns_obj, .{ .writable = false, .enumerable = false, .configurable = true });
        }
    }

    // Types without a method table today: real (near-empty) prototypes so
    // getPrototypeOf / reflection still work and instances chain correctly.
    const proto_attrs = zvalue.PropertyDescriptor{ .writable = true, .enumerable = false, .configurable = true };
    inline for (.{.{ "error", "Error" }}) |e| {
        const ctor = g.get(e[1]).?;
        const proto = try self.functionPrototype(ctor);
        try proto.asObject().value.setPrototype(&object_proto.asObject().value);
        try proto.asObject().value.defineProperty("constructor", ctor.retain(), proto_attrs);
        try self.installProto(proto, e[0], builtins.error_methods, ctor);
        @field(self.protos, e[0]) = proto;
    }

    // %TypedArray%.prototype: abstract, not itself exposed as a
    // global (no constructor of its own) -- every concrete
    // `XArray.prototype` below chains to THIS instead of directly to
    // Object.prototype (real spec: `Int8Array.prototype.__proto__
    // === %TypedArray%.prototype`). Carries no methods this phase
    // (phase 3's job); exists purely for `instanceof`/
    // `getPrototypeOf` chain-identity correctness.
    const typed_array_base = try self.ordinaryObject();
    self.protos.typed_array_base = typed_array_base;
    // Phase 3: the real method surface (map/filter/forEach/slice/set/
    // subarray/...) lives ONCE here, not per concrete prototype --
    // every `XArray.prototype` below chains to this object, so
    // `getFromProto`'s existing chain walk gives every kind these
    // methods for free (matches real spec structure exactly).
    for (builtins.typed_array_methods.keys()) |k| {
        const spec = builtins.typed_array_methods.get(k).?;
        const f = try self.nativeMethod("typed_array", k, spec.arity, spec.call);
        try typed_array_base.asObject().value.defineProperty(k, f, proto_attrs);
    }
    // Real spec: %TypedArray%.prototype[Symbol.iterator] === %TypedArray%.prototype.values.
    try self.aliasSymbolIterator(typed_array_base, "typed_array", builtins.typed_array_methods, "values");
    const bpe_attrs = zvalue.PropertyDescriptor{ .writable = false, .enumerable = false, .configurable = false };
    inline for (.{
        .{ "int8_array", "Int8Array", 1, interpreter_mod.IntrinsicProto.int8_array },
        .{ "uint8_array", "Uint8Array", 1, interpreter_mod.IntrinsicProto.uint8_array },
        .{ "uint8_clamped_array", "Uint8ClampedArray", 1, interpreter_mod.IntrinsicProto.uint8_clamped_array },
        .{ "int16_array", "Int16Array", 2, interpreter_mod.IntrinsicProto.int16_array },
        .{ "uint16_array", "Uint16Array", 2, interpreter_mod.IntrinsicProto.uint16_array },
        .{ "int32_array", "Int32Array", 4, interpreter_mod.IntrinsicProto.int32_array },
        .{ "uint32_array", "Uint32Array", 4, interpreter_mod.IntrinsicProto.uint32_array },
        .{ "float32_array", "Float32Array", 4, interpreter_mod.IntrinsicProto.float32_array },
        .{ "float64_array", "Float64Array", 8, interpreter_mod.IntrinsicProto.float64_array },
        .{ "bigint64_array", "BigInt64Array", 8, interpreter_mod.IntrinsicProto.bigint64_array },
        .{ "biguint64_array", "BigUint64Array", 8, interpreter_mod.IntrinsicProto.biguint64_array },
    }) |e| {
        const ctor = g.get(e[1]).?;
        try self.registerIntrinsicCtor(ctor, e[3]);
        const proto = try self.functionPrototype(ctor);
        // functionPrototype() defaulted this to Object.prototype --
        // re-parent to the shared base instead.
        try proto.asObject().value.setPrototype(&typed_array_base.asObject().value);
        try proto.asObject().value.defineProperty("constructor", ctor.retain(), proto_attrs);
        try proto.asObject().value.defineProperty("BYTES_PER_ELEMENT", JSValue.fromNumber(@floatFromInt(e[2])), bpe_attrs);
        // Real spec (23.2.6.1): BYTES_PER_ELEMENT lives on the
        // CONSTRUCTOR too, not just its prototype (`Int8Array
        // .BYTES_PER_ELEMENT`, not just `Int8Array.prototype
        // .BYTES_PER_ELEMENT`) -- found missing while chasing a
        // test262 regression from ~/.plans/pendientes/
        // toprimitive-coercion.md's Phase 4: `bpe undefined` used to
        // accidentally still throw (any-NaN-length was a RangeError,
        // spec-incorrectly) once toByteIndexArg started doing real
        // ToIntegerOrInfinity (NaN -> 0, matching real JS).
        const ctor_statics = try self.functionStatics(ctor);
        try ctor_statics.asObject().value.defineProperty("BYTES_PER_ELEMENT", JSValue.fromNumber(@floatFromInt(e[2])), bpe_attrs);
        @field(self.protos, e[0]) = proto;
    }
    // The builtin accessor properties (Map/Set size, buffer/view
    // lengths, Symbol description, species, __proto__).
    try accessor_builtins.install(self);
    try function_builtins.installThrowTypeError(self);
    // Globals that need the prototypes above: AggregateError (chained to
    // Error.prototype) and WeakMap/WeakSet/WeakRef/FinalizationRegistry.
    try error_builtins.installAggregate(self);
    try weak_builtins.install(self);
    try iterator_builtins.install(self);
    try disposable_builtins.install(self);
    try @import("shadowrealm_builtins.zig").install(self);
}
