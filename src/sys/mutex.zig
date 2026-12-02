//! A FIFO lock handed straight to the longest waiter, so nobody cuts in. Any thread can unlock it.
//! Threads wait with `lock`; anything else, like a task, brings a `Waiter` to `lockOr`.

const Mutex = @This();

const std = @import("std");
const atomic = @import("tuft_arch").atomic;
const SpinLock = atomic.SpinLock;

const Signal = @import("win/root.zig").sync.Signal;

held: atomic.Value(bool) = .init(false),
/// Under `guard`. Only waiters while `held`, so letting go always has someone to hand it to or not.
head: ?*Waiter = null,
tail: ?*Waiter = null,
guard: SpinLock = .{},

/// Something waiting in line, like a thread or task.
pub const Waiter = struct {
    /// Called on its turn, from the thread that let go. Keep it short.
    wake: *const fn (w: *Waiter) void,
    next: ?*Waiter = null,
};

/// A thread's own `Waiter`. `wait` blocks till it's woken.
pub const ThreadWaiter = struct {
    waiter: Waiter = .{ .wake = wake },
    signal: Signal = .{},

    pub fn wait(self: *ThreadWaiter) void {
        _ = self.signal.wait(null);
    }

    /// Only sets the signal, since the waiter can go straight after.
    fn wake(w: *Waiter) void {
        const self: *ThreadWaiter = @alignCast(@fieldParentPtr("waiter", w));
        self.signal.set();
    }
};

pub fn tryLock(self: *Mutex) bool {
    return self.held.cmpxchgStrong(false, true, .acquire, .monotonic) == null;
}

/// True if it's yours now. Otherwise `w` queues and `w.wake` runs once it is; `w` must stay put till then or `cancel`.
pub fn lockOr(self: *Mutex, w: *Waiter) bool {
    self.guard.lock();
    defer self.guard.unlock();
    if (self.tryLock()) return true;
    w.next = null;
    if (self.tail) |t| t.next = w else self.head = w;
    self.tail = w;
    return false;
}

/// Takes `w` out of line. False if the lock was already handed to it (`wake` runs or ran), so it's `w`'s to unlock.
pub fn cancel(self: *Mutex, w: *Waiter) bool {
    self.guard.lock();
    defer self.guard.unlock();
    var prev: ?*Waiter = null;
    var at = self.head;
    while (at) |cur| : ({
        prev = cur;
        at = cur.next;
    }) {
        if (cur != w) continue;
        if (prev) |p| p.next = cur.next else self.head = cur.next;
        if (self.tail == cur) self.tail = prev;
        return true;
    }
    return false;
}

/// Hands it to the longest waiter, if there's one.
pub fn unlock(self: *Mutex) void {
    const next = blk: {
        self.guard.lock();
        defer self.guard.unlock();
        const w = self.head orelse {
            self.held.store(false, .release);
            return;
        };
        self.head = w.next;
        if (self.head == null) self.tail = null;
        break :blk w;
    };
    // Still held, now by `next`
    next.wake(next);
}

/// Blocks this thread till it's yours. Spins a little first, since it's usually let go of quickly.
pub fn lock(self: *Mutex) void {
    for (0..64) |_| {
        if (self.tryLock()) return;
        std.atomic.spinLoopHint();
    }
    var w: ThreadWaiter = .{};
    if (self.lockOr(&w.waiter)) return;
    w.wait();
}

const testing = std.testing;

test "threads take turns" {
    var m: Mutex = .{};
    var count: u32 = 0;
    const Adder = struct {
        fn run(lock_: *Mutex, n: *u32) void {
            for (0..20_000) |_| {
                lock_.lock();
                n.* += 1;
                lock_.unlock();
            }
        }
    };
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Adder.run, .{ &m, &count });
    for (threads) |t| t.join();
    try testing.expectEqual(80_000, count);
    try testing.expect(!m.held.load(.acquire));
}

test "letting go hands it to the longest waiter" {
    const Line = struct {
        var order: [3]u8 = undefined;
        var n: usize = 0;

        const Mine = struct {
            waiter: Waiter = .{ .wake = woke },
            id: u8,

            fn woke(w: *Waiter) void {
                const self: *Mine = @alignCast(@fieldParentPtr("waiter", w));
                order[n] = self.id;
                n += 1;
            }
        };
    };
    var m: Mutex = .{};
    try testing.expect(m.tryLock());
    var a: Line.Mine = .{ .id = 'a' };
    var b: Line.Mine = .{ .id = 'b' };
    var c: Line.Mine = .{ .id = 'c' };
    try testing.expect(!m.lockOr(&a.waiter));
    try testing.expect(!m.lockOr(&b.waiter));
    try testing.expect(!m.lockOr(&c.waiter));
    // b gives up
    try testing.expect(m.cancel(&b.waiter));
    m.unlock();
    // a has it, and nobody can cut in
    try testing.expect(!m.tryLock());
    try testing.expect(!m.cancel(&a.waiter));
    m.unlock();
    m.unlock();
    try testing.expectEqualSlices(u8, "ac", Line.order[0..Line.n]);
    try testing.expect(m.tryLock());
    m.unlock();
}
