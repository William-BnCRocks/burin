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
const ui_verifier = @import("ui_verifier.zig");
const games3d = @import("games3d.zig");
const apps_classic = @import("apps_classic.zig");
const apps_studio = @import("apps_studio.zig");
const apps_etch = @import("apps_etch.zig");

pub const MAX_WASM_W: u32 = 960;
pub const MAX_WASM_H: u32 = 540;
pub const MAX_WASM_INSTANCES: u32 = 2048;

// 14 studio apps & 3D games (Modes 0..13).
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

// Real unified connected 2D Hookean spring-cloth bio-network (Spring Net):
// 120 x 68 = 8,160 real 4-neighbor coupled nodes & 16,132 real spring edges.
const WNET_COLS: usize = 120;
const WNET_ROWS: usize = 68;
const WNET_NODES: usize = WNET_COLS * WNET_ROWS;
const WCELL_WORLD: f32 = 64.0;

// Mycelium Petri-dish state (8 tendrils x 8 nodes = 64 living hyphae + nutrient spores).
const MYC_TENDRILS: usize = 8;
const MYC_SEGMENTS: usize = 8;
const MYC_MAX_SPORES: usize = 16;
const MycSpore = struct { x: f32 = 0, y: f32 = 0, radius: f32 = 0, active: bool = false };

/// Static-BSS studio showcase runtime (zero heap allocations) delegated to by `wasm_api.zig`.
pub const ShowcaseState = struct {
    kernel: kernel_mod.Kernel = undefined,
    pixels: [MAX_WASM_W * MAX_WASM_H * 4]u8 = undefined,
    scratch: [MAX_WASM_W * MAX_WASM_H * 4]u8 = undefined,
    instances: [MAX_WASM_INSTANCES]instance.Instance = undefined,

    rest_x: [WNET_NODES]f32 = undefined,
    rest_y: [WNET_NODES]f32 = undefined,
    pos_x: [WNET_NODES]f32 = undefined,
    pos_y: [WNET_NODES]f32 = undefined,
    vel_x: [WNET_NODES]f32 = undefined,
    vel_y: [WNET_NODES]f32 = undefined,
    scr_x: [WNET_NODES]f32 = undefined,
    scr_y: [WNET_NODES]f32 = undefined,

    mode: u32 = MODE_ATELIER,
    dock: dock_mod.DockTree = undefined,
    grid: data_grid.DataGrid = undefined,
    pal: fuzzy.CommandPalette = undefined,
    toasts: toast_mod.ToastStack = undefined,
    game: games3d.GameSim = .{},
    classic: apps_classic.ClassicState = undefined,
    phantasm: apps_studio.PhantasmState = .{},
    game_keys: games3d.InputBits = .{},
    game_manual: bool = false,

    query: [32]u8 = @splat(0),
    query_len: u8 = 0,
    dragging_split: bool = false,
    sort_col: u32 = 1,
    sort_asc: bool = true,
    dark_mode: bool = true,
    toast_seq: u32 = 1,
    ready: bool = false,
    root_split: u16 = 0,

    // Atelier state.
    atelier_box_w: f32 = 290.0,
    atelier_scroll_x: f32 = 42.0,

    // Prism state.
    prism_fg_idx: u8 = 0,
    prism_bg_idx: u8 = 0,

    // Lumen state.
    lumen_sun: f32 = 0.36,
    lumen_zones: [3]bool = .{ true, true, false },

    // Pop! state.
    pop_stamp: u8 = 0,

    // Spring Net state.
    zoom_norm: f32 = 0.25,

    // Mycelium Petri-dish state.
    myc_nx: [MYC_TENDRILS][MYC_SEGMENTS]f32 = @splat(@splat(354.0)),
    myc_ny: [MYC_TENDRILS][MYC_SEGMENTS]f32 = @splat(@splat(292.0)),
    myc_tvx: [MYC_TENDRILS]f32 = @splat(0.0),
    myc_tvy: [MYC_TENDRILS]f32 = @splat(0.0),
    myc_pulse: [MYC_TENDRILS]f32 = @splat(0.0),
    myc_spores: [MYC_MAX_SPORES]MycSpore = @splat(.{}),
    myc_gen: u32 = 1,
    myc_iq: u32 = 142,
    myc_species: u8 = 0,

    // Shared pointer & animation state.
    phase: f32 = 0.0,
    pointer_x: f32 = 480.0,
    pointer_y: f32 = 270.0,
    pointer_active: bool = false,
    last_cursor: kit.CursorKind = .default,
    last_inst_count: u32 = 0,
    last_clear: theme.Color = .{ 0.04, 0.06, 0.11, 1.0 },

    fn resetMyceliumDish(self: *ShowcaseState) void {
        const cx: f32 = 354.0;
        const cy: f32 = 292.0;
        var t: usize = 0;
        while (t < MYC_TENDRILS) : (t += 1) {
            const base_a = @as(f32, @floatFromInt(t)) * (std.math.pi * 2.0 / @as(f32, @floatFromInt(MYC_TENDRILS)));
            self.myc_tvx[t] = 0.0;
            self.myc_tvy[t] = 0.0;
            self.myc_pulse[t] = 0.0;
            var seg: usize = 0;
            while (seg < MYC_SEGMENTS) : (seg += 1) {
                const dist = @as(f32, @floatFromInt(seg + 1)) * 20.0;
                self.myc_nx[t][seg] = cx + @cos(base_a) * dist;
                self.myc_ny[t][seg] = cy + @sin(base_a) * dist;
            }
        }
        for (&self.myc_spores) |*sp| sp.active = false;
        self.myc_spores[0] = .{ .x = 175.0, .y = 172.0, .radius = 8.5, .active = true };
        self.myc_spores[1] = .{ .x = 558.0, .y = 194.0, .radius = 8.5, .active = true };
        self.myc_spores[2] = .{ .x = 524.0, .y = 414.0, .radius = 8.5, .active = true };
        self.myc_spores[3] = .{ .x = 196.0, .y = 402.0, .radius = 7.5, .active = true };
    }

    fn dropMyceliumSpore(self: *ShowcaseState, x: f32, y: f32) void {
        for (&self.myc_spores) |*sp| {
            if (!sp.active) {
                sp.* = .{ .x = std.math.clamp(x, 42.0, 668.0), .y = std.math.clamp(y, 82.0, 502.0), .radius = 8.5, .active = true };
                return;
            }
        }
        self.myc_spores[0] = .{ .x = std.math.clamp(x, 42.0, 668.0), .y = std.math.clamp(y, 82.0, 502.0), .radius = 8.5, .active = true };
    }

    fn stepMyceliumOrganism(self: *ShowcaseState, dt: f32) void {
        const cx: f32 = 354.0;
        const cy: f32 = 292.0;
        const seg_len: f32 = 34.0;
        var t: usize = 0;
        while (t < MYC_TENDRILS) : (t += 1) {
            const ft: f32 = @floatFromInt(t);
            const base_a = ft * (std.math.pi * 2.0 / @as(f32, @floatFromInt(MYC_TENDRILS)));
            if (self.myc_pulse[t] > 0.0) self.myc_pulse[t] = @max(0.0, self.myc_pulse[t] - dt * 1.4);

            const tip_x = self.myc_nx[t][MYC_SEGMENTS - 1];
            const tip_y = self.myc_ny[t][MYC_SEGMENTS - 1];

            var best_sp: ?usize = null;
            var best_score: f32 = 1e9;
            for (self.myc_spores, 0..) |sp, si| {
                if (!sp.active) continue;
                const dx = sp.x - tip_x;
                const dy = sp.y - tip_y;
                const d_tip = @sqrt(dx * dx + dy * dy);
                const sa = std.math.atan2(sp.y - cy, sp.x - cx);
                const adiff = @abs(@sin((sa - base_a) * 0.5));
                const sc = d_tip + adiff * 85.0;
                if (sc < best_score) {
                    best_score = sc;
                    best_sp = si;
                }
            }

            var ax: f32 = 0.0;
            var ay: f32 = 0.0;
            if (best_sp) |si| {
                const dx = self.myc_spores[si].x - tip_x;
                const dy = self.myc_spores[si].y - tip_y;
                const d = @sqrt(dx * dx + dy * dy + 1.0);
                ax = (dx / d) * 320.0 + @cos(self.phase * 3.1 + ft * 1.7) * 42.0;
                ay = (dy / d) * 320.0 + @sin(self.phase * 2.7 + ft * 1.9) * 42.0;
            } else {
                const roam_a = base_a + @sin(self.phase * 0.65 + ft * 1.2) * 0.55;
                const roam_r = 155.0 + 55.0 * @sin(self.phase * 0.9 + ft * 0.8);
                const tx = cx + @cos(roam_a) * roam_r;
                const ty = cy + @sin(roam_a) * roam_r;
                ax = (tx - tip_x) * 3.2;
                ay = (ty - tip_y) * 3.2;
            }

            self.myc_tvx[t] = (self.myc_tvx[t] + ax * dt) * 0.88;
            self.myc_tvy[t] = (self.myc_tvy[t] + ay * dt) * 0.88;
            var new_tx = std.math.clamp(tip_x + self.myc_tvx[t] * dt, 34.0, 676.0);
            var new_ty = std.math.clamp(tip_y + self.myc_tvy[t] * dt, 74.0, 510.0);

            const rdx = new_tx - cx;
            const rdy = new_ty - cy;
            const rlen = @sqrt(rdx * rdx + rdy * rdy + 0.01);
            const max_reach = seg_len * @as(f32, @floatFromInt(MYC_SEGMENTS)) * 1.05;
            if (rlen > max_reach) {
                new_tx = cx + (rdx / rlen) * max_reach;
                new_ty = cy + (rdy / rlen) * max_reach;
            }
            self.myc_nx[t][MYC_SEGMENTS - 1] = new_tx;
            self.myc_ny[t][MYC_SEGMENTS - 1] = new_ty;

            if (best_sp) |si| {
                const dx = self.myc_spores[si].x - new_tx;
                const dy = self.myc_spores[si].y - new_ty;
                if (dx * dx + dy * dy < 18.0 * 18.0) {
                    self.myc_spores[si].radius -= dt * 5.2;
                    self.myc_pulse[t] = 1.0;
                    if (self.myc_spores[si].radius <= 2.2) {
                        self.myc_spores[si].active = false;
                        self.myc_iq += 7;
                    }
                }
            }

            var pass: usize = 0;
            while (pass < 2) : (pass += 1) {
                var k: usize = MYC_SEGMENTS - 1;
                while (k > 0) {
                    k -= 1;
                    const nx = self.myc_nx[t][k + 1];
                    const ny = self.myc_ny[t][k + 1];
                    const dx = self.myc_nx[t][k] - nx;
                    const dy = self.myc_ny[t][k] - ny;
                    const d = @sqrt(dx * dx + dy * dy + 0.01);
                    const w_off = @sin(self.phase * 2.5 + ft * 1.4 + @as(f32, @floatFromInt(k)) * 1.1) * 1.8;
                    self.myc_nx[t][k] = nx + (dx / d) * seg_len - (dy / d) * w_off;
                    self.myc_ny[t][k] = ny + (dy / d) * seg_len + (dx / d) * w_off;
                }
                var prev_x = cx;
                var prev_y = cy;
                var j: usize = 0;
                while (j < MYC_SEGMENTS) : (j += 1) {
                    const dx = self.myc_nx[t][j] - prev_x;
                    const dy = self.myc_ny[t][j] - prev_y;
                    const d = @sqrt(dx * dx + dy * dy + 0.01);
                    const actual_len = @min(d, seg_len);
                    self.myc_nx[t][j] = prev_x + (dx / d) * actual_len;
                    self.myc_ny[t][j] = prev_y + (dy / d) * actual_len;
                    prev_x = self.myc_nx[t][j];
                    prev_y = self.myc_ny[t][j];
                }
            }
        }
    }

    fn initClothNet(self: *ShowcaseState) void {
        const half_w = (@as(f32, @floatFromInt(WNET_COLS - 1)) * WCELL_WORLD) * 0.5;
        const half_h = (@as(f32, @floatFromInt(WNET_ROWS - 1)) * WCELL_WORLD) * 0.5;
        var r: usize = 0;
        while (r < WNET_ROWS) : (r += 1) {
            var c: usize = 0;
            while (c < WNET_COLS) : (c += 1) {
                const idx = r * WNET_COLS + c;
                const wx = @as(f32, @floatFromInt(c)) * WCELL_WORLD - half_w;
                const wy = @as(f32, @floatFromInt(r)) * WCELL_WORLD - half_h;
                self.rest_x[idx] = wx;
                self.rest_y[idx] = wy;
                self.pos_x[idx] = wx;
                self.pos_y[idx] = wy;
                self.vel_x[idx] = 0.0;
                self.vel_y[idx] = 0.0;
            }
        }
    }

    pub fn init(self: *ShowcaseState, width: u32, height: u32, atlas: *atlas_mod.GlyphAtlas) i32 {
        if (width == 0 or height == 0 or width > MAX_WASM_W or height > MAX_WASM_H) return -1;
        self.kernel.initInPlace(width, height);
        atlas.reset();
        self.initClothNet();
        self.myc_gen = 1;
        self.myc_iq = 142;
        self.myc_species = 0;
        self.resetMyceliumDish();
        self.classic.init();
        self.phantasm.reset();
        self.query = @splat(0);
        self.query_len = 0;
        self.dragging_split = false;
        self.sort_col = 1;
        self.sort_asc = true;
        self.dark_mode = true;
        self.toast_seq = 1;
        self.root_split = 0;
        self.atelier_box_w = 290.0;
        self.atelier_scroll_x = 42.0;
        self.prism_fg_idx = 0;
        self.prism_bg_idx = 0;
        self.lumen_sun = 0.36;
        self.lumen_zones = .{ true, true, false };
        self.pop_stamp = 0;
        self.zoom_norm = 0.25;
        self.phase = 0.0;
        self.pointer_x = 480.0;
        self.pointer_y = 270.0;
        self.pointer_active = false;
        self.last_cursor = .default;
        self.last_inst_count = 0;
        self.last_clear = .{ 0.04, 0.06, 0.11, 1.0 };
        self.mode = MODE_ATELIER;
        self.game = .{};
        self.game_keys = .{};
        self.game_manual = false;
        self.game.reset(.sanctum_fps);

        self.dock = .{ .gap = 10.0 };
        self.root_split = self.dock.initRoot(1, "COMMAND PALETTE", .{ 0.22, 0.74, 0.97, 1.0 });
        _ = self.dock.splitLeaf(self.root_split, .horizontal, 0.36, 2, "SUBSYSTEM TELEMETRY (CLICK HEADER)", .{ 0.20, 0.83, 0.60, 1.0 }) catch {};

        self.pal.reset();
        self.pal.register(1, "SORT: P99 LATENCY ASC", "CLICK") catch {};
        self.pal.register(2, "SORT: THROUGHPUT DESC", "CLICK") catch {};
        self.pal.register(3, "VERIFY: WCAG 2.1 AUDIT", "LIVE") catch {};
        self.pal.register(4, "MODE: MYCELIUM NET", "TAB") catch {};
        self.pal.register(5, "WIRE: 0-PIXEL DIFF", "LOCK") catch {};

        self.grid.reset();
        self.grid.setColumns(&.{
            data_grid.ColumnSpec.init("SUBSYSTEM", 160.0, .left, false),
            data_grid.ColumnSpec.init("P99 LAT", 104.0, .right, true),
            data_grid.ColumnSpec.init("QPS", 96.0, .right, true),
            data_grid.ColumnSpec.init("ALLOCS", 80.0, .right, false),
        }) catch {};
        const mint: theme.Color = .{ 0.20, 0.83, 0.60, 1.0 };
        const sky: theme.Color = .{ 0.35, 0.80, 1.0, 1.0 };
        const amber: theme.Color = .{ 0.98, 0.75, 0.20, 1.0 };
        self.grid.addRow(1, mint, &.{ data_grid.CellValue.fromText("FENWICK-65K"), data_grid.CellValue.fromNumber(0.1, "0.1 US", mint), data_grid.CellValue.fromNumber(950.0, "950 K/S", sky), data_grid.CellValue.fromText("0 B") }) catch {};
        self.grid.addRow(2, mint, &.{ data_grid.CellValue.fromText("SPRING-120HZ"), data_grid.CellValue.fromNumber(0.9, "0.9 US", mint), data_grid.CellValue.fromNumber(480.0, "480 K/S", sky), data_grid.CellValue.fromText("0 B") }) catch {};
        self.grid.addRow(3, sky, &.{ data_grid.CellValue.fromText("BEZIER-TTF"), data_grid.CellValue.fromNumber(4.2, "4.2 US", sky), data_grid.CellValue.fromNumber(240.0, "240 K/S", sky), data_grid.CellValue.fromText("0 B") }) catch {};
        self.grid.addRow(4, sky, &.{ data_grid.CellValue.fromText("WIRE-128B"), data_grid.CellValue.fromNumber(0.25, "0.25 US", mint), data_grid.CellValue.fromNumber(390.0, "390 K/S", sky), data_grid.CellValue.fromText("0 B") }) catch {};
        self.grid.addRow(5, amber, &.{ data_grid.CellValue.fromText("TILED-SDF"), data_grid.CellValue.fromNumber(230.0, "0.23 MS", amber), data_grid.CellValue.fromNumber(4360.0, "4.3K FPS", sky), data_grid.CellValue.fromText("0 B") }) catch {};
        self.grid.sortByColumn(self.sort_col, self.sort_asc);

        self.toasts.reset();
        self.query_len = 0;
        self.dragging_split = false;
        self.ready = true;
        return 0;
    }

    pub fn ingestCmd(self: *ShowcaseState, cmd_bytes: *const [128]u8) i32 {
        const cmd = protocol.Command.fromBytes(cmd_bytes) catch return -2;
        if (cmd.header.opcode == @backingInt(protocol.Opcode.set_viewport)) {
            const vp = cmd.payload.viewport;
            if (vp.width == 0 or vp.height == 0 or vp.width > MAX_WASM_W or vp.height > MAX_WASM_H) return -3;
        }
        self.kernel.ingest(&cmd) catch return -3;
        return 0;
    }

    pub fn setMode(self: *ShowcaseState, mode: u32) void {
        self.mode = if (mode < MODE_COUNT) mode else MODE_ATELIER;
        self.dragging_split = false;
        self.game_keys = .{};
        self.game_manual = false;
        if (self.mode == MODE_AETHER_BALL) {
            self.game.reset(.aether_ball);
        } else if (self.mode == MODE_PIXEL_CHASE) {
            self.game.reset(.pixel_chase);
        } else if (self.mode == MODE_SANCTUM_FPS) {
            self.game.reset(.sanctum_fps);
        }
    }

    pub fn setPhantasmFx(self: *ShowcaseState, fx: u32) void {
        self.phantasm.fx = @intCast(fx % 10);
    }

    pub fn wheel(self: *ShowcaseState, delta_y: f32) void {
        if (self.mode == MODE_ATELIER) {
            self.classic.atelier_px = std.math.clamp(self.classic.atelier_px - delta_y * 0.25, 48.0, 1200.0);
        } else if (self.mode == MODE_ORBITAL) {
            self.classic.orb_zoom = std.math.clamp(self.classic.orb_zoom - delta_y * 0.0008, 0.55, 1.85);
        } else if (self.mode == MODE_SPRING_NET) {
            self.zoom_norm = std.math.clamp(self.zoom_norm + delta_y * 0.00055, 0.0, 1.0);
        } else if (self.mode == MODE_ATELIER_LAB) {
            self.atelier_scroll_x = std.math.clamp(self.atelier_scroll_x + delta_y * 0.25, 0.0, 260.0);
        }
    }

    pub fn pointerDown(self: *ShowcaseState, x: f32, y: f32, etch_state: *apps_etch.EtchStudioState) void {
        if (!self.ready) return;
        self.pointer_x = x;
        self.pointer_y = y;
        self.pointer_active = true;

        switch (self.mode) {
            MODE_ATELIER => {
                if (x >= 718.0 and x <= 926.0) {
                    if (y >= 212.0 and y <= 246.0) self.classic.atelier_show_bands = !self.classic.atelier_show_bands else if (y >= 256.0 and y <= 290.0) self.classic.atelier_show_pts = !self.classic.atelier_show_pts else if (y >= 324.0 and y <= 354.0) self.classic.atelier_px = 48.0 + std.math.clamp((x - 718.0) / 208.0, 0.0, 1.0) * 1152.0 else if (y >= 464.0 and y <= 500.0) self.classic.atelier_overflow_fit = !self.classic.atelier_overflow_fit;
                }
            },
            MODE_APEX => {
                if (y >= 462.0 and y <= 504.0) {
                    if (x >= 716.0 and x <= 818.0) {
                        self.classic.apex_pos_btc += 0.25;
                        self.classic.apex_price += 18.4;
                    } else if (x >= 826.0 and x <= 928.0) {
                        self.classic.apex_pos_btc -= 0.25;
                        self.classic.apex_price -= 16.2;
                    }
                }
            },
            MODE_PRISM => {
                if (y >= 464.0 and y <= 520.0) {
                    if (x >= 224.0 and x <= 394.0) {
                        self.classic.prism_col_idx = @intCast(@min(4, @as(u32, @intFromFloat(@max(0.0, (x - 224.0) / 34.0)))));
                    } else if (x >= 414.0 and x <= 540.0) {
                        self.classic.prism_sym = if (self.classic.prism_sym == 8) 12 else if (self.classic.prism_sym == 12) 4 else 8;
                    } else if (x >= 552.0 and x <= 642.0) {
                        self.classic.seedPrismLotus();
                    } else if (x >= 652.0 and x <= 736.0) {
                        self.classic.clearPrism();
                    }
                } else if (x >= 144.0 and x <= 816.0 and y >= 48.0 and y <= 448.0) {
                    self.classic.prism_drawing = true;
                    self.classic.prism_prev_x = (x - 144.0) * 0.5;
                    self.classic.prism_prev_y = (y - 48.0) * 0.5;
                }
            },
            MODE_LUMEN => {
                if (x >= 20.0 and x <= 690.0 and y >= 44.0 and y <= 400.0) {
                    self.classic.lumen_dragging_wipe = true;
                    self.classic.lumen_wipe = std.math.clamp((x - 20.0) / 670.0, 0.04, 0.96);
                } else if (y >= 414.0 and y <= 522.0 and x >= 20.0 and x <= 690.0) {
                    self.classic.lumen_scene = @intCast(@min(2, @as(u32, @intFromFloat(@max(0.0, (x - 20.0) / 228.0)))));
                } else if (x >= 718.0 and x <= 930.0) {
                    if (y >= 104.0 and y <= 132.0) {
                        self.classic.lumen_look = @intCast(@min(3, @as(u32, @intFromFloat(@max(0.0, (x - 718.0) / 53.0)))));
                    } else if (y >= 152.0 and y <= 370.0) {
                        const si: usize = @min(3, @as(usize, @intFromFloat(@max(0.0, (y - 152.0) / 54.0))));
                        const v = std.math.clamp((x - 720.0) / 206.0, 0.0, 1.0);
                        if (si == 0) self.classic.lumen_exposure = v else if (si == 1) self.classic.lumen_contrast = v else if (si == 2) self.classic.lumen_warmth = v else self.classic.lumen_vignette = v;
                    }
                }
            },
            MODE_ORBITAL => {
                if (x >= 18.0 and x <= 592.0 and y >= 44.0 and y <= 524.0) {
                    self.classic.orb_dragging = true;
                    self.classic.orb_drag_x = x;
                    self.classic.orb_drag_y = y;
                } else if (y >= 390.0 and y <= 490.0 and x >= 620.0 and x <= 930.0) {
                    const ki: usize = @min(2, @as(usize, @intFromFloat(@max(0.0, (x - 620.0) / 106.0))));
                    if (ki == 0) self.classic.knob_freq = @mod(self.classic.knob_freq + 0.2, 1.0) else if (ki == 1) self.classic.knob_phase = @mod(self.classic.knob_phase + 0.2, 1.0) else self.classic.knob_orbit = @mod(self.classic.knob_orbit + 0.2, 1.0);
                }
            },
            MODE_POP => {
                if (y >= 464.0 and y <= 516.0) {
                    const bi: usize = @min(3, @as(usize, @intFromFloat(@max(0.0, (x - 22.0) / 234.0))));
                    if (bi == 0) {
                        self.classic.pop_gravity = -self.classic.pop_gravity;
                        self.classic.pop_zero_g = false;
                        self.classic.pop_score += 8;
                    } else if (bi == 1) {
                        for (&self.classic.balls) |*b| {
                            b.vx += (b.x - 480.0) * 1.4;
                            b.vy -= 360.0;
                        }
                        self.classic.pop_score += 12;
                    } else if (bi == 2) {
                        for (&self.classic.balls) |*b| {
                            b.col_idx = (b.col_idx + 1) % 5;
                        }
                        self.classic.pop_score += 5;
                    } else {
                        self.classic.pop_zero_g = !self.classic.pop_zero_g;
                    }
                } else if (x >= 22.0 and x <= 938.0 and y >= 76.0 and y <= 444.0) {
                    for (&self.classic.balls) |*b| {
                        const dx = b.x - x;
                        const dy = b.y - y;
                        const d = @sqrt(dx * dx + dy * dy + 25.0);
                        b.vx += (dx / d) * 320.0;
                        b.vy += (dy / d) * 320.0;
                    }
                    self.classic.pop_score += 4;
                }
            },
            MODE_ATELIER_LAB => {
                if (x >= 520.0 and x <= 900.0 and y >= 450.0 and y <= 496.0) {
                    self.atelier_box_w = std.math.clamp(160.0 + ((x - 520.0) / 380.0) * 220.0, 160.0, 380.0);
                }
            },
            MODE_MYCELIUM => {
                if (x >= 18.0 and x <= 690.0 and y >= 62.0 and y <= 524.0) {
                    self.dropMyceliumSpore(x, y);
                } else if (x >= 716.0 and x <= 926.0 and y >= 346.0 and y <= 386.0) {
                    const a = self.phase * 2.3 + @as(f32, @floatFromInt(self.myc_iq));
                    self.dropMyceliumSpore(354.0 + @cos(a) * 195.0, 292.0 + @sin(a * 1.3) * 145.0);
                } else if (x >= 716.0 and x <= 926.0 and y >= 400.0 and y <= 440.0) {
                    self.myc_species = (self.myc_species + 1) % 4;
                    self.myc_gen += 1;
                    self.myc_iq += 11;
                } else if (x >= 716.0 and x <= 926.0 and y >= 454.0 and y <= 494.0) {
                    self.resetMyceliumDish();
                }
            },
            MODE_PHANTASM => {
                if (x >= 18.0 and x <= 690.0 and y >= 60.0 and y <= 524.0) {
                    self.phantasm.pulse_x = (x - 18.0) * 0.5;
                    self.phantasm.pulse_y = (y - 60.0) * 0.5;
                    self.phantasm.pulse_ttl = 1.0;
                } else if (x >= 706.0 and x <= 936.0) {
                    if (y >= 254.0 and y <= 298.0) {
                        self.phantasm.fx = (self.phantasm.fx + 1) % 10;
                    } else if (y >= 306.0 and y <= 350.0) {
                        self.phantasm.text_fx = (self.phantasm.text_fx + 1) % 6;
                    } else if (y >= 358.0 and y <= 402.0) {
                        self.phantasm.chroma = !self.phantasm.chroma;
                    } else if (y >= 410.0 and y <= 454.0) {
                        self.phantasm.freeze = !self.phantasm.freeze;
                    } else if (y >= 462.0 and y <= 506.0) {
                        self.phantasm.clearMirror();
                    }
                }
            },
            MODE_ETCH => etch_state.handlePointerDown(x, y),
            else => {},
        }
    }

    pub fn pointerMove(self: *ShowcaseState, x: f32, y: f32) void {
        if (!self.ready) return;
        self.pointer_x = x;
        self.pointer_y = y;
        self.pointer_active = true;
        if (self.mode == MODE_PRISM and self.classic.prism_drawing) {
            const nx = std.math.clamp((x - 144.0) * 0.5, 1.0, 334.0);
            const ny = std.math.clamp((y - 48.0) * 0.5, 1.0, 198.0);
            self.classic.paintPrismStroke(self.classic.prism_prev_x, self.classic.prism_prev_y, nx, ny, self.classic.prism_col_idx);
            self.classic.prism_prev_x = nx;
            self.classic.prism_prev_y = ny;
        } else if (self.mode == MODE_LUMEN and self.classic.lumen_dragging_wipe) {
            self.classic.lumen_wipe = std.math.clamp((x - 20.0) / 670.0, 0.04, 0.96);
        } else if (self.mode == MODE_ORBITAL and self.classic.orb_dragging) {
            self.classic.orb_yaw += (x - self.classic.orb_drag_x) * 0.012;
            self.classic.orb_pitch = std.math.clamp(self.classic.orb_pitch + (y - self.classic.orb_drag_y) * 0.008, -0.7, 0.7);
            self.classic.orb_drag_x = x;
            self.classic.orb_drag_y = y;
        }
    }

    pub fn pointerUp(self: *ShowcaseState) void {
        self.dragging_split = false;
        self.classic.prism_drawing = false;
        self.classic.lumen_dragging_wipe = false;
        self.classic.orb_dragging = false;
    }

    pub fn keyChar(self: *ShowcaseState, ch: u8) void {
        if (!self.ready) return;
        if (self.mode == MODE_ATELIER) {
            if (ch >= 0x20 and ch <= 0x7E and self.classic.atelier_len < self.classic.atelier_word.len) {
                self.classic.atelier_word[self.classic.atelier_len] = ch;
                self.classic.atelier_len += 1;
            }
            return;
        }
        if (self.mode == MODE_PHANTASM) {
            if ((ch >= 0x20 and ch <= 0x7E) or ch == '\n') {
                if (self.phantasm.len < self.phantasm.buf.len) {
                    self.phantasm.buf[self.phantasm.len] = ch;
                    self.phantasm.len += 1;
                }
            }
            return;
        }
        if (ch >= 0x20 and ch <= 0x7E and self.query_len < self.query.len) {
            self.query[self.query_len] = ch;
            self.query_len += 1;
        }
    }

    pub fn keyEnter(self: *ShowcaseState) void {
        if (!self.ready) return;
        if (self.mode == MODE_PHANTASM and self.phantasm.len < self.phantasm.buf.len) {
            self.phantasm.buf[self.phantasm.len] = '\n';
            self.phantasm.len += 1;
        }
    }

    /// Supports 0-char Backspace cleanly (can delete all the way to 0 characters).
    pub fn keyBackspace(self: *ShowcaseState) void {
        if (!self.ready) return;
        if (self.mode == MODE_ATELIER) {
            if (self.classic.atelier_len > 0) self.classic.atelier_len -= 1;
            return;
        }
        if (self.mode == MODE_PHANTASM) {
            if (self.phantasm.len > 0) self.phantasm.len -= 1;
            return;
        }
        if (self.query_len > 0) self.query_len -= 1;
    }

    pub fn toggleTheme(self: *ShowcaseState) void {
        self.dark_mode = !self.dark_mode;
    }

    pub fn step(self: *ShowcaseState, dt_ns: u64, atlas: *atlas_mod.GlyphAtlas) u32 {
        const dt_s: f32 = @floatCast(@as(f64, @floatFromInt(@min(dt_ns, 50_000_000))) / 1_000_000_000.0);
        self.phase += dt_s * 1.4;
        self.toasts.step(dt_s);

        if (self.mode == MODE_POP) {
            self.classic.stepPop(dt_s, self.pointer_x, self.pointer_y, self.pointer_active);
        } else if (self.mode == MODE_MYCELIUM) {
            self.stepMyceliumOrganism(dt_s);
        } else if (self.mode == MODE_PHANTASM) {
            apps_studio.stepPhantasmMirror(&self.phantasm, dt_s, self.phase, self.pointer_x, self.pointer_y, atlas);
        } else if (self.mode == MODE_SPRING_NET) {
            self.stepMyceliumCloth(dt_s);
        } else if (self.mode == MODE_AETHER_BALL or self.mode == MODE_PIXEL_CHASE or self.mode == MODE_SANCTUM_FPS) {
            self.game.step(dt_s, self.game_keys, self.game_manual);
        }

        return self.kernel.step(dt_ns).instance_count;
    }

    fn stepMyceliumCloth(self: *ShowcaseState, dt_s: f32) void {
        const cam_zoom: f32 = std.math.pow(f32, 8.2, self.zoom_norm);
        const w_f: f32 = @floatFromInt(self.kernel.viewport_w);
        const h_f: f32 = @floatFromInt(self.kernel.viewport_h);
        const ptr_wx = (self.pointer_x - w_f * 0.5) * cam_zoom;
        const ptr_wy = (self.pointer_y - h_f * 0.5) * cam_zoom;

        const o1x = @cos(self.phase) * 320.0 * cam_zoom * 0.5;
        const o1y = @sin(self.phase * 1.35) * 180.0 * cam_zoom * 0.5;
        const orb_r = 260.0 * cam_zoom * 0.65;
        const orb_r2 = orb_r * orb_r;
        const dt = @min(dt_s, 1.0 / 30.0);

        var r: usize = 1;
        while (r < WNET_ROWS - 1) : (r += 1) {
            var c: usize = 1;
            while (c < WNET_COLS - 1) : (c += 1) {
                const idx = r * WNET_COLS + c;
                const x = self.pos_x[idx];
                const y = self.pos_y[idx];
                var fx = (self.rest_x[idx] - x) * 24.0 +
                    ((self.pos_x[idx - 1] + WCELL_WORLD - x) +
                        (self.pos_x[idx + 1] - WCELL_WORLD - x) +
                        (self.pos_x[idx - WNET_COLS] - x) +
                        (self.pos_x[idx + WNET_COLS] - x)) * 16.0;
                var fy = (self.rest_y[idx] - y) * 24.0 +
                    ((self.pos_y[idx - 1] - y) +
                        (self.pos_y[idx + 1] - y) +
                        (self.pos_y[idx - WNET_COLS] + WCELL_WORLD - y) +
                        (self.pos_y[idx + WNET_COLS] - WCELL_WORLD - y)) * 16.0;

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

                if (self.pointer_active) {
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

                self.vel_x[idx] = (self.vel_x[idx] + fx * dt) * 0.88;
                self.vel_y[idx] = (self.vel_y[idx] + fy * dt) * 0.88;
                self.pos_x[idx] = x + self.vel_x[idx] * dt;
                self.pos_y[idx] = y + self.vel_y[idx] * dt;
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

    pub fn renderRgba(self: *ShowcaseState, atlas: *atlas_mod.GlyphAtlas, etch_state: *apps_etch.EtchStudioState) [*]const u8 {
        const w = @min(self.kernel.viewport_w, MAX_WASM_W);
        const h = @min(self.kernel.viewport_h, MAX_WASM_H);
        const len: usize = @as(usize, w) * @as(usize, h) * 4;
        var fb = cpu_raster.Framebuffer.init(w, h, self.pixels[0..len]);
        const tok = theme.resolve(self.dark_mode);
        var ui = kit.DrawBuilder.init(&self.instances, tok, atlas);

        switch (self.mode) {
            MODE_ATELIER => apps_classic.renderClassicAtelier(&self.classic, &fb, &ui, atlas, self.scratch[0..len], w, h, &self.last_clear),
            MODE_APEX => apps_classic.renderClassicApex(&self.classic, &fb, &ui, atlas, self.scratch[0..len], self.phase, self.pointer_x, self.pointer_y, &self.last_clear),
            MODE_PRISM => apps_classic.renderClassicPrism(&self.classic, &fb, &ui, atlas, self.scratch[0..len], w, h, &self.last_clear),
            MODE_LUMEN => apps_classic.renderClassicLumen(&self.classic, &fb, &ui, atlas, self.scratch[0..len], w, h, &self.last_clear),
            MODE_ORBITAL => apps_classic.renderClassicOrbital(&self.classic, &fb, &ui, atlas, self.scratch[0..len], self.phase, &self.last_clear),
            MODE_POP => apps_classic.renderClassicPop(&self.classic, &fb, &ui, atlas, self.scratch[0..len], &self.last_clear),
            MODE_MYCELIUM => self.renderMyceliumPetri(&fb, &ui, atlas, w, h, len),
            MODE_PHANTASM => apps_studio.renderPhantasm(&self.phantasm, &fb, &ui, atlas, self.scratch[0..len], w, h, self.phase, self.pointer_x, self.pointer_y, &self.last_clear),
            MODE_AETHER_BALL => apps_studio.renderGameHud(&fb, &ui, atlas, self.scratch[0..len], w, h, &self.game, .aether_ball, &self.last_clear),
            MODE_PIXEL_CHASE => apps_studio.renderGameHud(&fb, &ui, atlas, self.scratch[0..len], w, h, &self.game, .pixel_chase, &self.last_clear),
            MODE_SANCTUM_FPS => apps_studio.renderGameHud(&fb, &ui, atlas, self.scratch[0..len], w, h, &self.game, .sanctum_fps, &self.last_clear),
            MODE_ATELIER_LAB => self.renderAtelier(&fb, &ui, atlas, w, h, len),
            MODE_SPRING_NET => self.renderSpringNet(&fb, &ui, atlas, w, h, len),
            MODE_ETCH => etch_state.render(&fb, &ui, atlas, self.scratch[0..len], &self.last_clear),
            else => apps_classic.renderClassicAtelier(&self.classic, &fb, &ui, atlas, self.scratch[0..len], w, h, &self.last_clear),
        }

        self.last_cursor = ui.resolveCursor(self.pointer_x, self.pointer_y);
        self.last_inst_count = ui.len;
        return &self.pixels;
    }

    pub fn verifyCurrentFrame(self: *const ShowcaseState) u32 {
        const rep = ui_verifier.verifyInstances(
            self.instances[0..self.last_inst_count],
            @floatFromInt(self.kernel.viewport_w),
            @floatFromInt(self.kernel.viewport_h),
            self.last_clear,
            4.5,
        );
        return rep.totalViolations();
    }

    fn renderAtelier(self: *ShowcaseState, fb: *cpu_raster.Framebuffer, ui: *kit.DrawBuilder, atlas: *atlas_mod.GlyphAtlas, w: u32, h: u32, len: usize) void {
        const bg: theme.Color = .{ 0.969, 0.953, 0.925, 1.0 };
        const card_bg: theme.Color = .{ 1.0, 0.996, 0.988, 1.0 };
        const ink: theme.Color = .{ 0.102, 0.090, 0.078, 1.0 };
        const muted: theme.Color = .{ 0.34, 0.30, 0.27, 1.0 };
        const rust: theme.Color = .{ 0.72, 0.23, 0.11, 1.0 };
        const border: theme.Color = .{ 0.84, 0.80, 0.74, 1.0 };
        self.last_clear = bg;

        ui.push(.{ .rect = .{ 24, 22, 446, 496 }, .radii = .{ 10, 10, 10, 10 }, .fill_rgba = card_bg, .border_rgba = border, .border_width = 1.5 }) catch {};
        ui.textBox(46, 42, 400, 18, "ATELIER // QUADRATIC BEZIER TYPE SPECIMEN", 12, rust, .clip, 0) catch {};
        ui.push(.{ .rect = .{ 46, 66, 402, 2 }, .fill_rgba = ink }) catch {};
        ui.textBox(46, 152, 402, 24, "Proportional TrueType Outlines (1,477 Curves)", 15, ink, .clip, 0) catch {};
        ui.textBox(46, 182, 402, 20, "Band-indexed analytical coverage with zero heap allocs.", 12, muted, .clip, 0) catch {};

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
                .rect = .{ 514, my + 18, self.atelier_box_w, 34 },
                .radii = .{ 6, 6, 6, 6 },
                .fill_rgba = .{ 0.94, 0.91, 0.87, 1.0 },
                .border_rgba = rust,
                .border_width = 1.2,
            }) catch {};
            ui.textBox(522, my + 26, self.atelier_box_w - 16, 22, if (ov == .visible) "VISIBLE: DRAWS WITHOUT CLIPPING" else sample, 14, ink, if (ov == .visible) .clip else ov, self.atelier_scroll_x) catch {};
            my += 68.0;
        }

        ui.textBox(514, 434, 380, 14, "CONTAINER WIDTH (CLICK TRACK TO RESIZE BOXES)", 11, muted, .clip, 0) catch {};
        ui.registerCursor(514, 452, 390, 36, .ew_resize);
        ui.push(.{ .rect = .{ 514, 464, 390, 10 }, .radii = .{ 5, 5, 5, 5 }, .fill_rgba = border }) catch {};
        const knob_t = std.math.clamp((self.atelier_box_w - 160.0) / 220.0, 0.0, 1.0);
        ui.push(.{ .rect = .{ 514, 464, knob_t * 390.0, 10 }, .radii = .{ 5, 5, 5, 5 }, .fill_rgba = rust }) catch {};
        ui.push(.{ .rect = .{ 506 + knob_t * 390.0, 456, 22, 26 }, .radii = .{ 6, 6, 6, 6 }, .fill_rgba = ink }) catch {};

        cpu_raster.rasterizeWithAtlas(fb, ui.slice(), bg, atlas, self.scratch[0..len]);
        atlas.font_cache.renderTextClipped(fb.pixels, w, h, "Atelier.", 46.0, 82.0, 52.0, ink, .{ 44.0, 74.0, 404.0, 68.0 });
    }

    fn renderMyceliumPetri(self: *ShowcaseState, fb: *cpu_raster.Framebuffer, ui: *kit.DrawBuilder, atlas: *atlas_mod.GlyphAtlas, w: u32, h: u32, len: usize) void {
        _ = w;
        _ = h;
        const bg: theme.Color = .{ 0.016, 0.031, 0.027, 1.0 };
        const panel: theme.Color = .{ 0.043, 0.078, 0.071, 1.0 };
        const border: theme.Color = .{ 0.114, 0.231, 0.196, 1.0 };
        const text_hi: theme.Color = .{ 0.90, 0.99, 0.95, 1.0 };
        const text_mid: theme.Color = .{ 0.52, 0.74, 0.68, 1.0 };
        const ink: theme.Color = .{ 0.04, 0.06, 0.05, 1.0 };
        const species_cols = [4]theme.Color{
            .{ 0.64, 1.0, 0.07, 1.0 },
            .{ 0.24, 0.94, 0.84, 1.0 },
            .{ 0.98, 0.78, 0.22, 1.0 },
            .{ 0.84, 0.56, 1.0, 1.0 },
        };
        const species_names = [4][]const u8{
            "PHYSARUM POLYCEPHALUM",
            "MYCENA CHLOROPHOS",
            "CORDYCEPS SINENSIS",
            "PANELLUS STIPTICUS",
        };
        const bio = species_cols[self.myc_species % 4];
        self.last_clear = bg;

        ui.push(.{ .rect = .{ 18, 12, 924, 38 }, .radii = .{ 10, 10, 10, 10 }, .fill_rgba = panel, .border_rgba = border, .border_width = 1.2 }) catch {};
        ui.textBox(34, 24, 440, 16, "MYCELIUM // LIVING BIOLUMINESCENT ORGANISM", 12, bio, .clip, 0) catch {};
        ui.textBox(500, 25, 424, 14, "CLICK PETRI DISH TO DROP NUTRIENT SPORES | WATCH IT HUNT", 10, text_mid, .clip, 0) catch {};

        ui.registerCursor(18, 60, 672, 464, .crosshair);
        ui.push(.{ .rect = .{ 18, 60, 672, 464 }, .radii = .{ 14, 14, 14, 14 }, .fill_rgba = bg, .border_rgba = border, .border_width = 1.4 }) catch {};

        const cx: f32 = 354.0;
        const cy: f32 = 292.0;
        var t: usize = 0;
        while (t < MYC_TENDRILS) : (t += 1) {
            var px = cx;
            var py = cy;
            var seg: usize = 0;
            while (seg < MYC_SEGMENTS) : (seg += 1) {
                const nx = self.myc_nx[t][seg];
                const ny = self.myc_ny[t][seg];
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
        ui.push(.{ .rect = .{ cx - 5, cy - 5, 10, 10 }, .radii = .{ 5, 5, 5, 5 }, .fill_rgba = bio }) catch {};

        for (self.myc_spores) |sp| {
            if (!sp.active) continue;
            ui.push(.{
                .rect = .{ sp.x - sp.radius, sp.y - sp.radius, sp.radius * 2.0, sp.radius * 2.0 },
                .radii = .{ sp.radius, sp.radius, sp.radius, sp.radius },
                .fill_rgba = .{ 0.98, 0.72, 0.28, 1.0 },
            }) catch {};
        }

        ui.push(.{ .rect = .{ 702, 60, 240, 464 }, .radii = .{ 14, 14, 14, 14 }, .fill_rgba = panel, .border_rgba = border, .border_width = 1.4 }) catch {};
        ui.textBox(720, 80, 204, 14, "SPECIMEN TELEMETRY", 11, bio, .clip, 0) catch {};
        ui.textBox(720, 106, 204, 16, species_names[self.myc_species % 4], 12, text_hi, .fit, 0) catch {};

        var iqbuf: [32]u8 = undefined;
        const iqstr = std.fmt.bufPrint(&iqbuf, "SWARM IQ: {d}", .{self.myc_iq}) catch "SWARM IQ";
        ui.textBox(720, 142, 204, 22, iqstr, 17, text_hi, .clip, 0) catch {};

        var gbuf: [32]u8 = undefined;
        const gstr = std.fmt.bufPrint(&gbuf, "MUTATION GEN #{d}", .{self.myc_gen}) catch "GEN";
        ui.textBox(720, 178, 204, 14, gstr, 11, text_mid, .clip, 0) catch {};
        ui.textBox(720, 208, 204, 14, "64 LIVING HYPHAE NODES", 11, text_mid, .clip, 0) catch {};
        ui.textBox(720, 232, 204, 14, "PERISTALTIC CHEMOSENSING", 11, text_mid, .clip, 0) catch {};
        ui.textBox(720, 256, 204, 14, "SYMBIOSIS: ACTIVE", 11, bio, .clip, 0) catch {};

        ui.registerCursor(716, 346, 210, 40, .pointer);
        ui.push(.{ .rect = .{ 716, 346, 210, 40 }, .radii = .{ 10, 10, 10, 10 }, .fill_rgba = bio }) catch {};
        ui.textBox(758, 360, 140, 16, "DROP SPORE", 12, ink, .clip, 0) catch {};

        ui.registerCursor(716, 400, 210, 40, .pointer);
        ui.push(.{ .rect = .{ 716, 400, 210, 40 }, .radii = .{ 10, 10, 10, 10 }, .fill_rgba = .{ 0.72, 0.44, 1.0, 1.0 } }) catch {};
        ui.textBox(746, 414, 160, 16, "MUTATE SPECIES", 12, ink, .clip, 0) catch {};

        ui.registerCursor(716, 454, 210, 40, .pointer);
        ui.push(.{ .rect = .{ 716, 454, 210, 40 }, .radii = .{ 10, 10, 10, 10 }, .fill_rgba = .{ 1.0, 0.36, 0.46, 1.0 } }) catch {};
        ui.textBox(758, 468, 140, 16, "RESET DISH", 12, ink, .clip, 0) catch {};

        cpu_raster.rasterizeWithAtlas(fb, ui.slice(), bg, atlas, self.scratch[0..len]);
    }

    fn renderSpringNet(self: *ShowcaseState, fb: *cpu_raster.Framebuffer, ui: *kit.DrawBuilder, atlas: *atlas_mod.GlyphAtlas, w: u32, h: u32, len: usize) void {
        self.last_clear = .{ 0.028, 0.071, 0.051, 1.0 };
        var p: usize = 0;
        while (p < len) : (p += 4) {
            self.pixels[p + 0] = 7;
            self.pixels[p + 1] = 18;
            self.pixels[p + 2] = 13;
            self.pixels[p + 3] = 255;
        }

        const cam_zoom: f32 = std.math.pow(f32, 8.2, self.zoom_norm);
        const inv_zoom = 1.0 / cam_zoom;
        const cx: f32 = @as(f32, @floatFromInt(w)) * 0.5;
        const cy: f32 = @as(f32, @floatFromInt(h)) * 0.5;
        const cell_px = WCELL_WORLD * inv_zoom;

        var on_screen: usize = 0;
        var i: usize = 0;
        while (i < WNET_NODES) : (i += 1) {
            const sx = cx + self.pos_x[i] * inv_zoom;
            const sy = cy + self.pos_y[i] * inv_zoom;
            self.scr_x[i] = sx;
            self.scr_y[i] = sy;
            if (sx >= 0 and sx < @as(f32, @floatFromInt(w)) and sy >= 0 and sy < @as(f32, @floatFromInt(h))) on_screen += 1;
        }

        const gain: f32 = std.math.clamp(45.0 + cell_px * 2.2, 55.0, 165.0);
        var r: usize = 0;
        while (r < WNET_ROWS) : (r += 1) {
            var c: usize = 0;
            while (c < WNET_COLS) : (c += 1) {
                const idx = r * WNET_COLS + c;
                const ax = self.scr_x[idx];
                const ay = self.scr_y[idx];
                if (c + 1 < WNET_COLS) {
                    const bx = self.scr_x[idx + 1];
                    const by = self.scr_y[idx + 1];
                    const st = std.math.clamp(@abs(@sqrt((bx - ax) * (bx - ax) + (by - ay) * (by - ay)) - cell_px) / @max(2.0, cell_px * 0.45), 0.0, 1.0);
                    drawFastEdge(self.pixels[0..len], w, h, ax, ay, bx, by, @intFromFloat(gain * (0.20 + 0.78 * st)), @intFromFloat(gain * (0.72 + 0.16 * st)), @intFromFloat(gain * (0.38 - 0.18 * st)));
                }
                if (r + 1 < WNET_ROWS) {
                    const bx = self.scr_x[idx + WNET_COLS];
                    const by = self.scr_y[idx + WNET_COLS];
                    const st = std.math.clamp(@abs(@sqrt((bx - ax) * (bx - ax) + (by - ay) * (by - ay)) - cell_px) / @max(2.0, cell_px * 0.45), 0.0, 1.0);
                    drawFastEdge(self.pixels[0..len], w, h, ax, ay, bx, by, @intFromFloat(gain * (0.36 + 0.62 * st)), @intFromFloat(gain * (0.64 - 0.10 * st)), @intFromFloat(gain * (0.28 - 0.12 * st)));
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
        ui.progressBar(@as(f32, @floatFromInt(w)) - 318.0, @as(f32, @floatFromInt(h)) - 42.0, 280.0, 8.0, self.zoom_norm, .{ 0.32, 0.84, 0.54, 1.0 }, .{ 0.96, 0.78, 0.28, 1.0 }) catch {};

        cpu_raster.rasterizeOverlayWithAtlas(fb, ui.slice(), atlas, self.scratch[0..len]);
    }
};

test "ShowcaseState rejects out-of-bounds viewports and steps modes cleanly" {
    const gpa = std.testing.allocator;
    const state = try gpa.create(ShowcaseState);
    defer gpa.destroy(state);
    state.* = .{};
    const atlas = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(atlas);
    const etch_state = try gpa.create(apps_etch.EtchStudioState);
    defer gpa.destroy(etch_state);
    etch_state.init();

    try std.testing.expectEqual(@as(i32, -1), state.init(0, 540, atlas));
    try std.testing.expectEqual(@as(i32, -1), state.init(MAX_WASM_W + 1, 540, atlas));
    try std.testing.expectEqual(@as(i32, 0), state.init(960, 540, atlas));
    state.setMode(MODE_ATELIER_LAB);
    _ = state.step(16_666_667, atlas);
    _ = state.renderRgba(atlas, etch_state);
    try std.testing.expectEqual(@as(u32, 0), state.verifyCurrentFrame());
}

test "wasm_showcase: init succeeds on uninitialized memory and isolates Phantasm instances" {
    const allocator = std.testing.allocator;
    const atlas = try allocator.create(atlas_mod.GlyphAtlas);
    defer allocator.destroy(atlas);
    atlas.* = undefined;

    const etch_state = try allocator.create(apps_etch.EtchStudioState);
    defer allocator.destroy(etch_state);
    etch_state.init();

    const a = try allocator.create(ShowcaseState);
    defer allocator.destroy(a);
    a.* = undefined;
    try std.testing.expectEqual(@as(i32, 0), a.init(320, 240, atlas));
    _ = a.step(16_666_667, atlas);
    const px_a = a.renderRgba(atlas, etch_state);
    try std.testing.expectEqual(@as(u8, 255), px_a[3]);

    const b = try allocator.create(ShowcaseState);
    defer allocator.destroy(b);
    b.* = undefined;
    try std.testing.expectEqual(@as(i32, 0), b.init(320, 240, atlas));

    a.setMode(MODE_PHANTASM);
    b.setMode(MODE_PHANTASM);
    var i: usize = 0;
    while (i < 32) : (i += 1) a.keyBackspace();
    try std.testing.expectEqual(@as(u16, 0), a.phantasm.len);
    a.keyChar('Z');
    try std.testing.expectEqual(@as(u16, 1), a.phantasm.len);
    try std.testing.expectEqual(@as(u8, 'Z'), a.phantasm.buf[0]);

    // Re-initializing B must not clobber A's Phantasm text buffer.
    try std.testing.expectEqual(@as(i32, 0), b.init(320, 240, atlas));
    try std.testing.expectEqual(@as(u16, 1), a.phantasm.len);
    try std.testing.expectEqual(@as(u8, 'Z'), a.phantasm.buf[0]);
    try std.testing.expect(b.phantasm.len > 1);
}
