const std = @import("std");
const Io = std.Io;
pub const Page = enum { earth, stripe, grid };

pub fn render(allocator: std.mem.Allocator, page: Page, out: *Io.Writer) !void {
    const title = switch (page) {
        .earth => "Earth · Atlantic winds",
        .stripe => "Stripe · Homepage study",
        .grid => "Can I use · CSS Grid",
    };
    try out.writeAll(
        \\<!doctype html><html lang="en"><head><meta charset="utf-8">
        \\<meta name="viewport" content="width=device-width,initial-scale=1">
        \\<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'none'; style-src 'unsafe-inline'; img-src data:; base-uri 'none'; form-action 'none'">
        \\<title>
    );
    try out.print("{s} — Burin</title></head><body><main>", .{title});
    switch (page) {
        .earth => try @import("study_earth.zig").render(allocator, out),
        .stripe => try @import("study_stripe.zig").render(out),
        .grid => try @import("study_grid.zig").render(out),
    }
    try out.writeAll("</main></body></html>\n");
}

pub fn check(doc: []const u8) !void {
    for ([_][]const u8{ "<script", "javascript:", "onload=", "onclick=", "onerror=", "<iframe", "<canvas", ".wasm" }) |blocked| {
        if (std.ascii.findIgnoreCase(doc, blocked) != null) return error.UnexpectedScriptOrEmbed;
    }
    if (!std.mem.endsWith(u8, doc, "</main></body></html>\n")) return error.IncompleteDocument;
}

// The frames keep the actual CSS viewport and keyboard handling of each page.
// Only the inspector scales them down to fit the available review space.
pub fn inspector(out: *Io.Writer) !void {
    try out.writeAll(
        \\<!doctype html><html lang="en"><meta charset="utf-8">
        \\<meta name="viewport" content="width=device-width,initial-scale=1">
        \\<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'none'; style-src 'unsafe-inline'; frame-src 'self' file:; base-uri 'none'">
        \\<title>Burin · Responsive studies</title>
        \\<style>
        \\*{box-sizing:border-box}body{background:#101214;color:#f1f2ed;font:16px/1.4 system-ui,sans-serif;margin:0 auto;max-width:1720px;padding:3vw}
        \\header,nav{display:flex;align-items:center;gap:12px;flex-wrap:wrap}header{justify-content:space-between;border-bottom:1px solid #384144;padding-bottom:20px}
        \\b{font-size:13px;letter-spacing:.15em;color:#9beab9}h1{font-size:clamp(24px,3vw,46px);letter-spacing:-.04em;margin:0 0 10px}
        \\a{color:inherit}nav a{padding:8px 14px;border:1px solid #45494d;border-radius:6px;text-decoration:none}nav a:hover{background:#244535}
        \\p{color:#b7c4c6;margin:0}h2{font-weight:500;font-size:16px;margin:0 0 10px}
        \\.pair{display:grid;grid-template-columns:3.7fr 1fr;gap:24px;margin:32px 0}
        \\section{min-width:0;container-type:inline-size}iframe{display:block;border:0;background:white;transform-origin:top left}
        \\div.crop{overflow:hidden;aspect-ratio:1440/960;border-radius:6px}
        \\/* tan(atan2(width, viewport)) gives the same unitless ratio without typed division. */
        \\.wide iframe{transform:scale(tan(atan2(100cqw,1440px)))}.phone iframe{transform:scale(tan(atan2(100cqw,390px)))}
        \\@supports (transform:scale(calc(100cqw / 1px))){
        \\  .wide iframe{transform:scale(calc(100cqw / 1440px))}.phone iframe{transform:scale(calc(100cqw / 390px))}
        \\}
        \\@supports not ((transform:scale(tan(atan2(100cqw,1px)))) or (transform:scale(calc(100cqw / 1px)))){
        \\  iframe{width:100%;height:100%}
        \\}
        \\div.tall{aspect-ratio:390/844}article{border-bottom:1px solid #384144;margin:32px 0}
        \\@media(max-width:740px){.pair{grid-template-columns:1fr}.phone{max-width:390px}}
        \\</style><header><div><b>BURIN / HTML</b><h1>Responsive studies</h1><p>Three views built in Zig. Open a page at full size or compare both layouts below.</p></div>
        \\<nav><a href="earth.html">Earth</a><a href="stripe.html">Stripe</a><a href="grid.html">Can I use</a></nav></header>
    );
    for ([_][]const u8{ "earth", "stripe", "grid" }, [_][]const u8{ "Earth · Atlantic winds", "Stripe · Homepage", "Can I use · CSS Grid" }) |slug, name| {
        try out.print(
            \\<article><h2><a href="{s}.html">{s} ↗</a></h2><div class="pair">
            \\<section class="wide"><h2>1440 × 960</h2><div class="crop"><iframe sandbox title="{s} desktop" width="1440" height="960" src="{s}.html"></iframe></div></section>
            \\<section class="phone"><h2>390 × 844</h2><div class="crop tall"><iframe sandbox title="{s} phone" width="390" height="844" src="{s}.html"></iframe></div></section>
            \\</div></article>
        , .{ slug, name, name, slug, name, slug });
    }
    try out.writeAll("</html>");
}

test "script-free studies repeat byte for byte" {
    const storage = try std.testing.allocator.alloc(u8, 8 * 1024 * 1024);
    defer std.testing.allocator.free(storage);
    for (std.enums.values(Page)) |page| {
        var out = Io.Writer.fixed(storage);
        try render(std.testing.allocator, page, &out);
        const first = try std.testing.allocator.dupe(u8, out.buffered());
        defer std.testing.allocator.free(first);
        try check(first);
        out = Io.Writer.fixed(storage);
        try render(std.testing.allocator, page, &out);
        try std.testing.expectEqualSlices(u8, first, out.buffered());
    }
}

test "Earth propagates caller allocation failure" {
    var buf: [4096]u8 = undefined;
    var sink = Io.Writer.Discarding.init(&buf);
    try std.testing.expectError(error.OutOfMemory, render(std.testing.failing_allocator, .earth, &sink.writer));
}

test "inspector pairs each page at two widths with scripts disabled" {
    var storage: [8192]u8 = undefined;
    var out = Io.Writer.fixed(&storage);
    try inspector(&out);
    const doc = out.buffered();
    try std.testing.expect(std.ascii.findIgnoreCase(doc, "<script") == null);
    try std.testing.expect(std.mem.find(u8, doc, "script-src 'none'") != null);
    const fallback = doc[0 .. std.mem.find(u8, doc, "@supports (transform:scale(calc(") orelse return error.MissingScaleGuard];
    for ([_][]const u8{ ".wide iframe{transform:scale(tan(atan2(100cqw,1440px)))", ".phone iframe{transform:scale(tan(atan2(100cqw,390px)))" }) |rule| {
        try std.testing.expect(std.mem.find(u8, fallback, rule) != null);
    }
    try std.testing.expectEqual(6, std.mem.count(u8, doc, "<iframe sandbox "));
    for ([_][]const u8{ "earth", "stripe", "grid" }) |slug| {
        var buf: [64]u8 = undefined;
        const src = try std.fmt.bufPrint(&buf, "src=\"{s}.html\"", .{slug});
        try std.testing.expectEqual(2, std.mem.count(u8, doc, src));
    }
}
