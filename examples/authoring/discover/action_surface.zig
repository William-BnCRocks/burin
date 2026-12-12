const std = @import("std");
const burin = @import("burin");

test "activate a button by keyboard and drop stale input" {
    var button = burin.contracts.ButtonContract.init(false);
    const item = button.toActionItem(7, "Save", .{ 16, 16, 120, 44 }) orelse return error.InvalidId;
    var surface = burin.a11y.ActionSurface.init(1);
    var inbox: burin.a11y.ActionInbox(8) = .{};
    burin.contracts.publishContractItems(&surface, &.{item});
    try surface.focusById(7);
    _ = try surface.invokeFocused(.keyboard, &inbox);
    const event = inbox.popValidated(&surface) orelse return error.MissingAction;
    try std.testing.expect(event.action_id == 7 and button.activate());

    _ = try surface.invokeAtPoint(24, 24, &inbox);
    surface.publish(&.{});
    try std.testing.expect(inbox.popValidated(&surface) == null);
}
