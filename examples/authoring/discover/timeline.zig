const std = @import("std");
const burin = @import("burin");

test "animate opacity over half a second" {
    var timeline: burin.anim_timeline.Timeline = .{};
    timeline.reset(0.5, false);
    const opacity = try timeline.addTrack(1);
    try opacity.addKeyframe(0, 0, .linear);
    try opacity.addKeyframe(0.5, 1, .quad_out);
    timeline.advance(0.25);
    try std.testing.expectEqual(@as(f32, 0.75), timeline.sample(1));
}
