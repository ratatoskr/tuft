//! x64 backend.

const std = @import("std");

const arch = @import("../root.zig");

pub const bits = 64;
pub const CpuContext = @import("cpu_context.zig").CpuContext;

pub const near_reaches_all = false;
/// ~2GB minus 64kb, so 64kb-granular allocations stay in `rel32` reach.
pub const near_range: usize = 0x7FFF_0000;

/// `rel32` from `next_ip` to `target`, if it fits.
pub fn reach(next_ip: usize, target: usize) ?i32 {
    const diff: i128 = @as(i128, target) - @as(i128, next_ip);
    if (diff >= std.math.minInt(i32) and diff <= std.math.maxInt(i32)) return @intCast(diff);
    return null;
}

pub const abs_jmp_len = 14;
pub const max_jmp_len = abs_jmp_len;

/// `jmp [rip+0]` then abs64
pub fn encodeAbsJmp(to: usize) [14]u8 {
    var out: [14]u8 = .{ 0xFF, 0x25, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    std.mem.writeInt(u64, out[6..14], to, .little);
    return out;
}

/// `call [rip+2]`, `jmp +8`, abs64
pub fn encodeAbsCall(to: usize) [16]u8 {
    var out: [16]u8 = .{ 0xFF, 0x15, 0x02, 0, 0, 0, 0xEB, 0x08, 0, 0, 0, 0, 0, 0, 0, 0 };
    std.mem.writeInt(u64, out[8..16], to, .little);
    return out;
}

/// Inverted jcc over an absolute jump
pub fn encodeAbsJcc(cc: u8, to: usize) [16]u8 {
    var out: [16]u8 = undefined;
    out[0] = 0x70 | (cc ^ 1);
    out[1] = 0x0E;
    out[2..16].* = encodeAbsJmp(to);
    return out;
}

/// `jmp [cell_addr]` that keeps RAX and RSP intact.
pub fn encodeIndirectJmp(cell_addr: usize) [19]u8 {
    var out: [19]u8 = .{ 0x50, 0x48, 0xB8, 0, 0, 0, 0, 0, 0, 0, 0, 0x48, 0x8B, 0x00, 0x48, 0x87, 0x04, 0x24, 0xC3 };
    std.mem.writeInt(u64, out[3..11], cell_addr, .little);
    return out;
}

/// `call [cell_addr]` that keeps RAX and RSP intact.
pub fn encodeIndirectCall(cell_addr: usize) [26]u8 {
    var out: [26]u8 = undefined;
    out[0..7].* = .{ 0xE8, 0x02, 0, 0, 0, 0xEB, 0x13 };
    out[7..26].* = encodeIndirectJmp(cell_addr);
    return out;
}

/// Room for the fn stub, its slots and its unwind info.
pub const fn_stub_size = 320;
/// Stack args a fn stub passes on, past the four in registers.
pub const fn_stub_stack_slots = 28;

// Calls the detour on a copy of the stack args, keeping every volatile register but RAX and XMM0
comptime {
    asm (
        \\.text
        \\.intel_syntax noprefix
        \\.global tuft_x64_fn_start
        \\.global tuft_x64_fn_slots
        \\.global tuft_x64_fn_end
        \\tuft_x64_fn_start:
        \\push rbp
        \\mov rbp, rsp
        \\push rcx; push rdx; push r8; push r9; push r10; push r11
        \\sub rsp, 96
        \\movdqu [rsp + 16], xmm1; movdqu [rsp + 32], xmm2
        \\movdqu [rsp + 48], xmm3; movdqu [rsp + 64], xmm4
        \\movdqu [rsp + 80], xmm5
        \\lea r11, [rip + tuft_x64_fn_slots]
        \\mov r10, [r11 + 16]
        \\mov r10, qword ptr gs:[r10]
        \\add r10, [r11 + 24]
        \\mov r10, [r10]
        \\add r10, [r11 + 32]
        \\mov r11, [r11]
        \\mov [r10], r11
        \\mov r11, [rbp + 8]
        \\mov [r10 + 8], r11
        // Shadow space and `fn_stub_stack_slots`, keeping RSP 16-byte aligned
        \\sub rsp, 256
        // As many stack args as it takes, and there's stack above them
        \\mov r10, qword ptr gs:[8]
        \\lea r11, [rbp + 48]
        \\xor eax, eax
        \\sub r10, r11
        \\jbe .Ltuft_x64_fn_call
        \\shr r10, 3
        \\cmp r10, [rip + tuft_x64_fn_slots + 40]
        \\jbe .Ltuft_x64_fn_copy
        \\mov r10, [rip + tuft_x64_fn_slots + 40]
        \\.Ltuft_x64_fn_copy:
        \\cmp rax, r10
        \\jae .Ltuft_x64_fn_call
        \\mov r11, [rbp + 48 + rax * 8]
        \\mov [rsp + 32 + rax * 8], r11
        \\inc rax
        \\jmp .Ltuft_x64_fn_copy
        \\.Ltuft_x64_fn_call:
        \\call qword ptr [rip + tuft_x64_fn_slots + 8]
        \\lea rsp, [rbp - 144]
        \\movdqu xmm1, [rsp + 16]; movdqu xmm2, [rsp + 32]
        \\movdqu xmm3, [rsp + 48]; movdqu xmm4, [rsp + 64]
        \\movdqu xmm5, [rsp + 80]
        \\add rsp, 96
        \\pop r11; pop r10; pop r9; pop r8; pop rdx; pop rcx
        \\pop rbp
        \\ret
        \\.p2align 3
        \\tuft_x64_fn_slots:
        \\.quad 0                   // value
        \\.quad 0                   // entry
        \\.quad 0                   // TLS array's offset in the TEB
        \\.quad 0                   // index * 8
        \\.quad 0                   // offset
        \\.quad 0                   // stack args
        \\tuft_x64_fn_end:
        \\.att_syntax prefix
    );
}

extern const tuft_x64_fn_start: anyopaque;
extern const tuft_x64_fn_slots: anyopaque;
extern const tuft_x64_fn_end: anyopaque;

const RuntimeFunction = extern struct { begin: u32, end: u32, unwind: u32 };

extern "kernel32" fn RtlAddFunctionTable(table: [*]RuntimeFunction, count: u32, base: u64) callconv(.winapi) u8;
extern "kernel32" fn RtlDeleteFunctionTable(table: [*]RuntimeFunction) callconv(.winapi) u8;

/// `push rbp; mov rbp, rsp`, so the frame's found from RBP.
const fn_unwind_info = [8]u8{ 0x01, 0x04, 0x02, 0x05, 0x04, 0x03, 0x01, 0x50 };

/// Where the slots, unwind info and its table go in a stub. The code ends at the slots.
fn fnStubLayout() struct { slots: usize, unwind: usize, table: usize } {
    const start = @intFromPtr(&tuft_x64_fn_start);
    const unwind = std.mem.alignForward(usize, @intFromPtr(&tuft_x64_fn_end) - start, 4);
    return .{ .slots = @intFromPtr(&tuft_x64_fn_slots) - start, .unwind = unwind, .table = unwind + fn_unwind_info.len };
}

/// Stores `value` and the caller's return address in the thread-locals, then calls `entry` keeping
/// the volatile registers. `dest` must be where it runs; `releaseFnStub` before it's freed.
pub fn writeFnStub(dest: *[fn_stub_size]u8, value: usize, tls: arch.TlsSlot, entry: usize, stack_slots: u32) void {
    std.debug.assert(tls.segment == .gs);
    const l = fnStubLayout();
    std.debug.assert(l.table + @sizeOf(RuntimeFunction) <= fn_stub_size);
    const template: [*]const u8 = @ptrCast(&tuft_x64_fn_start);
    @memcpy(dest[0..l.unwind], template[0..l.unwind]);
    const slots = dest[l.slots..];
    std.mem.writeInt(u64, slots[0..8], value, .little);
    std.mem.writeInt(u64, slots[8..16], entry, .little);
    std.mem.writeInt(u64, slots[16..24], tls.array_offset, .little);
    std.mem.writeInt(u64, slots[24..32], tls.index * 8, .little);
    std.mem.writeInt(u64, slots[32..40], tls.offset, .little);
    std.mem.writeInt(u64, slots[40..48], @min(stack_slots, fn_stub_stack_slots), .little);
    dest[l.unwind..][0..fn_unwind_info.len].* = fn_unwind_info;
    const table: *RuntimeFunction = @ptrCast(@alignCast(&dest[l.table]));
    table.* = .{ .begin = 0, .end = @intCast(l.slots), .unwind = @intCast(l.unwind) };
    _ = RtlAddFunctionTable(@ptrCast(table), 1, @intFromPtr(dest));
}

/// Takes the stub's unwind info back out, before its memory goes.
pub fn releaseFnStub(dest: *[fn_stub_size]u8) void {
    const l = fnStubLayout();
    _ = RtlDeleteFunctionTable(@ptrCast(@alignCast(&dest[l.table])));
}

// Module-level asm so it's always emitted. `writeMidStub` copies it
comptime {
    asm (
        \\.text
        \\.intel_syntax noprefix
        \\.global tuft_x64_mid_start
        \\.global tuft_x64_mid_slots
        \\.global tuft_x64_mid_end
        \\tuft_x64_mid_start:
        \\sub rsp, 8
        \\pushfq
        \\push rax; push rcx; push rdx; push rbx
        \\push rsp; push rbp; push rsi; push rdi
        \\push r8;  push r9;  push r10; push r11
        \\push r12; push r13; push r14; push r15
        \\sub rsp, 256
        \\movdqu [rsp + 0], xmm0;   movdqu [rsp + 16], xmm1
        \\movdqu [rsp + 32], xmm2;  movdqu [rsp + 48], xmm3
        \\movdqu [rsp + 64], xmm4;  movdqu [rsp + 80], xmm5
        \\movdqu [rsp + 96], xmm6;  movdqu [rsp + 112], xmm7
        \\movdqu [rsp + 128], xmm8; movdqu [rsp + 144], xmm9
        \\movdqu [rsp + 160], xmm10;movdqu [rsp + 176], xmm11
        \\movdqu [rsp + 192], xmm12;movdqu [rsp + 208], xmm13
        \\movdqu [rsp + 224], xmm14;movdqu [rsp + 240], xmm15

        // Saved RSP was taken after `sub rsp, 8` and 5 pushes, so fix it up
        \\add qword ptr [rsp + 344], 48
        \\mov rbp, rsp
        \\and rsp, -16
        \\sub rsp, 32
        \\lea rax, [rip + tuft_x64_mid_slots]
        \\mov rcx, [rax]            // context
        \\mov rdx, rbp              // cpu
        \\call [rax + 8]            // router
        \\mov rsp, rbp
        // The router gives back where to go, `rip` or the trampoline. It goes in `rip`'s slot for the `ret`
        \\mov [rsp + 392], rax
        \\movdqu xmm0, [rsp + 0];   movdqu xmm1, [rsp + 16]
        \\movdqu xmm2, [rsp + 32];  movdqu xmm3, [rsp + 48]
        \\movdqu xmm4, [rsp + 64];  movdqu xmm5, [rsp + 80]
        \\movdqu xmm6, [rsp + 96];  movdqu xmm7, [rsp + 112]
        \\movdqu xmm8, [rsp + 128]; movdqu xmm9, [rsp + 144]
        \\movdqu xmm10, [rsp + 160];movdqu xmm11, [rsp + 176]
        \\movdqu xmm12, [rsp + 192];movdqu xmm13, [rsp + 208]
        \\movdqu xmm14, [rsp + 224];movdqu xmm15, [rsp + 240]
        \\add rsp, 256
        \\pop r15; pop r14; pop r13; pop r12
        \\pop r11; pop r10; pop r9;  pop r8
        \\pop rdi; pop rsi; pop rbp; add rsp, 8
        \\pop rbx; pop rdx; pop rcx; pop rax
        \\popfq
        \\ret
        \\.p2align 3
        \\tuft_x64_mid_slots:
        \\.quad 0                   // context
        \\.quad 0                   // router
        \\tuft_x64_mid_end:
        \\.att_syntax prefix
    );
}

extern const tuft_x64_mid_start: anyopaque;
extern const tuft_x64_mid_slots: anyopaque;
extern const tuft_x64_mid_end: anyopaque;

pub fn midStubSize() usize {
    return @intFromPtr(&tuft_x64_mid_end) - @intFromPtr(&tuft_x64_mid_start);
}

pub fn writeMidStub(dest: []u8, context: usize, router: usize) void {
    const size = midStubSize();
    const template: [*]const u8 = @ptrCast(&tuft_x64_mid_start);
    @memcpy(dest[0..size], template[0..size]);
    const slots = @intFromPtr(&tuft_x64_mid_slots) - @intFromPtr(&tuft_x64_mid_start);
    std.mem.writeInt(u64, dest[slots..][0..8], context, .little);
    std.mem.writeInt(u64, dest[slots + 8 ..][0..8], router, .little);
}

/// For the arch tests.
pub const tests = struct {
    pub const changed_arg = 41;

    // Module-level asm, since a naked fn called through a known pointer gets inlined
    comptime {
        asm (
            \\.text
            \\.intel_syntax noprefix
            \\.global tuft_x64_test_trash
            \\.global tuft_x64_test_marked
            \\tuft_x64_test_trash:
            \\mov rcx, -1; mov rdx, -1; mov r8, -1; mov r9, -1; mov r10, -1; mov r11, -1
            \\pcmpeqd xmm1, xmm1; pcmpeqd xmm2, xmm2; pcmpeqd xmm3, xmm3
            \\pcmpeqd xmm4, xmm4; pcmpeqd xmm5, xmm5
            \\mov eax, 7
            \\ret
            \\tuft_x64_test_marked:
            \\push rbx
            \\mov rax, rcx
            \\mov ebx, 0x21; movq xmm1, rbx; inc ebx; movq xmm2, rbx; inc ebx; movq xmm3, rbx
            \\inc ebx; movq xmm4, rbx; inc ebx; movq xmm5, rbx
            \\mov ecx, 0x11; mov edx, 0x12; mov r8d, 0x13; mov r9d, 0x14; mov r10d, 0x15; mov r11d, 0x16
            \\sub rsp, 32
            \\call rax
            \\add rsp, 32
            \\xor eax, eax
            \\cmp rcx, 0x11; setne bl; movzx ebx, bl; or eax, ebx
            \\cmp rdx, 0x12; setne bl; movzx ebx, bl; shl ebx, 1; or eax, ebx
            \\cmp r8, 0x13; setne bl; movzx ebx, bl; shl ebx, 2; or eax, ebx
            \\cmp r9, 0x14; setne bl; movzx ebx, bl; shl ebx, 3; or eax, ebx
            \\cmp r10, 0x15; setne bl; movzx ebx, bl; shl ebx, 4; or eax, ebx
            \\cmp r11, 0x16; setne bl; movzx ebx, bl; shl ebx, 5; or eax, ebx
            \\movq rcx, xmm1; cmp rcx, 0x21; setne bl; movzx ebx, bl; shl ebx, 6; or eax, ebx
            \\movq rcx, xmm2; cmp rcx, 0x22; setne bl; movzx ebx, bl; shl ebx, 7; or eax, ebx
            \\movq rcx, xmm3; cmp rcx, 0x23; setne bl; movzx ebx, bl; shl ebx, 8; or eax, ebx
            \\movq rcx, xmm4; cmp rcx, 0x24; setne bl; movzx ebx, bl; shl ebx, 9; or eax, ebx
            \\movq rcx, xmm5; cmp rcx, 0x25; setne bl; movzx ebx, bl; shl ebx, 10; or eax, ebx
            \\pop rbx
            \\ret
            \\.att_syntax prefix
        );
    }

    extern fn tuft_x64_test_trash() callconv(.c) void;
    extern fn tuft_x64_test_marked(f: usize) callconv(.c) u32;

    /// A detour that trashes every volatile register, giving 7.
    pub const trashVolatiles = tuft_x64_test_trash;

    /// A bit for each volatile register calling `f` didn't keep.
    pub fn changedAcross(f: usize) u32 {
        return tuft_x64_test_marked(f);
    }

    extern "kernel32" fn RtlLookupFunctionEntry(pc: u64, base: *u64, history: ?*anyopaque) callconv(.winapi) ?*anyopaque;

    /// Return addresses up the stack, unwound the way exception dispatch does it.
    pub noinline fn backtrace(frames: []usize) []usize {
        const w = std.os.windows;
        var ctx: w.CONTEXT = undefined;
        w.ntdll.RtlCaptureContext(&ctx);
        var history = std.mem.zeroes(w.UNWIND_HISTORY_TABLE);
        var n: usize = 0;
        while (n < frames.len) {
            const regs = ctx.getRegs();
            var base: usize = 0;
            if (w.ntdll.RtlLookupFunctionEntry(regs.ip, &base, &history)) |f| {
                var data: ?*anyopaque = null;
                var frame: usize = 0;
                _ = w.ntdll.RtlVirtualUnwind(w.UNW_FLAG_NHANDLER, base, regs.ip, f, &ctx, &data, &frame, null);
            } else {
                ctx.setIp(@as(*const usize, @ptrFromInt(regs.sp)).*);
                ctx.setSp(regs.sp + 8);
            }
            const ip = ctx.getRegs().ip;
            if (ip == 0) break;
            frames[n] = ip;
            n += 1;
        }
        return frames[0..n];
    }

    /// Whether unwinding finds the code at `pc`.
    pub fn unwindsAt(pc: usize) bool {
        var base: u64 = 0;
        return RtlLookupFunctionEntry(pc, &base, null) != null;
    }

    pub noinline fn returnFirstArg(a: u64) callconv(.c) u64 {
        var x = a;
        asm volatile (""
            : [x] "+r" (x),
        );
        return x;
    }

    pub fn firstArg(cpu: *const CpuContext) usize {
        return cpu.rcx;
    }

    pub fn changeFirstArg(cpu: *CpuContext) void {
        cpu.rcx = changed_arg;
    }
};
