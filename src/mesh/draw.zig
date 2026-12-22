//! Turns a packet into GPU inputs: the frame uniform, instances grouped by mesh
//! and the vertex attributes that read them.

const std = @import("std");
const packet = @import("packet.zig");

const Object = packet.Object;
const Vec3 = packet.Vec3;
const Vertex = packet.Vertex;
const View = packet.View;

/// The uniform block every mesh shader reads. The packet carries only `view`.
pub const Frame = extern struct {
    view: View,
    /// Rows of the world-to-shadow transform. X and Y span [-1, 1] and Z spans [0, 1].
    light: [3][4]f32,

    pub fn init(view: *const View, shadow_size: u32) Frame {
        return .{ .view = view.*, .light = lightRows(view, shadow_size) };
    }
};

comptime {
    packet.expectLayout(Frame, 160, &.{ .{ "view", 0 }, .{ "light", 112 } });
    packet.expectLayout(Batch, 16, &.{
        .{ "first_vertex", 0 },   .{ "vertex_count", 4 },
        .{ "first_instance", 8 }, .{ "instance_count", 12 },
    });
    packet.expectLayout(Attribute, 24, &.{
        .{ "location", 0 }, .{ "components", 4 }, .{ "format", 8 },
        .{ "stride", 12 },  .{ "offset", 16 },    .{ "per_instance", 20 },
    });
}

/// Centers the shadow map on the camera focus. Whole-texel steps stop shadow
/// edges from shimmering as the camera moves.
fn lightRows(view: *const View, shadow_size: u32) [3][4]f32 {
    var sun = view.to_sun;
    const len = @sqrt(dot(sun, sun));
    sun = if (len < 0.00001) .{ 0, 1, 0 } else .{ sun[0] / len, sun[1] / len, sun[2] / len };
    const nx, const ny, const nz = sun;
    const horizontal = @sqrt(sumOfProducts(nx, nx, nz, nz));
    const rx = if (horizontal > 0) nz / horizontal else 1;
    const rz = if (horizontal > 0) -nx / horizontal else 0;
    const up: Vec3 = .{ ny * rz, sumOfProducts(nz, rx, -nx, rz), -ny * rx };
    var focus: Vec3 = undefined;
    for (&focus, view.eye, view.forward) |*out, eye, forward| out.* = @mulAdd(f32, forward, view.focus_distance, eye);
    const visible = if (view.ortho_half_height > 0) view.ortho_half_height else view.focus_distance * view.tan_half_fov;
    const span = @max(21, @min(31, 1.95 * visible));
    const texel = 2 * span / @as(f32, @floatFromInt(shadow_size));
    const offset_x = @round(sumOfProducts(focus[0], rx, focus[2], rz) / texel) * texel;
    const offset_y = @round(dot(focus, up) / texel) * texel;
    return .{
        .{ rx / span, 0, rz / span, -offset_x / span },
        .{ up[0] / span, up[1] / span, up[2] / span, -offset_y / span },
        .{ -nx / 160, -ny / 160, -nz / 160, 0.5 + dot(focus, sun) / 160 },
    };
}

// These fuse explicitly, in the order Clang contracts the same C expressions.
// A C host built for a CPU with FMA therefore gets bit-identical rows.
fn sumOfProducts(a: f32, b: f32, c: f32, d: f32) f32 {
    return @mulAdd(f32, a, b, c * d);
}
fn dot(a: Vec3, b: Vec3) f32 {
    return @mulAdd(f32, a[2], b[2], sumOfProducts(a[0], b[0], a[1], b[1]));
}

/// One instanced draw.
pub const Batch = extern struct {
    first_vertex: u32,
    vertex_count: u32,
    first_instance: u32,
    instance_count: u32,
};

/// Groups objects that share a mesh. Groups keep first-use order and objects
/// keep packet order inside a group.
pub fn Batches(comptime capacity: u32) type {
    return struct {
        const Self = @This();

        batches: [capacity]Batch = undefined,
        batch_count: u32 = 0,
        instances: [capacity]Object = undefined,
        instance_count: u32 = 0,

        /// Leaves the lists empty on error. Objects with no vertices are dropped.
        pub fn build(self: *Self, objects: []const Object, vertex_total: usize) error{ TooManyObjects, InvalidSpan }!void {
            self.batch_count = 0;
            self.instance_count = 0;
            errdefer self.batch_count = 0;
            if (objects.len > capacity) return error.TooManyObjects;

            var groups: [capacity]u32 = undefined;
            for (objects, groups[0..objects.len]) |*object, *group| {
                const span = try object.span(vertex_total);
                group.* = self.groupFor(span);
                if (span.count > 0) self.batches[group.*].instance_count += 1;
            }
            var next: u32 = 0;
            for (self.batches[0..self.batch_count]) |*batch| {
                batch.first_instance = next;
                next += batch.instance_count;
                batch.instance_count = 0;
            }
            for (objects, groups[0..objects.len]) |object, group| {
                if (object.vertex_count == 0) continue;
                const batch = &self.batches[group];
                self.instances[batch.first_instance + batch.instance_count] = object;
                batch.instance_count += 1;
            }
            self.instance_count = next;
        }

        fn groupFor(self: *Self, span: Object.Span) u32 {
            if (span.count == 0) return 0;
            for (self.batches[0..self.batch_count], 0..) |batch, i| {
                if (batch.first_vertex == span.first and batch.vertex_count == span.count) return @intCast(i);
            }
            self.batches[self.batch_count] = .{
                .first_vertex = span.first,
                .vertex_count = span.count,
                .first_instance = 0,
                .instance_count = 0,
            };
            self.batch_count += 1;
            return self.batch_count - 1;
        }

        pub fn batchSlice(self: *const Self) []const Batch {
            return self.batches[0..self.batch_count];
        }

        pub fn instanceSlice(self: *const Self) []const Object {
            return self.instances[0..self.instance_count];
        }
    };
}

pub const Attribute = extern struct {
    location: u32,
    components: u32,
    format: Format,
    stride: u32,
    offset: u32,
    per_instance: u32,

    pub const Format = enum(u32) { float32 = 0, unorm8 = 1 };
};

pub const attributes = [_]Attribute{
    attribute(0, Vertex, "position"),
    attribute(1, Vertex, "normal"),
    attribute(2, Vertex, "color"),
    attribute(3, Object, "axis_x"),
    attribute(4, Object, "axis_y"),
    attribute(5, Object, "axis_z"),
    attribute(6, Object, "origin"),
    attribute(7, Object, "tint"),
};

fn attribute(location: u32, comptime T: type, comptime field: []const u8) Attribute {
    const array = @typeInfo(@FieldType(T, field)).array;
    return .{
        .location = location,
        .components = array.len,
        .format = switch (array.child) {
            f32 => .float32,
            u8 => .unorm8,
            else => comptime unreachable,
        },
        .stride = @sizeOf(T),
        .offset = @offsetOf(T, field),
        .per_instance = @intFromBool(T == Object),
    };
}

const testing = std.testing;

fn testObject(first: f32, count: f32, id: f32) Object {
    return .{
        .axis_x = .{ 1, 0, 0 },
        .first_vertex = first,
        .axis_y = .{ 0, 1, 0 },
        .vertex_count = count,
        .axis_z = .{ 0, 0, 1 },
        .origin = .{ id, 0, 0 },
        .tint = .{ 1, 1, 1 },
    };
}

test "batches keep first-use order and packet order" {
    var batches: Batches(6) = .{};
    try batches.build(&.{
        testObject(36, 3, 0), testObject(0, 36, 1), testObject(0, 0, 2),
        testObject(36, 3, 3), testObject(0, 3, 4),  testObject(0, 36, 5),
    }, 39);
    try testing.expectEqualSlices(Batch, &.{
        .{ .first_vertex = 36, .vertex_count = 3, .first_instance = 0, .instance_count = 2 },
        .{ .first_vertex = 0, .vertex_count = 36, .first_instance = 2, .instance_count = 2 },
        .{ .first_vertex = 0, .vertex_count = 3, .first_instance = 4, .instance_count = 1 },
    }, batches.batchSlice());
    for ([_]f32{ 0, 3, 1, 5, 4 }, batches.instanceSlice()) |id, object| try testing.expectEqual(id, object.origin[0]);
}

test "a rejected packet leaves nothing to draw" {
    var batches: Batches(2) = .{};
    const good = testObject(0, 3, 0);
    try batches.build(&.{ good, good }, 3);
    try testing.expectError(error.InvalidSpan, batches.build(&.{ good, testObject(3, 3, 0) }, 3));
    try testing.expectEqual(0, batches.batchSlice().len);
    try testing.expectEqual(0, batches.instanceSlice().len);
    try testing.expectError(error.TooManyObjects, batches.build(&.{ good, good, good }, 3));
    try batches.build(&.{}, 0);
    try testing.expectEqual(0, batches.batchSlice().len);
}

fn testView(eye: Vec3, to_sun: Vec3) View {
    return .{
        .eye = eye,
        .forward = .{ 0, 0, -1 },
        .tan_half_fov = 0.5,
        .right = .{ 1, 0, 0 },
        .aspect = 1.6,
        .up = .{ 0, 1, 0 },
        .focus_distance = 10,
        .horizon = .{ 1, 1, 1 },
        .fog_start = 20,
        .zenith = .{ 0, 0, 1 },
        .fog_end = 60,
        .to_sun = to_sun,
    };
}

fn project(frame: Frame, p: Vec3) Vec3 {
    var out: Vec3 = undefined;
    for (&out, frame.light) |*value, row| value.* = row[0] * p[0] + row[1] * p[1] + row[2] * p[2] + row[3];
    return out;
}

test "the shadow map is centered on the focus and moves in whole texels" {
    const size = 1024;
    for ([_]Vec3{ .{ 0.4, 0.8, 0.3 }, .{ 0, 2, 0 }, .{ 0, 0, 0 } }) |to_sun| {
        const center = project(.init(&testView(.{ 0, 0, 10 }, to_sun), size), .{ 0, 0, 0 });
        try testing.expectApproxEqAbs(0, center[0], 1.0 / 1024.0);
        try testing.expectApproxEqAbs(0, center[1], 1.0 / 1024.0);
        try testing.expectApproxEqAbs(0.5, center[2], 1e-6);

        const moved = project(.init(&testView(.{ 0.37, 0.11, 10.2 }, to_sun), size), .{ 0, 0, 0 });
        for (0..2) |axis| {
            const texels = (moved[axis] - center[axis]) * size / 2;
            try testing.expectApproxEqAbs(@round(texels), texels, 1e-3);
        }
    }
    const lit = project(.init(&testView(.{ 0, 0, 10 }, .{ 0, 1, 0 }), size), .{ 0, 5, 0 });
    try testing.expect(lit[2] < 0.5);
}

test "attributes follow the vertex and object layouts" {
    try testing.expectEqual(Attribute{ .location = 2, .components = 4, .format = .unorm8, .stride = 28, .offset = 24, .per_instance = 0 }, attributes[2]);
    try testing.expectEqual(Attribute{ .location = 7, .components = 3, .format = .float32, .stride = 80, .offset = 64, .per_instance = 1 }, attributes[7]);
    for (attributes, 0..) |entry, i| try testing.expectEqual(i, entry.location);
}
