const std = @import("std");
const burin = @import("burin");

test "detect a keyboard covering the focused input" {
    var phone = burin.mobile.MobileState.init(360, 720, 2) orelse return error.InvalidViewport;
    try std.testing.expect(phone.setSafeAreaInsets(.{ .top = 32, .bottom = 24 }, 0, 2));
    const Item = burin.a11y.ActionItem;
    const field = Item.initWithCaps(1, "Message", Item.DEFAULT_UI_INPUT_CAPS, true, .{ 16, 560, 328, 48 });
    var surface = burin.a11y.ActionSurface.init(1);
    surface.publish(&.{field});
    try surface.focusById(1);

    const t = &burin.theme.DARK;
    var buf: [32]burin.instance.Instance = undefined;
    var ui = burin.kit.HeadlessDrawBuilder.init(&buf, t);
    try ui.rectId(16, 560, 328, 48, t.surface, t.border, 1, 6, 1);
    try ui.textBox(24, 576, 300, 20, "Message", 14, t.text_primary, .clip, 0);
    const verify = burin.ui_verifier.verifyActionSurfaceFrame;
    try std.testing.expect(verify(ui.slice(), &surface, &phone, t.bg, 0, .{}).ok());
    try std.testing.expect(phone.setKeyboardInset(240, true));
    const report = verify(ui.slice(), &surface, &phone, t.bg, 0, .{});
    try std.testing.expectEqual(1, report.keyboard_occlusion_violations);
}
