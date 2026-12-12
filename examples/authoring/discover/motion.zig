const std = @import("std");
const burin = @import("burin");

test "check a spring for jumps and final settling" {
    const Scene = struct {
        x: burin.spring.SpringTrack = .initSettled(8, .SMOOTH),
        box: burin.instance.Instance = .{
            .rect = .{ 8, 8, 32, 32 },
            .fill_rgba = burin.theme.DARK.accent,
            .node_id = 1,
        },

        pub fn renderFrame(self: *@This(), index: u32) !burin.ui_verifier.MotionFrame {
            if (index != 0) _ = self.x.step(16_666_667);
            self.box.rect[0] = self.x.value;
            return .{
                .instances = (&self.box)[0..1],
                .tracked_node_id = 1,
                .tracked_value = self.x.value,
                .is_animating = self.x.active,
            };
        }
    };
    var scene: Scene = .{};
    scene.x.retarget(88, .SMOOTH);
    const report = try burin.ui_verifier.verifyMotionSequence(&scene, 61, 128, 48, burin.theme.DARK.bg, .{
        .max_frame_delta_px = 12,
        .require_settled_final = true,
    });
    try std.testing.expect(report.ok());
}
