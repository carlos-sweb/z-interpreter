//! Portable MacroAssembler (`Masm`) for all JIT tiers.
//!
//! Translates architecture-independent register, memory, FP, NaN-boxing,
//! branch, and C-ABI call primitives into the active target backend:
//! - `.x86_64` (`x64_asm.zig`: System V AMD64 & Win64 ABI)
//! - `.aarch64` (`a64_asm.zig`: AAPCS64 & Apple ARM64 ABI)
//!
//! Parametrized as `MasmFor(backend)` so unit tests on any host can compile
//! and verify lowering for both backends.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const zvalue = @import("zvalue");
const JSValue = zvalue.JSValue;
pub const abi = @import("abi.zig");
pub const code_memory = @import("code_memory.zig");
pub const x64_asm = @import("x64_asm.zig");
pub const a64_asm = @import("a64_asm.zig");

pub const Backend = enum {
    x86_64,
    aarch64,
};

pub const host_backend: Backend = if (builtin.cpu.arch == .aarch64) .aarch64 else .x86_64;

pub const Gpr = abi.Gpr;
pub const Fpr = abi.Fpr;
pub const CodeAllocation = code_memory.CodeAllocation;

pub const is_supported_host = switch (host_backend) {
    .x86_64 => x64_asm.is_supported_host,
    .aarch64 => a64_asm.is_supported_host,
};

pub const RoundMode = enum(u8) {
    floor = 0x09,
    ceil = 0x0A,
    trunc = 0x0B,
};

pub inline fn hasHardwareRoundF64() bool {
    return switch (host_backend) {
        .x86_64 => x64_asm.hasSse41(),
        .aarch64 => true, // FRINTM / FRINTP / FRINTZ are mandatory in ARMv8-A
    };
}

pub const Cond = enum {
    eq,
    ne,
    u_lt, // unsigned < (or FP < / unordered after cmpF64)
    u_le, // unsigned <= (or FP <= / unordered after cmpF64)
    u_gt, // unsigned > (or FP > ordered after cmpF64)
    u_ge, // unsigned >= (or FP >= ordered after cmpF64)
    s_lt, // signed <
    s_le, // signed <=
    s_gt, // signed >
    s_ge, // signed >=
    overflow,
    sign,
    non_sign,
    unordered, // FP NaN (x64 PF=1, a64 V=1)
    ordered, // FP non-NaN (x64 PF=0, a64 V=0)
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

inline fn toA64IntCond(c: Cond) a64_asm.Cond {
    return switch (c) {
        .eq => .eq,
        .ne => .ne,
        .u_lt => .cc,
        .u_le => .ls,
        .u_gt => .hi,
        .u_ge => .cs,
        .s_lt => .lt,
        .s_le => .le,
        .s_gt => .gt,
        .s_ge => .ge,
        .overflow => .vs,
        .sign => .mi,
        .non_sign => .pl,
        .unordered => .vs,
        .ordered => .vc,
    };
}

inline fn toA64FpCond(c: Cond) a64_asm.Cond {
    // ARMv8-A FCMP NZCV:
    //   equal:     N=0, Z=1, C=1, V=0
    //   less:      N=1, Z=0, C=0, V=0
    //   greater:   N=0, Z=0, C=1, V=0
    //   unordered: N=0, Z=0, C=1, V=1
    // Matches x86 UCOMISD + JA/JAE/JB/JBE/JP/JNP semantics exactly.
    return switch (c) {
        .eq => .eq,
        .ne => .ne,
        .u_gt => .gt, // Z==0 && N==V (strictly greater, ordered)
        .u_ge => .ge, // N==V (greater or equal, ordered)
        .u_lt => .lt, // N!=V (less or unordered)
        .u_le => .le, // Z==1 || N!=V (less or equal or unordered)
        .unordered => .vs,
        .ordered => .vc,
        else => toA64IntCond(c),
    };
}

pub fn MasmFor(comptime backend: Backend) type {
    const Asm = switch (backend) {
        .x86_64 => x64_asm.Assembler,
        .aarch64 => a64_asm.Assembler,
    };
    const Lbl = switch (backend) {
        .x86_64 => x64_asm.Label,
        .aarch64 => a64_asm.Label,
    };

    return struct {
        const Self = @This();
        pub const Label = Lbl;
        pub const target_backend = backend;

        owned: ?Asm = null,
        raw: ?*Asm = null,
        /// Tracks whether the most recent flag-setting instruction was `cmpF64`
        /// so AArch64 `branch` picks FP vs integer condition codes accurately.
        last_cmp_was_fp: bool = false,

        pub fn init(allocator: Allocator) Self {
            return .{ .owned = Asm.init(allocator), .raw = null };
        }

        pub fn wrap(raw_asm: *Asm) Self {
            return .{ .owned = null, .raw = raw_asm };
        }

        pub fn deinit(self: *Self) void {
            if (self.owned) |*a| {
                a.deinit();
                self.owned = null;
            }
        }

        pub inline fn asmPtr(self: *Self) *Asm {
            if (self.raw) |p| return p;
            return &self.owned.?;
        }

        pub fn finalizeExecutable(self: *Self) !CodeAllocation {
            return self.asmPtr().finalizeExecutable();
        }

        // ---------------------------------------------------------------------
        // Labels & control flow
        // ---------------------------------------------------------------------

        pub fn createLabel(self: *Self) !Lbl {
            return self.asmPtr().createLabel();
        }

        pub fn bindLabel(self: *Self, label: Lbl) void {
            self.asmPtr().bindLabel(label);
        }

        pub fn jmp(self: *Self, target: Lbl) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().jmp(target),
                .aarch64 => try self.asmPtr().b(target),
            }
        }

        pub fn branch(self: *Self, cond: Cond, target: Lbl) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().jcc(toX64Cond(cond), target),
                .aarch64 => {
                    const c = if (self.last_cmp_was_fp) toA64FpCond(cond) else toA64IntCond(cond);
                    try self.asmPtr().bCond(c, target);
                },
            }
        }

        pub fn callLabel(self: *Self, target: Lbl) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().callLabel(target),
                .aarch64 => try self.asmPtr().bl(target),
            }
        }

        pub fn callReg(self: *Self, target: Gpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().callReg(abi.toX64Reg(target)),
                .aarch64 => try self.asmPtr().blr(abi.toA64Reg(target)),
            }
        }

        pub fn ret(self: *Self) !void {
            try self.asmPtr().ret();
        }

        /// Saves link register on entry to an internal `callLabel` subroutine
        /// (no-op on x86-64 where hardware `call` pushes return address).
        pub fn enterSubroutine(self: *Self) !void {
            switch (backend) {
                .x86_64 => {},
                .aarch64 => try self.asmPtr().stp64Pre(.fp, .lr, .sp, -16),
            }
        }

        /// Restores link register (if saved by `enterSubroutine`) and returns.
        pub fn returnSubroutine(self: *Self) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().ret(),
                .aarch64 => {
                    try self.asmPtr().ldp64Post(.fp, .lr, .sp, 16);
                    try self.asmPtr().ret();
                },
            }
        }

        // ---------------------------------------------------------------------
        // Stack & moves
        // ---------------------------------------------------------------------

        pub fn push(self: *Self, r: Gpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().pushReg(abi.toX64Reg(r)),
                .aarch64 => try self.asmPtr().str64Pre(abi.toA64Reg(r), .sp, -16),
            }
        }

        pub fn pop(self: *Self, r: Gpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().popReg(abi.toX64Reg(r)),
                .aarch64 => try self.asmPtr().ldr64Post(abi.toA64Reg(r), .sp, 16),
            }
        }

        /// Pushes a single register while preserving 16-byte stack alignment
        /// across a subsequent C call.
        pub fn pushAligned(self: *Self, r: Gpr) !void {
            switch (backend) {
                .x86_64 => {
                    try self.push(r);
                    try self.subImm64(.sp, 8);
                },
                .aarch64 => try self.push(r), // already 16 bytes
            }
        }

        pub fn popAligned(self: *Self, r: Gpr) !void {
            switch (backend) {
                .x86_64 => {
                    try self.addImm64(.sp, 8);
                    try self.pop(r);
                },
                .aarch64 => try self.pop(r),
            }
        }

        pub fn mov64(self: *Self, dst: Gpr, src: Gpr) !void {
            if (dst == src) return;
            switch (backend) {
                .x86_64 => try self.asmPtr().movRegReg(abi.toX64Reg(dst), abi.toX64Reg(src)),
                .aarch64 => try self.asmPtr().movReg64(abi.toA64Reg(dst), abi.toA64Reg(src)),
            }
        }

        pub fn mov32(self: *Self, dst: Gpr, src: Gpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().movReg32Reg32(abi.toX64Reg(dst), abi.toX64Reg(src)),
                .aarch64 => try self.asmPtr().movReg32(abi.toA64Reg(dst), abi.toA64Reg(src)),
            }
        }

        pub fn movImm64(self: *Self, dst: Gpr, imm: u64) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().movRegImm64(abi.toX64Reg(dst), imm),
                .aarch64 => try self.asmPtr().movImm64(abi.toA64Reg(dst), imm),
            }
        }

        pub fn movImm32(self: *Self, dst: Gpr, imm: u32) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().movRegImm32(abi.toX64Reg(dst), imm),
                .aarch64 => try self.asmPtr().movImm32(abi.toA64Reg(dst), imm),
            }
        }

        pub fn zero64(self: *Self, dst: Gpr) !void {
            switch (backend) {
                .x86_64 => {
                    const reg = abi.toX64Reg(dst);
                    try self.asmPtr().xorRegReg(reg, reg);
                },
                .aarch64 => try self.asmPtr().movz(true, abi.toA64Reg(dst), 0, 0),
            }
        }

        pub fn zero32(self: *Self, dst: Gpr) !void {
            switch (backend) {
                .x86_64 => {
                    const reg = abi.toX64Reg(dst);
                    try self.asmPtr().xorReg32Reg32(reg, reg);
                },
                .aarch64 => try self.asmPtr().movz(false, abi.toA64Reg(dst), 0, 0),
            }
        }

        pub fn lea(self: *Self, dst: Gpr, base: Gpr, disp: i32) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().lea(abi.toX64Reg(dst), abi.toX64Reg(base), disp),
                .aarch64 => try self.asmPtr().addImmAny64(abi.toA64Reg(dst), abi.toA64Reg(base), disp),
            }
        }

        // ---------------------------------------------------------------------
        // Memory loads & stores
        // ---------------------------------------------------------------------

        pub fn load64(self: *Self, dst: Gpr, base: Gpr, disp: i32) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().movRegMem(abi.toX64Reg(dst), abi.toX64Reg(base), disp),
                .aarch64 => try self.asmPtr().load64(abi.toA64Reg(dst), abi.toA64Reg(base), disp),
            }
        }

        pub fn store64(self: *Self, base: Gpr, disp: i32, src: Gpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().movMemReg(abi.toX64Reg(base), disp, abi.toX64Reg(src)),
                .aarch64 => try self.asmPtr().store64(abi.toA64Reg(base), disp, abi.toA64Reg(src)),
            }
        }

        pub fn load32(self: *Self, dst: Gpr, base: Gpr, disp: i32) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().movReg32Mem(abi.toX64Reg(dst), abi.toX64Reg(base), disp),
                .aarch64 => try self.asmPtr().load32(abi.toA64Reg(dst), abi.toA64Reg(base), disp),
            }
        }

        pub fn store32(self: *Self, base: Gpr, disp: i32, src: Gpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().movMem32Reg(abi.toX64Reg(base), disp, abi.toX64Reg(src)),
                .aarch64 => try self.asmPtr().store32(abi.toA64Reg(base), disp, abi.toA64Reg(src)),
            }
        }

        pub fn store16(self: *Self, base: Gpr, disp: i32, src: Gpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().movMem16Reg(abi.toX64Reg(base), disp, abi.toX64Reg(src)),
                .aarch64 => try self.asmPtr().store16(abi.toA64Reg(base), disp, abi.toA64Reg(src)),
            }
        }

        pub fn loadZeroExt8(self: *Self, dst: Gpr, base: Gpr, disp: i32) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().movzxReg64Mem8(abi.toX64Reg(dst), abi.toX64Reg(base), disp),
                .aarch64 => try self.asmPtr().load8z(abi.toA64Reg(dst), abi.toA64Reg(base), disp),
            }
        }

        pub fn loadZeroExt16(self: *Self, dst: Gpr, base: Gpr, disp: i32) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().movzxReg64Mem16(abi.toX64Reg(dst), abi.toX64Reg(base), disp),
                .aarch64 => try self.asmPtr().load16z(abi.toA64Reg(dst), abi.toA64Reg(base), disp),
            }
        }

        pub fn loadZeroExt8Reg(self: *Self, dst: Gpr, src: Gpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().movzxReg64Reg8(abi.toX64Reg(dst), abi.toX64Reg(src)),
                .aarch64 => try self.asmPtr().uxtb(abi.toA64Reg(dst), abi.toA64Reg(src)),
            }
        }

        pub fn loadIndexed64(self: *Self, dst: Gpr, base: Gpr, index: Gpr, disp: i32) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().movRegMemIndexed8(abi.toX64Reg(dst), abi.toX64Reg(base), abi.toX64Reg(index), disp),
                .aarch64 => {
                    const a = self.asmPtr();
                    if (disp == 0) {
                        try a.ldr64Reg(abi.toA64Reg(dst), abi.toA64Reg(base), abi.toA64Reg(index), true);
                    } else {
                        try a.addImmAny64(.ip0, abi.toA64Reg(base), disp);
                        try a.ldr64Reg(abi.toA64Reg(dst), .ip0, abi.toA64Reg(index), true);
                    }
                },
            }
        }

        pub fn storeIndexed64(self: *Self, base: Gpr, index: Gpr, disp: i32, src: Gpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().movMemIndexed8Reg(abi.toX64Reg(base), abi.toX64Reg(index), disp, abi.toX64Reg(src)),
                .aarch64 => {
                    const a = self.asmPtr();
                    if (disp == 0) {
                        try a.str64Reg(abi.toA64Reg(src), abi.toA64Reg(base), abi.toA64Reg(index), true);
                    } else {
                        try a.addImmAny64(.ip0, abi.toA64Reg(base), disp);
                        try a.str64Reg(abi.toA64Reg(src), .ip0, abi.toA64Reg(index), true);
                    }
                },
            }
        }

        pub fn loadIndexed32(self: *Self, dst: Gpr, base: Gpr, index: Gpr, disp: i32) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().movReg32MemIndexed4(abi.toX64Reg(dst), abi.toX64Reg(base), abi.toX64Reg(index), disp),
                .aarch64 => {
                    const a = self.asmPtr();
                    if (disp == 0) {
                        try a.ldr32Reg(abi.toA64Reg(dst), abi.toA64Reg(base), abi.toA64Reg(index), true);
                    } else {
                        try a.addImmAny64(.ip0, abi.toA64Reg(base), disp);
                        try a.ldr32Reg(abi.toA64Reg(dst), .ip0, abi.toA64Reg(index), true);
                    }
                },
            }
        }

        pub fn storeIndexed32(self: *Self, base: Gpr, index: Gpr, disp: i32, src: Gpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().movMem32Indexed4Reg(abi.toX64Reg(base), abi.toX64Reg(index), disp, abi.toX64Reg(src)),
                .aarch64 => {
                    const a = self.asmPtr();
                    if (disp == 0) {
                        try a.str32Reg(abi.toA64Reg(src), abi.toA64Reg(base), abi.toA64Reg(index), true);
                    } else {
                        try a.addImmAny64(.ip0, abi.toA64Reg(base), disp);
                        try a.str32Reg(abi.toA64Reg(src), .ip0, abi.toA64Reg(index), true);
                    }
                },
            }
        }

        pub fn loadIndexedZeroExt8(self: *Self, dst: Gpr, base: Gpr, index: Gpr, disp: i32) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().movzxReg32Mem8Indexed1(abi.toX64Reg(dst), abi.toX64Reg(base), abi.toX64Reg(index), disp),
                .aarch64 => {
                    const a = self.asmPtr();
                    if (disp == 0) {
                        try a.ldrbReg(abi.toA64Reg(dst), abi.toA64Reg(base), abi.toA64Reg(index));
                    } else {
                        try a.addImmAny64(.ip0, abi.toA64Reg(base), disp);
                        try a.ldrbReg(abi.toA64Reg(dst), .ip0, abi.toA64Reg(index));
                    }
                },
            }
        }

        pub fn storeIndexed8(self: *Self, base: Gpr, index: Gpr, disp: i32, src: Gpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().movMem8Indexed1Reg(abi.toX64Reg(base), abi.toX64Reg(index), disp, abi.toX64Reg(src)),
                .aarch64 => {
                    const a = self.asmPtr();
                    if (disp == 0) {
                        try a.strbReg(abi.toA64Reg(src), abi.toA64Reg(base), abi.toA64Reg(index));
                    } else {
                        try a.addImmAny64(.ip0, abi.toA64Reg(base), disp);
                        try a.strbReg(abi.toA64Reg(src), .ip0, abi.toA64Reg(index));
                    }
                },
            }
        }

        // ---------------------------------------------------------------------
        // Integer ALU (64-bit & 32-bit)
        // ---------------------------------------------------------------------

        pub fn add64(self: *Self, dst: Gpr, src: Gpr) !void {
            self.last_cmp_was_fp = false;
            switch (backend) {
                .x86_64 => try self.asmPtr().addRegReg(abi.toX64Reg(dst), abi.toX64Reg(src)),
                .aarch64 => {
                    const d = abi.toA64Reg(dst);
                    const s = abi.toA64Reg(src);
                    if (d == .sp) {
                        try self.asmPtr().addExt64(d, d, s);
                    } else {
                        try self.asmPtr().addReg(true, true, d, d, s);
                    }
                },
            }
        }

        pub fn addImm64(self: *Self, dst: Gpr, imm: i32) !void {
            if (imm == 0) return;
            switch (backend) {
                .x86_64 => try self.asmPtr().addRegImm32(abi.toX64Reg(dst), imm),
                .aarch64 => {
                    const d = abi.toA64Reg(dst);
                    try self.asmPtr().addImmAny64(d, d, imm);
                },
            }
        }

        pub fn sub64(self: *Self, dst: Gpr, src: Gpr) !void {
            self.last_cmp_was_fp = false;
            switch (backend) {
                .x86_64 => try self.asmPtr().subRegReg(abi.toX64Reg(dst), abi.toX64Reg(src)),
                .aarch64 => {
                    const d = abi.toA64Reg(dst);
                    try self.asmPtr().subReg(true, true, d, d, abi.toA64Reg(src));
                },
            }
        }

        pub fn subImm64(self: *Self, dst: Gpr, imm: i32) !void {
            if (imm == 0) return;
            switch (backend) {
                .x86_64 => try self.asmPtr().subRegImm32(abi.toX64Reg(dst), imm),
                .aarch64 => {
                    const d = abi.toA64Reg(dst);
                    try self.asmPtr().addImmAny64(d, d, -imm);
                },
            }
        }

        pub fn inc64(self: *Self, dst: Gpr) !void {
            self.last_cmp_was_fp = false;
            switch (backend) {
                .x86_64 => try self.asmPtr().incReg64(abi.toX64Reg(dst)),
                .aarch64 => {
                    const d = abi.toA64Reg(dst);
                    try self.asmPtr().addImm(true, true, d, d, 1, false);
                },
            }
        }

        pub fn dec64(self: *Self, dst: Gpr) !void {
            self.last_cmp_was_fp = false;
            switch (backend) {
                .x86_64 => try self.asmPtr().decReg64(abi.toX64Reg(dst)),
                .aarch64 => {
                    const d = abi.toA64Reg(dst);
                    try self.asmPtr().subImm(true, true, d, d, 1, false);
                },
            }
        }

        pub fn incMem64(self: *Self, base: Gpr, disp: i32) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().incMem64(abi.toX64Reg(base), disp),
                .aarch64 => {
                    const a = self.asmPtr();
                    const b = abi.toA64Reg(base);
                    try a.load64(.ip0, b, disp);
                    try a.addImm(true, false, .ip0, .ip0, 1, false);
                    try a.store64(b, disp, .ip0);
                },
            }
        }

        pub fn and64(self: *Self, dst: Gpr, src: Gpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().andRegReg(abi.toX64Reg(dst), abi.toX64Reg(src)),
                .aarch64 => {
                    const d = abi.toA64Reg(dst);
                    try self.asmPtr().andReg(true, false, d, d, abi.toA64Reg(src));
                },
            }
        }

        pub fn andImm8(self: *Self, dst: Gpr, imm: i8) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().andRegImm8(abi.toX64Reg(dst), imm),
                .aarch64 => {
                    const a = self.asmPtr();
                    const d = abi.toA64Reg(dst);
                    std.debug.assert(d != .sp);
                    try a.movImm64(.ip0, @bitCast(@as(i64, imm)));
                    try a.andReg(true, false, d, d, .ip0);
                },
            }
        }

        pub fn xor64(self: *Self, dst: Gpr, src: Gpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().xorRegReg64(abi.toX64Reg(dst), abi.toX64Reg(src)),
                .aarch64 => {
                    const d = abi.toA64Reg(dst);
                    try self.asmPtr().eorReg(true, d, d, abi.toA64Reg(src));
                },
            }
        }

        pub fn shrImm64(self: *Self, dst: Gpr, shift: u8) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().shrRegImm8(abi.toX64Reg(dst), shift),
                .aarch64 => {
                    const s: u6 = @intCast(shift & 63);
                    if (s == 0) return;
                    const d = abi.toA64Reg(dst);
                    try self.asmPtr().lsrImm64(d, d, s);
                },
            }
        }

        pub fn shlImm64(self: *Self, dst: Gpr, shift: u8) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().shlRegImm8(abi.toX64Reg(dst), shift),
                .aarch64 => {
                    const s: u6 = @intCast(shift & 63);
                    if (s == 0) return;
                    const d = abi.toA64Reg(dst);
                    try self.asmPtr().lslImm64(d, d, s);
                },
            }
        }

        /// Unsigned 64-bit division: computes `quot = r0 / divisor`, `rem = r0 % divisor`
        /// leaving quotient in `r0` and remainder in `r2`.
        pub fn udiv64(self: *Self, divisor: Gpr) !void {
            switch (backend) {
                .x86_64 => {
                    try self.zero64(.r2);
                    try self.asmPtr().divReg64(abi.toX64Reg(divisor));
                },
                .aarch64 => {
                    const a = self.asmPtr();
                    const div_r = abi.toA64Reg(divisor);
                    try a.udiv(true, .ip0, .x0, div_r);
                    try a.msub(true, .x2, .ip0, div_r, .x0);
                    try a.movReg64(.x0, .ip0);
                },
            }
        }

        /// Unsigned 32-bit division: computes `quot = r0 / divisor`, `rem = r0 % divisor`
        /// leaving quotient in `r0` and remainder in `r2`.
        pub fn udiv32(self: *Self, divisor: Gpr) !void {
            switch (backend) {
                .x86_64 => {
                    try self.zero32(.r2);
                    try self.asmPtr().divReg32(abi.toX64Reg(divisor));
                },
                .aarch64 => {
                    const a = self.asmPtr();
                    const div_r = abi.toA64Reg(divisor);
                    try a.udiv(false, .ip0, .x0, div_r);
                    try a.msub(false, .x2, .ip0, div_r, .x0);
                    try a.movReg32(.x0, .ip0);
                },
            }
        }

        pub fn imulImm64(self: *Self, dst: Gpr, src: Gpr, imm: i32) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().imulRegRegImm32(abi.toX64Reg(dst), abi.toX64Reg(src), imm),
                .aarch64 => {
                    const a = self.asmPtr();
                    try a.movImm64(.ip0, @bitCast(@as(i64, imm)));
                    try a.mul(true, abi.toA64Reg(dst), abi.toA64Reg(src), .ip0);
                },
            }
        }

        pub fn add32(self: *Self, dst: Gpr, src: Gpr) !void {
            self.last_cmp_was_fp = false;
            switch (backend) {
                .x86_64 => try self.asmPtr().addReg32Reg32(abi.toX64Reg(dst), abi.toX64Reg(src)),
                .aarch64 => {
                    const d = abi.toA64Reg(dst);
                    try self.asmPtr().addReg(false, true, d, d, abi.toA64Reg(src));
                },
            }
        }

        pub fn sub32(self: *Self, dst: Gpr, src: Gpr) !void {
            self.last_cmp_was_fp = false;
            switch (backend) {
                .x86_64 => try self.asmPtr().subReg32Reg32(abi.toX64Reg(dst), abi.toX64Reg(src)),
                .aarch64 => {
                    const d = abi.toA64Reg(dst);
                    try self.asmPtr().subReg(false, true, d, d, abi.toA64Reg(src));
                },
            }
        }

        pub fn imul32(self: *Self, dst: Gpr, src: Gpr) !void {
            self.last_cmp_was_fp = false;
            switch (backend) {
                .x86_64 => try self.asmPtr().imulReg32Reg32(abi.toX64Reg(dst), abi.toX64Reg(src)),
                .aarch64 => {
                    const a = self.asmPtr();
                    const d = abi.toA64Reg(dst);
                    const s = abi.toA64Reg(src);
                    try a.smull(.ip0, d, s);
                    try a.movReg32(d, .ip0);
                    // V=1 iff 64-bit signed product != sign_extend_32(low32).
                    try a.cmpExtSxtw64(.ip0, .ip0);
                    try a.ccmpImm64(.xzr, 0, 0b0001, .eq);
                },
            }
        }

        pub fn imulImm32(self: *Self, dst: Gpr, src: Gpr, imm: i32) !void {
            self.last_cmp_was_fp = false;
            switch (backend) {
                .x86_64 => try self.asmPtr().imulReg32Reg32Imm32(abi.toX64Reg(dst), abi.toX64Reg(src), imm),
                .aarch64 => {
                    const a = self.asmPtr();
                    const d = abi.toA64Reg(dst);
                    const s = abi.toA64Reg(src);
                    try a.movImm32(.ip1, @bitCast(imm));
                    try a.smull(.ip0, s, .ip1);
                    try a.movReg32(d, .ip0);
                    try a.cmpExtSxtw64(.ip0, .ip0);
                    try a.ccmpImm64(.xzr, 0, 0b0001, .eq);
                },
            }
        }

        pub fn addImm32(self: *Self, dst: Gpr, imm: i32) !void {
            self.last_cmp_was_fp = false;
            switch (backend) {
                .x86_64 => try self.asmPtr().addReg32Imm32(abi.toX64Reg(dst), imm),
                .aarch64 => {
                    const a = self.asmPtr();
                    const d = abi.toA64Reg(dst);
                    if (imm >= 0 and imm <= 4095) {
                        try a.addImm(false, true, d, d, @intCast(imm), false);
                    } else if (imm < 0 and imm >= -4095) {
                        try a.subImm(false, true, d, d, @intCast(-imm), false);
                    } else {
                        try a.movImm32(.ip0, @bitCast(imm));
                        try a.addReg(false, true, d, d, .ip0);
                    }
                },
            }
        }

        pub fn subImm32(self: *Self, dst: Gpr, imm: i32) !void {
            self.last_cmp_was_fp = false;
            switch (backend) {
                .x86_64 => try self.asmPtr().subReg32Imm32(abi.toX64Reg(dst), imm),
                .aarch64 => {
                    const a = self.asmPtr();
                    const d = abi.toA64Reg(dst);
                    if (imm >= 0 and imm <= 4095) {
                        try a.subImm(false, true, d, d, @intCast(imm), false);
                    } else if (imm < 0 and imm >= -4095) {
                        try a.addImm(false, true, d, d, @intCast(-imm), false);
                    } else {
                        try a.movImm32(.ip0, @bitCast(imm));
                        try a.subReg(false, true, d, d, .ip0);
                    }
                },
            }
        }

        pub fn and32(self: *Self, dst: Gpr, src: Gpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().andReg32Reg32(abi.toX64Reg(dst), abi.toX64Reg(src)),
                .aarch64 => {
                    const d = abi.toA64Reg(dst);
                    try self.asmPtr().andReg(false, false, d, d, abi.toA64Reg(src));
                },
            }
        }

        pub fn andImm32(self: *Self, dst: Gpr, imm: i32) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().andReg32Imm32(abi.toX64Reg(dst), imm),
                .aarch64 => {
                    const a = self.asmPtr();
                    const d = abi.toA64Reg(dst);
                    try a.movImm32(.ip0, @bitCast(imm));
                    try a.andReg(false, false, d, d, .ip0);
                },
            }
        }

        pub fn or32(self: *Self, dst: Gpr, src: Gpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().orReg32Reg32(abi.toX64Reg(dst), abi.toX64Reg(src)),
                .aarch64 => {
                    const d = abi.toA64Reg(dst);
                    try self.asmPtr().orrReg(false, d, d, abi.toA64Reg(src));
                },
            }
        }

        pub fn orImm32(self: *Self, dst: Gpr, imm: i32) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().orReg32Imm32(abi.toX64Reg(dst), imm),
                .aarch64 => {
                    const a = self.asmPtr();
                    const d = abi.toA64Reg(dst);
                    try a.movImm32(.ip0, @bitCast(imm));
                    try a.orrReg(false, d, d, .ip0);
                },
            }
        }

        pub fn xor32(self: *Self, dst: Gpr, src: Gpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().xorReg32Reg32(abi.toX64Reg(dst), abi.toX64Reg(src)),
                .aarch64 => {
                    const d = abi.toA64Reg(dst);
                    try self.asmPtr().eorReg(false, d, d, abi.toA64Reg(src));
                },
            }
        }

        pub fn xorImm32(self: *Self, dst: Gpr, imm: i32) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().xorReg32Imm32(abi.toX64Reg(dst), imm),
                .aarch64 => {
                    const a = self.asmPtr();
                    const d = abi.toA64Reg(dst);
                    try a.movImm32(.ip0, @bitCast(imm));
                    try a.eorReg(false, d, d, .ip0);
                },
            }
        }

        pub fn not32(self: *Self, dst: Gpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().notReg32(abi.toX64Reg(dst)),
                .aarch64 => {
                    const d = abi.toA64Reg(dst);
                    try self.asmPtr().mvnReg(false, d, d);
                },
            }
        }

        pub fn shlImm32(self: *Self, dst: Gpr, shift: u8) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().shlReg32Imm8(abi.toX64Reg(dst), shift),
                .aarch64 => {
                    const d = abi.toA64Reg(dst);
                    try self.asmPtr().lslImm32(d, d, @intCast(shift & 31));
                },
            }
        }

        pub fn shrImm32(self: *Self, dst: Gpr, shift: u8) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().shrReg32Imm8(abi.toX64Reg(dst), shift),
                .aarch64 => {
                    const d = abi.toA64Reg(dst);
                    const s: u5 = @intCast(shift & 31);
                    if (s == 0) {
                        try self.asmPtr().movReg32(d, d);
                    } else {
                        try self.asmPtr().lsrImm32(d, d, s);
                    }
                },
            }
        }

        pub fn sarImm32(self: *Self, dst: Gpr, shift: u8) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().sarReg32Imm8(abi.toX64Reg(dst), shift),
                .aarch64 => {
                    const d = abi.toA64Reg(dst);
                    const s: u5 = @intCast(shift & 31);
                    if (s == 0) {
                        try self.asmPtr().movReg32(d, d);
                    } else {
                        try self.asmPtr().asrImm32(d, d, s);
                    }
                },
            }
        }

        /// Bit test: sets flags so `.u_lt` is true iff bit `bit & 63` of `base` is 1.
        pub fn bt64(self: *Self, base: Gpr, bit: Gpr) !void {
            self.last_cmp_was_fp = false;
            switch (backend) {
                .x86_64 => try self.asmPtr().btReg64Reg64(abi.toX64Reg(base), abi.toX64Reg(bit)),
                .aarch64 => {
                    const a = self.asmPtr();
                    try a.lsrv(true, .ip0, abi.toA64Reg(base), abi.toA64Reg(bit));
                    try a.movz(true, .ip1, 1, 0);
                    try a.andReg(true, false, .ip0, .ip0, .ip1);
                    // 0 - bit: borrow (C=0 => CC / .u_lt) iff bit == 1
                    try a.subReg(true, true, .xzr, .xzr, .ip0);
                },
            }
        }

        /// Bit test and reset: clears bit `bit & 63` of `dst`.
        pub fn btr64(self: *Self, dst: Gpr, bit: Gpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().btrReg64Reg64(abi.toX64Reg(dst), abi.toX64Reg(bit)),
                .aarch64 => {
                    const a = self.asmPtr();
                    const d = abi.toA64Reg(dst);
                    try a.movz(true, .ip0, 1, 0);
                    try a.lslv(true, .ip0, .ip0, abi.toA64Reg(bit));
                    try a.bicReg(true, d, d, .ip0);
                },
            }
        }

        /// 32-bit shifts using shift count in `Gpr.r1` (low 5 bits).
        pub fn shl32ByR1(self: *Self, dst: Gpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().shlReg32Cl(abi.toX64Reg(dst)),
                .aarch64 => {
                    const d = abi.toA64Reg(dst);
                    try self.asmPtr().lslv(false, d, d, abi.toA64Reg(.r1));
                },
            }
        }

        pub fn sar32ByR1(self: *Self, dst: Gpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().sarReg32Cl(abi.toX64Reg(dst)),
                .aarch64 => {
                    const d = abi.toA64Reg(dst);
                    try self.asmPtr().asrv(false, d, d, abi.toA64Reg(.r1));
                },
            }
        }

        pub fn shr32ByR1(self: *Self, dst: Gpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().shrReg32Cl(abi.toX64Reg(dst)),
                .aarch64 => {
                    const d = abi.toA64Reg(dst);
                    try self.asmPtr().lsrv(false, d, d, abi.toA64Reg(.r1));
                },
            }
        }

        pub fn cmovUnordered64(self: *Self, dst: Gpr, src: Gpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().cmovpRegReg(abi.toX64Reg(dst), abi.toX64Reg(src)),
                .aarch64 => {
                    const d = abi.toA64Reg(dst);
                    try self.asmPtr().csel(true, d, abi.toA64Reg(src), d, .vs);
                },
            }
        }

        pub fn cmov32(self: *Self, cond: Cond, dst: Gpr, src: Gpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().cmovccReg32Reg32(toX64Cond(cond), abi.toX64Reg(dst), abi.toX64Reg(src)),
                .aarch64 => {
                    const d = abi.toA64Reg(dst);
                    try self.asmPtr().csel(false, d, abi.toA64Reg(src), d, toA64IntCond(cond));
                },
            }
        }

        // ---------------------------------------------------------------------
        // Comparisons & tests
        // ---------------------------------------------------------------------

        pub fn cmp64(self: *Self, lhs: Gpr, rhs: Gpr) !void {
            self.last_cmp_was_fp = false;
            switch (backend) {
                .x86_64 => try self.asmPtr().cmpRegReg(abi.toX64Reg(lhs), abi.toX64Reg(rhs)),
                .aarch64 => try self.asmPtr().cmpReg(true, abi.toA64Reg(lhs), abi.toA64Reg(rhs)),
            }
        }

        pub fn cmpImm64(self: *Self, lhs: Gpr, imm: i32) !void {
            self.last_cmp_was_fp = false;
            switch (backend) {
                .x86_64 => try self.asmPtr().cmpRegImm32(abi.toX64Reg(lhs), imm),
                .aarch64 => {
                    const a = self.asmPtr();
                    const l = abi.toA64Reg(lhs);
                    if (imm >= 0 and imm <= 4095) {
                        try a.cmpImm(true, l, @intCast(imm));
                    } else if (imm < 0 and imm >= -4095) {
                        try a.cmnImm(true, l, @intCast(-imm));
                    } else {
                        try a.movImm64(.ip0, @bitCast(@as(i64, imm)));
                        try a.cmpReg(true, l, .ip0);
                    }
                },
            }
        }

        pub fn cmpMem64(self: *Self, lhs: Gpr, base: Gpr, disp: i32) !void {
            self.last_cmp_was_fp = false;
            switch (backend) {
                .x86_64 => try self.asmPtr().cmpRegMem(abi.toX64Reg(lhs), abi.toX64Reg(base), disp),
                .aarch64 => {
                    const a = self.asmPtr();
                    try a.load64(.ip0, abi.toA64Reg(base), disp);
                    try a.cmpReg(true, abi.toA64Reg(lhs), .ip0);
                },
            }
        }

        pub fn cmp32(self: *Self, lhs: Gpr, rhs: Gpr) !void {
            self.last_cmp_was_fp = false;
            switch (backend) {
                .x86_64 => try self.asmPtr().cmpReg32Reg32(abi.toX64Reg(lhs), abi.toX64Reg(rhs)),
                .aarch64 => try self.asmPtr().cmpReg(false, abi.toA64Reg(lhs), abi.toA64Reg(rhs)),
            }
        }

        pub fn cmpImm32(self: *Self, lhs: Gpr, imm: i32) !void {
            self.last_cmp_was_fp = false;
            switch (backend) {
                .x86_64 => try self.asmPtr().cmpReg32Imm32(abi.toX64Reg(lhs), imm),
                .aarch64 => {
                    const a = self.asmPtr();
                    const l = abi.toA64Reg(lhs);
                    if (imm >= 0 and imm <= 4095) {
                        try a.cmpImm(false, l, @intCast(imm));
                    } else if (imm < 0 and imm >= -4095) {
                        try a.cmnImm(false, l, @intCast(-imm));
                    } else {
                        try a.movImm32(.ip0, @bitCast(imm));
                        try a.cmpReg(false, l, .ip0);
                    }
                },
            }
        }

        pub fn test64(self: *Self, a_reg: Gpr, b_reg: Gpr) !void {
            self.last_cmp_was_fp = false;
            switch (backend) {
                .x86_64 => try self.asmPtr().testRegReg(abi.toX64Reg(a_reg), abi.toX64Reg(b_reg)),
                .aarch64 => try self.asmPtr().tstReg(true, abi.toA64Reg(a_reg), abi.toA64Reg(b_reg)),
            }
        }

        pub fn test32(self: *Self, a_reg: Gpr, b_reg: Gpr) !void {
            self.last_cmp_was_fp = false;
            switch (backend) {
                .x86_64 => try self.asmPtr().testReg32Reg32(abi.toX64Reg(a_reg), abi.toX64Reg(b_reg)),
                .aarch64 => try self.asmPtr().tstReg(false, abi.toA64Reg(a_reg), abi.toA64Reg(b_reg)),
            }
        }

        pub fn testMem32Imm32(self: *Self, base: Gpr, disp: i32, imm: u32) !void {
            self.last_cmp_was_fp = false;
            switch (backend) {
                .x86_64 => try self.asmPtr().testMem32Imm32(abi.toX64Reg(base), disp, imm),
                .aarch64 => {
                    const a = self.asmPtr();
                    try a.load32(.ip0, abi.toA64Reg(base), disp);
                    try a.movImm32(.ip1, imm);
                    try a.tstReg(false, .ip0, .ip1);
                },
            }
        }

        // ---------------------------------------------------------------------
        // Floating-point (IEEE-754 f64)
        // ---------------------------------------------------------------------

        pub fn bitcastGprToFpr(self: *Self, dst: Fpr, src: Gpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().movqXmmReg(abi.toX64Xmm(dst), abi.toX64Reg(src)),
                .aarch64 => try self.asmPtr().fmovGprToFpr(abi.toA64VReg(dst), abi.toA64Reg(src)),
            }
        }

        pub fn bitcastFprToGpr(self: *Self, dst: Gpr, src: Fpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().movqRegXmm(abi.toX64Reg(dst), abi.toX64Xmm(src)),
                .aarch64 => try self.asmPtr().fmovFprToGpr(abi.toA64Reg(dst), abi.toA64VReg(src)),
            }
        }

        pub fn movF64(self: *Self, dst: Fpr, src: Fpr) !void {
            if (dst == src) return;
            switch (backend) {
                .x86_64 => try self.asmPtr().movsdXmmXmm(abi.toX64Xmm(dst), abi.toX64Xmm(src)),
                .aarch64 => try self.asmPtr().fmovF64(abi.toA64VReg(dst), abi.toA64VReg(src)),
            }
        }

        pub fn loadF64(self: *Self, dst: Fpr, base: Gpr, disp: i32) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().movsdXmmMem(abi.toX64Xmm(dst), abi.toX64Reg(base), disp),
                .aarch64 => try self.asmPtr().loadF64(abi.toA64VReg(dst), abi.toA64Reg(base), disp),
            }
        }

        pub fn storeF64(self: *Self, base: Gpr, disp: i32, src: Fpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().movsdMemXmm(abi.toX64Reg(base), disp, abi.toX64Xmm(src)),
                .aarch64 => try self.asmPtr().storeF64(abi.toA64Reg(base), disp, abi.toA64VReg(src)),
            }
        }

        pub fn loadIndexedF64(self: *Self, dst: Fpr, base: Gpr, index: Gpr, disp: i32) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().movsdXmmMemIndexed8(abi.toX64Xmm(dst), abi.toX64Reg(base), abi.toX64Reg(index), disp),
                .aarch64 => {
                    const a = self.asmPtr();
                    if (disp == 0) {
                        try a.ldrF64Reg(abi.toA64VReg(dst), abi.toA64Reg(base), abi.toA64Reg(index), true);
                    } else {
                        try a.addImmAny64(.ip0, abi.toA64Reg(base), disp);
                        try a.ldrF64Reg(abi.toA64VReg(dst), .ip0, abi.toA64Reg(index), true);
                    }
                },
            }
        }

        pub fn storeIndexedF64(self: *Self, base: Gpr, index: Gpr, disp: i32, src: Fpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().movsdMemIndexed8Xmm(abi.toX64Reg(base), abi.toX64Reg(index), disp, abi.toX64Xmm(src)),
                .aarch64 => {
                    const a = self.asmPtr();
                    if (disp == 0) {
                        try a.strF64Reg(abi.toA64VReg(src), abi.toA64Reg(base), abi.toA64Reg(index), true);
                    } else {
                        try a.addImmAny64(.ip0, abi.toA64Reg(base), disp);
                        try a.strF64Reg(abi.toA64VReg(src), .ip0, abi.toA64Reg(index), true);
                    }
                },
            }
        }

        pub fn zeroF64(self: *Self, dst: Fpr) !void {
            switch (backend) {
                .x86_64 => {
                    const x = abi.toX64Xmm(dst);
                    try self.asmPtr().xorpd(x, x);
                },
                .aarch64 => {
                    const v = abi.toA64VReg(dst);
                    try self.asmPtr().eorV8B(v, v, v);
                },
            }
        }

        pub fn xorF64(self: *Self, dst: Fpr, src: Fpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().xorpd(abi.toX64Xmm(dst), abi.toX64Xmm(src)),
                .aarch64 => {
                    const d = abi.toA64VReg(dst);
                    try self.asmPtr().eorV8B(d, d, abi.toA64VReg(src));
                },
            }
        }

        pub fn andF64(self: *Self, dst: Fpr, src: Fpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().andpd(abi.toX64Xmm(dst), abi.toX64Xmm(src)),
                .aarch64 => {
                    const d = abi.toA64VReg(dst);
                    try self.asmPtr().andV8B(d, d, abi.toA64VReg(src));
                },
            }
        }

        pub fn orF64(self: *Self, dst: Fpr, src: Fpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().orpd(abi.toX64Xmm(dst), abi.toX64Xmm(src)),
                .aarch64 => {
                    const d = abi.toA64VReg(dst);
                    try self.asmPtr().orrV8B(d, d, abi.toA64VReg(src));
                },
            }
        }

        pub fn minF64(self: *Self, dst: Fpr, src: Fpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().minsd(abi.toX64Xmm(dst), abi.toX64Xmm(src)),
                .aarch64 => {
                    const d = abi.toA64VReg(dst);
                    try self.asmPtr().fminF64(d, d, abi.toA64VReg(src));
                },
            }
        }

        pub fn maxF64(self: *Self, dst: Fpr, src: Fpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().maxsd(abi.toX64Xmm(dst), abi.toX64Xmm(src)),
                .aarch64 => {
                    const d = abi.toA64VReg(dst);
                    try self.asmPtr().fmaxF64(d, d, abi.toA64VReg(src));
                },
            }
        }

        pub fn roundF64(self: *Self, dst: Fpr, src: Fpr, mode: RoundMode) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().roundsd(abi.toX64Xmm(dst), abi.toX64Xmm(src), @intFromEnum(mode)),
                .aarch64 => {
                    const d = abi.toA64VReg(dst);
                    const s = abi.toA64VReg(src);
                    switch (mode) {
                        .floor => try self.asmPtr().frintmF64(d, s),
                        .ceil => try self.asmPtr().frintpF64(d, s),
                        .trunc => try self.asmPtr().frintzF64(d, s),
                    }
                },
            }
        }

        pub fn addF64(self: *Self, dst: Fpr, src: Fpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().addsd(abi.toX64Xmm(dst), abi.toX64Xmm(src)),
                .aarch64 => {
                    const d = abi.toA64VReg(dst);
                    try self.asmPtr().faddF64(d, d, abi.toA64VReg(src));
                },
            }
        }

        pub fn subF64(self: *Self, dst: Fpr, src: Fpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().subsd(abi.toX64Xmm(dst), abi.toX64Xmm(src)),
                .aarch64 => {
                    const d = abi.toA64VReg(dst);
                    try self.asmPtr().fsubF64(d, d, abi.toA64VReg(src));
                },
            }
        }

        pub fn mulF64(self: *Self, dst: Fpr, src: Fpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().mulsd(abi.toX64Xmm(dst), abi.toX64Xmm(src)),
                .aarch64 => {
                    const d = abi.toA64VReg(dst);
                    try self.asmPtr().fmulF64(d, d, abi.toA64VReg(src));
                },
            }
        }

        pub fn divF64(self: *Self, dst: Fpr, src: Fpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().divsd(abi.toX64Xmm(dst), abi.toX64Xmm(src)),
                .aarch64 => {
                    const d = abi.toA64VReg(dst);
                    try self.asmPtr().fdivF64(d, d, abi.toA64VReg(src));
                },
            }
        }

        pub fn sqrtF64(self: *Self, dst: Fpr, src: Fpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().sqrtsd(abi.toX64Xmm(dst), abi.toX64Xmm(src)),
                .aarch64 => try self.asmPtr().fsqrtF64(abi.toA64VReg(dst), abi.toA64VReg(src)),
            }
        }

        pub fn cmpF64(self: *Self, lhs: Fpr, rhs: Fpr) !void {
            self.last_cmp_was_fp = true;
            switch (backend) {
                .x86_64 => try self.asmPtr().ucomisd(abi.toX64Xmm(lhs), abi.toX64Xmm(rhs)),
                .aarch64 => try self.asmPtr().fcmpF64(abi.toA64VReg(lhs), abi.toA64VReg(rhs)),
            }
        }

        pub fn truncF64ToI32(self: *Self, dst: Gpr, src: Fpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().cvttsd2siReg32Xmm(abi.toX64Reg(dst), abi.toX64Xmm(src)),
                .aarch64 => {
                    // Match x86 CVTTSD2SI r32, xmm exactly: return 0x8000_0000 (MIN_I32)
                    // on NaN, ±Inf, or any value outside [-2^31, 2^31 - 1].
                    const a = self.asmPtr();
                    const d = abi.toA64Reg(dst);
                    const s = abi.toA64VReg(src);
                    try a.fcvtzs64(.ip0, s);
                    try a.movReg32(d, .ip0);
                    try a.movz(false, .ip1, 0x8000, 1); // 0x8000_0000 (MIN_I32)
                    try a.cmpExtSxtw64(.ip0, .ip0);
                    try a.csel(false, d, d, .ip1, .eq);
                    try a.fcmpF64(s, s);
                    try a.csel(false, d, .ip1, d, .vs);
                    self.last_cmp_was_fp = true;
                },
            }
        }

        /// Truncates `f64` to signed `i64`. On out-of-range inputs (`>= 2^63`,
        /// `< -2^63`, `±Inf`, `NaN`), produces `0x8000_0000_0000_0000` (matching
        /// x86-64 `cvttsd2siq` sentinel so bitwise slow-paths trigger identically).
        pub fn truncF64ToI64(self: *Self, dst: Gpr, src: Fpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().cvttsd2siqReg64Xmm(abi.toX64Reg(dst), abi.toX64Xmm(src)),
                .aarch64 => {
                    const a = self.asmPtr();
                    const d = abi.toA64Reg(dst);
                    const s = abi.toA64VReg(src);
                    try a.fcvtzs64(d, s);
                    // FCVTZS saturates >= 2^63 and +Inf to 0x7FFF_FFFF_FFFF_FFFF.
                    // Because no finite f64 equals 2^63-1, (d + 1) overflows signed
                    // i64 (V=1) iff FCVTZS saturated positively; map that and NaN to MIN_I64.
                    try a.addImm(true, true, .xzr, d, 1, false);
                    try a.movz(true, .ip0, 0x8000, 3); // 0x8000_0000_0000_0000
                    try a.csel(true, d, .ip0, d, .vs);
                    try a.fcmpF64(s, s);
                    try a.csel(true, d, .ip0, d, .vs);
                    self.last_cmp_was_fp = true;
                },
            }
        }

        pub fn int32ToF64(self: *Self, dst: Fpr, src: Gpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().cvtsi2sdXmmReg32(abi.toX64Xmm(dst), abi.toX64Reg(src)),
                .aarch64 => try self.asmPtr().scvtf32(abi.toA64VReg(dst), abi.toA64Reg(src)),
            }
        }

        pub fn int64ToF64(self: *Self, dst: Fpr, src: Gpr) !void {
            switch (backend) {
                .x86_64 => try self.asmPtr().cvtsi2sdqXmmReg64(abi.toX64Xmm(dst), abi.toX64Reg(src)),
                .aarch64 => try self.asmPtr().scvtf64(abi.toA64VReg(dst), abi.toA64Reg(src)),
            }
        }

        /// Moves `src` FP bits into `dst` GPR, replacing any NaN payload with
        /// `JSValue.CANONICAL_NAN` using `tmp` as scratch.
        pub fn canonicalizeF64ToGpr(self: *Self, dst: Gpr, src: Fpr, tmp: Gpr) !void {
            try self.bitcastFprToGpr(dst, src);
            try self.cmpF64(src, src);
            try self.movImm64(tmp, JSValue.CANONICAL_NAN);
            try self.cmovUnordered64(dst, tmp);
        }

        // ---------------------------------------------------------------------
        // High-level NaN-boxing & register-slot helpers
        // ---------------------------------------------------------------------

        pub fn loadJsSlot(self: *Self, dst: Gpr, slot: u8) !void {
            try self.load64(dst, abi.REG_REGS, @intCast(@as(usize, slot) * 8));
        }

        pub fn storeJsSlot(self: *Self, slot: u8, src: Gpr) !void {
            try self.store64(abi.REG_REGS, @intCast(@as(usize, slot) * 8), src);
        }

        pub fn branchIfNotNumber(self: *Self, val_reg: Gpr, bail_lbl: Lbl) !void {
            try self.cmp64(val_reg, abi.REG_BASE_TAG);
            try self.branch(.u_ge, bail_lbl);
        }

        pub fn branchIfNonHeap(self: *Self, val_reg: Gpr, non_heap_lbl: Lbl) !void {
            try self.cmp64(val_reg, abi.REG_HEAP_BASE);
            try self.branch(.u_lt, non_heap_lbl);
        }

        pub fn extractHeapPtr(self: *Self, val_reg: Gpr, tmp_reg: Gpr) !void {
            try self.movImm64(tmp_reg, JSValue.PTR_MASK);
            try self.and64(val_reg, tmp_reg);
        }

        // ---------------------------------------------------------------------
        // ABI-aware entry prologues, epilogues & C helper calls
        // ---------------------------------------------------------------------

        /// Saves ABI-specific extra callee-saved registers while preserving
        /// 16-byte stack alignment:
        /// - SysV x86-64: no-op (returns 0).
        /// - Win64 x86-64: `rsi`, `rdi`, and optionally 128-bit `xmm6..xmm15`.
        /// - AArch64 (AAPCS64/Apple): `fp (x29)`, `lr (x30)`, and optionally `d8..d15`.
        pub fn saveAbiCalleeSaved(self: *Self, save_fp: bool) !i32 {
            switch (backend) {
                .x86_64 => {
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
                },
                .aarch64 => {
                    const a = self.asmPtr();
                    try a.stp64Pre(.fp, .lr, .sp, -16);
                    var saved_bytes: i32 = 16;
                    if (save_fp) {
                        try a.subImm(true, false, .sp, .sp, 64, false);
                        try a.stpF64(.d8, .d9, .sp, 0);
                        try a.stpF64(.d10, .d11, .sp, 16);
                        try a.stpF64(.d12, .d13, .sp, 32);
                        try a.stpF64(.d14, .d15, .sp, 48);
                        saved_bytes += 64;
                    }
                    return saved_bytes;
                },
            }
        }

        /// Restores extra callee-saved registers saved by `saveAbiCalleeSaved`.
        pub fn restoreAbiCalleeSaved(self: *Self, save_fp: bool) !void {
            switch (backend) {
                .x86_64 => {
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
                },
                .aarch64 => {
                    const a = self.asmPtr();
                    if (save_fp) {
                        try a.ldpF64(.d8, .d9, .sp, 0);
                        try a.ldpF64(.d10, .d11, .sp, 16);
                        try a.ldpF64(.d12, .d13, .sp, 32);
                        try a.ldpF64(.d14, .d15, .sp, 48);
                        try a.addImm(true, false, .sp, .sp, 64, false);
                    }
                    try a.ldp64Post(.fp, .lr, .sp, 16);
                },
            }
        }

        /// Loads incoming C-ABI integer/pointer argument `arg_idx` (0..5) into `dst`.
        /// `sp_offset_from_entry` is the number of bytes subtracted from `sp` since
        /// function entry (excluding the 8-byte return address on x86-64).
        pub fn loadEntryArg(self: *Self, dst: Gpr, arg_idx: usize, sp_offset_from_entry: i32) !void {
            const eff_abi: abi.TargetAbi = switch (backend) {
                .x86_64 => if (abi.host_abi == .win64_x64) .win64_x64 else .sysv_x64,
                .aarch64 => if (abi.host_abi == .apple_arm64) .apple_arm64 else .aapcs64,
            };
            if (abi.entryArgGpr(eff_abi, arg_idx)) |src_gpr| {
                try self.mov64(dst, src_gpr);
                return;
            }
            const info = abi.abiInfo(eff_abi);
            std.debug.assert(arg_idx >= info.max_int_arg_regs);
            const stack_idx: i32 = @intCast(arg_idx - info.max_int_arg_regs);
            const ret_addr_bytes: i32 = if (eff_abi.pushesReturnAddress()) 8 else 0;
            const disp: i32 = sp_offset_from_entry + ret_addr_bytes + @as(i32, info.shadow_space) + stack_idx * 8;
            try self.load64(dst, .sp, disp);
        }

        const CallTarget = union(enum) {
            addr: u64,
            reg: Gpr,
        };

        /// Calls a C-ABI helper function at `target_addr` with up to 6 integer/pointer
        /// arguments. Automatically marshals arguments according to the target ABI.
        pub fn callC(
            self: *Self,
            target_addr: u64,
            args: []const CArg,
            align_stack: bool,
        ) !void {
            try self.callCImpl(.{ .addr = target_addr }, args, align_stack);
        }

        /// Indirect C-ABI call to the function pointer held in `target_reg`.
        pub fn callCIndirect(
            self: *Self,
            target_reg: Gpr,
            args: []const CArg,
            align_stack: bool,
        ) !void {
            try self.callCImpl(.{ .reg = target_reg }, args, align_stack);
        }

        fn callCImpl(
            self: *Self,
            target: CallTarget,
            args: []const CArg,
            align_stack: bool,
        ) !void {
            std.debug.assert(args.len <= 6);
            switch (backend) {
                .x86_64 => try self.callCX64(target, args, align_stack),
                .aarch64 => try self.callCA64(target, args),
            }
        }

        fn callCA64(self: *Self, target: CallTarget, args: []const CArg) !void {
            const a = self.asmPtr();
            const phys_target_opt: ?a64_asm.Reg = switch (target) {
                .addr => null,
                .reg => |g| abi.toA64Reg(g),
            };

            // Detect register clobber conflicts among x0..x5 (and indirect target).
            var has_reg_conflict = false;
            var target_conflicts = false;
            for (0..args.len) |i| {
                const dst_i = abi.a64ArgReg(i).?;
                if (phys_target_opt != null and phys_target_opt.? == dst_i) {
                    has_reg_conflict = true;
                    target_conflicts = true;
                }
                for (i + 1 .. args.len) |j| {
                    switch (args[j]) {
                        .gpr => |g| if (abi.toA64Reg(g) == dst_i) {
                            has_reg_conflict = true;
                        },
                        .addr => |m| if (abi.toA64Reg(m.base) == dst_i) {
                            has_reg_conflict = true;
                        },
                        else => {},
                    }
                }
            }

            var call_reg: a64_asm.Reg = .ip0;
            if (has_reg_conflict) {
                const spill_slots = args.len + @as(usize, if (target_conflicts) 1 else 0);
                const spill_bytes: i32 = @intCast(std.mem.alignForward(usize, spill_slots * 8, 16));
                try a.addImmAny64(.sp, .sp, -spill_bytes);
                for (0..args.len) |i| {
                    const off: i32 = @intCast(i * 8);
                    switch (args[i]) {
                        .gpr => |g| try a.store64(.sp, off, abi.toA64Reg(g)),
                        .fpr_bits => |f| {
                            try a.fmovFprToGpr(.ip0, abi.toA64VReg(f));
                            try a.store64(.sp, off, .ip0);
                        },
                        .imm32 => |v| {
                            try a.movImm32(.ip0, v);
                            try a.store64(.sp, off, .ip0);
                        },
                        .imm64 => |v| {
                            try a.movImm64(.ip0, v);
                            try a.store64(.sp, off, .ip0);
                        },
                        .addr => |m| {
                            const eff_disp = if (m.base == .sp) m.disp + spill_bytes else m.disp;
                            try a.addImmAny64(.ip0, abi.toA64Reg(m.base), eff_disp);
                            try a.store64(.sp, off, .ip0);
                        },
                    }
                }
                if (target_conflicts) {
                    try a.store64(.sp, @intCast(args.len * 8), phys_target_opt.?);
                }
                for (0..args.len) |i| {
                    const dst = abi.a64ArgReg(i).?;
                    try a.load64(dst, .sp, @intCast(i * 8));
                }
                if (target_conflicts) {
                    try a.load64(.ip0, .sp, @intCast(args.len * 8));
                    call_reg = .ip0;
                } else if (phys_target_opt) |pt| {
                    call_reg = pt;
                }
                try a.addImmAny64(.sp, .sp, spill_bytes);
            } else {
                for (0..args.len) |i| {
                    const dst = abi.a64ArgReg(i).?;
                    switch (args[i]) {
                        .gpr => |g| try a.movReg64(dst, abi.toA64Reg(g)),
                        .fpr_bits => |f| try a.fmovFprToGpr(dst, abi.toA64VReg(f)),
                        .imm32 => |v| try a.movImm32(dst, v),
                        .imm64 => |v| try a.movImm64(dst, v),
                        .addr => |m| try a.addImmAny64(dst, abi.toA64Reg(m.base), m.disp),
                    }
                }
                if (phys_target_opt) |pt| {
                    call_reg = pt;
                }
            }

            switch (target) {
                .addr => |addr| {
                    try a.movImm64(.ip0, addr);
                    try a.blr(.ip0);
                },
                .reg => try a.blr(call_reg),
            }
            self.last_cmp_was_fp = false;
        }

        fn callCX64(self: *Self, target: CallTarget, args: []const CArg, align_stack: bool) !void {
            const a = self.asmPtr();
            const cur_abi = abi.host_abi;
            const info = abi.abiInfo(cur_abi);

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
}

pub const MasmX64 = MasmFor(.x86_64);
pub const MasmA64 = MasmFor(.aarch64);
pub const Masm = MasmFor(host_backend);
pub const Label = Masm.Label;

fn testHelperSum5(a: u64, b: u64, c: u64, d: u64, e: u64) callconv(.c) u64 {
    return a * 1 + b * 10 + c * 100 + d * 1000 + e * 10000;
}

test "masm emits executable FP math and 5-arg ABI callC with conflict resolution" {
    if (!comptime is_supported_host) return;
    var m = Masm.init(std.testing.allocator);
    defer m.deinit();

    // fn() callconv(.c) u64 -> calls testHelperSum5(3, 2, 4, 5, 6) via callC
    try m.push(abi.REG_SAVED_SP);
    _ = try m.saveAbiCalleeSaved(false);
    try m.movImm64(.r4, 2);
    try m.movImm64(.r3, 3);
    try m.callC(@intFromPtr(&testHelperSum5), &.{
        .{ .gpr = .r3 },
        .{ .gpr = .r4 },
        .{ .imm32 = 4 },
        .{ .imm64 = 5 },
        .{ .imm32 = 6 },
    }, true);
    try m.restoreAbiCalleeSaved(false);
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
    if (!comptime is_supported_host) return;
    var m = Masm.init(std.testing.allocator);
    defer m.deinit();

    try m.push(.s0);
    try m.push(.s1);
    try m.push(.s2);
    try m.push(.s3);
    try m.push(.s4);
    const extra_saved = try m.saveAbiCalleeSaved(true);
    const sp_off: i32 = 40 + extra_saved;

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

    try m.restoreAbiCalleeSaved(true);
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

test "MasmA64 lowering compiles and emits valid AArch64 instructions on any host" {
    var m = MasmA64.init(std.testing.allocator);
    defer m.deinit();

    const bail = try m.createLabel();
    const sub = try m.createLabel();

    _ = try m.saveAbiCalleeSaved(true);
    try m.loadEntryArg(abi.REG_REGS, 0, 80);
    try m.loadEntryArg(abi.REG_CTX, 1, 80);
    try m.movImm64(abi.REG_BASE_TAG, JSValue.BASE_TAG);
    try m.loadJsSlot(.r0, 0);
    try m.branchIfNotNumber(.r0, bail);
    try m.bitcastGprToFpr(.fp0, .r0);
    try m.roundF64(.fp0, .fp0, .floor);
    try m.truncF64ToI64(.r0, .fp0);
    try m.cmpF64(.fp0, .fp1);
    try m.branch(.u_gt, bail);
    try m.bt64(.r8, .r1);
    try m.branch(.u_lt, bail);
    try m.btr64(.r2, .r1);
    try m.udiv64(.r1);
    try m.callCIndirect(.r0, &.{
        .{ .gpr = .r1 },
        .{ .gpr = .r0 }, // intentional conflict with x0
        .{ .fpr_bits = .fp0 },
        .{ .addr = .{ .base = .sp, .disp = 16 } },
    }, false);
    try m.callLabel(sub);

    m.bindLabel(bail);
    try m.restoreAbiCalleeSaved(true);
    try m.ret();

    m.bindLabel(sub);
    try m.enterSubroutine();
    try m.returnSubroutine();

    try m.asmPtr().patchFixups();
    // Every AArch64 instruction is 4 bytes and at least 20 instructions were emitted.
    try std.testing.expect((m.asmPtr().code.items.len % 4) == 0);
    try std.testing.expect(m.asmPtr().code.items.len >= 80);
}
