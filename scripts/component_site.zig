const std = @import("std");
const ui = @import("burin").ui;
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
    try ui.validate(app);
    for (app.pages, 0..) |page, i| {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        const state: ui.State = .{ .page = i };
        try ui.web.document(app, &state, &out.writer);
        const name = if (page.path.len == 1) "index.html" else page.path[1..];
        if (!std.mem.endsWith(u8, name, ".html") or std.mem.startsWith(u8, name, "_burin/")) return error.ExpectedStaticHtmlPath;
        try save(init, args[1], name, out.written());
    }
    var css: std.Io.Writer.Allocating = .init(alloc);
    defer css.deinit();
    try ui.web.stylesheet(app, &css.writer);
    try save(init, args[1], "_burin/components.css", css.written());
}
