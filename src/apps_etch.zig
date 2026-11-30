const std = @import("std");
const instance = @import("instance.zig");
const protocol = @import("protocol.zig");
const layout = @import("layout.zig");
const etch_mod = @import("etch.zig");
const cpu_raster = @import("cpu_raster.zig");
const atlas_mod = @import("atlas.zig");
const theme = @import("theme.zig");
const kit = @import("kit.zig");

/// Live interactive Etch v1 multi-surface compositor, external app surface preview,
/// semantic agent control, and time-travel replay state for the WASM studio.
pub const EtchStudioState = struct {
    comp: etch_mod.EtchCompositor = .{},
    seq: u32 = 1,
    seek_cursor: u32 = 0,
    last_local_x: f32 = 136.0,
    last_local_y: f32 = 130.0,
    has_fwd_click: bool = false,
    last_event_label: [40]u8 = @splat(0),
    last_event_len: u8 = 0,

    pub fn init(self: *EtchStudioState) void {
        self.comp.initInPlace(960, 540);
        self.seq = 1;
        self.has_fwd_click = false;
        self.last_local_x = 136.0;
        self.last_local_y = 130.0;
        self.setEvent("READY // ETCH V1");

        // Surface 10: native Etch workspace with 3 semantic switch controls.
        var t1: [31]u8 = @splat(0);
        @memcpy(t1[0..9], "workspace");
        self.send(.create_surface, .{ .create_surface = .{
            .surface_id = 10,
            .root_node_id = 100,
            .bounds = .{ 20, 68, 316, 452 },
            .title_len = 9,
            .title = t1,
        } });

        self.addSwitch(101, "deploy", true);
        self.addSwitch(102, "metrics", false);
        self.addSwitch(103, "sandbox", true);

        // Surface 20: embedded external texture surface (e.g. WebView / Electron).
        var t2: [31]u8 = @splat(0);
        @memcpy(t2[0..8], "embedded");
        self.send(.create_surface, .{ .create_surface = .{
            .surface_id = 20,
            .root_node_id = 200,
            .bounds = .{ 364, 148, 272, 260 },
            .title_len = 8,
            .title = t2,
        } });
        self.send(.attach_external_surface, .{ .attach_external_surface = .{
            .surface_id = 20,
            .kind = @intFromEnum(protocol.SurfaceKind.external_texture),
            .external_handle = 0xE7C4_0020_BEEF,
            .external_pid = 8420,
            .tex_width = 544,
            .tex_height = 520,
        } });
        self.send(.commit_frame, .{ .commit = .{ .dt_ns = 16_666_667 } });
        self.seek_cursor = self.comp.history_len;
    }

    fn setEvent(self: *EtchStudioState, msg: []const u8) void {
        const n = @min(msg.len, self.last_event_label.len);
        @memcpy(self.last_event_label[0..n], msg[0..n]);
        self.last_event_len = @intCast(n);
    }

    fn addSwitch(self: *EtchStudioState, node_id: u32, label: []const u8, checked: bool) void {
        var lbl: [7]u8 = @splat(0);
        const llen: u8 = @intCast(@min(label.len, lbl.len));
        @memcpy(lbl[0..llen], label[0..llen]);
        const flags: u32 = protocol.Command.FLAG_FOCUSABLE | (if (checked) protocol.Command.FLAG_CHECKED else 0);
        self.send(.upsert_node, .{ .upsert_node = .{
            .node_id = node_id,
            .parent_id = 100,
            .width = 280,
            .height = 54,
            .pos_x = 18,
            .pos_y = 0,
            .padding = 8,
            .gap = 6,
            .radius = 8,
            .border_width = 1,
            .shadow_blur = 0,
            .shadow_offset_y = 0,
            .fill_rgba = .{ 0.12, 0.15, 0.22, 1.0 },
            .border_rgba = .{ 0.28, 0.36, 0.50, 1.0 },
            .shadow_rgba = .{ 0, 0, 0, 0 },
            .dir = @intFromEnum(layout.LayoutDir.row),
            .align_items = @intFromEnum(layout.Align.center),
            .position_mode = @intFromEnum(layout.PositionMode.relative),
            .role = @intFromEnum(layout.Role.switch_ctrl),
            .flags = flags,
            .label_len = llen,
            .label = lbl,
        } });
    }

    fn send(self: *EtchStudioState, op: protocol.Opcode, payload: protocol.Payload) void {
        var cmd: protocol.Command = .{
            .header = .{ .opcode = @intFromEnum(op), .seq = self.seq },
            .payload = payload,
        };
        self.seq += 1;
        cmd.finalize();
        const emitted = self.comp.dispatch(&cmd) catch return;
        var k: u32 = 0;
        while (k < emitted) : (k += 1) {
            _ = self.comp.outbox.popBack();
        }
        if (op != .replay_seek and op != .query_tree) {
            self.seek_cursor = self.comp.history_cursor;
        }
    }

    fn isChecked(self: *const EtchStudioState, node_id: u32) bool {
        const idx = self.comp.kernel.arena.findIndexById(node_id) orelse return false;
        return self.comp.kernel.arena.nodes[idx].style.checked;
    }

    pub fn handlePointerDown(self: *EtchStudioState, x: f32, y: f32) void {
        // 1. Direct clicks on Surface 10 switch cards (nodes 101, 102, 103).
        if (x >= 34.0 and x <= 322.0) {
            if (y >= 148.0 and y <= 206.0) {
                self.send(.invoke_node, .{ .invoke_node = .{ .node_id = 101, .action = @intFromEnum(protocol.ActionKind.toggle) } });
                self.setEvent("TOGGLE NODE 101 (DEPLOY)");
                return;
            } else if (y >= 224.0 and y <= 282.0) {
                self.send(.invoke_node, .{ .invoke_node = .{ .node_id = 102, .action = @intFromEnum(protocol.ActionKind.toggle) } });
                self.setEvent("TOGGLE NODE 102 (METRICS)");
                return;
            } else if (y >= 300.0 and y <= 358.0) {
                self.send(.invoke_node, .{ .invoke_node = .{ .node_id = 103, .action = @intFromEnum(protocol.ActionKind.toggle) } });
                self.setEvent("TOGGLE NODE 103 (SANDBOX)");
                return;
            } else if (y >= 68.0 and y <= 520.0) {
                self.send(.focus_surface, .{ .focus_surface = .{ .surface_id = 10 } });
                self.setEvent("FOCUS SURFACE 10");
                return;
            }
        }

        // 2. Click inside Embedded External Surface 20 viewport -> real forward_input wire frame.
        if (x >= 364.0 and x <= 636.0 and y >= 148.0 and y <= 408.0) {
            var cmd: protocol.Command = .{
                .header = .{ .opcode = @intFromEnum(protocol.Opcode.forward_input), .seq = self.seq },
                .payload = .{ .forward_input = .{
                    .surface_id = 20,
                    .input_kind = @intFromEnum(protocol.InputKind.pointer_down),
                    .button_or_mods = 1,
                    .x = x,
                    .y = y,
                } },
            };
            self.seq += 1;
            cmd.finalize();
            const emitted = self.comp.dispatch(&cmd) catch return;
            var k: u32 = 0;
            while (k < emitted) : (k += 1) {
                if (self.comp.outbox.popBack()) |resp| {
                    if (resp.header.kind == @intFromEnum(protocol.ResponseKind.input_forwarded)) {
                        self.last_local_x = resp.payload.input_forwarded.local_x;
                        self.last_local_y = resp.payload.input_forwarded.local_y;
                        self.has_fwd_click = true;
                    }
                }
            }
            self.seek_cursor = self.comp.history_cursor;
            self.setEvent("FORWARD_INPUT -> SURF 20");
            return;
        } else if (x >= 348.0 and x <= 652.0 and y >= 68.0 and y <= 520.0) {
            self.send(.focus_surface, .{ .focus_surface = .{ .surface_id = 20 } });
            self.setEvent("FOCUS SURFACE 20");
            return;
        }

        // 3. Right Inspector Panel: Agent invoke_node + focus + replay_seek controls.
        if (x >= 678.0 and x <= 926.0) {
            if (y >= 152.0 and y <= 194.0) {
                self.send(.invoke_node, .{ .invoke_node = .{ .node_id = 101, .action = @intFromEnum(protocol.ActionKind.toggle) } });
                self.setEvent("AGENT INVOKE: DEPLOY");
                return;
            } else if (y >= 206.0 and y <= 248.0) {
                self.send(.invoke_node, .{ .invoke_node = .{ .node_id = 102, .action = @intFromEnum(protocol.ActionKind.toggle) } });
                self.setEvent("AGENT INVOKE: METRICS");
                return;
            } else if (y >= 260.0 and y <= 302.0) {
                self.send(.invoke_node, .{ .invoke_node = .{ .node_id = 103, .action = @intFromEnum(protocol.ActionKind.toggle) } });
                self.setEvent("AGENT INVOKE: SANDBOX");
                return;
            } else if (y >= 316.0 and y <= 358.0) {
                const next_surf: u32 = if (self.comp.focused_surface == 10) 20 else 10;
                self.send(.focus_surface, .{ .focus_surface = .{ .surface_id = next_surf } });
                self.setEvent(if (next_surf == 10) "FOCUS -> WORKSPACE" else "FOCUS -> EMBEDDED");
                return;
            } else if (y >= 380.0 and y <= 422.0) {
                if (x <= 796.0) {
                    const target: u32 = if (self.seek_cursor > 1) self.seek_cursor - 1 else 1;
                    self.send(.replay_seek, .{ .replay_seek = .{ .target_len = target } });
                    self.seek_cursor = target;
                    self.setEvent("REPLAY_SEEK REWIND");
                    return;
                } else if (x >= 808.0) {
                    const target: u32 = self.comp.history_len;
                    self.send(.replay_seek, .{ .replay_seek = .{ .target_len = target } });
                    self.seek_cursor = target;
                    self.setEvent("REPLAY_SEEK LIVE HEAD");
                    return;
                }
            }
        }
    }

    pub fn render(
        self: *const EtchStudioState,
        fb: *cpu_raster.Framebuffer,
        ui: *kit.DrawBuilder,
        atlas: *atlas_mod.GlyphAtlas,
        scratch: []u8,
        last_clear: *theme.Color,
    ) void {
        const bg: theme.Color = .{ 0.045, 0.052, 0.070, 1.0 };
        const panel_bg: theme.Color = .{ 0.082, 0.098, 0.132, 1.0 };
        const card_bg: theme.Color = .{ 0.115, 0.138, 0.188, 1.0 };
        const border_dim: theme.Color = .{ 0.22, 0.27, 0.36, 1.0 };
        const border_hi: theme.Color = .{ 0.30, 0.72, 1.0, 1.0 };
        const ink: theme.Color = .{ 0.96, 0.97, 0.99, 1.0 };
        const muted: theme.Color = .{ 0.70, 0.76, 0.86, 1.0 };
        const mint: theme.Color = .{ 0.24, 0.88, 0.62, 1.0 };
        const amber: theme.Color = .{ 0.98, 0.78, 0.30, 1.0 };
        const sky: theme.Color = .{ 0.42, 0.82, 1.0, 1.0 };

        last_clear.* = bg;

        // Top bar.
        ui.push(.{ .rect = .{ 20, 14, 920, 42 }, .radii = .{ 10, 10, 10, 10 }, .fill_rgba = panel_bg, .border_rgba = border_dim, .border_width = 1.2 }) catch {};
        ui.textBox(36, 27, 560, 18, "ETCH V1 // SEMANTIC COMPOSITOR + EXTERNAL SURFACE + TIME-TRAVEL", 12, ink, .clip, 0) catch {};
        var hdr_buf: [48]u8 = undefined;
        const hdr_str = std.fmt.bufPrint(&hdr_buf, "SURFACES:{d}  HIST:{d}/{d}", .{
            self.comp.surface_count,
            self.seek_cursor,
            self.comp.history_len,
        }) catch "ETCH";
        ui.textBox(660, 27, 264, 18, hdr_str, 12, sky, .clip, 0) catch {};

        // Column 1: Surface 10 (native_etch).
        const s10_focused = (self.comp.focused_surface == 10);
        ui.push(.{
            .rect = .{ 20, 68, 316, 452 },
            .radii = .{ 12, 12, 12, 12 },
            .fill_rgba = panel_bg,
            .border_rgba = if (s10_focused) border_hi else border_dim,
            .border_width = if (s10_focused) 2.0 else 1.2,
        }) catch {};
        ui.textBox(34, 82, 288, 16, if (s10_focused) "SURF #10 // NATIVE ETCH [FOCUSED]" else "SURF #10 // NATIVE ETCH", 11, if (s10_focused) sky else muted, .clip, 0) catch {};
        ui.textBox(34, 106, 288, 16, "SEMANTIC CONTROLS (CLICK OR INVOKE)", 11, ink, .clip, 0) catch {};

        const ids = [3]u32{ 101, 102, 103 };
        const names = [3][]const u8{ "NODE 101: DEPLOY PIPELINE", "NODE 102: LIVE METRICS", "NODE 103: SANDBOX ISOLATION" };
        var sy: f32 = 148.0;
        for (ids, 0..) |nid, idx| {
            const on = self.isChecked(nid);
            ui.registerCursor(34, sy, 288, 58, .pointer);
            ui.push(.{
                .rect = .{ 34, sy, 288, 58 },
                .radii = .{ 10, 10, 10, 10 },
                .fill_rgba = card_bg,
                .border_rgba = if (on) mint else border_dim,
                .border_width = 1.4,
            }) catch {};
            ui.textBox(48, sy + 12, 200, 16, names[idx], 11, ink, .clip, 0) catch {};
            ui.textBox(48, sy + 32, 200, 14, if (on) "STATE: CHECKED (ON)" else "STATE: UNCHECKED (OFF)", 10, if (on) mint else muted, .clip, 0) catch {};
            ui.push(.{
                .rect = .{ 264, sy + 17, 44, 24 },
                .radii = .{ 12, 12, 12, 12 },
                .fill_rgba = if (on) mint else .{ 0.24, 0.28, 0.36, 1.0 },
            }) catch {};
            ui.push(.{
                .rect = .{ if (on) 288.0 else 268.0, sy + 21, 16, 16 },
                .radii = .{ 8, 8, 8, 8 },
                .fill_rgba = bg,
            }) catch {};
            sy += 76.0;
        }

        ui.textBox(34, 396, 288, 16, "LAST WIRE EVENT:", 10, muted, .clip, 0) catch {};
        ui.textBox(34, 418, 288, 18, self.last_event_label[0..self.last_event_len], 11, amber, .clip, 0) catch {};
        ui.textBox(34, 466, 288, 16, "ZERO-ALLOC 128B FNV-1A FRAMES", 10, muted, .clip, 0) catch {};

        // Column 2: Surface 20 (external_texture — e.g. Electron / WebView host slot).
        const s20_focused = (self.comp.focused_surface == 20);
        ui.push(.{
            .rect = .{ 348, 68, 304, 452 },
            .radii = .{ 12, 12, 12, 12 },
            .fill_rgba = panel_bg,
            .border_rgba = if (s20_focused) border_hi else border_dim,
            .border_width = if (s20_focused) 2.0 else 1.2,
        }) catch {};
        ui.textBox(362, 82, 276, 16, if (s20_focused) "SURF #20 // EXTERNAL [FOCUSED]" else "SURF #20 // EXTERNAL TEXTURE", 11, if (s20_focused) sky else muted, .clip, 0) catch {};
        ui.textBox(362, 106, 276, 16, "EMBEDDED APP SLOT (CLICK CANVAS)", 11, ink, .clip, 0) catch {};

        // Simulated foreign-app shared texture viewport.
        ui.registerCursor(364, 148, 272, 260, .crosshair);
        ui.push(.{
            .rect = .{ 364, 148, 272, 260 },
            .radii = .{ 8, 8, 8, 8 },
            .fill_rgba = .{ 0.060, 0.078, 0.112, 1.0 },
            .border_rgba = .{ 0.34, 0.56, 0.82, 1.0 },
            .border_width = 1.4,
        }) catch {};
        ui.textBox(378, 164, 244, 16, "EXTERNAL GPU TEXTURE VIEWPORT", 11, sky, .clip, 0) catch {};
        ui.textBox(378, 188, 244, 16, "HANDLE: 0xE7C40020BEEF  PID: 8420", 10, muted, .clip, 0) catch {};

        // Draw target marker at the last surface-local forwarded click position.
        const mx = 364.0 + std.math.clamp(self.last_local_x, 12.0, 260.0);
        const my = 148.0 + std.math.clamp(self.last_local_y, 66.0, 248.0);
        ui.push(.{ .rect = .{ mx - 8, my - 8, 16, 16 }, .radii = .{ 8, 8, 8, 8 }, .fill_rgba = if (self.has_fwd_click) mint else amber }) catch {};
        ui.push(.{ .rect = .{ mx - 3, my - 3, 6, 6 }, .radii = .{ 3, 3, 3, 3 }, .fill_rgba = bg }) catch {};

        var lbuf: [48]u8 = undefined;
        const lstr = std.fmt.bufPrint(&lbuf, "LOCAL INPUT: ({d:.0}, {d:.0})", .{ self.last_local_x, self.last_local_y }) catch "LOCAL";
        ui.textBox(364, 424, 272, 16, lstr, 11, mint, .clip, 0) catch {};
        ui.textBox(364, 452, 272, 16, "COORDS TRANSLATED VIA FORWARD_INPUT", 10, muted, .clip, 0) catch {};

        // Column 3: Agent Control & Time-Travel Replay Inspector.
        ui.push(.{
            .rect = .{ 664, 68, 276, 452 },
            .radii = .{ 12, 12, 12, 12 },
            .fill_rgba = panel_bg,
            .border_rgba = border_dim,
            .border_width = 1.2,
        }) catch {};
        ui.textBox(678, 82, 248, 16, "AGENT + REPLAY INSPECTOR", 11, amber, .clip, 0) catch {};
        var hbuf: [40]u8 = undefined;
        const hstr = std.fmt.bufPrint(&hbuf, "HASH: 0x{x:0>16}", .{self.comp.stateHash64()}) catch "HASH";
        ui.textBox(678, 108, 248, 16, hstr, 11, ink, .clip, 0) catch {};

        const btn_labels = [3][]const u8{ "INVOKE: TOGGLE DEPLOY", "INVOKE: TOGGLE METRICS", "INVOKE: TOGGLE SANDBOX" };
        var by: f32 = 152.0;
        for (btn_labels) |bl| {
            ui.registerCursor(678, by, 248, 42, .pointer);
            ui.push(.{ .rect = .{ 678, by, 248, 42 }, .radii = .{ 8, 8, 8, 8 }, .fill_rgba = card_bg, .border_rgba = border_dim, .border_width = 1.2 }) catch {};
            ui.textBox(692, by + 13, 220, 16, bl, 11, ink, .clip, 0) catch {};
            by += 54.0;
        }

        // Focus surface switcher button.
        ui.registerCursor(678, 316, 248, 42, .pointer);
        ui.push(.{ .rect = .{ 678, 316, 248, 42 }, .radii = .{ 8, 8, 8, 8 }, .fill_rgba = card_bg, .border_rgba = sky, .border_width = 1.3 }) catch {};
        ui.textBox(692, 329, 220, 16, "FOCUS_SURFACE: SWAP Z-ORDER", 11, sky, .clip, 0) catch {};

        // Time-travel replay buttons.
        ui.registerCursor(678, 380, 118, 42, .pointer);
        ui.push(.{ .rect = .{ 678, 380, 118, 42 }, .radii = .{ 8, 8, 8, 8 }, .fill_rgba = card_bg, .border_rgba = amber, .border_width = 1.3 }) catch {};
        ui.textBox(690, 393, 96, 16, "<< REWIND", 11, amber, .clip, 0) catch {};

        ui.registerCursor(808, 380, 118, 42, .pointer);
        ui.push(.{ .rect = .{ 808, 380, 118, 42 }, .radii = .{ 8, 8, 8, 8 }, .fill_rgba = card_bg, .border_rgba = mint, .border_width = 1.3 }) catch {};
        ui.textBox(824, 393, 90, 16, "LIVE >>", 11, mint, .clip, 0) catch {};

        const progress: f32 = if (self.comp.history_len == 0)
            1.0
        else
            @as(f32, @floatFromInt(self.seek_cursor)) / @as(f32, @floatFromInt(self.comp.history_len));
        ui.progressBar(678, 438, 248, 10, progress, mint, sky) catch {};

        ui.textBox(678, 464, 248, 16, if (self.seek_cursor == self.comp.history_len) "TIMELINE: LIVE (PARITY OK)" else "TIMELINE: REWOUND SNAPSHOT", 10, if (self.seek_cursor == self.comp.history_len) mint else amber, .clip, 0) catch {};

        cpu_raster.rasterizeWithAtlas(fb, ui.slice(), bg, atlas, scratch);
    }
};
