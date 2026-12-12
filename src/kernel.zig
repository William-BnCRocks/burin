const std = @import("std");
const assert = std.debug.assert;
const protocol = @import("protocol.zig");
const layout = @import("layout.zig");
const instance = @import("instance.zig");
const spring = @import("spring.zig");
const theme = @import("theme.zig");

pub const MAX_INSTANCES: u32 = layout.MAX_NODES;

pub const FrameSummary = struct {
    frame_index: u64,
    clock_ns: u64,
    node_count: u32,
    instance_count: u32,
    active_springs: u32,
    last_hit_node: ?u32,
};

/// Zero-I/O deterministic UI kernel.
/// Allocate once at startup; zero heap allocations during command ingest, stepping, or painting.
pub const Kernel = struct {
    arena: layout.LayoutArena = .{},
    instances: [MAX_INSTANCES]instance.Instance = @splat(.{}),
    instance_count: u32 = 0,

    viewport_w: u32 = 800,
    viewport_h: u32 = 600,
    scale_factor: f32 = 1.0,
    layout_dirty: bool = true,

    frame_index: u64 = 0,
    clock_ns: u64 = 0,
    last_seq: u32 = 0,
    last_hit_node: ?u32 = null,

    pub fn initInPlace(self: *Kernel, width: u32, height: u32) void {
        const max_dim: u32 = @intFromFloat(layout.MAX_DIMENSION);
        assert(width > 0 and height > 0 and width <= max_dim and height <= max_dim);
        self.arena.reset();
        self.instance_count = 0;
        self.viewport_w = @min(width, max_dim);
        self.viewport_h = @min(height, max_dim);
        self.scale_factor = 1.0;
        self.layout_dirty = true;
        self.frame_index = 0;
        self.clock_ns = 0;
        self.last_seq = 0;
        self.last_hit_node = null;
    }

    pub fn drawList(self: *const Kernel) []const instance.Instance {
        assert(self.instance_count <= MAX_INSTANCES);
        return self.instances[0..self.instance_count];
    }

    /// Processes a single verified 128-byte binary wire command.
    pub fn ingest(self: *Kernel, cmd: *const protocol.Command) !void {
        const opcode = try cmd.verify();
        self.last_seq = cmd.header.seq;

        switch (opcode) {
            .noop => {},
            .set_viewport => {
                const vp = cmd.payload.viewport;
                if (vp.width == 0 or vp.height == 0 or vp.width > @as(u32, @intFromFloat(layout.MAX_DIMENSION)) or vp.height > @as(u32, @intFromFloat(layout.MAX_DIMENSION))) return error.InvalidViewport;
                if (!std.math.isFinite(vp.scale_factor) or vp.scale_factor <= 0.0) return error.InvalidScale;
                self.viewport_w = vp.width;
                self.viewport_h = vp.height;
                self.scale_factor = vp.scale_factor;
                self.layout_dirty = true;
            },
            .upsert_node => {
                const u = cmd.payload.upsert_node;
                const dir = std.enums.fromInt(layout.LayoutDir, u.dir) orelse return error.InvalidEnum;
                const align_items = std.enums.fromInt(layout.Align, u.align_items) orelse return error.InvalidEnum;
                const pos_mode = std.enums.fromInt(layout.PositionMode, u.position_mode) orelse return error.InvalidEnum;
                const role = std.enums.fromInt(layout.Role, u.role) orelse return error.InvalidEnum;
                const label_len: usize = @min(@as(usize, u.label_len), u.label.len);

                const style: layout.NodeStyle = .{
                    .width = u.width,
                    .height = u.height,
                    .pos_x = u.pos_x,
                    .pos_y = u.pos_y,
                    .padding = u.padding,
                    .gap = u.gap,
                    .radius = u.radius,
                    .border_width = u.border_width,
                    .shadow_blur = u.shadow_blur,
                    .shadow_offset_y = u.shadow_offset_y,
                    .fill = u.fill_rgba,
                    .border = u.border_rgba,
                    .shadow = u.shadow_rgba,
                    .dir = dir,
                    .align_items = align_items,
                    .position = pos_mode,
                    .role = role,
                    .fill_w = (u.flags & protocol.Command.FLAG_FILL_W) != 0,
                    .fill_h = (u.flags & protocol.Command.FLAG_FILL_H) != 0,
                    .justify_center = (u.flags & protocol.Command.FLAG_JUSTIFY_CENTER) != 0,
                    .clip_children = (u.flags & protocol.Command.FLAG_CLIP_CHILDREN) != 0,
                    .focusable = (u.flags & protocol.Command.FLAG_FOCUSABLE) != 0,
                    .checked = (u.flags & protocol.Command.FLAG_CHECKED) != 0,
                };
                _ = try self.arena.upsertNode(u.node_id, u.parent_id, style, u.label[0..label_len]);
                self.layout_dirty = true;
            },
            .remove_node => {
                _ = self.arena.removeSubtree(cmd.payload.remove_node.node_id);
                self.layout_dirty = true;
            },
            .set_spring_target => {
                const s = cmd.payload.spring_target;
                const field = std.enums.fromInt(protocol.SpringField, s.field) orelse return error.InvalidEnum;
                if (!std.math.isFinite(s.target) or !std.math.isFinite(s.duration_s) or !std.math.isFinite(s.bounce)) {
                    return error.InvalidSpringTarget;
                }
                switch (field) {
                    .pos_x, .pos_y => {
                        if (@abs(s.target) > layout.MAX_COORD) return error.InvalidSpringTarget;
                    },
                    .width, .height => {
                        if (s.target < 0.0 or s.target > layout.MAX_DIMENSION) return error.InvalidSpringTarget;
                    },
                    .fill_r, .fill_g, .fill_b, .fill_a => {},
                }
                const idx = self.arena.findIndexById(s.node_id) orelse return error.NodeNotFound;
                const cfg: spring.SpringConfig = .{
                    .duration_s = std.math.clamp(s.duration_s, 0.01, 5.0),
                    .bounce = std.math.clamp(s.bounce, -0.9, 0.9),
                };
                const node = &self.arena.nodes[idx];
                switch (field) {
                    .pos_x => {
                        node.client_geom_mask |= (1 << 0);
                        node.anim_x.retarget(s.target, cfg);
                    },
                    .pos_y => {
                        node.client_geom_mask |= (1 << 1);
                        node.anim_y.retarget(s.target, cfg);
                    },
                    .width => {
                        node.client_geom_mask |= (1 << 2);
                        node.anim_w.retarget(s.target, cfg);
                    },
                    .height => {
                        node.client_geom_mask |= (1 << 3);
                        node.anim_h.retarget(s.target, cfg);
                    },
                    .fill_r => node.anim_r.retarget(std.math.clamp(s.target, 0.0, 1.0), cfg),
                    .fill_g => node.anim_g.retarget(std.math.clamp(s.target, 0.0, 1.0), cfg),
                    .fill_b => node.anim_b.retarget(std.math.clamp(s.target, 0.0, 1.0), cfg),
                    .fill_a => node.anim_a.retarget(std.math.clamp(s.target, 0.0, 1.0), cfg),
                }
            },
            .pointer_event => {
                const p = cmd.payload.pointer;
                if (!std.math.isFinite(p.x) or !std.math.isFinite(p.y)) return error.InvalidPointer;
                if (self.layout_dirty) {
                    self.arena.computeLayout(@floatFromInt(self.viewport_w), @floatFromInt(self.viewport_h));
                    self.layout_dirty = false;
                }
                self.last_hit_node = self.arena.hitTest(p.x, p.y);
            },
            .commit_frame => {
                _ = self.step(cmd.payload.commit.dt_ns);
            },
            .reset_tree => {
                self.arena.reset();
                self.instance_count = 0;
                self.layout_dirty = true;
                self.last_hit_node = null;
            },
            .create_surface,
            .destroy_surface,
            .focus_surface,
            .query_tree,
            .invoke_node,
            .replay_seek,
            .attach_external_surface,
            .forward_input,
            .set_surface_bounds,
            .tile_surfaces,
            => return error.CompositorOnlyOpcode,
        }
    }

    /// Advances the virtual clock, computes layout if dirty, steps all active springs,
    /// and emits the flat 128-byte Instance draw list.
    pub fn step(self: *Kernel, dt_ns: u64) FrameSummary {
        self.clock_ns +%= dt_ns;
        self.frame_index += 1;

        if (self.layout_dirty) {
            self.arena.computeLayout(@floatFromInt(self.viewport_w), @floatFromInt(self.viewport_h));
            self.layout_dirty = false;
        }

        const order = self.arena.visualOrder();
        var active_springs: u32 = 0;
        self.instance_count = 0;

        for (order, 0..) |idx, z| {
            const node = &self.arena.nodes[idx];
            assert(node.alive);

            _ = node.anim_x.step(dt_ns);
            _ = node.anim_y.step(dt_ns);
            _ = node.anim_w.step(dt_ns);
            _ = node.anim_h.step(dt_ns);
            _ = node.anim_r.step(dt_ns);
            _ = node.anim_g.step(dt_ns);
            _ = node.anim_b.step(dt_ns);
            _ = node.anim_a.step(dt_ns);

            if (node.anim_x.active) active_springs += 1;
            if (node.anim_y.active) active_springs += 1;
            if (node.anim_w.active) active_springs += 1;
            if (node.anim_h.active) active_springs += 1;
            if (node.anim_r.active) active_springs += 1;
            if (node.anim_g.active) active_springs += 1;
            if (node.anim_b.active) active_springs += 1;
            if (node.anim_a.active) active_springs += 1;

            const rect = node.presentedRect();
            const fill = node.presentedFill();

            const has_visual = fill[3] > 0.001 or
                (node.style.border_width > 0.0 and node.style.border[3] > 0.001) or
                (node.style.shadow_blur > 0.0 and node.style.shadow[3] > 0.001);

            if (has_visual and self.instance_count < MAX_INSTANCES) {
                const r = node.style.radius;
                const clip = if (node.has_clip) self.arena.presentedClipRect(idx) else null;
                var inst: instance.Instance = .{
                    .rect = rect,
                    .radii = .{ r, r, r, r },
                    .fill_rgba = fill,
                    .border_rgba = node.style.border,
                    .shadow_rgba = node.style.shadow,
                    .clip_rect = clip orelse node.clip_rect,
                    .border_width = node.style.border_width,
                    .shadow_blur = node.style.shadow_blur,
                    .shadow_offset_x = 0.0,
                    .shadow_offset_y = node.style.shadow_offset_y,
                    .kind = @backingInt(instance.Kind.rect),
                    .flags = if (clip != null) instance.Instance.FLAG_CLIP_ENABLED else 0,
                    .node_id = node.id,
                    .z_order = @intCast(z),
                };
                inst.assertValid();
                self.instances[self.instance_count] = inst;
                self.instance_count += 1;
            }
        }

        return .{
            .frame_index = self.frame_index,
            .clock_ns = self.clock_ns,
            .node_count = self.arena.node_count,
            .instance_count = self.instance_count,
            .active_springs = active_springs,
            .last_hit_node = self.last_hit_node,
        };
    }

    /// Writes the deterministic accessibility and element tree as JSON.
    pub fn writeA11yJson(self: *const Kernel, writer: anytype) !void {
        try writer.print(
            "{{\"frame\":{d},\"clock_ns\":{d},\"viewport\":[{d},{d}],\"nodes\":[",
            .{ self.frame_index, self.clock_ns, self.viewport_w, self.viewport_h },
        );
        const order = self.arena.order_buf[0..self.arena.order_len];
        for (order, 0..) |idx, i| {
            const node = &self.arena.nodes[idx];
            const r = node.presentedRect();
            if (i > 0) try writer.writeByte(',');
            try writer.print(
                "{{\"id\":{d},\"role\":\"{s}\",\"label\":",
                .{ node.id, node.style.role.name() },
            );
            try writeJsonString(writer, node.labelSlice());
            try writer.print(
                ",\"focusable\":{},\"checked\":{},\"rect\":[{d:.1},{d:.1},{d:.1},{d:.1}]}}",
                .{
                    node.style.focusable,
                    node.style.checked,
                    r[0],
                    r[1],
                    r[2],
                    r[3],
                },
            );
        }
        try writer.writeAll("]}");
    }
};

test "kernel processes command stream and steps springs deterministically" {
    const gpa = std.testing.allocator;
    const k = try gpa.create(Kernel);
    defer gpa.destroy(k);
    k.initInPlace(320, 200);

    const dark = theme.resolve(true);

    var cmd_root: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.upsert_node), .seq = 1 },
        .payload = .{ .upsert_node = .{
            .node_id = 1,
            .parent_id = 0,
            .width = 0,
            .height = 0,
            .pos_x = 0,
            .pos_y = 0,
            .padding = 16,
            .gap = 12,
            .radius = 0,
            .border_width = 0,
            .shadow_blur = 0,
            .shadow_offset_y = 0,
            .fill_rgba = dark.bg,
            .border_rgba = .{ 0, 0, 0, 0 },
            .shadow_rgba = .{ 0, 0, 0, 0 },
            .dir = @backingInt(layout.LayoutDir.column),
            .align_items = @backingInt(layout.Align.center),
            .position_mode = @backingInt(layout.PositionMode.relative),
            .role = @backingInt(layout.Role.container),
            .flags = protocol.Command.FLAG_FILL_W | protocol.Command.FLAG_FILL_H | protocol.Command.FLAG_JUSTIFY_CENTER,
            .label_len = 4,
            .label = "root\x00\x00\x00".*,
        } },
    };
    cmd_root.finalize();
    try k.ingest(&cmd_root);

    var cmd_sw: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.upsert_node), .seq = 2 },
        .payload = .{ .upsert_node = .{
            .node_id = 2,
            .parent_id = 1,
            .width = 48,
            .height = 28,
            .pos_x = 0,
            .pos_y = 0,
            .padding = 0,
            .gap = 0,
            .radius = 14,
            .border_width = 1,
            .shadow_blur = 6,
            .shadow_offset_y = 2,
            .fill_rgba = dark.control_off,
            .border_rgba = dark.border,
            .shadow_rgba = dark.shadow,
            .dir = @backingInt(layout.LayoutDir.stack),
            .align_items = @backingInt(layout.Align.start),
            .position_mode = @backingInt(layout.PositionMode.relative),
            .role = @backingInt(layout.Role.switch_ctrl),
            .flags = protocol.Command.FLAG_FOCUSABLE,
            .label_len = 6,
            .label = "switch\x00".*,
        } },
    };
    cmd_sw.finalize();
    try k.ingest(&cmd_sw);

    const s1 = k.step(8_333_333);
    try std.testing.expectEqual(@as(u32, 2), s1.node_count);
    try std.testing.expectEqual(@as(u32, 2), s1.instance_count);
    try std.testing.expectEqual(@as(u32, 0), s1.active_springs);

    // Retarget fill_r via wire command and verify spring activates.
    var cmd_anim: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.set_spring_target), .seq = 3 },
        .payload = .{ .spring_target = .{
            .node_id = 2,
            .field = @backingInt(protocol.SpringField.fill_r),
            .target = 0.9,
            .duration_s = 0.2,
            .bounce = 0.1,
        } },
    };
    cmd_anim.finalize();
    try k.ingest(&cmd_anim);

    const s2 = k.step(8_333_333);
    try std.testing.expect(s2.active_springs >= 1);
}

fn writeJsonString(writer: anytype, s: []const u8) !void {
    try writer.writeByte('"');
    var i: usize = 0;
    while (i < s.len) {
        const ch = s[i];
        switch (ch) {
            '"' => {
                try writer.writeAll("\\\"");
                i += 1;
            },
            '\\' => {
                try writer.writeAll("\\\\");
                i += 1;
            },
            '\n' => {
                try writer.writeAll("\\n");
                i += 1;
            },
            '\r' => {
                try writer.writeAll("\\r");
                i += 1;
            },
            '\t' => {
                try writer.writeAll("\\t");
                i += 1;
            },
            else => {
                if (ch < 0x20) {
                    try writer.print("\\u{x:0>4}", .{ch});
                    i += 1;
                } else if (ch < 0x80) {
                    try writer.writeByte(ch);
                    i += 1;
                } else {
                    const seq_len = std.unicode.utf8ByteSequenceLength(ch) catch 0;
                    if (seq_len >= 2 and i + seq_len <= s.len and (std.unicode.utf8Decode(s[i .. i + seq_len]) catch null) != null) {
                        try writer.writeAll(s[i .. i + seq_len]);
                        i += seq_len;
                    } else {
                        try writer.writeAll("\\ufffd");
                        i += 1;
                    }
                }
            },
        }
    }
    try writer.writeByte('"');
}

test "kernel writeA11yJson escapes quotes, control bytes, valid multibyte, and malformed UTF-8 with U+FFFD" {
    const gpa = std.testing.allocator;
    const k = try gpa.create(Kernel);
    defer gpa.destroy(k);
    k.initInPlace(320, 200);

    const raw_label = "root \"quoted\" \\path\n\r\t\x01 caf\xc3\xa9 \xff \xe2\x82 end";
    _ = try k.arena.upsertNode(1, 0, .{ .width = 320, .height = 200 }, raw_label);
    _ = k.step(16_666_667);

    var out_buf: [1024]u8 = undefined;
    var fbs = std.Io.Writer.fixed(&out_buf);
    try k.writeA11yJson(&fbs);
    const json_slice = fbs.buffered();
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, json_slice, .{});
    defer parsed.deinit();

    const nodes = parsed.value.object.get("nodes").?.array;
    try std.testing.expectEqual(@as(usize, 1), nodes.items.len);
    const decoded_label = nodes.items[0].object.get("label").?.string;
    try std.testing.expectEqualStrings("root \"quoted\" \\path\n\r\t\x01 caf\xc3\xa9 \xef\xbf\xbd \xef\xbf\xbd\xef\xbf\xbd end", decoded_label);
}

test "kernel rejects non-finite and out-of-range spring targets without mutating animation state" {
    const gpa = std.testing.allocator;
    const k = try gpa.create(Kernel);
    defer gpa.destroy(k);
    k.initInPlace(800, 600);

    var c_root: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.upsert_node), .seq = 1 },
        .payload = .{ .upsert_node = .{
            .node_id = 1,
            .parent_id = 0,
            .width = 120,
            .height = 48,
            .pos_x = 20,
            .pos_y = 30,
            .padding = 0,
            .gap = 0,
            .radius = 4,
            .border_width = 0,
            .shadow_blur = 0,
            .shadow_offset_y = 0,
            .fill_rgba = .{ 0.2, 0.4, 0.6, 1.0 },
            .border_rgba = .{ 0, 0, 0, 0 },
            .shadow_rgba = .{ 0, 0, 0, 0 },
            .dir = 0,
            .align_items = 0,
            .position_mode = 1,
            .role = 1,
            .flags = 0,
            .label_len = 0,
            .label = @splat(0),
        } },
    };
    c_root.finalize();
    try k.ingest(&c_root);
    _ = k.step(16_666_667);

    const idx = k.arena.findIndexById(1).?;
    const orig_x = k.arena.nodes[idx].anim_x;
    const orig_w = k.arena.nodes[idx].anim_w;
    const orig_mask = k.arena.nodes[idx].client_geom_mask;

    const bad_springs = [_]protocol.Command{
        .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.set_spring_target), .seq = 2 },
            .payload = .{ .spring_target = .{ .node_id = 1, .field = @backingInt(protocol.SpringField.pos_x), .target = std.math.nan(f32), .duration_s = 0.2, .bounce = 0.0 } },
        },
        .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.set_spring_target), .seq = 3 },
            .payload = .{ .spring_target = .{ .node_id = 1, .field = @backingInt(protocol.SpringField.pos_x), .target = std.math.inf(f32), .duration_s = 0.2, .bounce = 0.0 } },
        },
        .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.set_spring_target), .seq = 4 },
            .payload = .{ .spring_target = .{ .node_id = 1, .field = @backingInt(protocol.SpringField.pos_x), .target = 100.0, .duration_s = std.math.nan(f32), .bounce = 0.0 } },
        },
        .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.set_spring_target), .seq = 5 },
            .payload = .{ .spring_target = .{ .node_id = 1, .field = @backingInt(protocol.SpringField.pos_x), .target = 100.0, .duration_s = 0.2, .bounce = -std.math.inf(f32) } },
        },
        .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.set_spring_target), .seq = 6 },
            .payload = .{ .spring_target = .{ .node_id = 1, .field = @backingInt(protocol.SpringField.pos_x), .target = layout.MAX_COORD + 10.0, .duration_s = 0.2, .bounce = 0.0 } },
        },
        .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.set_spring_target), .seq = 7 },
            .payload = .{ .spring_target = .{ .node_id = 1, .field = @backingInt(protocol.SpringField.width), .target = -5.0, .duration_s = 0.2, .bounce = 0.0 } },
        },
    };
    for (bad_springs) |raw| {
        var cmd = raw;
        cmd.finalize();
        try std.testing.expectError(error.InvalidSpringTarget, k.ingest(&cmd));
    }
    try std.testing.expectEqual(orig_mask, k.arena.nodes[idx].client_geom_mask);
    try std.testing.expectEqual(orig_x.value, k.arena.nodes[idx].anim_x.value);
    try std.testing.expectEqual(orig_x.target, k.arena.nodes[idx].anim_x.target);
    try std.testing.expectEqual(orig_w.target, k.arena.nodes[idx].anim_w.target);

    // Valid spring target still animates cleanly.
    var c_ok: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.set_spring_target), .seq = 8 },
        .payload = .{ .spring_target = .{ .node_id = 1, .field = @backingInt(protocol.SpringField.pos_x), .target = 240.0, .duration_s = 0.25, .bounce = 0.1 } },
    };
    c_ok.finalize();
    try k.ingest(&c_ok);
    const summary = k.step(16_666_667);
    try std.testing.expect(summary.active_springs >= 1);
    try std.testing.expectEqual(@as(f32, 240.0), k.arena.nodes[idx].anim_x.target);
}

test "kernel rejects oversized viewport dimensions" {
    var k: Kernel = undefined;
    k.initInPlace(100, 100);
    var bad: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.set_viewport), .seq = 1 },
        .payload = .{ .viewport = .{ .width = @as(u32, @intFromFloat(layout.MAX_DIMENSION)) + 1, .height = 100, .scale_factor = 1.0 } },
    };
    bad.finalize();
    try std.testing.expectError(error.InvalidViewport, k.ingest(&bad));
    try std.testing.expectEqual(@as(u32, 100), k.viewport_w);
    try std.testing.expectEqual(@as(u32, 100), k.viewport_h);
}
