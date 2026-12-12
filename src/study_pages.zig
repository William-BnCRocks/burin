const std = @import("std");
const Io = std.Io;
const Page = enum { earth, stripe, grid };

fn render(page: Page, out: *Io.Writer) !void {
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
        .earth => try @import("study_earth.zig").render(out),
        .stripe => try @import("study_stripe.zig").render(out),
        .grid => try @import("study_grid.zig").render(out),
    }
    try out.writeAll("</main></body></html>\n");
}

fn check(doc: []const u8) !void {
    for ([_][]const u8{ "<script", "javascript:", "onload=", "onclick=", "onerror=", "<iframe", "<canvas", ".wasm" }) |blocked| {
        if (std.ascii.findIgnoreCase(doc, blocked) != null) return error.UnexpectedScriptOrEmbed;
    }
    if (!std.mem.endsWith(u8, doc, "</main></body></html>\n")) return error.IncompleteDocument;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 4) return error.ExpectedThreeOutputPaths;
    const storage = try init.gpa.alloc(u8, 8 * 1024 * 1024);
    defer init.gpa.free(storage);
    for (std.enums.values(Page), args[1..]) |page, path| {
        var out = Io.Writer.fixed(storage);
        try render(page, &out);
        try check(out.buffered());
        if (std.fs.path.dirname(path)) |parent| try Io.Dir.cwd().createDirPath(init.io, parent);
        try Io.Dir.cwd().writeFile(init.io, .{ .sub_path = path, .data = out.buffered() });
    }
}

test "script-free studies repeat byte for byte" {
    const storage = try std.testing.allocator.alloc(u8, 8 * 1024 * 1024);
    defer std.testing.allocator.free(storage);
    for (std.enums.values(Page)) |page| {
        var out = Io.Writer.fixed(storage);
        try render(page, &out);
        const first = try std.testing.allocator.dupe(u8, out.buffered());
        defer std.testing.allocator.free(first);
        try check(first);
        out = Io.Writer.fixed(storage);
        try render(page, &out);
        try std.testing.expectEqualSlices(u8, first, out.buffered());
    }
}
