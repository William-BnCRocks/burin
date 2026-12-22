//! Links `burin_mesh` for bare-metal targets. Generic declarations are compiled
//! only when used, so this file uses each of them.

const mesh = @import("burin_mesh");

const capacity: mesh.Capacity = .{ .objects = 4, .overlays = 2 };

var objects: mesh.Objects(capacity.objects) = .{};
var overlays: [capacity.overlays]mesh.Overlay = undefined;
var bytes: [capacity.packetBytes()]u8 align(4) = undefined;
var batches: mesh.Batches(capacity.objects) = .{};
var target: mesh.raster.Target(16, 10) = undefined;
var depth: [160]f32 = undefined;
var scratch: [160]f32 = undefined;
var view: mesh.View = undefined;
var vertices: [3]mesh.Vertex = undefined;
var table: mesh.host.Table = undefined;
var frame: mesh.Frame = undefined;
var passed: bool = false;

fn exercise() !void {
    if (objects.last()) |object| try objects.append(object.*);
    const packet: mesh.Packet = .{ .view = &view, .objects = objects.slice(), .overlays = &overlays };
    _ = try packet.write(&bytes);
    const copy: mesh.Packet = try .read(&bytes, objects.count);
    try copy.validate(vertices.len);
    bytes[0] = copy.sha256()[0];
    try batches.build(copy.objects, vertices.len);
    frame = .init(copy.view, 1024);
    table = .init(.glsl_330, &vertices);
    table.update(&frame, &batches);
    try target.render(copy.view, copy.objects, &vertices);
    passed = target.compare(&depth, .bottom_up, &scratch).passes();
    objects.clear();
}

export fn _start() callconv(.c) noreturn {
    exercise() catch {
        passed = false;
    };
    while (true) {}
}
