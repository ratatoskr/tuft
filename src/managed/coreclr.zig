//! CoreCLR reflection: joins the running runtime and queries an embedded C# helper (`zig build coreclr`).
//! Objects move with the GC, so hold them with `newHandle` and resolve with `handleTarget`.
//! `Class` and `Type` are both MethodTables. `changes` bumps when plugins unload and handles go stale.

const std = @import("std");
const sys = @import("tuft_sys");
/// salamander's hosting, for `lastStatus` and its codes when joining fails.
pub const clr = @import("salamander_clr");
const schema = @import("reflect_schema");
const h = @import("handles.zig");

/// The helper's IL, which only differs by pointer size.
pub const helper = if (@sizeOf(usize) == 8) @embedFile("coreclr/bin/Tuft.CoreClr.64.dll") else @embedFile("coreclr/bin/Tuft.CoreClr.32.dll");

const Domain = h.Domain;
const Assembly = h.Assembly;
const Image = h.Image;
const Class = h.Class;
const Field = h.Field;
const Method = h.Method;
const Type = h.Type;
const Object = h.Object;
const String = h.String;
const Thread = h.Thread;
const Name = ?[*:0]const u8;
const Iter = *?*anyopaque;

/// The runtime's library, there once a game's started one.
pub const modules = [_][]const u8{clr.fxr.coreclr_name};

/// The running runtime must be at least this version to join.
const runtime_config =
    \\{"runtimeOptions":{"tfm":"net10.0","rollForward":"LatestMajor","framework":{"name":"Microsoft.NETCore.App","version":"10.0.0"}}}
;

pub const OpenError = error{
    /// No CoreCLR in this process
    NotRunning,
    /// Ours wasn't loaded, see `clr.lastStatus`
    HelperFailed,
    /// Its config file couldn't be written to `dir`
    ConfigFailed,
} || clr.Error;

pub const CoreClr = struct {
    reflector: schema.Reflector,
    cache: *Cache,

    pub const Options = struct {
        /// Where to write the small config file hostfxr needs to join, like a cache folder.
        dir: []const u8,
        /// Start a runtime if there isn't one, which only tests should.
        start: bool = false,
        /// Gets hostfxr's own messages about what went wrong.
        messages: ?*std.Io.Writer = null,
    };

    /// Joins this process's CoreCLR and loads the helper. Lives for the process, as must `a`.
    pub fn open(a: std.mem.Allocator, io: std.Io, options: Options) OpenError!CoreClr {
        if (!options.start and !clr.running()) return error.NotRunning;
        const config = try std.fs.path.join(a, &.{ options.dir, "tuft-coreclr.runtimeconfig.json" });
        defer a.free(config);
        std.Io.Dir.cwd().createDirPath(io, options.dir) catch return error.ConfigFailed;
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = config, .data = runtime_config }) catch return error.ConfigFailed;
        const host = try clr.Host.open(a, io, .{ .runtime_config = config, .join_only = !options.start, .messages = options.messages });
        // Fails harmlessly if already loaded by an earlier open in this process
        host.loadBytes(helper, null) catch {};
        const open_fn = host.function(*const fn () callconv(clr.cc) schema.Reflector, a, "Tuft.CoreClr.Exports, Tuft.CoreClr", "Open") catch return error.HelperFailed;
        const reflector = open_fn();
        if (reflector.table == null) return error.HelperFailed;
        const cache = try a.create(Cache);
        cache.* = .{ .a = a, .changes = @ptrFromInt(reflector.changes()) };
        cache.seen = @atomicLoad(u32, cache.changes, .acquire);
        return .{ .reflector = reflector, .cache = cache };
    }

    /// Helper results only last till its next call, so names and lists are copied and kept.
    const Cache = struct {
        a: std.mem.Allocator,
        lock: sys.sync.Mutex = .{},
        /// The helper's counter; bumps when handles may mean something else, like after a plugin unload.
        changes: *const u32,
        seen: u32 = 0,
        names: std.AutoHashMapUnmanaged(Key, [:0]const u8) = .empty,
        lists: std.AutoHashMapUnmanaged(Key, []const usize) = .empty,
        sizes: std.AutoHashMapUnmanaged(usize, u32) = .empty,
        /// GCHandles, which are pointers, by the `u32` handles callers get, less one. 0 is a free slot.
        handles: std.ArrayList(usize) = .empty,

        const Key = struct { what: What, handle: usize };
        const What = enum(u8) { assembly, type, namespace, full_name, field, method, types, fields, methods, params, il_fields };

        /// Under `lock`. Drops stale lookups but leaves names and lists callers may still hold.
        fn catchUp(c: *Cache) void {
            const now = @atomicLoad(u32, c.changes, .acquire);
            if (now == c.seen) return;
            c.seen = now;
            c.names.clearRetainingCapacity();
            c.lists.clearRetainingCapacity();
            c.sizes.clearRetainingCapacity();
        }
    };

    /// Goes up whenever what was found before could be gone, like a method's code.
    pub fn changes(self: *const CoreClr) u32 {
        return @atomicLoad(u32, self.cache.changes, .acquire);
    }

    fn name(self: *const CoreClr, what: Cache.What, handle: usize, comptime get: anytype) Name {
        if (handle == 0) return null;
        const c = self.cache;
        c.lock.lock();
        defer c.lock.unlock();
        c.catchUp();
        const key: Cache.Key = .{ .what = what, .handle = handle };
        if (c.names.get(key)) |n| return n.ptr;
        const text = c.a.dupeSentinel(u8, get(self.reflector, handle), 0) catch return null;
        c.names.put(c.a, key, text) catch {
            c.a.free(text);
            return null;
        };
        return text.ptr;
    }

    fn list(self: *const CoreClr, what: Cache.What, handle: usize, comptime get: anytype) []const usize {
        const c = self.cache;
        c.lock.lock();
        defer c.lock.unlock();
        c.catchUp();
        const key: Cache.Key = .{ .what = what, .handle = handle };
        if (c.lists.get(key)) |l| return l;
        const items = c.a.dupe(usize, get(self.reflector, handle)) catch return &.{};
        c.lists.put(c.a, key, items) catch {
            c.a.free(items);
            return &.{};
        };
        return items;
    }

    fn of(comptime T: type, handle: usize) ?*T {
        return if (handle == 0) null else @ptrFromInt(handle);
    }

    fn id(p: anytype) usize {
        return @intFromPtr(p);
    }

    // The runtime sets up calling threads itself, so attach has nothing to do

    pub fn started(_: *const CoreClr) bool {
        return true;
    }

    pub fn domain(self: *const CoreClr) ?*Domain {
        return @ptrCast(self.cache);
    }

    pub fn attach(self: *const CoreClr) ?*Thread {
        return @ptrCast(self.cache);
    }

    pub fn detach(_: *const CoreClr, _: *Thread) void {}

    /// Any non-fiber thread can call in. Not fibers: deleting one that called in makes CoreCLR
    /// tear down its still-running thread, killing the process.
    pub fn attachedHere(_: *const CoreClr) bool {
        return !sys.fiber.inFiber();
    }

    pub fn assemblies(self: *const CoreClr, allocator: std.mem.Allocator) ![]*Assembly {
        // Fresh each time, since more load as the game goes
        const got = self.reflector.assemblies();
        const out = try allocator.alloc(*Assembly, got.len);
        var n: usize = 0;
        for (got) |a| if (of(Assembly, a)) |p| {
            out[n] = p;
            n += 1;
        };
        return allocator.realloc(out, n);
    }

    pub fn assemblyImage(_: *const CoreClr, a: *Assembly) ?*Image {
        return @ptrCast(a);
    }

    pub fn imageName(self: *const CoreClr, i: *Image) Name {
        return self.name(.assembly, id(i), schema.Reflector.assemblyName);
    }

    pub fn classCount(self: *const CoreClr, i: *Image) usize {
        return self.list(.types, id(i), schema.Reflector.types).len;
    }

    pub fn classAt(self: *const CoreClr, i: *Image, n: usize) ?*Class {
        const all = self.list(.types, id(i), schema.Reflector.types);
        return if (n < all.len) of(Class, all[n]) else null;
    }

    pub fn findClass(self: *const CoreClr, i: *Image, namespace: [*:0]const u8, class_name: [*:0]const u8) ?*Class {
        return of(Class, self.reflector.findType(id(i), std.mem.span(namespace), std.mem.span(class_name)));
    }

    pub fn className(self: *const CoreClr, c: *Class) Name {
        return self.name(.type, id(c), schema.Reflector.typeName);
    }

    pub fn classNamespace(self: *const CoreClr, c: *Class) Name {
        return self.name(.namespace, id(c), schema.Reflector.typeNamespace);
    }

    pub fn classParent(self: *const CoreClr, c: *Class) ?*Class {
        return of(Class, self.reflector.typeParent(id(c)));
    }

    /// The fields `m`'s IL reads or writes, in order.
    pub fn ilFields(self: *const CoreClr, m: *Method) []const usize {
        return self.list(.il_fields, id(m), schema.Reflector.ilFields);
    }

    pub fn classOuter(self: *const CoreClr, c: *Class) ?*Class {
        return of(Class, self.reflector.typeOuter(id(c)));
    }

    pub fn classImage(self: *const CoreClr, c: *Class) ?*Image {
        return of(Image, self.reflector.typeAssembly(id(c)));
    }

    pub fn instanceSize(self: *const CoreClr, c: *Class) i32 {
        return self.reflector.instanceSize(id(c));
    }

    pub fn isValueType(self: *const CoreClr, c: *Class) bool {
        return self.reflector.isValueType(id(c));
    }

    pub fn classType(_: *const CoreClr, c: *Class) ?*Type {
        return @ptrCast(c);
    }

    pub fn typeClass(_: *const CoreClr, t: *Type) ?*Class {
        return @ptrCast(t);
    }

    /// `iter` holds where it's up to, plus one.
    fn nextIn(all: []const usize, iter: Iter) usize {
        const at: usize = @intFromPtr(iter.*);
        if (at >= all.len) return 0;
        iter.* = @ptrFromInt(at + 1);
        return all[at];
    }

    pub fn nextField(self: *const CoreClr, c: *Class, iter: Iter) ?*Field {
        return of(Field, nextIn(self.list(.fields, id(c), schema.Reflector.fields), iter));
    }

    pub fn nextMethod(self: *const CoreClr, c: *Class, iter: Iter) ?*Method {
        return of(Method, nextIn(self.list(.methods, id(c), schema.Reflector.methods), iter));
    }

    pub fn findMethod(self: *const CoreClr, c: *Class, method_name: [*:0]const u8, args: i32) ?*Method {
        const want = std.mem.span(method_name);
        for (self.list(.methods, id(c), schema.Reflector.methods)) |m| {
            const p = of(Method, m) orelse continue;
            if (!std.mem.eql(u8, std.mem.span(self.methodName(p) orelse continue), want)) continue;
            if (args >= 0 and self.paramCount(p) != args) continue;
            return p;
        }
        return null;
    }

    pub fn fieldName(self: *const CoreClr, f: *Field) Name {
        return self.name(.field, id(f), schema.Reflector.fieldName);
    }

    /// `maxInt` for statics, which `staticAddress` finds instead.
    pub fn fieldOffset(self: *const CoreClr, f: *Field) usize {
        const offset = self.reflector.fieldOffset(id(f));
        return if (offset < 0) std.math.maxInt(usize) else @intCast(offset);
    }

    pub fn fieldType(self: *const CoreClr, f: *Field) ?*Type {
        return of(Type, self.reflector.fieldType(id(f)));
    }

    pub fn fieldFlags(self: *const CoreClr, f: *Field) u32 {
        return self.reflector.fieldFlags(id(f));
    }

    pub fn fieldClass(self: *const CoreClr, f: *Field) ?*Class {
        return of(Class, self.reflector.fieldOwner(id(f)));
    }

    /// Where a static field is, or null for a thread static or a const.
    pub fn staticAddress(self: *const CoreClr, f: *Field) ?usize {
        const at = self.reflector.staticAddress(id(f));
        return if (at == 0) null else at;
    }

    /// One of its values' size, for copying it.
    fn typeSize(self: *const CoreClr, t: usize) u32 {
        const c = self.cache;
        c.lock.lock();
        defer c.lock.unlock();
        c.catchUp();
        if (c.sizes.get(t)) |s| return s;
        const s = self.reflector.typeSize(t);
        c.sizes.put(c.a, t, s) catch {};
        return s;
    }

    fn copyField(self: *const CoreClr, f: *Field, from: usize, out: *anyopaque) void {
        const size = self.typeSize(id(self.fieldType(f) orelse return));
        const src: [*]const u8 = @ptrFromInt(from);
        @memcpy(@as([*]u8, @ptrCast(out))[0..size], src[0..size]);
    }

    pub fn staticValue(self: *const CoreClr, f: *Field, out: *anyopaque) bool {
        self.copyField(f, self.staticAddress(f) orelse return false, out);
        return true;
    }

    /// Statics aren't in one block under CoreCLR, so `staticAddress` finds each.
    pub fn staticData(_: *const CoreClr, _: *Class) ?usize {
        return null;
    }

    /// Read straight from the object; needs nothing from the GC.
    pub fn fieldValue(self: *const CoreClr, o: *Object, f: *Field, out: *anyopaque) void {
        const offset = self.fieldOffset(f);
        if (offset == std.math.maxInt(usize)) return;
        self.copyField(f, @intFromPtr(o) + offset, out);
    }

    /// Through the runtime, since writing a reference needs the garbage collector to hear about it.
    pub fn setFieldValue(self: *const CoreClr, o: *Object, f: *Field, value: ?*anyopaque) void {
        self.reflector.setFieldValue(id(f), id(o), @intFromPtr(value));
    }

    /// The runtime keeps it, so `free` does nothing.
    pub fn typeNameOwned(self: *const CoreClr, t: *Type) ?[*:0]u8 {
        return @constCast(self.name(.full_name, id(t), schema.Reflector.typeFullName));
    }

    pub fn free(_: *const CoreClr, _: ?*anyopaque) void {}

    pub fn typeKind(self: *const CoreClr, t: *Type) h.ElementType {
        return @fromBackingInt(self.reflector.elementType(id(t)));
    }

    pub fn methodName(self: *const CoreClr, m: *Method) Name {
        return self.name(.method, id(m), schema.Reflector.methodName);
    }

    pub fn paramCount(self: *const CoreClr, m: *Method) u32 {
        return @intCast(self.list(.params, id(m), schema.Reflector.paramTypes).len);
    }

    pub fn paramType(self: *const CoreClr, m: *Method, i: u32) ?*Type {
        const all = self.list(.params, id(m), schema.Reflector.paramTypes);
        return if (i < all.len) of(Type, all[i]) else null;
    }

    pub fn returnType(self: *const CoreClr, m: *Method) ?*Type {
        return of(Type, self.reflector.returnType(id(m)));
    }

    pub fn methodClass(self: *const CoreClr, m: *Method) ?*Class {
        return of(Class, self.reflector.methodOwner(id(m)));
    }

    /// Reflection dispatches by itself.
    pub fn virtualMethod(_: *const CoreClr, _: *Object, m: *Method) ?*Method {
        return m;
    }

    pub fn methodFlags(self: *const CoreClr, m: *Method) u32 {
        return self.reflector.methodFlags(id(m));
    }

    pub fn methodImplFlags(self: *const CoreClr, m: *Method) u32 {
        return self.reflector.methodImplFlags(id(m));
    }

    /// May be a stub the runtime retargets, but calls always go through it, so hook this.
    pub fn methodPointer(self: *const CoreClr, m: *Method) ?usize {
        const at = self.reflector.methodPointer(id(m));
        return if (at == 0) null else at;
    }

    // Objects, read straight from memory, since their layout's been the same since .NET Core 1

    const word = @sizeOf(usize);

    /// Every object starts with its MethodTable.
    pub fn objectClass(_: *const CoreClr, o: *Object) ?*Class {
        const mt: *const usize = @ptrCast(@alignCast(o));
        return of(Class, mt.*);
    }

    /// A boxed value starts right after the MethodTable.
    pub fn unbox(_: *const CoreClr, o: *Object) ?*anyopaque {
        return @ptrFromInt(@intFromPtr(o) + word);
    }

    /// Its length as an i32, then its UTF-16.
    pub fn stringChars(_: *const CoreClr, s: *String) []const u16 {
        const at = @intFromPtr(s);
        const len: *const i32 = @ptrFromInt(at + word);
        const chars: [*]const u16 = @ptrFromInt(at + word + 4);
        return chars[0..@intCast(@max(0, len.*))];
    }

    /// Its length, a word wide with padding, then its items.
    pub fn arrayLength(_: *const CoreClr, array: *Object) usize {
        const len: *const u32 = @ptrFromInt(@intFromPtr(array) + word);
        return len.*;
    }

    pub const array_items_offset = 2 * word;

    // Through the helper

    /// Zeroed and unconstructed. It can move, so construct it at once, or `invoke` a constructor with no `this`.
    pub fn newObject(self: *const CoreClr, c: *Class) ?*Object {
        return of(Object, self.reflector.newObject(id(c)));
    }

    pub fn newString(self: *const CoreClr, text: [*:0]const u8) ?*String {
        return of(String, self.reflector.newString(std.mem.span(text)));
    }

    pub fn invoke(self: *const CoreClr, m: *Method, this: ?*anyopaque, args: ?[*]const ?*anyopaque, exception: ?*?*Object) ?*Object {
        var thrown: usize = 0;
        const result = self.reflector.invoke(id(m), @intFromPtr(this), @intFromPtr(args), &thrown);
        if (exception) |e| e.* = of(Object, thrown);
        return of(Object, result);
    }

    /// 0 if it couldn't.
    pub fn newHandle(self: *const CoreClr, o: *Object, pinned: bool) u32 {
        return self.slotFor(self.reflector.newHandle(id(o), pinned));
    }

    pub fn pinGameHandle(self: *const CoreClr, gc: usize) u32 {
        return self.slotFor(self.reflector.pinHandleTarget(gc));
    }

    fn slotFor(self: *const CoreClr, gc: usize) u32 {
        if (gc == 0) return 0;
        const c = self.cache;
        c.lock.lock();
        defer c.lock.unlock();
        const slot = for (c.handles.items, 0..) |h_, i| {
            if (h_ == 0) break i;
        } else blk: {
            c.handles.append(c.a, 0) catch {
                self.reflector.freeHandle(gc);
                return 0;
            };
            break :blk c.handles.items.len - 1;
        };
        c.handles.items[slot] = gc;
        return @intCast(slot + 1);
    }

    fn gcHandle(self: *const CoreClr, handle: u32) usize {
        const c = self.cache;
        c.lock.lock();
        defer c.lock.unlock();
        return if (handle == 0 or handle > c.handles.items.len) 0 else c.handles.items[handle - 1];
    }

    /// Where it is now.
    pub fn handleTarget(self: *const CoreClr, handle: u32) ?*Object {
        const gc = self.gcHandle(handle);
        return if (gc == 0) null else of(Object, self.reflector.handleTarget(gc));
    }

    pub fn freeHandle(self: *const CoreClr, handle: u32) void {
        const gc = self.gcHandle(handle);
        if (gc == 0) return;
        self.reflector.freeHandle(gc);
        const c = self.cache;
        c.lock.lock();
        defer c.lock.unlock();
        c.handles.items[handle - 1] = 0;
    }

    pub fn gameHandleTarget(self: *const CoreClr, gc: usize) ?*Object {
        return of(Object, self.reflector.handleTarget(gc));
    }

    pub fn freeGameHandle(self: *const CoreClr, gc: usize) void {
        self.reflector.freeHandle(gc);
    }

    pub fn typeObject(self: *const CoreClr, t: *Type) ?*Object {
        return of(Object, self.reflector.typeObject(id(t)));
    }

    pub fn newArray(self: *const CoreClr, element: *Class, length: usize) ?*Object {
        return of(Object, self.reflector.newArray(id(element), length));
    }

    pub fn isEnum(self: *const CoreClr, c: *Class) bool {
        return self.reflector.isEnum(id(c));
    }

    pub fn enumBase(self: *const CoreClr, c: *Class) ?*Type {
        return of(Type, self.reflector.enumBase(id(c)));
    }

    /// An assembly in a load context of its own, like a plugin's, which `unloadIsolated` lets go.
    pub const Isolated = enum(usize) { _ };

    /// Loads the assembly at `path` into a context of its own. What's wrong goes in `why`, from `a`.
    pub fn loadIsolated(self: *const CoreClr, a: std.mem.Allocator, path: []const u8, why: *[]const u8) ?Isolated {
        const handle = self.reflector.loadIsolated(path);
        if (handle != 0) return @fromBackingInt(@intCast(handle));
        why.* = a.dupe(u8, self.reflector.loadError()) catch "";
        return null;
    }

    /// A static `[UnmanagedCallersOnly]` method of `type_name` in it, to call. Null if there's none.
    pub fn isolatedFunction(self: *const CoreClr, isolated: Isolated, type_name: []const u8, method: []const u8) ?usize {
        const at = self.reflector.isolatedFunction(@backingInt(isolated), type_name, method);
        return if (at == 0) null else at;
    }

    /// What it loaded goes once nothing uses it, and `changes` goes up then.
    pub fn unloadIsolated(self: *const CoreClr, isolated: Isolated) void {
        self.reflector.unloadIsolated(@backingInt(isolated));
    }
};
