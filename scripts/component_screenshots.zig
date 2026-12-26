//! Captures every page of a portable site in Chromium, in full and without scripts.
//! Arguments: the site, widths such as `1280,390`, and the directory for `<width>/<page>.png`.

const std = @import("std");
const loupe = @import("loupe");
const member = loupe.connection.member;

const max_widths = 32;
const max_width = 8192;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 4) return error.InvalidArguments;
    var widths: std.ArrayList(u32) = .empty;
    var parts = std.mem.splitScalar(u8, args[2], ',');
    while (parts.next()) |part| {
        const width = std.fmt.parseInt(u32, std.mem.trim(u8, part, " "), 10) catch 0;
        if (width < 1 or width > max_width) return invalidWidths(args[2]);
        if (std.mem.findScalar(u32, widths.items, width) == null) try widths.append(arena, width);
    }
    if (widths.items.len > max_widths) return invalidWidths(args[2]);

    var pages: std.ArrayList([]const u8) = .empty;
    var site = try std.Io.Dir.cwd().openDir(init.io, args[1], .{ .iterate = true });
    defer site.close(init.io);
    var walker = try site.walk(arena);
    while (try walker.next(init.io)) |entry| if (entry.kind == .file and std.mem.endsWith(u8, entry.path, ".html")) {
        const name = try arena.dupe(u8, entry.path);
        std.mem.replaceScalar(u8, name, '\\', '/');
        try pages.append(arena, name);
    };

    const server = try loupe.serveDir(init.gpa, init.io, args[1], &.{});
    defer server.deinit();
    var stderr = std.Io.File.stderr().writerStreaming(init.io, &.{});
    var browser = try loupe.Browser.launch(init.gpa, init.io, init.environ_map, .{
        // The only pages are those of the site.
        .has_no_sandbox = true,
        .extra_args = &.{"--hide-scrollbars"},
        .log = &stderr.interface,
    });
    defer browser.deinit();
    var page = try browser.openPage();
    defer page.deinit();
    _ = try page.call(arena, "Emulation.setScriptExecutionDisabled", .{ .value = true });
    _ = try page.call(arena, "Emulation.setEmulatedMedia", .{ .features = .{.{ .name = "prefers-reduced-motion", .value = "reduce" }} });
    for (widths.items) |width| for (pages.items) |name| {
        errdefer std.debug.print("{s} at {d}px: {s}\n", .{ name, width, page.problem() });
        try page.setViewport(width, 900, 1);
        try page.navigate(try server.url(arena, try urlPath(arena, name)));
        const is_styled = try page.eval(bool,
            \\(async () => {
            \\  await document.fonts.ready;
            \\  for (const own of document.getAnimations()) own.effect.getComputedTiming().endTime === Infinity ? own.cancel() : own.finish();
            \\  return !!document.querySelector("main[data-burin-view]") &&
            \\    [...document.styleSheets].some((sheet) => sheet.href?.endsWith("/_burin/components.css") || sheet.ownerNode?.hasAttribute("data-burin-styles"));
            \\})()
        );
        defer is_styled.deinit();
        if (!is_styled.value) {
            std.debug.print("{s} is no component page, or has no stylesheet\n", .{name});
            return error.InvalidPage;
        }
        const stem = name[0 .. name.len - ".html".len];
        const path = try std.fmt.allocPrint(arena, "{s}/{d}/{s}.png", .{ args[3], width, stem });
        try std.Io.Dir.cwd().createDirPath(init.io, std.fs.path.dirname(path).?);
        try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = path, .data = try capture(&page, arena) });
    };
}

fn invalidWidths(widths: []const u8) error{InvalidWidths} {
    std.debug.print("expected up to {d} widths from 1 to {d}, and not {s}\n", .{ max_widths, max_width, widths });
    return error.InvalidWidths;
}

/// The whole page as a PNG, however tall it is.
fn capture(page: *loupe.Page, arena: std.mem.Allocator) ![]const u8 {
    const metrics = try page.call(arena, "Page.getLayoutMetrics", struct {}{});
    const size = member(metrics, "cssContentSize") orelse return error.UnexpectedReply;
    const reply = try page.call(arena, "Page.captureScreenshot", .{
        .format = "png",
        .clip = .{ .x = 0, .y = 0, .width = member(size, "width"), .height = member(size, "height"), .scale = 1 },
        .captureBeyondViewport = true,
    });
    const data = loupe.connection.string(member(reply, "data")) orelse return error.UnexpectedReply;
    const decoder = std.base64.standard.Decoder;
    const png = try arena.alloc(u8, try decoder.calcSizeForSlice(data));
    try decoder.decode(png, data);
    return png;
}

fn urlPath(arena: std.mem.Allocator, name: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.writeByte('/');
    try std.Uri.Component.percentEncode(&out.writer, name, isPlain);
    return out.written();
}

fn isPlain(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or std.mem.findScalar(u8, "-._~/", byte) != null;
}
