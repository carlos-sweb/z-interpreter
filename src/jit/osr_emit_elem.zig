//! OsrCompiler methods: element access, arithmetic and bitwise emitters.

const std = @import("jit_common.zig").std;
const jit_common = @import("jit_common.zig");
const JSValue = jit_common.JSValue;
const codeblock = jit_common.codeblock;
const abi = @import("abi.zig");
const Masm = @import("jit_common.zig").Masm;
const Gpr = @import("jit_common.zig").Gpr;
const Fpr = @import("jit_common.zig").Fpr;
const Label = @import("jit_common.zig").Label;
const HEADER_ARRAY = @import("jit_common.zig").HEADER_ARRAY;
const ArrayBox = @import("jit_common.zig").ArrayBox;
const ZArr = @import("jit_common.zig").ZArr;
const arr_rc_off = @import("jit_common.zig").arr_rc_off;
const arr_val_off = @import("jit_common.zig").arr_val_off;
const arr_holey_off = @import("jit_common.zig").arr_holey_off;
const arr_items_ptr_off = @import("jit_common.zig").arr_items_ptr_off;
const arr_items_len_off = @import("jit_common.zig").arr_items_len_off;
const arr_items_cap_off = @import("jit_common.zig").arr_items_cap_off;
const h_mask_ptr_off = @import("jit_common.zig").h_mask_ptr_off;
const h_mask_len_off = @import("jit_common.zig").h_mask_len_off;
const h_is_holey_off = @import("jit_common.zig").h_is_holey_off;
const emitFlushPromoted = @import("osr_emit.zig").emitFlushPromoted;
const emitReloadPromoted = @import("osr_emit.zig").emitReloadPromoted;
const asExactInt32 = @import("osr_emit.zig").asExactInt32;
const asExactPosUint53 = @import("osr_emit.zig").asExactPosUint53;
const asPowerOfTwoReciprocal = @import("osr_emit.zig").asPowerOfTwoReciprocal;
const emitFlushCached = @import("osr_emit.zig").emitFlushCached;
const emitReloadCached = @import("osr_emit.zig").emitReloadCached;
const emitReleaseHeapIfRefGt1 = @import("osr_emit.zig").emitReleaseHeapIfRefGt1;
const emitStoreBoxedValToUncached = @import("osr_emit.zig").emitStoreBoxedValToUncached;
const emitLoadNumToFpr = @import("osr_emit.zig").emitLoadNumToFpr;
const emitStoreFprToNum = @import("osr_emit.zig").emitStoreFprToNum;
const emitRefreshDenseHoisted = @import("osr_emit.zig").emitRefreshDenseHoisted;
const OsrCompiler = @import("osr_emit.zig").OsrCompiler;

pub noinline fn emitGetElem(
    self: *OsrCompiler,
    idx: usize,
    op: codeblock.Op,
    bail_lbl: Label,
    next_live_r8_i32: *?u8,
) !void {
    const m = self.m;
    const reg_to_fp = &self.analysis.reg_to_fp;
    const cached_regs = &self.analysis.cached_regs;
    const cached_count = self.analysis.cached_count;
    const promoted = &self.analysis.promoted;
    const hoisted_arrs = &self.analysis.hoisted_arrs;

    if (op.opcode == .get_elem_const) {
        const elem_idx: u32 = @intFromFloat(self.block.constants[op.c].number);
        const eff_arr = self.prepass.compound_arr_override[idx] orelse (if (op.b < 64) (self.cur_copy_src[op.b] orelse op.b) else op.b);
        if (hoisted_arrs.find(eff_arr)) |h_slot| {
            if (hoisted_arrs.kinds[h_slot].isTypedArray()) {
                try self.emitTypedArrayGetElem(h_slot, op, bail_lbl, next_live_r8_i32);
                return;
            }
            if (hoisted_arrs.dense[h_slot]) {
                if (h_slot == 0 and hoisted_arrs.primary_in_regs) {
                    try m.cmpImm64(.s1, @intCast(elem_idx));
                    try m.branch(.u_le, bail_lbl);
                    try m.load64(.r0, .s0, @intCast(@as(usize, elem_idx) * 8));
                } else {
                    try m.load64(.r2, .sp, @intCast(h_slot * 16 + 8));
                    try m.cmpImm64(.r2, @intCast(elem_idx));
                    try m.branch(.u_le, bail_lbl);
                    try m.load64(.r6, .sp, @intCast(h_slot * 16));
                    try m.load64(.r0, .r6, @intCast(@as(usize, elem_idx) * 8));
                }
                if (op.a < 64 and reg_to_fp[op.a] != null) {
                    try m.branchIfNotNumber(.r0, bail_lbl);
                    try m.bitcastGprToFpr(reg_to_fp[op.a].?, .r0);
                } else if (self.prepass.borrowed_str_arg_call[idx]) {
                    try m.mov64(.r7, .r0);
                    try emitReleaseHeapIfRefGt1(m, op.a, bail_lbl);
                    try m.storeJsSlot(op.a, abi.REG_BASE_TAG);
                    const callee_regs_off: i32 = @intCast(@as(usize, self.block.register_count) * 8);
                    try m.store64(abi.REG_REGS, callee_regs_off, .r7);
                } else {
                    try emitStoreBoxedValToUncached(m, op.a, bail_lbl);
                }
                if (self.live_r8_i32 != null and self.live_r8_i32.? != op.a) next_live_r8_i32.* = self.live_r8_i32;
                return;
            }
        }
        const slow_lbl = try m.createLabel();
        const done_lbl = try m.createLabel();

        // arr = regs[op.b]; guard (arr >> 47) == HEADER_ARRAY
        try m.loadJsSlot(.r0, op.b);
        try m.mov64(.r1, .r0);
        try m.shrImm64(.r1, 47);
        try m.cmpImm64(.r1, HEADER_ARRAY);
        try m.branch(.ne, slow_lbl);

        // box = arr & PTR_MASK
        try m.extractHeapPtr(.r0, .r1);

        // guard box.holey == null and elem_idx < box.items.len
        try m.load64(.r1, .r0, arr_holey_off);
        try m.test64(.r1, .r1);
        try m.branch(.ne, slow_lbl);
        try m.load64(.r1, .r0, arr_items_len_off);
        try m.cmpImm64(.r1, @intCast(elem_idx));
        try m.branch(.u_le, slow_lbl);

        // elem = box.items.ptr[elem_idx]; guard elem < BASE_TAG
        try m.load64(.r1, .r0, arr_items_ptr_off);
        try m.load64(.r0, .r1, @intCast(@as(usize, elem_idx) * 8));
        try m.branchIfNotNumber(.r0, slow_lbl);

        if (op.a < 64 and reg_to_fp[op.a] != null) {
            try m.bitcastGprToFpr(reg_to_fp[op.a].?, .r0);
        } else {
            try m.mov64(.r2, .r0);
            try emitReleaseHeapIfRefGt1(m, op.a, bail_lbl);
            try m.storeJsSlot(op.a, .r2);
        }
        try m.jmp(done_lbl);

        m.bindLabel(slow_lbl);
        if (cached_count > 0) {
            try emitFlushCached(m, cached_regs, cached_count);
        }
        try m.callC(@intFromPtr(jit_common.g_helpers.get_elem_const.?), &.{
            .{ .gpr = abi.REG_REGS },
            .{ .imm32 = op.a },
            .{ .imm32 = op.b },
            .{ .imm32 = elem_idx },
        }, false);
        if (cached_count > 0) {
            try emitReloadCached(m, cached_regs, cached_count);
        }
        try m.loadZeroExt8Reg(.r0, .r0);
        try m.test64(.r0, .r0);
        try m.branch(.ne, bail_lbl);

        m.bindLabel(done_lbl);
        return;
    }

    const eff_arr = self.prepass.compound_arr_override[idx] orelse (if (op.b < 64) (self.cur_copy_src[op.b] orelse op.b) else op.b);

    if (self.single_hoisted_arr != null and self.single_hoisted_arr.? == eff_arr) {
        if (self.last_elem_store) |les| {
            if (les.idx_reg == op.c) {
                try emitLoadNumToFpr(m, reg_to_fp, les.val_reg, .fp0, bail_lbl);
                try emitStoreFprToNum(m, reg_to_fp, op.a, .fp0, bail_lbl);
                if (self.live_r8_i32 != null and self.live_r8_i32.? != op.a) next_live_r8_i32.* = self.live_r8_i32;
                return;
            }
        }
    }

    const hoisted_slot = hoisted_arrs.find(eff_arr);
    if (hoisted_slot != null and hoisted_arrs.kinds[hoisted_slot.?].isTypedArray()) {
        try self.emitTypedArrayGetElem(hoisted_slot.?, op, bail_lbl, next_live_r8_i32);
        return;
    }
    if (hoisted_slot != null and hoisted_arrs.dense[hoisted_slot.?]) {
        const h_slot = hoisted_slot.?;
        const keep_prev_r8 = if (self.live_r8_i32) |prev_r8| blk: {
            if (prev_r8 != op.c and prev_r8 != op.a and idx + 1 < self.loop_len and !self.prepass.is_jump_target[idx + 1]) {
                const next_op = self.block.ops[self.start_ip + idx + 1];
                break :blk switch (next_op.opcode) {
                    .and_bits, .or_bits, .xor_bits, .shl, .shr, .ushr, .mul_num => (next_op.b == prev_r8 or next_op.c == prev_r8) and (next_op.b != op.c and next_op.c != op.c),
                    else => false,
                };
            }
            break :blk false;
        } else false;

        if (self.live_r8_i32 != null and self.live_r8_i32.? == op.c) {
            try m.mov32(.r1, .r5);
        } else {
            try emitLoadNumToFpr(m, reg_to_fp, op.c, .fp0, bail_lbl);
            try m.truncF64ToI32(.r1, .fp0);
            if (!(op.c < 64 and (self.reg_is_int32[op.c] or self.reg_is_exact_idx[op.c]))) {
                try m.int32ToF64(.fp1, .r1);
                try m.cmpF64(.fp0, .fp1);
                try m.branch(.unordered, bail_lbl);
                try m.branch(.ne, bail_lbl);
            }
            if (!keep_prev_r8) {
                try m.mov32(.r5, .r1);
            }
        }

        const skip_bounds = (self.known_dense_valid_idx[h_slot] != null and self.known_dense_valid_idx[h_slot].? == op.c);
        if (h_slot == 0 and hoisted_arrs.primary_in_regs) {
            if (!skip_bounds) {
                try m.cmp64(.r1, .s1);
                try m.branch(.u_ge, bail_lbl);
            }
            try m.loadIndexed64(.r0, .s0, .r1, 0);
        } else {
            if (!skip_bounds) {
                try m.load64(.r2, .sp, @intCast(h_slot * 16 + 8));
                try m.cmp64(.r1, .r2);
                try m.branch(.u_ge, bail_lbl);
            }
            try m.load64(.r6, .sp, @intCast(h_slot * 16));
            try m.loadIndexed64(.r0, .r6, .r1, 0);
        }

        if (op.a < 64 and reg_to_fp[op.a] != null) {
            try m.branchIfNotNumber(.r0, bail_lbl);
            try m.bitcastGprToFpr(reg_to_fp[op.a].?, .r0);
        } else if (self.prepass.borrowed_str_arg_call[idx]) {
            try m.mov64(.r7, .r0);
            try emitReleaseHeapIfRefGt1(m, op.a, bail_lbl);
            try m.storeJsSlot(op.a, abi.REG_BASE_TAG);
            const callee_regs_off: i32 = @intCast(@as(usize, self.block.register_count) * 8);
            try m.store64(abi.REG_REGS, callee_regs_off, .r7);
        } else {
            try emitStoreBoxedValToUncached(m, op.a, bail_lbl);
        }

        if (op.c < 64 and op.c != op.a) {
            self.reg_is_int32[op.c] = true;
            self.reg_is_uint31[op.c] = true;
            self.reg_is_exact_idx[op.c] = true;
            self.known_dense_valid_idx[h_slot] = op.c;
            next_live_r8_i32.* = if (keep_prev_r8) self.live_r8_i32 else op.c;
        } else if (keep_prev_r8) {
            next_live_r8_i32.* = self.live_r8_i32;
        }
        return;
    }

    const is_hoisted = (hoisted_slot != null);
    const box_reg: Gpr = if (hoisted_slot) |slot_idx| blk: {
        if (hoisted_arrs.count == 1) break :blk .s0;
        try m.load64(.r6, .sp, @intCast(slot_idx * 16));
        break :blk .r6;
    } else blk: {
        // arr = regs[eff_arr]; guard (arr >> 47) == 0x1FFF4 (HEADER_ARRAY)
        try m.loadJsSlot(.r0, eff_arr);
        try m.mov64(.r1, .r0);
        try m.shrImm64(.r1, 47);
        try m.cmpImm64(.r1, HEADER_ARRAY);
        try m.branch(.ne, bail_lbl);
        try m.extractHeapPtr(.r0, .r1);
        // Preserve *ArrayBox in r6 across emitLoadNumToFpr (which clobbers r0).
        try m.mov64(.r6, .r0);
        break :blk .r6;
    };

    // key = regs[op.c]; guard key < BASE_TAG and exact int32 >= 0
    if (self.live_r8_i32 != null and self.live_r8_i32.? == op.c) {
        try m.mov32(.r1, .r5);
    } else {
        try emitLoadNumToFpr(m, reg_to_fp, op.c, .fp0, bail_lbl);
        try m.truncF64ToI32(.r1, .fp0);
        if (!(op.c < 64 and (self.reg_is_int32[op.c] or self.reg_is_exact_idx[op.c]))) {
            try m.int32ToF64(.fp1, .r1);
            try m.cmpF64(.fp0, .fp1);
            try m.branch(.unordered, bail_lbl);
            try m.branch(.ne, bail_lbl);
        }
        try m.mov32(.r5, .r1);
    }
    if (!(op.c < 64 and self.reg_is_uint31[op.c])) {
        // sign check on 32-bit int: (r1 >> 31) == 0
        try m.mov64(.r2, .r1);
        try m.shrImm64(.r2, 31);
        try m.test64(.r2, .r2);
        try m.branch(.ne, bail_lbl);
    }

    // guard idx < box.items.len
    try m.load64(.r2, box_reg, arr_items_len_off);
    try m.cmp64(.r1, .r2);
    try m.branch(.u_ge, bail_lbl);

    // Fast path when box.holey == null; otherwise verify non-hole in hole_mask
    const dense_ok_lbl = try m.createLabel();
    try m.load64(.r2, box_reg, arr_holey_off);
    try m.test64(.r2, .r2);
    try m.branch(.eq, dense_ok_lbl);
    if (!is_hoisted) {
        try m.mov64(.r5, .r1);
        if (cached_count > 0) try emitFlushCached(m, cached_regs, cached_count);
        if (promoted.count > 0) try emitFlushPromoted(m, promoted);
        try m.push(.r5);
        try m.push(.r6);
        try m.callC(@intFromPtr(jit_common.g_helpers.check_holey_array.?), &.{
            .{ .gpr = abi.REG_CTX },
            .{ .gpr = box_reg },
        }, false);
        try m.pop(.r6);
        try m.pop(.r5);
        if (cached_count > 0) try emitReloadCached(m, cached_regs, cached_count);
        if (promoted.count > 0) try emitReloadPromoted(m, promoted);
        try m.loadZeroExt8Reg(.r0, .r0);
        try m.test64(.r0, .r0);
        try m.branch(.ne, bail_lbl);
        try m.mov64(.r1, .r5);
        try m.load64(.r2, box_reg, arr_holey_off);
    }
    try m.loadZeroExt8(.r0, .r2, h_is_holey_off);
    try m.test64(.r0, .r0);
    try m.branch(.eq, dense_ok_lbl);
    try m.mov64(.r0, .r1);
    try m.shrImm64(.r0, 6);
    try m.load64(.r8, .r2, h_mask_len_off);
    try m.cmp64(.r0, .r8);
    try m.branch(.u_ge, dense_ok_lbl);
    try m.load64(.r8, .r2, h_mask_ptr_off);
    try m.loadIndexed64(.r8, .r8, .r0, 0);
    try m.bt64(.r8, .r1);
    try m.branch(.u_lt, bail_lbl);
    m.bindLabel(dense_ok_lbl);

    // elem = box.items.ptr[idx]
    try m.load64(.r0, box_reg, arr_items_ptr_off);
    try m.loadIndexed64(.r0, .r0, .r1, 0);

    if (op.a < 64 and reg_to_fp[op.a] != null) {
        try m.branchIfNotNumber(.r0, bail_lbl);
        try m.bitcastGprToFpr(reg_to_fp[op.a].?, .r0);
    } else {
        try emitStoreBoxedValToUncached(m, op.a, bail_lbl);
    }
}

pub noinline fn emitSetElem(
    self: *OsrCompiler,
    idx: usize,
    op: codeblock.Op,
    bail_lbl: Label,
    next_live_r8_i32: *?u8,
) !void {
    const m = self.m;
    const reg_to_fp = &self.analysis.reg_to_fp;
    const cached_regs = &self.analysis.cached_regs;
    const cached_count = self.analysis.cached_count;
    const promoted = &self.analysis.promoted;
    const hoisted_arrs = &self.analysis.hoisted_arrs;

    if (op.opcode == .new_array) {
        const cap_min: i32 = @intCast(@max(@as(usize, op.b), 4));

        const slow_lbl = try m.createLabel();
        const loop_lbl = try m.createLabel();
        const clear_len_lbl = try m.createLabel();
        const done_lbl = try m.createLabel();

        try m.loadJsSlot(.r0, op.a);
        try m.mov64(.r1, .r0);
        try m.shrImm64(.r1, 47);
        try m.cmpImm64(.r1, HEADER_ARRAY);
        try m.branch(.ne, slow_lbl);

        try m.extractHeapPtr(.r0, .r1);

        try m.load64(.r1, .r0, arr_rc_off);
        try m.cmpImm64(.r1, 1);
        try m.branch(.ne, slow_lbl);

        try m.load64(.r1, .r0, arr_holey_off);
        try m.test64(.r1, .r1);
        try m.branch(.ne, slow_lbl);

        try m.load64(.r1, .r0, arr_items_cap_off);
        try m.cmpImm64(.r1, cap_min);
        try m.branch(.u_lt, slow_lbl);
        try m.cmpImm64(.r1, 32);
        try m.branch(.u_gt, slow_lbl);

        try m.load64(.r1, .r0, arr_items_len_off);
        try m.test64(.r1, .r1);
        try m.branch(.eq, clear_len_lbl);
        try m.load64(.r2, .r0, arr_items_ptr_off);
        m.bindLabel(loop_lbl);
        try m.dec64(.r1);
        try m.loadIndexed64(.r3, .r2, .r1, 0);
        try m.cmp64(.r3, abi.REG_HEAP_BASE);
        try m.branch(.u_ge, slow_lbl);
        try m.test64(.r1, .r1);
        try m.branch(.ne, loop_lbl);

        m.bindLabel(clear_len_lbl);
        try m.zero64(.r1);
        try m.store64(.r0, arr_items_len_off, .r1);
        try m.jmp(done_lbl);

        m.bindLabel(slow_lbl);
        if (cached_count > 0) {
            try emitFlushCached(m, cached_regs, cached_count);
        }
        try m.callC(@intFromPtr(jit_common.g_helpers.new_array.?), &.{
            .{ .gpr = abi.REG_CTX },
            .{ .gpr = abi.REG_REGS },
            .{ .imm32 = op.a },
            .{ .imm32 = op.b },
        }, false);
        if (cached_count > 0) {
            try emitReloadCached(m, cached_regs, cached_count);
        }
        try m.loadZeroExt8Reg(.r0, .r0);
        try m.test64(.r0, .r0);
        try m.branch(.ne, bail_lbl);
        m.bindLabel(done_lbl);
        return;
    }

    if (op.opcode == .set_elem_const) {
        const slow_lbl = try m.createLabel();
        const done_lbl = try m.createLabel();

        // val = regs[op.c]; guard val < BASE_TAG
        if (op.c < 64 and reg_to_fp[op.c] != null) {
            const fp_val = reg_to_fp[op.c].?;
            try m.canonicalizeF64ToGpr(.r2, fp_val, .r1);
        } else {
            try m.loadJsSlot(.r2, op.c);
            try m.branchIfNotNumber(.r2, slow_lbl);
        }

        // arr = regs[op.a]; guard (arr >> 47) == HEADER_ARRAY
        try m.loadJsSlot(.r0, op.a);
        try m.mov64(.r1, .r0);
        try m.shrImm64(.r1, 47);
        try m.cmpImm64(.r1, HEADER_ARRAY);
        try m.branch(.ne, slow_lbl);

        // box = arr & PTR_MASK
        try m.extractHeapPtr(.r0, .r1);

        // guard box.holey == null
        try m.load64(.r1, .r0, arr_holey_off);
        try m.test64(.r1, .r1);
        try m.branch(.ne, slow_lbl);

        // guard box.items.len == op.b and op.b < box.items.capacity
        try m.load64(.r1, .r0, arr_items_len_off);
        try m.cmpImm64(.r1, op.b);
        try m.branch(.ne, slow_lbl);
        try m.load64(.r1, .r0, arr_items_cap_off);
        try m.cmpImm64(.r1, op.b);
        try m.branch(.u_le, slow_lbl);

        // box.items.ptr[op.b] = val; box.items.len = op.b + 1
        try m.load64(.r1, .r0, arr_items_ptr_off);
        try m.store64(.r1, @intCast(@as(usize, op.b) * 8), .r2);
        try m.movImm32(.r1, @as(u32, op.b) + 1);
        try m.store64(.r0, arr_items_len_off, .r1);
        try m.jmp(done_lbl);

        m.bindLabel(slow_lbl);
        if (cached_count > 0) {
            try emitFlushCached(m, cached_regs, cached_count);
        }
        try m.callC(@intFromPtr(jit_common.g_helpers.set_elem_const.?), &.{
            .{ .gpr = abi.REG_REGS },
            .{ .imm32 = op.a },
            .{ .imm32 = op.b },
            .{ .imm32 = op.c },
        }, false);
        if (cached_count > 0) {
            try emitReloadCached(m, cached_regs, cached_count);
        }
        try m.loadZeroExt8Reg(.r0, .r0);
        try m.test64(.r0, .r0);
        try m.branch(.ne, bail_lbl);

        m.bindLabel(done_lbl);
        return;
    }

    const eff_arr = self.prepass.compound_arr_override[idx] orelse (if (op.a < 64) (self.cur_copy_src[op.a] orelse op.a) else op.a);
    const hoisted_slot = hoisted_arrs.find(eff_arr);
    if (hoisted_slot != null and hoisted_arrs.kinds[hoisted_slot.?].isTypedArray()) {
        try self.emitTypedArraySetElem(hoisted_slot.?, op, bail_lbl, next_live_r8_i32);
        return;
    }

    // val = regs[op.c]; guard val < BASE_TAG
    if (op.c < 64 and reg_to_fp[op.c] != null) {
        const fp_val = reg_to_fp[op.c].?;
        try m.canonicalizeF64ToGpr(.r7, fp_val, .r2);
    } else {
        try m.loadJsSlot(.r7, op.c);
        try m.branchIfNotNumber(.r7, bail_lbl);
    }

    if (hoisted_slot != null and hoisted_arrs.dense[hoisted_slot.?]) {
        const h_slot = hoisted_slot.?;
        if (self.live_r8_i32 != null and self.live_r8_i32.? == op.b) {
            try m.mov32(.r1, .r5);
        } else {
            try emitLoadNumToFpr(m, reg_to_fp, op.b, .fp0, bail_lbl);
            try m.truncF64ToI32(.r1, .fp0);
            if (!(op.b < 64 and (self.reg_is_int32[op.b] or self.reg_is_exact_idx[op.b]))) {
                try m.int32ToF64(.fp1, .r1);
                try m.cmpF64(.fp0, .fp1);
                try m.branch(.unordered, bail_lbl);
                try m.branch(.ne, bail_lbl);
            }
            try m.mov32(.r5, .r1);
        }

        const already_in_bounds = (self.known_dense_valid_idx[h_slot] != null and self.known_dense_valid_idx[h_slot].? == op.b);
        if (already_in_bounds) {
            const ptr_reg: Gpr = if (h_slot == 0 and hoisted_arrs.primary_in_regs) blk: {
                break :blk .s0;
            } else blk: {
                try m.load64(.r6, .sp, @intCast(h_slot * 16));
                break :blk .r6;
            };
            try m.loadIndexed64(.r2, ptr_reg, .r1, 0);
            try m.cmp64(.r2, abi.REG_HEAP_BASE);
            try m.branch(.u_ge, bail_lbl);
            try m.storeIndexed64(ptr_reg, .r1, 0, .r7);
            if (op.b < 64) next_live_r8_i32.* = op.b;
            return;
        }

        const grow_lbl = try m.createLabel();
        const helper_lbl = try m.createLabel();
        const done_dense_lbl = try m.createLabel();

        if (h_slot == 0 and hoisted_arrs.primary_in_regs) {
            try m.cmp64(.r1, .s1);
            try m.branch(.u_ge, grow_lbl);
            try m.loadIndexed64(.r2, .s0, .r1, 0);
            try m.cmp64(.r2, abi.REG_HEAP_BASE);
            try m.branch(.u_ge, bail_lbl);
            try m.storeIndexed64(.s0, .r1, 0, .r7);
        } else {
            try m.load64(.r2, .sp, @intCast(h_slot * 16 + 8));
            try m.cmp64(.r1, .r2);
            try m.branch(.u_ge, grow_lbl);
            try m.load64(.r6, .sp, @intCast(h_slot * 16));
            try m.loadIndexed64(.r2, .r6, .r1, 0);
            try m.cmp64(.r2, abi.REG_HEAP_BASE);
            try m.branch(.u_ge, bail_lbl);
            try m.storeIndexed64(.r6, .r1, 0, .r7);
        }
        try m.jmp(done_dense_lbl);

        m.bindLabel(grow_lbl);
        if (self.prepass.compound_arr_override[idx] != null) {
            try m.jmp(bail_lbl);
        } else {
            try m.loadJsSlot(.r0, eff_arr);
            try m.extractHeapPtr(.r0, .r2);
            try m.load64(.r2, .r0, arr_items_len_off);
            try m.cmp64(.r1, .r2);
            try m.branch(.ne, bail_lbl);
            try m.load64(.r8, .r0, arr_items_cap_off);
            try m.cmp64(.r1, .r8);
            try m.branch(.u_ge, helper_lbl);
            try m.load64(.r8, .r0, arr_items_ptr_off);
            try m.storeIndexed64(.r8, .r1, 0, .r7);
            try m.addImm64(.r2, 1);
            try m.store64(.r0, arr_items_len_off, .r2);
            try emitRefreshDenseHoisted(m, hoisted_arrs);
            try m.jmp(done_dense_lbl);

            m.bindLabel(helper_lbl);
            try m.mov64(.r5, .r1);
            try m.mov64(.r6, .r0);
            if (cached_count > 0) try emitFlushCached(m, cached_regs, cached_count);
            if (promoted.count > 0) try emitFlushPromoted(m, promoted);
            try m.callC(@intFromPtr(jit_common.g_helpers.set_elem_holey_or_grow.?), &.{
                .{ .gpr = abi.REG_CTX },
                .{ .gpr = .r6 },
                .{ .gpr = .r5 },
                .{ .gpr = .r7 },
            }, false);
            if (cached_count > 0) try emitReloadCached(m, cached_regs, cached_count);
            if (promoted.count > 0) try emitReloadPromoted(m, promoted);
            try m.loadZeroExt8Reg(.r0, .r0);
            try m.test64(.r0, .r0);
            try m.branch(.ne, bail_lbl);
            try emitRefreshDenseHoisted(m, hoisted_arrs);
            try emitLoadNumToFpr(m, reg_to_fp, op.b, .fp0, bail_lbl);
            try m.truncF64ToI32(.r5, .fp0);
        }

        m.bindLabel(done_dense_lbl);
        if (op.b < 64) {
            self.reg_is_int32[op.b] = true;
            self.reg_is_uint31[op.b] = true;
            self.reg_is_exact_idx[op.b] = true;
            self.known_dense_valid_idx[h_slot] = op.b;
            next_live_r8_i32.* = op.b;
        }
        return;
    }

    if (self.single_hoisted_arr != null and self.single_hoisted_arr.? == eff_arr and self.known_valid_elem_idx != null and self.known_valid_elem_idx.? == op.b) {
        if (self.live_r8_i32 != null and self.live_r8_i32.? == op.b) {
            try m.mov32(.r1, .r5);
        } else {
            try emitLoadNumToFpr(m, reg_to_fp, op.b, .fp0, bail_lbl);
            try m.truncF64ToI32(.r1, .fp0);
        }
        try m.load64(.r8, .s0, arr_items_ptr_off);
        try m.loadIndexed64(.r2, .r8, .r1, 0);
        try m.cmp64(.r2, abi.REG_HEAP_BASE);
        try m.branch(.u_ge, bail_lbl);
        try m.storeIndexed64(.r8, .r1, 0, .r7);
        if (op.b < 64) next_live_r8_i32.* = op.b;
        return;
    }

    const grow_or_holey_lbl = try m.createLabel();
    const helper_lbl = try m.createLabel();
    const done_lbl = try m.createLabel();

    const is_hoisted = (hoisted_slot != null);
    const box_reg: Gpr = if (hoisted_slot) |slot_idx| blk: {
        if (hoisted_arrs.count == 1) break :blk .s0;
        try m.load64(.r6, .sp, @intCast(slot_idx * 16));
        break :blk .r6;
    } else blk: {
        // arr = regs[eff_arr]; guard (arr >> 47) == HEADER_ARRAY
        try m.loadJsSlot(.r0, eff_arr);
        try m.mov64(.r1, .r0);
        try m.shrImm64(.r1, 47);
        try m.cmpImm64(.r1, HEADER_ARRAY);
        try m.branch(.ne, bail_lbl);
        try m.extractHeapPtr(.r0, .r1);
        if (jit_common.g_layout.arr_frozen_off >= 0) {
            try m.loadZeroExt8(.r1, .r0, jit_common.g_layout.arr_frozen_off);
            try m.test64(.r1, .r1);
            try m.branch(.ne, bail_lbl);
        }
        // Preserve *ArrayBox in r6 across emitLoadNumToFpr (which clobbers r0).
        try m.mov64(.r6, .r0);
        break :blk .r6;
    };

    // key = regs[op.b]; guard key < BASE_TAG and exact int32 >= 0
    if (self.live_r8_i32 != null and self.live_r8_i32.? == op.b) {
        try m.mov32(.r1, .r5);
    } else {
        try emitLoadNumToFpr(m, reg_to_fp, op.b, .fp0, bail_lbl);
        try m.truncF64ToI32(.r1, .fp0);
        if (!(op.b < 64 and (self.reg_is_int32[op.b] or self.reg_is_exact_idx[op.b]))) {
            try m.int32ToF64(.fp1, .r1);
            try m.cmpF64(.fp0, .fp1);
            try m.branch(.unordered, bail_lbl);
            try m.branch(.ne, bail_lbl);
        }
        try m.mov32(.r5, .r1);
    }
    if (!(op.b < 64 and self.reg_is_uint31[op.b])) {
        try m.mov64(.r2, .r1);
        try m.shrImm64(.r2, 31);
        try m.test64(.r2, .r2);
        try m.branch(.ne, bail_lbl);
    }

    // len = box.items.len
    try m.load64(.r2, box_reg, arr_items_len_off);
    try m.cmp64(.r1, .r2);
    try m.branch(.u_ge, grow_or_holey_lbl);

    // Overwrite: idx < len
    if (!is_hoisted) {
        const non_hoisted_dense = try m.createLabel();
        try m.load64(.r2, box_reg, arr_holey_off);
        try m.test64(.r2, .r2);
        try m.branch(.eq, non_hoisted_dense);
        try m.jmp(helper_lbl);
        m.bindLabel(non_hoisted_dense);
    }
    try m.load64(.r8, box_reg, arr_items_ptr_off);
    try m.loadIndexed64(.r2, .r8, .r1, 0);
    try m.cmp64(.r2, abi.REG_HEAP_BASE);
    try m.branch(.u_ge, bail_lbl);
    try m.storeIndexed64(.r8, .r1, 0, .r7);
    // If hoisted array has holey state, clear hole bit in hole_mask
    if (is_hoisted) {
        try m.load64(.r2, box_reg, arr_holey_off);
        try m.test64(.r2, .r2);
        try m.branch(.eq, done_lbl);
        try m.loadZeroExt8(.r0, .r2, h_is_holey_off);
        try m.test64(.r0, .r0);
        try m.branch(.eq, done_lbl);
        try m.mov64(.r0, .r1);
        try m.shrImm64(.r0, 6);
        try m.load64(.r8, .r2, h_mask_len_off);
        try m.cmp64(.r0, .r8);
        try m.branch(.u_ge, done_lbl);
        try m.load64(.r8, .r2, h_mask_ptr_off);
        try m.loadIndexed64(.r2, .r8, .r0, 0);
        try m.btr64(.r2, .r1);
        try m.storeIndexed64(.r8, .r0, 0, .r2);
    }
    try m.jmp(done_lbl);

    // idx >= len: inline append if dense and within capacity, else helper
    m.bindLabel(grow_or_holey_lbl);
    try m.cmp64(.r1, .r2);
    try m.branch(.ne, helper_lbl);
    try m.load64(.r0, box_reg, arr_holey_off);
    try m.test64(.r0, .r0);
    try m.branch(.ne, helper_lbl);
    try m.load64(.r8, box_reg, arr_items_cap_off);
    try m.cmp64(.r1, .r8);
    try m.branch(.u_ge, helper_lbl);
    try m.load64(.r8, box_reg, arr_items_ptr_off);
    try m.storeIndexed64(.r8, .r1, 0, .r7);
    try m.addImm64(.r2, 1);
    try m.store64(box_reg, arr_items_len_off, .r2);
    try m.jmp(done_lbl);

    m.bindLabel(helper_lbl);
    try m.mov64(.r5, .r1); // save idx across flush (which clobbers r1/r2)
    if (cached_count > 0) {
        try emitFlushCached(m, cached_regs, cached_count);
    }
    if (promoted.count > 0) {
        try emitFlushPromoted(m, promoted);
    }
    try m.callC(@intFromPtr(jit_common.g_helpers.set_elem_holey_or_grow.?), &.{
        .{ .gpr = abi.REG_CTX },
        .{ .gpr = box_reg },
        .{ .gpr = .r5 },
        .{ .gpr = .r7 },
    }, false);
    if (cached_count > 0) {
        try emitReloadCached(m, cached_regs, cached_count);
    }
    if (promoted.count > 0) {
        try emitReloadPromoted(m, promoted);
    }
    try m.loadZeroExt8Reg(.r0, .r0);
    try m.test64(.r0, .r0);
    try m.branch(.ne, bail_lbl);

    m.bindLabel(done_lbl);
}

pub noinline fn emitFusedIdxDeltaGetElem(
    self: *OsrCompiler,
    ip: usize,
    op: codeblock.Op,
    signed_delta: i32,
    bail_lbl: Label,
    next_live_r8_i32: *?u8,
) !void {
    const m = self.m;
    const reg_to_fp = &self.analysis.reg_to_fp;
    const hoisted_arrs = &self.analysis.hoisted_arrs;
    const get_op = self.block.ops[ip + 1];
    const h_slot = hoisted_arrs.find(get_op.b).?;

    if (self.live_r8_i32 != null and self.live_r8_i32.? == op.b) {
        // r5 (32-bit) already holds validated exact i32 of op.b
    } else {
        try emitLoadNumToFpr(m, reg_to_fp, op.b, .fp0, bail_lbl);
        try m.truncF64ToI32(.r1, .fp0);
        if (!(op.b < 64 and self.reg_is_int32[op.b])) {
            try m.int32ToF64(.fp1, .r1);
            try m.cmpF64(.fp0, .fp1);
            try m.branch(.unordered, bail_lbl);
            try m.branch(.ne, bail_lbl);
        }
        try m.mov32(.r5, .r1);
    }
    try m.mov32(.r1, .r5);
    if (signed_delta > 0) {
        try m.addImm32(.r1, signed_delta);
        try m.branch(.overflow, bail_lbl);
    } else if (signed_delta < 0) {
        try m.subImm32(.r1, -signed_delta);
        try m.branch(.overflow, bail_lbl);
    }

    const f_kind = hoisted_arrs.kinds[h_slot];
    if (f_kind.isTypedArray()) {
        if (h_slot == 0 and hoisted_arrs.primary_in_regs) {
            try m.cmp64(.r1, .s1);
            try m.branch(.u_ge, bail_lbl);
            try self.emitTypedArrayLoadAtR1(f_kind, .s0, get_op.a, bail_lbl, next_live_r8_i32, op.b);
        } else {
            try m.load64(.r2, .sp, @intCast(h_slot * 16 + 8));
            try m.cmp64(.r1, .r2);
            try m.branch(.u_ge, bail_lbl);
            try m.load64(.r6, .sp, @intCast(h_slot * 16));
            try self.emitTypedArrayLoadAtR1(f_kind, .r6, get_op.a, bail_lbl, next_live_r8_i32, op.b);
        }
        if (op.b < 64 and get_op.a != op.b) {
            self.reg_is_int32[op.b] = true;
            self.reg_is_exact_idx[op.b] = true;
        }
        self.skip_ops_remaining = 1;
        return;
    }

    if (h_slot == 0 and hoisted_arrs.primary_in_regs) {
        try m.cmp64(.r1, .s1);
        try m.branch(.u_ge, bail_lbl);
        try m.loadIndexed64(.r0, .s0, .r1, 0);
    } else {
        try m.load64(.r2, .sp, @intCast(h_slot * 16 + 8));
        try m.cmp64(.r1, .r2);
        try m.branch(.u_ge, bail_lbl);
        try m.load64(.r6, .sp, @intCast(h_slot * 16));
        try m.loadIndexed64(.r0, .r6, .r1, 0);
    }

    try m.branchIfNotNumber(.r0, bail_lbl);
    if (get_op.a < 64 and reg_to_fp[get_op.a] != null) {
        try m.bitcastGprToFpr(reg_to_fp[get_op.a].?, .r0);
    } else {
        try m.mov64(.r2, .r0);
        try emitReleaseHeapIfRefGt1(m, get_op.a, bail_lbl);
        try m.storeJsSlot(get_op.a, .r2);
    }

    if (op.b < 64 and get_op.a != op.b) {
        self.reg_is_int32[op.b] = true;
        self.reg_is_exact_idx[op.b] = true;
        next_live_r8_i32.* = op.b;
    }
    self.skip_ops_remaining = 1;
}

pub noinline fn emitArithAndMod(
    self: *OsrCompiler,
    idx: usize,
    ip: usize,
    op: codeblock.Op,
    bail_lbl: Label,
    next_live_r8_i32: *?u8,
) !void {
    const m = self.m;
    const reg_to_fp = &self.analysis.reg_to_fp;
    switch (op.opcode) {
        .add, .add_num, .sub_num, .mul_num => {
            if (op.opcode == .mul_num and self.prepass.exact_int_mul_at[idx]) {
                const b_i32 = (op.b < 64 and self.reg_is_int32[op.b]);
                const c_i32 = (op.c < 64 and self.reg_is_int32[op.c]);
                if (b_i32 and c_i32) {
                    const lhs_in_r8 = (self.live_r8_i32 != null and self.live_r8_i32.? == op.b);
                    const rhs_in_r8 = (self.live_r8_i32 != null and self.live_r8_i32.? == op.c);
                    if (lhs_in_r8) {
                        try m.mov32(.r0, .r5);
                    } else {
                        try self.loadNumToFpr(op.b, .fp0, bail_lbl);
                        try m.truncF64ToI32(.r0, .fp0);
                    }
                    if (op.c < 64 and self.known_f64[op.c] != null and asExactInt32(self.known_f64[op.c].?) != null and asExactInt32(self.known_f64[op.c].?).? > 0) {
                        const c_imm = asExactInt32(self.known_f64[op.c].?).?;
                        try m.imulImm32(.r0, .r0, c_imm);
                    } else if (rhs_in_r8) {
                        try m.imul32(.r0, .r5);
                    } else {
                        try m.mov32(.r1, .r0);
                        try self.loadNumToFpr(op.c, .fp1, bail_lbl);
                        try m.mov32(.r0, .r1);
                        try m.truncF64ToI32(.r1, .fp1);
                        try m.imul32(.r0, .r1);
                    }
                    try m.mov32(.r5, .r0);
                    if (self.prepass.elided_mul_f64_store[idx]) {
                        if (op.a < 64) next_live_r8_i32.* = op.a;
                        return;
                    }
                    try m.int32ToF64(.fp0, .r0);
                    try self.storeFprToNum(op.a, .fp0, bail_lbl);
                    if (op.a < 64) next_live_r8_i32.* = op.a;
                    return;
                }
            }
            if (op.a < 64 and reg_to_fp[op.a] != null and op.a == op.b) {
                const fp_a = reg_to_fp[op.a].?;
                try self.loadNumToFpr(op.c, .fp1, bail_lbl);
                switch (op.opcode) {
                    .add, .add_num => try m.addF64(fp_a, .fp1),
                    .sub_num => try m.subF64(fp_a, .fp1),
                    .mul_num => try m.mulF64(fp_a, .fp1),
                    else => unreachable,
                }
                if (self.live_xmm3_reg != null and self.live_xmm3_reg.? != op.a) self.next_live_xmm3 = self.live_xmm3_reg;
            } else {
                try self.loadNumToFpr(op.b, .fp0, bail_lbl);
                try self.loadNumToFpr(op.c, .fp1, bail_lbl);
                switch (op.opcode) {
                    .add, .add_num => try m.addF64(.fp0, .fp1),
                    .sub_num => try m.subF64(.fp0, .fp1),
                    .mul_num => try m.mulF64(.fp0, .fp1),
                    else => unreachable,
                }
                try self.storeFprToNum(op.a, .fp0, bail_lbl);
            }
            if (self.live_r8_i32 != null and self.live_r8_i32.? != op.a) next_live_r8_i32.* = self.live_r8_i32;
        },
        .add_local_const, .sub_local_const => {
            if (self.prepass.fused_idx_delta[idx]) |signed_delta| {
                try self.emitFusedIdxDeltaGetElem(ip, op, signed_delta, bail_lbl, next_live_r8_i32);
                return;
            }

            const c_bits = JSValue.fromNumber(self.block.constants[op.c].number).bits;
            if (op.a < 64 and reg_to_fp[op.a] != null and op.a == op.b) {
                const fp_k = reg_to_fp[op.a].?;
                try m.movImm64(.r1, c_bits);
                try m.bitcastGprToFpr(.fp0, .r1);
                if (op.opcode == .add_local_const) {
                    try m.addF64(fp_k, .fp0);
                } else {
                    try m.subF64(fp_k, .fp0);
                }
                if (self.live_xmm3_reg != null and self.live_xmm3_reg.? != op.a) self.next_live_xmm3 = self.live_xmm3_reg;
            } else {
                try self.loadNumToFpr(op.b, .fp0, bail_lbl);
                try m.movImm64(.r1, c_bits);
                try m.bitcastGprToFpr(.fp1, .r1);
                if (op.opcode == .add_local_const) {
                    try m.addF64(.fp0, .fp1);
                } else {
                    try m.subF64(.fp0, .fp1);
                }
                try self.storeFprToNum(op.a, .fp0, bail_lbl);
            }
            if (self.live_r8_i32 != null and self.live_r8_i32.? != op.a) next_live_r8_i32.* = self.live_r8_i32;
        },
        .div_num => {
            try self.loadNumToFpr(op.b, .fp0, bail_lbl);
            const maybe_recip: ?u64 = if (op.c < 64 and self.known_f64[op.c] != null)
                asPowerOfTwoReciprocal(self.known_f64[op.c].?)
            else
                null;
            if (maybe_recip) |recip_bits| {
                try m.movImm64(.r1, recip_bits);
                try m.bitcastGprToFpr(.fp1, .r1);
                try m.mulF64(.fp0, .fp1);
            } else {
                try self.loadNumToFpr(op.c, .fp1, bail_lbl);
                try m.divF64(.fp0, .fp1);
            }
            try self.storeFprToNum(op.a, .fp0, bail_lbl);
            if (self.live_r8_i32 != null and self.live_r8_i32.? != op.a) next_live_r8_i32.* = self.live_r8_i32;
        },
        .mod_num => {
            try self.loadNumToFpr(op.b, .fp0, bail_lbl);
            const maybe_rhs_u53: ?u64 = if (op.c < 64 and self.known_f64[op.c] != null)
                asExactPosUint53(self.known_f64[op.c].?)
            else
                null;
            if (maybe_rhs_u53 == null) {
                try self.loadNumToFpr(op.c, .fp1, bail_lbl);
            }
            // lhs: positive exact integer in [0, 2^53 - 1] (also rejects -0.0)
            try m.bitcastFprToGpr(.r0, .fp0);
            try m.mov64(.r2, .r0);
            try m.shrImm64(.r2, 63);
            try m.test64(.r2, .r2);
            try m.branch(.ne, bail_lbl);
            try m.truncF64ToI64(.r0, .fp0);
            try m.mov64(.r2, .r0);
            try m.shrImm64(.r2, 53);
            try m.test64(.r2, .r2);
            try m.branch(.ne, bail_lbl);
            try m.int64ToF64(.fp2, .r0);
            try m.cmpF64(.fp0, .fp2);
            try m.branch(.unordered, bail_lbl);
            try m.branch(.ne, bail_lbl);

            if (maybe_rhs_u53) |rhs_u| {
                if (std.math.isPowerOfTwo(rhs_u)) {
                    try m.movImm64(.r2, rhs_u - 1);
                    try m.and64(.r2, .r0);
                    try m.int64ToF64(.fp0, .r2);
                    try self.storeFprToNum(op.a, .fp0, bail_lbl);
                    return;
                }
                try m.movImm64(.r1, rhs_u);
            } else {
                // rhs: strictly positive exact integer in [1, 2^53 - 1]
                try m.bitcastFprToGpr(.r1, .fp1);
                try m.mov64(.r2, .r1);
                try m.shrImm64(.r2, 63);
                try m.test64(.r2, .r2);
                try m.branch(.ne, bail_lbl);
                try m.truncF64ToI64(.r1, .fp1);
                try m.mov64(.r2, .r1);
                try m.shrImm64(.r2, 53);
                try m.test64(.r2, .r2);
                try m.branch(.ne, bail_lbl);
                try m.test64(.r1, .r1);
                try m.branch(.eq, bail_lbl);
                try m.int64ToF64(.fp2, .r1);
                try m.cmpF64(.fp1, .fp2);
                try m.branch(.unordered, bail_lbl);
                try m.branch(.ne, bail_lbl);
            }

            try m.udiv64(.r1);
            try m.int64ToF64(.fp0, .r2);
            try self.storeFprToNum(op.a, .fp0, bail_lbl);
        },
        .neg => {
            try self.loadNumToFpr(op.b, .fp0, bail_lbl);
            try m.bitcastFprToGpr(.r0, .fp0);
            try m.movImm64(.r1, 0x8000_0000_0000_0000);
            try m.xor64(.r0, .r1);
            try m.bitcastGprToFpr(.fp0, .r0);
            try self.storeFprToNum(op.a, .fp0, bail_lbl);
            if (self.live_r8_i32 != null and self.live_r8_i32.? != op.a) next_live_r8_i32.* = self.live_r8_i32;
        },
        else => unreachable,
    }
}

pub noinline fn emitBitwiseOp(
    self: *OsrCompiler,
    idx: usize,
    op: codeblock.Op,
    bail_lbl: Label,
    next_live_r8_i32: *?u8,
) !void {
    const m = self.m;
    const reg_to_fp = &self.analysis.reg_to_fp;
    const cached_regs = &self.analysis.cached_regs;
    const cached_count = self.analysis.cached_count;
    const promoted = &self.analysis.promoted;

    if (op.opcode == .not_bits) {
        const slow_lbl = try m.createLabel();
        const done_lbl = try m.createLabel();
        if (self.live_r8_i32 != null and self.live_r8_i32.? == op.b) {
            try m.mov32(.r0, .r5);
        } else if (op.b < 64 and self.reg_is_int32[op.b]) {
            try emitLoadNumToFpr(m, reg_to_fp, op.b, .fp0, bail_lbl);
            try m.truncF64ToI32(.r0, .fp0);
        } else {
            try emitLoadNumToFpr(m, reg_to_fp, op.b, .fp0, bail_lbl);
            try m.truncF64ToI64(.r0, .fp0);
            try m.movImm64(.r2, 0x8000_0000_0000_0000);
            try m.cmp64(.r0, .r2);
            try m.branch(.eq, slow_lbl);
        }
        try m.not32(.r0);
        try m.mov32(.r5, .r0);
        try m.int32ToF64(.fp0, .r0);
        try emitStoreFprToNum(m, reg_to_fp, op.a, .fp0, bail_lbl);
        try m.jmp(done_lbl);

        m.bindLabel(slow_lbl);
        if (cached_count > 0) {
            try emitFlushCached(m, cached_regs, cached_count);
        }
        if (promoted.count > 0) {
            try emitFlushPromoted(m, promoted);
        }
        try m.callC(@intFromPtr(jit_common.g_helpers.bitwise.?), &.{
            .{ .gpr = abi.REG_REGS },
            .{ .imm32 = op.a },
            .{ .imm32 = op.b },
            .{ .imm32 = op.b },
            .{ .imm32 = 6 },
        }, false);
        if (cached_count > 0) {
            try emitReloadCached(m, cached_regs, cached_count);
        }
        if (promoted.count > 0) {
            try emitReloadPromoted(m, promoted);
        }
        if (self.cached_obj_ptrs[0] != null) try m.zero32(.r7);
        if (self.cached_obj_ptrs[1] != null) try m.zero32(.r8);
        try m.loadZeroExt8Reg(.r0, .r0);
        try m.test64(.r0, .r0);
        try m.branch(.ne, bail_lbl);
        try emitLoadNumToFpr(m, reg_to_fp, op.a, .fp0, bail_lbl);
        try m.truncF64ToI32(.r5, .fp0);
        m.bindLabel(done_lbl);
        if (op.a < 64) next_live_r8_i32.* = op.a;
        return;
    }

    const slow_lbl = try m.createLabel();
    const done_lbl = try m.createLabel();
    const maybe_rhs_i32: ?i32 = if (op.c < 64 and self.known_f64[op.c] != null)
        asExactInt32(self.known_f64[op.c].?)
    else
        null;

    const lhs_in_r8 = (self.live_r8_i32 != null and self.live_r8_i32.? == op.b);
    const rhs_in_r8 = (maybe_rhs_i32 == null and self.live_r8_i32 != null and self.live_r8_i32.? == op.c);

    if (!lhs_in_r8) {
        try emitLoadNumToFpr(m, reg_to_fp, op.b, .fp0, bail_lbl);
    }
    if (maybe_rhs_i32 == null and !rhs_in_r8) {
        try emitLoadNumToFpr(m, reg_to_fp, op.c, .fp1, bail_lbl);
    }

    if (lhs_in_r8) {
        try m.mov32(.r0, .r5);
    } else if (op.b < 64 and self.reg_is_int32[op.b]) {
        try m.truncF64ToI32(.r0, .fp0);
    } else {
        try m.truncF64ToI64(.r0, .fp0);
        try m.movImm64(.r2, 0x8000_0000_0000_0000);
        try m.cmp64(.r0, .r2);
        try m.branch(.eq, slow_lbl);
    }

    const result_fits_i32 = if (op.opcode != .ushr)
        true
    else if (maybe_rhs_i32) |ri|
        ((@as(u32, @bitCast(ri)) & 31) >= 1)
    else
        false;

    if (maybe_rhs_i32) |rhs_i32| {
        switch (op.opcode) {
            .and_bits => {
                try m.andImm32(.r0, rhs_i32);
                try m.mov32(.r5, .r0);
                try m.int32ToF64(.fp0, .r0);
            },
            .or_bits => {
                if (rhs_i32 != 0) try m.orImm32(.r0, rhs_i32);
                try m.mov32(.r5, .r0);
                try m.int32ToF64(.fp0, .r0);
            },
            .xor_bits => {
                if (rhs_i32 != 0) try m.xorImm32(.r0, rhs_i32);
                try m.mov32(.r5, .r0);
                try m.int32ToF64(.fp0, .r0);
            },
            .shl => {
                const sh_amt: u8 = @intCast(@as(u32, @bitCast(rhs_i32)) & 31);
                if (sh_amt != 0) try m.shlImm32(.r0, sh_amt);
                try m.mov32(.r5, .r0);
                try m.int32ToF64(.fp0, .r0);
            },
            .shr => {
                const sh_amt: u8 = @intCast(@as(u32, @bitCast(rhs_i32)) & 31);
                if (sh_amt != 0) try m.sarImm32(.r0, sh_amt);
                try m.mov32(.r5, .r0);
                try m.int32ToF64(.fp0, .r0);
            },
            .ushr => {
                const sh_amt: u8 = @intCast(@as(u32, @bitCast(rhs_i32)) & 31);
                if (sh_amt != 0) {
                    try m.shrImm32(.r0, sh_amt);
                    try m.mov32(.r5, .r0);
                } else {
                    try m.mov32(.r0, .r0);
                }
                try m.int64ToF64(.fp0, .r0);
            },
            else => unreachable,
        }
    } else {
        if (rhs_in_r8) {
            try m.mov32(.r1, .r5);
        } else if (op.c < 64 and self.reg_is_int32[op.c]) {
            try m.truncF64ToI32(.r1, .fp1);
        } else {
            try m.truncF64ToI64(.r1, .fp1);
            try m.movImm64(.r2, 0x8000_0000_0000_0000);
            try m.cmp64(.r1, .r2);
            try m.branch(.eq, slow_lbl);
        }
        switch (op.opcode) {
            .and_bits => {
                try m.and32(.r0, .r1);
                try m.mov32(.r5, .r0);
                try m.int32ToF64(.fp0, .r0);
            },
            .or_bits => {
                try m.or32(.r0, .r1);
                try m.mov32(.r5, .r0);
                try m.int32ToF64(.fp0, .r0);
            },
            .xor_bits => {
                try m.xor32(.r0, .r1);
                try m.mov32(.r5, .r0);
                try m.int32ToF64(.fp0, .r0);
            },
            .shl => {
                try m.shl32ByR1(.r0);
                try m.mov32(.r5, .r0);
                try m.int32ToF64(.fp0, .r0);
            },
            .shr => {
                try m.sar32ByR1(.r0);
                try m.mov32(.r5, .r0);
                try m.int32ToF64(.fp0, .r0);
            },
            .ushr => {
                try m.shr32ByR1(.r0);
                try m.int64ToF64(.fp0, .r0);
            },
            else => unreachable,
        }
    }
    try emitStoreFprToNum(m, reg_to_fp, op.a, .fp0, bail_lbl);
    try m.jmp(done_lbl);

    m.bindLabel(slow_lbl);
    if (self.elided_consts[idx]) |ec| {
        try m.movImm64(.r0, ec.bits);
        if (ec.reg < 64 and reg_to_fp[ec.reg] != null) {
            try m.bitcastGprToFpr(reg_to_fp[ec.reg].?, .r0);
        } else {
            try m.storeJsSlot(ec.reg, .r0);
        }
    }
    if (cached_count > 0) {
        try emitFlushCached(m, cached_regs, cached_count);
    }
    if (promoted.count > 0) {
        try emitFlushPromoted(m, promoted);
    }
    const kind_u32: u32 = switch (op.opcode) {
        .and_bits => 0,
        .or_bits => 1,
        .xor_bits => 2,
        .shl => 3,
        .shr => 4,
        .ushr => 5,
        else => unreachable,
    };
    try m.callC(@intFromPtr(jit_common.g_helpers.bitwise.?), &.{
        .{ .gpr = abi.REG_REGS },
        .{ .imm32 = op.a },
        .{ .imm32 = op.b },
        .{ .imm32 = op.c },
        .{ .imm32 = kind_u32 },
    }, false);
    if (cached_count > 0) {
        try emitReloadCached(m, cached_regs, cached_count);
    }
    if (promoted.count > 0) {
        try emitReloadPromoted(m, promoted);
    }
    if (self.cached_obj_ptrs[0] != null) try m.zero32(.r7);
    if (self.cached_obj_ptrs[1] != null) try m.zero32(.r8);
    try m.loadZeroExt8Reg(.r0, .r0);
    try m.test64(.r0, .r0);
    try m.branch(.ne, bail_lbl);
    if (result_fits_i32) {
        try emitLoadNumToFpr(m, reg_to_fp, op.a, .fp0, bail_lbl);
        try m.truncF64ToI32(.r5, .fp0);
    }
    m.bindLabel(done_lbl);
    if (result_fits_i32 and op.a < 64) next_live_r8_i32.* = op.a;
}
