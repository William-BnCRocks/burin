//! The v0 packet: one `View`, then the objects, then the 2D overlay instances.
//! It is little-endian with no header, so the reader must know the object count.

const std = @import("std");
const builtin = @import("builtin");

pub const Vec3 = [3]f32;

pub const near_plane = 0.06;
pub const far_plane = 180.0;

pub const Vertex = extern struct {
    position: Vec3,
    normal: Vec3,
    color: [4]u8,
};

pub const View = extern struct {
    eye: Vec3,
    /// Half the visible height in world units. Zero selects perspective.
    ortho_half_height: f32 = 0,
    forward: Vec3,
    tan_half_fov: f32,
    right: Vec3,
    aspect: f32,
    up: Vec3,
    /// Distance along `forward` that the shadow map is centered on.
    focus_distance: f32,
    horizon: Vec3,
    fog_start: f32,
    zenith: Vec3,
    fog_end: f32,
    /// Need not be normalized.
    to_sun: Vec3,
    time_seconds: f32 = 0,
};

pub const Object = extern struct {
    axis_x: Vec3,
    first_vertex: f32,
    axis_y: Vec3,
    vertex_count: f32,
    axis_z: Vec3,
    reserved0: f32 = 0,
    origin: Vec3,
    reserved1: f32 = 0,
    tint: Vec3,
    reserved2: f32 = 0,

    pub const Span = struct { first: u32, count: u32 };

    /// Returns the object's triangle list, or an error unless it lies inside
    /// a mesh of `vertex_total` vertices.
    pub fn span(object: *const Object, vertex_total: usize) error{InvalidSpan}!Span {
        const first = try index(object.first_vertex);
        const count = try index(object.vertex_count);
        if (count % 3 != 0 or @as(usize, first) + count > vertex_total) return error.InvalidSpan;
        return .{ .first = first, .count = count };
    }

    /// Every integer up to 2^24 is exact in an f32.
    fn index(value: f32) error{InvalidSpan}!u32 {
        if (!(value >= 0 and value <= 1 << 24) or @trunc(value) != value) return error.InvalidSpan;
        return @intFromFloat(value);
    }
};

/// One Burin 2D draw record. This module copies it without reading it.
pub const Overlay = extern struct { words: [32]u32 };

comptime {
    if (builtin.cpu.arch.endian() != .little) @compileError("mesh packets are little-endian");
    expectLayout(Vertex, 28, &.{ .{ "position", 0 }, .{ "normal", 12 }, .{ "color", 24 } });
    expectLayout(View, 112, &.{
        .{ "eye", 0 },      .{ "ortho_half_height", 12 },
        .{ "forward", 16 }, .{ "tan_half_fov", 28 },
        .{ "right", 32 },   .{ "aspect", 44 },
        .{ "up", 48 },      .{ "focus_distance", 60 },
        .{ "horizon", 64 }, .{ "fog_start", 76 },
        .{ "zenith", 80 },  .{ "fog_end", 92 },
        .{ "to_sun", 96 },  .{ "time_seconds", 108 },
    });
    expectLayout(Object, 80, &.{
        .{ "axis_x", 0 },  .{ "first_vertex", 12 },
        .{ "axis_y", 16 }, .{ "vertex_count", 28 },
        .{ "axis_z", 32 }, .{ "reserved0", 44 },
        .{ "origin", 48 }, .{ "reserved1", 60 },
        .{ "tint", 64 },   .{ "reserved2", 76 },
    });
    expectLayout(Overlay, 128, &.{.{ "words", 0 }});
}

/// Fails the build unless `T` has exactly this size and these field offsets.
pub fn expectLayout(comptime T: type, comptime size: usize, comptime offsets: []const struct { []const u8, usize }) void {
    if (@sizeOf(T) != size) @compileError(std.fmt.comptimePrint("{s} is {d} bytes, expected {d}", .{ @typeName(T), @sizeOf(T), size }));
    if (@alignOf(T) != 4) @compileError(@typeName(T) ++ " must be 4-byte aligned");
    if (std.meta.fieldNames(T).len != offsets.len) @compileError(@typeName(T) ++ " has an unchecked field");
    for (offsets) |entry| {
        const name, const offset = entry;
        if (@offsetOf(T, name) != offset) @compileError(std.fmt.comptimePrint("{s}.{s} is at {d}, expected {d}", .{ @typeName(T), name, @offsetOf(T, name), offset }));
    }
}

/// Limits chosen by the caller. Nothing in this module allocates.
pub const Capacity = struct {
    objects: u32,
    overlays: u32,

    pub fn packetBytes(comptime capacity: Capacity) usize {
        return Packet.sizeFor(capacity.objects, capacity.overlays);
    }
};

/// A fixed-capacity object list.
pub fn Objects(comptime capacity: u32) type {
    return struct {
        const Self = @This();

        items: [capacity]Object = undefined,
        count: u32 = 0,

        pub fn append(self: *Self, object: Object) error{ObjectsFull}!void {
            if (self.count == capacity) return error.ObjectsFull;
            self.items[self.count] = object;
            self.count += 1;
        }

        pub fn slice(self: *const Self) []const Object {
            return self.items[0..self.count];
        }

        pub fn last(self: *Self) ?*Object {
            return if (self.count == 0) null else &self.items[self.count - 1];
        }

        pub fn clear(self: *Self) void {
            self.count = 0;
        }
    };
}

pub const Packet = struct {
    view: *const View,
    objects: []const Object,
    overlays: []const Overlay = &.{},

    pub fn sizeFor(object_count: usize, overlay_count: usize) usize {
        return @sizeOf(View) + object_count * @sizeOf(Object) + overlay_count * @sizeOf(Overlay);
    }

    pub fn size(self: Packet) usize {
        return sizeFor(self.objects.len, self.overlays.len);
    }

    fn sections(self: Packet) [3][]const u8 {
        return .{ std.mem.asBytes(self.view), std.mem.sliceAsBytes(self.objects), std.mem.sliceAsBytes(self.overlays) };
    }

    /// Leaves `out` unchanged on error. The bytes written may not overlap the
    /// packet's own storage, which a packet from `read` borrows.
    pub fn write(self: Packet, out: []u8) error{ NoSpaceLeft, Overlap }![]u8 {
        const total = self.size();
        if (out.len < total) return error.NoSpaceLeft;
        const start = @intFromPtr(out.ptr);
        for (self.sections()) |bytes| {
            const from = @intFromPtr(bytes.ptr);
            if (bytes.len > 0 and from < start + total and start < from + bytes.len) return error.Overlap;
        }
        var end: usize = 0;
        for (self.sections()) |bytes| {
            @memcpy(out[end..][0..bytes.len], bytes);
            end += bytes.len;
        }
        return out[0..end];
    }

    /// Hashes the bytes `write` would produce.
    pub fn sha256(self: Packet) [32]u8 {
        var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
        for (self.sections()) |bytes| hash.update(bytes);
        return hash.finalResult();
    }

    /// Borrows `bytes`. `object_count` comes from the sender because v0 does not store it.
    pub fn read(bytes: []align(4) const u8, object_count: usize) error{InvalidLength}!Packet {
        if (bytes.len < @sizeOf(View)) return error.InvalidLength;
        const rest = bytes[@sizeOf(View)..];
        if (object_count > rest.len / @sizeOf(Object)) return error.InvalidLength;
        const split = object_count * @sizeOf(Object);
        if ((rest.len - split) % @sizeOf(Overlay) != 0) return error.InvalidLength;
        return .{
            .view = @ptrCast(bytes.ptr),
            .objects = @ptrCast(rest[0..split]),
            .overlays = @ptrCast(@as([]align(4) const u8, @alignCast(rest[split..]))),
        };
    }

    /// Checks everything a renderer relies on: finite numbers and spans inside the mesh.
    pub fn validate(self: Packet, vertex_total: usize) error{ NotFinite, InvalidSpan }!void {
        try expectFinite(std.mem.bytesAsSlice(f32, std.mem.asBytes(self.view)));
        for (self.objects) |*object| {
            try expectFinite(std.mem.bytesAsSlice(f32, std.mem.asBytes(object)));
            _ = try object.span(vertex_total);
        }
    }

    fn expectFinite(values: []const f32) error{NotFinite}!void {
        for (values) |value| if (!std.math.isFinite(value)) return error.NotFinite;
    }
};

const testing = std.testing;

const test_view: View = .{
    .eye = .{ 1, 2, 3 },
    .ortho_half_height = 4,
    .forward = .{ 5, 6, 7 },
    .tan_half_fov = 8,
    .right = .{ 9, 10, 11 },
    .aspect = 12,
    .up = .{ 13, 14, 15 },
    .focus_distance = 16,
    .horizon = .{ 17, 18, 19 },
    .fog_start = 20,
    .zenith = .{ 21, 22, 23 },
    .fog_end = 24,
    .to_sun = .{ 25, 26, 27 },
    .time_seconds = 28,
};

const test_object: Object = .{
    .axis_x = .{ 1, 2, 3 },
    .first_vertex = 3,
    .axis_y = .{ 5, 6, 7 },
    .vertex_count = 6,
    .axis_z = .{ 9, 10, 11 },
    .origin = .{ 13, 14, 15 },
    .tint = .{ 17, 18, 19 },
};

test "a packet is the view, objects and overlays back to back" {
    const objects = [_]Object{ test_object, test_object };
    const overlays = [_]Overlay{.{ .words = @splat(0xa5a5_0001) }};
    const packet: Packet = .{ .view = &test_view, .objects = &objects, .overlays = &overlays };

    const capacity: Capacity = .{ .objects = 2, .overlays = 1 };
    var storage: [capacity.packetBytes()]u8 align(4) = undefined;
    comptime std.debug.assert(storage.len == 112 + 2 * 80 + 128);
    const bytes = try packet.write(&storage);
    try testing.expectEqual(storage.len, bytes.len);

    const words = std.mem.bytesAsSlice(f32, storage[0..]);
    for (words[0..28], 1..) |word, i| try testing.expectEqual(@as(f32, @floatFromInt(i)), word);
    const object_words = [20]f32{ 1, 2, 3, 3, 5, 6, 7, 6, 9, 10, 11, 0, 13, 14, 15, 0, 17, 18, 19, 0 };
    try testing.expectEqualSlices(f32, &object_words, words[28..48]);
    try testing.expectEqualSlices(f32, &object_words, words[48..68]);
    try testing.expectEqualSlices(u8, std.mem.asBytes(&overlays), bytes[272..]);

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    try testing.expectEqual(digest, packet.sha256());

    const copy: Packet = try .read(&storage, 2);
    try testing.expectEqual(test_view, copy.view.*);
    try testing.expectEqualSlices(Object, &objects, copy.objects);
    try testing.expectEqualSlices(Overlay, &overlays, copy.overlays);
}

test "write and read reject wrong lengths" {
    const packet: Packet = .{ .view = &test_view, .objects = &.{test_object} };
    var storage: [192]u8 align(4) = undefined;
    try testing.expectError(error.NoSpaceLeft, packet.write(storage[0..191]));
    _ = try packet.write(&storage);
    try testing.expectError(error.InvalidLength, Packet.read(storage[0..108], 0));
    try testing.expectError(error.InvalidLength, Packet.read(storage[0..188], 1));
    try testing.expectError(error.InvalidLength, Packet.read(&storage, 2));
    try testing.expectError(error.InvalidLength, Packet.read(&storage, std.math.maxInt(usize)));
    try testing.expectError(error.InvalidLength, Packet.read(&storage, 0));
    try testing.expectEqual(1, (try Packet.read(&storage, 1)).objects.len);
}

test "write refuses to overwrite the packet it reads" {
    const source: Packet = .{ .view = &test_view, .objects = &.{test_object}, .overlays = &.{.{ .words = @splat(7) }} };
    const len = comptime Packet.sizeFor(1, 1);
    var storage: [2 * len]u8 align(4) = @splat(0);
    _ = try source.write(&storage);
    const before = storage;
    const borrowed: Packet = try .read(storage[0..len], 1);
    for ([_]usize{ 0, 4, @sizeOf(View), len - 4 }) |offset| {
        try testing.expectError(error.Overlap, borrowed.write(storage[offset..]));
        try testing.expectEqualSlices(u8, &before, &storage);
    }
    try testing.expectEqualSlices(u8, before[0..len], try borrowed.write(storage[len..]));
}

test "validation rejects spans outside the mesh and values that are not finite" {
    var object = test_object;
    const packet: Packet = .{ .view = &test_view, .objects = (&object)[0..1] };
    try packet.validate(9);
    try testing.expectError(error.InvalidSpan, packet.validate(8));
    for ([_][2]f32{ .{ -3, 6 }, .{ 0.5, 6 }, .{ 0, 4 }, .{ 0, -3 }, .{ 0, (1 << 24) + 2 } }) |bad| {
        object.first_vertex, object.vertex_count = bad;
        try testing.expectError(error.InvalidSpan, packet.validate(1 << 25));
    }
    object = test_object;
    object.tint[1] = std.math.nan(f32);
    try testing.expectError(error.NotFinite, packet.validate(9));
    try testing.expectError(error.InvalidSpan, (Object{
        .axis_x = @splat(0),
        .axis_y = @splat(0),
        .axis_z = @splat(0),
        .origin = @splat(0),
        .tint = @splat(0),
        .first_vertex = std.math.inf(f32),
        .vertex_count = std.math.nan(f32),
    }).span(9));
}

test "object lists stop at their capacity" {
    var list: Objects(2) = .{};
    try testing.expect(list.last() == null);
    try list.append(test_object);
    try list.append(test_object);
    try testing.expectError(error.ObjectsFull, list.append(test_object));
    list.last().?.tint = .{ 0, 0, 0 };
    try testing.expectEqual(Vec3{ 0, 0, 0 }, list.slice()[1].tint);
    list.clear();
    try testing.expectEqual(0, list.slice().len);
}
