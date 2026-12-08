//! Per-Realm state for multi-realm execution (`$262.createRealm()`).
//!
//! Architecture: *Active Realm Swap*.
//! `Interpreter` mirrors the currently active realm's fields directly so
//! single-realm programs execute with zero extra indirection and zero
//! extra allocations. When crossing into another realm (`invokeFunction`,
//! `constructValueWithNewTarget`, `createRealm`), `switchRealm`/`restoreRealm`
//! saves the outgoing realm's fields and loads the target realm's fields.

const std = @import("std");
const Allocator = std.mem.Allocator;
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;

const interpreter_mod = @import("interpreter.zig");
const Environment = interpreter_mod.Environment;
const Protos = interpreter_mod.Protos;

/// Intrinsic default prototype kind for `GetPrototypeFromConstructor`
/// (ECMA-262 10.1.14). Stored per constructor box in
/// `Interpreter.ctor_intrinsics` so cross-realm `Reflect.construct` resolves
/// `nt_realm.protoFor(kind)` in O(1) even if global bindings were mutated.
pub const IntrinsicProto = enum {
    object,
    function,
    array,
    string,
    number,
    boolean,
    date,
    regex,
    @"error",
    eval_error,
    range_error,
    reference_error,
    syntax_error,
    type_error,
    uri_error,
    aggregate_error,
    suppressed_error,
    disposable_stack,
    async_disposable_stack,
    generator_function,
    async_generator_function,
    async_function,
    map,
    set,
    symbol,
    promise,
    bigint,
    array_buffer,
    shared_array_buffer,
    data_view,
    int8_array,
    uint8_array,
    uint8_clamped_array,
    int16_array,
    uint16_array,
    int32_array,
    uint32_array,
    float32_array,
    float64_array,
    bigint64_array,
    biguint64_array,
    weak_map,
    weak_set,
    weak_ref,
    finalization_registry,
    iterator,
    temporal_plain_date,
    temporal_plain_time,
    temporal_plain_date_time,
    temporal_plain_year_month,
    temporal_plain_month_day,
    temporal_instant,
    temporal_duration,
    temporal_zoned_date_time,
    shadow_realm,
};

pub const Realm = struct {
    global_env: *Environment,
    script_env: ?*Environment = null,
    global_var_env: ?*Environment = null,
    global_var_names: std.StringHashMapUnmanaged(void) = .empty,
    eval_var_names: std.StringHashMapUnmanaged(void) = .empty,
    global_builtin_names: std.StringHashMapUnmanaged(void) = .empty,
    global_object: ?JSValue = null,
    eval_fn: ?JSValue = null,
    protos: Protos = .{},
    method_cache: std.StringHashMapUnmanaged(JSValue) = .empty,
    regexp_ctor: ?JSValue = null,
    regexp_string_iterator_proto: ?JSValue = null,
    iterator_prototype: ?JSValue = null,
    iterator_ctor: ?JSValue = null,
    iterator_helper_proto: ?JSValue = null,
    wrap_for_valid_iterator_proto: ?JSValue = null,
    throw_type_error: ?JSValue = null,
    object_ctor: ?JSValue = null,
    error_ctor: ?JSValue = null,
    function_ctor: ?JSValue = null,
    abstract_module_source_ctor: ?JSValue = null,
    abstract_module_source_proto: ?JSValue = null,

    pub fn protoFor(self: *const Realm, kind: IntrinsicProto) JSValue {
        return switch (kind) {
            .object => self.protos.object,
            .function => self.protos.function,
            .array => self.protos.array,
            .string => self.protos.string,
            .number => self.protos.number,
            .boolean => self.protos.boolean,
            .date => self.protos.date,
            .regex => self.protos.regex,
            .@"error" => self.protos.@"error",
            .eval_error => self.protos.eval_error,
            .range_error => self.protos.range_error,
            .reference_error => self.protos.reference_error,
            .syntax_error => self.protos.syntax_error,
            .type_error => self.protos.type_error,
            .uri_error => self.protos.uri_error,
            .aggregate_error => self.protos.aggregate_error,
            .suppressed_error => self.protos.suppressed_error,
            .disposable_stack => self.protos.disposable_stack,
            .async_disposable_stack => self.protos.async_disposable_stack,
            .generator_function => self.protos.generator_function_proto,
            .async_generator_function => self.protos.async_generator_function_proto,
            .async_function => self.protos.async_function_proto,
            .map => self.protos.map,
            .set => self.protos.set,
            .symbol => self.protos.symbol,
            .promise => self.protos.promise,
            .bigint => self.protos.bigint,
            .array_buffer => self.protos.array_buffer,
            .shared_array_buffer => self.protos.shared_array_buffer,
            .data_view => self.protos.data_view,
            .int8_array => self.protos.int8_array,
            .uint8_array => self.protos.uint8_array,
            .uint8_clamped_array => self.protos.uint8_clamped_array,
            .int16_array => self.protos.int16_array,
            .uint16_array => self.protos.uint16_array,
            .int32_array => self.protos.int32_array,
            .uint32_array => self.protos.uint32_array,
            .float32_array => self.protos.float32_array,
            .float64_array => self.protos.float64_array,
            .bigint64_array => self.protos.bigint64_array,
            .biguint64_array => self.protos.biguint64_array,
            .weak_map => self.protos.weak_map,
            .weak_set => self.protos.weak_set,
            .weak_ref => self.protos.weak_ref,
            .finalization_registry => self.protos.finalization_registry,
            .iterator => self.iterator_prototype orelse self.protos.object,
            .temporal_plain_date => self.protos.temporal_plain_date,
            .temporal_plain_time => self.protos.temporal_plain_time,
            .temporal_plain_date_time => self.protos.temporal_plain_date_time,
            .temporal_plain_year_month => self.protos.temporal_plain_year_month,
            .temporal_plain_month_day => self.protos.temporal_plain_month_day,
            .temporal_instant => self.protos.temporal_instant,
            .temporal_duration => self.protos.temporal_duration,
            .temporal_zoned_date_time => self.protos.temporal_zoned_date_time,
            .shadow_realm => self.protos.shadow_realm,
        };
    }

    pub fn mark(self: *const Realm, marker: anytype) void {
        marker.environment(self.global_env);
        if (self.script_env) |se| marker.environment(se);
        if (self.global_var_env) |gve| marker.environment(gve);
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
        inline for (@typeInfo(Protos).@"struct".field_names) |name| {
            marker.value(@field(self.protos, name));
        }
    }

    pub fn sweep(self: *const Realm, sweeper: anytype) void {
        var mcit = self.method_cache.valueIterator();
        while (mcit.next()) |v| sweeper.value(v.*);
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
        inline for (@typeInfo(Protos).@"struct".field_names) |name| {
            sweeper.value(@field(self.protos, name));
        }
    }

    pub fn deinitStorage(self: *Realm, allocator: Allocator) void {
        var mcit = self.method_cache.keyIterator();
        while (mcit.next()) |k| allocator.free(k.*);
        self.method_cache.deinit(allocator);
        self.global_var_names.deinit(allocator);
        self.eval_var_names.deinit(allocator);
        self.global_builtin_names.deinit(allocator);
    }
};
