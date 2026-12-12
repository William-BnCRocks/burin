const std = @import("std");
const family = @import("family.zig");
const repair = @import("repair.zig");
const Writer = std.Io.Writer;

pub const Family = family.Family;
pub const Policy = enum { inline_row, stacked, compact, prefer_inline };
pub const Event = struct {
    family: Family,
    policy: Policy,
    title: []const u8,
    detail: []const u8,
    label: []const u8,
    action: []const u8,
};

pub const sample: Event = .{
    .family = .editorial,
    .policy = .prefer_inline,
    .title = "Signal Bloom",
    .detail = "Room 02 / 21:00",
    .label = "Two seats left",
    .action = "Reserve seats",
};

pub const View = struct { width: u16, height: u16, keyboard: u16 = 0 };

// The bar is deliberately narrow in scope. Its 15px monospace face gets a
// conservative 10px cell. Other fonts should pass their measurements to C3.
pub fn input(event: Event, view: View) !repair.Input {
    for ([_][]const u8{ event.label, event.action }) |s| {
        if (s.len > 64 or std.mem.trim(u8, s, " ").len == 0) return error.InvalidBarText;
        for (s) |ch| if (!std.ascii.isPrint(ch)) return error.UnsupportedBarText;
    }
    return .{
        .width = view.width,
        .height = view.height,
        .keyboard = view.keyboard,
        .inset = 16,
        .title_width = @intCast(event.label.len * 10),
        .action_width = @intCast(event.action.len * 10 + 32),
    };
}

pub const Choice = struct {
    layout: repair.Layout,
    geometry: repair.Result,
    bar_height: u16,

    pub fn previewHeight(self: Choice, view: View) u32 {
        // The grid needs the full bar below at least one scrollable poster pixel.
        return @as(u32, view.keyboard) + self.bar_height + 1;
    }
};

pub fn choose(policy: Policy, i: repair.Input) ?Choice {
    const allowed: []const repair.Layout = switch (policy) {
        .inline_row => &.{.inline_row},
        .stacked => &.{.stacked},
        .compact => &.{.compact},
        .prefer_inline => &.{ .inline_row, .stacked },
    };
    for (allowed) |layout| {
        const g = repair.assess(i, layout);
        if (!g.valid) continue;
        // The geometry oracle accepts measured pixels. Here a word can only
        // break between characters, never in the middle of a glyph.
        const cols = g.title[2] / 10;
        if (cols == 0 or @as(u32, cols) * (g.title[3] / i.line_height) < i.title_width / 10) continue;
        const bottom = @max(g.title[1] + g.title[3], g.action[1] + g.action[3]);
        return .{ .layout = layout, .geometry = g, .bar_height = bottom + i.inset };
    }
    return null;
}

pub const profiles = [_]View{
    .{ .width = 320, .height = 640 },  .{ .width = 320, .height = 640, .keyboard = 300 },
    .{ .width = 768, .height = 1024 }, .{ .width = 1440, .height = 900 },
};

pub fn verify(event: Event) !void {
    for (profiles) |view| {
        const i = try input(event, view);
        const fit = choose(event.policy, i) orelse return error.NoFit;
        const a = fit.geometry.action;
        if (a[2] < 44 or a[3] < 44 or @as(u32, a[1]) + a[3] + view.keyboard > view.height) return error.ObscuredAction;
    }
}

fn escape(w: *Writer, s: []const u8) !void {
    for (s) |ch| switch (ch) {
        '&' => try w.writeAll("&amp;"),
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        else => try w.writeByte(ch),
    };
}

// Keep the action in a fixed visible row. If height is constrained only the
// poster scrolls. No JS or runtime search. Native details is a local preview.
pub fn preview(w: *Writer, event: Event, view: View) !void {
    const fit = choose(event.policy, try input(event, view)) orelse return error.NoFit;
    if (view.height < fit.previewHeight(view)) return error.NoRoomForPoster;
    try renderPreview(w, event, view, fit);
}

pub fn renderPreview(w: *Writer, event: Event, view: View, fit: Choice) !void {
    const t = fit.geometry.title;
    const a = fit.geometry.action;
    const available = view.height - view.keyboard;
    const colors: [2][]const u8 = switch (event.family) {
        .editorial => .{ "#fbf3df", "#201e19" },
        .instrument => .{ "#10151a", "#a5f5c8" },
        .gallery => .{ "#251544", "#ffe7fb" },
    };
    try w.print(
        \\<section data-layout="{s}" style="width:{d}px;height:{d}px;display:grid;grid-template-rows:minmax(0,1fr) {d}px;background:{s};color:{s};overflow:hidden">
        \\<div style="overflow:auto" tabindex="0">
    , .{ @tagName(fit.layout), view.width, available, fit.bar_height, colors[0], colors[1] });
    try family.poster(w, event.family, event.title, event.detail);
    try w.print(
        \\</div><div style="position:relative;font:15px/24px monospace">
        \\<span style="position:absolute;left:{d}px;top:{d}px;width:{d}px;overflow-wrap:anywhere">
    , .{ t[0], t[1], t[2] });
    try escape(w, event.label);
    try w.print(
        \\</span><details style="position:absolute;left:{d}px;top:{d}px;width:{d}px">
        \\<summary style="display:grid;place-items:center;cursor:pointer;height:{d}px;color:{s};background:{s};border-radius:5px">
    , .{ a[0], a[1], a[2], a[3], colors[0], colors[1] });
    try escape(w, event.action);
    try w.writeAll(
        \\</summary><span style="position:absolute;bottom:100%;right:0;background:#111;color:white;padding:8px">Preview only</span></details></div></section>
    );
}

test "policy is explicit across the transition and does not mutate a fixed layout" {
    try verify(sample);
    var fixed = sample;
    fixed.policy = .inline_row;
    try std.testing.expectError(error.NoFit, verify(fixed));
    for (280..901) |width| {
        const i = try input(sample, .{ .width = @intCast(width), .height = 640, .keyboard = 300 });
        const fit = choose(.prefer_inline, i).?;
        try std.testing.expectEqual(if (width < 346) repair.Layout.stacked else repair.Layout.inline_row, fit.layout);
        try std.testing.expectEqualDeep(repair.assess(i, fit.layout), fit.geometry);
    }
}
