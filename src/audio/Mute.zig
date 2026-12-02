//! Silences everything the process plays: a hook on WASAPI's `IAudioRenderClient::ReleaseBuffer`, which
//! XAudio2, DirectSound and the rest all go through, marks each buffer silent. Nothing outside the process
//! changes, so it's gone with it. Hooked on the first mute. Any thread.

const std = @import("std");

const hook = @import("tuft_hook");
const win = @import("tuft_sys").win;
const com = @import("tuft_sys").com;

const GUID = std.os.windows.GUID;
const HRESULT = com.HRESULT;
const ReleaseBuffer = fn (client: *anyopaque, frames: u32, flags: u32) callconv(.winapi) HRESULT;

const AUDCLNT_BUFFERFLAGS_SILENT: u32 = 0x2;

var muted: std.atomic.Value(bool) = .init(false);
var lock: @import("tuft_sys").sync.Mutex = .{};
/// Under `lock`.
var installed: ?*hook.TypedHook(ReleaseBuffer) = null;
var context: u8 = 0;

pub fn isMuted() bool {
    return muted.load(.acquire);
}

/// Needs `tuft_hook.init` first.
pub fn set(on: bool) !void {
    if (on) try install();
    muted.store(on, .release);
}

/// Unhooked, and sound's back. Before `tuft_hook.deinit`.
pub fn deinit() void {
    lock.lock();
    defer lock.unlock();
    muted.store(false, .release);
    if (installed) |h| h.destroy();
    installed = null;
}

fn install() !void {
    lock.lock();
    defer lock.unlock();
    if (installed != null) return;
    // A thread of its own, so the caller's COM apartment's left alone
    var found: anyerror!usize = error.NoAudio;
    const t = try std.Thread.spawn(.{}, findInto, .{&found});
    t.join();
    const h = try hook.memory.Address.at(try found).createFn(ReleaseBuffer, detour, &context);
    errdefer h.destroy();
    try h.enable();
    installed = h;
}

fn detour(_: *u8, h: *hook.TypedHook(ReleaseBuffer), client: *anyopaque, frames: u32, flags: u32) HRESULT {
    return h.original()(client, frames, if (muted.load(.acquire)) flags | AUDCLNT_BUFFERFLAGS_SILENT else flags);
}

// Just enough COM to reach a render client's vtable, which every one in the process shares

const CLSID_MMDeviceEnumerator: GUID = .parse("{BCDE0395-E52F-467C-8E3D-C4579291692E}");
const IID_IMMDeviceEnumerator: GUID = .parse("{A95664D2-9614-4F35-A746-DE8DB63617E6}");
const IID_IAudioClient: GUID = .parse("{1CB9AD4C-DBFA-4C32-B178-C2F568A703B2}");
const IID_IAudioRenderClient: GUID = .parse("{F294ACFC-3146-4483-A7BF-ADDCA7C260E2}");
const COINIT_MULTITHREADED: u32 = 0x0;
const CLSCTX_ALL: u32 = 0x17;

fn findInto(out: *anyerror!usize) void {
    out.* = find();
}

/// Where `ReleaseBuffer` is, from a render client made for the default device and let go.
fn find() !usize {
    const co = win.CoInitializeEx(null, COINIT_MULTITHREADED);
    defer if (co >= 0) win.CoUninitialize();

    var enumerator: ?*anyopaque = null;
    if (win.CoCreateInstance(&CLSID_MMDeviceEnumerator, null, win.CLSCTX_INPROC_SERVER, &IID_IMMDeviceEnumerator, &enumerator) < 0) return error.NoAudio;
    defer com.release(enumerator.?);

    // GetDefaultAudioEndpoint(eRender, eConsole)
    var device: ?*anyopaque = null;
    if (com.method(enumerator.?, 4, fn (*anyopaque, u32, u32, *?*anyopaque) callconv(.winapi) HRESULT)(enumerator.?, 0, 0, &device) < 0) return error.NoAudioDevice;
    defer com.release(device.?);

    // Activate
    var client: ?*anyopaque = null;
    if (com.method(device.?, 3, fn (*anyopaque, *const GUID, u32, ?*anyopaque, *?*anyopaque) callconv(.winapi) HRESULT)(device.?, &IID_IAudioClient, CLSCTX_ALL, null, &client) < 0) return error.NoAudioClient;
    defer com.release(client.?);

    // GetMixFormat, then Initialize, shared, with a second's buffer
    var format: ?*anyopaque = null;
    if (com.method(client.?, 8, fn (*anyopaque, *?*anyopaque) callconv(.winapi) HRESULT)(client.?, &format) < 0) return error.NoAudioClient;
    defer win.CoTaskMemFree(format);
    if (com.method(client.?, 3, fn (*anyopaque, u32, u32, i64, i64, ?*anyopaque, ?*const GUID) callconv(.winapi) HRESULT)(client.?, 0, 0, 10_000_000, 0, format, null) < 0) return error.NoAudioClient;

    // GetService for the render client, whose slot 4 is ReleaseBuffer
    var render: ?*anyopaque = null;
    if (com.method(client.?, 14, fn (*anyopaque, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT)(client.?, &IID_IAudioRenderClient, &render) < 0) return error.NoAudioClient;
    defer com.release(render.?);
    return @intFromPtr(com.method(render.?, 4, ReleaseBuffer));
}

test "muting hooks the render client and unmutes on deinit" {
    try hook.init(std.testing.allocator);
    defer hook.deinit();
    // A machine without a sound device, like CI, can't
    set(true) catch |err| switch (err) {
        error.NoAudio, error.NoAudioDevice, error.NoAudioClient => return error.SkipZigTest,
        else => return err,
    };
    try std.testing.expect(isMuted());
    try std.testing.expect(installed != null);
    deinit();
    try std.testing.expect(!isMuted());
    try std.testing.expect(installed == null);
}
