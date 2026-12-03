//! Copies game textures back to the CPU. Ask from any thread; results come on the render thread.

const std = @import("std");

const Mutex = @import("tuft_sys").sync.Mutex;
const texzel = @import("texzel");

const DxgiFormat = texzel.container.dds.Format;

/// A texture of the game's, in its API's terms. Keep it alive until the result comes.
pub const Source = union(enum) {
    /// `ID3D11Texture2D`
    d3d11: *anyopaque,
    /// `ID3D10Texture2D`
    d3d10: *anyopaque,
    d3d12: D3d12,
    /// `IDirect3DTexture9`
    d3d9: *anyopaque,
    /// A texture name in the game's context, bound to `GL_TEXTURE_2D`
    opengl: u32,
    vulkan: Vulkan,

    pub const D3d12 = struct {
        /// `ID3D12Resource`
        resource: *anyopaque,
        /// The state it's in when the frame presents. Shader resource by default.
        state: u32 = 0xC0,
    };

    /// Vulkan can't be asked about an image, so it all comes from the caller.
    pub const Vulkan = struct {
        image: u64,
        format: u32,
        width: u32,
        height: u32,
        /// When the frame presents. Shader read only by default.
        layout: u32 = 5,
    };

    pub const Api = std.meta.Tag(Source);
};

pub const Request = struct {
    source: Source,
    mip: u32 = 0,
    sink: Sink,
};

/// One mip, as the GPU had it.
pub const Texture = struct {
    width: u32,
    height: u32,
    /// Bytes from one row of texels, or of blocks for compressed ones, to the next.
    pitch: u32,
    /// `DXGI_FORMAT` whatever the API, for decoding with texzel. 0 if there's none.
    format: u32,
    /// `DXGI_FORMAT`, `D3DFORMAT`, `VkFormat` or GL internal format, by API.
    native_format: u32,
    /// Only valid during the call.
    pixels: []const u8,
};

pub const Failure = enum {
    /// A format, kind of texture or API this can't read
    unsupported,
    /// The API wouldn't give it up, like a D3D9 default pool texture
    unreadable,
    /// Too many waiting
    full,
    /// The renderer went first
    dropped,
};

pub const Result = union(enum) {
    done: *const Texture,
    failed: Failure,
};

pub const Sink = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, result: Result) void,

    pub fn of(comptime T: type, ctx: *T, comptime func: fn (*T, Result) void) Sink {
        return .{ .ctx = ctx, .func = struct {
            fn call(c: *anyopaque, result: Result) void {
                func(@ptrCast(@alignCast(c)), result);
            }
        }.call };
    }

    pub fn send(self: Sink, result: Result) void {
        self.func(self.ctx, result);
    }
};

/// Requests waiting for the render thread. Each gets exactly one result.
pub const Queue = struct {
    lock: Mutex = .{},
    items: [capacity]Request = undefined,
    head: usize = 0,
    count: usize = 0,

    const capacity = 16;

    /// Any thread. Fails it with `.full` past capacity.
    pub fn push(self: *Queue, request: Request) void {
        self.lock.lock();
        if (self.count == capacity) {
            self.lock.unlock();
            return request.sink.send(.{ .failed = .full });
        }
        self.items[(self.head + self.count) % capacity] = request;
        self.count += 1;
        self.lock.unlock();
    }

    /// The next one for `api`. Ones for other APIs fail.
    pub fn next(self: *Queue, api: Source.Api) ?Request {
        while (self.pop()) |request| {
            if (request.source == api) return request;
            request.sink.send(.{ .failed = .unsupported });
        }
        return null;
    }

    pub fn isEmpty(self: *Queue) bool {
        self.lock.lock();
        defer self.lock.unlock();
        return self.count == 0;
    }

    /// Fails all waiting.
    pub fn drop(self: *Queue) void {
        while (self.pop()) |request| request.sink.send(.{ .failed = .dropped });
    }

    fn pop(self: *Queue) ?Request {
        self.lock.lock();
        defer self.lock.unlock();
        if (self.count == 0) return null;
        const request = self.items[self.head];
        self.head = (self.head + 1) % capacity;
        self.count -= 1;
        return request;
    }
};

/// The request a backend has going.
pub const Slot = struct {
    request: ?Request = null,

    pub fn busy(self: *const Slot) bool {
        return self.request != null;
    }

    pub fn done(self: *Slot, texture: *const Texture) void {
        const request = self.request orelse return;
        self.request = null;
        request.sink.send(.{ .done = texture });
    }

    pub fn failed(self: *Slot, why: Failure) void {
        const request = self.request orelse return;
        self.request = null;
        request.sink.send(.{ .failed = why });
    }
};

/// Bytes a mip takes, rows `pitch` apart. Null for formats texzel can't size.
pub fn size(format: u32, width: u32, height: u32, pitch: u32) ?usize {
    const f: DxgiFormat = @fromBackingInt(@intCast(format));
    const p = f.pitch(.{ .width = width, .height = height }) catch return null;
    if (p.row > pitch) return null;
    return @as(usize, pitch) * (p.rows - 1) + p.row;
}

/// Tightly packed row bytes. Null for formats texzel can't size.
pub fn rowBytes(format: u32, width: u32) ?u32 {
    const f: DxgiFormat = @fromBackingInt(@intCast(format));
    const p = f.pitch(.{ .width = width, .height = 1 }) catch return null;
    return @intCast(p.row);
}

/// A mip's side.
pub fn mipSide(side: u32, mip: u32) u32 {
    return @max(side >> @intCast(@min(mip, 31)), 1);
}

/// 0 for ones DXGI has nothing for.
pub fn dxgiFromVulkan(code: u32) u32 {
    return switch (code) {
        4 => 85,
        9 => 61,
        10 => 63,
        16 => 49,
        17 => 51,
        37 => 28,
        38 => 31,
        43 => 29,
        44 => 87,
        50 => 91,
        64 => 24,
        70 => 56,
        76 => 54,
        77 => 35,
        83 => 34,
        91 => 11,
        97 => 10,
        100 => 41,
        103 => 16,
        109 => 2,
        122 => 26,
        123 => 67,
        131, 133 => 71,
        132, 134 => 72,
        135 => 74,
        136 => 75,
        137 => 77,
        138 => 78,
        139 => 80,
        140 => 81,
        141 => 83,
        142 => 84,
        143 => 95,
        144 => 96,
        145 => 98,
        146 => 99,
        else => 0,
    };
}

/// 0 for ones DXGI has nothing for.
pub fn dxgiFromD3d9(code: u32) u32 {
    return switch (code) {
        21 => 87,
        22 => 88,
        23 => 85,
        25 => 86,
        26 => 115,
        28 => 65,
        31 => 24,
        32 => 28,
        34 => 35,
        36 => 11,
        50 => 61,
        81 => 56,
        111 => 54,
        112 => 34,
        113 => 10,
        114 => 41,
        115 => 16,
        116 => 2,
        fourcc("DXT1") => 71,
        fourcc("DXT2"), fourcc("DXT3") => 74,
        fourcc("DXT4"), fourcc("DXT5") => 77,
        fourcc("ATI1"), fourcc("BC4U") => 80,
        fourcc("BC4S") => 81,
        fourcc("ATI2"), fourcc("BC5U") => 83,
        fourcc("BC5S") => 84,
        else => 0,
    };
}

fn fourcc(comptime s: *const [4]u8) u32 {
    return std.mem.readInt(u32, s, .little);
}

test "queue" {
    const Got = struct {
        failures: std.ArrayList(Failure) = .empty,
        fn on(self: *@This(), result: Result) void {
            self.failures.appendBounded(result.failed) catch {};
        }
    };
    var buffer: [Queue.capacity + 4]Failure = undefined;
    var got: Got = .{ .failures = .initBuffer(&buffer) };
    const sink: Sink = .of(Got, &got, Got.on);
    var queue: Queue = .{};
    queue.push(.{ .source = .{ .opengl = 1 }, .sink = sink });
    queue.push(.{ .source = .{ .d3d11 = @ptrFromInt(8) }, .sink = sink });
    // The GL one isn't for D3D11
    try std.testing.expectEqual(@as(?*anyopaque, @ptrFromInt(8)), queue.next(.d3d11).?.source.d3d11);
    try std.testing.expectEqualSlices(Failure, &.{.unsupported}, got.failures.items);
    try std.testing.expect(queue.isEmpty());

    for (0..Queue.capacity + 1) |_| queue.push(.{ .source = .{ .opengl = 1 }, .sink = sink });
    try std.testing.expectEqual(Failure.full, got.failures.items[1]);
    queue.drop();
    try std.testing.expectEqual(2 + Queue.capacity, got.failures.items.len);
    try std.testing.expectEqual(Failure.dropped, got.failures.getLast());
}

test "sizes" {
    // BC1 rows are 4 texels tall, so 10 texels is 3 rows of blocks
    try std.testing.expectEqual(@as(?usize, 2 * 64 + 3 * 8), size(71, 10, 10, 64));
    try std.testing.expectEqual(@as(?usize, 3 * 4), size(28, 3, 1, 256));
    try std.testing.expectEqual(@as(?usize, null), size(28, 100, 1, 16));
    try std.testing.expectEqual(@as(?usize, null), size(0, 1, 1, 16));
    try std.testing.expectEqual(@as(u32, 1), mipSide(10, 5));
    try std.testing.expectEqual(@as(u32, 71), dxgiFromD3d9(0x31545844));
    try std.testing.expectEqual(@as(u32, 98), dxgiFromVulkan(145));
}
