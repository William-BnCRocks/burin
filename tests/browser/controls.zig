//! Head metadata, linked and lazy images, video, code, summaries, copy and toggle buttons.
//! Arguments: the site of tests/controls_site.zig at / and of tests/controls_routed_site.zig at ./.

const std = @import("std");
const loupe = @import("loupe");
const samples = @import("samples.zig");
const tabs = @import("tab.zig");
const Tab = tabs.Tab;

// Nothing inline: no script, handler or style attribute can run here.
const headers = [_]tabs.Header{
    .{ .name = "Content-Security-Policy", .value = "default-src 'none'; script-src 'self' 'wasm-unsafe-eval'; connect-src 'self'; style-src 'self'; img-src 'self'; media-src 'self'; font-src 'self'" },
};

fn svg(comptime width: []const u8, comptime height: []const u8) []const u8 {
    return "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"" ++ width ++ "\" height=\"" ++ height ++ "\"><rect width=\"100%\" height=\"100%\" fill=\"#165d53\"/></svg>";
}

fn media(comptime prefix: []const u8) [4]loupe.static_server.MemoryFile {
    return .{
        .{ .path = prefix ++ "media/icon.svg", .body = svg("16", "16") },
        .{ .path = prefix ++ "media/small.svg", .body = svg("160", "90") },
        .{ .path = prefix ++ "media/full.svg", .body = svg("1600", "900") },
        .{ .path = prefix ++ "media/late.svg", .body = svg("160", "90") },
    };
}

/// Records what reaches the clipboard, and never touches the real one.
const recorder =
    \\window.written = [];
    \\Object.defineProperty(navigator, "clipboard", { value: { writeText: async (text) => { written.push(text); } }, configurable: true });
;
/// Plain HTTP has no clipboard API. The older command copies the selection.
const without_api =
    \\Object.defineProperty(navigator, "clipboard", { value: undefined });
    \\window.selected = [];
    \\document.addEventListener("copy", (event) => { const el = document.activeElement; selected.push(el.value.slice(el.selectionStart, el.selectionEnd)); });
;
const refused =
    \\Object.defineProperty(navigator, "clipboard", { value: { writeText: () => Promise.reject(new DOMException("no", "NotAllowedError")) } });
    \\Document.prototype.execCommand = () => false;
;

fn head(tab: *Tab, url: []const u8) !void {
    try tab.goto(url);
    try styles(tab, url, "assets/site.css");
    try tab.is(
        \\(() => {
        \\  const meta = (name) => one(`head > meta[name="${name}"]`).content;
        \\  return meta("color-scheme") === "light dark" && meta("theme-color") === "#165d53" &&
        \\    new URL(one("head > link[rel=icon]").href).pathname === "/media/icon.svg";
        \\})()
    , .{});
    // One script and no Wasm, router or inline code.
    try tab.is("one('script').src.endsWith('/_burin/navigation-v1.js') && one('script').textContent === ''", .{});
    try tab.is("!all('*').some((el) => el.getAttributeNames().some((name) => name === 'style' && el.role !== 'status' || name.startsWith('on')))", .{});
    try tab.expect(tab.countRequests("GET", "views.wasm") == 0, "the buttons loaded Wasm", .{});
    try tab.click("role('link', 'Nested page')");
    try tab.title("Nested");
    try tab.expect(tab.countDocuments("/nested/page.html") == 1, "a link without the router opened no document", .{});
}

/// The page is styled from the address its site chose, and the font below the
/// same root loads although the stylesheet lies elsewhere.
fn styles(tab: *Tab, root: []const u8, sheet: []const u8) !void {
    try tab.is("(url) => same([...document.styleSheets].map((own) => own.href), [url]) && document.styleSheets[0].cssRules.length > 0", .{try std.mem.concat(tab.arena(), u8, &.{ root, sheet })});
    try tab.is("async () => { const faces = await document.fonts.load(\"16px Fixture\"); return faces.length === 1 && faces[0].status === 'loaded'; }", .{});
    const font = tab.lastRequest("GET", "fonts/fixture.woff2") orelse return tab.fail("the font was not requested", .{});
    try tab.expect(font.url.len == root.len + "fonts/fixture.woff2".len and std.mem.startsWith(u8, font.url, root), "asked for {s}", .{font.url});
}

fn pictures(tab: *Tab, url: []const u8) !void {
    try tab.goto(url);
    try tab.is(
        \\(() => {
        \\  const link = one(role("link", "Plan")), img = one("img", link);
        \\  const a = link.getBoundingClientRect(), b = img.getBoundingClientRect();
        \\  return link.pathname === "/media/full.svg" && link.target === "_blank" && link.rel === "noopener" &&
        \\    b.width === 160 && b.height === 90 && same([a.x, a.y, a.width, a.height], [b.x, b.y, b.width, b.height]);
        \\})()
    , .{});
    try tab.is(
        \\(() => {
        \\  const box = one("figure > a > svg").getBoundingClientRect();
        \\  return box.width === 64 && box.height === 36 && one("figure > a").pathname === "/media/full.svg";
        \\})()
    , .{});
    // The late image waits until the reader comes near it.
    try tab.is("one('img[loading]').alt === 'Late' && one('img[loading]').loading === 'lazy'", .{});
    try tab.expect(tab.countRequests("GET", "/media/late.svg") == 0, "a lazy image loaded at once", .{});
    try tab.run("() => one('img[loading]').scrollIntoView()", .{});
    try tab.until("one('img[loading]').complete && one('img[loading]').naturalWidth === 160", .{});
    try tab.expect(tab.countRequests("GET", "/media/late.svg") == 1, "a lazy image never loaded", .{});
    // A press on the picture follows the link. Stay in this tab to see where it goes.
    try tab.run("() => one(role('link', 'Plan')).removeAttribute('target')", .{});
    try tab.click("one('img[alt=Plan]')");
    try tab.until("location.pathname === '/media/full.svg'", .{});
}

fn videoAndCode(tab: *Tab, url: []const u8) !void {
    try tab.goto(url);
    try tab.is(
        \\(() => {
        \\  const video = one("video"), box = video.getBoundingClientRect();
        \\  return video.controls && video.preload === "metadata" && !video.autoplay && video.ariaLabel === 'Tour of the "site"' &&
        \\    video.getAttribute("src") === "/media/tour.mp4" && video.getAttribute("poster") === "/media/small.svg" &&
        \\    box.width === 320 && box.height === 180 && one("figcaption", video.parentElement).textContent === "Two <minutes>";
        \\})()
    , .{});
    try tab.is(
        \\(() => {
        \\  const pre = one("pre"), code = one("pre > code");
        \\  return code.textContent === '\n{\n  "html": "<b>&amp;</b>",\n  "line": "' + "x".repeat(600) + '"\n}' && code.children.length === 0 &&
        \\    css(pre, "overflow-x") === "auto" && css(pre, "white-space") === "pre" && css(code, "font-family").includes("monospace") &&
        \\    pre.computedRole === "region" && pre.computedName === "Response" &&
        \\    pre.scrollWidth > pre.clientWidth && pre.getBoundingClientRect().right <= innerWidth &&
        \\    document.documentElement.scrollWidth <= innerWidth;
        \\})()
    , .{});
    // The keyboard scrolls the region.
    try tab.pressOn("one('pre')", "ArrowRight");
    try tab.until("one('pre').scrollLeft > 0", .{});
}

const summary_sizes =
    \\all("summary").filter(shown).map((el) => el.getBoundingClientRect().height)
;

fn summaries(browser: *loupe.Browser, url: []const u8) !void {
    const tab = try Tab.open(browser, .{ .is_touch = true, .width = 390, .height = 780 });
    defer tab.close();
    try tab.goto(url);
    try tab.is("(() => { const sizes = " ++ summary_sizes ++ "; return sizes.length === 4 && sizes.every((height) => height >= 44); })()", .{});
    // The summary grew into the padding, so the closed box kept its 24px line,
    // 10px padding and 1px border.
    try tab.is("near(id(10).parentElement.getBoundingClientRect().height, 46, 0.01)", .{});
    // Without padding the summary itself is the target.
    try tab.is("one(exact('Bare')).parentElement.getBoundingClientRect().height === 44", .{});
    // The first and last pixel of the target both work.
    for ([_][]const u8{ "top + 1", "bottom - 1" }, [_]bool{ true, false }) |edge, is_open| {
        const code = try std.fmt.allocPrint(tab.arena(), "(() => {{ const el = id(10); el.scrollIntoView({{ block: 'center' }}); const {{ left, top, bottom }} = el.getBoundingClientRect(); return [left + 5, {s}]; }})()", .{edge});
        // Opening adds the gap below the summary, which is part of the target.
        const point = try tab.get([2]f64, code, .{});
        try tab.clickAt(point[0], point[1]);
        try tab.until("(open) => id(10).parentElement.open === open", .{is_open});
    }
    try tab.click("id(11)");
    try tab.until("shown(id(12))", .{});
    try tab.is("(" ++ summary_sizes ++ ").every((height) => height >= 44)", .{});
    // Nothing in an open disclosure sits on its summary.
    try tab.is("id(12).parentElement.getBoundingClientRect().top >= id(11).getBoundingClientRect().bottom", .{});
    try tab.noErrors();
}

fn copying(browser: *loupe.Browser, url: []const u8) !void {
    {
        const tab = try Tab.open(browser, .{ .script = tabs.fake_clock ++ ";\n" ++ recorder });
        defer tab.close();
        try tab.goto(url);
        try tab.click("id(1)");
        // Line endings and markup survive.
        try tab.until("same(written, ['one\\r\\n\"<two>\" & \\'three\\'\\n'])", .{});
        try tab.until("id(1).textContent === 'Copied' && one('[role=status]').textContent === 'Copied'", .{});
        try tab.is("focused(id(1))", .{});
        // A second press starts the two seconds again.
        try tab.run("skipTime(1500)", .{});
        try tab.is("id(1).textContent === 'Copied'", .{});
        try tab.pressOn("id(1)", "Enter");
        try tab.until("written.length === 2", .{});
        try tab.run("settled()", .{});
        try tab.run("skipTime(1000)", .{});
        try tab.is("id(1).textContent === 'Copied'", .{});
        try tab.run("skipTime(1000)", .{});
        try tab.until("id(1).textContent === 'Copy key' && one('[role=status]').textContent === ''", .{});
        // Without an active label only the text is copied.
        try tab.click("id(2)");
        try tab.until("written.at(-1) === 'plain'", .{});
        try tab.is("id(2).textContent === 'Copy plain'", .{});
        try tab.clickAnyway("id(3)");
        try tab.run("settled()", .{});
        try tab.is("written.length === 3 && id(3).disabled && id(3).textContent === 'Copy never'", .{});
        try tab.noErrors();
    }
    {
        const tab = try Tab.open(browser, .{ .script = without_api });
        defer tab.close();
        try tab.goto(url);
        try tab.click("id(1)");
        try tab.until("id(1).textContent === 'Copied'", .{});
        try tab.is("same(selected, ['one\\n\"<two>\" & \\'three\\'\\n']) && all('textarea').length === 0 && focused(id(1))", .{});
        try tab.until("id(1).textContent === 'Copy key'", .{});
        try tab.noErrors();
    }
    // A label must never claim a copy that failed.
    const tab = try Tab.open(browser, .{ .script = refused });
    defer tab.close();
    try tab.goto(url);
    try tab.click("id(1)");
    try tab.run("settled()", .{});
    try tab.is("id(1).textContent === 'Copy key' && all('textarea').length === 0 && all('[role=status]').length === 0", .{});
    try tab.noErrors();
}

fn toggling(tab: *Tab, url: []const u8) !void {
    try tab.goto(url);
    const closed = "id(4).ariaExpanded === 'false' && id(4).textContent === 'Show filters' && !id(10).parentElement.open";
    const open = "id(4).ariaExpanded === 'true' && id(4).textContent === 'Hide filters' && id(10).parentElement.open && shown(one(exact('Every filter')))";
    try tab.is(closed, .{});
    try tab.click("id(4)");
    try tab.until(open, .{});
    try tab.is("focused(id(4))", .{});
    try tab.click("id(4)");
    try tab.until(closed, .{});
    // The button follows the summary, and content that something replaces.
    try tab.click("id(10)");
    try tab.until(open, .{});
    try tab.run("() => { const old = id(10).parentElement, fresh = old.cloneNode(true); fresh.open = false; old.replaceWith(fresh); }", .{});
    try tab.until(closed, .{});
    try tab.run("() => { const old = id(4), fresh = old.cloneNode(true); old.replaceWith(fresh); }", .{});
    try tab.pressOn("id(4)", "Enter");
    try tab.until(open, .{});
    // Opening reaches through a closed disclosure. Closing one around it counts as closed.
    try tab.click("id(5)");
    try tab.until("id(5).ariaExpanded === 'true' && shown(one(exact('Innermost')))", .{});
    try tab.click("id(11)");
    try tab.until("id(5).ariaExpanded === 'false' && id(12).parentElement.open", .{});
    try tab.click("id(5)");
    try tab.until("id(5).ariaExpanded === 'true' && shown(one(exact('Innermost')))", .{});
    try tab.click("id(5)");
    try tab.until("id(5).ariaExpanded === 'false' && id(11).parentElement.open && !id(12).parentElement.open", .{});
}

const box_shown =
    \\(() => {
    \\  const el = one("[data-burin-box]"), box = el.getBoundingClientRect();
    \\  // Centered above the page, and opaque.
    \\  return shown(el) && near(box.left + box.width / 2, innerWidth / 2) && near(box.top + box.height / 2, innerHeight / 2) &&
    \\    box.width <= innerWidth - 32 && css(el, "background-image").startsWith("linear-gradient(rgb(") && css(el, "background-image").indexOf("rgba") < 0;
    \\})()
;
const box_gone = "!shown(one('[data-burin-box]')) && id(6).ariaExpanded === 'false'";

fn overlay(tab: *Tab, url: []const u8) !void {
    try tab.goto(url);
    try tab.is(box_gone, .{});
    try tab.click("id(6)");
    try tab.until(box_shown, .{});
    try tab.is("id(6).ariaExpanded === 'true' && focused('[data-burin-box]') && one(role('dialog', 'Settings')) === one('[data-burin-box]')", .{});
    // The page behind it cannot be pressed.
    try tab.is("(() => { const { x, y } = id(4).getBoundingClientRect(); return document.elementFromPoint(x + 5, y + 5) === id(20); })()", .{});
    try tab.press("Escape");
    try tab.until(box_gone, .{});
    try tab.is("focused(id(6))", .{});
    // A button inside closes it, and the keyboard returns to where it came from.
    try tab.click("id(6)");
    try tab.until(box_shown, .{});
    try tab.until("id(21).ariaExpanded === 'true'", .{});
    try tab.click("id(21)");
    try tab.until(box_gone, .{});
    try tab.is("focused(id(6))", .{});
    // So does a press outside. The link there must not open.
    try tab.click("id(6)");
    try tab.until(box_shown, .{});
    try tab.clickAnyway("role('link', 'Nested page')");
    try tab.until(box_gone, .{});
    try tab.is("location.pathname === '/'", .{});
    // Its summary opens it as well, and gets the keyboard back.
    try tab.click("id(20)");
    try tab.until(box_shown, .{});
    try tab.until("id(6).ariaExpanded === 'true'", .{});
    try tab.press("Escape");
    try tab.until(box_gone, .{});
    try tab.is("focused(id(20))", .{});
    // Escape with nothing open belongs to the page.
    try tab.run("() => { window.kept = null; addEventListener('keydown', (event) => { kept = !event.defaultPrevented; }); }", .{});
    try tab.press("Escape");
    try tab.is("window.kept === true", .{});
}

/// Escape reaches the overlay on show, and never one that this width hides.
fn hiddenOverlay(tab: *Tab, url: []const u8) !void {
    const narrow = "id(40).parentElement";
    const wide = "id(41).parentElement";
    try tab.setViewport(1000, 720, 1);
    try tab.goto(try std.mem.concat(tab.arena(), u8, &.{ url, "overlays.html" }));
    try tab.click("id(41)");
    try tab.until("shown(one(exact('Wide content')))", .{});
    try tab.setViewport(500, 720, 1);
    try tab.until("!shown(id(41)) && shown(id(40)) && " ++ wide ++ ".open", .{});
    try tab.click("id(40)");
    try tab.until("shown(one(exact('Narrow content')))", .{});
    try tab.press("Escape");
    try tab.until("!" ++ narrow ++ ".open", .{});
    try tab.is(wide ++ ".open && focused(id(40))", .{});
    // With only the hidden one open, the key belongs to the page.
    try tab.run("() => { window.kept = null; addEventListener('keydown', (event) => { kept = !event.defaultPrevented; }); }", .{});
    try tab.press("Escape");
    try tab.is("window.kept === true && " ++ wide ++ ".open", .{});
    // It closes once it shows again.
    try tab.setViewport(1000, 720, 1);
    try tab.until("shown(one(exact('Wide content')))", .{});
    try tab.press("Escape");
    try tab.until("!" ++ wide ++ ".open", .{});
    try tab.is("window.kept === false", .{});
}

fn withoutScripts(browser: *loupe.Browser, url: []const u8) !void {
    const tab = try Tab.open(browser, .{ .has_scripts = false });
    defer tab.close();
    try tab.goto(url);
    // A button that nothing answers does not show.
    try tab.is("all('[data-burin-copy], [data-burin-toggle]').length === 7 && !all('[data-burin-copy], [data-burin-toggle]').some(shown)", .{});
    try tab.click("id(10)");
    try tab.until("shown(one(exact('Every filter')))", .{});
    try tab.click("id(20)");
    try tab.until(box_shown, .{});
    try tab.clickAt(5, 5);
    try tab.until("!shown(one('[data-burin-box]'))", .{});
}

/// The client router renders the same nodes, here below a path of its own.
fn routed(browser: *loupe.Browser, origin: []const u8) !void {
    const tab = try Tab.open(browser, .{ .script = recorder });
    defer tab.close();
    // Its first page has no button, and still brings their script.
    try tab.goto(try std.fmt.allocPrint(tab.arena(), "{s}/plain.html", .{origin}));
    try tab.ready();
    try tab.is("all('script').length === 1 && !one('script').hasAttribute('data-burin-controls') && all('button').length === 0", .{});
    try styles(tab, try std.mem.concat(tab.arena(), u8, &.{ origin, "/" }), "assets/css/site.css");
    try tab.run("window.kept = true", .{});
    try tab.click("role('link', 'Nested page')");
    try tab.title("Nested");
    try tab.is("window.kept", .{});
    try tab.is(
        \\(origin) => same([one("video").getAttribute("src"), one("video").getAttribute("poster"), one("img").getAttribute("src"), one("a[data-burin-media]").getAttribute("href")],
        \\  ["tour.mp4", "small.svg", "small.svg", "full.svg"].map((name) => `${origin}/media/${name}`))
    , .{origin});
    // The button knows at once that its disclosure starts open.
    try tab.is("id(31).ariaExpanded === 'true' && id(31).textContent === 'Less'", .{});
    try tab.click("id(31)");
    try tab.until("id(31).ariaExpanded === 'false' && id(31).textContent === 'More' && !shown(one(exact('Nested notes')))", .{});
    try tab.click("id(30)");
    try tab.until("same(written, ['nested']) && id(30).textContent === 'Done'", .{});
    try tab.click("role('link', 'Controls page')");
    try tab.title("Controls");
    try tab.click("id(6)");
    try tab.until(box_shown, .{});
    try tab.press("Escape");
    try tab.until(box_gone, .{});
    try tab.is("window.kept", .{});
    try tab.noErrors();
}

/// The same directory below `prefix`.
fn stage(init: std.process.Init, path: []const u8, comptime prefix: []const u8, font: []const u8) ![]const loupe.static_server.MemoryFile {
    const arena = init.arena.allocator();
    var files: std.ArrayList(loupe.static_server.MemoryFile) = .empty;
    try files.appendSlice(arena, &media(prefix));
    try files.append(arena, .{ .path = prefix ++ "fonts/fixture.woff2", .body = font });
    var dir = try std.Io.Dir.cwd().openDir(init.io, path, .{ .iterate = true });
    defer dir.close(init.io);
    var walker = try dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(init.io)) |entry| {
        if (entry.kind != .file) continue;
        try files.append(arena, .{
            .path = try std.mem.concat(arena, u8, &.{ prefix, entry.path }),
            .body = try dir.readFileAlloc(init.io, entry.path, arena, .limited(16 << 20)),
        });
    }
    return files.items;
}

pub fn main(init: std.process.Init) !void {
    const args = try tabs.arguments(init, 2);
    const arena = init.arena.allocator();
    const font = try samples.woff2(arena, try samples.dejavu(init, &.{ "DejaVuSans.ttf", "DejaVuSerif.ttf", "DejaVuSansMono.ttf" }), 1);
    const server = try loupe.serveFiles(init.gpa, init.io, try stage(init, args[0], "", font), &headers);
    defer server.deinit();
    const url = try server.url(arena, "/");
    var browser = try tabs.launch(init);
    defer browser.deinit();
    inline for (.{ head, pictures, videoAndCode, toggling, overlay, hiddenOverlay }, .{ "head", "pictures", "video and code", "toggles", "overlay", "hidden overlay" }) |check, name| {
        const tab = try Tab.open(&browser, .{});
        defer tab.close();
        try check(tab, url);
        try tab.noErrors();
        std.debug.print("{s} passed\n", .{name});
    }
    inline for (.{ summaries, copying, withoutScripts }, .{ "summaries", "copying", "without scripts" }) |check, name| {
        try check(&browser, url);
        std.debug.print("{s} passed\n", .{name});
    }
    const mounted = try loupe.serveFiles(init.gpa, init.io, try stage(init, args[1], "mounted/", font), &headers);
    defer mounted.deinit();
    try routed(&browser, try mounted.url(arena, "/mounted"));
    std.debug.print("routed pages passed\n", .{});
}
