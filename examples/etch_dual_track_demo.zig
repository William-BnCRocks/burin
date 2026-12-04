const std = @import("std");
const burin = @import("burin");

pub fn main(init: std.process.Init) !void {
    const v2 = burin.etch_v2;
    const protocol = burin.protocol;
    const caps = v2.ActionCapabilities.merge(v2.ActionCapabilities.uiButton(), v2.ActionCapabilities.sceneProp());
    var surf = v2.DualTrackSurface.init(1, caps, .media_frame);

    // 1. Portable 2-button scrolling acceptance case (frame A -> scroll to frame B -> drop media frame -> click frame A).
    const frame_a_nodes = [_]v2.SemanticNode{
        v2.SemanticNode.init(101, "Button A", v2.ActionCapabilities.uiButton(), true, .{ 10, 20, 120, 32 }),
        v2.SemanticNode.init(102, "Button B", v2.ActionCapabilities.uiButton(), true, .{ 10, 64, 120, 32 }),
        v2.SemanticNode.init(301, "Editable Prop", v2.ActionCapabilities.sceneProp(), true, .{ 200, 120, 140, 90 }),
    };
    surf.publishSemantic(&frame_a_nodes);
    const frame_a = surf.presentFrame(1280, 720, 0xA001, true);
    _ = surf.consumeLatestMediaFrame();

    const frame_b_nodes = [_]v2.SemanticNode{
        v2.SemanticNode.init(101, "Button A", v2.ActionCapabilities.uiButton(), true, .{ 10, -24, 120, 32 }),
        v2.SemanticNode.init(102, "Button B", v2.ActionCapabilities.uiButton(), true, .{ 10, 20, 120, 32 }),
        v2.SemanticNode.init(301, "Editable Prop", v2.ActionCapabilities.sceneProp(), true, .{ 200, 120, 140, 90 }),
    };
    surf.publishSemantic(&frame_b_nodes);

    // Enqueue ordered reliable input events before and during media frame drops.
    var key_down: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.forward_input), .seq = 1 },
        .payload = .{ .forward_input = .{ .surface_id = 1, .input_kind = @backingInt(protocol.InputKind.key_down), .key_code = 'W' } },
    };
    key_down.finalize();
    var key_up: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.forward_input), .seq = 2 },
        .payload = .{ .forward_input = .{ .surface_id = 1, .input_kind = @backingInt(protocol.InputKind.key_up), .key_code = 'W' } },
    };
    key_up.finalize();
    try surf.enqueueReliableInput(key_down);
    _ = surf.presentFrame(1280, 720, 0xB002, true);
    try surf.enqueueReliableInput(key_up);
    _ = surf.presentFrame(1280, 720, 0xC003, true); // drops frame B

    const popped_down = surf.popReliableInput() orelse return error.ReliableInputDropped;
    const popped_up = surf.popReliableInput() orelse return error.ReliableInputDropped;
    if (popped_down.header.seq != 1 or
        popped_down.payload.forward_input.input_kind != @backingInt(protocol.InputKind.key_down) or
        popped_up.header.seq != 2 or
        popped_up.payload.forward_input.input_kind != @backingInt(protocol.InputKind.key_up) or
        surf.popReliableInput() != null)
    {
        return error.ReliableInputOrderFailed;
    }

    const click_a = surf.resolveSpatialAction(frame_a.surface_incarnation, frame_a.presentation_frame_id, 50, 36, .invoke);
    if (click_a.status != .accepted or click_a.resolved_node_id != 101) {
        return error.ScrollingAcceptanceFailed;
    }

    // 2. Verify 3D prop rejects UI invoke and accepts pick.
    const prop_invoke = surf.resolveActionById(frame_a.surface_incarnation, frame_a.action_gen, 301, .invoke, false);
    const prop_pick = surf.resolveSpatialAction(frame_a.surface_incarnation, frame_a.presentation_frame_id, 250, 150, .pick);
    if (prop_invoke.status != .unsupported_action or prop_pick.status != .accepted or prop_pick.resolved_node_id != 301) {
        return error.CapabilityCheckFailed;
    }

    // 3. Age out frame A and confirm explicit expired_frame response (never silently clicking Button B).
    for (0..v2.MAX_RETAINED_SNAPSHOTS + 1) |i| {
        _ = surf.presentFrame(1280, 720, 0xE000 + @as(u64, @intCast(i)), true);
    }
    const expired = surf.resolveSpatialAction(frame_a.surface_incarnation, frame_a.presentation_frame_id, 50, 36, .invoke);
    if (expired.status != .expired_frame or expired.resolved_node_id != 0) {
        return error.ExpiredFrameCheckFailed;
    }

    var stdout_buf: [512]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(init.io, &stdout_buf);
    const out = &stdout_writer.interface;
    try out.print(
        "[etch-dual-track-v2] PASS retained_hit={d} btn_b_invocations=0 prop_invoke=unsupported_action prop_pick={d} expired_status={s} dropped_media={d}\n",
        .{ click_a.resolved_node_id, prop_pick.resolved_node_id, @tagName(expired.status), surf.dropped_media_frames },
    );
    try out.flush();
}
