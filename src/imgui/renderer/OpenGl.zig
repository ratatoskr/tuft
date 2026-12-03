//! ImGui's OpenGL2 backend, drawn with our own context so the game's GL state is never touched.

const OpenGl = @This();

const std = @import("std");

const gfx = @import("tuft_gfx");
const tuft_window = @import("tuft_window");

const c = @import("../root.zig").c;
const capture = @import("../capture.zig");
const readback = @import("../readback.zig");
const log = std.log.scoped(.tuft_imgui);

const opengl = gfx.opengl;
const Frame = gfx.Frame;

state: *State,

const State = struct {
    /// Plus the DC it was last presented through.
    window: *anyopaque,
    dc: opengl.Dc,
    context: opengl.Context,
    format: ?opengl.PixelFormat,
    render_window: ?*const RenderWindowFn = null,
    gl: ?Gl = null,
    copies: [2]Copy = @splat(.{}),
    /// GL rows go bottom up, so they get flipped into here.
    flipped: std.ArrayList(u8) = .empty,
    /// Where reads land without pixel buffers.
    read: std.ArrayList(u8) = .empty,

    /// Our context is current.
    fn copyAt(self: *State, frame: *const Frame, point: capture.Point, captures: *capture.Captures) void {
        if (!captures.want(point)) return;
        const copy = &self.copies[@backingInt(point)];
        if (copy.busy) return;
        const gl = self.gl orelse return captures.failed(point);
        const size = tuft_window.clientSize(@ptrCast(frame.window));
        if (size.width == 0 or size.height == 0) return captures.failed(point);
        const pixels: Pixels = .of(frame.color_space);
        copy.width = size.width;
        copy.height = size.height;
        copy.pixels = pixels;
        copy.color_space = frame.color_space;
        const len = @as(usize, size.width) * size.height * pixels.format.bytesPerPixel();
        const w: i32 = @intCast(size.width);
        const h: i32 = @intCast(size.height);
        gl.readBuffer(GL_BACK);
        const pbo = gl.pbo orelse {
            // Waits for the GPU, but only old drivers get here
            self.read.resize(std.heap.page_allocator, len) catch return captures.failed(point);
            gl.readPixels(0, 0, w, h, GL_RGBA, pixels.gl_type, self.read.items.ptr);
            captures.started(point);
            return self.deliver(copy, point, self.read.items, captures);
        };
        if (copy.buffer == 0) pbo.genBuffers(1, &copy.buffer);
        pbo.bindBuffer(GL_PIXEL_PACK_BUFFER, copy.buffer);
        defer pbo.bindBuffer(GL_PIXEL_PACK_BUFFER, 0);
        if (copy.size != len) {
            pbo.bufferData(GL_PIXEL_PACK_BUFFER, @intCast(len), null, GL_STREAM_READ);
            copy.size = len;
        }
        gl.readPixels(0, 0, w, h, GL_RGBA, pixels.gl_type, null);
        copy.sync = pbo.fenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0) orelse return captures.failed(point);
        // So the fence gets to the GPU without waiting for the game's next frame
        gl.flush();
        copy.busy = true;
        captures.started(point);
    }

    fn land(self: *State, pbo: Gl.Pbo, copy: *Copy, point: capture.Point, captures: *capture.Captures) void {
        const status = pbo.clientWaitSync(copy.sync, 0, 0);
        if (status == GL_TIMEOUT_EXPIRED) return;
        pbo.deleteSync(copy.sync);
        copy.sync = null;
        copy.busy = false;
        if (status == GL_WAIT_FAILED) return captures.failed(point);
        pbo.bindBuffer(GL_PIXEL_PACK_BUFFER, copy.buffer);
        defer pbo.bindBuffer(GL_PIXEL_PACK_BUFFER, 0);
        const data = pbo.mapBuffer(GL_PIXEL_PACK_BUFFER, GL_READ_ONLY) orelse return captures.failed(point);
        defer _ = pbo.unmapBuffer(GL_PIXEL_PACK_BUFFER);
        self.deliver(copy, point, data[0..copy.size], captures);
    }

    fn deliver(self: *State, copy: *const Copy, point: capture.Point, bottom_up: []const u8, captures: *capture.Captures) void {
        const pitch = copy.width * copy.pixels.format.bytesPerPixel();
        self.flipped.resize(std.heap.page_allocator, bottom_up.len) catch return captures.failed(point);
        for (0..copy.height) |row| {
            const from = (copy.height - 1 - row) * pitch;
            @memcpy(self.flipped.items[row * pitch ..][0..pitch], bottom_up[from..][0..pitch]);
        }
        captures.done(&.{
            .point = point,
            .width = copy.width,
            .height = copy.height,
            .pitch = pitch,
            .format = copy.pixels.format,
            .native_format = copy.pixels.native,
            .color_space = copy.color_space,
            .pixels = self.flipped.items,
        });
    }

    /// The game's context is current, since ours shares nothing. Waits for the GPU.
    fn readTexture(self: *State, readbacks: *readback.Queue) void {
        const request = readbacks.next(.opengl) orelse return;
        var slot: readback.Slot = .{ .request = request };
        const gl = TextureGl.load() orelse return slot.failed(.unsupported);
        const name = request.source.opengl;
        const level: i32 = @intCast(@min(request.mip, 31));
        // Only ours count after this
        for (0..16) |_| if (gl.getError() == 0) break;
        if (gl.isTexture(name) == 0) return slot.failed(.unsupported);

        const saved: Saved = .take(gl);
        defer saved.restore(gl);
        gl.bindTexture(GL_TEXTURE_2D, name);
        // Made for another target
        if (gl.getError() != 0) return slot.failed(.unsupported);
        const width: u32 = @intCast(@max(gl.levelParameter(level, GL_TEXTURE_WIDTH), 0));
        const height: u32 = @intCast(@max(gl.levelParameter(level, GL_TEXTURE_HEIGHT), 0));
        const internal: u32 = @bitCast(gl.levelParameter(level, GL_TEXTURE_INTERNAL_FORMAT));
        if (gl.getError() != 0 or width == 0 or height == 0) return slot.failed(.unsupported);
        // GL 1.3's, so older ones, like Windows' own 1.1, say it's a bad enum
        const compressed = gl.levelParameter(level, GL_TEXTURE_COMPRESSED) != 0 and gl.getError() == 0;
        for (0..16) |_| if (gl.getError() == 0) break;

        const read: ReadAs = if (compressed) .{ .format = dxgiFromGlCompressed(internal) } else .of(internal);
        if (read.format == 0 or (compressed and gl.getCompressedTexImage == null)) return slot.failed(.unsupported);
        const pitch = readback.rowBytes(read.format, width).?;
        const len = readback.size(read.format, width, height, pitch).?;
        self.read.resize(std.heap.page_allocator, len) catch return slot.failed(.unreadable);
        if (compressed) {
            gl.getCompressedTexImage.?(GL_TEXTURE_2D, level, self.read.items.ptr);
        } else {
            gl.getTexImage(GL_TEXTURE_2D, level, GL_RGBA, read.gl_type, self.read.items.ptr);
        }
        if (gl.getError() != 0) return slot.failed(.unreadable);
        slot.done(&.{ .width = width, .height = height, .pitch = pitch, .format = read.format, .native_format = internal, .pixels = self.read.items });
    }

    /// Our context is current, else it's gone and took these along.
    fn dropCopies(self: *State) void {
        const gl = self.gl orelse return;
        const pbo = gl.pbo orelse return;
        for (&self.copies) |*copy| {
            if (copy.sync) |sync| pbo.deleteSync(sync);
            if (copy.buffer != 0) pbo.deleteBuffers(1, &copy.buffer);
            copy.* = .{};
        }
    }
};

const GL_BACK = 0x0405;
const GL_RGBA = 0x1908;
const GL_UNSIGNED_BYTE = 0x1401;
const GL_HALF_FLOAT = 0x140B;
const GL_UNSIGNED_INT_2_10_10_10_REV = 0x8368;
const GL_PIXEL_PACK_BUFFER = 0x88EB;
const GL_STREAM_READ = 0x88E1;
const GL_READ_ONLY = 0x88B8;
const GL_SYNC_GPU_COMMANDS_COMPLETE = 0x9117;
const GL_TIMEOUT_EXPIRED = 0x911B;
const GL_WAIT_FAILED = 0x911D;

const GL_TEXTURE_2D = 0x0DE1;
const GL_TEXTURE_BINDING_2D = 0x8069;
const GL_PIXEL_PACK_BUFFER_BINDING = 0x88ED;
const GL_PACK_ROW_LENGTH = 0x0D02;
const GL_PACK_SKIP_ROWS = 0x0D03;
const GL_PACK_SKIP_PIXELS = 0x0D04;
const GL_PACK_ALIGNMENT = 0x0D05;
const GL_TEXTURE_WIDTH = 0x1000;
const GL_TEXTURE_HEIGHT = 0x1001;
const GL_TEXTURE_INTERNAL_FORMAT = 0x1003;
const GL_TEXTURE_COMPRESSED = 0x86A1;

/// For reading the game's textures, loaded with its context current.
const TextureGl = struct {
    getError: *const fn () callconv(.winapi) u32,
    getIntegerv: *const fn (u32, *i32) callconv(.winapi) void,
    isTexture: *const fn (u32) callconv(.winapi) u8,
    bindTexture: *const fn (u32, u32) callconv(.winapi) void,
    pixelStorei: *const fn (u32, i32) callconv(.winapi) void,
    getTexLevelParameteriv: *const fn (u32, i32, u32, *i32) callconv(.winapi) void,
    getTexImage: *const fn (u32, i32, u32, u32, ?*anyopaque) callconv(.winapi) void,
    /// GL 1.3
    getCompressedTexImage: ?*const fn (u32, i32, ?*anyopaque) callconv(.winapi) void,
    /// GL 2.1, for pixel buffers the game left bound
    bindBuffer: ?*const fn (u32, u32) callconv(.winapi) void,

    fn load() ?TextureGl {
        var gl: TextureGl = undefined;
        const info = @typeInfo(TextureGl).@"struct";
        inline for (info.field_names, info.field_types) |name, Field| {
            const gl_name = std.fmt.comptimePrint("gl{c}{s}", .{ comptime std.ascii.toUpper(name[0]), name[1..] });
            @field(gl, name) = switch (@typeInfo(Field)) {
                .optional => |o| opengl.glProc(@typeInfo(o.child).pointer.child, gl_name),
                else => opengl.glProc(@typeInfo(Field).pointer.child, gl_name) orelse return null,
            };
        }
        return gl;
    }

    fn integer(self: TextureGl, name: u32) i32 {
        var out: i32 = 0;
        self.getIntegerv(name, &out);
        return out;
    }

    fn levelParameter(self: TextureGl, level: i32, name: u32) i32 {
        var out: i32 = 0;
        self.getTexLevelParameteriv(GL_TEXTURE_2D, level, name, &out);
        return out;
    }
};

/// The game's GL state a texture read touches.
const Saved = struct {
    texture: i32,
    pack_buffer: i32,
    pack: [4]i32,

    const pack_names = [_]u32{ GL_PACK_ROW_LENGTH, GL_PACK_SKIP_ROWS, GL_PACK_SKIP_PIXELS, GL_PACK_ALIGNMENT };

    /// And sets it up for tightly packed reads into memory.
    fn take(gl: TextureGl) Saved {
        var saved: Saved = .{ .texture = gl.integer(GL_TEXTURE_BINDING_2D), .pack_buffer = 0, .pack = undefined };
        for (pack_names, &saved.pack) |name, *value| value.* = gl.integer(name);
        for (pack_names) |name| gl.pixelStorei(name, if (name == GL_PACK_ALIGNMENT) 1 else 0);
        if (gl.bindBuffer) |bind| {
            saved.pack_buffer = gl.integer(GL_PIXEL_PACK_BUFFER_BINDING);
            bind(GL_PIXEL_PACK_BUFFER, 0);
        }
        return saved;
    }

    fn restore(self: Saved, gl: TextureGl) void {
        gl.bindTexture(GL_TEXTURE_2D, @bitCast(self.texture));
        for (pack_names, self.pack) |name, value| gl.pixelStorei(name, value);
        if (gl.bindBuffer) |bind| bind(GL_PIXEL_PACK_BUFFER, @bitCast(self.pack_buffer));
    }
};

/// What an uncompressed texture's read as: halves for float ones, else 8-bit.
const ReadAs = struct {
    format: u32,
    gl_type: u32 = GL_UNSIGNED_BYTE,

    fn of(internal: u32) ReadAs {
        return switch (internal) {
            // RGBA, RGB, R and RG 16 and 32 bit floats, R11G11B10 and RGB9E5
            0x881A, 0x881B, 0x8814, 0x8815, 0x822D, 0x822E, 0x822F, 0x8230, 0x8C3A, 0x8C3D => .{ .format = 10, .gl_type = GL_HALF_FLOAT },
            // sRGB
            0x8C41, 0x8C43 => .{ .format = 29 },
            else => .{ .format = 28 },
        };
    }
};

/// 0 for ones DXGI has nothing for.
fn dxgiFromGlCompressed(internal: u32) u32 {
    return switch (internal) {
        0x83F0, 0x83F1 => 71,
        0x8C4C, 0x8C4D => 72,
        0x83F2 => 74,
        0x8C4E => 75,
        0x83F3 => 77,
        0x8C4F => 78,
        0x8DBB => 80,
        0x8DBC => 81,
        0x8DBD => 83,
        0x8DBE => 84,
        0x8E8F => 95,
        0x8E8E => 96,
        0x8E8C => 98,
        0x8E8D => 99,
        else => 0,
    };
}

/// What a read asks GL for, by what the window holds.
const Pixels = struct {
    format: capture.Format = .rgba8,
    /// GL's internal format for it.
    native: u32 = 0x8058,
    gl_type: u32 = GL_UNSIGNED_BYTE,

    fn of(color_space: gfx.ColorSpace) Pixels {
        return switch (color_space) {
            .scrgb => .{ .format = .rgba16f, .native = 0x881A, .gl_type = GL_HALF_FLOAT },
            .hdr10 => .{ .format = .rgb10a2, .native = 0x8059, .gl_type = GL_UNSIGNED_INT_2_10_10_10_REV },
            else => .{},
        };
    }
};

const Copy = struct {
    /// A pixel buffer the read goes into, and a fence for when it's done.
    buffer: u32 = 0,
    size: usize = 0,
    sync: ?*anyopaque = null,
    busy: bool = false,
    width: u32 = 0,
    height: u32 = 0,
    pixels: Pixels = .{},
    color_space: gfx.ColorSpace = .srgb,
};

/// Loaded with our context current.
const Gl = struct {
    readPixels: *const fn (i32, i32, i32, i32, u32, u32, ?*anyopaque) callconv(.winapi) void,
    readBuffer: *const fn (u32) callconv(.winapi) void,
    flush: *const fn () callconv(.winapi) void,
    /// Null before GL 3.2, then reads wait.
    pbo: ?Pbo,

    const Pbo = struct {
        genBuffers: *const fn (i32, *u32) callconv(.winapi) void,
        deleteBuffers: *const fn (i32, *const u32) callconv(.winapi) void,
        bindBuffer: *const fn (u32, u32) callconv(.winapi) void,
        bufferData: *const fn (u32, isize, ?*const anyopaque, u32) callconv(.winapi) void,
        mapBuffer: *const fn (u32, u32) callconv(.winapi) ?[*]const u8,
        unmapBuffer: *const fn (u32) callconv(.winapi) u8,
        fenceSync: *const fn (u32, u32) callconv(.winapi) ?*anyopaque,
        clientWaitSync: *const fn (?*anyopaque, u32, u64) callconv(.winapi) u32,
        deleteSync: *const fn (?*anyopaque) callconv(.winapi) void,
    };

    fn load() ?Gl {
        return .{
            .readPixels = opengl.glProc(@typeInfo(@FieldType(Gl, "readPixels")).pointer.child, "glReadPixels") orelse return null,
            .readBuffer = opengl.glProc(@typeInfo(@FieldType(Gl, "readBuffer")).pointer.child, "glReadBuffer") orelse return null,
            .flush = opengl.glProc(@typeInfo(@FieldType(Gl, "flush")).pointer.child, "glFlush") orelse return null,
            .pbo = loadPbo(),
        };
    }

    fn loadPbo() ?Pbo {
        var pbo: Pbo = undefined;
        const info = @typeInfo(Pbo).@"struct";
        inline for (info.field_names, info.field_types) |name, Field| {
            @field(pbo, name) = opengl.glProc(@typeInfo(Field).pointer.child, std.fmt.comptimePrint("gl{c}{s}", .{ comptime std.ascii.toUpper(name[0]), name[1..] })) orelse return null;
        }
        return pbo;
    }
};

const RenderWindowFn = fn ([*c]c.ImGuiViewport, ?*anyopaque) callconv(.c) void;

/// ImGui's window callbacks can't find it any other way.
var active: ?*State = null;

pub fn init(frame: *const Frame) error{BackendFailed}!OpenGl {
    const native = opengl.fromFrame(frame) orelse return error.BackendFailed;
    const context = opengl.createContext(native.dc) orelse return error.BackendFailed;
    errdefer opengl.deleteContext(context);
    const before = opengl.Current.swap(native.dc, context) orelse return error.BackendFailed;
    defer before.restore();

    const state = std.heap.page_allocator.create(State) catch return error.BackendFailed;
    errdefer std.heap.page_allocator.destroy(state);
    state.* = .{ .window = frame.window, .dc = native.dc, .context = context, .format = opengl.pixelFormatOf(native.dc), .gl = Gl.load() };

    if (!c.cImGui_ImplOpenGL2_Init()) return error.BackendFailed;
    active = state;
    const pio = c.ImGui_GetPlatformIO();
    state.render_window = pio.*.Renderer_RenderWindow;
    pio.*.Renderer_CreateWindow = createWindow;
    pio.*.Renderer_DestroyWindow = destroyWindow;
    pio.*.Renderer_RenderWindow = renderWindow;
    pio.*.Renderer_SwapBuffers = swapBuffers;
    return .{ .state = state };
}

pub fn deinit(self: *OpenGl) void {
    const s = self.state;
    // Make ours current so ImGui deletes its objects from ours. Else none, deleting the context frees all
    const before = opengl.Current.swap(s.dc, s.context) orelse opengl.Current.swap(null, null);
    if (opengl.currentContext() == s.context) s.dropCopies();
    s.flipped.deinit(std.heap.page_allocator);
    s.read.deinit(std.heap.page_allocator);
    c.cImGui_ImplOpenGL2_Shutdown();
    if (before) |b| b.restore();
    opengl.deleteContext(s.context);
    if (active == s) active = null;
    std.heap.page_allocator.destroy(s);
}

/// The game replacing its context doesn't affect ours.
pub fn matches(self: *const OpenGl, frame: *const Frame) bool {
    return frame.api == .opengl and frame.window == self.state.window;
}

pub fn beginFrame(self: *OpenGl, frame: *const Frame) bool {
    const native = opengl.fromFrame(frame) orelse return false;
    const s = self.state;
    s.dc = native.dc;
    const before = opengl.Current.swap(s.dc, s.context) orelse return false;
    defer before.restore();
    c.cImGui_ImplOpenGL2_NewFrame();
    return true;
}

pub fn drawStarted(_: *OpenGl) void {}

pub fn render(self: *OpenGl, frame: *const Frame, draw_data: *c.ImDrawData, captures: *capture.Captures, readbacks: *readback.Queue) void {
    const s = self.state;
    s.readTexture(readbacks);
    const before = opengl.Current.swap(s.dc, s.context) orelse return;
    defer before.restore();
    s.copyAt(frame, .before, captures);
    c.cImGui_ImplOpenGL2_RenderDrawData(draw_data);
    s.copyAt(frame, .after, captures);
}

pub fn readingTexture(_: *const OpenGl) bool {
    return false;
}

pub fn poll(self: *OpenGl, frame: *const Frame, captures: *capture.Captures) void {
    const s = self.state;
    const pbo = (s.gl orelse return).pbo orelse return;
    const native = opengl.fromFrame(frame) orelse return;
    const before = opengl.Current.swap(native.dc, s.context) orelse return;
    defer before.restore();
    for (&s.copies, 0..) |*copy, i| {
        if (captures.check(@fromBackingInt(@intCast(i)), copy.busy)) s.land(pbo, copy, @fromBackingInt(@intCast(i)), captures);
    }
}

/// Puts the game's context back after.
pub fn renderPlatformWindows(self: *OpenGl, _: *const Frame) void {
    const s = self.state;
    const before = opengl.Current.swap(s.dc, s.context) orelse return;
    defer before.restore();
    c.ImGui_RenderPlatformWindowsDefault();
}

pub fn releaseTarget(_: *OpenGl) void {}

// Outside windows. Each keeps its DC in `RendererUserData`, null leaves it blank.

fn createWindow(viewport: [*c]c.ImGuiViewport) callconv(.c) void {
    const s = active orelse return;
    const hwnd = viewport.*.PlatformHandle orelse return;
    const format = s.format orelse return;
    const dc = opengl.windowDc(@ptrCast(hwnd)) orelse return;
    if (!opengl.setPixelFormat(dc, format)) {
        log.warn("An ImGui window can't take the game window's pixel format; it stays blank", .{});
        opengl.releaseWindowDc(@ptrCast(hwnd), dc);
        return;
    }
    viewport.*.RendererUserData = dc;
}

fn destroyWindow(viewport: [*c]c.ImGuiViewport) callconv(.c) void {
    const dc = viewport.*.RendererUserData orelse return;
    if (viewport.*.PlatformHandle) |hwnd| opengl.releaseWindowDc(@ptrCast(hwnd), dc);
    viewport.*.RendererUserData = null;
}

fn renderWindow(viewport: [*c]c.ImGuiViewport, arg: ?*anyopaque) callconv(.c) void {
    const s = active orelse return;
    const dc = viewport.*.RendererUserData orelse return;
    if (!opengl.makeCurrent(dc, s.context)) return;
    if (s.render_window) |f| f(viewport, arg);
}

fn swapBuffers(viewport: [*c]c.ImGuiViewport, _: ?*anyopaque) callconv(.c) void {
    const dc = viewport.*.RendererUserData orelse return;
    _ = opengl.swapBuffers(dc);
}
