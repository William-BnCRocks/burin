const std = @import("std");
const assert = std.debug.assert;
const instance = @import("instance.zig");
const theme = @import("theme.zig");
const atlas_mod = @import("atlas.zig");
const kit = @import("kit.zig");
const spring = @import("spring.zig");

pub const MAX_CANVAS_ITEMS: u32 = 32;

pub const CanvasItem = struct {
    id: u32 = 0,
    world_rect: [4]f32 = .{ 0, 0, 100, 60 },
    title: [24]u8 = @splat(0),
    title_len: u8 = 0,
    subtitle: [28]u8 = @splat(0),
    subtitle_len: u8 = 0,
    accent: theme.Color = .{ 0.22, 0.74, 0.97, 1.0 },

    pub fn titleSlice(self: *const CanvasItem) []const u8 {
        return self.title[0..self.title_len];
    }

    pub fn subtitleSlice(self: *const CanvasItem) []const u8 {
        return self.subtitle[0..self.subtitle_len];
    }
};

/// Static-capacity 2D pan/zoom spatial canvas camera and radar minimap widget.
/// Projects world-space cards into screen space and renders an interactive radar
/// minimap showing all world nodes and the live camera viewport frustum.
/// Zero recursion, zero heap allocations.
pub const SpatialMinimap = struct {
    items: [MAX_CANVAS_ITEMS]CanvasItem = @splat(.{}),
    item_count: u32 = 0,
    world_w: f32 = 2400.0,
    world_h: f32 = 1600.0,
    cam_x: spring.SpringTrack = .{},
    cam_y: spring.SpringTrack = .{},
    cam_zoom: spring.SpringTrack = .{},
    active_item_id: u32 = 0,

    pub fn reset(self: *SpatialMinimap, world_w: f32, world_h: f32) void {
        assert(world_w > 100.0 and world_h > 100.0);
        self.item_count = 0;
        self.world_w = world_w;
        self.world_h = world_h;
        self.cam_x = spring.SpringTrack.initSettled(0.0, .SMOOTH);
        self.cam_y = spring.SpringTrack.initSettled(0.0, .SMOOTH);
        self.cam_zoom = spring.SpringTrack.initSettled(1.0, .SMOOTH);
        self.active_item_id = 0;
    }

    pub fn addItem(
        self: *SpatialMinimap,
        id: u32,
        world_rect: [4]f32,
        title_str: []const u8,
        subtitle_str: []const u8,
        accent: theme.Color,
    ) error{CanvasFull}!void {
        if (self.item_count >= MAX_CANVAS_ITEMS) return error.CanvasFull;
        var it: CanvasItem = .{
            .id = id,
            .world_rect = world_rect,
            .accent = accent,
        };
        const tl: u8 = @intCast(@min(title_str.len, it.title.len));
        @memcpy(it.title[0..tl], title_str[0..tl]);
        it.title_len = tl;

        const sl: u8 = @intCast(@min(subtitle_str.len, it.subtitle.len));
        @memcpy(it.subtitle[0..sl], subtitle_str[0..sl]);
        it.subtitle_len = sl;

        self.items[self.item_count] = it;
        self.item_count += 1;
    }

    pub fn focusWorldPoint(self: *SpatialMinimap, wx: f32, wy: f32, zoom: f32) void {
        assert(std.math.isFinite(wx) and std.math.isFinite(wy));
        const z = std.math.clamp(zoom, 0.25, 4.0);
        self.cam_x.retarget(wx, .SMOOTH);
        self.cam_y.retarget(wy, .SMOOTH);
        self.cam_zoom.retarget(z, .SMOOTH);
    }

    pub fn step(self: *SpatialMinimap, dt_s: f32) void {
        const dt_ns: u64 = @intFromFloat(@round(dt_s * 1_000_000_000.0));
        _ = self.cam_x.step(dt_ns);
        _ = self.cam_y.step(dt_ns);
        _ = self.cam_zoom.step(dt_ns);
    }

    pub fn worldToScreen(self: *const SpatialMinimap, wx: f32, wy: f32, view_rect: [4]f32) [2]f32 {
        const z = @max(0.25, self.cam_zoom.value);
        const cx = view_rect[0] + view_rect[2] * 0.5;
        const cy = view_rect[1] + view_rect[3] * 0.5;
        return .{
            cx + (wx - self.cam_x.value) * z,
            cy + (wy - self.cam_y.value) * z,
        };
    }

    pub fn screenToWorld(self: *const SpatialMinimap, sx: f32, sy: f32, view_rect: [4]f32) [2]f32 {
        const z = @max(0.25, self.cam_zoom.value);
        const cx = view_rect[0] + view_rect[2] * 0.5;
        const cy = view_rect[1] + view_rect[3] * 0.5;
        return .{
            self.cam_x.value + (sx - cx) / z,
            self.cam_y.value + (sy - cy) / z,
        };
    }

    pub fn emitMinimap(
        self: *const SpatialMinimap,
        ui: *kit.DrawBuilder,
        ga: *atlas_mod.GlyphAtlas,
        map_rect: [4]f32,
        viewport_world_w: f32,
        viewport_world_h: f32,
    ) !void {
        try ui.card(map_rect[0], map_rect[1], map_rect[2], map_rect[3], 16.0, true);
        try ga.emitText(ui.buf, &ui.len, "SPATIAL RADAR MINIMAP (WORLD 2400X1600)", map_rect[0] + 16.0, map_rect[1] + 14.0, 11, .{ 0.58, 0.64, 0.72, 1.0 }, null);

        const pad: f32 = 16.0;
        const inner_x = map_rect[0] + pad;
        const inner_y = map_rect[1] + 38.0;
        const inner_w = map_rect[2] - pad * 2.0;
        const inner_h = map_rect[3] - 52.0;

        try ui.push(.{
            .rect = .{ inner_x, inner_y, inner_w, inner_h },
            .radii = .{ 10, 10, 10, 10 },
            .fill_rgba = .{ 0.04, 0.06, 0.12, 0.88 },
            .border_rgba = .{ 1.0, 1.0, 1.0, 0.12 },
            .border_width = 1.0,
        });

        const sx = inner_w / self.world_w;
        const sy = inner_h / self.world_h;

        // World items as scaled radar blips.
        var i: u32 = 0;
        while (i < self.item_count) : (i += 1) {
            const it = &self.items[i];
            const wr = it.world_rect;
            const bx = inner_x + wr[0] * sx;
            const by = inner_y + wr[1] * sy;
            const bw = @max(8.0, wr[2] * sx);
            const bh = @max(6.0, wr[3] * sy);
            const is_act = (it.id == self.active_item_id);

            try ui.push(.{
                .rect = .{ bx, by, bw, bh },
                .radii = .{ 4, 4, 4, 4 },
                .fill_rgba = .{ it.accent[0], it.accent[1], it.accent[2], if (is_act) 0.85 else 0.42 },
                .border_rgba = .{ it.accent[0], it.accent[1], it.accent[2], 0.95 },
                .border_width = if (is_act) 1.6 else 1.0,
            });
        }

        // Camera frustum indicator rectangle.
        const z = @max(0.25, self.cam_zoom.value);
        const fw = (viewport_world_w / z) * sx;
        const fh = (viewport_world_h / z) * sy;
        const fx = std.math.clamp(inner_x + self.cam_x.value * sx - fw * 0.5, inner_x, inner_x + inner_w - fw);
        const fy = std.math.clamp(inner_y + self.cam_y.value * sy - fh * 0.5, inner_y, inner_y + inner_h - fh);

        try ui.push(.{
            .rect = .{ fx, fy, fw, fh },
            .radii = .{ 6, 6, 6, 6 },
            .fill_rgba = .{ 0.22, 0.74, 0.97, 0.14 },
            .border_rgba = .{ 0.45, 0.85, 1.0, 0.95 },
            .border_width = 1.6,
        });
    }
};

test "spatial minimap round-trips world and screen coordinates cleanly" {
    var sm: SpatialMinimap = .{};
    sm.reset(2400.0, 1600.0);
    sm.focusWorldPoint(1200.0, 800.0, 2.0);
    sm.step(1.0); // allow smooth spring to settle

    const view = [4]f32{ 0.0, 0.0, 800.0, 600.0 };
    const scr = sm.worldToScreen(1300.0, 750.0, view);
    const wrld = sm.screenToWorld(scr[0], scr[1], view);

    try std.testing.expectApproxEqAbs(@as(f32, 1300.0), wrld[0], 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 750.0), wrld[1], 0.5);
}
