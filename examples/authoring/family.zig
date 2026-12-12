//! Self-contained live music posters. The article is the size container, so
//! adjacent posters respond independently without a page stylesheet or script.
const std = @import("std");
const burin = @import("burin");
const Writer = std.Io.Writer;

pub const Family = enum { editorial, instrument, gallery };

pub fn poster(w: *Writer, family: Family, title: []const u8, detail: []const u8) !void {
    if (!std.unicode.utf8ValidateSlice(title) or !std.unicode.utf8ValidateSlice(detail))
        return error.InvalidUtf8;

    try w.writeAll(
        \\<article style="all:initial;display:block;container-type:inline-size;width:100%;min-width:0">
        \\<div style="position:relative;overflow:hidden;isolation:isolate;height:clamp(228px,65cqw,510px);font-family:Helvetica,Arial,sans-serif;print-color-adjust:exact;
    );
    switch (family) {
        .editorial => try editorial(w, title, detail),
        .instrument => try instrument(w, title, detail),
        .gallery => try gallery(w, title, detail),
    }
    try w.writeAll("</div></article>");
}

fn escape(w: *Writer, text: []const u8) !void {
    var start: usize = 0;
    for (text, 0..) |byte, i| {
        const entity: []const u8 = switch (byte) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => "&quot;",
            '\'' => "&#39;",
            0 => "&#xfffd;",
            else => continue,
        };
        try w.writeAll(text[start..i]);
        try w.writeAll(entity);
        start = i + 1;
    }
    try w.writeAll(text[start..]);
}

// Keep the full copy in the document. Line clamping is only a visual fallback
// for unusually long text or fonts with different advances on the host.
const copy =
    \\ dir="auto" style="all:unset;unicode-bidi:isolate;display:-webkit-box;-webkit-box-orient:vertical;overflow:hidden;overflow-wrap:anywhere;text-wrap:balance;
;

fn heading(w: *Writer, family: Family, title: []const u8) !void {
    const em = @max(1, burin.text_measure.measureTextDefault(title, 0, 1, 2).width_pt);
    try w.writeAll("<h2" ++ copy);
    const fit = switch (family) {
        .editorial => blk: {
            var longest: f32 = 1;
            var count: usize = 0;
            var words = std.mem.tokenizeAny(u8, title, " \n\t\r");
            while (words.next()) |word| {
                count += 1;
                // Measure at 100pt to retain fractional ems after rounding.
                // Burin's fallback assigns the same advance to most upper
                // and lowercase letters. Allow extra room for bold capitals.
                var width = burin.text_measure.measureTextDefault(word, 0, 100, 2).width_pt;
                for (word) |byte| {
                    if (std.ascii.isUpper(byte)) width += 10;
                }
                longest = @max(longest, width / 100);
            }
            try w.writeAll("-webkit-line-clamp:3;font-weight:900;letter-spacing:-.058em;line-height:1;");
            const limit: f32 = if (count >= 3) 12.25 else 17.5;
            break :blk @min(limit, 50 / longest, 125 / em);
        },
        .instrument => blk: {
            try w.writeAll("-webkit-line-clamp:2;font-weight:800;text-transform:uppercase;letter-spacing:-.04em;line-height:1.02;");
            break :blk @min(10.8, 78 / em);
        },
        .gallery => blk: {
            try w.writeAll("-webkit-line-clamp:2;font:italic 1em/1.07 'Times New Roman',serif;letter-spacing:-.045em;padding:0 .1em;text-shadow:0 2px 16px #33155f88;");
            break :blk @min(13.5, 92 / em);
        },
    };
    // Stop scaling at the width where the poster reaches its height cap.
    const size = @max(5, fit);
    try w.print("font-size:clamp(17px,{d:.2}cqw,{d:.1}px)\">", .{ size, size * 7.8 });
    try escape(w, title);
    try w.writeAll("</h2>");
}

fn caption(w: *Writer, detail: []const u8, comptime style: []const u8) !void {
    try w.writeAll("<p" ++ copy ++ "-webkit-line-clamp:2;line-height:1.2;" ++ style ++ "\">");
    try escape(w, detail);
    try w.writeAll("</p>");
}

fn editorial(w: *Writer, title: []const u8, detail: []const u8) !void {
    try w.writeAll(
        \\background:#f7f0dd;color:#1b1915">
        \\<div aria-hidden="true" style="position:absolute;top:7%;left:5%;display:flex;align-items:center;gap:.65em;font-size:clamp(10px,2.1cqw,18px);font-weight:800;letter-spacing:.06em">
        \\<svg viewBox="0 0 52 24" style="height:1.6em;fill:currentColor"><circle cx="12" cy="12" r="12"/><circle cx="26" cy="12" r="12"/><circle cx="40" cy="12" r="12"/><path stroke="#f7f0dd" stroke-width="4" stroke-dasharray="4 10" d="M10 12h32"/></svg>LIVE MUSIC</div>
        \\<svg aria-hidden="true" viewBox="-196 -200 400 400" style="position:absolute;width:58%;height:89%;top:-6%;right:-12%" fill="#e93820" stroke="#f7f0dd" stroke-width="3">
    );
    // A stack of offset record grooves, turning from edge-on to face-on.
    for (0..23) |i| {
        const n: i32 = @intCast(i);
        try w.print(
            \\<ellipse transform="translate({d} {d}) rotate({d})" rx="{d}" ry="{d}"/>
        , .{ 50 - n * 5, -91 + n * 6, 44 + n * 5, 55 + n * 3, 231 - n * 5 });
    }
    try w.writeAll(
        \\<g transform="translate(-60 41)" stroke="#b32312" stroke-width="1" fill="none" opacity=".65">
    );
    for (0..8) |i| try w.print("<circle r=\"{d}\"/>", .{52 + 8 * i});
    try w.writeAll(
        \\</g><circle cx="-60" cy="41" r="36" fill="#1b1915" stroke="none"/><circle cx="-60" cy="41" r="6" fill="#f7f0dd"/></svg>
        \\<div style="position:absolute;left:4.4%;width:50.5%;inset-block:18% 19%;display:grid;align-items:center">
    );
    try heading(w, .editorial, title);
    try w.writeAll(
        \\</div><div style="position:absolute;inset:82% 5% 0;border-top:clamp(2px,.45cqw,5px) solid;display:grid;grid-template-columns:1fr auto;gap:4%;align-items:center">
    );
    try caption(w, detail, "font-size:clamp(12px,3.2cqw,26px);font-weight:700;letter-spacing:-.035em;");
    try w.writeAll(
        \\<svg aria-hidden="true" viewBox="-12 -12 24 24" style="width:clamp(18px,4cqw,34px)" stroke="#e93820" stroke-width="4"><path d="M-12 0h24M0-12v24M-8-8l16 16M-8 8 8-8"/></svg></div>
    );
}

fn instrument(w: *Writer, title: []const u8, detail: []const u8) !void {
    try w.writeAll(
        \\color:#f0f4e9;background:#101518">
    );
    try @import("family/instrument.zig").draw(w);
    try w.writeAll(
        \\<div style="position:absolute;inset:60% 5% 4%;display:flex;flex-direction:column;justify-content:center;gap:clamp(6px,1.6cqw,14px)">
    );
    try heading(w, .instrument, title);
    try caption(w, detail, "color:#a4d7c8;font-family:'Courier New',monospace;font-weight:700;letter-spacing:.02em;font-size:clamp(11px,2.6cqw,22px);");
    try w.writeAll("</div>");
}

fn gallery(w: *Writer, title: []const u8, detail: []const u8) !void {
    try w.writeAll(
        \\color:#fff7e3;text-align:center;background:radial-gradient(ellipse 58% 50% at 50% 71%,#ffcf94 8%,#ff93ae 32%,#e37bcf 50%,transparent 89%),linear-gradient(#281256,#6741c8 36%,#bd77fc 68%,#46218b)">
    );
    try @import("family/gallery.zig").draw(w);
    try w.writeAll(
        \\<div style="position:absolute;inset:2% 4% 65%;display:grid;align-items:center">
    );
    try heading(w, .gallery, title);
    try w.writeAll(
        \\</div><div style="position:absolute;inset:82% 6% 1%;display:grid;align-items:center">
    );
    try caption(w, detail, "font-size:clamp(11px,2.4cqw,20px);font-weight:500;letter-spacing:.13em;text-transform:uppercase;");
    try w.writeAll("</div>");
}

test "a repeatable single article with no document-wide references or active content" {
    var buffer: [32 * 1024]u8 = undefined;
    for (std.enums.values(Family)) |family| {
        var w = Writer.fixed(&buffer);
        try poster(&w, family, "Rêve 東京 🎶", "20:00");
        const first = w.buffered();
        try std.testing.expect(std.mem.startsWith(u8, first, "<article "));
        try std.testing.expect(std.mem.endsWith(u8, first, "</article>"));
        try std.testing.expectEqual(1, std.mem.count(u8, first, "<article"));
        try std.testing.expectEqual(1, std.mem.count(u8, first, "Rêve 東京 🎶"));
        try std.testing.expectEqual(1, std.mem.count(u8, first, "20:00"));
        try std.testing.expect(std.mem.find(u8, first, "<svg ") != null);
        for ([_][]const u8{ " id=", "href=", "url(", "<script", "<button", "<style", "animation:" }) |token|
            try std.testing.expect(std.mem.find(u8, first, token) == null);

        try poster(&w, family, "Rêve 東京 🎶", "20:00");
        try std.testing.expectEqualStrings(first, w.buffered()[first.len..]);
    }
}

test "both fields are escaped as text and long unbroken Unicode remains intact" {
    var buffer: [32 * 1024]u8 = undefined;
    const long = @as([4096]u8, @splat('m')) ++ "夜";
    for (std.enums.values(Family)) |family| {
        var w = Writer.fixed(&buffer);
        try poster(&w, family, long ++ "</h2><script>", "\"'&\x00</article>");
        const html = w.buffered();
        try std.testing.expect(std.mem.find(u8, html, long ++ "&lt;/h2&gt;&lt;script&gt;") != null);
        try std.testing.expect(std.mem.find(u8, html, "&quot;&#39;&amp;&#xfffd;&lt;/article&gt;") != null);
        try std.testing.expectEqual(1, std.mem.count(u8, html, "</article>"));
    }
}

test "malformed UTF-8 fails before output and writer failures propagate" {
    var buffer: [1024]u8 = undefined;
    for (std.enums.values(Family)) |family| {
        var w = Writer.fixed(&buffer);
        try std.testing.expectError(error.InvalidUtf8, poster(&w, family, "\xe2\x82", ""));
        try std.testing.expectError(error.InvalidUtf8, poster(&w, family, "Live", "\xff"));
        try std.testing.expectEqual(0, w.buffered().len);
        try std.testing.expectError(error.WriteFailed, poster(&w, family, "", ""));
    }
}
