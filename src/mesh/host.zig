//! The table a graphics host reads to draw without knowing any layout. In wasm32
//! each span is two 32-bit words, which is what `hosts/web/burin_mesh.mjs` expects.

const std = @import("std");
const draw = @import("draw.zig");
const packet = @import("packet.zig");
const shader = @import("shader.zig");

/// Bytes owned by the application.
pub const Span = extern struct {
    ptr: usize,
    len: usize,

    pub fn of(slice: anytype) Span {
        const bytes = std.mem.sliceAsBytes(slice);
        return .{ .ptr = @intFromPtr(bytes.ptr), .len = bytes.len };
    }
};

const stage_count = std.enums.values(shader.Stage).len;

/// Hosts keep the address of one table and read it again on every frame.
pub const Table = extern struct {
    frame: Span,
    instances: Span,
    batches: Span,
    /// The spans below may only change before the host is created.
    vertices: Span,
    attributes: Span,
    shaders: [stage_count]Span,

    pub fn init(comptime dialect: shader.Dialect, vertices: []align(1) const packet.Vertex) Table {
        var table: Table = .{
            .frame = .of(&[_]u8{}),
            .instances = .of(&[_]u8{}),
            .batches = .of(&[_]u8{}),
            .vertices = .of(vertices),
            .attributes = .of(&draw.attributes),
            .shaders = undefined,
        };
        inline for (comptime std.enums.values(shader.Stage), 0..) |stage, i| table.shaders[i] = .of(shader.glsl(dialect, stage));
        return table;
    }

    /// Points the table at this frame. `frame` and `batches` must outlive the draw.
    /// `batches` is a pointer to a built `draw.Batches`.
    pub fn update(self: *Table, frame: *const draw.Frame, batches: anytype) void {
        self.frame = .of(frame[0..1]);
        self.instances = .of(batches.instanceSlice());
        self.batches = .of(batches.batchSlice());
    }
};

comptime {
    const word = @sizeOf(usize);
    std.debug.assert(@sizeOf(Table) == 2 * word * (5 + stage_count));
    for (.{ "frame", "instances", "batches", "vertices", "attributes", "shaders" }, 0..) |name, i| {
        std.debug.assert(@offsetOf(Table, name) == 2 * word * i);
    }
}

test "the table describes the current frame" {
    const vertices: [3]packet.Vertex = @splat(.{ .position = @splat(0), .normal = @splat(0), .color = @splat(0) });
    var table: Table = .init(.glsl_es_300, &vertices);
    try std.testing.expectEqual(84, table.vertices.len);
    try std.testing.expectEqual(8 * @sizeOf(draw.Attribute), table.attributes.len);
    try std.testing.expectEqual(shader.glsl(.glsl_es_300, .depth_fragment).len, table.shaders[7].len);
    try std.testing.expectEqual(0, table.batches.len);

    var batches: draw.Batches(1) = .{};
    try batches.build(&.{.{
        .axis_x = @splat(0),
        .axis_y = @splat(0),
        .axis_z = @splat(0),
        .origin = @splat(0),
        .tint = @splat(0),
        .first_vertex = 0,
        .vertex_count = 3,
    }}, vertices.len);
    const frame: draw.Frame = std.mem.zeroes(draw.Frame);
    table.update(&frame, &batches);
    try std.testing.expectEqual(@intFromPtr(&frame), table.frame.ptr);
    try std.testing.expectEqual(160, table.frame.len);
    try std.testing.expectEqual(80, table.instances.len);
    try std.testing.expectEqual(16, table.batches.len);
}
