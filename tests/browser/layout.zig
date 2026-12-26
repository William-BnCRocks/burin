//! Track layout, nested scroll regions and links of a portable site.
//! Arguments: the sites of examples/tracks.zig and tests/scroll_regions.zig, built with the base `./`.

const std = @import("std");
const loupe = @import("loupe");
const tabs = @import("tab.zig");
const Tab = tabs.Tab;

const Box = struct { left: f64, top: f64, width: f64, height: f64 };

/// The proof room below, at and above its breakpoint.
fn geometry(tab: *Tab, width: u32, height: u32) !void {
    try tab.setViewport(width, height, 1);
    const Room = struct { width: f64, height: f64, row: Box, children: [3]Box, nested: Box, inner: [2]Box };
    const room = try tab.get(Room,
        \\() => {
        \\  const row = one("main > .row"), children = [...row.children];
        \\  const box = (el) => { const { left, top, width, height } = el.getBoundingClientRect(); return { left, top, width, height }; };
        \\  for (const el of children) el.scrollTop = 0;
        \\  const nested = children[2].querySelector(".row"), root = document.documentElement;
        \\  return { width: root.scrollWidth, height: root.scrollHeight, row: box(row), children: children.map(box), nested: box(nested), inner: [...nested.children].map(box) };
        \\}
    , .{});
    errdefer std.debug.print("{d}x{d}: {any}\n", .{ width, height, room });
    const wide: f64 = @floatFromInt(width);
    const tall: f64 = @floatFromInt(height);
    const row = room.row;
    try tab.expect(room.width == wide and row.left == 0 and row.top == 0 and row.width == wide, "the row does not fill the page", .{});
    // Nested intrinsic + weighted tracks retain their own axis even when
    // the parent row collapses. Use measured text width to tolerate fonts.
    const label, const value = room.inner;
    try tab.expect(label.top == value.top and label.width > 0 and value.left == label.left + label.width + 10, "the nested tracks moved", .{});
    try tab.expect(near(value.left + value.width, room.nested.left + room.nested.width), "the nested value does not fill its track", .{});
    const rail, const proofs, const detail = room.children;
    if (width < 700) {
        try tab.expect(room.height > tall, "the page does not scroll", .{});
        for (room.children) |child| try tab.expect(child.left == 0 and child.width == wide, "a collapsed track is not as wide as the page", .{});
        try tab.expect(proofs.top == rail.top + rail.height + 10 and detail.top == proofs.top + proofs.height + 10, "the collapsed tracks are not stacked", .{});
        return tab.is("all('main > .row > .column').every((el) => el.scrollHeight <= el.clientHeight + 1)", .{});
    }
    try tab.expect(room.height == tall and row.height == tall, "the row is not as high as the page", .{});
    for (room.children) |child| try tab.expect(child.top == 0 and child.height == tall, "a track is not as high as the page", .{});
    try tab.expect(rail.left == 0 and rail.width == 180 and proofs.left == 190, "the fixed track moved", .{});
    // Two 10px gaps, fixed rail and 12px padding per side in each flexible track.
    const expected = @min(480, @max(220, 24 + (wide - 180 - 20 - 48) / 3));
    try tab.expect(near(proofs.width, expected), "the weighted track should have {d}", .{expected});
    try tab.expect(near(detail.left, proofs.left + proofs.width + 10) and near(detail.left + detail.width, wide), "the last track does not fill the rest", .{});
    if (height <= 900) try tab.is(
        \\() => {
        \\  const els = all("main > .row > .column"), positions = () => [scrollY, ...els.map((el) => el.scrollTop)];
        \\  els[1].scrollTop = 103;
        \\  const first = positions();
        \\  els[2].scrollTop = 211;
        \\  return same([first, positions()], [[0, 0, 103, 0], [0, 0, 103, 211]]);
        \\}
    , .{});
}

fn near(a: f64, b: f64) bool {
    return @abs(a - b) < 1;
}

const offsets = "all('[data-burin-scroll]').map((el) => [el.dataset.burinScroll, el.scrollLeft, el.scrollTop])";
const placed = "[['auto-0-2', 0, 72], ['23', 0, 31], ['37', 0, 55], ['42', 173, 0], ['9', 0, 123]]";
const is_placed = "same(" ++ offsets ++ ", " ++ placed ++ ")";
const last_pane = "all('[data-burin-scroll]').at(-1)";

fn nestedRegions(browser: *loupe.Browser, site: *tabs.Site, is_live: bool) !void {
    const tab = try Tab.open(browser, .{ .has_scripts = is_live, .route = .of(site) });
    defer tab.close();
    try tab.goto(site.origin);
    // Portable links become absolute only once the Wasm router is ready.
    if (is_live) try tab.until("document.querySelector('a').getAttribute('href').startsWith('http')", .{});
    try tab.is(
        \\() => {
        \\  const els = all("[data-burin-scroll]");
        \\  if (els.length !== 5) return false;
        \\  els[0].scrollTop = 72;
        \\  els[1].scrollTop = 31;
        \\  els[2].scrollTop = 55;
        \\  els[3].scrollLeft = 173;
        \\  els[4].scrollTop = 123;
        \\  return
    ++ " " ++ is_placed ++ ";\n}", .{});
    try tab.setViewport(1024, 768, 1);
    try tab.is(is_placed, .{});
    if (!is_live) {
        try tab.focus(last_pane);
        try tab.press("PageDown");
        try tab.until(last_pane ++ ".scrollTop > 123", .{});
        try tab.is("same(" ++ offsets ++ ".slice(0, 4), " ++ placed ++ ".slice(0, 4))", .{});
        try tab.click("'a'");
        return tab.until("location.pathname === '/detail.html'", .{});
    }

    // An island mounted in the inner scroller stays under browser clipping.
    // This is test instrumentation; the app is authored entirely in Zig.
    try tab.run(
        \\async () => {
        \\  const { BurinDomHost, BurinWebGL2Island } = await import("/burin_dom.mjs");
        \\  const root = one('[data-burin-scroll="37"]');
        \\  const canvas = document.createElement("canvas");
        \\  canvas.dataset.nodeId = canvas.dataset.burinIslandId = "700";
        \\  canvas.style.cssText = "width:100%;height:80px;flex:none";
        \\  root.insertBefore(canvas, root.querySelector(":scope > p"));
        \\  const host = new BurinDomHost({ root });
        \\  const island = new BurinWebGL2Island(canvas);
        \\  island.drawInstances(canvas.clientWidth, 80, new Uint8Array(), [0, 1, 0, 1]);
        \\  const pixel = new Uint8Array(4);
        \\  island.gl.readPixels(0, 0, 1, 1, island.gl.RGBA, island.gl.UNSIGNED_BYTE, pixel);
        \\  if (host.islands.get(700) !== canvas || pixel[1] !== 255) throw Error("missing island");
        \\  window.releaseTestSurface = () => { island.destroy(); host.destroy(); canvas.remove(); };
        \\}
    , .{});
    try tab.setViewport(1110, 768, 1);
    try tab.until("one('canvas').width === Math.round(one('canvas').getBoundingClientRect().width)", .{});
    try tab.run(
        \\() => {
        \\  const canvas = one("canvas"), region = canvas.parentElement, clip = region.getBoundingClientRect();
        \\  region.scrollTop += canvas.getBoundingClientRect().top - clip.top + 20;
        \\  const rect = canvas.getBoundingClientRect();
        \\  if (rect.top >= clip.top || rect.bottom <= clip.top) throw Error("expected partial clipping");
        \\  if (document.elementFromPoint(rect.left + 5, clip.top + 8) !== canvas) throw Error("visible pixels lost");
        \\  if (document.elementFromPoint(rect.left + 5, clip.top - 8) === canvas) throw Error("canvas outside clip");
        \\  window.releaseTestSurface();
        \\  region.scrollTop = 55;
        \\}
    , .{});
    try tab.is(is_placed, .{});
    try tab.run("() => { window.sameDocument = true; const link = document.querySelector('a'); link.focus({ preventScroll: true }); link.click(); }", .{});
    try tab.until("location.pathname === '/detail.html' && document.title === 'Detail'", .{});
    try tab.run("() => { const el = one('[data-burin-scroll=\"61\"]'); el.focus(); el.scrollTop = 201; }", .{});
    try tab.back();
    try tab.title("Regions");
    try tab.is("window.sameDocument && document.activeElement.dataset.burinId === '1'", .{});
    try tab.is(is_placed, .{});
    try tab.forward();
    try tab.title("Detail");
    try tab.is("same(" ++ offsets ++ ", [['61', 0, 201]]) && document.activeElement.dataset.burinScroll === '61'", .{});
    try tab.back();
    try tab.title("Regions");
    try tab.setViewport(390, 800, 1);
    try tab.is("document.documentElement.scrollWidth === 390", .{});
    try tab.noErrors();
}

/// Home links rendered by Wasm work on a host without directory indexes.
fn portableHome(browser: *loupe.Browser, directory: []const u8, init: std.process.Init) !void {
    var site: tabs.Site = try .init(init, directory);
    defer site.deinit();
    site.origin = "http://localhost/site/";
    site.has_no_index = true;
    const tab = try Tab.open(browser, .{ .route = .of(&site) });
    defer tab.close();
    try tab.goto("http://localhost/site/index.html");
    try tab.ready();
    try tab.click("role('link', 'Inspect')");
    try tab.address("http://localhost/site/detail.html");
    try tab.title("Detail");
    try tab.expect(tab.countRequests("GET", "/detail.html") == 0, "expected a view rendered by Wasm", .{});
    for ([_][2][]const u8{ .{ "All regions", "http://localhost/site/index.html" }, .{ "More regions", "http://localhost/site/index.html?page=2" } }) |case| {
        const name, const target = case;
        try tab.is("(name, target) => one(role('link', name)).getAttribute('href') === target", .{ name, target });
        const other = try Tab.open(browser, .{ .route = .of(&site) });
        defer other.close();
        try other.goto(target);
        try other.title("Regions");
        try other.address(target);
        try other.expect(std.mem.eql(u8, other.requests.items[0].url, target), "asked for {s}", .{other.requests.items[0].url});
        try other.noErrors();
    }
    tab.requests.clearRetainingCapacity();
    try tab.click("role('link', 'More regions')");
    try tab.address("http://localhost/site/index.html?page=2");
    try tab.title("Regions");
    try tab.expect(tab.requests.items.len == 0, "the page was requested", .{});
    try tab.noErrors();
}

pub fn main(init: std.process.Init) !void {
    const args = try tabs.arguments(init, 2);
    const proofs = try std.Io.Dir.cwd().realPathFileAlloc(init.io, args[0], init.arena.allocator());
    var browser = try tabs.launch(init);
    defer browser.deinit();

    const tab = try Tab.open(&browser, .{ .has_scripts = false });
    defer tab.close();
    try tab.goto(try std.fmt.allocPrint(tab.arena(), "file://{s}/index.html", .{proofs}));
    for ([_][2]u32{ .{ 390, 844 }, .{ 699, 720 }, .{ 700, 720 }, .{ 1024, 768 }, .{ 1280, 900 }, .{ 1920, 1080 }, .{ 2560, 1440 }, .{ 3840, 2160 }, .{ 390, 844 } }) |size| {
        try geometry(tab, size[0], size[1]);
        std.debug.print("proof room at {d}x{d} passed\n", .{ size[0], size[1] });
    }
    var regions: tabs.Site = try .init(init, args[1]);
    defer regions.deinit();
    regions.extra = &.{.{ "burin_dom.mjs", "hosts/web/burin_dom.mjs" }};
    for ([_]bool{ false, true }) |is_live| try nestedRegions(&browser, &regions, is_live);
    std.debug.print("nested scroll regions passed\n", .{});
    try portableHome(&browser, args[1], init);
    std.debug.print("portable home links passed\n", .{});
}
