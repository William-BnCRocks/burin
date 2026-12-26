//! WebP pictures, sizes by ratio, WOFF2 fonts, letter spacing and SVG sprites.
//! Sprite cells are checked pixel by pixel for bleed from neighbouring cells.
//! Arguments: the sites of examples/authoring/media.zig built with the bases `/` and `./`.

const std = @import("std");
const cdp = @import("jig").cdp;
const samples = @import("samples.zig");
const tabs = @import("tab.zig");
const Tab = tabs.Tab;
const Rgb = samples.Rgb;
const Image = samples.Image;

const last_cell: Rgb = .{ 24, 184, 96 };
const root_photo: Rgb = .{ 217, 72, 72 };
const gallery_photo: Rgb = .{ 40, 100, 216 };
const root_sprite: Rgb = .{ 212, 154, 26 };
const gallery_sprite: Rgb = .{ 138, 52, 201 };
const root_panel: Rgb = .{ 28, 148, 138 };
const gallery_panel: Rgb = .{ 196, 62, 148 };
const wide: Rgb = .{ 52, 120, 88 };
const red: Rgb = .{ 255, 0, 0 };
const blue: Rgb = .{ 0, 0, 255 };

/// Every cell but the last, which differs between the files.
const cells = [_]Rgb{
    .{ 0xc9, 0x38, 0x38 }, .{ 0x3b, 0x6f, 0xc2 }, .{ 0xc8, 0x8a, 0x22 }, .{ 0x6b, 0x47, 0xb8 },
    .{ 0xb8, 0x47, 0x8a }, .{ 0x3f, 0x7d, 0x8c }, .{ 0x9c, 0x5a, 0x2d }, .{ 0x55, 0x60, 0x6e },
    .{ 0x8f, 0x2d, 0x56 }, .{ 0x2f, 0x52, 0x8f }, .{ 0xa6, 0x76, 0x1d },
};

/// The rows are those that the cell covers, because contain leaves bars around
/// a wide cell. Every pixel there must have exactly the color of the cell.
const edges = [_]struct { name: []const u8, width: usize, height: usize, color: Rgb, top: usize, bottom: usize }{
    .{ .name = "Red cell", .width = 100, .height = 100, .color = red, .top = 0, .bottom = 100 },
    .{ .name = "Blue cell", .width = 100, .height = 100, .color = blue, .top = 0, .bottom = 100 },
    .{ .name = "Odd blue cell", .width = 37, .height = 37, .color = blue, .top = 0, .bottom = 37 },
    .{ .name = "Wide blue contain", .width = 100, .height = 100, .color = blue, .top = 25, .bottom = 75 },
    .{ .name = "Wide red cover", .width = 100, .height = 100, .color = red, .top = 0, .bottom = 100 },
    .{ .name = "Wide red by width", .width = 100, .height = 50, .color = red, .top = 0, .bottom = 50 },
    .{ .name = "Downscaled blue cell", .width = 16, .height = 16, .color = blue, .top = 0, .bottom = 16 },
    .{ .name = "Downscaled wide red", .width = 32, .height = 32, .color = red, .top = 8, .bottom = 24 },
};

fn sampleImage(arena: std.mem.Allocator) !Image {
    const image: Image = try .solid(arena, 240, 240, .{ 0xd9, 0xe8, 0xf5 });
    for (0..240) |y| for (0..240) |x| {
        const dx = @as(i32, @intCast(x)) - 120;
        const dy = @as(i32, @intCast(y)) - 120;
        if (dx * dx + dy * dy <= 88 * 88) image.fill(x, y, 1, 1, .{ 0x14, 0x3f, 0x3f });
    };
    image.fill(20, 20, 60, 60, .{ 0xd9, 0x77, 0x24 });
    return image;
}

fn iconsImage(arena: std.mem.Allocator, last: Rgb) !Image {
    const image: Image = try .solid(arena, 128, 96, last);
    for (cells, 0..) |color, index| image.fill(index % 4 * 32, index / 4 * 32, 32, 32, color);
    return image;
}

fn pairImage(arena: std.mem.Allocator, cell: usize) !Image {
    const image: Image = try .solid(arena, 2 * cell, cell, red);
    image.fill(cell, 0, cell, cell, blue);
    return image;
}

/// Every file of the site and the media that its pages ask for, all under `prefix`.
fn stage(init: std.process.Init, path: []const u8, prefix: []const u8) ![]const cdp.static_server.MemoryFile {
    const arena = init.arena.allocator();
    var files: std.ArrayList(cdp.static_server.MemoryFile) = .empty;
    var dir = try std.Io.Dir.cwd().openDir(init.io, path, .{ .iterate = true });
    defer dir.close(init.io);
    var walker = try dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(init.io)) |entry| if (entry.kind == .file) try files.append(arena, .{
        .path = try std.mem.concat(arena, u8, &.{ prefix, entry.path }),
        .body = try dir.readFileAlloc(init.io, entry.path, arena, .limited(16 << 20)),
    });
    const images = [_]struct { []const u8, Image }{
        .{ "assets/sample.webp", try sampleImage(arena) },
        .{ "assets/icons.webp", try iconsImage(arena, last_cell) },
        .{ "assets/photo.webp", try .solid(arena, 48, 48, root_photo) },
        .{ "gallery/assets/photo.webp", try .solid(arena, 48, 48, gallery_photo) },
        .{ "assets/sprite.webp", try iconsImage(arena, root_sprite) },
        .{ "gallery/assets/sprite.webp", try iconsImage(arena, gallery_sprite) },
        .{ "assets/panel.webp", try .solid(arena, 32, 32, root_panel) },
        .{ "gallery/assets/panel.webp", try .solid(arena, 32, 32, gallery_panel) },
        .{ "assets/wide.webp", try .solid(arena, 160, 80, wide) },
        .{ "assets/banner.webp", try .solid(arena, 800, 400, wide) },
        .{ "assets/pair.webp", try pairImage(arena, 1) },
        .{ "assets/pair-large.webp", try pairImage(arena, 64) },
    };
    for (images) |image| try files.append(arena, .{
        .path = try std.mem.concat(arena, u8, &.{ prefix, image[0] }),
        .body = try samples.webp(arena, image[1]),
    });
    const fonts = [_]struct { []const u8, []const []const u8 }{
        .{ "fonts/book.woff2", &.{ "DejaVuSerif.ttf", "DejaVuSans.ttf", "DejaVuSansMono.ttf" } },
        .{ "fonts/display.woff2", &.{ "DejaVuSans-Bold.ttf", "DejaVuSerif-Bold.ttf", "DejaVuSans.ttf" } },
    };
    for (fonts) |font| try files.append(arena, .{
        .path = try std.mem.concat(arena, u8, &.{ prefix, font[0] }),
        .body = try samples.woff2(arena, try samples.dejavu(arena, init.io, font[1]), 1),
    });
    return files.items;
}

/// Exactly the pixels that a replaced element paints into. Chromium puts its
/// edges on the nearest whole pixels.
fn shoot(tab: *Tab, target: []const u8, width: usize, height: usize) !Image {
    const code = try std.mem.concat(tab.arena(), u8, &.{
        "() => { const el = one(",                                                                          target,                                                                                                                          "); el.scrollIntoViewIfNeeded();",
        " const box = el.getBoundingClientRect(), left = Math.round(box.left), top = Math.round(box.top);", " return [left + scrollX, top + scrollY, Math.round(box.right) - left, Math.round(box.bottom) - top, box.width, box.height]; }",
    });
    const box = try tab.get([6]f64, code, .{});
    const w: f64 = @floatFromInt(width);
    const h: f64 = @floatFromInt(height);
    try tab.expect(@abs(box[4] - w) < 0.01 and @abs(box[5] - h) < 0.01 and box[2] == w and box[3] == h, "{s} is at {any}", .{ target, box });
    const image = try samples.readPng(tab.arena(), try tab.screenshot(box[0], box[1], w, h));
    try tab.expect(image.width == width and image.height == height, "the picture of {s} has {d}x{d}", .{ target, image.width, image.height });
    return image;
}

fn isNear(a: Rgb, b: Rgb) bool {
    return for (a, b) |x, y| {
        if (@max(x, y) - @min(x, y) > 2) break false;
    } else true;
}

/// Waits up to two seconds for the color, because a picture may be painted late.
fn hasColor(tab: *Tab, target: []const u8, width: usize, height: usize, points: []const [2]usize, color: Rgb) !void {
    for (0..40) |attempt| {
        const image = try shoot(tab, target, width, height);
        const wrong = for (points) |point| {
            const own = image.at(point[0], point[1]);
            if (!isNear(own, color)) break own;
        } else return;
        if (attempt == 39) return tab.fail("{s} has {any}, and not {any}", .{ target, wrong, color });
        try tab.sleep(50);
    }
}

fn checkMedia(tab: *Tab, origin: []const u8) !void {
    try tab.until("[...document.styleSheets].some((sheet) => sheet.href?.endsWith('/_burin/components.css'))", .{});
    try tab.is("document.documentElement.scrollWidth <= innerWidth", .{});
    try tab.is(
        \\async () => {
        \\  await document.fonts.ready;
        \\  const loaded = [...document.fonts].filter((face) => face.status === "loaded").map((face) => [face.family.replace(/^['"]|['"]$/g, ""), face.weight]);
        \\  const has = (family, weights) => loaded.some((face) => face[0] === family && weights.includes(face[1]));
        \\  if (!document.fonts.check('400 16px "Book"') || !document.fonts.check('700 32px "Display"') || !has("Book", ["400", "normal"]) || !has("Display", ["700", "bold"])) throw Error(JSON.stringify(loaded));
        \\  const heading = getComputedStyle(one("main h1")), family = (style) => style.fontFamily.split(",")[0].trim().replace(/['"]/g, "");
        \\  const spacing = parseFloat(heading.letterSpacing), size = parseFloat(heading.fontSize);
        \\  if (family(getComputedStyle(all("main p")[0])) !== "Book" || family(heading) !== "Display" || heading.fontWeight !== "700" || !near(spacing, -0.045 * size, 0.15))
        \\    throw Error([heading.fontFamily, heading.fontWeight, spacing, size].join());
        \\  return true;
        \\}
    , .{});
    try tab.is(
        \\async (origin) => {
        \\  const img = one('main img[alt="A sample"]');
        \\  if (one(role("img", "A sample", one("main"))) !== img) throw Error("another image has the name");
        \\  await img.decode();
        \\  const style = getComputedStyle(img), box = img.getBoundingClientRect();
        \\  const own = [img.src, img.getAttribute("width"), img.getAttribute("height"), img.naturalWidth, img.naturalHeight, style.objectFit, style.mixBlendMode, box.width, box.height];
        \\  if (!same(own, [origin + "/assets/sample.webp", "120", "80", 240, 240, "cover", "multiply", 120, 80])) throw Error(JSON.stringify(own));
        \\  return true;
        \\}
    , .{origin});
    try tab.is(
        \\(origin) => {
        \\  const figure = one("main figure"), caption = one("figcaption", figure), icon = one(role("img", "Icon", figure));
        \\  const box = icon.getBoundingClientRect(), attributes = (el, names) => [el.localName, el.children.length, ...names.map((name) => el.getAttribute(name))];
        \\  const inner = icon.firstElementChild, image = inner.firstElementChild;
        \\  const own = [norm(caption.textContent), shown(caption), box.width, box.height,
        \\    attributes(icon, ["role", "aria-label", "width", "height", "viewBox"]), attributes(inner, ["width", "height", "overflow"]),
        \\    attributes(image, ["x", "y", "width", "height", "preserveAspectRatio"]), css(image, "image-rendering"), new URL(image.getAttribute("href"), location).href];
        \\  if (!same(own, ["Selected icon", true, 32, 32, ["svg", 1, "img", "Icon", "32", "32", "0 0 1 1"], ["svg", 1, "1", "1", "hidden"],
        \\    ["image", 0, "-3", "-2", "4", "3", "none"], "pixelated", origin + "/assets/icons.webp"])) throw Error(JSON.stringify(own));
        \\  return true;
        \\}
    , .{origin});
    try hasColor(tab, "role('img', 'Icon', one('main figure'))", 32, 32, &.{ .{ 4, 4 }, .{ 16, 16 }, .{ 27, 27 } }, last_cell);
}

/// A missing length follows the image's ratio, not the flex line, without
/// breaking tracks, row alignment or narrow columns.
fn checkSizing(tab: *Tab, has_tracks: bool) !void {
    try tab.until("all('main img').every((el) => el.complete && el.naturalWidth)", .{});
    try tab.is(
        \\(hasTracks) => {
        \\  const boxes = {};
        \\  for (const el of all("main [data-burin-fit]")) {
        \\    const box = el.getBoundingClientRect(), parent = el.parentElement, outer = parent.getBoundingClientRect(), style = getComputedStyle(parent);
        \\    const px = (name) => parseFloat(style[name]);
        \\    boxes[el.getAttribute("alt") ?? el.getAttribute("aria-label")] = { left: box.left, top: box.top, width: box.width, height: box.height, right: box.right,
        \\      fit: getComputedStyle(el).objectFit, line: { left: outer.left + px("borderLeftWidth") + px("paddingLeft"), top: outer.top + px("borderTopWidth") + px("paddingTop"),
        \\        width: parent.clientWidth - px("paddingLeft") - px("paddingRight") } };
        \\  }
        \\  const must = (holds, name) => { if (!holds) throw Error(`${name}: ${JSON.stringify(boxes[name])}`); };
        \\  const close = (a, b) => near(a, b, 0.5);
        \\  const size = (name, width, height) => { must(boxes[name] && close(boxes[name].width, width) && close(boxes[name].height, height), name); return boxes[name]; };
        \\  // The column is far wider than the image, so a stretched box would show.
        \\  const cover = size("Cover by height", 80, 40), column = cover.line;
        \\  must((hasTracks ? close(column.width, 400) : column.width > 300) && cover.fit === "cover", "Cover by height");
        \\  size("Contain by height", 80, 40);
        \\  size("By width", 100, 50);
        \\  size("Natural", 160, 80);
        \\  size("Sprite by height", 80, 40);
        \\  size("Sprite by width", 60, 30);
        \\  // A natural size wider than the column shrinks to it at the same ratio.
        \\  const clamped = size("Clamped natural", column.width, column.width / 2);
        \\  must(column.width < 800 && same(clamped.line, column), "Clamped natural");
        \\  for (const name of ["Cover by height", "Contain by height", "By width", "Natural", "Clamped natural", "Sprite by height", "Sprite by width"])
        \\    must(close(boxes[name].left, column.left), name);
        \\  // Tracks still size their own axis. Collapsed, they are natural again.
        \\  const track = size("Track natural", hasTracks ? 120 : 160, hasTracks ? 60 : 80), row = track.line, tall = boxes["Track by height"];
        \\  must(close(track.left, row.left) && close(track.top, row.top), "Track natural");
        \\  must(close(tall.height, 100), "Track by height");
        \\  if (hasTracks) must(close(tall.right, row.left + row.width) && tall.width > 200, "Track by height");
        \\  else size("Track by height", 200, 100);
        \\  // An ordinary row still centres its items across the line.
        \\  must(close(size("Row by width", 40, 20).top + 10, size("Row by height", 160, 80).top + 40), "Row by width");
        \\  return true;
        \\}
    , .{has_tracks});
    try hasColor(tab, "exactly('Sprite by height')", 80, 40, &.{ .{ 4, 4 }, .{ 40, 20 }, .{ 75, 35 } }, last_cell);
}

/// Magnified, fitted and downscaled cells of a sheet with a red and a blue half
/// keep every pixel, edges included, exactly their own color. Smoothed sampling
/// would blend the neighbour in, and so would a smaller copy of the sheet.
fn checkEdges(tab: *Tab) !void {
    for (edges) |edge| {
        const target = try std.fmt.allocPrint(tab.arena(), "exactly('{s}')", .{edge.name});
        try tab.is(try std.mem.concat(tab.arena(), u8, &.{ "css(one('image', ", target, "), 'image-rendering') === 'pixelated'" }), .{});
        for (0..40) |attempt| {
            const image = try shoot(tab, target, edge.width, edge.height);
            const backdrop = image.at(0, 0);
            const stray = for (0..edge.height) |y| {
                const is_cell = y >= edge.top and y < edge.bottom;
                for (0..edge.width) |x| {
                    const own = image.at(x, y);
                    // The bars show only the backdrop, untouched by either cell.
                    const is_clean = if (is_cell) std.meta.eql(own, edge.color) else std.meta.eql(own, backdrop) and !std.meta.eql(own, red) and !std.meta.eql(own, blue);
                    if (!is_clean) break;
                } else continue;
                break y;
            } else break;
            if (attempt == 39) return tab.fail("{s} has a wrong color in row {d}", .{ edge.name, stray });
            try tab.sleep(50);
        }
    }
}

fn exercise(browser: *cdp.Browser, origin: []const u8, is_live: bool, width: u32, height: u32) !void {
    const tab = try Tab.open(browser, .{ .has_scripts = is_live, .width = width, .height = height });
    defer tab.close();
    const has_tracks = width >= 700;
    const home = try std.mem.concat(tab.arena(), u8, &.{ origin, "/" });
    try tab.goto(home);
    try tab.until("one('main').textContent.includes('Media specimen')", .{});
    if (is_live) try tab.ready();
    try checkMedia(tab, origin);
    try checkSizing(tab, has_tracks);
    try checkEdges(tab);

    for ([_][2][]const u8{
        .{ "/_burin/components.css", "text/css" },
        .{ "/fonts/book.woff2", "font/woff2" },
        .{ "/fonts/display.woff2", "font/woff2" },
        .{ "/assets/sample.webp", "image/webp" },
        .{ "/assets/icons.webp", "image/webp" },
        .{ "/assets/pair.webp", "image/webp" },
        .{ "/assets/pair-large.webp", "image/webp" },
        .{ "/_burin/navigation-v1.js", "text/javascript" },
        .{ "/_burin/views.wasm", "application/wasm" },
    }, 0..) |asset, index| {
        if (index >= 7 and !is_live) break;
        const request = tab.lastRequest("GET", asset[0]) orelse return tab.fail("{s} was not requested", .{asset[0]});
        try tab.expect(std.mem.startsWith(u8, request.url, origin) and request.url.len == origin.len + asset[0].len, "asked for {s}", .{request.url});
        try tab.expect(request.status == 200 and std.mem.eql(u8, request.content_type, asset[1]), "{s} came with {d} as {s}", .{ asset[0], request.status, request.content_type });
    }

    const before = tab.requests.items.len;
    try tab.click("one(role('link', 'Detail'))");
    try tab.title("Detail");
    try tab.until("one('main').textContent.includes('Detail')", .{});
    try tab.waitLoaded();
    try tab.expect(tab.countDocuments("/gallery/detail.html") == @intFromBool(!is_live), "loaded in full: {}", .{is_live});
    try checkMedia(tab, origin);

    // Route-relative images must resolve against the incoming page even before
    // pushState. The overview already loaded its different sprite.webp, so
    // reusing the cached outgoing sprite shows the wrong color.
    for ([_]struct { []const u8, []const u8, usize, Rgb }{
        .{ "exactly('Route photo')", "/gallery/assets/photo.webp", 48, gallery_photo },
        .{ "exactly('Route sprite')", "/gallery/assets/sprite.webp", 32, gallery_sprite },
    }) |case| {
        const target, const path, const size, const color = case;
        try hasColor(tab, target, size, size, &.{.{ size / 2, size / 2 }}, color);
        const name = path[std.mem.findScalarLast(u8, path, '/').?..];
        var count: usize = 0;
        for (tab.requests.items[before..]) |request| if (std.mem.endsWith(u8, request.url, name)) {
            try tab.expect(std.mem.eql(u8, request.url[origin.len..], path), "asked for {s}", .{request.url});
            count += 1;
        };
        try tab.expect(count > 0, "{s} was not requested", .{path});
    }

    // The enhanced panel survives navigation while a hard load creates
    // a new panel whose relative URL belongs to the destination.
    const panel = "role('img', 'Panel photo', one('aside'))";
    try hasColor(tab, panel, 32, 32, &.{.{ 16, 16 }}, if (is_live) root_panel else gallery_panel);
    try tab.back();
    try tab.title("Media");
    try tab.until("one('main').textContent.includes('Media specimen')", .{});
    try checkMedia(tab, origin);
    try checkSizing(tab, has_tracks);
    // The overview has now been rendered again through the Wasm view.
    try checkEdges(tab);
    try hasColor(tab, panel, 32, 32, &.{.{ 16, 16 }}, root_panel);
    for (tab.requests.items) |request| {
        try tab.expect(request.failure.len == 0 and request.status < 400, "{s}: {d} {s}", .{ request.url, request.status, request.failure });
    }
    try tab.noErrors();
}

pub fn main(init: std.process.Init) !void {
    const args = try tabs.arguments(init, 2);
    var browser = try tabs.launch(init);
    defer browser.deinit();
    for (args, [_][]const u8{ "", "mounted/" }) |site, prefix| {
        const server = try cdp.serveFiles(init.gpa, init.io, try stage(init, site, prefix), &.{.{
            .name = "Content-Security-Policy",
            .value = "default-src 'self'; script-src 'self' 'wasm-unsafe-eval'; base-uri 'none'; form-action 'self'",
        }});
        defer server.deinit();
        const origin = try server.url(init.arena.allocator(), if (prefix.len > 0) "/mounted" else "");
        for ([_][2]u32{ .{ 1280, 800 }, .{ 390, 844 } }) |size| for ([_]bool{ false, true }) |is_live| {
            try exercise(&browser, origin, is_live, size[0], size[1]);
            std.debug.print("media at /{s}, {d}px wide {s} scripts passed\n", .{ prefix, size[0], if (is_live) "with" else "without" });
        };
    }
}
