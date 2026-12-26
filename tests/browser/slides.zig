//! The generated Pocket atlas with and without the Wasm router.
//! Arguments: the site of examples/slides.zig, built with the base `./`.

const std = @import("std");
const loupe = @import("loupe");
const tabs = @import("tab.zig");
const Tab = tabs.Tab;

const names = [_][]const u8{ "Estonia", "Austria", "Lithuania" };
const clock = "'[data-burin-layer=clock]'";

/// Reads the painted stripes, text and pseudo-elements together, including fades,
/// and gives the boxes once slide `index` is the only one that shows.
const frame_boxes =
    \\(index, names) => {
    \\  const [flags, titles, controls] = one('[data-burin-layer=clock]').children;
    \\  const dots = all('span', controls);
    \\  const box = (el) => { const { x, y, width, height } = el.getBoundingClientRect(); return [x, y, width, height]; };
    \\  // Hidden layers also leave the tab order. Report them below zero.
    \\  const opacity = (el) => el.checkVisibility({ visibilityProperty: true }) ? +css(el, "opacity") : -1 - css(el, "opacity");
    \\  const lit = dots.map((el) => opacity(el) > 0 && parseFloat(css(el, "width", "::before")) > 0 ? Math.round(css(el, "opacity", "::before") * 100) / 100 : -1);
    \\  const layers = [...flags.children, ...titles.children];
    \\  const active = [0, 1, 2].map((i) => i === index ? 1 : -1);
    \\  if (!same([...flags.children].map(opacity), active) || !same([...titles.children].map(opacity), active)) return null;
    \\  if (!same(lit, active.map((on) => on > 0 ? 1 : 0.28))) return null;
    \\  const must = (ok, what) => { if (!ok) throw Error(what); };
    \\  must(same([...titles.children].map((el) => el.textContent.split(" ")[0]), names), "names");
    \\  must(same([...flags.children].map((el) => css(el.firstElementChild, "background-color")),
    \\    ["rgb(0, 114, 206)", "rgb(237, 41, 57)", "rgb(255, 184, 28)"]), "colors");
    \\  const boxes = [...layers, ...dots].map(box);
    \\  must(boxes.slice(0, 3).every((one) => same(one, boxes[0])) && boxes.slice(3, 6).every((one) => same(one, boxes[3])), "layers move: " + JSON.stringify(boxes));
    \\  must(document.documentElement.scrollWidth <= innerWidth && boxes[0][3] >= 216, "overflow");
    \\  must(boxes.every(([x, , w, h]) => x >= 0 && w > 0 && w <= innerWidth - x && h > 0), "outside: " + JSON.stringify(boxes));
    \\  must(boxes[0][1] + boxes[0][3] <= boxes[3][1] && boxes[3][1] < boxes[6][1], "order: " + JSON.stringify(boxes));
    \\  return boxes;
    \\}
;

const Boxes = []const [4]f64;

fn frame(tab: *Tab, index: usize, expected: ?Boxes) !Boxes {
    try tab.until(frame_boxes, .{ index, names });
    const boxes = try tab.get(Boxes, frame_boxes, .{ index, names });
    if (expected) |own| for (own, boxes) |a, b| try tab.expect(std.meta.eql(a, b), "slide {d} moved: {any} {any}", .{ index, a, b });
    return boxes;
}

fn radio(tab: *Tab, name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(tab.arena(), "role('radio', '{s}', one({s}))", .{ name, clock });
}

/// Moves the running clock close to its next step, so that it takes it by itself.
fn seek(tab: *Tab) ![]const u8 {
    return tab.get([]const u8,
        \\() => {
        \\  const [cycle] = one('[data-burin-layer=clock]').getAnimations();
        \\  if (cycle.playState !== "running") throw Error(cycle.playState);
        \\  cycle.currentTime = cycle.effect.getTiming().duration / 3 - 150;
        \\  return cycle.animationName;
        \\}
    , .{});
}

fn standalone(browser: *loupe.Browser, root: []const u8, width: u32) !void {
    const tab = try Tab.open(browser, .{ .has_scripts = false, .reduced_motion = true, .width = width, .height = 844 });
    defer tab.close();
    const still = "one('[data-burin-layer=clock]').getAnimations({ subtree: true }).length === 0";
    try tab.goto(try std.fmt.allocPrint(tab.arena(), "file://{s}/index.html", .{root}));
    try tab.is("['images', 'captions', 'dots'].every((name) => all(`[data-burin-layer=${name}]`, one('[data-burin-layer=clock]')).length === 1)", .{});
    try tab.is("all(\"a[href^='#'], [id^=burin-]\").length === 0", .{});
    const bounds = try frame(tab, 0, null);
    try tab.is(still, .{});
    for ([_]usize{ 1, 2, 0 }) |index| {
        try tab.click(try radio(tab, names[index]));
        _ = try frame(tab, index, bounds);
        try tab.is(still, .{});
    }

    // Let the real clock cross a step itself, without sleeping for an interval.
    try tab.setReducedMotion(false);
    _ = try seek(tab);
    _ = try frame(tab, 1, bounds);

    // Choosing Austria restarts the timeline there. After it advances on its
    // own, choosing Austria again restarts it through the other radio bank.
    const dot = "all('[data-burin-layer=clock] [data-burin-layer=dots]>span')[1]";
    try tab.click(dot);
    _ = try frame(tab, 1, bounds);
    const chosen = try seek(tab);
    _ = try frame(tab, 2, bounds);
    try tab.until(try std.fmt.allocPrint(tab.arena(), "one({s}).checked", .{try radio(tab, names[1])}), .{});
    try tab.click(dot);
    _ = try frame(tab, 1, bounds);
    try tab.is("(chosen) => { const [cycle] = one('[data-burin-layer=clock]').getAnimations(); return cycle.animationName !== chosen && cycle.currentTime < 3000; }", .{chosen});
    _ = try seek(tab);
    _ = try frame(tab, 2, bounds);

    try tab.setReducedMotion(true);
    try tab.reload();
    const on = "(name) => { const el = one('[data-burin-layer=clock] input:focus-visible'); return el.computedName === name && css(el.parentElement.parentElement, 'outline-style') !== 'none'; }";
    try tab.press("Tab");
    try tab.until(on, .{names[0]});
    try tab.press("ArrowRight");
    _ = try frame(tab, 1, bounds);
    try tab.until(on, .{names[1]});
    try tab.press("ArrowLeft");
    _ = try frame(tab, 0, bounds);
    try tab.press("Tab");
    try tab.until("focused(role('link', 'Study tip'))", .{});
}

fn linked(browser: *loupe.Browser, site: *tabs.Site, width: u32) !void {
    const tab = try Tab.open(browser, .{ .width = width, .height = 844, .route = .of(site) });
    defer tab.close();
    const tip = "role('link', 'Study tip')";
    try tab.goto(site.origin);
    try tab.ready();
    try tab.until("(() => { const box = one(role('link', 'Study tip')).getBoundingClientRect(); return box.height > 0 && box.bottom > 0 && box.top < innerHeight; })()", .{});
    try tab.run("window.original = [document, ...document.querySelectorAll('main, main *')], 0", .{});
    const bounds = try frame(tab, 0, null);
    for ([_]usize{ 1, 2, 0 }) |index| {
        try tab.click(try radio(tab, names[index]));
        _ = try frame(tab, index, bounds);
    }
    try tab.address(site.origin);

    // A preview host pins a step: no animation, the step and its radio.
    for ([_][2]usize{ .{ 2, 1 }, .{ 1, 0 }, .{ 0, 1 } }) |pin| {
        const index, const bank = pin;
        try tab.run(
            \\(step, value) => {
            \\  const el = one('[data-burin-layer=clock]');
            \\  el.style.animation = "none";
            \\  el.style.setProperty("--burin-step", step);
            \\  one(`input[name=burin-slide][value="${value}"]`, el).checked = true;
            \\}
        , .{ index, 2 * index + bank });
        try tab.is("!one('[data-burin-layer=clock]').getAnimations({ subtree: true }).some((a) => a instanceof CSSAnimation)", .{});
        _ = try frame(tab, index, bounds);
        try tab.focus(tip);
        try tab.press("Shift+Tab");
        try tab.until(try std.fmt.allocPrint(tab.arena(), "(() => {{ const el = one({s}); return el.checked && focused(el); }})()", .{try radio(tab, names[index])}), .{});
        try tab.press("Tab");
        try tab.until("focused(role('link', 'Study tip'))", .{});
    }
    try tab.address(site.origin);
    try tab.is("original.every((node) => node.isConnected)", .{});
    try tab.expect(tab.countDocuments("") == 1, "{d} documents were loaded", .{tab.countDocuments("")});
    try tab.until("shown(one(role('link', 'Study tip')))", .{});
    try tab.noErrors();
}

pub fn main(init: std.process.Init) !void {
    const args = try tabs.arguments(init, 1);
    const root = try std.Io.Dir.cwd().realPathFileAlloc(init.io, args[0], init.arena.allocator());
    var site: tabs.Site = try .init(init, args[0]);
    defer site.deinit();
    var browser = try tabs.launch(init);
    defer browser.deinit();
    for ([_]u32{ 390, 768, 1440 }) |width| {
        try linked(&browser, &site, width);
        try standalone(&browser, root, width);
        std.debug.print("slides at {d}px passed\n", .{width});
    }
}
