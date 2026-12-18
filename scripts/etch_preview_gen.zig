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
