const std = @import("std");
const assert = std.debug.assert;
const instance = @import("instance.zig");
const theme = @import("theme.zig");
const atlas_mod = @import("atlas.zig");
const kit = @import("kit.zig");
const spring = @import("spring.zig");

pub const MAX_DROP_ZONES: u32 = 16;

pub const DropZone = struct {
    id: u32 = 0,
    accept_kind: u16 = 0, // 0 accepts any kind
    rect: [4]f32 = .{ 0, 0, 0, 0 },
    title: [36]u8 = @splat(0),
    title_len: u8 = 0,
    accent: theme.Color = .{ 0.22, 0.74, 0.97, 1.0 },

    pub fn titleSlice(self: *const DropZone) []const u8 {
        return self.title[0..self.title_len];
    }
};

pub const ClipboardSlot = struct {
    mime: [24]u8 = @splat(0),
    mime_len: u8 = 0,
    data: [256]u8 = @splat(0),
    data_len: u16 = 0,
    revision: u32 = 0,

    pub fn set(self: *ClipboardSlot, mime_str: []const u8, payload: []const u8) void {
        const ml: u8 = @intCast(@min(mime_str.len, self.mime.len));
        @memcpy(self.mime[0..ml], mime_str[0..ml]);
        self.mime_len = ml;

        const dl: u16 = @intCast(@min(payload.len, self.data.len));
        @memcpy(self.data[0..dl], payload[0..dl]);
        self.data_len = dl;
        self.revision +%= 1;
    }

    pub fn mimeSlice(self: *const ClipboardSlot) []const u8 {
        return self.mime[0..self.mime_len];
    }

    pub fn dataSlice(self: *const ClipboardSlot) []const u8 {
        return self.data[0..self.data_len];
    }
};

pub const DropOutcome = struct {
    zone_id: u32,
    payload_id: u32,
    payload_kind: u16,
};

/// Static-capacity drag-and-drop coordinator and typed clipboard ring.
/// Tracks spring-smoothed drag ghost card position, spatial drop-zone magnetic
/// target snapping, and zero-allocation `Instance` emission.
pub const DragDropSystem = struct {
    zones: [MAX_DROP_ZONES]DropZone = @splat(.{}),
    zone_count: u32 = 0,
    clipboard: ClipboardSlot = .{},

    dragging: bool = false,
    payload_id: u32 = 0,
    payload_kind: u16 = 0,
    payload_label: [28]u8 = @splat(0),
    payload_label_len: u8 = 0,
    ghost_x: spring.SpringTrack = .{},
    ghost_y: spring.SpringTrack = .{},
    hovered_zone_id: ?u32 = null,
    last_drop_zone_id: ?u32 = null,

    pub fn reset(self: *DragDropSystem) void {
        self.zone_count = 0;
        self.dragging = false;
        self.hovered_zone_id = null;
        self.last_drop_zone_id = null;
        self.ghost_x = spring.SpringTrack.initSettled(0.0, .SNAPPY);
        self.ghost_y = spring.SpringTrack.initSettled(0.0, .SNAPPY);
    }

    pub fn registerZone(
        self: *DragDropSystem,
        id: u32,
        accept_kind: u16,
        rect: [4]f32,
        title_str: []const u8,
        accent: theme.Color,
    ) error{ZonesFull}!void {
        if (self.zone_count >= MAX_DROP_ZONES) return error.ZonesFull;
        var z: DropZone = .{
            .id = id,
            .accept_kind = accept_kind,
            .rect = rect,
            .accent = accent,
        };
        const tl: u8 = @intCast(@min(title_str.len, z.title.len));
        @memcpy(z.title[0..tl], title_str[0..tl]);
        z.title_len = tl;
        self.zones[self.zone_count] = z;
        self.zone_count += 1;
    }

    pub fn beginDrag(
        self: *DragDropSystem,
        payload_id: u32,
        payload_kind: u16,
        label_str: []const u8,
        start_x: f32,
        start_y: f32,
    ) void {
        self.dragging = true;
        self.payload_id = payload_id;
        self.payload_kind = payload_kind;
        const ll: u8 = @intCast(@min(label_str.len, self.payload_label.len));
        @memcpy(self.payload_label[0..ll], label_str[0..ll]);
        self.payload_label_len = ll;

        self.ghost_x.snap(start_x);
        self.ghost_y.snap(start_y);
        self.updatePointer(start_x, start_y);
    }

    pub fn updatePointer(self: *DragDropSystem, px: f32, py: f32) void {
        assert(std.math.isFinite(px) and std.math.isFinite(py));
        if (!self.dragging) return;
        self.ghost_x.retarget(px, .SNAPPY);
        self.ghost_y.retarget(py, .SNAPPY);

        self.hovered_zone_id = null;
        var i: u32 = 0;
        while (i < self.zone_count) : (i += 1) {
            const z = &self.zones[i];
            if (z.accept_kind != 0 and z.accept_kind != self.payload_kind) continue;
            const r = z.rect;
            if (px >= r[0] and px <= r[0] + r[2] and py >= r[1] and py <= r[1] + r[3]) {
                self.hovered_zone_id = z.id;
                break;
            }
        }
    }

    pub fn step(self: *DragDropSystem, dt_s: f32) void {
        const dt_ns: u64 = @intFromFloat(@round(dt_s * 1_000_000_000.0));
        _ = self.ghost_x.step(dt_ns);
        _ = self.ghost_y.step(dt_ns);
    }

    pub fn commitDrop(self: *DragDropSystem) ?DropOutcome {
        if (!self.dragging) return null;
        self.dragging = false;
        const zid = self.hovered_zone_id orelse return null;
        self.last_drop_zone_id = zid;
        self.hovered_zone_id = null;
        return .{
            .zone_id = zid,
            .payload_id = self.payload_id,
            .payload_kind = self.payload_kind,
        };
    }

    pub fn emit(
        self: *const DragDropSystem,
        ui: *kit.DrawBuilder,
        ga: *atlas_mod.GlyphAtlas,
    ) !void {
        var i: u32 = 0;
        while (i < self.zone_count) : (i += 1) {
            const z = &self.zones[i];
            const is_hov = if (self.hovered_zone_id) |hz| (hz == z.id) else false;
            const r = z.rect;
            try ui.push(.{
                .rect = r,
                .radii = .{ 12, 12, 12, 12 },
                .fill_rgba = if (is_hov)
                    .{ z.accent[0] * 0.25, z.accent[1] * 0.25, z.accent[2] * 0.25, 0.85 }
                else
                    .{ 0.05, 0.08, 0.15, 0.72 },
                .border_rgba = if (is_hov)
                    z.accent
                else
                    .{ z.accent[0], z.accent[1], z.accent[2], 0.38 },
                .border_width = if (is_hov) 2.0 else 1.0,
            });
            try ga.emitText(ui.buf, &ui.len, z.titleSlice(), r[0] + 14.0, r[1] + 12.0, 11, z.accent, null);
        }

        if (self.dragging) {
            const gx = self.ghost_x.value - 105.0;
            const gy = self.ghost_y.value - 20.0;
            try ui.push(.{
                .rect = .{ gx, gy, 210.0, 40.0 },
                .radii = .{ 10, 10, 10, 10 },
                .fill_rgba = .{ 0.08, 0.14, 0.28, 0.88 },
                .border_rgba = .{ 0.35, 0.82, 1.0, 0.95 },
                .shadow_rgba = .{ 0.0, 0.0, 0.0, 0.75 },
                .border_width = 1.6,
                .shadow_blur = 16.0,
                .shadow_offset_y = 6.0,
                .kind = @intFromEnum(instance.Kind.backdrop_blur),
                .flags = instance.Instance.FLAG_SPECULAR_RIM,
            });
            const lbl = self.payload_label[0..self.payload_label_len];
            try ga.emitText(ui.buf, &ui.len, lbl, gx + 14.0, gy + 14.0, 11, .{ 0.96, 0.98, 1.0, 1.0 }, null);
        }
    }
};

test "drag drop system matches compatible drop zones and updates clipboard slot" {
    var dnd: DragDropSystem = .{};
    dnd.reset();
    const dark = theme.resolve(true);

    try dnd.registerZone(10, 1, .{ 20, 20, 160, 100 }, "SHADER SLOT", dark.accent);
    try dnd.registerZone(20, 2, .{ 220, 20, 160, 100 }, "FONT SLOT", dark.success);

    dnd.clipboard.set("text/x-zig", "pub const Instance = extern struct {};");
    try std.testing.expectEqualStrings("text/x-zig", dnd.clipboard.mimeSlice());
    try std.testing.expectEqual(@as(u32, 1), dnd.clipboard.revision);

    // Drag a kind=2 payload over zone 10 (incompatible) -> no hover match.
    dnd.beginDrag(99, 2, "GLYPH U+03BB", 80.0, 60.0);
    try std.testing.expectEqual(@as(?u32, null), dnd.hovered_zone_id);

    // Move pointer over zone 20 (compatible kind=2) -> matches zone 20.
    dnd.updatePointer(280.0, 60.0);
    dnd.step(0.05);
    try std.testing.expectEqual(@as(?u32, 20), dnd.hovered_zone_id);

    const drop = dnd.commitDrop() orelse return error.ExpectedDrop;
    try std.testing.expectEqual(@as(u32, 20), drop.zone_id);
    try std.testing.expectEqual(@as(u32, 99), drop.payload_id);
}
