//! ECMA-262 10.4.6 Module Namespace Exotic Objects and 13.3.12.1 `import.meta`.
//!
//! Each Module Namespace Exotic Object is an ordinary `.object` with `proto = null`,
//! `is_extensible = false`, and an `ObjectSlots.module_namespace` pointing to its
//! owning `*ModuleRecord`. All property traps dispatch directly into live bindings
//! on the exporting module's `ModuleEnvironment` (preserving TDZ, immutability,
//! UTF-16 key ordering, and non-configurable `Symbol.toStringTag = "Module"`).

const std = @import("std");
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;

const interpreter_mod = @import("interpreter.zig");
const Interpreter = interpreter_mod.Interpreter;
const ModuleRecord = interpreter_mod.ModuleRecord;
const property_desc = @import("property_desc.zig");

pub inline fn record(self: *const Interpreter, v: JSValue) ?*ModuleRecord {
    if (v.tag() != .object) return null;
    const slots = self.object_slots.get(@intFromPtr(v.asObject())) orelse return null;
    return switch (slots) {
        .module_namespace => |rec| rec,
        else => null,
    };
}

pub fn getOrCreate(self: *Interpreter, rec: *ModuleRecord) anyerror!JSValue {
    if (rec.namespace) |ns| return ns.retain();
    const ns = try self.gcNewObject();
    errdefer ns.deinit();
    ns.asObject().value.is_extensible = false;
    try self.object_slots.put(self.gc_allocator, @intFromPtr(ns.asObject()), .{ .module_namespace = rec });
    rec.namespace = ns;
    return ns.retain();
}

pub fn getImportMeta(self: *Interpreter, rec: *ModuleRecord) anyerror!JSValue {
    if (rec.import_meta) |im| return im.retain();
    const im = try self.gcNewObject();
    errdefer im.deinit();
    rec.import_meta = im;
    return im.retain();
}

fn isSymbolKey(name: []const u8) bool {
    return name.len >= 2 and name[0] == 0 and name[1] == 'S';
}

fn isToStringTagKey(self: *const Interpreter, key: []const u8) bool {
    if (!isSymbolKey(key)) return false;
    const sym = self.symbol_keys.get(key) orelse return false;
    const tag = self.symbol_to_string_tag orelse return false;
    return zvalue.equality.strictEquals(sym, tag);
}

const Utf16Iter = struct {
    bytes: []const u8,
    pos: usize = 0,
    pending_low: ?u16 = null,

    fn next(self: *Utf16Iter) ?u16 {
        if (self.pending_low) |low| {
            self.pending_low = null;
            return low;
        }
        if (self.pos >= self.bytes.len) return null;
        const b0 = self.bytes[self.pos];
        if (b0 < 0x80) {
            self.pos += 1;
            return b0;
        }
        var cp: u21 = 0;
        var len: usize = 1;
        if ((b0 & 0xE0) == 0xC0 and self.pos + 1 < self.bytes.len) {
            cp = (@as(u21, b0 & 0x1F) << 6) | @as(u21, self.bytes[self.pos + 1] & 0x3F);
            len = 2;
        } else if ((b0 & 0xF0) == 0xE0 and self.pos + 2 < self.bytes.len) {
            cp = (@as(u21, b0 & 0x0F) << 12) | (@as(u21, self.bytes[self.pos + 1] & 0x3F) << 6) | @as(u21, self.bytes[self.pos + 2] & 0x3F);
            len = 3;
        } else if ((b0 & 0xF8) == 0xF0 and self.pos + 3 < self.bytes.len) {
            cp = (@as(u21, b0 & 0x07) << 18) | (@as(u21, self.bytes[self.pos + 1] & 0x3F) << 12) | (@as(u21, self.bytes[self.pos + 2] & 0x3F) << 6) | @as(u21, self.bytes[self.pos + 3] & 0x3F);
            len = 4;
        } else {
            self.pos += 1;
            return b0;
        }
        self.pos += len;
        if (cp <= 0xFFFF) return @intCast(cp);
        const adj = cp - 0x10000;
        self.pending_low = @intCast(0xDC00 + (adj & 0x3FF));
        return @intCast(0xD800 + (adj >> 10));
    }
};

/// Lexicographical UTF-16 code-unit order (ECMA-262 10.4.6.11).
pub fn compareUtf16(_: void, a: []const u8, b: []const u8) bool {
    var ia = Utf16Iter{ .bytes = a };
    var ib = Utf16Iter{ .bytes = b };
    while (true) {
        const ua = ia.next();
        const ub = ib.next();
        if (ua == null and ub == null) return false;
        if (ua == null) return true;
        if (ub == null) return false;
        if (ua.? != ub.?) return ua.? < ub.?;
    }
}

/// Resolves an exported name's live value, returning `null` if not exported (or
/// ambiguous), or throwing `ReferenceError` if the binding is still in its TDZ.
pub fn getExportValue(self: *Interpreter, rec: *ModuleRecord, key: []const u8) anyerror!?JSValue {
    const target = rec.exports_map.get(key) orelse return null;
    return switch (target) {
        .ambiguous => null,
        .namespace => |ns_mod| try getOrCreate(self, ns_mod),
        .binding => |b| blk: {
            const target_env = b.module.env orelse return self.throwError(.reference_error, "Cannot access '{s}' before initialization", .{key});
            break :blk switch (target_env.lookupLocal(b.local_name)) {
                .value => |v| v.retain(),
                .tdz, .not_found => self.throwError(.reference_error, "Cannot access '{s}' before initialization", .{key}),
            };
        },
    };
}

/// ECMA-262 10.4.6.8 [[Get]]
pub fn get(self: *Interpreter, rec: *ModuleRecord, key: []const u8) anyerror!JSValue {
    if (isSymbolKey(key)) {
        if (isToStringTagKey(self, key)) return try self.gcNewString("Module");
        return JSValue.UNDEFINED;
    }
    return (try getExportValue(self, rec, key)) orelse JSValue.UNDEFINED;
}

/// ECMA-262 10.4.6.7 [[HasProperty]] (does NOT trigger TDZ)
pub fn has(self: *const Interpreter, rec: *const ModuleRecord, key: []const u8) bool {
    if (isSymbolKey(key)) return isToStringTagKey(self, key);
    const target = rec.exports_map.get(key) orelse return false;
    return target != .ambiguous;
}

/// ECMA-262 10.4.6.10 [[Delete]] (does NOT trigger TDZ)
pub fn delete(self: *const Interpreter, rec: *const ModuleRecord, key: []const u8) bool {
    if (isSymbolKey(key)) return !isToStringTagKey(self, key);
    if (rec.exports_map.get(key)) |target| {
        if (target != .ambiguous) return false;
    }
    return true;
}

fn makeDataDesc(self: *Interpreter, val: JSValue, writable: bool, enumerable: bool, configurable: bool) anyerror!JSValue {
    errdefer val.deinit();
    var obj = try self.ordinaryObject();
    errdefer obj.deinit();
    try obj.asObject().value.set("value", val);
    try obj.asObject().value.set("writable", JSValue.fromBool(writable));
    try obj.asObject().value.set("enumerable", JSValue.fromBool(enumerable));
    try obj.asObject().value.set("configurable", JSValue.fromBool(configurable));
    return obj;
}

/// ECMA-262 10.4.6.4 [[GetOwnProperty]]
pub fn getOwnPropertyDescriptor(self: *Interpreter, rec: *ModuleRecord, key: []const u8) anyerror!JSValue {
    if (isSymbolKey(key)) {
        if (isToStringTagKey(self, key)) {
            return makeDataDesc(self, try self.gcNewString("Module"), false, false, false);
        }
        return JSValue.UNDEFINED;
    }
    const val = (try getExportValue(self, rec, key)) orelse return JSValue.UNDEFINED;
    return makeDataDesc(self, val, true, true, false);
}

/// ECMA-262 10.4.6.6 [[DefineOwnProperty]]
pub fn defineOwnProperty(self: *Interpreter, rec: *ModuleRecord, key: []const u8, desc: *const property_desc.ParsedDesc) anyerror!bool {
    if (isSymbolKey(key)) {
        if (!isToStringTagKey(self, key)) return false;
        if (desc.isAccessor()) return false;
        if (desc.has_configurable and desc.configurable) return false;
        if (desc.has_enumerable and desc.enumerable) return false;
        if (desc.has_writable and desc.writable) return false;
        if (desc.has_value) {
            if (!desc.value.isString() or !std.mem.eql(u8, desc.value.asString().value.data, "Module")) {
                return false;
            }
        }
        return true;
    }
    const current_val = (try getExportValue(self, rec, key)) orelse return false;
    defer current_val.deinit();
    if (desc.isAccessor()) return false;
    if (desc.has_configurable and desc.configurable) return false;
    if (desc.has_enumerable and !desc.enumerable) return false;
    if (desc.has_writable and !desc.writable) return false;
    if (desc.has_value and !property_desc.sameValue(desc.value, current_val)) return false;
    return true;
}

/// ECMA-262 10.4.6.11 string keys (sorted UTF-16; does NOT trigger TDZ)
pub fn getOwnPropertyNames(self: *Interpreter, rec: *const ModuleRecord) anyerror!JSValue {
    var arr = try self.gcNewArray();
    errdefer arr.deinit();
    for (rec.ordered_export_names) |name| {
        _ = try arr.asArray().value.push(try self.gcNewString(name));
    }
    return arr;
}

/// ECMA-262 10.4.6.11 symbol keys (`[Symbol.toStringTag]`)
pub fn getOwnPropertySymbols(self: *Interpreter) anyerror!JSValue {
    var arr = try self.gcNewArray();
    errdefer arr.deinit();
    if (self.symbol_to_string_tag) |sym| {
        _ = try arr.asArray().value.push(sym.retain());
    }
    return arr;
}
