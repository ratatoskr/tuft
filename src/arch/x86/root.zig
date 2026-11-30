//! x86 backend. WoW64 on Windows 10/11, so SSE2 and `cmpxchg8b` exist.

const std = @import("std");

const arch = @import("../root.zig");

pub const bits = 32;
pub const CpuContext = @import("cpu_context.zig").CpuContext;

/// `rel32` wraps, so it reaches everywhere.
pub const near_reaches_all = true;
pub const near_range: usize = std.math.maxInt(usize);

pub fn reach(next_ip: usize, target: usize) ?i32 {
    return @bitCast(target -% next_ip);
}

pub const abs_jmp_len = 6;
pub const max_jmp_len = abs_jmp_len;

/// `push to`, `ret`
pub fn encodeAbsJmp(to: usize) [6]u8 {
    var out: [6]u8 = .{ 0x68, 0, 0, 0, 0, 0xC3 };
    std.mem.writeInt(u32, out[1..5], to, .little);
    return out;
}

/// Room for the fn stub and its slots.
pub const fn_stub_size = 320;
/// Stack arg bytes a fn stub passes on, in dwords.
pub const fn_stub_stack_slots = 32;

// Calls the detour on a copy of the stack args, keeping every volatile register but EAX and EDX
comptime {
    asm (
        \\.text
        \\.intel_syntax noprefix
        \\.global _tuft_x86_fn_start
        \\.global _tuft_x86_fn_slots
        \\.global _tuft_x86_fn_end
        \\_tuft_x86_fn_start:
        \\push ebp
        \\mov ebp, esp
        \\push ecx                  // [ebp - 4]
        \\push edx                  // [ebp - 8]
        \\push eax                  // [ebp - 12], the entry
        \\push eax                  // [ebp - 16], ESP before the call
        \\sub esp, 128
        \\movdqu [esp + 0], xmm0;   movdqu [esp + 16], xmm1
        \\movdqu [esp + 32], xmm2;  movdqu [esp + 48], xmm3
        \\movdqu [esp + 64], xmm4;  movdqu [esp + 80], xmm5
        \\movdqu [esp + 96], xmm6;  movdqu [esp + 112], xmm7
        \\call .Ltuft_x86_fn_pc
        \\.Ltuft_x86_fn_pc:
        \\pop eax
        \\.att_syntax prefix
        \\leal (_tuft_x86_fn_slots - .Ltuft_x86_fn_pc)(%eax), %eax
        \\.intel_syntax noprefix
        \\mov ecx, [eax + 8]
        \\mov ecx, dword ptr fs:[ecx]
        \\add ecx, [eax + 12]
        \\mov ecx, [ecx]
        \\add ecx, [eax + 16]
        \\mov edx, [eax]
        \\mov [ecx], edx
        \\mov edx, [ebp + 4]
        \\mov [ecx + 4], edx
        \\mov edx, [eax + 4]
        \\mov [ebp - 12], edx
        // As many stack args as it takes, and there's stack above them, pushed last first
        \\mov ecx, dword ptr fs:[4]
        \\lea edx, [ebp + 8]
        \\sub ecx, edx
        \\ja .Ltuft_x86_fn_some
        \\xor ecx, ecx
        \\.Ltuft_x86_fn_some:
        \\shr ecx, 2
        \\cmp ecx, [eax + 20]
        \\jbe .Ltuft_x86_fn_copy
        \\mov ecx, [eax + 20]
        \\.Ltuft_x86_fn_copy:
        \\test ecx, ecx
        \\jz .Ltuft_x86_fn_call
        \\push dword ptr [ebp + 4 + ecx * 4]
        \\dec ecx
        \\jmp .Ltuft_x86_fn_copy
        \\.Ltuft_x86_fn_call:
        \\mov [ebp - 16], esp
        \\mov ecx, [ebp - 4]
        \\mov edx, [ebp - 8]
        \\call dword ptr [ebp - 12]
        // ECX is what the detour popped. The frame moves up that much, top down, so `ret` pops it too
        \\mov ecx, esp
        \\sub ecx, [ebp - 16]
        \\movdqu xmm0, [ebp - 144]; movdqu xmm1, [ebp - 128]
        \\movdqu xmm2, [ebp - 112]; movdqu xmm3, [ebp - 96]
        \\movdqu xmm4, [ebp - 80];  movdqu xmm5, [ebp - 64]
        \\movdqu xmm6, [ebp - 48];  movdqu xmm7, [ebp - 32]
        \\mov [ebp - 12], edx
        \\mov edx, [ebp + 4]
        \\mov [ebp + ecx + 4], edx
        \\mov edx, [ebp]
        \\mov [ebp + ecx], edx
        \\mov edx, [ebp - 4]
        \\mov [ebp + ecx - 4], edx
        \\mov edx, [ebp - 12]
        \\mov [ebp + ecx - 8], edx
        \\lea esp, [ebp + ecx - 8]
        \\pop edx
        \\pop ecx
        \\pop ebp
        \\ret
        \\.p2align 2
        \\_tuft_x86_fn_slots:
        \\.long 0                   // value
        \\.long 0                   // entry
        \\.long 0                   // TLS array's offset in the TEB
        \\.long 0                   // index * 4
        \\.long 0                   // offset
        \\.long 0                   // stack args
        \\_tuft_x86_fn_end:
        \\.att_syntax prefix
    );
}

extern const tuft_x86_fn_start: anyopaque;
extern const tuft_x86_fn_slots: anyopaque;
extern const tuft_x86_fn_end: anyopaque;

/// Stores `value` and the caller's return address in the thread-locals, then calls `entry` keeping
/// the volatile registers. `dest` must be where it runs.
pub fn writeFnStub(dest: *[fn_stub_size]u8, value: usize, tls: arch.TlsSlot, entry: usize, stack_slots: u32) void {
    std.debug.assert(tls.segment == .fs);
    const start = @intFromPtr(&tuft_x86_fn_start);
    const size = @intFromPtr(&tuft_x86_fn_end) - start;
    std.debug.assert(size <= fn_stub_size);
    const template: [*]const u8 = @ptrCast(&tuft_x86_fn_start);
    @memcpy(dest[0..size], template[0..size]);
    const slots = dest[@intFromPtr(&tuft_x86_fn_slots) - start ..];
    std.mem.writeInt(u32, slots[0..4], value, .little);
    std.mem.writeInt(u32, slots[4..8], entry, .little);
    std.mem.writeInt(u32, slots[8..12], tls.array_offset, .little);
    std.mem.writeInt(u32, slots[12..16], tls.index * 4, .little);
    std.mem.writeInt(u32, slots[16..20], tls.offset, .little);
    std.mem.writeInt(u32, slots[20..24], @min(stack_slots, fn_stub_stack_slots), .little);
}

/// Nothing to take back on x86, whose unwinding doesn't walk frames.
pub fn releaseFnStub(_: *[fn_stub_size]u8) void {}

// No EIP-relative addressing, so the mid stub finds its slots with call/pop

// x86 COFF adds a leading underscore
comptime {
    asm (
        \\.text
        \\.intel_syntax noprefix
        \\.global _tuft_x86_mid_start
        \\.global _tuft_x86_mid_slots
        \\.global _tuft_x86_mid_end
        \\_tuft_x86_mid_start:
        \\sub esp, 4
        \\pushfd
        \\pushad
        \\sub esp, 128
        \\movdqu [esp + 0], xmm0;   movdqu [esp + 16], xmm1
        \\movdqu [esp + 32], xmm2;  movdqu [esp + 48], xmm3
        \\movdqu [esp + 64], xmm4;  movdqu [esp + 80], xmm5
        \\movdqu [esp + 96], xmm6;  movdqu [esp + 112], xmm7

        // pushad's ESP was taken after `sub esp, 4` and pushfd, so fix it up
        \\add dword ptr [esp + 140], 8
        \\mov ebp, esp
        \\and esp, -16
        \\call .Ltuft_x86_mid_pc
        \\.Ltuft_x86_mid_pc:
        \\pop eax
        \\push ebp                  // cpu
        // Intel syntax won't take a label difference in a memory operand
        \\.att_syntax prefix
        \\pushl (_tuft_x86_mid_slots - .Ltuft_x86_mid_pc)(%eax)       // context
        \\calll *(_tuft_x86_mid_slots - .Ltuft_x86_mid_pc + 4)(%eax)  // router
        \\.intel_syntax noprefix
        \\mov esp, ebp
        // The router gives back where to go, `eip` or the trampoline. It goes in `eip`'s slot for the `ret`
        \\mov [esp + 164], eax
        \\movdqu xmm0, [esp + 0];   movdqu xmm1, [esp + 16]
        \\movdqu xmm2, [esp + 32];  movdqu xmm3, [esp + 48]
        \\movdqu xmm4, [esp + 64];  movdqu xmm5, [esp + 80]
        \\movdqu xmm6, [esp + 96];  movdqu xmm7, [esp + 112]
        \\add esp, 128

        // popad skips the saved ESP
        \\popad
        \\popfd
        \\ret
        \\.p2align 2
        \\_tuft_x86_mid_slots:
        \\.long 0                   // context
        \\.long 0                   // router
        \\_tuft_x86_mid_end:
        \\.att_syntax prefix
    );
}

extern const tuft_x86_mid_start: anyopaque;
extern const tuft_x86_mid_slots: anyopaque;
extern const tuft_x86_mid_end: anyopaque;

pub fn midStubSize() usize {
    return @intFromPtr(&tuft_x86_mid_end) - @intFromPtr(&tuft_x86_mid_start);
}

pub fn writeMidStub(dest: []u8, context: usize, router: usize) void {
    const size = midStubSize();
    const template: [*]const u8 = @ptrCast(&tuft_x86_mid_start);
    @memcpy(dest[0..size], template[0..size]);
    const slots = @intFromPtr(&tuft_x86_mid_slots) - @intFromPtr(&tuft_x86_mid_start);
    std.mem.writeInt(u32, dest[slots..][0..4], context, .little);
    std.mem.writeInt(u32, dest[slots + 4 ..][0..4], router, .little);
}

/// For the arch tests.
pub const tests = struct {
    pub const changed_arg = 41;

    // Module-level asm, since a naked fn called through a known pointer gets inlined
    comptime {
        asm (
            \\.text
            \\.intel_syntax noprefix
            \\.global _tuft_x86_test_trash
            \\.global _tuft_x86_test_marked
            \\.global _tuft_x86_test_drift
            \\_tuft_x86_test_trash:
            \\mov ecx, -1; mov edx, -1
            \\pcmpeqd xmm0, xmm0; pcmpeqd xmm1, xmm1; pcmpeqd xmm2, xmm2; pcmpeqd xmm3, xmm3
            \\pcmpeqd xmm4, xmm4; pcmpeqd xmm5, xmm5; pcmpeqd xmm6, xmm6; pcmpeqd xmm7, xmm7
            \\mov eax, 7
            \\ret
            \\_tuft_x86_test_marked:
            \\push ebx
            \\mov eax, [esp + 8]
            \\mov ebx, 0x20
            \\movd xmm0, ebx; inc ebx; movd xmm1, ebx; inc ebx; movd xmm2, ebx; inc ebx; movd xmm3, ebx
            \\inc ebx; movd xmm4, ebx; inc ebx; movd xmm5, ebx; inc ebx; movd xmm6, ebx; inc ebx; movd xmm7, ebx
            \\mov ecx, 0x11
            \\call eax
            \\xor eax, eax
            \\cmp ecx, 0x11; setne bl; movzx ebx, bl; or eax, ebx
            \\movd ecx, xmm0; cmp ecx, 0x20; setne bl; movzx ebx, bl; shl ebx, 1; or eax, ebx
            \\movd ecx, xmm1; cmp ecx, 0x21; setne bl; movzx ebx, bl; shl ebx, 2; or eax, ebx
            \\movd ecx, xmm2; cmp ecx, 0x22; setne bl; movzx ebx, bl; shl ebx, 3; or eax, ebx
            \\movd ecx, xmm3; cmp ecx, 0x23; setne bl; movzx ebx, bl; shl ebx, 4; or eax, ebx
            \\movd ecx, xmm4; cmp ecx, 0x24; setne bl; movzx ebx, bl; shl ebx, 5; or eax, ebx
            \\movd ecx, xmm5; cmp ecx, 0x25; setne bl; movzx ebx, bl; shl ebx, 6; or eax, ebx
            \\movd ecx, xmm6; cmp ecx, 0x26; setne bl; movzx ebx, bl; shl ebx, 7; or eax, ebx
            \\movd ecx, xmm7; cmp ecx, 0x27; setne bl; movzx ebx, bl; shl ebx, 8; or eax, ebx
            \\pop ebx
            \\ret
            \\_tuft_x86_test_drift:
            \\push ebx
            \\push esi
            \\mov eax, [esp + 12]
            \\mov esi, esp
            \\push 3; push 2; push 1
            \\call eax
            \\mov eax, esp
            \\sub eax, esi
            \\mov esp, esi
            \\pop esi
            \\pop ebx
            \\ret
            \\.att_syntax prefix
        );
    }

    extern fn tuft_x86_test_trash() callconv(.c) void;
    extern fn tuft_x86_test_marked(f: usize) callconv(.c) u32;
    extern fn tuft_x86_test_drift(f: usize) callconv(.c) i32;

    /// A detour that trashes every volatile register, giving 7.
    pub const trashVolatiles = tuft_x86_test_trash;

    /// A bit for each of ECX and XMM0-7 calling `f` didn't keep.
    pub fn changedAcross(f: usize) u32 {
        return tuft_x86_test_marked(f);
    }

    /// How far ESP moves over pushing three args and calling stdcall `f`, which pops them.
    pub fn espDrift(f: usize) i32 {
        return tuft_x86_test_drift(f);
    }

    pub noinline fn returnFirstArg(a: u32) callconv(.c) u32 {
        var x = a;
        asm volatile (""
            : [x] "+r" (x),
        );
        return x;
    }

    /// cdecl's first arg is just above the return address.
    pub fn firstArg(cpu: *const CpuContext) usize {
        return @as(*const u32, @ptrFromInt(cpu.esp + 4)).*;
    }

    pub fn changeFirstArg(cpu: *CpuContext) void {
        const arg: *u32 = @ptrFromInt(cpu.esp + 4);
        arg.* = changed_arg;
    }
};
