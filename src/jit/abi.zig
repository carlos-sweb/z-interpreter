//! Calling conventions and architecture-independent logical register roles
//! shared across all JIT tiers (`whole_fn`, `fast_int_ascii`, `osr_analysis`,
//! `osr_emit*`) and target backends (`x86_64`, future `aarch64` / `riscv64`).

const std = @import("std");
const builtin = @import("builtin");
const x64_asm = @import("x64_asm.zig");
const a64_asm = @import("a64_asm.zig");
const rv64_asm = @import("rv64_asm.zig");

pub const TargetAbi = enum {
    sysv_x64,
    win64_x64,
    aapcs64,
    apple_arm64,
    riscv64_lp64d,
    unsupported,

    /// True if hardware `call` pushes an 8-byte return address onto the stack
    /// (x86-64), false if it uses a link register (`x30` on AArch64, `ra` on RISC-V).
    pub inline fn pushesReturnAddress(self: TargetAbi) bool {
        return switch (self) {
            .sysv_x64, .win64_x64 => true,
            else => false,
        };
    }

    pub inline fn isAArch64(self: TargetAbi) bool {
        return self == .aapcs64 or self == .apple_arm64;
    }
};

pub const host_abi: TargetAbi = switch (builtin.cpu.arch) {
    .x86_64 => switch (builtin.os.tag) {
        .linux, .macos, .freebsd, .openbsd, .netbsd => .sysv_x64,
        .windows => .win64_x64,
        else => .unsupported,
    },
    .aarch64 => switch (builtin.os.tag) {
        .macos => .apple_arm64,
        .linux, .windows, .freebsd, .openbsd, .netbsd => .aapcs64,
        else => .unsupported,
    },
    .riscv64 => switch (builtin.os.tag) {
        .linux => .riscv64_lp64d,
        else => .unsupported,
    },
    else => .unsupported,
};

pub const AbiInfo = struct {
    stack_align: u8,
    shadow_space: u8,
    max_int_arg_regs: u8,
    callee_saved_fp_start: ?u8,
};

pub fn abiInfo(abi: TargetAbi) AbiInfo {
    return switch (abi) {
        .sysv_x64 => .{
            .stack_align = 16,
            .shadow_space = 0,
            .max_int_arg_regs = 6,
            .callee_saved_fp_start = null,
        },
        .win64_x64 => .{
            .stack_align = 16,
            .shadow_space = 32,
            .max_int_arg_regs = 4,
            .callee_saved_fp_start = 6, // xmm6..xmm15
        },
        .aapcs64, .apple_arm64 => .{
            .stack_align = 16,
            .shadow_space = 0,
            .max_int_arg_regs = 8,
            .callee_saved_fp_start = 8, // d8..d15
        },
        .riscv64_lp64d => .{
            .stack_align = 16,
            .shadow_space = 0,
            .max_int_arg_regs = 8,
            .callee_saved_fp_start = 8, // fs0..fs11
        },
        .unsupported => .{
            .stack_align = 16,
            .shadow_space = 0,
            .max_int_arg_regs = 0,
            .callee_saved_fp_start = null,
        },
    };
}

/// Logical general-purpose registers used by the portable MacroAssembler.
/// Each backend maps these onto physical registers matching its ISA & ABI.
pub const Gpr = enum(u4) {
    // Caller-saved scratch / accumulator / shift-count registers
    r0 = 0, // primary return & scratch (x64: rax, arm64: x0)
    r1 = 1, // secondary scratch & shift count (x64: rcx, arm64: x1)
    r2 = 2, // third scratch & div-high (x64: rdx, arm64: x2)
    r3 = 3, // scratch (x64: rsi, arm64: x3)
    r4 = 4, // scratch (x64: rdi, arm64: x4)
    r5 = 5, // scratch / OSR hot i32 cache (x64: r8, arm64: x5)
    r6 = 6, // scratch (x64: r9, arm64: x6)
    r7 = 7, // scratch / obj-cache-0 (x64: r10, arm64: x9)
    r8 = 8, // scratch / obj-cache-1 (x64: r11, arm64: x10)

    // Callee-saved VM/JIT state registers (preserved across C helper calls)
    s0 = 9, // saved sp / hoisted ptr / promoted props base (x64: rbx, arm64: x19)
    s1 = 10, // JitRuntimeContext* / hoisted len (x64: rbp, arm64: x20)
    s2 = 11, // regs base pointer (x64: r12, arm64: x21)
    s3 = 12, // OsrContext* / regs_limit (x64: r13, arm64: x22)
    s4 = 13, // env / HEAP_BASE (x64: r14, arm64: x23)
    s5 = 14, // JSValue.BASE_TAG (x64: r15, arm64: x24)
    sp = 15, // native stack pointer (x64: rsp, arm64: sp)
};

// Semantic register aliases shared by WholeFn and OSR emitters.
pub const REG_RET = Gpr.r0;
pub const REG_SAVED_SP = Gpr.s0;
pub const REG_RT_CTX = Gpr.s1;
pub const REG_REGS = Gpr.s2;
pub const REG_CTX = Gpr.s3;
pub const REG_HEAP_BASE = Gpr.s4;
pub const REG_ENV = Gpr.s4;
pub const REG_BASE_TAG = Gpr.s5;

// Incoming C-ABI argument registers for the active host ABI (up to 4 register args on Win64, 6 on SysV).
// Arguments beyond `abiInfo(host_abi).max_int_arg_regs` (e.g. arg 4 on Win64) are loaded via `Masm.loadEntryArg`.
pub const ARG0: Gpr = entryArgGpr(host_abi, 0) orelse .r4;
pub const ARG1: Gpr = entryArgGpr(host_abi, 1) orelse .r3;
pub const ARG2: Gpr = entryArgGpr(host_abi, 2) orelse .r2;
pub const ARG3: Gpr = entryArgGpr(host_abi, 3) orelse .r1;
pub const ARG4: Gpr = entryArgGpr(host_abi, 4) orelse .r5;
pub const ARG5: Gpr = entryArgGpr(host_abi, 5) orelse .r6;

pub fn entryArgGpr(target_abi: TargetAbi, index: usize) ?Gpr {
    return switch (target_abi) {
        .sysv_x64 => switch (index) {
            0 => .r4, // rdi
            1 => .r3, // rsi
            2 => .r2, // rdx
            3 => .r1, // rcx
            4 => .r5, // r8
            5 => .r6, // r9
            else => null,
        },
        .win64_x64 => switch (index) {
            0 => .r1, // rcx
            1 => .r2, // rdx
            2 => .r5, // r8
            3 => .r6, // r9
            else => null,
        },
        .aapcs64, .apple_arm64, .riscv64_lp64d => switch (index) {
            0 => .r0,
            1 => .r1,
            2 => .r2,
            3 => .r3,
            4 => .r4,
            5 => .r5,
            6 => .r6,
            7 => .r7,
            else => null,
        },
        .unsupported => null,
    };
}

/// Logical 64-bit IEEE-754 floating-point register / slot.
/// - `fp0..fp3`: scratch/temporary FP registers (`xmm0..xmm3` on x64, `d0..d3` on arm64).
/// - `fp4..fp15`: 12 cached/promoted loop numeric slots (`xmm4..xmm15` on x64, `d8..d15` + `d16..d19` on arm64).
pub const Fpr = enum(u4) {
    fp0 = 0,
    fp1 = 1,
    fp2 = 2,
    fp3 = 3,
    fp4 = 4,
    fp5 = 5,
    fp6 = 6,
    fp7 = 7,
    fp8 = 8,
    fp9 = 9,
    fp10 = 10,
    fp11 = 11,
    fp12 = 12,
    fp13 = 13,
    fp14 = 14,
    fp15 = 15,

    pub const MAX_CACHED_SLOTS: usize = 12;

    pub inline fn cached(idx: usize) Fpr {
        std.debug.assert(idx < MAX_CACHED_SLOTS);
        return @fromBackingInt(@intCast(@as(u4, @intCast(4 + idx))));
    }
};

pub inline fn toX64Reg(r: Gpr) x64_asm.Reg {
    return switch (r) {
        .r0 => .rax,
        .r1 => .rcx,
        .r2 => .rdx,
        .r3 => .rsi,
        .r4 => .rdi,
        .r5 => .r8,
        .r6 => .r9,
        .r7 => .r10,
        .r8 => .r11,
        .s0 => .rbx,
        .s1 => .rbp,
        .s2 => .r12,
        .s3 => .r13,
        .s4 => .r14,
        .s5 => .r15,
        .sp => .rsp,
    };
}

pub inline fn toX64Xmm(f: Fpr) x64_asm.Xmm {
    return @fromBackingInt(@intCast(@backingInt(f)));
}

pub inline fn fromX64Xmm(x: x64_asm.Xmm) Fpr {
    return @fromBackingInt(@intCast(@backingInt(x)));
}

pub fn x64ArgReg(abi: TargetAbi, index: usize) ?x64_asm.Reg {
    return switch (abi) {
        .sysv_x64 => switch (index) {
            0 => .rdi,
            1 => .rsi,
            2 => .rdx,
            3 => .rcx,
            4 => .r8,
            5 => .r9,
            else => null,
        },
        .win64_x64 => switch (index) {
            0 => .rcx,
            1 => .rdx,
            2 => .r8,
            3 => .r9,
            else => null,
        },
        else => null,
    };
}

pub inline fn toA64Reg(r: Gpr) a64_asm.Reg {
    return switch (r) {
        .r0 => .x0,
        .r1 => .x1,
        .r2 => .x2,
        .r3 => .x3,
        .r4 => .x4,
        .r5 => .x5,
        .r6 => .x6,
        .r7 => .x9,
        .r8 => .x10,
        .s0 => .x19,
        .s1 => .x20,
        .s2 => .x21,
        .s3 => .x22,
        .s4 => .x23,
        .s5 => .x24,
        .sp => .sp,
    };
}

pub inline fn toA64VReg(f: Fpr) a64_asm.VReg {
    return @fromBackingInt(@intCast(@backingInt(f)));
}

pub fn a64ArgReg(index: usize) ?a64_asm.Reg {
    return switch (index) {
        0 => .x0,
        1 => .x1,
        2 => .x2,
        3 => .x3,
        4 => .x4,
        5 => .x5,
        6 => .x6,
        7 => .x7,
        else => null,
    };
}

pub inline fn toRV64Reg(r: Gpr) rv64_asm.Reg {
    return switch (r) {
        .r0 => .a0,
        .r1 => .a1,
        .r2 => .a2,
        .r3 => .a3,
        .r4 => .a4,
        .r5 => .a5,
        .r6 => .a6,
        .r7 => .a7,
        .r8 => .t0,
        .s0 => .s1,
        .s1 => .s2,
        .s2 => .s3,
        .s3 => .s4,
        .s4 => .s5,
        .s5 => .s6,
        .sp => .sp,
    };
}

pub inline fn toRV64FReg(f: Fpr) rv64_asm.FReg {
    return switch (f) {
        .fp0 => .fa0,
        .fp1 => .fa1,
        .fp2 => .fa2,
        .fp3 => .fa3,
        .fp4 => .fa4,
        .fp5 => .fa5,
        .fp6 => .fa6,
        .fp7 => .fa7,
        .fp8 => .fs0,
        .fp9 => .fs1,
        .fp10 => .fs2,
        .fp11 => .fs3,
        .fp12 => .fs4,
        .fp13 => .fs5,
        .fp14 => .fs6,
        .fp15 => .fs7,
    };
}

pub fn rv64ArgReg(index: usize) ?rv64_asm.Reg {
    return switch (index) {
        0 => .a0,
        1 => .a1,
        2 => .a2,
        3 => .a3,
        4 => .a4,
        5 => .a5,
        6 => .a6,
        7 => .a7,
        else => null,
    };
}

test "abi logical register mapping preserves x64, a64, and rv64 identities and ABI metadata" {
    try std.testing.expectEqual(x64_asm.Reg.rax, toX64Reg(.r0));
    try std.testing.expectEqual(x64_asm.Reg.r12, toX64Reg(REG_REGS));
    try std.testing.expectEqual(x64_asm.Reg.r15, toX64Reg(REG_BASE_TAG));
    try std.testing.expectEqual(x64_asm.Xmm.xmm4, toX64Xmm(Fpr.cached(0)));
    try std.testing.expectEqual(x64_asm.Xmm.xmm15, toX64Xmm(Fpr.cached(11)));
    try std.testing.expectEqual(a64_asm.Reg.x0, toA64Reg(.r0));
    try std.testing.expectEqual(a64_asm.Reg.x21, toA64Reg(REG_REGS));
    try std.testing.expectEqual(a64_asm.Reg.x24, toA64Reg(REG_BASE_TAG));
    try std.testing.expectEqual(a64_asm.VReg.d4, toA64VReg(Fpr.cached(0)));
    try std.testing.expectEqual(a64_asm.VReg.d15, toA64VReg(Fpr.cached(11)));
    try std.testing.expectEqual(rv64_asm.Reg.a0, toRV64Reg(.r0));
    try std.testing.expectEqual(rv64_asm.Reg.s3, toRV64Reg(REG_REGS));
    try std.testing.expectEqual(rv64_asm.Reg.s6, toRV64Reg(REG_BASE_TAG));
    try std.testing.expectEqual(rv64_asm.FReg.fa4, toRV64FReg(Fpr.cached(0)));
    try std.testing.expectEqual(rv64_asm.FReg.fs7, toRV64FReg(Fpr.cached(11)));
    try std.testing.expectEqual(@as(u8, 0), abiInfo(.sysv_x64).shadow_space);
    try std.testing.expectEqual(@as(u8, 32), abiInfo(.win64_x64).shadow_space);
    try std.testing.expectEqual(@as(u8, 8), abiInfo(.apple_arm64).max_int_arg_regs);
    try std.testing.expectEqual(@as(u8, 8), abiInfo(.riscv64_lp64d).max_int_arg_regs);
    try std.testing.expect(TargetAbi.sysv_x64.pushesReturnAddress());
    try std.testing.expect(!TargetAbi.aapcs64.pushesReturnAddress());
    try std.testing.expect(!TargetAbi.riscv64_lp64d.pushesReturnAddress());
}
