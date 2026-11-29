//! Folders watched for changes, through one completion port, so there's no limit on how many. One thread
//! waits on it.

const DirWatcher = @This();

const std = @import("std");
const zwin = std.os.windows;

const HANDLE = zwin.HANDLE;
const DWORD = zwin.DWORD;
/// Plain, so results compare with 0.
const BOOL = c_int;
const OVERLAPPED = extern struct {
    internal: usize = 0,
    internal_high: usize = 0,
    offset: u32 = 0,
    offset_high: u32 = 0,
    event: ?HANDLE = null,
};

extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: DWORD, share: DWORD, security: ?*anyopaque, disposition: DWORD, flags: DWORD, template: ?HANDLE) callconv(.winapi) HANDLE;
extern "kernel32" fn ReadDirectoryChangesW(dir: HANDLE, buffer: *anyopaque, length: DWORD, subtree: BOOL, filter: DWORD, returned: ?*DWORD, overlapped: ?*OVERLAPPED, routine: ?*anyopaque) callconv(.winapi) BOOL;
extern "kernel32" fn CreateIoCompletionPort(file: HANDLE, port: ?HANDLE, key: usize, threads: DWORD) callconv(.winapi) ?HANDLE;
extern "kernel32" fn GetQueuedCompletionStatus(port: HANDLE, bytes: *DWORD, key: *usize, overlapped: *?*OVERLAPPED, timeout_ms: DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn CancelIoEx(file: HANDLE, overlapped: ?*OVERLAPPED) callconv(.winapi) BOOL;
extern "kernel32" fn GetLastError() callconv(.winapi) DWORD;

const FILE_LIST_DIRECTORY = 0x1;
const share_all = 0x1 | 0x2 | 0x4;
const OPEN_EXISTING = 3;
const FILE_FLAG_BACKUP_SEMANTICS = 0x0200_0000;
const FILE_FLAG_OVERLAPPED = 0x4000_0000;
/// Names, folders, sizes, writes and creation.
const filter = 0x1 | 0x2 | 0x8 | 0x10 | 0x40;
const ERROR_NOTIFY_ENUM_DIR = 1022;

const FileNotifyInformation = extern struct {
    next: u32,
    action: u32,
    name_bytes: u32,
};

gpa: std.mem.Allocator,
port: HANDLE,
dirs: std.ArrayList(*Dir) = .empty,
/// The one `wait` gave last, watched again on the next `wait` once its changes have been read.
last: ?*Dir = null,

/// A folder being watched.
pub const Dir = struct {
    handle: HANDLE,
    /// As given to `add`, owned.
    path: []u8,
    recursive: bool,
    overlapped: OVERLAPPED = .{},
    /// What the system writes changes into. DWORD aligned, as it needs.
    buf: [16 * 1024]u8 align(4) = undefined,
    /// A read's in flight, so the buffer can't go yet.
    armed: bool = false,
    closing: bool = false,
};

pub const Action = enum { added, removed, modified, renamed_from, renamed_to, other };

pub const Change = struct {
    action: Action,
    /// Relative to the folder, with backslashes. Only valid till the next `next`.
    path: []const u8,
};

/// The changes in one wakeup.
pub const Changes = struct {
    buf: []const u8,
    at: usize = 0,
    done: bool = false,
    /// UTF-8 names go here.
    name: [std.fs.max_path_bytes]u8 = undefined,

    pub fn next(self: *Changes) ?Change {
        while (!self.done and self.at + @sizeOf(FileNotifyInformation) <= self.buf.len) {
            const info: *align(1) const FileNotifyInformation = @ptrCast(self.buf[self.at..].ptr);
            const name_at = self.at + @sizeOf(FileNotifyInformation);
            if (info.next == 0) self.done = true else self.at += info.next;
            if (name_at + info.name_bytes > self.buf.len) return null;
            // Each record's DWORD aligned, so its name's aligned too
            const wide = @as([*]const u16, @ptrCast(@alignCast(self.buf[name_at..].ptr)))[0 .. info.name_bytes / 2];
            var n: usize = 0;
            var it = std.unicode.Wtf16LeIterator.init(wide);
            while (it.nextCodepoint()) |cp| {
                if (n + 4 > self.name.len) break;
                n += std.unicode.wtf8Encode(cp, self.name[n..]) catch break;
            }
            return .{
                .action = switch (info.action) {
                    1 => .added,
                    2 => .removed,
                    3 => .modified,
                    4 => .renamed_from,
                    5 => .renamed_to,
                    else => .other,
                },
                .path = self.name[0..n],
            };
        }
        return null;
    }
};

pub const Event = struct {
    dir: *Dir,
    what: union(enum) {
        changes: Changes,
        /// Too many to keep, so treat everything in it as changed.
        overflow,
        /// It can't be watched any more, like when it's deleted. `remove` it.
        gone,
    },
};

pub fn init(gpa: std.mem.Allocator) !DirWatcher {
    const port = CreateIoCompletionPort(zwin.INVALID_HANDLE_VALUE, null, 0, 1) orelse return error.Unexpected;
    return .{ .gpa = gpa, .port = port };
}

pub fn deinit(self: *DirWatcher) void {
    for (self.dirs.items) |d| self.stop(d);
    // Each read that was in flight comes back cancelled before its buffer can go
    while (self.anyArmed()) {
        var bytes: DWORD = 0;
        var key: usize = 0;
        var ov: ?*OVERLAPPED = null;
        _ = GetQueuedCompletionStatus(self.port, &bytes, &key, &ov, 1000);
        if (ov == null) break;
        const d: *Dir = @ptrFromInt(key);
        d.armed = false;
    }
    for (self.dirs.items) |d| self.destroy(d);
    self.dirs.deinit(self.gpa);
    zwin.CloseHandle(self.port);
    self.* = undefined;
}

fn anyArmed(self: *const DirWatcher) bool {
    for (self.dirs.items) |d| if (d.armed) return true;
    return false;
}

/// Starts watching `path`, and everything under it if `recursive`.
pub fn add(self: *DirWatcher, path: []const u8, recursive: bool) !*Dir {
    const wide = try std.unicode.wtf8ToWtf16LeAllocZ(self.gpa, path);
    defer self.gpa.free(wide);
    const handle = CreateFileW(wide.ptr, FILE_LIST_DIRECTORY, share_all, null, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OVERLAPPED, null);
    if (handle == zwin.INVALID_HANDLE_VALUE) return error.CantWatch;
    errdefer zwin.CloseHandle(handle);
    const d = try self.gpa.create(Dir);
    errdefer self.gpa.destroy(d);
    d.* = .{ .handle = handle, .path = try self.gpa.dupe(u8, path), .recursive = recursive };
    errdefer self.gpa.free(d.path);
    if (CreateIoCompletionPort(handle, self.port, @intFromPtr(d), 0) == null) return error.CantWatch;
    try self.arm(d);
    try self.dirs.append(self.gpa, d);
    return d;
}

/// Stops watching it. It's freed once any read in flight comes back.
pub fn remove(self: *DirWatcher, d: *Dir) void {
    if (self.last == d) self.last = null;
    self.stop(d);
    if (d.armed) return;
    for (self.dirs.items, 0..) |x, i| if (x == d) {
        _ = self.dirs.swapRemove(i);
        break;
    };
    self.destroy(d);
}

fn stop(_: *DirWatcher, d: *Dir) void {
    if (d.closing) return;
    d.closing = true;
    if (d.armed) _ = CancelIoEx(d.handle, &d.overlapped);
    zwin.CloseHandle(d.handle);
}

fn destroy(self: *DirWatcher, d: *Dir) void {
    self.gpa.free(d.path);
    self.gpa.destroy(d);
}

fn arm(_: *DirWatcher, d: *Dir) !void {
    d.overlapped = .{};
    if (ReadDirectoryChangesW(d.handle, &d.buf, d.buf.len, @intFromBool(d.recursive), filter, null, &d.overlapped, null) == 0) return error.CantWatch;
    d.armed = true;
}

/// The next changes, waiting up to `timeout_ms`. Null if none came. Read them before waiting again.
pub fn wait(self: *DirWatcher, timeout_ms: u32) ?Event {
    if (self.last) |d| {
        self.last = null;
        self.arm(d) catch return .{ .dir = d, .what = .gone };
    }
    while (true) {
        var bytes: DWORD = 0;
        var key: usize = 0;
        var ov: ?*OVERLAPPED = null;
        const ok = GetQueuedCompletionStatus(self.port, &bytes, &key, &ov, timeout_ms);
        if (ov == null) return null;
        const d: *Dir = @ptrFromInt(key);
        d.armed = false;
        if (d.closing) {
            self.remove(d);
            continue;
        }
        if (ok == 0) {
            if (GetLastError() != ERROR_NOTIFY_ENUM_DIR) return .{ .dir = d, .what = .gone };
            self.last = d;
            return .{ .dir = d, .what = .overflow };
        }
        self.last = d;
        if (bytes == 0) return .{ .dir = d, .what = .overflow };
        return .{ .dir = d, .what = .{ .changes = .{ .buf = d.buf[0..bytes] } } };
    }
}

const testing = std.testing;

test "changes in a folder and under it, then it's let go" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    try tmp.dir.createDirPath(io, "build");

    var watcher: DirWatcher = try .init(testing.allocator);
    defer watcher.deinit();
    const d = try watcher.add(root, true);
    try tmp.dir.writeFile(io, .{ .sub_path = "build/plugin.dll", .data = "new" });

    var seen = false;
    var tries: usize = 0;
    while (!seen and tries < 20) : (tries += 1) {
        var event = watcher.wait(200) orelse continue;
        try testing.expectEqual(d, event.dir);
        switch (event.what) {
            .changes => |*changes| while (changes.next()) |c| {
                if (std.mem.eql(u8, c.path, "build\\plugin.dll")) seen = true;
            },
            .overflow => seen = true,
            .gone => return error.TestUnexpectedResult,
        }
    }
    try testing.expect(seen);
    watcher.remove(d);
    try testing.expectEqual(null, watcher.wait(50));
}
