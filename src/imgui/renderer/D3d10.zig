//! ImGui's D3D10 backend.

const D3d10 = @This();

const std = @import("std");

const gfx = @import("tuft_gfx");

const c = @import("../root.zig").c;

const com = gfx.com;
const d3d10 = gfx.d3d10;
const d3d11 = gfx.d3d11;
const Frame = gfx.Frame;
const hdr = @import("hdr.zig");
const capture = @import("../capture.zig");
const readback = @import("../readback.zig");

device: *anyopaque,
/// Dropped before resizes and on detach.
target: ?*d3d10.RenderTargetView = null,
target_owner: ?*anyopaque = null,
output: hdr.Output = .{},
/// Set when our texture for HDR couldn't be made, so it's drawn straight with the HDR shader instead.
straight_hdr: bool = false,
copies: [2]Copy = @splat(.{}),
texture: Copy = .{},
slot: readback.Slot = .{},

/// A staging texture the GPU copies a texture's mip into.
const Copy = struct {
    staging: ?*anyopaque = null,
    /// Multisampled textures get resolved into this first.
    resolve: ?*anyopaque = null,
    /// The staging texture's.
    desc: d3d10.Texture2DDesc = undefined,
    busy: bool = false,
    color_space: gfx.ColorSpace = .srgb,

    fn release(self: *Copy) void {
        if (self.staging) |s| com.release(s);
        if (self.resolve) |r| com.release(r);
        self.* = .{};
    }

    /// `mip` of `source`, an `ID3D10Texture2D`.
    fn take(self: *Copy, device: *d3d10.Device, source: *anyopaque, mip: u32) bool {
        const desc = d3d10.texture.desc(source);
        if (mip >= desc.mip_levels or (desc.sample_count > 1 and mip != 0)) return false;
        const width = readback.mipSide(desc.width, mip);
        const height = readback.mipSide(desc.height, mip);
        if (self.staging == null or self.desc.width != width or self.desc.height != height or self.desc.format != desc.format or self.desc.sample_count != desc.sample_count) {
            self.release();
            self.desc = .{ .width = width, .height = height, .format = desc.format, .sample_count = desc.sample_count };
            self.staging = device.createTexture2D(&.{ .width = width, .height = height, .format = desc.format, .usage = d3d11.USAGE_STAGING, .cpu_access_flags = d3d11.CPU_ACCESS_READ }) orelse return false;
            if (desc.sample_count > 1) self.resolve = device.createTexture2D(&.{ .width = width, .height = height, .format = desc.format }) orelse return false;
        }
        if (self.resolve) |r| {
            device.resolveSubresource(r, source, desc.format);
            device.copyResource(self.staging.?, r);
        } else {
            device.copySubresourceRegion(self.staging.?, source, mip);
        }
        self.busy = true;
        return true;
    }

    const Landed = union(enum) { waiting, failed, done: d3d10.MappedTexture2D };

    /// Unmap after `.done`.
    fn land(self: *Copy) Landed {
        var mapped: d3d10.MappedTexture2D = .{};
        const hr = d3d10.texture.mapNoWait(self.staging.?, &mapped);
        if (hr == d3d11.still_drawing) return .waiting;
        self.busy = false;
        return if (com.succeeded(hr)) .{ .done = mapped } else .failed;
    }
};

fn copyAt(self: *D3d10, native: d3d10.Native, frame: *const Frame, point: capture.Point, captures: *capture.Captures) void {
    if (!captures.want(point)) return;
    const copy = &self.copies[@backingInt(point)];
    if (copy.busy) return;
    var buffer: ?*anyopaque = null;
    if (!com.succeeded(native.swap_chain.getBuffer(0, &d3d10.IID_ID3D10Texture2D, &buffer))) return captures.failed(point);
    defer com.release(buffer.?);
    if (capture.Format.fromDxgi(d3d10.texture.desc(buffer.?).format) == .unknown or !copy.take(native.device, buffer.?, 0)) return captures.failed(point);
    copy.color_space = frame.color_space;
    captures.started(point);
}

fn readTexture(self: *D3d10, native: d3d10.Native, readbacks: *readback.Queue) void {
    if (self.slot.busy()) return;
    const request = readbacks.next(.d3d10) orelse return;
    self.slot.request = request;
    const texture = com.query(request.source.d3d10, &d3d10.IID_ID3D10Texture2D) orelse return self.slot.failed(.unsupported);
    defer com.release(texture);
    const desc = d3d10.texture.desc(texture);
    if (readback.rowBytes(desc.format, 1) == null or request.mip >= desc.mip_levels) return self.slot.failed(.unsupported);
    if (!self.texture.take(native.device, texture, request.mip)) self.slot.failed(.unreadable);
}

pub fn readingTexture(self: *const D3d10) bool {
    return self.slot.busy();
}

pub fn poll(self: *D3d10, _: *const Frame, captures: *capture.Captures) void {
    for (&self.copies, 0..) |*copy, i| {
        const point: capture.Point = @fromBackingInt(@intCast(i));
        if (!captures.check(point, copy.busy)) continue;
        switch (copy.land()) {
            .waiting => {},
            .failed => captures.failed(point),
            .done => |mapped| {
                defer d3d10.texture.unmap(copy.staging.?);
                const format = capture.Format.fromDxgi(copy.desc.format);
                captures.done(&.{
                    .point = point,
                    .width = copy.desc.width,
                    .height = copy.desc.height,
                    .pitch = mapped.row_pitch,
                    .format = format,
                    .native_format = copy.desc.format,
                    .color_space = copy.color_space,
                    .pixels = @as([*]const u8, @ptrCast(mapped.data.?))[0..capture.Image.size(copy.desc.width, copy.desc.height, mapped.row_pitch, format)],
                });
            },
        }
    }
    if (self.texture.busy) switch (self.texture.land()) {
        .waiting => {},
        .failed => self.slot.failed(.unreadable),
        .done => |mapped| {
            defer d3d10.texture.unmap(self.texture.staging.?);
            const d = self.texture.desc;
            const len = readback.size(d.format, d.width, d.height, mapped.row_pitch) orelse return self.slot.failed(.unsupported);
            self.slot.done(&.{
                .width = d.width,
                .height = d.height,
                .pitch = mapped.row_pitch,
                .format = d.format,
                .native_format = d.format,
                .pixels = @as([*]const u8, @ptrCast(mapped.data.?))[0..len],
            });
        },
    };
}

pub fn init(frame: *const Frame) error{BackendFailed}!D3d10 {
    if (!c.cImGui_ImplDX10_Init(@ptrCast(frame.device))) return error.BackendFailed;
    return .{ .device = frame.device };
}

pub fn deinit(self: *D3d10) void {
    self.releaseTarget();
    hdr.tuft_imgui_hdr_release();
    c.cImGui_ImplDX10_Shutdown();
}

pub fn matches(self: *const D3d10, frame: *const Frame) bool {
    return frame.api == .d3d10 and frame.device == self.device;
}

pub fn beginFrame(self: *D3d10, frame: *const Frame) bool {
    const native = d3d10.fromFrame(frame) orelse return false;
    _ = self.renderTarget(native) orelse return false;
    if (self.output.update(frame)) self.output.applyD3d();
    c.cImGui_ImplDX10_NewFrame();
    return true;
}

/// HDR shader for the game window only.
/// HDR's drawn through a texture of ours, else with the HDR shader. Game window only.
pub fn drawStarted(self: *D3d10) void {
    if (self.output.mode() != 0 and self.straight_hdr) hdr.drawFirst(hdr.d3d10_callback, null);
}

pub fn render(self: *D3d10, frame: *const Frame, draw_data: *c.ImDrawData, captures: *capture.Captures, readbacks: *readback.Queue) void {
    const native = d3d10.fromFrame(frame) orelse return;
    self.readTexture(native, readbacks);
    const target = self.target orelse return;
    self.copyAt(native, frame, .before, captures);
    const through = !self.straight_hdr and self.output.mode() != 0 and
        hdr.tuft_imgui_hdr_dx10_begin(native.device, target);
    if (!through) native.device.setRenderTarget(target);
    c.cImGui_ImplDX10_RenderDrawData(draw_data);
    if (through) hdr.tuft_imgui_hdr_dx10_end(native.device, target);
    // Couldn't make our texture, so next frame draws straight with the HDR shader
    if (self.output.mode() != 0 and !through and !self.straight_hdr) self.straight_hdr = true;
    self.copyAt(native, frame, .after, captures);
}

/// Puts the game's render targets back.
pub fn renderPlatformWindows(_: *D3d10, frame: *const Frame) void {
    const native = d3d10.fromFrame(frame) orelse return;
    var saved = native.device.saveRenderTargets();
    defer saved.restore(native.device);
    c.ImGui_RenderPlatformWindowsDefault();
}

pub fn releaseTarget(self: *D3d10) void {
    for (&self.copies) |*copy| copy.release();
    self.texture.release();
    self.slot.failed(.dropped);
    if (self.target) |t| com.release(t);
    self.target = null;
    self.target_owner = null;
}

fn renderTarget(self: *D3d10, native: d3d10.Native) ?*d3d10.RenderTargetView {
    if (self.target_owner != @as(*anyopaque, native.swap_chain)) self.releaseTarget();
    if (self.target) |t| return t;

    var buffer: ?*anyopaque = null;
    if (!com.succeeded(native.swap_chain.getBuffer(0, &d3d10.IID_ID3D10Texture2D, &buffer))) return null;
    defer com.release(buffer.?);

    var view: ?*d3d10.RenderTargetView = null;
    if (!com.succeeded(native.device.createRenderTargetView(buffer.?, &view))) return null;
    self.target = view;
    self.target_owner = native.swap_chain;
    return view;
}
