const std = @import("std");
const Io = std.Io;
const burin = @import("burin");

pub fn main(init: std.process.Init) !void {
    const arena: std.mem.Allocator = init.arena.allocator();
    const io = init.io;

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file_writer: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const out = &stdout_file_writer.interface;

    // Allocate kernel and framebuffer once at startup; zero allocations during frame loop.
    const width: u32 = 320;
    const height: u32 = 200;
    const k = try arena.create(burin.kernel.Kernel);
    k.initInPlace(width, height);

    const pixels = try arena.alloc(u8, @as(usize, width) * @as(usize, height) * 4);
    var fb = burin.cpu_raster.Framebuffer.init(width, height, pixels);

    const dark = burin.theme.resolve(true);

    // Build a theme-styled card + toggle switch scene over the 128-byte wire protocol.
    var ring: burin.protocol.CommandRing(16) = .{};

    var cmds = [_]burin.protocol.Command{
        makeNodeCmd(1, 0, .{
            .dir = .column,
            .align_items = .center,
            .justify_center = true,
            .fill_w = true,
            .fill_h = true,
            .fill = dark.bg,
        }, "root", 1),
        makeNodeCmd(2, 1, .{
            .width = 220,
            .height = 110,
            .padding = 20,
            .gap = 14,
            .radius = 16,
            .border_width = 1.5,
            .shadow_blur = 10,
            .shadow_offset_y = 4,
            .fill = dark.surface,
            .border = dark.border,
            .shadow = dark.shadow,
            .dir = .column,
            .align_items = .center,
            .justify_center = true,
            .role = .panel,
        }, "card", 2),
        makeNodeCmd(3, 2, .{
            .width = 52,
            .height = 30,
            .radius = 15,
            .border_width = 1.0,
            .fill = dark.control_off,
            .border = dark.border,
            .dir = .stack,
            .role = .switch_ctrl,
            .focusable = true,
        }, "switch", 3),
        makeNodeCmd(4, 3, .{
            .width = 24,
            .height = 24,
            .position = .absolute,
            .pos_x = 3,
            .pos_y = 3,
            .radius = 12,
            .shadow_blur = 4,
            .shadow_offset_y = 1,
            .fill = dark.knob,
            .shadow = dark.shadow,
            .role = .badge,
        }, "knob", 4),
    };

    for (&cmds) |*c| {
        c.finalize();
        try ring.push(c.*);
    }

    while (ring.pop()) |cmd| {
        try k.ingest(&cmd);
    }

    // Frame 1: initial off state.
    const f1 = k.step(8_333_333);
    burin.cpu_raster.rasterize(&fb, k.drawList(), dark.bg);
    const hash_off = fb.hash64();

    // Toggle switch ON: retarget knob X and switch accent color via spring commands.
    var anim_x: burin.protocol.Command = .{
        .header = .{ .opcode = @intFromEnum(burin.protocol.Opcode.set_spring_target), .seq = 5 },
        .payload = .{ .spring_target = .{
            .node_id = 4,
            .field = @intFromEnum(burin.protocol.SpringField.pos_x),
            .target = k.arena.nodes[k.arena.findIndexById(3).?].target_rect[0] + 25.0,
            .duration_s = 0.24,
            .bounce = 0.12,
        } },
    };
    anim_x.finalize();
    try k.ingest(&anim_x);

    var anim_r: burin.protocol.Command = .{
        .header = .{ .opcode = @intFromEnum(burin.protocol.Opcode.set_spring_target), .seq = 6 },
        .payload = .{ .spring_target = .{
            .node_id = 3,
            .field = @intFromEnum(burin.protocol.SpringField.fill_r),
            .target = dark.accent[0],
            .duration_s = 0.24,
            .bounce = 0.0,
        } },
    };
    anim_r.finalize();
    try k.ingest(&anim_r);

    var anim_g: burin.protocol.Command = .{
        .header = .{ .opcode = @intFromEnum(burin.protocol.Opcode.set_spring_target), .seq = 7 },
        .payload = .{ .spring_target = .{
            .node_id = 3,
            .field = @intFromEnum(burin.protocol.SpringField.fill_g),
            .target = dark.accent[1],
            .duration_s = 0.24,
            .bounce = 0.0,
        } },
    };
    anim_g.finalize();
    try k.ingest(&anim_g);

    var anim_b: burin.protocol.Command = .{
        .header = .{ .opcode = @intFromEnum(burin.protocol.Opcode.set_spring_target), .seq = 8 },
        .payload = .{ .spring_target = .{
            .node_id = 3,
            .field = @intFromEnum(burin.protocol.SpringField.fill_b),
            .target = dark.accent[2],
            .duration_s = 0.24,
            .bounce = 0.0,
        } },
    };
    anim_b.finalize();
    try k.ingest(&anim_b);

    // Advance 30 frames at 120 Hz (~250ms).
    var last_summary = f1;
    var step_i: u32 = 0;
    while (step_i < 30) : (step_i += 1) {
        last_summary = k.step(8_333_333);
    }

    burin.cpu_raster.rasterize(&fb, k.drawList(), dark.bg);
    const hash_on = fb.hash64();

    // Verify uncompressed PNG encoding works headlessly.
    const png_buf = try arena.alloc(u8, burin.cpu_raster.pngBufferSize(width, height));
    const png_bytes = try burin.cpu_raster.encodePng(&fb, png_buf);

    try out.print(
        "Burin headless demo complete\n" ++
            "  frame_off: nodes={d} instances={d} hash=0x{x:0>16}\n" ++
            "  frame_on:  frame={d} active_springs={d} hash=0x{x:0>16} png_bytes={d}\n" ++
            "  a11y_tree: ",
        .{
            f1.node_count,
            f1.instance_count,
            hash_off,
            last_summary.frame_index,
            last_summary.active_springs,
            hash_on,
            png_bytes.len,
        },
    );
    try k.writeA11yJson(out);
    try out.writeByte('\n');
    try out.flush();
}

fn makeNodeCmd(
    id: u32,
    parent_id: u32,
    style: burin.layout.NodeStyle,
    label: []const u8,
    seq: u32,
) burin.protocol.Command {
    var flags: u32 = 0;
    if (style.fill_w) flags |= burin.protocol.Command.FLAG_FILL_W;
    if (style.fill_h) flags |= burin.protocol.Command.FLAG_FILL_H;
    if (style.justify_center) flags |= burin.protocol.Command.FLAG_JUSTIFY_CENTER;
    if (style.clip_children) flags |= burin.protocol.Command.FLAG_CLIP_CHILDREN;
    if (style.focusable) flags |= burin.protocol.Command.FLAG_FOCUSABLE;
    if (style.checked) flags |= burin.protocol.Command.FLAG_CHECKED;

    var label_buf: [7]u8 = @splat(0);
    const n: usize = @min(label.len, label_buf.len);
    @memcpy(label_buf[0..n], label[0..n]);

    return .{
        .header = .{
            .opcode = @intFromEnum(burin.protocol.Opcode.upsert_node),
            .seq = seq,
        },
        .payload = .{
            .upsert_node = .{
                .node_id = id,
                .parent_id = parent_id,
                .width = style.width,
                .height = style.height,
                .pos_x = style.pos_x,
                .pos_y = style.pos_y,
                .padding = style.padding,
                .gap = style.gap,
                .radius = style.radius,
                .border_width = style.border_width,
                .shadow_blur = style.shadow_blur,
                .shadow_offset_y = style.shadow_offset_y,
                .fill_rgba = style.fill,
                .border_rgba = style.border,
                .shadow_rgba = style.shadow,
                .dir = @intFromEnum(style.dir),
                .align_items = @intFromEnum(style.align_items),
                .position_mode = @intFromEnum(style.position),
                .role = @intFromEnum(style.role),
                .flags = flags,
                .label_len = @intCast(n),
                .label = label_buf,
            },
        },
    };
}
