const std = @import("std");
const assert = std.debug.assert;

/// Primitive kind drawn by the shared uber-quad pipeline (CPU oracle and GPU backend).
pub const Kind = enum(u32) {
    rect = 0,
    glyph = 1,
    backdrop_blur = 2,
    glow = 3,
    segment = 4,
    arc = 5,
    image = 6,
    bezier_glyph = 7,
    shard = 8,
};

/// 128-byte fixed-layout draw record shared verbatim between the deterministic CPU
/// reference rasterizer and GPU instanced uber-quad shaders.
pub const Instance = extern struct {
    /// [x, y, width, height] in draw-list units. Scaled framebuffers take
    /// logical coordinates and convert them to device pixels for rasterization.
    /// For `segment`: [x0, y0, x1, y1].
    /// For `arc`: [cx, cy, radius, thickness].
    /// For `shard`: [x0, y0, x1, y1] (first two 2D triangle vertices).
    rect: [4]f32 = .{ 0, 0, 0, 0 },
    /// Per-corner radii: [top_left, top_right, bottom_right, bottom_left].
    /// For `glyph` and `image`: [u0, v0, u1, v1] in atlas pixel coordinates.
    /// For `arc`: [start_angle_rad, sweep_angle_rad, glow_radius, 0].
    /// For `bezier_glyph`: [em_min_x, em_min_y, em_max_x, em_max_y] in em-space coordinates.
    /// For `shard`: [x2, y2, 0, 0] (third 2D triangle vertex).
    radii: [4]f32 = .{ 0, 0, 0, 0 },
    /// Primary fill color in straight RGBA [0.0, 1.0] (or tint multiplier for `image`).
    fill_rgba: [4]f32 = .{ 0, 0, 0, 0 },
    /// Border color for `rect` / `backdrop_blur` / `image`, or secondary gradient color when FLAG_GRADIENT is set.
    border_rgba: [4]f32 = .{ 0, 0, 0, 0 },
    /// Shadow color for `rect`, or glow/secondary tint for `segment` / `arc` / `backdrop_blur`.
    /// For `image` with FLAG_IMAGE_TAPS: quad-space sampling span `[lo_x, lo_y, 1 - hi_x, 1 - hi_y]`.
    shadow_rgba: [4]f32 = .{ 0, 0, 0, 0 },
    /// Clip rectangle [x, y, width, height] in the same units as rect.
    clip_rect: [4]f32 = .{ 0, 0, 0, 0 },
    /// Stroke width (rect/backdrop/image) or segment thickness (segment).
    border_width: f32 = 0,
    /// Soft shadow blur radius (rect), backdrop blur radius (backdrop_blur), or glow spread (segment/glow).
    shadow_blur: f32 = 0,
    /// Shadow X offset (rect), gradient angle in radians (when FLAG_GRADIENT is set), or corner radius for `image`.
    shadow_offset_x: f32 = 0,
    /// Shadow Y offset (rect) or specular rim strength (when FLAG_SPECULAR_RIM is set).
    shadow_offset_y: f32 = 0,
    /// Primitive kind (Kind enum value).
    kind: u32 = @backingInt(Kind.rect),
    /// Bitflags.
    flags: u32 = 0,
    /// Stable retained node identifier for inspection and picking.
    /// For `bezier_glyph`: base index into the GPU `bezier_bands` header buffer (not a widget ID;
    /// `isValid()` does not verify buffer bounds against GPU storage buffers).
    node_id: u32 = 0,
    /// Monotonic paint order index.
    z_order: u32 = 0,

    pub const FLAG_CLIP_ENABLED: u32 = 1 << 0;
    pub const FLAG_GRADIENT: u32 = 1 << 1;
    pub const FLAG_SPECULAR_RIM: u32 = 1 << 2;
    /// Reserved legacy bitflag (ignored by the single-pass Porter-Duff source-over CPU and GPU pipelines).
    pub const FLAG_ADDITIVE: u32 = 1 << 3;
    /// `image` only: `shadow_rgba` holds a sprite cell's sampling span. Clear means unconstrained.
    pub const FLAG_IMAGE_TAPS: u32 = 1 << 6;
    /// Compositing flag for `Kind.image`: W3C multiply over Porter-Duff source-over (bit 4 is `layout.FLAG_LAYOUT_HIT`).
    pub const FLAG_BLEND_MULTIPLY: u32 = 1 << 5;
    /// Upper bits [8..28] of `flags` carry an optional 21-bit Unicode codepoint tag
    /// on `.glyph` instances so vector/SVG exporters and diagnostics can identify text
    /// without holding a live `GlyphAtlas` pointer.
    pub const FLAG_GLYPH_CP_SHIFT: u5 = 8;
    pub const FLAG_GLYPH_CP_MASK: u32 = 0x1FFFFF << FLAG_GLYPH_CP_SHIFT;

    pub fn packGlyphCodepoint(cp: u21) u32 {
        return (@as(u32, cp) << FLAG_GLYPH_CP_SHIFT) & FLAG_GLYPH_CP_MASK;
    }

    pub fn glyphCodepoint(self: *const Instance) u21 {
        return @intCast((self.flags & FLAG_GLYPH_CP_MASK) >> FLAG_GLYPH_CP_SHIFT);
    }

    pub fn isValid(self: *const Instance) bool {
        for (self.rect) |v| if (!std.math.isFinite(v)) return false;
        for (self.radii) |v| if (!std.math.isFinite(v)) return false;
        for (self.fill_rgba) |v| if (!std.math.isFinite(v) or v < 0.0 or v > 1.0) return false;
        for (self.border_rgba) |v| if (!std.math.isFinite(v) or v < 0.0 or v > 1.0) return false;
        for (self.shadow_rgba) |v| if (!std.math.isFinite(v) or v < 0.0 or v > 1.0) return false;
        for (self.clip_rect) |v| if (!std.math.isFinite(v)) return false;
        if (!std.math.isFinite(self.border_width) or self.border_width < 0.0) return false;
        if (!std.math.isFinite(self.shadow_blur) or self.shadow_blur < 0.0) return false;
        if (!std.math.isFinite(self.shadow_offset_x)) return false;
        if (!std.math.isFinite(self.shadow_offset_y)) return false;
        const k = std.enums.fromInt(Kind, self.kind) orelse return false;
        if (k == .rect or k == .backdrop_blur or k == .glyph or k == .glow or k == .image or k == .bezier_glyph) {
            if (self.rect[2] < 0.0 or self.rect[3] < 0.0) return false;
        }
        return true;
    }

    pub fn assertValid(self: *const Instance) void {
        assert(self.isValid());
    }

    pub fn clipEnabled(self: *const Instance) bool {
        return (self.flags & FLAG_CLIP_ENABLED) != 0;
    }

    pub fn gradientEnabled(self: *const Instance) bool {
        return (self.flags & FLAG_GRADIENT) != 0;
    }

    pub fn specularRimEnabled(self: *const Instance) bool {
        return (self.flags & FLAG_SPECULAR_RIM) != 0;
    }

    /// Gradient angle and rim strength occupy the corresponding offset lanes.
    pub fn rectShadowOffset(self: *const Instance) [2]f32 {
        return .{
            if (self.gradientEnabled()) 0 else self.shadow_offset_x,
            if (self.specularRimEnabled()) 0 else self.shadow_offset_y,
        };
    }

    /// The rounded-box shadow smoothstep ends at 2 * sigma, where sigma
    /// is max(0.5, blur / 2). Borders are inset. Retain two pixels for AA.
    /// Any positive blur counts: the raster cutoff applies after DPI scaling.
    pub fn rectVisualPad(self: *const Instance) f32 {
        if (self.shadow_rgba[3] <= 0.001 or self.shadow_blur <= 0) return 2;
        const offset = self.rectShadowOffset();
        return @max(1, self.shadow_blur) + @max(@abs(offset[0]), @abs(offset[1])) + 2;
    }

    /// Returns whether the reserved `FLAG_ADDITIVE` bit is set (ignored by single-pass source-over rendering).
    pub fn additiveEnabled(self: *const Instance) bool {
        return (self.flags & FLAG_ADDITIVE) != 0;
    }

    pub fn multiplyBlendEnabled(self: *const Instance) bool {
        return (self.flags & FLAG_BLEND_MULTIPLY) != 0;
    }
};

comptime {
    assert(@sizeOf(Instance) == 128);
    assert(@offsetOf(Instance, "rect") == 0);
    assert(@offsetOf(Instance, "radii") == 16);
    assert(@offsetOf(Instance, "fill_rgba") == 32);
    assert(@offsetOf(Instance, "border_rgba") == 48);
    assert(@offsetOf(Instance, "shadow_rgba") == 64);
    assert(@offsetOf(Instance, "clip_rect") == 80);
    assert(@offsetOf(Instance, "border_width") == 96);
    assert(@offsetOf(Instance, "shadow_blur") == 100);
    assert(@offsetOf(Instance, "shadow_offset_x") == 104);
    assert(@offsetOf(Instance, "shadow_offset_y") == 108);
    assert(@offsetOf(Instance, "kind") == 112);
    assert(@offsetOf(Instance, "flags") == 116);
    assert(@offsetOf(Instance, "node_id") == 120);
    assert(@offsetOf(Instance, "z_order") == 124);
}

test "instance layout is exactly 128 bytes across all primitive kinds" {
    try std.testing.expectEqual(@as(usize, 128), @sizeOf(Instance));
    const inst: Instance = .{
        .rect = .{ 10, 20, 100, 40 },
        .radii = .{ 8, 8, 8, 8 },
        .fill_rgba = .{ 0.2, 0.4, 0.8, 1.0 },
        .kind = @backingInt(Kind.backdrop_blur),
        .flags = Instance.FLAG_SPECULAR_RIM,
        .node_id = 7,
        .z_order = 1,
    };
    inst.assertValid();
    try std.testing.expect(!inst.clipEnabled());
    try std.testing.expect(inst.specularRimEnabled());
    try std.testing.expect(!inst.multiplyBlendEnabled());

    const mul_img: Instance = .{
        .rect = .{ 0, 0, 32, 32 },
        .radii = .{ 0, 0, 32, 32 },
        .fill_rgba = .{ 1, 1, 1, 1 },
        .kind = @backingInt(Kind.image),
        .flags = Instance.FLAG_CLIP_ENABLED | Instance.FLAG_BLEND_MULTIPLY,
        .node_id = 8,
        .z_order = 2,
    };
    mul_img.assertValid();
    try std.testing.expect(mul_img.clipEnabled());
    try std.testing.expect(mul_img.multiplyBlendEnabled());
    try std.testing.expectEqual(@as(u32, 0), Instance.FLAG_BLEND_MULTIPLY & (Instance.FLAG_CLIP_ENABLED | Instance.FLAG_GRADIENT | Instance.FLAG_SPECULAR_RIM | Instance.FLAG_ADDITIVE | Instance.FLAG_GLYPH_CP_MASK));
}
