//! Code found by a byte pattern, then maybe moved from, like `sig("48 8B 05 ??", Rip)`. Or by text it
//! uses, like `str("fdk::ui::Manager::LoadLayout", Function)`, which carries across builds when bytes don't.

const Sig = @This();

const std = @import("std");

const root = @import("root.zig");
const Module = root.Module;
const Address = root.Address;
const originals = @import("originals.zig");
const AddressSource = originals.AddressSource;
const Sources = originals.Sources;
const refs = @import("refs.zig");
const functions = @import("functions.zig");
const sys = @import("tuft_sys");

const log = std.log.scoped(.tuft_mem);
const addr_digits = std.fmt.comptimePrint("{d}", .{@sizeOf(usize) * 2});

/// Has to match exactly once, unless `first_match`, then `resolve` runs from the match.
pattern: []const u8 = "",
/// Instead of `pattern`, the instruction that points at this text, a string of its own in the module.
refers: ?[]const u8 = null,
resolve: []const Step = &.{},
/// Null is the game's exe.
module: ?[]const u8 = null,
/// Empty is the whole image.
section: []const u8 = ".text",
/// Takes the first match even if there are more, `FirstMatch` in text.
first_match: bool = false,
/// Which copies it may be found in, `Sources(Live, Disk)` in text. Null leaves it to whoever looks.
sources: ?Sources = null,

/// Most steps a sig takes in location text or a schema, since they're gathered on the stack.
pub const max_steps = 16;

/// In ZON it's `.rip`, `.follow`, `.rel32`, `.function`, `.abs` or `.{ .offset = n }`.
pub const Step = union(enum) {
    offset: isize,
    /// Where the instruction here points, see `tuft_mem.Address.rip`.
    rip,
    /// Through a jmp or call here, for thunks.
    follow,
    /// Where the 32-bit relative offset here points, see `tuft_mem.Address.rel32`.
    rel32,
    /// The start of the function this is in, see `tuft_mem.Address.function`.
    function,
    /// The address the instruction uses outright, see `tuft_mem.Address.abs`.
    abs,
};

/// `name` is what the scan gets logged as. Scans every time, so keep the result.
pub fn locate(self: Sig, name: []const u8) Address {
    return self.locateWith(name, .all);
}

/// Live memory first, then each allowed copy. Stops at multiple matches too, since that's a loose sig.
pub fn locateWith(self: Sig, name: []const u8, allowed: Sources) Address {
    const use = self.sources orelse allowed;
    // The copy it was found in last time first, so a hooked sig doesn't rescan live memory every run
    if (self.cachedSource(use)) |source| {
        const match = self.findIn(name, source);
        if (match.unwrap()) |at| return logged(name, self.fromIn(name, at, source)) else |_| {}
    }
    var last: ?Address = null;
    for (AddressSource.order) |source| {
        if (!use.has(source)) continue;
        const match = self.findIn(name, source);
        const at = match.unwrap() catch |err| switch (err) {
            error.PatternNotUnique => return match,
            // A copy that isn't there says less than a miss somewhere else
            error.NoOriginalCopy => {
                if (last == null) last = match;
                continue;
            },
            else => {
                last = match;
                continue;
            },
        };
        return logged(name, self.fromIn(name, at, source));
    }
    return last orelse .fail(error.PatternNotFound);
}

/// Where it leads, once its steps are done, like a `Rip` call's target rather than the call.
fn logged(name: []const u8, out: Address) Address {
    if (out.unwrap()) |at| log.info("{s}: 0x{x:0>" ++ addr_digits ++ "}", .{ name, at }) else |_| {}
    return out;
}

/// A copy past live that the scan cache says it was found in, if `use` allows it.
fn cachedSource(self: Sig, use: Sources) ?AddressSource {
    var stack: [1024]u8 = undefined;
    var first: std.heap.BufferFirstAllocator = .init(&stack, std.heap.smp_allocator);
    const gpa = first.allocator();
    const k = self.key(gpa) catch return null;
    defer gpa.free(k);
    // Copies scan the same range, which is `.text` for whole-image sigs
    const r = (if (self.section.len == 0) self.codeRange() else self.range()) catch return null;
    const hit = root.scans.cached(r.start, r.len, k, self.first_match) orelse return null;
    return if (hit.source != .live and use.has(hit.source)) hit.source else null;
}

/// What it's known by in scans and the cache: the pattern as scans format it, or its text in quotes.
pub fn key(self: Sig, gpa: std.mem.Allocator) ![]u8 {
    if (self.refers) |text| return std.fmt.allocPrint(gpa, "\"{s}\"", .{text});
    const p = try root.pattern.parseAlloc(gpa, self.pattern);
    defer gpa.free(p);
    return root.scans.formatAlloc(gpa, p);
}

/// A string anchor's text, from its `key`. Null for a pattern.
pub fn textOfKey(k: []const u8) ?[]const u8 {
    if (k.len < 2 or k[0] != '"' or k[k.len - 1] != '"') return null;
    return k[1 .. k.len - 1];
}

/// Where it's looked for in live memory: text references in code, so `.text` when it's the whole image.
pub fn searched(self: Sig) !root.Range {
    return if (self.refers != null and self.section.len == 0) self.codeRange() else self.range();
}

/// Just the match, before `resolve`, in live memory.
pub fn find(self: Sig, name: []const u8) Address {
    return self.findIn(name, .live);
}

/// Just the match, before `resolve`, in one copy. Whole-image sigs look in `.text`, copies only have code.
pub fn findIn(self: Sig, name: []const u8, source: AddressSource) Address {
    if (self.refers) |text| return self.findRef(name, text, source);
    const r = (if (source != .live and self.section.len == 0) self.codeRange() else self.range()) catch |err| return failed(name, err);
    var stack: [1024]u8 = undefined;
    var first: std.heap.BufferFirstAllocator = .init(&stack, std.heap.smp_allocator);
    const gpa = first.allocator();
    const p = root.pattern.parseAlloc(gpa, self.pattern) catch |err| return failed(name, err);
    defer gpa.free(p);
    // Misses are only debug, since another copy may have it and callers say what failed
    const copy = r.from(source);
    return if (self.first_match) copy.scanPatternFirst(name, p) else copy.scanPattern(name, p);
}

/// The instruction pointing at `text`, checked where it was last time first. Reported like a scan.
fn findRef(self: Sig, name: []const u8, text: []const u8, source: AddressSource) Address {
    const r = self.searched() catch |err| return failed(name, err);
    const started = sys.clock.nanos();
    var arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const k = self.key(a) catch |err| return failed(name, err);
    const code = refs.codeOf(r.start, r.len, source) orelse return failed(name, if (source == .live) error.Unreadable else error.NoOriginalCopy);
    const data = refs.dataOf(a, r.start) catch |err| return failed(name, err);
    var outcome: root.scans.Outcome = .not_found;
    var found: usize = 0;
    var matches: usize = 0;
    cached: {
        const hit = root.scans.cached(r.start, r.len, k, self.first_match) orelse break :cached;
        if (hit.source != source) break :cached;
        if (refs.pointsAtText(code, r.start, hit.at, data, text)) {
            outcome = .found;
            found = hit.at;
            matches = 1;
        } else root.scans.remember(r.start, r.len, k, self.first_match, null);
    }
    if (outcome != .found) {
        const all = refs.find(a, code, r.start, data, text, max_refs) catch |err| return failed(name, err);
        matches = all.len;
        if (all.len > 0) {
            found = all[0];
            outcome = if (all.len == 1 or self.first_match or self.oneFunction(all)) .found else .not_unique;
        }
        if (outcome == .found) root.scans.remember(r.start, r.len, k, self.first_match, .{ .at = found, .source = source });
    }
    root.scans.report(&.{
        .name = name,
        .pattern = k,
        .start = r.start,
        .len = r.len,
        .source = source,
        .first_match = self.first_match,
        .outcome = outcome,
        .address = found,
        .ns = sys.clock.nanos() -| started,
    });
    return switch (outcome) {
        .found => Address.at(found).withSource(source),
        .not_found => failed(name, error.PatternNotFound),
        .not_unique => failed(name, error.PatternNotUnique),
    };
}

/// Going to the function they're in, whether they're all in the same one, since a function can use its
/// text more than once.
fn oneFunction(self: Sig, all: []const usize) bool {
    if (self.resolve.len == 0 or self.resolve[0] != .function) return false;
    const base = sys.module.containingBase(all[0]) orelse return false;
    const first = functions.startOf(.local, base, all[0]) catch return false;
    for (all[1..]) |at| {
        if ((functions.startOf(.local, base, at) catch return false) != first) return false;
    }
    return true;
}

/// References looked for before giving up on one being the only one.
const max_refs = 64;

/// Where it's scanned.
pub fn range(self: Sig) !root.Range {
    const module = if (self.module) |m| try Module.find(m) else Module.main();
    return if (self.section.len == 0) module.range() else module.section(self.section);
}

fn codeRange(self: Sig) !root.Range {
    const module = if (self.module) |m| try Module.find(m) else Module.main();
    return module.text();
}

/// Runs `resolve` from a match in live memory.
pub fn from(self: Sig, name: []const u8, match: usize) Address {
    return self.fromIn(name, match, .live);
}

/// Runs `resolve` from a match, reading code from the copy it was found in.
pub fn fromIn(self: Sig, name: []const u8, match: usize, source: AddressSource) Address {
    var a: Address = Address.at(match).withSource(source);
    for (self.resolve) |step| a = switch (step) {
        .offset => |n| a.offset(n),
        .rip => a.rip(),
        .follow => a.follow(),
        .rel32 => a.rel32(),
        .function => a.function(),
        .abs => a.abs(),
    };
    _ = a.unwrap() catch |err| return failed(name, err);
    return a;
}

fn failed(name: []const u8, err: anyerror) Address {
    log.debug("{s}: {t}", .{ name, err });
    return .fail(err);
}

/// As `tuft_mem.Location` text, like `sig("48 8B 05 ??", FirstMatch, Rip, Section(".text"))`.
pub fn format(self: Sig, w: *std.Io.Writer) std.Io.Writer.Error!void {
    if (self.refers) |text| try w.print("str(\"{s}\"", .{text}) else try w.print("sig(\"{s}\"", .{self.pattern});
    if (self.first_match) try w.writeAll(", FirstMatch");
    for (self.resolve) |step| switch (step) {
        .offset => |n| try w.print(", Offset({d})", .{n}),
        .rip => try w.writeAll(", Rip"),
        .follow => try w.writeAll(", Follow"),
        .rel32 => try w.writeAll(", Rel32"),
        .function => try w.writeAll(", Function"),
        .abs => try w.writeAll(", Abs"),
    };
    if (self.sources) |s| try w.print(", {f}", .{s});
    if (self.module) |m| try w.print(", Module(\"{s}\")", .{m});
    if (self.section.len > 0) try w.print(", Section(\"{s}\")", .{self.section});
    try w.writeByte(')');
}

test "as location text" {
    const s: Sig = .{ .pattern = "48 8B ??", .resolve = &.{ .rip, .{ .offset = -8 }, .abs }, .module = "kai.exe" };
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("sig(\"48 8B ??\", Rip, Offset(-8), Abs, Module(\"kai.exe\"), Section(\".text\"))", try std.fmt.bufPrint(&buf, "{f}", .{s}));
    const more: Sig = .{ .pattern = "90", .first_match = true, .sources = .{ .snapshot = false }, .section = "" };
    try std.testing.expectEqualStrings("sig(\"90\", FirstMatch, Sources(Live, Disk))", try std.fmt.bufPrint(&buf, "{f}", .{more}));
    const text: Sig = .{ .refers = "fdk::Camera::update", .resolve = &.{.function}, .section = "" };
    try std.testing.expectEqualStrings("str(\"fdk::Camera::update\", Function)", try std.fmt.bufPrint(&buf, "{f}", .{text}));
}

test "falls through the copies" {
    const text = try Module.main().text();
    // A pattern from live code, put in a fake disk copy somewhere else in .text
    const Copies = struct {
        var buf: []u8 = &.{};
        var start: usize = 0;
        fn provide(s: usize, len: usize) ?[*]const u8 {
            if (s < start or s + len > start + buf.len) return null;
            return buf[s - start ..].ptr;
        }
    };
    const copy = try std.testing.allocator.dupe(u8, @as([*]const u8, @ptrFromInt(text.start))[0..text.len]);
    defer std.testing.allocator.free(copy);
    Copies.buf = copy;
    Copies.start = text.start;
    const marker = [_]u8{ 0xF1, 0xE2, 0xD3, 0xC4, 0xB5, 0xA6, 0x97, 0x88, 0x79, 0x6A, 0x5B, 0x4C, 0x3D };
    const at = copy.len / 3;
    @memcpy(copy[at..][0..marker.len], &marker);
    const previous = originals.setProvider(.disk, Copies.provide);
    defer _ = originals.setProvider(.disk, previous);

    const sig: Sig = .{ .pattern = "F1 E2 D3 C4 B5 A6 97 88 79 6A 5B 4C 3D" };
    const found = sig.locate("marker");
    try std.testing.expectEqual(text.start + at, try found.unwrap());
    try std.testing.expectEqual(.disk, found.source);
    try std.testing.expectError(error.PatternNotFound, sig.locateWith("marker", .live_only).unwrap());
    // The sig's own say wins
    const live_only: Sig = .{ .pattern = sig.pattern, .sources = .live_only };
    try std.testing.expectError(error.PatternNotFound, live_only.locate("marker").unwrap());

    // More than once stops there, unless it takes the first
    @memcpy(copy[at + 64 ..][0..marker.len], &marker);
    try std.testing.expectError(error.PatternNotUnique, sig.locate("marker").unwrap());
    const first: Sig = .{ .pattern = sig.pattern, .first_match = true };
    try std.testing.expectEqual(text.start + at, try first.locate("marker").unwrap());
}

/// Points at a string no other code has, for finding it by.
noinline fn anchored() usize {
    const text: [*:0]const u8 = "tuft str anchor 7f3a";
    std.mem.doNotOptimizeAway(text);
    return 1;
}

test "found by the text its code uses, then back to where the function starts" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    std.mem.doNotOptimizeAway(anchored());
    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    const module = Module.containing(@intFromPtr(&anchored)) catch return error.SkipZigTest;
    // Made here, since the literal itself would be a second reference to it
    var text = "a3f7 rohcna rts tfut".*;
    std.mem.reverse(u8, &text);
    const s: Sig = .{ .refers = &text, .module = module.name(&name_buf).?, .section = "", .resolve = &.{.function} };
    if (@sizeOf(usize) == 8) {
        try std.testing.expectEqual(@intFromPtr(&anchored), try s.locate("anchored").unwrap());
    } else {
        // x86 has no unwind table, so going back to the start is only a guess. The use itself is exact
        const use: Sig = .{ .refers = &text, .module = s.module, .section = "", .first_match = true };
        const at = try use.locate("anchored").unwrap();
        try std.testing.expect(at > @intFromPtr(&anchored) and at - @intFromPtr(&anchored) < 256);
    }
    // Only a string of its own counts
    const tail: Sig = .{ .refers = text[5..], .module = s.module, .section = "" };
    try std.testing.expectError(error.PatternNotFound, tail.locate("tail").unwrap());
}
