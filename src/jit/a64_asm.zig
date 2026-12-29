//! Minimal ARMv8-A (AArch64) machine-code emitter for JIT compilation.
//!
//! All instructions are fixed 32-bit little-endian words following the ARMv8-A
//! Architecture Reference Manual (ARM DDI 0487).
//!
//! Encoding and label-patching unit tests run on every host architecture
//! (including x86-64); executable code-memory tests run on AArch64 hosts.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
pub const code_memory = @import("code_memory.zig");
pub const CodeAllocation = code_memory.CodeAllocation;

pub const is_supported_host = (builtin.cpu.arch == .aarch64) and switch (builtin.os.tag) {
    .linux, .macos, .windows, .freebsd, .openbsd, .netbsd => true,
    else => false,
};

/// AArch64 64-bit / 32-bit general-purpose register encoding (0..31).
/// Encoding 31 acts as `SP` in stack/base-addressing and ADD/SUB-immediate
/// instructions, and as `XZR`/`WZR` in register-ALU, MOVZ/MOVK, and load/store
/// transfer-register positions.
pub const Reg = enum(u5) {
    x0 = 0,
    x1 = 1,
    x2 = 2,
    x3 = 3,
    x4 = 4,
    x5 = 5,
    x6 = 6,
    x7 = 7,
    x8 = 8,
    x9 = 9,
    x10 = 10,
    x11 = 11,
    x12 = 12,
    x13 = 13,
    x14 = 14,
    x15 = 15,
    x16 = 16, // IP0 (intra-procedure scratch 0, reserved for Masm lowering)
    x17 = 17, // IP1 (intra-procedure scratch 1, reserved for Masm lowering)
    x18 = 18, // Platform register (reserved on Apple ARM64 & Windows ARM64 — never allocated)
    x19 = 19,
    x20 = 20,
    x21 = 21,
    x22 = 22,
    x23 = 23,
    x24 = 24,
    x25 = 25,
    x26 = 26,
    x27 = 27,
    x28 = 28,
    x29 = 29, // FP (frame pointer)
    x30 = 30, // LR (link register)
    sp = 31, // SP / XZR depending on instruction form

    pub const ip0: Reg = .x16;
    pub const ip1: Reg = .x17;
    pub const fp: Reg = .x29;
    pub const lr: Reg = .x30;
    pub const xzr: Reg = .sp;

    pub inline fn enc(self: Reg) u32 {
        return @backingInt(self);
    }
};

/// AArch64 SIMD/FP register encoding (`d0..d31` / `v0..v31`).
pub const VReg = enum(u5) {
    d0 = 0,
    d1 = 1,
    d2 = 2,
    d3 = 3,
    d4 = 4,
    d5 = 5,
    d6 = 6,
    d7 = 7,
    d8 = 8,
    d9 = 9,
    d10 = 10,
    d11 = 11,
    d12 = 12,
    d13 = 13,
    d14 = 14,
    d15 = 15,
    d16 = 16,
    d17 = 17,
    d18 = 18,
    d19 = 19,
    d20 = 20,
    d21 = 21,
    d22 = 22,
    d23 = 23,
    d24 = 24,
    d25 = 25,
    d26 = 26,
    d27 = 27,
    d28 = 28,
    d29 = 29,
    d30 = 30,
    d31 = 31,

    pub inline fn enc(self: VReg) u32 {
        return @backingInt(self);
    }
};

/// ARMv8-A condition codes.
pub const Cond = enum(u4) {
    eq = 0x0, // Z == 1
    ne = 0x1, // Z == 0
    cs = 0x2, // C == 1 (HS / unsigned >=)
    cc = 0x3, // C == 0 (LO / unsigned <)
    mi = 0x4, // N == 1 (negative / sign)
    pl = 0x5, // N == 0 (non-negative / non-sign)
    vs = 0x6, // V == 1 (overflow / FP unordered)
    vc = 0x7, // V == 0 (no overflow / FP ordered)
    hi = 0x8, // C == 1 && Z == 0 (unsigned >)
    ls = 0x9, // C == 0 || Z == 1 (unsigned <=)
    ge = 0xA, // N == V (signed >=)
    lt = 0xB, // N != V (signed <)
    gt = 0xC, // Z == 0 && N == V (signed >)
    le = 0xD, // Z == 1 || N != V (signed <=)
    al = 0xE, // Always

    pub inline fn enc(self: Cond) u32 {
        return @backingInt(self);
    }
};

pub const Label = enum(u32) { _ };

const FixupKind = enum {
    imm26, // B, BL (bits 25..0)
    imm19, // B.cond, CBZ, CBNZ (bits 23..5)
};

const Fixup = struct {
    byte_offset: u32,
    label: Label,
    kind: FixupKind,
};

pub const Assembler = struct {
    allocator: Allocator,
    code: std.ArrayList(u8),
    labels: std.ArrayList(?u32),
    fixups: std.ArrayList(Fixup),

    pub fn init(allocator: Allocator) Assembler {
        return .{
            .allocator = allocator,
            .code = .empty,
            .labels = .empty,
            .fixups = .empty,
        };
    }

    pub noinline fn deinit(self: *Assembler) void {
        self.code.deinit(self.allocator);
        self.labels.deinit(self.allocator);
        self.fixups.deinit(self.allocator);
    }

    pub inline fn currentOffset(self: *const Assembler) u32 {
        return @intCast(self.code.items.len);
    }

    noinline fn emitInsn(self: *Assembler, insn: u32) !void {
        const bytes: [4]u8 = @bitCast(std.mem.nativeToLittle(u32, insn));
        try self.code.appendSlice(self.allocator, &bytes);
    }

    pub noinline fn createLabel(self: *Assembler) !Label {
        const idx: u32 = @intCast(self.labels.items.len);
        try self.labels.append(self.allocator, null);
        return @fromBackingInt(@intCast(idx));
    }

    pub noinline fn bindLabel(self: *Assembler, label: Label) void {
        self.labels.items[@backingInt(label)] = @intCast(self.code.items.len);
    }

    /// Resolves all label fixups into `self.code` in-place.
    pub noinline fn patchFixups(self: *Assembler) !void {
        for (self.fixups.items) |fx| {
            const target = self.labels.items[@backingInt(fx.label)] orelse return error.UnboundLabel;
            const byte_delta: i64 = @as(i64, target) - @as(i64, fx.byte_offset);
            std.debug.assert((byte_delta & 3) == 0);
            const word_delta: i64 = byte_delta >> 2;
            const slot = self.code.items[fx.byte_offset..][0..4];
            var insn = std.mem.littleToNative(u32, @bitCast(slot.*));
            switch (fx.kind) {
                .imm26 => {
                    if (word_delta < -(1 << 25) or word_delta >= (1 << 25)) return error.BranchOutOfRange;
                    const enc26: u32 = @as(u32, @truncate(@as(u64, @bitCast(word_delta)))) & 0x03FF_FFFF;
                    insn = (insn & 0xFC00_0000) | enc26;
                },
                .imm19 => {
                    if (word_delta < -(1 << 18) or word_delta >= (1 << 18)) return error.BranchOutOfRange;
                    const enc19: u32 = @as(u32, @truncate(@as(u64, @bitCast(word_delta)))) & 0x0007_FFFF;
                    insn = (insn & 0xFF00_001F) | (enc19 << 5);
                },
            }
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
    // Control flow
    // -------------------------------------------------------------------------

    pub noinline fn nop(self: *Assembler) !void {
        try self.emitInsn(0xD503_201F);
    }

    pub noinline fn ret(self: *Assembler) !void {
        try self.emitInsn(0xD65F_03C0); // RET x30
    }

    pub noinline fn b(self: *Assembler, target: Label) !void {
        const off = self.currentOffset();
        try self.emitInsn(0x1400_0000);
        try self.fixups.append(self.allocator, .{ .byte_offset = off, .label = target, .kind = .imm26 });
    }

    pub noinline fn bl(self: *Assembler, target: Label) !void {
        const off = self.currentOffset();
        try self.emitInsn(0x9400_0000);
        try self.fixups.append(self.allocator, .{ .byte_offset = off, .label = target, .kind = .imm26 });
    }

    pub noinline fn blr(self: *Assembler, rn: Reg) !void {
        try self.emitInsn(0xD63F_0000 | (rn.enc() << 5));
    }

    pub noinline fn bCond(self: *Assembler, cond: Cond, target: Label) !void {
        const off = self.currentOffset();
        try self.emitInsn(0x5400_0000 | cond.enc());
        try self.fixups.append(self.allocator, .{ .byte_offset = off, .label = target, .kind = .imm19 });
    }

    pub noinline fn cbz(self: *Assembler, is64: bool, rt: Reg, target: Label) !void {
        const off = self.currentOffset();
        const base: u32 = if (is64) 0xB400_0000 else 0x3400_0000;
        try self.emitInsn(base | rt.enc());
        try self.fixups.append(self.allocator, .{ .byte_offset = off, .label = target, .kind = .imm19 });
    }

    pub noinline fn cbnz(self: *Assembler, is64: bool, rt: Reg, target: Label) !void {
        const off = self.currentOffset();
        const base: u32 = if (is64) 0xB500_0000 else 0x3500_0000;
        try self.emitInsn(base | rt.enc());
        try self.fixups.append(self.allocator, .{ .byte_offset = off, .label = target, .kind = .imm19 });
    }

    // -------------------------------------------------------------------------
    // Moves & immediate materialization
    // -------------------------------------------------------------------------

    pub noinline fn movz(self: *Assembler, is64: bool, rd: Reg, imm16: u16, hw: u2) !void {
        const base: u32 = if (is64) 0xD280_0000 else 0x5280_0000;
        try self.emitInsn(base | (@as(u32, hw) << 21) | (@as(u32, imm16) << 5) | rd.enc());
    }

    pub noinline fn movn(self: *Assembler, is64: bool, rd: Reg, imm16: u16, hw: u2) !void {
        const base: u32 = if (is64) 0x9280_0000 else 0x1280_0000;
        try self.emitInsn(base | (@as(u32, hw) << 21) | (@as(u32, imm16) << 5) | rd.enc());
    }

    pub noinline fn movk(self: *Assembler, is64: bool, rd: Reg, imm16: u16, hw: u2) !void {
        const base: u32 = if (is64) 0xF280_0000 else 0x7280_0000;
        try self.emitInsn(base | (@as(u32, hw) << 21) | (@as(u32, imm16) << 5) | rd.enc());
    }

    /// Materializes an arbitrary 64-bit constant into `rd` using 1..4 instructions.
    pub noinline fn movImm64(self: *Assembler, rd: Reg, imm: u64) !void {
        const chunks = [4]u16{
            @truncate(imm),
            @truncate(imm >> 16),
            @truncate(imm >> 32),
            @truncate(imm >> 48),
        };
        var zero_chunks: usize = 0;
        var ones_chunks: usize = 0;
        for (chunks) |c| {
            if (c == 0) zero_chunks += 1;
            if (c == 0xFFFF) ones_chunks += 1;
        }
        if (ones_chunks > zero_chunks) {
            var emitted = false;
            for (chunks, 0..) |c, i| {
                if (c != 0xFFFF) {
                    if (!emitted) {
                        try self.movn(true, rd, ~c, @intCast(i));
                        emitted = true;
                    } else {
                        try self.movk(true, rd, c, @intCast(i));
                    }
                }
            }
            if (!emitted) {
                try self.movn(true, rd, 0, 0); // all 1s = -1
            }
        } else {
            var emitted = false;
            for (chunks, 0..) |c, i| {
                if (c != 0) {
                    if (!emitted) {
                        try self.movz(true, rd, c, @intCast(i));
                        emitted = true;
                    } else {
                        try self.movk(true, rd, c, @intCast(i));
                    }
                }
            }
            if (!emitted) {
                try self.movz(true, rd, 0, 0);
            }
        }
    }

    /// Materializes a 32-bit constant into `Wd` (zero-extending bits 32..63).
    pub noinline fn movImm32(self: *Assembler, rd: Reg, imm: u32) !void {
        const lo: u16 = @truncate(imm);
        const hi: u16 = @truncate(imm >> 16);
        if (hi == 0) {
            try self.movz(false, rd, lo, 0);
        } else if (lo == 0) {
            try self.movz(false, rd, hi, 1);
        } else if (hi == 0xFFFF) {
            try self.movn(false, rd, ~lo, 0);
        } else {
            try self.movz(false, rd, lo, 0);
            try self.movk(false, rd, hi, 1);
        }
    }

    pub noinline fn movReg64(self: *Assembler, rd: Reg, rn: Reg) !void {
        if (rd == rn) return;
        if (rd == .sp or rn == .sp) {
            try self.addImm(true, false, rd, rn, 0, false);
        } else {
            try self.orrReg(true, rd, .xzr, rn);
        }
    }

    pub noinline fn movReg32(self: *Assembler, rd: Reg, rn: Reg) !void {
        // Always emits ORR Wd, WZR, Wn so bits 32..63 are cleared even if rd == rn.
        try self.orrReg(false, rd, .xzr, rn);
    }

    // -------------------------------------------------------------------------
    // Integer ALU
    // -------------------------------------------------------------------------

    pub noinline fn addImm(self: *Assembler, is64: bool, set_flags: bool, rd: Reg, rn: Reg, imm12: u12, shift12: bool) !void {
        const sf: u32 = if (is64) (1 << 31) else 0;
        const s: u32 = if (set_flags) (1 << 29) else 0;
        const sh: u32 = if (shift12) (1 << 22) else 0;
        try self.emitInsn(sf | s | 0x1100_0000 | sh | (@as(u32, imm12) << 10) | (rn.enc() << 5) | rd.enc());
    }

    pub noinline fn subImm(self: *Assembler, is64: bool, set_flags: bool, rd: Reg, rn: Reg, imm12: u12, shift12: bool) !void {
        const sf: u32 = if (is64) (1 << 31) else 0;
        const s: u32 = if (set_flags) (1 << 29) else 0;
        const sh: u32 = if (shift12) (1 << 22) else 0;
        try self.emitInsn(sf | (1 << 30) | s | 0x1100_0000 | sh | (@as(u32, imm12) << 10) | (rn.enc() << 5) | rd.enc());
    }

    pub noinline fn addReg(self: *Assembler, is64: bool, set_flags: bool, rd: Reg, rn: Reg, rm: Reg) !void {
        const sf: u32 = if (is64) (1 << 31) else 0;
        const s: u32 = if (set_flags) (1 << 29) else 0;
        try self.emitInsn(sf | s | 0x0B00_0000 | (rm.enc() << 16) | (rn.enc() << 5) | rd.enc());
    }

    pub noinline fn subReg(self: *Assembler, is64: bool, set_flags: bool, rd: Reg, rn: Reg, rm: Reg) !void {
        const sf: u32 = if (is64) (1 << 31) else 0;
        const s: u32 = if (set_flags) (1 << 29) else 0;
        try self.emitInsn(sf | (1 << 30) | s | 0x0B00_0000 | (rm.enc() << 16) | (rn.enc() << 5) | rd.enc());
    }

    /// `ADD Xd, Xn, Xm` when `Xn` or `Xd` may be `SP` (extended register form UXTX #0).
    pub noinline fn addExt64(self: *Assembler, rd: Reg, rn: Reg, rm: Reg) !void {
        // sf=1, op=0, S=0, 01011, 00, 1, Rm, option=011(UXTX), imm3=000, Rn, Rd
        try self.emitInsn(0x8B20_6000 | (rm.enc() << 16) | (rn.enc() << 5) | rd.enc());
    }

    pub noinline fn andReg(self: *Assembler, is64: bool, set_flags: bool, rd: Reg, rn: Reg, rm: Reg) !void {
        const sf: u32 = if (is64) (1 << 31) else 0;
        const opc: u32 = if (set_flags) (0b11 << 29) else 0;
        try self.emitInsn(sf | opc | 0x0A00_0000 | (rm.enc() << 16) | (rn.enc() << 5) | rd.enc());
    }

    pub noinline fn bicReg(self: *Assembler, is64: bool, rd: Reg, rn: Reg, rm: Reg) !void {
        const sf: u32 = if (is64) (1 << 31) else 0;
        try self.emitInsn(sf | 0x0A20_0000 | (rm.enc() << 16) | (rn.enc() << 5) | rd.enc());
    }

    pub noinline fn orrReg(self: *Assembler, is64: bool, rd: Reg, rn: Reg, rm: Reg) !void {
        const sf: u32 = if (is64) (1 << 31) else 0;
        try self.emitInsn(sf | 0x2A00_0000 | (rm.enc() << 16) | (rn.enc() << 5) | rd.enc());
    }

    pub noinline fn ornReg(self: *Assembler, is64: bool, rd: Reg, rn: Reg, rm: Reg) !void {
        const sf: u32 = if (is64) (1 << 31) else 0;
        try self.emitInsn(sf | 0x2A20_0000 | (rm.enc() << 16) | (rn.enc() << 5) | rd.enc());
    }

    pub noinline fn mvnReg(self: *Assembler, is64: bool, rd: Reg, rm: Reg) !void {
        try self.ornReg(is64, rd, .xzr, rm);
    }

    pub noinline fn eorReg(self: *Assembler, is64: bool, rd: Reg, rn: Reg, rm: Reg) !void {
        const sf: u32 = if (is64) (1 << 31) else 0;
        try self.emitInsn(sf | 0x4A00_0000 | (rm.enc() << 16) | (rn.enc() << 5) | rd.enc());
    }

    pub noinline fn tstReg(self: *Assembler, is64: bool, rn: Reg, rm: Reg) !void {
        try self.andReg(is64, true, .xzr, rn, rm);
    }

    pub noinline fn cmpReg(self: *Assembler, is64: bool, rn: Reg, rm: Reg) !void {
        try self.subReg(is64, true, .xzr, rn, rm);
    }

    pub noinline fn cmpImm(self: *Assembler, is64: bool, rn: Reg, imm12: u12) !void {
        try self.subImm(is64, true, .xzr, rn, imm12, false);
    }

    pub noinline fn cmnImm(self: *Assembler, is64: bool, rn: Reg, imm12: u12) !void {
        try self.addImm(is64, true, .xzr, rn, imm12, false);
    }

    pub noinline fn mul(self: *Assembler, is64: bool, rd: Reg, rn: Reg, rm: Reg) !void {
        const base: u32 = if (is64) 0x9B00_7C00 else 0x1B00_7C00; // MADD rd, rn, rm, xzr
        try self.emitInsn(base | (rm.enc() << 16) | (rn.enc() << 5) | rd.enc());
    }

    /// `SMULL Xd, Wn, Wm` (`SMADDL Xd, Wn, Wm, XZR`): signed 32x32 -> 64-bit multiply.
    pub noinline fn smull(self: *Assembler, rd: Reg, rn: Reg, rm: Reg) !void {
        try self.emitInsn(0x9B20_7C00 | (rm.enc() << 16) | (rn.enc() << 5) | rd.enc());
    }

    /// `CMP Xn, Wm, SXTW` (`SUBS XZR, Xn, Wm, SXTW #0`).
    pub noinline fn cmpExtSxtw64(self: *Assembler, rn: Reg, rm: Reg) !void {
        try self.emitInsn(0xEB20_C01F | (rm.enc() << 16) | (rn.enc() << 5));
    }

    /// `CCMP Xn, #imm5, #nzcv, cond`: if `cond` holds, sets flags from `CMP Xn, #imm5`;
    /// otherwise sets NZCV directly to `nzcv`.
    pub noinline fn ccmpImm64(self: *Assembler, rn: Reg, imm5: u5, nzcv: u4, cond: Cond) !void {
        try self.emitInsn(0xFA40_0800 | (@as(u32, imm5) << 16) | (cond.enc() << 12) | (rn.enc() << 5) | @as(u32, nzcv));
    }

    pub noinline fn msub(self: *Assembler, is64: bool, rd: Reg, rn: Reg, rm: Reg, ra: Reg) !void {
        const base: u32 = if (is64) 0x9B00_8000 else 0x1B00_8000;
        try self.emitInsn(base | (rm.enc() << 16) | (ra.enc() << 10) | (rn.enc() << 5) | rd.enc());
    }

    pub noinline fn udiv(self: *Assembler, is64: bool, rd: Reg, rn: Reg, rm: Reg) !void {
        const base: u32 = if (is64) 0x9AC0_0800 else 0x1AC0_0800;
        try self.emitInsn(base | (rm.enc() << 16) | (rn.enc() << 5) | rd.enc());
    }

    pub noinline fn lslv(self: *Assembler, is64: bool, rd: Reg, rn: Reg, rm: Reg) !void {
        const base: u32 = if (is64) 0x9AC0_2000 else 0x1AC0_2000;
        try self.emitInsn(base | (rm.enc() << 16) | (rn.enc() << 5) | rd.enc());
    }

    pub noinline fn lsrv(self: *Assembler, is64: bool, rd: Reg, rn: Reg, rm: Reg) !void {
        const base: u32 = if (is64) 0x9AC0_2400 else 0x1AC0_2400;
        try self.emitInsn(base | (rm.enc() << 16) | (rn.enc() << 5) | rd.enc());
    }

    pub noinline fn asrv(self: *Assembler, is64: bool, rd: Reg, rn: Reg, rm: Reg) !void {
        const base: u32 = if (is64) 0x9AC0_2800 else 0x1AC0_2800;
        try self.emitInsn(base | (rm.enc() << 16) | (rn.enc() << 5) | rd.enc());
    }

    pub noinline fn ubfm(self: *Assembler, is64: bool, rd: Reg, rn: Reg, immr: u6, imms: u6) !void {
        const base: u32 = if (is64) 0xD340_0000 else 0x5300_0000;
        try self.emitInsn(base | (@as(u32, immr) << 16) | (@as(u32, imms) << 10) | (rn.enc() << 5) | rd.enc());
    }

    pub noinline fn sbfm(self: *Assembler, is64: bool, rd: Reg, rn: Reg, immr: u6, imms: u6) !void {
        const base: u32 = if (is64) 0x9340_0000 else 0x1300_0000;
        try self.emitInsn(base | (@as(u32, immr) << 16) | (@as(u32, imms) << 10) | (rn.enc() << 5) | rd.enc());
    }

    pub noinline fn lslImm64(self: *Assembler, rd: Reg, rn: Reg, shift: u6) !void {
        if (shift == 0) return self.movReg64(rd, rn);
        const immr: u6 = @intCast(64 - @as(u7, shift));
        const imms: u6 = @intCast(63 - @as(u7, shift));
        try self.ubfm(true, rd, rn, immr, imms);
    }

    pub noinline fn lsrImm64(self: *Assembler, rd: Reg, rn: Reg, shift: u6) !void {
        try self.ubfm(true, rd, rn, shift, 63);
    }

    pub noinline fn lslImm32(self: *Assembler, rd: Reg, rn: Reg, shift: u5) !void {
        if (shift == 0) return self.movReg32(rd, rn);
        const immr: u6 = @intCast(32 - @as(u6, shift));
        const imms: u6 = @intCast(31 - @as(u6, shift));
        try self.ubfm(false, rd, rn, immr, imms);
    }

    pub noinline fn lsrImm32(self: *Assembler, rd: Reg, rn: Reg, shift: u5) !void {
        try self.ubfm(false, rd, rn, shift, 31);
    }

    pub noinline fn asrImm32(self: *Assembler, rd: Reg, rn: Reg, shift: u5) !void {
        try self.sbfm(false, rd, rn, shift, 31);
    }

    pub noinline fn uxtb(self: *Assembler, rd: Reg, rn: Reg) !void {
        try self.ubfm(false, rd, rn, 0, 7);
    }

    pub noinline fn csel(self: *Assembler, is64: bool, rd: Reg, rn: Reg, rm: Reg, cond: Cond) !void {
        const base: u32 = if (is64) 0x9A80_0000 else 0x1A80_0000;
        try self.emitInsn(base | (rm.enc() << 16) | (cond.enc() << 12) | (rn.enc() << 5) | rd.enc());
    }

    // -------------------------------------------------------------------------
    // Loads & stores (raw encodings + arbitrary-displacement helpers)
    // -------------------------------------------------------------------------

    pub noinline fn ldr64Imm(self: *Assembler, rt: Reg, rn: Reg, uimm12_scaled: u12) !void {
        try self.emitInsn(0xF940_0000 | (@as(u32, uimm12_scaled) << 10) | (rn.enc() << 5) | rt.enc());
    }

    pub noinline fn str64Imm(self: *Assembler, rt: Reg, rn: Reg, uimm12_scaled: u12) !void {
        try self.emitInsn(0xF900_0000 | (@as(u32, uimm12_scaled) << 10) | (rn.enc() << 5) | rt.enc());
    }

    pub noinline fn ldr32Imm(self: *Assembler, rt: Reg, rn: Reg, uimm12_scaled: u12) !void {
        try self.emitInsn(0xB940_0000 | (@as(u32, uimm12_scaled) << 10) | (rn.enc() << 5) | rt.enc());
    }

    pub noinline fn str32Imm(self: *Assembler, rt: Reg, rn: Reg, uimm12_scaled: u12) !void {
        try self.emitInsn(0xB900_0000 | (@as(u32, uimm12_scaled) << 10) | (rn.enc() << 5) | rt.enc());
    }

    pub noinline fn ldrhImm(self: *Assembler, rt: Reg, rn: Reg, uimm12_scaled: u12) !void {
        try self.emitInsn(0x7940_0000 | (@as(u32, uimm12_scaled) << 10) | (rn.enc() << 5) | rt.enc());
    }

    pub noinline fn strhImm(self: *Assembler, rt: Reg, rn: Reg, uimm12_scaled: u12) !void {
        try self.emitInsn(0x7900_0000 | (@as(u32, uimm12_scaled) << 10) | (rn.enc() << 5) | rt.enc());
    }

    pub noinline fn ldrbImm(self: *Assembler, rt: Reg, rn: Reg, uimm12: u12) !void {
        try self.emitInsn(0x3940_0000 | (@as(u32, uimm12) << 10) | (rn.enc() << 5) | rt.enc());
    }

    pub noinline fn strbImm(self: *Assembler, rt: Reg, rn: Reg, uimm12: u12) !void {
        try self.emitInsn(0x3900_0000 | (@as(u32, uimm12) << 10) | (rn.enc() << 5) | rt.enc());
    }

    pub noinline fn ldrF64Imm(self: *Assembler, vt: VReg, rn: Reg, uimm12_scaled: u12) !void {
        try self.emitInsn(0xFD40_0000 | (@as(u32, uimm12_scaled) << 10) | (rn.enc() << 5) | vt.enc());
    }

    pub noinline fn strF64Imm(self: *Assembler, vt: VReg, rn: Reg, uimm12_scaled: u12) !void {
        try self.emitInsn(0xFD00_0000 | (@as(u32, uimm12_scaled) << 10) | (rn.enc() << 5) | vt.enc());
    }

    fn emitUnscaled(self: *Assembler, base_op: u32, rt_enc: u32, rn: Reg, simm9: i9) !void {
        const enc9: u32 = @as(u32, @as(u9, @bitCast(simm9)));
        try self.emitInsn(base_op | (enc9 << 12) | (rn.enc() << 5) | rt_enc);
    }

    pub noinline fn ldur64(self: *Assembler, rt: Reg, rn: Reg, simm9: i9) !void {
        try self.emitUnscaled(0xF840_0000, rt.enc(), rn, simm9);
    }

    pub noinline fn stur64(self: *Assembler, rt: Reg, rn: Reg, simm9: i9) !void {
        try self.emitUnscaled(0xF800_0000, rt.enc(), rn, simm9);
    }

    pub noinline fn ldur32(self: *Assembler, rt: Reg, rn: Reg, simm9: i9) !void {
        try self.emitUnscaled(0xB840_0000, rt.enc(), rn, simm9);
    }

    pub noinline fn stur32(self: *Assembler, rt: Reg, rn: Reg, simm9: i9) !void {
        try self.emitUnscaled(0xB800_0000, rt.enc(), rn, simm9);
    }

    pub noinline fn ldurh(self: *Assembler, rt: Reg, rn: Reg, simm9: i9) !void {
        try self.emitUnscaled(0x7840_0000, rt.enc(), rn, simm9);
    }

    pub noinline fn sturh(self: *Assembler, rt: Reg, rn: Reg, simm9: i9) !void {
        try self.emitUnscaled(0x7800_0000, rt.enc(), rn, simm9);
    }

    pub noinline fn ldurb(self: *Assembler, rt: Reg, rn: Reg, simm9: i9) !void {
        try self.emitUnscaled(0x3840_0000, rt.enc(), rn, simm9);
    }

    pub noinline fn sturb(self: *Assembler, rt: Reg, rn: Reg, simm9: i9) !void {
        try self.emitUnscaled(0x3800_0000, rt.enc(), rn, simm9);
    }

    pub noinline fn ldurF64(self: *Assembler, vt: VReg, rn: Reg, simm9: i9) !void {
        try self.emitUnscaled(0xFC40_0000, vt.enc(), rn, simm9);
    }

    pub noinline fn sturF64(self: *Assembler, vt: VReg, rn: Reg, simm9: i9) !void {
        try self.emitUnscaled(0xFC00_0000, vt.enc(), rn, simm9);
    }

    pub noinline fn ldr64Reg(self: *Assembler, rt: Reg, rn: Reg, rm: Reg, scale_by_8: bool) !void {
        const s: u32 = if (scale_by_8) (1 << 12) else 0;
        try self.emitInsn(0xF860_6800 | s | (rm.enc() << 16) | (rn.enc() << 5) | rt.enc());
    }

    pub noinline fn str64Reg(self: *Assembler, rt: Reg, rn: Reg, rm: Reg, scale_by_8: bool) !void {
        const s: u32 = if (scale_by_8) (1 << 12) else 0;
        try self.emitInsn(0xF820_6800 | s | (rm.enc() << 16) | (rn.enc() << 5) | rt.enc());
    }

    pub noinline fn ldr32Reg(self: *Assembler, rt: Reg, rn: Reg, rm: Reg, scale_by_4: bool) !void {
        const s: u32 = if (scale_by_4) (1 << 12) else 0;
        try self.emitInsn(0xB860_6800 | s | (rm.enc() << 16) | (rn.enc() << 5) | rt.enc());
    }

    pub noinline fn str32Reg(self: *Assembler, rt: Reg, rn: Reg, rm: Reg, scale_by_4: bool) !void {
        const s: u32 = if (scale_by_4) (1 << 12) else 0;
        try self.emitInsn(0xB820_6800 | s | (rm.enc() << 16) | (rn.enc() << 5) | rt.enc());
    }

    pub noinline fn ldrbReg(self: *Assembler, rt: Reg, rn: Reg, rm: Reg) !void {
        try self.emitInsn(0x3860_6800 | (rm.enc() << 16) | (rn.enc() << 5) | rt.enc());
    }

    pub noinline fn strbReg(self: *Assembler, rt: Reg, rn: Reg, rm: Reg) !void {
        try self.emitInsn(0x3820_6800 | (rm.enc() << 16) | (rn.enc() << 5) | rt.enc());
    }

    pub noinline fn ldrF64Reg(self: *Assembler, vt: VReg, rn: Reg, rm: Reg, scale_by_8: bool) !void {
        const s: u32 = if (scale_by_8) (1 << 12) else 0;
        try self.emitInsn(0xFC60_6800 | s | (rm.enc() << 16) | (rn.enc() << 5) | vt.enc());
    }

    pub noinline fn strF64Reg(self: *Assembler, vt: VReg, rn: Reg, rm: Reg, scale_by_8: bool) !void {
        const s: u32 = if (scale_by_8) (1 << 12) else 0;
        try self.emitInsn(0xFC20_6800 | s | (rm.enc() << 16) | (rn.enc() << 5) | vt.enc());
    }

    fn emitPair(self: *Assembler, base_op: u32, rt1_enc: u32, rt2_enc: u32, rn: Reg, byte_off: i32) !void {
        std.debug.assert((byte_off & 7) == 0);
        const scaled: i32 = @divExact(byte_off, 8);
        std.debug.assert(scaled >= -64 and scaled <= 63);
        const imm7: u32 = @as(u32, @as(u7, @bitCast(@as(i7, @intCast(scaled)))));
        try self.emitInsn(base_op | (imm7 << 15) | (rt2_enc << 10) | (rn.enc() << 5) | rt1_enc);
    }

    pub noinline fn stp64(self: *Assembler, rt1: Reg, rt2: Reg, rn: Reg, byte_off: i32) !void {
        try self.emitPair(0xA900_0000, rt1.enc(), rt2.enc(), rn, byte_off);
    }

    pub noinline fn ldp64(self: *Assembler, rt1: Reg, rt2: Reg, rn: Reg, byte_off: i32) !void {
        try self.emitPair(0xA940_0000, rt1.enc(), rt2.enc(), rn, byte_off);
    }

    pub noinline fn stp64Pre(self: *Assembler, rt1: Reg, rt2: Reg, rn: Reg, byte_off: i32) !void {
        try self.emitPair(0xA980_0000, rt1.enc(), rt2.enc(), rn, byte_off);
    }

    pub noinline fn ldp64Post(self: *Assembler, rt1: Reg, rt2: Reg, rn: Reg, byte_off: i32) !void {
        try self.emitPair(0xA8C0_0000, rt1.enc(), rt2.enc(), rn, byte_off);
    }

    pub noinline fn stpF64(self: *Assembler, vt1: VReg, vt2: VReg, rn: Reg, byte_off: i32) !void {
        try self.emitPair(0x6D00_0000, vt1.enc(), vt2.enc(), rn, byte_off);
    }

    pub noinline fn ldpF64(self: *Assembler, vt1: VReg, vt2: VReg, rn: Reg, byte_off: i32) !void {
        try self.emitPair(0x6D40_0000, vt1.enc(), vt2.enc(), rn, byte_off);
    }

    pub noinline fn stpF64Pre(self: *Assembler, vt1: VReg, vt2: VReg, rn: Reg, byte_off: i32) !void {
        try self.emitPair(0x6D80_0000, vt1.enc(), vt2.enc(), rn, byte_off);
    }

    pub noinline fn ldpF64Post(self: *Assembler, vt1: VReg, vt2: VReg, rn: Reg, byte_off: i32) !void {
        try self.emitPair(0x6CC0_0000, vt1.enc(), vt2.enc(), rn, byte_off);
    }

    /// Pre-indexed 64-bit store: `STR Xt, [Xn, #simm9]!` (used for 16-byte aligned stack push).
    pub noinline fn str64Pre(self: *Assembler, rt: Reg, rn: Reg, simm9: i9) !void {
        const enc9: u32 = @as(u32, @as(u9, @bitCast(simm9)));
        try self.emitInsn(0xF800_0C00 | (enc9 << 12) | (rn.enc() << 5) | rt.enc());
    }

    /// Post-indexed 64-bit load: `LDR Xt, [Xn], #simm9` (used for 16-byte aligned stack pop).
    pub noinline fn ldr64Post(self: *Assembler, rt: Reg, rn: Reg, simm9: i9) !void {
        const enc9: u32 = @as(u32, @as(u9, @bitCast(simm9)));
        try self.emitInsn(0xF840_0400 | (enc9 << 12) | (rn.enc() << 5) | rt.enc());
    }

    /// Computes `dst = base + disp` for any signed 32-bit `disp`, using `ip1`
    /// as scratch if `disp` does not fit in a single `ADD`/`SUB` immediate.
    pub noinline fn addImmAny64(self: *Assembler, dst: Reg, base: Reg, disp: i32) !void {
        if (disp == 0) {
            return self.movReg64(dst, base);
        } else if (disp > 0 and disp <= 4095) {
            return self.addImm(true, false, dst, base, @intCast(disp), false);
        } else if (disp < 0 and disp >= -4095) {
            return self.subImm(true, false, dst, base, @intCast(-disp), false);
        } else if (disp > 0 and (disp & 0xFFF) == 0 and (disp >> 12) <= 4095) {
            return self.addImm(true, false, dst, base, @intCast(disp >> 12), true);
        } else if (disp < 0 and ((-disp) & 0xFFF) == 0 and ((-disp) >> 12) <= 4095) {
            return self.subImm(true, false, dst, base, @intCast((-disp) >> 12), true);
        } else {
            const abs_u64: u64 = @bitCast(@as(i64, disp));
            try self.movImm64(.ip1, abs_u64);
            if (dst == .sp or base == .sp) {
                try self.addExt64(dst, base, .ip1);
            } else {
                try self.addReg(true, false, dst, base, .ip1);
            }
        }
    }

    /// Arbitrary-displacement 64-bit load (uses `ip1` if `disp` is out of immediate range).
    pub noinline fn load64(self: *Assembler, rt: Reg, base: Reg, disp: i32) !void {
        if (disp >= 0 and (disp & 7) == 0 and disp <= 32760) {
            try self.ldr64Imm(rt, base, @intCast(@divExact(disp, 8)));
        } else if (disp >= -256 and disp <= 255) {
            try self.ldur64(rt, base, @intCast(disp));
        } else {
            try self.addImmAny64(.ip1, base, disp);
            try self.ldr64Imm(rt, .ip1, 0);
        }
    }

    pub noinline fn store64(self: *Assembler, base: Reg, disp: i32, rt: Reg) !void {
        if (disp >= 0 and (disp & 7) == 0 and disp <= 32760) {
            try self.str64Imm(rt, base, @intCast(@divExact(disp, 8)));
        } else if (disp >= -256 and disp <= 255) {
            try self.stur64(rt, base, @intCast(disp));
        } else {
            try self.addImmAny64(.ip1, base, disp);
            try self.str64Imm(rt, .ip1, 0);
        }
    }

    pub noinline fn load32(self: *Assembler, rt: Reg, base: Reg, disp: i32) !void {
        if (disp >= 0 and (disp & 3) == 0 and disp <= 16380) {
            try self.ldr32Imm(rt, base, @intCast(@divExact(disp, 4)));
        } else if (disp >= -256 and disp <= 255) {
            try self.ldur32(rt, base, @intCast(disp));
        } else {
            try self.addImmAny64(.ip1, base, disp);
            try self.ldr32Imm(rt, .ip1, 0);
        }
    }

    pub noinline fn store32(self: *Assembler, base: Reg, disp: i32, rt: Reg) !void {
        if (disp >= 0 and (disp & 3) == 0 and disp <= 16380) {
            try self.str32Imm(rt, base, @intCast(@divExact(disp, 4)));
        } else if (disp >= -256 and disp <= 255) {
            try self.stur32(rt, base, @intCast(disp));
        } else {
            try self.addImmAny64(.ip1, base, disp);
            try self.str32Imm(rt, .ip1, 0);
        }
    }

    pub noinline fn load16z(self: *Assembler, rt: Reg, base: Reg, disp: i32) !void {
        if (disp >= 0 and (disp & 1) == 0 and disp <= 8190) {
            try self.ldrhImm(rt, base, @intCast(@divExact(disp, 2)));
        } else if (disp >= -256 and disp <= 255) {
            try self.ldurh(rt, base, @intCast(disp));
        } else {
            try self.addImmAny64(.ip1, base, disp);
            try self.ldrhImm(rt, .ip1, 0);
        }
    }

    pub noinline fn store16(self: *Assembler, base: Reg, disp: i32, rt: Reg) !void {
        if (disp >= 0 and (disp & 1) == 0 and disp <= 8190) {
            try self.strhImm(rt, base, @intCast(@divExact(disp, 2)));
        } else if (disp >= -256 and disp <= 255) {
            try self.sturh(rt, base, @intCast(disp));
        } else {
            try self.addImmAny64(.ip1, base, disp);
            try self.strhImm(rt, .ip1, 0);
        }
    }

    pub noinline fn load8z(self: *Assembler, rt: Reg, base: Reg, disp: i32) !void {
        if (disp >= 0 and disp <= 4095) {
            try self.ldrbImm(rt, base, @intCast(disp));
        } else if (disp >= -256 and disp <= 255) {
            try self.ldurb(rt, base, @intCast(disp));
        } else {
            try self.addImmAny64(.ip1, base, disp);
            try self.ldrbImm(rt, .ip1, 0);
        }
    }

    pub noinline fn store8(self: *Assembler, base: Reg, disp: i32, rt: Reg) !void {
        if (disp >= 0 and disp <= 4095) {
            try self.strbImm(rt, base, @intCast(disp));
        } else if (disp >= -256 and disp <= 255) {
            try self.sturb(rt, base, @intCast(disp));
        } else {
            try self.addImmAny64(.ip1, base, disp);
            try self.strbImm(rt, .ip1, 0);
        }
    }

    pub noinline fn loadF64(self: *Assembler, vt: VReg, base: Reg, disp: i32) !void {
        if (disp >= 0 and (disp & 7) == 0 and disp <= 32760) {
            try self.ldrF64Imm(vt, base, @intCast(@divExact(disp, 8)));
        } else if (disp >= -256 and disp <= 255) {
            try self.ldurF64(vt, base, @intCast(disp));
        } else {
            try self.addImmAny64(.ip1, base, disp);
            try self.ldrF64Imm(vt, .ip1, 0);
        }
    }

    pub noinline fn storeF64(self: *Assembler, base: Reg, disp: i32, vt: VReg) !void {
        if (disp >= 0 and (disp & 7) == 0 and disp <= 32760) {
            try self.strF64Imm(vt, base, @intCast(@divExact(disp, 8)));
        } else if (disp >= -256 and disp <= 255) {
            try self.sturF64(vt, base, @intCast(disp));
        } else {
            try self.addImmAny64(.ip1, base, disp);
            try self.strF64Imm(vt, .ip1, 0);
        }
    }

    // -------------------------------------------------------------------------
    // Floating-point scalar IEEE-754 double & 64-bit bitwise SIMD
    // -------------------------------------------------------------------------

    pub noinline fn fmovGprToFpr(self: *Assembler, vd: VReg, rn: Reg) !void {
        try self.emitInsn(0x9E67_0000 | (rn.enc() << 5) | vd.enc());
    }

    pub noinline fn fmovFprToGpr(self: *Assembler, rd: Reg, vn: VReg) !void {
        try self.emitInsn(0x9E66_0000 | (vn.enc() << 5) | rd.enc());
    }

    pub noinline fn fmovF64(self: *Assembler, vd: VReg, vn: VReg) !void {
        if (vd == vn) return;
        try self.emitInsn(0x1E60_4000 | (vn.enc() << 5) | vd.enc());
    }

    pub noinline fn fabsF64(self: *Assembler, vd: VReg, vn: VReg) !void {
        try self.emitInsn(0x1E60_C000 | (vn.enc() << 5) | vd.enc());
    }

    pub noinline fn fnegF64(self: *Assembler, vd: VReg, vn: VReg) !void {
        try self.emitInsn(0x1E61_4000 | (vn.enc() << 5) | vd.enc());
    }

    pub noinline fn fsqrtF64(self: *Assembler, vd: VReg, vn: VReg) !void {
        try self.emitInsn(0x1E61_C000 | (vn.enc() << 5) | vd.enc());
    }

    pub noinline fn frintpF64(self: *Assembler, vd: VReg, vn: VReg) !void {
        try self.emitInsn(0x1E64_C000 | (vn.enc() << 5) | vd.enc()); // ceil
    }

    pub noinline fn frintmF64(self: *Assembler, vd: VReg, vn: VReg) !void {
        try self.emitInsn(0x1E65_4000 | (vn.enc() << 5) | vd.enc()); // floor
    }

    pub noinline fn frintzF64(self: *Assembler, vd: VReg, vn: VReg) !void {
        try self.emitInsn(0x1E65_C000 | (vn.enc() << 5) | vd.enc()); // trunc
    }

    pub noinline fn faddF64(self: *Assembler, vd: VReg, vn: VReg, vm: VReg) !void {
        try self.emitInsn(0x1E60_2800 | (vm.enc() << 16) | (vn.enc() << 5) | vd.enc());
    }

    pub noinline fn fsubF64(self: *Assembler, vd: VReg, vn: VReg, vm: VReg) !void {
        try self.emitInsn(0x1E60_3800 | (vm.enc() << 16) | (vn.enc() << 5) | vd.enc());
    }

    pub noinline fn fmulF64(self: *Assembler, vd: VReg, vn: VReg, vm: VReg) !void {
        try self.emitInsn(0x1E60_0800 | (vm.enc() << 16) | (vn.enc() << 5) | vd.enc());
    }

    pub noinline fn fdivF64(self: *Assembler, vd: VReg, vn: VReg, vm: VReg) !void {
        try self.emitInsn(0x1E60_1800 | (vm.enc() << 16) | (vn.enc() << 5) | vd.enc());
    }

    pub noinline fn fmaxF64(self: *Assembler, vd: VReg, vn: VReg, vm: VReg) !void {
        try self.emitInsn(0x1E60_4800 | (vm.enc() << 16) | (vn.enc() << 5) | vd.enc());
    }

    pub noinline fn fminF64(self: *Assembler, vd: VReg, vn: VReg, vm: VReg) !void {
        try self.emitInsn(0x1E60_5800 | (vm.enc() << 16) | (vn.enc() << 5) | vd.enc());
    }

    pub noinline fn fcmpF64(self: *Assembler, vn: VReg, vm: VReg) !void {
        try self.emitInsn(0x1E60_2000 | (vm.enc() << 16) | (vn.enc() << 5));
    }

    pub noinline fn fcvtzs32(self: *Assembler, rd: Reg, vn: VReg) !void {
        try self.emitInsn(0x1E78_0000 | (vn.enc() << 5) | rd.enc());
    }

    pub noinline fn fcvtzs64(self: *Assembler, rd: Reg, vn: VReg) !void {
        try self.emitInsn(0x9E78_0000 | (vn.enc() << 5) | rd.enc());
    }

    pub noinline fn scvtf32(self: *Assembler, vd: VReg, rn: Reg) !void {
        try self.emitInsn(0x1E62_0000 | (rn.enc() << 5) | vd.enc());
    }

    pub noinline fn scvtf64(self: *Assembler, vd: VReg, rn: Reg) !void {
        try self.emitInsn(0x9E62_0000 | (rn.enc() << 5) | vd.enc());
    }

    pub noinline fn andV8B(self: *Assembler, vd: VReg, vn: VReg, vm: VReg) !void {
        try self.emitInsn(0x0E20_1C00 | (vm.enc() << 16) | (vn.enc() << 5) | vd.enc());
    }

    pub noinline fn orrV8B(self: *Assembler, vd: VReg, vn: VReg, vm: VReg) !void {
        try self.emitInsn(0x0EA0_1C00 | (vm.enc() << 16) | (vn.enc() << 5) | vd.enc());
    }

    pub noinline fn eorV8B(self: *Assembler, vd: VReg, vn: VReg, vm: VReg) !void {
        try self.emitInsn(0x2E20_1C00 | (vm.enc() << 16) | (vn.enc() << 5) | vd.enc());
    }
};

fn readInsn(code: []const u8, index: usize) u32 {
    const off = index * 4;
    return std.mem.littleToNative(u32, @bitCast(code[off..][0..4].*));
}

test "a64_asm encodes core prologue/epilogue, ALU, and shift instructions" {
    var a = Assembler.init(std.testing.allocator);
    defer a.deinit();

    // STP x29, x30, [sp, #-16]!  -> 0xA9BF7BFD
    try a.stp64Pre(.fp, .lr, .sp, -16);
    // MOV x0, x1 (ORR x0, xzr, x1) -> 0xAA0103E0
    try a.movReg64(.x0, .x1);
    // LSR x0, x0, #47 (UBFM x0, x0, #47, #63) -> 0xD36FFC00
    try a.lsrImm64(.x0, .x0, 47);
    // LSL x0, x0, #4 (UBFM x0, x0, #60, #59) -> 0xD37CEC00
    try a.lslImm64(.x0, .x0, 4);
    // ADD x0, x1, x2 -> 0x8B020020
    try a.addReg(true, false, .x0, .x1, .x2);
    // SUBS xzr, x0, #16 -> 0xF100401F
    try a.cmpImm(true, .x0, 16);
    // MUL w0, w1, w2 (MADD w0, w1, w2, wzr) -> 0x1B027C20
    try a.mul(false, .x0, .x1, .x2);
    // UDIV x0, x0, x1 -> 0x9AC10800
    try a.udiv(true, .x0, .x0, .x1);
    // LDP x29, x30, [sp], #16 -> 0xA8C17BFD
    try a.ldp64Post(.fp, .lr, .sp, 16);
    // RET -> 0xD65F03C0
    try a.ret();

    try std.testing.expectEqual(@as(u32, 0xA9BF_7BFD), readInsn(a.code.items, 0));
    try std.testing.expectEqual(@as(u32, 0xAA01_03E0), readInsn(a.code.items, 1));
    try std.testing.expectEqual(@as(u32, 0xD36F_FC00), readInsn(a.code.items, 2));
    try std.testing.expectEqual(@as(u32, 0xD37C_EC00), readInsn(a.code.items, 3));
    try std.testing.expectEqual(@as(u32, 0x8B02_0020), readInsn(a.code.items, 4));
    try std.testing.expectEqual(@as(u32, 0xF100_401F), readInsn(a.code.items, 5));
    try std.testing.expectEqual(@as(u32, 0x1B02_7C20), readInsn(a.code.items, 6));
    try std.testing.expectEqual(@as(u32, 0x9AC1_0800), readInsn(a.code.items, 7));
    try std.testing.expectEqual(@as(u32, 0xA8C1_7BFD), readInsn(a.code.items, 8));
    try std.testing.expectEqual(@as(u32, 0xD65F_03C0), readInsn(a.code.items, 9));
}

test "a64_asm encodes scalar FP, indexed loads/stores, and 64-bit immediates" {
    var a = Assembler.init(std.testing.allocator);
    defer a.deinit();

    // FMOV d0, x0 -> 0x9E670000
    try a.fmovGprToFpr(.d0, .x0);
    // FADD d0, d0, d1 -> 0x1E612800
    try a.faddF64(.d0, .d0, .d1);
    // FSQRT d0, d0 -> 0x1E61C000
    try a.fsqrtF64(.d0, .d0);
    // FRINTM d0, d0 -> 0x1E654000
    try a.frintmF64(.d0, .d0);
    // FCMP d0, d1 -> 0x1E612000
    try a.fcmpF64(.d0, .d1);
    // FCVTZS w1, d0 -> 0x1E780001
    try a.fcvtzs32(.x1, .d0);
    // SCVTF d2, x1 -> 0x9E620022
    try a.scvtf64(.d2, .x1);
    // LDR x0, [x19, x1, LSL #3] -> 0xF8617A60
    try a.ldr64Reg(.x0, .x19, .x1, true);
    // STR d0, [x19, x1, LSL #3] -> 0xFC217A60
    try a.strF64Reg(.d0, .x19, .x1, true);
    // MOVZ x0, #0xFFF9, LSL #48 (JSValue.BASE_TAG) -> 1 instruction: 0xD2FFFF20
    try a.movImm64(.x0, 0xFFF9_0000_0000_0000);

    try std.testing.expectEqual(@as(u32, 0x9E67_0000), readInsn(a.code.items, 0));
    try std.testing.expectEqual(@as(u32, 0x1E61_2800), readInsn(a.code.items, 1));
    try std.testing.expectEqual(@as(u32, 0x1E61_C000), readInsn(a.code.items, 2));
    try std.testing.expectEqual(@as(u32, 0x1E65_4000), readInsn(a.code.items, 3));
    try std.testing.expectEqual(@as(u32, 0x1E61_2000), readInsn(a.code.items, 4));
    try std.testing.expectEqual(@as(u32, 0x1E78_0001), readInsn(a.code.items, 5));
    try std.testing.expectEqual(@as(u32, 0x9E62_0022), readInsn(a.code.items, 6));
    try std.testing.expectEqual(@as(u32, 0xF861_7A60), readInsn(a.code.items, 7));
    try std.testing.expectEqual(@as(u32, 0xFC21_7A60), readInsn(a.code.items, 8));
    try std.testing.expectEqual(@as(u32, 0xD2FF_FF20), readInsn(a.code.items, 9));
}

test "a64_asm patches forward and backward B, B.cond, and CBZ branches" {
    var a = Assembler.init(std.testing.allocator);
    defer a.deinit();

    const loop_lbl = try a.createLabel();
    const exit_lbl = try a.createLabel();

    a.bindLabel(loop_lbl); // insn 0
    try a.cbz(true, .x0, exit_lbl); // insn 0 -> +3 words
    try a.bCond(.ne, exit_lbl); // insn 1 -> +2 words
    try a.b(loop_lbl); // insn 2 -> -2 words
    a.bindLabel(exit_lbl); // insn 3
    try a.ret();

    try a.patchFixups();

    // CBZ x0, +12 (+3 insns): 0xB4000000 | (3 << 5) | 0 = 0xB4000060
    try std.testing.expectEqual(@as(u32, 0xB400_0060), readInsn(a.code.items, 0));
    // B.NE +8 (+2 insns): 0x54000001 | (2 << 5) = 0x54000041
    try std.testing.expectEqual(@as(u32, 0x5400_0041), readInsn(a.code.items, 1));
    // B -8 (-2 insns): 0x14000000 | 0x03FFFFFE = 0x17FFFFFE
    try std.testing.expectEqual(@as(u32, 0x17FF_FFFE), readInsn(a.code.items, 2));
}
