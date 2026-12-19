//! Writes the Etch HTML tester and a script-free build of one component app.
//! Usage: etch_preview_gen <out-dir> <tester.wasm>
const std = @import("std");
const burin = @import("burin");
const ui = burin.ui;
const app = @import("application").app;

fn save(init: std.process.Init, root: []const u8, name: []const u8, data: []const u8) !void {
    const path = try std.fs.path.join(init.arena.allocator(), &.{ root, name });
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |parent| try cwd.createDirPath(init.io, parent);
    try cwd.writeFile(init.io, .{ .sub_path = path, .data = data });
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const args = try init.minimal.args.toSlice(alloc);
    if (args.len == 4 and std.mem.eql(u8, args[1], "--serve"))
        return serve(init, args[2], try std.fmt.parseInt(u16, args[3], 10));
    if (args.len != 3) return error.Usage;
    try ui.validateStatic(app);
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
    for (burin.etch_preview.paths) |path| {
        const asset = burin.etch_preview.asset(path, wasm) orelse return error.MissingAsset;
        try save(init, args[1], path[1..], asset.body);
    }
}

const Text = []const u8;
const Asset = burin.etch_preview.Asset;
const css_path = "/_burin/components.css";

const Site = struct {
    wasm: Text,
    css: Text,
    pages: [app.pages.len]Text = undefined,

    fn lookup(site: *const Site, path: Text) ?Asset {
        if (burin.etch_preview.asset(path, site.wasm)) |asset| return asset;
        if (std.mem.eql(u8, path, css_path)) return .{ .content_type = "text/css", .body = site.css };
        if (!std.mem.startsWith(u8, path, "/")) return null;
        for (app.pages, site.pages) |page, body| {
            if (std.mem.eql(u8, path, page.path) or std.mem.eql(u8, path[1..], ui.staticName(page.path)))
                return .{ .content_type = "text/html; charset=utf-8", .body = body };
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
