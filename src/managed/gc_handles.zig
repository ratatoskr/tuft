//! Runtimes' GC handles, which newer ones make pointers, by the `u32` handles callers get, less
//! one. 0 is a free slot. One runtime per process, so one table.

const std = @import("std");
const sys = @import("tuft_sys");

var lock: sys.sync.Mutex = .{};
var slots: std.ArrayList(usize) = .empty;

/// The `u32` for it, or null if there's no memory.
pub fn put(gc: usize) ?u32 {
    lock.lock();
    defer lock.unlock();
    const slot = for (slots.items, 0..) |s, i| {
        if (s == 0) break i;
    } else blk: {
        slots.append(std.heap.smp_allocator, 0) catch return null;
        break :blk slots.items.len - 1;
    };
    slots.items[slot] = gc;
    return @intCast(slot + 1);
}

/// 0 for a handle that isn't one.
pub fn get(handle: u32) usize {
    lock.lock();
    defer lock.unlock();
    return if (handle == 0 or handle > slots.items.len) 0 else slots.items[handle - 1];
}

/// Frees the slot, giving what was in it.
pub fn take(handle: u32) usize {
    lock.lock();
    defer lock.unlock();
    if (handle == 0 or handle > slots.items.len) return 0;
    const gc = slots.items[handle - 1];
    slots.items[handle - 1] = 0;
    return gc;
}

test "pointer handles get u32 slots, reused once freed" {
    // Past 32 bits where pointers are
    const big: usize = if (@sizeOf(usize) == 8) 0x2b9_ff7e_0d20 else 0xff7e_0d20;
    const a = put(big).?;
    const b = put(big + 0x10).?;
    try std.testing.expect(a != b);
    try std.testing.expectEqual(big, get(a));
    try std.testing.expectEqual(big, take(a));
    try std.testing.expectEqual(0, get(a));
    try std.testing.expectEqual(a, put(big + 0x20).?);
    try std.testing.expectEqual(0, get(0));
    try std.testing.expectEqual(0, get(999));
    _ = take(a);
    _ = take(b);
}
