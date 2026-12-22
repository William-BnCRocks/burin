//! Flat-shaded CPU rasterizer for mesh packets. It needs no GPU, and the parity
//! check uses its coverage and depth as the reference for the shaders.

const std = @import("std");
const packet = @import("packet.zig");

const Object = packet.Object;
const Vec3 = packet.Vec3;
const Vertex = packet.Vertex;
const View = packet.View;

const near = packet.near_plane;
const far = packet.far_plane;

/// A framebuffer with caller-chosen dimensions. Large targets belong in static
/// or heap memory.
pub fn Target(comptime width: u32, comptime height: u32) type {
    if (width == 0 or height == 0) @compileError("a mesh target needs at least one pixel");
    return struct {
        const Self = @This();
        pub const pixel_count = @as(usize, width) * height;

        /// RGBA8 rows from top to bottom.
        color: [pixel_count][4]u8,
        /// `1 / z` in perspective and `far - z` in orthographic views, so larger is
        /// closer. Read it through `distance`.
        nearness: [pixel_count]f32,
        /// Nearness of the far plane. Pixels still at this value show the sky.
        background: f32,
        orthographic: bool,

        /// Draws the sky and every object. `vertices` may be unaligned, as embedded files are.
        pub fn render(self: *Self, view: *const View, objects: []const Object, vertices: []align(1) const Vertex) error{InvalidSpan}!void {
            self.clear(view);
            for (objects) |*object| {
                const span = try object.span(vertices.len);
                if (span.count > 0) self.drawObject(view, object, vertices[span.first..][0..span.count]);
            }
        }

        /// Distance along the view direction, or null where the sky shows.
        pub fn distance(self: *const Self, index: usize) ?f32 {
            const value = self.nearness[index];
            if (value <= self.background) return null;
            return if (self.orthographic) far - value else 1 / value;
        }

        /// Compares this image with a GPU depth buffer of the same size. Depth runs from
        /// 0 at the near plane to 1 at the far plane. `scratch` is overwritten.
        pub fn compare(self: *const Self, depth: *const [pixel_count]f32, rows: RowOrder, scratch: *[pixel_count]f32) Comparison {
            var reference_pixels: u32 = 0;
            var candidate_pixels: u32 = 0;
            var shared: u32 = 0;
            for (0..height) |y| {
                const row = switch (rows) {
                    .top_down => y,
                    .bottom_up => height - 1 - y,
                };
                for (depth[row * width ..][0..width], y * width..) |z, i| {
                    const reference = self.distance(i);
                    const candidate: ?f32 = if (z < 1) linearDepth(z, self.orthographic) else null;
                    reference_pixels += @intFromBool(reference != null);
                    candidate_pixels += @intFromBool(candidate != null);
                    if (reference == null or candidate == null) continue;
                    scratch[shared] = @abs(candidate.? - reference.?) / reference.?;
                    shared += 1;
                }
            }
            const either = reference_pixels + candidate_pixels - shared;
            return .{
                .reference_pixels = reference_pixels,
                .candidate_pixels = candidate_pixels,
                .shared_pixels = shared,
                .silhouette_iou = if (either == 0) 1 else float(shared) / float(either),
                .median_depth_error = median(scratch[0..shared]),
            };
        }

        fn clear(self: *Self, view: *const View) void {
            self.orthographic = view.ortho_half_height > 0;
            self.background = if (self.orthographic) 0 else 1.0 / far;
            @memset(&self.nearness, self.background);
            const fade: f32 = 0.65 * @as(comptime_float, height);
            for (0..height) |row| {
                const sky = mix(view.horizon, view.zenith, @sqrt(@max(0, 1 - float(row) / fade)));
                @memset(self.color[row * width ..][0..width], pixel(sky));
            }
        }

        fn drawObject(self: *Self, view: *const View, object: *const Object, vertices: []align(1) const Vertex) void {
            const origin = sub(object.origin, view.eye);
            var reach: Vec3 = @splat(0);
            for (vertices) |*vertex| {
                for (&reach, vertex.position) |*most, value| most.* = @max(most.*, @abs(value));
            }
            const radius = reach[0] * length(object.axis_x) + reach[1] * length(object.axis_y) + reach[2] * length(object.axis_z);
            const deepest = dot(origin, view.forward) + radius;
            const extent = if (self.orthographic) view.ortho_half_height else deepest * view.tan_half_fov;
            if (deepest < near or
                @abs(dot(origin, view.right)) > view.aspect * extent + radius or
                @abs(dot(origin, view.up)) > extent + radius) return;

            var i: usize = 0;
            while (i < vertices.len) : (i += 3) self.drawTriangle(view, object, origin, vertices[i..][0..3]);
        }

        fn drawTriangle(self: *Self, view: *const View, object: *const Object, origin: Vec3, vertices: *align(1) const [3]Vertex) void {
            var relative: [3]Vec3 = undefined;
            var camera: [3]Vec3 = undefined;
            for (vertices, &relative, &camera) |*vertex, *rel, *cam| {
                const p = vertex.position;
                rel.* = add(origin, add(scale(object.axis_x, p[0]), add(scale(object.axis_y, p[1]), scale(object.axis_z, p[2]))));
                cam.* = .{ dot(rel.*, view.right), dot(rel.*, view.up), dot(rel.*, view.forward) };
            }
            var corners: [4]Vec3 = undefined;
            const polygon = clipNear(&camera, &corners);
            if (polygon.len < 3) return;
            for (polygon) |*p| p.* = self.toScreen(view, p.*);

            const rgba = pixel(shade(view, object, vertices, &relative, &camera, self.orthographic));
            self.fill(polygon[0], polygon[1], polygon[2], rgba);
            if (polygon.len == 4) self.fill(polygon[0], polygon[2], polygon[3], rgba);
        }

        fn toScreen(self: *const Self, view: *const View, p: Vec3) Vec3 {
            const half_width = 0.5 * @as(comptime_float, width);
            const half_height = 0.5 * @as(comptime_float, height);
            const stretch: f32 = @as(comptime_float, width) / @as(comptime_float, height);
            const y_scale = half_height / (if (self.orthographic) view.ortho_half_height else view.tan_half_fov * p[2]);
            const x_scale = y_scale * (stretch / view.aspect);
            return .{ half_width + x_scale * p[0], half_height - y_scale * p[1], if (self.orthographic) far - p[2] else 1 / p[2] };
        }

        fn fill(self: *Self, a: Vec3, b: Vec3, c: Vec3, rgba: [4]u8) void {
            const x0 = pixelBound(width, @min(a[0], b[0], c[0]));
            const y0 = pixelBound(height, @min(a[1], b[1], c[1]));
            const x1 = pixelBound(width, @max(a[0], b[0], c[0]) + 1);
            const y1 = pixelBound(height, @max(a[1], b[1], c[1]) + 1);
            if (x0 >= x1 or y0 >= y1) return;
            const ab = sub(b, a);
            const ac = sub(c, a);
            const area = ab[0] * ac[1] - ab[1] * ac[0];
            if (@abs(area) < 0.001) return;
            const dx = float(x0) + 0.5 - a[0];
            const du = ac[1] / area;
            const dv = -ab[1] / area;
            for (y0..y1) |y| {
                const dy = float(y) + 0.5 - a[1];
                var u = (dx * ac[1] - dy * ac[0]) / area;
                var v = (dy * ab[0] - dx * ab[1]) / area;
                const row = y * width;
                for (self.nearness[row + x0 .. row + x1], self.color[row + x0 .. row + x1]) |*nearness, *color| {
                    if (u >= -0.00001 and v >= -0.00001 and u + v <= 1.00001) {
                        const z = a[2] + u * ab[2] + v * ac[2];
                        if (z >= nearness.*) {
                            nearness.* = z;
                            color.* = rgba;
                        }
                    }
                    u += du;
                    v += dv;
                }
            }
        }
    };
}

/// Cuts a camera-space triangle at the near plane, leaving at most four corners.
fn clipNear(triangle: *const [3]Vec3, out: *[4]Vec3) []Vec3 {
    var n: usize = 0;
    var previous = triangle[2];
    for (triangle) |p| {
        if ((previous[2] >= near) != (p[2] >= near)) {
            out[n] = mix(previous, p, (near - previous[2]) / (p[2] - previous[2]));
            out[n][2] = near;
            n += 1;
        }
        if (p[2] >= near) {
            out[n] = p;
            n += 1;
        }
        previous = p;
    }
    return out[0..n];
}

fn shade(view: *const View, object: *const Object, vertices: *align(1) const [3]Vertex, relative: *const [3]Vec3, camera: *const [3]Vec3, orthographic: bool) Vec3 {
    var normal = normalize(cross(sub(relative[1], relative[0]), sub(relative[2], relative[0])));
    if (dot(normal, if (orthographic) view.forward else relative[0]) > 0) normal = scale(normal, -1);
    const sun = @max(0, dot(normal, sunDirection(view)));
    const hemisphere = normal[1] * 0.5 + 0.5;
    const ambient = mix(.{ 0.235, 0.171, 0.143 }, add(.{ 0.26, 0.30, 0.36 }, scale(view.zenith, 0.19)), hemisphere);
    var rgb = add(ambient, scale(.{ 0.89, 0.76, 0.585 }, sun));
    for (&rgb, object.tint, 0..) |*channel, tint, k| {
        const paint = float(vertices[0].color[k]) + float(vertices[1].color[k]) + float(vertices[2].color[k]);
        channel.* = @sqrt(channel.*) * tint * paint / (3 * 255);
    }
    const nearest = @min(camera[0][2], camera[1][2], camera[2][2]);
    const t = std.math.clamp((nearest - view.fog_start) / @max(0.1, view.fog_end - view.fog_start), 0, 1);
    return mix(rgb, view.horizon, t * t * (3 - 2 * t));
}

/// Points straight up without a usable direction, as the shadow map does.
fn sunDirection(view: *const View) Vec3 {
    const len = length(view.to_sun);
    return if (len < 0.00001) .{ 0, 1, 0 } else scale(view.to_sun, 1 / len);
}

/// How a rendered depth buffer compares with the CPU reference.
pub const Comparison = extern struct {
    reference_pixels: u32,
    candidate_pixels: u32,
    shared_pixels: u32,
    /// Shared pixels over pixels covered by either image. One when both are empty.
    silhouette_iou: f32,
    /// Median of `|candidate - reference| / reference` over the shared pixels.
    median_depth_error: f32,

    pub const min_iou = 0.99;
    pub const max_depth_error = 0.001;

    /// An empty scene proves nothing, so it does not pass.
    pub fn passes(self: Comparison) bool {
        return self.shared_pixels > 0 and self.silhouette_iou >= min_iou and self.median_depth_error <= max_depth_error;
    }
};

pub const RowOrder = enum { top_down, bottom_up };

/// Inverts the depth that the mesh shaders write.
pub fn linearDepth(depth: f32, orthographic: bool) f32 {
    if (orthographic) return near + depth * (far - near);
    return near * far / (far - depth * (far - near));
}

fn median(values: []f32) f32 {
    if (values.len == 0) return 0;
    std.mem.sortUnstable(f32, values, {}, std.sort.asc(f32));
    return values[values.len / 2];
}

fn pixelBound(comptime limit: u32, value: f32) usize {
    return @intFromFloat(@max(0, @min(@as(f32, limit), value)));
}
fn pixel(c: Vec3) [4]u8 {
    var out: [4]u8 = .{ 0, 0, 0, 255 };
    for (out[0..3], c) |*channel, value| channel.* = @intFromFloat(@min(255, @max(0, value * 255 + 0.5)));
    return out;
}
fn float(n: anytype) f32 {
    return @floatFromInt(n);
}
fn add(a: Vec3, b: Vec3) Vec3 {
    return .{ a[0] + b[0], a[1] + b[1], a[2] + b[2] };
}
fn sub(a: Vec3, b: Vec3) Vec3 {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}
fn scale(a: Vec3, s: f32) Vec3 {
    return .{ a[0] * s, a[1] * s, a[2] * s };
}
fn mix(a: Vec3, b: Vec3, t: f32) Vec3 {
    return add(a, scale(sub(b, a), t));
}
fn dot(a: Vec3, b: Vec3) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}
fn cross(a: Vec3, b: Vec3) Vec3 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}
fn length(a: Vec3) f32 {
    return @sqrt(dot(a, a));
}
fn normalize(a: Vec3) Vec3 {
    return scale(a, 1 / @max(0.00001, length(a)));
}

const testing = std.testing;
const TestTarget = Target(64, 40);

/// Two triangles facing +Z that span [-0.5, 0.5].
const quad = blk: {
    var out: [6]Vertex = undefined;
    for (&out, [6][2]f32{ .{ -0.5, -0.5 }, .{ 0.5, -0.5 }, .{ 0.5, 0.5 }, .{ -0.5, -0.5 }, .{ 0.5, 0.5 }, .{ -0.5, 0.5 } }) |*v, p| {
        v.* = .{ .position = .{ p[0], p[1], 0 }, .normal = .{ 0, 0, 1 }, .color = @splat(255) };
    }
    break :blk out;
};

fn testQuad(z: f32, size: f32, tint: Vec3) Object {
    return .{
        .axis_x = .{ size, 0, 0 },
        .first_vertex = 0,
        .axis_y = .{ 0, size, 0 },
        .vertex_count = quad.len,
        .axis_z = .{ 0, 0, size },
        .origin = .{ 0, 0, z },
        .tint = tint,
    };
}

/// Looks down -Z from the origin.
fn testView(ortho_half_height: f32) View {
    return .{
        .eye = .{ 0, 0, 0 },
        .ortho_half_height = ortho_half_height,
        .forward = .{ 0, 0, -1 },
        .tan_half_fov = 0.5,
        .right = .{ 1, 0, 0 },
        .aspect = 1.6,
        .up = .{ 0, 1, 0 },
        .focus_distance = 4,
        .horizon = .{ 0, 0, 0 },
        .fog_start = 100,
        .zenith = .{ 0, 0, 0 },
        .fog_end = 170,
        .to_sun = .{ 0, 0, 1 },
    };
}

fn testDepth(target: *const TestTarget, out: *[TestTarget.pixel_count]f32) void {
    for (out, 0..) |*depth, i| {
        const z = target.distance(i) orelse {
            depth.* = 1;
            continue;
        };
        depth.* = if (target.orthographic) (z - near) / (far - near) else far * (z - near) / (z * (far - near));
    }
}

test "the nearest object wins in either projection and packet order" {
    const center = 20 * 64 + 32;
    for ([_]f32{ 0, 3 }) |half_height| for ([_][2]f32{ .{ -4, -8 }, .{ -8, -4 } }) |z| {
        var target: TestTarget = undefined;
        const objects = [_]Object{ testQuad(z[0], 2, .{ -z[0] / 8, 0, 0 }), testQuad(z[1], 2, .{ -z[1] / 8, 0, 0 }) };
        try target.render(&testView(half_height), &objects, &quad);
        try testing.expectApproxEqRel(4, target.distance(center).?, 1e-5);
        try testing.expect(target.color[center][0] > 100 and target.color[center][0] < 160);
        try testing.expect(target.distance(0) == null);
    };
}

test "triangles crossing the near plane are clipped and the far plane hides the rest" {
    var target: TestTarget = undefined;
    var floor = testQuad(0, 60, .{ 1, 1, 1 });
    floor.axis_y = .{ 0, 0, -60 };
    floor.origin = .{ 0, -1, 0 };
    try target.render(&testView(0), &.{floor}, &quad);
    const bottom = target.distance(39 * 64 + 32).?;
    try testing.expectApproxEqRel(1.0 / (0.5 * 39.0 / 40.0), bottom, 1e-4);
    try testing.expect(target.distance(10 * 64 + 32) == null);

    for ([_]f32{ 0, 100 }) |half_height| {
        try target.render(&testView(half_height), &.{testQuad(-181, 400, .{ 1, 1, 1 })}, &quad);
        for (0..TestTarget.pixel_count) |i| try testing.expect(target.distance(i) == null);
        try target.render(&testView(half_height), &.{testQuad(-179, 400, .{ 1, 1, 1 })}, &quad);
        try testing.expectApproxEqRel(179, target.distance(20 * 64 + 32).?, 1e-4);
    }
}

test "culling measures the mesh, not its origin" {
    var target: TestTarget = undefined;
    var shifted = quad;
    for (&shifted) |*vertex| vertex.position[0] -= 10;
    for ([_]f32{ 0, 2 }) |half_height| {
        var object = testQuad(-4, 1, .{ 1, 1, 1 });
        object.origin[0] = 10;
        try target.render(&testView(half_height), &.{object}, &shifted);
        try testing.expectApproxEqRel(4, target.distance(20 * 64 + 32).?, 1e-5);
    }
}

test "sunlight depends on the sun's direction and not its length" {
    const center = 20 * 64 + 32;
    var target: TestTarget = undefined;
    var view = testView(0);
    const object = testQuad(-4, 2, .{ 0.3, 0.3, 0.3 });
    try target.render(&view, &.{object}, &quad);
    const lit = target.color[center];
    for ([_]f32{ 0.25, 2 }) |len| {
        view.to_sun = .{ 0, 0, len };
        try target.render(&view, &.{object}, &quad);
        try testing.expectEqual(lit, target.color[center]);
    }
    view.to_sun = .{ 0, 1, 0 };
    try target.render(&view, &.{object}, &quad);
    const overhead = target.color[center];
    try testing.expect(overhead[0] < lit[0]);
    view.to_sun = .{ 0, 0, 0 };
    try target.render(&view, &.{object}, &quad);
    try testing.expectEqual(overhead, target.color[center]);
}

test "the image follows the view's aspect ratio" {
    var target: TestTarget = undefined;
    var view = testView(1);
    view.aspect = 0.8;
    try target.render(&view, &.{testQuad(-4, 1, .{ 1, 1, 1 })}, &quad);
    var columns: usize = 0;
    var rows: usize = 0;
    for (0..64) |x| columns += @intFromBool(target.distance(20 * 64 + x) != null);
    for (0..40) |y| rows += @intFromBool(target.distance(y * 64 + 32) != null);
    try testing.expectEqual(40, columns);
    try testing.expectEqual(20, rows);
}

test "output bytes do not depend on the target or optimization mode" {
    var target: TestTarget = undefined;
    var tilted = testQuad(-5, 2.5, .{ 0.9, 0.4, 0.2 });
    tilted.axis_x = .{ 1.5, 0.75, -1.25 };
    tilted.axis_y = .{ -0.5, 2, 0.625 };
    try target.render(&testView(0), &.{ testQuad(-9, 5, .{ 0.2, 0.5, 0.8 }), tilted }, &quad);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(std.mem.asBytes(&target.color), &digest, .{});
    try testing.expectEqualStrings("cf5063b056ad5c920b1e4185f8f7a0ce00ac4ee4f1de00db902905d3ab7c9732", &std.fmt.bytesToHex(digest, .lower));
}

test "comparison accepts equal images in both row orders and measures differences" {
    var target: TestTarget = undefined;
    var depth: [TestTarget.pixel_count]f32 = undefined;
    var scratch: [TestTarget.pixel_count]f32 = undefined;
    for ([_]f32{ 0, 3 }) |half_height| {
        const view = testView(half_height);
        var off_center = testQuad(-6, 2, .{ 1, 1, 1 });
        off_center.origin[1] = 1;
        try target.render(&view, &.{off_center}, &quad);
        testDepth(&target, &depth);
        const same = target.compare(&depth, .top_down, &scratch);
        try testing.expect(same.passes());
        try testing.expectEqual(1, same.silhouette_iou);
        try testing.expect(!target.compare(&depth, .bottom_up, &scratch).passes());

        var flipped: [TestTarget.pixel_count]f32 = undefined;
        for (0..40) |y| @memcpy(flipped[y * 64 ..][0..64], depth[(39 - y) * 64 ..][0..64]);
        try testing.expectEqual(same, target.compare(&flipped, .bottom_up, &scratch));

        off_center.origin[2] = -6.01;
        try target.render(&view, &.{off_center}, &quad);
        const deeper = target.compare(&depth, .top_down, &scratch);
        try testing.expectApproxEqRel(0.01 / 6.01, deeper.median_depth_error, 0.05);
        try testing.expect(!deeper.passes());
    }
    try target.render(&testView(0), &.{}, &quad);
    @memset(&depth, 1);
    const empty = target.compare(&depth, .top_down, &scratch);
    try testing.expectEqual(1, empty.silhouette_iou);
    try testing.expect(!empty.passes());
}
