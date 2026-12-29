//! Standalone RISC-V 64 (RV64IMAFD / RV64GC) machine-code assembler for the baseline/OSR JIT.
//!
//! Design:
//! - Emits fixed 32-bit little-endian RV64GC instructions with zero host-arch dependency
//!   so instruction encoding and label patching can be unit-tested on any host.
//! - Uses `code_memory` for W^X executable code allocation and `fence.i` I-cache flush.
//! - Uses `t1`/`t2`/`t6` (`x6`/`x7`/`x31`) as internal scratch registers when materializing
//!   large displacements or 64-bit immediates; never touches logical registers `a0..a7`, `t0`, `s1..s6`.
//! - Conditional branches use an inverted 8-byte short branch over a ±1 MiB `JAL x0, target`
//!   so large OSR loops never overflow the 13-bit B-type branch immediate (±4 KiB).

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

pub const code_memory = @import("code_memory.zig");
pub const CodeAllocation = code_memory.CodeAllocation;

pub const is_supported_host = (builtin.cpu.arch == .riscv64) and (builtin.os.tag == .linux);

pub const Reg = enum(u5) {
    zero = 0,
    ra = 1,
    sp = 2,
    gp = 3,
    tp = 4,
    t0 = 5,
    t1 = 6,
    t2 = 7,
    s0 = 8, // fp
    s1 = 9,
    a0 = 10,
    a1 = 11,
    a2 = 12,
    a3 = 13,
    a4 = 14,
    a5 = 15,
    a6 = 16,
    a7 = 17,
    s2 = 18,
    s3 = 19,
    s4 = 20,
    s5 = 21,
    s6 = 22,
    s7 = 23,
    s8 = 24,
    s9 = 25,
    s10 = 26,
    s11 = 27,
    t3 = 28,
    t4 = 29,
    t5 = 30,
    t6 = 31,

    pub const fp = Reg.s0;

    pub inline fn enc(self: Reg) u32 {
        return @backingInt(self);
    }
};

pub const FReg = enum(u5) {
    ft0 = 0,
    ft1 = 1,
    ft2 = 2,
    ft3 = 3,
    ft4 = 4,
    ft5 = 5,
    ft6 = 6,
    ft7 = 7,
    fs0 = 8,
    fs1 = 9,
    fa0 = 10,
    fa1 = 11,
    fa2 = 12,
    fa3 = 13,
    fa4 = 14,
    fa5 = 15,
    fa6 = 16,
    fa7 = 17,
    fs2 = 18,
    fs3 = 19,
    fs4 = 20,
    fs5 = 21,
    fs6 = 22,
    fs7 = 23,
    fs8 = 24,
    fs9 = 25,
    fs10 = 26,
    fs11 = 27,
    ft8 = 28,
    ft9 = 29,
    ft10 = 30,
    ft11 = 31,

    pub inline fn enc(self: FReg) u32 {
        return @backingInt(self);
    }
};

pub const BranchCond = enum(u3) {
    eq = 0b000,
    ne = 0b001,
    lt = 0b100,
    ge = 0b101,
    ltu = 0b110,
    geu = 0b111,

    pub inline fn invert(self: BranchCond) BranchCond {
        return @fromBackingInt(@intCast(@backingInt(self) ^ 1));
    }

    pub inline fn enc(self: BranchCond) u32 {
        return @backingInt(self);
    }
};

/// RISC-V static floating-point rounding modes (bits 14..12).
pub const RoundMode = enum(u3) {
    rne = 0b000, // round to nearest, ties to even
    rtz = 0b001, // round towards zero (trunc)
    rdn = 0b010, // round down (-inf, floor)
    rup = 0b011, // round up (+inf, ceil)
    rmm = 0b100, // round to nearest, ties to max magnitude
    dyn = 0b111, // dynamic (from fcsr.frm)

    pub inline fn enc(self: RoundMode) u3 {
        return @backingInt(self);
    }
};

pub const Label = u32;

const Fixup = struct {
    byte_offset: usize,
    label: Label,
};

pub const Assembler = struct {
    allocator: Allocator,
    code: std.ArrayList(u8),
    labels: std.ArrayList(?usize),
    fixups: std.ArrayList(Fixup),

    pub fn init(allocator: Allocator) Assembler {
        return .{
            .allocator = allocator,
            .code = .empty,
            .labels = .empty,
            .fixups = .empty,
        };
    }

    pub fn deinit(self: *Assembler) void {
        self.code.deinit(self.allocator);
        self.labels.deinit(self.allocator);
        self.fixups.deinit(self.allocator);
    }

    pub inline fn currentOffset(self: *const Assembler) usize {
        return self.code.items.len;
    }

    pub noinline fn emitInsn(self: *Assembler, insn: u32) !void {
        const bytes: [4]u8 = @bitCast(std.mem.nativeToLittle(u32, insn));
        try self.code.appendSlice(self.allocator, &bytes);
    }

    pub noinline fn createLabel(self: *Assembler) !Label {
        const id: Label = @intCast(self.labels.items.len);
        try self.labels.append(self.allocator, null);
        return id;
    }

    pub noinline fn bindLabel(self: *Assembler, label: Label) void {
        self.labels.items[label] = self.code.items.len;
    }

    pub noinline fn patchFixups(self: *Assembler) !void {
        for (self.fixups.items) |fx| {
            const target = self.labels.items[fx.label] orelse return error.UnboundLabel;
            const byte_delta: i64 = @as(i64, @intCast(target)) - @as(i64, @intCast(fx.byte_offset));
            if ((byte_delta & 1) != 0) return error.UnalignedBranch;
            if (byte_delta < -(1 << 20) or byte_delta >= (1 << 20)) return error.BranchOutOfRange;

            const slot: *[4]u8 = self.code.items[fx.byte_offset..][0..4];
            var insn = std.mem.littleToNative(u32, @bitCast(slot.*));
            const udelta: u32 = @truncate(@as(u64, @bitCast(byte_delta)));
            // J-type immediate bit layout: imm[20|10:1|11|19:12] at bits 31..12
            const b20 = (udelta >> 20) & 0x1;
            const b10_1 = (udelta >> 1) & 0x3FF;
            const b11 = (udelta >> 11) & 0x1;
            const b19_12 = (udelta >> 12) & 0xFF;
            const imm_bits = (b20 << 31) | (b10_1 << 21) | (b11 << 20) | (b19_12 << 12);
            insn = (insn & 0x0000_0FFF) | imm_bits;
            slot.* = @bitCast(std.mem.nativeToLittle(u32, insn));
        }
        self.fixups.clearRetainingCapacity();
    }

    pub noinline fn finalizeExecutable(self: *Assembler) !CodeAllocation {
        if (!comptime is_supported_host) return error.UnsupportedPlatform;
        try self.patchFixups();
        return code_memory.allocExecutable(self.code.items);
    }

    // -------------------------------------------------------------------------
    // Core instruction format encoders
    // -------------------------------------------------------------------------

    inline fn encodeR(opcode: u7, rd: u32, funct3: u3, rs1: u32, rs2: u32, funct7: u7) u32 {
        return (@as(u32, funct7) << 25) | (rs2 << 20) | (rs1 << 15) | (@as(u32, funct3) << 12) | (rd << 7) | @as(u32, opcode);
    }

    inline fn encodeI(opcode: u7, rd: u32, funct3: u3, rs1: u32, imm12: i12) u32 {
        const uimm: u32 = @as(u12, @bitCast(imm12));
        return (uimm << 20) | (rs1 << 15) | (@as(u32, funct3) << 12) | (rd << 7) | @as(u32, opcode);
    }

    inline fn encodeS(opcode: u7, funct3: u3, rs1: u32, rs2: u32, imm12: i12) u32 {
        const uimm: u32 = @as(u12, @bitCast(imm12));
        const hi = (uimm >> 5) & 0x7F;
        const lo = uimm & 0x1F;
        return (hi << 25) | (rs2 << 20) | (rs1 << 15) | (@as(u32, funct3) << 12) | (lo << 7) | @as(u32, opcode);
    }

    inline fn encodeB(cond: BranchCond, rs1: Reg, rs2: Reg, byte_off: i13) u32 {
        const uoff: u32 = @as(u13, @bitCast(byte_off));
        const b12 = (uoff >> 12) & 0x1;
        const b10_5 = (uoff >> 5) & 0x3F;
        const b4_1 = (uoff >> 1) & 0xF;
        const b11 = (uoff >> 11) & 0x1;
        return (b12 << 31) | (b10_5 << 25) | (rs2.enc() << 20) | (rs1.enc() << 15) |
            (cond.enc() << 12) | (b4_1 << 8) | (b11 << 7) | 0b1100011;
    }

    inline fn encodeU(opcode: u7, rd: Reg, imm20: u20) u32 {
        return (@as(u32, imm20) << 12) | (rd.enc() << 7) | @as(u32, opcode);
    }

    // -------------------------------------------------------------------------
    // Control flow
    // -------------------------------------------------------------------------

    pub noinline fn nop(self: *Assembler) !void {
        try self.addi(.zero, .zero, 0);
    }

    pub noinline fn ret(self: *Assembler) !void {
        try self.jalr(.zero, .ra, 0);
    }

    pub noinline fn jal(self: *Assembler, rd: Reg, target: Label) !void {
        const off = self.currentOffset();
        try self.emitInsn((rd.enc() << 7) | 0b1101111);
        try self.fixups.append(self.allocator, .{ .byte_offset = off, .label = target });
    }

    pub noinline fn j(self: *Assembler, target: Label) !void {
        try self.jal(.zero, target);
    }

    pub noinline fn callLabel(self: *Assembler, target: Label) !void {
        try self.jal(.ra, target);
    }

    pub noinline fn jalr(self: *Assembler, rd: Reg, rs1: Reg, imm12: i12) !void {
        try self.emitInsn(encodeI(0b1100111, rd.enc(), 0b000, rs1.enc(), imm12));
    }

    pub noinline fn callReg(self: *Assembler, target: Reg) !void {
        try self.jalr(.ra, target, 0);
    }

    /// Short B-type conditional branch with explicit signed byte offset (must be even).
    pub noinline fn bCondShort(self: *Assembler, cond: BranchCond, rs1: Reg, rs2: Reg, byte_off: i13) !void {
        std.debug.assert((byte_off & 1) == 0);
        try self.emitInsn(encodeB(cond, rs1, rs2, byte_off));
    }

    /// Long-range (±1 MiB) conditional branch to `target` using an 8-byte sequence:
    ///   b<inv_cond> rs1, rs2, +8
    ///   jal zero, target
    pub noinline fn bCond(self: *Assembler, cond: BranchCond, rs1: Reg, rs2: Reg, target: Label) !void {
        try self.bCondShort(cond.invert(), rs1, rs2, 8);
        try self.j(target);
    }

    // -------------------------------------------------------------------------
    // Moves & immediate materialization
    // -------------------------------------------------------------------------

    pub noinline fn lui(self: *Assembler, rd: Reg, imm20: u20) !void {
        try self.emitInsn(encodeU(0b0110111, rd, imm20));
    }

    pub noinline fn auipc(self: *Assembler, rd: Reg, imm20: u20) !void {
        try self.emitInsn(encodeU(0b0010111, rd, imm20));
    }

    pub noinline fn addi(self: *Assembler, rd: Reg, rs1: Reg, imm12: i12) !void {
        try self.emitInsn(encodeI(0b0010011, rd.enc(), 0b000, rs1.enc(), imm12));
    }

    pub noinline fn addiw(self: *Assembler, rd: Reg, rs1: Reg, imm12: i12) !void {
        try self.emitInsn(encodeI(0b0011011, rd.enc(), 0b000, rs1.enc(), imm12));
    }

    pub noinline fn mv(self: *Assembler, rd: Reg, rs1: Reg) !void {
        if (rd == rs1) return;
        try self.addi(rd, rs1, 0);
    }

    pub noinline fn sextW(self: *Assembler, rd: Reg, rs1: Reg) !void {
        try self.addiw(rd, rs1, 0);
    }

    /// Materializes a sign-extended 32-bit immediate into `rd` (1 or 2 instructions).
    pub noinline fn movImmS32(self: *Assembler, rd: Reg, val: i32) !void {
        if (val >= -2048 and val <= 2047) {
            try self.addi(rd, .zero, @intCast(val));
            return;
        }
        // Compensate for ADDI sign-extension of bit 11 by adding 0x800 before >> 12.
        const uval: u32 = @bitCast(val);
        const hi: u20 = @truncate((uval +% 0x800) >> 12);
        const lo: i12 = @bitCast(@as(u12, @truncate(uval)));
        try self.lui(rd, hi);
        if (lo != 0) {
            try self.addiw(rd, rd, lo);
        }
    }

    /// Materializes a zero-extended 32-bit immediate (`0 .. 0xFFFF_FFFF`) into `rd`.
    pub noinline fn movImmU32(self: *Assembler, rd: Reg, val: u32) !void {
        if (val <= 0x7FFF_FFFF) {
            try self.movImmS32(rd, @intCast(val));
        } else {
            try self.movImm64(rd, @as(u64, val));
        }
    }

    /// Materializes an arbitrary 64-bit constant into `rd` without clobbering any other register.
    pub noinline fn movImm64(self: *Assembler, rd: Reg, imm: u64) !void {
        const sval: i64 = @bitCast(imm);
        if (sval >= -2048 and sval <= 2047) {
            try self.addi(rd, .zero, @intCast(sval));
            return;
        }
        if (sval >= std.math.minInt(i32) and sval <= std.math.maxInt(i32)) {
            try self.movImmS32(rd, @intCast(sval));
            return;
        }

        // Split 64-bit constant into:
        //   lo12 = sign-extended bits 11..0
        //   rest52 = (imm - sext(lo12)) >> 12
        //   mid12 = sign-extended bits 11..0 of rest52
        //   rest40 = (rest52 - sext(mid12)) >> 12
        //   hi8_or_12 = sign-extended bits 11..0 of rest40
        //   top28 = (rest40 - sext(hi12)) >> 12   (fits in signed i32!)
        // Then: rd = movImmS32(top28); slli 12; addi hi12; slli 12; addi mid12; slli 12; addi lo12.
        // We skip zero shifts/addis by tracking bit width.
        const lo12: i12 = @bitCast(@as(u12, @truncate(imm)));
        const after_lo: u64 = imm -% @as(u64, @bitCast(@as(i64, lo12)));
        const r1: i64 = @as(i64, @bitCast(after_lo)) >> 12; // 52-bit signed

        if (r1 >= std.math.minInt(i32) and r1 <= std.math.maxInt(i32)) {
            try self.movImmS32(rd, @intCast(r1));
            try self.slli(rd, rd, 12);
            if (lo12 != 0) try self.addi(rd, rd, lo12);
            return;
        }

        const r1_u: u64 = @bitCast(r1);
        const mid12: i12 = @bitCast(@as(u12, @truncate(r1_u)));
        const after_mid: u64 = r1_u -% @as(u64, @bitCast(@as(i64, mid12)));
        const r2: i64 = @as(i64, @bitCast(after_mid)) >> 12; // 40-bit signed

        if (r2 >= std.math.minInt(i32) and r2 <= std.math.maxInt(i32)) {
            try self.movImmS32(rd, @intCast(r2));
            try self.slli(rd, rd, 12);
            if (mid12 != 0) try self.addi(rd, rd, mid12);
            try self.slli(rd, rd, 12);
            if (lo12 != 0) try self.addi(rd, rd, lo12);
            return;
        }

        const r2_u: u64 = @bitCast(r2);
        const hi12: i12 = @bitCast(@as(u12, @truncate(r2_u)));
        const after_hi: u64 = r2_u -% @as(u64, @bitCast(@as(i64, hi12)));
        const top28: i64 = @as(i64, @bitCast(after_hi)) >> 12; // 28-bit signed (always fits in i32!)

        try self.movImmS32(rd, @intCast(top28));
        try self.slli(rd, rd, 12);
        if (hi12 != 0) try self.addi(rd, rd, hi12);
        try self.slli(rd, rd, 12);
        if (mid12 != 0) try self.addi(rd, rd, mid12);
        try self.slli(rd, rd, 12);
        if (lo12 != 0) try self.addi(rd, rd, lo12);
    }

    /// `rd = rn + disp` for any signed 32-bit displacement (uses `t1` if outside `[-2048, 2047]`).
    pub noinline fn addImmAny64(self: *Assembler, rd: Reg, rn: Reg, disp: i32) !void {
        if (disp == 0) {
            try self.mv(rd, rn);
            return;
        }
        if (disp >= -2048 and disp <= 2047) {
            try self.addi(rd, rn, @intCast(disp));
            return;
        }
        try self.movImmS32(.t1, disp);
        try self.add(rd, rn, .t1);
    }

    // -------------------------------------------------------------------------
    // Integer ALU (64-bit & 32-bit) + M extension
    // -------------------------------------------------------------------------

    pub noinline fn add(self: *Assembler, rd: Reg, rs1: Reg, rs2: Reg) !void {
        try self.emitInsn(encodeR(0b0110011, rd.enc(), 0b000, rs1.enc(), rs2.enc(), 0b0000000));
    }

    pub noinline fn sub(self: *Assembler, rd: Reg, rs1: Reg, rs2: Reg) !void {
        try self.emitInsn(encodeR(0b0110011, rd.enc(), 0b000, rs1.enc(), rs2.enc(), 0b0100000));
    }

    pub noinline fn addw(self: *Assembler, rd: Reg, rs1: Reg, rs2: Reg) !void {
        try self.emitInsn(encodeR(0b0111011, rd.enc(), 0b000, rs1.enc(), rs2.enc(), 0b0000000));
    }

    pub noinline fn subw(self: *Assembler, rd: Reg, rs1: Reg, rs2: Reg) !void {
        try self.emitInsn(encodeR(0b0111011, rd.enc(), 0b000, rs1.enc(), rs2.enc(), 0b0100000));
    }

    pub noinline fn and_(self: *Assembler, rd: Reg, rs1: Reg, rs2: Reg) !void {
        try self.emitInsn(encodeR(0b0110011, rd.enc(), 0b111, rs1.enc(), rs2.enc(), 0b0000000));
    }

    pub noinline fn or_(self: *Assembler, rd: Reg, rs1: Reg, rs2: Reg) !void {
        try self.emitInsn(encodeR(0b0110011, rd.enc(), 0b110, rs1.enc(), rs2.enc(), 0b0000000));
    }

    pub noinline fn xor_(self: *Assembler, rd: Reg, rs1: Reg, rs2: Reg) !void {
        try self.emitInsn(encodeR(0b0110011, rd.enc(), 0b100, rs1.enc(), rs2.enc(), 0b0000000));
    }

    pub noinline fn andi(self: *Assembler, rd: Reg, rs1: Reg, imm12: i12) !void {
        try self.emitInsn(encodeI(0b0010011, rd.enc(), 0b111, rs1.enc(), imm12));
    }

    pub noinline fn ori(self: *Assembler, rd: Reg, rs1: Reg, imm12: i12) !void {
        try self.emitInsn(encodeI(0b0010011, rd.enc(), 0b110, rs1.enc(), imm12));
    }

    pub noinline fn xori(self: *Assembler, rd: Reg, rs1: Reg, imm12: i12) !void {
        try self.emitInsn(encodeI(0b0010011, rd.enc(), 0b100, rs1.enc(), imm12));
    }

    pub noinline fn not_(self: *Assembler, rd: Reg, rs1: Reg) !void {
        try self.xori(rd, rs1, -1);
    }

    pub noinline fn slt(self: *Assembler, rd: Reg, rs1: Reg, rs2: Reg) !void {
        try self.emitInsn(encodeR(0b0110011, rd.enc(), 0b010, rs1.enc(), rs2.enc(), 0b0000000));
    }

    pub noinline fn sltu(self: *Assembler, rd: Reg, rs1: Reg, rs2: Reg) !void {
        try self.emitInsn(encodeR(0b0110011, rd.enc(), 0b011, rs1.enc(), rs2.enc(), 0b0000000));
    }

    pub noinline fn sltiu(self: *Assembler, rd: Reg, rs1: Reg, imm12: i12) !void {
        try self.emitInsn(encodeI(0b0010011, rd.enc(), 0b011, rs1.enc(), imm12));
    }

    pub noinline fn sll(self: *Assembler, rd: Reg, rs1: Reg, rs2: Reg) !void {
        try self.emitInsn(encodeR(0b0110011, rd.enc(), 0b001, rs1.enc(), rs2.enc(), 0b0000000));
    }

    pub noinline fn srl(self: *Assembler, rd: Reg, rs1: Reg, rs2: Reg) !void {
        try self.emitInsn(encodeR(0b0110011, rd.enc(), 0b101, rs1.enc(), rs2.enc(), 0b0000000));
    }

    pub noinline fn sra(self: *Assembler, rd: Reg, rs1: Reg, rs2: Reg) !void {
        try self.emitInsn(encodeR(0b0110011, rd.enc(), 0b101, rs1.enc(), rs2.enc(), 0b0100000));
    }

    pub noinline fn slli(self: *Assembler, rd: Reg, rs1: Reg, shamt: u6) !void {
        try self.emitInsn((@as(u32, shamt) << 20) | (rs1.enc() << 15) | (0b001 << 12) | (rd.enc() << 7) | 0b0010011);
    }

    pub noinline fn srli(self: *Assembler, rd: Reg, rs1: Reg, shamt: u6) !void {
        try self.emitInsn((@as(u32, shamt) << 20) | (rs1.enc() << 15) | (0b101 << 12) | (rd.enc() << 7) | 0b0010011);
    }

    pub noinline fn srai(self: *Assembler, rd: Reg, rs1: Reg, shamt: u6) !void {
        try self.emitInsn((0b010000 << 26) | (@as(u32, shamt) << 20) | (rs1.enc() << 15) | (0b101 << 12) | (rd.enc() << 7) | 0b0010011);
    }

    pub noinline fn sllw(self: *Assembler, rd: Reg, rs1: Reg, rs2: Reg) !void {
        try self.emitInsn(encodeR(0b0111011, rd.enc(), 0b001, rs1.enc(), rs2.enc(), 0b0000000));
    }

    pub noinline fn srlw(self: *Assembler, rd: Reg, rs1: Reg, rs2: Reg) !void {
        try self.emitInsn(encodeR(0b0111011, rd.enc(), 0b101, rs1.enc(), rs2.enc(), 0b0000000));
    }

    pub noinline fn sraw(self: *Assembler, rd: Reg, rs1: Reg, rs2: Reg) !void {
        try self.emitInsn(encodeR(0b0111011, rd.enc(), 0b101, rs1.enc(), rs2.enc(), 0b0100000));
    }

    pub noinline fn slliw(self: *Assembler, rd: Reg, rs1: Reg, shamt: u5) !void {
        try self.emitInsn((@as(u32, shamt) << 20) | (rs1.enc() << 15) | (0b001 << 12) | (rd.enc() << 7) | 0b0011011);
    }

    pub noinline fn srliw(self: *Assembler, rd: Reg, rs1: Reg, shamt: u5) !void {
        try self.emitInsn((@as(u32, shamt) << 20) | (rs1.enc() << 15) | (0b101 << 12) | (rd.enc() << 7) | 0b0011011);
    }

    pub noinline fn sraiw(self: *Assembler, rd: Reg, rs1: Reg, shamt: u5) !void {
        try self.emitInsn((0b0100000 << 25) | (@as(u32, shamt) << 20) | (rs1.enc() << 15) | (0b101 << 12) | (rd.enc() << 7) | 0b0011011);
    }

    // M-extension (multiply / divide / remainder)
    pub noinline fn mul(self: *Assembler, rd: Reg, rs1: Reg, rs2: Reg) !void {
        try self.emitInsn(encodeR(0b0110011, rd.enc(), 0b000, rs1.enc(), rs2.enc(), 0b0000001));
    }

    pub noinline fn mulw(self: *Assembler, rd: Reg, rs1: Reg, rs2: Reg) !void {
        try self.emitInsn(encodeR(0b0111011, rd.enc(), 0b000, rs1.enc(), rs2.enc(), 0b0000001));
    }

    pub noinline fn divu(self: *Assembler, rd: Reg, rs1: Reg, rs2: Reg) !void {
        try self.emitInsn(encodeR(0b0110011, rd.enc(), 0b101, rs1.enc(), rs2.enc(), 0b0000001));
    }

    pub noinline fn remu(self: *Assembler, rd: Reg, rs1: Reg, rs2: Reg) !void {
        try self.emitInsn(encodeR(0b0110011, rd.enc(), 0b111, rs1.enc(), rs2.enc(), 0b0000001));
    }

    pub noinline fn divuw(self: *Assembler, rd: Reg, rs1: Reg, rs2: Reg) !void {
        try self.emitInsn(encodeR(0b0111011, rd.enc(), 0b101, rs1.enc(), rs2.enc(), 0b0000001));
    }

    pub noinline fn remuw(self: *Assembler, rd: Reg, rs1: Reg, rs2: Reg) !void {
        try self.emitInsn(encodeR(0b0111011, rd.enc(), 0b111, rs1.enc(), rs2.enc(), 0b0000001));
    }

    // -------------------------------------------------------------------------
    // Loads & stores (raw + arbitrary-displacement helpers)
    // -------------------------------------------------------------------------

    pub noinline fn ld(self: *Assembler, rd: Reg, base: Reg, imm12: i12) !void {
        try self.emitInsn(encodeI(0b0000011, rd.enc(), 0b011, base.enc(), imm12));
    }

    pub noinline fn lw(self: *Assembler, rd: Reg, base: Reg, imm12: i12) !void {
        try self.emitInsn(encodeI(0b0000011, rd.enc(), 0b010, base.enc(), imm12));
    }

    pub noinline fn lwu(self: *Assembler, rd: Reg, base: Reg, imm12: i12) !void {
        try self.emitInsn(encodeI(0b0000011, rd.enc(), 0b110, base.enc(), imm12));
    }

    pub noinline fn lhu(self: *Assembler, rd: Reg, base: Reg, imm12: i12) !void {
        try self.emitInsn(encodeI(0b0000011, rd.enc(), 0b101, base.enc(), imm12));
    }

    pub noinline fn lbu(self: *Assembler, rd: Reg, base: Reg, imm12: i12) !void {
        try self.emitInsn(encodeI(0b0000011, rd.enc(), 0b100, base.enc(), imm12));
    }

    pub noinline fn sd(self: *Assembler, base: Reg, src: Reg, imm12: i12) !void {
        try self.emitInsn(encodeS(0b0100011, 0b011, base.enc(), src.enc(), imm12));
    }

    pub noinline fn sw(self: *Assembler, base: Reg, src: Reg, imm12: i12) !void {
        try self.emitInsn(encodeS(0b0100011, 0b010, base.enc(), src.enc(), imm12));
    }

    pub noinline fn sh(self: *Assembler, base: Reg, src: Reg, imm12: i12) !void {
        try self.emitInsn(encodeS(0b0100011, 0b001, base.enc(), src.enc(), imm12));
    }

    pub noinline fn sb(self: *Assembler, base: Reg, src: Reg, imm12: i12) !void {
        try self.emitInsn(encodeS(0b0100011, 0b000, base.enc(), src.enc(), imm12));
    }

    pub noinline fn fld(self: *Assembler, fd: FReg, base: Reg, imm12: i12) !void {
        try self.emitInsn(encodeI(0b0000111, fd.enc(), 0b011, base.enc(), imm12));
    }

    pub noinline fn fsd(self: *Assembler, base: Reg, fsrc: FReg, imm12: i12) !void {
        try self.emitInsn(encodeS(0b0100111, 0b011, base.enc(), fsrc.enc(), imm12));
    }

    /// Arbitrary signed 32-bit displacement helpers (use `t1` if outside `[-2048, 2047]`).
    pub noinline fn load64(self: *Assembler, rd: Reg, base: Reg, disp: i32) !void {
        if (disp >= -2048 and disp <= 2047) {
            try self.ld(rd, base, @intCast(disp));
        } else {
            try self.addImmAny64(.t1, base, disp);
            try self.ld(rd, .t1, 0);
        }
    }

    pub noinline fn store64(self: *Assembler, base: Reg, disp: i32, src: Reg) !void {
        if (disp >= -2048 and disp <= 2047) {
            try self.sd(base, src, @intCast(disp));
        } else {
            try self.addImmAny64(.t1, base, disp);
            try self.sd(.t1, src, 0);
        }
    }

    pub noinline fn load32ZeroExt(self: *Assembler, rd: Reg, base: Reg, disp: i32) !void {
        if (disp >= -2048 and disp <= 2047) {
            try self.lwu(rd, base, @intCast(disp));
        } else {
            try self.addImmAny64(.t1, base, disp);
            try self.lwu(rd, .t1, 0);
        }
    }

    pub noinline fn load32SignExt(self: *Assembler, rd: Reg, base: Reg, disp: i32) !void {
        if (disp >= -2048 and disp <= 2047) {
            try self.lw(rd, base, @intCast(disp));
        } else {
            try self.addImmAny64(.t1, base, disp);
            try self.lw(rd, .t1, 0);
        }
    }

    pub noinline fn store32(self: *Assembler, base: Reg, disp: i32, src: Reg) !void {
        if (disp >= -2048 and disp <= 2047) {
            try self.sw(base, src, @intCast(disp));
        } else {
            try self.addImmAny64(.t1, base, disp);
            try self.sw(.t1, src, 0);
        }
    }

    pub noinline fn store16(self: *Assembler, base: Reg, disp: i32, src: Reg) !void {
        if (disp >= -2048 and disp <= 2047) {
            try self.sh(base, src, @intCast(disp));
        } else {
            try self.addImmAny64(.t1, base, disp);
            try self.sh(.t1, src, 0);
        }
    }

    pub noinline fn load16ZeroExt(self: *Assembler, rd: Reg, base: Reg, disp: i32) !void {
        if (disp >= -2048 and disp <= 2047) {
            try self.lhu(rd, base, @intCast(disp));
        } else {
            try self.addImmAny64(.t1, base, disp);
            try self.lhu(rd, .t1, 0);
        }
    }

    pub noinline fn load8ZeroExt(self: *Assembler, rd: Reg, base: Reg, disp: i32) !void {
        if (disp >= -2048 and disp <= 2047) {
            try self.lbu(rd, base, @intCast(disp));
        } else {
            try self.addImmAny64(.t1, base, disp);
            try self.lbu(rd, .t1, 0);
        }
    }

    pub noinline fn store8(self: *Assembler, base: Reg, disp: i32, src: Reg) !void {
        if (disp >= -2048 and disp <= 2047) {
            try self.sb(base, src, @intCast(disp));
        } else {
            try self.addImmAny64(.t1, base, disp);
            try self.sb(.t1, src, 0);
        }
    }

    pub noinline fn loadF64(self: *Assembler, fd: FReg, base: Reg, disp: i32) !void {
        if (disp >= -2048 and disp <= 2047) {
            try self.fld(fd, base, @intCast(disp));
        } else {
            try self.addImmAny64(.t1, base, disp);
            try self.fld(fd, .t1, 0);
        }
    }

    pub noinline fn storeF64(self: *Assembler, base: Reg, disp: i32, fsrc: FReg) !void {
        if (disp >= -2048 and disp <= 2047) {
            try self.fsd(base, fsrc, @intCast(disp));
        } else {
            try self.addImmAny64(.t1, base, disp);
            try self.fsd(.t1, fsrc, 0);
        }
    }

    // -------------------------------------------------------------------------
    // Floating-point IEEE-754 double (D extension)
    // -------------------------------------------------------------------------

    pub noinline fn faddD(self: *Assembler, fd: FReg, fs1: FReg, fs2: FReg) !void {
        try self.emitInsn(encodeR(0b1010011, fd.enc(), RoundMode.dyn.enc(), fs1.enc(), fs2.enc(), 0b0000001));
    }

    pub noinline fn fsubD(self: *Assembler, fd: FReg, fs1: FReg, fs2: FReg) !void {
        try self.emitInsn(encodeR(0b1010011, fd.enc(), RoundMode.dyn.enc(), fs1.enc(), fs2.enc(), 0b0000101));
    }

    pub noinline fn fmulD(self: *Assembler, fd: FReg, fs1: FReg, fs2: FReg) !void {
        try self.emitInsn(encodeR(0b1010011, fd.enc(), RoundMode.dyn.enc(), fs1.enc(), fs2.enc(), 0b0001001));
    }

    pub noinline fn fdivD(self: *Assembler, fd: FReg, fs1: FReg, fs2: FReg) !void {
        try self.emitInsn(encodeR(0b1010011, fd.enc(), RoundMode.dyn.enc(), fs1.enc(), fs2.enc(), 0b0001101));
    }

    pub noinline fn fsqrtD(self: *Assembler, fd: FReg, fs1: FReg) !void {
        try self.emitInsn(encodeR(0b1010011, fd.enc(), RoundMode.dyn.enc(), fs1.enc(), 0, 0b0101101));
    }

    pub noinline fn fsgnjD(self: *Assembler, fd: FReg, fs1: FReg, fs2: FReg) !void {
        try self.emitInsn(encodeR(0b1010011, fd.enc(), 0b000, fs1.enc(), fs2.enc(), 0b0010001));
    }

    pub noinline fn fsgnjnD(self: *Assembler, fd: FReg, fs1: FReg, fs2: FReg) !void {
        try self.emitInsn(encodeR(0b1010011, fd.enc(), 0b001, fs1.enc(), fs2.enc(), 0b0010001));
    }

    pub noinline fn fsgnjxD(self: *Assembler, fd: FReg, fs1: FReg, fs2: FReg) !void {
        try self.emitInsn(encodeR(0b1010011, fd.enc(), 0b010, fs1.enc(), fs2.enc(), 0b0010001));
    }

    pub noinline fn fmvD(self: *Assembler, fd: FReg, fs1: FReg) !void {
        if (fd == fs1) return;
        try self.fsgnjD(fd, fs1, fs1);
    }

    pub noinline fn fabsD(self: *Assembler, fd: FReg, fs1: FReg) !void {
        try self.fsgnjxD(fd, fs1, fs1);
    }

    pub noinline fn fnegD(self: *Assembler, fd: FReg, fs1: FReg) !void {
        try self.fsgnjnD(fd, fs1, fs1);
    }

    pub noinline fn fminD(self: *Assembler, fd: FReg, fs1: FReg, fs2: FReg) !void {
        try self.emitInsn(encodeR(0b1010011, fd.enc(), 0b000, fs1.enc(), fs2.enc(), 0b0010101));
    }

    pub noinline fn fmaxD(self: *Assembler, fd: FReg, fs1: FReg, fs2: FReg) !void {
        try self.emitInsn(encodeR(0b1010011, fd.enc(), 0b001, fs1.enc(), fs2.enc(), 0b0010101));
    }

    pub noinline fn feqD(self: *Assembler, rd: Reg, fs1: FReg, fs2: FReg) !void {
        try self.emitInsn(encodeR(0b1010011, rd.enc(), 0b010, fs1.enc(), fs2.enc(), 0b1010001));
    }

    pub noinline fn fltD(self: *Assembler, rd: Reg, fs1: FReg, fs2: FReg) !void {
        try self.emitInsn(encodeR(0b1010011, rd.enc(), 0b001, fs1.enc(), fs2.enc(), 0b1010001));
    }

    pub noinline fn fleD(self: *Assembler, rd: Reg, fs1: FReg, fs2: FReg) !void {
        try self.emitInsn(encodeR(0b1010011, rd.enc(), 0b000, fs1.enc(), fs2.enc(), 0b1010001));
    }

    /// `FCVT.W.D rd, fs1, rm`: double -> signed 32-bit int (sign-extended to 64 bits).
    pub noinline fn fcvtWD(self: *Assembler, rd: Reg, fs1: FReg, rm: RoundMode) !void {
        try self.emitInsn(encodeR(0b1010011, rd.enc(), rm.enc(), fs1.enc(), 0b00000, 0b1100001));
    }

    /// `FCVT.L.D rd, fs1, rm`: double -> signed 64-bit int.
    pub noinline fn fcvtLD(self: *Assembler, rd: Reg, fs1: FReg, rm: RoundMode) !void {
        try self.emitInsn(encodeR(0b1010011, rd.enc(), rm.enc(), fs1.enc(), 0b00010, 0b1100001));
    }

    /// `FCVT.D.W fd, rs1`: signed 32-bit int -> double.
    pub noinline fn fcvtDW(self: *Assembler, fd: FReg, rs1: Reg) !void {
        try self.emitInsn(encodeR(0b1010011, fd.enc(), 0b000, rs1.enc(), 0b00000, 0b1101001));
    }

    /// `FCVT.D.L fd, rs1`: signed 64-bit int -> double.
    pub noinline fn fcvtDL(self: *Assembler, fd: FReg, rs1: Reg) !void {
        try self.emitInsn(encodeR(0b1010011, fd.enc(), RoundMode.dyn.enc(), rs1.enc(), 0b00010, 0b1101001));
    }

    /// `FMV.X.D rd, fs1`: bitcast f64 -> GPR64.
    pub noinline fn fmvXD(self: *Assembler, rd: Reg, fs1: FReg) !void {
        try self.emitInsn(encodeR(0b1010011, rd.enc(), 0b000, fs1.enc(), 0b00000, 0b1110001));
    }

    /// `FMV.D.X fd, rs1`: bitcast GPR64 -> f64.
    pub noinline fn fmvDX(self: *Assembler, fd: FReg, rs1: Reg) !void {
        try self.emitInsn(encodeR(0b1010011, fd.enc(), 0b000, rs1.enc(), 0b00000, 0b1111001));
    }
};

// =============================================================================
// Unit tests (runnable on any host architecture)
// =============================================================================

fn readWord(code: []const u8, idx: usize) u32 {
    return std.mem.littleToNative(u32, @bitCast(code[idx * 4 ..][0..4].*));
}

test "rv64_asm encodes core integer, M-extension, and memory instructions" {
    var a = Assembler.init(std.testing.allocator);
    defer a.deinit();

    // addi sp, sp, -16  -> 0xFF01_0113
    try a.addi(.sp, .sp, -16);
    // sd ra, 8(sp)      -> 0x0011_3423
    try a.sd(.sp, .ra, 8);
    // ld ra, 8(sp)      -> 0x0081_3083
    try a.ld(.ra, .sp, 8);
    // add a0, a1, a2    -> 0x00C5_8533
    try a.add(.a0, .a1, .a2);
    // sub a0, a1, a2    -> 0x40C5_8533
    try a.sub(.a0, .a1, .a2);
    // mul a0, a1, a2    -> 0x02C5_8533
    try a.mul(.a0, .a1, .a2);
    // divu a0, a1, a2   -> 0x02C5_D533
    try a.divu(.a0, .a1, .a2);
    // remu a0, a1, a2   -> 0x02C5_F533
    try a.remu(.a0, .a1, .a2);
    // ret (jalr x0, ra, 0) -> 0x0000_8067
    try a.ret();

    try std.testing.expectEqual(@as(u32, 0xFF01_0113), readWord(a.code.items, 0));
    try std.testing.expectEqual(@as(u32, 0x0011_3423), readWord(a.code.items, 1));
    try std.testing.expectEqual(@as(u32, 0x0081_3083), readWord(a.code.items, 2));
    try std.testing.expectEqual(@as(u32, 0x00C5_8533), readWord(a.code.items, 3));
    try std.testing.expectEqual(@as(u32, 0x40C5_8533), readWord(a.code.items, 4));
    try std.testing.expectEqual(@as(u32, 0x02C5_8533), readWord(a.code.items, 5));
    try std.testing.expectEqual(@as(u32, 0x02C5_D533), readWord(a.code.items, 6));
    try std.testing.expectEqual(@as(u32, 0x02C5_F533), readWord(a.code.items, 7));
    try std.testing.expectEqual(@as(u32, 0x0000_8067), readWord(a.code.items, 8));
}

test "rv64_asm encodes D-extension FP instructions" {
    var a = Assembler.init(std.testing.allocator);
    defer a.deinit();

    // fadd.d fa0, fa1, fa2 (rm=dyn=7) -> 0x02C5_F553
    try a.faddD(.fa0, .fa1, .fa2);
    // feq.d a0, fa0, fa1              -> 0xA2B5_2553
    try a.feqD(.a0, .fa0, .fa1);
    // flt.d a0, fa0, fa1              -> 0xA2B5_1553
    try a.fltD(.a0, .fa0, .fa1);
    // fmv.x.d a0, fa0                 -> 0xE205_0553
    try a.fmvXD(.a0, .fa0);
    // fmv.d.x fa0, a0                 -> 0xF205_0553
    try a.fmvDX(.fa0, .a0);
    // fcvt.l.d a0, fa0, rtz (rm=1)    -> 0xC225_1553
    try a.fcvtLD(.a0, .fa0, .rtz);
    // fld fa0, 16(sp)                 -> 0x0101_3507
    try a.fld(.fa0, .sp, 16);
    // fsd fa0, 16(sp)                 -> 0x00A1_3827
    try a.fsd(.sp, .fa0, 16);

    try std.testing.expectEqual(@as(u32, 0x02C5_F553), readWord(a.code.items, 0));
    try std.testing.expectEqual(@as(u32, 0xA2B5_2553), readWord(a.code.items, 1));
    try std.testing.expectEqual(@as(u32, 0xA2B5_1553), readWord(a.code.items, 2));
    try std.testing.expectEqual(@as(u32, 0xE205_0553), readWord(a.code.items, 3));
    try std.testing.expectEqual(@as(u32, 0xF205_0553), readWord(a.code.items, 4));
    try std.testing.expectEqual(@as(u32, 0xC225_1553), readWord(a.code.items, 5));
    try std.testing.expectEqual(@as(u32, 0x0101_3507), readWord(a.code.items, 6));
    try std.testing.expectEqual(@as(u32, 0x00A1_3827), readWord(a.code.items, 7));
}

test "rv64_asm movImm64 simulates exact 64-bit constants across edge patterns" {
    const cases = [_]u64{
        0,
        1,
        0x7FF,
        0x800,
        0xFFFF_FFFF_FFFF_FFFF,
        0x8000_0000,
        0x7FFF_FFFF,
        0x8000_0000_0000_0000,
        0x7FF8_0000_0000_0000, // CANONICAL_NAN
        0xFFFA_0000_0000_0000, // BASE_TAG
        0x0000_7FFF_FFFF_FFFF, // PTR_MASK
        0x8080_8080_8080_8080,
        0x0123_4567_89AB_CDEF,
        0xFEDC_BA98_7654_3210,
        0x0000_FFFF_8000_0800,
    };

    for (cases) |expected| {
        var a = Assembler.init(std.testing.allocator);
        defer a.deinit();
        try a.movImm64(.a0, expected);

        // Mini RV64 interpreter for LUI, ADDI, ADDIW, SLLI emitted by movImm64.
        var reg: u64 = 0xDEAD_BEEF_DEAD_BEEF;
        const n = a.code.items.len / 4;
        for (0..n) |i| {
            const insn = readWord(a.code.items, i);
            const opcode = insn & 0x7F;
            const rd = (insn >> 7) & 0x1F;
            try std.testing.expectEqual(@as(u32, Reg.a0.enc()), rd);
            switch (opcode) {
                0b0110111 => { // LUI
                    const imm: i32 = @bitCast(insn & 0xFFFF_F000);
                    reg = @bitCast(@as(i64, imm));
                },
                0b0010011 => { // ADDI / SLLI
                    const funct3 = (insn >> 12) & 0x7;
                    const rs1 = (insn >> 15) & 0x1F;
                    const base: u64 = if (rs1 == 0) 0 else reg;
                    if (funct3 == 0b000) { // ADDI
                        const imm12: i12 = @bitCast(@as(u12, @truncate(insn >> 20)));
                        reg = base +% @as(u64, @bitCast(@as(i64, imm12)));
                    } else if (funct3 == 0b001) { // SLLI
                        const shamt: u6 = @truncate(insn >> 20);
                        reg = base << shamt;
                    } else {
                        return error.TestUnexpectedResult;
                    }
                },
                0b0011011 => { // ADDIW
                    const rs1 = (insn >> 15) & 0x1F;
                    const base: u64 = if (rs1 == 0) 0 else reg;
                    const imm12: i12 = @bitCast(@as(u12, @truncate(insn >> 20)));
                    const sum32: i32 = @truncate(@as(i64, @bitCast(base +% @as(u64, @bitCast(@as(i64, imm12))))));
                    reg = @bitCast(@as(i64, sum32));
                },
                else => return error.TestUnexpectedResult,
            }
        }
        try std.testing.expectEqual(expected, reg);
    }
}

test "rv64_asm patches forward and backward JAL and bCond labels" {
    var a = Assembler.init(std.testing.allocator);
    defer a.deinit();

    const loop = try a.createLabel();
    const done = try a.createLabel();

    m_bind: {
        a.bindLabel(loop);
        break :m_bind;
    }
    try a.bCond(.eq, .a0, .zero, done); // 0: bne a0, zero, +8 ; 4: j done (+12)
    try a.addi(.a0, .a0, -1); // 8
    try a.j(loop); // 12: j loop (-12)
    a.bindLabel(done); // 16
    try a.ret();

    try a.patchFixups();

    // 0: bne a0, zero, +8 -> imm=8: b4_1=4 (bits 11..8 = 0100), funct3=001, rs1=10, rs2=0, op=0x63 -> 0x0005_1463
    try std.testing.expectEqual(@as(u32, 0x0005_1463), readWord(a.code.items, 0));
    // 4: jal zero, +12 -> b10_1=6 (bits 30..21 = 0x00C << 20 -> 0x00C0_006F)
    try std.testing.expectEqual(@as(u32, 0x00C0_006F), readWord(a.code.items, 1));
    // 12: jal zero, -12 (0xFFFF4) -> b20=1, b19_12=0xFF, b11=1, b10_1=0x3FA -> 0xFF5F_F06F
    try std.testing.expectEqual(@as(u32, 0xFF5F_F06F), readWord(a.code.items, 3));
}
