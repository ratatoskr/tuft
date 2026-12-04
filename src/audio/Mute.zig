//! Silences everything the process plays: a hook on WASAPI's `IAudioRenderClient::ReleaseBuffer`, which
//! XAudio2, DirectSound and the rest all go through, marks each buffer silent. Spatial audio objects
//! skip that, so their buffers are zeroed as each update ends. Nothing outside the process changes, so
//! it's gone with it. Hooked on the first mute. Any thread.

const std = @import("std");

const hook = @import("tuft_hook");
const win = @import("tuft_sys").win;
const com = @import("tuft_sys").com;

const GUID = std.os.windows.GUID;
const HRESULT = com.HRESULT;
const ReleaseBuffer = fn (client: *anyopaque, frames: u32, flags: u32) callconv(.winapi) HRESULT;
const ObjectBuffer = fn (object: *anyopaque, buffer: *?[*]u8, length: *u32) callconv(.winapi) HRESULT;
const EndUpdating = fn (stream: *anyopaque) callconv(.winapi) HRESULT;

const AUDCLNT_BUFFERFLAGS_SILENT: u32 = 0x2;

var muted: std.atomic.Value(bool) = .init(false);
var lock: @import("tuft_sys").sync.Mutex = .{};
const Hooks = struct {
    release: *hook.TypedHook(ReleaseBuffer),
    object_buffer: ?*hook.TypedHook(ObjectBuffer) = null,
    end_updating: ?*hook.TypedHook(EndUpdating) = null,

    fn destroy(self: Hooks) void {
        self.release.destroy();
        if (self.object_buffer) |h| h.destroy();
        if (self.end_updating) |h| h.destroy();
    }
};

/// Under `lock`.
var installed: ?Hooks = null;
var context: u8 = 0;

/// Object buffers handed out in this thread's spatial update, zeroed at its end.
threadlocal var pending: [max_objects][]u8 = undefined;
threadlocal var pending_count: u32 = 0;
/// Plenty: a 7.1.4 bed is 12, and dynamic objects are capped well under this.
const max_objects = 256;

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
    var found: anyerror!Targets = error.NoAudio;
    const t = try std.Thread.spawn(.{}, findInto, .{&found});
    t.join();
    const at = try found;
    var hooks: Hooks = .{ .release = try hook.memory.Address.at(at.release).createFn(ReleaseBuffer, detour, &context) };
    errdefer hooks.destroy();
    if (at.spatial) |sp| {
        hooks.object_buffer = try hook.memory.Address.at(sp.object_buffer).createFn(ObjectBuffer, objectBuffer, &context);
        hooks.end_updating = try hook.memory.Address.at(sp.end_updating).createFn(EndUpdating, endUpdating, &context);
        try hooks.object_buffer.?.enable();
        try hooks.end_updating.?.enable();
    }
    try hooks.release.enable();
    installed = hooks;
}

fn detour(_: *u8, h: *hook.TypedHook(ReleaseBuffer), client: *anyopaque, frames: u32, flags: u32) HRESULT {
    return h.original()(client, frames, if (muted.load(.acquire)) flags | AUDCLNT_BUFFERFLAGS_SILENT else flags);
}

fn objectBuffer(_: *u8, h: *hook.TypedHook(ObjectBuffer), object: *anyopaque, buffer: *?[*]u8, length: *u32) HRESULT {
    const hr = h.original()(object, buffer, length);
    if (hr >= 0 and pending_count < max_objects) if (buffer.*) |b| {
        pending[pending_count] = b[0..length.*];
        pending_count += 1;
    };
    return hr;
}

fn endUpdating(_: *u8, h: *hook.TypedHook(EndUpdating), stream: *anyopaque) HRESULT {
    if (muted.load(.acquire)) for (pending[0..pending_count]) |b| @memset(b, 0);
    pending_count = 0;
    return h.original()(stream);
}

// Just enough COM to reach the vtables, which every client, stream and object in the process shares

const CLSID_MMDeviceEnumerator: GUID = .parse("{BCDE0395-E52F-467C-8E3D-C4579291692E}");
const IID_IMMDeviceEnumerator: GUID = .parse("{A95664D2-9614-4F35-A746-DE8DB63617E6}");
const IID_IAudioClient: GUID = .parse("{1CB9AD4C-DBFA-4C32-B178-C2F568A703B2}");
const IID_IAudioRenderClient: GUID = .parse("{F294ACFC-3146-4483-A7BF-ADDCA7C260E2}");
const IID_ISpatialAudioClient: GUID = .parse("{BBF8E066-AAAA-49BE-9A4D-FD2A858EA27F}");
const IID_ISpatialAudioObjectRenderStream: GUID = .parse("{BAB5F473-B423-477B-85F5-B5A332A04153}");
const COINIT_MULTITHREADED: u32 = 0x0;
const CLSCTX_ALL: u32 = 0x17;
const AudioObjectType_FrontLeft: u32 = 0x2;
const AudioObjectType_FrontRight: u32 = 0x4;
const VT_BLOB: u16 = 0x41;

const Targets = struct {
    release: usize,
    spatial: ?Spatial,
};

const Spatial = struct {
    object_buffer: usize,
    end_updating: usize,
};

const ActivationParams = extern struct {
    format: ?*anyopaque,
    static_types: u32,
    min_dynamic: u32 = 0,
    max_dynamic: u32 = 0,
    category: u32 = 0,
    event: ?*anyopaque,
    notify: ?*anyopaque = null,
};

const BlobVariant = extern struct {
    vt: u16 = VT_BLOB,
    reserved: [3]u16 = .{ 0, 0, 0 },
    size: u32,
    data: *const anyopaque,
};

fn findInto(out: *anyerror!Targets) void {
    out.* = find();
}

/// Where the hooked methods are, from a render client made for the default device and let go.
fn find() !Targets {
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
    return .{ .release = @intFromPtr(com.method(render.?, 4, ReleaseBuffer)), .spatial = findSpatial(device.?) };
}

/// From a spatial stream with a front pair, and one object of it. Null where there's no spatial audio.
fn findSpatial(device: *anyopaque) ?Spatial {
    var client: ?*anyopaque = null;
    if (com.method(device, 3, fn (*anyopaque, *const GUID, u32, ?*anyopaque, *?*anyopaque) callconv(.winapi) HRESULT)(device, &IID_ISpatialAudioClient, CLSCTX_ALL, null, &client) < 0) return null;
    defer com.release(client.?);

    // GetSupportedAudioObjectFormatEnumerator, then its first format
    var formats: ?*anyopaque = null;
    if (com.method(client.?, 6, fn (*anyopaque, *?*anyopaque) callconv(.winapi) HRESULT)(client.?, &formats) < 0) return null;
    defer com.release(formats.?);
    var format: ?*anyopaque = null;
    if (com.method(formats.?, 4, fn (*anyopaque, u32, *?*anyopaque) callconv(.winapi) HRESULT)(formats.?, 0, &format) < 0) return null;

    const event = win.CreateEventW(null, .FALSE, .FALSE, null) orelse return null;
    defer std.os.windows.CloseHandle(event);
    const params: ActivationParams = .{ .format = format, .static_types = AudioObjectType_FrontLeft | AudioObjectType_FrontRight, .event = event };
    const variant: BlobVariant = .{ .size = @sizeOf(ActivationParams), .data = &params };

    // ActivateSpatialAudioStream
    var stream: ?*anyopaque = null;
    if (com.method(client.?, 10, fn (*anyopaque, *const BlobVariant, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT)(client.?, &variant, &IID_ISpatialAudioObjectRenderStream, &stream) < 0) return null;
    defer com.release(stream.?);

    // An object's only made inside an update: Start, wait for the stream's turn, BeginUpdatingAudioObjects
    const s = stream.?;
    if (com.method(s, 5, fn (*anyopaque) callconv(.winapi) HRESULT)(s) < 0) return null;
    defer _ = com.method(s, 6, fn (*anyopaque) callconv(.winapi) HRESULT)(s);
    _ = win.WaitForSingleObject(event, 200);
    var available: u32 = 0;
    var frames: u32 = 0;
    if (com.method(s, 8, fn (*anyopaque, *u32, *u32) callconv(.winapi) HRESULT)(s, &available, &frames) < 0) return null;
    const end = com.method(s, 9, EndUpdating);
    defer _ = end(s);

    // ActivateSpatialAudioObject, whose slot 3 is GetBuffer
    var object: ?*anyopaque = null;
    if (com.method(s, 10, fn (*anyopaque, u32, *?*anyopaque) callconv(.winapi) HRESULT)(s, AudioObjectType_FrontLeft, &object) < 0) return null;
    defer com.release(object.?);
    return .{ .object_buffer = @intFromPtr(com.method(object.?, 3, ObjectBuffer)), .end_updating = @intFromPtr(end) };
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
