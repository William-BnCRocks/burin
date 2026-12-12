const std = @import("std");
const burin = @import("burin");

test "export a draw list as SVG" {
    var buf: [8]burin.instance.Instance = undefined;
    const t = &burin.theme.LIGHT;
    var ui = burin.kit.HeadlessDrawBuilder.init(&buf, t);
    try ui.rect(8, 8, 80, 32, t.accent, t.border, 1, 6);

    var bytes: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&bytes);
    try burin.svg_export.writeSvg(&w, 96, 48, t.bg, ui.slice());
    try std.testing.expect(std.mem.startsWith(u8, w.buffered(), "<svg"));
}
