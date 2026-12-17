//! Standalone benchmark fixtures. All returned spans borrow static Wasm memory.
const std = @import("std");
const etch = @import("etch.zig");
const layout = @import("layout.zig");
const DomPatch = @import("etch_dom_patch.zig").DomPatch;
const Instance = @import("instance.zig").Instance;
const Kind = @import("instance.zig").Kind;

const Scene = enum { market, transit };
const instruments = [_][]const u8{ "Aster / USD", "Cobalt / USD", "Meridian / USD", "Vega / USD" };
const panel_id = 6;
const canvas_id = 5;

var scene: ?Scene = null;
var previous: u32 = 0;
var compositor: etch.EtchCompositor = undefined;
var html: [4096]u8 = undefined;
var html_size: u32 = 0;
var patches: [2]DomPatch = undefined;
var patch_count: u32 = 0;
var instances: [4096]Instance = undefined;

export fn html_ptr() u32 {
    return @intCast(@intFromPtr(&html));
}

export fn html_len() u32 {
    return html_size;
}

export fn instances_ptr() u32 {
    return @intCast(@intFromPtr(&instances));
}

export fn patches_ptr() u32 {
    return @intCast(@intFromPtr(&patches));
}

export fn patches_len() u32 {
    return patch_count * @sizeOf(DomPatch);
}

fn name(s: Scene, selection: u32) []const u8 {
    return switch (s) {
        .market => instruments[selection],
        .transit => lines[selection].name,
    };
}

fn addNode(id: u32, role: layout.Role, bounds: [4]f32, label: []const u8) !void {
    _ = try compositor.kernel.arena.upsertNode(id, panel_id, .{
        .role = role,
        .focusable = role == .button,
        .position = .absolute,
        .pos_x = bounds[0],
        .pos_y = bounds[1],
        .width = bounds[2],
        .height = bounds[3],
    }, label);
}

fn renderHtml(s: Scene) !void {
    const title = if (s == .market) "Market tape" else "Transit atlas";
    compositor.initInPlace(960, 540);
    const surface = &compositor.surfaces[0];
    surface.* = .{
        .alive = true,
        .surface_id = 1,
        .root_node_id = panel_id,
        .flags = etch.SURFACE_FLAG_VISIBLE,
        .bounds = .{ 0, 0, 960, 540 },
        .title_len = @intCast(title.len),
    };
    @memcpy(surface.title[0..title.len], title);
    compositor.surface_count = 1;

    const arena = &compositor.kernel.arena;
    _ = try arena.upsertNode(panel_id, layout.ROOT_PARENT_ID, .{ .role = .panel, .width = 960, .height = 540 }, "");
    try addNode(1, .heading, .{ 0, 0, 200, 60 }, title);
    try addNode(2, .button, .{ 780, 0, 180, 60 }, if (s == .market) "Next instrument" else "Next line");
    try addNode(3, .text, .{ 200, 0, 200, 60 }, name(s, 0));
    try addNode(4, .text, .{ 400, 0, 380, 60 }, if (s == .market) "Price · USD" else "Nearest stop");
    try addNode(canvas_id, .canvas_island, .{ 0, 60, 960, 480 }, "");
    arena.computeLayout(960, 540);

    var page: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&page);
    try compositor.writeSemanticHtml(&writer, title);
    const doc = writer.buffered();
    const start = std.mem.find(u8, doc, "<section ") orelse return error.MissingSurface;
    const end = std.mem.find(u8, doc, "</main>") orelse return error.MissingMain;

    @memcpy(html[0 .. end - start], doc[start..end]);
    html_size = @intCast(end - start);
}

pub export fn init(scene_id: u32) u32 {
    scene = null;
    previous = 0;
    html_size = 0;
    patch_count = 0;
    const s: Scene = switch (scene_id) {
        0 => .market,
        1 => .transit,
        else => return 0,
    };
    renderHtml(s) catch return 0;
    scene = s;
    return 1;
}

fn setText(id: u32, text: []const u8) void {
    patches[patch_count] = DomPatch.initText(.set_text, id, panel_id, 1, @backingInt(layout.Role.text), 0, @splat(0), text);
    patch_count += 1;
}

pub export fn frame(tick: u32, selection: u32, x_permille: u32, y_permille: u32, width: u32, height: u32) u32 {
    patch_count = 0;
    const s = scene orelse return 0;
    if (selection >= 4 or width == 0 or height == 0) return 0;
    const x = float(@min(x_permille, 1000)) * 0.96;
    const y = float(@min(y_permille, 1000)) * 0.48;
    var canvas: Canvas = .{ .sx = float(width) / 960, .sy = float(height) / 480 };
    canvas.box(0, 0, 960, 480, 0, ink);
    var buf: [64]u8 = undefined;
    const metric = switch (s) {
        .market => market(&canvas, tick, selection, x, y, &buf),
        .transit => transit(&canvas, tick, selection, x, y, &buf),
    } catch return 0;
    canvas.crosshair(x, y);
    if (canvas.count > instances.len) return 0;
    if (selection != previous) setText(3, name(s, selection));
    setText(4, metric);
    previous = selection;
    return canvas.count;
}

const Color = [4]f32;
const ink = rgb(0x101923);
const mint = rgb(0x42d3aa);
const coral = rgb(0xff806e);
const paper = rgb(0xe2f2ff);

fn float(i: anytype) f32 {
    return @floatFromInt(i);
}

fn rgb(hex: u24) Color {
    return .{ float(hex >> 16) / 255, float((hex >> 8) & 255) / 255, float(hex & 255) / 255, 1 };
}

fn alpha(color: Color, opacity: f32) Color {
    return .{ color[0], color[1], color[2], opacity };
}

// Random access keeps the same candle or city lot stable across redraws.
fn hash(index: u32) u32 {
    var v = index *% 0x9e3779b9;
    v = (v ^ (v >> 16)) *% 0x85ebca6b;
    return v ^ (v >> 13);
}

fn noise(index: u32) f32 {
    return float(hash(index) & 0xffff) / 65535;
}

const Canvas = struct {
    sx: f32,
    sy: f32,
    count: u32 = 0,

    fn scale(c: Canvas) f32 {
        return @min(c.sx, c.sy);
    }

    fn emit(c: *Canvas, item: Instance) void {
        if (c.count < instances.len) {
            instances[c.count] = item;
            instances[c.count].node_id = canvas_id;
            instances[c.count].z_order = c.count;
        }
        c.count += 1;
    }

    fn box(c: *Canvas, x: f32, y: f32, w: f32, h: f32, radius: f32, color: Color) void {
        c.emit(.{ .rect = .{ x * c.sx, y * c.sy, w * c.sx, h * c.sy }, .radii = @splat(radius * c.scale()), .fill_rgba = color });
    }

    fn dot(c: *Canvas, x: f32, y: f32, radius: f32, color: Color) void {
        const r = radius * c.scale();
        c.emit(.{ .rect = .{ x * c.sx - r, y * c.sy - r, 2 * r, 2 * r }, .radii = @splat(r), .fill_rgba = color });
    }

    fn stroke(c: *Canvas, x0: f32, y0: f32, x1: f32, y1: f32, weight: f32, color: Color) void {
        c.emit(.{
            .kind = @backingInt(Kind.segment),
            .rect = .{ x0 * c.sx, y0 * c.sy, x1 * c.sx, y1 * c.sy },
            .border_width = weight * c.scale(),
            .fill_rgba = color,
        });
    }

    fn crosshair(c: *Canvas, x: f32, y: f32) void {
        const guide = alpha(paper, 0.56);
        for (0..96) |i| c.stroke(float(i) * 10, y, float(i) * 10 + 4, y, 1, guide);
        for (0..48) |i| c.stroke(x, float(i) * 10, x, float(i) * 10 + 4, 1, guide);
        c.dot(x, y, 8, ink);
        c.dot(x, y, 6, paper);
        c.dot(x, y, 3.5, ink);
    }
};

// Seven-segment numerals keep both islands independent of a font atlas.
fn digit(c: *Canvas, x: f32, y: f32, value: u32, color: Color) void {
    const masks = [_]u8{ 0x3f, 0x06, 0x5b, 0x4f, 0x66, 0x6d, 0x7d, 0x07, 0x7f, 0x6f };
    const bars = [_][4]f32{
        .{ 0, 0, 6, 0 },  .{ 6, 0, 6, 5 }, .{ 6, 5, 6, 10 }, .{ 0, 10, 6, 10 },
        .{ 0, 5, 0, 10 }, .{ 0, 0, 0, 5 }, .{ 0, 5, 6, 5 },
    };
    for (bars, 0..) |bar, i| {
        if (masks[value] & (@as(u8, 1) << @intCast(i)) != 0)
            c.stroke(x + bar[0], y + bar[1], x + bar[2], y + bar[3], 1.5, color);
    }
}

fn pair(c: *Canvas, x: f32, y: f32, n: u32, color: Color) void {
    digit(c, x, y, n / 10, color);
    digit(c, x + 10, y, n % 10, color);
}

fn priceLabel(c: *Canvas, y: f32, cents: u32, color: Color) void {
    // On narrow screens keep the exact cents in the semantic readout.
    if (c.sx < 0.7) {
        var compact: Canvas = .{ .sx = c.sx * 2, .sy = c.sy, .count = c.count };
        const dollars = (cents + 50) / 100;
        digit(&compact, 449, y - 5, dollars / 100, color);
        pair(&compact, 459, y - 5, dollars % 100, color);
        c.count = compact.count;
        return;
    }
    digit(c, 899, y - 5, cents / 10000, color);
    pair(c, 909, y - 5, cents / 100 % 100, color);
    c.dot(929, y + 5, 1.2, color);
    pair(c, 933, y - 5, cents % 100, color);
}

// Interpolate the broad trend, then add independent swings and trade noise.
fn quote(index: u32, selection: u32) f32 {
    const knots = [_]f32{ 278, 237, 258, 153, 115, 168, 148, 215, 187, 106, 76, 138, 112, 64, 151, 186, 161, 246, 291, 223 };
    const t = index + 37 * selection;
    const a = knots[t / 8 % knots.len];
    const b = knots[(t / 8 + 1) % knots.len];
    return a + (b - a) * float(t % 8) / 8 + 13 * @sin(float(t) * 0.86) + 38 * (noise(t + 41) - 0.5);
}

fn price(selection: u32, y: f32) u32 {
    const high = [_]u32{ 18800, 32700, 14600, 51200 };
    return @intFromFloat(@round(float(high[selection]) + (20 - y) * (400.0 / 56.0)));
}

fn market(c: *Canvas, tick: u32, selection: u32, x: f32, y: f32, buf: []u8) ![]const u8 {
    const grid = rgb(0x253240);
    const label = rgb(0x93aabc);
    const first = tick / 60;
    const shift = float(tick % 60) / 60;
    const start = 570 + first; // 09:30, one minute per candle
    const wave = shift * std.math.tau;
    const live_y = quote(first + 110, selection) + 8 * @sin(wave * 2) + 4 * @sin(wave * 5);
    const last = price(selection, live_y);
    const live_color = if (live_y < quote(first + 109, selection)) mint else coral;
    for (0..7) |row| {
        const top = 20 + 56 * float(row);
        c.stroke(0, top, 885, top, 1, grid);
        if (@abs(top - live_y) > 20) priceLabel(c, top, price(selection, top), label);
    }
    c.stroke(885, 0, 885, 448, 1, grid);
    c.stroke(0, 448, 885, 448, 1, grid);
    for (0..110) |i| {
        const minute = start + @as(u32, @intCast(i));
        const left = 12 + (float(i) - shift) * 8;
        c.stroke(left, 448, left, if (minute % 5 == 0) 453 else 450, 1, label);
        if (minute % 15 != 0) continue;
        c.stroke(left, 0, left, 447, 1, grid);
        const narrow = c.sx < 0.7;
        const stretch: f32 = if (narrow) 2 else 1;
        if (left < 24 * stretch or (narrow and minute % 30 != 0)) continue;
        var axis: Canvas = .{ .sx = c.sx * stretch, .sy = c.sy, .count = c.count };
        const center = left / stretch;
        pair(&axis, center - 20, 460, minute / 60 % 24, label);
        axis.dot(center, 463, 1, label);
        axis.dot(center, 467, 1, label);
        pair(&axis, center + 4, 460, minute % 60, label);
        c.count = axis.count;
    }

    var open = quote(first, selection);
    var fast = open;
    var slow = open;
    for (0..110) |i| {
        const index = first + 1 + @as(u32, @intCast(i));
        const left = 12 + (float(i) - shift) * 8;
        const close = if (i == 109) live_y else quote(index, selection);
        const color = if (close < open) mint else coral;
        const top = @min(open, close);
        const body = @abs(open - close);
        const high = top - 3 - noise(index + 831) * 15;
        const low = @max(open, close) + 3 + noise(index + 141) * 14;
        c.stroke(left, high, left, low, 1.3, color);
        c.box(left - 2.8, top, 5.6, @max(body, 2), 0.7, color);
        const volume = @min(78, 6 + body * 0.75 + noise(index + 293) * 31);
        c.box(left - 3, 447 - volume, 6, volume, 0.8, alpha(color, 0.54));

        const prev_fast = fast;
        const prev_slow = slow;
        fast += (close - fast) * 0.22;
        slow += (close - slow) * 0.076;
        if (i > 0) {
            c.stroke(left - 8, prev_slow, left, slow, 1.8, rgb(0x659efa));
            c.stroke(left - 8, prev_fast, left, fast, 1.5, rgb(0xffc375));
        }
        open = close;
    }
    for (0..88) |i| c.stroke(float(i) * 10, live_y, float(i) * 10 + 4, live_y, 1, alpha(live_color, 0.7));
    c.dot(884 - shift * 8, live_y, 9, alpha(live_color, 0.2));
    c.dot(884 - shift * 8, live_y, 3.5, live_color);
    c.box(890, live_y - 12, 68, 24, 4, live_color);
    priceLabel(c, live_y, last, ink);

    const minute = start + @as(u32, @intFromFloat(@round(std.math.clamp((x - 12) / 8 + shift, 0, 109))));
    const cursor = price(selection, y);
    return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2} · ${d}.{d:0>2} · Last ${d}.{d:0>2}", .{
        minute / 60 % 24, minute % 60, cursor / 100, cursor % 100, last / 100, last % 100,
    });
}

const Point = [2]f32;
const Line = struct {
    name: []const u8,
    color: Color,
    stops: []const Point,
};

// Shared coordinates are interchanges. Stop numbering follows travel order.
const lines = [_]Line{
    .{ .name = "01 · Harbor", .color = rgb(0x4fa8ff), .stops = &.{
        .{ 48, 158 },  .{ 160, 158 }, .{ 240, 238 }, .{ 354, 238 }, .{ 480, 238 },
        .{ 620, 238 }, .{ 705, 153 }, .{ 810, 153 }, .{ 910, 153 },
    } },
    .{ .name = "02 · Meridian", .color = rgb(0xb991ff), .stops = &.{
        .{ 180, 40 },  .{ 240, 100 }, .{ 240, 158 }, .{ 240, 238 }, .{ 325, 323 },
        .{ 480, 323 }, .{ 565, 323 }, .{ 671, 429 }, .{ 810, 429 },
    } },
    .{ .name = "03 · Foundry", .color = rgb(0xff9c4f), .stops = &.{
        .{ 54, 425 },  .{ 146, 333 }, .{ 146, 252 }, .{ 240, 158 }, .{ 354, 158 },
        .{ 434, 78 },  .{ 560, 78 },  .{ 630, 78 },  .{ 705, 153 }, .{ 705, 260 },
        .{ 780, 335 }, .{ 910, 335 },
    } },
    .{ .name = "04 · Parkside", .color = mint, .stops = &.{
        .{ 364, 439 }, .{ 480, 323 }, .{ 480, 238 }, .{ 560, 158 }, .{ 560, 78 }, .{ 514, 32 },
    } },
};

fn path(c: *Canvas, points: []const Point, weight: f32, color: Color) void {
    for (points[0 .. points.len - 1], points[1..]) |a, b|
        c.stroke(a[0], a[1], b[0], b[1], weight, color);
}

fn district(c: *Canvas) void {
    // Vary street spacing and subdivide each block into four building plots.
    const cols = [_]f32{ -10, 48, 104, 160, 205, 240, 309, 354, 417, 480, 524, 560, 620, 657, 705, 765, 810, 870, 910, 969 };
    const rows = [_]f32{ -10, 40, 78, 116, 158, 198, 238, 284, 323, 375, 429, 490 };
    const rooftops = [_]Color{ rgb(0x273646), rgb(0x253443), rgb(0x304051), rgb(0x2a3a4b) };
    for (0..rows.len - 1) |row| {
        for (0..cols.len - 1) |col| {
            const key: u32 = @intCast((row * cols.len + col + 1) * 31);
            const x = cols[col] + 3;
            const y = rows[row] + 3;
            const w = cols[col + 1] - x - 3;
            const h = rows[row + 1] - y - 3;
            if (noise(key) < 0.10) {
                c.box(x, y, w, h, 5, rgb(0x193b36));
                for (1..9) |i| {
                    const n = key + @as(u32, @intCast(i));
                    c.dot(x + 6 + noise(n) * (w - 12), y + 6 + noise(n + 9) * (h - 12), 3 + noise(n + 18) * 4, rgb(0x245246));
                }
                continue;
            }
            c.box(x, y, w, h, 3, rgb(0x1d2a39));
            const split_x = w * (0.35 + noise(key + 1) * 0.3);
            const split_y = h * (0.35 + noise(key + 2) * 0.3);
            for (0..4) |i| {
                const dx = if (i % 2 == 0) 0 else split_x;
                const dy = if (i < 2) 0 else split_y;
                const bw = (if (dx == 0) split_x else w - dx) - 4;
                const bh = (if (dy == 0) split_y else h - dy) - 4;
                const color = rooftops[hash(key + 3 + @as(u32, @intCast(i))) % rooftops.len];
                c.box(x + dx + 2, y + dy + 2, bw, bh, 1.5, color);
            }
        }
    }
    const avenue = [_]Point{ .{ -10, 365 }, .{ 146, 365 }, .{ 398, 113 }, .{ 675, 113 }, .{ 840, 278 }, .{ 970, 278 } };
    const belt = [_]Point{ .{ 64, -10 }, .{ 64, 180 }, .{ 256, 372 }, .{ 698, 372 }, .{ 940, 130 }, .{ 940, -10 } };
    for ([_][]const Point{ &avenue, &belt }) |road| {
        path(c, road, 12, ink);
        path(c, road, 7, rgb(0x425163));
        path(c, road, 1, rgb(0x253341));
    }
    const river = [_]Point{
        .{ 758, -40 }, .{ 727, 40 },  .{ 668, 99 },  .{ 623, 125 }, .{ 600, 168 },
        .{ 590, 230 }, .{ 566, 266 }, .{ 502, 282 }, .{ 435, 282 }, .{ 399, 310 },
        .{ 388, 377 }, .{ 325, 441 }, .{ 308, 510 },
    };
    path(c, &river, 62, ink);
    path(c, &river, 55, rgb(0x285574));
    path(c, &river, 50, rgb(0x103853));
    path(c, &river, 37, rgb(0x10344e));
    for ([_]f32{ 78, 158, 238, 323, 429 }, [_]f32{ 689, 605, 585, 397, 337 }) |y, x| {
        c.stroke(x - 52, y, x + 52, y, 13, ink);
        c.stroke(x - 51, y, x + 51, y, 8, rgb(0x506073));
    }
}

fn isTransfer(p: Point, earlier: []const Line) bool {
    for (earlier) |line| {
        for (line.stops) |stop| {
            if (p[0] == stop[0] and p[1] == stop[1]) return true;
        }
    }
    return false;
}

fn transit(c: *Canvas, tick: u32, selection: u32, x: f32, y: f32, buf: []u8) ![]const u8 {
    district(c);
    const active = lines[selection];
    for (lines, 0..) |line, i| {
        if (i == selection) continue;
        path(c, line.stops, 10, ink);
        path(c, line.stops, 5, line.color);
    }
    path(c, active.stops, 19, alpha(active.color, 0.22));
    path(c, active.stops, 13, ink);
    path(c, active.stops, 8, active.color);
    var nearest: usize = 0;
    var distance: f32 = std.math.inf(f32);
    for (lines, 0..) |line, i| {
        for (line.stops, 0..) |p, j| {
            if (i == selection) {
                const dx = p[0] - x;
                const dy = p[1] - y;
                const d = dx * dx + dy * dy;
                if (d < distance) {
                    distance = d;
                    nearest = j;
                }
            }
            if (j == 0 or j == line.stops.len - 1) {
                c.dot(p[0], p[1], 16, ink);
                c.dot(p[0], p[1], 13, line.color);
                digit(c, p[0] - 3, p[1] - 5, @intCast(i + 1), ink);
            } else if (isTransfer(p, lines[0..i])) {
                c.dot(p[0], p[1], 10, ink);
                c.dot(p[0], p[1], 7.5, paper);
                c.dot(p[0], p[1], 4, ink);
            } else {
                c.dot(p[0], p[1], 7, ink);
                c.dot(p[0], p[1], 4.5, paper);
            }
        }
    }
    const stop = active.stops[nearest];
    const pulse = 0.5 + 0.5 * @sin(float(tick % 120) * (std.math.tau / 120.0));
    c.dot(stop[0], stop[1], 20 + 7 * pulse, alpha(active.color, 0.24));
    // One simulated second per tick, 90 seconds between consecutive stops.
    var eta: u32 = 0;
    for (lines, 0..) |line, i| {
        const legs: u32 = @intCast(line.stops.len - 1);
        const period = legs * 180;
        const step = (tick % period + 39 + @as(u32, @intCast(i * 211))) % period;
        if (i == selection) {
            const arrival = @as(u32, @intCast(nearest)) * 90;
            const outbound = (period + arrival - step) % period;
            const inbound = (period * 2 - arrival - step) % period;
            eta = @min(outbound, inbound);
        }
        const travel = @min(step, period - step);
        const leg = @min(travel / 90, legs - 1);
        const t = float(travel - leg * 90) / 90;
        const a = line.stops[leg];
        const b = line.stops[leg + 1];
        const px = a[0] + (b[0] - a[0]) * t;
        const py = a[1] + (b[1] - a[1]) * t;
        // Keep the terminal number legible as the train turns around.
        if (travel < 16 or travel > legs * 90 - 16) {
            c.dot(px, py, 21, alpha(line.color, 0.30));
            continue;
        }
        c.dot(px, py, 14, alpha(line.color, 0.25));
        c.dot(px, py, 9, ink);
        c.dot(px, py, 7, line.color);
        c.dot(px, py, 4, paper);
    }
    const meters: u32 = @intFromFloat(@round(@sqrt(distance) * 4));
    return std.fmt.bufPrint(buf, "Stop {d:0>2} · {d} m · ETA {d:0>2}:{d:0>2}", .{ nearest + 1, meters, eta / 60, eta % 60 });
}

test "standalone workloads project an Etch island and stream bounded draw lists and text patches" {
    const expect = std.testing.expect;
    try expect(init(2) == 0 and html_len() == 0);
    try expect(frame(0, 0, 0, 0, 960, 480) == 0);
    for (0..2) |id| {
        try expect(init(@intCast(id)) == 1);
        const fragment = html[0..html_len()];
        try expect(std.mem.count(u8, fragment, "<button ") == 1);
        try expect(std.mem.find(u8, fragment, "data-burin-island-id=\"5\"") != null);
        try expect(std.mem.find(u8, fragment, name(scene.?, 0)) != null);
        for (0..4) |i| {
            const selection: u32 = @intCast(i);
            const n = frame(37, selection, 300, 750, 720, 400);
            try expect(n >= 1000 and n <= instances.len);
            for (instances[0..n]) |*item| try expect(item.isValid());
            if (selection != 0) {
                try expect(patches_len() == 256 and patches[0].node_id == 3);
                try std.testing.expectEqualStrings(name(scene.?, selection), patches[0].textSlice());
            }
            const metric = patches[patch_count - 1];
            try expect(metric.node_id == 4 and metric.text_len > 0);
            try expect(frame(38, selection, 300, 750, 720, 400) > 0);
            try expect(patches_len() == 128 and patches[0].node_id == 4);
            try expect(!std.mem.eql(u8, metric.textSlice(), patches[0].textSlice()));
            try expect(frame(std.math.maxInt(u32), selection, 1000, 0, 1, 1) > 0);
        }
        try expect(frame(0, 0, 0, 0, 0, 480) == 0 and patches_len() == 0);
    }
}

pub fn currentName(selection: u32) []const u8 {
    return name(scene.?, selection);
}
pub fn currentMetric() []const u8 {
    const p = &patches[patch_count - 1];
    return p.text[0..p.text_len];
}
pub fn records() [*]const Instance {
    return &instances;
}
