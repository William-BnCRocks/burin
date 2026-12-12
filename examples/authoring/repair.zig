//! All measurements are pixels. The keyboard and bottom inset both start at
//! the viewport bottom. Title wrapping assumes breaks at any measured pixel.
const std = @import("std");

pub const Layout = enum { inline_row, stacked, compact };

pub const Input = struct {
    width: u16,
    height: u16,
    keyboard: u16 = 0,
    inset: u16 = 0,
    title_width: u16,
    action_width: u16,
    line_height: u16 = 24,
    gap: u16 = 12,
    min_target: u16 = 44,
};

pub const Result = struct {
    valid: bool,
    title: [4]u16,
    action: [4]u16,
};

const Code = enum { title_width_zero, action_width_zero, line_height_zero, width_overflow, height_overflow };
const Node = enum { title, action };
const Failure = struct {
    code: Code,
    node: Node,
    required: u64,
    available: u64,
    shortfall: u64,
};

const Check = union(enum) { fit: Result, failure: Failure };

fn fail(code: Code, node: Node, required: u64, available: u64) Check {
    return .{ .failure = .{
        .code = code,
        .node = node,
        .required = required,
        .available = available,
        .shortfall = required - available,
    } };
}

// Overflow diagnostics compare whole viewport dimensions, including exclusions.
// A wrapped title plus the action can exceed u32.
fn check(i: Input, layout: Layout) Check {
    if (i.title_width == 0) return fail(.title_width_zero, .title, 1, 0);
    if (i.action_width == 0) return fail(.action_width_zero, .action, 1, 0);
    if (i.line_height == 0) return fail(.line_height_zero, .title, 1, 0);

    const edge: u64 = i.inset;
    const aw: u64 = @max(i.action_width, i.min_target);
    const ah: u64 = @max(i.line_height, i.min_target);
    const required_width = 2 * edge + aw + switch (layout) {
        .inline_row => @as(u64, i.title_width) + i.gap,
        .stacked => 0,
        .compact => @as(u64, 1) + i.gap,
    };
    if (required_width > i.width) {
        const node: Node = switch (layout) {
            .inline_row => if (2 * edge + i.title_width > i.width) .title else .action,
            .stacked => .action,
            .compact => if (2 * edge + aw > i.width) .action else .title,
        };
        return fail(.width_overflow, node, required_width, i.width);
    }

    const reserved = if (layout == .compact) aw + i.gap else 0;
    const tw: u64 = @min(i.title_width, i.width - 2 * edge - reserved);
    const th = (i.title_width + tw - 1) / tw * i.line_height;
    const ax = switch (layout) {
        .inline_row => edge + tw + i.gap,
        .stacked => edge,
        .compact => i.width - edge - aw,
    };
    const ay = if (layout == .stacked) edge + th + i.gap else edge;
    const required_height = @max(edge + th, ay + ah) + @max(i.inset, i.keyboard);
    if (required_height > i.height)
        return fail(.height_overflow, if (edge + th > ay + ah) .title else .action, required_height, i.height);

    return .{ .fit = .{
        .valid = true,
        .title = .{ i.inset, i.inset, @intCast(tw), @intCast(th) },
        .action = .{ @intCast(ax), @intCast(ay), @intCast(aw), @intCast(ah) },
    } };
}

/// An invalid request returns empty rectangles and never selects a repair.
pub fn assess(input: Input, layout: Layout) Result {
    return switch (check(input, layout)) {
        .fit => |result| result,
        .failure => .{ .valid = false, .title = @splat(0), .action = @splat(0) },
    };
}

const Alternative = struct { layout: Layout, title: [4]u16, action: [4]u16 };
// Version 1 encodes Input fields in declaration order, in canonical decimal.
const key_len = "c3v1:inline_row".len + 6 * std.meta.fieldNames(Input).len;

pub fn diagnose(w: *std.Io.Writer, input: Input, layout: Layout) !void {
    var buf: [key_len]u8 = undefined;
    var key = std.Io.Writer.fixed(&buf);
    try key.print("c3v1:{s}", .{@tagName(layout)});
    inline for (comptime std.meta.fieldNames(Input)) |name| try key.print(":{d}", .{@field(input, name)});

    const current = check(input, layout);
    var alternatives: [2]Alternative = undefined;
    var count: usize = 0;
    if (current == .failure) {
        for (std.meta.tags(Layout)) |other| {
            if (other == layout) continue;
            const result = assess(input, other);
            if (!result.valid) continue;
            alternatives[count] = .{ .layout = other, .title = result.title, .action = result.action };
            count += 1;
        }
    }
    try std.json.Stringify.value(.{
        .version = 1,
        .input = input,
        .layout = layout,
        .valid = current == .fit,
        .title = if (current == .fit) current.fit.title else null,
        .action = if (current == .fit) current.fit.action else null,
        .failure = if (current == .failure) current.failure else null,
        .replay_key = key.buffered(),
        .alternatives = alternatives[0..count],
    }, .{ .emit_null_optional_fields = false }, w);
    try w.writeByte('\n');
}

pub fn replay(w: *std.Io.Writer, key: []const u8) !void {
    if (key.len > key_len) return error.InvalidReplayKey;
    var parts = std.mem.splitScalar(u8, key, ':');
    if (!std.mem.eql(u8, parts.first(), "c3v1")) return error.InvalidReplayKey;
    const tag = parts.next() orelse return error.InvalidReplayKey;
    const layout = std.meta.stringToEnum(Layout, tag) orelse return error.InvalidReplayKey;
    var input: Input = undefined;
    inline for (comptime std.meta.fieldNames(Input)) |name| {
        const s = parts.next() orelse return error.InvalidReplayKey;
        if (s.len == 0 or s.len > 5 or (s.len > 1 and s[0] == '0')) return error.InvalidReplayKey;
        for (s) |c| if (!std.ascii.isDigit(c)) return error.InvalidReplayKey;
        @field(input, name) = std.fmt.parseUnsigned(u16, s, 10) catch return error.InvalidReplayKey;
    }
    if (parts.next() != null) return error.InvalidReplayKey;
    try diagnose(w, input, layout);
}

const testing = std.testing;

test "both explicit repairs, exact diagnostic and replay" {
    const input: Input = .{ .width = 140, .height = 120, .inset = 4, .keyboard = 20, .title_width = 120, .action_width = 40 };
    var buf: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try diagnose(&w, input, .inline_row);
    const expected =
        \\{"version":1,"input":{"width":140,"height":120,"keyboard":20,"inset":4,"title_width":120,"action_width":40,"line_height":24,"gap":12,"min_target":44},"layout":"inline_row","valid":false,"failure":{"code":"width_overflow","node":"action","required":184,"available":140,"shortfall":44},"replay_key":"c3v1:inline_row:140:120:20:4:120:40:24:12:44","alternatives":[{"layout":"stacked","title":[4,4,120,24],"action":[4,40,44,44]},{"layout":"compact","title":[4,4,76,48],"action":[92,4,44,44]}]}
    ;
    try testing.expectEqualStrings(expected ++ "\n", w.buffered());
    w = std.Io.Writer.fixed(&buf);
    try replay(&w, "c3v1:inline_row:140:120:20:4:120:40:24:12:44");
    try testing.expectEqualStrings(expected ++ "\n", w.buffered());
}

test "keyboard takes the last pixel, removing the only repair" {
    var input: Input = .{ .width = 140, .height = 72, .inset = 4, .keyboard = 20, .title_width = 120, .action_width = 40 };
    var buf: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try diagnose(&w, input, .inline_row);
    try testing.expect(std.mem.endsWith(u8, w.buffered(),
        \\"alternatives":[{"layout":"compact","title":[4,4,76,48],"action":[92,4,44,44]}]}
    ++ "\n"));

    w = std.Io.Writer.fixed(&buf);
    try diagnose(&w, input, .compact);
    try testing.expect(std.mem.find(u8, w.buffered(), "\"valid\":true,\"title\":[4,4,76,48],\"action\":[92,4,44,44]") != null);
    input.keyboard += 1;
    w = std.Io.Writer.fixed(&buf);
    try diagnose(&w, input, .compact);
    try testing.expect(std.mem.find(u8, w.buffered(),
        \\"code":"height_overflow","node":"title","required":73,"available":72,"shortfall":1
    ) != null);
    try testing.expect(std.mem.endsWith(u8, w.buffered(), "\"alternatives\":[]}\n"));
}

// Count available whole lines independently of the layout's wrapped-height calculation.
fn verify(i: Input) !void {
    const w: u64 = i.width -| i.inset -| i.inset;
    const h: u64 = i.height -| i.inset -| @max(i.inset, i.keyboard);
    const aw: u64 = @max(i.min_target, i.action_width);
    const ah: u64 = @max(i.min_target, i.line_height);
    for (std.meta.tags(Layout)) |layout| {
        const r = assess(i, layout);
        const fits = i.title_width > 0 and i.action_width > 0 and i.line_height > 0 and
            w >= aw and h >= ah and switch (layout) {
            .inline_row => w >= aw + i.gap + i.title_width,
            .stacked => (h -| ah -| i.gap) / i.line_height * w >= i.title_width,
            .compact => (w -| aw -| i.gap) * (h / i.line_height) >= i.title_width,
        };
        try testing.expectEqual(fits, r.valid);
        if (!r.valid) continue;
        for ([_][4]u16{ r.title, r.action }) |rect| {
            const x, const y, const width, const height = rect;
            try testing.expect(x >= i.inset and y >= i.inset and width > 0 and height > 0);
            try testing.expect(@as(u64, x) + width <= w + i.inset);
            try testing.expect(@as(u64, y) + height <= h + i.inset);
        }
        const tx, const ty, const tw, const th = r.title;
        const ax, const ay, const width, const height = r.action;
        try testing.expect(width >= aw and height >= ah);
        try testing.expect(th % i.line_height == 0 and @as(u64, th / i.line_height) * tw >= i.title_width);
        if (layout == .stacked) {
            try testing.expect(@as(u64, ty) + th + i.gap <= ay);
        } else {
            try testing.expect(@as(u64, tx) + tw + i.gap <= ax);
        }
    }
}

test "exhaust every 0..8 viewport with all seven remaining dimensions in 0..2" {
    for (0..2187) |combination| { // 3^7
        var n = combination;
        var i: Input = undefined;
        inline for (comptime std.meta.fieldNames(Input)[2..]) |name| {
            @field(i, name) = @intCast(n % 3);
            n /= 3;
        }
        for (0..9) |width| {
            i.width = @intCast(width);
            for (0..9) |height| {
                i.height = @intCast(height);
                try verify(i);
            }
        }
    }
}

test "extremes, one-pixel columns and heights exceeding u32" {
    for (0..512) |mask| {
        var i: Input = undefined;
        inline for (comptime std.meta.fieldNames(Input), 0..) |name, bit| {
            @field(i, name) = if (mask & (1 << bit) == 0) 1 else 65535;
        }
        try verify(i);
    }
    var input: Input = .{ .width = 1, .height = 65535, .title_width = 65535, .action_width = 1, .line_height = 65535, .min_target = 1, .gap = 65535, .keyboard = 65535 };
    try testing.expectEqual(4295032830, check(input, .stacked).failure.required);
    input.keyboard = 0;
    input.gap = 0;
    input.line_height = 1;
    input.title_width = 65534;
    try verify(input);
    try testing.expectEqual([4]u16{ 0, 65534, 1, 1 }, assess(input, .stacked).action);

    const longest = "c3v1:inline_row:65535:65535:65535:65535:65535:65535:65535:65535:65535";
    var buf: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try replay(&w, longest);
    try testing.expect(std.mem.find(u8, w.buffered(), longest) != null);
}

test "malformed keys are rejected before output and writer errors propagate" {
    var buf: [16]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    const prefix = "c3v1:stacked:1:2:0:0:1:1:1:0:";
    for ([_][]const u8{
        "",                             "c3v2:stacked:1:2:0:0:1:1:1:0:1", "c3v1:row:1:2:0:0:1:1:1:0:1",
        "c3v1:stacked:1:2:0:0:1:1:1:0", prefix,                           prefix ++ "65536",
        prefix ++ "-1",                 prefix ++ "+1",                   prefix ++ "01",
        prefix ++ "1_0",                prefix ++ "1:",                   prefix ++ "1:0",
        prefix ++ "1\n",                prefix ++ "1\x00",                prefix ++ "\xff",
        &@as([1024]u8, @splat('1')),
    }) |bad| try testing.expectError(error.InvalidReplayKey, replay(&w, bad));
    try testing.expectEqual(0, w.buffered().len);
    try testing.expectError(error.WriteFailed, replay(&w, prefix ++ "1"));
}
