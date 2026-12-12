const std = @import("std");
const burin = @import("burin");

test "draw a button and hit-test the frame" {
    const atlas = try std.testing.allocator.create(burin.atlas.GlyphAtlas);
    defer std.testing.allocator.destroy(atlas);
    atlas.reset();
    var buf: [64]burin.instance.Instance = undefined;
    const t = burin.theme.resolve(true);
    var ui = burin.kit.DrawBuilder.init(&buf, t, atlas);
    try ui.card(8, 8, 160, 72, 12, false);
    try ui.button(24, 24, 128, 40, "Save", 14, t.accent, t.border, t.bg, 8, 7);
    try std.testing.expect(burin.hit_test.hitTestWidgetId(ui.slice(), 40, 40) == 7);
    try std.testing.expect(ui.hitTest(0, 0) == null);
}
