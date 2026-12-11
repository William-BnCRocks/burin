const std = @import("std");
const burin = @import("burin");
const core_io = @import("core_io");
const realtime = @import("realtime");

pub const InteropResult = struct {
    etv2_packet_bytes: usize,
    ws_frame_bytes: usize,
    media_frames_accepted: u64,
    compositor_state_hash: u64,
    simnet_delivered: u64,
};

pub fn runBurinSluiceInterop(alloc: std.mem.Allocator) !InteropResult {
    const sender = try alloc.create(burin.etch_v2_bridge.MobileReviewBridge);
    defer alloc.destroy(sender);
    const receiver = try alloc.create(burin.etch_v2_bridge.MobileReviewBridge);
    defer alloc.destroy(receiver);

    const caps: burin.etch_v2_bridge.WireDeviceCaps = .{
        .platform = .ios,
        .width_dp = 390,
        .height_dp = 844,
        .dpr_x100 = 200,
    };
    try sender.initInPlace(11, caps);
    try receiver.initInPlace(11, caps);

    var frame_pixels: [4 * 4 * 4]u8 = @splat(0x5A);
    frame_pixels[0] = 0x12;
    frame_pixels[63] = 0xFE;

    var pkt_buf: [512]u8 = undefined;
    const hdr: burin.etch_v2_bridge.MediaFramePayloadHeader = .{
        .codec = .rgba8,
        .flags = burin.etch_v2_bridge.MediaFramePayloadHeader.FLAG_KEYFRAME,
        .width = 4,
        .height = 4,
        .stride_bytes = 16,
        .dpr_x100 = 200,
        .timestamp_ms = 16,
    };
    const encoded = try sender.encodeMediaFramePacket(hdr, &frame_pixels, true, &pkt_buf);

    var ws_buf: [600]u8 = undefined;
    const ws_frame = try realtime.encodeServerFrame(.binary, true, encoded, &ws_buf);

    var sim = core_io.SimNet(8).init(0xB041_5101, .{
        .drop_pct = 0,
        .min_delay_ns = 1_000_000,
        .max_jitter_ns = 0,
    });
    const addr_sender: core_io.Address = .{ .ip_v4 = .{ 127, 0, 0, 1 }, .port = 9101 };
    const addr_receiver: core_io.Address = .{ .ip_v4 = .{ 127, 0, 0, 1 }, .port = 9102 };
    try sim.send(addr_sender, addr_receiver, ws_frame);
    sim.advanceClock(1_000_000);

    var rx_buf: [600]u8 = undefined;
    const recv_pkt = sim.recvFor(addr_receiver, &rx_buf) orelse return error.MissingSimNetPacket;
    const raw_ws = rx_buf[0..recv_pkt.len];
    const ws_hdr = try realtime.parseFrameHeader(raw_ws, false);
    if (ws_hdr.opcode != .binary or !ws_hdr.fin) return error.UnexpectedWsFrame;

    const payload_start: usize = ws_hdr.header_len;
    const payload_end: usize = payload_start + @as(usize, @intCast(ws_hdr.payload_len));
    if (payload_end > raw_ws.len) return error.TruncatedWsFrame;
    const outcome = try receiver.ingestPacket(raw_ws[payload_start..payload_end]);
    if (outcome.kind != .media_frame_accepted) return error.UnexpectedBridgeOutcome;
    sender.assertInvariants();
    receiver.assertInvariants();

    const compositor = try alloc.create(burin.etch.EtchCompositor);
    defer alloc.destroy(compositor);
    compositor.initInPlace(320, 240);

    var upsert: burin.protocol.Command = std.mem.zeroes(burin.protocol.Command);
    upsert.header.opcode = @backingInt(burin.protocol.Opcode.upsert_node);
    upsert.header.seq = 1;
    upsert.payload.upsert_node.node_id = 1;
    upsert.payload.upsert_node.parent_id = burin.layout.ROOT_PARENT_ID;
    upsert.payload.upsert_node.width = 320;
    upsert.payload.upsert_node.height = 240;
    upsert.payload.upsert_node.fill_rgba = .{ 0.1, 0.2, 0.3, 1.0 };
    upsert.finalize();
    const wire_cmd = upsert.toBytes();
    _ = try compositor.dispatchBytes(&wire_cmd);
    compositor.assertInvariants();

    return .{
        .etv2_packet_bytes = encoded.len,
        .ws_frame_bytes = ws_frame.len,
        .media_frames_accepted = receiver.stats.media_frames_accepted,
        .compositor_state_hash = compositor.stateHash64(),
        .simnet_delivered = sim.packets_delivered,
    };
}

pub fn main(init: std.process.Init) !void {
    const res = try runBurinSluiceInterop(init.gpa);
    std.debug.print(
        "[burin-sluice-smoke] PASS etv2_bytes={d} ws_bytes={d} media_rx={d} hash=0x{x} simnet={d}\n",
        .{
            res.etv2_packet_bytes,
            res.ws_frame_bytes,
            res.media_frames_accepted,
            res.compositor_state_hash,
            res.simnet_delivered,
        },
    );
}

test "burin and sluice pinned together pass ETV2 WebSocket SimNet interop" {
    const res = try runBurinSluiceInterop(std.testing.allocator);
    try std.testing.expect(res.etv2_packet_bytes > 64);
    try std.testing.expect(res.ws_frame_bytes > res.etv2_packet_bytes);
    try std.testing.expectEqual(@as(u64, 1), res.media_frames_accepted);
    try std.testing.expectEqual(@as(u64, 1), res.simnet_delivered);
    try std.testing.expect(res.compositor_state_hash != 0);
}
