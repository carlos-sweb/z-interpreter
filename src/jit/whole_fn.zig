//! Whole-function JIT tier: canCompile, compileImpl, compileFastSelfRec.

const std = @import("jit_common.zig").std;
const Allocator = @import("jit_common.zig").Allocator;
const abi_jit = @import("jit_common.zig").abi_jit;
const JSValue = @import("jit_common.zig").JSValue;
const codeblock = @import("jit_common.zig").codeblock;
const CodeAllocation = @import("jit_common.zig").CodeAllocation;
const abi = @import("jit_common.zig").abi;
const masm = @import("jit_common.zig").masm;
const Masm = @import("jit_common.zig").Masm;
const Fpr = @import("jit_common.zig").Fpr;
const Label = @import("jit_common.zig").Label;
const JitGlobalSlot = @import("jit_common.zig").JitGlobalSlot;
const jit_rt_global_ver_ptr_off = @import("jit_common.zig").jit_rt_global_ver_ptr_off;
const constantName = @import("jit_common.zig").constantName;
const emitGlobalSlotLookup = @import("jit_common.zig").emitGlobalSlotLookup;
const emitCondJump = @import("jit_common.zig").emitCondJump;
const emitSharedOp = @import("jit_common.zig").emitSharedOp;
const isKnownNum = @import("jit_common.zig").isKnownNum;
const isKnownNonHeap = @import("jit_common.zig").isKnownNonHeap;
const markNum = @import("jit_common.zig").markNum;
const clearReg = @import("jit_common.zig").clearReg;
const emitStringLengthToXmm0 = @import("jit_common.zig").emitStringLengthToXmm0;
const emitStringCharCodeAtFromXmm0 = @import("jit_common.zig").emitStringCharCodeAtFromXmm0;
const canCompileFastIntAscii = @import("fast_int_ascii.zig").canCompileFastIntAscii;
const emitFastIntAsciiTier = @import("fast_int_ascii.zig").emitFastIntAsciiTier;
const regBit64 = @import("osr_analysis.zig").regBit64;
const opUseDefMasks = @import("osr_analysis.zig").opUseDefMasks;

pub fn canUseFastSelfRec(block: *const codeblock.CodeBlock) bool {
    if (!comptime masm.is_supported_host) return false;
    if (block.exception_table.len > 0 or block.flags.has_try) return false;
    if (block.flags.is_generator or block.flags.is_async or block.flags.needs_arguments) return false;
    if (block.ops.len == 0) return false;
    if (block.param_count != 1) return false;
    if (block.register_count == 0 or block.register_count > 8) return false;
    if (block.local_count > block.register_count) return false;
    const bname = block.name orelse return false;

    var has_self_call = false;
    for (block.ops, 0..) |op, ip| {
        switch (op.opcode) {
            .nop => {},
            .jle_local_const_false, .jlt_local_const_false, .jge_local_const_false, .jgt_local_const_false, .jeq_local_const_false => {
                if (op.a >= block.register_count or op.b >= block.constants.len) return false;
                if (block.constants[op.b] != .number) return false;
                const target = ip + @as(usize, op.c);
                if (target >= block.ops.len) return false;
            },
            .add_local_const, .sub_local_const => {
                if (op.a >= block.register_count or op.b >= block.register_count or op.c >= block.constants.len) return false;
                if (block.constants[op.c] != .number) return false;
            },
            .add, .add_num, .sub_num, .mul_num, .div_num => {
                if (op.a >= block.register_count or op.b >= block.register_count or op.c >= block.register_count) return false;
            },
            .neg => {
                if (op.a >= block.register_count or op.b >= block.register_count) return false;
            },
            .load_const => {
                if (op.a >= block.register_count or op.b >= block.constants.len) return false;
                if (block.constants[op.b] != .number) return false;
            },
            .load_local, .move => {
                if (op.a >= block.register_count or op.b >= block.register_count) return false;
            },
            .jump => {
                const target = (@as(usize, op.b) << 8) | op.c;
                if (target >= block.ops.len) return false;
            },
            .loose_eq, .loose_ne, .eq, .ne => {
                if (op.a == 0 or op.a >= block.register_count or op.b >= block.register_count or op.c >= block.register_count) return false;
                if (ip + 1 >= block.ops.len) return false;
                const next_op = block.ops[ip + 1];
                if ((next_op.opcode != .jump_if_false and next_op.opcode != .jump_if_true) or next_op.a != op.a) return false;
            },
            .jump_if_false, .jump_if_true => {
                if (ip == 0) return false;
                const prev_op = block.ops[ip - 1];
                switch (prev_op.opcode) {
                    .loose_eq, .loose_ne, .eq, .ne => if (prev_op.a != op.a) return false,
                    else => return false,
                }
                const target = (@as(usize, op.b) << 8) | op.c;
                if (target >= block.ops.len) return false;
            },
            .return_value => {
                if (op.a >= block.register_count) return false;
            },
            .return_undefined => {},
            .call_global => {
                if (op.a >= block.register_count) return false;
                if (op.c >= block.call_target_cache.len) return false;
                const cs = &block.call_target_cache[op.c];
                if (cs.this_reg != null or cs.arg_count != 1) return false;
                const gname = cs.global_name orelse return false;
                if (!std.mem.eql(u8, gname, bname)) return false;
                if ((@as(usize, op.b) + 1 + 1) > block.register_count) return false;
                has_self_call = true;
            },
            else => return false,
        }
    }
    return has_self_call;
}

pub const MAX_WHOLE_FN_STRING_OPS = 256;

pub const WholeFnStringAnalysis = struct {
    param_mask: u32 = 0,
    has_char_code_at: bool = false,
    elided: [MAX_WHOLE_FN_STRING_OPS]bool = @splat(false),
    char_code_at_str: [MAX_WHOLE_FN_STRING_OPS]?u8 = @splat(null),
    get_prop_len_str: [MAX_WHOLE_FN_STRING_OPS]?u8 = @splat(null),
};

pub const CharCodeAtSpan = struct {
    gp_ip: usize,
    ld_ip: ?usize,
    str_reg: u8,
};

pub noinline fn findCharCodeAtGetProp(
    block: *const codeblock.CodeBlock,
    start_ip: usize,
    end_ip: usize,
    call_ip: usize,
) ?CharCodeAtSpan {
    const call_op = block.ops[call_ip];
    if (call_op.opcode != .call or call_op.c >= block.call_target_cache.len) return null;
    const cs = &block.call_target_cache[call_op.c];
    if (cs.arg_count != 1) return null;
    const this_r = cs.this_reg orelse return null;
    if (cs.callee) |cal| {
        const jit_common = @import("jit_common.zig");
        const expected = jit_common.g_helpers.str_char_code_at orelse return null;
        const callee_fn_ptr_h = jit_common.g_helpers.callee_fn_ptr orelse return null;
        const get_fn: *const fn (u64) callconv(.c) ?*const anyopaque = @ptrCast(@alignCast(callee_fn_ptr_h));
        if (get_fn(cal.bits) != expected) return null;
    }

    var found_gp: ?usize = null;
    var k = call_ip;
    while (k > start_ip) {
        k -= 1;
        const cand = block.ops[k];
        if (cand.opcode == .get_prop and cand.a == call_op.b and cand.b == this_r) {
            const prop_name = constantName(block, cand.c) orelse break;
            if (std.mem.eql(u8, prop_name, "charCodeAt")) {
                found_gp = k;
            }
            break;
        }
        const is_pure_arg_op = switch (cand.opcode) {
            .nop => true,
            .move,
            .load_local,
            .load_const,
            .load_true,
            .load_false,
            .neg,
            .not_bits,
            .add_local_const,
            .sub_local_const,
            .lt_local_const,
            .gt_local_const,
            .le_local_const,
            .ge_local_const,
            .eq_local_const,
            .get_prop,
            .get_elem_const,
            => cand.a != this_r and cand.a != call_op.b and cand.b != call_op.b,
            .add,
            .add_num,
            .sub_num,
            .mul_num,
            .div_num,
            .mod_num,
            .and_bits,
            .or_bits,
            .xor_bits,
            .shl,
            .shr,
            .ushr,
            .lt_num,
            .gt_num,
            .le_num,
            .ge_num,
            .eq,
            .ne,
            .get_elem,
            => cand.a != this_r and cand.a != call_op.b and cand.b != call_op.b and cand.c != call_op.b,
            else => false,
        };
        if (!is_pure_arg_op) break;
    }

    const gp_ip = found_gp orelse return null;
    var ld_ip: ?usize = null;
    var str_reg: u8 = this_r;
    if (gp_ip > start_ip and this_r >= block.local_count) {
        const prev = block.ops[gp_ip - 1];
        if ((prev.opcode == .load_local or prev.opcode == .move) and prev.a == this_r and prev.b != this_r) {
            var used_in_span = false;
            for (gp_ip + 1..call_ip) |m_ip| {
                const m_op = block.ops[m_ip];
                const ud = opUseDefMasks(block, m_op);
                if ((ud.use & regBit64(this_r)) != 0 or (ud.def & regBit64(prev.b)) != 0) {
                    used_in_span = true;
                    break;
                }
            }
            if (!used_in_span) {
                ld_ip = gp_ip - 1;
                str_reg = prev.b;
            }
        }
    }

    const span_first = ld_ip orelse gp_ip;
    for (start_ip..end_ip + 1) |j_ip| {
        const j_op = block.ops[j_ip];
        const maybe_tgt: ?usize = switch (j_op.opcode) {
            .jump, .jump_if_false, .jump_if_true, .jump_if_not_nullish => (@as(usize, j_op.b) << 8) | j_op.c,
            .jeq_local_const_false, .jlt_local_const_false, .jle_local_const_false, .jgt_local_const_false, .jge_local_const_false => j_ip + @as(usize, j_op.c),
            else => null,
        };
        if (maybe_tgt) |tgt| {
            if (tgt > span_first and tgt <= call_ip) return null;
        }
    }

    return .{
        .gp_ip = gp_ip,
        .ld_ip = ld_ip,
        .str_reg = str_reg,
    };
}

pub noinline fn isTempDeadOutsideSpan(
    block: *const codeblock.CodeBlock,
    span_start: usize,
    span_end: usize,
    temp_reg: u8,
) bool {
    if (temp_reg < block.local_count or temp_reg >= 64) return false;
    const len = block.ops.len;
    if (len == 0 or len > MAX_WHOLE_FN_STRING_OPS) return false;
    const t_bit = regBit64(temp_reg);

    var use_t: [MAX_WHOLE_FN_STRING_OPS]bool = @splat(false);
    var def_t: [MAX_WHOLE_FN_STRING_OPS]bool = @splat(false);
    for (block.ops, 0..) |op, ip| {
        if (ip >= span_start and ip <= span_end) {
            if (ip == span_end) {
                def_t[ip] = (op.opcode == .call and op.a == temp_reg) or (op.opcode == .get_prop and op.a == temp_reg);
            }
            continue;
        }
        const ud = opUseDefMasks(block, op);
        use_t[ip] = (ud.use & t_bit) != 0;
        def_t[ip] = (ud.def & t_bit) != 0;
    }

    var live_in: [MAX_WHOLE_FN_STRING_OPS]bool = @splat(false);
    var live_out: [MAX_WHOLE_FN_STRING_OPS]bool = @splat(false);
    var changed = true;
    while (changed) {
        changed = false;
        var pc = len;
        while (pc > 0) {
            pc -= 1;
            const op = block.ops[pc];
            const out: bool = switch (op.opcode) {
                .return_value, .return_undefined => false,
                .jump => blk: {
                    const t = (@as(usize, op.b) << 8) | op.c;
                    break :blk if (t < len) live_in[t] else false;
                },
                .jump_if_false, .jump_if_true, .jump_if_not_nullish => blk: {
                    const t = (@as(usize, op.b) << 8) | op.c;
                    const fall = if (pc + 1 < len) live_in[pc + 1] else false;
                    const br = if (t < len) live_in[t] else false;
                    break :blk fall or br;
                },
                .jeq_local_const_false,
                .jlt_local_const_false,
                .jle_local_const_false,
                .jgt_local_const_false,
                .jge_local_const_false,
                => blk: {
                    const t = pc + @as(usize, op.c);
                    const fall = if (pc + 1 < len) live_in[pc + 1] else false;
                    const br = if (t < len) live_in[t] else false;
                    break :blk fall or br;
                },
                else => if (pc + 1 < len) live_in[pc + 1] else false,
            };
            const inp = use_t[pc] or (out and !def_t[pc]);
            if (out != live_out[pc] or inp != live_in[pc]) {
                live_out[pc] = out;
                live_in[pc] = inp;
                changed = true;
            }
        }
    }

    if (live_in[0] or live_in[span_start]) return false;
    if (!def_t[span_end] and live_out[span_end]) return false;
    return true;
}

pub noinline fn analyzeWholeFnStrings(block: *const codeblock.CodeBlock) ?WholeFnStringAnalysis {
    var has_str_op = false;
    for (block.ops) |op| {
        if (op.opcode == .get_prop or op.opcode == .call) {
            has_str_op = true;
            break;
        }
    }
    var res = WholeFnStringAnalysis{};
    if (!has_str_op) return res;
    if (block.param_count == 0 or block.ops.len == 0 or block.ops.len > MAX_WHOLE_FN_STRING_OPS) return null;

    for (block.ops, 0..) |op, ip| {
        if (op.opcode == .call) {
            const span = findCharCodeAtGetProp(block, 0, block.ops.len - 1, ip) orelse return null;
            if (span.str_reg >= block.param_count or span.str_reg >= 32) return null;
            const gp_op = block.ops[span.gp_ip];
            if (gp_op.a < block.local_count) return null;
            if (span.ld_ip) |ld| {
                if (!isTempDeadOutsideSpan(block, ld, ip, gp_op.b)) return null;
                res.elided[ld] = true;
            }
            if (!isTempDeadOutsideSpan(block, span.gp_ip, ip, gp_op.a)) return null;
            res.elided[span.gp_ip] = true;
            res.char_code_at_str[ip] = span.str_reg;
            res.has_char_code_at = true;
            res.param_mask |= (@as(u32, 1) << @intCast(span.str_reg));
        }
    }

    for (block.ops, 0..) |op, ip| {
        if (op.opcode == .get_prop and !res.elided[ip]) {
            const kname = constantName(block, op.c) orelse return null;
            if (!std.mem.eql(u8, kname, "length")) return null;
            var s_reg: u8 = op.b;
            if (s_reg >= block.param_count) {
                if (ip > 0 and !res.elided[ip - 1] and s_reg >= block.local_count) {
                    const prev = block.ops[ip - 1];
                    if ((prev.opcode == .load_local or prev.opcode == .move) and prev.a == s_reg and prev.b < block.param_count) {
                        var is_tgt = false;
                        for (block.ops, 0..) |jop, j_ip| {
                            const maybe_t: ?usize = switch (jop.opcode) {
                                .jump, .jump_if_false, .jump_if_true, .jump_if_not_nullish => (@as(usize, jop.b) << 8) | jop.c,
                                .jeq_local_const_false, .jlt_local_const_false, .jle_local_const_false, .jgt_local_const_false, .jge_local_const_false => j_ip + @as(usize, jop.c),
                                else => null,
                            };
                            if (maybe_t != null and maybe_t.? == ip) {
                                is_tgt = true;
                                break;
                            }
                        }
                        if (!is_tgt and isTempDeadOutsideSpan(block, ip - 1, ip, s_reg)) {
                            res.elided[ip - 1] = true;
                            s_reg = prev.b;
                        }
                    }
                }
            }
            if (s_reg >= block.param_count or s_reg >= 32 or op.a == s_reg) return null;
            res.get_prop_len_str[ip] = s_reg;
            res.param_mask |= (@as(u32, 1) << @intCast(s_reg));
        }
    }

    if (res.param_mask == 0) return null;

    for (block.ops, 0..) |op, ip| {
        if (res.elided[ip]) continue;
        if (op.opcode == .store_global or op.opcode == .call_global) return null;
        if (res.get_prop_len_str[ip] != null) {
            if (op.a < 32 and (res.param_mask & (@as(u32, 1) << @intCast(op.a))) != 0) return null;
            continue;
        }
        if (res.char_code_at_str[ip] != null) {
            const arg_r = @as(usize, op.b) + 1;
            if (arg_r >= block.register_count) return null;
            if (op.a < 32 and (res.param_mask & (@as(u32, 1) << @intCast(op.a))) != 0) return null;
            if (arg_r < 32 and (res.param_mask & (@as(u32, 1) << @intCast(arg_r))) != 0) return null;
            continue;
        }
        const ud = opUseDefMasks(block, op);
        if (((ud.use | ud.def) & @as(u64, res.param_mask)) != 0) return null;
    }

    return res;
}

pub fn canCompile(block: *const codeblock.CodeBlock) bool {
    if (!comptime masm.is_supported_host) return false;
    if (block.exception_table.len > 0 or block.flags.has_try) return false;
    if (block.flags.is_generator or block.flags.is_async or block.flags.needs_arguments) return false;
    if (block.register_count == 0 or block.register_count > 32) return false;
    if (block.param_count > block.register_count or block.local_count > block.register_count) return false;
    if (block.ops.len == 0) return false;

    const str_analysis = analyzeWholeFnStrings(block) orelse return false;

    var seen_store_global = false;
    var store_global_ip: usize = 0;
    var last_stored_global_name: ?[]const u8 = null;
    var num_validated_regs: u32 = 0;
    var max_jump_target: usize = 0;

    for (block.ops, 0..) |op, ip| {
        if (ip < MAX_WHOLE_FN_STRING_OPS and str_analysis.elided[ip]) continue;
        const reg_bit = if (op.a < 32) (@as(u32, 1) << @intCast(op.a)) else 0;
        switch (op.opcode) {
            .nop, .return_undefined => {},
            .get_prop => {
                if (seen_store_global or op.a >= block.register_count) return false;
                if (ip >= MAX_WHOLE_FN_STRING_OPS or str_analysis.get_prop_len_str[ip] == null) return false;
                num_validated_regs |= reg_bit;
            },
            .call => {
                if (seen_store_global or op.a >= block.register_count or op.b >= block.register_count) return false;
                if (ip >= MAX_WHOLE_FN_STRING_OPS or str_analysis.char_code_at_str[ip] == null) return false;
                num_validated_regs |= reg_bit;
            },
            .load_undefined, .load_null, .load_true, .load_false => {
                if (op.a >= block.register_count or seen_store_global) return false;
                num_validated_regs &= ~reg_bit;
            },
            .load_const => {
                if (op.a >= block.register_count or op.b >= block.constants.len) return false;
                switch (block.constants[op.b]) {
                    .number => num_validated_regs |= reg_bit,
                    .boolean => {
                        if (seen_store_global) return false;
                        num_validated_regs &= ~reg_bit;
                    },
                    else => return false,
                }
            },
            .move, .load_local, .store_local => {
                if (op.a >= block.register_count or op.b >= block.register_count) return false;
                const src_bit = @as(u32, 1) << @intCast(op.b);
                if (seen_store_global and (num_validated_regs & src_bit) == 0) return false;
                if ((num_validated_regs & src_bit) != 0) {
                    num_validated_regs |= reg_bit;
                } else {
                    num_validated_regs &= ~reg_bit;
                }
            },
            .neg, .not_bits => {
                if (op.a >= block.register_count or op.b >= block.register_count) return false;
                const b_bit = @as(u32, 1) << @intCast(op.b);
                if (seen_store_global and (num_validated_regs & b_bit) == 0) return false;
                if (op.opcode == .not_bits and seen_store_global) return false;
                num_validated_regs |= reg_bit;
            },
            .not => {
                if (op.a >= block.register_count or op.b >= block.register_count or seen_store_global) return false;
                num_validated_regs &= ~reg_bit;
            },
            .add, .add_num, .sub_num, .mul_num, .div_num => {
                if (op.a >= block.register_count or op.b >= block.register_count or op.c >= block.register_count) return false;
                const b_bit = @as(u32, 1) << @intCast(op.b);
                const c_bit = @as(u32, 1) << @intCast(op.c);
                if (seen_store_global and ((num_validated_regs & b_bit) == 0 or (num_validated_regs & c_bit) == 0)) return false;
                num_validated_regs |= reg_bit;
            },
            .mod_num, .and_bits, .or_bits, .xor_bits, .shl, .shr, .ushr => {
                if (seen_store_global) return false;
                if (op.a >= block.register_count or op.b >= block.register_count or op.c >= block.register_count) return false;
                num_validated_regs |= reg_bit;
            },
            .lt_num, .gt_num, .le_num, .ge_num, .eq, .ne, .loose_eq, .loose_ne => {
                if (seen_store_global) return false;
                if (op.a >= block.register_count or op.b >= block.register_count or op.c >= block.register_count) return false;
                num_validated_regs &= ~reg_bit;
            },
            .add_local_const, .sub_local_const => {
                if (op.a >= block.register_count or op.b >= block.register_count or op.c >= block.constants.len) return false;
                if (block.constants[op.c] != .number) return false;
                const b_bit = @as(u32, 1) << @intCast(op.b);
                if (seen_store_global and (num_validated_regs & b_bit) == 0) return false;
                num_validated_regs |= reg_bit;
            },
            .lt_local_const, .gt_local_const, .le_local_const, .ge_local_const, .eq_local_const => {
                if (seen_store_global) return false;
                if (op.a >= block.register_count or op.b >= block.register_count or op.c >= block.constants.len) return false;
                if (block.constants[op.c] != .number) return false;
                num_validated_regs &= ~reg_bit;
            },
            .jeq_local_const_false,
            .jlt_local_const_false,
            .jle_local_const_false,
            .jgt_local_const_false,
            .jge_local_const_false,
            => {
                if (seen_store_global) return false;
                if (op.a >= block.register_count or op.b >= block.constants.len) return false;
                if (block.constants[op.b] != .number) return false;
                const target = ip + @as(usize, op.c);
                if (target >= block.ops.len) return false;
                max_jump_target = @max(max_jump_target, target);
            },
            .jump_if_false, .jump_if_true => {
                if (seen_store_global) return false;
                if (op.a >= block.register_count) return false;
                const target = (@as(usize, op.b) << 8) | op.c;
                if (target >= block.ops.len) return false;
                max_jump_target = @max(max_jump_target, target);
            },
            .jump => {
                if (seen_store_global) return false;
                const target = (@as(usize, op.b) << 8) | op.c;
                if (target >= block.ops.len) return false;
                max_jump_target = @max(max_jump_target, target);
            },
            .call_global => {
                if (seen_store_global) return false;
                if (op.a >= block.register_count) return false;
                const bname = block.name orelse return false;
                if (op.c >= block.call_target_cache.len) return false;
                const cs = &block.call_target_cache[op.c];
                if (cs.this_reg != null or cs.arg_count != block.param_count) return false;
                const gname = cs.global_name orelse return false;
                if (!std.mem.eql(u8, gname, bname)) return false;
                if ((@as(usize, op.b) + 1 + cs.arg_count) > block.register_count) return false;
                num_validated_regs |= reg_bit;
            },
            .load_global => {
                if (op.a >= block.register_count) return false;
                const gname = constantName(block, op.b) orelse return false;
                if (seen_store_global) {
                    const last = last_stored_global_name orelse return false;
                    if (!std.mem.eql(u8, gname, last)) return false;
                }
                num_validated_regs |= reg_bit;
            },
            .store_global => {
                if (seen_store_global) return false;
                if (op.b >= block.register_count) return false;
                const gname = constantName(block, op.a) orelse return false;
                seen_store_global = true;
                store_global_ip = ip;
                last_stored_global_name = gname;
            },
            .return_value => {
                if (op.a >= block.register_count) return false;
                const a_bit = @as(u32, 1) << @intCast(op.a);
                if (seen_store_global and (num_validated_regs & a_bit) == 0) return false;
            },
            else => return false,
        }
    }

    if (seen_store_global and max_jump_target > store_global_ip) return false;
    return true;
}

pub fn findPreloadFpr(val: f64, const_vals: []const f64) ?Fpr {
    for (const_vals, 0..) |cv, i| {
        if (@as(u64, @bitCast(cv)) == @as(u64, @bitCast(val))) {
            return switch (i) {
                0 => .fp12,
                1 => .fp13,
                2 => .fp14,
                3 => .fp15,
                else => unreachable,
            };
        }
    }
    return null;
}

pub noinline fn compileFastSelfRec(
    allocator: Allocator,
    block: *const codeblock.CodeBlock,
) !CodeAllocation {
    var m = Masm.init(allocator);
    defer m.deinit();

    var op_labels = try allocator.alloc(Label, block.ops.len);
    defer allocator.free(op_labels);
    for (0..block.ops.len) |i| {
        op_labels[i] = try m.createLabel();
    }

    const fast_entry = try m.createLabel();
    const fast_overflow = try m.createLabel();
    const fast_unwind = try m.createLabel();
    const wrapper_bailout = try m.createLabel();
    const ext_done = try m.createLabel();

    // Entry: fn(regs: [*]JSValue, out: *JSValue, regs_limit: [*]JSValue, env: ?*anyopaque, rt: *const JitRuntimeContext) callconv(.c) u8
    // ARG0 = regs, ARG1 = out, ARG2 = regs_limit, ARG3 = env, ARG4 = rt
    try m.push(.s0);
    try m.push(.s2);
    try m.push(.s3);
    try m.push(.s4);
    try m.push(.s5);
    const abi_saved = try m.saveAbiCalleeSaved(true);
    const sp_from_entry: i32 = 40 + abi_saved;
    // Save incoming C-ABI arguments into callee-saved registers so later
    // instructions never clobber live argument registers on SysV, Win64, or AArch64.
    try m.loadEntryArg(.s3, 0, sp_from_entry); // s3 = regs
    try m.loadEntryArg(.s2, 1, sp_from_entry); // s2 = out
    try m.loadEntryArg(.s4, 2, sp_from_entry); // s4 = regs_limit
    try m.loadEntryArg(.s0, 4, sp_from_entry); // s0 = rt (temporarily)

    // 1. Validate regs[0] < BASE_TAG and load fp0 = regs[0]
    try m.load64(.r0, .s3, 0);
    try m.movImm64(abi.REG_BASE_TAG, JSValue.BASE_TAG);
    try m.branchIfNotNumber(.r0, wrapper_bailout);
    try m.bitcastGprToFpr(.fp0, .r0);

    // 2. Validate *rt.global_version_ptr == cache.global_version once per distinct call_target_cache index
    var checked_cs: [64]bool = @splat(false);
    for (block.ops) |op| {
        if (op.opcode == .call_global) {
            if (op.c < checked_cs.len and !checked_cs[op.c]) {
                checked_cs[op.c] = true;
                const cs = &block.call_target_cache[op.c];
                const cs_gver_addr: u64 = if (cs.raw_cs) |raw|
                    @intFromPtr(raw) + @as(u64, @intCast(@import("jit_common.zig").g_layout.cs_global_version_off))
                else
                    @intFromPtr(&cs.global_version);
                try m.load64(.r0, .s0, jit_rt_global_ver_ptr_off);
                try m.load64(.r0, .r0, 0);
                try m.movImm64(.r7, cs_gver_addr);
                try m.load64(.r7, .r7, 0);
                try m.cmp64(.r0, .r7);
                try m.branch(.ne, wrapper_bailout);
            }
        }
    }

    // 3. Max depth in s0: (regs_limit - regs) / frame_bytes bounded to 4096 (if <= 0 -> bailout)
    try m.cmp64(.s4, .s3);
    try m.branch(.u_le, wrapper_bailout);

    try m.mov64(.r0, .s4);
    try m.sub64(.r0, .s3);

    const frame_bytes_caller: u32 = @as(u32, block.register_count) * 8;
    try m.movImm32(.r7, frame_bytes_caller);
    try m.udiv32(.r7);

    try m.test64(.r0, .r0);
    try m.branch(.eq, wrapper_bailout);

    const cap_lbl = try m.createLabel();
    try m.cmpImm64(.r0, 4096);
    try m.branch(.u_le, cap_lbl);
    try m.movImm32(.r0, 4096);
    m.bindLabel(cap_lbl);
    try m.mov64(.s0, .r0);

    // 5. Preload up to 4 distinct constants into fp12..fp15
    var const_vals: [4]f64 = undefined;
    var const_count: usize = 0;
    for (block.ops) |op| {
        const c_idx: ?usize = switch (op.opcode) {
            .jle_local_const_false, .jlt_local_const_false, .jge_local_const_false, .jgt_local_const_false, .jeq_local_const_false => op.b,
            .add_local_const, .sub_local_const => op.c,
            else => null,
        };
        if (c_idx) |idx| {
            if (idx < block.constants.len and block.constants[idx] == .number) {
                const val = block.constants[idx].number;
                var found = false;
                for (const_vals[0..const_count]) |cv| {
                    if (@as(u64, @bitCast(cv)) == @as(u64, @bitCast(val))) {
                        found = true;
                        break;
                    }
                }
                if (!found and const_count < 4) {
                    const_vals[const_count] = val;
                    const_count += 1;
                }
            }
        }
    }

    const preload_fprs = [_]Fpr{ .fp12, .fp13, .fp14, .fp15 };
    for (0..const_count) |i| {
        const bits = @as(u64, @bitCast(const_vals[i]));
        try m.movImm64(.r0, bits);
        try m.bitcastGprToFpr(preload_fprs[i], .r0);
    }

    // Call fast_entry (sp % 16 == 0 before call)
    try m.callLabel(fast_entry);
    try m.test64(.r0, .r0);
    try m.branch(.ne, ext_done);

    // Success: canonicalize NaN in fp0
    try m.canonicalizeF64ToGpr(.r0, .fp0, .r1);
    try m.store64(.s2, 0, .r0); // out.* = canonicalized JSValue
    try m.zero64(.r0); // return 0
    try m.jmp(ext_done);

    m.bindLabel(wrapper_bailout);
    try m.movImm32(.r0, 1);

    m.bindLabel(ext_done);
    try m.restoreAbiCalleeSaved(true);
    try m.pop(.s5);
    try m.pop(.s4);
    try m.pop(.s3);
    try m.pop(.s2);
    try m.pop(.s0);
    try m.ret();

    // Internal fast_entry
    m.bindLabel(fast_entry);
    const frame_bytes: i32 = @intCast(((@as(usize, block.register_count) * 8 + 15) & ~@as(usize, 15)) + @as(usize, if (comptime abi.host_abi.pushesReturnAddress()) 8 else 0));

    try m.test64(.s0, .s0);
    try m.branch(.eq, fast_overflow);
    try m.dec64(.s0);
    try m.enterSubroutine();
    try m.subImm64(.sp, frame_bytes);
    try m.storeF64(.sp, 0, .fp0); // store initial argument to slot 0

    const is_jump_target = try allocator.alloc(bool, block.ops.len);
    defer allocator.free(is_jump_target);
    @memset(is_jump_target, false);

    for (block.ops, 0..) |op, op_idx| {
        switch (op.opcode) {
            .jump, .jump_if_false, .jump_if_true => {
                const target = (@as(usize, op.b) << 8) | op.c;
                if (target < block.ops.len) is_jump_target[target] = true;
            },
            .jle_local_const_false, .jlt_local_const_false, .jge_local_const_false, .jgt_local_const_false, .jeq_local_const_false => {
                const target = op_idx + @as(usize, op.c);
                if (target < block.ops.len) is_jump_target[target] = true;
            },
            else => {},
        }
    }

    var ip: usize = 0;
    while (ip < block.ops.len) : (ip += 1) {
        m.bindLabel(op_labels[ip]);
        const op = block.ops[ip];
        switch (op.opcode) {
            .nop => {},
            .jle_local_const_false, .jlt_local_const_false, .jge_local_const_false, .jgt_local_const_false, .jeq_local_const_false => {
                const c_val = block.constants[op.b].number;
                const target_lbl = op_labels[ip + @as(usize, op.c)];
                try m.loadF64(.fp0, .sp, @intCast(@as(usize, op.a) * 8));
                const preload = findPreloadFpr(c_val, const_vals[0..const_count]);
                const rhs_reg: Fpr = if (preload) |x| x else blk: {
                    try m.movImm64(.r0, @as(u64, @bitCast(c_val)));
                    try m.bitcastGprToFpr(.fp1, .r0);
                    break :blk .fp1;
                };
                switch (op.opcode) {
                    .jeq_local_const_false => {
                        try m.cmpF64(.fp0, rhs_reg);
                        try m.branch(.unordered, target_lbl);
                        try m.branch(.ne, target_lbl);
                    },
                    .jlt_local_const_false => {
                        try m.cmpF64(rhs_reg, .fp0);
                        try m.branch(.u_le, target_lbl);
                    },
                    .jle_local_const_false => {
                        try m.cmpF64(rhs_reg, .fp0);
                        try m.branch(.u_lt, target_lbl);
                    },
                    .jgt_local_const_false => {
                        try m.cmpF64(.fp0, rhs_reg);
                        try m.branch(.u_le, target_lbl);
                    },
                    .jge_local_const_false => {
                        try m.cmpF64(.fp0, rhs_reg);
                        try m.branch(.u_lt, target_lbl);
                    },
                    else => unreachable,
                }
            },
            .add_local_const, .sub_local_const => {
                const c_val = block.constants[op.c].number;
                try m.loadF64(.fp0, .sp, @intCast(@as(usize, op.b) * 8));
                const preload = findPreloadFpr(c_val, const_vals[0..const_count]);
                const rhs_reg: Fpr = if (preload) |x| x else blk: {
                    try m.movImm64(.r0, @as(u64, @bitCast(c_val)));
                    try m.bitcastGprToFpr(.fp1, .r0);
                    break :blk .fp1;
                };
                if (op.opcode == .add_local_const) {
                    try m.addF64(.fp0, rhs_reg);
                } else {
                    try m.subF64(.fp0, rhs_reg);
                }
                if (ip + 1 < block.ops.len and !is_jump_target[ip + 1] and block.ops[ip + 1].opcode == .return_value and block.ops[ip + 1].a == op.a) {
                    try m.addImm64(.sp, frame_bytes);
                    try m.inc64(.s0);
                    try m.zero64(.r0);
                    try m.returnSubroutine();
                    m.bindLabel(op_labels[ip + 1]);
                    ip += 1;
                } else {
                    try m.storeF64(.sp, @intCast(@as(usize, op.a) * 8), .fp0);
                }
            },
            .add, .add_num, .sub_num, .mul_num, .div_num => {
                try m.loadF64(.fp0, .sp, @intCast(@as(usize, op.b) * 8));
                try m.loadF64(.fp1, .sp, @intCast(@as(usize, op.c) * 8));
                switch (op.opcode) {
                    .add, .add_num => try m.addF64(.fp0, .fp1),
                    .sub_num => try m.subF64(.fp0, .fp1),
                    .mul_num => try m.mulF64(.fp0, .fp1),
                    .div_num => try m.divF64(.fp0, .fp1),
                    else => unreachable,
                }
                if (ip + 1 < block.ops.len and !is_jump_target[ip + 1] and block.ops[ip + 1].opcode == .return_value and block.ops[ip + 1].a == op.a) {
                    try m.addImm64(.sp, frame_bytes);
                    try m.inc64(.s0);
                    try m.zero64(.r0);
                    try m.returnSubroutine();
                    m.bindLabel(op_labels[ip + 1]);
                    ip += 1;
                } else {
                    try m.storeF64(.sp, @intCast(@as(usize, op.a) * 8), .fp0);
                }
            },
            .neg => {
                try m.loadF64(.fp0, .sp, @intCast(@as(usize, op.b) * 8));
                try m.movImm64(.r0, 0x8000_0000_0000_0000);
                try m.bitcastGprToFpr(.fp1, .r0);
                try m.xorF64(.fp0, .fp1);
                try m.storeF64(.sp, @intCast(@as(usize, op.a) * 8), .fp0);
            },
            .load_const => {
                const c_val = block.constants[op.b].number;
                try m.movImm64(.r0, @as(u64, @bitCast(c_val)));
                try m.bitcastGprToFpr(.fp0, .r0);
                try m.storeF64(.sp, @intCast(@as(usize, op.a) * 8), .fp0);
            },
            .load_local, .move => {
                try m.loadF64(.fp0, .sp, @intCast(@as(usize, op.b) * 8));
                try m.storeF64(.sp, @intCast(@as(usize, op.a) * 8), .fp0);
            },
            .jump => {
                const target_pc = (@as(usize, op.b) << 8) | op.c;
                try m.jmp(op_labels[target_pc]);
            },
            .loose_eq, .loose_ne, .eq, .ne => {
                const next_op = block.ops[ip + 1];
                const target_pc = (@as(usize, next_op.b) << 8) | next_op.c;
                const target_lbl = op_labels[target_pc];
                try m.loadF64(.fp0, .sp, @intCast(@as(usize, op.b) * 8));
                try m.loadF64(.fp1, .sp, @intCast(@as(usize, op.c) * 8));
                try m.cmpF64(.fp0, .fp1);
                const is_eq_op = (op.opcode == .loose_eq or op.opcode == .eq);
                const is_true_jmp = (next_op.opcode == .jump_if_true);
                if (is_eq_op != is_true_jmp) {
                    try m.branch(.unordered, target_lbl);
                    try m.branch(.ne, target_lbl);
                } else {
                    const skip_lbl = try m.createLabel();
                    try m.branch(.unordered, skip_lbl);
                    try m.branch(.eq, target_lbl);
                    m.bindLabel(skip_lbl);
                }
                m.bindLabel(op_labels[ip + 1]);
                ip += 1;
            },
            .call_global => {
                try m.loadF64(.fp0, .sp, @intCast((@as(usize, op.b) + 1) * 8));
                try m.callLabel(fast_entry);
                try m.test64(.r0, .r0);
                try m.branch(.ne, fast_unwind);
                try m.storeF64(.sp, @intCast(@as(usize, op.a) * 8), .fp0);
            },
            .return_value => {
                try m.loadF64(.fp0, .sp, @intCast(@as(usize, op.a) * 8));
                try m.addImm64(.sp, frame_bytes);
                try m.inc64(.s0);
                try m.zero64(.r0);
                try m.returnSubroutine();
            },
            .return_undefined => {
                try m.movImm64(.r0, JSValue.UNDEFINED.bits);
                try m.bitcastGprToFpr(.fp0, .r0);
                try m.addImm64(.sp, frame_bytes);
                try m.inc64(.s0);
                try m.zero64(.r0);
                try m.returnSubroutine();
            },
            else => unreachable,
        }
    }

    m.bindLabel(fast_overflow);
    try m.movImm32(.r0, 1);
    try m.ret();

    m.bindLabel(fast_unwind);
    try m.addImm64(.sp, frame_bytes);
    try m.inc64(.s0);
    try m.movImm32(.r0, 1);
    try m.returnSubroutine();

    return m.finalizeExecutable();
}

pub noinline fn compileImpl(
    allocator: Allocator,
    block: *const codeblock.CodeBlock,
    slots_opt: ?[]JitGlobalSlot,
) !CodeAllocation {
    const str_analysis = analyzeWholeFnStrings(block) orelse return error.CannotCompile;
    var m = Masm.init(allocator);
    defer m.deinit();

    const use_fast_int_ascii = (slots_opt == null and canCompileFastIntAscii(allocator, block, &str_analysis));
    const general_entry_lbl = try m.createLabel();
    if (use_fast_int_ascii) {
        var guard_opt: ?abi_jit.StringCharCodeAtGuard = null;
        if (str_analysis.has_char_code_at) {
            const GetGuardFn = *const fn (*const anyopaque, *abi_jit.StringCharCodeAtGuard) callconv(.c) u8;
            if (@import("jit_common.zig").g_helpers.get_string_char_code_at_guard) |fp| {
                const get_guard: GetGuardFn = @ptrCast(@alignCast(fp));
                var g: abi_jit.StringCharCodeAtGuard = .{};
                const raw_b: *const anyopaque = block.raw_block orelse @ptrCast(block);
                if (get_guard(raw_b, &g) == 0) {
                    guard_opt = g;
                }
            }
        }
        try emitFastIntAsciiTier(allocator, &m, block, &str_analysis, guard_opt, general_entry_lbl);
    }

    var op_labels = try allocator.alloc(Label, block.ops.len);
    defer allocator.free(op_labels);
    for (0..block.ops.len) |i| {
        op_labels[i] = try m.createLabel();
    }

    const internal_entry = try m.createLabel();
    const bailout_label = try m.createLabel();
    const ext_done = try m.createLabel();

    // External entry: fn(regs: [*]JSValue, out: *JSValue, regs_limit: [*]JSValue, env: ?*anyopaque, rt: *const JitRuntimeContext) callconv(.c) u8
    // Callee-saved register assignment inside JIT:
    // REG_RT_CTX (s1) = rt, REG_REGS (s2) = regs, REG_CTX (s3) = regs_limit,
    // REG_ENV (s4) = env, REG_BASE_TAG (s5) = JSValue.BASE_TAG, REG_SAVED_SP (s0) = scratch sp
    m.bindLabel(general_entry_lbl);
    try m.push(abi.REG_SAVED_SP);
    try m.push(abi.REG_RT_CTX);
    try m.push(abi.REG_REGS);
    try m.push(abi.REG_CTX);
    try m.push(abi.REG_ENV);
    try m.push(abi.REG_BASE_TAG);
    const abi_saved = try m.saveAbiCalleeSaved(false);
    if (use_fast_int_ascii) {
        try m.subImm64(.sp, 96);
        inline for (0..12) |xi| {
            try m.storeF64(.sp, @intCast(xi * 8), Fpr.cached(xi));
        }
    }
    try m.push(abi.ARG1);
    const sp_from_entry: i32 = 48 + abi_saved + @as(i32, if (use_fast_int_ascii) 96 else 0) + 8;

    try m.loadEntryArg(abi.REG_RT_CTX, 4, sp_from_entry);
    try m.loadEntryArg(abi.REG_REGS, 0, sp_from_entry);
    try m.loadEntryArg(abi.REG_CTX, 2, sp_from_entry);
    try m.loadEntryArg(abi.REG_ENV, 3, sp_from_entry);
    try m.movImm64(abi.REG_BASE_TAG, JSValue.BASE_TAG);

    try m.callLabel(internal_entry);
    // Pop saved `out` pointer into scratch `.r7` (never `.r0` status or `.r1` return value).
    try m.pop(.r7);
    try m.test64(.r0, .r0);
    try m.branch(.ne, ext_done);
    try m.store64(.r7, 0, .r1);
    if (use_fast_int_ascii) {
        try m.bitcastGprToFpr(.fp0, .r1);
    }

    m.bindLabel(ext_done);
    if (use_fast_int_ascii) {
        inline for (0..12) |xi| {
            try m.loadF64(Fpr.cached(xi), .sp, @intCast(xi * 8));
        }
        try m.addImm64(.sp, 96);
    }
    try m.restoreAbiCalleeSaved(false);
    try m.pop(abi.REG_BASE_TAG);
    try m.pop(abi.REG_ENV);
    try m.pop(abi.REG_CTX);
    try m.pop(abi.REG_REGS);
    try m.pop(abi.REG_RT_CTX);
    try m.pop(abi.REG_SAVED_SP);
    try m.ret();

    // Internal entry (also target of direct self-recursive calls)
    m.bindLabel(internal_entry);
    try m.enterSubroutine();
    const frame_bytes: i32 = @intCast(@as(usize, block.register_count) * 8);
    try m.lea(.r0, abi.REG_REGS, frame_bytes);
    try m.cmp64(.r0, abi.REG_CTX);
    try m.branch(.u_gt, bailout_label);

    if (block.local_count > block.param_count) {
        var slot: usize = block.param_count;
        while (slot < block.local_count) : (slot += 1) {
            try m.store64(abi.REG_REGS, @intCast(slot * 8), abi.REG_BASE_TAG);
        }
    }

    const single_str_param: ?u8 = if (@popCount(str_analysis.param_mask) == 1 and slots_opt == null)
        @intCast(@ctz(str_analysis.param_mask))
    else
        null;

    if (single_str_param) |sp| {
        try m.loadJsSlot(.r3, sp);
        try m.callC(@intFromPtr(@import("jit_common.zig").g_helpers.prepare_whole_fn_string.?), &.{
            .{ .imm64 = @intFromPtr(block.raw_block orelse @as(*const anyopaque, @ptrCast(block))) },
            .{ .gpr = .r3 },
            .{ .imm32 = @intFromBool(str_analysis.has_char_code_at) },
        }, true);
        try m.mov64(abi.REG_ENV, .r0);
        try m.shrImm64(.r0, 63);
        try m.test64(.r0, .r0);
        try m.branch(.ne, bailout_label);
    } else if (str_analysis.has_char_code_at) {
        try m.callC(@intFromPtr(@import("jit_common.zig").g_helpers.check_string_char_code_at_block.?), &.{
            .{ .imm64 = @intFromPtr(block.raw_block orelse @as(*const anyopaque, @ptrCast(block))) },
        }, true);
        try m.test64(.r0, .r0);
        try m.branch(.ne, bailout_label);
    }

    var next_slot_idx: usize = 0;

    const is_jump_target = try allocator.alloc(bool, block.ops.len);
    defer allocator.free(is_jump_target);
    @memset(is_jump_target, false);

    for (block.ops, 0..) |op, op_idx| {
        switch (op.opcode) {
            .jump, .jump_if_false, .jump_if_true => {
                const target = (@as(usize, op.b) << 8) | op.c;
                if (target < block.ops.len) is_jump_target[target] = true;
            },
            .jeq_local_const_false, .jlt_local_const_false, .jle_local_const_false, .jgt_local_const_false, .jge_local_const_false => {
                const target = op_idx + @as(usize, op.c);
                if (target < block.ops.len) is_jump_target[target] = true;
            },
            else => {},
        }
    }

    var can_mutate_globals = false;
    for (block.ops) |op| {
        if (op.opcode == .store_global) {
            can_mutate_globals = true;
            break;
        }
    }

    var pure_numeric_returns = true;
    var param_guarded: u64 = 0;
    for (block.ops) |op| {
        switch (op.opcode) {
            .nop => {},
            .load_const => {
                if (op.b >= block.constants.len or block.constants[op.b] != .number) {
                    pure_numeric_returns = false;
                }
            },
            .add, .add_num, .sub_num, .mul_num, .div_num, .add_local_const, .sub_local_const, .neg => {},
            .jump, .jump_if_false, .jump_if_true => {},
            .jeq_local_const_false, .jlt_local_const_false, .jle_local_const_false, .jgt_local_const_false, .jge_local_const_false => {
                if (op.a < 64) param_guarded |= (@as(u64, 1) << @intCast(op.a));
            },
            .call_global => {},
            .move, .load_local, .store_local => {},
            .return_value => {
                if (op.a < block.param_count) {
                    if ((param_guarded & (@as(u64, 1) << @intCast(op.a))) == 0) {
                        pure_numeric_returns = false;
                    }
                }
            },
            else => {
                pure_numeric_returns = false;
            },
        }
    }

    var known_num: u64 = 0;
    var known_non_heap: u64 = 0;
    var global_ver_checked = false;

    var ip: usize = 0;
    while (ip < block.ops.len) : (ip += 1) {
        if (is_jump_target[ip]) {
            known_num = 0;
            known_non_heap = 0;
            global_ver_checked = false;
        }
        m.bindLabel(op_labels[ip]);
        if (ip < MAX_WHOLE_FN_STRING_OPS and str_analysis.elided[ip]) continue;
        const op = block.ops[ip];
        switch (op.opcode) {
            .nop => {},
            .get_prop => {
                const s_reg = str_analysis.get_prop_len_str[ip].?;
                const use_r14 = (single_str_param != null and single_str_param.? == s_reg);
                try emitStringLengthToXmm0(&m, s_reg, use_r14, bailout_label);
                try m.bitcastFprToGpr(.r0, .fp0);
                try m.storeJsSlot(op.a, .r0);
                markNum(op.a, &known_num, &known_non_heap);
            },
            .call => {
                const s_reg = str_analysis.char_code_at_str[ip].?;
                const use_r14 = (single_str_param != null and single_str_param.? == s_reg);
                const arg_r: u8 = op.b + 1;
                try m.loadJsSlot(.r0, arg_r);
                if (!isKnownNum(known_num, arg_r)) {
                    try m.branchIfNotNumber(.r0, bailout_label);
                    markNum(arg_r, &known_num, &known_non_heap);
                }
                try m.bitcastGprToFpr(.fp0, .r0);
                try emitStringCharCodeAtFromXmm0(&m, s_reg, use_r14, false, bailout_label);
                try m.bitcastFprToGpr(.r0, .fp0);
                try m.storeJsSlot(op.a, .r0);
                markNum(op.a, &known_num, &known_non_heap);
            },
            .load_undefined => {
                try m.storeJsSlot(op.a, abi.REG_BASE_TAG);
                clearReg(op.a, &known_num, &known_non_heap);
                if (op.a < 64) known_non_heap |= (@as(u64, 1) << @intCast(op.a));
            },
            .load_const => {
                const c = block.constants[op.b];
                const bits = switch (c) {
                    .number => |n| JSValue.fromNumber(n).bits,
                    .boolean => |b| JSValue.fromBool(b).bits,
                    else => unreachable,
                };
                try m.movImm64(.r0, bits);
                try m.storeJsSlot(op.a, .r0);
                if (c == .number) {
                    markNum(op.a, &known_num, &known_non_heap);
                } else {
                    clearReg(op.a, &known_num, &known_non_heap);
                    if (op.a < 64) known_non_heap |= (@as(u64, 1) << @intCast(op.a));
                }
            },
            .move, .load_local, .store_local => {
                try m.loadJsSlot(.r0, op.b);
                if (!isKnownNonHeap(known_non_heap, op.b)) {
                    try m.movImm64(.r1, JSValue.HEAP_BASE);
                    try m.cmp64(.r0, .r1);
                    try m.branch(.u_ge, bailout_label);
                    if (op.b < 64) known_non_heap |= (@as(u64, 1) << @intCast(op.b));
                }
                try m.storeJsSlot(op.a, .r0);
                if (isKnownNum(known_num, op.b)) {
                    markNum(op.a, &known_num, &known_non_heap);
                } else if (isKnownNonHeap(known_non_heap, op.b)) {
                    clearReg(op.a, &known_num, &known_non_heap);
                    if (op.a < 64) known_non_heap |= (@as(u64, 1) << @intCast(op.a));
                } else {
                    clearReg(op.a, &known_num, &known_non_heap);
                }
            },
            .jump_if_false, .jump_if_true => {
                const target_pc = (@as(usize, op.b) << 8) | op.c;
                try emitCondJump(&m, op.opcode == .jump_if_true, op.a, op_labels[target_pc], bailout_label);
            },
            .add, .add_num, .sub_num, .mul_num => {
                try m.loadJsSlot(.r0, op.b);
                if (!isKnownNum(known_num, op.b)) {
                    try m.branchIfNotNumber(.r0, bailout_label);
                    markNum(op.b, &known_num, &known_non_heap);
                }
                try m.loadJsSlot(.r1, op.c);
                if (!isKnownNum(known_num, op.c)) {
                    try m.branchIfNotNumber(.r1, bailout_label);
                    markNum(op.c, &known_num, &known_non_heap);
                }
                try m.bitcastGprToFpr(.fp0, .r0);
                try m.bitcastGprToFpr(.fp1, .r1);
                switch (op.opcode) {
                    .add, .add_num => try m.addF64(.fp0, .fp1),
                    .sub_num => try m.subF64(.fp0, .fp1),
                    .mul_num => try m.mulF64(.fp0, .fp1),
                    else => unreachable,
                }
                if (ip + 1 < block.ops.len and !is_jump_target[ip + 1] and block.ops[ip + 1].opcode == .return_value and block.ops[ip + 1].a == op.a) {
                    try m.canonicalizeF64ToGpr(.r1, .fp0, .r0);
                    try m.zero64(.r0);
                    try m.returnSubroutine();
                    m.bindLabel(op_labels[ip + 1]);
                    ip += 1;
                } else {
                    try m.canonicalizeF64ToGpr(.r0, .fp0, .r1);
                    try m.storeJsSlot(op.a, .r0);
                    markNum(op.a, &known_num, &known_non_heap);
                }
            },
            .add_local_const, .sub_local_const => {
                const c_bits = JSValue.fromNumber(block.constants[op.c].number).bits;
                try m.loadJsSlot(.r0, op.b);
                if (!isKnownNum(known_num, op.b)) {
                    try m.branchIfNotNumber(.r0, bailout_label);
                    markNum(op.b, &known_num, &known_non_heap);
                }
                try m.bitcastGprToFpr(.fp0, .r0);
                try m.movImm64(.r1, c_bits);
                try m.bitcastGprToFpr(.fp1, .r1);
                if (op.opcode == .add_local_const) {
                    try m.addF64(.fp0, .fp1);
                } else {
                    try m.subF64(.fp0, .fp1);
                }
                if (ip + 1 < block.ops.len and !is_jump_target[ip + 1] and block.ops[ip + 1].opcode == .return_value and block.ops[ip + 1].a == op.a) {
                    try m.canonicalizeF64ToGpr(.r1, .fp0, .r0);
                    try m.zero64(.r0);
                    try m.returnSubroutine();
                    m.bindLabel(op_labels[ip + 1]);
                    ip += 1;
                } else {
                    try m.canonicalizeF64ToGpr(.r0, .fp0, .r1);
                    try m.storeJsSlot(op.a, .r0);
                    markNum(op.a, &known_num, &known_non_heap);
                }
            },
            .div_num => {
                try m.loadJsSlot(.r0, op.b);
                if (!isKnownNum(known_num, op.b)) {
                    try m.branchIfNotNumber(.r0, bailout_label);
                    markNum(op.b, &known_num, &known_non_heap);
                }
                try m.loadJsSlot(.r1, op.c);
                if (!isKnownNum(known_num, op.c)) {
                    try m.branchIfNotNumber(.r1, bailout_label);
                    markNum(op.c, &known_num, &known_non_heap);
                }
                try m.bitcastGprToFpr(.fp0, .r0);
                try m.bitcastGprToFpr(.fp1, .r1);
                try m.divF64(.fp0, .fp1);
                try m.canonicalizeF64ToGpr(.r0, .fp0, .r1);
                try m.storeJsSlot(op.a, .r0);
                markNum(op.a, &known_num, &known_non_heap);
            },
            .neg => {
                try m.loadJsSlot(.r0, op.b);
                if (!isKnownNum(known_num, op.b)) {
                    try m.branchIfNotNumber(.r0, bailout_label);
                    markNum(op.b, &known_num, &known_non_heap);
                }
                try m.bitcastGprToFpr(.fp0, .r0);
                try m.movImm64(.r1, 0x8000_0000_0000_0000);
                try m.xor64(.r0, .r1);
                try m.cmpF64(.fp0, .fp0);
                try m.movImm64(.r1, JSValue.CANONICAL_NAN);
                try m.cmovUnordered64(.r0, .r1);
                try m.storeJsSlot(op.a, .r0);
                markNum(op.a, &known_num, &known_non_heap);
            },
            .jeq_local_const_false,
            .jlt_local_const_false,
            .jle_local_const_false,
            .jgt_local_const_false,
            .jge_local_const_false,
            => {
                const c_bits = JSValue.fromNumber(block.constants[op.b].number).bits;
                const target_lbl = op_labels[ip + @as(usize, op.c)];
                try m.loadJsSlot(.r0, op.a);
                if (!isKnownNum(known_num, op.a)) {
                    try m.branchIfNotNumber(.r0, bailout_label);
                    markNum(op.a, &known_num, &known_non_heap);
                }
                try m.bitcastGprToFpr(.fp0, .r0);
                try m.movImm64(.r1, c_bits);
                try m.bitcastGprToFpr(.fp1, .r1);
                switch (op.opcode) {
                    .jeq_local_const_false => {
                        try m.cmpF64(.fp0, .fp1);
                        try m.branch(.unordered, target_lbl);
                        try m.branch(.ne, target_lbl);
                    },
                    .jlt_local_const_false => {
                        try m.cmpF64(.fp1, .fp0);
                        try m.branch(.u_le, target_lbl);
                    },
                    .jle_local_const_false => {
                        try m.cmpF64(.fp1, .fp0);
                        try m.branch(.u_lt, target_lbl);
                    },
                    .jgt_local_const_false => {
                        try m.cmpF64(.fp0, .fp1);
                        try m.branch(.u_le, target_lbl);
                    },
                    .jge_local_const_false => {
                        try m.cmpF64(.fp0, .fp1);
                        try m.branch(.u_lt, target_lbl);
                    },
                    else => unreachable,
                }
            },
            .jump => {
                const target_pc = (@as(usize, op.b) << 8) | op.c;
                try m.jmp(op_labels[target_pc]);
                known_num = 0;
                known_non_heap = 0;
                global_ver_checked = false;
            },
            .call_global => {
                const cs = &block.call_target_cache[op.c];
                const arg_count = cs.arg_count;
                const arg_start = @as(usize, op.b) + 1;
                for (0..arg_count) |i| {
                    try m.load64(.r0, abi.REG_REGS, @intCast((arg_start + i) * 8));
                    try m.store64(abi.REG_REGS, @intCast((@as(usize, block.register_count) + i) * 8), .r0);
                }
                try m.addImm64(abi.REG_REGS, frame_bytes);
                try m.callLabel(internal_entry);
                try m.subImm64(abi.REG_REGS, frame_bytes);
                try m.test64(.r0, .r0);
                try m.branch(.ne, bailout_label);
                try m.storeJsSlot(op.a, .r1);
                if (pure_numeric_returns) {
                    markNum(op.a, &known_num, &known_non_heap);
                } else {
                    clearReg(op.a, &known_num, &known_non_heap);
                }
                global_ver_checked = true;
            },
            .load_global => {
                const slots = slots_opt.?;
                const slot_addr = @intFromPtr(&slots[next_slot_idx]);
                next_slot_idx += 1;
                const name = constantName(block, op.b).?;
                try emitGlobalSlotLookup(&m, slot_addr, name, bailout_label);
                // r7 = slot; load *slot.value_ptr (offset 8)
                try m.load64(.r0, .r7, 8);
                try m.load64(.r0, .r0, 0);
                try m.branchIfNotNumber(.r0, bailout_label);
                try m.storeJsSlot(op.a, .r0);
                markNum(op.a, &known_num, &known_non_heap);
            },
            .store_global => {
                const slots = slots_opt.?;
                const slot_addr = @intFromPtr(&slots[next_slot_idx]);
                next_slot_idx += 1;
                const name = constantName(block, op.a).?;
                // Validate regs[op.b] is number (< BASE_TAG) before lookup
                try m.loadJsSlot(.r0, op.b);
                if (!isKnownNum(known_num, op.b)) {
                    try m.branchIfNotNumber(.r0, bailout_label);
                    markNum(op.b, &known_num, &known_non_heap);
                }

                try emitGlobalSlotLookup(&m, slot_addr, name, bailout_label);
                // Validate slot.is_mutable != 0 (offset 24)
                try m.load64(.r1, .r7, 24);
                try m.test64(.r1, .r1);
                try m.branch(.eq, bailout_label);
                // Load slot.value_ptr (offset 8) and ensure old value is not heap (< HEAP_BASE)
                try m.load64(.r1, .r7, 8);
                try m.load64(.r2, .r1, 0);
                try m.movImm64(.r8, JSValue.HEAP_BASE);
                try m.cmp64(.r2, .r8);
                try m.branch(.u_ge, bailout_label);
                // Store new number into *slot.value_ptr and bump *rt.global_version_ptr
                try m.loadJsSlot(.r0, op.b);
                try m.store64(.r1, 0, .r0);
                try m.load64(.r8, abi.REG_RT_CTX, jit_rt_global_ver_ptr_off);
                try m.incMem64(.r8, 0);
                if (can_mutate_globals) {
                    global_ver_checked = false;
                }
            },
            .return_value => {
                try m.loadJsSlot(.r1, op.a);
                if (!pure_numeric_returns and !isKnownNonHeap(known_non_heap, op.a)) {
                    try m.movImm64(.r2, JSValue.HEAP_BASE);
                    try m.cmp64(.r1, .r2);
                    try m.branch(.u_ge, bailout_label);
                }
                try m.zero64(.r0);
                try m.returnSubroutine();
            },
            .return_undefined => {
                try m.mov64(.r1, abi.REG_BASE_TAG);
                try m.zero64(.r0);
                try m.returnSubroutine();
            },
            else => {
                if (!(try emitSharedOp(&m, block, op, false, bailout_label))) unreachable;
                clearReg(op.a, &known_num, &known_non_heap);
            },
        }
    }

    m.bindLabel(bailout_label);
    try m.movImm32(.r0, 1);
    try m.returnSubroutine();

    return m.finalizeExecutable();
}
