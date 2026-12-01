//! Runnable demo: Burin Etch SSR HTML5/SEO projection + binary DomPatchRing + RouteState.
//! Exercises the zero-VDOM server-side HTML5 projection and incremental 128-byte DomPatch stream.

const std = @import("std");
const Io = std.Io;
const burin = @import("burin");

fn makeCmd(op: burin.protocol.Opcode, seq: u32, payload: burin.protocol.Payload) burin.protocol.Command {
    var c: burin.protocol.Command = .{
        .header = .{
            .opcode = @backingInt(op),
            .seq = seq,
        },
        .payload = payload,
    };
    c.finalize();
    return c;
}

fn padLabel(comptime text: []const u8) [7]u8 {
    var buf: [7]u8 = @splat(0);
    @memcpy(buf[0..text.len], text);
    return buf;
}

fn dispatchChecked(comp: *burin.etch.EtchCompositor, cmd: *const burin.protocol.Command) !void {
    const emitted = try comp.dispatch(cmd);
    if (emitted == 0) return error.NoCompositorResponse;
    while (comp.popResponse()) |resp| {
        const kind = try resp.verify();
        if (kind == .err) return error.CompositorCommandRejected;
    }
}

fn buildDemoScene(comp: *burin.etch.EtchCompositor) !void {
    var title_app: [31]u8 = @splat(0);
    @memcpy(title_app[0..10], "burin-docs");

    const cmds = [_]burin.protocol.Command{
        makeCmd(.create_surface, 1, .{ .create_surface = .{
            .surface_id = 1,
            .root_node_id = 10,
            .bounds = .{ 0, 0, 1280, 800 },
            .title_len = 10,
            .title = title_app,
        } }),
        makeCmd(.upsert_node, 2, .{ .upsert_node = .{
            .node_id = 11,
            .parent_id = 10,
            .width = 480,
            .height = 44,
            .pos_x = 32,
            .pos_y = 24,
            .padding = 8,
            .gap = 8,
            .radius = 6,
            .border_width = 1,
            .shadow_blur = 0,
            .shadow_offset_y = 0,
            .fill_rgba = .{ 0.12, 0.14, 0.18, 1.0 },
            .border_rgba = .{ 0.22, 0.26, 0.34, 1.0 },
            .shadow_rgba = .{ 0, 0, 0, 0 },
            .dir = @backingInt(burin.layout.LayoutDir.row),
            .align_items = @backingInt(burin.layout.Align.center),
            .position_mode = @backingInt(burin.layout.PositionMode.absolute),
            .role = @backingInt(burin.layout.Role.heading),
            .flags = 0,
            .label_len = 5,
            .label = padLabel("Burin"),
        } }),
        makeCmd(.upsert_node, 3, .{ .upsert_node = .{
            .node_id = 12,
            .parent_id = 10,
            .width = 180,
            .height = 36,
            .pos_x = 32,
            .pos_y = 84,
            .padding = 8,
            .gap = 6,
            .radius = 8,
            .border_width = 1,
            .shadow_blur = 4,
            .shadow_offset_y = 2,
            .fill_rgba = .{ 0.16, 0.48, 0.92, 1.0 },
            .border_rgba = .{ 0.30, 0.62, 1.0, 1.0 },
            .shadow_rgba = .{ 0, 0, 0, 0.35 },
            .dir = @backingInt(burin.layout.LayoutDir.row),
            .align_items = @backingInt(burin.layout.Align.center),
            .position_mode = @backingInt(burin.layout.PositionMode.absolute),
            .role = @backingInt(burin.layout.Role.link),
            .flags = burin.protocol.Command.FLAG_FOCUSABLE,
            .label_len = 5,
            .label = padLabel("Guide"),
        } }),
        makeCmd(.upsert_node, 4, .{ .upsert_node = .{
            .node_id = 13,
            .parent_id = 10,
            .width = 160,
            .height = 36,
            .pos_x = 228,
            .pos_y = 84,
            .padding = 8,
            .gap = 6,
            .radius = 8,
            .border_width = 1,
            .shadow_blur = 0,
            .shadow_offset_y = 0,
            .fill_rgba = .{ 0.18, 0.22, 0.28, 1.0 },
            .border_rgba = .{ 0.30, 0.36, 0.44, 1.0 },
            .shadow_rgba = .{ 0, 0, 0, 0 },
            .dir = @backingInt(burin.layout.LayoutDir.row),
            .align_items = @backingInt(burin.layout.Align.center),
            .position_mode = @backingInt(burin.layout.PositionMode.absolute),
            .role = @backingInt(burin.layout.Role.switch_ctrl),
            .flags = burin.protocol.Command.FLAG_FOCUSABLE,
            .label_len = 4,
            .label = padLabel("Dark"),
        } }),
        makeCmd(.commit_frame, 5, .{ .commit = .{ .dt_ns = 16_666_667 } }),
    };

    for (&cmds) |*cmd| {
        try dispatchChecked(comp, cmd);
    }
    try comp.setNodeHref(12, "/docs/getting-started");
    try comp.navigate("/docs", false);
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;

    var stdout_buf: [8192]u8 = undefined;
    var stdout_fw: Io.File.Writer = .init(.stdout(), io, &stdout_buf);
    const out = &stdout_fw.interface;

    const comp = try arena.create(burin.etch.EtchCompositor);
    comp.initInPlace(1280, 800);

    try buildDemoScene(comp);

    // 1. Project full SEO-ready HTML5 document directly from live Etch state.
    var html_buf: [16384]u8 = undefined;
    var html_w: Io.Writer = .fixed(&html_buf);
    try comp.writeSemanticHtmlWithOptions(&html_w, .{
        .title = "Burin Docs - Zero-VDOM SSR",
        .description = "Deterministic Zig UI compositor with direct HTML5 SSR and binary DOM patching.",
        .canonical_url = "https://example.com/docs",
        .lang = "en",
        .dark_mode = true,
        .include_base_css = true,
    });
    // Clear pre-SSR setup patches so the incremental ring only yields post-SSR mutations.
    comp.dom_patches.clear();

    // 2. Mutate interactive state (toggle switch + push route) and drain binary DomPatch frames.
    const toggle_cmd = makeCmd(.invoke_node, 6, .{ .invoke_node = .{
        .node_id = 13,
        .action = @backingInt(burin.protocol.ActionKind.toggle),
    } });
    try dispatchChecked(comp, &toggle_cmd);
    try comp.navigate("/docs/getting-started", false);

    var wire_buf: [16 * @sizeOf(burin.etch_dom_patch.DomPatch)]u8 = @splat(0);
    const drained_bytes = comp.dom_patches.drainBytes(&wire_buf);
    const patch_count = drained_bytes / @sizeOf(burin.etch_dom_patch.DomPatch);

    try out.print("Burin Etch SSR + DomPatchRing Demo\n", .{});
    try out.print("  active route  : {s}\n", .{comp.route.pathSlice()});
    try out.print("  ssr html bytes: {d}\n", .{html_w.end});
    try out.print("  drained patch : {d} frames ({d} bytes)\n", .{ patch_count, drained_bytes });

    var i: usize = 0;
    while (i < patch_count) : (i += 1) {
        const off = i * @sizeOf(burin.etch_dom_patch.DomPatch);
        const p = std.mem.bytesToValue(
            burin.etch_dom_patch.DomPatch,
            wire_buf[off .. off + @sizeOf(burin.etch_dom_patch.DomPatch)],
        );
        try out.print("    [{d}] op={d} node={d} surface={d} text=\"{s}\"\n", .{
            i,
            p.op,
            p.node_id,
            p.surface_id,
            p.textSlice(),
        });
    }

    try out.flush();
}
