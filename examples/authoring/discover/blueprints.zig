// Copy buttons_and_pills.zig and icons_studio.zig beside this file.
const std = @import("std");
const burin = @import("burin");
const buttons = @import("buttons_and_pills.zig");

test "draw a focused button and pick it by ID" {
    const atlas = try std.testing.allocator.create(burin.atlas.GlyphAtlas);
    defer std.testing.allocator.destroy(atlas);
    atlas.reset();

    var buf: [64]burin.instance.Instance = undefined;
    var ui = burin.kit.DrawBuilder.init(&buf, &burin.theme.DARK, atlas);
    var button = burin.contracts.ButtonContract.init(false);
    button.state.focused = true;
    try buttons.statefulButtonContract(&ui, 16, 16, 140, 40, "Export", .copy, 14, &button, 8, 30);
    try std.testing.expect(ui.hitTest(32, 32) == 30);
}
