//! Each distinct string kept once and shared by whoever holds it, gone once the last lets go. Any thread.
//! `StringPool` instead, when what holds them is copied as bytes, since a copy here has to be retained.

const std = @import("std");
const SpinLock = @import("tuft_arch").atomic.SpinLock;

const SharedPool = @This();

gpa: std.mem.Allocator,
locked: SpinLock = .{},
/// By its text, which the entry owns.
entries: std.StringHashMapUnmanaged(*Entry) = .empty,

const Entry = struct {
    /// Under `locked`, so finding one and letting the last go can't cross.
    holders: u32,
    text: [:0]u8,
};

/// One held string. Empty holds nothing. A copy is only another holder once `retain`ed.
pub const Shared = struct {
    entry: ?*Entry = null,

    pub fn get(s: Shared) [:0]const u8 {
        return if (s.entry) |e| e.text else "";
    }
};

pub fn init(gpa: std.mem.Allocator) SharedPool {
    return .{ .gpa = gpa };
}

/// Everything, held or not.
pub fn deinit(p: *SharedPool) void {
    var it = p.entries.valueIterator();
    while (it.next()) |e| p.free(e.*);
    p.entries.deinit(p.gpa);
    p.* = undefined;
}

/// `text`, held. Made the first time, found after.
pub fn acquire(p: *SharedPool, text: []const u8) error{OutOfMemory}!Shared {
    if (text.len == 0) return .{};
    p.lock();
    defer p.unlock();
    const gop = try p.entries.getOrPut(p.gpa, text);
    if (gop.found_existing) {
        gop.value_ptr.*.holders += 1;
        return .{ .entry = gop.value_ptr.* };
    }
    errdefer _ = p.entries.remove(text);
    const e = try p.gpa.create(Entry);
    errdefer p.gpa.destroy(e);
    e.* = .{ .holders = 1, .text = try p.gpa.dupeSentinel(u8, text, 0) };
    gop.key_ptr.* = e.text;
    gop.value_ptr.* = e;
    return .{ .entry = e };
}

/// Another holder of `s`.
pub fn retain(p: *SharedPool, s: Shared) Shared {
    const e = s.entry orelse return s;
    p.lock();
    defer p.unlock();
    e.holders += 1;
    return s;
}

pub fn release(p: *SharedPool, s: Shared) void {
    const e = s.entry orelse return;
    p.lock();
    defer p.unlock();
    e.holders -= 1;
    if (e.holders > 0) return;
    _ = p.entries.remove(e.text);
    p.free(e);
}

/// How many distinct strings are held.
pub fn count(p: *SharedPool) usize {
    p.lock();
    defer p.unlock();
    return p.entries.count();
}

fn free(p: *SharedPool, e: *Entry) void {
    p.gpa.free(e.text);
    p.gpa.destroy(e);
}

fn lock(p: *SharedPool) void {
    p.locked.lock();
}

fn unlock(p: *SharedPool) void {
    p.locked.unlock();
}

const testing = std.testing;

test "kept once while held, gone with the last holder" {
    var p: SharedPool = .init(testing.allocator);
    defer p.deinit();
    const a = try p.acquire("kai");
    const b = try p.acquire("kai");
    try testing.expectEqual(a.entry, b.entry);
    try testing.expectEqualStrings("kai", a.get());
    const c = p.retain(a);
    p.release(a);
    p.release(b);
    try testing.expectEqual(1, p.count());
    p.release(c);
    try testing.expectEqual(0, p.count());
    // Empty holds nothing
    const none = try p.acquire("");
    try testing.expectEqualStrings("", none.get());
    p.release(none);
}
