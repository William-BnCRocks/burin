const std = @import("std");
const html = @import("html");
const Writer = std.Io.Writer;

// One renderer runs at build time for the fallback pages and locally in Wasm.
pub fn render(route: []const u8, out: *Writer) ![]const u8 {
    const path = std.mem.sliceTo(route, '?');
    const inbox = std.mem.eql(u8, path, "/") or std.mem.eql(u8, path, "/index.html");
    if (!inbox and !std.mem.eql(u8, path, "/sent.html")) return error.NativeRoute;
    const title = if (inbox) "Inbox" else "Sent";
    try out.print("<h1>{s}</h1>", .{title});
    if (inbox) {
        try out.writeAll(
            \\<article><small>STUDIO &nbsp; / &nbsp; 09:24</small><h2>First light, final proofs</h2>
            \\<p>The new cover is ready for review. Can you check the blue on the ridge before we send it to print?</p></article>
            \\<article><small>FIELD NOTES &nbsp; / &nbsp; YESTERDAY</small><h2>December dispatch</h2>
            \\<p>Three more field recordings arrived from the coast.</p></article>
        );
    } else {
        try out.writeAll(
            \\<article><small>TO STUDIO &nbsp; / &nbsp; MONDAY</small><h2>Re: Winter issue</h2>
            \\<p>Let's use the wide crop and leave some room for the title.</p></article>
        );
    }
    return title;
}

const compose: html.Form = .{
    .action = "/messages",
    .navigation = true,
    .fields = &.{.{ .textarea = .{ .name = "body", .label = "Message", .required = true } }},
    .submits = &.{
        .{ .name = "intent", .value = "draft", .label = "Draft", .formnovalidate = true },
        .{ .name = "intent", .value = "send", .label = "Send" },
    },
};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) return error.ExpectedTwoPaths;
    for ([_][]const u8{ "/", "/sent.html" }, args[1..]) |route, filename| {
        var content: [8192]u8 = undefined;
        var view = Writer.fixed(&content);
        const title = try render(route, &view);
        var page: [16384]u8 = undefined;
        var out = Writer.fixed(&page);
        const doc: html.Document = .{ .title = title, .navigation = true, .stylesheet = "/mail.css" };
        try doc.begin(&out);
        try out.writeAll(
            \\<header><b>Postmark</b><nav><a href="/" data-burin-nav>Inbox</a>
            \\<a href="/sent.html" data-burin-nav>Sent</a>
            \\<a href="/account.html" data-burin-reload>Account</a></nav></header>
            \\<div class="workspace"><main data-burin-view>
        );
        try out.writeAll(view.buffered());
        try out.writeAll("</main><aside><h2>Compose</h2><p>Demo only. Delivery requires a POST endpoint.</p>");
        try compose.write(&out);
        try out.writeAll("</aside></div>");
        try doc.end(&out);
        try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = filename, .data = out.buffered() });
    }
}
