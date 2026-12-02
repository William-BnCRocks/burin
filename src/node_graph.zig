const std = @import("std");
const assert = std.debug.assert;
const instance = @import("instance.zig");
const theme = @import("theme.zig");
const atlas_mod = @import("atlas.zig");
const kit = @import("kit.zig");

pub const MAX_GRAPH_NODES: u32 = 64;
pub const MAX_GRAPH_PORTS: u32 = 256;
pub const MAX_GRAPH_CABLES: u32 = 128;
pub const BEZIER_STEPS: u32 = 14;

pub const PortSide = enum(u8) {
    input_left,
    output_right,
};

pub const GraphNode = struct {
    id: u32 = 0,
    x: f32 = 0.0,
    y: f32 = 0.0,
    w: f32 = 180.0,
    h: f32 = 100.0,
    title: [32]u8 = @splat(0),
    title_len: u8 = 0,
    accent: theme.Color = .{ 0.2, 0.7, 1.0, 1.0 },

    pub fn titleSlice(self: *const GraphNode) []const u8 {
        return self.title[0..self.title_len];
    }
};

pub const GraphPort = struct {
    id: u32 = 0,
    node_id: u32 = 0,
    side: PortSide = .input_left,
    slot_index: u16 = 0,
    label: [16]u8 = @splat(0),
    label_len: u8 = 0,
    color: theme.Color = .{ 0.2, 0.8, 0.6, 1.0 },

    pub fn labelSlice(self: *const GraphPort) []const u8 {
        return self.label[0..self.label_len];
    }
};

pub const GraphCable = struct {
    from_port_id: u32 = 0,
    to_port_id: u32 = 0,
    color: theme.Color = .{ 0.3, 0.8, 1.0, 1.0 },
    pulse_t: f32 = 0.0,
};

/// Static-capacity node-graph and cubic-Bezier cable canvas engine.
/// Zero recursion, zero heap allocations, spatial port & node hit testing.
pub const NodeGraph = struct {
    nodes: [MAX_GRAPH_NODES]GraphNode = @splat(.{}),
    node_count: u32 = 0,
    ports: [MAX_GRAPH_PORTS]GraphPort = @splat(.{}),
    port_count: u32 = 0,
    cables: [MAX_GRAPH_CABLES]GraphCable = @splat(.{}),
    cable_count: u32 = 0,

    pub fn reset(self: *NodeGraph) void {
        self.node_count = 0;
        self.port_count = 0;
        self.cable_count = 0;
    }

    pub fn addNode(
        self: *NodeGraph,
        id: u32,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        title_str: []const u8,
        accent: theme.Color,
    ) error{NodesFull}!void {
        assert(w >= 60.0 and h >= 40.0);
        if (self.node_count >= MAX_GRAPH_NODES) return error.NodesFull;
        var n: GraphNode = .{
            .id = id,
            .x = x,
            .y = y,
            .w = w,
            .h = h,
            .accent = accent,
        };
        const tl: u8 = @intCast(@min(title_str.len, n.title.len));
        @memcpy(n.title[0..tl], title_str[0..tl]);
        n.title_len = tl;
        self.nodes[self.node_count] = n;
        self.node_count += 1;
    }

    pub fn moveNode(self: *NodeGraph, id: u32, new_x: f32, new_y: f32) void {
        var i: u32 = 0;
        while (i < self.node_count) : (i += 1) {
            if (self.nodes[i].id == id) {
                self.nodes[i].x = new_x;
                self.nodes[i].y = new_y;
                return;
            }
        }
    }

    pub fn addPort(
        self: *NodeGraph,
        id: u32,
        node_id: u32,
        side: PortSide,
        slot_index: u16,
        label_str: []const u8,
        color: theme.Color,
    ) error{PortsFull}!void {
        if (self.port_count >= MAX_GRAPH_PORTS) return error.PortsFull;
        var p: GraphPort = .{
            .id = id,
            .node_id = node_id,
            .side = side,
            .slot_index = slot_index,
            .color = color,
        };
        const ll: u8 = @intCast(@min(label_str.len, p.label.len));
        @memcpy(p.label[0..ll], label_str[0..ll]);
        p.label_len = ll;
        self.ports[self.port_count] = p;
        self.port_count += 1;
    }

    pub fn connect(
        self: *NodeGraph,
        from_port_id: u32,
        to_port_id: u32,
        color: theme.Color,
        pulse_t: f32,
    ) error{CablesFull}!void {
        if (self.cable_count >= MAX_GRAPH_CABLES) return error.CablesFull;
        self.cables[self.cable_count] = .{
            .from_port_id = from_port_id,
            .to_port_id = to_port_id,
            .color = color,
            .pulse_t = pulse_t,
        };
        self.cable_count += 1;
    }

    pub fn findNode(self: *const NodeGraph, id: u32) ?*const GraphNode {
        var i: u32 = 0;
        while (i < self.node_count) : (i += 1) {
            if (self.nodes[i].id == id) return &self.nodes[i];
        }
        return null;
    }

    pub fn portAnchor(self: *const NodeGraph, port_id: u32) ?[2]f32 {
        var i: u32 = 0;
        while (i < self.port_count) : (i += 1) {
            const p = &self.ports[i];
            if (p.id == port_id) {
                const n = self.findNode(p.node_id) orelse return null;
                const px = switch (p.side) {
                    .input_left => n.x,
                    .output_right => n.x + n.w,
                };
                const py = n.y + 48.0 + @as(f32, @floatFromInt(p.slot_index)) * 24.0;
                return .{ px, py };
            }
        }
        return null;
    }

    pub fn hitTestPort(self: *const NodeGraph, x: f32, y: f32, radius: f32) ?u32 {
        const r2 = radius * radius;
        var i: u32 = 0;
        while (i < self.port_count) : (i += 1) {
            const pid = self.ports[i].id;
            if (self.portAnchor(pid)) |pt| {
                const dx = x - pt[0];
                const dy = y - pt[1];
                if (dx * dx + dy * dy <= r2) return pid;
            }
        }
        return null;
    }

    pub fn emit(self: *const NodeGraph, ui: *kit.DrawBuilder, ga: *atlas_mod.GlyphAtlas) !void {
        // 1. Emit cubic-Bezier cables first so they route cleanly between node sockets.
        var ci: u32 = 0;
        while (ci < self.cable_count) : (ci += 1) {
            const c = self.cables[ci];
            const p0 = self.portAnchor(c.from_port_id) orelse continue;
            const p3 = self.portAnchor(c.to_port_id) orelse continue;
            const dx = @max(45.0, @abs(p3[0] - p0[0]) * 0.48);
            const p1 = [2]f32{ p0[0] + dx, p0[1] };
            const p2 = [2]f32{ p3[0] - dx, p3[1] };

            var s: u32 = 0;
            while (s < BEZIER_STEPS) : (s += 1) {
                const t0 = @as(f32, @floatFromInt(s)) / @as(f32, @floatFromInt(BEZIER_STEPS));
                const t1 = @as(f32, @floatFromInt(s + 1)) / @as(f32, @floatFromInt(BEZIER_STEPS));
                const a = evalCubic(p0, p1, p2, p3, t0);
                const b = evalCubic(p0, p1, p2, p3, t1);
                try ui.push(.{
                    .rect = .{ a[0], a[1], b[0], b[1] },
                    .radii = .{ 2.4, 0, 0, 0 },
                    .fill_rgba = c.color,
                    .kind = @backingInt(instance.Kind.segment),
                });
            }

            // Animated signal packet riding along the cubic Bezier cable.
            const pkt = evalCubic(p0, p1, p2, p3, std.math.clamp(c.pulse_t, 0.0, 1.0));
            try ui.push(.{
                .rect = .{ pkt[0] - 18.0, pkt[1] - 18.0, 36.0, 36.0 },
                .fill_rgba = .{ c.color[0], c.color[1], c.color[2], 0.45 },
                .kind = @backingInt(instance.Kind.glow),
            });
            try ui.push(.{
                .rect = .{ pkt[0] - 4.5, pkt[1] - 4.5, 9.0, 9.0 },
                .radii = .{ 4.5, 4.5, 4.5, 4.5 },
                .fill_rgba = .{ 1.0, 1.0, 1.0, 0.98 },
                .border_rgba = c.color,
                .border_width = 1.8,
            });
        }

        // 2. Emit frosted-glass node cards with colored header strips.
        var ni: u32 = 0;
        while (ni < self.node_count) : (ni += 1) {
            const n = &self.nodes[ni];
            try ui.card(n.x, n.y, n.w, n.h, 14.0, true);
            // Header accent bar.
            try ui.push(.{
                .rect = .{ n.x + 1.0, n.y + 1.0, n.w - 2.0, 30.0 },
                .radii = .{ 13.0, 13.0, 2.0, 2.0 },
                .fill_rgba = .{ n.accent[0], n.accent[1], n.accent[2], 0.26 },
                .border_rgba = .{ n.accent[0], n.accent[1], n.accent[2], 0.65 },
                .border_width = 1.0,
            });
            try ga.emitText(ui.buf, &ui.len, n.titleSlice(), n.x + 12.0, n.y + 10.0, 11, .{ 0.95, 0.97, 1.0, 1.0 }, null);
        }

        // 3. Emit port sockets and port labels.
        var pi: u32 = 0;
        while (pi < self.port_count) : (pi += 1) {
            const p = &self.ports[pi];
            const pt = self.portAnchor(p.id) orelse continue;
            try ui.push(.{
                .rect = .{ pt[0] - 5.5, pt[1] - 5.5, 11.0, 11.0 },
                .radii = .{ 5.5, 5.5, 5.5, 5.5 },
                .fill_rgba = p.color,
                .border_rgba = .{ 0.95, 0.98, 1.0, 0.9 },
                .border_width = 1.5,
            });
            const label = p.labelSlice();
            if (label.len > 0) {
                const lx = switch (p.side) {
                    .input_left => pt[0] + 10.0,
                    .output_right => pt[0] - 10.0 - atlas_mod.GlyphAtlas.measureWidth(label, 10),
                };
                try ga.emitText(ui.buf, &ui.len, label, lx, pt[1] - 5.0, 10, .{ 0.82, 0.87, 0.94, 1.0 }, null);
            }
        }
    }
};

pub fn evalCubic(p0: [2]f32, p1: [2]f32, p2: [2]f32, p3: [2]f32, t: f32) [2]f32 {
    const u = 1.0 - t;
    const w0 = u * u * u;
    const w1 = 3.0 * u * u * t;
    const w2 = 3.0 * u * t * t;
    const w3 = t * t * t;
    return .{
        w0 * p0[0] + w1 * p1[0] + w2 * p2[0] + w3 * p3[0],
        w0 * p0[1] + w1 * p1[1] + w2 * p2[1] + w3 * p3[1],
    };
}

test "node graph computes port anchors, hit tests ports, and emits cubic bezier cables" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    var ng: NodeGraph = .{};
    ng.reset();
    const dark = theme.resolve(true);
    try ng.addNode(1, 40, 60, 180, 110, "SDF GENERATOR", dark.accent);
    try ng.addNode(2, 320, 100, 180, 110, "FROSTED BLUR", dark.success);
    try ng.addPort(10, 1, .output_right, 0, "DIST", dark.accent);
    try ng.addPort(20, 2, .input_left, 0, "SRC", dark.success);
    try ng.connect(10, 20, dark.accent, 0.5);

    const p10 = ng.portAnchor(10) orelse return error.MissingAnchor;
    try std.testing.expectApproxEqAbs(@as(f32, 220.0), p10[0], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 108.0), p10[1], 0.01);
    try std.testing.expectEqual(@as(?u32, 10), ng.hitTestPort(221.0, 107.0, 8.0));

    var buf: [256]instance.Instance = @splat(.{});
    var ui = kit.DrawBuilder.init(&buf, dark, ga);
    try ng.emit(&ui, ga);
    try std.testing.expect(ui.slice().len >= 20);
}
