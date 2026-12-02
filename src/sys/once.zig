//! Runs something once across threads.

const std = @import("std");
const meta = @import("tuft_arch").meta;

const Once = @This();

// 0 idle, 1 running, 2 finished
state: std.atomic.Value(u8) = .init(0),

/// The result if this thread ran it, else null once it has. A failed run counts.
pub fn run(self: *Once, comptime func: anytype) ?meta.fnInfo(func).return_type.? {
    if (self.state.load(.acquire) == 2) return null;
    if (self.state.cmpxchgStrong(0, 1, .acquire, .acquire) == null) {
        const result = func();
        self.state.store(2, .release);
        return result;
    }
    // Till the run's done
    while (self.state.load(.acquire) != 2) std.Thread.yield() catch {};
    return null;
}

/// Runs `once` the first time and `later` every time after.
pub fn runOr(self: *Once, comptime once: anytype, comptime later: anytype) meta.fnInfo(once).return_type.? {
    meta.assertBaseReturnTypesMatch(once, later);
    if (self.run(once)) |v| return v;
    return later();
}

pub fn done(self: *const Once) bool {
    return self.state.load(.acquire) == 2;
}

test "runs once" {
    const S = struct {
        var calls: u32 = 0;
        fn run() u32 {
            calls += 1;
            return calls;
        }
    };
    var once: Once = .{};
    try std.testing.expectEqual(@as(?u32, 1), once.run(S.run));
    try std.testing.expectEqual(@as(?u32, null), once.run(S.run));
    try std.testing.expectEqual(1, S.calls);
    try std.testing.expect(once.done());
}

test "runOr runs the other after" {
    const S = struct {
        var first: u32 = 0;
        var second: u32 = 0;
        fn once() void {
            first += 1;
        }
        fn later() void {
            second += 1;
        }
    };
    var once: Once = .{};
    for (0..3) |_| once.runOr(S.once, S.later);
    try std.testing.expectEqual(1, S.first);
    try std.testing.expectEqual(2, S.second);
}
