const std = @import("std");
const instance = @import("instance.zig");
const kernel_mod = @import("kernel.zig");
const protocol = @import("protocol.zig");
const layout = @import("layout.zig");
const cpu_raster = @import("cpu_raster.zig");
const atlas_mod = @import("atlas.zig");
const theme = @import("theme.zig");
const kit = @import("kit.zig");
const dock_mod = @import("dock.zig");
const data_grid = @import("data_grid.zig");
const fuzzy = @import("fuzzy.zig");
const toast_mod = @import("toast.zig");
const chart = @import("chart.zig");
const ui_verifier = @import("ui_verifier.zig");
const games3d = @import("games3d.zig");
const apps_classic = @import("apps_classic.zig");
const apps_studio = @import("apps_studio.zig");
const apps_etch = @import("apps_etch.zig");
const dom_patch = @import("etch_dom_patch.zig");
const wasm_bridge = @import("wasm_bridge.zig");

const MAX_WASM_W: u32 = 960;
const MAX_WASM_H: u32 = 540;
const MAX_WASM_INSTANCES: u32 = 2048;

// 11 distinct studio apps & 3D games (Modes 0..10).
pub const MODE_ATELIER: u32 = 0;
pub const MODE_ATELIER_LAB: u32 = 1;
pub const MODE_APEX: u32 = 2;
pub const MODE_PRISM: u32 = 3;
pub const MODE_LUMEN: u32 = 4;
pub const MODE_ORBITAL: u32 = 5;
pub const MODE_POP: u32 = 6;
pub const MODE_SPRING_NET: u32 = 7;
pub const MODE_MYCELIUM: u32 = 8;
pub const MODE_PHANTASM: u32 = 9;
pub const MODE_AETHER_BALL: u32 = 10;
pub const MODE_PIXEL_CHASE: u32 = 11;
pub const MODE_SANCTUM_FPS: u32 = 12;
pub const MODE_ETCH: u32 = 13;
pub const MODE_COUNT: u32 = 14;

// Real unified connected 2D Hookean spring-cloth bio-network (Mycelium):
// 120 x 68 = 8,160 real 4-neighbor coupled nodes & 16,132 real spring edges.
const WNET_COLS: usize = 120;
const WNET_ROWS: usize = 68;
const WNET_NODES: usize = WNET_COLS * WNET_ROWS;
const WCELL_WORLD: f32 = 64.0;

// Static BSS buffers (zero heap allocations, minimal WASM binary size).
var g_kernel: kernel_mod.Kernel = undefined;
var g_pixels: [MAX_WASM_W * MAX_WASM_H * 4]u8 = undefined;
var g_scratch: [MAX_WASM_W * MAX_WASM_H * 4]u8 = undefined;
var g_cmd_scratch: [128]u8 = @splat(0);
var g_resp_scratch: [128]u8 = @splat(0);
var g_json_buf: [4096]u8 = @splat(0);
var g_html_buf: [16384]u8 = @splat(0);
var g_dom_patch_buf: [128 * 64]u8 = @splat(0);
var g_island_instances: [256]instance.Instance = undefined;
var g_island_phase: f32 = 0.0;
var g_etch: apps_etch.EtchStudioState = undefined;
var g_atlas: atlas_mod.GlyphAtlas = undefined;
var g_instances: [MAX_WASM_INSTANCES]instance.Instance = undefined;

var g_rest_x: [WNET_NODES]f32 = undefined;
var g_rest_y: [WNET_NODES]f32 = undefined;
var g_pos_x: [WNET_NODES]f32 = undefined;
var g_pos_y: [WNET_NODES]f32 = undefined;
var g_vel_x: [WNET_NODES]f32 = undefined;
var g_vel_y: [WNET_NODES]f32 = undefined;
var g_scr_x: [WNET_NODES]f32 = undefined;
var g_scr_y: [WNET_NODES]f32 = undefined;

var g_mode: u32 = MODE_ATELIER;
var g_dock: dock_mod.DockTree = undefined;
var g_grid: data_grid.DataGrid = undefined;
var g_pal: fuzzy.CommandPalette = undefined;
var g_toasts: toast_mod.ToastStack = undefined;
var g_game: games3d.GameSim = .{};
var g_classic: apps_classic.ClassicState = undefined;
var g_game_keys: games3d.InputBits = .{};
var g_game_manual: bool = false;

var g_query: [32]u8 = @splat(0);
var g_query_len: u8 = 0;
var g_dragging_split: bool = false;
var g_sort_col: u32 = 1;
var g_sort_asc: bool = true;
var g_dark_mode: bool = true;
var g_toast_seq: u32 = 1;
var g_ready: bool = false;
var g_root_split: u16 = 0;

// Atelier state.
var g_atelier_box_w: f32 = 290.0;
var g_atelier_scroll_x: f32 = 42.0;

// Prism state.
var g_prism_fg_idx: u8 = 0;
var g_prism_bg_idx: u8 = 0;

// Lumen state.
var g_lumen_sun: f32 = 0.36;
var g_lumen_zones: [3]bool = .{ true, true, false };

// Pop! state.
var g_pop_stamp: u8 = 0;

// Spring Net state (Mode 11: 8,160-node spring-cloth net).
var g_zoom_norm: f32 = 0.25;

// Mycelium Petri-dish state (Mode 6: 8 tendrils x 8 nodes = 64 living hyphae + nutrient spores).
const MYC_TENDRILS: usize = 8;
const MYC_SEGMENTS: usize = 8;
const MYC_MAX_SPORES: usize = 16;
const MycSpore = struct { x: f32 = 0, y: f32 = 0, radius: f32 = 0, active: bool = false };
var g_myc_nx: [MYC_TENDRILS][MYC_SEGMENTS]f32 = @splat(@splat(354.0));
var g_myc_ny: [MYC_TENDRILS][MYC_SEGMENTS]f32 = @splat(@splat(292.0));
var g_myc_tvx: [MYC_TENDRILS]f32 = @splat(0.0);
var g_myc_tvy: [MYC_TENDRILS]f32 = @splat(0.0);
var g_myc_pulse: [MYC_TENDRILS]f32 = @splat(0.0);
var g_myc_spores: [MYC_MAX_SPORES]MycSpore = @splat(.{});
var g_myc_gen: u32 = 1;
var g_myc_iq: u32 = 142;
var g_myc_species: u8 = 0;

fn resetMyceliumDish() void {
    const cx: f32 = 354.0;
    const cy: f32 = 292.0;
    var t: usize = 0;
    while (t < MYC_TENDRILS) : (t += 1) {
        const base_a = @as(f32, @floatFromInt(t)) * (std.math.pi * 2.0 / @as(f32, @floatFromInt(MYC_TENDRILS)));
        g_myc_tvx[t] = 0.0;
        g_myc_tvy[t] = 0.0;
        g_myc_pulse[t] = 0.0;
        var seg: usize = 0;
        while (seg < MYC_SEGMENTS) : (seg += 1) {
            const dist = @as(f32, @floatFromInt(seg + 1)) * 20.0;
            g_myc_nx[t][seg] = cx + @cos(base_a) * dist;
            g_myc_ny[t][seg] = cy + @sin(base_a) * dist;
        }
    }
    for (&g_myc_spores) |*sp| sp.active = false;
    g_myc_spores[0] = .{ .x = 175.0, .y = 172.0, .radius = 8.5, .active = true };
    g_myc_spores[1] = .{ .x = 558.0, .y = 194.0, .radius = 8.5, .active = true };
    g_myc_spores[2] = .{ .x = 524.0, .y = 414.0, .radius = 8.5, .active = true };
    g_myc_spores[3] = .{ .x = 196.0, .y = 402.0, .radius = 7.5, .active = true };
}

fn dropMyceliumSpore(x: f32, y: f32) void {
    for (&g_myc_spores) |*sp| {
        if (!sp.active) {
            sp.* = .{ .x = std.math.clamp(x, 42.0, 668.0), .y = std.math.clamp(y, 82.0, 502.0), .radius = 8.5, .active = true };
            return;
        }
    }
    g_myc_spores[0] = .{ .x = std.math.clamp(x, 42.0, 668.0), .y = std.math.clamp(y, 82.0, 502.0), .radius = 8.5, .active = true };
}

fn stepMyceliumOrganism(dt: f32) void {
    const cx: f32 = 354.0;
    const cy: f32 = 292.0;
    const seg_len: f32 = 34.0;
    var t: usize = 0;
    while (t < MYC_TENDRILS) : (t += 1) {
        const ft: f32 = @floatFromInt(t);
        const base_a = ft * (std.math.pi * 2.0 / @as(f32, @floatFromInt(MYC_TENDRILS)));
        if (g_myc_pulse[t] > 0.0) g_myc_pulse[t] = @max(0.0, g_myc_pulse[t] - dt * 1.4);

        const tip_x = g_myc_nx[t][MYC_SEGMENTS - 1];
        const tip_y = g_myc_ny[t][MYC_SEGMENTS - 1];

        // Full-dish chemotaxis: sense ALL active spores across the entire Petri dish!
        var best_sp: ?usize = null;
        var best_score: f32 = 1e9;
        for (g_myc_spores, 0..) |sp, si| {
            if (!sp.active) continue;
            const dx = sp.x - tip_x;
            const dy = sp.y - tip_y;
            const d_tip = @sqrt(dx * dx + dy * dy);
            // Slight angular preference so distinct tendrils naturally fan out to hunt different spores!
            const sa = std.math.atan2(sp.y - cy, sp.x - cx);
            const adiff = @abs(@sin((sa - base_a) * 0.5));
            const sc = d_tip + adiff * 85.0;
            if (sc < best_score) {
                best_score = sc;
                best_sp = si;
            }
        }

        // Compute chemotactic steering acceleration on the tip.
        var ax: f32 = 0.0;
        var ay: f32 = 0.0;
        if (best_sp) |si| {
            const dx = g_myc_spores[si].x - tip_x;
            const dy = g_myc_spores[si].y - tip_y;
            const d = @sqrt(dx * dx + dy * dy + 1.0);
            ax = (dx / d) * 320.0 + @cos(g_phase * 3.1 + ft * 1.7) * 42.0;
            ay = (dy / d) * 320.0 + @sin(g_phase * 2.7 + ft * 1.9) * 42.0;
        } else {
            // Active organic foraging sweep when dish is clear.
            const roam_a = base_a + @sin(g_phase * 0.65 + ft * 1.2) * 0.55;
            const roam_r = 155.0 + 55.0 * @sin(g_phase * 0.9 + ft * 0.8);
            const tx = cx + @cos(roam_a) * roam_r;
            const ty = cy + @sin(roam_a) * roam_r;
            ax = (tx - tip_x) * 3.2;
            ay = (ty - tip_y) * 3.2;
        }

        g_myc_tvx[t] = (g_myc_tvx[t] + ax * dt) * 0.88;
        g_myc_tvy[t] = (g_myc_tvy[t] + ay * dt) * 0.88;
        var new_tx = std.math.clamp(tip_x + g_myc_tvx[t] * dt, 34.0, 676.0);
        var new_ty = std.math.clamp(tip_y + g_myc_tvy[t] * dt, 74.0, 510.0);

        // Keep tip within maximum biological reach of the nucleus.
        const rdx = new_tx - cx;
        const rdy = new_ty - cy;
        const rlen = @sqrt(rdx * rdx + rdy * rdy + 0.01);
        const max_reach = seg_len * @as(f32, @floatFromInt(MYC_SEGMENTS)) * 1.05;
        if (rlen > max_reach) {
            new_tx = cx + (rdx / rlen) * max_reach;
            new_ty = cy + (rdy / rlen) * max_reach;
        }
        g_myc_nx[t][MYC_SEGMENTS - 1] = new_tx;
        g_myc_ny[t][MYC_SEGMENTS - 1] = new_ty;

        // Consume spore on contact and send a peristaltic nutrient pulse down the tendril!
        if (best_sp) |si| {
            const dx = g_myc_spores[si].x - new_tx;
            const dy = g_myc_spores[si].y - new_ty;
            if (dx * dx + dy * dy < 18.0 * 18.0) {
                g_myc_spores[si].radius -= dt * 5.2;
                g_myc_pulse[t] = 1.0;
                if (g_myc_spores[si].radius <= 2.2) {
                    g_myc_spores[si].active = false;
                    g_myc_iq += 7;
                }
            }
        }

        // FABRIK-style organic slithering chain (2 bounded passes, zero recursion).
        var pass: usize = 0;
        while (pass < 2) : (pass += 1) {
            // Backward pass from tip toward nucleus.
            var k: usize = MYC_SEGMENTS - 1;
            while (k > 0) {
                k -= 1;
                const nx = g_myc_nx[t][k + 1];
                const ny = g_myc_ny[t][k + 1];
                const dx = g_myc_nx[t][k] - nx;
                const dy = g_myc_ny[t][k] - ny;
                const d = @sqrt(dx * dx + dy * dy + 0.01);
                const w_off = @sin(g_phase * 2.5 + ft * 1.4 + @as(f32, @floatFromInt(k)) * 1.1) * 1.8;
                g_myc_nx[t][k] = nx + (dx / d) * seg_len - (dy / d) * w_off;
                g_myc_ny[t][k] = ny + (dy / d) * seg_len + (dx / d) * w_off;
            }
            // Forward pass anchoring root to nucleus.
            var prev_x = cx;
            var prev_y = cy;
            var j: usize = 0;
            while (j < MYC_SEGMENTS) : (j += 1) {
                const dx = g_myc_nx[t][j] - prev_x;
                const dy = g_myc_ny[t][j] - prev_y;
                const d = @sqrt(dx * dx + dy * dy + 0.01);
                const actual_len = @min(d, seg_len);
                g_myc_nx[t][j] = prev_x + (dx / d) * actual_len;
                g_myc_ny[t][j] = prev_y + (dy / d) * actual_len;
                prev_x = g_myc_nx[t][j];
                prev_y = g_myc_ny[t][j];
            }
        }
    }
}

// Shared pointer & animation state.
var g_phase: f32 = 0.0;
var g_pointer_x: f32 = 480.0;
var g_pointer_y: f32 = 270.0;
var g_pointer_active: bool = false;
var g_last_cursor: kit.CursorKind = .default;
var g_last_inst_count: u32 = 0;
var g_last_clear: theme.Color = .{ 0.04, 0.06, 0.11, 1.0 };

fn initClothNet() void {
    const half_w = (@as(f32, @floatFromInt(WNET_COLS - 1)) * WCELL_WORLD) * 0.5;
    const half_h = (@as(f32, @floatFromInt(WNET_ROWS - 1)) * WCELL_WORLD) * 0.5;
    var r: usize = 0;
    while (r < WNET_ROWS) : (r += 1) {
        var c: usize = 0;
        while (c < WNET_COLS) : (c += 1) {
            const idx = r * WNET_COLS + c;
            const wx = @as(f32, @floatFromInt(c)) * WCELL_WORLD - half_w;
            const wy = @as(f32, @floatFromInt(r)) * WCELL_WORLD - half_h;
            g_rest_x[idx] = wx;
            g_rest_y[idx] = wy;
            g_pos_x[idx] = wx;
            g_pos_y[idx] = wy;
            g_vel_x[idx] = 0.0;
            g_vel_y[idx] = 0.0;
        }
    }
}

pub export fn burin_wasm_init(width: u32, height: u32) i32 {
    if (width == 0 or height == 0 or width > MAX_WASM_W or height > MAX_WASM_H) return -1;
    g_kernel.initInPlace(width, height);
    g_atlas.reset();
    initClothNet();
    resetMyceliumDish();
    g_classic.init();
    g_etch.init();
    apps_studio.setPhantasmDefault();
    apps_studio.clearPhantasmMirror();
    apps_studio.g_phantasm_fx = 0;
    g_atelier_box_w = 290.0;
    g_atelier_scroll_x = 42.0;
    g_prism_fg_idx = 0;
    g_prism_bg_idx = 0;
    g_lumen_sun = 0.36;
    g_lumen_zones = .{ true, true, false };
    g_pop_stamp = 0;
    g_mode = MODE_ATELIER;
    g_game.reset(.sanctum_fps);

    g_dock = .{ .gap = 10.0 };
    g_root_split = g_dock.initRoot(1, "COMMAND PALETTE", .{ 0.22, 0.74, 0.97, 1.0 });
    _ = g_dock.splitLeaf(g_root_split, .horizontal, 0.36, 2, "SUBSYSTEM TELEMETRY (CLICK HEADER)", .{ 0.20, 0.83, 0.60, 1.0 }) catch {};

    g_pal.reset();
    g_pal.register(1, "SORT: P99 LATENCY ASC", "CLICK") catch {};
    g_pal.register(2, "SORT: THROUGHPUT DESC", "CLICK") catch {};
    g_pal.register(3, "VERIFY: WCAG 2.1 AUDIT", "LIVE") catch {};
    g_pal.register(4, "MODE: MYCELIUM NET", "TAB") catch {};
    g_pal.register(5, "WIRE: 0-PIXEL DIFF", "LOCK") catch {};

    g_grid.reset();
    g_grid.setColumns(&.{
        data_grid.ColumnSpec.init("SUBSYSTEM", 160.0, .left, false),
        data_grid.ColumnSpec.init("P99 LAT", 104.0, .right, true),
        data_grid.ColumnSpec.init("QPS", 96.0, .right, true),
        data_grid.ColumnSpec.init("ALLOCS", 80.0, .right, false),
    });
    const mint: theme.Color = .{ 0.20, 0.83, 0.60, 1.0 };
    const sky: theme.Color = .{ 0.35, 0.80, 1.0, 1.0 };
    const amber: theme.Color = .{ 0.98, 0.75, 0.20, 1.0 };
    g_grid.addRow(1, mint, &.{ data_grid.CellValue.fromText("FENWICK-65K"), data_grid.CellValue.fromNumber(0.1, "0.1 US", mint), data_grid.CellValue.fromNumber(950.0, "950 K/S", sky), data_grid.CellValue.fromText("0 B") }) catch {};
    g_grid.addRow(2, mint, &.{ data_grid.CellValue.fromText("SPRING-120HZ"), data_grid.CellValue.fromNumber(0.9, "0.9 US", mint), data_grid.CellValue.fromNumber(480.0, "480 K/S", sky), data_grid.CellValue.fromText("0 B") }) catch {};
    g_grid.addRow(3, sky, &.{ data_grid.CellValue.fromText("BEZIER-TTF"), data_grid.CellValue.fromNumber(4.2, "4.2 US", sky), data_grid.CellValue.fromNumber(240.0, "240 K/S", sky), data_grid.CellValue.fromText("0 B") }) catch {};
    g_grid.addRow(4, sky, &.{ data_grid.CellValue.fromText("WIRE-128B"), data_grid.CellValue.fromNumber(0.25, "0.25 US", mint), data_grid.CellValue.fromNumber(390.0, "390 K/S", sky), data_grid.CellValue.fromText("0 B") }) catch {};
    g_grid.addRow(5, amber, &.{ data_grid.CellValue.fromText("TILED-SDF"), data_grid.CellValue.fromNumber(230.0, "0.23 MS", amber), data_grid.CellValue.fromNumber(4360.0, "4.3K FPS", sky), data_grid.CellValue.fromText("0 B") }) catch {};
    g_grid.sortByColumn(g_sort_col, g_sort_asc);

    g_toasts.reset();
    g_query_len = 0;
    g_dragging_split = false;
    g_ready = true;
    return 0;
}

pub export fn burin_wasm_cmd_ptr() [*]u8 {
    return &g_cmd_scratch;
}

pub export fn burin_wasm_ingest() i32 {
    const cmd = protocol.Command.fromBytes(&g_cmd_scratch) catch return -2;
    if (cmd.header.opcode == @backingInt(protocol.Opcode.set_viewport)) {
        const vp = cmd.payload.viewport;
        if (vp.width == 0 or vp.height == 0 or vp.width > MAX_WASM_W or vp.height > MAX_WASM_H) return -3;
    }
    g_kernel.ingest(&cmd) catch return -3;
    return 0;
}

pub export fn burin_wasm_resp_buf_ptr() [*]const u8 {
    return &g_resp_scratch;
}

pub export fn burin_wasm_json_buf_ptr() [*]const u8 {
    return &g_json_buf;
}

pub export fn burin_wasm_etch_dispatch() i32 {
    const count = g_etch.comp.dispatchBytes(&g_cmd_scratch) catch return -2;
    return @intCast(count);
}

pub export fn burin_wasm_etch_pop_response() i32 {
    const resp = g_etch.comp.popResponse() orelse return 0;
    g_resp_scratch = resp.toBytes();
    return 1;
}

pub export fn burin_wasm_etch_state_hash() u64 {
    return g_etch.comp.stateHash64();
}

const WasmJsonWriter = struct {
    buf: []u8,
    pos: usize = 0,

    pub fn writeAll(self: *WasmJsonWriter, bytes: []const u8) error{NoSpaceLeft}!void {
        if (self.pos + bytes.len > self.buf.len) return error.NoSpaceLeft;
        @memcpy(self.buf[self.pos .. self.pos + bytes.len], bytes);
        self.pos += bytes.len;
    }

    pub fn writeByte(self: *WasmJsonWriter, b: u8) error{NoSpaceLeft}!void {
        if (self.pos >= self.buf.len) return error.NoSpaceLeft;
        self.buf[self.pos] = b;
        self.pos += 1;
    }

    pub fn print(self: *WasmJsonWriter, comptime fmt: []const u8, args: anytype) error{NoSpaceLeft}!void {
        const written = std.fmt.bufPrint(self.buf[self.pos..], fmt, args) catch return error.NoSpaceLeft;
        self.pos += written.len;
    }
};

pub export fn burin_wasm_etch_semantic_json() u32 {
    var w: WasmJsonWriter = .{ .buf = &g_json_buf };
    g_etch.comp.writeSemanticJson(&w) catch return 0;
    return @intCast(w.pos);
}

pub export fn burin_wasm_html_buf_ptr() [*]const u8 {
    return &g_html_buf;
}

pub export fn burin_wasm_dom_patch_buf_ptr() [*]const u8 {
    return &g_dom_patch_buf;
}

pub export fn burin_wasm_etch_init_web_demo() i32 {
    g_etch.comp.initInPlace(960, 540);
    g_dom_resync = .{};
    g_island_phase = 0.0;

    var t1: [31]u8 = @splat(0);
    @memcpy(t1[0..3], "web");
    var seq: u32 = 1;
    var cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.create_surface), .seq = seq },
        .payload = .{ .create_surface = .{
            .surface_id = 1,
            .root_node_id = 10,
            .bounds = .{ 0, 0, 960, 540 },
            .title_len = 3,
            .title = t1,
        } },
    };
    cmd.finalize();
    _ = g_etch.comp.dispatch(&cmd) catch return -1;
    seq += 1;

    const specs = [_]struct { id: u32, role: layout.Role, text: []const u8, checked: bool }{
        .{ .id = 11, .role = .heading, .text = "burin", .checked = false },
        .{ .id = 12, .role = .link, .text = "docs", .checked = false },
        .{ .id = 13, .role = .link, .text = "canvas", .checked = false },
        .{ .id = 14, .role = .switch_ctrl, .text = "determ", .checked = true },
        .{ .id = 15, .role = .switch_ctrl, .text = "hdr", .checked = false },
        .{ .id = 16, .role = .canvas_island, .text = "webgl2", .checked = false },
        .{ .id = 18, .role = .text, .text = "filter", .checked = false },
        .{ .id = 17, .role = .input, .text = "filter", .checked = false },
    };
    for (specs) |sp| {
        var lbl: [7]u8 = @splat(0);
        const llen: u8 = @intCast(@min(sp.text.len, lbl.len));
        @memcpy(lbl[0..llen], sp.text[0..llen]);
        const flags: u32 = protocol.Command.FLAG_FOCUSABLE | (if (sp.checked) protocol.Command.FLAG_CHECKED else 0);
        var u: protocol.Command = .{
            .header = .{ .opcode = @backingInt(protocol.Opcode.upsert_node), .seq = seq },
            .payload = .{ .upsert_node = .{
                .node_id = sp.id,
                .parent_id = 10,
                .width = 280,
                .height = 44,
                .pos_x = 0,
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
                .dir = 0,
                .align_items = 1,
                .position_mode = 0,
                .role = @backingInt(sp.role),
                .flags = flags,
                .label_len = llen,
                .label = lbl,
            } },
        };
        u.finalize();
        _ = g_etch.comp.dispatch(&u) catch return -2;
        seq += 1;
    }

    g_etch.seq = seq;
    while (g_etch.comp.popResponse() != null) {}
    g_etch.comp.setNodeHref(12, "/overview") catch return -3;
    g_etch.comp.setNodeHref(13, "/canvas") catch return -3;
    g_etch.comp.navigate("/overview", false) catch return -4;
    return 0;
}

const WasmChunkedWriter = struct {
    buf: []u8,
    skip: usize = 0,
    seen: usize = 0,
    pos: usize = 0,

    pub fn writeAll(self: *WasmChunkedWriter, bytes: []const u8) error{NoSpaceLeft}!void {
        const start = self.seen;
        const end = start + bytes.len;
        self.seen = end;
        if (end <= self.skip) return;
        const src_off = if (self.skip > start) self.skip - start else 0;
        const avail = self.buf.len - self.pos;
        if (avail == 0) return;
        const copy_len = @min(avail, bytes.len - src_off);
        @memcpy(self.buf[self.pos .. self.pos + copy_len], bytes[src_off .. src_off + copy_len]);
        self.pos += copy_len;
    }

    pub fn writeByte(self: *WasmChunkedWriter, b: u8) error{NoSpaceLeft}!void {
        return self.writeAll(&.{b});
    }

    pub fn print(self: *WasmChunkedWriter, comptime fmt: []const u8, args: anytype) error{NoSpaceLeft}!void {
        var tmp: [512]u8 = undefined;
        const written = std.fmt.bufPrint(&tmp, fmt, args) catch return error.NoSpaceLeft;
        return self.writeAll(written);
    }
};

pub export fn burin_wasm_etch_ssr_html() u32 {
    var w: WasmJsonWriter = .{ .buf = &g_html_buf };
    g_etch.comp.writeSemanticHtmlWithOptions(&w, .{
        .title = "Burin Web Demo",
        .description = "Zero-VDOM Zig WASM SSR HTML5 with 128-byte binary DOM patches and WebGL2 canvas islands.",
        .canonical_url = "https://burin.dev/demo",
        .hydration_script_src = "./burin_dom.mjs",
    }) catch return 0xFFFF_FFFF;
    return @intCast(w.pos);
}

pub export fn burin_wasm_etch_ssr_html_chunk(offset: u32) u32 {
    var w: WasmChunkedWriter = .{ .buf = &g_html_buf, .skip = offset };
    g_etch.comp.writeSemanticHtmlWithOptions(&w, .{
        .title = "Burin Web Demo",
        .description = "Zero-VDOM Zig WASM SSR HTML5 with 128-byte binary DOM patches and WebGL2 canvas islands.",
        .canonical_url = "https://burin.dev/demo",
        .hydration_script_src = "./burin_dom.mjs",
    }) catch return 0;
    return @intCast(w.pos);
}

pub const WEBGL2_CANONICAL_VERTEX_GLSL: []const u8 = wasm_bridge.WEBGL2_UBER_VERTEX_GLSL;

pub const WEBGL2_CANONICAL_FRAGMENT_GLSL: []const u8 =
    \\#version 300 es
    \\precision highp float;
    \\in vec2 v_logical_pos;
    \\flat in vec4 v_rect;
    \\flat in vec4 v_radii;
    \\flat in vec4 v_fill_rgba;
    \\flat in vec4 v_border_rgba;
    \\flat in vec4 v_shadow_rgba;
    \\flat in vec4 v_clip_rect;
    \\flat in vec4 v_params;
    \\flat in uint v_kind;
    \\flat in uint v_flags;
    \\uniform sampler2D u_glyph_atlas;
    \\uniform sampler2D u_image_atlas;
    \\uniform vec2 u_glyph_atlas_size;
    \\uniform vec2 u_image_atlas_size;
    \\out vec4 fragColor;
    \\const uint KIND_BOX = 0u;
    \\const uint KIND_GLYPH = 1u;
    \\const uint KIND_BLUR = 2u;
    \\const uint KIND_GLOW = 3u;
    \\const uint KIND_SEGMENT = 4u;
    \\const uint KIND_ARC = 5u;
    \\const uint KIND_IMAGE = 6u;
    \\const uint FLAG_CLIP = 1u;
    \\const uint FLAG_GRADIENT = 2u;
    \\const uint FLAG_SPECULAR = 4u;
    \\float sdRoundedBox(vec2 p, vec2 b, float r) {
    \\    vec2 q = abs(p) - b + r;
    \\    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
    \\}
    \\float sdRoundedBox4(vec2 p, vec2 b, vec4 r) {
    \\    r.xy = (p.x > 0.0) ? r.yz : r.xw;
    \\    float rad = (p.y > 0.0) ? r.y : r.x;
    \\    vec2 q = abs(p) - b + rad;
    \\    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - rad;
    \\}
    \\float sdSegment(vec2 p, vec2 a, vec2 b) {
    \\    vec2 pa = p - a, ba = b - a;
    \\    float h = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-6), 0.0, 1.0);
    \\    return length(pa - ba * h);
    \\}
    \\void main() {
    \\    if ((v_flags & FLAG_CLIP) != 0u) {
    \\        if (v_logical_pos.x < v_clip_rect.x || v_logical_pos.y < v_clip_rect.y ||
    \\            v_logical_pos.x > v_clip_rect.x + v_clip_rect.z || v_logical_pos.y > v_clip_rect.y + v_clip_rect.w) {
    \\            discard;
    \\        }
    \\    }
    \\    if (v_kind == KIND_GLYPH) {
    \\        vec2 t = (v_logical_pos - v_rect.xy) / max(v_rect.zw, vec2(1e-4));
    \\        if (t.x < 0.0 || t.y < 0.0 || t.x > 1.0 || t.y > 1.0) discard;
    \\        vec2 atlas_sz = max(u_glyph_atlas_size, vec2(1.0));
    \\        vec2 uv = mix(v_radii.xy, v_radii.zw, t) / atlas_sz;
    \\        float cov = texture(u_glyph_atlas, uv).r;
    \\        fragColor = vec4(v_fill_rgba.rgb, v_fill_rgba.a * cov);
    \\    } else if (v_kind == KIND_BLUR) {
    \\        vec2 half_ext = v_rect.zw * 0.5;
    \\        vec2 center = v_rect.xy + half_ext;
    \\        vec4 r4 = clamp(v_radii, vec4(0.0), vec4(min(half_ext.x, half_ext.y)));
    \\        float sd = sdRoundedBox4(v_logical_pos - center, half_ext, r4);
    \\        float cov = clamp(0.5 - sd, 0.0, 1.0);
    \\        if (cov <= 0.001) discard;
    \\        float ty = clamp((v_logical_pos.y - v_rect.y) / max(v_rect.w, 1.0), 0.0, 1.0);
    \\        vec4 col = mix(v_fill_rgba, vec4(v_fill_rgba.rgb * 0.92 + v_shadow_rgba.rgb * 0.08, v_fill_rgba.a), ty);
    \\        if (v_params.x > 0.01 && v_border_rgba.a > 0.01) {
    \\            float inner = clamp(0.5 - (sd + v_params.x), 0.0, 1.0);
    \\            float ring = max(0.0, cov - inner) / max(cov, 1e-4);
    \\            col = mix(col, v_border_rgba, ring);
    \\        }
    \\        fragColor = vec4(col.rgb, col.a * cov);
    \\    } else if (v_kind == KIND_GLOW) {
    \\        vec2 half_ext = max(v_rect.zw * 0.5, vec2(1.0));
    \\        vec2 center = v_rect.xy + half_ext;
    \\        float d = length((v_logical_pos - center) / half_ext);
    \\        float t = clamp(1.0 - d, 0.0, 1.0);
    \\        float falloff = t * t * (3.0 - 2.0 * t);
    \\        if (falloff <= 0.001) discard;
    \\        fragColor = vec4(v_fill_rgba.rgb, v_fill_rgba.a * falloff);
    \\    } else if (v_kind == KIND_ARC) {
    \\        float sweep = clamp(v_radii.y, 0.0, 6.2831853);
    \\        if (sweep <= 1e-4) discard;
    \\        vec2 d = v_logical_pos - v_rect.xy;
    \\        float radius = v_rect.z;
    \\        float half_t = max(0.5, v_rect.w * 0.5);
    \\        float rel = mod(atan(d.y, d.x) - v_radii.x, 6.2831853);
    \\        float arc_d = abs(length(d) - radius);
    \\        if (rel > sweep) {
    \\            vec2 c0 = vec2(cos(v_radii.x), sin(v_radii.x)) * radius;
    \\            float end_a = v_radii.x + sweep;
    \\            vec2 c1 = vec2(cos(end_a), sin(end_a)) * radius;
    \\            arc_d = min(length(d - c0), length(d - c1));
    \\        }
    \\        float cov = clamp(0.5 - (arc_d - half_t), 0.0, 1.0);
    \\        vec4 out_col = vec4(v_fill_rgba.rgb, v_fill_rgba.a * cov);
    \\        float glow_r = max(v_radii.z, v_params.y);
    \\        if (glow_r > 0.5 && v_shadow_rgba.a > 0.001) {
    \\            float gt = clamp(1.0 - max(0.0, arc_d - half_t) / glow_r, 0.0, 1.0);
    \\            float ga = v_shadow_rgba.a * gt * gt * (1.0 - cov);
    \\            out_col = vec4(mix(v_shadow_rgba.rgb, out_col.rgb, clamp(out_col.a / max(out_col.a + ga, 1e-4), 0.0, 1.0)), min(1.0, out_col.a + ga));
    \\        }
    \\        if (out_col.a <= 0.001) discard;
    \\        fragColor = out_col;
    \\    } else if (v_kind == KIND_IMAGE) {
    \\        vec2 half_ext = v_rect.zw * 0.5;
    \\        vec2 center = v_rect.xy + half_ext;
    \\        float r = clamp(v_params.z, 0.0, min(half_ext.x, half_ext.y));
    \\        float sd = sdRoundedBox(v_logical_pos - center, half_ext, r);
    \\        float cov = clamp(0.5 - sd, 0.0, 1.0);
    \\        if (cov <= 0.001) discard;
    \\        vec2 t = clamp((v_logical_pos - v_rect.xy) / max(v_rect.zw, vec2(1e-4)), 0.0, 1.0);
    \\        vec2 img_sz = max(u_image_atlas_size, vec2(1.0));
    \\        vec2 uv = mix(v_radii.xy, v_radii.zw, t) / img_sz;
    \\        vec4 tex = texture(u_image_atlas, uv) * v_fill_rgba;
    \\        if (v_params.x > 0.01 && v_border_rgba.a > 0.01) {
    \\            float inner = clamp(0.5 - (sd + v_params.x), 0.0, 1.0);
    \\            float ring = max(0.0, cov - inner) / max(cov, 1e-4);
    \\            float ba = clamp(v_border_rgba.a * ring, 0.0, 1.0);
    \\            float out_a = ba + tex.a * (1.0 - ba);
    \\            vec3 out_rgb = (v_border_rgba.rgb * ba + tex.rgb * tex.a * (1.0 - ba)) / max(out_a, 1e-4);
    \\            tex = vec4(out_rgb, out_a);
    \\        }
    \\        fragColor = vec4(tex.rgb, tex.a * cov);
    \\    } else if (v_kind == KIND_SEGMENT) {
    \\        float r = max(0.5, v_params.x * 0.5);
    \\        float d = sdSegment(v_logical_pos, v_rect.xy, v_rect.zw);
    \\        float cov = clamp(0.5 + (r - d), 0.0, 1.0);
    \\        if (cov <= 0.001) discard;
    \\        fragColor = vec4(v_fill_rgba.rgb, v_fill_rgba.a * cov);
    \\    } else {
    \\        vec2 half_ext = v_rect.zw * 0.5;
    \\        vec2 center = v_rect.xy + half_ext;
    \\        vec4 r4 = clamp(v_radii, vec4(0.0), vec4(min(half_ext.x, half_ext.y)));
    \\        float sd = sdRoundedBox4(v_logical_pos - center, half_ext, r4);
    \\        float cov = clamp(0.5 - sd, 0.0, 1.0);
    \\        bool has_grad = (v_flags & FLAG_GRADIENT) != 0u;
    \\        bool has_spec = (v_flags & FLAG_SPECULAR) != 0u;
    \\        float sh_blur = v_params.y;
    \\        vec2 sh_off = (!has_grad && !has_spec) ? v_params.zw : vec2(0.0);
    \\        float sh_a = 0.0;
    \\        if (sh_blur > 0.5 && v_shadow_rgba.a > 0.001) {
    \\            float sh_d = sdRoundedBox4((v_logical_pos - center) - sh_off, half_ext, r4);
    \\            float st = clamp(1.0 - max(0.0, sh_d) / (sh_blur * 1.6), 0.0, 1.0);
    \\            sh_a = v_shadow_rgba.a * st * st * (1.0 - cov);
    \\        }
    \\        vec4 col = v_fill_rgba;
    \\        if (has_grad) {
    \\            float gy = clamp((v_logical_pos.y - v_rect.y) / max(v_rect.w, 1.0), 0.0, 1.0);
    \\            col = mix(v_fill_rgba, v_border_rgba, gy);
    \\        }
    \\        if (!has_grad && v_params.x > 0.01 && v_border_rgba.a > 0.01) {
    \\            float inner = clamp(0.5 - (sd + v_params.x), 0.0, 1.0);
    \\            float ring = max(0.0, cov - inner) / max(cov, 1e-4);
    \\            col = mix(col, v_border_rgba, ring);
    \\        }
    \\        if (has_spec && (v_logical_pos.y - v_rect.y) < 3.0 && v_params.w > 0.001) {
    \\            float spec = clamp(1.0 - (v_logical_pos.y - v_rect.y) / 3.0, 0.0, 1.0) * clamp(v_params.w, 0.0, 1.0) * 0.35;
    \\            col.rgb = min(vec3(1.0), col.rgb + vec3(spec));
    \\        }
    \\        float box_a = col.a * cov;
    \\        float total_a = min(1.0, box_a + sh_a);
    \\        if (total_a <= 0.001) discard;
    \\        vec3 rgb = (col.rgb * box_a + v_shadow_rgba.rgb * sh_a) / max(total_a, 1e-4);
    \\        fragColor = vec4(rgb, total_a);
    \\    }
    \\}
;

const DomResyncCursor = struct {
    active: bool = false,
    emitted_begin: bool = false,
    order_pos: u32 = 0,
    href_pos: u32 = 0,
    emitted_focus: bool = false,
    pending_routes: [32]dom_patch.DomPatch = undefined,
    pending_route_len: u8 = 0,
    pending_route_pos: u8 = 0,
};

var g_dom_resync: DomResyncCursor = .{};

fn findSurfaceIdForNode(comp: *const @TypeOf(g_etch.comp), node_id: u32) u32 {
    if (node_id == 0) return 0;
    var cur = comp.kernel.arena.findIndexById(node_id) orelse return 0;
    var guard: u32 = 0;
    while (cur != layout.INVALID_INDEX and guard < layout.MAX_NODES) : (guard += 1) {
        const n = &comp.kernel.arena.nodes[cur];
        if (!n.alive) break;
        for (&comp.surfaces) |*s| {
            if (s.alive and s.root_node_id == n.id) return s.surface_id;
        }
        cur = n.parent_idx;
    }
    return comp.focused_surface;
}

fn beginWasmDomResync() void {
    if (g_etch.comp.kernel.layout_dirty) {
        g_etch.comp.kernel.arena.computeLayout(
            @floatFromInt(g_etch.comp.kernel.viewport_w),
            @floatFromInt(g_etch.comp.kernel.viewport_h),
        );
        g_etch.comp.kernel.layout_dirty = false;
    }
    var preserved_routes: [32]dom_patch.DomPatch = undefined;
    var preserved_len: u8 = 0;
    while (g_dom_resync.pending_route_pos < g_dom_resync.pending_route_len) : (g_dom_resync.pending_route_pos += 1) {
        if (preserved_len < preserved_routes.len) {
            preserved_routes[preserved_len] = g_dom_resync.pending_routes[g_dom_resync.pending_route_pos];
            preserved_len += 1;
        }
    }
    while (g_etch.comp.dom_patches.pop()) |p| {
        if (p.op == @backingInt(dom_patch.PatchOp.push_route) or p.op == @backingInt(dom_patch.PatchOp.replace_route)) {
            if (preserved_len < preserved_routes.len) {
                preserved_routes[preserved_len] = p;
                preserved_len += 1;
            }
        }
    }
    g_etch.comp.dom_patches.clear();
    g_dom_resync = .{
        .active = true,
        .emitted_begin = false,
        .order_pos = 0,
        .href_pos = 0,
        .emitted_focus = false,
        .pending_routes = preserved_routes,
        .pending_route_len = preserved_len,
        .pending_route_pos = 0,
    };
}

fn drainWasmDomPatchesPaginated(out_bytes: []u8) usize {
    var written: usize = 0;
    if (g_etch.comp.dom_patches.overflowed) {
        beginWasmDomResync();
    } else if (g_dom_resync.active and g_etch.comp.dom_patches.count > 0) {
        // A mutation arrived between resync pages; restart the snapshot while preserving queued route operations.
        beginWasmDomResync();
    } else if (!g_dom_resync.active) {
        return g_etch.comp.dom_patches.drainBytes(out_bytes);
    }

    if (g_dom_resync.order_pos > g_etch.comp.kernel.arena.order_len) {
        g_dom_resync.order_pos = g_etch.comp.kernel.arena.order_len;
    }
    const comp_root_id: u32 = 0xFFFF_FFFE;
    while (g_dom_resync.active and written + 128 <= out_bytes.len) {
        if (g_dom_resync.pending_route_pos < g_dom_resync.pending_route_len) {
            const rp = g_dom_resync.pending_routes[g_dom_resync.pending_route_pos];
            g_dom_resync.pending_route_pos += 1;
            @memcpy(out_bytes[written .. written + 128], rp.asBytes());
            written += 128;
            continue;
        }
        if (!g_dom_resync.emitted_begin) {
            const p = dom_patch.DomPatch.initText(
                .resync,
                0,
                0,
                g_etch.comp.focused_surface,
                0,
                dom_patch.DomPatch.FLAG_RESYNC_BEGIN,
                .{ 0, 0, 0, 0 },
                g_etch.comp.route.pathSlice(),
            );
            @memcpy(out_bytes[written .. written + 128], p.asBytes());
            written += 128;
            g_dom_resync.emitted_begin = true;
            continue;
        }

        var emitted_node = false;
        while (g_dom_resync.order_pos < g_etch.comp.kernel.arena.order_len) {
            const idx = g_etch.comp.kernel.arena.order_buf[g_dom_resync.order_pos];
            g_dom_resync.order_pos += 1;
            const nd = &g_etch.comp.kernel.arena.nodes[idx];
            if (!nd.alive or nd.id == comp_root_id) continue;
            const parent_id: u32 = if (nd.parent_idx == layout.INVALID_INDEX) 0 else blk: {
                const pid = g_etch.comp.kernel.arena.nodes[nd.parent_idx].id;
                break :blk if (pid == comp_root_id) 0 else pid;
            };
            const sid = findSurfaceIdForNode(&g_etch.comp, nd.id);
            var pflags: u8 = 0;
            if (nd.style.checked) pflags |= dom_patch.DomPatch.FLAG_CHECKED;
            if (nd.style.focusable) pflags |= dom_patch.DomPatch.FLAG_FOCUSABLE;
            if (g_etch.comp.focused_node == nd.id) pflags |= dom_patch.DomPatch.FLAG_FOCUSED;
            const p = dom_patch.DomPatch.initText(
                .insert_node,
                nd.id,
                parent_id,
                sid,
                @backingInt(nd.style.role),
                pflags,
                nd.presentedRect(),
                nd.labelSlice(),
            );
            @memcpy(out_bytes[written .. written + 128], p.asBytes());
            written += 128;
            emitted_node = true;
            break;
        }
        if (emitted_node) continue;

        var emitted_href = false;
        while (g_dom_resync.href_pos < g_etch.comp.hrefs.entries.len) {
            const h_idx = g_dom_resync.href_pos;
            g_dom_resync.href_pos += 1;
            const entry = &g_etch.comp.hrefs.entries[h_idx];
            if (!entry.occupied) continue;
            const sid = findSurfaceIdForNode(&g_etch.comp, entry.node_id);
            const p = dom_patch.DomPatch.initText(
                .set_href,
                entry.node_id,
                0,
                sid,
                @backingInt(layout.Role.link),
                0,
                .{ 0, 0, 0, 0 },
                entry.slice(),
            );
            @memcpy(out_bytes[written .. written + 128], p.asBytes());
            written += 128;
            emitted_href = true;
            break;
        }
        if (emitted_href) continue;

        if (!g_dom_resync.emitted_focus) {
            g_dom_resync.emitted_focus = true;
            var p: dom_patch.DomPatch = undefined;
            if (g_etch.comp.focused_node != 0) {
                if (g_etch.comp.kernel.arena.findIndexById(g_etch.comp.focused_node)) |fidx| {
                    const fnd = &g_etch.comp.kernel.arena.nodes[fidx];
                    const sid = findSurfaceIdForNode(&g_etch.comp, fnd.id);
                    var pflags: u8 = dom_patch.DomPatch.FLAG_FOCUSED;
                    if (fnd.style.checked) pflags |= dom_patch.DomPatch.FLAG_CHECKED;
                    if (fnd.style.focusable) pflags |= dom_patch.DomPatch.FLAG_FOCUSABLE;
                    p = dom_patch.DomPatch.initText(
                        .set_focus,
                        fnd.id,
                        0,
                        sid,
                        @backingInt(fnd.style.role),
                        pflags,
                        fnd.presentedRect(),
                        "",
                    );
                } else {
                    p = dom_patch.DomPatch.initText(.set_focus, 0, 0, g_etch.comp.focused_surface, 0, 0, .{ 0, 0, 0, 0 }, "");
                }
            } else {
                p = dom_patch.DomPatch.initText(.set_focus, 0, 0, g_etch.comp.focused_surface, 0, 0, .{ 0, 0, 0, 0 }, "");
            }
            @memcpy(out_bytes[written .. written + 128], p.asBytes());
            written += 128;
            continue;
        }

        const end_p = dom_patch.DomPatch.initText(
            .resync,
            0,
            0,
            g_etch.comp.focused_surface,
            0,
            dom_patch.DomPatch.FLAG_RESYNC_END,
            .{ 0, 0, 0, 0 },
            g_etch.comp.route.pathSlice(),
        );
        @memcpy(out_bytes[written .. written + 128], end_p.asBytes());
        written += 128;
        g_dom_resync = .{};
        break;
    }
    return written;
}

pub export fn burin_wasm_etch_drain_dom_patches() u32 {
    return @intCast(drainWasmDomPatchesPaginated(&g_dom_patch_buf));
}

pub export fn burin_wasm_etch_resync_dom() u32 {
    beginWasmDomResync();
    return @intCast(drainWasmDomPatchesPaginated(&g_dom_patch_buf));
}

pub export fn burin_wasm_webgl2_vert_glsl_ptr() [*]const u8 {
    return WEBGL2_CANONICAL_VERTEX_GLSL.ptr;
}

pub export fn burin_wasm_webgl2_vert_glsl_len() u32 {
    return @intCast(WEBGL2_CANONICAL_VERTEX_GLSL.len);
}

pub export fn burin_wasm_webgl2_frag_glsl_ptr() [*]const u8 {
    return WEBGL2_CANONICAL_FRAGMENT_GLSL.ptr;
}

pub export fn burin_wasm_webgl2_frag_glsl_len() u32 {
    return @intCast(WEBGL2_CANONICAL_FRAGMENT_GLSL.len);
}

pub export fn burin_wasm_etch_navigate(ptr: [*]const u8, len: u32) i32 {
    if (len == 0 or len > 92) return -2;
    g_etch.comp.navigate(ptr[0..len], false) catch return -2;
    return 0;
}

pub export fn burin_wasm_etch_set_node_href(node_id: u32, ptr: [*]const u8, len: u32) i32 {
    if (len == 0 or len > 92) return -2;
    g_etch.comp.setNodeHref(node_id, ptr[0..len]) catch |err| switch (err) {
        error.InvalidUrl => return -2,
        error.TableFull => return -3,
        error.InvalidNode => return -4,
    };
    return 0;
}

pub export fn burin_wasm_etch_invoke_node(node_id: u32) i32 {
    const action_kind: protocol.ActionKind = blk: {
        if (g_etch.comp.kernel.arena.findIndexById(node_id)) |idx| {
            if (g_etch.comp.kernel.arena.nodes[idx].style.role == .switch_ctrl) {
                break :blk .toggle;
            }
        }
        break :blk .click;
    };
    var cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.invoke_node), .seq = g_etch.seq },
        .payload = .{ .invoke_node = .{ .node_id = node_id, .action = @backingInt(action_kind) } },
    };
    g_etch.seq +%= 1;
    cmd.finalize();
    const emitted = g_etch.comp.dispatch(&cmd) catch return -2;
    var saw_err = false;
    var i: u32 = 0;
    while (i < emitted) : (i += 1) {
        if (g_etch.comp.outbox.popBack()) |resp| {
            if (resp.header.kind == @backingInt(protocol.ResponseKind.err)) saw_err = true;
        }
    }
    return if (saw_err) -4 else 0;
}

pub export fn burin_wasm_etch_focus_node(node_id: u32) i32 {
    if (node_id == 0) {
        g_etch.comp.focused_node = 0;
        _ = g_etch.comp.dom_patches.push(
            dom_patch.DomPatch.initText(.set_focus, 0, 0, g_etch.comp.focused_surface, 0, 0, .{ 0, 0, 0, 0 }, ""),
        );
        return 0;
    }
    var cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.invoke_node), .seq = g_etch.seq },
        .payload = .{ .invoke_node = .{ .node_id = node_id, .action = @backingInt(protocol.ActionKind.focus) } },
    };
    g_etch.seq +%= 1;
    cmd.finalize();
    const emitted = g_etch.comp.dispatch(&cmd) catch return -2;
    var saw_err = false;
    var i: u32 = 0;
    while (i < emitted) : (i += 1) {
        if (g_etch.comp.outbox.popBack()) |resp| {
            if (resp.header.kind == @backingInt(protocol.ResponseKind.err)) saw_err = true;
        }
    }
    return if (saw_err) -4 else 0;
}

pub export fn burin_wasm_etch_set_value(node_id: u32, ptr: [*]const u8, len: u32) i32 {
    if (len > 63) return -2;
    var txt: [63]u8 = @splat(0);
    if (len > 0) @memcpy(txt[0..len], ptr[0..len]);
    var cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.invoke_node), .seq = g_etch.seq },
        .payload = .{ .invoke_node = .{
            .node_id = node_id,
            .action = @backingInt(protocol.ActionKind.set_value),
            .text_len = @intCast(len),
            .text = txt,
        } },
    };
    g_etch.seq +%= 1;
    cmd.finalize();
    const emitted = g_etch.comp.dispatch(&cmd) catch return -2;
    var saw_err = false;
    var i: u32 = 0;
    while (i < emitted) : (i += 1) {
        if (g_etch.comp.outbox.popBack()) |resp| {
            if (resp.header.kind == @backingInt(protocol.ResponseKind.err)) saw_err = true;
        }
    }
    return if (saw_err) -4 else 0;
}

pub export fn burin_wasm_etch_island_instances_ptr() [*]const u8 {
    return @ptrCast(&g_island_instances);
}

pub export fn burin_wasm_etch_island_step(width: f32, height: f32, dt_ns: u64) u32 {
    const w = if (std.math.isFinite(width) and width > 16.0) width else 640.0;
    const h = if (std.math.isFinite(height) and height > 16.0) height else 360.0;
    const dt_s: f32 = @floatCast(@min(@as(f64, @floatFromInt(dt_ns)) / 1_000_000_000.0, 0.05));
    g_island_phase += dt_s * 1.8;

    const hash_bits = g_etch.comp.stateHash64();
    const full_route = g_etch.comp.route.pathSlice();
    const route_end = std.mem.indexOfAny(u8, full_route, "?#") orelse full_route.len;
    const route = full_route[0..route_end];
    const is_telemetry = std.mem.eql(u8, route, "/telemetry");
    const is_canvas = std.mem.eql(u8, route, "/canvas");

    var count: u32 = 0;
    const bars: u32 = 24;
    const pad: f32 = 24.0;
    const gap: f32 = 6.0;
    const bar_w = @max(6.0, (w - pad * 2.0 - gap * @as(f32, @floatFromInt(bars - 1))) / @as(f32, @floatFromInt(bars)));

    var i: u32 = 0;
    while (i < bars) : (i += 1) {
        const fi: f32 = @floatFromInt(i);
        const seed_shift: f32 = @floatFromInt((hash_bits >> @intCast(i % 48)) & 0x7);
        const wave = 0.5 + 0.45 * @sin(g_island_phase + fi * (if (is_telemetry) @as(f32, 0.45) else @as(f32, 0.28)) + seed_shift * 0.25);
        const bar_h = @max(14.0, (h - 96.0) * wave);
        const x = pad + fi * (bar_w + gap);
        const y = h - pad - bar_h;
        const fill: [4]f32 = if (is_canvas)
            .{ 0.20, 0.83, 0.60, 0.92 }
        else if (is_telemetry)
            .{ 0.98, 0.65, 0.24, 0.92 }
        else
            .{ 0.22, 0.74, 0.97, 0.92 };

        g_island_instances[count] = .{
            .rect = .{ x, y, bar_w, bar_h },
            .radii = .{ 5, 5, 2, 2 },
            .fill_rgba = fill,
            .border_rgba = .{ 1.0, 1.0, 1.0, 0.14 },
            .border_width = 1.0,
            .node_id = 1000 + i,
            .z_order = count,
        };
        count += 1;
    }

    const cx = w * 0.5;
    const cy = h * 0.34;
    var orb: u32 = 0;
    while (orb < 8) : (orb += 1) {
        const ang = g_island_phase * 0.9 + @as(f32, @floatFromInt(orb)) * (std.math.pi * 2.0 / 8.0);
        const rx = cx + @cos(ang) * (w * 0.26) - 9.0;
        const ry = cy + @sin(ang) * (h * 0.20) - 9.0;
        g_island_instances[count] = .{
            .rect = .{ rx, ry, 18.0, 18.0 },
            .radii = .{ 9, 9, 9, 9 },
            .fill_rgba = .{ 0.96, 0.98, 1.0, 0.85 },
            .border_rgba = .{ 0.22, 0.74, 0.97, 0.95 },
            .border_width = 2.0,
            .node_id = 2000 + orb,
            .z_order = count,
        };
        count += 1;
    }
    return count;
}

pub export fn burin_wasm_set_mode(mode: u32) void {
    g_mode = if (mode < MODE_COUNT) mode else MODE_ATELIER;
    g_dragging_split = false;
    g_game_keys = .{};
    g_game_manual = false;
    if (g_mode == MODE_AETHER_BALL) {
        g_game.reset(.aether_ball);
    } else if (g_mode == MODE_PIXEL_CHASE) {
        g_game.reset(.pixel_chase);
    } else if (g_mode == MODE_SANCTUM_FPS) {
        g_game.reset(.sanctum_fps);
    }
}

pub export fn burin_wasm_get_mode() u32 {
    return g_mode;
}

pub export fn burin_wasm_cursor_kind() u32 {
    return @backingInt(g_last_cursor);
}

pub export fn burin_wasm_game_state_ptr() [*]const f32 {
    return &g_game.gpu_uniforms;
}

pub export fn burin_wasm_fps_look(dyaw: f32, dpitch: f32) void {
    g_game.addFpsLook(dyaw, dpitch);
}

pub export fn burin_wasm_set_paused(paused: u32) void {
    g_game.paused = (paused != 0);
}

pub export fn burin_wasm_set_game_keys(mask: u8, manual: u32) void {
    g_game_keys = @bitCast(mask);
    g_game_manual = (manual != 0);
}

pub export fn burin_wasm_set_fx_mode(fx: u32) void {
    apps_studio.g_phantasm_fx = @intCast(fx % 10);
}

pub export fn burin_wasm_wheel(delta_y: f32) void {
    if (g_mode == MODE_ATELIER) {
        g_classic.atelier_px = std.math.clamp(g_classic.atelier_px - delta_y * 0.25, 48.0, 1200.0);
    } else if (g_mode == MODE_ORBITAL) {
        g_classic.orb_zoom = std.math.clamp(g_classic.orb_zoom - delta_y * 0.0008, 0.55, 1.85);
    } else if (g_mode == MODE_SPRING_NET) {
        g_zoom_norm = std.math.clamp(g_zoom_norm + delta_y * 0.00055, 0.0, 1.0);
    } else if (g_mode == MODE_ATELIER_LAB) {
        g_atelier_scroll_x = std.math.clamp(g_atelier_scroll_x + delta_y * 0.25, 0.0, 260.0);
    }
}

pub export fn burin_wasm_pointer_down(x: f32, y: f32) void {
    if (!g_ready) return;
    g_pointer_x = x;
    g_pointer_y = y;
    g_pointer_active = true;

    switch (g_mode) {
        MODE_ATELIER => {
            if (x >= 718.0 and x <= 926.0) {
                if (y >= 212.0 and y <= 246.0) g_classic.atelier_show_bands = !g_classic.atelier_show_bands else if (y >= 256.0 and y <= 290.0) g_classic.atelier_show_pts = !g_classic.atelier_show_pts else if (y >= 324.0 and y <= 354.0) g_classic.atelier_px = 48.0 + std.math.clamp((x - 718.0) / 208.0, 0.0, 1.0) * 1152.0 else if (y >= 464.0 and y <= 500.0) g_classic.atelier_overflow_fit = !g_classic.atelier_overflow_fit;
            }
        },
        MODE_APEX => {
            if (y >= 462.0 and y <= 504.0) {
                if (x >= 716.0 and x <= 818.0) {
                    g_classic.apex_pos_btc += 0.25;
                    g_classic.apex_price += 18.4;
                } else if (x >= 826.0 and x <= 928.0) {
                    g_classic.apex_pos_btc -= 0.25;
                    g_classic.apex_price -= 16.2;
                }
            }
        },
        MODE_PRISM => {
            if (y >= 464.0 and y <= 520.0) {
                if (x >= 224.0 and x <= 394.0) {
                    g_classic.prism_col_idx = @intCast(@min(4, @as(u32, @intFromFloat(@max(0.0, (x - 224.0) / 34.0)))));
                } else if (x >= 414.0 and x <= 540.0) {
                    g_classic.prism_sym = if (g_classic.prism_sym == 8) 12 else if (g_classic.prism_sym == 12) 4 else 8;
                } else if (x >= 552.0 and x <= 642.0) {
                    g_classic.seedPrismLotus();
                } else if (x >= 652.0 and x <= 736.0) {
                    g_classic.clearPrism();
                }
            } else if (x >= 144.0 and x <= 816.0 and y >= 48.0 and y <= 448.0) {
                g_classic.prism_drawing = true;
                g_classic.prism_prev_x = (x - 144.0) * 0.5;
                g_classic.prism_prev_y = (y - 48.0) * 0.5;
            }
        },
        MODE_LUMEN => {
            if (x >= 20.0 and x <= 690.0 and y >= 44.0 and y <= 400.0) {
                g_classic.lumen_dragging_wipe = true;
                g_classic.lumen_wipe = std.math.clamp((x - 20.0) / 670.0, 0.04, 0.96);
            } else if (y >= 414.0 and y <= 522.0 and x >= 20.0 and x <= 690.0) {
                g_classic.lumen_scene = @intCast(@min(2, @as(u32, @intFromFloat(@max(0.0, (x - 20.0) / 228.0)))));
            } else if (x >= 718.0 and x <= 930.0) {
                if (y >= 104.0 and y <= 132.0) {
                    g_classic.lumen_look = @intCast(@min(3, @as(u32, @intFromFloat(@max(0.0, (x - 718.0) / 53.0)))));
                } else if (y >= 152.0 and y <= 370.0) {
                    const si: usize = @min(3, @as(usize, @intFromFloat(@max(0.0, (y - 152.0) / 54.0))));
                    const v = std.math.clamp((x - 720.0) / 206.0, 0.0, 1.0);
                    if (si == 0) g_classic.lumen_exposure = v else if (si == 1) g_classic.lumen_contrast = v else if (si == 2) g_classic.lumen_warmth = v else g_classic.lumen_vignette = v;
                }
            }
        },
        MODE_ORBITAL => {
            if (x >= 18.0 and x <= 592.0 and y >= 44.0 and y <= 524.0) {
                g_classic.orb_dragging = true;
                g_classic.orb_drag_x = x;
                g_classic.orb_drag_y = y;
            } else if (y >= 390.0 and y <= 490.0 and x >= 620.0 and x <= 930.0) {
                const ki: usize = @min(2, @as(usize, @intFromFloat(@max(0.0, (x - 620.0) / 106.0))));
                if (ki == 0) g_classic.knob_freq = @mod(g_classic.knob_freq + 0.2, 1.0) else if (ki == 1) g_classic.knob_phase = @mod(g_classic.knob_phase + 0.2, 1.0) else g_classic.knob_orbit = @mod(g_classic.knob_orbit + 0.2, 1.0);
            }
        },
        MODE_POP => {
            if (y >= 464.0 and y <= 516.0) {
                const bi: usize = @min(3, @as(usize, @intFromFloat(@max(0.0, (x - 22.0) / 234.0))));
                if (bi == 0) {
                    g_classic.pop_gravity = -g_classic.pop_gravity;
                    g_classic.pop_zero_g = false;
                    g_classic.pop_score += 8;
                } else if (bi == 1) {
                    for (&g_classic.balls) |*b| {
                        b.vx += (b.x - 480.0) * 1.4;
                        b.vy -= 360.0;
                    }
                    g_classic.pop_score += 12;
                } else if (bi == 2) {
                    for (&g_classic.balls) |*b| {
                        b.col_idx = (b.col_idx + 1) % 5;
                    }
                    g_classic.pop_score += 5;
                } else {
                    g_classic.pop_zero_g = !g_classic.pop_zero_g;
                }
            } else if (x >= 22.0 and x <= 938.0 and y >= 76.0 and y <= 444.0) {
                for (&g_classic.balls) |*b| {
                    const dx = b.x - x;
                    const dy = b.y - y;
                    const d = @sqrt(dx * dx + dy * dy + 25.0);
                    b.vx += (dx / d) * 320.0;
                    b.vy += (dy / d) * 320.0;
                }
                g_classic.pop_score += 4;
            }
        },
        MODE_ATELIER_LAB => {
            if (x >= 520.0 and x <= 900.0 and y >= 450.0 and y <= 496.0) {
                g_atelier_box_w = std.math.clamp(160.0 + ((x - 520.0) / 380.0) * 220.0, 160.0, 380.0);
            }
        },
        MODE_MYCELIUM => {
            if (x >= 18.0 and x <= 690.0 and y >= 62.0 and y <= 524.0) {
                dropMyceliumSpore(x, y);
            } else if (x >= 716.0 and x <= 926.0 and y >= 346.0 and y <= 386.0) {
                const a = g_phase * 2.3 + @as(f32, @floatFromInt(g_myc_iq));
                dropMyceliumSpore(354.0 + @cos(a) * 195.0, 292.0 + @sin(a * 1.3) * 145.0);
            } else if (x >= 716.0 and x <= 926.0 and y >= 400.0 and y <= 440.0) {
                g_myc_species = (g_myc_species + 1) % 4;
                g_myc_gen += 1;
                g_myc_iq += 11;
            } else if (x >= 716.0 and x <= 926.0 and y >= 454.0 and y <= 494.0) {
                resetMyceliumDish();
            }
        },
        MODE_PHANTASM => {
            if (x >= 18.0 and x <= 690.0 and y >= 60.0 and y <= 524.0) {
                apps_studio.g_phantasm_pulse_x = (x - 18.0) * 0.5;
                apps_studio.g_phantasm_pulse_y = (y - 60.0) * 0.5;
                apps_studio.g_phantasm_pulse_ttl = 1.0;
            } else if (x >= 706.0 and x <= 936.0) {
                if (y >= 254.0 and y <= 298.0) {
                    apps_studio.g_phantasm_fx = (apps_studio.g_phantasm_fx + 1) % 10;
                } else if (y >= 306.0 and y <= 350.0) {
                    apps_studio.g_phantasm_text_fx = (apps_studio.g_phantasm_text_fx + 1) % 6;
                } else if (y >= 358.0 and y <= 402.0) {
                    apps_studio.g_phantasm_chroma = !apps_studio.g_phantasm_chroma;
                } else if (y >= 410.0 and y <= 454.0) {
                    apps_studio.g_phantasm_freeze = !apps_studio.g_phantasm_freeze;
                } else if (y >= 462.0 and y <= 506.0) {
                    apps_studio.clearPhantasmMirror();
                }
            }
        },
        MODE_ETCH => g_etch.handlePointerDown(x, y),
        else => {},
    }
}

pub export fn burin_wasm_pointer_move(x: f32, y: f32) void {
    if (!g_ready) return;
    g_pointer_x = x;
    g_pointer_y = y;
    g_pointer_active = true;
    if (g_mode == MODE_PRISM and g_classic.prism_drawing) {
        const nx = std.math.clamp((x - 144.0) * 0.5, 1.0, 334.0);
        const ny = std.math.clamp((y - 48.0) * 0.5, 1.0, 198.0);
        g_classic.paintPrismStroke(g_classic.prism_prev_x, g_classic.prism_prev_y, nx, ny, g_classic.prism_col_idx);
        g_classic.prism_prev_x = nx;
        g_classic.prism_prev_y = ny;
    } else if (g_mode == MODE_LUMEN and g_classic.lumen_dragging_wipe) {
        g_classic.lumen_wipe = std.math.clamp((x - 20.0) / 670.0, 0.04, 0.96);
    } else if (g_mode == MODE_ORBITAL and g_classic.orb_dragging) {
        g_classic.orb_yaw += (x - g_classic.orb_drag_x) * 0.012;
        g_classic.orb_pitch = std.math.clamp(g_classic.orb_pitch + (y - g_classic.orb_drag_y) * 0.008, -0.7, 0.7);
        g_classic.orb_drag_x = x;
        g_classic.orb_drag_y = y;
    }
}

pub export fn burin_wasm_pointer_up() void {
    g_dragging_split = false;
    g_classic.prism_drawing = false;
    g_classic.lumen_dragging_wipe = false;
    g_classic.orb_dragging = false;
}

pub export fn burin_wasm_key_char(ch: u8) void {
    if (!g_ready) return;
    if (g_mode == MODE_ATELIER) {
        if (ch >= 0x20 and ch <= 0x7E and g_classic.atelier_len < g_classic.atelier_word.len) {
            g_classic.atelier_word[g_classic.atelier_len] = ch;
            g_classic.atelier_len += 1;
        }
        return;
    }
    if (g_mode == MODE_PHANTASM) {
        if ((ch >= 0x20 and ch <= 0x7E) or ch == '\n') {
            if (apps_studio.g_phantasm_len < apps_studio.g_phantasm_buf.len) {
                apps_studio.g_phantasm_buf[apps_studio.g_phantasm_len] = ch;
                apps_studio.g_phantasm_len += 1;
            }
        }
        return;
    }
    if (ch >= 0x20 and ch <= 0x7E and g_query_len < g_query.len) {
        g_query[g_query_len] = ch;
        g_query_len += 1;
    }
}

pub export fn burin_wasm_key_enter() void {
    if (!g_ready) return;
    if (g_mode == MODE_PHANTASM and apps_studio.g_phantasm_len < apps_studio.g_phantasm_buf.len) {
        apps_studio.g_phantasm_buf[apps_studio.g_phantasm_len] = '\n';
        apps_studio.g_phantasm_len += 1;
    }
}

/// Supports 0-char Backspace cleanly (can delete all the way to 0 characters).
pub export fn burin_wasm_key_backspace() void {
    if (!g_ready) return;
    if (g_mode == MODE_ATELIER) {
        if (g_classic.atelier_len > 0) g_classic.atelier_len -= 1;
        return;
    }
    if (g_mode == MODE_PHANTASM) {
        if (apps_studio.g_phantasm_len > 0) apps_studio.g_phantasm_len -= 1;
        return;
    }
    if (g_query_len > 0) g_query_len -= 1;
}

pub export fn burin_wasm_toggle_theme() void {
    g_dark_mode = !g_dark_mode;
}

pub export fn burin_wasm_step(dt_ns: u64) u32 {
    const dt_s: f32 = @floatCast(@as(f64, @floatFromInt(@min(dt_ns, 50_000_000))) / 1_000_000_000.0);
    g_phase += dt_s * 1.4;
    g_toasts.step(dt_s);

    if (g_mode == MODE_POP) {
        g_classic.stepPop(dt_s, g_pointer_x, g_pointer_y, g_pointer_active);
    } else if (g_mode == MODE_MYCELIUM) {
        stepMyceliumOrganism(dt_s);
    } else if (g_mode == MODE_PHANTASM) {
        apps_studio.stepPhantasmMirror(dt_s, g_phase, g_pointer_x, g_pointer_y, &g_atlas);
    } else if (g_mode == MODE_SPRING_NET) {
        stepMyceliumCloth(dt_s);
    } else if (g_mode == MODE_AETHER_BALL or g_mode == MODE_PIXEL_CHASE or g_mode == MODE_SANCTUM_FPS) {
        g_game.step(dt_s, g_game_keys, g_game_manual);
    }

    return g_kernel.step(dt_ns).instance_count;
}

fn stepMyceliumCloth(dt_s: f32) void {
    const cam_zoom: f32 = std.math.pow(f32, 8.2, g_zoom_norm);
    const w_f: f32 = @floatFromInt(g_kernel.viewport_w);
    const h_f: f32 = @floatFromInt(g_kernel.viewport_h);
    const ptr_wx = (g_pointer_x - w_f * 0.5) * cam_zoom;
    const ptr_wy = (g_pointer_y - h_f * 0.5) * cam_zoom;

    const o1x = @cos(g_phase) * 320.0 * cam_zoom * 0.5;
    const o1y = @sin(g_phase * 1.35) * 180.0 * cam_zoom * 0.5;
    const orb_r = 260.0 * cam_zoom * 0.65;
    const orb_r2 = orb_r * orb_r;
    const dt = @min(dt_s, 1.0 / 30.0);

    var r: usize = 1;
    while (r < WNET_ROWS - 1) : (r += 1) {
        var c: usize = 1;
        while (c < WNET_COLS - 1) : (c += 1) {
            const idx = r * WNET_COLS + c;
            const x = g_pos_x[idx];
            const y = g_pos_y[idx];
            var fx = (g_rest_x[idx] - x) * 24.0 +
                ((g_pos_x[idx - 1] + WCELL_WORLD - x) +
                    (g_pos_x[idx + 1] - WCELL_WORLD - x) +
                    (g_pos_x[idx - WNET_COLS] - x) +
                    (g_pos_x[idx + WNET_COLS] - x)) * 16.0;
            var fy = (g_rest_y[idx] - y) * 24.0 +
                ((g_pos_y[idx - 1] - y) +
                    (g_pos_y[idx + 1] - y) +
                    (g_pos_y[idx - WNET_COLS] + WCELL_WORLD - y) +
                    (g_pos_y[idx + WNET_COLS] - WCELL_WORLD - y)) * 16.0;

            const d1x = x - o1x;
            const d1y = y - o1y;
            const d1_2 = d1x * d1x + d1y * d1y;
            if (d1_2 < orb_r2 * 2.5) {
                const fall = @max(0.0, 1.0 - d1_2 / (orb_r2 * 2.5));
                const inv_d = 1.0 / @sqrt(d1_2 + 0.18 * orb_r2);
                const f = 9200.0 * cam_zoom * fall * fall;
                fx += (d1x * f - d1y * f * 0.30) * inv_d;
                fy += (d1y * f + d1x * f * 0.30) * inv_d;
            }

            if (g_pointer_active) {
                const dpx = x - ptr_wx;
                const dpy = y - ptr_wy;
                const dp2 = dpx * dpx + dpy * dpy;
                if (dp2 < orb_r2 * 2.5) {
                    const fall = @max(0.0, 1.0 - dp2 / (orb_r2 * 2.5));
                    const inv_d = 1.0 / @sqrt(dp2 + 0.18 * orb_r2);
                    const f = -11500.0 * cam_zoom * fall * fall;
                    fx += (dpx * f + dpy * f * 0.30) * inv_d;
                    fy += (dpy * f - dpx * f * 0.30) * inv_d;
                }
            }

            g_vel_x[idx] = (g_vel_x[idx] + fx * dt) * 0.88;
            g_vel_y[idx] = (g_vel_y[idx] + fy * dt) * 0.88;
            g_pos_x[idx] = x + g_vel_x[idx] * dt;
            g_pos_y[idx] = y + g_vel_y[idx] * dt;
        }
    }
}

inline fn drawFastEdge(pixels: []u8, w: u32, h: u32, x0: f32, y0: f32, x1: f32, y1: f32, dr: u32, dg: u32, db: u32) void {
    const wf: f32 = @floatFromInt(w);
    const hf: f32 = @floatFromInt(h);
    if ((x0 < 0 and x1 < 0) or (x0 >= wf and x1 >= wf) or (y0 < 0 and y1 < 0) or (y0 >= hf and y1 >= hf)) return;
    const dx = x1 - x0;
    const dy = y1 - y0;
    const steps: u32 = @min(96, @max(1, @as(u32, @intFromFloat(@ceil(@max(@abs(dx), @abs(dy)))))));
    const inv_s = 1.0 / @as(f32, @floatFromInt(steps));
    var px = x0;
    var py = y0;
    var s: u32 = 0;
    while (s <= steps) : (s += 1) {
        if (px >= 0.0 and px < wf and py >= 0.0 and py < hf) {
            const off: usize = (@as(usize, @intFromFloat(py)) * @as(usize, w) + @as(usize, @intFromFloat(px))) * 4;
            pixels[off + 0] = @intCast(@min(255, @as(u32, pixels[off + 0]) + dr));
            pixels[off + 1] = @intCast(@min(255, @as(u32, pixels[off + 1]) + dg));
            pixels[off + 2] = @intCast(@min(255, @as(u32, pixels[off + 2]) + db));
        }
        px += dx * inv_s;
        py += dy * inv_s;
    }
}

pub export fn burin_wasm_render_rgba() [*]const u8 {
    const w = @min(g_kernel.viewport_w, MAX_WASM_W);
    const h = @min(g_kernel.viewport_h, MAX_WASM_H);
    const len: usize = @as(usize, w) * @as(usize, h) * 4;
    var fb = cpu_raster.Framebuffer.init(w, h, g_pixels[0..len]);
    const tok = theme.resolve(g_dark_mode);
    var ui = kit.DrawBuilder.init(&g_instances, tok, &g_atlas);

    switch (g_mode) {
        MODE_ATELIER => apps_classic.renderClassicAtelier(&g_classic, &fb, &ui, &g_atlas, g_scratch[0..len], w, h, &g_last_clear),
        MODE_APEX => apps_classic.renderClassicApex(&g_classic, &fb, &ui, &g_atlas, g_scratch[0..len], g_phase, g_pointer_x, g_pointer_y, &g_last_clear),
        MODE_PRISM => apps_classic.renderClassicPrism(&g_classic, &fb, &ui, &g_atlas, g_scratch[0..len], w, h, &g_last_clear),
        MODE_LUMEN => apps_classic.renderClassicLumen(&g_classic, &fb, &ui, &g_atlas, g_scratch[0..len], w, h, &g_last_clear),
        MODE_ORBITAL => apps_classic.renderClassicOrbital(&g_classic, &fb, &ui, &g_atlas, g_scratch[0..len], g_phase, &g_last_clear),
        MODE_POP => apps_classic.renderClassicPop(&g_classic, &fb, &ui, &g_atlas, g_scratch[0..len], &g_last_clear),
        MODE_MYCELIUM => renderMyceliumPetri(&fb, &ui, w, h, len),
        MODE_PHANTASM => apps_studio.renderPhantasm(&fb, &ui, &g_atlas, g_scratch[0..len], w, h, g_phase, g_pointer_x, g_pointer_y, &g_last_clear),
        MODE_AETHER_BALL => apps_studio.renderGameHud(&fb, &ui, &g_atlas, g_scratch[0..len], w, h, &g_game, .aether_ball, &g_last_clear),
        MODE_PIXEL_CHASE => apps_studio.renderGameHud(&fb, &ui, &g_atlas, g_scratch[0..len], w, h, &g_game, .pixel_chase, &g_last_clear),
        MODE_SANCTUM_FPS => apps_studio.renderGameHud(&fb, &ui, &g_atlas, g_scratch[0..len], w, h, &g_game, .sanctum_fps, &g_last_clear),
        MODE_ATELIER_LAB => renderAtelier(&fb, &ui, w, h, len),
        MODE_SPRING_NET => renderSpringNet(&fb, &ui, w, h, len),
        MODE_ETCH => g_etch.render(&fb, &ui, &g_atlas, g_scratch[0..len], &g_last_clear),
        else => apps_classic.renderClassicAtelier(&g_classic, &fb, &ui, &g_atlas, g_scratch[0..len], w, h, &g_last_clear),
    }

    g_last_cursor = ui.resolveCursor(g_pointer_x, g_pointer_y);
    g_last_inst_count = ui.len;
    return &g_pixels;
}

pub export fn burin_wasm_verify_current_frame() u32 {
    const rep = ui_verifier.verifyInstances(
        g_instances[0..g_last_inst_count],
        @floatFromInt(g_kernel.viewport_w),
        @floatFromInt(g_kernel.viewport_h),
        g_last_clear,
        4.5,
    );
    return rep.totalViolations();
}

// ---------------------------------------------------------------------------
// 0. ATELIER — Archival Editorial Typography & 5-Mode Overflow Studio
// ---------------------------------------------------------------------------
fn renderAtelier(fb: *cpu_raster.Framebuffer, ui: *kit.DrawBuilder, w: u32, h: u32, len: usize) void {
    const bg: theme.Color = .{ 0.969, 0.953, 0.925, 1.0 }; // #F7F3EC
    const card_bg: theme.Color = .{ 1.0, 0.996, 0.988, 1.0 };
    const ink: theme.Color = .{ 0.102, 0.090, 0.078, 1.0 }; // #1A1714
    const muted: theme.Color = .{ 0.34, 0.30, 0.27, 1.0 };
    const rust: theme.Color = .{ 0.72, 0.23, 0.11, 1.0 };
    const border: theme.Color = .{ 0.84, 0.80, 0.74, 1.0 };
    g_last_clear = bg;

    // Left editorial specimen sheet.
    ui.push(.{ .rect = .{ 24, 22, 446, 496 }, .radii = .{ 10, 10, 10, 10 }, .fill_rgba = card_bg, .border_rgba = border, .border_width = 1.5 }) catch {};
    ui.textBox(46, 42, 400, 18, "ATELIER // QUADRATIC BEZIER TYPE SPECIMEN", 12, rust, .clip, 0) catch {};
    ui.push(.{ .rect = .{ 46, 66, 402, 2 }, .fill_rgba = ink }) catch {};
    ui.textBox(46, 152, 402, 24, "Proportional TrueType Outlines (1,477 Curves)", 15, ink, .clip, 0) catch {};
    ui.textBox(46, 182, 402, 20, "Band-indexed analytical coverage with zero heap allocs.", 12, muted, .clip, 0) catch {};

    // Typographic scale ladder.
    const sizes = [4]u16{ 26, 20, 15, 11 };
    const labels = [4][]const u8{
        "H1: Pack my box with five dozen",
        "H2: Spherical Bezier contours 0123456789",
        "Body: Crisp subpixel anti-aliasing at any scale",
        "Caption: Zero-I/O deterministic glyph shelf & direct Bezier",
    };
    var sy: f32 = 228.0;
    for (sizes, 0..) |sz, i| {
        ui.push(.{ .rect = .{ 46, sy - 6, 402, 1 }, .fill_rgba = border }) catch {};
        ui.textBox(46, sy + 2, 402, @floatFromInt(sz + 8), labels[i], sz, if (i == 3) muted else ink, .ellipsis, 0) catch {};
        sy += @as(f32, @floatFromInt(sz)) + 26.0;
    }

    // Right column: 5-Mode Engine Overflow Lab.
    ui.push(.{ .rect = .{ 492, 22, 444, 496 }, .radii = .{ 10, 10, 10, 10 }, .fill_rgba = card_bg, .border_rgba = border, .border_width = 1.5 }) catch {};
    ui.textBox(514, 42, 400, 18, "ENGINE OVERFLOW LAB (ALL 5 MODES)", 12, rust, .clip, 0) catch {};
    ui.push(.{ .rect = .{ 514, 66, 400, 2 }, .fill_rgba = ink }) catch {};

    const sample = "DETERMINISTIC GPU TYPOGRAPHY ENGINE";
    const modes = [5]kit.Overflow{ .visible, .clip, .ellipsis, .fit, .scroll };
    const mnames = [5][]const u8{ "01 VISIBLE", "02 CLIP (SCISSOR)", "03 ELLIPSIS", "04 FIT (AUTO-SCALE)", "05 SCROLL (OFFSET)" };

    var my: f32 = 86.0;
    for (modes, 0..) |ov, idx| {
        ui.textBox(514, my, 240, 14, mnames[idx], 11, muted, .clip, 0) catch {};
        ui.push(.{
            .rect = .{ 514, my + 18, g_atelier_box_w, 34 },
            .radii = .{ 6, 6, 6, 6 },
            .fill_rgba = .{ 0.94, 0.91, 0.87, 1.0 },
            .border_rgba = rust,
            .border_width = 1.2,
        }) catch {};
        ui.textBox(522, my + 26, g_atelier_box_w - 16, 22, if (ov == .visible) "VISIBLE: DRAWS WITHOUT CLIPPING" else sample, 14, ink, if (ov == .visible) .clip else ov, g_atelier_scroll_x) catch {};
        my += 68.0;
    }

    // Width slider control.
    ui.textBox(514, 434, 380, 14, "CONTAINER WIDTH (CLICK TRACK TO RESIZE BOXES)", 11, muted, .clip, 0) catch {};
    ui.registerCursor(514, 452, 390, 36, .ew_resize);
    ui.push(.{ .rect = .{ 514, 464, 390, 10 }, .radii = .{ 5, 5, 5, 5 }, .fill_rgba = border }) catch {};
    const knob_t = std.math.clamp((g_atelier_box_w - 160.0) / 220.0, 0.0, 1.0);
    ui.push(.{ .rect = .{ 514, 464, knob_t * 390.0, 10 }, .radii = .{ 5, 5, 5, 5 }, .fill_rgba = rust }) catch {};
    ui.push(.{ .rect = .{ 506 + knob_t * 390.0, 456, 22, 26 }, .radii = .{ 6, 6, 6, 6 }, .fill_rgba = ink }) catch {};

    cpu_raster.rasterizeWithAtlas(fb, ui.slice(), bg, &g_atlas, g_scratch[0..len]);

    // Direct resolution-independent band-indexed quadratic Bezier headline (48px) with scissor clip!
    g_atlas.font_cache.renderTextClipped(fb.pixels, w, h, "Atelier.", 46.0, 82.0, 52.0, ink, .{ 44.0, 74.0, 404.0, 68.0 });
}

// ---------------------------------------------------------------------------
// 1. APEX — High-Density Mission Telemetry & Sortable DataGrid Console
// ---------------------------------------------------------------------------
// ---------------------------------------------------------------------------
// 6. MYCELIUM — Botanical Bio-Network & 8,160-Node Connected Spring-Cloth
// ---------------------------------------------------------------------------
// ---------------------------------------------------------------------------
// 6. MYCELIUM — Living Bioluminescent Organism Petri Dish (Physarum Polycephalum)
// ---------------------------------------------------------------------------
fn renderMyceliumPetri(fb: *cpu_raster.Framebuffer, ui: *kit.DrawBuilder, w: u32, h: u32, len: usize) void {
    _ = w;
    _ = h;
    const bg: theme.Color = .{ 0.016, 0.031, 0.027, 1.0 }; // #040807 deep petri black-green
    const panel: theme.Color = .{ 0.043, 0.078, 0.071, 1.0 }; // #0b1412
    const border: theme.Color = .{ 0.114, 0.231, 0.196, 1.0 };
    const text_hi: theme.Color = .{ 0.90, 0.99, 0.95, 1.0 };
    const text_mid: theme.Color = .{ 0.52, 0.74, 0.68, 1.0 };
    const ink: theme.Color = .{ 0.04, 0.06, 0.05, 1.0 };
    const species_cols = [4]theme.Color{
        .{ 0.64, 1.0, 0.07, 1.0 }, // Bioluminescent Lime (Physarum)
        .{ 0.24, 0.94, 0.84, 1.0 }, // Abyssal Cyan (Mycena)
        .{ 0.98, 0.78, 0.22, 1.0 }, // Golden Amber (Cordyceps)
        .{ 0.84, 0.56, 1.0, 1.0 }, // Ultraviolet Spore (Panellus)
    };
    const species_names = [4][]const u8{
        "PHYSARUM POLYCEPHALUM",
        "MYCENA CHLOROPHOS",
        "CORDYCEPS SINENSIS",
        "PANELLUS STIPTICUS",
    };
    const bio = species_cols[g_myc_species % 4];
    g_last_clear = bg;

    // Top bar.
    ui.push(.{ .rect = .{ 18, 12, 924, 38 }, .radii = .{ 10, 10, 10, 10 }, .fill_rgba = panel, .border_rgba = border, .border_width = 1.2 }) catch {};
    ui.textBox(34, 24, 440, 16, "MYCELIUM // LIVING BIOLUMINESCENT ORGANISM", 12, bio, .clip, 0) catch {};
    ui.textBox(500, 25, 424, 14, "CLICK PETRI DISH TO DROP NUTRIENT SPORES | WATCH IT HUNT", 10, text_mid, .clip, 0) catch {};

    // Left: Petri Dish Arena.
    ui.registerCursor(18, 60, 672, 464, .crosshair);
    ui.push(.{ .rect = .{ 18, 60, 672, 464 }, .radii = .{ 14, 14, 14, 14 }, .fill_rgba = bg, .border_rgba = border, .border_width = 1.4 }) catch {};

    // Draw living organism hyphae tendrils & glowing nodes.
    const cx: f32 = 354.0;
    const cy: f32 = 292.0;
    var t: usize = 0;
    while (t < MYC_TENDRILS) : (t += 1) {
        var px = cx;
        var py = cy;
        var seg: usize = 0;
        while (seg < MYC_SEGMENTS) : (seg += 1) {
            const nx = g_myc_nx[t][seg];
            const ny = g_myc_ny[t][seg];
            ui.push(.{
                .rect = .{ px, py, nx, ny },
                .fill_rgba = bio,
                .border_width = if (seg < 2) 2.0 else 1.5,
                .kind = @backingInt(instance.Kind.segment),
            }) catch {};
            ui.push(.{
                .rect = .{ nx - 2.5, ny - 2.5, 5.0, 5.0 },
                .radii = .{ 2.5, 2.5, 2.5, 2.5 },
                .fill_rgba = bio,
            }) catch {};
            px = nx;
            py = ny;
        }
    }
    // Central nucleus.
    ui.push(.{ .rect = .{ cx - 5, cy - 5, 10, 10 }, .radii = .{ 5, 5, 5, 5 }, .fill_rgba = bio }) catch {};

    // Golden-amber nutrient spores inside Petri dish.
    for (g_myc_spores) |sp| {
        if (!sp.active) continue;
        ui.push(.{
            .rect = .{ sp.x - sp.radius, sp.y - sp.radius, sp.radius * 2.0, sp.radius * 2.0 },
            .radii = .{ sp.radius, sp.radius, sp.radius, sp.radius },
            .fill_rgba = .{ 0.98, 0.72, 0.28, 1.0 },
        }) catch {};
    }

    // Right: Specimen Telemetry panel.
    ui.push(.{ .rect = .{ 702, 60, 240, 464 }, .radii = .{ 14, 14, 14, 14 }, .fill_rgba = panel, .border_rgba = border, .border_width = 1.4 }) catch {};
    ui.textBox(720, 80, 204, 14, "SPECIMEN TELEMETRY", 11, bio, .clip, 0) catch {};
    ui.textBox(720, 106, 204, 16, species_names[g_myc_species % 4], 12, text_hi, .fit, 0) catch {};

    var iqbuf: [32]u8 = undefined;
    const iqstr = std.fmt.bufPrint(&iqbuf, "SWARM IQ: {d}", .{g_myc_iq}) catch "SWARM IQ";
    ui.textBox(720, 142, 204, 22, iqstr, 17, text_hi, .clip, 0) catch {};

    var gbuf: [32]u8 = undefined;
    const gstr = std.fmt.bufPrint(&gbuf, "MUTATION GEN #{d}", .{g_myc_gen}) catch "GEN";
    ui.textBox(720, 178, 204, 14, gstr, 11, text_mid, .clip, 0) catch {};
    ui.textBox(720, 208, 204, 14, "64 LIVING HYPHAE NODES", 11, text_mid, .clip, 0) catch {};
    ui.textBox(720, 232, 204, 14, "PERISTALTIC CHEMOSENSING", 11, text_mid, .clip, 0) catch {};
    ui.textBox(720, 256, 204, 14, "SYMBIOSIS: ACTIVE", 11, bio, .clip, 0) catch {};

    // 3 interactive action buttons (WCAG AA+ ink on vibrant bio/lilac/coral pills).
    ui.registerCursor(716, 346, 210, 40, .pointer);
    ui.push(.{ .rect = .{ 716, 346, 210, 40 }, .radii = .{ 10, 10, 10, 10 }, .fill_rgba = bio }) catch {};
    ui.textBox(758, 360, 140, 16, "DROP SPORE", 12, ink, .clip, 0) catch {};

    ui.registerCursor(716, 400, 210, 40, .pointer);
    ui.push(.{ .rect = .{ 716, 400, 210, 40 }, .radii = .{ 10, 10, 10, 10 }, .fill_rgba = .{ 0.72, 0.44, 1.0, 1.0 } }) catch {};
    ui.textBox(746, 414, 160, 16, "MUTATE SPECIES", 12, ink, .clip, 0) catch {};

    ui.registerCursor(716, 454, 210, 40, .pointer);
    ui.push(.{ .rect = .{ 716, 454, 210, 40 }, .radii = .{ 10, 10, 10, 10 }, .fill_rgba = .{ 1.0, 0.36, 0.46, 1.0 } }) catch {};
    ui.textBox(758, 468, 140, 16, "RESET DISH", 12, ink, .clip, 0) catch {};

    cpu_raster.rasterizeWithAtlas(fb, ui.slice(), bg, &g_atlas, g_scratch[0..len]);
}

fn renderSpringNet(fb: *cpu_raster.Framebuffer, ui: *kit.DrawBuilder, w: u32, h: u32, len: usize) void {
    g_last_clear = .{ 0.028, 0.071, 0.051, 1.0 };
    var p: usize = 0;
    while (p < len) : (p += 4) {
        g_pixels[p + 0] = 7;
        g_pixels[p + 1] = 18;
        g_pixels[p + 2] = 13;
        g_pixels[p + 3] = 255;
    }

    const cam_zoom: f32 = std.math.pow(f32, 8.2, g_zoom_norm);
    const inv_zoom = 1.0 / cam_zoom;
    const cx: f32 = @as(f32, @floatFromInt(w)) * 0.5;
    const cy: f32 = @as(f32, @floatFromInt(h)) * 0.5;
    const cell_px = WCELL_WORLD * inv_zoom;

    var on_screen: usize = 0;
    var i: usize = 0;
    while (i < WNET_NODES) : (i += 1) {
        const sx = cx + g_pos_x[i] * inv_zoom;
        const sy = cy + g_pos_y[i] * inv_zoom;
        g_scr_x[i] = sx;
        g_scr_y[i] = sy;
        if (sx >= 0 and sx < @as(f32, @floatFromInt(w)) and sy >= 0 and sy < @as(f32, @floatFromInt(h))) on_screen += 1;
    }

    // Organic botanical moss-emerald to spore-amber heatmap.
    const gain: f32 = std.math.clamp(45.0 + cell_px * 2.2, 55.0, 165.0);
    var r: usize = 0;
    while (r < WNET_ROWS) : (r += 1) {
        var c: usize = 0;
        while (c < WNET_COLS) : (c += 1) {
            const idx = r * WNET_COLS + c;
            const ax = g_scr_x[idx];
            const ay = g_scr_y[idx];
            if (c + 1 < WNET_COLS) {
                const bx = g_scr_x[idx + 1];
                const by = g_scr_y[idx + 1];
                const st = std.math.clamp(@abs(@sqrt((bx - ax) * (bx - ax) + (by - ay) * (by - ay)) - cell_px) / @max(2.0, cell_px * 0.45), 0.0, 1.0);
                drawFastEdge(g_pixels[0..len], w, h, ax, ay, bx, by, @intFromFloat(gain * (0.20 + 0.78 * st)), @intFromFloat(gain * (0.72 + 0.16 * st)), @intFromFloat(gain * (0.38 - 0.18 * st)));
            }
            if (r + 1 < WNET_ROWS) {
                const bx = g_scr_x[idx + WNET_COLS];
                const by = g_scr_y[idx + WNET_COLS];
                const st = std.math.clamp(@abs(@sqrt((bx - ax) * (bx - ax) + (by - ay) * (by - ay)) - cell_px) / @max(2.0, cell_px * 0.45), 0.0, 1.0);
                drawFastEdge(g_pixels[0..len], w, h, ax, ay, bx, by, @intFromFloat(gain * (0.36 + 0.62 * st)), @intFromFloat(gain * (0.64 - 0.10 * st)), @intFromFloat(gain * (0.28 - 0.12 * st)));
            }
        }
    }

    ui.registerCursor(0, 0, @floatFromInt(w), @floatFromInt(h), .grab);
    ui.push(.{ .rect = .{ 18, 14, @floatFromInt(w - 36), 44 }, .radii = .{ 12, 12, 12, 12 }, .fill_rgba = .{ 0.04, 0.10, 0.07, 0.80 }, .border_rgba = .{ 0.45, 0.82, 0.55, 0.45 }, .border_width = 1.2, .shadow_blur = 10.0, .kind = @backingInt(instance.Kind.backdrop_blur) }) catch {};
    ui.textBox(34, 28, 720, 18, "SPRING NET // 8,160-NODE COUPLED SPRING-CLOTH (MOVE + SCROLL)", 13, .{ 0.92, 0.98, 0.92, 1.0 }, .clip, 0) catch {};

    ui.push(.{ .rect = .{ @as(f32, @floatFromInt(w)) - 336.0, @as(f32, @floatFromInt(h)) - 114.0, 318.0, 96.0 }, .radii = .{ 14, 14, 14, 14 }, .fill_rgba = .{ 0.04, 0.10, 0.07, 0.82 }, .border_rgba = .{ 0.88, 0.72, 0.30, 0.55 }, .border_width = 1.2, .shadow_blur = 10.0, .kind = @backingInt(instance.Kind.backdrop_blur) }) catch {};
    var cbuf: [48]u8 = undefined;
    const cstr = std.fmt.bufPrint(&cbuf, "{d} / 8,160 NODES", .{on_screen}) catch "NODES";
    ui.textBox(@as(f32, @floatFromInt(w)) - 318.0, @as(f32, @floatFromInt(h)) - 96.0, 280.0, 22.0, cstr, 17, .{ 0.96, 0.84, 0.44, 1.0 }, .clip, 0) catch {};
    ui.textBox(@as(f32, @floatFromInt(w)) - 318.0, @as(f32, @floatFromInt(h)) - 66.0, 280.0, 14.0, "16,132 REAL SPRING HYPHAE | 0 ALLOCS", 10, .{ 0.76, 0.96, 0.82, 1.0 }, .clip, 0) catch {};
    ui.progressBar(@as(f32, @floatFromInt(w)) - 318.0, @as(f32, @floatFromInt(h)) - 42.0, 280.0, 8.0, g_zoom_norm, .{ 0.32, 0.84, 0.54, 1.0 }, .{ 0.96, 0.78, 0.28, 1.0 }) catch {};

    cpu_raster.rasterizeOverlayWithAtlas(fb, ui.slice(), &g_atlas, g_scratch[0..len]);
}

test "all 11 studio apps render cleanly, phantasm supports 0-char backspace and newlines, and cursors resolve" {
    try std.testing.expectEqual(@as(i32, 0), burin_wasm_init(960, 540));

    // Verify Phantasm 0-char Backspace, multi-line Enter/newlines, and 5 FX modes.
    burin_wasm_set_mode(MODE_PHANTASM);
    var k: usize = 0;
    while (k < 200) : (k += 1) {
        burin_wasm_key_backspace();
    }
    try std.testing.expectEqual(@as(u16, 0), apps_studio.g_phantasm_len);
    _ = burin_wasm_render_rgba(); // Must render cleanly at 0 chars!
    burin_wasm_key_char('H');
    burin_wasm_key_char('I');
    burin_wasm_key_enter();
    burin_wasm_key_char('2');
    try std.testing.expectEqual(@as(u16, 4), apps_studio.g_phantasm_len);
    try std.testing.expectEqual(@as(u8, '\n'), apps_studio.g_phantasm_buf[2]);

    var fx: u32 = 0;
    while (fx < 5) : (fx += 1) {
        burin_wasm_set_fx_mode(fx);
        _ = burin_wasm_step(16_666_667);
        _ = burin_wasm_render_rgba();
    }

    // Verify all 11 apps render cleanly and pass headless UI verifier.
    var m: u32 = 0;
    while (m < MODE_COUNT) : (m += 1) {
        burin_wasm_set_mode(m);
        _ = burin_wasm_step(16_666_667);
        _ = burin_wasm_render_rgba();
        const v = burin_wasm_verify_current_frame();
        if (v != 0) std.debug.print("MODE {d} VIOLATIONS: {d}\n", .{ m, v });
        try std.testing.expectEqual(@as(u32, 0), v);
    }

    // Verify semantic browser cursor resolution on Atelier slider.
    burin_wasm_set_mode(MODE_ATELIER);
    burin_wasm_pointer_move(760, 336);
    _ = burin_wasm_render_rgba();
    try std.testing.expectEqual(@as(u32, @backingInt(kit.CursorKind.ew_resize)), burin_wasm_cursor_kind());

    // Verify interactive MODE_ETCH toggles, forwards external input, rewinds, and exports semantic JSON.
    burin_wasm_set_mode(MODE_ETCH);
    const h_before = burin_wasm_etch_state_hash();
    burin_wasm_pointer_down(720, 170); // Agent invoke: toggle deploy
    const h_after = burin_wasm_etch_state_hash();
    try std.testing.expect(h_after != h_before);
    burin_wasm_pointer_down(464, 248); // Forward click into embedded external surface 20 -> local (100, 100)
    try std.testing.expectEqual(@as(f32, 100.0), g_etch.last_local_x);
    try std.testing.expectEqual(@as(f32, 100.0), g_etch.last_local_y);
    const jlen = burin_wasm_etch_semantic_json();
    try std.testing.expect(jlen > 0);
    try std.testing.expect(std.mem.indexOf(u8, g_json_buf[0..jlen], "\"protocol\":\"etch\"") != null);
    _ = burin_wasm_render_rgba();
    try std.testing.expectEqual(@as(u32, 0), burin_wasm_verify_current_frame());
}

test "wasm web demo exports emit SSR HTML5, binary DomPatchRing frames, and WebGL2 island instances" {
    try std.testing.expectEqual(@as(i32, 0), burin_wasm_init(960, 540));
    try std.testing.expectEqual(@as(i32, 0), burin_wasm_etch_init_web_demo());

    const hlen = burin_wasm_etch_ssr_html();
    try std.testing.expect(hlen > 0);
    const html = g_html_buf[0..hlen];
    try std.testing.expect(std.mem.indexOf(u8, html, "href=\"/overview\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "data-burin-island-id=") != null);

    const pbytes = burin_wasm_etch_drain_dom_patches();
    try std.testing.expect(pbytes > 0 and pbytes % 128 == 0);

    const h0 = burin_wasm_etch_state_hash();
    try std.testing.expectEqual(@as(i32, 0), burin_wasm_etch_invoke_node(14));
    try std.testing.expect(burin_wasm_etch_state_hash() != h0);
    try std.testing.expect(burin_wasm_etch_drain_dom_patches() >= 128);

    const val = "gpu-60fps";
    try std.testing.expectEqual(@as(i32, 0), burin_wasm_etch_set_value(17, val.ptr, val.len));
    try std.testing.expect(burin_wasm_etch_drain_dom_patches() >= 128);

    const route = "/telemetry";
    try std.testing.expectEqual(@as(i32, 0), burin_wasm_etch_navigate(route.ptr, route.len));
    const n_inst = burin_wasm_etch_island_step(640.0, 360.0, 16_666_667);
    try std.testing.expectEqual(@as(u32, 32), n_inst);
}
