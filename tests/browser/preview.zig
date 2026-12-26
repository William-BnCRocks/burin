//! The portable preview of the mail demo: its archive, opened as files and below a path, and its pictures.
//! Arguments: preview.zip, the screenshots at 1280 and 390 pixels, and a directory to extract to.

const std = @import("std");
const loupe = @import("loupe");
const samples = @import("samples.zig");
const tabs = @import("tab.zig");
const Tab = tabs.Tab;

fn exercise(browser: *loupe.Browser, base: []const u8, has_wasm: bool) !void {
    const tab = try Tab.open(browser, .{});
    defer tab.close();
    const draft = "'textarea'";
    const heading = "(text) => one('main h1').textContent === text";
    try tab.goto(try std.mem.concat(tab.arena(), u8, &.{ base, "index.html" }));
    try tab.until(heading, .{"Inbox"});
    if (has_wasm) {
        try tab.ready();
        try tab.fill(draft, "Keep this draft");
    } else {
        try tab.until("[...document.styleSheets].some((sheet) => sheet.href.endsWith('/_burin/components.css'))", .{});
    }
    try tab.click("role('link', 'Sent')");
    try tab.until(heading, .{"Sent"});
    try tab.address(try std.mem.concat(tab.arena(), u8, &.{ base, "sent.html" }));
    try tab.back();
    try tab.until(heading, .{"Inbox"});
    if (has_wasm) try tab.until("one('textarea').value === 'Keep this draft'", .{});
    try tab.noErrors();
}

fn checkPictures(init: std.process.Init, path: []const u8) !void {
    const arena = init.arena.allocator();
    for ([_]usize{ 1280, 390 }) |width| for ([_][]const u8{ "index", "sent", "account" }) |name| {
        const file = try std.fmt.allocPrint(arena, "{s}/{d}/{s}.png", .{ path, width, name });
        const image = try samples.readPng(arena, try std.Io.Dir.cwd().readFileAlloc(init.io, file, arena, .limited(64 << 20)));
        const is_blank = for (image.pixels) |pixel| {
            if (!std.meta.eql(pixel, image.pixels[0])) break false;
        } else true;
        if (image.width != width or image.height < 900 or is_blank) {
            std.debug.print("{s} is {d}x{d}, blank: {}\n", .{ file, image.width, image.height, is_blank });
            return error.CheckFailed;
        }
    };
}

fn extract(init: std.process.Init, archive: []const u8, dir: std.Io.Dir) !void {
    const arena = init.arena.allocator();
    const file = try std.Io.Dir.cwd().openFile(init.io, archive, .{});
    defer file.close(init.io);
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(init.io, &buffer);
    try std.zip.extract(dir, &reader, .{});
    const source = try dir.readFileAlloc(init.io, "source/navigation.zig", arena, .limited(1 << 20));
    const original = try std.Io.Dir.cwd().readFileAlloc(init.io, "examples/navigation.zig", arena, .limited(1 << 20));
    if (!std.mem.eql(u8, source, original)) return error.WrongSource;
    if ((try dir.readFileAlloc(init.io, "README.txt", arena, .limited(1 << 20))).len == 0) return error.EmptyReadme;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try tabs.arguments(init, 3);
    try checkPictures(init, args[1]);
    std.debug.print("screenshots passed\n", .{});
    const cwd = std.Io.Dir.cwd();
    // An earlier run may have left its files.
    try cwd.deleteTree(init.io, args[2]);
    try cwd.createDirPath(init.io, args[2]);
    var dir = try cwd.openDir(init.io, args[2], .{});
    defer dir.close(init.io);
    try extract(init, args[0], dir);
    std.debug.print("archive passed\n", .{});

    var browser = try tabs.launch(init);
    defer browser.deinit();
    // A checkout may have any name, and `#` would end the path.
    var path: std.Io.Writer.Allocating = .init(arena);
    try std.Uri.Component.percentEncode(&path.writer, try dir.realPathFileAlloc(init.io, ".", arena), isPlain);
    try exercise(&browser, try std.mem.concat(arena, u8, &.{ "file://", path.written(), "/" }), false);
    std.debug.print("pages opened as files passed\n", .{});
    const server = try loupe.serveDir(init.gpa, init.io, std.fs.path.dirname(args[2]).?, &.{});
    defer server.deinit();
    const base = try std.mem.concat(arena, u8, &.{ "/", std.fs.path.basename(args[2]), "/" });
    try exercise(&browser, try server.url(arena, base), true);
    std.debug.print("pages below a path passed\n", .{});
}

fn isPlain(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or std.mem.findScalar(u8, "-._~/", byte) != null;
}
