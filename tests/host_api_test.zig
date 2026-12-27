//! C-ABI tests for `ZIntHostApi` (`abi_rt.zrt_host_api()`).
//! Exercises the host vtable without reaching into internal `Interpreter` fields.
const std = @import("std");
const zinterpreter = @import("zinterpreter");
const abi_rt = @import("abi_rt");
const JSValue = @import("zvalue").JSValue;
const Interpreter = zinterpreter.Interpreter;

test "host_api roundtrip values, strings, objects, arrays, and 0 leaks" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    var interp = try Interpreter.init(std.testing.allocator, &out.writer);
    defer interp.deinit();
    const rt: *abi_rt.RtHandle = @ptrCast(&interp);
    const api = abi_rt.zrt_host_api();

    try std.testing.expectEqual(abi_rt.ZINT_HOST_ABI_VERSION, api.abi_version);
    try std.testing.expectEqual(@as(u32, @sizeOf(abi_rt.ZIntHostApi)), api.struct_size);

    const s_res = api.new_string_utf8(rt, "hello host", 10);
    try std.testing.expectEqual(@backingInt(abi_rt.ErrCode.ok), s_res.err_code);
    defer (JSValue{ .bits = s_res.val }).deinit();

    var sv: abi_rt.SliceView = .{};
    try std.testing.expect(api.string_slice(s_res.val, &sv));
    try std.testing.expectEqualStrings("hello host", sv.ptr.?[0..sv.len]);

    const o_res = api.new_object(rt);
    try std.testing.expectEqual(@backingInt(abi_rt.ErrCode.ok), o_res.err_code);
    defer (JSValue{ .bits = o_res.val }).deinit();

    try std.testing.expectEqual(@backingInt(abi_rt.ErrCode.ok), api.set_prop(rt, o_res.val, "msg", 3, s_res.val));
    const g_res = api.get_prop(rt, o_res.val, "msg", 3);
    try std.testing.expectEqual(@backingInt(abi_rt.ErrCode.ok), g_res.err_code);
    defer (JSValue{ .bits = g_res.val }).deinit();
    var gsv: abi_rt.SliceView = .{};
    try std.testing.expect(api.string_slice(g_res.val, &gsv));
    try std.testing.expectEqualStrings("hello host", gsv.ptr.?[0..gsv.len]);

    const elems = [_]abi_rt.JsBits{
        JSValue.fromNumber(10).bits,
        JSValue.fromNumber(20).bits,
        (JSValue{ .bits = s_res.val }).retain().bits,
    };
    const a_res = api.new_array_with_elems_move(rt, &elems, elems.len);
    try std.testing.expectEqual(@backingInt(abi_rt.ErrCode.ok), a_res.err_code);
    defer (JSValue{ .bits = a_res.val }).deinit();

    const len_res = api.get_prop(rt, a_res.val, "length", 6);
    try std.testing.expectEqual(@backingInt(abi_rt.ErrCode.ok), len_res.err_code);
    defer (JSValue{ .bits = len_res.val }).deinit();
    try std.testing.expectEqual(@as(f64, 3), (JSValue{ .bits = len_res.val }).asNumber());
}

test "host_api roots and handle scopes survive forced GC" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    var interp = try Interpreter.init(std.testing.allocator, &out.writer);
    defer interp.deinit();
    const rt: *abi_rt.RtHandle = @ptrCast(&interp);
    const api = abi_rt.zrt_host_api();

    const o_res = api.new_object(rt);
    try std.testing.expectEqual(@backingInt(abi_rt.ErrCode.ok), o_res.err_code);
    const root = api.root_create(rt, o_res.val) orelse return error.OutOfMemory;
    (JSValue{ .bits = o_res.val }).deinit();

    try std.testing.expectEqual(@backingInt(abi_rt.ErrCode.ok), api.set_prop(rt, api.root_get(root), "k", 1, JSValue.fromNumber(42).bits));
    interp.collectGarbage();

    const after_gc = api.get_prop(rt, api.root_get(root), "k", 1);
    try std.testing.expectEqual(@backingInt(abi_rt.ErrCode.ok), after_gc.err_code);
    defer (JSValue{ .bits = after_gc.val }).deinit();
    try std.testing.expectEqual(@as(f64, 42), (JSValue{ .bits = after_gc.val }).asNumber());

    const mark = api.scope_enter(rt);
    api.scope_leave(rt, mark);

    api.root_destroy(rt, root);
    interp.collectGarbage();
}

test "host_api define_prop, define_accessor, call, construct, and exceptions" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    var interp = try Interpreter.init(std.testing.allocator, &out.writer);
    defer interp.deinit();
    const rt: *abi_rt.RtHandle = @ptrCast(&interp);
    const api = abi_rt.zrt_host_api();

    const o_res = api.new_object(rt);
    try std.testing.expectEqual(@backingInt(abi_rt.ErrCode.ok), o_res.err_code);
    defer (JSValue{ .bits = o_res.val }).deinit();

    // Non-writable data property (enumerable + configurable = 2 | 4 = 6)
    try std.testing.expectEqual(@backingInt(abi_rt.ErrCode.ok), api.define_prop(rt, o_res.val, "ro", 2, JSValue.fromNumber(7).bits, 6));
    const ro_res = api.get_prop(rt, o_res.val, "ro", 2);
    try std.testing.expectEqual(@backingInt(abi_rt.ErrCode.ok), ro_res.err_code);
    defer (JSValue{ .bits = ro_res.val }).deinit();
    try std.testing.expectEqual(@as(f64, 7), (JSValue{ .bits = ro_res.val }).asNumber());

    // Getter/setter accessor
    const gs = try interp.run("({ get: function() { return this._v * 2; }, set: function(x) { this._v = x; } })");
    defer gs.deinit();
    const g_fn = api.get_prop(rt, gs.bits, "get", 3);
    defer (JSValue{ .bits = g_fn.val }).deinit();
    const s_fn = api.get_prop(rt, gs.bits, "set", 3);
    defer (JSValue{ .bits = s_fn.val }).deinit();
    try std.testing.expectEqual(@backingInt(abi_rt.ErrCode.ok), api.define_accessor(rt, o_res.val, "acc", 3, g_fn.val, s_fn.val, 6));
    try std.testing.expectEqual(@backingInt(abi_rt.ErrCode.ok), api.set_prop(rt, o_res.val, "acc", 3, JSValue.fromNumber(21).bits));
    const acc_res = api.get_prop(rt, o_res.val, "acc", 3);
    try std.testing.expectEqual(@backingInt(abi_rt.ErrCode.ok), acc_res.err_code);
    defer (JSValue{ .bits = acc_res.val }).deinit();
    try std.testing.expectEqual(@as(f64, 42), (JSValue{ .bits = acc_res.val }).asNumber());

    // call & construct
    const fn_val = try interp.run("(function(a, b) { return a + b; })");
    defer fn_val.deinit();
    const call_args = [_]abi_rt.JsBits{ JSValue.fromNumber(13).bits, JSValue.fromNumber(29).bits };
    const c_res = api.call(rt, fn_val.bits, JSValue.UNDEFINED.bits, &call_args, call_args.len);
    try std.testing.expectEqual(@backingInt(abi_rt.ErrCode.ok), c_res.err_code);
    defer (JSValue{ .bits = c_res.val }).deinit();
    try std.testing.expectEqual(@as(f64, 42), (JSValue{ .bits = c_res.val }).asNumber());

    const ctor_val = try interp.run("(function Box(x) { this.x = x; })");
    defer ctor_val.deinit();
    const ctor_args = [_]abi_rt.JsBits{JSValue.fromNumber(99).bits};
    const inst_res = api.construct(rt, ctor_val.bits, &ctor_args, ctor_args.len, JSValue.UNDEFINED.bits);
    try std.testing.expectEqual(@backingInt(abi_rt.ErrCode.ok), inst_res.err_code);
    defer (JSValue{ .bits = inst_res.val }).deinit();
    const x_res = api.get_prop(rt, inst_res.val, "x", 1);
    defer (JSValue{ .bits = x_res.val }).deinit();
    try std.testing.expectEqual(@as(f64, 99), (JSValue{ .bits = x_res.val }).asNumber());

    // throw_value / take_exception / clear_exception
    const err_str = api.new_string_utf8(rt, "boom", 4);
    defer (JSValue{ .bits = err_str.val }).deinit();
    try std.testing.expectEqual(@backingInt(abi_rt.ErrCode.js_throw), api.throw_value(rt, err_str.val));
    const taken = JSValue{ .bits = api.take_exception(rt) };
    defer taken.deinit();
    var esv: abi_rt.SliceView = .{};
    try std.testing.expect(api.string_slice(taken.bits, &esv));
    try std.testing.expectEqualStrings("boom", esv.ptr.?[0..esv.len]);
    try std.testing.expect((JSValue{ .bits = api.take_exception(rt) }).isUndefined());

    _ = api.throw_value(rt, err_str.val);
    api.clear_exception(rt);
    try std.testing.expect((JSValue{ .bits = api.take_exception(rt) }).isUndefined());
}
