const std = @import("std");
const assert = std.debug.assert;
const instance = @import("instance.zig");
const theme = @import("theme.zig");
const atlas_mod = @import("atlas.zig");

/// Zero-allocation composable UI component kit emitting 128-byte `Instance` records.
pub const DrawBuilder = struct {
    buf: []instance.Instance,
    len: u32 = 0,
    tokens: *const theme.ThemeTokens,
    atlas: *atlas_mod.GlyphAtlas,

    pub fn init(buf: []instance.Instance, tokens: *const theme.ThemeTokens, ga: *atlas_mod.GlyphAtlas) DrawBuilder {
        return .{
            .buf = buf,
            .len = 0,
            .tokens = tokens,
            .atlas = ga,
        };
    }

    pub fn slice(self: *const DrawBuilder) []const instance.Instance {
        return self.buf[0..self.len];
    }

    pub fn push(self: *DrawBuilder, inst: instance.Instance) error{BufferFull}!void {
        if (self.len >= self.buf.len) return error.BufferFull;
        var copy = inst;
        copy.z_order = self.len;
        copy.assertValid();
        self.buf[self.len] = copy;
        self.len += 1;
    }

    pub fn card(self: *DrawBuilder, x: f32, y: f32, w: f32, h: f32, radius: f32, glass: bool) !void {
        try self.push(.{
            .rect = .{ x, y, w, h },
            .radii = .{ radius, radius, radius, radius },
            .fill_rgba = if (glass) .{ self.tokens.surface[0], self.tokens.surface[1], self.tokens.surface[2], 0.58 } else self.tokens.surface,
            .border_rgba = self.tokens.border,
            .shadow_rgba = self.tokens.shadow,
            .border_width = 1.2,
            .shadow_blur = if (glass) 12.0 else 8.0,
            .shadow_offset_y = if (glass) 0.0 else 3.0,
            .kind = @intFromEnum(if (glass) instance.Kind.backdrop_blur else instance.Kind.rect),
            .flags = if (glass) instance.Instance.FLAG_SPECULAR_RIM else 0,
        });
    }

    pub fn badge(self: *DrawBuilder, x: f32, y: f32, label: []const u8, accent: theme.Color) !void {
        const tw = atlas_mod.GlyphAtlas.measureWidth(label, 12);
        const w = tw + 20.0;
        try self.push(.{
            .rect = .{ x, y, w, 24.0 },
            .radii = .{ 12, 12, 12, 12 },
            .fill_rgba = .{ accent[0], accent[1], accent[2], 0.18 },
            .border_rgba = .{ accent[0], accent[1], accent[2], 0.75 },
            .border_width = 1.0,
        });
        try self.atlas.emitText(self.buf, &self.len, label, x + 10.0, y + 6.0, 12, accent, null);
    }

    pub fn toggleSwitch(self: *DrawBuilder, x: f32, y: f32, progress: f32, active_color: theme.Color) !void {
        const v = std.math.clamp(progress, 0.0, 1.0);
        const off = self.tokens.control_off;
        const track_col: theme.Color = .{
            off[0] + (active_color[0] - off[0]) * v,
            off[1] + (active_color[1] - off[1]) * v,
            off[2] + (active_color[2] - off[2]) * v,
            1.0,
        };
        try self.push(.{
            .rect = .{ x, y, 48.0, 26.0 },
            .radii = .{ 13, 13, 13, 13 },
            .fill_rgba = track_col,
            .border_rgba = self.tokens.border,
            .border_width = 1.0,
        });
        try self.push(.{
            .rect = .{ x + 3.0 + progress * 22.0, y + 3.0, 20.0, 20.0 },
            .radii = .{ 10, 10, 10, 10 },
            .fill_rgba = self.tokens.knob,
            .shadow_rgba = self.tokens.shadow,
            .shadow_blur = 4.0,
            .shadow_offset_y = 1.5,
        });
    }

    pub fn progressBar(self: *DrawBuilder, x: f32, y: f32, w: f32, h: f32, ratio: f32, c0: theme.Color, c1: theme.Color) !void {
        const r = h * 0.5;
        const clamped = std.math.clamp(ratio, 0.0, 1.0);
        try self.push(.{
            .rect = .{ x, y, w, h },
            .radii = .{ r, r, r, r },
            .fill_rgba = self.tokens.surface_elevated,
        });
        const fill_w = w * clamped;
        if (fill_w > 0.5) {
            try self.push(.{
                .rect = .{ x, y, fill_w, h },
                .radii = .{ r, r, r, r },
                .fill_rgba = c0,
                .border_rgba = c1,
                .flags = instance.Instance.FLAG_GRADIENT,
            });
        }
    }

    pub fn radialGauge(self: *DrawBuilder, cx: f32, cy: f32, radius: f32, thickness: f32, ratio: f32, color: theme.Color) !void {
        const clamped = std.math.clamp(ratio, 0.0, 1.0);
        try self.push(.{
            .rect = .{ cx, cy, radius, thickness },
            .radii = .{ 0.0, std.math.pi * 2.0, 0.0, 0.0 },
            .fill_rgba = .{ 1.0, 1.0, 1.0, 0.10 },
            .kind = @intFromEnum(instance.Kind.arc),
        });
        if (clamped > 0.001) {
            try self.push(.{
                .rect = .{ cx, cy, radius, thickness },
                .radii = .{ -std.math.pi * 0.5, clamped * std.math.pi * 2.0, 6.0, 0.0 },
                .fill_rgba = color,
                .shadow_rgba = .{ color[0], color[1], color[2], 0.45 },
                .kind = @intFromEnum(instance.Kind.arc),
            });
        }
    }
};

test "kit draw builder composes card, badge, toggle, progress bar, and radial gauge" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    var buf: [128]instance.Instance = @splat(.{});
    const dark = theme.resolve(true);
    var ui = DrawBuilder.init(&buf, dark, ga);

    try ui.card(10, 10, 260, 160, 16, true);
    try ui.badge(24, 24, "LIVE", dark.success);
    try ui.toggleSwitch(200, 24, 0.85, dark.accent);
    try ui.progressBar(24, 72, 220, 10, 0.65, dark.accent, dark.success);
    try ui.radialGauge(80, 124, 24, 5, 0.9, dark.accent);

    try std.testing.expect(ui.slice().len >= 10);
}
