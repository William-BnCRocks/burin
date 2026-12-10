const std = @import("std");
const assert = std.debug.assert;

pub const Color = [4]f32;

/// Converts a packed 0xRRGGBBAA literal into normalized linear RGBA floats at comptime.
pub fn rgba8(comptime hex: u32) Color {
    const r: f32 = @as(f32, @floatFromInt((hex >> 24) & 0xFF)) / 255.0;
    const g: f32 = @as(f32, @floatFromInt((hex >> 16) & 0xFF)) / 255.0;
    const b: f32 = @as(f32, @floatFromInt((hex >> 8) & 0xFF)) / 255.0;
    const a: f32 = @as(f32, @floatFromInt(hex & 0xFF)) / 255.0;
    return .{ r, g, b, a };
}

pub fn assertValidColor(c: Color) void {
    for (c) |v| assert(std.math.isFinite(v) and v >= 0.0 and v <= 1.0);
}

/// Comptime-compiled semantic design tokens. Zero runtime allocation.
pub const ThemeTokens = struct {
    bg: Color,
    surface: Color,
    surface_elevated: Color,
    border: Color,
    text_primary: Color,
    text_muted: Color,
    accent: Color,
    control_off: Color,
    knob: Color,
    shadow: Color,
    success: Color,
    danger: Color,
};

pub const DARK: ThemeTokens = .{
    .bg = rgba8(0x111317FF),
    .surface = rgba8(0x1A1E25FF),
    .surface_elevated = rgba8(0x232934FF),
    .border = rgba8(0x313949FF),
    .text_primary = rgba8(0xF3F5F8FF),
    .text_muted = rgba8(0x94A0B4FF),
    .accent = rgba8(0x4F8CFFff),
    .control_off = rgba8(0x363E4DFF),
    .knob = rgba8(0xFFFFFFFF),
    .shadow = rgba8(0x00000066),
    .success = rgba8(0x38C172FF),
    .danger = rgba8(0xEF5350FF),
};

pub const LIGHT: ThemeTokens = .{
    .bg = rgba8(0xF5F7FAFF),
    .surface = rgba8(0xFFFFFFFF),
    .surface_elevated = rgba8(0xEDF1F7FF),
    .border = rgba8(0xD3DCE8FF),
    .text_primary = rgba8(0x141923FF),
    .text_muted = rgba8(0x5A667AFF),
    .accent = rgba8(0x2563EBFF),
    .control_off = rgba8(0xCBD4E1FF),
    .knob = rgba8(0xFFFFFFFF),
    .shadow = rgba8(0x0F172A33),
    .success = rgba8(0x16A34AFF),
    .danger = rgba8(0xDC2626FF),
};

pub const Theme = ThemeTokens;

pub const PARCHMENT: ThemeTokens = .{
    .bg = rgba8(0xF6F0E4FF),
    .surface = rgba8(0xFDF9F0FF),
    .surface_elevated = rgba8(0xECE2CEFF),
    .border = rgba8(0xD6C8B0FF),
    .text_primary = rgba8(0x231D15FF),
    .text_muted = rgba8(0x6D6150FF),
    .accent = rgba8(0xB45309FF),
    .control_off = rgba8(0xD4C7B2FF),
    .knob = rgba8(0xFFFFFFFF),
    .shadow = rgba8(0x231D1528),
    .success = rgba8(0x15803DFF),
    .danger = rgba8(0xB91C1CFF),
};

pub const Preset = enum(u8) {
    dark = 0,
    light = 1,
    parchment = 2,
};

pub fn preset(p: Preset) *const ThemeTokens {
    return switch (p) {
        .dark => &DARK,
        .light => &LIGHT,
        .parchment => &PARCHMENT,
    };
}

pub fn withAccent(base: ThemeTokens, accent: Color) ThemeTokens {
    assertValidColor(accent);
    var out = base;
    out.accent = accent;
    return out;
}

pub fn withSurface(base: ThemeTokens, bg: Color, surface: Color, surface_elevated: Color) ThemeTokens {
    assertValidColor(bg);
    assertValidColor(surface);
    assertValidColor(surface_elevated);
    var out = base;
    out.bg = bg;
    out.surface = surface;
    out.surface_elevated = surface_elevated;
    return out;
}

pub fn resolve(is_dark: bool) *const ThemeTokens {
    return if (is_dark) &DARK else &LIGHT;
}

test "comptime themes produce valid normalized RGBA" {
    const dark = resolve(true);
    const light = resolve(false);
    const parchment = preset(.parchment);
    assertValidColor(dark.bg);
    assertValidColor(dark.accent);
    assertValidColor(light.bg);
    assertValidColor(light.accent);
    assertValidColor(parchment.bg);
    assertValidColor(parchment.accent);
    try std.testing.expect(dark.bg[0] < light.bg[0]);
    try std.testing.expect(preset(.dark) == &DARK);
    try std.testing.expect(preset(.light) == &LIGHT);
    try std.testing.expect(preset(.parchment) == &PARCHMENT);

    const custom = withAccent(PARCHMENT, rgba8(0x0D9488FF));
    assertValidColor(custom.accent);
    try std.testing.expectApproxEqAbs(custom.bg[0], PARCHMENT.bg[0], 0.0001);
    try std.testing.expect(custom.accent[2] > PARCHMENT.accent[2]);
}
