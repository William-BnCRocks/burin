const std = @import("std");
const event = @import("event.zig");
const repair = @import("repair.zig");
const discover = @import("discover.zig");
const layers = @import("layers.zig");
const bench = @import("bench.zig");
const submission = @import("submission.zig");
const Writer = std.Io.Writer;

const help =
    \\burin-author · Zig 0.17.1
    \\  direct FAMILY LAYOUT all|ID[,ID...] [ID]  (reserve, book, hold)
    \\  find QUERY | inspect ID
    \\  diagnose LAYOUT WIDTH HEIGHT KEYBOARD LABEL_PX ACTION_PX [INSET]
    \\  replay KEY | explore | layers
    \\  sheet | preview FAMILY POLICY WIDTH HEIGHT KEYBOARD
    \\  pin FAMILY POLICY
    \\  brief [example|choice] | pick ID | accept FILE | score TRIALS.jsonl
    \\FAMILY: editorial instrument gallery
    \\LAYOUT: inline_row stacked compact  POLICY: LAYOUT or prefer_inline
    \\HTML commands write to stdout. Redirect sheet or preview to a file.
    \\
;

fn number(s: []const u8) !u16 {
    return std.fmt.parseUnsigned(u16, s, 10) catch error.ExpectedPixels;
}

fn parse(comptime E: type, s: []const u8) !E {
    return std.meta.stringToEnum(E, s) orelse error.UnknownChoice;
}

fn spec(f: []const u8, p: []const u8) !event.Event {
    var e = event.sample;
    e.family = try parse(event.Family, f);
    e.policy = try parse(event.Policy, p);
    return e;
}

fn begin(w: *Writer) !void {
    try w.writeAll(
        \\<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
        \\<meta http-equiv="Content-Security-Policy" content="default-src 'none';style-src 'unsafe-inline';img-src data:;base-uri 'none';form-action 'none'">
        \\<title>Burin · Signal Bloom</title><style>
        \\*{box-sizing:border-box}body{background:#101214;color:#eef2f5;margin:0;font:16px system-ui,sans-serif}
        \\main{max-width:1500px;margin:auto;padding:3vw}h1{font-size:clamp(36px,6vw,86px);letter-spacing:-.055em;line-height:1;margin:24px 0}
        \\h2{margin:30px 0 10px;text-transform:capitalize}p{color:#c0c9cf;max-width:62ch}
        \\.pair{display:flex;align-items:start;gap:16px;flex-wrap:wrap}.slot{max-width:100%;overflow:auto}section{border-radius:8px}
        \\code{color:#9fedca}summary:focus-visible{outline:3px solid #f63;outline-offset:2px}
        \\</style>
    );
}

fn sheet(w: *Writer) !void {
    try begin(w);
    try w.writeAll("<main><code>BURIN / AUTHORING</code><h1>Signal Bloom</h1><p>One event, three art directions. Each pair shows a 320 px phone with the keyboard open and a 768 px tablet. Select the action for a local preview.</p>");
    for (std.enums.values(event.Family)) |f| {
        var e = event.sample;
        e.family = f;
        try event.verify(e);
        try w.print("<h2>{s}</h2><code>pin {s} prefer_inline</code><div class=\"pair\" style=\"margin-top:14px\">", .{ @tagName(f), @tagName(f) });
        for (event.profiles[1..3]) |v| {
            try w.writeAll("<div class=\"slot\">");
            // Cap visible poster space on the tablet, keeping its measured width.
            var card = v;
            if (card.width == 768) card.height = 576;
            try event.preview(w, e, card);
            try w.writeAll("</div>");
        }
        try w.writeAll("</div>");
    }
    try w.writeAll("<h2>Isolated motion</h2><p>Static geometry and a moving overlay share the same coordinate space.</p>");
    try layers.demo(w);
    try w.writeAll("</main></html>");
}

fn explore(w: *Writer) !void {
    for (std.enums.values(event.Policy)) |p| {
        var failures: usize = 0;
        var first: ?repair.Input = null;
        var checked: usize = 0;
        for (280..901) |width| {
            for ([_]u16{ 0, 300 }) |keyboard| {
                const i = try event.input(event.sample, .{ .width = @intCast(width), .height = 640, .keyboard = keyboard });
                checked += 1;
                if (event.choose(p, i) == null) {
                    failures += 1;
                    if (first == null) first = i;
                }
            }
        }
        try std.json.Stringify.value(.{ .policy = p, .checked = checked, .failures = failures, .first = first }, .{}, w);
        try w.writeByte('\n');
    }
}

fn requireFit(w: *Writer, e: event.Event, view: event.View) !event.Choice {
    const input = try event.input(e, view);
    if (event.choose(e.policy, input)) |fit| return fit;
    const layout = std.meta.stringToEnum(repair.Layout, @tagName(e.policy)) orelse .stacked;
    if (repair.assess(input, layout).valid) return error.InsufficientTextCells;
    try repair.diagnose(w, input, layout);
    return error.NoFit;
}

fn requirePreview(w: *Writer, e: event.Event, view: event.View) !event.Choice {
    const fit = try requireFit(w, e, view);
    const required = fit.previewHeight(view);
    if (view.height >= required) return fit;
    try std.json.Stringify.value(.{
        .@"error" = "NoRoomForPoster",
        .layout = fit.layout,
        .required_height = required,
        .available_height = view.height,
        .shortfall = required - view.height,
    }, .{}, w);
    try w.writeByte('\n');
    return error.NoRoomForPoster;
}

fn pin(w: *Writer, e: event.Event) !void {
    for (event.profiles) |view| _ = try requireFit(w, e, view);
    try event.verify(e);
    try w.print(
        \\const ui = @import("event.zig");
        \\pub const poster: ui.Event = .{{
        \\    .family = .{s},
        \\    .policy = .{s},
        \\    .title = "Signal Bloom",
        \\    .detail = "Room 02 / 21:00",
        \\    .label = "Two seats left",
        \\    .action = "Reserve seats",
        \\}};
        \\test "pinned event fits reference profiles" {{
        \\    try ui.verify(poster);
        \\}}
        \\
    , .{ @tagName(e.family), @tagName(e.policy) });
}

// Stable wire order, independent of enum declaration order. A number selects
// art direction only. The author owns the fallback policy.
const families = [_]event.Family{ .editorial, .instrument, .gallery };
fn pick(id: []const u8) !event.Event {
    if (id.len != 1 or id[0] < '1' or id[0] > '0' + families.len) return error.UnknownChoice;
    var e = event.sample;
    e.family = families[id[0] - '1'];
    try event.verify(e);
    return e;
}

const Command = enum { direct, find, inspect, diagnose, replay, explore, layers, sheet, preview, pin, pick, accept, brief, score, help };
fn run(w: *Writer, args: []const []const u8, io: std.Io, alloc: std.mem.Allocator) !void {
    if (args.len == 0 or std.mem.eql(u8, args[0], "--help")) return w.writeAll(help);
    const cmd = try parse(Command, args[0]);
    const a = args[1..];
    const ok = switch (cmd) {
        .direct => true,
        .help, .explore, .sheet, .layers => a.len == 0,
        .find, .inspect, .replay, .score, .pick, .accept => a.len == 1,
        .pin => a.len == 2,
        .preview => a.len == 5,
        .diagnose => a.len == 6 or a.len == 7,
        .brief => a.len == 0 or (a.len == 1 and (std.mem.eql(u8, a[0], "example") or std.mem.eql(u8, a[0], "choice"))),
    };
    if (!ok) return error.InvalidArguments;
    switch (cmd) {
        .help => try w.writeAll(help),
        .direct => try @import("directed.zig").run(w, args),
        .find => try discover.find(w, a[0]),
        .inspect => try discover.inspect(w, a[0]),
        .replay => try repair.replay(w, a[0]),
        .diagnose => try repair.diagnose(w, .{ .width = try number(a[1]), .height = try number(a[2]), .keyboard = try number(a[3]), .title_width = try number(a[4]), .action_width = try number(a[5]), .inset = if (a.len == 7) try number(a[6]) else 0 }, try parse(repair.Layout, a[0])),
        .explore => try explore(w),
        .layers => try layers.report(w),
        .pin => try pin(w, try spec(a[0], a[1])),
        .pick => try pin(w, try pick(a[0])),
        // readFileAlloc rejects files that reach its limit. Both byte caps are inclusive.
        .accept => {
            const data = try std.Io.Dir.cwd().readFileAlloc(io, a[0], alloc, .limited(4096 + 1));
            defer alloc.free(data);
            try pin(w, try submission.decode(data));
        },
        .preview => {
            const e = try spec(a[0], a[1]);
            const view: event.View = .{ .width = try number(a[2]), .height = try number(a[3]), .keyboard = try number(a[4]) };
            const fit = try requirePreview(w, e, view);
            try begin(w);
            try event.renderPreview(w, e, view, fit);
            try w.writeAll("</html>");
        },
        .sheet => try sheet(w),
        .brief => {
            try bench.brief(w);
            if (a.len == 1 and std.mem.eql(u8, a[0], "choice")) {
                try w.writeAll("Burin handles layout and writes Zig. Choose one poster.\n");
                for (families, 1..) |f, id| {
                    _ = try pick(&.{@intCast('0' + id)});
                    try w.print("{d} {s}\n", .{ id, @tagName(f) });
                }
                return w.writeAll("Reply with only one digit (1, 2 or 3).\n");
            }
            try w.writeAll(
                \\Return ONLY a Zig 0.17.1 Event struct literal, no Markdown, no declarations or semicolon.
                \\Fields in order: family (enum editorial, instrument, gallery), policy (enum inline_row, stacked, compact, prefer_inline), title, detail, label, action (strings).
                \\The harness checks all widths. inline_row requires 346 px. prefer_inline explicitly permits stacking when needed.
                \\
            );
            if (a.len > 0) try w.writeAll(
                \\Copy this Zig shape, changing the text and choosing the family and policy for the task:
                \\.{ .family = .gallery, .policy = .prefer_inline, .title = "Night Ride", .detail = "Hall A", .label = "Available", .action = "Book now" }
                \\
            );
        },
        .score => {
            const data = try std.Io.Dir.cwd().readFileAlloc(io, a[0], alloc, .limited(262656 + 1));
            defer alloc.free(data);
            try bench.score(w, data);
        },
    }
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    // Stage output so an invalid choice never leaks a partial HTML or Zig file.
    const buf = try init.gpa.alloc(u8, 2 * 1024 * 1024);
    defer init.gpa.free(buf);
    var w = Writer.fixed(buf);
    run(&w, args[1..], init.io, init.gpa) catch |err| {
        if ((err == error.InvalidDirection or err == error.NoFit or err == error.NoRoomForPoster) and w.buffered().len != 0) {
            try std.Io.File.stderr().writeStreamingAll(init.io, w.buffered());
            std.process.exit(1);
        }
        std.debug.print("{{\"error\":\"{s}\",\"usage\":\"burin-author --help\"}}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    try std.Io.File.stdout().writeStreamingAll(init.io, w.buffered());
}

test "short choices emit the same Zig as explicit pins and reject extra tokens" {
    var one: [1024]u8 = undefined;
    var two: [1024]u8 = undefined;
    for ([_][]const u8{ "1", "2", "3" }, families) |id, family| {
        var a = Writer.fixed(&one);
        var b = Writer.fixed(&two);
        try run(&a, &.{ "pick", id }, std.testing.io, std.testing.allocator);
        try run(&b, &.{ "pin", @tagName(family), "prefer_inline" }, std.testing.io, std.testing.allocator);
        try std.testing.expectEqualStrings(b.buffered(), a.buffered());
    }
    for ([_][]const u8{ "", "0", "4", "1;", "01", "2\n3" }) |id| try std.testing.expectError(error.UnknownChoice, pick(id));
}

test {
    _ = event;
    _ = repair;
    _ = discover;
    _ = layers;
    _ = bench;
    _ = @import("directed.zig");
}
test "contact sheet includes all choices, no script, and six measured bars" {
    const memory = try std.testing.allocator.alloc(u8, 2 * 1024 * 1024);
    defer std.testing.allocator.free(memory);
    var w = Writer.fixed(memory);
    try sheet(&w);
    try std.testing.expectEqual(6, std.mem.count(u8, w.buffered(), "data-layout="));
    try std.testing.expect(std.ascii.findIgnoreCase(w.buffered(), "<script") == null);
    w = Writer.fixed(memory);
    try std.testing.expectError(error.NoFit, pin(&w, try spec("gallery", "inline_row")));
    try std.testing.expect(std.mem.startsWith(u8, w.buffered(), "{"));
    try std.testing.expect(std.mem.find(u8, w.buffered(), "width_overflow") != null);
}

test "accept and score include the last permitted byte of a real file" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const literal =
        \\.{.family=.gallery,.policy=.prefer_inline,.title="Signal Bloom",.detail="Room 02 / 21:00",.label="Two seats left",.action="Reserve seats"}
    ;
    const pair =
        \\{"version":1,"pair":0,"arm":"baseline","tokens":5,"elapsed_ms":13,"repairs":1,"accepted":true}
        \\{"version":1,"pair":0,"arm":"assisted","tokens":3,"elapsed_ms":7,"repairs":0,"accepted":true}
    ;
    for ([_][]const u8{ "accept", "score" }, [_]usize{ 4096, 262656 }, [_][]const u8{ literal, pair }) |cmd, max, prefix| {
        const data = try alloc.alloc(u8, max + 1);
        defer alloc.free(data);
        @memcpy(data[0..prefix.len], prefix);
        @memset(data[prefix.len..], '\n');
        try tmp.dir.writeFile(io, .{ .sub_path = cmd, .data = data[0..max] });
        const path = try tmp.dir.realPathFileAlloc(io, cmd, alloc);
        defer alloc.free(path);
        var buf: [2048]u8 = undefined;
        var w = Writer.fixed(&buf);
        try run(&w, &.{ cmd, path }, io, alloc);
        try std.testing.expect(w.buffered().len > 0);
        try tmp.dir.writeFile(io, .{ .sub_path = cmd, .data = data });
        w = Writer.fixed(&buf);
        try std.testing.expectError(error.StreamTooLong, run(&w, &.{ cmd, path }, io, alloc));
        try std.testing.expectEqual(0, w.buffered().len);
    }
}

test "preview diagnoses tight heights before HTML and accepts one poster pixel" {
    var buf: [32768]u8 = undefined;
    const Case = struct { policy: []const u8, width: []const u8, height: []const u8, keyboard: []const u8, diagnostic: ?[]const u8 };
    for ([_]Case{
        .{ .policy = "prefer_inline", .width = "320", .height = "396", .keyboard = "300", .diagnostic = "\"required_height\":413" },
        .{ .policy = "prefer_inline", .width = "320", .height = "412", .keyboard = "300", .diagnostic = "\"shortfall\":1" },
        .{ .policy = "prefer_inline", .width = "320", .height = "413", .keyboard = "300", .diagnostic = null },
        .{ .policy = "inline_row", .width = "800", .height = "76", .keyboard = "0", .diagnostic = "\"required_height\":77" },
        .{ .policy = "inline_row", .width = "800", .height = "77", .keyboard = "0", .diagnostic = null },
    }) |case| {
        var w = Writer.fixed(&buf);
        const args: []const []const u8 = &.{ "preview", "gallery", case.policy, case.width, case.height, case.keyboard };
        const result = run(&w, args, std.testing.io, std.testing.allocator);
        if (case.diagnostic) |expected| {
            try std.testing.expectError(error.NoRoomForPoster, result);
            try std.testing.expect(std.mem.findScalar(u8, w.buffered(), '<') == null);
            try std.testing.expect(std.mem.find(u8, w.buffered(), expected) != null);
        } else {
            try result;
            try std.testing.expect(std.mem.endsWith(u8, w.buffered(), "</html>"));
        }
    }
}
