const std = @import("std");
const assert = std.debug.assert;
const instance = @import("instance.zig");
const theme = @import("theme.zig");
const atlas_mod = @import("atlas.zig");
const kit = @import("kit.zig");

pub const MAX_TRACE_LANES: u32 = 8;
pub const MAX_TRACE_SPANS: u32 = 128;

pub const TraceLane = struct {
    id: u32 = 0,
    title: [20]u8 = @splat(0),
    title_len: u8 = 0,
    accent: theme.Color = .{ 0.22, 0.74, 0.97, 1.0 },

    pub fn titleSlice(self: *const TraceLane) []const u8 {
        return self.title[0..self.title_len];
    }
};

pub const TraceSpan = struct {
    id: u32 = 0,
    lane_index: u16 = 0,
    depth: u8 = 0,
    start_us: f32 = 0.0,
    duration_us: f32 = 1.0,
    label: [24]u8 = @splat(0),
    label_len: u8 = 0,
    color: theme.Color = .{ 0.22, 0.74, 0.97, 1.0 },

    pub fn labelSlice(self: *const TraceSpan) []const u8 {
        return self.label[0..self.label_len];
    }
};

/// Static-capacity multi-lane flamegraph and frame trace waterfall profiler widget.
/// Supports horizontal time-window zooming/panning, span hit testing, and zero-allocation
/// `Instance` emission.
pub const Flamegraph = struct {
    lanes: [MAX_TRACE_LANES]TraceLane = @splat(.{}),
    lane_count: u32 = 0,
    spans: [MAX_TRACE_SPANS]TraceSpan = @splat(.{}),
    span_count: u32 = 0,
    window_start_us: f32 = 0.0,
    window_duration_us: f32 = 100.0,
    selected_span_id: u32 = 0,

    pub fn reset(self: *Flamegraph, window_start_us: f32, window_duration_us: f32) void {
        assert(std.math.isFinite(window_duration_us) and window_duration_us > 0.0);
        self.lane_count = 0;
        self.span_count = 0;
        self.window_start_us = window_start_us;
        self.window_duration_us = window_duration_us;
        self.selected_span_id = 0;
    }

    pub fn addLane(self: *Flamegraph, id: u32, title_str: []const u8, accent: theme.Color) error{LanesFull}!u16 {
        if (self.lane_count >= MAX_TRACE_LANES) return error.LanesFull;
        const idx: u16 = @intCast(self.lane_count);
        var l: TraceLane = .{ .id = id, .accent = accent };
        const tl: u8 = @intCast(@min(title_str.len, l.title.len));
        @memcpy(l.title[0..tl], title_str[0..tl]);
        l.title_len = tl;
        self.lanes[idx] = l;
        self.lane_count += 1;
        return idx;
    }

    pub fn addSpan(
        self: *Flamegraph,
        id: u32,
        lane_index: u16,
        depth: u8,
        start_us: f32,
        duration_us: f32,
        label_str: []const u8,
        color: theme.Color,
    ) error{SpansFull}!void {
        assert(lane_index < self.lane_count);
        assert(depth <= 3);
        assert(std.math.isFinite(start_us) and std.math.isFinite(duration_us) and duration_us > 0.0);
        if (self.span_count >= MAX_TRACE_SPANS) return error.SpansFull;

        var s: TraceSpan = .{
            .id = id,
            .lane_index = lane_index,
            .depth = depth,
            .start_us = start_us,
            .duration_us = duration_us,
            .color = color,
        };
        const ll: u8 = @intCast(@min(label_str.len, s.label.len));
        @memcpy(s.label[0..ll], label_str[0..ll]);
        s.label_len = ll;
        self.spans[self.span_count] = s;
        self.span_count += 1;
    }

    pub fn spanRect(
        self: *const Flamegraph,
        span: *const TraceSpan,
        track_x: f32,
        track_y: f32,
        track_w: f32,
        lane_stride: f32,
    ) ?[4]f32 {
        const win_end = self.window_start_us + self.window_duration_us;
        const s_end = span.start_us + span.duration_us;
        if (s_end <= self.window_start_us or span.start_us >= win_end) return null;

        const vis_start = @max(span.start_us, self.window_start_us);
        const vis_end = @min(s_end, win_end);
        const u_start = (vis_start - self.window_start_us) / self.window_duration_us;
        const u_end = (vis_end - self.window_start_us) / self.window_duration_us;

        const sx = track_x + u_start * track_w;
        const sw = @max(4.0, (u_end - u_start) * track_w - 2.0);
        const sy = track_y + @as(f32, @floatFromInt(span.lane_index)) * lane_stride + @as(f32, @floatFromInt(span.depth)) * 24.0;
        return .{ sx, sy, sw, 20.0 };
    }

    pub fn hitTestSpan(
        self: *const Flamegraph,
        px: f32,
        py: f32,
        x: f32,
        y: f32,
        w: f32,
        lane_stride: f32,
    ) ?*const TraceSpan {
        const label_gutter: f32 = 132.0;
        const track_x = x + label_gutter;
        const track_y = y + 44.0;
        const track_w = @max(40.0, w - label_gutter - 16.0);

        var i: u32 = 0;
        while (i < self.span_count) : (i += 1) {
            const sp = &self.spans[i];
            if (self.spanRect(sp, track_x, track_y, track_w, lane_stride)) |r| {
                if (px >= r[0] and px <= r[0] + r[2] and py >= r[1] and py <= r[1] + r[3]) {
                    return sp;
                }
            }
        }
        return null;
    }

    pub fn emit(
        self: *const Flamegraph,
        ui: *kit.DrawBuilder,
        ga: *atlas_mod.GlyphAtlas,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        lane_stride: f32,
    ) !void {
        try ui.card(x, y, w, h, 16.0, true);

        const label_gutter: f32 = 132.0;
        const track_x = x + label_gutter;
        const track_y = y + 44.0;
        const track_w = @max(40.0, w - label_gutter - 16.0);

        // Time ruler header ticks.
        var tick: u32 = 0;
        while (tick <= 4) : (tick += 1) {
            const frac = @as(f32, @floatFromInt(tick)) / 4.0;
            const tx = track_x + frac * track_w;
            try ui.push(.{
                .rect = .{ tx, y + 32.0, 1.0, h - 46.0 },
                .fill_rgba = .{ 1.0, 1.0, 1.0, 0.07 },
            });
            const t_us = self.window_start_us + frac * self.window_duration_us;
            var tbuf: [16]u8 = undefined;
            const t_int: u32 = @intFromFloat(@round(t_us));
            const t_str = std.fmt.bufPrint(&tbuf, "{d} US", .{t_int}) catch "US";
            try ga.emitText(ui.buf, &ui.len, t_str, @min(x + w - 48.0, tx + 4.0), y + 16.0, 10, .{ 0.58, 0.65, 0.76, 1.0 }, null);
        }

        // Lane headers & background rails.
        var li: u32 = 0;
        while (li < self.lane_count) : (li += 1) {
            const lane = &self.lanes[li];
            const ly = track_y + @as(f32, @floatFromInt(li)) * lane_stride;
            if (ly + lane_stride - 6.0 > y + h - 8.0) break;

            try ui.push(.{
                .rect = .{ x + 12.0, ly - 4.0, w - 24.0, lane_stride - 6.0 },
                .radii = .{ 10, 10, 10, 10 },
                .fill_rgba = .{ 0.05, 0.08, 0.15, 0.68 },
                .border_rgba = .{ 1.0, 1.0, 1.0, 0.07 },
                .border_width = 1.0,
            });
            try ui.push(.{
                .rect = .{ x + 18.0, ly + 4.0, 4.0, lane_stride - 22.0 },
                .radii = .{ 2, 2, 2, 2 },
                .fill_rgba = lane.accent,
            });
            try ga.emitText(ui.buf, &ui.len, lane.titleSlice(), x + 28.0, ly + 6.0, 11, .{ 0.90, 0.94, 0.99, 1.0 }, null);
        }

        // Spans.
        var si: u32 = 0;
        while (si < self.span_count) : (si += 1) {
            const sp = &self.spans[si];
            const r = self.spanRect(sp, track_x, track_y, track_w, lane_stride) orelse continue;
            const is_sel = (sp.id == self.selected_span_id);
            try ui.push(.{
                .rect = r,
                .radii = .{ 6, 6, 6, 6 },
                .fill_rgba = .{ sp.color[0], sp.color[1], sp.color[2], if (is_sel) 0.92 else 0.72 },
                .border_rgba = if (is_sel) .{ 1.0, 1.0, 1.0, 0.95 } else .{ sp.color[0], sp.color[1], sp.color[2], 0.95 },
                .border_width = if (is_sel) 1.6 else 1.0,
            });
            if (r[2] >= 36.0) {
                try ga.emitText(ui.buf, &ui.len, sp.labelSlice(), r[0] + 6.0, r[1] + 5.0, 10, .{ 0.04, 0.06, 0.12, 1.0 }, .{ r[0], r[1], r[2] - 4.0, r[3] });
            }
        }
    }
};

test "flamegraph projects time spans into lane rectangles and hit tests spans" {
    var fg: Flamegraph = .{};
    fg.reset(0.0, 100.0);
    const dark = theme.resolve(true);
    const l0 = try fg.addLane(1, "KERNEL THREAD", dark.accent);
    try fg.addSpan(101, l0, 0, 10.0, 40.0, "LAYOUT", dark.accent);
    try fg.addSpan(102, l0, 1, 15.0, 20.0, "PASS 1", dark.success);

    const hit = fg.hitTestSpan(230.0, 52.0, 0.0, 0.0, 600.0, 72.0) orelse return error.ExpectedSpanHit;
    try std.testing.expectEqual(@as(u32, 101), hit.id);
}
