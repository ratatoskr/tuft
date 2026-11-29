//! A trace level, below debug, which std.log hasn't got: for chatter that's only worth seeing while
//! chasing something, like each hook's bytes. It goes to std.log's handler as debug with `marker`
//! first, so a host that knows it, like Wraith, shows it as trace, and std's own shows it as debug.

const std = @import("std");

/// Starts a trace line's format. A host's log handler checks for it at compile time.
pub const marker = "\x01";

pub fn scoped(comptime scope: @EnumLiteral()) type {
    return struct {
        pub fn trace(comptime format: []const u8, args: anytype) void {
            std.options.logFn(.debug, scope, marker ++ format, args);
        }
    };
}

/// Whether a format is a trace line's, and the format without the marker.
pub fn isTrace(comptime format: []const u8) bool {
    return comptime std.mem.startsWith(u8, format, marker);
}

pub fn withoutMarker(comptime format: []const u8) []const u8 {
    return if (comptime isTrace(format)) format[marker.len..] else format;
}

test "a trace line's format carries its marker" {
    try std.testing.expect(isTrace(marker ++ "hook at {x}"));
    try std.testing.expect(!isTrace("hook at {x}"));
    try std.testing.expectEqualStrings("hook at {x}", withoutMarker(marker ++ "hook at {x}"));
}
