const std = @import("std");

const win = @import("api.zig");
const clock = @import("clock.zig");

/// One `set` lets one `wait` through; sets nobody's waited for don't add up. Waits need almost no stack.
pub const Signal = struct {
    state: std.atomic.Value(u32) = .init(0),

    pub fn set(self: *Signal) void {
        if (self.state.swap(1, .release) == 1) return;
        // Only the address, since the waiter can go once it sees the swap
        win.RtlWakeAddressSingle(&self.state);
    }

    /// False if it timed out. Null waits for good.
    pub fn wait(self: *Signal, timeout_ms: ?u32) bool {
        const deadline = if (timeout_ms) |ms| clock.nanos() + @as(u64, ms) * std.time.ns_per_ms else null;
        const unset: u32 = 0;
        while (self.state.cmpxchgStrong(1, 0, .acquire, .monotonic) != null) {
            var left: i64 = undefined;
            if (deadline) |d| {
                const now = clock.nanos();
                if (now >= d) return false;
                left = -@as(i64, @intCast((d - now + 99) / 100));
            }
            _ = win.RtlWaitOnAddress(&self.state, &unset, @sizeOf(u32), if (deadline != null) &left else null);
        }
        return true;
    }
};

/// Windows' slim reader/writer lock. Unlock on the thread that locked; taking it shared twice can deadlock.
pub const RwLock = struct {
    inner: win.SRWLOCK = .{},

    pub fn lock(self: *RwLock) void {
        win.AcquireSRWLockExclusive(&self.inner);
    }

    /// Never waits. False if anyone has it.
    pub fn tryLock(self: *RwLock) bool {
        return win.TryAcquireSRWLockExclusive(&self.inner) != 0;
    }

    pub fn unlock(self: *RwLock) void {
        win.ReleaseSRWLockExclusive(&self.inner);
    }

    pub fn lockShared(self: *RwLock) void {
        win.AcquireSRWLockShared(&self.inner);
    }

    /// Never waits. False if someone has it exclusively.
    pub fn tryLockShared(self: *RwLock) bool {
        return win.TryAcquireSRWLockShared(&self.inner) != 0;
    }

    pub fn unlockShared(self: *RwLock) void {
        win.ReleaseSRWLockShared(&self.inner);
    }
};

const tests = struct {
    test "Signal lets one wait through per set" {
        var s: Signal = .{};
        try std.testing.expect(!s.wait(0));
        s.set();
        s.set();
        try std.testing.expect(s.wait(0));
        try std.testing.expect(!s.wait(1));
    }

    test "Signal wakes a waiting thread" {
        var s: Signal = .{};
        const t = try std.Thread.spawn(.{}, Signal.set, .{&s});
        try std.testing.expect(s.wait(5000));
        t.join();
    }

    test "RwLock tryLock" {
        var lock: RwLock = .{};
        try std.testing.expect(lock.tryLock());
        try std.testing.expect(!lock.tryLock());
        try std.testing.expect(!lock.tryLockShared());
        lock.unlock();
        try std.testing.expect(lock.tryLockShared());
        try std.testing.expect(!lock.tryLock());
        lock.unlockShared();
    }

    test "RwLock readers and writer" {
        var lock = RwLock{};
        var readers_inside = std.atomic.Value(u32).init(0);
        var both_entered = std.atomic.Value(bool).init(false);

        // Take the exclusive lock first so the readers have to block
        lock.lock();

        const ReaderCtx = struct {
            lock: *RwLock,
            readers_inside: *std.atomic.Value(u32),
            both_entered: *std.atomic.Value(bool),
        };

        var ctx = ReaderCtx{
            .lock = &lock,
            .readers_inside = &readers_inside,
            .both_entered = &both_entered,
        };

        const readerFn = struct {
            fn run(c: *ReaderCtx) void {
                c.lock.lockShared();
                defer c.lock.unlockShared();

                // Second reader in at the same time means it worked
                if (c.readers_inside.fetchAdd(1, .acq_rel) + 1 == 2) {
                    c.both_entered.store(true, .release);
                }

                while (!c.both_entered.load(.acquire)) {
                    std.atomic.spinLoopHint();
                }
            }
        }.run;

        const t1 = try std.Thread.spawn(.{}, readerFn, .{&ctx});
        const t2 = try std.Thread.spawn(.{}, readerFn, .{&ctx});

        try std.testing.io.sleep(.fromMilliseconds(2), .awake);
        try std.testing.expectEqual(0, readers_inside.load(.acquire));

        // Both readers have to get in together or it deadlocks
        lock.unlock();

        t1.join();
        t2.join();

        try std.testing.expect(both_entered.load(.acquire));
    }
};

test {
    _ = tests;
}
