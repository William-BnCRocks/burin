const std = @import("std");
const Io = std.Io;
const burin = @import("burin");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;

    var stdout_buf: [2048]u8 = undefined;
    var stdout_fw: Io.File.Writer = .init(.stdout(), io, &stdout_buf);
    const out = &stdout_fw.interface;

    const width: u32 = 240;
    const height: u32 = 160;
    const k_live = try arena.create(burin.kernel.Kernel);
    const k_replay = try arena.create(burin.kernel.Kernel);
    const log = try arena.create(burin.transport.CommandLog);
    const log_decoded = try arena.create(burin.transport.CommandLog);
    const upload = try arena.create(burin.gpu.FrameUpload);

    k_live.initInPlace(width, height);
    log.reset();

    const dark = burin.theme.resolve(true);

    const seq_cmds = [_]burin.protocol.Command{
        makeCmd(.set_viewport, 1, .{ .viewport = .{ .width = width, .height = height, .scale_factor = 1.0 } }),
        makeCmd(.upsert_node, 2, .{ .upsert_node = .{
            .node_id = 1,
            .parent_id = 0,
            .width = 0,
            .height = 0,
            .pos_x = 0,
            .pos_y = 0,
            .padding = 14,
            .gap = 10,
            .radius = 0,
            .border_width = 0,
            .shadow_blur = 0,
            .shadow_offset_y = 0,
            .fill_rgba = dark.bg,
            .border_rgba = .{ 0, 0, 0, 0 },
            .shadow_rgba = .{ 0, 0, 0, 0 },
            .dir = @intFromEnum(burin.layout.LayoutDir.column),
            .align_items = @intFromEnum(burin.layout.Align.center),
            .position_mode = @intFromEnum(burin.layout.PositionMode.relative),
            .role = @intFromEnum(burin.layout.Role.container),
            .flags = burin.protocol.Command.FLAG_FILL_W | burin.protocol.Command.FLAG_FILL_H | burin.protocol.Command.FLAG_JUSTIFY_CENTER,
            .label_len = 4,
            .label = "root\x00\x00\x00".*,
        } }),
        makeCmd(.upsert_node, 3, .{ .upsert_node = .{
            .node_id = 2,
            .parent_id = 1,
            .width = 140,
            .height = 64,
            .pos_x = 0,
            .pos_y = 0,
            .padding = 8,
            .gap = 6,
            .radius = 16,
            .border_width = 1.5,
            .shadow_blur = 8,
            .shadow_offset_y = 3,
            .fill_rgba = dark.accent,
            .border_rgba = dark.border,
            .shadow_rgba = dark.shadow,
            .dir = @intFromEnum(burin.layout.LayoutDir.row),
            .align_items = @intFromEnum(burin.layout.Align.center),
            .position_mode = @intFromEnum(burin.layout.PositionMode.relative),
            .role = @intFromEnum(burin.layout.Role.button),
            .flags = burin.protocol.Command.FLAG_FOCUSABLE,
            .label_len = 6,
            .label = "replay\x00".*,
        } }),
        makeCmd(.commit_frame, 4, .{ .commit = .{ .dt_ns = 8_333_333 } }),
        makeCmd(.set_spring_target, 5, .{ .spring_target = .{
            .node_id = 2,
            .field = @intFromEnum(burin.protocol.SpringField.width),
            .target = 188.0,
            .duration_s = 0.25,
            .bounce = 0.20,
        } }),
        makeCmd(.commit_frame, 6, .{ .commit = .{ .dt_ns = 16_666_666 } }),
        makeCmd(.commit_frame, 7, .{ .commit = .{ .dt_ns = 16_666_666 } }),
        makeCmd(.commit_frame, 8, .{ .commit = .{ .dt_ns = 16_666_666 } }),
    };

    for (seq_cmds) |c| {
        try log.record(c);
        try k_live.ingest(&c);
    }

    const wire_buf = try arena.alloc(u8, seq_cmds.len * 128);
    const wire_bytes = try log.encodeStream(wire_buf);

    _ = try log_decoded.decodeStream(wire_bytes);
    k_replay.initInPlace(width, height);
    for (log_decoded.slice()) |*cmd| {
        try k_replay.ingest(cmd);
    }

    const pix_live = try arena.alloc(u8, @as(usize, width) * @as(usize, height) * 4);
    const pix_replay = try arena.alloc(u8, @as(usize, width) * @as(usize, height) * 4);
    var fb_live = burin.cpu_raster.Framebuffer.init(width, height, pix_live);
    var fb_replay = burin.cpu_raster.Framebuffer.init(width, height, pix_replay);

    var oracle: burin.gpu.CpuOracleBackend = .{};
    const backend = oracle.backend();

    upload.reset(width, height, dark.bg, k_live.frame_index);
    try upload.pushInstances(k_live.drawList());
    backend.submit(upload, null, &fb_live);

    upload.reset(width, height, dark.bg, k_replay.frame_index);
    try upload.pushInstances(k_replay.drawList());
    backend.submit(upload, null, &fb_replay);

    const report = burin.parity.compareFramebuffers(&fb_live, &fb_replay, 0, 0.0);
    if (!report.passed) return error.ReplayParityFailed;

    try out.print(
        "Burin binary wire replay verified\n" ++
            "  wire_bytes={d} commands={d} hash=0x{x:0>16}\n" ++
            "  parity: total_pixels={d} mismatched={d} max_delta={d} passed={}\n",
        .{
            wire_bytes.len,
            log_decoded.count,
            fb_live.hash64(),
            report.total_pixels,
            report.mismatched_pixels,
            report.max_channel_delta,
            report.passed,
        },
    );
    try out.flush();
}

fn makeCmd(op: burin.protocol.Opcode, seq: u32, payload: burin.protocol.Payload) burin.protocol.Command {
    var c: burin.protocol.Command = .{
        .header = .{
            .opcode = @intFromEnum(op),
            .seq = seq,
        },
        .payload = payload,
    };
    c.finalize();
    return c;
}
