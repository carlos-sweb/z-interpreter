//! FastIntAscii tier (int32 + ASCII string ops) for whole-function JIT.

const Allocator = @import("jit_common.zig").Allocator;
const abi_jit = @import("jit_common.zig").abi_jit;
const JSValue = @import("jit_common.zig").JSValue;
const codeblock = @import("jit_common.zig").codeblock;
const abi = @import("jit_common.zig").abi;
const Masm = @import("jit_common.zig").Masm;
const Gpr = @import("jit_common.zig").Gpr;
const Label = @import("jit_common.zig").Label;
const HEADER_STRING = @import("jit_common.zig").HEADER_STRING;
const str_data_ptr_off = @import("jit_common.zig").str_data_ptr_off;
const str_data_len_off = @import("jit_common.zig").str_data_len_off;
const zobj_shape_id_offset = @import("jit_common.zig").zobj_shape_id_offset;
const zobj_cached_len_offset = @import("jit_common.zig").zobj_cached_len_offset;
const zobj_entries_bytes_offset = @import("jit_common.zig").zobj_entries_bytes_offset;
const prop_val_offset = @import("jit_common.zig").prop_val_offset;
const prop_desc_offset = @import("jit_common.zig").prop_desc_offset;
const MAX_WHOLE_FN_STRING_OPS = @import("whole_fn.zig").MAX_WHOLE_FN_STRING_OPS;
const WholeFnStringAnalysis = @import("whole_fn.zig").WholeFnStringAnalysis;
const opUseDefMasks = @import("osr_analysis.zig").opUseDefMasks;
const computeBlockLiveOut = @import("osr_analysis.zig").computeBlockLiveOut;
const asExactInt32 = @import("osr_emit.zig").asExactInt32;

pub const fast_int_gprs = [10]Gpr{
    .r1, .r4, .r7, .r8, .s0, .s1, .s2, .s3, .s4, .s5,
};

const RegBounds = struct {
    min: i64 = -2147483648,
    max: i64 = 2147483647,

    inline fn isNonNeg(self: RegBounds) bool {
        return self.min >= 0;
    }

    inline fn isAsciiSubSafe(self: RegBounds, imm: i32) bool {
        return self.min >= 0 and self.max <= 127 and imm >= 0 and imm <= 127;
    }
};

const TernaryCmov = struct {
    cond_reg: u8,
    cmp_imm: i32,
    dst_reg: u8,
    final_reg: u8,
    true_imm: i32,
    false_src_reg: u8,
    false_add_imm: i32,
    end_ip: usize,
};

const FastIntOptAnalysis = struct {
    is_jump_target: [MAX_WHOLE_FN_STRING_OPS]bool = @splat(false),
    elide_char_bounds: [MAX_WHOLE_FN_STRING_OPS]bool = @splat(false),
    elide_sub_jo: [MAX_WHOLE_FN_STRING_OPS]bool = @splat(false),
    elide_mul_neg_zero: [MAX_WHOLE_FN_STRING_OPS]bool = @splat(false),
    mod_const_pos_divisor: [MAX_WHOLE_FN_STRING_OPS]i32 = @splat(0),
    mod_dividend_non_neg: [MAX_WHOLE_FN_STRING_OPS]bool = @splat(false),
    ternary_at: [MAX_WHOLE_FN_STRING_OPS]?TernaryCmov = @splat(null),
};

noinline fn analyzeFastIntOpts(
    block: *const codeblock.CodeBlock,
    str_analysis: *const WholeFnStringAnalysis,
) FastIntOptAnalysis {
    var out = FastIntOptAnalysis{};
    const n = block.ops.len;
    if (n == 0 or n > MAX_WHOLE_FN_STRING_OPS) return out;

    for (block.ops, 0..) |op, ip| {
        if (str_analysis.elided[ip]) continue;
        switch (op.opcode) {
            .jump => {
                const t = (@as(usize, op.b) << 8) | op.c;
                if (t < n) out.is_jump_target[t] = true;
            },
            .jeq_local_const_false,
            .jlt_local_const_false,
            .jle_local_const_false,
            .jgt_local_const_false,
            .jge_local_const_false,
            => {
                const t = ip + @as(usize, op.c);
                if (t < n) out.is_jump_target[t] = true;
            },
            else => {},
        }
    }

    // 1. Detect safe reverse string index loop:
    //    pre-loop: r_len = s.length; r_i = r_len - 1
    //    loop header at H: jge_local_const_false r_i, 0 -> exit E (whereops[E-1] is jump -> H)
    //    inside [H..E-1]: r_i is only written once by `sub_local_const r_i, r_i, 1` at the latch (E-2)
    //    and no interior jump enters after the header or skips the guard.
    var len_regs: u64 = 0;
    var len_minus_one_regs: u64 = 0;
    var header_ip: ?usize = null;
    for (block.ops, 0..) |op, ip| {
        if (str_analysis.elided[ip]) continue;
        if (out.is_jump_target[ip]) {
            header_ip = ip;
            break;
        }
        switch (op.opcode) {
            .get_prop => {
                if (str_analysis.get_prop_len_str[ip] != null and op.a < 64) {
                    len_regs |= (@as(u64, 1) << @intCast(op.a));
                    len_minus_one_regs &= ~(@as(u64, 1) << @intCast(op.a));
                }
            },
            .move, .load_local, .store_local => {
                if (op.a < 64 and op.b < 64) {
                    const b_bit = @as(u64, 1) << @intCast(op.b);
                    const a_bit = @as(u64, 1) << @intCast(op.a);
                    if ((len_regs & b_bit) != 0) len_regs |= a_bit else len_regs &= ~a_bit;
                    if ((len_minus_one_regs & b_bit) != 0) len_minus_one_regs |= a_bit else len_minus_one_regs &= ~a_bit;
                }
            },
            .sub_local_const => {
                if (op.a < 64 and op.b < 64) {
                    const imm = asExactInt32(block.constants[op.c].number).?;
                    const b_bit = @as(u64, 1) << @intCast(op.b);
                    const a_bit = @as(u64, 1) << @intCast(op.a);
                    if (imm == 1 and (len_regs & b_bit) != 0) {
                        len_minus_one_regs |= a_bit;
                    } else {
                        len_minus_one_regs &= ~a_bit;
                    }
                    len_regs &= ~a_bit;
                }
            },
            else => {
                const ud = opUseDefMasks(block, op);
                len_regs &= ~ud.def;
                len_minus_one_regs &= ~ud.def;
            },
        }
    }

    if (header_ip) |h_ip| {
        const hop = block.ops[h_ip];
        if (hop.opcode == .jge_local_const_false and hop.a < 64) {
            const guard_imm = asExactInt32(block.constants[hop.b].number).?;
            const exit_ip = h_ip + @as(usize, hop.c);
            const idx_reg = hop.a;
            const idx_bit = @as(u64, 1) << @intCast(idx_reg);
            if (guard_imm == 0 and (len_minus_one_regs & idx_bit) != 0 and exit_ip > h_ip + 2 and exit_ip <= n) {
                const back_ip = exit_ip - 1;
                const back_op = block.ops[back_ip];
                if (back_op.opcode == .jump and (((@as(usize, back_op.b) << 8) | back_op.c) == h_ip)) {
                    var idx_defs_in_loop: usize = 0;
                    var valid_latch_dec = false;
                    var has_outside_entry_into_body = false;
                    for (0..n) |j_ip| {
                        if (str_analysis.elided[j_ip]) continue;
                        const jop = block.ops[j_ip];
                        const tgt_opt: ?usize = switch (jop.opcode) {
                            .jump => (@as(usize, jop.b) << 8) | jop.c,
                            .jeq_local_const_false,
                            .jlt_local_const_false,
                            .jle_local_const_false,
                            .jgt_local_const_false,
                            .jge_local_const_false,
                            => j_ip + @as(usize, jop.c),
                            else => null,
                        };
                        if (tgt_opt) |t| {
                            if ((j_ip < h_ip or j_ip >= exit_ip) and (t > h_ip and t < exit_ip)) {
                                has_outside_entry_into_body = true;
                            }
                        }
                    }
                    for (h_ip + 1..back_ip) |b_ip| {
                        if (str_analysis.elided[b_ip]) continue;
                        const bop = block.ops[b_ip];
                        const ud = opUseDefMasks(block, bop);
                        if ((ud.def & idx_bit) != 0) {
                            idx_defs_in_loop += 1;
                            if (bop.opcode == .sub_local_const and bop.a == idx_reg and bop.b == idx_reg) {
                                const dec_imm = asExactInt32(block.constants[bop.c].number).?;
                                if (dec_imm == 1) valid_latch_dec = true;
                            }
                        }
                    }
                    if (!has_outside_entry_into_body and idx_defs_in_loop == 1 and valid_latch_dec) {
                        var seen_dec = false;
                        for (h_ip + 1..back_ip) |b_ip| {
                            if (str_analysis.elided[b_ip]) continue;
                            const bop = block.ops[b_ip];
                            if (bop.opcode == .sub_local_const and bop.a == idx_reg) {
                                seen_dec = true;
                            }
                            if (!seen_dec and bop.opcode == .call and str_analysis.char_code_at_str[b_ip] != null) {
                                const arg_r: u8 = bop.b + 1;
                                if (arg_r == idx_reg) {
                                    out.elide_char_bounds[b_ip] = true;
                                } else if (b_ip > h_ip + 1) {
                                    const prev = block.ops[b_ip - 1];
                                    if (!out.is_jump_target[b_ip] and (prev.opcode == .load_local or prev.opcode == .move) and prev.a == arg_r and prev.b == idx_reg) {
                                        out.elide_char_bounds[b_ip] = true;
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // 2. Detect simple ternary pattern:
    //    ip:   jeq_local_const_false r_cond, cmp_imm -> false_ip (ip + 3)
    //    ip+1: load_const r_tmp, true_imm
    //    ip+2: jump -> end_ip (ip + 4)
    //    ip+3: add_local_const r_tmp, r_src, add_imm  (or load_const r_tmp, false_imm)
    //    ip+4: (optional store_local / move r_dst, r_tmp when r_tmp is dead or overwritten)
    var t_ip: usize = 0;
    while (t_ip + 3 < n) : (t_ip += 1) {
        if (str_analysis.elided[t_ip]) continue;
        const op0 = block.ops[t_ip];
        if (op0.opcode != .jeq_local_const_false) continue;
        const false_ip = t_ip + @as(usize, op0.c);
        if (false_ip != t_ip + 3 or false_ip >= n) continue;
        if (out.is_jump_target[t_ip + 1] or out.is_jump_target[t_ip + 2]) continue;
        if (str_analysis.elided[t_ip + 1] or str_analysis.elided[t_ip + 2] or str_analysis.elided[t_ip + 3]) continue;
        const op1 = block.ops[t_ip + 1];
        const op2 = block.ops[t_ip + 2];
        const op3 = block.ops[t_ip + 3];
        if (op1.opcode != .load_const or op2.opcode != .jump) continue;
        const join_ip = (@as(usize, op2.b) << 8) | op2.c;
        if (join_ip != t_ip + 4 or join_ip >= n) continue;
        if (op3.opcode != .add_local_const or op3.a != op1.a) continue;
        const cmp_imm = asExactInt32(block.constants[op0.b].number).?;
        const true_imm = asExactInt32(block.constants[op1.b].number).?;
        const add_imm = asExactInt32(block.constants[op3.c].number).?;
        var final_reg = op1.a;
        var end_ip = t_ip + 3;
        if (t_ip + 4 < n and !out.is_jump_target[t_ip + 4] and !str_analysis.elided[t_ip + 4]) {
            const op4 = block.ops[t_ip + 4];
            if ((op4.opcode == .store_local or op4.opcode == .move or op4.opcode == .load_local) and op4.b == op1.a and op4.a == op0.a) {
                final_reg = op4.a;
                end_ip = t_ip + 4;
            }
        }
        out.ternary_at[t_ip] = .{
            .cond_reg = op0.a,
            .cmp_imm = cmp_imm,
            .dst_reg = op1.a,
            .final_reg = final_reg,
            .true_imm = true_imm,
            .false_src_reg = op3.b,
            .false_add_imm = add_imm,
            .end_ip = end_ip,
        };
    }

    // 3. Forward abstract range analysis for:
    //    - ASCII subtraction without overflow (`(s.charCodeAt(i) - 48)`)
    //    - non-negative multiplication without -0 check (`imul`)
    //    - constant positive divisor & non-negative dividend for magic `% k`
    var bounds: [16]RegBounds = @splat(.{});
    var exact_const: [16]?i32 = @splat(null);
    // Narrow loop-invariant non-negative registers (e.g. `m` initialized to 2 and updated via ternary 2..7 or `t` initialized to 0 and accumulated with >= 0)
    var possibly_negative_mask: u64 = 0;
    for (block.ops, 0..) |op, ip| {
        if (str_analysis.elided[ip]) continue;
        switch (op.opcode) {
            .load_const => {
                const imm = asExactInt32(block.constants[op.b].number).?;
                if (imm < 0 and op.a < 64) possibly_negative_mask |= (@as(u64, 1) << @intCast(op.a));
            },
            .sub_num, .sub_local_const => {
                if (op.a < 64) possibly_negative_mask |= (@as(u64, 1) << @intCast(op.a));
            },
            .add_local_const => {
                const imm = asExactInt32(block.constants[op.c].number).?;
                if (imm < 0 and op.a < 64) possibly_negative_mask |= (@as(u64, 1) << @intCast(op.a));
            },
            .move, .load_local, .store_local => {
                if (op.a < 64 and op.b < 64) {
                    if ((possibly_negative_mask & (@as(u64, 1) << @intCast(op.b))) != 0) {
                        possibly_negative_mask |= (@as(u64, 1) << @intCast(op.a));
                    }
                }
            },
            .add, .add_num, .mul_num, .mod_num => {
                if (op.a < 64 and op.b < 64 and op.c < 64) {
                    const b_neg = (possibly_negative_mask & (@as(u64, 1) << @intCast(op.b))) != 0;
                    const c_neg = (possibly_negative_mask & (@as(u64, 1) << @intCast(op.c))) != 0;
                    if (b_neg or c_neg) possibly_negative_mask |= (@as(u64, 1) << @intCast(op.a));
                }
            },
            else => {},
        }
    }

    for (block.ops, 0..) |op, ip| {
        if (str_analysis.elided[ip]) continue;
        if (out.is_jump_target[ip]) {
            for (1..16) |r| {
                exact_const[r] = null;
                if ((possibly_negative_mask & (@as(u64, 1) << @intCast(r))) == 0) {
                    bounds[r] = .{ .min = 0, .max = 2147483647 };
                } else {
                    bounds[r] = .{};
                }
            }
        }
        switch (op.opcode) {
            .load_const => {
                const imm = asExactInt32(block.constants[op.b].number).?;
                if (op.a < 16) {
                    bounds[op.a] = .{ .min = imm, .max = imm };
                    exact_const[op.a] = imm;
                }
            },
            .get_prop => {
                if (op.a < 16) {
                    bounds[op.a] = .{ .min = 0, .max = 64 };
                    exact_const[op.a] = null;
                }
            },
            .call => {
                if (op.a < 16) {
                    bounds[op.a] = .{ .min = 0, .max = 127 };
                    exact_const[op.a] = null;
                }
            },
            .move, .load_local, .store_local => {
                if (op.a < 16 and op.b < 16) {
                    bounds[op.a] = bounds[op.b];
                    exact_const[op.a] = exact_const[op.b];
                }
            },
            .sub_local_const => {
                const imm = asExactInt32(block.constants[op.c].number).?;
                if (op.a < 16 and op.b < 16) {
                    if (bounds[op.b].isAsciiSubSafe(imm)) {
                        out.elide_sub_jo[ip] = true;
                        bounds[op.a] = .{
                            .min = bounds[op.b].min - imm,
                            .max = bounds[op.b].max - imm,
                        };
                    } else {
                        bounds[op.a] = .{};
                    }
                    exact_const[op.a] = null;
                }
            },
            .add_local_const => {
                const imm = asExactInt32(block.constants[op.c].number).?;
                if (op.a < 16 and op.b < 16) {
                    if (bounds[op.b].min >= 0 and imm >= 0) {
                        bounds[op.a] = .{ .min = 0, .max = 2147483647 };
                    } else {
                        bounds[op.a] = .{};
                    }
                    exact_const[op.a] = null;
                }
            },
            .mul_num => {
                if (op.a < 16 and op.b < 16 and op.c < 16) {
                    const b_pos_strict = bounds[op.b].min > 0;
                    const c_pos_strict = bounds[op.c].min > 0;
                    const both_non_neg = bounds[op.b].isNonNeg() and bounds[op.c].isNonNeg();
                    if (both_non_neg or b_pos_strict or c_pos_strict) {
                        out.elide_mul_neg_zero[ip] = true;
                    }
                    if (both_non_neg) {
                        bounds[op.a] = .{ .min = 0, .max = 2147483647 };
                    } else {
                        bounds[op.a] = .{};
                    }
                    exact_const[op.a] = null;
                }
            },
            .add, .add_num => {
                if (op.a < 16 and op.b < 16 and op.c < 16) {
                    if (bounds[op.b].isNonNeg() and bounds[op.c].isNonNeg()) {
                        bounds[op.a] = .{ .min = 0, .max = 2147483647 };
                    } else {
                        bounds[op.a] = .{};
                    }
                    exact_const[op.a] = null;
                }
            },
            .sub_num => {
                if (op.a < 16) {
                    bounds[op.a] = .{};
                    exact_const[op.a] = null;
                }
            },
            .mod_num => {
                if (op.a < 16 and op.b < 16 and op.c < 16) {
                    if (exact_const[op.c]) |div_k| {
                        if (div_k > 1 and div_k <= 1024) {
                            out.mod_const_pos_divisor[ip] = div_k;
                        }
                    }
                    if (bounds[op.b].isNonNeg()) {
                        out.mod_dividend_non_neg[ip] = true;
                    }
                    bounds[op.a] = .{ .min = 0, .max = 2147483647 };
                    exact_const[op.a] = null;
                }
            },
            else => {},
        }
    }

    return out;
}

pub noinline fn canCompileFastIntAscii(
    allocator: Allocator,
    block: *const codeblock.CodeBlock,
    str_analysis: *const WholeFnStringAnalysis,
) bool {
    if (block.param_count != 1 or str_analysis.param_mask != 1) return false;
    if (block.register_count < 2 or block.register_count > 11) return false;
    if (block.local_count > block.register_count) return false;
    if (block.ops.len == 0 or block.ops.len > MAX_WHOLE_FN_STRING_OPS) return false;

    for (block.ops, 0..) |op, ip| {
        if (str_analysis.elided[ip]) continue;
        switch (op.opcode) {
            .nop, .return_undefined => {},
            .load_const => {
                if (op.a == 0 or op.a >= block.register_count or op.b >= block.constants.len) return false;
                if (block.constants[op.b] != .number) return false;
                if (asExactInt32(block.constants[op.b].number) == null) return false;
            },
            .get_prop => {
                if (op.a == 0 or op.a >= block.register_count) return false;
                if (str_analysis.get_prop_len_str[ip] == null or str_analysis.get_prop_len_str[ip].? != 0) return false;
            },
            .call => {
                if (op.a == 0 or op.a >= block.register_count) return false;
                if (str_analysis.char_code_at_str[ip] == null or str_analysis.char_code_at_str[ip].? != 0) return false;
                const arg_r = @as(usize, op.b) + 1;
                if (arg_r == 0 or arg_r >= block.register_count) return false;
            },
            .move, .load_local, .store_local => {
                if (op.a == 0 or op.b == 0 or op.a >= block.register_count or op.b >= block.register_count) return false;
            },
            .add, .add_num, .sub_num, .mul_num, .mod_num => {
                if (op.a == 0 or op.b == 0 or op.c == 0) return false;
                if (op.a >= block.register_count or op.b >= block.register_count or op.c >= block.register_count) return false;
            },
            .add_local_const, .sub_local_const => {
                if (op.a == 0 or op.b == 0 or op.a >= block.register_count or op.b >= block.register_count) return false;
                if (op.c >= block.constants.len or block.constants[op.c] != .number) return false;
                if (asExactInt32(block.constants[op.c].number) == null) return false;
            },
            .jeq_local_const_false,
            .jlt_local_const_false,
            .jle_local_const_false,
            .jgt_local_const_false,
            .jge_local_const_false,
            => {
                if (op.a == 0 or op.a >= block.register_count or op.b >= block.constants.len) return false;
                if (block.constants[op.b] != .number) return false;
                if (asExactInt32(block.constants[op.b].number) == null) return false;
                if (ip + @as(usize, op.c) >= block.ops.len) return false;
            },
            .jump => {
                const target = (@as(usize, op.b) << 8) | op.c;
                if (target >= block.ops.len) return false;
            },
            .return_value => {
                if (op.a == 0 or op.a >= block.register_count) return false;
            },
            else => return false,
        }
    }

    const live_out = computeBlockLiveOut(allocator, block) catch return false;
    defer allocator.free(live_out);
    const ud0 = opUseDefMasks(block, block.ops[0]);
    const live_in_0 = ud0.use | (live_out[0] & ~ud0.def);
    var init_allowed_mask: u64 = 1;
    var scan_ip: usize = 0;
    while (scan_ip < block.ops.len) : (scan_ip += 1) {
        if (str_analysis.elided[scan_ip]) continue;
        const sop = block.ops[scan_ip];
        switch (sop.opcode) {
            .nop => {},
            .load_const => {
                if (sop.a < 64) init_allowed_mask |= (@as(u64, 1) << @intCast(sop.a));
            },
            .get_prop => {
                if (sop.a < 64) init_allowed_mask |= (@as(u64, 1) << @intCast(sop.a));
            },
            .move, .load_local, .store_local => {
                if (sop.b < 64 and (init_allowed_mask & (@as(u64, 1) << @intCast(sop.b))) != 0) {
                    if (sop.a < 64) init_allowed_mask |= (@as(u64, 1) << @intCast(sop.a));
                } else break;
            },
            .add_local_const, .sub_local_const => {
                if (sop.b < 64 and (init_allowed_mask & (@as(u64, 1) << @intCast(sop.b))) != 0) {
                    if (sop.a < 64) init_allowed_mask |= (@as(u64, 1) << @intCast(sop.a));
                } else break;
            },
            else => break,
        }
    }
    if ((live_in_0 & ~init_allowed_mask) != 0) return false;

    return true;
}

pub noinline fn emitInlineCharCodeAtGuard(
    m: *Masm,
    guard: *const abi_jit.StringCharCodeAtGuard,
    slow_lbl: Label,
) !void {
    try m.movImm64(.r0, guard.sproto_box_addr);
    try m.load32(.r7, .r0, zobj_shape_id_offset);
    try m.cmpImm32(.r7, @bitCast(guard.expected_shape_id));
    try m.branch(.ne, slow_lbl);

    try m.loadZeroExt16(.r7, .r0, zobj_cached_len_offset);
    try m.test64(.r7, .r7);
    try m.branch(.ne, slow_lbl);

    try m.load64(.r7, .r0, zobj_entries_bytes_offset);
    try m.movImm64(.r8, guard.expected_bytes_addr);
    try m.cmp64(.r7, .r8);
    try m.branch(.ne, slow_lbl);

    try m.movImm64(.r0, guard.rec_addr);
    try m.testMem32Imm32(.r0, prop_desc_offset, 8);
    try m.branch(.ne, slow_lbl);

    try m.load64(.r7, .r0, prop_val_offset);
    try m.movImm64(.r8, guard.expected_val_bits);
    try m.cmp64(.r7, .r8);
    try m.branch(.ne, slow_lbl);
}

pub noinline fn emitFastIntAsciiTier(
    allocator: Allocator,
    m: *Masm,
    block: *const codeblock.CodeBlock,
    str_analysis: *const WholeFnStringAnalysis,
    guard_opt: ?abi_jit.StringCharCodeAtGuard,
    general_entry_lbl: Label,
) !void {
    var fast_op_labels = try allocator.alloc(Label, block.ops.len);
    defer allocator.free(fast_op_labels);
    for (0..block.ops.len) |i| {
        fast_op_labels[i] = try m.createLabel();
    }

    const fast_bailout = try m.createLabel();
    const ascii_check_general = try m.createLabel();
    const ascii_byte_loop = try m.createLabel();
    const ascii_ok = try m.createLabel();
    const restore_and_general_entry = try m.createLabel();
    const restore_args_and_general_entry = try m.createLabel();

    // Preserve incoming C-ABI arguments BEFORE clobbering any scratch GPR
    // (on AArch64 ARG0..ARG3 are r0..r3; on Win64 ARG0..ARG3 are r1,r2,r5,r6).
    // Only fp1..fp3 are touched so caller's cached fp4..fp15 stay intact.
    // `.r3` is unused in the FastIntAscii body and holds `out` (zero-cost on SysV where ARG1 == .r3).
    try m.bitcastGprToFpr(.fp1, abi.ARG0); // regs
    try m.bitcastGprToFpr(.fp2, abi.ARG2); // regs_limit
    try m.bitcastGprToFpr(.fp3, abi.ARG3); // env
    try m.mov64(.r3, abi.ARG1); // out

    const frame_bytes: i32 = @intCast(@as(usize, block.register_count) * 8);
    try m.bitcastFprToGpr(.r0, .fp1);
    try m.lea(.r0, .r0, frame_bytes);
    try m.bitcastFprToGpr(.r7, .fp2);
    try m.cmp64(.r0, .r7);
    try m.branch(.u_gt, fast_bailout);

    if (str_analysis.has_char_code_at) {
        if (guard_opt) |g| {
            try emitInlineCharCodeAtGuard(m, &g, restore_args_and_general_entry);
        } else {
            try m.jmp(restore_args_and_general_entry);
        }
    }

    try m.bitcastFprToGpr(.r0, .fp1);
    try m.load64(.r0, .r0, 0);
    try m.mov64(.r7, .r0);
    try m.shrImm64(.r7, 47);
    try m.cmpImm64(.r7, HEADER_STRING);
    try m.branch(.ne, fast_bailout);

    try m.extractHeapPtr(.r0, .r7);
    try m.load64(.r5, .r0, str_data_ptr_off); // str_data_ptr
    try m.load64(.r6, .r0, str_data_len_off); // str_data_len
    try m.cmpImm64(.r6, 64);
    try m.branch(.u_gt, restore_args_and_general_entry);

    try m.cmpImm64(.r6, 8);
    try m.branch(.ne, ascii_check_general);
    try m.load64(.r0, .r5, 0);
    try m.movImm64(.r8, 0x8080_8080_8080_8080);
    try m.test64(.r0, .r8);
    try m.branch(.ne, restore_args_and_general_entry);
    try m.jmp(ascii_ok);

    m.bindLabel(ascii_check_general);
    try m.zero32(.r0);
    m.bindLabel(ascii_byte_loop);
    try m.cmp64(.r0, .r6);
    try m.branch(.u_ge, ascii_ok);
    try m.loadIndexedZeroExt8(.r7, .r5, .r0, 0);
    try m.cmpImm32(.r7, 0x80);
    try m.branch(.u_ge, restore_args_and_general_entry);
    try m.addImm64(.r0, 1);
    try m.jmp(ascii_byte_loop);

    m.bindLabel(ascii_ok);

    const num_int_regs: usize = @as(usize, block.register_count) - 1;
    const callee_saved_used: usize = if (num_int_regs > 4) num_int_regs - 4 else 0;
    for (0..callee_saved_used) |cs_i| {
        try m.push(fast_int_gprs[4 + cs_i]);
    }

    const opts = analyzeFastIntOpts(block, str_analysis);

    var ip: usize = 0;
    while (ip < block.ops.len) : (ip += 1) {
        m.bindLabel(fast_op_labels[ip]);
        if (str_analysis.elided[ip]) continue;
        if (opts.ternary_at[ip]) |tern| {
            const r_cond = fast_int_gprs[tern.cond_reg - 1];
            const r_dst = fast_int_gprs[tern.dst_reg - 1];
            const r_final = fast_int_gprs[tern.final_reg - 1];
            const r_fsrc = fast_int_gprs[tern.false_src_reg - 1];
            try m.mov32(.r0, r_fsrc);
            try m.addImm32(.r0, tern.false_add_imm);
            try m.branch(.overflow, restore_and_general_entry);
            try m.movImm32(.r2, @bitCast(tern.true_imm));
            try m.cmpImm32(r_cond, tern.cmp_imm);
            try m.cmov32(.eq, .r0, .r2);
            try m.mov32(r_dst, .r0);
            if (r_final != r_dst) {
                try m.mov32(r_final, .r0);
            }
            ip = tern.end_ip;
            continue;
        }
        const op = block.ops[ip];
        switch (op.opcode) {
            .nop => {},
            .load_const => {
                const imm = asExactInt32(block.constants[op.b].number).?;
                const ra = fast_int_gprs[op.a - 1];
                if (imm == 0) {
                    try m.zero32(ra);
                } else {
                    try m.movImm32(ra, @bitCast(imm));
                }
            },
            .get_prop => {
                const ra = fast_int_gprs[op.a - 1];
                try m.mov32(ra, .r6);
            },
            .call => {
                const arg_r: u8 = op.b + 1;
                const r_idx = fast_int_gprs[arg_r - 1];
                const ra = fast_int_gprs[op.a - 1];
                if (!opts.elide_char_bounds[ip]) {
                    try m.cmp32(r_idx, .r6);
                    try m.branch(.u_ge, restore_and_general_entry);
                }
                try m.loadIndexedZeroExt8(ra, .r5, r_idx, 0);
            },
            .move, .load_local, .store_local => {
                const ra = fast_int_gprs[op.a - 1];
                const rb = fast_int_gprs[op.b - 1];
                if (ra != rb) {
                    try m.mov32(ra, rb);
                }
            },
            .add, .add_num, .sub_num, .mul_num => {
                const ra = fast_int_gprs[op.a - 1];
                const rb = fast_int_gprs[op.b - 1];
                const rc = fast_int_gprs[op.c - 1];
                try m.mov32(.r0, rb);
                switch (op.opcode) {
                    .add, .add_num => {
                        try m.add32(.r0, rc);
                        try m.branch(.overflow, restore_and_general_entry);
                    },
                    .sub_num => {
                        try m.sub32(.r0, rc);
                        try m.branch(.overflow, restore_and_general_entry);
                    },
                    .mul_num => {
                        try m.imul32(.r0, rc);
                        try m.branch(.overflow, restore_and_general_entry);
                        if (!opts.elide_mul_neg_zero[ip]) {
                            const mul_nz_lbl = try m.createLabel();
                            try m.test32(.r0, .r0);
                            try m.branch(.ne, mul_nz_lbl);
                            try m.mov32(.r2, rb);
                            try m.or32(.r2, rc);
                            try m.test32(.r2, .r2);
                            try m.branch(.sign, restore_and_general_entry);
                            m.bindLabel(mul_nz_lbl);
                        }
                    },
                    else => unreachable,
                }
                try m.mov32(ra, .r0);
            },
            .add_local_const, .sub_local_const => {
                const imm = asExactInt32(block.constants[op.c].number).?;
                const ra = fast_int_gprs[op.a - 1];
                const rb = fast_int_gprs[op.b - 1];
                if (ra != rb) {
                    try m.mov32(ra, rb);
                }
                if (op.opcode == .add_local_const) {
                    try m.addImm32(ra, imm);
                } else {
                    try m.subImm32(ra, imm);
                }
                if (!(op.opcode == .sub_local_const and opts.elide_sub_jo[ip])) {
                    try m.branch(.overflow, restore_and_general_entry);
                }
            },
            .mod_num => {
                const ra = fast_int_gprs[op.a - 1];
                const rb = fast_int_gprs[op.b - 1];
                const rc = fast_int_gprs[op.c - 1];
                const const_div = opts.mod_const_pos_divisor[ip];
                if (const_div > 1) {
                    const div_u: u64 = @intCast(const_div);
                    const magic: i32 = @intCast(((@as(u64, 1) << 32) + div_u - 1) / div_u);
                    try m.mov32(.r0, rb);
                    if (!opts.mod_dividend_non_neg[ip]) {
                        try m.test32(.r0, .r0);
                        try m.branch(.sign, restore_and_general_entry);
                    }
                    try m.imulImm64(.r2, .r0, magic);
                    try m.shrImm64(.r2, 32);
                    try m.imulImm64(.r2, .r2, const_div);
                    try m.sub32(.r0, .r2);
                    try m.mov32(ra, .r0);
                } else {
                    try m.mov32(.r0, rb);
                    if (!opts.mod_dividend_non_neg[ip]) {
                        try m.test32(.r0, .r0);
                        try m.branch(.sign, restore_and_general_entry);
                    }
                    try m.cmpImm32(rc, 0);
                    try m.branch(.s_le, restore_and_general_entry);
                    try m.udiv32(rc);
                    try m.mov32(ra, .r2);
                }
            },
            .jeq_local_const_false,
            .jlt_local_const_false,
            .jle_local_const_false,
            .jgt_local_const_false,
            .jge_local_const_false,
            => {
                const imm = asExactInt32(block.constants[op.b].number).?;
                const ra = fast_int_gprs[op.a - 1];
                const target_lbl = fast_op_labels[ip + @as(usize, op.c)];
                try m.cmpImm32(ra, imm);
                switch (op.opcode) {
                    .jeq_local_const_false => try m.branch(.ne, target_lbl),
                    .jlt_local_const_false => try m.branch(.s_ge, target_lbl),
                    .jle_local_const_false => try m.branch(.s_gt, target_lbl),
                    .jgt_local_const_false => try m.branch(.s_le, target_lbl),
                    .jge_local_const_false => try m.branch(.s_lt, target_lbl),
                    else => unreachable,
                }
            },
            .jump => {
                const target_pc = (@as(usize, op.b) << 8) | op.c;
                try m.jmp(fast_op_labels[target_pc]);
            },
            .return_value => {
                const ra = fast_int_gprs[op.a - 1];
                try m.int32ToF64(.fp0, ra);
                try m.storeF64(.r3, 0, .fp0);
                var rev_i: usize = callee_saved_used;
                while (rev_i > 0) {
                    rev_i -= 1;
                    try m.pop(fast_int_gprs[4 + rev_i]);
                }
                try m.zero32(.r0);
                try m.ret();
            },
            .return_undefined => {
                try m.movImm64(.r0, JSValue.UNDEFINED.bits);
                try m.store64(.r3, 0, .r0);
                try m.bitcastGprToFpr(.fp0, .r0);
                var rev_i: usize = callee_saved_used;
                while (rev_i > 0) {
                    rev_i -= 1;
                    try m.pop(fast_int_gprs[4 + rev_i]);
                }
                try m.zero32(.r0);
                try m.ret();
            },
            else => unreachable,
        }
    }

    m.bindLabel(restore_and_general_entry);
    var rev_i: usize = callee_saved_used;
    while (rev_i > 0) {
        rev_i -= 1;
        try m.pop(fast_int_gprs[4 + rev_i]);
    }
    m.bindLabel(restore_args_and_general_entry);
    // Restore ARG1 from .r3 first (before ARG3 overwrites .r3 on AArch64).
    try m.mov64(abi.ARG1, .r3);
    try m.bitcastFprToGpr(abi.ARG0, .fp1);
    try m.bitcastFprToGpr(abi.ARG2, .fp2);
    try m.bitcastFprToGpr(abi.ARG3, .fp3);
    try m.jmp(general_entry_lbl);

    m.bindLabel(fast_bailout);
    try m.movImm32(.r0, 1);
    try m.ret();
}
