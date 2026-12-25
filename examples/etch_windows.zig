//! Native, in-process Etch host. Run with zig build etch-windows -Dsluice=false -j2.
//! EtchPumpServer refuses live sockets on Windows: its loopback check is POSIX-only.
//! Keep packet delivery on Burin's portable hub/fanout and v2 bridge instead.
const std = @import("std");
const burin = @import("burin");
const bridge = burin.etch_v2_bridge;
const transport = burin.transport;

pub fn main(init: std.process.Init) !void {
    // Keep the compositor, hub queues and retained snapshots off the Windows stack.
    const arena = init.arena.allocator();
    const compositor = try arena.create(burin.etch.EtchCompositor);
    compositor.initInPlace(2, 2);
    const hub = try arena.create(transport.EtchHub);
    hub.* = transport.EtchHub.init(compositor);

    const producer = try arena.create(bridge.MobileReviewBridge);
    const consumer = try arena.create(bridge.MobileReviewBridge);
    try producer.initInPlace(7, .{ .platform = .desktop });
    try consumer.initInPlace(7, .{ .platform = .desktop });

    // Only the local viewer participates. The host serializes both directions.
    var storage: [256]u8 = undefined;
    var channel = try transport.EtchFanout.init(hub, &producer.surface, &storage);
    const viewer = try hub.connect();
    defer transport.disconnectWithFanouts(hub, viewer, &.{&channel});
    try channel.subscribe(viewer);

    producer.publishSemantic(&.{
        .init(42, "Open", .uiButton(), true, .{ 1, 0, 1, 2 }),
        .init(43, "Close", .uiButton(), true, .{ 0, 0, 1, 2 }),
    });
    const pixels = [_]u8{
        255, 0, 0,   255, 0,   255, 0,   255,
        0,   0, 255, 255, 255, 255, 255, 255,
    };
    var packet: [256]u8 = undefined;
    const media_header: bridge.MediaFramePayloadHeader = .{
        .width = 2,
        .height = 2,
        .stride_bytes = 8,
    };
    try channel.publish(try producer.encodeMediaFramePacket(media_header, &pixels, true, &packet));

    var received: [256]u8 = undefined;
    const delivery = try channel.readLatest(viewer, &received) orelse return error.MissingFrame;
    const frame = try consumer.ingestPacket(delivery.bytes);
    if (frame.kind != .media_frame_accepted) return error.FrameRejected;
    const media = frame.media_header orelse return error.MissingMediaHeader;
    const offset = @sizeOf(burin.etch_v2.MultiplexHeader) + bridge.MEDIA_HEADER_BYTES;
    if (media.codec != .rgba8 or media.width != 2 or media.height != 2 or
        media.stride_bytes != 8 or !std.mem.eql(u8, delivery.bytes[offset..], &pixels))
        return error.FrameMismatch;

    // Send reliable input against the displayed snapshot, even after a redraw.
    producer.publishSemantic(&.{
        .init(42, "Open", .uiButton(), true, .{ 0, 0, 1, 2 }),
        .init(43, "Close", .uiButton(), true, .{ 1, 0, 1, 2 }),
    });
    try channel.publish(try producer.encodeMediaFramePacket(media_header, &pixels, true, &packet));
    const input = try consumer.encodeSemanticActionPacket(frame.header.frame, .{
        .action_kind = .invoke,
        .flags = bridge.WireSemanticAction.FLAG_SPATIAL,
        .x = 1.5,
        .y = 1,
    }, &packet);
    const reply = try producer.ingestPacket(input);
    if (reply.kind != .semantic_action_resolved) return error.InputRejected;
    const action = reply.action_outcome orelse return error.MissingAction;
    if (action.status != .accepted or action.resolved_node_id != 42) return error.WrongTarget;
}
