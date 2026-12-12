const std = @import("std");
const burin = @import("burin");

test "verify a button without allocating a raster atlas" {
    var buf: [32]burin.instance.Instance = undefined;
    const t = &burin.theme.DARK;
    var ui = burin.kit.HeadlessDrawBuilder.init(&buf, t);
    try ui.button(16, 16, 128, 40, "Save", 14, t.surface, t.border, t.text_primary, 8, 7);
    const report = burin.ui_verifier.verifyInstancesWithPolicy(ui.slice(), 160, 72, t.bg, 4.5, .{
        .min_glyphs = 4,
        .min_cursor_regions = 1,
        .cursor_count = ui.cursor_count,
    });
    try std.testing.expect(report.ok());
}
