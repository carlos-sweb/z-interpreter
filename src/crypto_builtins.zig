//! Native `Crypto` global namespace (compiled in only when `-Dcrypto=true`).
//!
//! When `-Dcrypto=false` (the default), `install()` is a compile-time no-op and
//! `z-crypto`/`z-uuid` are neither fetched nor linked, keeping `z-interpreter`
//! 100% pure ECMA-262 for Test262 and minimal builds.
//!
//! When `-Dcrypto=true`, installs `Crypto` as a first-class non-enumerable
//! global namespace with `Symbol.toStringTag = "Crypto"` and up to 9 sub-namespaces
//! (each individually toggleable via `-Dcrypto-*`):
//! - `Crypto.uuid`: `v4()`, `v7()`
//! - `Crypto.random`: `bytes(length)`, `int(min, max)`, `string(length[, alphabet])`
//! - `Crypto.hash`: `sha256(data)`, `sha512(data)`, `blake3(data)`
//! - `Crypto.hmac`: `sha256(key, data)`, `sha512(key, data)`
//! - `Crypto.aead`: `encrypt(key, plaintext[, aad])`, `decrypt(key, blob[, aad])`
//! - `Crypto.password`: `hash(password)`, `verify(hash, password)`
//! - `Crypto.base32`: `encode(data)`, `decode(encoded)`
//! - `Crypto.totp`: `hotp(secret, counter, digits)`, `totp(secret, unixTime, step, digits)`,
//!                  `totpNow(secret, step, digits)`, `verifyTotp(secret, code, unixTime, step, digits, window)`
//! - `Crypto.jws`: `sign(headerJson, payloadJson, key)`, `verify(token, key)`

const std = @import("std");
const Allocator = std.mem.Allocator;
const build_options = @import("build_options");
const zvalue = @import("zvalue");
const zuuid = if (build_options.enable_crypto_uuid) @import("zuuid") else void;
const need_zcrypto = build_options.enable_crypto_random or build_options.enable_crypto_hash or
    build_options.enable_crypto_hmac or build_options.enable_crypto_aead or
    build_options.enable_crypto_password or build_options.enable_crypto_base32 or
    build_options.enable_crypto_totp or build_options.enable_crypto_jws;
const zcrypto = if (need_zcrypto) @import("zcrypto") else void;
const JSValue = zvalue.JSValue;

const interpreter_mod = @import("interpreter.zig");
const Interpreter = interpreter_mod.Interpreter;
const native_helpers = @import("native_helpers.zig");
const regex_builtins = @import("regex_builtins.zig");

const NativeFn = native_helpers.NativeFn;
const interp = native_helpers.interp;
const arg = native_helpers.arg;
const native = native_helpers.native;

const method_attrs = zvalue.PropertyDescriptor{ .writable = true, .enumerable = false, .configurable = true };
const ns_attrs = zvalue.PropertyDescriptor{ .writable = true, .enumerable = false, .configurable = true };
const tag_attrs = zvalue.PropertyDescriptor{ .writable = false, .enumerable = false, .configurable = true };

fn addMethod(self: *Interpreter, obj: JSValue, name: []const u8, call_fn: NativeFn, arity: usize) !void {
    const fn_val = try native(self, name, arity, call_fn);
    try obj.asObject().value.defineProperty(name, fn_val, method_attrs);
}

fn addSubNs(obj: JSValue, name: []const u8, sub: JSValue) !void {
    try obj.asObject().value.defineProperty(name, sub, ns_attrs);
}

/// Installs the native `Crypto` global when `-Dcrypto=true`; no-op when false.
pub fn install(self: *Interpreter) !void {
    if (comptime !build_options.enable_crypto) return;

    const crypto_obj = try self.gcNewObject();
    errdefer crypto_obj.deinit();

    if (comptime build_options.enable_crypto_uuid) {
        const uuid_obj = try self.gcNewObject();
        errdefer uuid_obj.deinit();
        try addMethod(self, uuid_obj, "v4", uuidV4, 0);
        try addMethod(self, uuid_obj, "v7", uuidV7, 0);
        try addSubNs(crypto_obj, "uuid", uuid_obj);
    }

    if (comptime build_options.enable_crypto_random) {
        const random_obj = try self.gcNewObject();
        errdefer random_obj.deinit();
        try addMethod(self, random_obj, "bytes", randomBytes, 1);
        try addMethod(self, random_obj, "int", randomIntFn, 2);
        try addMethod(self, random_obj, "string", randomStringFn, 2);
        try addSubNs(crypto_obj, "random", random_obj);
    }

    if (comptime build_options.enable_crypto_hash) {
        const hash_obj = try self.gcNewObject();
        errdefer hash_obj.deinit();
        try addMethod(self, hash_obj, "sha256", makeHashFn(.sha256), 1);
        try addMethod(self, hash_obj, "sha512", makeHashFn(.sha512), 1);
        try addMethod(self, hash_obj, "blake3", makeHashFn(.blake3), 1);
        try addSubNs(crypto_obj, "hash", hash_obj);
    }

    if (comptime build_options.enable_crypto_hmac) {
        const hmac_obj = try self.gcNewObject();
        errdefer hmac_obj.deinit();
        try addMethod(self, hmac_obj, "sha256", hmacSha256Fn, 2);
        try addMethod(self, hmac_obj, "sha512", hmacSha512Fn, 2);
        try addSubNs(crypto_obj, "hmac", hmac_obj);
    }

    if (comptime build_options.enable_crypto_aead) {
        const aead_obj = try self.gcNewObject();
        errdefer aead_obj.deinit();
        try addMethod(self, aead_obj, "encrypt", aeadEncrypt, 3);
        try addMethod(self, aead_obj, "decrypt", aeadDecrypt, 3);
        try addSubNs(crypto_obj, "aead", aead_obj);
    }

    if (comptime build_options.enable_crypto_password) {
        const password_obj = try self.gcNewObject();
        errdefer password_obj.deinit();
        try addMethod(self, password_obj, "hash", passwordHash, 1);
        try addMethod(self, password_obj, "verify", passwordVerify, 2);
        try addSubNs(crypto_obj, "password", password_obj);
    }

    if (comptime build_options.enable_crypto_base32) {
        const base32_obj = try self.gcNewObject();
        errdefer base32_obj.deinit();
        try addMethod(self, base32_obj, "encode", base32Encode, 1);
        try addMethod(self, base32_obj, "decode", base32Decode, 1);
        try addSubNs(crypto_obj, "base32", base32_obj);
    }

    if (comptime build_options.enable_crypto_totp) {
        const totp_obj = try self.gcNewObject();
        errdefer totp_obj.deinit();
        try addMethod(self, totp_obj, "hotp", totpHotp, 3);
        try addMethod(self, totp_obj, "totp", totpTotp, 4);
        try addMethod(self, totp_obj, "totpNow", totpTotpNow, 3);
        try addMethod(self, totp_obj, "verifyTotp", totpVerify, 6);
        try addSubNs(crypto_obj, "totp", totp_obj);
    }

    if (comptime build_options.enable_crypto_jws) {
        const jws_obj = try self.gcNewObject();
        errdefer jws_obj.deinit();
        try addMethod(self, jws_obj, "sign", jwsSign, 3);
        try addMethod(self, jws_obj, "verify", jwsVerify, 2);
        try addSubNs(crypto_obj, "jws", jws_obj);
    }

    const tag_key = try regex_builtins.wellKnownKey(self, "toStringTag");
    defer self.gc_allocator.free(tag_key);
    try crypto_obj.asObject().value.defineProperty(tag_key, try self.gcNewString("Crypto"), tag_attrs);

    try self.defineGlobal("Crypto", crypto_obj);
}

var default_io_threaded: std.Io.Threaded = .init_single_threaded;

fn cryptoIo(self: *Interpreter) std.Io {
    return self.host_io orelse default_io_threaded.io();
}

/// Accepts a JS string (UTF-8 bytes) or any live TypedArray view (raw bytes),
/// guarding against detached ArrayBuffers and out-of-bounds RAB views.
fn coerceBytes(self: *Interpreter, v: JSValue, what: []const u8) anyerror![]const u8 {
    return switch (v.unpack()) {
        .string => |box| box.value.slice(),
        .typed_array => |box| blk: {
            const ta = &box.value;
            const buf = &ta.owner.asArrayBuffer().value;
            if (buf.isDetached()) {
                return self.throwError(.type_error, "{s}: TypedArray buffer is detached", .{what});
            }
            if (ta.isOutOfBounds()) {
                return self.throwError(.type_error, "{s}: TypedArray view is out of bounds", .{what});
            }
            const byte_len = ta.byteLength();
            break :blk buf.bytes[ta.byte_offset..][0..byte_len];
        },
        else => self.throwError(.type_error, "{s} must be a string or TypedArray", .{what}),
    };
}

fn requireInteger(self: *Interpreter, v: JSValue, what: []const u8) anyerror!i64 {
    if (!v.isNumber()) return self.throwError(.type_error, "{s} must be a number", .{what});
    const n = v.asNumber();
    if (!std.math.isFinite(n) or n != @trunc(n)) {
        return self.throwError(.type_error, "{s} must be an integer", .{what});
    }
    return @intFromFloat(n);
}

fn requireUnsignedInt(self: *Interpreter, v: JSValue, what: []const u8, comptime T: type) anyerror!T {
    const n = try requireInteger(self, v, what);
    if (n < 0) return self.throwError(.range_error, "{s} must be >= 0", .{what});
    return @intCast(n);
}

fn requireDigits(self: *Interpreter, v: JSValue) anyerror!u8 {
    const n = try requireInteger(self, v, "digits");
    if (n < 1 or n > 9) return self.throwError(.range_error, "digits must be between 1 and 9", .{});
    return @intCast(n);
}

/// Copies `bytes` into a fresh `ArrayBuffer` and wraps it as a `Uint8Array`.
fn bytesToUint8Array(self: *Interpreter, bytes: []const u8) !JSValue {
    const buf_val = try self.gcNewArrayBuffer(bytes.len);
    errdefer buf_val.deinit();
    @memcpy(buf_val.asArrayBuffer().value.bytes, bytes);
    return self.gcNewTypedArray(buf_val, 0, bytes.len, .u8);
}

fn uuidV4(ctx: *anyopaque, _: Allocator, _: JSValue, _: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    const source: std.Random.IoSource = .{ .io = cryptoIo(self) };
    const id = zuuid.Uuid.v4(source.interface());
    var buf: [36]u8 = undefined;
    return self.gcNewString(id.toString(&buf));
}

fn uuidV7(ctx: *anyopaque, _: Allocator, _: JSValue, _: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    const io = cryptoIo(self);
    const source: std.Random.IoSource = .{ .io = io };
    const id = zuuid.Uuid.v7(source.interface(), io) catch |err| {
        return self.throwError(.generic, "UUID v7 generation failed: {t}", .{err});
    };
    var buf: [36]u8 = undefined;
    return self.gcNewString(id.toString(&buf));
}

fn randomBytes(ctx: *anyopaque, _: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    const n_i64 = try requireInteger(self, arg(args, 0), "length");
    if (n_i64 < 0) return self.throwError(.range_error, "length must be >= 0", .{});
    const n: usize = @intCast(n_i64);

    const buf_val = try self.gcNewArrayBuffer(n);
    errdefer buf_val.deinit();
    const source: std.Random.IoSource = .{ .io = cryptoIo(self) };
    source.interface().bytes(buf_val.asArrayBuffer().value.bytes);
    return self.gcNewTypedArray(buf_val, 0, n, .u8);
}

fn randomIntFn(ctx: *anyopaque, _: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    const min = try requireInteger(self, arg(args, 0), "min");
    const max = try requireInteger(self, arg(args, 1), "max");
    if (min > max) return self.throwError(.range_error, "min must be <= max", .{});

    const source: std.Random.IoSource = .{ .io = cryptoIo(self) };
    const n = source.interface().intRangeAtMost(i64, min, max);
    return JSValue.fromNumber(@floatFromInt(n));
}

fn randomStringFn(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    const len_i64 = try requireInteger(self, arg(args, 0), "length");
    if (len_i64 < 0) return self.throwError(.range_error, "length must be >= 0", .{});
    const len: usize = @intCast(len_i64);

    const alphabet_arg = arg(args, 1);
    const alphabet: ?[]const u8 = if (alphabet_arg.isUndefined())
        null
    else
        try coerceBytes(self, alphabet_arg, "alphabet");

    const s = try zcrypto.random.randomString(allocator, cryptoIo(self), len, alphabet);
    defer allocator.free(s);
    return self.gcNewString(s);
}

fn makeHashFn(comptime alg: zcrypto.hash.Algorithm) NativeFn {
    return struct {
        fn call(ctx: *anyopaque, _: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
            const self = interp(ctx);
            const data = try coerceBytes(self, arg(args, 0), "data");
            const len = comptime zcrypto.hash.digestLength(alg);
            var digest_buf: [len]u8 = undefined;
            zcrypto.hash.hash(alg, data, &digest_buf) catch |err| {
                return self.throwError(.generic, "hashing failed: {t}", .{err});
            };
            return bytesToUint8Array(self, &digest_buf);
        }
    }.call;
}

fn hmacSha256Fn(ctx: *anyopaque, _: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    const key = try coerceBytes(self, arg(args, 0), "key");
    const data = try coerceBytes(self, arg(args, 1), "data");
    const mac = zcrypto.hmac.hmacSha256(key, data);
    return bytesToUint8Array(self, &mac);
}

fn hmacSha512Fn(ctx: *anyopaque, _: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    const key = try coerceBytes(self, arg(args, 0), "key");
    const data = try coerceBytes(self, arg(args, 1), "data");
    const mac = zcrypto.hmac.hmacSha512(key, data);
    return bytesToUint8Array(self, &mac);
}

fn coerceAeadKey(self: *Interpreter, v: JSValue) anyerror![zcrypto.aead.key_length]u8 {
    const key_bytes = try coerceBytes(self, v, "key");
    if (key_bytes.len != zcrypto.aead.key_length) {
        return self.throwError(.range_error, "key must be {d} bytes, got {d}", .{ zcrypto.aead.key_length, key_bytes.len });
    }
    var key: [zcrypto.aead.key_length]u8 = undefined;
    @memcpy(&key, key_bytes);
    return key;
}

fn coerceOptionalAad(self: *Interpreter, args: []const JSValue, index: usize) anyerror![]const u8 {
    const aad_arg = arg(args, index);
    return if (aad_arg.isUndefined()) "" else try coerceBytes(self, aad_arg, "aad");
}

fn aeadEncrypt(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    const key = try coerceAeadKey(self, arg(args, 0));
    const plaintext = try coerceBytes(self, arg(args, 1), "plaintext");
    const aad = try coerceOptionalAad(self, args, 2);

    const blob = try zcrypto.aead.encrypt(allocator, cryptoIo(self), key, plaintext, aad);
    defer allocator.free(blob);
    return bytesToUint8Array(self, blob);
}

fn aeadDecrypt(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    const key = try coerceAeadKey(self, arg(args, 0));
    const blob = try coerceBytes(self, arg(args, 1), "blob");
    const aad = try coerceOptionalAad(self, args, 2);

    const plaintext = zcrypto.aead.decrypt(allocator, key, blob, aad) catch |err| {
        return self.throwError(.generic, "AEAD decryption failed: {t}", .{err});
    };
    defer allocator.free(plaintext);
    return bytesToUint8Array(self, plaintext);
}

fn passwordHash(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    const password = try coerceBytes(self, arg(args, 0), "password");
    const phc = zcrypto.password.hash(allocator, cryptoIo(self), password) catch |err| {
        return self.throwError(.generic, "password hashing failed: {t}", .{err});
    };
    defer allocator.free(phc);
    return self.gcNewString(phc);
}

fn passwordVerify(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    const phc_str = try coerceBytes(self, arg(args, 0), "hash");
    const password = try coerceBytes(self, arg(args, 1), "password");
    const ok = zcrypto.password.verify(allocator, cryptoIo(self), phc_str, password) catch |err| {
        return self.throwError(.generic, "password verification failed: {t}", .{err});
    };
    return JSValue.fromBool(ok);
}

fn base32Encode(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    const data = try coerceBytes(self, arg(args, 0), "data");
    const encoded = try zcrypto.base32.encodeAlloc(allocator, data);
    defer allocator.free(encoded);
    return self.gcNewString(encoded);
}

fn base32Decode(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    const encoded = try coerceBytes(self, arg(args, 0), "encoded");
    const data = zcrypto.base32.decodeAlloc(allocator, encoded) catch |err| {
        return self.throwError(.generic, "base32 decode failed: {t}", .{err});
    };
    defer allocator.free(data);
    return bytesToUint8Array(self, data);
}

fn totpHotp(ctx: *anyopaque, _: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    const secret = try coerceBytes(self, arg(args, 0), "secret");
    const counter = try requireUnsignedInt(self, arg(args, 1), "counter", u64);
    const digits = try requireDigits(self, arg(args, 2));

    var buf: [9]u8 = undefined;
    const code = zcrypto.totp.hotp(secret, counter, digits, &buf) catch |err| {
        return self.throwError(.range_error, "HOTP generation failed: {t}", .{err});
    };
    return self.gcNewString(code);
}

fn totpTotp(ctx: *anyopaque, _: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    const secret = try coerceBytes(self, arg(args, 0), "secret");
    const unix_time = try requireInteger(self, arg(args, 1), "unixTime");
    const step = try requireUnsignedInt(self, arg(args, 2), "stepSeconds", u64);
    const digits = try requireDigits(self, arg(args, 3));

    var buf: [9]u8 = undefined;
    const code = zcrypto.totp.totp(secret, unix_time, step, digits, &buf) catch |err| {
        return self.throwError(.range_error, "TOTP generation failed: {t}", .{err});
    };
    return self.gcNewString(code);
}

fn totpTotpNow(ctx: *anyopaque, _: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    const secret = try coerceBytes(self, arg(args, 0), "secret");
    const step = try requireUnsignedInt(self, arg(args, 1), "stepSeconds", u64);
    const digits = try requireDigits(self, arg(args, 2));

    var buf: [9]u8 = undefined;
    const code = zcrypto.totp.totpNow(secret, cryptoIo(self), step, digits, &buf) catch |err| {
        return self.throwError(.range_error, "TOTP generation failed: {t}", .{err});
    };
    return self.gcNewString(code);
}

fn totpVerify(ctx: *anyopaque, _: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    const secret = try coerceBytes(self, arg(args, 0), "secret");
    const code = try coerceBytes(self, arg(args, 1), "code");
    const unix_time = try requireInteger(self, arg(args, 2), "unixTime");
    const step = try requireUnsignedInt(self, arg(args, 3), "stepSeconds", u64);
    const digits = try requireDigits(self, arg(args, 4));
    const window = try requireUnsignedInt(self, arg(args, 5), "window", u32);

    const ok = zcrypto.totp.verifyTotp(secret, code, unix_time, step, digits, window) catch |err| {
        return self.throwError(.range_error, "TOTP verification failed: {t}", .{err});
    };
    return JSValue.fromBool(ok);
}

fn jwsSign(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    const header_json = try coerceBytes(self, arg(args, 0), "headerJson");
    const payload_json = try coerceBytes(self, arg(args, 1), "payloadJson");
    const key = try coerceBytes(self, arg(args, 2), "key");

    const token = try zcrypto.jws.sign(allocator, header_json, payload_json, key);
    defer allocator.free(token);
    return self.gcNewString(token);
}

fn jwsVerify(ctx: *anyopaque, allocator: Allocator, _: JSValue, args: []const JSValue) anyerror!JSValue {
    const self = interp(ctx);
    const token = try coerceBytes(self, arg(args, 0), "token");
    const key = try coerceBytes(self, arg(args, 1), "key");

    const verified = zcrypto.jws.verify(allocator, token, key) catch |err| {
        return self.throwError(.generic, "JWS verification failed: {t}", .{err});
    };
    defer verified.deinit(allocator);

    const result = try self.gcNewObject();
    errdefer result.deinit();
    try result.asObject().value.set("header", try self.gcNewString(verified.header_json));
    try result.asObject().value.set("payload", try self.gcNewString(verified.payload_json));
    return result;
}
