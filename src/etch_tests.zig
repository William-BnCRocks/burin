const std = @import("std");
const protocol = @import("protocol.zig");
const layout = @import("layout.zig");
const dom_patch = @import("etch_dom_patch.zig");
const etch = @import("etch.zig");
const EtchCompositor = etch.EtchCompositor;
const COMPOSITOR_ROOT_NODE_ID = etch.COMPOSITOR_ROOT_NODE_ID;
const SURFACE_FLAG_VISIBLE = etch.SURFACE_FLAG_VISIBLE;
const SURFACE_FLAG_FOCUSED = etch.SURFACE_FLAG_FOCUSED;
const NODE_INFO_FLAG_FOCUSABLE = etch.NODE_INFO_FLAG_FOCUSABLE;
const NODE_INFO_FLAG_CHECKED = etch.NODE_INFO_FLAG_CHECKED;
const NODE_INFO_FLAG_FOCUSED = etch.NODE_INFO_FLAG_FOCUSED;

fn makeCreateSurface(seq: u32, surface_id: u32, root_node_id: u32, title: []const u8) protocol.Command {
    var title_buf: [31]u8 = @splat(0);
    const tlen: u8 = @intCast(@min(title.len, title_buf.len));
    if (tlen > 0) @memcpy(title_buf[0..tlen], title[0..tlen]);
    var cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.create_surface), .seq = seq },
        .payload = .{ .create_surface = .{
            .surface_id = surface_id,
            .root_node_id = root_node_id,
            .bounds = .{ 20, 20, 400, 300 },
            .title_len = tlen,
            .title = title_buf,
        } },
    };
    cmd.finalize();
    return cmd;
}

fn makeUpsertSwitch(seq: u32, node_id: u32, parent_id: u32, label: []const u8) protocol.Command {
    var lbl: [7]u8 = @splat(0);
    const llen: u8 = @intCast(@min(label.len, lbl.len));
    if (llen > 0) @memcpy(lbl[0..llen], label[0..llen]);
    var cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.upsert_node), .seq = seq },
        .payload = .{ .upsert_node = .{
            .node_id = node_id,
            .parent_id = parent_id,
            .width = 64,
            .height = 32,
            .pos_x = 12,
            .pos_y = 12,
            .padding = 0,
            .gap = 0,
            .radius = 8,
            .border_width = 1,
            .shadow_blur = 0,
            .shadow_offset_y = 0,
            .fill_rgba = .{ 0.2, 0.2, 0.25, 1.0 },
            .border_rgba = .{ 0.4, 0.4, 0.5, 1.0 },
            .shadow_rgba = .{ 0, 0, 0, 0 },
            .dir = @backingInt(layout.LayoutDir.stack),
            .align_items = @backingInt(layout.Align.start),
            .position_mode = @backingInt(layout.PositionMode.relative),
            .role = @backingInt(layout.Role.switch_ctrl),
            .flags = protocol.Command.FLAG_FOCUSABLE,
            .label_len = llen,
            .label = lbl,
        } },
    };
    cmd.finalize();
    return cmd;
}

fn expectTopSwitch(comp: *const EtchCompositor, expected: u32) !void {
    const hit_test = @import("hit_test.zig");
    const a11y = @import("a11y.zig");
    const v2 = @import("etch_v2.zig");
    const arena = &comp.kernel.arena;
    const draw = comp.kernel.drawList();
    try std.testing.expectEqual(@as(usize, 2), draw.len);
    try std.testing.expect(draw[0].z_order < draw[1].z_order);
    try std.testing.expectEqual(expected, draw[1].node_id);
    try std.testing.expectEqual(expected, hit_test.hitTest(draw, 40, 40).?);
    try std.testing.expectEqual(expected, arena.hitTest(40, 40).?);

    const snap = try std.testing.allocator.create(a11y.A11ySnapshot);
    defer std.testing.allocator.destroy(snap);
    snap.capture(arena);
    try std.testing.expectEqual(expected, hit_test.hitTestPoint(snap, 40, 40).?.node_id);
    var nav: hit_test.FocusNavigator = .{};
    try std.testing.expectEqual(@as(?u32, 101), nav.focusFirst(snap));
    try std.testing.expectEqual(@as(?u32, 201), nav.step(snap, true));

    const surface = try std.testing.allocator.create(v2.DualTrackSurface);
    defer std.testing.allocator.destroy(surface);
    surface.initInPlace(1, .uiToggle(), .media_frame);
    for ([_]bool{ false, true }) |via_snapshot| {
        if (via_snapshot) surface.captureFromSnapshot(snap) else surface.captureFromArena(arena);
        const frame = surface.presentFrame(800, 600, 0, true);
        const hit = surface.resolveSpatialAction(frame.surface_incarnation, frame.presentation_frame_id, 40, 40, .toggle);
        try std.testing.expectEqual(v2.ActionStatus.accepted, hit.status);
        try std.testing.expectEqual(expected, hit.resolved_node_id);
    }
}

test "surface layers agree across paint, picking and semantic capture through focus and replay" {
    const comp = try std.testing.allocator.create(EtchCompositor);
    defer std.testing.allocator.destroy(comp);
    comp.initInPlace(800, 600);

    var first = makeCreateSurface(1, 10, 100, "first");
    first.payload.create_surface.z_layer = std.math.maxInt(i32) - 2;
    first.finalize();
    var second = makeCreateSurface(2, 20, 200, "second");
    second.payload.create_surface.z_layer = -2;
    second.finalize();
    _ = try comp.dispatch(&first);
    _ = try comp.dispatch(&second);
    _ = try comp.dispatch(&makeUpsertSwitch(3, 101, 100, "one"));
    _ = try comp.dispatch(&makeUpsertSwitch(4, 201, 200, "two"));
    const arena = &comp.kernel.arena;
    const one = arena.findIndexById(101).?;
    const inc = arena.nodes[one].incarnation;
    var commit: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.commit_frame), .seq = 5 },
        .payload = .{ .commit = .{ .dt_ns = 16_000_000 } },
    };
    commit.finalize();
    _ = try comp.dispatch(&commit);
    try std.testing.expect(comp.surfaces[0].z_layer > comp.surfaces[1].z_layer);
    try expectTopSwitch(comp, 101);

    var focus: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.focus_surface), .seq = 6 },
        .payload = .{ .focus_surface = .{ .surface_id = 20 } },
    };
    focus.finalize();
    _ = try comp.dispatch(&focus);
    try std.testing.expectEqual(@as(?u32, 201), arena.hitTest(40, 40));
    commit.header.seq = 7;
    commit.finalize();
    _ = try comp.dispatch(&commit);
    try expectTopSwitch(comp, 201);
    const before = comp.history_len;
    const before_hash = comp.stateHash64();

    focus.header.seq = 8;
    focus.payload.focus_surface.surface_id = 10;
    focus.finalize();
    _ = try comp.dispatch(&focus);
    var pointer: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.pointer_event), .seq = 9 },
        .payload = .{ .pointer = .{ .kind = @backingInt(protocol.PointerKind.down), .button = 1, .x = 40, .y = 40 } },
    };
    pointer.finalize();
    _ = try comp.dispatch(&pointer);
    try std.testing.expectEqual(@as(?u32, 101), comp.kernel.last_hit_node);
    commit.header.seq = 10;
    commit.finalize();
    _ = try comp.dispatch(&commit);
    try std.testing.expectEqual(inc, arena.nodes[one].incarnation);
    try expectTopSwitch(comp, 101);
    const after = comp.history_len;
    const after_hash = comp.stateHash64();

    focus.header.seq = 11;
    focus.payload.focus_surface.surface_id = 999;
    focus.finalize();
    comp.outbox.clear();
    _ = try comp.dispatch(&focus);
    try std.testing.expectEqual(protocol.ResponseKind.err, try comp.popResponse().?.verify());
    try std.testing.expectEqual(after, comp.history_len);
    try std.testing.expectEqual(@as(?u32, 101), arena.hitTest(40, 40));

    try std.testing.expectEqual(before_hash, try comp.seekToCommand(before));
    try expectTopSwitch(comp, 201);
    try std.testing.expectEqual(after_hash, try comp.seekToCommand(after));
    try expectTopSwitch(comp, 101);
}

test "Etch shared-edge picks retain each frame's direct or captured bounds" {
    const a11y = @import("a11y.zig");
    const hit_test = @import("hit_test.zig");
    const v2 = @import("etch_v2.zig");
    const alloc = std.testing.allocator;
    const kernel = try alloc.create(@import("kernel.zig").Kernel);
    defer alloc.destroy(kernel);
    kernel.initInPlace(80, 40);
    const arena = &kernel.arena;
    _ = try arena.upsertNode(1, 0, .{}, "");
    var button: layout.NodeStyle = .{
        .position = .absolute,
        .width = 40,
        .height = 40,
        .role = .button,
        .focusable = true,
        .fill = .{ 0, 0, 0, 1 },
        .pos_x = 40,
    };
    _ = try arena.upsertNode(2, 1, button, "right");
    button.pos_x = 0;
    _ = try arena.upsertNode(3, 1, button, "left");
    _ = kernel.step(0);
    const snap = try alloc.create(a11y.A11ySnapshot);
    defer alloc.destroy(snap);
    snap.capture(arena);
    try std.testing.expectEqual(@as(?u32, 2), arena.hitTest(40, 10));
    try std.testing.expectEqual(@as(?u32, 2), hit_test.hitTest(kernel.drawList(), 40, 10));
    try std.testing.expectEqual(@as(u32, 2), hit_test.hitTestPoint(snap, 40, 10).?.node_id);

    const surface = try alloc.create(v2.DualTrackSurface);
    defer alloc.destroy(surface);
    surface.initInPlace(1, .uiButton(), .media_frame);
    for ([_]bool{ false, true }) |via_snapshot| {
        if (via_snapshot) surface.captureFromSnapshot(snap) else surface.captureFromArena(arena);
        const captured = surface.presentFrame(80, 40, 0, true);
        const left = v2.SemanticNode.fromActionItem(surface.findLiveItem(3).?.*);
        try std.testing.expect(!left.containsPoint(40, 10));
        try std.testing.expect(!left.toActionItem().containsPoint(10, 40));

        // Only the edge rule changes. A non-retained frame cannot borrow the previous picks.
        const direct = v2.SemanticNode.init(3, "left", .uiButton(), true, left.rect);
        try std.testing.expect(direct.containsPoint(40, 40));
        surface.publishSemantic(&.{
            v2.SemanticNode.init(2, "right", .uiButton(), true, .{ 40, 0, 40, 40 }),
            direct,
        });
        const changed = surface.presentFrame(80, 40, 0, false);
        try std.testing.expectEqual(captured.action_gen, changed.action_gen);
        try std.testing.expectEqual(@as(u64, 0), changed.hit_test_snapshot_id);
        const published = surface.presentFrame(80, 40, 0, true);
        const inc = captured.surface_incarnation;
        const old = surface.resolveSpatialAction(inc, captured.presentation_frame_id, 40, 10, .invoke);
        const now = surface.resolveSpatialAction(inc, published.presentation_frame_id, 40, 10, .invoke);
        try std.testing.expectEqual(v2.ActionStatus.accepted, old.status);
        try std.testing.expectEqual(@as(u32, 2), old.resolved_node_id);
        try std.testing.expectEqual(v2.ActionStatus.accepted, now.status);
        try std.testing.expectEqual(@as(u32, 3), now.resolved_node_id);
        try std.testing.expectEqual(v2.ActionStatus.target_not_found, surface.resolveSpatialAction(inc, captured.presentation_frame_id, 10, 40, .invoke).status);
        try std.testing.expectEqual(v2.ActionStatus.expired_frame, surface.resolveSpatialAction(inc, changed.presentation_frame_id, 40, 10, .invoke).status);
    }

    // A smaller viewport cuts through the buttons while their presented bounds stay fixed.
    kernel.viewport_w = 70;
    kernel.viewport_h = 30;
    kernel.layout_dirty = true;
    _ = kernel.step(0);
    snap.capture(arena);
    surface.captureFromSnapshot(snap);
    const resized = surface.presentFrame(70, 30, 0, true);
    for ([_][2]f32{ .{ 70, 10 }, .{ 10, 30 } }) |pt| {
        try std.testing.expect(arena.hitTest(pt[0], pt[1]) == null);
        try std.testing.expect(hit_test.hitTest(kernel.drawList(), pt[0], pt[1]) == null);
        try std.testing.expect(hit_test.hitTestPoint(snap, pt[0], pt[1]) == null);
        const hit = surface.resolveSpatialAction(resized.surface_incarnation, resized.presentation_frame_id, pt[0], pt[1], .invoke);
        try std.testing.expectEqual(v2.ActionStatus.target_not_found, hit.status);
    }
}

test "nested presented clips constrain paint, snapshot hits and retained actions without hiding focus" {
    const a11y = @import("a11y.zig");
    const hit_test = @import("hit_test.zig");
    const v2 = @import("etch_v2.zig");
    const alloc = std.testing.allocator;
    const kernel = try alloc.create(@import("kernel.zig").Kernel);
    defer alloc.destroy(kernel);
    kernel.initInPlace(200, 100);
    const arena = &kernel.arena;
    const fill = [4]f32{ 0, 0, 0, 1 };
    _ = try arena.upsertNode(1, 0, .{ .width = 200, .height = 100, .fill = fill }, "stage");
    const outer = try arena.upsertNode(2, 1, .{ .width = 40, .height = 60, .clip_children = true, .fill = fill }, "outer");
    _ = try arena.upsertNode(3, 2, .{
        .position = .absolute,
        .pos_y = 5,
        .width = 80,
        .height = 20,
        .clip_children = true,
        .fill = fill,
    }, "inner");
    _ = try arena.upsertNode(4, 3, .{
        .position = .absolute,
        .pos_x = 30,
        .width = 60,
        .height = 40,
        .role = .button,
        .focusable = true,
        .fill = fill,
    }, "partial");
    _ = try arena.upsertNode(5, 3, .{
        .position = .absolute,
        .pos_x = 65,
        .width = 10,
        .height = 15,
        .role = .input,
        .focusable = true,
        .fill = fill,
    }, "hidden");

    const snap = try alloc.create(a11y.A11ySnapshot);
    defer alloc.destroy(snap);
    const surface = try alloc.create(v2.DualTrackSurface);
    defer alloc.destroy(surface);
    for ([_]bool{ false, true }) |via_snapshot| {
        arena.nodes[outer].anim_w.snap(40);
        _ = kernel.step(0);
        snap.capture(arena);
        const partial = snap.findById(4).?.*;
        try std.testing.expectEqual([4]f32{ 30, 5, 60, 40 }, partial.rect);
        try std.testing.expectEqual([4]f32{ 30, 5, 10, 20 }, partial.hitRect());
        try std.testing.expectEqual(@as(f32, 0), snap.findById(5).?.hitRect()[2]);

        surface.initInPlace(1, .uiButton(), .media_frame);
        if (via_snapshot) surface.captureFromSnapshot(snap) else surface.captureFromArena(arena);
        const frame = surface.presentFrame(200, 100, 0, true);
        const actions = &surface.action_surface;
        try std.testing.expectEqual(@as(u32, 2), actions.count);
        try actions.focusById(5);
        const hidden = actions.focusedItem().?;
        try std.testing.expectEqual(@as(u32, 5), hidden.action_id);
        try std.testing.expect(actions.resolveUnhiddenPoint(5, 70, 10, true) == null);
        const focus = surface.resolveActionById(frame.surface_incarnation, frame.action_gen, 5, .focus, false);
        try std.testing.expectEqual(v2.ActionStatus.accepted, focus.status);

        const probes = [_]struct { x: f32, y: f32, id: u32 }{
            .{ .x = 30, .y = 5, .id = 4 },
            .{ .x = 35, .y = 10, .id = 4 },
            .{ .x = 40, .y = 10, .id = 1 },
            .{ .x = 35, .y = 25, .id = 2 },
            .{ .x = 70, .y = 10, .id = 1 },
        };
        for (probes) |pt| {
            try std.testing.expectEqual(pt.id, arena.hitTest(pt.x, pt.y).?);
            try std.testing.expectEqual(pt.id, hit_test.hitTest(kernel.drawList(), pt.x, pt.y).?);
            try std.testing.expectEqual(pt.id, hit_test.hitTestPoint(snap, pt.x, pt.y).?.node_id);
            const hit = surface.resolveSpatialAction(frame.surface_incarnation, frame.presentation_frame_id, pt.x, pt.y, .invoke);
            if (pt.id == 4) {
                try std.testing.expectEqual(v2.ActionStatus.accepted, hit.status);
                try std.testing.expectEqual(pt.id, hit.resolved_node_id);
            } else {
                try std.testing.expectEqual(v2.ActionStatus.target_not_found, hit.status);
            }
        }

        // Only the presented clip moves. The old frame must retain its original bounds.
        arena.nodes[outer].anim_w.snap(80);
        _ = kernel.step(0);
        snap.capture(arena);
        try std.testing.expect(!partial.eql(snap.findById(4).?));
        try std.testing.expectEqual(@as(?u32, 5), hit_test.hitTest(kernel.drawList(), 70, 10));
        if (via_snapshot) surface.captureFromSnapshot(snap) else surface.captureFromArena(arena);
        const changed = surface.presentFrame(200, 100, 0, false);
        try std.testing.expectEqual(frame.action_gen, changed.action_gen);
        try std.testing.expectEqual(@as(u64, 0), changed.hit_test_snapshot_id);
        try std.testing.expectEqual(@as(u32, 5), actions.focused_action_id);
        const expanded = surface.presentFrame(200, 100, 0, true);
        const old = surface.resolveSpatialAction(frame.surface_incarnation, frame.presentation_frame_id, 70, 10, .focus);
        const now = surface.resolveSpatialAction(expanded.surface_incarnation, expanded.presentation_frame_id, 70, 10, .focus);
        try std.testing.expectEqual(v2.ActionStatus.target_not_found, old.status);
        try std.testing.expectEqual(v2.ActionStatus.accepted, now.status);
        try std.testing.expectEqual(@as(u32, 5), now.resolved_node_id);
    }
}

test "etch compositor multi-surface lifecycle, semantic query_tree, and invoke_node" {
    const gpa = std.testing.allocator;
    const comp = try gpa.create(EtchCompositor);
    defer gpa.destroy(comp);
    comp.initInPlace(1280, 720);

    // 1. Create two surfaces.
    const s1 = makeCreateSurface(1, 10, 100, "inspector");
    try std.testing.expectEqual(@as(u32, 2), try comp.dispatch(&s1));
    _ = comp.popResponse(); // surface_info
    const ack1 = comp.popResponse() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 1), ack1.payload.ack.surface_count);
    try std.testing.expectEqual(@as(u32, 10), ack1.payload.ack.focused_surface);

    const s2 = makeCreateSurface(2, 20, 200, "console");
    try std.testing.expectEqual(@as(u32, 2), try comp.dispatch(&s2));
    _ = comp.popResponse();
    _ = comp.popResponse();

    // 2. Add a switch node under surface 10.
    const sw = makeUpsertSwitch(3, 101, 100, "dark");
    _ = try comp.dispatch(&sw);
    _ = comp.popResponse();

    // 3. Focus surface 20 and verify z-layer promotion.
    var focus_cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.focus_surface), .seq = 4 },
        .payload = .{ .focus_surface = .{ .surface_id = 20 } },
    };
    focus_cmd.finalize();
    try std.testing.expectEqual(@as(u32, 2), try comp.dispatch(&focus_cmd));
    const sinfo = comp.popResponse() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.surface_info), sinfo.header.kind);
    try std.testing.expectEqual(@as(u32, 20), sinfo.payload.surface_info.surface_id);
    const ack_focus = comp.popResponse() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 20), ack_focus.payload.ack.focused_surface);

    // 4. Agent queries semantic tree filtered to surface 10 and role switch_ctrl.
    var q_cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.query_tree), .seq = 5 },
        .payload = .{ .query_tree = .{
            .surface_id = 10,
            .role_filter = @backingInt(layout.Role.switch_ctrl),
        } },
    };
    q_cmd.finalize();
    const q_emitted = try comp.dispatch(&q_cmd);
    try std.testing.expectEqual(@as(u32, 2), q_emitted); // 1 node_info + 1 ack
    const ninfo = comp.popResponse() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.node_info), ninfo.header.kind);
    try std.testing.expectEqual(@as(u32, 101), ninfo.payload.node_info.node_id);
    try std.testing.expectEqual(@as(u32, 10), ninfo.payload.node_info.surface_id);
    try std.testing.expectEqual(@as(u8, 0), ninfo.payload.node_info.flags & NODE_INFO_FLAG_CHECKED);
    _ = comp.popResponse(); // ack

    // 5. Agent invokes semantic toggle on node 101 without pixel hit-testing.
    var inv_cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.invoke_node), .seq = 6 },
        .payload = .{ .invoke_node = .{
            .node_id = 101,
            .action = @backingInt(protocol.ActionKind.toggle),
        } },
    };
    inv_cmd.finalize();
    try std.testing.expectEqual(@as(u32, 2), try comp.dispatch(&inv_cmd));
    const aev = comp.popResponse() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.action_event), aev.header.kind);
    try std.testing.expectEqual(@as(u8, 1), aev.payload.action_event.checked);
    _ = comp.popResponse(); // ack

    // 6. Destroy surface 20 and verify focus falls back to surface 10.
    var destroy_cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.destroy_surface), .seq = 7 },
        .payload = .{ .destroy_surface = .{ .surface_id = 20 } },
    };
    destroy_cmd.finalize();
    _ = try comp.dispatch(&destroy_cmd);
    const ack_destroy = comp.popResponse() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 1), ack_destroy.payload.ack.surface_count);
    try std.testing.expectEqual(@as(u32, 10), ack_destroy.payload.ack.focused_surface);
}

test "etch external surface attachment and surface-local input forwarding" {
    const gpa = std.testing.allocator;
    const comp = try gpa.create(EtchCompositor);
    defer gpa.destroy(comp);
    comp.initInPlace(1440, 900);

    // Create a surface positioned at (100, 50) for an embedded foreign app (e.g. webview/electron).
    var title: [31]u8 = @splat(0);
    @memcpy(title[0..7], "webview");
    var s_cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.create_surface), .seq = 1 },
        .payload = .{ .create_surface = .{
            .surface_id = 30,
            .root_node_id = 300,
            .bounds = .{ 100, 50, 800, 600 },
            .title_len = 7,
            .title = title,
        } },
    };
    s_cmd.finalize();
    _ = try comp.dispatch(&s_cmd);
    comp.outbox.clear();

    // Attach external GPU texture handle + owning PID.
    var attach: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.attach_external_surface), .seq = 2 },
        .payload = .{ .attach_external_surface = .{
            .surface_id = 30,
            .kind = @backingInt(protocol.SurfaceKind.external_texture),
            .external_handle = 0x1050_FACE_CAFE,
            .external_pid = 4242,
            .tex_width = 1600,
            .tex_height = 1200,
        } },
    };
    attach.finalize();
    try std.testing.expectEqual(@as(u32, 2), try comp.dispatch(&attach));
    const sinfo = comp.popResponse() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.surface_info), sinfo.header.kind);
    try std.testing.expectEqual(@as(u64, 0x1050_FACE_CAFE), sinfo.payload.surface_info.external_handle);
    try std.testing.expectEqual(@as(u32, 4242), sinfo.payload.surface_info.external_pid);
    try std.testing.expectEqual(@backingInt(protocol.SurfaceKind.external_texture), sinfo.payload.surface_info.kind);
    _ = comp.popResponse(); // ack

    // Forward global pointer click at (145, 90) -> must translate to surface-local (45, 40).
    var fwd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.forward_input), .seq = 3 },
        .payload = .{ .forward_input = .{
            .surface_id = 30,
            .input_kind = @backingInt(protocol.InputKind.pointer_down),
            .button_or_mods = 1,
            .x = 145.0,
            .y = 90.0,
        } },
    };
    fwd.finalize();
    try std.testing.expectEqual(@as(u32, 2), try comp.dispatch(&fwd));
    const ev = comp.popResponse() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.input_forwarded), ev.header.kind);
    try std.testing.expectEqual(@as(u64, 0x1050_FACE_CAFE), ev.payload.input_forwarded.external_handle);
    try std.testing.expectEqual(@as(f32, 45.0), ev.payload.input_forwarded.local_x);
    try std.testing.expectEqual(@as(f32, 40.0), ev.payload.input_forwarded.local_y);
    _ = comp.popResponse(); // ack
}

test "etch DST: replay_seek produces bit-exact zero-diff stateHash64 across rewind and forward seek" {
    const gpa = std.testing.allocator;
    const comp = try gpa.create(EtchCompositor);
    defer gpa.destroy(comp);
    comp.initInPlace(800, 600);

    var prng = std.Random.DefaultPrng.init(0xE7C4_0001);
    const rng = prng.random();

    // Create base surface + 4 toggleable switches.
    const s1 = makeCreateSurface(1, 1, 10, "workspace");
    _ = try comp.dispatch(&s1);
    comp.outbox.clear();

    var id: u32 = 11;
    while (id <= 14) : (id += 1) {
        const sw = makeUpsertSwitch(id, id, 10, "ctrl");
        _ = try comp.dispatch(&sw);
        comp.outbox.clear();
    }

    // Run 40 deterministic random semantic operations and snapshot stateHash64 after every step.
    var hashes: [64]u64 = @splat(0);
    var step_idx: u32 = 0;
    while (step_idx < 40) : (step_idx += 1) {
        const op_pick = rng.uintLessThan(u8, 3);
        if (op_pick == 0) {
            var inv: protocol.Command = .{
                .header = .{ .opcode = @backingInt(protocol.Opcode.invoke_node), .seq = 100 + step_idx },
                .payload = .{ .invoke_node = .{
                    .node_id = 11 + rng.uintLessThan(u32, 4),
                    .action = @backingInt(protocol.ActionKind.toggle),
                } },
            };
            inv.finalize();
            _ = try comp.dispatch(&inv);
        } else if (op_pick == 1) {
            var inv: protocol.Command = .{
                .header = .{ .opcode = @backingInt(protocol.Opcode.invoke_node), .seq = 100 + step_idx },
                .payload = .{ .invoke_node = .{
                    .node_id = 11 + rng.uintLessThan(u32, 4),
                    .action = @backingInt(protocol.ActionKind.focus),
                } },
            };
            inv.finalize();
            _ = try comp.dispatch(&inv);
        } else {
            var commit: protocol.Command = .{
                .header = .{ .opcode = @backingInt(protocol.Opcode.commit_frame), .seq = 100 + step_idx },
                .payload = .{ .commit = .{ .dt_ns = 16_666_667 } },
            };
            commit.finalize();
            _ = try comp.dispatch(&commit);
        }
        comp.outbox.clear();
        hashes[step_idx] = comp.stateHash64();
    }

    const total_history = comp.history_len;
    try std.testing.expectEqual(@as(u32, 45), total_history);

    // Seek backward and forward via replay_seek wire commands and assert bit-exact stateHash64.
    const checkpoints = [_]u32{ 5, 17, 32, 45, 10, 45 };
    for (checkpoints, 0..) |target, ci| {
        var seek_cmd: protocol.Command = .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.replay_seek), .seq = 500 + @as(u32, @intCast(ci)) },
            .payload = .{ .replay_seek = .{ .target_len = target } },
        };
        seek_cmd.finalize();
        try std.testing.expectEqual(@as(u32, 1), try comp.dispatch(&seek_cmd));
        const ack = comp.popResponse() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@backingInt(protocol.ResponseKind.ack), ack.header.kind);
        if (target > 5) {
            try std.testing.expectEqual(hashes[target - 6], ack.payload.ack.state_hash);
        }
    }
}

test "etch set_surface_bounds and tile_surfaces arrange native and external surfaces deterministically" {
    const gpa = std.testing.allocator;
    const comp = try gpa.create(EtchCompositor);
    defer gpa.destroy(comp);
    comp.initInPlace(1200, 800);

    const s1 = makeCreateSurface(1, 1, 10, "editor");
    const s2 = makeCreateSurface(2, 2, 20, "terminal");
    const s3 = makeCreateSurface(3, 3, 30, "browser");
    _ = try comp.dispatch(&s1);
    _ = try comp.dispatch(&s2);
    _ = try comp.dispatch(&s3);
    comp.outbox.clear();

    // Explicit move/resize on surface 2.
    var mv: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.set_surface_bounds), .seq = 4 },
        .payload = .{ .set_surface_bounds = .{
            .surface_id = 2,
            .bounds = .{ 100, 80, 500, 400 },
        } },
    };
    mv.finalize();
    try std.testing.expectEqual(@as(u32, 2), try comp.dispatch(&mv));
    const mv_info = comp.popResponse() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(f32, 100.0), mv_info.payload.surface_info.bounds[0]);
    try std.testing.expectEqual(@as(f32, 500.0), mv_info.payload.surface_info.bounds[2]);
    _ = comp.popResponse(); // ack

    // Tile in master_stack mode (focused surface 1 gets 60% left, 2 & 3 stack on right).
    var tile_ms: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.tile_surfaces), .seq = 5 },
        .payload = .{ .tile_surfaces = .{
            .mode = @backingInt(protocol.TileMode.master_stack),
            .padding = 20.0,
            .gap = 20.0,
            .master_ratio = 0.6,
        } },
    };
    tile_ms.finalize();
    try std.testing.expectEqual(@as(u32, 4), try comp.dispatch(&tile_ms)); // 3 surface_info + 1 ack
    comp.outbox.clear();

    const idx1 = comp.findSurfaceIndex(1).?;
    const idx2 = comp.findSurfaceIndex(2).?;
    const idx3 = comp.findSurfaceIndex(3).?;
    try std.testing.expectEqual(@as(f32, 20.0), comp.surfaces[idx1].bounds[0]);
    try std.testing.expectEqual(@as(f32, 760.0), comp.surfaces[idx1].bounds[3]);
    try std.testing.expect(comp.surfaces[idx2].bounds[0] > comp.surfaces[idx1].bounds[0] + comp.surfaces[idx1].bounds[2]);
    try std.testing.expect(comp.surfaces[idx3].bounds[1] > comp.surfaces[idx2].bounds[1] + comp.surfaces[idx2].bounds[3]);
    const hash_ms = comp.stateHash64();

    // Tile in grid mode and verify replay_seek back to master_stack matches bit-for-bit.
    var tile_grid: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.tile_surfaces), .seq = 6 },
        .payload = .{ .tile_surfaces = .{
            .mode = @backingInt(protocol.TileMode.grid),
            .padding = 16.0,
            .gap = 16.0,
        } },
    };
    tile_grid.finalize();
    _ = try comp.dispatch(&tile_grid);
    comp.outbox.clear();
    try std.testing.expect(comp.stateHash64() != hash_ms);

    const rewound = try comp.seekToCommand(5);
    try std.testing.expectEqual(hash_ms, rewound);
}

test "etch hardening: outbox pre-check, root ownership, focus sync, query_tree hash purity, history branch, and JSON escaping" {
    const gpa = std.testing.allocator;
    const comp = try gpa.create(EtchCompositor);
    defer gpa.destroy(comp);
    comp.initInPlace(800, 600);

    // 1. Create surface 10 with title containing quotes and backslash.
    const s1 = makeCreateSurface(1, 10, 100, "a\"b\\c");
    _ = try comp.dispatch(&s1);
    comp.outbox.clear();

    // 2. Reject surface 20 reusing root 100.
    const bad_s2 = makeCreateSurface(2, 20, 100, "dup");
    try std.testing.expectEqual(@as(u32, 1), try comp.dispatch(&bad_s2));
    const err_resp = comp.popResponse() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.err), err_resp.header.kind);

    // 3. Create valid surface 20 with root 200 and verify focus_surface updates focused_node to 200.
    const s2 = makeCreateSurface(3, 20, 200, "two");
    _ = try comp.dispatch(&s2);
    comp.outbox.clear();

    var focus20: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.focus_surface), .seq = 4 },
        .payload = .{ .focus_surface = .{ .surface_id = 20 } },
    };
    focus20.finalize();
    _ = try comp.dispatch(&focus20);
    comp.outbox.clear();
    try std.testing.expectEqual(@as(u32, 20), comp.focused_surface);
    try std.testing.expectEqual(@as(u32, 200), comp.focused_node);

    // 4. Read-only query_tree must not change stateHash64.
    const h_before_q = comp.stateHash64();
    var q: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.query_tree), .seq = 5 },
        .payload = .{ .query_tree = .{} },
    };
    q.finalize();
    _ = try comp.dispatch(&q);
    comp.outbox.clear();
    try std.testing.expectEqual(h_before_q, comp.stateHash64());

    // 5. Rewind-then-mutate truncates old history tail cleanly.
    const sw = makeUpsertSwitch(6, 101, 100, "sw");
    _ = try comp.dispatch(&sw);
    comp.outbox.clear();
    const h_base_len = comp.history_len;

    var tog: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.invoke_node), .seq = 7 },
        .payload = .{ .invoke_node = .{ .node_id = 101, .action = @backingInt(protocol.ActionKind.toggle) } },
    };
    tog.finalize();
    _ = try comp.dispatch(&tog);
    comp.outbox.clear();
    _ = try comp.seekToCommand(h_base_len);
    _ = try comp.dispatch(&tog);
    comp.outbox.clear();
    const live_hash = comp.stateHash64();
    try std.testing.expectEqual(h_base_len + 1, comp.history_len);
    try std.testing.expectEqual(live_hash, try comp.seekToCommand(comp.history_len));

    // 6. Outbox pre-check rejects invoke_node without mutating when only 1 slot is free.
    while (comp.outbox.available() > 1) {
        try comp.pushAck(999);
    }
    const before_full_hash = comp.stateHash64();
    try std.testing.expectError(error.RingFull, comp.dispatch(&tog));
    try std.testing.expectEqual(before_full_hash, comp.stateHash64());
    comp.outbox.clear();

    // 7. JSON snapshot escapes quotes and backslashes cleanly.
    const TestWriter = struct {
        buf: []u8,
        pos: usize = 0,
        pub fn writeAll(self: *@This(), bytes: []const u8) !void {
            @memcpy(self.buf[self.pos .. self.pos + bytes.len], bytes);
            self.pos += bytes.len;
        }
        pub fn writeByte(self: *@This(), b: u8) !void {
            self.buf[self.pos] = b;
            self.pos += 1;
        }
        pub fn print(self: *@This(), comptime fmt: []const u8, args: anytype) !void {
            const w = try std.fmt.bufPrint(self.buf[self.pos..], fmt, args);
            self.pos += w.len;
        }
    };
    var jbuf: [2048]u8 = undefined;
    var tw: TestWriter = .{ .buf = &jbuf };
    try comp.writeSemanticJson(&tw);
    try std.testing.expect(std.mem.indexOf(u8, jbuf[0..tw.pos], "\"a\\\"b\\\\c\"") != null);
}

test "etch adversarial chaos oracle: hostile inputs, fault injection, invariants, JSON validity, and replay parity" {
    const gpa = std.testing.allocator;
    const comp = try gpa.create(EtchCompositor);
    defer gpa.destroy(comp);
    comp.initInPlace(1280, 720);

    const JsonBufWriter = struct {
        buf: []u8,
        pos: usize = 0,
        pub fn writeAll(self: *@This(), bytes: []const u8) !void {
            if (self.pos + bytes.len > self.buf.len) return error.NoSpaceLeft;
            @memcpy(self.buf[self.pos .. self.pos + bytes.len], bytes);
            self.pos += bytes.len;
        }
        pub fn writeByte(self: *@This(), b: u8) !void {
            if (self.pos >= self.buf.len) return error.NoSpaceLeft;
            self.buf[self.pos] = b;
            self.pos += 1;
        }
        pub fn print(self: *@This(), comptime fmt: []const u8, args: anytype) !void {
            const w = std.fmt.bufPrint(self.buf[self.pos..], fmt, args) catch return error.NoSpaceLeft;
            self.pos += w.len;
        }
    };

    var json_buf: [65536]u8 = undefined;
    const validateJson = struct {
        fn check(c: *const EtchCompositor, buf: []u8) !void {
            var w: JsonBufWriter = .{ .buf = buf };
            try c.writeSemanticJson(&w);
            var scanner = std.json.Scanner.initCompleteInput(std.testing.allocator, buf[0..w.pos]);
            defer scanner.deinit();
            while (true) {
                const tok = try scanner.next();
                if (tok == .end_of_document) break;
            }
        }
    }.check;

    // Explicit fault-injection 1: RootAlreadyExists leaves surface table & stateHash64 unchanged.
    {
        const root_conflict = makeUpsertSwitch(1, 55, layout.ROOT_PARENT_ID, "orphan");
        _ = try comp.dispatch(&root_conflict);
        comp.outbox.clear();
        const before_hash = comp.stateHash64();
        const s_fail = makeCreateSurface(2, 10, 100, "blocked");
        _ = try comp.dispatch(&s_fail);
        const resp = comp.popResponse() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@backingInt(protocol.ResponseKind.err), resp.header.kind);
        try std.testing.expectEqual(@as(u32, 0), comp.surface_count);
        try std.testing.expectEqual(before_hash, comp.stateHash64());
        comp.assertInvariants();
        try validateJson(comp, &json_buf);
    }

    // Reset and run 400 seeded hostile/mixed commands across all Etch opcodes.
    comp.initInPlace(1280, 720);
    var prng = std.Random.DefaultPrng.init(0x3737_CAFE_BEEF);
    const rng = prng.random();

    const hostile_floats = [_]f32{
        0.0,
        -10.0,
        120.0,
        640.0,
        2e38,
        -2e38,
        std.math.nan(f32),
        std.math.inf(f32),
        -std.math.inf(f32),
    };

    var step: u32 = 0;
    while (step < 400) : (step += 1) {
        const op_pick = rng.uintLessThan(u8, 10);
        const seq = step + 10;
        const before_hash = comp.stateHash64();
        const before_cursor = comp.history_cursor;
        var cmd: protocol.Command = undefined;

        switch (op_pick) {
            0 => {
                // create_surface (mix of valid, hostile bounds, spoofed FOCUSED flag, extreme z_layer, duplicate roots)
                var title: [31]u8 = @splat(0);
                @memcpy(title[0..5], "s\"\\a\n");
                const sid: u32 = rng.uintLessThan(u32, 6);
                const rid: u32 = if (sid == 0) 0 else 100 + (rng.uintLessThan(u32, 6) * 10);
                const use_hostile = rng.uintLessThan(u8, 4) == 0;
                const bounds: [4]f32 = if (use_hostile) .{
                    hostile_floats[rng.uintLessThan(usize, hostile_floats.len)],
                    hostile_floats[rng.uintLessThan(usize, hostile_floats.len)],
                    hostile_floats[rng.uintLessThan(usize, hostile_floats.len)],
                    hostile_floats[rng.uintLessThan(usize, hostile_floats.len)],
                } else .{ 16, 16, 400, 300 };
                cmd = .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.create_surface), .seq = seq },
                    .payload = .{ .create_surface = .{
                        .surface_id = sid,
                        .root_node_id = rid,
                        .z_layer = if (rng.uintLessThan(u8, 8) == 0) std.math.maxInt(i32) else 0,
                        .flags = if (rng.uintLessThan(u8, 2) == 0) SURFACE_FLAG_FOCUSED else 0,
                        .bounds = bounds,
                        .title_len = 5,
                        .title = title,
                    } },
                };
            },
            1 => {
                // upsert_node (including hostile COMPOSITOR_ROOT_NODE_ID hijack attempts) or remove_node
                const sid = 1 + rng.uintLessThan(u32, 5);
                const root_id = 100 + sid * 10;
                if (rng.uintLessThan(u8, 4) == 0) {
                    const rem_id = switch (rng.uintLessThan(u8, 3)) {
                        0 => COMPOSITOR_ROOT_NODE_ID,
                        1 => root_id,
                        else => root_id + 1 + rng.uintLessThan(u32, 4),
                    };
                    cmd = .{
                        .header = .{ .opcode = @backingInt(protocol.Opcode.remove_node), .seq = seq },
                        .payload = .{ .remove_node = .{ .node_id = rem_id } },
                    };
                } else {
                    const nid = if (rng.uintLessThan(u8, 8) == 0)
                        COMPOSITOR_ROOT_NODE_ID
                    else
                        root_id + 1 + rng.uintLessThan(u32, 4);
                    cmd = makeUpsertSwitch(seq, nid, root_id, "btn");
                }
            },
            2 => {
                // invoke_node (click/toggle/focus across surfaces)
                const sid = 1 + rng.uintLessThan(u32, 5);
                const nid = 100 + sid * 10 + 1 + rng.uintLessThan(u32, 4);
                cmd = .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.invoke_node), .seq = seq },
                    .payload = .{ .invoke_node = .{
                        .node_id = nid,
                        .action = rng.uintLessThan(u8, 6),
                    } },
                };
            },
            3 => {
                // tile_surfaces with valid and extreme 2e38 / NaN regions & padding
                const use_hostile = rng.uintLessThan(u8, 3) == 0;
                cmd = .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.tile_surfaces), .seq = seq },
                    .payload = .{ .tile_surfaces = .{
                        .mode = rng.uintLessThan(u8, 5),
                        .padding = if (use_hostile) hostile_floats[rng.uintLessThan(usize, hostile_floats.len)] else 12.0,
                        .gap = if (use_hostile) hostile_floats[rng.uintLessThan(usize, hostile_floats.len)] else 12.0,
                        .master_ratio = if (use_hostile) hostile_floats[rng.uintLessThan(usize, hostile_floats.len)] else 0.6,
                        .region = if (use_hostile) .{
                            hostile_floats[rng.uintLessThan(usize, hostile_floats.len)],
                            hostile_floats[rng.uintLessThan(usize, hostile_floats.len)],
                            hostile_floats[rng.uintLessThan(usize, hostile_floats.len)],
                            hostile_floats[rng.uintLessThan(usize, hostile_floats.len)],
                        } else .{ 0, 0, 0, 0 },
                    } },
                };
            },
            4 => {
                // attach_external_surface attempting to spoof SURFACE_FLAG_FOCUSED
                cmd = .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.attach_external_surface), .seq = seq },
                    .payload = .{ .attach_external_surface = .{
                        .surface_id = 1 + rng.uintLessThan(u32, 5),
                        .kind = rng.uintLessThan(u8, 4),
                        .external_handle = 0xDEAD_0000 + step,
                        .flags = SURFACE_FLAG_FOCUSED,
                    } },
                };
            },
            5 => {
                cmd = .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.focus_surface), .seq = seq },
                    .payload = .{ .focus_surface = .{ .surface_id = 1 + rng.uintLessThan(u32, 5) } },
                };
            },
            6 => {
                cmd = .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.destroy_surface), .seq = seq },
                    .payload = .{ .destroy_surface = .{ .surface_id = 1 + rng.uintLessThan(u32, 5) } },
                };
            },
            7 => {
                // Read-only query_tree must NEVER change stateHash64
                cmd = .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.query_tree), .seq = seq },
                    .payload = .{ .query_tree = .{ .max_results = rng.uintLessThan(u32, 8) } },
                };
            },
            8 => {
                // set_surface_bounds (mix of valid and hostile)
                const use_hostile = rng.uintLessThan(u8, 3) == 0;
                cmd = .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.set_surface_bounds), .seq = seq },
                    .payload = .{ .set_surface_bounds = .{
                        .surface_id = 1 + rng.uintLessThan(u32, 5),
                        .bounds = if (use_hostile) .{
                            hostile_floats[rng.uintLessThan(usize, hostile_floats.len)],
                            10,
                            hostile_floats[rng.uintLessThan(usize, hostile_floats.len)],
                            200,
                        } else .{ 24, 24, 500, 320 },
                    } },
                };
            },
            else => {
                // replay_seek to random in-range or out-of-range point
                const target = if (comp.history_len > 0 and rng.uintLessThan(u8, 3) != 0)
                    rng.uintLessThan(u32, comp.history_len + 1)
                else
                    comp.history_len + 5;
                cmd = .{
                    .header = .{ .opcode = @backingInt(protocol.Opcode.replay_seek), .seq = seq },
                    .payload = .{ .replay_seek = .{ .target_len = target } },
                };
            },
        }
        cmd.finalize();

        const res = comp.dispatch(&cmd);
        if (res) |_| {
            var saw_err = false;
            while (comp.popResponse()) |resp| {
                if (resp.header.kind == @backingInt(protocol.ResponseKind.err)) {
                    saw_err = true;
                }
            }
            if (saw_err) {
                // Atomicity invariant: error-response dispatch must leave state and history unchanged.
                try std.testing.expectEqual(before_hash, comp.stateHash64());
                try std.testing.expectEqual(before_cursor, comp.history_cursor);
            } else if (op_pick == 7) {
                try std.testing.expectEqual(before_hash, comp.stateHash64());
            }
        } else |_| {
            // Atomicity invariant: failed dispatch must leave stateHash64 bit-for-bit identical.
            try std.testing.expectEqual(before_hash, comp.stateHash64());
            try std.testing.expectEqual(before_cursor, comp.history_cursor);
        }

        // Universal invariants after EVERY step.
        comp.assertInvariants();
        if (step % 25 == 0) {
            try validateJson(comp, &json_buf);
            if (!comp.history_truncated) {
                const live = comp.stateHash64();
                const replayed = try comp.seekToCommand(comp.history_cursor);
                try std.testing.expectEqual(live, replayed);
            }
        }
    }
    try validateJson(comp, &json_buf);
}

test "etch compositor rejects overlapping subtrees, reconciles focus on root swap, applies adopted bounds, and preserves explicit z_layer order on compaction" {
    const gpa = std.testing.allocator;
    const comp = try gpa.create(EtchCompositor);
    defer gpa.destroy(comp);
    comp.initInPlace(1280, 720);

    // 1. Overlapping surface subtrees rejected (child of surface 10 cannot be adopted by surface 20).
    const s10 = makeCreateSurface(1, 10, 100, "s10");
    _ = try comp.dispatch(&s10);
    const child101 = makeUpsertSwitch(2, 101, 100, "child");
    _ = try comp.dispatch(&child101);
    comp.outbox.clear();

    const s20_overlap = makeCreateSurface(3, 20, 101, "overlap");
    _ = try comp.dispatch(&s20_overlap);
    const resp_ov = comp.popResponse() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.err), resp_ov.header.kind);
    try std.testing.expectEqual(@as(u32, 1), comp.surface_count);

    // 2. Updating focused surface's root reconciles focused_node even without FOCUSED bit.
    try std.testing.expectEqual(@as(u32, 10), comp.focused_surface);
    const focus_101: protocol.Command = blk: {
        var c: protocol.Command = .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.invoke_node), .seq = 4 },
            .payload = .{ .invoke_node = .{ .node_id = 101, .action = @backingInt(protocol.ActionKind.focus) } },
        };
        c.finalize();
        break :blk c;
    };
    _ = try comp.dispatch(&focus_101);
    try std.testing.expectEqual(@as(u32, 101), comp.focused_node);
    comp.outbox.clear();

    const s10_swap = makeCreateSurface(5, 10, 200, "s10-new");
    _ = try comp.dispatch(&s10_swap);
    try std.testing.expectEqual(@as(u32, 10), comp.focused_surface);
    try std.testing.expectEqual(@as(u32, 200), comp.focused_node);
    comp.outbox.clear();

    // 3. Adopting a pre-existing root applies requested surface bounds on first create.
    const pre_node = makeUpsertSwitch(6, 300, COMPOSITOR_ROOT_NODE_ID, "pre");
    _ = try comp.dispatch(&pre_node);
    var s30 = makeCreateSurface(7, 30, 300, "adopted");
    s30.payload.create_surface.bounds = .{ 77, 88, 333, 222 };
    s30.finalize();
    _ = try comp.dispatch(&s30);
    const idx300 = comp.kernel.arena.findIndexById(300) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(f32, 77), comp.kernel.arena.nodes[idx300].style.pos_x);
    try std.testing.expectEqual(@as(f32, 88), comp.kernel.arena.nodes[idx300].style.pos_y);
    try std.testing.expectEqual(@as(f32, 333), comp.kernel.arena.nodes[idx300].style.width);
    try std.testing.expectEqual(@as(f32, 222), comp.kernel.arena.nodes[idx300].style.height);
    try std.testing.expectEqual(layout.PositionMode.absolute, comp.kernel.arena.nodes[idx300].style.position);
    try std.testing.expectEqual(@as(f32, 77), comp.kernel.arena.nodes[idx300].target_rect[0]);
    try std.testing.expectEqual(@as(f32, 88), comp.kernel.arena.nodes[idx300].target_rect[1]);
    comp.outbox.clear();

    // 3b. Cross-surface reparenting of a live surface root via upsert_node is rejected;
    // reparenting focused_node into another surface reconciles focus;
    // removing an ancestor of a live surface root is rejected.
    const child201 = makeUpsertSwitch(8, 201, 200, "c201");
    _ = try comp.dispatch(&child201);
    comp.outbox.clear();

    // Reject reparenting surface 30's root (300) under surface 10's child (201).
    const bad_reparent = makeUpsertSwitch(9, 300, 201, "hijack");
    _ = try comp.dispatch(&bad_reparent);
    const rep_err = comp.popResponse() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.err), rep_err.header.kind);
    comp.outbox.clear();

    // Focus child 201 on surface 10, then reparent 201 under surface 30 (root 300): focused_node must reconcile to 200.
    var foc201: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.invoke_node), .seq = 13 },
        .payload = .{ .invoke_node = .{ .node_id = 201, .action = @backingInt(protocol.ActionKind.focus) } },
    };
    foc201.finalize();
    _ = try comp.dispatch(&foc201);
    try std.testing.expectEqual(@as(u32, 10), comp.focused_surface);
    try std.testing.expectEqual(@as(u32, 201), comp.focused_node);
    comp.outbox.clear();

    const move201 = makeUpsertSwitch(14, 201, 300, "moved");
    _ = try comp.dispatch(&move201);
    try std.testing.expectEqual(@as(u32, 10), comp.focused_surface);
    try std.testing.expectEqual(@as(u32, 200), comp.focused_node);
    comp.outbox.clear();

    // Reparent surface 30's root (300) under an unowned wrapper node (399), then attempt to remove ancestor 399 -> must reject.
    const wrap399 = makeUpsertSwitch(15, 399, COMPOSITOR_ROOT_NODE_ID, "wrap");
    _ = try comp.dispatch(&wrap399);
    const nest300 = makeUpsertSwitch(16, 300, 399, "nested");
    _ = try comp.dispatch(&nest300);
    comp.outbox.clear();

    var rem399: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.remove_node), .seq = 17 },
        .payload = .{ .remove_node = .{ .node_id = 399 } },
    };
    rem399.finalize();
    _ = try comp.dispatch(&rem399);
    const rem_err = comp.popResponse() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.err), rem_err.header.kind);
    comp.outbox.clear();

    // 4. Explicit z_layer compaction preserves requested relative order.
    comp.initInPlace(1280, 720);
    var z_low = makeCreateSurface(10, 1, 10, "low");
    z_low.payload.create_surface.z_layer = 1000;
    z_low.finalize();
    _ = try comp.dispatch(&z_low);

    var z_high = makeCreateSurface(11, 2, 20, "high");
    z_high.payload.create_surface.z_layer = std.math.maxInt(i32) - 2;
    z_high.finalize();
    _ = try comp.dispatch(&z_high);

    var z_below = makeCreateSurface(12, 3, 30, "below");
    z_below.payload.create_surface.z_layer = 500;
    z_below.finalize();
    _ = try comp.dispatch(&z_below);

    const idx1 = comp.findSurfaceIndex(1).?;
    const idx2 = comp.findSurfaceIndex(2).?;
    const idx3 = comp.findSurfaceIndex(3).?;
    try std.testing.expect(comp.surfaces[idx3].z_layer < comp.surfaces[idx1].z_layer);
    try std.testing.expect(comp.surfaces[idx1].z_layer < comp.surfaces[idx2].z_layer);
    comp.assertInvariants();
}

test "etch compositor projects deterministic SEO semantic HTML5 with escaping and stateHash64" {
    const gpa = std.testing.allocator;
    const comp = try gpa.create(EtchCompositor);
    defer gpa.destroy(comp);
    comp.initInPlace(1280, 720);

    const s1 = makeCreateSurface(1, 10, 100, "Docs & <API>");
    _ = try comp.dispatch(&s1);
    const sw = makeUpsertSwitch(2, 101, 100, "dark");
    _ = try comp.dispatch(&sw);
    comp.outbox.clear();

    var out_buf: [4096]u8 = undefined;
    var fbs = std.Io.Writer.fixed(&out_buf);
    try comp.writeSemanticHtml(&fbs, "Burin <SSR>");
    const html = fbs.buffered();

    try std.testing.expect(std.mem.startsWith(u8, html, "<!DOCTYPE html>"));
    try std.testing.expect(std.mem.indexOf(u8, html, "<title>Burin &lt;SSR&gt;</title>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "aria-label=\"Docs &amp; &lt;API&gt;\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "role=\"switch\" aria-checked=\"false\">dark</button>") != null);
    try std.testing.expect(std.mem.endsWith(u8, html, "</body></html>"));
}

test "etch writeSemanticHtml escapes </script> in JSON-LD doc_title" {
    const gpa = std.testing.allocator;
    const comp = try gpa.create(EtchCompositor);
    defer gpa.destroy(comp);
    comp.initInPlace(640, 480);

    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try comp.writeSemanticHtml(&w, "Title </script><script>alert(1)</script>");
    const html = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, html, "<script>alert(1)</script>") == null);
    try std.testing.expect(std.mem.indexOf(u8, html, "\\u003c/script\\u003e\\u003cscript\\u003ealert(1)\\u003c/script\\u003e") != null);
}

test "etch web SSR SEO metadata, crawlable links, embedded canvas_island, 128-byte binary DomPatch ring, and RouteState" {
    const gpa = std.testing.allocator;
    const comp = try gpa.create(EtchCompositor);
    defer gpa.destroy(comp);
    comp.initInPlace(1280, 720);

    const s1 = makeCreateSurface(1, 10, 100, "Workspace");
    _ = try comp.dispatch(&s1);

    var h_cmd = makeUpsertSwitch(2, 101, 100, "Title");
    h_cmd.payload.upsert_node.role = @backingInt(layout.Role.heading);
    h_cmd.finalize();
    _ = try comp.dispatch(&h_cmd);

    var i_cmd = makeUpsertSwitch(3, 102, 100, "query");
    i_cmd.payload.upsert_node.role = @backingInt(layout.Role.input);
    i_cmd.finalize();
    _ = try comp.dispatch(&i_cmd);

    var c_cmd = makeUpsertSwitch(4, 103, 100, "gpu");
    c_cmd.payload.upsert_node.role = @backingInt(layout.Role.canvas_island);
    c_cmd.payload.upsert_node.width = 640;
    c_cmd.payload.upsert_node.height = 360;
    c_cmd.finalize();
    _ = try comp.dispatch(&c_cmd);

    const hash_root = comp.stateHash64();
    try comp.navigate("/studio/scene", false);
    try std.testing.expect(comp.stateHash64() != hash_root);

    var l_cmd = makeUpsertSwitch(5, 104, 100, "Docs");
    l_cmd.payload.upsert_node.role = @backingInt(layout.Role.link);
    l_cmd.finalize();
    _ = try comp.dispatch(&l_cmd);
    try comp.setNodeHref(104, "/docs/quickstart");
    try std.testing.expectError(error.InvalidUrl, comp.setNodeHref(104, "javascript:alert(1)"));
    try std.testing.expectError(error.InvalidNode, comp.setNodeHref(999, "/docs/missing"));
    try std.testing.expectError(error.InvalidNode, comp.setNodeHref(101, "/docs/not-a-link"));

    try std.testing.expect(comp.dom_patches.len() >= 7);
    var wire: [1024]u8 = @splat(0);
    const drained = comp.dom_patches.drainBytes(&wire);
    try std.testing.expect(drained >= 7 * 128);

    var html_buf: [8192]u8 = undefined;
    var w = std.Io.Writer.fixed(&html_buf);
    try comp.writeSemanticHtmlWithOptions(&w, .{
        .title = "Burin Web Studio",
        .description = "Zero-VDOM Zig UI engine",
        .canonical_url = "https://example.com/studio/scene/with/a/long/canonical/path/that/exceeds/ninety/two/bytes/for/seo/verification",
        .og_image = "https://example.com/assets/og-cards/burin-web-studio-high-res-preview-banner-1200x630-version-2026.png",
        .dark_mode = true,
        .include_base_css = true,
        .hydration_script_src = "/hosts/web/burin_dom.mjs",
    });
    const html = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, html, "<meta name=\"description\" content=\"Zero-VDOM Zig UI engine\">") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<link rel=\"canonical\" href=\"https://example.com/studio/scene/with/a/long/canonical/path/that/exceeds/ninety/two/bytes/for/seo/verification\">") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "data-etch-route=\"/studio/scene\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "--burin-bg:#111317") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<h2 data-node-id=\"101\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<input type=\"text\" data-node-id=\"102\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<a data-node-id=\"104\" data-role=\"link\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "href=\"/docs/quickstart\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<canvas data-node-id=\"103\" data-burin-island-id=\"103\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<script type=\"module\" src=\"/hosts/web/burin_dom.mjs\"></script>") != null);

    var tl_cmd = makeUpsertSwitch(6, 105, 100, "Tabs");
    tl_cmd.payload.upsert_node.role = @backingInt(layout.Role.tablist);
    tl_cmd.finalize();
    _ = try comp.dispatch(&tl_cmd);

    var tab_cmd = makeUpsertSwitch(7, 106, 105, "Tab A");
    tab_cmd.payload.upsert_node.role = @backingInt(layout.Role.tab);
    tab_cmd.payload.upsert_node.flags |= protocol.Command.FLAG_CHECKED;
    tab_cmd.finalize();
    _ = try comp.dispatch(&tab_cmd);

    var btn_cmd = makeUpsertSwitch(8, 107, 100, "Pin");
    btn_cmd.payload.upsert_node.role = @backingInt(layout.Role.button);
    btn_cmd.payload.upsert_node.flags |= protocol.Command.FLAG_CHECKED;
    btn_cmd.finalize();
    _ = try comp.dispatch(&btn_cmd);

    var cmd_btn = makeUpsertSwitch(9, 108, 100, "Run");
    cmd_btn.payload.upsert_node.role = @backingInt(layout.Role.button);
    cmd_btn.finalize();
    _ = try comp.dispatch(&cmd_btn);

    var w2 = std.Io.Writer.fixed(&html_buf);
    try comp.writeSemanticHtml(&w2, "Burin Web Studio");
    const html2 = w2.buffered();
    try std.testing.expect(std.mem.indexOf(u8, html2, "data-role=\"tablist\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html2, "role=\"tablist\" aria-label=\"Tabs\"><button") != null);
    try std.testing.expect(std.mem.indexOf(u8, html2, "role=\"tab\" aria-selected=\"true\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html2, "data-role=\"button\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html2, "aria-pressed=\"true\">Pin</button>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html2, ">Run</button>") != null);

    // Toggling button 107 to unchecked preserves aria-pressed="false" while command button 108 omits aria-pressed.
    var unpin_cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.invoke_node), .seq = 10 },
        .payload = .{ .invoke_node = .{
            .node_id = 107,
            .action = @backingInt(protocol.ActionKind.toggle),
        } },
    };
    unpin_cmd.finalize();
    _ = try comp.dispatch(&unpin_cmd);
    var w3 = std.Io.Writer.fixed(&html_buf);
    try comp.writeSemanticHtml(&w3, "Burin Web Studio");
    const html3 = w3.buffered();
    try std.testing.expect(std.mem.indexOf(u8, html3, "aria-pressed=\"false\">Pin</button>") != null);
    const run_open_idx = std.mem.indexOf(u8, html3, "<button data-node-id=\"108\"") orelse return error.TestUnexpectedResult;
    const run_close_rel = std.mem.indexOfScalar(u8, html3[run_open_idx..], '>') orelse return error.TestUnexpectedResult;
    const run_open_tag = html3[run_open_idx .. run_open_idx + run_close_rel + 1];
    try std.testing.expect(std.mem.indexOf(u8, run_open_tag, "aria-pressed") == null);

    // Non-focusable tab must emit tabindex="-1" in SSR while keeping aria-selected independent.
    if (comp.kernel.arena.findIndexById(106)) |idx106| {
        comp.kernel.arena.nodes[idx106].style.focusable = false;
        var w_tab = std.Io.Writer.fixed(&html_buf);
        try comp.writeSemanticHtml(&w_tab, "Burin Web Studio");
        const tab_html = w_tab.buffered();
        const tab_open_idx = std.mem.indexOf(u8, tab_html, "<button data-node-id=\"106\"") orelse return error.TestUnexpectedResult;
        const tab_close_rel = std.mem.indexOfScalar(u8, tab_html[tab_open_idx..], '>') orelse return error.TestUnexpectedResult;
        const tab_open_tag = tab_html[tab_open_idx .. tab_open_idx + tab_close_rel + 1];
        try std.testing.expect(std.mem.indexOf(u8, tab_open_tag, "tabindex=\"-1\"") != null);
        comp.kernel.arena.nodes[idx106].style.focusable = true;
    }

    // Semantic JSON snapshot must expose toggled=true on unpressed toggle buttons and toggled=false on command buttons.
    var jbuf: [8192]u8 = undefined;
    var jw = std.Io.Writer.fixed(&jbuf);
    try comp.writeSemanticJson(&jw);
    const jstr = jw.buffered();
    try std.testing.expect(std.mem.indexOf(u8, jstr, "\"label\":\"Pin\",\"focusable\":true,\"checked\":false,\"toggled\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, jstr, "\"label\":\"Run\",\"focusable\":true,\"checked\":false,\"toggled\":false") != null);

    // Live .insert_node patch after upserting an unpressed toggle button must set FLAG_TOGGLED and clear FLAG_CHECKED.
    comp.dom_patches.clear();
    var refresh_unpinned = makeUpsertSwitch(11, 107, 100, "Pin");
    refresh_unpinned.payload.upsert_node.role = @backingInt(layout.Role.button);
    refresh_unpinned.finalize();
    _ = try comp.dispatch(&refresh_unpinned);
    var found_live_toggled = false;
    while (comp.dom_patches.pop()) |p| {
        if (p.op == @backingInt(dom_patch.PatchOp.insert_node) and p.node_id == 107) {
            try std.testing.expect((p.flags & dom_patch.DomPatch.FLAG_TOGGLED) != 0);
            try std.testing.expect((p.flags & dom_patch.DomPatch.FLAG_CHECKED) == 0);
            found_live_toggled = true;
        }
    }
    try std.testing.expect(found_live_toggled);

    // stateHash64() must distinguish an unpressed toggle button (toggled=true, checked=false)
    // from an ordinary command button (toggled=false, checked=false).
    const hash_with_toggled = comp.stateHash64();
    if (comp.kernel.arena.findIndexById(107)) |idx107| {
        comp.kernel.arena.nodes[idx107].style.toggled = false;
    }
    try std.testing.expect(comp.stateHash64() != hash_with_toggled);
}

test "etch web hardening: replay preserves route/href, subtree removal prunes hrefs, 47-byte set_value persists, leaf roles reject children, and sibling order hashes" {
    var comp: EtchCompositor = undefined;
    comp.initInPlace(800, 600);

    var create_surf: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.create_surface), .seq = 1 },
        .payload = .{ .create_surface = .{
            .surface_id = 1,
            .root_node_id = 100,
            .z_layer = 1,
            .flags = SURFACE_FLAG_VISIBLE | SURFACE_FLAG_FOCUSED,
            .bounds = .{ 0, 0, 800, 600 },
        } },
    };
    create_surf.finalize();
    _ = try comp.dispatch(&create_surf);

    var box_cmd = makeUpsertSwitch(2, 101, 100, "Box");
    box_cmd.payload.upsert_node.role = @backingInt(layout.Role.panel);
    box_cmd.finalize();
    _ = try comp.dispatch(&box_cmd);

    var link_cmd = makeUpsertSwitch(3, 102, 101, "ChildLink");
    link_cmd.payload.upsert_node.role = @backingInt(layout.Role.link);
    link_cmd.finalize();
    _ = try comp.dispatch(&link_cmd);
    try comp.setNodeHref(102, "/docs/child");

    var inp_cmd = makeUpsertSwitch(4, 103, 100, "init");
    inp_cmd.payload.upsert_node.role = @backingInt(layout.Role.input);
    inp_cmd.finalize();
    _ = try comp.dispatch(&inp_cmd);

    // Reject children under .input node 103.
    comp.outbox.clear();
    const bad_child = makeUpsertSwitch(5, 199, 103, "bad");
    _ = try comp.dispatch(&bad_child);
    const bad_resp = comp.popResponse() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.err), bad_resp.header.kind);
    try std.testing.expect(comp.kernel.arena.findIndexById(199) == null);
    comp.outbox.clear();

    try comp.navigate("/telemetry", false);

    // Update input value with a 47-byte string (> 32 bytes) via .set_value and verify full persistence.
    const long_val = "https://example.com/telemetry/live-stream-47byt";
    try std.testing.expectEqual(@as(usize, 47), long_val.len);
    var val_txt: [63]u8 = @splat(0);
    @memcpy(val_txt[0..long_val.len], long_val);
    var set_val_cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.invoke_node), .seq = 6 },
        .payload = .{ .invoke_node = .{
            .node_id = 103,
            .action = @backingInt(protocol.ActionKind.set_value),
            .text_len = @intCast(long_val.len),
            .text = val_txt,
        } },
    };
    set_val_cmd.finalize();
    _ = try comp.dispatch(&set_val_cmd);
    const aev = comp.popResponse() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(long_val, aev.payload.action_event.text[0..aev.payload.action_event.text_len]);
    comp.outbox.clear();

    const live_hash = comp.stateHash64();
    const replayed_hash = try comp.seekToCommand(comp.history_len);
    try std.testing.expectEqual(live_hash, replayed_hash);
    try std.testing.expectEqualStrings("/telemetry", comp.route.pathSlice());
    try std.testing.expectEqualStrings("/docs/child", comp.hrefs.get(102).?);

    var html_buf: [8192]u8 = undefined;
    var w = std.Io.Writer.fixed(&html_buf);
    try comp.writeSemanticHtmlWithOptions(&w, .{
        .title = "Test",
        .hydration_script_src = "./burin_dom.mjs",
    });
    const html = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, html, long_val) != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<script type=\"module\" src=\"./burin_dom.mjs\"></script>") != null);

    // Subtree removal of parent 101 must prune descendant 102's href.
    var rm_cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.remove_node), .seq = 7 },
        .payload = .{ .remove_node = .{ .node_id = 101 } },
    };
    rm_cmd.finalize();
    _ = try comp.dispatch(&rm_cmd);
    try std.testing.expect(comp.hrefs.get(102) == null);

    // reset_tree preserves queued route transitions across markResync.
    comp.dom_patches.clear();
    try comp.navigate("/docs", false);
    try comp.navigate("/reference", true);
    var rst_cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.reset_tree), .seq = 8 },
        .payload = .{ .raw = @splat(0) },
    };
    rst_cmd.finalize();
    _ = try comp.dispatch(&rst_cmd);
    var rwire: [512]u8 = @splat(0);
    const rdrained = comp.dom_patches.drainBytes(&rwire);
    try std.testing.expectEqual(@as(usize, 384), rdrained);
    const p0 = std.mem.bytesToValue(dom_patch.DomPatch, rwire[0..128]);
    const p1 = std.mem.bytesToValue(dom_patch.DomPatch, rwire[128..256]);
    const p2 = std.mem.bytesToValue(dom_patch.DomPatch, rwire[256..384]);
    try std.testing.expectEqual(@backingInt(dom_patch.PatchOp.push_route), p0.op);
    try std.testing.expectEqualStrings("/docs", p0.textSlice());
    try std.testing.expectEqual(@backingInt(dom_patch.PatchOp.replace_route), p1.op);
    try std.testing.expectEqualStrings("/reference", p1.textSlice());
    try std.testing.expectEqual(@backingInt(dom_patch.PatchOp.resync), p2.op);

    // Slot-order independence for stateHash64 hrefs + sibling-order sensitivity.
    var link_201 = makeUpsertSwitch(10, 201, 100, "A");
    link_201.payload.upsert_node.role = @backingInt(layout.Role.link);
    link_201.finalize();
    var link_202 = makeUpsertSwitch(11, 202, 100, "B");
    link_202.payload.upsert_node.role = @backingInt(layout.Role.link);
    link_202.finalize();

    var comp_a: EtchCompositor = undefined;
    comp_a.initInPlace(800, 600);
    _ = try comp_a.dispatch(&create_surf);
    _ = try comp_a.dispatch(&link_201);
    _ = try comp_a.dispatch(&link_202);
    try comp_a.setNodeHref(201, "/a");
    try comp_a.setNodeHref(202, "/b");

    var comp_b: EtchCompositor = undefined;
    comp_b.initInPlace(800, 600);
    _ = try comp_b.dispatch(&create_surf);
    _ = try comp_b.dispatch(&link_201);
    _ = try comp_b.dispatch(&link_202);
    try comp_b.setNodeHref(202, "/b");
    try comp_b.setNodeHref(201, "/a");
    try std.testing.expectEqual(comp_a.stateHash64(), comp_b.stateHash64());

    // Client geometry spring (set_spring_target on pos_x) survives subsequent layout sync and emits set_rect on commit_frame.
    var spring_cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.set_spring_target), .seq = 20 },
        .payload = .{ .spring_target = .{
            .node_id = 201,
            .field = @backingInt(protocol.SpringField.pos_x),
            .target = 240.0,
            .duration_s = 0.15,
            .bounce = 0.0,
        } },
    };
    spring_cmd.finalize();
    _ = try comp_a.dispatch(&spring_cmd);
    // Trigger a layout sync via toggle on sibling or adding a node; node 201's spring target must remain 240.0.
    var link_203 = makeUpsertSwitch(21, 203, 100, "C");
    _ = try comp_a.dispatch(&link_203);
    const idx_201 = comp_a.kernel.arena.findIndexById(201).?;
    try std.testing.expectEqual(@as(f32, 240.0), comp_a.kernel.arena.nodes[idx_201].anim_x.target);
    comp_a.dom_patches.clear();
    var step_cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.commit_frame), .seq = 22 },
        .payload = .{ .commit = .{ .dt_ns = 50_000_000 } },
    };
    step_cmd.finalize();
    _ = try comp_a.dispatch(&step_cmd);
    try std.testing.expect(comp_a.dom_patches.len() >= 1);
}

test "surface root replacement retires previous root subtree and leaves zero orphans on destroy_surface" {
    const gpa = std.testing.allocator;
    const comp = try gpa.create(EtchCompositor);
    defer gpa.destroy(comp);
    comp.initInPlace(400, 300);

    var c1 = makeCreateSurface(1, 1, 10, "first");
    c1.payload.create_surface.bounds = .{ 0, 0, 100, 100 };
    c1.finalize();
    _ = try comp.dispatch(&c1);
    try std.testing.expect(comp.kernel.arena.findIndexById(10) != null);

    var c2 = makeCreateSurface(2, 1, 20, "second");
    c2.payload.create_surface.bounds = .{ 0, 0, 100, 100 };
    c2.finalize();
    _ = try comp.dispatch(&c2);
    // Old root 10 must be retired immediately when surface 1 switches its root to 20.
    try std.testing.expectEqual(@as(?u32, null), comp.kernel.arena.findIndexById(10));
    try std.testing.expect(comp.kernel.arena.findIndexById(20) != null);
    try std.testing.expectEqual(@as(?u32, 20), comp.kernel.arena.hitTest(2.0, 2.0));

    var c3: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.destroy_surface), .seq = 3 },
        .payload = .{ .destroy_surface = .{ .surface_id = 1 } },
    };
    c3.finalize();
    _ = try comp.dispatch(&c3);

    try std.testing.expectEqual(@as(u32, 0), comp.surface_count);
    try std.testing.expectEqual(@as(?u32, null), comp.kernel.arena.findIndexById(10));
    try std.testing.expectEqual(@as(?u32, null), comp.kernel.arena.findIndexById(20));
    try std.testing.expect(comp.kernel.arena.hitTest(2.0, 2.0) != @as(?u32, 100));
    try std.testing.expect(comp.kernel.arena.hitTest(2.0, 2.0) != @as(?u32, 200));
}

test "surface root replacement handles descendant promotion, full-arena slot reuse, focus preservation, and invalid UTF-8 JSON" {
    const gpa = std.testing.allocator;
    const comp = try gpa.create(EtchCompositor);
    defer gpa.destroy(comp);
    comp.initInPlace(400, 300);

    // 1. Descendant promotion emits insert_node for the promoted root BEFORE remove_node for the retired root.
    var s1 = makeCreateSurface(1, 1, 10, "s1");
    _ = try comp.dispatch(&s1);
    var n11 = makeUpsertSwitch(2, 11, 10, "child");
    _ = try comp.dispatch(&n11);
    var n12 = makeUpsertSwitch(3, 12, 11, "grand");
    _ = try comp.dispatch(&n12);
    comp.dom_patches.clear();

    var s1_promote = makeCreateSurface(4, 1, 11, "s1");
    _ = try comp.dispatch(&s1_promote);
    try std.testing.expectEqual(@as(?u32, null), comp.kernel.arena.findIndexById(10));
    try std.testing.expect(comp.kernel.arena.findIndexById(11) != null);
    try std.testing.expect(comp.kernel.arena.findIndexById(12) != null);

    var pbuf: [8 * @sizeOf(dom_patch.DomPatch)]u8 = @splat(0);
    const plen = comp.dom_patches.drainBytes(&pbuf);
    const pcount = plen / @sizeOf(dom_patch.DomPatch);
    try std.testing.expect(pcount >= 2);
    const p0 = std.mem.bytesToValue(dom_patch.DomPatch, pbuf[0..@sizeOf(dom_patch.DomPatch)]);
    const p1 = std.mem.bytesToValue(dom_patch.DomPatch, pbuf[@sizeOf(dom_patch.DomPatch) .. 2 * @sizeOf(dom_patch.DomPatch)]);
    try std.testing.expectEqual(@backingInt(dom_patch.PatchOp.insert_node), p0.op);
    try std.testing.expectEqual(@as(u32, 11), p0.node_id);
    try std.testing.expectEqual(@backingInt(dom_patch.PatchOp.remove_node), p1.op);
    try std.testing.expectEqual(@as(u32, 10), p1.node_id);

    // 2. Replacing an unfocused surface does not steal focused_node from the focused surface.
    var s2 = makeCreateSurface(5, 2, 200, "s2");
    s2.payload.create_surface.flags = SURFACE_FLAG_FOCUSED;
    s2.finalize();
    _ = try comp.dispatch(&s2);
    try std.testing.expectEqual(@as(u32, 2), comp.focused_surface);
    comp.focused_node = 12;
    var s1_replace = makeCreateSurface(6, 1, 30, "s1");
    _ = try comp.dispatch(&s1_replace);
    try std.testing.expectEqual(@as(u32, 2), comp.focused_surface);
    try std.testing.expectEqual(@as(u32, 200), comp.focused_node);

    // 3. writeSemanticJson replaces malformed UTF-8 sequences with U+FFFD.
    var bad_surface = makeCreateSurface(7, 1, 30, "ok");
    bad_surface.payload.create_surface.title = @splat(0);
    bad_surface.payload.create_surface.title[0] = 'A';
    bad_surface.payload.create_surface.title[1] = 0xFF;
    bad_surface.payload.create_surface.title[2] = 0xE2;
    bad_surface.payload.create_surface.title[3] = 0x82;
    bad_surface.payload.create_surface.title[4] = 'B';
    bad_surface.payload.create_surface.title_len = 5;
    bad_surface.finalize();
    _ = try comp.dispatch(&bad_surface);

    var jbuf: [4096]u8 = undefined;
    var jw = std.Io.Writer.fixed(&jbuf);
    try comp.writeSemanticJson(&jw);
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, jw.buffered(), .{});
    defer parsed.deinit();
    try std.testing.expect(std.mem.indexOf(u8, jw.buffered(), "\\ufffd") != null);

    // 4. Full arena root replacement retires the old subtree first so freed slots are reused.
    comp.initInPlace(400, 300);
    var s_full = makeCreateSurface(10, 1, 10, "full");
    _ = try comp.dispatch(&s_full);
    var next_id: u32 = 11;
    while (comp.kernel.arena.node_count < layout.MAX_NODES) : (next_id += 1) {
        var child = makeUpsertSwitch(next_id, next_id, 10, "fill");
        _ = try comp.dispatch(&child);
        while (comp.popResponse()) |_| {}
    }
    try std.testing.expectEqual(@as(u32, layout.MAX_NODES), comp.kernel.arena.node_count);

    var s_freed = makeCreateSurface(2000, 1, 9000, "freed");
    _ = try comp.dispatch(&s_freed);
    while (comp.popResponse()) |resp| {
        try std.testing.expect((try resp.verify()) != .err);
    }
    try std.testing.expect(comp.kernel.arena.findIndexById(9000) != null);
    try std.testing.expectEqual(@as(u32, 2), comp.kernel.arena.node_count);
}
