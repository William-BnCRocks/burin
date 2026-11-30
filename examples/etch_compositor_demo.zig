const std = @import("std");
const Io = std.Io;
const burin = @import("burin");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;

    var stdout_buf: [4096]u8 = undefined;
    var stdout_fw: Io.File.Writer = .init(.stdout(), io, &stdout_buf);
    const out = &stdout_fw.interface;

    const comp = try arena.create(burin.etch.EtchCompositor);
    comp.initInPlace(1440, 900);
    var session = burin.transport.EtchSession.init(comp);

    // 1. Build a multi-surface Etch v1 command stream:
    //    - Surface 10: native Etch workspace with a semantic switch control
    //    - Surface 20: embedded external app surface (e.g. WebView / Electron texture handle)
    var title_ws: [31]u8 = @splat(0);
    @memcpy(title_ws[0..9], "workspace");
    var title_web: [31]u8 = @splat(0);
    @memcpy(title_web[0..8], "embedded");

    const cmds = [_]burin.protocol.Command{
        makeCmd(.create_surface, 1, .{ .create_surface = .{
            .surface_id = 10,
            .root_node_id = 100,
            .bounds = .{ 24, 24, 660, 852 },
            .title_len = 9,
            .title = title_ws,
        } }),
        makeCmd(.upsert_node, 2, .{ .upsert_node = .{
            .node_id = 101,
            .parent_id = 100,
            .width = 120,
            .height = 36,
            .pos_x = 16,
            .pos_y = 16,
            .padding = 8,
            .gap = 6,
            .radius = 10,
            .border_width = 1,
            .shadow_blur = 4,
            .shadow_offset_y = 2,
            .fill_rgba = .{ 0.16, 0.48, 0.92, 1.0 },
            .border_rgba = .{ 0.30, 0.62, 1.0, 1.0 },
            .shadow_rgba = .{ 0, 0, 0, 0.35 },
            .dir = @intFromEnum(burin.layout.LayoutDir.row),
            .align_items = @intFromEnum(burin.layout.Align.center),
            .position_mode = @intFromEnum(burin.layout.PositionMode.relative),
            .role = @intFromEnum(burin.layout.Role.switch_ctrl),
            .flags = burin.protocol.Command.FLAG_FOCUSABLE,
            .label_len = 6,
            .label = "deploy\x00".*,
        } }),
        makeCmd(.create_surface, 3, .{ .create_surface = .{
            .surface_id = 20,
            .root_node_id = 200,
            .bounds = .{ 708, 24, 708, 852 },
            .title_len = 8,
            .title = title_web,
        } }),
        makeCmd(.attach_external_surface, 4, .{ .attach_external_surface = .{
            .surface_id = 20,
            .kind = @intFromEnum(burin.protocol.SurfaceKind.external_texture),
            .external_handle = 0xE7C4_0020_BEEF,
            .external_pid = 8420,
            .tex_width = 1416,
            .tex_height = 1704,
        } }),
        makeCmd(.commit_frame, 5, .{ .commit = .{ .dt_ns = 16_666_667 } }),
        // Agent queries semantic switch nodes on surface 10 and invokes toggle directly.
        makeCmd(.query_tree, 6, .{ .query_tree = .{
            .surface_id = 10,
            .role_filter = @intFromEnum(burin.layout.Role.switch_ctrl),
        } }),
        makeCmd(.invoke_node, 7, .{ .invoke_node = .{
            .node_id = 101,
            .action = @intFromEnum(burin.protocol.ActionKind.toggle),
        } }),
        // Forward a global pointer click at (758, 94) to embedded surface 20 -> local (50, 70).
        makeCmd(.forward_input, 8, .{ .forward_input = .{
            .surface_id = 20,
            .input_kind = @intFromEnum(burin.protocol.InputKind.pointer_down),
            .button_or_mods = 1,
            .x = 758.0,
            .y = 94.0,
        } }),
    };

    // 2. Serialize all commands and stream in fragmented 23-byte TCP-style chunks.
    var wire_in: [cmds.len * 128]u8 = undefined;
    for (cmds, 0..) |c, i| {
        const b = c.toBytes();
        @memcpy(wire_in[i * 128 ..][0..128], &b);
    }

    var off: usize = 0;
    var dispatched: u32 = 0;
    while (off < wire_in.len) {
        const end = @min(off + 23, wire_in.len);
        dispatched += try session.feedBytes(wire_in[off..end]);
        off = end;
    }

    var wire_out: [4096]u8 = undefined;
    const resp_bytes = session.drainResponseBytes(&wire_out);
    const live_hash = comp.stateHash64();

    // 3. Rewind to command 5 (before toggle), then fast-forward back to full history.
    const rewind_hash = try comp.seekToCommand(5);
    const replay_hash = try comp.seekToCommand(comp.history_len);
    if (replay_hash != live_hash) return error.ReplayHashMismatch;

    try out.print(
        "Burin Etch v1 compositor demo\n" ++
            "  commands_streamed={d} wire_in_bytes={d} response_frames={d}\n" ++
            "  surfaces={d} history_len={d}\n" ++
            "  hash_live=0x{x:0>16} hash_rewind_5=0x{x:0>16} hash_replay=0x{x:0>16} parity={}\n",
        .{
            dispatched,
            wire_in.len,
            resp_bytes.len / 128,
            comp.surface_count,
            comp.history_len,
            live_hash,
            rewind_hash,
            replay_hash,
            replay_hash == live_hash,
        },
    );

    try out.writeAll("  semantic_json=");
    try comp.writeSemanticJson(out);
    try out.writeByte('\n');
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
