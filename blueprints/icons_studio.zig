//! Blueprint: Resolution-independent vector SDF UI icon suite (20 icons).
//! Copy into your app's `src/ui/` and customize or extend freely.
//! Emits crisp anti-aliased `Kind.segment`, `Kind.arc`, and `Kind.rect` primitives
//! at any icon size (`12px..64px`) with zero heap allocations.

const std = @import("std");
const assert = std.debug.assert;
const burin = @import("burin");
const instance = burin.instance;
const theme = burin.theme;

pub const IconKind = enum(u8) {
    play = 0,
    pause = 1,
    stop = 2,
    pin = 3,
    lock = 4,
    unlock = 5,
    shield = 6,
    layers = 7,
    sun = 8,
    moon = 9,
    sliders = 10,
    search = 11,
    check = 12,
    close = 13,
    chevron_down = 14,
    chevron_right = 15,
    plus = 16,
    trash = 17,
    copy = 18,
    refresh = 19,
};

fn pushInst(
    out_instances: []instance.Instance,
    out_count: *u32,
    inst: instance.Instance,
    clip_rect: ?[4]f32,
    node_id: u32,
) error{BufferFull}!void {
    if (out_count.* >= out_instances.len) return error.BufferFull;
    var copy = inst;
    if (clip_rect) |cr| {
        copy.flags |= instance.Instance.FLAG_CLIP_ENABLED;
        copy.clip_rect = cr;
    }
    copy.node_id = node_id;
    copy.z_order = out_count.*;
    copy.assertValid();
    out_instances[out_count.*] = copy;
    out_count.* += 1;
}

fn pushSeg(
    out_instances: []instance.Instance,
    out_count: *u32,
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
    stroke: f32,
    color: theme.Color,
    clip_rect: ?[4]f32,
    node_id: u32,
) error{BufferFull}!void {
    try pushInst(out_instances, out_count, .{
        .rect = .{ x0, y0, x1, y1 },
        .fill_rgba = color,
        .border_width = stroke,
        .kind = @backingInt(instance.Kind.segment),
    }, clip_rect, node_id);
}

fn pushArc(
    out_instances: []instance.Instance,
    out_count: *u32,
    cx: f32,
    cy: f32,
    r: f32,
    start_a: f32,
    sweep_a: f32,
    stroke: f32,
    color: theme.Color,
    clip_rect: ?[4]f32,
    node_id: u32,
) error{BufferFull}!void {
    try pushInst(out_instances, out_count, .{
        .rect = .{ cx, cy, r, stroke },
        .radii = .{ start_a, sweep_a, 0.0, 0.0 },
        .fill_rgba = color,
        .kind = @backingInt(instance.Kind.arc),
    }, clip_rect, node_id);
}

fn pushBox(
    out_instances: []instance.Instance,
    out_count: *u32,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    r: f32,
    fill: theme.Color,
    border: theme.Color,
    bw: f32,
    clip_rect: ?[4]f32,
    node_id: u32,
) error{BufferFull}!void {
    try pushInst(out_instances, out_count, .{
        .rect = .{ x, y, w, h },
        .radii = .{ r, r, r, r },
        .fill_rgba = fill,
        .border_rgba = border,
        .border_width = bw,
        .kind = @backingInt(instance.Kind.rect),
    }, clip_rect, node_id);
}

/// Emits vector SDF primitives for `kind` inside box `(x, y, size, size)`.
pub fn emitIcon(
    out_instances: []instance.Instance,
    out_count: *u32,
    kind: IconKind,
    x: f32,
    y: f32,
    size: f32,
    color: theme.Color,
    clip_rect: ?[4]f32,
    node_id: u32,
) error{BufferFull}!void {
    assert(size >= 6.0);
    theme.assertValidColor(color);
    const s = size;
    const cx = x + s * 0.5;
    const cy = y + s * 0.5;
    const stroke = @max(1.4, s * 0.10);
    const clear: theme.Color = .{ 0, 0, 0, 0 };

    switch (kind) {
        .play => {
            const x0 = x + s * 0.28;
            const x1 = x + s * 0.78;
            const y0 = y + s * 0.20;
            const y1 = y + s * 0.80;
            try pushSeg(out_instances, out_count, x0, y0, x1, cy, stroke, color, clip_rect, node_id);
            try pushSeg(out_instances, out_count, x1, cy, x0, y1, stroke, color, clip_rect, node_id);
            try pushSeg(out_instances, out_count, x0, y1, x0, y0, stroke, color, clip_rect, node_id);
        },
        .pause => {
            const bw = @max(2.0, s * 0.16);
            const bh = s * 0.60;
            const by = y + s * 0.20;
            try pushBox(out_instances, out_count, x + s * 0.24, by, bw, bh, bw * 0.4, color, clear, 0.0, clip_rect, node_id);
            try pushBox(out_instances, out_count, x + s * 0.60, by, bw, bh, bw * 0.4, color, clear, 0.0, clip_rect, node_id);
        },
        .stop => {
            const b = s * 0.56;
            try pushBox(out_instances, out_count, x + s * 0.22, y + s * 0.22, b, b, s * 0.10, color, clear, 0.0, clip_rect, node_id);
        },
        .pin => {
            try pushArc(out_instances, out_count, cx, y + s * 0.34, s * 0.18, 0.0, std.math.pi * 2.0, stroke, color, clip_rect, node_id);
            try pushSeg(out_instances, out_count, cx, y + s * 0.52, cx, y + s * 0.84, stroke, color, clip_rect, node_id);
        },
        .lock => {
            try pushArc(out_instances, out_count, cx, y + s * 0.38, s * 0.18, std.math.pi, std.math.pi, stroke, color, clip_rect, node_id);
            try pushBox(out_instances, out_count, x + s * 0.22, y + s * 0.44, s * 0.56, s * 0.40, s * 0.10, clear, color, stroke, clip_rect, node_id);
        },
        .unlock => {
            try pushArc(out_instances, out_count, cx + s * 0.10, y + s * 0.34, s * 0.18, std.math.pi, std.math.pi * 0.85, stroke, color, clip_rect, node_id);
            try pushBox(out_instances, out_count, x + s * 0.22, y + s * 0.44, s * 0.56, s * 0.40, s * 0.10, clear, color, stroke, clip_rect, node_id);
        },
        .shield => {
            const top = y + s * 0.18;
            const mid = y + s * 0.52;
            const bot = y + s * 0.84;
            const lx = x + s * 0.22;
            const rx = x + s * 0.78;
            try pushSeg(out_instances, out_count, cx, top, rx, y + s * 0.26, stroke, color, clip_rect, node_id);
            try pushSeg(out_instances, out_count, rx, y + s * 0.26, rx, mid, stroke, color, clip_rect, node_id);
            try pushSeg(out_instances, out_count, rx, mid, cx, bot, stroke, color, clip_rect, node_id);
            try pushSeg(out_instances, out_count, cx, bot, lx, mid, stroke, color, clip_rect, node_id);
            try pushSeg(out_instances, out_count, lx, mid, lx, y + s * 0.26, stroke, color, clip_rect, node_id);
            try pushSeg(out_instances, out_count, lx, y + s * 0.26, cx, top, stroke, color, clip_rect, node_id);
        },
        .layers => {
            const lx = x + s * 0.18;
            const rx = x + s * 0.82;
            try pushSeg(out_instances, out_count, cx, y + s * 0.18, rx, y + s * 0.36, stroke, color, clip_rect, node_id);
            try pushSeg(out_instances, out_count, rx, y + s * 0.36, cx, y + s * 0.52, stroke, color, clip_rect, node_id);
            try pushSeg(out_instances, out_count, cx, y + s * 0.52, lx, y + s * 0.36, stroke, color, clip_rect, node_id);
            try pushSeg(out_instances, out_count, lx, y + s * 0.36, cx, y + s * 0.18, stroke, color, clip_rect, node_id);
            try pushSeg(out_instances, out_count, lx, y + s * 0.52, cx, y + s * 0.68, stroke, color, clip_rect, node_id);
            try pushSeg(out_instances, out_count, cx, y + s * 0.68, rx, y + s * 0.52, stroke, color, clip_rect, node_id);
            try pushSeg(out_instances, out_count, lx, y + s * 0.68, cx, y + s * 0.84, stroke, color, clip_rect, node_id);
            try pushSeg(out_instances, out_count, cx, y + s * 0.84, rx, y + s * 0.68, stroke, color, clip_rect, node_id);
        },
        .sun => {
            const r_in = s * 0.20;
            try pushArc(out_instances, out_count, cx, cy, r_in, 0.0, std.math.pi * 2.0, stroke, color, clip_rect, node_id);
            const r0 = s * 0.31;
            const r1 = s * 0.42;
            try pushSeg(out_instances, out_count, cx, cy - r1, cx, cy - r0, stroke, color, clip_rect, node_id);
            try pushSeg(out_instances, out_count, cx, cy + r0, cx, cy + r1, stroke, color, clip_rect, node_id);
            try pushSeg(out_instances, out_count, cx - r1, cy, cx - r0, cy, stroke, color, clip_rect, node_id);
            try pushSeg(out_instances, out_count, cx + r0, cy, cx + r1, cy, stroke, color, clip_rect, node_id);
        },
        .moon => {
            try pushArc(out_instances, out_count, cx, cy, s * 0.28, std.math.pi * 0.35, std.math.pi * 1.35, stroke, color, clip_rect, node_id);
        },
        .sliders => {
            const lx = x + s * 0.18;
            const rx = x + s * 0.82;
            const y1 = y + s * 0.26;
            const y2 = y + s * 0.50;
            const y3 = y + s * 0.74;
            try pushSeg(out_instances, out_count, lx, y1, rx, y1, stroke, color, clip_rect, node_id);
            try pushSeg(out_instances, out_count, lx, y2, rx, y2, stroke, color, clip_rect, node_id);
            try pushSeg(out_instances, out_count, lx, y3, rx, y3, stroke, color, clip_rect, node_id);
            const kw = s * 0.14;
            try pushBox(out_instances, out_count, x + s * 0.32, y1 - kw * 0.5, kw, kw, kw * 0.5, color, clear, 0.0, clip_rect, node_id);
            try pushBox(out_instances, out_count, x + s * 0.60, y2 - kw * 0.5, kw, kw, kw * 0.5, color, clear, 0.0, clip_rect, node_id);
            try pushBox(out_instances, out_count, x + s * 0.42, y3 - kw * 0.5, kw, kw, kw * 0.5, color, clear, 0.0, clip_rect, node_id);
        },
        .search => {
            try pushArc(out_instances, out_count, x + s * 0.44, y + s * 0.44, s * 0.22, 0.0, std.math.pi * 2.0, stroke, color, clip_rect, node_id);
            try pushSeg(out_instances, out_count, x + s * 0.60, y + s * 0.60, x + s * 0.82, y + s * 0.82, stroke, color, clip_rect, node_id);
        },
        .check => {
            try pushSeg(out_instances, out_count, x + s * 0.20, cy, x + s * 0.42, y + s * 0.74, stroke, color, clip_rect, node_id);
            try pushSeg(out_instances, out_count, x + s * 0.42, y + s * 0.74, x + s * 0.80, y + s * 0.26, stroke, color, clip_rect, node_id);
        },
        .close => {
            try pushSeg(out_instances, out_count, x + s * 0.24, y + s * 0.24, x + s * 0.76, y + s * 0.76, stroke, color, clip_rect, node_id);
            try pushSeg(out_instances, out_count, x + s * 0.76, y + s * 0.24, x + s * 0.24, y + s * 0.76, stroke, color, clip_rect, node_id);
        },
        .chevron_down => {
            try pushSeg(out_instances, out_count, x + s * 0.24, y + s * 0.38, cx, y + s * 0.64, stroke, color, clip_rect, node_id);
            try pushSeg(out_instances, out_count, cx, y + s * 0.64, x + s * 0.76, y + s * 0.38, stroke, color, clip_rect, node_id);
        },
        .chevron_right => {
            try pushSeg(out_instances, out_count, x + s * 0.38, y + s * 0.24, x + s * 0.64, cy, stroke, color, clip_rect, node_id);
            try pushSeg(out_instances, out_count, x + s * 0.64, cy, x + s * 0.38, y + s * 0.76, stroke, color, clip_rect, node_id);
        },
        .plus => {
            try pushSeg(out_instances, out_count, cx, y + s * 0.22, cx, y + s * 0.78, stroke, color, clip_rect, node_id);
            try pushSeg(out_instances, out_count, x + s * 0.22, cy, x + s * 0.78, cy, stroke, color, clip_rect, node_id);
        },
        .trash => {
            try pushSeg(out_instances, out_count, x + s * 0.20, y + s * 0.26, x + s * 0.80, y + s * 0.26, stroke, color, clip_rect, node_id);
            try pushBox(out_instances, out_count, x + s * 0.26, y + s * 0.28, s * 0.48, s * 0.54, s * 0.08, clear, color, stroke, clip_rect, node_id);
        },
        .copy => {
            try pushBox(out_instances, out_count, x + s * 0.20, y + s * 0.20, s * 0.44, s * 0.44, s * 0.08, clear, color, stroke, clip_rect, node_id);
            try pushBox(out_instances, out_count, x + s * 0.36, y + s * 0.36, s * 0.44, s * 0.44, s * 0.08, clear, color, stroke, clip_rect, node_id);
        },
        .refresh => {
            try pushArc(out_instances, out_count, cx, cy, s * 0.28, 0.0, std.math.pi * 1.55, stroke, color, clip_rect, node_id);
            try pushSeg(out_instances, out_count, cx, y + s * 0.22, cx + s * 0.16, y + s * 0.14, stroke, color, clip_rect, node_id);
            try pushSeg(out_instances, out_count, cx, y + s * 0.22, cx + s * 0.14, y + s * 0.34, stroke, color, clip_rect, node_id);
        },
    }
}

test "blueprint icons_studio emits valid SDF instances for all 20 UI icons" {
    var buf: [256]instance.Instance = @splat(.{});
    var count: u32 = 0;
    const col: theme.Color = .{ 0.9, 0.9, 0.95, 1.0 };

    var idx: usize = 0;
    while (idx < 20) : (idx += 1) {
        const k: IconKind = @fromBackingInt(@intCast(idx));
        const before = count;
        try emitIcon(&buf, &count, k, @floatFromInt(12 + idx * 24), 12.0, 18.0, col, null, @intCast(idx + 1));
        try std.testing.expect(count > before);
    }

    const rep = burin.ui_verifier.verifyInstances(buf[0..count], 600.0, 100.0, theme.DARK.bg, 4.5);
    try std.testing.expect(rep.ok());
}
