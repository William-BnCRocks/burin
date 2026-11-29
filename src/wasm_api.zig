const std = @import("std");
const instance = @import("instance.zig");
const kernel_mod = @import("kernel.zig");
const protocol = @import("protocol.zig");
const cpu_raster = @import("cpu_raster.zig");
const atlas_mod = @import("atlas.zig");
const theme = @import("theme.zig");
const kit = @import("kit.zig");
const dock_mod = @import("dock.zig");
const data_grid = @import("data_grid.zig");
const fuzzy = @import("fuzzy.zig");
const toast_mod = @import("toast.zig");

const MAX_WASM_W: u32 = 960;
const MAX_WASM_H: u32 = 540;
const MAX_WASM_INSTANCES: u32 = 1536;

// Real unified connected 2D Hookean spring-cloth net in WASM32 (no LOD fake-out):
// 120 x 68 = 8,160 real 4-neighbor coupled nodes & 16,132 real spring edges!
const WNET_COLS: usize = 120;
const WNET_ROWS: usize = 68;
const WNET_NODES: usize = WNET_COLS * WNET_ROWS;
const WCELL_WORLD: f32 = 64.0;

var g_kernel: kernel_mod.Kernel = undefined;
var g_pixels: [MAX_WASM_W * MAX_WASM_H * 4]u8 = undefined;
var g_scratch: [MAX_WASM_W * MAX_WASM_H * 4]u8 = undefined;
var g_cmd_scratch: [128]u8 = @splat(0);
var g_atlas: atlas_mod.GlyphAtlas = undefined;
var g_instances: [MAX_WASM_INSTANCES]instance.Instance = undefined;

// Unified Spring-Cloth SoA Buffers (static, zero heap allocs).
var g_rest_x: [WNET_NODES]f32 = undefined;
var g_rest_y: [WNET_NODES]f32 = undefined;
var g_pos_x: [WNET_NODES]f32 = undefined;
var g_pos_y: [WNET_NODES]f32 = undefined;
var g_vel_x: [WNET_NODES]f32 = undefined;
var g_vel_y: [WNET_NODES]f32 = undefined;
var g_scr_x: [WNET_NODES]f32 = undefined;
var g_scr_y: [WNET_NODES]f32 = undefined;

// Interactive Playground State.
var g_mode: u32 = 1; // Default to Live Connected Spring-Cloth Net (0 = Dock + DataGrid, 1 = Unified Cloth Net)
var g_dock: dock_mod.DockTree = undefined;
var g_grid: data_grid.DataGrid = undefined;
var g_pal: fuzzy.CommandPalette = undefined;
var g_toasts: toast_mod.ToastStack = undefined;
var g_query: [32]u8 = @splat(0);
var g_query_len: u8 = 0;
var g_dragging_split: bool = false;
var g_sort_col: u32 = 1;
var g_sort_asc: bool = true;
var g_dark_mode: bool = true;
var g_toast_seq: u32 = 1;
var g_playground_ready: bool = false;
var g_root_split: u16 = 0;

var g_zoom_norm: f32 = 0.25;
var g_phase: f32 = 0.0;
var g_pointer_x: f32 = 480.0;
var g_pointer_y: f32 = 270.0;
var g_pointer_active: bool = false;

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

    g_dock = .{ .gap = 10.0 };
    g_root_split = g_dock.initRoot(1, "COMMAND PALETTE (TYPE TO FILTER)", .{ 0.22, 0.74, 0.97, 1.0 });
    _ = g_dock.splitLeaf(g_root_split, .horizontal, 0.36, 2, "SORTABLE SUBSYSTEM DATAGRID (CLICK ROW)", .{ 0.20, 0.83, 0.60, 1.0 }) catch {};

    g_pal.reset();
    g_pal.register(1, "SORT: P99 LATENCY ASCENDING", "CLICK") catch {};
    g_pal.register(2, "SORT: THROUGHPUT DESCENDING", "CLICK") catch {};
    g_pal.register(3, "THEME: TOGGLE DARK / LIGHT", "CTRL+D") catch {};
    g_pal.register(4, "MODE: UNIFIED SPRING-CLOTH NET", "BTN") catch {};
    g_pal.register(5, "WIRE: ASSERT 0 PIXEL DIFF", "CTRL+P") catch {};

    g_grid.reset();
    g_grid.setColumns(&.{
        data_grid.ColumnSpec.init("SUBSYSTEM", 160.0, .left, false),
        data_grid.ColumnSpec.init("P99 LAT", 104.0, .right, true),
        data_grid.ColumnSpec.init("QPS", 96.0, .right, true),
        data_grid.ColumnSpec.init("ALLOCS", 80.0, .right, false),
    });
    const mint: theme.Color = .{ 0.20, 0.83, 0.60, 1.0 };
    const sky: theme.Color = .{ 0.22, 0.74, 0.97, 1.0 };
    g_grid.addRow(1, mint, &.{ data_grid.CellValue.fromText("FENWICK-65K"), data_grid.CellValue.fromNumber(0.1, "0.1 US", mint), data_grid.CellValue.fromNumber(950.0, "950 K/S", sky), data_grid.CellValue.fromText("0 B") }) catch {};
    g_grid.addRow(2, mint, &.{ data_grid.CellValue.fromText("SPRING-120HZ"), data_grid.CellValue.fromNumber(0.9, "0.9 US", mint), data_grid.CellValue.fromNumber(480.0, "480 K/S", sky), data_grid.CellValue.fromText("0 B") }) catch {};
    g_grid.addRow(3, sky, &.{ data_grid.CellValue.fromText("LAYOUT-512"), data_grid.CellValue.fromNumber(15.3, "15.3 US", sky), data_grid.CellValue.fromNumber(120.0, "120 K/S", sky), data_grid.CellValue.fromText("0 B") }) catch {};
    g_grid.addRow(4, sky, &.{ data_grid.CellValue.fromText("WIRE-128B"), data_grid.CellValue.fromNumber(0.25, "0.25 US", mint), data_grid.CellValue.fromNumber(390.0, "390 K/S", sky), data_grid.CellValue.fromText("0 B") }) catch {};
    g_grid.addRow(5, sky, &.{ data_grid.CellValue.fromText("SDF-RASTER"), data_grid.CellValue.fromNumber(21.4, "21.4 US", .{ 0.96, 0.45, 0.71, 1.0 }), data_grid.CellValue.fromNumber(120.0, "120 K/S", sky), data_grid.CellValue.fromText("0 B") }) catch {};
    g_grid.sortByColumn(g_sort_col, g_sort_asc);

    g_toasts.reset();
    g_toasts.push(g_toast_seq, .success, "BURIN WASM LIVE", "MOVE CURSOR TO WARP | SCROLL TO ZOOM", 4.0) catch {};
    g_toast_seq += 1;
    g_query_len = 0;
    g_dragging_split = false;
    g_playground_ready = true;
    return 0;
}

pub export fn burin_wasm_cmd_ptr() [*]u8 {
    return &g_cmd_scratch;
}

pub export fn burin_wasm_ingest() i32 {
    const cmd = protocol.Command.fromBytes(&g_cmd_scratch) catch return -2;
    g_kernel.ingest(&cmd) catch return -3;
    return 0;
}

pub export fn burin_wasm_set_mode(mode: u32) void {
    g_mode = if (mode == 1) 1 else 0;
}

pub export fn burin_wasm_wheel(delta_y: f32) void {
    if (g_mode == 1) {
        g_zoom_norm = std.math.clamp(g_zoom_norm + delta_y * 0.00055, 0.0, 1.0);
    }
}

pub export fn burin_wasm_pointer_down(x: f32, y: f32) void {
    if (!g_playground_ready) return;
    g_pointer_x = x;
    g_pointer_y = y;
    g_pointer_active = true;
    if (g_mode == 1) return;

    if (g_dock.hitTestDivider(x, y) != null) {
        g_dragging_split = true;
        return;
    }
    if (g_dock.rectForPane(2)) |r2| {
        if (x >= r2[0] and x <= r2[0] + r2[2] and y >= r2[1] and y <= r2[1] + 90.0) {
            if (g_sort_col == 1 and g_sort_asc) {
                g_sort_asc = false;
            } else if (g_sort_col == 1) {
                g_sort_col = 2;
                g_sort_asc = false;
            } else {
                g_sort_col = 1;
                g_sort_asc = true;
            }
            g_grid.sortByColumn(g_sort_col, g_sort_asc);
            g_toasts.push(g_toast_seq, .info, "DATAGRID RE-SORTED", "ZERO-ALLOC INSERTION SORT", 2.5) catch {};
            g_toast_seq += 1;
        }
    }
}

pub export fn burin_wasm_pointer_move(x: f32, y: f32) void {
    if (!g_playground_ready) return;
    g_pointer_x = x;
    g_pointer_y = y;
    g_pointer_active = true;
    if (g_mode == 0 and g_dragging_split) {
        const avail_w: f32 = @floatFromInt(g_kernel.viewport_w - 36);
        if (avail_w > 100.0) {
            g_dock.setRatio(g_root_split, (x - 18.0) / avail_w);
        }
    }
}

pub export fn burin_wasm_pointer_up() void {
    g_dragging_split = false;
}

pub export fn burin_wasm_key_char(ch: u8) void {
    if (!g_playground_ready) return;
    if (ch >= 0x20 and ch <= 0x7E and g_query_len < g_query.len) {
        g_query[g_query_len] = ch;
        g_query_len += 1;
    }
}

pub export fn burin_wasm_key_backspace() void {
    if (g_query_len > 0) g_query_len -= 1;
}

pub export fn burin_wasm_toggle_theme() void {
    g_dark_mode = !g_dark_mode;
    g_toasts.push(g_toast_seq, .success, "THEME TOKEN SWAP", if (g_dark_mode) "DARK SEMANTIC PALETTE" else "LIGHT SEMANTIC PALETTE", 2.5) catch {};
    g_toast_seq += 1;
}

pub export fn burin_wasm_step(dt_ns: u64) u32 {
    const dt_s: f32 = @floatCast(@as(f64, @floatFromInt(@min(dt_ns, 50_000_000))) / 1_000_000_000.0);
    g_phase += dt_s * 1.6;
    g_toasts.step(dt_s);

    if (g_mode == 1) {
        const cam_zoom: f32 = std.math.pow(f32, 8.2, g_zoom_norm);
        const w_f: f32 = @floatFromInt(g_kernel.viewport_w);
        const h_f: f32 = @floatFromInt(g_kernel.viewport_h);
        const ptr_wx = (g_pointer_x - w_f * 0.5) * cam_zoom;
        const ptr_wy = (g_pointer_y - h_f * 0.5) * cam_zoom;

        const o1x = @cos(g_phase) * 320.0 * cam_zoom * 0.5;
        const o1y = @sin(g_phase * 1.4) * 180.0 * cam_zoom * 0.5;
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

                // Orbiting attractor.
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

                // Live interactive pointer gravity well!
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

    return g_kernel.step(dt_ns).instance_count;
}

inline fn drawWasmEdge(pixels: []u8, w: u32, h: u32, x0: f32, y0: f32, x1: f32, y1: f32, dr: u32, dg: u32, db: u32) void {
    const wf: f32 = @floatFromInt(w);
    const hf: f32 = @floatFromInt(h);
    if ((x0 < 0 and x1 < 0) or (x0 >= wf and x1 >= wf) or (y0 < 0 and y1 < 0) or (y0 >= hf and y1 >= hf)) return;
    const dx = x1 - x0;
    const dy = y1 - y0;
    const steps: u32 = @min(100, @max(1, @as(u32, @intFromFloat(@ceil(@max(@abs(dx), @abs(dy)))))));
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
    const w = g_kernel.viewport_w;
    const h = g_kernel.viewport_h;
    const len: usize = @as(usize, w) * @as(usize, h) * 4;
    var fb = cpu_raster.Framebuffer.init(w, h, g_pixels[0..len]);
    const tok = theme.resolve(g_dark_mode);
    var ui = kit.DrawBuilder.init(&g_instances, tok, &g_atlas);

    if (g_mode == 1) {
        var p: usize = 0;
        while (p < len) : (p += 4) {
            g_pixels[p + 0] = 5;
            g_pixels[p + 1] = 8;
            g_pixels[p + 2] = 17;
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

        const gain: f32 = std.math.clamp(45.0 + cell_px * 2.4, 55.0, 175.0);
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
                    drawWasmEdge(g_pixels[0..len], w, h, ax, ay, bx, by, @intFromFloat(gain * (0.12 + 0.88 * st)), @intFromFloat(gain * (0.76 - 0.14 * st)), @intFromFloat(gain * (0.98 - 0.40 * st)));
                }
                if (r + 1 < WNET_ROWS) {
                    const bx = g_scr_x[idx + WNET_COLS];
                    const by = g_scr_y[idx + WNET_COLS];
                    const st = std.math.clamp(@abs(@sqrt((bx - ax) * (bx - ax) + (by - ay) * (by - ay)) - cell_px) / @max(2.0, cell_px * 0.45), 0.0, 1.0);
                    drawWasmEdge(g_pixels[0..len], w, h, ax, ay, bx, by, @intFromFloat(gain * (0.48 + 0.50 * st)), @intFromFloat(gain * (0.36 + 0.42 * st)), @intFromFloat(gain * (0.96 - 0.65 * st)));
                }
            }
        }

        ui.card(18, 14, @floatFromInt(w - 36), 46, 12, true) catch {};
        g_atlas.emitText(&g_instances, &ui.len, "BURIN WASM // UNIFIED 8,160-NODE SPRING-CLOTH NET (MOVE + SCROLL)", 34, 30, 13, .{ 0.95, 0.97, 1.0, 1.0 }, null) catch {};

        ui.card(@as(f32, @floatFromInt(w)) - 340.0, @as(f32, @floatFromInt(h)) - 118.0, 322.0, 100.0, 14, true) catch {};
        var cbuf: [48]u8 = undefined;
        const cstr = std.fmt.bufPrint(&cbuf, "{d} / 8,160 NODES", .{on_screen}) catch "NODES";
        g_atlas.emitText(&g_instances, &ui.len, cstr, @as(f32, @floatFromInt(w)) - 322.0, @as(f32, @floatFromInt(h)) - 96.0, 18, .{ 0.22, 0.74, 0.97, 1.0 }, null) catch {};
        g_atlas.emitText(&g_instances, &ui.len, "16,132 REAL SPRING EDGES | 0 HEAP ALLOCS", @as(f32, @floatFromInt(w)) - 322.0, @as(f32, @floatFromInt(h)) - 62.0, 10, .{ 0.20, 0.83, 0.60, 1.0 }, null) catch {};
        ui.progressBar(@as(f32, @floatFromInt(w)) - 322.0, @as(f32, @floatFromInt(h)) - 40.0, 286.0, 8.0, g_zoom_norm, .{ 0.13, 0.83, 0.93, 1.0 }, .{ 0.98, 0.75, 0.14, 1.0 }) catch {};

        cpu_raster.rasterizeOverlayWithAtlas(&fb, ui.slice(), &g_atlas, g_scratch[0..len]);
        return &g_pixels;
    }

    g_dock.solve(18.0, 74.0, @floatFromInt(w - 36), @floatFromInt(h - 92));
    ui.card(18, 14, @floatFromInt(w - 36), 48, 12, true) catch {};
    g_atlas.emitText(&g_instances, &ui.len, "BURIN // LIVE WEBASSEMBLY PLAYGROUND", 34, 30, 14, tok.text_primary, null) catch {};
    ui.badge(@as(f32, @floatFromInt(w)) - 220.0, 26, "WASM32 + 0 ALLOC", tok.accent) catch {};
    g_dock.emitFrames(&ui, &g_atlas) catch {};

    if (g_dock.rectForPane(1)) |r1| {
        ui.push(.{
            .rect = .{ r1[0] + 12, r1[1] + 38, @max(40, r1[2] - 24), 32 },
            .radii = .{ 8, 8, 8, 8 },
            .fill_rgba = .{ 0.04, 0.06, 0.12, 0.90 },
            .border_rgba = tok.accent,
            .border_width = 1.2,
        }) catch {};
        var pbuf: [48]u8 = undefined;
        const q_slice = g_query[0..g_query_len];
        const pstr = std.fmt.bufPrint(&pbuf, "> {s}_", .{q_slice}) catch ">";
        g_atlas.emitText(&g_instances, &ui.len, pstr, r1[0] + 22, r1[1] + 48, 12, tok.accent, null) catch {};

        const matches = g_pal.filter(q_slice);
        var mi: usize = 0;
        while (mi < matches.len and mi < 6) : (mi += 1) {
            const entry = &g_pal.entries[matches[mi].entry_index];
            const ry = r1[1] + 80.0 + @as(f32, @floatFromInt(mi)) * 36.0;
            if (ry + 30.0 > r1[1] + r1[3] - 8.0) break;
            ui.push(.{
                .rect = .{ r1[0] + 12, ry, @max(40, r1[2] - 24), 30 },
                .radii = .{ 8, 8, 8, 8 },
                .fill_rgba = if (mi == 0) .{ 0.12, 0.25, 0.52, 0.85 } else .{ 0.06, 0.09, 0.17, 0.65 },
                .border_rgba = if (mi == 0) tok.accent else tok.border,
                .border_width = 1.0,
            }) catch {};
            g_atlas.emitText(&g_instances, &ui.len, entry.titleSlice(), r1[0] + 20, ry + 9, 10, tok.text_primary, .{ r1[0] + 16, ry, r1[2] - 32, 30 }) catch {};
        }
    }
    if (g_dock.rectForPane(2)) |r2| {
        g_grid.emit(&ui, &g_atlas, r2[0], r2[1] + 30, r2[2], @max(60, r2[3] - 30), 0, 8) catch {};
    }
    g_toasts.emit(&ui, &g_atlas, @as(f32, @floatFromInt(w)) - 296.0, @as(f32, @floatFromInt(h)) - 148.0, 276.0) catch {};

    cpu_raster.rasterizeWithAtlas(&fb, ui.slice(), tok.bg, &g_atlas, g_scratch[0..len]);
    return &g_pixels;
}
