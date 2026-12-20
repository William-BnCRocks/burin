//! Writes the Etch HTML tester and a script-free build of one component app.
//! Usage: etch_preview_gen <out-dir> <tester.wasm>
const std = @import("std");
const burin = @import("burin");
const ui = burin.ui;
const application = @import("application");
const app = application.app;
const preview = burin.etch_preview;
const media: []const preview.Media = if (@hasDecl(application, "preview_assets")) application.preview_assets else &.{};

fn startRoute(site: ui.App) Text {
    if (ui.pageFor(site, "/") != null or site.pages.len == 0) return "/";
    return site.pages[0].path;
}

const start = startRoute(app);

fn mediaType(path: Text) ?Text {
    const ext = std.fs.path.extension(path);
    inline for (.{ "png", "jpeg", "gif", "webp", "avif" }) |kind|
        if (std.ascii.eqlIgnoreCase(ext, "." ++ kind)) return "image/" ++ kind;
    if (std.ascii.eqlIgnoreCase(ext, ".jpg")) return "image/jpeg";
    if (std.ascii.eqlIgnoreCase(ext, ".svg")) return "image/svg+xml";
    inline for (.{ "woff2", "woff", "ttf", "otf" }) |kind|
        if (std.ascii.eqlIgnoreCase(ext, "." ++ kind)) return "font/" ++ kind;
    return null;
}

// Match static page collision rules, including files used as directories.
fn conflicts(a: Text, b: Text) bool {
    const n = @min(a.len, b.len);
    return std.ascii.eqlIgnoreCase(a[0..n], b[0..n]) and
        (a.len == b.len or (if (a.len > n) a[n] else b[n]) == '/');
}

fn validateMedia(site: ui.App, files: []const preview.Media) !void {
    for (files, 0..) |file, i| {
        const path = file.path;
        if (!std.mem.startsWith(u8, path, "/") or std.ascii.startsWithIgnoreCase(path, "/_burin/"))
            return error.InvalidAssetPath;
        for (path) |ch| if (!std.ascii.isAlphanumeric(ch) and std.mem.findScalar(u8, "-_./", ch) == null)
            return error.InvalidAssetPath;
        const name = path[1..];
        var parts = std.mem.splitScalar(u8, name, '/');
        while (parts.next()) |part| {
            if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, ".."))
                return error.InvalidAssetPath;
        }
        if (mediaType(path) == null) return error.UnsupportedMedia;
        for (site.pages) |page| if (conflicts(name, ui.staticName(page.path))) return error.DuplicateAsset;
        for (files[0..i]) |prior| if (conflicts(path, prior.path)) return error.DuplicateAsset;
    }
}

fn save(init: std.process.Init, root: []const u8, name: []const u8, data: []const u8) !void {
    const path = try std.fs.path.join(init.arena.allocator(), &.{ root, name });
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |parent| try cwd.createDirPath(init.io, parent);
    try cwd.writeFile(init.io, .{ .sub_path = path, .data = data });
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const args = try init.minimal.args.toSlice(alloc);
    try ui.validateStatic(app);
    try validateMedia(app, media);
    if (args.len == 4 and std.mem.eql(u8, args[1], "--serve"))
        return serve(init, args[2], try std.fmt.parseInt(u16, args[3], 10));
    if (args.len != 3) return error.Usage;
    for (media) |file| try save(init, args[1], file.path[1..], file.body);
    // The tester accepts only script-free documents, so no router is linked.
    const options: ui.web.DocumentOptions = .{ .navigation = false, .fragments = false };
    for (app.pages, 0..) |page, i| {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const state: ui.State = .{ .page = i };
        try ui.web.documentWithOptions(app, &state, &out.writer, options);
        if (std.mem.find(u8, out.written(), "<script") != null) return error.UnexpectedScript;
        try save(init, args[1], ui.staticName(page.path), out.written());
    }
    var css: std.Io.Writer.Allocating = .init(alloc);
    defer css.deinit();
    try ui.web.stylesheet(app, &css.writer);
    try save(init, args[1], "_burin/components.css", css.written());
    const wasm = try std.Io.Dir.cwd().readFileAlloc(init.io, args[2], alloc, .limited(16 * 1024 * 1024));
    for (preview.paths) |path| {
        const asset = preview.assetForStart(path, wasm, start) orelse return error.MissingAsset;
        try save(init, args[1], path[1..], asset.body);
    }
}

const Text = []const u8;
const Asset = preview.Asset;
const css_path = "/_burin/components.css";

const Site = struct {
    wasm: Text,
    css: Text,
    pages: [app.pages.len]Text = undefined,

    fn lookup(site: *const Site, path: Text) ?Asset {
        if (preview.assetForStart(path, site.wasm, start)) |asset| return asset;
        if (std.mem.eql(u8, path, css_path)) return .{ .content_type = "text/css", .body = site.css };
        if (!std.mem.startsWith(u8, path, "/")) return null;
        for (app.pages, site.pages) |page, body| {
            if (std.mem.eql(u8, path, page.path) or std.mem.eql(u8, path[1..], ui.staticName(page.path)))
                return .{ .content_type = "text/html; charset=utf-8", .body = body };
        }
        for (media) |file| {
            if (std.mem.eql(u8, path, file.path))
                return .{ .content_type = mediaType(path).?, .body = file.body };
        }
        return null;
    }
};

fn serve(init: std.process.Init, root: Text, port: u16) !void {
    const io = init.io;
    const alloc = init.arena.allocator();
    var dir = try std.Io.Dir.cwd().openDir(io, root, .{});
    defer dir.close(io);
    const limit: std.Io.Limit = .limited(16 * 1024 * 1024);
    var site: Site = .{
        .wasm = try dir.readFileAlloc(io, "_burin/tester.wasm", alloc, limit),
        .css = try dir.readFileAlloc(io, css_path[1..], alloc, limit),
    };
    for (app.pages, &site.pages) |page, *body|
        body.* = try dir.readFileAlloc(io, ui.staticName(page.path), alloc, limit);

    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    // Browsers may open speculative connections without sending a request.
    var workers: std.Io.Group = .init;
    defer workers.cancel(io);
    for (0..16) |_| try workers.concurrent(io, worker, .{ io, &listener, &site });
    std.debug.print("Open http://127.0.0.1:{d}/_burin/tester\n", .{listener.socket.address.getPort()});
    try workers.await(io);
}

fn worker(io: std.Io, listener: *std.Io.net.Server, site: *const Site) void {
    while (true) {
        const stream = listener.accept(io) catch |err| switch (err) {
            error.ConnectionAborted => continue,
            else => return,
        };
        defer stream.close(io);
        handle(io, stream, site) catch continue;
    }
}

fn handle(io: std.Io, stream: std.Io.net.Stream, site: *const Site) !void {
    var input: [8192]u8 = undefined;
    var output: [4096]u8 = undefined;
    var reader = stream.reader(io, &input);
    var writer = stream.writer(io, &output);
    var server = std.http.Server.init(&reader.interface, &writer.interface);
    var request = try server.receiveHead();
    if (request.head.method != .GET)
        return reply(&request, .method_not_allowed, .{ .content_type = "text/plain", .body = "Use GET" });
    const path = std.mem.sliceTo(request.head.target, '?');
    const asset = site.lookup(path) orelse
        return reply(&request, .not_found, .{ .content_type = "text/plain", .body = "Not found" });
    try reply(&request, .ok, asset);
}

fn reply(request: *std.http.Server.Request, status: std.http.Status, asset: Asset) !void {
    try request.respond(asset.body, .{
        .status = status,
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "content-type", .value = asset.content_type },
            .{ .name = "content-security-policy", .value = asset.policy },
            .{ .name = "cache-control", .value = "no-store" },
        },
    });
}

// Run with tests/etch_preview_media.zig as the application module.
test "preview starts on the first page unless root is declared" {
    try ui.validateStatic(app);
    try std.testing.expectEqualStrings("/journal.html", start);
    var with_root = app;
    with_root.pages = &.{ app.pages[0], .{ .path = "/", .title = "Home", .children = &.{} } };
    try std.testing.expectEqualStrings("/", startRoute(with_root));
    const site: Site = .{ .css = "", .wasm = "", .pages = .{"journal"} };
    const shell = site.lookup("/_burin/tester").?.body;
    try std.testing.expect(std.mem.find(u8, shell, "value=\"/journal.html\"") != null);
    try std.testing.expectEqualStrings("journal", site.lookup(start).?.body);
    try std.testing.expect(site.lookup("/") == null);
}

test "only registered local media resolve" {
    try validateMedia(app, media);
    const site: Site = .{ .css = "", .wasm = "", .pages = .{"journal"} };
    for (media, [_]Text{ "font/woff2", "image/png" }) |file, mime| {
        const asset = site.lookup(file.path).?;
        try std.testing.expectEqualStrings(mime, asset.content_type);
        try std.testing.expectEqualStrings(file.body, asset.body);
    }
    for ([_]Text{ "/images/other.png", "/images/Cover.png", "/images/cover.png/", "/images/../images/cover.png", "images/cover.png", "/_burin/other.js" }) |path|
        try std.testing.expect(site.lookup(path) == null);
}

test "media paths cannot escape or collide with generated files" {
    for ([_]Text{ "a.png", "//a.png", "/../a.png", "/a/./b.png", "/a\\b.png", "/%2e%2e/a.png", "/_BURIN/a.png", "/a?b.png" }) |path|
        try std.testing.expectError(error.InvalidAssetPath, validateMedia(app, &.{.{ .path = path, .body = "" }}));
    try std.testing.expectError(error.UnsupportedMedia, validateMedia(app, &.{.{ .path = "/script.js", .body = "" }}));
    try std.testing.expectError(error.DuplicateAsset, validateMedia(app, &.{.{ .path = "/Journal.html/a.png", .body = "" }}));
    for ([_]Text{ "/a.png", "/A.PNG", "/a.png/b.png" }) |path|
        try std.testing.expectError(error.DuplicateAsset, validateMedia(app, &.{ .{ .path = "/a.png", .body = "" }, .{ .path = path, .body = "" } }));
}
