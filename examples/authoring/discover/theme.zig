const std = @import("std");
const burin = @import("burin");

test "customize a preset and check the button label contrast" {
    const theme = burin.theme;
    const base = theme.preset(.parchment);
    const tokens = theme.withAccent(base.*, theme.rgba8(0x075985FF));
    const ratio = burin.ui_verifier.contrastRatio(tokens.bg, tokens.accent);
    try std.testing.expect(ratio >= 4.5);
}
