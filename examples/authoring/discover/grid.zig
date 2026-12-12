const std = @import("std");
const burin = @import("burin");

test "span a header over a sidebar and flexible content" {
    const Track = burin.grid.TrackSpec;
    var grid: burin.grid.GridSolver = .{};
    grid.setColumns(&.{ Track.px(160), Track.fr(1) });
    grid.setRows(&.{ Track.px(48), Track.fr(1) });
    try grid.place(.{ .id = 1, .col_span = 2 });
    try grid.place(.{ .id = 2, .row = 1 });
    try grid.place(.{ .id = 3, .row = 1, .col = 1 });
    _ = grid.solve(0, 0, 640, 400, 16, 8, 8);
    const content = grid.rectForId(3) orelse return error.MissingCell;
    try std.testing.expectEqual([4]f32{ 184, 72, 440, 312 }, content);
}
