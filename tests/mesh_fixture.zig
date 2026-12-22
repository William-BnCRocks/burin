//! Synthetic scenes for the browser parity check, built as a Wasm module.
//! `tests/mesh_parity.mjs` documents the exports.

const std = @import("std");
const mesh = @import("burin_mesh");

const width = 640;
const height = 400;
const Target = mesh.raster.Target(width, height);

const box_first = 0;
const box_count: u32 = 36;
const ball_first = box_first + box_count;
const ball_rings = 12;
const ball_sides = 24;
const ball_count: u32 = ball_rings * ball_sides * 6;

var vertices: [box_count + ball_count]mesh.Vertex = undefined;
var objects: mesh.Objects(64) = .{};
var view: mesh.View = undefined;
var frame: mesh.Frame = undefined;
var batches: mesh.Batches(64) = .{};
var table: mesh.host.Table = undefined;
var target: Target = undefined;
var depth: [Target.pixel_count]f32 = undefined;
var scratch: [Target.pixel_count]f32 = undefined;
var comparison: mesh.raster.Comparison = undefined;

const Scene = struct { name: []const u8, build: *const fn () error{ObjectsFull}!void };
const scenes = [_]Scene{
    .{ .name = "perspective", .build = perspective },
    .{ .name = "orthographic", .build = orthographic },
    .{ .name = "near plane", .build = nearPlane },
    .{ .name = "far plane", .build = farPlane },
};

/// Boxes and balls of mixed sizes over a floor, with sky behind them.
fn perspective() !void {
    look(.{ 5, 4, 9 }, .{ 0, 1, 0 });
    view.tan_half_fov = 0.52;
    try ground();
    for (0..12) |i| {
        const turn = float(i) * 0.7;
        const size = 0.5 + 0.12 * float(i);
        const p: mesh.Vec3 = .{ 3.2 * @cos(turn), 0.6 * size, 3.2 * @sin(turn) };
        try add(if (i % 3 == 0) ball_first else box_first, p, .{ size, 1.2 * size, 0.6 * size }, turn, hue(i));
    }
}

fn orthographic() !void {
    look(.{ 14, 11, 14 }, .{ 0, 0, 0 });
    view.ortho_half_height = 5;
    try add(box_first, .{ 0, -0.25, 0 }, .{ 9, 0.5, 9 }, 0.2, .{ 0.7, 0.75, 0.6 });
    for (0..9) |i| {
        const x = float(i % 3) * 2.4 - 2.4;
        const z = float(i / 3) * 2.4 - 2.4;
        const tall = 0.6 + 0.35 * float(i);
        try add(if (i % 2 == 0) box_first else ball_first, .{ x, 0.5 * tall, z }, .{ 1.1, tall, 1.1 }, 0.4 * float(i), hue(i));
    }
}

/// The camera stands on the floor inside a corridor whose walls pass behind it.
fn nearPlane() !void {
    look(.{ 0.3, 0.8, 4 }, .{ 0, 1.1, -4 });
    try ground();
    for ([_]f32{ -1.4, 1.4 }) |x| try add(box_first, .{ x, 1, 0 }, .{ 0.2, 2, 14 }, 0, .{ 0.8, 0.6, 0.5 });
    try add(ball_first, .{ 0, 0.7, -2 }, .{ 1.2, 1.2, 1.2 }, 0, hue(4));
}

/// The floor reaches past the far plane.
fn farPlane() !void {
    look(.{ 0, 12, 60 }, .{ 0, 4, 0 });
    try add(box_first, .{ 0, -0.5, 0 }, .{ 700, 1, 700 }, 0, .{ 0.5, 0.7, 0.4 });
    for (0..10) |i| try add(box_first, .{ 14 * float(i) - 63, 8, -12 * float(i) }, .{ 7, 16, 7 }, 0.3, hue(i));
}

fn ground() !void {
    try add(box_first, .{ 0, -0.1, 0 }, .{ 24, 0.2, 24 }, 0, .{ 0.55, 0.7, 0.5 });
}

fn add(first: u32, p: mesh.Vec3, size: mesh.Vec3, yaw: f32, tint: mesh.Vec3) !void {
    const s = @sin(yaw);
    const c = @cos(yaw);
    try objects.append(.{
        .axis_x = .{ c * size[0], 0, -s * size[0] },
        .first_vertex = float(first),
        .axis_y = .{ 0, size[1], 0 },
        .vertex_count = float(if (first == ball_first) ball_count else box_count),
        .axis_z = .{ s * size[2], 0, c * size[2] },
        .origin = p,
        .tint = tint,
    });
}

fn look(eye: mesh.Vec3, focus: mesh.Vec3) void {
    const d: mesh.Vec3 = .{ focus[0] - eye[0], focus[1] - eye[1], focus[2] - eye[2] };
    const distance = @sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
    const f: mesh.Vec3 = .{ d[0] / distance, d[1] / distance, d[2] / distance };
    const flat = @sqrt(f[0] * f[0] + f[2] * f[2]);
    const r: mesh.Vec3 = .{ -f[2] / flat, 0, f[0] / flat };
    view = .{
        .eye = eye,
        .forward = f,
        .tan_half_fov = 0.6,
        .right = r,
        .aspect = @as(f32, width) / height,
        .up = .{ -r[2] * f[1], r[2] * f[0] - r[0] * f[2], r[0] * f[1] },
        .focus_distance = distance,
        .horizon = .{ 0.95, 0.85, 0.7 },
        .fog_start = 40,
        .zenith = .{ 0.3, 0.55, 0.8 },
        .fog_end = 170,
        .to_sun = .{ 0.45, 0.8, 0.4 },
        .time_seconds = 3,
    };
}

fn hue(i: usize) mesh.Vec3 {
    const t = float(i);
    return .{ 0.6 + 0.35 * @sin(t), 0.6 + 0.35 * @sin(t + 2.1), 0.6 + 0.35 * @sin(t + 4.2) };
}

fn buildVertices() void {
    var n: usize = box_first;
    for (0..3) |axis| for ([_]f32{ -0.5, 0.5 }) |side| {
        for ([_][2]f32{ .{ -0.5, -0.5 }, .{ 0.5, -0.5 }, .{ 0.5, 0.5 }, .{ -0.5, -0.5 }, .{ 0.5, 0.5 }, .{ -0.5, 0.5 } }) |corner| {
            var p: mesh.Vec3 = undefined;
            p[axis] = side;
            p[(axis + 1) % 3] = corner[0];
            p[(axis + 2) % 3] = corner[1];
            var normal: mesh.Vec3 = @splat(0);
            normal[axis] = 2 * side;
            put(&n, p, normal);
        }
    };
    n = ball_first;
    for (0..ball_rings) |ring| for (0..ball_sides) |side| {
        for ([_][2]usize{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 0, 0 }, .{ 1, 1 }, .{ 0, 1 } }) |corner| {
            const down = std.math.pi * float(ring + corner[0]) / ball_rings;
            const around = 2 * std.math.pi * float(side + corner[1]) / ball_sides;
            const normal: mesh.Vec3 = .{ @sin(down) * @cos(around), @cos(down), @sin(down) * @sin(around) };
            put(&n, .{ 0.5 * normal[0], 0.5 * normal[1], 0.5 * normal[2] }, normal);
        }
    };
}

fn put(n: *usize, position: mesh.Vec3, normal: mesh.Vec3) void {
    vertices[n.*] = .{ .position = position, .normal = normal, .color = .{ 235, 235, 235, 255 } };
    n.* += 1;
}

fn float(n: anytype) f32 {
    return @floatFromInt(n);
}

export fn parityInit() u32 {
    buildVertices();
    table = .init(.glsl_es_300, &vertices);
    return scenes.len;
}
export fn parityTable() usize {
    return @intFromPtr(&table);
}
export fn parityNamePtr(index: u32) usize {
    return @intFromPtr(scenes[index].name.ptr);
}
export fn parityNameLen(index: u32) usize {
    return scenes[index].name.len;
}
export fn parityWidth() u32 {
    return width;
}
export fn parityHeight() u32 {
    return height;
}
export fn parityScene(index: u32, shadow_size: u32) u32 {
    objects.clear();
    scenes[index].build() catch return 0;
    batches.build(objects.slice(), vertices.len) catch return 0;
    frame = .init(&view, shadow_size);
    table.update(&frame, &batches);
    target.render(&view, objects.slice(), &vertices) catch return 0;
    return objects.count;
}
export fn parityDepth() usize {
    return @intFromPtr(&depth);
}
export fn parityCompare() usize {
    comparison = target.compare(&depth, .bottom_up, &scratch);
    return @intFromPtr(&comparison);
}
export fn parityPasses() u32 {
    return @intFromBool(comparison.passes());
}
