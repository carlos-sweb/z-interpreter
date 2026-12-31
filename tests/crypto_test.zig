const std = @import("std");
const testing = std.testing;
const build_options = @import("build_options");
const helpers = @import("helpers.zig");

fn expectString(source: []const u8, expected: []const u8) !void {
    try helpers.runAndCheck(source, expected, struct {
        fn check(want: []const u8, r: helpers.Result) !void {
            try testing.expect(r.value.isString());
            try testing.expectEqualStrings(want, r.value.asString().value.slice());
        }
    }.check);
}

fn expectBool(source: []const u8, expected: bool) !void {
    try helpers.runAndCheck(source, expected, struct {
        fn check(want: bool, r: helpers.Result) !void {
            try testing.expect(r.value.isBool());
            try testing.expectEqual(want, r.value.asBool());
        }
    }.check);
}

test "Crypto global respects -Dcrypto compile-time flag" {
    if (!build_options.enable_crypto) {
        try expectString("typeof Crypto", "undefined");
        try expectBool("'Crypto' in globalThis", false);
        return;
    }

    try expectString("typeof Crypto", "object");
    try expectString("Object.prototype.toString.call(Crypto)", "[object Crypto]");
    try expectBool("Object.getOwnPropertyDescriptor(globalThis, 'Crypto').enumerable", false);
}

test "Crypto.uuid, random, hash, hmac, base32" {
    if (!build_options.enable_crypto) return;

    try expectBool("/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(Crypto.uuid.v4())", true);
    try expectBool("/^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(Crypto.uuid.v7())", true);

    try helpers.expectNumber("Crypto.random.bytes(16).length", 16);
    try expectBool("const n = Crypto.random.int(1, 6); n >= 1 && n <= 6", true);
    try helpers.expectNumber("Crypto.random.string(12).length", 12);
    try expectBool("/^[AB]{8}$/.test(Crypto.random.string(8, 'AB'))", true);

    try expectString("Crypto.hash.sha256('hello').toHex()", "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824");
    try helpers.expectNumber("Crypto.hash.sha512('hello').length", 64);
    try helpers.expectNumber("Crypto.hash.blake3('hello').length", 32);

    try helpers.expectNumber("Crypto.hmac.sha256('key', 'msg').length", 32);
    try helpers.expectNumber("Crypto.hmac.sha512('key', 'msg').length", 64);

    try expectString("Crypto.base32.encode('hello world')", "NBSWY3DPEB3W64TMMQ======");
    try expectString("String.fromCharCode(...Crypto.base32.decode('NBSWY3DPEB3W64TMMQ======'))", "hello world");
}

test "Crypto.aead, password, totp, jws, and detached TypedArray guard" {
    if (!build_options.enable_crypto) return;

    try expectString(
        \\const key = Crypto.random.bytes(32);
        \\const blob = Crypto.aead.encrypt(key, 'secret', 'aad');
        \\const pt = Crypto.aead.decrypt(key, blob, 'aad');
        \\String.fromCharCode(...pt);
    , "secret");

    try expectBool(
        \\const phc = Crypto.password.hash('hunter2');
        \\Crypto.password.verify(phc, 'hunter2') && !Crypto.password.verify(phc, 'wrong');
    , true);

    try expectString("Crypto.totp.hotp('my-shared-secret', 0, 6)", "864426");
    try expectString("Crypto.totp.totp('my-shared-secret', 1700000000, 30, 6)", "664446");
    try expectBool(
        \\const code = Crypto.totp.totpNow('my-shared-secret', 30, 6);
        \\Crypto.totp.verifyTotp('my-shared-secret', code, Math.floor(Date.now() / 1000), 30, 6, 1);
    , true);

    try expectString(
        \\const tok = Crypto.jws.sign(JSON.stringify({alg:'HS256'}), JSON.stringify({sub:'carlos'}), 'k');
        \\JSON.parse(Crypto.jws.verify(tok, 'k').payload).sub;
    , "carlos");

    try expectString(
        \\const ab = new ArrayBuffer(4);
        \\const ta = new Uint8Array(ab);
        \\ab.transfer();
        \\try { Crypto.hash.sha256(ta); 'no-throw'; } catch (e) { e.name; }
    , "TypeError");
}
