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

test "host_api new_external, get_external, type_tag mismatch, and finalizer once" {
    const State = struct {
        value: u64 = 0xCAFE_BABE,
        fin_calls: usize = 0,
        fn finalize(ctx: ?*anyopaque, ptr: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            std.debug.assert(ptr == @as(?*anyopaque, @ptrCast(self)));
            self.fin_calls += 1;
        }
    };
    var st: State = .{};
    const tag_a: u64 = 0x1111_2222_3333_4444;
    const tag_b: u64 = 0x5555_6666_7777_8888;
    {
        var out = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer out.deinit();
        var interp = try Interpreter.init(std.testing.allocator, &out.writer);
        defer interp.deinit();
        const rt: *abi_rt.RtHandle = @ptrCast(&interp);
        const api = abi_rt.zrt_host_api();

        const ext_res = api.new_external(rt, @ptrCast(&st), tag_a, State.finalize, @ptrCast(&st));
        try std.testing.expectEqual(@backingInt(abi_rt.ErrCode.ok), ext_res.err_code);
        defer (JSValue{ .bits = ext_res.val }).deinit();

        try std.testing.expectEqual(@as(?*anyopaque, @ptrCast(&st)), api.get_external(ext_res.val, tag_a));
        try std.testing.expectEqual(@as(?*anyopaque, null), api.get_external(ext_res.val, tag_b));
        try std.testing.expectEqual(@as(usize, 0), st.fin_calls);
    }
    try std.testing.expectEqual(@as(usize, 1), st.fin_calls);
}

test "host_api get_buffer_view and new_external_buffer" {
    const BufState = struct {
        fin_calls: usize = 0,
        fn finalize(ctx: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.fin_calls += 1;
        }
    };
    var backing = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    var bst: BufState = .{};
    {
        var out = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer out.deinit();
        var interp = try Interpreter.init(std.testing.allocator, &out.writer);
        defer interp.deinit();
        const rt: *abi_rt.RtHandle = @ptrCast(&interp);
        const api = abi_rt.zrt_host_api();

        const ab_res = api.new_external_buffer(rt, &backing, backing.len, BufState.finalize, @ptrCast(&bst));
        try std.testing.expectEqual(@backingInt(abi_rt.ErrCode.ok), ab_res.err_code);
        defer (JSValue{ .bits = ab_res.val }).deinit();

        var view: abi_rt.BufferView = .{};
        try std.testing.expect(api.get_buffer_view(rt, ab_res.val, &view));
        try std.testing.expectEqual(@as(usize, 8), view.byte_len);
        view.ptr.?[0] = 99;
        try std.testing.expectEqual(@as(u8, 99), backing[0]);

        const ta = try JSValue.newTypedArray(interp.gc_allocator, (JSValue{ .bits = ab_res.val }).retain(), 2, 4, .u8);
        defer ta.deinit();
        var ta_view: abi_rt.BufferView = .{};
        try std.testing.expect(api.get_buffer_view(rt, ta.bits, &ta_view));
        try std.testing.expectEqual(@as(usize, 4), ta_view.byte_len);
        try std.testing.expectEqual(@as(u8, 3), ta_view.ptr.?[0]);

        const dv = try JSValue.newDataView(interp.gc_allocator, (JSValue{ .bits = ab_res.val }).retain(), 4, 3);
        defer dv.deinit();
        var dv_view: abi_rt.BufferView = .{};
        try std.testing.expect(api.get_buffer_view(rt, dv.bits, &dv_view));
        try std.testing.expectEqual(@as(usize, 3), dv_view.byte_len);
        try std.testing.expectEqual(@as(u8, 5), dv_view.ptr.?[0]);
    }
    try std.testing.expectEqual(@as(usize, 1), bst.fin_calls);
}

test "host_api object template happy path and OOM ownership safety" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    var interp = try Interpreter.init(std.testing.allocator, &out.writer);
    defer interp.deinit();
    const rt: *abi_rt.RtHandle = @ptrCast(&interp);
    const api = abi_rt.zrt_host_api();

    const keys = [_]abi_rt.SliceView{
        .{ .ptr = "x", .len = 1 },
        .{ .ptr = "y", .len = 1 },
    };
    const tmpl = api.new_object_template(rt, &keys, keys.len) orelse return error.OutOfMemory;

    const s_val = api.new_string_utf8(rt, "hi", 2);
    try std.testing.expectEqual(@backingInt(abi_rt.ErrCode.ok), s_val.err_code);
    const vals = [_]abi_rt.JsBits{ JSValue.fromNumber(7).bits, s_val.val };
    const o_res = api.new_object_from_template_move(rt, tmpl, &vals, vals.len);
    try std.testing.expectEqual(@backingInt(abi_rt.ErrCode.ok), o_res.err_code);
    defer (JSValue{ .bits = o_res.val }).deinit();

    const x_res = api.get_prop(rt, o_res.val, "x", 1);
    defer (JSValue{ .bits = x_res.val }).deinit();
    try std.testing.expectEqual(@as(f64, 7), (JSValue{ .bits = x_res.val }).asNumber());

    const y_res = api.get_prop(rt, o_res.val, "y", 1);
    defer (JSValue{ .bits = y_res.val }).deinit();
    var ysv: abi_rt.SliceView = .{};
    try std.testing.expect(api.string_slice(y_res.val, &ysv));
    try std.testing.expectEqualStrings("hi", ysv.ptr.?[0..ysv.len]);

    // Wrong arity must still release all moved values without leaking
    const bad_s = api.new_string_utf8(rt, "dropme", 6);
    try std.testing.expectEqual(@backingInt(abi_rt.ErrCode.ok), bad_s.err_code);
    const bad_vals = [_]abi_rt.JsBits{bad_s.val};
    const bad_res = api.new_object_from_template_move(rt, tmpl, &bad_vals, bad_vals.len);
    try std.testing.expectEqual(@backingInt(abi_rt.ErrCode.invalid_argument), bad_res.err_code);

    // Force OOM mid-insertion with FailingAllocator: 0 leaks, 0 double-free
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    const prev_alloc = interp.gc_allocator;
    interp.gc_allocator = failing.allocator();
    defer interp.gc_allocator = prev_alloc;
    const oom_s1 = try JSValue.newString(std.testing.allocator, "a");
    const oom_s2 = try JSValue.newString(std.testing.allocator, "b");
    const oom_vals = [_]abi_rt.JsBits{ oom_s1.bits, oom_s2.bits };
    const oom_res = api.new_object_from_template_move(rt, tmpl, &oom_vals, oom_vals.len);
    if (oom_res.err_code == @backingInt(abi_rt.ErrCode.ok)) {
        (JSValue{ .bits = oom_res.val }).deinit();
    }
}

test "host_api enqueue_microtask and post_loop_task" {
    const TaskCtx = struct {
        ran: usize = 0,
        fn run(_: *abi_rt.RtHandle, ctx: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.ran += 1;
        }
    };
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    var interp = try Interpreter.init(std.testing.allocator, &out.writer);
    defer interp.deinit();
    const rt: *abi_rt.RtHandle = @ptrCast(&interp);
    const api = abi_rt.zrt_host_api();

    const setup = try interp.run("globalThis.mt = 0; (function(x) { globalThis.mt = x; })");
    defer setup.deinit();
    try std.testing.expectEqual(@backingInt(abi_rt.ErrCode.ok), api.enqueue_microtask(rt, setup.bits, JSValue.fromNumber(123).bits));

    var tctx: TaskCtx = .{};
    try std.testing.expectEqual(@backingInt(abi_rt.ErrCode.ok), api.post_loop_task(rt, TaskCtx.run, @ptrCast(&tctx)));

    try interp.runEventLoop();

    try std.testing.expectEqual(@as(usize, 1), tctx.ran);
    const mt = try interp.run("globalThis.mt");
    defer mt.deinit();
    try std.testing.expectEqual(@as(f64, 123), mt.asNumber());
}

test "host_api new_fast_fn guards, bytecode VM dispatch, and exception restore" {
    const Ctx = struct {
        scale: f64,
        observed_no_gc: u32 = 0,
        observed_no_reenter: u32 = 0,
        calls: usize = 0,

        fn addScaled(rt: *abi_rt.RtHandle, user_ctx: ?*anyopaque, _: abi_rt.JsBits, args: [*]const abi_rt.JsBits, argc: u32) callconv(.c) abi_rt.CallResult {
            const self: *@This() = @ptrCast(@alignCast(user_ctx.?));
            const it: *Interpreter = @ptrCast(@alignCast(rt));
            self.observed_no_gc = it.no_gc_depth;
            self.observed_no_reenter = it.no_reenter_js_depth;
            self.calls += 1;
            if (argc < 2) {
                const api = abi_rt.zrt_host_api();
                const msg = api.new_string_utf8(rt, "need 2 args", 11);
                if (msg.err_code != @backingInt(abi_rt.ErrCode.ok)) return msg;
                defer (JSValue{ .bits = msg.val }).deinit();
                return .{ .err_code = api.throw_value(rt, msg.val) };
            }
            const a = (JSValue{ .bits = args[0] }).asNumber();
            const b = (JSValue{ .bits = args[1] }).asNumber();
            return .{ .val = JSValue.fromNumber((a + b) * self.scale).bits, .err_code = @backingInt(abi_rt.ErrCode.ok) };
        }
    };

    var ctx: Ctx = .{ .scale = 10 };
    for ([_]bool{ false, true }) |use_vm| {
        ctx.calls = 0;
        ctx.observed_no_gc = 0;
        ctx.observed_no_reenter = 0;
        var out = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer out.deinit();
        var interp = try Interpreter.init(std.testing.allocator, &out.writer);
        defer interp.deinit();
        interp.compile_options.use_bytecode_vm = use_vm;
        const rt: *abi_rt.RtHandle = @ptrCast(&interp);
        const api = abi_rt.zrt_host_api();

        const fn_res = api.new_fast_fn(rt, "addScaled", 9, 2, Ctx.addScaled, @ptrCast(&ctx), .{
            .no_gc = true,
            .no_reenter_js = true,
            .mutates_env = false,
        });
        try std.testing.expectEqual(@backingInt(abi_rt.ErrCode.ok), fn_res.err_code);
        defer (JSValue{ .bits = fn_res.val }).deinit();

        const global_obj = try interp.run("globalThis");
        defer global_obj.deinit();
        try std.testing.expectEqual(@backingInt(abi_rt.ErrCode.ok), api.set_prop(rt, global_obj.bits, "addScaled", 9, fn_res.val));

        const ok_res = try interp.run("addScaled(2, 3);");
        defer ok_res.deinit();
        try std.testing.expectEqual(@as(f64, 50), ok_res.asNumber());
        try std.testing.expectEqual(@as(usize, 1), ctx.calls);
        try std.testing.expect(ctx.observed_no_gc > 0);
        try std.testing.expect(ctx.observed_no_reenter > 0);
        // Guards must be cleanly restored after returning
        try std.testing.expectEqual(@as(u32, 0), interp.no_gc_depth);
        try std.testing.expectEqual(@as(u32, 0), interp.no_reenter_js_depth);

        // Exception propagation must still restore guards cleanly
        const caught = try interp.run("let caughtVal; try { addScaled(1); } catch (e) { caughtVal = e; } caughtVal;");
        defer caught.deinit();
        try std.testing.expect(caught.isString());
        try std.testing.expectEqualStrings("need 2 args", caught.asString().value.data);
        try std.testing.expectEqual(@as(u32, 0), interp.no_gc_depth);
        try std.testing.expectEqual(@as(u32, 0), interp.no_reenter_js_depth);
    }
}
