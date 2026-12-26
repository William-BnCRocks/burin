const std = @import("std");
const burin = @import("burin");
const ui = burin.ui;
const application = @import("application");
const app = application.app;
const Allocator = std.mem.Allocator;

fn save(io: std.Io, dir: std.Io.Dir, name: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(name)) |parent| try dir.createDirPath(io, parent);
    try dir.writeFile(io, .{ .sub_path = name, .data = data });
}
fn usesAudio(nodes: []const ui.Node) bool {
    for (nodes) |raw| {
        const n = raw.viewportContent(null).?;
        switch (n) {
            .audio, .audio_deck => return true,
            .card, .column, .row, .list, .list_row => |group| if (usesAudio(group)) return true,
            inline .fragment, .form, .disclosure => |group| if (usesAudio(group.children)) return true,
            else => {},
        }
    }
    return false;
}

/// The way from the directory of the file `name` back to the site's root.
fn rootFrom(arena: Allocator, name: []const u8) ![]const u8 {
    var root: std.Io.Writer.Allocating = .init(arena);
    try root.writer.writeAll("./");
    for (name) |ch| if (ch == '/') try root.writer.writeAll("../");
    return root.written();
}

/// Only the stylesheet writer emits this literal quote, also inside a page.
fn rebaseFonts(arena: Allocator, css: []const u8, root: []const u8) ![]const u8 {
    const key = "src:url(\"";
    return std.mem.replaceOwned(u8, arena, css, key ++ "/", try std.mem.concat(arena, u8, &.{ key, root }));
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const args = try init.minimal.args.toSlice(alloc);
    const portable = std.mem.eql(u8, args[2], "./");
    if (!portable and !std.mem.eql(u8, args[2], "/")) return error.InvalidBasePath;
    try ui.validateStatic(app);
    // An app can set an icon or colors, or leave out the client router.
    var options: ui.web.DocumentOptions = if (@hasDecl(application, "document_options")) application.document_options else .{ .navigation = true };
    options.session = ui.Session(application).dynamic;
    if (app.commands.len != 0 or options.session) {
        const wasm = try std.Io.Dir.cwd().readFileAlloc(init.io, args[3], alloc, .unlimited);
        defer alloc.free(wasm);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(wasm, &digest, .{});
        options.wasm_sha256 = digest;
    }
    var dir = try std.Io.Dir.cwd().createDirPathOpen(init.io, args[1], .{});
    defer dir.close(init.io);
    try generate(alloc, init.io, dir, portable, options);
}

/// Writes every page, their stylesheet and the host scripts below `dir`.
fn generate(alloc: Allocator, io: std.Io, dir: std.Io.Dir, portable: bool, site_options: ui.web.DocumentOptions) !void {
    var options = site_options;
    var surface = ui.usesSurface(app.panel);
    const panel_audio = usesAudio(app.panel);
    var site_uses_audio = panel_audio;
    for (app.pages) |page| {
        if (usesAudio(page.children)) {
            site_uses_audio = true;
            break;
        }
    }
    for (app.pages, 0..) |page, i| {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const state: ui.State = .{ .page = i };
        options.audio = if (options.navigation) site_uses_audio else (panel_audio or usesAudio(page.children));
        try ui.web.documentWithOptions(app, &state, &out.writer, options);
        surface = surface or ui.usesSurface(page.children);
        const name = ui.staticName(page.path);
        if (portable) {
            // Only the component serializer emits literal quotes here. Values
            // and text are escaped. Rebase local URLs, leaving HTTPS links alone.
            const root = try rootFrom(alloc, name);
            var body = try rebaseFonts(alloc, out.written(), root);
            inline for (.{ "href", "action", "src", "poster", "data-burin-src" }) |attr| {
                const key = " " ++ attr ++ "=\"";
                const prefix = try std.mem.concat(alloc, u8, &.{ key, root });
                const home = try std.mem.concat(alloc, u8, &.{ prefix, "index.html\"" });
                body = try std.mem.replaceOwned(u8, alloc, body, key ++ "/\"", home);
                body = try std.mem.replaceOwned(u8, alloc, body, key ++ "/?", try std.mem.concat(alloc, u8, &.{ prefix, "index.html?" }));
                body = try std.mem.replaceOwned(u8, alloc, body, key ++ "/", prefix);
            }
            try save(io, dir, name, body);
        } else try save(io, dir, name, out.written());
    }
    var css: std.Io.Writer.Allocating = .init(alloc);
    defer css.deinit();
    try ui.web.stylesheet(app, &css.writer);
    // The pages link this path, which `documentWithOptions` has checked.
    const css_name = switch (options.styles) {
        .linked => |path| path[1..],
        .embedded => "_burin/components.css",
    };
    const styles = if (portable) try rebaseFonts(alloc, css.written(), try rootFrom(alloc, css_name)) else css.written();
    try save(io, dir, css_name, styles);
    if (surface) {
        const host = "/_burin/surface-v1.js";
        try save(io, dir, host[1..], burin.html.navigationAsset(host).?.body);
    }
    if (site_uses_audio) {
        const host = "/_burin/audio-v1.js";
        try save(io, dir, host[1..], burin.html.navigationAsset(host).?.body);
    }
}

// Runs with tests/controls_routed_site.zig, which has a page below a directory and a font.
test "pages link the stylesheet where the site has it, and fonts resolve from there" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const default_name = "_burin/components.css";
    const Case = struct { styles: ui.web.Styles, file: []const u8, font: []const u8 };
    for ([_]Case{
        .{ .styles = (ui.web.DocumentOptions{}).styles, .file = default_name, .font = "./../fonts/fixture.woff2" },
        .{ .styles = .{ .linked = "/assets/site.css" }, .file = "assets/site.css", .font = "./../fonts/fixture.woff2" },
        .{ .styles = .{ .linked = "/assets/css/site.css" }, .file = "assets/css/site.css", .font = "./../../fonts/fixture.woff2" },
        .{ .styles = .{ .linked = "/site.css" }, .file = "site.css", .font = "./fonts/fixture.woff2" },
    }) |case| for ([_]bool{ false, true }) |portable| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        try generate(alloc, t.io, tmp.dir, portable, .{ .navigation = true, .styles = case.styles });
        const css = try tmp.dir.readFileAlloc(t.io, case.file, alloc, .unlimited);
        const font = try std.fmt.allocPrint(alloc, "src:url(\"{s}\")", .{if (portable) case.font else "/fonts/fixture.woff2"});
        try t.expect(std.mem.find(u8, css, font) != null);
        if (!std.mem.eql(u8, case.file, default_name)) try t.expectError(error.FileNotFound, tmp.dir.access(t.io, default_name, .{}));
        for ([_][2][]const u8{ .{ "index.html", "./" }, .{ "nested/page.html", "./../" } }) |page| {
            const html = try tmp.dir.readFileAlloc(t.io, page[0], alloc, .unlimited);
            const link = try std.fmt.allocPrint(alloc, " href=\"{s}{s}\"", .{ if (portable) page[1] else "/", case.file });
            try t.expect(std.mem.find(u8, html, link) != null);
        }
    };
    // Styles inside a page resolve from the page itself.
    for ([_]bool{ false, true }) |portable| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        try generate(alloc, t.io, tmp.dir, portable, .{ .navigation = true, .styles = .embedded });
        for ([_][2][]const u8{ .{ "index.html", "./" }, .{ "nested/page.html", "./../" } }) |page| {
            const html = try tmp.dir.readFileAlloc(t.io, page[0], alloc, .unlimited);
            const font = try std.fmt.allocPrint(alloc, "src:url(\"{s}fonts/fixture.woff2\")", .{if (portable) page[1] else "/"});
            try t.expect(std.mem.find(u8, html, font) != null);
        }
    }
}
