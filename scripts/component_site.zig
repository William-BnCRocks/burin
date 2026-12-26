const std = @import("std");
const burin = @import("burin");
const ui = burin.ui;
const application = @import("application");
const app = application.app;
fn save(init: std.process.Init, root: []const u8, name: []const u8, data: []const u8) !void {
    const path = try std.fs.path.join(init.arena.allocator(), &.{ root, name });
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |parent| try cwd.createDirPath(init.io, parent);
    try cwd.writeFile(init.io, .{ .sub_path = path, .data = data });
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
            var root: std.Io.Writer.Allocating = .init(alloc);
            defer root.deinit();
            try root.writer.writeAll("./");
            for (name) |ch| if (ch == '/') {
                try root.writer.writeAll("../");
            };
            var body = out.written();
            inline for (.{ "href", "action", "src", "poster", "data-burin-src" }) |attr| {
                const key = " " ++ attr ++ "=\"";
                const prefix = try std.mem.concat(alloc, u8, &.{ key, root.written() });
                const home = try std.mem.concat(alloc, u8, &.{ prefix, "index.html\"" });
                body = try std.mem.replaceOwned(u8, alloc, body, key ++ "/\"", home);
                body = try std.mem.replaceOwned(u8, alloc, body, key ++ "/?", try std.mem.concat(alloc, u8, &.{ prefix, "index.html?" }));
                body = try std.mem.replaceOwned(u8, alloc, body, key ++ "/", prefix);
            }
            try save(init, args[1], name, body);
        } else try save(init, args[1], name, out.written());
    }
    var css: std.Io.Writer.Allocating = .init(alloc);
    defer css.deinit();
    try ui.web.stylesheet(app, &css.writer);
    const styles = if (portable)
        try std.mem.replaceOwned(u8, alloc, css.written(), "src:url(\"/", "src:url(\"../")
    else
        css.written();
    try save(init, args[1], "_burin/components.css", styles);
    if (surface) {
        const host = "/_burin/surface-v1.js";
        try save(init, args[1], host[1..], burin.html.navigationAsset(host).?.body);
    }
    if (site_uses_audio) {
        const host = "/_burin/audio-v1.js";
        try save(init, args[1], host[1..], burin.html.navigationAsset(host).?.body);
    }
}
