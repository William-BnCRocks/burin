const std = @import("std");
const burin = @import("burin");

test "render a tile and encode a PNG in memory" {
    const cpu = burin.cpu_raster;
    const t = burin.theme.DARK;
    const tile: burin.instance.Instance = .{
        .rect = .{ 4, 4, 24, 24 },
        .radii = @splat(6),
        .fill_rgba = t.accent,
    };
    var pixels: [32 * 32 * 4]u8 = undefined;
    var fb = cpu.Framebuffer.init(32, 32, &pixels);
    cpu.rasterize(&fb, &.{tile}, t.bg);
    var out: [cpu.pngBufferSize(32, 32)]u8 = undefined;
    const png = try cpu.encodePng(&fb, &out);
    try std.testing.expect(std.mem.startsWith(u8, png, "\x89PNG"));
}
