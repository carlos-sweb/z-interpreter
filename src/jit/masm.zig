//! Portable MacroAssembler (`Masm`) for all JIT tiers.
//!
//! Translates architecture-independent register, memory, FP, NaN-boxing,
//! branch, and C-ABI call primitives into the active target backend
//! (`x64_asm` today; `arch/aarch64.zig` in J-Port 2).
//!
//! Supports both:
//! - Owned emission (`Masm.init(allocator)` / `deinit()` / `finalizeExecutable()`)
//! - Zero-overhead borrowed view (`Masm.wrap(raw_asm)`) for incremental
//!   migration of emitters across J-Port 1A/1B/1C.

const std = @import("std");
const Allocator = std.mem.Allocator;
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;
pub const abi = @import("abi.zig");
pub const code_memory = @import("code_memory.zig");
pub const x64_asm = @import("x64_asm.zig");

pub const Gpr = abi.Gpr;
pub const Fpr = abi.Fpr;
pub const Label = x64_asm.Label;
pub const CodeAllocation = code_memory.CodeAllocation;
pub const is_supported_host = x64_asm.is_supported_host;

pub const RoundMode = enum(u8) {
    floor = 0x09,
    ceil = 0x0A,
    trunc = 0x0B,
};

pub inline fn hasHardwareRoundF64() bool {
    return x64_asm.hasSse41();
}

pub const Cond = enum {
    eq,
    ne,
    u_lt, // unsigned <
    u_le, // unsigned <=
    u_gt, // unsigned >
    u_ge, // unsigned >=
    s_lt, // signed <
    s_le, // signed <=
    s_gt, // signed >
    s_ge, // signed >=
    overflow,
    sign,
    non_sign,
    unordered, // FP NaN (x64 PF=1)
    ordered, // FP non-NaN (x64 PF=0)
};

pub const CArg = union(enum) {
    gpr: Gpr,
    fpr_bits: Fpr,
    imm32: u32,
    imm64: u64,
    addr: struct { base: Gpr, disp: i32 },
};

inline fn toX64Cond(c: Cond) x64_asm.Cond {
    return switch (c) {
        .eq => .e,
        .ne => .ne,
        .u_lt => .b,
        .u_le => .be,
        .u_gt => .a,
        .u_ge => .ae,
        .s_lt => .l,
        .s_le => .le,
        .s_gt => .g,
        .s_ge => .ge,
        .overflow => .o,
        .sign => .s,
        .non_sign => .ns,
        .unordered => .p,
        .ordered => .np,
    };
}

pub const Masm = struct {
    owned: ?x64_asm.Assembler = null,
    raw: ?*x64_asm.Assembler = null,

    pub fn init(allocator: Allocator) Masm {
        return .{ .owned = x64_asm.Assembler.init(allocator), .raw = null };
    }

    pub fn wrap(raw_asm: *x64_asm.Assembler) Masm {
        return .{ .owned = null, .raw = raw_asm };
    }

    pub fn deinit(self: *Masm) void {
        if (self.owned) |*a| {
            a.deinit();
            self.owned = null;
        }
    }

    pub inline fn asmPtr(self: *Masm) *x64_asm.Assembler {
        if (self.raw) |p| return p;
        return &self.owned.?;
    }

    pub fn finalizeExecutable(self: *Masm) !CodeAllocation {
        return self.asmPtr().finalizeExecutable();
    }

    // -------------------------------------------------------------------------
    // Labels & control flow
    // -------------------------------------------------------------------------

    pub fn createLabel(self: *Masm) !Label {
        return self.asmPtr().createLabel();
    }

    pub fn bindLabel(self: *Masm, label: Label) void {
        self.asmPtr().bindLabel(label);
    }

    pub fn jmp(self: *Masm, target: Label) !void {
        try self.asmPtr().jmp(target);
    }

    pub fn branch(self: *Masm, cond: Cond, target: Label) !void {
        try self.asmPtr().jcc(toX64Cond(cond), target);
    }

    pub fn callLabel(self: *Masm, target: Label) !void {
        try self.asmPtr().callLabel(target);
    }

    pub fn callReg(self: *Masm, target: Gpr) !void {
        try self.asmPtr().callReg(abi.toX64Reg(target));
    }

    pub fn ret(self: *Masm) !void {
        try self.asmPtr().ret();
    }

    // -------------------------------------------------------------------------
    // Stack & moves
    // -------------------------------------------------------------------------

    pub fn push(self: *Masm, r: Gpr) !void {
        try self.asmPtr().pushReg(abi.toX64Reg(r));
    }

    pub fn pop(self: *Masm, r: Gpr) !void {
        try self.asmPtr().popReg(abi.toX64Reg(r));
    }

    pub fn mov64(self: *Masm, dst: Gpr, src: Gpr) !void {
        if (dst == src) return;
        try self.asmPtr().movRegReg(abi.toX64Reg(dst), abi.toX64Reg(src));
    }

    pub fn mov32(self: *Masm, dst: Gpr, src: Gpr) !void {
        try self.asmPtr().movReg32Reg32(abi.toX64Reg(dst), abi.toX64Reg(src));
    }

    pub fn movImm64(self: *Masm, dst: Gpr, imm: u64) !void {
        try self.asmPtr().movRegImm64(abi.toX64Reg(dst), imm);
    }

    pub fn movImm32(self: *Masm, dst: Gpr, imm: u32) !void {
        try self.asmPtr().movRegImm32(abi.toX64Reg(dst), imm);
    }

    pub fn zero64(self: *Masm, dst: Gpr) !void {
        const reg = abi.toX64Reg(dst);
        try self.asmPtr().xorRegReg(reg, reg);
    }

    pub fn zero32(self: *Masm, dst: Gpr) !void {
        const reg = abi.toX64Reg(dst);
        try self.asmPtr().xorReg32Reg32(reg, reg);
    }

    pub fn lea(self: *Masm, dst: Gpr, base: Gpr, disp: i32) !void {
        try self.asmPtr().lea(abi.toX64Reg(dst), abi.toX64Reg(base), disp);
    }

    // -------------------------------------------------------------------------
    // Memory loads & stores
    // -------------------------------------------------------------------------

    pub fn load64(self: *Masm, dst: Gpr, base: Gpr, disp: i32) !void {
        try self.asmPtr().movRegMem(abi.toX64Reg(dst), abi.toX64Reg(base), disp);
    }

    pub fn store64(self: *Masm, base: Gpr, disp: i32, src: Gpr) !void {
        try self.asmPtr().movMemReg(abi.toX64Reg(base), disp, abi.toX64Reg(src));
    }

    pub fn load32(self: *Masm, dst: Gpr, base: Gpr, disp: i32) !void {
        try self.asmPtr().movReg32Mem(abi.toX64Reg(dst), abi.toX64Reg(base), disp);
    }

    pub fn store32(self: *Masm, base: Gpr, disp: i32, src: Gpr) !void {
        try self.asmPtr().movMem32Reg(abi.toX64Reg(base), disp, abi.toX64Reg(src));
    }

    pub fn store16(self: *Masm, base: Gpr, disp: i32, src: Gpr) !void {
        try self.asmPtr().movMem16Reg(abi.toX64Reg(base), disp, abi.toX64Reg(src));
    }

    pub fn loadZeroExt8(self: *Masm, dst: Gpr, base: Gpr, disp: i32) !void {
        try self.asmPtr().movzxReg64Mem8(abi.toX64Reg(dst), abi.toX64Reg(base), disp);
    }

    pub fn loadZeroExt16(self: *Masm, dst: Gpr, base: Gpr, disp: i32) !void {
        try self.asmPtr().movzxReg64Mem16(abi.toX64Reg(dst), abi.toX64Reg(base), disp);
    }

    pub fn loadZeroExt8Reg(self: *Masm, dst: Gpr, src: Gpr) !void {
        try self.asmPtr().movzxReg64Reg8(abi.toX64Reg(dst), abi.toX64Reg(src));
    }

    pub fn loadIndexed64(self: *Masm, dst: Gpr, base: Gpr, index: Gpr, disp: i32) !void {
        try self.asmPtr().movRegMemIndexed8(abi.toX64Reg(dst), abi.toX64Reg(base), abi.toX64Reg(index), disp);
    }

    pub fn storeIndexed64(self: *Masm, base: Gpr, index: Gpr, disp: i32, src: Gpr) !void {
        try self.asmPtr().movMemIndexed8Reg(abi.toX64Reg(base), abi.toX64Reg(index), disp, abi.toX64Reg(src));
    }

    pub fn loadIndexed32(self: *Masm, dst: Gpr, base: Gpr, index: Gpr, disp: i32) !void {
        try self.asmPtr().movReg32MemIndexed4(abi.toX64Reg(dst), abi.toX64Reg(base), abi.toX64Reg(index), disp);
    }

    pub fn storeIndexed32(self: *Masm, base: Gpr, index: Gpr, disp: i32, src: Gpr) !void {
        try self.asmPtr().movMem32Indexed4Reg(abi.toX64Reg(base), abi.toX64Reg(index), disp, abi.toX64Reg(src));
    }

    pub fn loadIndexedZeroExt8(self: *Masm, dst: Gpr, base: Gpr, index: Gpr, disp: i32) !void {
        try self.asmPtr().movzxReg32Mem8Indexed1(abi.toX64Reg(dst), abi.toX64Reg(base), abi.toX64Reg(index), disp);
    }

    pub fn storeIndexed8(self: *Masm, base: Gpr, index: Gpr, disp: i32, src: Gpr) !void {
        try self.asmPtr().movMem8Indexed1Reg(abi.toX64Reg(base), abi.toX64Reg(index), disp, abi.toX64Reg(src));
    }

    // -------------------------------------------------------------------------
    // Integer ALU (64-bit & 32-bit)
    // -------------------------------------------------------------------------

    pub fn add64(self: *Masm, dst: Gpr, src: Gpr) !void {
        try self.asmPtr().addRegReg(abi.toX64Reg(dst), abi.toX64Reg(src));
    }

    pub fn addImm64(self: *Masm, dst: Gpr, imm: i32) !void {
        try self.asmPtr().addRegImm32(abi.toX64Reg(dst), imm);
    }

    pub fn sub64(self: *Masm, dst: Gpr, src: Gpr) !void {
        try self.asmPtr().subRegReg(abi.toX64Reg(dst), abi.toX64Reg(src));
    }

    pub fn subImm64(self: *Masm, dst: Gpr, imm: i32) !void {
        try self.asmPtr().subRegImm32(abi.toX64Reg(dst), imm);
    }

    pub fn inc64(self: *Masm, dst: Gpr) !void {
        try self.asmPtr().incReg64(abi.toX64Reg(dst));
    }

    pub fn dec64(self: *Masm, dst: Gpr) !void {
        try self.asmPtr().decReg64(abi.toX64Reg(dst));
    }

    pub fn incMem64(self: *Masm, base: Gpr, disp: i32) !void {
        try self.asmPtr().incMem64(abi.toX64Reg(base), disp);
    }

    pub fn and64(self: *Masm, dst: Gpr, src: Gpr) !void {
        try self.asmPtr().andRegReg(abi.toX64Reg(dst), abi.toX64Reg(src));
    }

    pub fn andImm8(self: *Masm, dst: Gpr, imm: i8) !void {
        try self.asmPtr().andRegImm8(abi.toX64Reg(dst), imm);
    }

    pub fn xor64(self: *Masm, dst: Gpr, src: Gpr) !void {
        try self.asmPtr().xorRegReg64(abi.toX64Reg(dst), abi.toX64Reg(src));
    }

    pub fn shrImm64(self: *Masm, dst: Gpr, shift: u8) !void {
        try self.asmPtr().shrRegImm8(abi.toX64Reg(dst), shift);
    }

    pub fn shlImm64(self: *Masm, dst: Gpr, shift: u8) !void {
        try self.asmPtr().shlRegImm8(abi.toX64Reg(dst), shift);
    }

    /// Unsigned 64-bit division: computes `quot = r0 / divisor`, `rem = r0 % divisor`
    /// leaving quotient in `r0` and remainder in `r2` (x64 `div` convention).
    pub fn udiv64(self: *Masm, divisor: Gpr) !void {
        try self.zero64(.r2);
        try self.asmPtr().divReg64(abi.toX64Reg(divisor));
    }

    /// Unsigned 32-bit division: computes `quot = r0 / divisor`, `rem = r0 % divisor`
    /// leaving quotient in `r0` and remainder in `r2`.
    pub fn udiv32(self: *Masm, divisor: Gpr) !void {
        try self.zero32(.r2);
        try self.asmPtr().divReg32(abi.toX64Reg(divisor));
    }

    pub fn imulImm64(self: *Masm, dst: Gpr, src: Gpr, imm: i32) !void {
        try self.asmPtr().imulRegRegImm32(abi.toX64Reg(dst), abi.toX64Reg(src), imm);
    }

    pub fn add32(self: *Masm, dst: Gpr, src: Gpr) !void {
        try self.asmPtr().addReg32Reg32(abi.toX64Reg(dst), abi.toX64Reg(src));
    }

    pub fn sub32(self: *Masm, dst: Gpr, src: Gpr) !void {
        try self.asmPtr().subReg32Reg32(abi.toX64Reg(dst), abi.toX64Reg(src));
    }

    pub fn imul32(self: *Masm, dst: Gpr, src: Gpr) !void {
        try self.asmPtr().imulReg32Reg32(abi.toX64Reg(dst), abi.toX64Reg(src));
    }

    pub fn imulImm32(self: *Masm, dst: Gpr, src: Gpr, imm: i32) !void {
        try self.asmPtr().imulReg32Reg32Imm32(abi.toX64Reg(dst), abi.toX64Reg(src), imm);
    }

    pub fn addImm32(self: *Masm, dst: Gpr, imm: i32) !void {
        try self.asmPtr().addReg32Imm32(abi.toX64Reg(dst), imm);
    }

    pub fn subImm32(self: *Masm, dst: Gpr, imm: i32) !void {
        try self.asmPtr().subReg32Imm32(abi.toX64Reg(dst), imm);
    }

    pub fn and32(self: *Masm, dst: Gpr, src: Gpr) !void {
        try self.asmPtr().andReg32Reg32(abi.toX64Reg(dst), abi.toX64Reg(src));
    }

    pub fn andImm32(self: *Masm, dst: Gpr, imm: i32) !void {
        try self.asmPtr().andReg32Imm32(abi.toX64Reg(dst), imm);
    }

    pub fn or32(self: *Masm, dst: Gpr, src: Gpr) !void {
        try self.asmPtr().orReg32Reg32(abi.toX64Reg(dst), abi.toX64Reg(src));
    }

    pub fn orImm32(self: *Masm, dst: Gpr, imm: i32) !void {
        try self.asmPtr().orReg32Imm32(abi.toX64Reg(dst), imm);
    }

    pub fn xor32(self: *Masm, dst: Gpr, src: Gpr) !void {
        try self.asmPtr().xorReg32Reg32(abi.toX64Reg(dst), abi.toX64Reg(src));
    }

    pub fn xorImm32(self: *Masm, dst: Gpr, imm: i32) !void {
        try self.asmPtr().xorReg32Imm32(abi.toX64Reg(dst), imm);
    }

    pub fn not32(self: *Masm, dst: Gpr) !void {
        try self.asmPtr().notReg32(abi.toX64Reg(dst));
    }

    pub fn shlImm32(self: *Masm, dst: Gpr, shift: u8) !void {
        try self.asmPtr().shlReg32Imm8(abi.toX64Reg(dst), shift);
    }

    pub fn shrImm32(self: *Masm, dst: Gpr, shift: u8) !void {
        try self.asmPtr().shrReg32Imm8(abi.toX64Reg(dst), shift);
    }

    pub fn sarImm32(self: *Masm, dst: Gpr, shift: u8) !void {
        try self.asmPtr().sarReg32Imm8(abi.toX64Reg(dst), shift);
    }

    /// Bit test: sets carry flag (`.u_lt` / `.u_ge`) to bit `bit` of `base`.
    pub fn bt64(self: *Masm, base: Gpr, bit: Gpr) !void {
        try self.asmPtr().btReg64Reg64(abi.toX64Reg(base), abi.toX64Reg(bit));
    }

    /// Bit test and reset: clears bit `bit` of `dst`.
    pub fn btr64(self: *Masm, dst: Gpr, bit: Gpr) !void {
        try self.asmPtr().btrReg64Reg64(abi.toX64Reg(dst), abi.toX64Reg(bit));
    }

    /// 32-bit shifts using shift count in `Gpr.r1` (x64 `cl`, low 5 bits).
    pub fn shl32ByR1(self: *Masm, dst: Gpr) !void {
        try self.asmPtr().shlReg32Cl(abi.toX64Reg(dst));
    }

    pub fn sar32ByR1(self: *Masm, dst: Gpr) !void {
        try self.asmPtr().sarReg32Cl(abi.toX64Reg(dst));
    }

    pub fn shr32ByR1(self: *Masm, dst: Gpr) !void {
        try self.asmPtr().shrReg32Cl(abi.toX64Reg(dst));
    }

    pub fn cmovUnordered64(self: *Masm, dst: Gpr, src: Gpr) !void {
        try self.asmPtr().cmovpRegReg(abi.toX64Reg(dst), abi.toX64Reg(src));
    }

    pub fn cmov32(self: *Masm, cond: Cond, dst: Gpr, src: Gpr) !void {
        try self.asmPtr().cmovccReg32Reg32(toX64Cond(cond), abi.toX64Reg(dst), abi.toX64Reg(src));
    }

    // -------------------------------------------------------------------------
    // Comparisons & tests
    // -------------------------------------------------------------------------

    pub fn cmp64(self: *Masm, lhs: Gpr, rhs: Gpr) !void {
        try self.asmPtr().cmpRegReg(abi.toX64Reg(lhs), abi.toX64Reg(rhs));
    }

    pub fn cmpImm64(self: *Masm, lhs: Gpr, imm: i32) !void {
        try self.asmPtr().cmpRegImm32(abi.toX64Reg(lhs), imm);
    }

    pub fn cmpMem64(self: *Masm, lhs: Gpr, base: Gpr, disp: i32) !void {
        try self.asmPtr().cmpRegMem(abi.toX64Reg(lhs), abi.toX64Reg(base), disp);
    }

    pub fn cmp32(self: *Masm, lhs: Gpr, rhs: Gpr) !void {
        try self.asmPtr().cmpReg32Reg32(abi.toX64Reg(lhs), abi.toX64Reg(rhs));
    }

    pub fn cmpImm32(self: *Masm, lhs: Gpr, imm: i32) !void {
        try self.asmPtr().cmpReg32Imm32(abi.toX64Reg(lhs), imm);
    }

    pub fn test64(self: *Masm, a_reg: Gpr, b_reg: Gpr) !void {
        try self.asmPtr().testRegReg(abi.toX64Reg(a_reg), abi.toX64Reg(b_reg));
    }

    pub fn test32(self: *Masm, a_reg: Gpr, b_reg: Gpr) !void {
        try self.asmPtr().testReg32Reg32(abi.toX64Reg(a_reg), abi.toX64Reg(b_reg));
    }

    pub fn testMem32Imm32(self: *Masm, base: Gpr, disp: i32, imm: u32) !void {
        try self.asmPtr().testMem32Imm32(abi.toX64Reg(base), disp, imm);
    }

    // -------------------------------------------------------------------------
    // Floating-point (IEEE-754 f64)
    // -------------------------------------------------------------------------

    pub fn bitcastGprToFpr(self: *Masm, dst: Fpr, src: Gpr) !void {
        try self.asmPtr().movqXmmReg(abi.toX64Xmm(dst), abi.toX64Reg(src));
    }

    pub fn bitcastFprToGpr(self: *Masm, dst: Gpr, src: Fpr) !void {
        try self.asmPtr().movqRegXmm(abi.toX64Reg(dst), abi.toX64Xmm(src));
    }

    pub fn movF64(self: *Masm, dst: Fpr, src: Fpr) !void {
        if (dst == src) return;
        try self.asmPtr().movsdXmmXmm(abi.toX64Xmm(dst), abi.toX64Xmm(src));
    }

    pub fn loadF64(self: *Masm, dst: Fpr, base: Gpr, disp: i32) !void {
        try self.asmPtr().movsdXmmMem(abi.toX64Xmm(dst), abi.toX64Reg(base), disp);
    }

    pub fn storeF64(self: *Masm, base: Gpr, disp: i32, src: Fpr) !void {
        try self.asmPtr().movsdMemXmm(abi.toX64Reg(base), disp, abi.toX64Xmm(src));
    }

    pub fn loadIndexedF64(self: *Masm, dst: Fpr, base: Gpr, index: Gpr, disp: i32) !void {
        try self.asmPtr().movsdXmmMemIndexed8(abi.toX64Xmm(dst), abi.toX64Reg(base), abi.toX64Reg(index), disp);
    }

    pub fn storeIndexedF64(self: *Masm, base: Gpr, index: Gpr, disp: i32, src: Fpr) !void {
        try self.asmPtr().movsdMemIndexed8Xmm(abi.toX64Reg(base), abi.toX64Reg(index), disp, abi.toX64Xmm(src));
    }

    pub fn zeroF64(self: *Masm, dst: Fpr) !void {
        const x = abi.toX64Xmm(dst);
        try self.asmPtr().xorpd(x, x);
    }

    pub fn xorF64(self: *Masm, dst: Fpr, src: Fpr) !void {
        try self.asmPtr().xorpd(abi.toX64Xmm(dst), abi.toX64Xmm(src));
    }

    pub fn andF64(self: *Masm, dst: Fpr, src: Fpr) !void {
        try self.asmPtr().andpd(abi.toX64Xmm(dst), abi.toX64Xmm(src));
    }

    pub fn orF64(self: *Masm, dst: Fpr, src: Fpr) !void {
        try self.asmPtr().orpd(abi.toX64Xmm(dst), abi.toX64Xmm(src));
    }

    pub fn minF64(self: *Masm, dst: Fpr, src: Fpr) !void {
        try self.asmPtr().minsd(abi.toX64Xmm(dst), abi.toX64Xmm(src));
    }

    pub fn maxF64(self: *Masm, dst: Fpr, src: Fpr) !void {
        try self.asmPtr().maxsd(abi.toX64Xmm(dst), abi.toX64Xmm(src));
    }

    pub fn roundF64(self: *Masm, dst: Fpr, src: Fpr, mode: RoundMode) !void {
        try self.asmPtr().roundsd(abi.toX64Xmm(dst), abi.toX64Xmm(src), @intFromEnum(mode));
    }

    pub fn addF64(self: *Masm, dst: Fpr, src: Fpr) !void {
        try self.asmPtr().addsd(abi.toX64Xmm(dst), abi.toX64Xmm(src));
    }

    pub fn subF64(self: *Masm, dst: Fpr, src: Fpr) !void {
        try self.asmPtr().subsd(abi.toX64Xmm(dst), abi.toX64Xmm(src));
    }

    pub fn mulF64(self: *Masm, dst: Fpr, src: Fpr) !void {
        try self.asmPtr().mulsd(abi.toX64Xmm(dst), abi.toX64Xmm(src));
    }

    pub fn divF64(self: *Masm, dst: Fpr, src: Fpr) !void {
        try self.asmPtr().divsd(abi.toX64Xmm(dst), abi.toX64Xmm(src));
    }

    pub fn sqrtF64(self: *Masm, dst: Fpr, src: Fpr) !void {
        try self.asmPtr().sqrtsd(abi.toX64Xmm(dst), abi.toX64Xmm(src));
    }

    pub fn cmpF64(self: *Masm, lhs: Fpr, rhs: Fpr) !void {
        try self.asmPtr().ucomisd(abi.toX64Xmm(lhs), abi.toX64Xmm(rhs));
    }

    pub fn truncF64ToI32(self: *Masm, dst: Gpr, src: Fpr) !void {
        try self.asmPtr().cvttsd2siReg32Xmm(abi.toX64Reg(dst), abi.toX64Xmm(src));
    }

    pub fn truncF64ToI64(self: *Masm, dst: Gpr, src: Fpr) !void {
        try self.asmPtr().cvttsd2siqReg64Xmm(abi.toX64Reg(dst), abi.toX64Xmm(src));
    }

    pub fn int32ToF64(self: *Masm, dst: Fpr, src: Gpr) !void {
        try self.asmPtr().cvtsi2sdXmmReg32(abi.toX64Xmm(dst), abi.toX64Reg(src));
    }

    pub fn int64ToF64(self: *Masm, dst: Fpr, src: Gpr) !void {
        try self.asmPtr().cvtsi2sdqXmmReg64(abi.toX64Xmm(dst), abi.toX64Reg(src));
    }

    /// Moves `src` FP bits into `dst` GPR, replacing any NaN payload with
    /// `JSValue.CANONICAL_NAN` using `tmp` as scratch.
    pub fn canonicalizeF64ToGpr(self: *Masm, dst: Gpr, src: Fpr, tmp: Gpr) !void {
        try self.bitcastFprToGpr(dst, src);
        try self.cmpF64(src, src);
        try self.movImm64(tmp, JSValue.CANONICAL_NAN);
        try self.cmovUnordered64(dst, tmp);
    }

    // -------------------------------------------------------------------------
    // High-level NaN-boxing & register-slot helpers
    // -------------------------------------------------------------------------

    pub fn loadJsSlot(self: *Masm, dst: Gpr, slot: u8) !void {
        try self.load64(dst, abi.REG_REGS, @intCast(@as(usize, slot) * 8));
    }

    pub fn storeJsSlot(self: *Masm, slot: u8, src: Gpr) !void {
        try self.store64(abi.REG_REGS, @intCast(@as(usize, slot) * 8), src);
    }

    pub fn branchIfNotNumber(self: *Masm, val_reg: Gpr, bail_lbl: Label) !void {
        try self.cmp64(val_reg, abi.REG_BASE_TAG);
        try self.branch(.u_ge, bail_lbl);
    }

    pub fn branchIfNonHeap(self: *Masm, val_reg: Gpr, non_heap_lbl: Label) !void {
        try self.cmp64(val_reg, abi.REG_HEAP_BASE);
        try self.branch(.u_lt, non_heap_lbl);
    }

    pub fn extractHeapPtr(self: *Masm, val_reg: Gpr, tmp_reg: Gpr) !void {
        try self.movImm64(tmp_reg, JSValue.PTR_MASK);
        try self.and64(val_reg, tmp_reg);
    }

    // -------------------------------------------------------------------------
    // ABI-aware entry prologues, epilogues & C helper calls
    // -------------------------------------------------------------------------

    /// Saves extra Win64 callee-saved registers (`rsi`, `rdi`, and optionally
    /// 128-bit `xmm6..xmm15`) while preserving 16-byte stack alignment.
    /// No-op returning `0` on System V x86-64.
    pub fn saveWin64CalleeSaved(self: *Masm, save_fp: bool) !i32 {
        if (comptime abi.host_abi != .win64_x64) return 0;
        const a = self.asmPtr();
        try a.pushReg(.rsi);
        try a.pushReg(.rdi);
        var saved_bytes: i32 = 16;
        if (save_fp) {
            try self.subImm64(.sp, 160);
            inline for (6..16) |xi| {
                const xmm: x64_asm.Xmm = @enumFromInt(xi);
                try a.movupsMemXmm(.rsp, @intCast((xi - 6) * 16), xmm);
            }
            saved_bytes += 160;
        }
        return saved_bytes;
    }

    /// Restores extra Win64 callee-saved registers saved by `saveWin64CalleeSaved`.
    /// No-op on System V x86-64.
    pub fn restoreWin64CalleeSaved(self: *Masm, save_fp: bool) !void {
        if (comptime abi.host_abi != .win64_x64) return;
        const a = self.asmPtr();
        if (save_fp) {
            inline for (6..16) |xi| {
                const xmm: x64_asm.Xmm = @enumFromInt(xi);
                try a.movupsXmmMem(xmm, .rsp, @intCast((xi - 6) * 16));
            }
            try self.addImm64(.sp, 160);
        }
        try a.popReg(.rdi);
        try a.popReg(.rsi);
    }

    /// Loads incoming C-ABI integer/pointer argument `arg_idx` (0..5) into `dst`.
    /// `sp_offset_from_entry` is the number of bytes subtracted from `sp` since
    /// function entry (excluding the 8-byte return address pushed by `call`).
    pub fn loadEntryArg(self: *Masm, dst: Gpr, arg_idx: usize, sp_offset_from_entry: i32) !void {
        if (abi.entryArgGpr(abi.host_abi, arg_idx)) |src_gpr| {
            try self.mov64(dst, src_gpr);
            return;
        }
        const info = abi.abiInfo(abi.host_abi);
        std.debug.assert(arg_idx >= info.max_int_arg_regs);
        const stack_idx: i32 = @intCast(arg_idx - info.max_int_arg_regs);
        // [sp + sp_offset_from_entry + 8 (ret addr) + shadow_space + stack_idx * 8]
        const disp: i32 = sp_offset_from_entry + 8 + @as(i32, info.shadow_space) + stack_idx * 8;
        try self.load64(dst, .sp, disp);
    }

    const CallTarget = union(enum) {
        addr: u64,
        reg: Gpr,
    };

    /// Calls a C-ABI helper function at `target_addr` with up to 6 integer/pointer
    /// arguments. Automatically marshals arguments according to `abi.host_abi`
    /// (System V AMD64 vs Win64 shadow space & stack args).
    ///
    /// When `align_stack` is true (WholeFn tier), dynamically aligns `%rsp` to 16
    /// bytes using `abi.REG_SAVED_SP` (`rbx`). When false (OSR tier), assumes
    /// `%rsp` is already 16-byte aligned.
    pub fn callC(
        self: *Masm,
        target_addr: u64,
        args: []const CArg,
        align_stack: bool,
    ) !void {
        try self.callCImpl(.{ .addr = target_addr }, args, align_stack);
    }

    /// Indirect C-ABI call to the function pointer held in `target_reg`.
    pub fn callCIndirect(
        self: *Masm,
        target_reg: Gpr,
        args: []const CArg,
        align_stack: bool,
    ) !void {
        try self.callCImpl(.{ .reg = target_reg }, args, align_stack);
    }

    fn callCImpl(
        self: *Masm,
        target: CallTarget,
        args: []const CArg,
        align_stack: bool,
    ) !void {
        const a = self.asmPtr();
        const cur_abi = abi.host_abi;
        const info = abi.abiInfo(cur_abi);
        std.debug.assert(args.len <= 6);

        // Save/align stack before pushing any overflow args or shadow space.
        if (align_stack) {
            try self.mov64(abi.REG_SAVED_SP, .sp);
            try self.andImm8(.sp, -16);
        }

        // Reserve Win64 shadow space + stack slots for args >= max_int_arg_regs (16-byte aligned).
        const stack_arg_count: usize = if (args.len > info.max_int_arg_regs) args.len - info.max_int_arg_regs else 0;
        const raw_frame_bytes: usize = @as(usize, info.shadow_space) + stack_arg_count * 8;
        const call_frame_bytes: i32 = @intCast(std.mem.alignForward(usize, raw_frame_bytes, 16));
        if (call_frame_bytes > 0) {
            try self.subImm64(.sp, call_frame_bytes);
        }

        const phys_target_opt: ?x64_asm.Reg = switch (target) {
            .addr => null,
            .reg => |g| abi.toX64Reg(g),
        };

        // Pick a scratch register guaranteed not to be used as `base` by any `.addr` arg or as `target`.
        const scratch_candidates = [_]x64_asm.Reg{ .rax, .r11, .r10, .r9, .r8, .rdx, .rcx };
        var tmp_reg: x64_asm.Reg = .rax;
        for (scratch_candidates) |cand| {
            var used = (phys_target_opt != null and phys_target_opt.? == cand);
            if (!used) {
                for (args) |arg| {
                    switch (arg) {
                        .gpr => |g| if (abi.toX64Reg(g) == cand) {
                            used = true;
                            break;
                        },
                        .addr => |m| if (abi.toX64Reg(m.base) == cand) {
                            used = true;
                            break;
                        },
                        else => {},
                    }
                }
            }
            if (!used) {
                tmp_reg = cand;
                break;
            }
        }

        // Write stack-passed arguments first (only relevant for Win64 with >4 args).
        if (stack_arg_count > 0) {
            for (0..stack_arg_count) |si| {
                const arg = args[info.max_int_arg_regs + si];
                const slot_off: i32 = @intCast(@as(usize, info.shadow_space) + si * 8);
                switch (arg) {
                    .gpr => |g| try a.movMemReg(.rsp, slot_off, abi.toX64Reg(g)),
                    .fpr_bits => |f| {
                        try a.movqRegXmm(tmp_reg, abi.toX64Xmm(f));
                        try a.movMemReg(.rsp, slot_off, tmp_reg);
                    },
                    .imm32 => |v| {
                        try a.movRegImm32(tmp_reg, v);
                        try a.movMemReg(.rsp, slot_off, tmp_reg);
                    },
                    .imm64 => |v| {
                        try a.movRegImm64(tmp_reg, v);
                        try a.movMemReg(.rsp, slot_off, tmp_reg);
                    },
                    .addr => |m| {
                        const eff_disp = if (m.base == .sp) m.disp + call_frame_bytes else m.disp;
                        try a.lea(tmp_reg, abi.toX64Reg(m.base), eff_disp);
                        try a.movMemReg(.rsp, slot_off, tmp_reg);
                    },
                }
            }
        }

        // Marshal register arguments. To stay safe even if a later arg (or indirect target)
        // reads a physical register written by an earlier arg, stage via stack if a conflict exists.
        const reg_arg_count = @min(args.len, info.max_int_arg_regs);
        var has_reg_conflict = false;
        var target_conflicts = false;
        for (0..reg_arg_count) |i| {
            const dst_i = abi.x64ArgReg(cur_abi, i).?;
            if (phys_target_opt != null and phys_target_opt.? == dst_i) {
                has_reg_conflict = true;
                target_conflicts = true;
            }
            for (i + 1 .. reg_arg_count) |j| {
                switch (args[j]) {
                    .gpr => |g| if (abi.toX64Reg(g) == dst_i) {
                        has_reg_conflict = true;
                    },
                    .addr => |m| if (abi.toX64Reg(m.base) == dst_i) {
                        has_reg_conflict = true;
                    },
                    else => {},
                }
            }
        }

        var call_reg: x64_asm.Reg = .rax;
        if (has_reg_conflict) {
            const spill_slots = reg_arg_count + @as(usize, if (target_conflicts) 1 else 0);
            const spill_bytes: i32 = @intCast(std.mem.alignForward(usize, spill_slots * 8, 16));
            try self.subImm64(.sp, spill_bytes);
            for (0..reg_arg_count) |i| {
                const off: i32 = @intCast(i * 8);
                switch (args[i]) {
                    .gpr => |g| try a.movMemReg(.rsp, off, abi.toX64Reg(g)),
                    .fpr_bits => |f| {
                        try a.movqRegXmm(tmp_reg, abi.toX64Xmm(f));
                        try a.movMemReg(.rsp, off, tmp_reg);
                    },
                    .imm32 => |v| {
                        try a.movRegImm32(tmp_reg, v);
                        try a.movMemReg(.rsp, off, tmp_reg);
                    },
                    .imm64 => |v| {
                        try a.movRegImm64(tmp_reg, v);
                        try a.movMemReg(.rsp, off, tmp_reg);
                    },
                    .addr => |m| {
                        const eff_disp = if (m.base == .sp) m.disp + call_frame_bytes + spill_bytes else m.disp;
                        try a.lea(tmp_reg, abi.toX64Reg(m.base), eff_disp);
                        try a.movMemReg(.rsp, off, tmp_reg);
                    },
                }
            }
            if (target_conflicts) {
                try a.movMemReg(.rsp, @intCast(reg_arg_count * 8), phys_target_opt.?);
            }
            for (0..reg_arg_count) |i| {
                const dst = abi.x64ArgReg(cur_abi, i).?;
                try a.movRegMem(dst, .rsp, @intCast(i * 8));
            }
            if (target_conflicts) {
                try a.movRegMem(.rax, .rsp, @intCast(reg_arg_count * 8));
                call_reg = .rax;
            } else if (phys_target_opt) |pt| {
                call_reg = pt;
            }
            try self.addImm64(.sp, spill_bytes);
        } else {
            for (0..reg_arg_count) |i| {
                const dst = abi.x64ArgReg(cur_abi, i).?;
                switch (args[i]) {
                    .gpr => |g| {
                        const src = abi.toX64Reg(g);
                        if (dst != src) try a.movRegReg(dst, src);
                    },
                    .fpr_bits => |f| try a.movqRegXmm(dst, abi.toX64Xmm(f)),
                    .imm32 => |v| try a.movRegImm32(dst, v),
                    .imm64 => |v| try a.movRegImm64(dst, v),
                    .addr => |m| {
                        const eff_disp = if (m.base == .sp) m.disp + call_frame_bytes else m.disp;
                        try a.lea(dst, abi.toX64Reg(m.base), eff_disp);
                    },
                }
            }
            if (phys_target_opt) |pt| {
                call_reg = pt;
            }
        }

        switch (target) {
            .addr => |addr| {
                try a.movRegImm64(.rax, addr);
                try a.callReg(.rax);
            },
            .reg => try a.callReg(call_reg),
        }

        if (call_frame_bytes > 0) {
            try self.addImm64(.sp, call_frame_bytes);
        }
        if (align_stack) {
            try self.mov64(.sp, abi.REG_SAVED_SP);
        }
    }
};

fn testHelperSum5(a: u64, b: u64, c: u64, d: u64, e: u64) callconv(.c) u64 {
    return a * 1 + b * 10 + c * 100 + d * 1000 + e * 10000;
}

test "masm emits executable FP math and 5-arg ABI callC with conflict resolution" {
    if (!comptime x64_asm.is_supported_host) return;
    var m = Masm.init(std.testing.allocator);
    defer m.deinit();

    // fn() callconv(.c) u64 -> calls testHelperSum5(2, 3, 4, 5, 6) via callC
    try m.push(abi.REG_SAVED_SP);
    try m.movImm64(.r4, 2); // rdi on SysV
    try m.movImm64(.r3, 3); // rsi on SysV (intentional reverse order test below)
    try m.callC(@intFromPtr(&testHelperSum5), &.{
        .{ .gpr = .r3 }, // arg0 = 3 (conflicts with r3->rsi when arg1 uses r4!)
        .{ .gpr = .r4 }, // arg1 = 2
        .{ .imm32 = 4 },
        .{ .imm64 = 5 },
        .{ .imm32 = 6 },
    }, true);
    try m.pop(abi.REG_SAVED_SP);
    try m.ret();

    const alloc = try m.finalizeExecutable();
    defer code_memory.freeExecutable(alloc);

    const Fn = *const fn () callconv(.c) u64;
    const f: Fn = @ptrCast(alloc.ptr);
    // 3*1 + 2*10 + 4*100 + 5*1000 + 6*10000 = 65423
    try std.testing.expectEqual(@as(u64, 65423), f());
}

test "masm callCIndirect with target/arg conflict and loadEntryArg for 5 args" {
    if (!comptime x64_asm.is_supported_host) return;
    var m = Masm.init(std.testing.allocator);
    defer m.deinit();

    // fn(a, b, c, d, e) callconv(.c) u64:
    // loads e via loadEntryArg(4), places &testHelperSum5 in ARG0 (forcing conflict),
    // and invokes callCIndirect(ARG0, {a, b, c, d, e}).
    try m.push(.s0);
    try m.push(.s1);
    try m.push(.s2);
    try m.push(.s3);
    try m.push(.s4);
    const w64 = try m.saveWin64CalleeSaved(true);
    const sp_off: i32 = 40 + w64;

    try m.loadEntryArg(.s1, 0, sp_off);
    try m.loadEntryArg(.s2, 1, sp_off);
    try m.loadEntryArg(.s3, 2, sp_off);
    try m.loadEntryArg(.s4, 3, sp_off);
    try m.loadEntryArg(.r7, 4, sp_off);
    try m.movImm64(abi.ARG0, @intFromPtr(&testHelperSum5));
    try m.callCIndirect(abi.ARG0, &.{
        .{ .gpr = .s1 },
        .{ .gpr = .s2 },
        .{ .gpr = .s3 },
        .{ .gpr = .s4 },
        .{ .gpr = .r7 },
    }, false);

    try m.restoreWin64CalleeSaved(true);
    try m.pop(.s4);
    try m.pop(.s3);
    try m.pop(.s2);
    try m.pop(.s1);
    try m.pop(.s0);
    try m.ret();

    const alloc = try m.finalizeExecutable();
    defer code_memory.freeExecutable(alloc);

    const Fn5 = *const fn (u64, u64, u64, u64, u64) callconv(.c) u64;
    const f: Fn5 = @ptrCast(alloc.ptr);
    // 1*1 + 2*10 + 3*100 + 4*1000 + 5*10000 = 54321
    try std.testing.expectEqual(@as(u64, 54321), f(1, 2, 3, 4, 5));
}
