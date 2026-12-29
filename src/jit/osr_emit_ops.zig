//! OsrCompiler methods: comparisons, property ICs, calls, loop and exits.

const std = @import("jit_common.zig").std;
const jit_common = @import("jit_common.zig");
const JSValue = jit_common.JSValue;
const codeblock = jit_common.codeblock;
const abi = @import("abi.zig");
const masm = @import("jit_common.zig").masm;
const Masm = @import("jit_common.zig").Masm;
const Gpr = @import("jit_common.zig").Gpr;
const Fpr = @import("jit_common.zig").Fpr;
const Label = @import("jit_common.zig").Label;
const HEADER_FUNCTION = @import("jit_common.zig").HEADER_FUNCTION;
const HEADER_ARRAY = @import("jit_common.zig").HEADER_ARRAY;
const HEADER_OBJECT = @import("jit_common.zig").HEADER_OBJECT;
const HEADER_STRING = @import("jit_common.zig").HEADER_STRING;
const ctx_frame_ptr_offset = @import("jit_common.zig").ctx_frame_ptr_offset;
const ctx_jit_rt_off = @import("jit_common.zig").ctx_jit_rt_off;
const ctx_global_ver_ptr_off = @import("jit_common.zig").ctx_global_ver_ptr_off;
const ctx_env_struct_ver_ptr_off = @import("jit_common.zig").ctx_env_struct_ver_ptr_off;
const ctx_global_obj_offset = @import("jit_common.zig").ctx_global_obj_offset;
const ctx_object_proto_ptr_off = @import("jit_common.zig").ctx_object_proto_ptr_off;
const ctx_has_host_destroy_off = @import("jit_common.zig").ctx_has_host_destroy_off;
const jitMathRound = @import("jit_common.zig").jitMathRound;
const osr_ic_shape_off = @import("jit_common.zig").osr_ic_shape_off;
const osr_ic_slot_off = @import("jit_common.zig").osr_ic_slot_off;
const osr_ic_slot_byte_off = @import("jit_common.zig").osr_ic_slot_byte_off;
const osr_ic_next_shape_off = @import("jit_common.zig").osr_ic_next_shape_off;
const osr_ic_cached_shape_off = @import("jit_common.zig").osr_ic_cached_shape_off;
const constantName = @import("jit_common.zig").constantName;
const emitCmpToBool = @import("jit_common.zig").emitCmpToBool;
const emitCondJump = @import("jit_common.zig").emitCondJump;
const emitSharedOp = @import("jit_common.zig").emitSharedOp;
const isMathSqrtCall = @import("osr_analysis.zig").isMathSqrtCall;
const isMathImulCall = @import("osr_analysis.zig").isMathImulCall;
const isMathIntrinsicCall = @import("osr_analysis.zig").isMathIntrinsicCall;
const classifyMathIntrinsicCall = @import("osr_analysis.zig").classifyMathIntrinsicCall;
const MAX_INLINED_CALLEE_OPS = @import("osr_analysis.zig").MAX_INLINED_CALLEE_OPS;
const MAX_INLINED_CALLEE_REGS = @import("osr_analysis.zig").MAX_INLINED_CALLEE_REGS;
const asExactInt32 = @import("osr_emit.zig").asExactInt32;
const asExactPosUint53 = @import("osr_emit.zig").asExactPosUint53;
const emitFlushPromoted = @import("osr_emit.zig").emitFlushPromoted;
const emitReloadPromoted = @import("osr_emit.zig").emitReloadPromoted;
const emitFlushCached = @import("osr_emit.zig").emitFlushCached;
const emitReloadCached = @import("osr_emit.zig").emitReloadCached;
const emitReleaseHeapIfRefGt1 = @import("osr_emit.zig").emitReleaseHeapIfRefGt1;
const emitStoreSlotValOrSlow = @import("osr_emit.zig").emitStoreSlotValOrSlow;
const isNextOpNumericConsumer = @import("osr_emit.zig").isNextOpNumericConsumer;
const emitStoreFprToNum = @import("osr_emit.zig").emitStoreFprToNum;
const emitFusedCmpBranch = @import("osr_emit.zig").emitFusedCmpBranch;
const OsrCompiler = @import("osr_emit.zig").OsrCompiler;

pub noinline fn emitComparisonOrBranch(
    self: *OsrCompiler,
    idx: usize,
    ip: usize,
    op: codeblock.Op,
    bail_lbl: Label,
) !void {
    const m = self.m;
    const reg_to_fp = &self.analysis.reg_to_fp;
    switch (op.opcode) {
        .jump_if_false, .jump_if_true => {
            const target_pc = (@as(usize, op.b) << 8) | op.c;
            const target_lbl = try self.resolveJumpTarget(target_pc);
            try emitCondJump(m, op.opcode == .jump_if_true, op.a, target_lbl, bail_lbl);
        },
        .jeq_local_const_false,
        .jlt_local_const_false,
        .jle_local_const_false,
        .jgt_local_const_false,
        .jge_local_const_false,
        => {
            const c_bits = JSValue.fromNumber(self.block.constants[op.b].number).bits;
            const target_pc = ip + @as(usize, op.c);
            const target_lbl = try self.resolveJumpTarget(target_pc);

            const fp_src: Fpr = if (op.a < 64 and reg_to_fp[op.a] != null)
                reg_to_fp[op.a].?
            else blk: {
                try self.loadNumToFpr(op.a, .fp0, bail_lbl);
                break :blk .fp0;
            };

            try m.movImm64(.r1, c_bits);
            try m.bitcastGprToFpr(.fp1, .r1);
            switch (op.opcode) {
                .jeq_local_const_false => {
                    try m.cmpF64(fp_src, .fp1);
                    try m.branch(.unordered, target_lbl);
                    try m.branch(.ne, target_lbl);
                },
                .jlt_local_const_false => {
                    try m.cmpF64(.fp1, fp_src);
                    try m.branch(.u_le, target_lbl);
                },
                .jle_local_const_false => {
                    try m.cmpF64(.fp1, fp_src);
                    try m.branch(.u_lt, target_lbl);
                },
                .jgt_local_const_false => {
                    try m.cmpF64(fp_src, .fp1);
                    try m.branch(.u_le, target_lbl);
                },
                .jge_local_const_false => {
                    try m.cmpF64(fp_src, .fp1);
                    try m.branch(.u_lt, target_lbl);
                },
                else => unreachable,
            }
        },
        .lt_num, .gt_num, .le_num, .ge_num, .eq, .ne, .loose_eq, .loose_ne => {
            try self.loadNumToFpr(op.b, .fp0, bail_lbl);
            try self.loadNumToFpr(op.c, .fp1, bail_lbl);
            if (self.prepass.fused_cmps[idx]) |fc| {
                const target_lbl = try self.resolveJumpTarget(fc.target_pc);
                try emitFusedCmpBranch(m, op.opcode, fc.jump_if_true, target_lbl);
                self.skip_ops_remaining = fc.skip_ops;
            } else {
                try emitReleaseHeapIfRefGt1(m, op.a, bail_lbl);
                try emitCmpToBool(m, op.opcode);
                try m.storeJsSlot(op.a, .r0);
            }
        },
        .lt_local_const, .gt_local_const, .le_local_const, .ge_local_const, .eq_local_const => {
            const c_bits = JSValue.fromNumber(self.block.constants[op.c].number).bits;
            try self.loadNumToFpr(op.b, .fp0, bail_lbl);
            try m.movImm64(.r1, c_bits);
            try m.bitcastGprToFpr(.fp1, .r1);
            if (self.prepass.fused_cmps[idx]) |fc| {
                const target_lbl = try self.resolveJumpTarget(fc.target_pc);
                try emitFusedCmpBranch(m, op.opcode, fc.jump_if_true, target_lbl);
                self.skip_ops_remaining = fc.skip_ops;
            } else {
                try emitReleaseHeapIfRefGt1(m, op.a, bail_lbl);
                try emitCmpToBool(m, op.opcode);
                try m.storeJsSlot(op.a, .r0);
            }
        },
        .jump => {
            const target_pc = (@as(usize, op.b) << 8) | op.c;
            if (target_pc >= self.start_ip and target_pc <= self.end_ip) {
                try m.jmp(self.op_labels[target_pc - self.start_ip]);
            } else {
                try m.movImm32(.r0, @intCast(target_pc));
                if (self.has_flush) {
                    try m.jmp(self.flush_and_exit);
                } else {
                    try m.jmp(self.osr_epilogue);
                }
            }
        },
        else => unreachable,
    }
}

pub noinline fn emitSetObjectProp(
    self: *OsrCompiler,
    ip: usize,
    op: codeblock.Op,
    bail_lbl: Label,
) !void {
    const m = self.m;
    const block = self.block;
    const reg_to_fp = &self.analysis.reg_to_fp;
    const cached_regs = &self.analysis.cached_regs;
    const cached_count = self.analysis.cached_count;
    const promoted = &self.analysis.promoted;

    if (op.opcode == .new_object) {
        const slow_lbl = try m.createLabel();
        const check_loop_lbl = try m.createLabel();
        const clear_loop_lbl = try m.createLabel();
        const done_lbl = try m.createLabel();

        try m.loadJsSlot(.r0, op.a);
        try m.mov64(.r1, .r0);
        try m.shrImm64(.r1, 47);
        try m.cmpImm64(.r1, @intCast(HEADER_OBJECT));
        try m.branch(.ne, slow_lbl);

        try m.extractHeapPtr(.r0, .r1);
        try m.load64(.r1, .r0, jit_common.obj_rc_off);
        try m.cmpImm64(.r1, 1);
        try m.branch(.ne, slow_lbl);

        // Guard: skip inline recycle when host_box_destroy_fn hook is active.
        try m.loadZeroExt8(.r1, abi.REG_CTX, ctx_has_host_destroy_off);
        try m.test64(.r1, .r1);
        try m.branch(.ne, slow_lbl);

        // Guard: obj.native_external == null (z-object v0.2.4).
        try m.load64(.r1, .r0, jit_common.zobj_native_external_offset);
        try m.test64(.r1, .r1);
        try m.branch(.ne, slow_lbl);

        // Guard: obj.prototype == Object.prototype (never recycle wrappers/subtypes).
        try m.load64(.r1, .r0, jit_common.zobj_prototype_offset);
        try m.load64(.r2, abi.REG_CTX, ctx_object_proto_ptr_off);
        try m.cmp64(.r1, .r2);
        try m.branch(.ne, slow_lbl);

        try m.loadZeroExt16(.r1, .r0, jit_common.zobj_cached_len_offset);
        try m.test64(.r1, .r1);
        try m.branch(.ne, slow_lbl);

        try m.loadZeroExt8(.r1, .r0, jit_common.zobj_is_frozen_offset);
        try m.test64(.r1, .r1);
        try m.branch(.ne, slow_lbl);

        try m.loadZeroExt8(.r1, .r0, jit_common.zobj_is_sealed_offset);
        try m.test64(.r1, .r1);
        try m.branch(.ne, slow_lbl);

        try m.loadZeroExt8(.r1, .r0, jit_common.zobj_is_extensible_offset);
        try m.test64(.r1, .r1);
        try m.branch(.eq, slow_lbl);

        try m.loadZeroExt8(.r1, .r0, jit_common.zobj_is_error_data_offset);
        try m.test64(.r1, .r1);
        try m.branch(.ne, slow_lbl);

        try m.load32(.r1, .r0, jit_common.zobj_shape_id_offset);
        try m.cmpImm32(.r1, 1);
        try m.branch(.u_le, slow_lbl);
        try m.shrImm64(.r1, 31);
        try m.test64(.r1, .r1);
        try m.branch(.ne, slow_lbl);

        try m.load64(.r3, .r0, jit_common.zobj_entries_cap_offset);
        try m.cmpImm64(.r3, 16);
        try m.branch(.u_gt, slow_lbl);

        try m.load64(.r1, .r0, jit_common.zobj_entries_len_offset);
        try m.test64(.r1, .r1);
        try m.branch(.eq, slow_lbl);
        try m.cmpImm64(.r1, 8);
        try m.branch(.u_gt, slow_lbl);

        try m.load64(.r2, .r0, jit_common.zobj_entries_bytes_offset);
        if (jit_common.value_byte_offset_multiplier == 16) {
            try m.shlImm64(.r3, 4);
        } else {
            try m.imulImm64(.r3, .r3, @intCast(jit_common.value_byte_offset_multiplier));
        }
        try m.add64(.r2, .r3);

        try m.mov64(.r5, .r1);
        try m.mov64(.r6, .r2);
        m.bindLabel(check_loop_lbl);
        try m.load32(.r3, .r6, jit_common.prop_desc_offset);
        try m.andImm8(.r3, 0x1F);
        try m.cmpImm64(.r3, 0x17);
        try m.branch(.ne, slow_lbl);
        try m.load64(.r3, .r6, jit_common.prop_val_offset);
        try m.cmp64(.r3, abi.REG_HEAP_BASE);
        try m.branch(.u_ge, slow_lbl);
        try m.addImm64(.r6, jit_common.prop_size);
        try m.dec64(.r5);
        try m.branch(.ne, check_loop_lbl);

        try m.mov64(.r5, .r1);
        try m.mov64(.r6, .r2);
        m.bindLabel(clear_loop_lbl);
        try m.store64(.r6, jit_common.prop_val_offset, abi.REG_BASE_TAG);
        try m.addImm64(.r6, jit_common.prop_size);
        try m.dec64(.r5);
        try m.branch(.ne, clear_loop_lbl);

        try m.load32(.r3, .r0, jit_common.zobj_shape_id_offset);
        try m.store32(.r0, jit_common.zobj_cached_shape_id_offset, .r3);
        try m.store16(.r0, jit_common.zobj_cached_len_offset, .r1);
        try m.zero32(.r3);
        try m.store16(.r0, jit_common.zobj_active_len_offset, .r3);
        try m.movImm32(.r3, 1);
        try m.store32(.r0, jit_common.zobj_shape_id_offset, .r3);
        try m.jmp(done_lbl);

        m.bindLabel(slow_lbl);
        if (cached_count > 0) {
            try emitFlushCached(m, cached_regs, cached_count);
        }
        try m.callC(@intFromPtr(jit_common.g_helpers.new_object.?), &.{
            .{ .gpr = abi.REG_CTX },
            .{ .gpr = abi.REG_REGS },
            .{ .imm32 = op.a },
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

    const ic_idx: u8 = @intCast(((@intFromPtr(block.raw_block orelse @as(*const anyopaque, @ptrCast(block))) >> 4) +% ip) & 255);
    if (promoted.count > 0 and op.opcode == .set_prop) {
        const slot_idx = self.prop_ic.?[ic_idx].slot_idx;
        const p_idx = promoted.findSlot(slot_idx).?;
        const fp_prop = promoted.fp_regs[p_idx];
        if (op.c < 64 and reg_to_fp[op.c] != null) {
            const fp_src = reg_to_fp[op.c].?;
            if (fp_prop != fp_src) {
                try m.movF64(fp_prop, fp_src);
            }
        } else {
            try self.loadNumToFpr(op.c, fp_prop, bail_lbl);
        }
        if (self.live_xmm3_reg != null) self.next_live_xmm3 = self.live_xmm3_reg;
        return;
    }

    const idx = ip - self.start_ip;
    const eff_obj = self.prepass.compound_arr_override[idx] orelse (if (op.a < 64) (self.cur_copy_src[op.a] orelse op.a) else op.a);
    const key = constantName(block, op.b).?;
    if (std.mem.eql(u8, key, "__proto__")) {
        self.cached_obj_ptrs = .{ null, null };
        try m.jmp(bail_lbl);
        return;
    }

    const site_ic_addr = self.prop_ic_addrs[idx];
    const compile_ic = self.prop_ics_init[idx];
    const is_trans = (op.opcode == .set_prop_transition);
    const trans_flag: u64 = if (is_trans) (@as(u64, 1) << 24) else 0;
    const packed_info: u64 = trans_flag | (@as(u64, op.b) << 16) | (@as(u64, op.c) << 8) | @as(u64, eff_obj);

    const slow_path = try m.createLabel();
    const done_lbl = try m.createLabel();

    if (!is_trans) {
        if (compile_ic.shape_id == 0 or (compile_ic.shape_id & 0x8000_0000) != 0 or compile_ic.next_shape != 0) {
            self.cached_obj_ptrs = .{ null, null };
        } else {
            for (&self.cached_obj_ptrs) |*cop| {
                if (cop.*) |c| {
                    if (c.obj_reg == eff_obj and c.shape_id != compile_ic.shape_id) {
                        self.cached_obj_ptrs = .{ null, null };
                        break;
                    }
                }
            }
        }
    } else {
        self.cached_obj_ptrs = .{ null, null };
    }

    if (op.c < 64 and reg_to_fp[op.c] != null) {
        const fp_val = reg_to_fp[op.c].?;
        try m.canonicalizeF64ToGpr(.r5, fp_val, .r1);
    } else if (self.live_xmm3_reg != null and self.live_xmm3_reg.? == op.c) {
        try m.loadJsSlot(.r5, op.c);
    } else {
        try m.loadJsSlot(.r5, op.c);
        if (is_trans) {
            try m.cmp64(.r5, abi.REG_HEAP_BASE);
            try m.branch(.u_ge, slow_path);
        }
    }

    if (!is_trans) {
        if (self.findCachedObjPtr(eff_obj, compile_ic.shape_id, compile_ic.slot_idx, true)) |ptr_gpr| {
            try m.test64(ptr_gpr, ptr_gpr);
            try m.branch(.eq, slow_path);

            const slot_off: i32 = @intCast(compile_ic.slot_byte_off);
            try m.load32(.r1, ptr_gpr, slot_off + jit_common.prop_desc_offset);
            try m.andImm8(.r1, 9);
            try m.cmpImm64(.r1, 1);
            try m.branch(.ne, slow_path);

            try emitStoreSlotValOrSlow(m, ptr_gpr, slot_off + jit_common.prop_val_offset, .r5, slow_path);
            try m.jmp(done_lbl);
        } else if (self.trySetupCachedObjPtr(idx, eff_obj, compile_ic.shape_id, compile_ic.slot_idx, true)) |setup| {
            try m.zero32(setup.reg);

            try m.loadJsSlot(.r0, eff_obj);
            try m.mov64(.r1, .r0);
            try m.shrImm64(.r1, 47);
            try m.cmpImm64(.r1, @intCast(HEADER_OBJECT));
            try m.branch(.ne, slow_path);

            try m.extractHeapPtr(.r0, .r1);

            try m.loadZeroExt8(.r1, .r0, jit_common.zobj_is_frozen_offset);
            try m.test64(.r1, .r1);
            try m.branch(.ne, slow_path);

            try m.loadZeroExt16(.r1, .r0, jit_common.zobj_cached_len_offset);
            try m.test64(.r1, .r1);
            try m.branch(.ne, slow_path);

            try m.load32(.r2, .r0, jit_common.zobj_shape_id_offset);
            try m.cmpImm32(.r2, @bitCast(compile_ic.shape_id));
            try m.branch(.ne, slow_path);

            try m.load64(.r2, .r0, jit_common.zobj_entries_len_offset);
            try m.cmpImm64(.r2, @intCast(setup.max_slot));
            try m.branch(.u_le, slow_path);

            try m.load64(.r2, .r0, jit_common.zobj_entries_bytes_offset);
            try m.load64(.r1, .r0, jit_common.zobj_entries_cap_offset);
            if (jit_common.value_byte_offset_multiplier == 16) {
                try m.shlImm64(.r1, 4);
            } else {
                try m.imulImm64(.r1, .r1, @intCast(jit_common.value_byte_offset_multiplier));
            }
            try m.add64(.r2, .r1);

            const slot_off: i32 = @intCast(compile_ic.slot_byte_off);
            try m.load32(.r1, .r2, slot_off + jit_common.prop_desc_offset);
            try m.andImm8(.r1, 9);
            try m.cmpImm64(.r1, 1);
            try m.branch(.ne, slow_path);

            try emitStoreSlotValOrSlow(m, .r2, slot_off + jit_common.prop_val_offset, .r5, slow_path);
            try m.mov64(setup.reg, .r2);
            try m.jmp(done_lbl);
        } else {
            try m.loadJsSlot(.r0, eff_obj);
            try m.mov64(.r1, .r0);
            try m.shrImm64(.r1, 47);
            try m.cmpImm64(.r1, @intCast(HEADER_OBJECT));
            try m.branch(.ne, slow_path);

            try m.extractHeapPtr(.r0, .r1);

            try m.cmpMem64(.r0, abi.REG_CTX, ctx_global_obj_offset);
            try m.branch(.eq, slow_path);

            try m.loadZeroExt8(.r1, .r0, jit_common.zobj_is_frozen_offset);
            try m.test64(.r1, .r1);
            try m.branch(.ne, slow_path);

            try m.loadZeroExt16(.r1, .r0, jit_common.zobj_cached_len_offset);
            try m.test64(.r1, .r1);
            try m.branch(.ne, slow_path);

            try m.movImm64(.r3, site_ic_addr);
            try m.load32(.r1, .r3, osr_ic_next_shape_off);
            try m.test32(.r1, .r1);
            try m.branch(.ne, slow_path);

            try m.load32(.r1, .r3, osr_ic_shape_off);
            try m.load32(.r2, .r0, jit_common.zobj_shape_id_offset);
            try m.cmp32(.r2, .r1);
            try m.branch(.ne, slow_path);

            try m.load32(.r1, .r3, osr_ic_slot_off);
            try m.load64(.r2, .r0, jit_common.zobj_entries_len_offset);
            try m.cmp64(.r1, .r2);
            try m.branch(.u_ge, slow_path);

            try m.load64(.r2, .r0, jit_common.zobj_entries_bytes_offset);
            try m.load64(.r1, .r0, jit_common.zobj_entries_cap_offset);
            if (jit_common.value_byte_offset_multiplier == 16) {
                try m.shlImm64(.r1, 4);
            } else {
                try m.imulImm64(.r1, .r1, @intCast(jit_common.value_byte_offset_multiplier));
            }
            try m.add64(.r2, .r1);
            try m.load64(.r1, .r3, osr_ic_slot_byte_off);
            try m.add64(.r2, .r1);

            try m.load32(.r1, .r2, jit_common.prop_desc_offset);
            try m.andImm8(.r1, 9);
            try m.cmpImm64(.r1, 1);
            try m.branch(.ne, slow_path);

            try emitStoreSlotValOrSlow(m, .r2, jit_common.prop_val_offset, .r5, slow_path);
            try m.jmp(done_lbl);
        }
    } else {
        try m.loadJsSlot(.r0, eff_obj);
        try m.mov64(.r1, .r0);
        try m.shrImm64(.r1, 47);
        try m.cmpImm64(.r1, @intCast(HEADER_OBJECT));
        try m.branch(.ne, slow_path);

        try m.extractHeapPtr(.r0, .r1);

        try m.cmpMem64(.r0, abi.REG_CTX, ctx_global_obj_offset);
        try m.branch(.eq, slow_path);

        try m.loadZeroExt8(.r1, .r0, jit_common.zobj_is_frozen_offset);
        try m.test64(.r1, .r1);
        try m.branch(.ne, slow_path);

        try m.loadZeroExt8(.r1, .r0, jit_common.zobj_is_extensible_offset);
        try m.test64(.r1, .r1);
        try m.branch(.eq, slow_path);

        try m.movImm64(.r3, site_ic_addr);
        try m.load32(.r1, .r3, osr_ic_next_shape_off);
        try m.test32(.r1, .r1);
        try m.branch(.eq, slow_path);

        try m.load32(.r1, .r3, osr_ic_cached_shape_off);
        try m.test32(.r1, .r1);
        try m.branch(.eq, slow_path);
        try m.load32(.r2, .r0, jit_common.zobj_cached_shape_id_offset);
        try m.cmp32(.r2, .r1);
        try m.branch(.ne, slow_path);

        try m.load32(.r1, .r3, osr_ic_shape_off);
        try m.load32(.r2, .r0, jit_common.zobj_shape_id_offset);
        try m.cmp32(.r2, .r1);
        try m.branch(.ne, slow_path);

        try m.load32(.r1, .r3, osr_ic_slot_off);
        try m.loadZeroExt16(.r2, .r0, jit_common.zobj_active_len_offset);
        try m.cmp64(.r2, .r1);
        try m.branch(.ne, slow_path);

        try m.loadZeroExt16(.r2, .r0, jit_common.zobj_cached_len_offset);
        try m.cmp64(.r1, .r2);
        try m.branch(.u_ge, slow_path);

        try m.load64(.r2, .r0, jit_common.zobj_entries_len_offset);
        try m.cmp64(.r1, .r2);
        try m.branch(.u_ge, slow_path);

        try m.load64(.r2, .r0, jit_common.zobj_entries_bytes_offset);
        try m.load64(.r1, .r0, jit_common.zobj_entries_cap_offset);
        if (jit_common.value_byte_offset_multiplier == 16) {
            try m.shlImm64(.r1, 4);
        } else {
            try m.imulImm64(.r1, .r1, @intCast(jit_common.value_byte_offset_multiplier));
        }
        try m.add64(.r2, .r1);
        try m.load64(.r1, .r3, osr_ic_slot_byte_off);
        try m.add64(.r2, .r1);

        try m.load32(.r1, .r2, jit_common.prop_desc_offset);
        try m.andImm8(.r1, 9);
        try m.cmpImm64(.r1, 1);
        try m.branch(.ne, slow_path);

        try m.load64(.r1, .r2, jit_common.prop_val_offset);
        try m.cmp64(.r1, abi.REG_HEAP_BASE);
        try m.branch(.u_ge, slow_path);

        try m.store64(.r2, jit_common.prop_val_offset, .r5);

        try m.load32(.r6, .r3, osr_ic_next_shape_off);
        try m.store32(.r0, jit_common.zobj_shape_id_offset, .r6);

        try m.load32(.r1, .r3, osr_ic_slot_off);
        try m.addImm64(.r1, 1);
        try m.loadZeroExt16(.r2, .r0, jit_common.zobj_cached_len_offset);
        const not_full_lbl = try m.createLabel();
        try m.cmp64(.r1, .r2);
        try m.branch(.ne, not_full_lbl);

        try m.zero32(.r6);
        try m.store16(.r0, jit_common.zobj_cached_len_offset, .r6);
        try m.store32(.r0, jit_common.zobj_cached_shape_id_offset, .r6);
        try m.store16(.r0, jit_common.zobj_active_len_offset, .r6);
        try m.jmp(done_lbl);

        m.bindLabel(not_full_lbl);
        try m.store16(.r0, jit_common.zobj_active_len_offset, .r1);
        try m.jmp(done_lbl);
    }

    m.bindLabel(slow_path);
    if (cached_count > 0) {
        try emitFlushCached(m, cached_regs, cached_count);
    }
    try m.callC(@intFromPtr(jit_common.g_helpers.set_prop_osr.?), &.{
        .{ .gpr = abi.REG_CTX },
        .{ .gpr = abi.REG_REGS },
        .{ .imm64 = packed_info },
        .{ .imm64 = site_ic_addr },
    }, false);
    if (cached_count > 0) {
        try emitReloadCached(m, cached_regs, cached_count);
    }
    if (self.cached_obj_ptrs[0] != null) try m.zero32(.r7);
    if (self.cached_obj_ptrs[1] != null) try m.zero32(.r8);
    try m.loadZeroExt8Reg(.r0, .r0);
    try m.test64(.r0, .r0);
    try m.branch(.ne, bail_lbl);
    m.bindLabel(done_lbl);
}

pub noinline fn emitGetPropOrGlobal(
    self: *OsrCompiler,
    ip: usize,
    op: codeblock.Op,
    bail_lbl: Label,
    next_live_r8_i32: *?u8,
) !void {
    const m = self.m;
    const block = self.block;
    const reg_to_fp = &self.analysis.reg_to_fp;
    const cached_regs = &self.analysis.cached_regs;
    const cached_count = self.analysis.cached_count;
    const promoted = &self.analysis.promoted;
    const hoisted_arrs = &self.analysis.hoisted_arrs;

    if (op.opcode == .load_global) {
        const idx = ip - self.start_ip;
        const name = constantName(block, op.b).?;
        const slot_addr = self.global_slot_addrs[idx];
        const dst_cached = (op.a < 64 and reg_to_fp[op.a] != null);
        const forward_xmm3 = !dst_cached and isNextOpNumericConsumer(block, self.start_ip, ip, self.end_ip, self.prepass.is_jump_target, reg_to_fp, op.a);
        const keep_prev_xmm3 = dst_cached and (self.live_xmm3_reg != null and self.live_xmm3_reg.? != op.a);

        const resolve_lbl = try m.createLabel();
        const hit_lbl = try m.createLabel();
        const slow_global_lbl = try m.createLabel();
        const done_global_lbl = try m.createLabel();

        try m.load64(.r0, abi.REG_CTX, ctx_frame_ptr_offset);
        try m.load64(.r2, .r0, jit_common.g_layout.frame_closure_env_off);
        try m.movImm64(.r3, slot_addr);
        try m.cmpMem64(.r2, .r3, 0);
        try m.branch(.ne, resolve_lbl);
        try m.load64(.r1, abi.REG_CTX, ctx_env_struct_ver_ptr_off);
        try m.load64(.r0, .r1, 0);
        try m.cmpMem64(.r0, .r3, 16);
        try m.branch(.eq, hit_lbl);

        m.bindLabel(resolve_lbl);
        if (cached_count > 0) try emitFlushCached(m, cached_regs, cached_count);
        if (promoted.count > 0) try emitFlushPromoted(m, promoted);
        try m.load64(.r0, abi.REG_CTX, ctx_frame_ptr_offset);
        try m.load64(.r0, .r0, jit_common.g_layout.frame_closure_env_off);
        try m.callC(@intFromPtr(jit_common.g_helpers.resolve_global_slot.?), &.{
            .{ .gpr = .r0 },
            .{ .imm64 = @intFromPtr(name.ptr) },
            .{ .imm64 = name.len },
            .{ .imm64 = slot_addr },
        }, false);
        if (cached_count > 0) try emitReloadCached(m, cached_regs, cached_count);
        if (promoted.count > 0) try emitReloadPromoted(m, promoted);
        if (self.cached_obj_ptrs[0] != null) try m.zero32(.r7);
        if (self.cached_obj_ptrs[1] != null) try m.zero32(.r8);
        try m.loadZeroExt8Reg(.r0, .r0);
        try m.test64(.r0, .r0);
        try m.branch(.ne, bail_lbl);
        if (self.live_r8_i32 != null and self.live_r8_i32.? != op.a) {
            try self.loadNumToFpr(self.live_r8_i32.?, .fp0, bail_lbl);
            try m.truncF64ToI32(.r5, .fp0);
        }
        if (keep_prev_xmm3) {
            try m.loadF64(.fp3, abi.REG_REGS, @intCast(@as(usize, self.live_xmm3_reg.?) * 8));
        }
        try m.movImm64(.r3, slot_addr);

        m.bindLabel(hit_lbl);
        try m.load64(.r0, .r3, 8);
        try m.load64(.r0, .r0, 0);
        if (dst_cached) {
            try m.branchIfNotNumber(.r0, bail_lbl);
            try m.bitcastGprToFpr(reg_to_fp[op.a].?, .r0);
        } else if (forward_xmm3) {
            try m.loadJsSlot(.r1, op.a);
            try m.cmp64(.r1, abi.REG_HEAP_BASE);
            try m.branch(.u_ge, slow_global_lbl);
            try m.branchIfNotNumber(.r0, bail_lbl);
            try m.storeJsSlot(op.a, .r0);
            try m.bitcastGprToFpr(.fp3, .r0);
        } else {
            try emitStoreSlotValOrSlow(m, abi.REG_REGS, @intCast(@as(usize, op.a) * 8), .r0, slow_global_lbl);
        }
        try m.jmp(done_global_lbl);

        m.bindLabel(slow_global_lbl);
        if (cached_count > 0) try emitFlushCached(m, cached_regs, cached_count);
        if (promoted.count > 0) try emitFlushPromoted(m, promoted);
        try m.callC(@intFromPtr(jit_common.g_helpers.load_global.?), &.{
            .{ .gpr = abi.REG_CTX },
            .{ .gpr = abi.REG_REGS },
            .{ .imm32 = op.a },
            .{ .imm64 = @intFromPtr(name.ptr) },
            .{ .imm64 = name.len },
        }, false);
        if (cached_count > 0) try emitReloadCached(m, cached_regs, cached_count);
        if (promoted.count > 0) try emitReloadPromoted(m, promoted);
        if (self.cached_obj_ptrs[0] != null) try m.zero32(.r7);
        if (self.cached_obj_ptrs[1] != null) try m.zero32(.r8);
        try m.test64(.r0, .r0);
        try m.branch(.ne, bail_lbl);
        if (self.live_r8_i32 != null and self.live_r8_i32.? != op.a) {
            try self.loadNumToFpr(self.live_r8_i32.?, .fp0, bail_lbl);
            try m.truncF64ToI32(.r5, .fp0);
        }
        if (forward_xmm3) {
            try m.loadJsSlot(.r0, op.a);
            try m.branchIfNotNumber(.r0, bail_lbl);
            try m.bitcastGprToFpr(.fp3, .r0);
        }

        m.bindLabel(done_global_lbl);
        if (self.live_r8_i32 != null and self.live_r8_i32.? != op.a) {
            next_live_r8_i32.* = self.live_r8_i32;
        }
        if (forward_xmm3) {
            self.next_live_xmm3 = op.a;
        } else if (keep_prev_xmm3) {
            self.next_live_xmm3 = self.live_xmm3_reg;
        }
        return;
    }

    const ic_idx: u8 = @intCast(((@intFromPtr(block.raw_block orelse @as(*const anyopaque, @ptrCast(block))) >> 4) +% ip) & 255);
    if (promoted.count > 0) {
        const slot_idx = self.prop_ic.?[ic_idx].slot_idx;
        const p_idx = promoted.findSlot(slot_idx).?;
        const fp_prop = promoted.fp_regs[p_idx];
        if (op.a < 64 and reg_to_fp[op.a] != null) {
            const fp_dst = reg_to_fp[op.a].?;
            if (fp_dst != fp_prop) {
                try m.movF64(fp_dst, fp_prop);
            }
            if (self.live_xmm3_reg != null and self.live_xmm3_reg.? != op.a) self.next_live_xmm3 = self.live_xmm3_reg;
        } else {
            try self.storeFprToNum(op.a, fp_prop, bail_lbl);
        }
        return;
    }
    const idx = ip - self.start_ip;
    const eff_obj = self.prepass.compound_arr_override[idx] orelse (if (op.b < 64) (self.cur_copy_src[op.b] orelse op.b) else op.b);
    const key = constantName(block, op.c).?;
    if (std.mem.eql(u8, key, "length")) {
        if (hoisted_arrs.find(eff_obj)) |h_slot| {
            if (hoisted_arrs.kinds[h_slot].isPtrLen()) {
                const dst_fp: Fpr = if (op.a < 64 and reg_to_fp[op.a] != null) reg_to_fp[op.a].? else .fp0;
                if (h_slot == 0 and hoisted_arrs.primary_in_regs) {
                    try m.int64ToF64(dst_fp, .s1);
                } else {
                    try m.load64(.r0, .sp, @intCast(h_slot * 16 + 8));
                    try m.int64ToF64(dst_fp, .r0);
                }
                if (!(op.a < 64 and reg_to_fp[op.a] != null)) {
                    try self.storeFprToNum(op.a, .fp0, bail_lbl);
                }
                if (self.live_r8_i32 != null and self.live_r8_i32.? != op.a) next_live_r8_i32.* = self.live_r8_i32;
                return;
            } else {
                const box_r: Gpr = if (hoisted_arrs.count == 1) blk: {
                    break :blk .s0;
                } else blk: {
                    try m.load64(.r6, .sp, @intCast(h_slot * 16));
                    break :blk .r6;
                };
                const holey_len_lbl = try m.createLabel();
                const store_len_lbl = try m.createLabel();
                try m.load64(.r2, box_r, jit_common.arr_holey_off);
                try m.test64(.r2, .r2);
                try m.branch(.ne, holey_len_lbl);
                try m.load64(.r0, box_r, jit_common.arr_items_len_off);
                try m.jmp(store_len_lbl);
                m.bindLabel(holey_len_lbl);
                if (jit_common.g_layout.h_log_len_size == 8) {
                    try m.load64(.r0, .r2, jit_common.h_log_len_off);
                } else {
                    try m.load32(.r0, .r2, jit_common.h_log_len_off);
                }
                m.bindLabel(store_len_lbl);
                const dst_fp: Fpr = if (op.a < 64 and reg_to_fp[op.a] != null) reg_to_fp[op.a].? else .fp0;
                try m.int64ToF64(dst_fp, .r0);
                if (!(op.a < 64 and reg_to_fp[op.a] != null)) {
                    try self.storeFprToNum(op.a, .fp0, bail_lbl);
                }
                if (self.live_r8_i32 != null and self.live_r8_i32.? != op.a) next_live_r8_i32.* = self.live_r8_i32;
                return;
            }
        }
    }

    const site_ic_addr = self.prop_ic_addrs[idx];
    const compile_ic = self.prop_ics_init[idx];
    const dst_cached = (op.a < 64 and reg_to_fp[op.a] != null);
    const forward_xmm3 = !dst_cached and isNextOpNumericConsumer(block, self.start_ip, ip, self.end_ip, self.prepass.is_jump_target, reg_to_fp, op.a);
    const keep_prev_xmm3 = dst_cached and (self.live_xmm3_reg != null and self.live_xmm3_reg.? != op.a);
    const allow_non_num_flag: u64 = if (!dst_cached and !forward_xmm3) (@as(u64, 1) << 24) else 0;
    const packed_info: u64 = allow_non_num_flag | (@as(u64, op.c) << 16) | (@as(u64, eff_obj) << 8) | @as(u64, op.a);

    const slow_path = try m.createLabel();
    const done_lbl = try m.createLabel();

    if (std.mem.eql(u8, key, "length")) {
        const not_arr_lbl = try m.createLabel();
        try m.loadJsSlot(.r0, eff_obj);
        try m.mov64(.r1, .r0);
        try m.shrImm64(.r1, 47);
        try m.cmpImm64(.r1, HEADER_ARRAY);
        try m.branch(.ne, not_arr_lbl);
        try m.extractHeapPtr(.r0, .r1);
        try m.load64(.r1, .r0, jit_common.arr_holey_off);
        try m.test64(.r1, .r1);
        try m.branch(.ne, bail_lbl);
        try m.load64(.r0, .r0, jit_common.arr_items_len_off);
        const dst_fp: Fpr = if (dst_cached) reg_to_fp[op.a].? else .fp0;
        try m.int64ToF64(dst_fp, .r0);
        if (!dst_cached) {
            try emitStoreFprToNum(m, reg_to_fp, op.a, .fp0, bail_lbl);
            if (forward_xmm3) {
                try m.movF64(.fp3, .fp0);
            }
        }
        try m.jmp(done_lbl);
        m.bindLabel(not_arr_lbl);

        const not_str_lbl = try m.createLabel();
        const str_slow_lbl = try m.createLabel();
        const str_done_lbl = try m.createLabel();
        try m.cmpImm64(.r1, HEADER_STRING);
        try m.branch(.ne, not_str_lbl);
        try m.extractHeapPtr(.r0, .r1);

        try m.load64(.r2, .r0, jit_common.str_data_len_off);
        try m.cmpImm64(.r2, 8);
        try m.branch(.ne, str_slow_lbl);
        try m.load64(.r1, .r0, jit_common.str_data_ptr_off);
        try m.load64(.r1, .r1, 0);
        try m.movImm64(.r3, 0x8080_8080_8080_8080);
        try m.test64(.r1, .r3);
        try m.branch(.ne, str_slow_lbl);
        try m.mov64(.r0, .r2);
        try m.jmp(str_done_lbl);

        m.bindLabel(str_slow_lbl);
        if (cached_count > 0) try emitFlushCached(m, cached_regs, cached_count);
        if (promoted.count > 0) try emitFlushPromoted(m, promoted);
        try m.callC(@intFromPtr(jit_common.g_helpers.string_length.?), &.{
            .{ .gpr = .r0 },
        }, false);
        if (cached_count > 0) try emitReloadCached(m, cached_regs, cached_count);
        if (promoted.count > 0) try emitReloadPromoted(m, promoted);
        if (self.cached_obj_ptrs[0] != null) try m.zero32(.r7);
        if (self.cached_obj_ptrs[1] != null) try m.zero32(.r8);

        m.bindLabel(str_done_lbl);
        try m.int64ToF64(dst_fp, .r0);
        if (!dst_cached) {
            try emitStoreFprToNum(m, reg_to_fp, op.a, .fp0, bail_lbl);
            if (forward_xmm3) {
                try m.movF64(.fp3, .fp0);
            }
        }
        try m.jmp(done_lbl);
        m.bindLabel(not_str_lbl);
    }

    if (self.findCachedObjPtr(eff_obj, compile_ic.shape_id, compile_ic.slot_idx, false)) |ptr_gpr| {
        if (forward_xmm3) {
            try m.loadJsSlot(.r1, op.a);
            try m.cmp64(.r1, abi.REG_HEAP_BASE);
            try m.branch(.u_ge, slow_path);
        }
        try m.test64(ptr_gpr, ptr_gpr);
        try m.branch(.eq, slow_path);

        const slot_off: i32 = @intCast(compile_ic.slot_byte_off);
        try m.testMem32Imm32(ptr_gpr, slot_off + jit_common.prop_desc_offset, 8);
        try m.branch(.ne, slow_path);

        try m.load64(.r0, ptr_gpr, slot_off + jit_common.prop_val_offset);
        if (dst_cached) {
            try m.branchIfNotNumber(.r0, slow_path);
            try m.bitcastGprToFpr(reg_to_fp[op.a].?, .r0);
        } else if (forward_xmm3) {
            try m.branchIfNotNumber(.r0, slow_path);
            try m.storeJsSlot(op.a, .r0);
            try m.bitcastGprToFpr(.fp3, .r0);
        } else {
            try emitStoreSlotValOrSlow(m, abi.REG_REGS, @intCast(@as(usize, op.a) * 8), .r0, slow_path);
        }
        try m.jmp(done_lbl);
    } else if (op.a != eff_obj and !std.mem.eql(u8, key, "length") and compile_ic.next_shape == 0) blk_setup: {
        const setup = self.trySetupCachedObjPtr(idx, eff_obj, compile_ic.shape_id, compile_ic.slot_idx, false) orelse break :blk_setup;
        try m.zero32(setup.reg);

        try m.loadJsSlot(.r0, eff_obj);
        try m.mov64(.r1, .r0);
        try m.shrImm64(.r1, 47);
        try m.cmpImm64(.r1, @intCast(HEADER_OBJECT));
        try m.branch(.ne, slow_path);

        if (forward_xmm3) {
            try m.loadJsSlot(.r1, op.a);
            try m.cmp64(.r1, abi.REG_HEAP_BASE);
            try m.branch(.u_ge, slow_path);
        }

        try m.extractHeapPtr(.r0, .r1);

        try m.loadZeroExt16(.r1, .r0, jit_common.zobj_cached_len_offset);
        try m.test64(.r1, .r1);
        try m.branch(.ne, slow_path);

        if (setup.any_written) {
            try m.loadZeroExt8(.r1, .r0, jit_common.zobj_is_frozen_offset);
            try m.test64(.r1, .r1);
            try m.branch(.ne, slow_path);
        }

        try m.load32(.r2, .r0, jit_common.zobj_shape_id_offset);
        try m.cmpImm32(.r2, @bitCast(compile_ic.shape_id));
        try m.branch(.ne, slow_path);

        try m.load64(.r2, .r0, jit_common.zobj_entries_len_offset);
        try m.cmpImm64(.r2, @intCast(setup.max_slot));
        try m.branch(.u_le, slow_path);

        try m.load64(.r2, .r0, jit_common.zobj_entries_bytes_offset);
        try m.load64(.r1, .r0, jit_common.zobj_entries_cap_offset);
        if (jit_common.value_byte_offset_multiplier == 16) {
            try m.shlImm64(.r1, 4);
        } else {
            try m.imulImm64(.r1, .r1, @intCast(jit_common.value_byte_offset_multiplier));
        }
        try m.add64(.r2, .r1);

        const slot_off: i32 = @intCast(compile_ic.slot_byte_off);
        try m.testMem32Imm32(.r2, slot_off + jit_common.prop_desc_offset, 8);
        try m.branch(.ne, slow_path);

        try m.load64(.r0, .r2, slot_off + jit_common.prop_val_offset);
        if (dst_cached) {
            try m.branchIfNotNumber(.r0, slow_path);
            try m.bitcastGprToFpr(reg_to_fp[op.a].?, .r0);
        } else if (forward_xmm3) {
            try m.branchIfNotNumber(.r0, slow_path);
            try m.storeJsSlot(op.a, .r0);
            try m.bitcastGprToFpr(.fp3, .r0);
        } else {
            try emitStoreSlotValOrSlow(m, abi.REG_REGS, @intCast(@as(usize, op.a) * 8), .r0, slow_path);
        }
        try m.mov64(setup.reg, .r2);
        try m.jmp(done_lbl);
    } else {
        try m.loadJsSlot(.r0, eff_obj);
        try m.mov64(.r1, .r0);
        try m.shrImm64(.r1, 47);
        try m.cmpImm64(.r1, @intCast(HEADER_OBJECT));
        try m.branch(.ne, slow_path);

        if (forward_xmm3) {
            try m.loadJsSlot(.r1, op.a);
            try m.cmp64(.r1, abi.REG_HEAP_BASE);
            try m.branch(.u_ge, slow_path);
        }

        try m.extractHeapPtr(.r0, .r1);

        try m.cmpMem64(.r0, abi.REG_CTX, ctx_global_obj_offset);
        try m.branch(.eq, slow_path);

        try m.loadZeroExt16(.r1, .r0, jit_common.zobj_cached_len_offset);
        try m.test64(.r1, .r1);
        try m.branch(.ne, slow_path);

        try m.movImm64(.r3, site_ic_addr);
        try m.load32(.r1, .r3, osr_ic_shape_off);
        try m.load32(.r2, .r0, jit_common.zobj_shape_id_offset);
        try m.cmp32(.r2, .r1);
        try m.branch(.ne, slow_path);

        try m.load32(.r1, .r3, osr_ic_slot_off);
        try m.load64(.r2, .r0, jit_common.zobj_entries_len_offset);
        try m.cmp64(.r1, .r2);
        try m.branch(.u_ge, slow_path);

        try m.load64(.r2, .r0, jit_common.zobj_entries_bytes_offset);
        try m.load64(.r1, .r0, jit_common.zobj_entries_cap_offset);
        if (jit_common.value_byte_offset_multiplier == 16) {
            try m.shlImm64(.r1, 4);
        } else {
            try m.imulImm64(.r1, .r1, @intCast(jit_common.value_byte_offset_multiplier));
        }
        try m.add64(.r2, .r1);
        try m.load64(.r1, .r3, osr_ic_slot_byte_off);
        try m.add64(.r2, .r1);

        try m.testMem32Imm32(.r2, jit_common.prop_desc_offset, 8);
        try m.branch(.ne, slow_path);

        try m.load64(.r0, .r2, jit_common.prop_val_offset);
        if (dst_cached) {
            try m.branchIfNotNumber(.r0, slow_path);
            try m.bitcastGprToFpr(reg_to_fp[op.a].?, .r0);
        } else if (forward_xmm3) {
            try m.branchIfNotNumber(.r0, slow_path);
            try m.storeJsSlot(op.a, .r0);
            try m.bitcastGprToFpr(.fp3, .r0);
        } else {
            try emitStoreSlotValOrSlow(m, abi.REG_REGS, @intCast(@as(usize, op.a) * 8), .r0, slow_path);
        }
        try m.jmp(done_lbl);
    }

    m.bindLabel(slow_path);
    if (cached_count > 0) {
        try emitFlushCached(m, cached_regs, cached_count);
    }
    if (promoted.count > 0) {
        try emitFlushPromoted(m, promoted);
    }
    try m.callC(@intFromPtr(jit_common.g_helpers.get_prop_osr.?), &.{
        .{ .gpr = abi.REG_CTX },
        .{ .gpr = abi.REG_REGS },
        .{ .imm64 = packed_info },
        .{ .imm64 = site_ic_addr },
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
    if (self.live_r8_i32 != null and self.live_r8_i32.? != op.a) {
        try self.loadNumToFpr(self.live_r8_i32.?, .fp0, bail_lbl);
        try m.truncF64ToI32(.r5, .fp0);
    }
    if (dst_cached) {
        try m.loadJsSlot(.r0, op.a);
        try m.branchIfNotNumber(.r0, bail_lbl);
        try m.bitcastGprToFpr(reg_to_fp[op.a].?, .r0);
        if (keep_prev_xmm3) {
            try m.loadF64(.fp3, abi.REG_REGS, @intCast(@as(usize, self.live_xmm3_reg.?) * 8));
        }
    } else if (forward_xmm3) {
        try m.loadJsSlot(.r0, op.a);
        try m.branchIfNotNumber(.r0, bail_lbl);
        try m.bitcastGprToFpr(.fp3, .r0);
    }
    m.bindLabel(done_lbl);
    if (self.live_r8_i32 != null and self.live_r8_i32.? != op.a) {
        next_live_r8_i32.* = self.live_r8_i32;
    }
    if (forward_xmm3) {
        self.next_live_xmm3 = op.a;
    } else if (keep_prev_xmm3) {
        self.next_live_xmm3 = self.live_xmm3_reg;
    }
}

pub noinline fn emitOsrStringCharCodeAt(
    self: *OsrCompiler,
    str_reg: u8,
    idx_is_exact_int: bool,
    bail_lbl: Label,
) !void {
    const m = self.m;
    const cached_regs = &self.analysis.cached_regs;
    const cached_count = self.analysis.cached_count;
    const promoted = &self.analysis.promoted;
    const slow_lbl = try m.createLabel();
    const done_lbl = try m.createLabel();

    try m.loadJsSlot(.r0, str_reg);
    try m.mov64(.r1, .r0);
    try m.shrImm64(.r1, 47);
    try m.cmpImm64(.r1, HEADER_STRING);
    try m.branch(.ne, bail_lbl);

    try m.extractHeapPtr(.r0, .r1);

    try m.truncF64ToI64(.r2, .fp0);
    if (!idx_is_exact_int) {
        try m.int64ToF64(.fp1, .r2);
        try m.cmpF64(.fp0, .fp1);
        try m.branch(.unordered, slow_lbl);
        try m.branch(.ne, slow_lbl);
    }

    try m.load64(.r1, .r0, jit_common.str_data_len_off);
    try m.cmpImm64(.r1, 8);
    try m.branch(.ne, slow_lbl);
    try m.cmp64(.r2, .r1);
    try m.branch(.u_ge, slow_lbl);

    try m.load64(.r1, .r0, jit_common.str_data_ptr_off);
    try m.load64(.r3, .r1, 0);
    try m.movImm64(.r4, 0x8080_8080_8080_8080);
    try m.test64(.r3, .r4);
    try m.branch(.ne, slow_lbl);

    try m.loadIndexedZeroExt8(.r1, .r1, .r2, 0);
    try m.int32ToF64(.fp0, .r1);
    try m.jmp(done_lbl);

    m.bindLabel(slow_lbl);
    if (cached_count > 0) try emitFlushCached(m, cached_regs, cached_count);
    if (promoted.count > 0) try emitFlushPromoted(m, promoted);
    try m.callC(@intFromPtr(jit_common.g_helpers.string_char_code_at.?), &.{
        .{ .gpr = .r0 },
        .{ .fpr_bits = .fp0 },
    }, false);
    if (cached_count > 0) try emitReloadCached(m, cached_regs, cached_count);
    if (promoted.count > 0) try emitReloadPromoted(m, promoted);
    if (self.cached_obj_ptrs[0] != null) try m.zero32(.r7);
    if (self.cached_obj_ptrs[1] != null) try m.zero32(.r8);
    try m.bitcastGprToFpr(.fp0, .r0);

    m.bindLabel(done_lbl);
}

pub noinline fn emitCallOp(
    self: *OsrCompiler,
    idx: usize,
    op: codeblock.Op,
    bail_lbl: Label,
    next_live_r8_i32: *?u8,
) !void {
    const m = self.m;
    const block = self.block;
    const reg_to_fp = &self.analysis.reg_to_fp;
    const cs = &block.call_target_cache[op.c];

    if (op.opcode == .call and self.prepass.char_code_at_str_reg[idx] != null) {
        const raw_str_r = self.prepass.char_code_at_str_reg[idx].?;
        const eff_str_r = if (raw_str_r < 64) (self.cur_copy_src[raw_str_r] orelse raw_str_r) else raw_str_r;
        const arg_reg: u8 = op.b + 1;
        try self.loadNumToFpr(arg_reg, .fp0, bail_lbl);
        const idx_exact = (arg_reg < 64 and (self.reg_is_int32[arg_reg] or self.reg_is_exact_idx[arg_reg]));
        try self.emitOsrStringCharCodeAt(eff_str_r, idx_exact, bail_lbl);
        try self.storeFprToNum(op.a, .fp0, bail_lbl);
        if (self.live_r8_i32 != null and self.live_r8_i32.? != op.a) next_live_r8_i32.* = self.live_r8_i32;
        return;
    }

    if (op.opcode == .call) {
        if (classifyMathIntrinsicCall(cs)) |mk| {
            if (!self.elided_math_call[idx]) {
                const expected_callee = cs.callee orelse return error.CannotCompile;
                try m.loadJsSlot(.r0, op.b);
                try m.movImm64(.r1, expected_callee.bits);
                try m.cmp64(.r0, .r1);
                try m.branch(.ne, bail_lbl);
            }
            switch (mk) {
                .sqrt => {
                    const arg_reg: u8 = op.b + 1;
                    try self.loadNumToFpr(arg_reg, .fp0, bail_lbl);
                    try m.sqrtF64(.fp0, .fp0);
                    try self.storeFprToNum(op.a, .fp0, bail_lbl);
                    if (self.live_r8_i32 != null and self.live_r8_i32.? != op.a) next_live_r8_i32.* = self.live_r8_i32;
                    return;
                },
                .abs => {
                    const arg_reg: u8 = op.b + 1;
                    try self.loadNumToFpr(arg_reg, .fp0, bail_lbl);
                    try m.movImm64(.r0, 0x7FFF_FFFF_FFFF_FFFF);
                    try m.bitcastGprToFpr(.fp1, .r0);
                    try m.andF64(.fp0, .fp1);
                    try self.storeFprToNum(op.a, .fp0, bail_lbl);
                    if (self.live_r8_i32 != null and self.live_r8_i32.? != op.a) next_live_r8_i32.* = self.live_r8_i32;
                    return;
                },
                .floor, .ceil, .trunc => {
                    const arg_reg: u8 = op.b + 1;
                    const round_mode: masm.RoundMode = switch (mk) {
                        .floor => .floor,
                        .ceil => .ceil,
                        .trunc => .trunc,
                        else => unreachable,
                    };
                    const arg_is_i32 = (arg_reg < 64 and self.reg_is_int32[arg_reg]);
                    try self.loadNumToFpr(arg_reg, .fp0, bail_lbl);
                    var called_helper = false;
                    if (!arg_is_i32) {
                        if (masm.hasHardwareRoundF64()) {
                            try m.roundF64(.fp0, .fp0, round_mode);
                        } else {
                            const mode_u32: u32 = switch (mk) {
                                .floor => 0,
                                .ceil => 1,
                                .trunc => 2,
                                else => unreachable,
                            };
                            const cached_regs = &self.analysis.cached_regs;
                            const cached_count = self.analysis.cached_count;
                            const promoted = &self.analysis.promoted;
                            if (cached_count > 0) try emitFlushCached(m, cached_regs, cached_count);
                            if (promoted.count > 0) try emitFlushPromoted(m, promoted);
                            try m.callC(@intFromPtr(&jitMathRound), &.{
                                .{ .fpr_bits = .fp0 },
                                .{ .imm32 = mode_u32 },
                            }, false);
                            if (cached_count > 0) try emitReloadCached(m, cached_regs, cached_count);
                            if (promoted.count > 0) try emitReloadPromoted(m, promoted);
                            if (self.cached_obj_ptrs[0] != null) try m.zero32(.r7);
                            if (self.cached_obj_ptrs[1] != null) try m.zero32(.r8);
                            try m.bitcastGprToFpr(.fp0, .r0);
                            called_helper = true;
                        }
                    }
                    try self.storeFprToNum(op.a, .fp0, bail_lbl);
                    if (!called_helper and self.live_r8_i32 != null and self.live_r8_i32.? != op.a) next_live_r8_i32.* = self.live_r8_i32;
                    return;
                },
                .min2, .max2 => {
                    const arg0_reg: u8 = op.b + 1;
                    const arg1_reg: u8 = op.b + 2;
                    try self.loadNumToFpr(arg0_reg, .fp0, bail_lbl);
                    try self.loadNumToFpr(arg1_reg, .fp1, bail_lbl);
                    const special_lbl = try m.createLabel();
                    const is_nan_lbl = try m.createLabel();
                    const done_mm_lbl = try m.createLabel();
                    try m.cmpF64(.fp0, .fp1);
                    try m.branch(.unordered, is_nan_lbl);
                    try m.branch(.eq, special_lbl);
                    if (mk == .min2) {
                        try m.minF64(.fp0, .fp1);
                    } else {
                        try m.maxF64(.fp0, .fp1);
                    }
                    try m.jmp(done_mm_lbl);
                    m.bindLabel(special_lbl);
                    if (mk == .min2) {
                        try m.orF64(.fp0, .fp1);
                    } else {
                        try m.andF64(.fp0, .fp1);
                    }
                    try m.jmp(done_mm_lbl);
                    m.bindLabel(is_nan_lbl);
                    try m.addF64(.fp0, .fp1);
                    m.bindLabel(done_mm_lbl);
                    try self.storeFprToNum(op.a, .fp0, bail_lbl);
                    if (self.live_r8_i32 != null and self.live_r8_i32.? != op.a) next_live_r8_i32.* = self.live_r8_i32;
                    return;
                },
                .imul => {
                    const arg0_reg: u8 = op.b + 1;
                    const arg1_reg: u8 = op.b + 2;
                    const arg0_ok_lbl = try m.createLabel();
                    const arg1_ok_lbl = try m.createLabel();
                    const cached_regs = &self.analysis.cached_regs;
                    const cached_count = self.analysis.cached_count;
                    const promoted = &self.analysis.promoted;

                    if (self.live_r8_i32 != null and self.live_r8_i32.? == arg0_reg) {
                        try m.mov32(.r0, .r5);
                    } else if (arg0_reg < 64 and self.reg_is_int32[arg0_reg]) {
                        try self.loadNumToFpr(arg0_reg, .fp0, bail_lbl);
                        try m.truncF64ToI32(.r0, .fp0);
                    } else {
                        try self.loadNumToFpr(arg0_reg, .fp0, bail_lbl);
                        try m.truncF64ToI64(.r0, .fp0);
                        try m.movImm64(.r2, 0x8000_0000_0000_0000);
                        try m.cmp64(.r0, .r2);
                        try m.branch(.ne, arg0_ok_lbl);
                        if (cached_count > 0) try emitFlushCached(m, cached_regs, cached_count);
                        if (promoted.count > 0) try emitFlushPromoted(m, promoted);
                        try m.callC(@intFromPtr(jit_common.g_helpers.f64_to_int32.?), &.{
                            .{ .fpr_bits = .fp0 },
                        }, false);
                        if (cached_count > 0) try emitReloadCached(m, cached_regs, cached_count);
                        if (promoted.count > 0) try emitReloadPromoted(m, promoted);
                        if (self.cached_obj_ptrs[0] != null) try m.zero32(.r7);
                        if (self.cached_obj_ptrs[1] != null) try m.zero32(.r8);
                        m.bindLabel(arg0_ok_lbl);
                    }

                    if (arg1_reg < 64 and self.reg_is_int32[arg1_reg]) {
                        try m.mov32(.r1, .r0);
                        try self.loadNumToFpr(arg1_reg, .fp1, bail_lbl);
                        try m.mov32(.r0, .r1);
                        try m.truncF64ToI32(.r1, .fp1);
                    } else {
                        try m.mov32(.r1, .r0);
                        try self.loadNumToFpr(arg1_reg, .fp1, bail_lbl);
                        try m.mov32(.r0, .r1);
                        try m.truncF64ToI64(.r1, .fp1);
                        try m.movImm64(.r2, 0x8000_0000_0000_0000);
                        try m.cmp64(.r1, .r2);
                        try m.branch(.ne, arg1_ok_lbl);

                        try m.pushAligned(.r0);
                        if (cached_count > 0) try emitFlushCached(m, cached_regs, cached_count);
                        if (promoted.count > 0) try emitFlushPromoted(m, promoted);
                        try m.callC(@intFromPtr(jit_common.g_helpers.f64_to_int32.?), &.{
                            .{ .fpr_bits = .fp1 },
                        }, false);
                        if (cached_count > 0) try emitReloadCached(m, cached_regs, cached_count);
                        if (promoted.count > 0) try emitReloadPromoted(m, promoted);
                        if (self.cached_obj_ptrs[0] != null) try m.zero32(.r7);
                        if (self.cached_obj_ptrs[1] != null) try m.zero32(.r8);
                        try m.mov32(.r1, .r0);
                        try m.popAligned(.r0);
                        m.bindLabel(arg1_ok_lbl);
                    }

                    try m.imul32(.r0, .r1);
                    try m.mov32(.r5, .r0);
                    try m.int32ToF64(.fp0, .r0);
                    try self.storeFprToNum(op.a, .fp0, bail_lbl);
                    if (op.a < 64) next_live_r8_i32.* = op.a;
                    return;
                },
            }
        }
    }

    if (self.prepass.inlined_calls[idx]) {
        try emitInlinedCall(self, idx, op, bail_lbl, next_live_r8_i32);
        return;
    }

    const cache_addr: u64 = @intFromPtr(cs.raw_cs orelse @as(*const anyopaque, @ptrCast(cs)));
    const tb = cs.target_block.?;
    const target_addr: u64 = @intFromPtr(tb.raw_block orelse @as(*const anyopaque, @ptrCast(tb)));
    const arg_count = cs.arg_count;
    const caller_regs = block.register_count;
    const callee_regs_off: i32 = @intCast(@as(usize, caller_regs) * 8);
    const total_regs = caller_regs + tb.register_count;
    const total_bytes: i32 = @intCast(@as(usize, total_regs) * 8);

    const regs_limit_off: i32 = @intCast(@offsetOf(jit_common.abi_jit.OsrContext, "regs_limit"));
    const global_ver_ptr_off: i32 = ctx_global_ver_ptr_off;
    const jit_fn_off: i32 = jit_common.g_layout.cb_jit_fn_off;
    const closure_env_off: i32 = jit_common.g_layout.cs_closure_env_off;

    const has_borrowed_arg0 = (idx > 0 and self.prepass.borrowed_str_arg_call[idx - 1]);
    const pre_call_bail_lbl = if (has_borrowed_arg0) try m.createLabel() else bail_lbl;

    if (op.opcode == .call) {
        const expected_callee = cs.callee orelse return error.CannotCompile;
        try m.loadJsSlot(.r0, op.b);
        try m.movImm64(.r1, expected_callee.bits);
        try m.cmp64(.r0, .r1);
        try m.branch(.ne, pre_call_bail_lbl);
    } else {
        try m.load64(.r1, abi.REG_CTX, global_ver_ptr_off);
        try m.load64(.r0, .r1, 0);
        try m.movImm64(.r2, cache_addr);
        try m.load64(.r2, .r2, jit_common.g_layout.cs_global_version_off);
        try m.cmp64(.r0, .r2);
        try m.branch(.ne, pre_call_bail_lbl);
    }

    try m.movImm64(.r1, target_addr);
    try m.load64(.r8, .r1, jit_fn_off);
    try m.test64(.r8, .r8);
    try m.branch(.eq, pre_call_bail_lbl);

    const arg_start = @as(usize, op.b) + 1;
    const str_mask = tb.jit_string_param_mask;
    if (has_borrowed_arg0) {
        try m.load64(.r0, abi.REG_REGS, callee_regs_off);
        try m.mov64(.r1, .r0);
        try m.shrImm64(.r1, 47);
        try m.cmpImm64(.r1, HEADER_STRING);
        try m.branch(.ne, pre_call_bail_lbl);
    } else {
        for (0..arg_count) |i_arg| {
            const ar = arg_start + i_arg;
            if (ar < 64 and reg_to_fp[ar] != null) continue;
            try m.load64(.r0, abi.REG_REGS, @intCast(ar * 8));
            if (i_arg < 32 and (str_mask & (@as(u32, 1) << @intCast(i_arg))) != 0) {
                const arg_ok_lbl = try m.createLabel();
                try m.cmp64(.r0, abi.REG_HEAP_BASE);
                try m.branch(.u_lt, arg_ok_lbl);
                try m.mov64(.r1, .r0);
                try m.shrImm64(.r1, 47);
                try m.cmpImm64(.r1, HEADER_STRING);
                try m.branch(.ne, pre_call_bail_lbl);
                m.bindLabel(arg_ok_lbl);
            } else {
                try m.cmp64(.r0, abi.REG_HEAP_BASE);
                try m.branch(.u_ge, pre_call_bail_lbl);
            }
        }
    }

    try m.lea(.r0, abi.REG_REGS, total_bytes);
    try m.load64(.r1, abi.REG_CTX, regs_limit_off);
    try m.cmp64(.r0, .r1);
    try m.branch(.u_gt, pre_call_bail_lbl);

    if (!has_borrowed_arg0) {
        for (0..arg_count) |i_arg| {
            const ar = arg_start + i_arg;
            if (ar < 64 and reg_to_fp[ar] != null) {
                try m.canonicalizeF64ToGpr(.r0, reg_to_fp[ar].?, .r1);
                try m.store64(abi.REG_REGS, callee_regs_off + @as(i32, @intCast(i_arg * 8)), .r0);
            } else {
                try m.load64(.r0, abi.REG_REGS, @intCast(ar * 8));
                try m.store64(abi.REG_REGS, callee_regs_off + @as(i32, @intCast(i_arg * 8)), .r0);
            }
        }
    }

    try m.load64(.r2, abi.REG_CTX, regs_limit_off);
    try m.movImm64(.r1, cache_addr);
    try m.load64(.r1, .r1, closure_env_off);
    try m.subImm64(.sp, 16);
    try m.callCIndirect(.r8, &.{
        .{ .addr = .{ .base = abi.REG_REGS, .disp = callee_regs_off } },
        .{ .addr = .{ .base = .sp, .disp = 0 } },
        .{ .gpr = .r2 },
        .{ .gpr = .r1 },
        .{ .addr = .{ .base = abi.REG_CTX, .disp = ctx_jit_rt_off } },
    }, false);

    if (str_mask != 0) {
        for (0..arg_count) |i_arg| {
            if (i_arg < 32 and (str_mask & (@as(u32, 1) << @intCast(i_arg))) != 0) {
                try m.store64(abi.REG_REGS, callee_regs_off + @as(i32, @intCast(i_arg * 8)), abi.REG_BASE_TAG);
            }
        }
    }

    try m.test64(.r0, .r0);
    const call_ok_lbl = try m.createLabel();
    try m.branch(.eq, call_ok_lbl);

    try m.addImm64(.sp, 16);
    try m.jmp(bail_lbl);

    if (has_borrowed_arg0) {
        m.bindLabel(pre_call_bail_lbl);
        try m.store64(abi.REG_REGS, callee_regs_off, abi.REG_BASE_TAG);
        try m.jmp(bail_lbl);
    }

    m.bindLabel(call_ok_lbl);
    if (op.a < 64 and reg_to_fp[op.a] != null) {
        try m.loadF64(reg_to_fp[op.a].?, .sp, 0);
        try m.addImm64(.sp, 16);
        if (self.live_xmm3_reg != null and self.live_xmm3_reg.? != op.a) {
            self.next_live_xmm3 = self.live_xmm3_reg;
        }
        return;
    }

    const write_out_lbl = try m.createLabel();
    const heap_old_lbl = try m.createLabel();
    const deinit_call_lbl = try m.createLabel();

    try m.loadJsSlot(.r0, op.a);
    try m.cmp64(.r0, abi.REG_HEAP_BASE);
    try m.branch(.u_ge, heap_old_lbl);
    try m.jmp(write_out_lbl);

    m.bindLabel(heap_old_lbl);
    try m.mov64(.r1, .r0);
    try m.shrImm64(.r1, 47);
    try m.cmpImm64(.r1, HEADER_FUNCTION);
    try m.branch(.ne, deinit_call_lbl);

    try m.movImm64(.r1, JSValue.PTR_MASK);
    try m.and64(.r1, .r0);

    const rc_off: i32 = jit_common.g_layout.callable_rc_off;
    try m.load64(.r2, .r1, rc_off);
    try m.cmpImm64(.r2, 1);
    try m.branch(.u_le, deinit_call_lbl);

    try m.subImm64(.r2, 1);
    try m.store64(.r1, rc_off, .r2);
    try m.jmp(write_out_lbl);

    m.bindLabel(deinit_call_lbl);
    try m.callC(@intFromPtr(jit_common.g_helpers.deinit_slot.?), &.{
        .{ .addr = .{ .base = abi.REG_REGS, .disp = @intCast(@as(usize, op.a) * 8) } },
    }, false);

    m.bindLabel(write_out_lbl);
    try m.load64(.r0, .sp, 0);
    try m.addImm64(.sp, 16);
    try m.storeJsSlot(op.a, .r0);
}

pub noinline fn emitInlinedCall(
    self: *OsrCompiler,
    idx: usize,
    op: codeblock.Op,
    bail_lbl: Label,
    next_live_r8_i32: *?u8,
) !void {
    const m = self.m;
    const block = self.block;
    const reg_to_fp = &self.analysis.reg_to_fp;
    const cached_regs = &self.analysis.cached_regs;
    const cached_count = self.analysis.cached_count;
    const promoted = &self.analysis.promoted;
    const hoisted_arrs = &self.analysis.hoisted_arrs;
    const cs = &block.call_target_cache[op.c];
    const tb = cs.target_block.?;
    const caller_regs: usize = block.register_count;
    const total_regs = caller_regs + tb.register_count;
    const total_bytes: i32 = @intCast(total_regs * 8);

    const regs_limit_off: i32 = @intCast(@offsetOf(jit_common.abi_jit.OsrContext, "regs_limit"));
    const global_ver_ptr_off: i32 = ctx_global_ver_ptr_off;

    try m.lea(.r0, abi.REG_REGS, total_bytes);
    try m.load64(.r1, abi.REG_CTX, regs_limit_off);
    try m.cmp64(.r0, .r1);
    try m.branch(.u_gt, bail_lbl);

    const this_caller_reg: ?u8 = if (self.prepass.inlined_method_elision[idx]) |ime|
        (if (ime.eff_this_reg < 64) (self.cur_copy_src[ime.eff_this_reg] orelse ime.eff_this_reg) else ime.eff_this_reg)
    else if (cs.this_reg) |tr|
        (if (tr < 64) (self.cur_copy_src[tr] orelse tr) else tr)
    else
        null;

    if (op.opcode == .call_global) {
        try m.load64(.r1, abi.REG_CTX, global_ver_ptr_off);
        try m.load64(.r0, .r1, 0);
        try m.movImm64(.r2, @intFromPtr(cs.raw_cs orelse @as(*const anyopaque, @ptrCast(cs))));
        try m.load64(.r2, .r2, jit_common.g_layout.cs_global_version_off);
        try m.cmp64(.r0, .r2);
        try m.branch(.ne, bail_lbl);
    } else if (self.prepass.inlined_method_elision[idx]) |ime| {
        const eff_tr = this_caller_reg.?;
        if (eff_tr < 64 and reg_to_fp[eff_tr] != null) return error.CannotCompile;
        try m.loadJsSlot(.r0, eff_tr);
        try m.mov64(.r1, .r0);
        try m.shrImm64(.r1, 47);
        try m.cmpImm64(.r1, @intCast(HEADER_OBJECT));
        try m.branch(.ne, bail_lbl);

        try m.extractHeapPtr(.r0, .r1);
        try m.cmpMem64(.r0, abi.REG_CTX, ctx_global_obj_offset);
        try m.branch(.eq, bail_lbl);

        try m.loadZeroExt16(.r1, .r0, jit_common.zobj_cached_len_offset);
        try m.test64(.r1, .r1);
        try m.branch(.ne, bail_lbl);

        try m.load32(.r1, .r0, jit_common.zobj_shape_id_offset);
        try m.cmpImm32(.r1, @bitCast(ime.receiver_shape_id));
        try m.branch(.ne, bail_lbl);

        if (ime.is_proto) {
            try m.load64(.r1, .r0, jit_common.zobj_prototype_offset);
            try m.movImm64(.r2, ime.proto_ptr);
            try m.cmp64(.r1, .r2);
            try m.branch(.ne, bail_lbl);

            try m.loadZeroExt16(.r2, .r1, jit_common.raw_zobj_cached_len_offset);
            try m.test64(.r2, .r2);
            try m.branch(.ne, bail_lbl);

            try m.load32(.r2, .r1, jit_common.raw_zobj_shape_id_offset);
            try m.cmpImm32(.r2, @bitCast(ime.proto_shape_id));
            try m.branch(.ne, bail_lbl);

            try m.load64(.r2, .r1, jit_common.raw_zobj_entries_bytes_offset);
            try m.movImm64(.r3, ime.proto_bytes_ptr);
            try m.cmp64(.r2, .r3);
            try m.branch(.ne, bail_lbl);

            try m.movImm64(.r2, ime.proto_rec_addr);
            try m.testMem32Imm32(.r2, jit_common.prop_desc_offset, 8);
            try m.branch(.ne, bail_lbl);

            try m.load64(.r0, .r2, jit_common.prop_val_offset);
            try m.movImm64(.r1, ime.expected_callee_bits);
            try m.cmp64(.r0, .r1);
            try m.branch(.ne, bail_lbl);
        } else {
            try m.load64(.r1, .r0, jit_common.zobj_entries_len_offset);
            try m.cmpImm64(.r1, @intCast(ime.own_slot_idx));
            try m.branch(.u_le, bail_lbl);

            try m.load64(.r2, .r0, jit_common.zobj_entries_bytes_offset);
            try m.load64(.r1, .r0, jit_common.zobj_entries_cap_offset);
            if (jit_common.value_byte_offset_multiplier == 16) {
                try m.shlImm64(.r1, 4);
            } else {
                try m.imulImm64(.r1, .r1, @intCast(jit_common.value_byte_offset_multiplier));
            }
            try m.add64(.r2, .r1);

            const slot_off: i32 = @intCast(ime.own_slot_byte_off);
            try m.testMem32Imm32(.r2, slot_off + jit_common.prop_desc_offset, 8);
            try m.branch(.ne, bail_lbl);

            try m.load64(.r0, .r2, slot_off + jit_common.prop_val_offset);
            try m.movImm64(.r1, ime.expected_callee_bits);
            try m.cmp64(.r0, .r1);
            try m.branch(.ne, bail_lbl);
        }
    } else {
        const expected_callee = cs.callee orelse return error.CannotCompile;
        try m.loadJsSlot(.r0, op.b);
        try m.movImm64(.r1, expected_callee.bits);
        try m.cmp64(.r0, .r1);
        try m.branch(.ne, bail_lbl);

        if (this_caller_reg) |eff_tr| {
            if (eff_tr < 64 and reg_to_fp[eff_tr] != null) return error.CannotCompile;
            try m.loadJsSlot(.r0, eff_tr);
            try m.mov64(.r1, .r0);
            try m.shrImm64(.r1, 47);
            try m.cmpImm64(.r1, @intCast(HEADER_OBJECT));
            try m.branch(.ne, bail_lbl);

            try m.extractHeapPtr(.r0, .r1);
            try m.cmpMem64(.r0, abi.REG_CTX, ctx_global_obj_offset);
            try m.branch(.eq, bail_lbl);
        }
    }

    var callee_is_jump_target: [MAX_INLINED_CALLEE_OPS]bool = @splat(false);
    var c_labels: [MAX_INLINED_CALLEE_OPS]Label = undefined;
    for (0..tb.ops.len) |c_i| {
        c_labels[c_i] = try m.createLabel();
        const cop = tb.ops[c_i];
        const maybe_t: ?usize = switch (cop.opcode) {
            .jump, .jump_if_false, .jump_if_true => (@as(usize, cop.b) << 8) | cop.c,
            .jeq_local_const_false, .jlt_local_const_false, .jle_local_const_false, .jgt_local_const_false, .jge_local_const_false => c_i + @as(usize, cop.c),
            else => null,
        };
        if (maybe_t) |t| {
            if (t < tb.ops.len) callee_is_jump_target[t] = true;
        }
    }
    const inlined_done_lbl = try m.createLabel();

    var reg_alias: [MAX_INLINED_CALLEE_REGS]?u8 = @splat(null);
    for (0..tb.param_count) |p| {
        const raw_ar: u8 = @intCast(@as(usize, op.b) + 1 + p);
        reg_alias[p] = if (raw_ar < 64) (self.cur_copy_src[raw_ar] orelse raw_ar) else raw_ar;
    }

    if (tb.local_count > tb.param_count) {
        for (tb.param_count..tb.local_count) |loc_r| {
            try m.store64(abi.REG_REGS, @intCast((caller_regs + loc_r) * 8), abi.REG_BASE_TAG);
        }
    }

    const loadCalleeNumToFpr = struct {
        fn call(
            oc: *OsrCompiler,
            aliases: *const [MAX_INLINED_CALLEE_REGS]?u8,
            c_base: usize,
            c_reg: u8,
            target_fp: Fpr,
            b_lbl: Label,
        ) !void {
            if (aliases[c_reg]) |cr| {
                try oc.loadNumToFpr(cr, target_fp, b_lbl);
            } else {
                try oc.m.load64(.r0, abi.REG_REGS, @intCast((c_base + c_reg) * 8));
                try oc.m.branchIfNotNumber(.r0, b_lbl);
                try oc.m.bitcastGprToFpr(target_fp, .r0);
            }
        }
    }.call;

    const storeFprToCallee = struct {
        fn call(
            m_asm: *Masm,
            aliases: *[MAX_INLINED_CALLEE_REGS]?u8,
            c_base: usize,
            c_reg: u8,
            src_fp: Fpr,
        ) !void {
            aliases[c_reg] = null;
            try m_asm.canonicalizeF64ToGpr(.r0, src_fp, .r1);
            try m_asm.store64(abi.REG_REGS, @intCast((c_base + c_reg) * 8), .r0);
        }
    }.call;

    var c_skip: u8 = 0;
    for (0..tb.ops.len) |c_ip| {
        m.bindLabel(c_labels[c_ip]);
        if (callee_is_jump_target[c_ip]) {
            for (tb.param_count..MAX_INLINED_CALLEE_REGS) |r| {
                reg_alias[r] = null;
            }
        }
        if (c_skip > 0) {
            c_skip -= 1;
            continue;
        }
        const c_op = tb.ops[c_ip];
        const next_is_ret_self = (c_ip + 1 < tb.ops.len and !callee_is_jump_target[c_ip + 1] and tb.ops[c_ip + 1].opcode == .return_value and tb.ops[c_ip + 1].a == c_op.a);

        switch (c_op.opcode) {
            .nop => {},
            .load_this => {
                const tr = this_caller_reg.?;
                if (c_op.a >= tb.local_count) {
                    reg_alias[c_op.a] = tr;
                } else {
                    try m.loadJsSlot(.r0, tr);
                    try m.store64(abi.REG_REGS, @intCast((caller_regs + c_op.a) * 8), .r0);
                    reg_alias[c_op.a] = null;
                }
            },
            .load_undefined => {
                reg_alias[c_op.a] = null;
                try m.store64(abi.REG_REGS, @intCast((caller_regs + c_op.a) * 8), abi.REG_BASE_TAG);
            },
            .load_null => {
                reg_alias[c_op.a] = null;
                try m.movImm64(.r0, JSValue.NULL.bits);
                try m.store64(abi.REG_REGS, @intCast((caller_regs + c_op.a) * 8), .r0);
            },
            .load_true => {
                reg_alias[c_op.a] = null;
                try m.movImm64(.r0, JSValue.fromBool(true).bits);
                try m.store64(abi.REG_REGS, @intCast((caller_regs + c_op.a) * 8), .r0);
            },
            .load_false => {
                reg_alias[c_op.a] = null;
                try m.movImm64(.r0, JSValue.fromBool(false).bits);
                try m.store64(abi.REG_REGS, @intCast((caller_regs + c_op.a) * 8), .r0);
            },
            .load_const => {
                const c = tb.constants[c_op.b];
                const bits: u64 = switch (c) {
                    .number => |n| JSValue.fromNumber(n).bits,
                    .boolean => |b| JSValue.fromBool(b).bits,
                    else => unreachable,
                };
                if (c == .number and next_is_ret_self) {
                    try m.movImm64(.r0, bits);
                    try m.bitcastGprToFpr(.fp0, .r0);
                    try m.jmp(inlined_done_lbl);
                    c_skip = 1;
                } else {
                    reg_alias[c_op.a] = null;
                    try m.movImm64(.r0, bits);
                    try m.store64(abi.REG_REGS, @intCast((caller_regs + c_op.a) * 8), .r0);
                }
            },
            .move, .load_local, .store_local => {
                if (c_op.a >= tb.local_count and reg_alias[c_op.b] != null) {
                    reg_alias[c_op.a] = reg_alias[c_op.b];
                } else {
                    if (reg_alias[c_op.b]) |cr| {
                        if (cr < 64 and reg_to_fp[cr] != null) {
                            try m.canonicalizeF64ToGpr(.r0, reg_to_fp[cr].?, .r1);
                        } else if (self.live_xmm3_reg != null and self.live_xmm3_reg.? == cr) {
                            try m.canonicalizeF64ToGpr(.r0, .fp3, .r1);
                        } else {
                            try m.loadJsSlot(.r0, cr);
                        }
                    } else {
                        try m.load64(.r0, abi.REG_REGS, @intCast((caller_regs + c_op.b) * 8));
                    }
                    reg_alias[c_op.a] = null;
                    try m.store64(abi.REG_REGS, @intCast((caller_regs + c_op.a) * 8), .r0);
                }
            },
            .get_prop => {
                const key = constantName(tb, c_op.c).?;
                const maybe_cr = reg_alias[c_op.b];
                if (maybe_cr != null and maybe_cr.? < 64 and reg_to_fp[maybe_cr.?] != null) {
                    try m.jmp(bail_lbl);
                    continue;
                }
                const obj_byte_off: i32 = if (maybe_cr) |cr|
                    @intCast(@as(usize, cr) * 8)
                else
                    @intCast((caller_regs + c_op.b) * 8);

                if (std.mem.eql(u8, key, "length") and maybe_cr != null) {
                    if (hoisted_arrs.find(maybe_cr.?)) |h_slot| {
                        if (hoisted_arrs.kinds[h_slot].isPtrLen()) {
                            if (h_slot == 0 and hoisted_arrs.primary_in_regs) {
                                try m.int64ToF64(.fp0, .s1);
                            } else {
                                try m.load64(.r0, .sp, @intCast(h_slot * 16 + 8));
                                try m.int64ToF64(.fp0, .r0);
                            }
                            if (next_is_ret_self) {
                                try m.jmp(inlined_done_lbl);
                                c_skip = 1;
                            } else {
                                try storeFprToCallee(m, &reg_alias, caller_regs, c_op.a, .fp0);
                            }
                            continue;
                        }
                    }
                }

                const c_ic_addr = self.inlined_prop_ic_addrs[idx][c_ip];
                const c_ic_init = self.inlined_prop_ics_init[idx][c_ip];
                const gp_slow_lbl = try m.createLabel();
                const gp_done_lbl = try m.createLabel();

                if (maybe_cr != null and self.findCachedObjPtr(maybe_cr.?, c_ic_init.shape_id, c_ic_init.slot_idx, false) != null) {
                    const ptr_gpr = self.findCachedObjPtr(maybe_cr.?, c_ic_init.shape_id, c_ic_init.slot_idx, false).?;
                    try m.test64(ptr_gpr, ptr_gpr);
                    try m.branch(.eq, gp_slow_lbl);

                    const slot_off: i32 = @intCast(c_ic_init.slot_byte_off);
                    try m.testMem32Imm32(ptr_gpr, slot_off + jit_common.prop_desc_offset, 8);
                    try m.branch(.ne, gp_slow_lbl);

                    try m.load64(.r0, ptr_gpr, slot_off + jit_common.prop_val_offset);
                    try m.branchIfNotNumber(.r0, gp_slow_lbl);
                    try m.bitcastGprToFpr(.fp0, .r0);
                    try m.jmp(gp_done_lbl);
                } else {
                    try m.load64(.r0, abi.REG_REGS, obj_byte_off);
                    try m.mov64(.r1, .r0);
                    try m.shrImm64(.r1, 47);
                    try m.cmpImm64(.r1, @intCast(HEADER_OBJECT));
                    try m.branch(.ne, gp_slow_lbl);

                    try m.extractHeapPtr(.r0, .r1);

                    try m.cmpMem64(.r0, abi.REG_CTX, ctx_global_obj_offset);
                    try m.branch(.eq, gp_slow_lbl);

                    try m.loadZeroExt16(.r1, .r0, jit_common.zobj_cached_len_offset);
                    try m.test64(.r1, .r1);
                    try m.branch(.ne, gp_slow_lbl);

                    try m.movImm64(.r3, c_ic_addr);
                    try m.load32(.r1, .r3, osr_ic_shape_off);
                    try m.load32(.r2, .r0, jit_common.zobj_shape_id_offset);
                    try m.cmp32(.r2, .r1);
                    try m.branch(.ne, gp_slow_lbl);

                    try m.load32(.r1, .r3, osr_ic_slot_off);
                    try m.load64(.r2, .r0, jit_common.zobj_entries_len_offset);
                    try m.cmp64(.r1, .r2);
                    try m.branch(.u_ge, gp_slow_lbl);

                    try m.load64(.r2, .r0, jit_common.zobj_entries_bytes_offset);
                    try m.load64(.r1, .r0, jit_common.zobj_entries_cap_offset);
                    if (jit_common.value_byte_offset_multiplier == 16) {
                        try m.shlImm64(.r1, 4);
                    } else {
                        try m.imulImm64(.r1, .r1, @intCast(jit_common.value_byte_offset_multiplier));
                    }
                    try m.add64(.r2, .r1);
                    try m.load64(.r1, .r3, osr_ic_slot_byte_off);
                    try m.add64(.r2, .r1);

                    try m.testMem32Imm32(.r2, jit_common.prop_desc_offset, 8);
                    try m.branch(.ne, gp_slow_lbl);

                    try m.load64(.r0, .r2, jit_common.prop_val_offset);
                    try m.branchIfNotNumber(.r0, gp_slow_lbl);
                    try m.bitcastGprToFpr(.fp0, .r0);
                    try m.jmp(gp_done_lbl);
                }

                m.bindLabel(gp_slow_lbl);
                if (cached_count > 0) try emitFlushCached(m, cached_regs, cached_count);
                if (promoted.count > 0) try emitFlushPromoted(m, promoted);
                try m.load64(.r3, abi.REG_REGS, obj_byte_off);
                try m.callC(@intFromPtr(jit_common.g_helpers.get_prop_inlined_osr.?), &.{
                    .{ .gpr = abi.REG_CTX },
                    .{ .gpr = .r3 },
                    .{ .imm64 = @intFromPtr(key.ptr) },
                    .{ .imm64 = key.len },
                    .{ .imm64 = c_ic_addr },
                    .{ .addr = .{ .base = abi.REG_REGS, .disp = @intCast((caller_regs + c_op.a) * 8) } },
                }, false);
                if (cached_count > 0) try emitReloadCached(m, cached_regs, cached_count);
                if (promoted.count > 0) try emitReloadPromoted(m, promoted);
                if (self.cached_obj_ptrs[0] != null) try m.zero32(.r7);
                if (self.cached_obj_ptrs[1] != null) try m.zero32(.r8);
                try m.loadZeroExt8Reg(.r0, .r0);
                try m.test64(.r0, .r0);
                try m.branch(.ne, bail_lbl);
                if (self.live_r8_i32 != null and self.live_r8_i32.? != op.a) {
                    try self.loadNumToFpr(self.live_r8_i32.?, .fp0, bail_lbl);
                    try m.truncF64ToI32(.r5, .fp0);
                }
                if (self.live_xmm3_reg != null) {
                    try m.loadF64(.fp3, abi.REG_REGS, @intCast(@as(usize, self.live_xmm3_reg.?) * 8));
                }
                try m.loadF64(.fp0, abi.REG_REGS, @intCast((caller_regs + c_op.a) * 8));

                m.bindLabel(gp_done_lbl);
                if (next_is_ret_self) {
                    try m.jmp(inlined_done_lbl);
                    c_skip = 1;
                } else {
                    try storeFprToCallee(m, &reg_alias, caller_regs, c_op.a, .fp0);
                }
            },
            .get_elem_const, .get_elem => {
                const maybe_arr_cr = reg_alias[c_op.b];
                if (maybe_arr_cr != null and maybe_arr_cr.? < 64 and reg_to_fp[maybe_arr_cr.?] != null) {
                    try m.jmp(bail_lbl);
                    continue;
                }
                const arr_byte_off: i32 = if (maybe_arr_cr) |cr|
                    @intCast(@as(usize, cr) * 8)
                else
                    @intCast((caller_regs + c_op.b) * 8);

                if (c_op.opcode == .get_elem_const) {
                    const elem_idx: u32 = @intFromFloat(tb.constants[c_op.c].number);
                    try m.movImm32(.r1, elem_idx);
                } else {
                    try loadCalleeNumToFpr(self, &reg_alias, caller_regs, c_op.c, .fp0, bail_lbl);
                    try m.truncF64ToI32(.r1, .fp0);
                    try m.int32ToF64(.fp1, .r1);
                    try m.cmpF64(.fp0, .fp1);
                    try m.branch(.unordered, bail_lbl);
                    try m.branch(.ne, bail_lbl);
                    try m.test32(.r1, .r1);
                    try m.branch(.sign, bail_lbl);
                }

                if (maybe_arr_cr != null and hoisted_arrs.find(maybe_arr_cr.?) != null and hoisted_arrs.dense[hoisted_arrs.find(maybe_arr_cr.?).?]) {
                    const h_slot = hoisted_arrs.find(maybe_arr_cr.?).?;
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
                } else {
                    try m.load64(.r0, abi.REG_REGS, arr_byte_off);
                    try m.mov64(.r2, .r0);
                    try m.shrImm64(.r2, 47);
                    try m.cmpImm64(.r2, HEADER_ARRAY);
                    try m.branch(.ne, bail_lbl);

                    try m.extractHeapPtr(.r0, .r2);

                    try m.load64(.r2, .r0, jit_common.arr_holey_off);
                    try m.test64(.r2, .r2);
                    try m.branch(.ne, bail_lbl);

                    try m.load64(.r2, .r0, jit_common.arr_items_len_off);
                    try m.cmp64(.r1, .r2);
                    try m.branch(.u_ge, bail_lbl);

                    try m.load64(.r0, .r0, jit_common.arr_items_ptr_off);
                    try m.loadIndexed64(.r0, .r0, .r1, 0);
                }

                try m.branchIfNotNumber(.r0, bail_lbl);
                try m.bitcastGprToFpr(.fp0, .r0);
                if (next_is_ret_self) {
                    try m.jmp(inlined_done_lbl);
                    c_skip = 1;
                } else {
                    try storeFprToCallee(m, &reg_alias, caller_regs, c_op.a, .fp0);
                }
            },
            .add, .add_num, .sub_num, .mul_num, .div_num => {
                try loadCalleeNumToFpr(self, &reg_alias, caller_regs, c_op.b, .fp0, bail_lbl);
                try loadCalleeNumToFpr(self, &reg_alias, caller_regs, c_op.c, .fp1, bail_lbl);
                switch (c_op.opcode) {
                    .add, .add_num => try m.addF64(.fp0, .fp1),
                    .sub_num => try m.subF64(.fp0, .fp1),
                    .mul_num => try m.mulF64(.fp0, .fp1),
                    .div_num => try m.divF64(.fp0, .fp1),
                    else => unreachable,
                }
                if (next_is_ret_self) {
                    try m.jmp(inlined_done_lbl);
                    c_skip = 1;
                } else {
                    try storeFprToCallee(m, &reg_alias, caller_regs, c_op.a, .fp0);
                }
            },
            .mod_num => {
                try loadCalleeNumToFpr(self, &reg_alias, caller_regs, c_op.b, .fp0, bail_lbl);
                try loadCalleeNumToFpr(self, &reg_alias, caller_regs, c_op.c, .fp1, bail_lbl);
                try m.bitcastFprToGpr(.r0, .fp0);
                try m.shrImm64(.r0, 63);
                try m.test64(.r0, .r0);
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

                try m.bitcastFprToGpr(.r1, .fp1);
                try m.shrImm64(.r1, 63);
                try m.test64(.r1, .r1);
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

                try m.udiv64(.r1);
                try m.int64ToF64(.fp0, .r2);
                if (next_is_ret_self) {
                    try m.jmp(inlined_done_lbl);
                    c_skip = 1;
                } else {
                    try storeFprToCallee(m, &reg_alias, caller_regs, c_op.a, .fp0);
                }
            },
            .add_local_const, .sub_local_const => {
                const c_bits = JSValue.fromNumber(tb.constants[c_op.c].number).bits;
                try loadCalleeNumToFpr(self, &reg_alias, caller_regs, c_op.b, .fp0, bail_lbl);
                try m.movImm64(.r1, c_bits);
                try m.bitcastGprToFpr(.fp1, .r1);
                if (c_op.opcode == .add_local_const) {
                    try m.addF64(.fp0, .fp1);
                } else {
                    try m.subF64(.fp0, .fp1);
                }
                if (next_is_ret_self) {
                    try m.jmp(inlined_done_lbl);
                    c_skip = 1;
                } else {
                    try storeFprToCallee(m, &reg_alias, caller_regs, c_op.a, .fp0);
                }
            },
            .neg => {
                try loadCalleeNumToFpr(self, &reg_alias, caller_regs, c_op.b, .fp0, bail_lbl);
                try m.bitcastFprToGpr(.r0, .fp0);
                try m.movImm64(.r1, 0x8000_0000_0000_0000);
                try m.xor64(.r0, .r1);
                try m.bitcastGprToFpr(.fp0, .r0);
                if (next_is_ret_self) {
                    try m.jmp(inlined_done_lbl);
                    c_skip = 1;
                } else {
                    try storeFprToCallee(m, &reg_alias, caller_regs, c_op.a, .fp0);
                }
            },
            .not_bits => {
                try loadCalleeNumToFpr(self, &reg_alias, caller_regs, c_op.b, .fp0, bail_lbl);
                try m.truncF64ToI64(.r0, .fp0);
                try m.movImm64(.r2, 0x8000_0000_0000_0000);
                try m.cmp64(.r0, .r2);
                try m.branch(.eq, bail_lbl);
                try m.not32(.r0);
                try m.int32ToF64(.fp0, .r0);
                if (next_is_ret_self) {
                    try m.jmp(inlined_done_lbl);
                    c_skip = 1;
                } else {
                    try storeFprToCallee(m, &reg_alias, caller_regs, c_op.a, .fp0);
                }
            },
            .and_bits, .or_bits, .xor_bits, .shl, .shr, .ushr => {
                try loadCalleeNumToFpr(self, &reg_alias, caller_regs, c_op.b, .fp0, bail_lbl);
                try loadCalleeNumToFpr(self, &reg_alias, caller_regs, c_op.c, .fp1, bail_lbl);
                try m.truncF64ToI64(.r0, .fp0);
                try m.movImm64(.r2, 0x8000_0000_0000_0000);
                try m.cmp64(.r0, .r2);
                try m.branch(.eq, bail_lbl);
                try m.truncF64ToI64(.r1, .fp1);
                try m.cmp64(.r1, .r2);
                try m.branch(.eq, bail_lbl);
                switch (c_op.opcode) {
                    .and_bits => {
                        try m.and32(.r0, .r1);
                        try m.int32ToF64(.fp0, .r0);
                    },
                    .or_bits => {
                        try m.or32(.r0, .r1);
                        try m.int32ToF64(.fp0, .r0);
                    },
                    .xor_bits => {
                        try m.xor32(.r0, .r1);
                        try m.int32ToF64(.fp0, .r0);
                    },
                    .shl => {
                        try m.shl32ByR1(.r0);
                        try m.int32ToF64(.fp0, .r0);
                    },
                    .shr => {
                        try m.sar32ByR1(.r0);
                        try m.int32ToF64(.fp0, .r0);
                    },
                    .ushr => {
                        try m.shr32ByR1(.r0);
                        try m.int64ToF64(.fp0, .r0);
                    },
                    else => unreachable,
                }
                if (next_is_ret_self) {
                    try m.jmp(inlined_done_lbl);
                    c_skip = 1;
                } else {
                    try storeFprToCallee(m, &reg_alias, caller_regs, c_op.a, .fp0);
                }
            },
            .lt_num, .gt_num, .le_num, .ge_num, .eq, .ne, .loose_eq, .loose_ne => {
                try loadCalleeNumToFpr(self, &reg_alias, caller_regs, c_op.b, .fp0, bail_lbl);
                try loadCalleeNumToFpr(self, &reg_alias, caller_regs, c_op.c, .fp1, bail_lbl);
                if (c_ip + 1 < tb.ops.len and !callee_is_jump_target[c_ip + 1] and
                    (tb.ops[c_ip + 1].opcode == .jump_if_false or tb.ops[c_ip + 1].opcode == .jump_if_true) and
                    tb.ops[c_ip + 1].a == c_op.a)
                {
                    const jop = tb.ops[c_ip + 1];
                    const t_pc = (@as(usize, jop.b) << 8) | jop.c;
                    const eff_cmp_op: codeblock.Opcode = switch (c_op.opcode) {
                        .loose_eq => .eq,
                        .loose_ne => .ne,
                        else => c_op.opcode,
                    };
                    try emitFusedCmpBranch(m, eff_cmp_op, jop.opcode == .jump_if_true, c_labels[t_pc]);
                    c_skip = 1;
                } else {
                    reg_alias[c_op.a] = null;
                    try emitCmpToBool(m, c_op.opcode);
                    try m.store64(abi.REG_REGS, @intCast((caller_regs + c_op.a) * 8), .r0);
                }
            },
            .lt_local_const, .gt_local_const, .le_local_const, .ge_local_const, .eq_local_const => {
                const c_bits = JSValue.fromNumber(tb.constants[c_op.c].number).bits;
                try loadCalleeNumToFpr(self, &reg_alias, caller_regs, c_op.b, .fp0, bail_lbl);
                try m.movImm64(.r1, c_bits);
                try m.bitcastGprToFpr(.fp1, .r1);
                if (c_ip + 1 < tb.ops.len and !callee_is_jump_target[c_ip + 1] and
                    (tb.ops[c_ip + 1].opcode == .jump_if_false or tb.ops[c_ip + 1].opcode == .jump_if_true) and
                    tb.ops[c_ip + 1].a == c_op.a)
                {
                    const jop = tb.ops[c_ip + 1];
                    const t_pc = (@as(usize, jop.b) << 8) | jop.c;
                    try emitFusedCmpBranch(m, c_op.opcode, jop.opcode == .jump_if_true, c_labels[t_pc]);
                    c_skip = 1;
                } else {
                    reg_alias[c_op.a] = null;
                    try emitCmpToBool(m, c_op.opcode);
                    try m.store64(abi.REG_REGS, @intCast((caller_regs + c_op.a) * 8), .r0);
                }
            },
            .jeq_local_const_false,
            .jlt_local_const_false,
            .jle_local_const_false,
            .jgt_local_const_false,
            .jge_local_const_false,
            => {
                const c_bits = JSValue.fromNumber(tb.constants[c_op.b].number).bits;
                const t_pc = c_ip + @as(usize, c_op.c);
                try loadCalleeNumToFpr(self, &reg_alias, caller_regs, c_op.a, .fp0, bail_lbl);
                try m.movImm64(.r1, c_bits);
                try m.bitcastGprToFpr(.fp1, .r1);
                try emitFusedCmpBranch(m, switch (c_op.opcode) {
                    .jeq_local_const_false => .eq_local_const,
                    .jlt_local_const_false => .lt_local_const,
                    .jle_local_const_false => .le_local_const,
                    .jgt_local_const_false => .gt_local_const,
                    .jge_local_const_false => .ge_local_const,
                    else => unreachable,
                }, false, c_labels[t_pc]);
            },
            .not => {
                if (reg_alias[c_op.b]) |cr| {
                    if (cr < 64 and reg_to_fp[cr] != null) return error.CannotCompile;
                    _ = try emitSharedOp(m, tb, .{ .opcode = .not, .a = @intCast(caller_regs + c_op.a), .b = cr }, true, bail_lbl);
                } else {
                    _ = try emitSharedOp(m, tb, .{ .opcode = .not, .a = @intCast(caller_regs + c_op.a), .b = @intCast(caller_regs + c_op.b) }, true, bail_lbl);
                }
                reg_alias[c_op.a] = null;
            },
            .jump_if_false, .jump_if_true => {
                const t_pc = (@as(usize, c_op.b) << 8) | c_op.c;
                const cond_slot: u8 = if (reg_alias[c_op.a]) |cr| blk: {
                    if (cr < 64 and reg_to_fp[cr] != null) return error.CannotCompile;
                    break :blk cr;
                } else @intCast(caller_regs + c_op.a);
                try emitCondJump(m, c_op.opcode == .jump_if_true, cond_slot, c_labels[t_pc], bail_lbl);
            },
            .jump => {
                const t_pc = (@as(usize, c_op.b) << 8) | c_op.c;
                try m.jmp(c_labels[t_pc]);
            },
            .return_value => {
                try loadCalleeNumToFpr(self, &reg_alias, caller_regs, c_op.a, .fp0, bail_lbl);
                try m.jmp(inlined_done_lbl);
            },
            .return_undefined => {
                try m.jmp(bail_lbl);
            },
            else => unreachable,
        }
    }

    m.bindLabel(inlined_done_lbl);
    try self.storeFprToNum(op.a, .fp0, bail_lbl);
    if (self.live_r8_i32 != null and self.live_r8_i32.? != op.a) {
        next_live_r8_i32.* = self.live_r8_i32;
    }
}

pub noinline fn emitLoopOp(
    self: *OsrCompiler,
    idx: usize,
    ip: usize,
    op: codeblock.Op,
    bail_lbl: Label,
    next_live_r8_i32: *?u8,
) !void {
    switch (op.opcode) {
        .nop => {},
        .load_undefined, .load_const, .move, .load_local, .store_local, .to_prop_key => {
            try self.emitMoveOrConst(idx, ip, op, bail_lbl, next_live_r8_i32);
        },
        .get_elem, .get_elem_const => {
            self.cached_obj_ptrs = .{ null, null };
            try self.emitGetElem(idx, op, bail_lbl, next_live_r8_i32);
        },
        .set_elem, .set_elem_const, .new_array => {
            self.cached_obj_ptrs = .{ null, null };
            try self.emitSetElem(idx, op, bail_lbl, next_live_r8_i32);
        },
        .add, .add_num, .sub_num, .mul_num, .add_local_const, .sub_local_const, .div_num, .mod_num, .neg => {
            try self.emitArithAndMod(idx, ip, op, bail_lbl, next_live_r8_i32);
        },
        .not_bits, .and_bits, .or_bits, .xor_bits, .shl, .shr, .ushr => {
            try self.emitBitwiseOp(idx, op, bail_lbl, next_live_r8_i32);
        },
        .jump_if_false,
        .jump_if_true,
        .jeq_local_const_false,
        .jlt_local_const_false,
        .jle_local_const_false,
        .jgt_local_const_false,
        .jge_local_const_false,
        .lt_num,
        .gt_num,
        .le_num,
        .ge_num,
        .eq,
        .ne,
        .loose_eq,
        .loose_ne,
        .lt_local_const,
        .gt_local_const,
        .le_local_const,
        .ge_local_const,
        .eq_local_const,
        .jump,
        => {
            try self.emitComparisonOrBranch(idx, ip, op, bail_lbl);
        },
        .new_object, .set_prop, .set_prop_transition => {
            if (op.opcode == .new_object or op.opcode == .set_prop_transition) {
                self.cached_obj_ptrs = .{ null, null };
            }
            try self.emitSetObjectProp(ip, op, bail_lbl);
        },
        .get_prop, .load_global => {
            try self.emitGetPropOrGlobal(ip, op, bail_lbl, next_live_r8_i32);
        },
        .call, .call_global => {
            const is_intrinsic = (op.opcode == .call and ((op.c < self.block.call_target_cache.len and isMathIntrinsicCall(&self.block.call_target_cache[op.c])) or self.prepass.char_code_at_str_reg[idx] != null)) or self.prepass.inlined_calls[idx];
            if (!is_intrinsic) {
                self.cached_obj_ptrs = .{ null, null };
            }
            try self.emitCallOp(idx, op, bail_lbl, next_live_r8_i32);
        },
        else => {
            self.cached_obj_ptrs = .{ null, null };
            if (!(try emitSharedOp(self.m, self.block, op, true, bail_lbl))) {
                try self.m.jmp(bail_lbl);
            }
        },
    }
}

pub noinline fn emitExitsAndEpilogue(self: *OsrCompiler) !void {
    const m = self.m;
    const cached_regs = &self.analysis.cached_regs;
    const cached_count = self.analysis.cached_count;
    const promoted = &self.analysis.promoted;
    const has_preheader_bailout = (self.has_flush or self.analysis.hoisted_arrs.count > 0 or self.math_sqrt_guard_bits != null or self.has_char_code_at_guard);

    for (self.exit_stubs.items) |stub| {
        m.bindLabel(stub.label);
        try m.movImm32(.r0, stub.target_ip);
        if (self.has_flush) {
            try m.jmp(self.flush_and_exit);
        } else {
            try m.jmp(self.osr_epilogue);
        }
    }

    for (0..self.loop_len) |idx| {
        m.bindLabel(self.bailout_labels[idx]);
        try m.movImm32(.r0, self.bailout_target_ips[idx]);
        if (self.has_flush) {
            try m.jmp(self.flush_and_exit);
        } else {
            try m.jmp(self.osr_epilogue);
        }
    }

    if (self.has_flush) {
        m.bindLabel(self.flush_and_exit);
        if (cached_count > 0) {
            try emitFlushCached(m, cached_regs, cached_count);
        }
        if (promoted.count > 0) {
            try emitFlushPromoted(m, promoted);
        }
        try m.jmp(self.osr_epilogue);
    }

    if (has_preheader_bailout) {
        m.bindLabel(self.preheader_bailout);
        try m.movImm32(.r0, @intCast(self.start_ip));
        try m.jmp(self.osr_epilogue);
    }

    m.bindLabel(self.osr_epilogue);
    try m.addImm64(.sp, self.hoisted_stack_bytes);
    try m.restoreAbiCalleeSaved(true);
    try m.pop(.s5);
    try m.pop(.s4);
    try m.pop(.s3);
    try m.pop(.s2);
    try m.pop(.s1);
    try m.pop(.s0);
    try m.ret();
}
