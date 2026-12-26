//! Embedded pages, fullscreen and pointer lock.
//! Argument: the site of examples/surface.zig. It needs the full browser: a
//! headless shell has no window that could fill the screen.

const std = @import("std");
const loupe = @import("loupe");
const tabs = @import("tab.zig");
const Tab = tabs.Tab;

const headers = [_]tabs.Header{
    .{ .name = "Cross-Origin-Opener-Policy", .value = "same-origin" },
    .{ .name = "Cross-Origin-Embedder-Policy", .value = "require-corp" },
    .{ .name = "Content-Security-Policy", .value = "default-src 'self'; script-src 'self' 'wasm-unsafe-eval'; frame-ancestors 'self'" },
};

// The embedded page stands in for a game: two canvases, keys and movement.
const signal_page =
    \\<!doctype html><title>Signal</title><link rel="stylesheet" href="/signal.css">
    \\<canvas id="small" width="50" height="40"></canvas><canvas id="big" width="300" height="200"></canvas>
    \\<script src="/signal.js"></script>
;
const signal_style = "body{margin:0}canvas{display:block}";
const signal_script =
    \\var keys = [], moves = 0;
    \\addEventListener("keydown", event => keys.push(event.code));
    \\addEventListener("mousemove", event => { if (document.pointerLockElement) moves += Math.abs(event.movementX); });
;

const loaded = "document.querySelector('iframe').contentDocument?.querySelector('#big') && frame().keys";
const fullscreen_button = "all('[data-burin-action=fullscreen]')[0]";
const lock_button = "'[data-burin-action=pointer_lock]'";

const Stand = struct {
    browser: *loupe.Browser,
    server: *loupe.Server,

    fn url(self: Stand, tab: *Tab, path: []const u8) ![]const u8 {
        return self.server.url(tab.arena(), path);
    }

    fn console(self: Stand, tab: *Tab, path: []const u8) !void {
        try tab.goto(try self.url(tab, path));
        try tab.until(loaded, .{});
    }

    fn requested(self: Stand, tab: *Tab, part: []const u8) !bool {
        for (try self.server.requests(tab.arena())) |request| if (std.mem.find(u8, request.target, part) != null) return true;
        return false;
    }
};

fn forwarding(stand: Stand, tab: *Tab) !void {
    stand.server.clearRequests();
    try tab.goto(try stand.url(tab, "/"));
    // The router hands the page over, so its own document and script load.
    try tab.ready();
    try tab.expect(try stand.requested(tab, "/_burin/views.wasm") and !try stand.requested(tab, "surface"), "a plain page loads the embed's files", .{});
    try tab.is("!document.documentElement.outerHTML.includes('surface')", .{});
    try tab.run("window.kept = true", .{});
    try tab.click("role('link', 'Console')");
    try tab.until("location.pathname + location.search === '/console.html?band=7&note=a%20b'", .{});
    try tab.until(loaded, .{});
    try tab.is("window.kept === undefined", .{});
    try tab.expect(try stand.requested(tab, "/_burin/surface-v1.js") and stand.server.requestCount("/signal.html?band=7&note=a%20b") > 0, "the query was not forwarded", .{});

    try stand.console(tab, "/console.html?band=7#dial");
    try tab.is("frame().location.pathname + frame().location.search + frame().location.hash === '/signal.html?band=7#dial'", .{});
    try tab.is("frame().crossOriginIsolated", .{});
    const before = try tab.get(usize, "history.length", .{});
    try tab.run("() => { frame().kept = true; location.hash = 'room'; }", .{});
    try tab.until("frame().location.hash === '#room'", .{});
    try tab.run("() => { history.back(); }", .{});
    try tab.until("frame().location.hash === '#dial'", .{});
    try tab.run("() => { location.hash = ''; }", .{});
    try tab.until("frame().location.hash === ''", .{});
    try tab.is("(before) => frame().kept && history.length === before + 1", .{before});
    // Leaving for a plain page works through the router again.
    try tab.ready();
    try tab.run("window.kept = true", .{});
    try tab.click("role('link', 'All stations')");
    try tab.until("location.pathname + location.search === '/?from=console' && norm(one(role('heading')).textContent) === 'Station'", .{});
    // The router did not open the plain page if this is gone.
    try tab.is("window.kept", .{});
}

/// The embedded page has the keyboard.
fn typed(tab: *Tab, key: []const u8, code: []const u8) !void {
    try tab.press(key);
    try tab.until("(code) => frame().keys.at(-1) === code", .{code});
}

const fills =
    \\() => {
    \\  const surface = one("[data-burin-surface]"), box = surface.querySelector("iframe").getBoundingClientRect();
    \\  return document.fullscreenElement === surface && box.x === 0 && box.y === 0 && box.width === innerWidth && box.height === innerHeight;
    \\}
;
// Every point of the old bar and the corners belongs to the embedded page.
const is_clear =
    \\() => [[5, 5], [innerWidth / 2, 20], [innerWidth / 2, 45], [innerWidth - 5, 5], [innerWidth / 2, innerHeight - 5]]
    \\  .every(([x, y]) => document.elementFromPoint(x, y)?.localName === "iframe")
;
const is_filled = "(() => { const el = all('[data-burin-action=fullscreen]')[0]; return el.getAttribute('aria-pressed') === 'true' && el.textContent === 'Exit full screen'; })()";
const is_normal = "(() => { const el = all('[data-burin-action=fullscreen]')[0]; return el.getAttribute('aria-pressed') === 'false' && norm(el.textContent) === 'Full screen'; })()";

fn leave(tab: *Tab) !void {
    try tab.run("() => { document.exitFullscreen(); }", .{});
    try tab.until("!document.fullscreenElement", .{});
}

fn fullscreen(stand: Stand, tab: *Tab) !void {
    try stand.console(tab, "/console.html");
    try typed(tab, "w", "KeyW"); // Focused without a click.
    try tab.until(is_normal, .{});
    // The browser handles a real Escape before the page and injected keys never
    // reach it. Leaving by script sends the page the same change event.
    for ([_]bool{ true, false }) |has_patience| {
        try tab.click(fullscreen_button);
        const start = std.Io.Timestamp.now(tab.io, .awake);
        try tab.until(fills, .{});
        try tab.until("norm(one('[data-burin-exit]').textContent) === 'Press Esc to exit fullscreen'", .{});
        try tab.is("one('[data-burin-exit]').localName === 'div' && css('[data-burin-exit]', 'pointer-events') === 'none'", .{});
        try tab.until(is_filled, .{});
        try typed(tab, "a", "KeyA");
        // The hint fades by itself and leaves nothing over the embedded page.
        if (has_patience) {
            try tab.untilWithin(6_000, "all('[data-burin-exit]').length === 0", .{});
            const ms = start.durationTo(.now(tab.io, .awake)).toMilliseconds();
            try tab.expect(ms > 2_500 and ms < 5_000, "the hint lasted {d} ms", .{ms});
            try tab.is(is_clear, .{});
            try tab.is("all('[data-burin-surface] > *').length === 2", .{}); // The frame and its noscript.
        }
        try leave(tab);
        try tab.until("all('[data-burin-exit]').length === 0", .{});
        try tab.until("(() => { const el = one(role('link', 'All stations')), box = el.getBoundingClientRect(); return shown(el) && document.elementFromPoint(box.x + 5, box.y + 5) === el; })()", .{});
        try tab.until(is_normal, .{});
        if (has_patience) try typed(tab, "d", "KeyD") else try typed(tab, "s", "KeyS");
    }
}

/// The embedded page fills the screen itself, without the outer button.
fn ownFullscreen(stand: Stand, tab: *Tab) !void {
    try stand.console(tab, "/console-twice.html");
    try tab.run("() => { frame().document.querySelector('#big').onclick = (event) => { event.target.requestFullscreen(); }; }", .{});
    for ([_][2][]const u8{ .{ "w", "KeyW" }, .{ "a", "KeyA" } }) |key| {
        try tab.click("frame().document.querySelector('#big')");
        try tab.until("document.fullscreenElement?.localName === 'iframe'", .{});
        try tab.until(is_filled, .{});
        try tab.is("all('[data-burin-exit]').length === 0", .{});
        // The outer button leaves instead of asking again.
        try tab.run("() => all('[data-burin-action=fullscreen]')[0].click()", .{});
        try tab.until("!document.fullscreenElement", .{});
        try tab.until(is_normal, .{});
        try typed(tab, key[0], key[1]);
    }
    try tab.click("role('button', 'Wide view')");
    try tab.until("norm(one('[data-burin-exit]').textContent) === 'Esc leaves the wide view'", .{});
    try leave(tab);
}

const is_locked = "(() => { const el = one('[data-burin-action=pointer_lock]'); return el.getAttribute('aria-pressed') === 'true' && norm(el.textContent) === 'Mouse locked'; })()";
const is_unlocked = "(() => { const el = one('[data-burin-action=pointer_lock]'); return el.getAttribute('aria-pressed') === 'false' && norm(el.textContent) === 'Lock mouse'; })()";
const unlock = "() => frame().document.exitPointerLock()";

/// Chrome refuses a new lock for about a second after a release.
fn lock(tab: *Tab, target: []const u8, expected: []const u8) !void {
    for (0..12) |_| {
        try tab.click(target);
        for (0..20) |_| {
            if (try tab.holds("frame().document.pointerLockElement?.id", .{}))
                return tab.is("(expected) => frame().document.pointerLockElement.id === expected", .{expected});
            try tab.sleep(20);
        }
        try tab.until(is_unlocked, .{});
    }
    return tab.fail("the lock never started", .{});
}

fn pointerLock(stand: Stand, tab: *Tab) !void {
    try stand.console(tab, "/console.html");
    try tab.until(is_unlocked, .{});
    try lock(tab, lock_button, "big"); // The largest canvas.
    try tab.until(is_locked, .{});
    try tab.moveTo(300, 300);
    try tab.moveTo(340, 300);
    try tab.until("frame().moves > 0", .{});
    try typed(tab, "w", "KeyW");
    // The embedded page releases it, then takes another target itself.
    try tab.run(unlock, .{});
    try tab.until(is_unlocked, .{});
    try tab.run("() => { const el = frame().document.querySelector('#small'); el.onclick = () => { el.requestPointerLock().catch(() => {}); }; }", .{});
    try lock(tab, "frame().document.querySelector('#small')", "small");
    try tab.until(is_locked, .{});
    try tab.run(unlock, .{});
    try tab.until(is_unlocked, .{});
    try lock(tab, lock_button, "small"); // The page's own target.
    try tab.until(is_locked, .{});
    // A reload drops the lock and brings a new document to follow.
    try tab.run("() => { frame().stale = true; frame().location.reload(); }", .{});
    try tab.until("!frame().stale && frame().document.readyState === 'complete' && frame().keys", .{});
    try tab.until(is_unlocked, .{});
    try lock(tab, lock_button, "big");
    try tab.until(is_locked, .{});
    try tab.run(unlock, .{});
    try tab.until(is_unlocked, .{});
    // Refusals: a rejected promise, and an older browser that only sends an event.
    for ([_][]const u8{
        "() => { frame().HTMLElement.prototype.requestPointerLock = () => Promise.reject(Error()); }",
        "() => { const view = frame(); view.HTMLElement.prototype.requestPointerLock = () => { view.document.dispatchEvent(new view.Event('pointerlockerror')); }; }",
        "() => { frame().HTMLElement.prototype.requestPointerLock = () => { throw Error(); }; }",
    }) |refusal| {
        try tab.run(refusal, .{});
        try tab.click(lock_button);
        try tab.until(is_unlocked, .{});
    }
}

fn disabled(stand: Stand, tab: *Tab) !void {
    try stand.console(tab, "/chart.html?band=7");
    try tab.is("frame().location.pathname + frame().location.search === '/signal.html'", .{});
    const button = "role('button', 'Lock mouse')";
    try tab.until("(() => { const el = one(role('button', 'Lock mouse')); return shown(el) && !enabled(el) && css(el, 'opacity') < 1; })()", .{});
    try tab.clickAnyway(button);
    // With `focus = false` the embed must not take the keyboard.
    try tab.is("!frame().document.pointerLockElement && document.activeElement === document.body", .{});
    try tab.is("one('iframe').getAttribute('allow') === \"fullscreen 'none'; microphone 'none'; gamepad 'none'; autoplay 'none'\"", .{});
    try tab.is("!frame().document.fullscreenEnabled", .{});
}

fn touch(stand: Stand) !void {
    const tab = try Tab.open(stand.browser, .{ .is_touch = true, .width = 390, .height = 780 });
    defer tab.close();
    try stand.console(tab, "/console.html");
    if (try tab.holds("matchMedia('(any-pointer: fine)').matches", .{}))
        std.debug.print("skipped the hidden lock button: this browser reports a fine pointer on a touch device\n", .{})
    else
        try tab.is("!shown(one('[data-burin-action=pointer_lock]'))", .{});
    try tab.tap(fullscreen_button);
    try tab.until("document.fullscreenElement", .{});
    try tab.tap("role('button', 'Exit fullscreen')");
    try tab.until("!document.fullscreenElement", .{});
    try tab.until("shown(one(role('link', 'All stations')))", .{});
    try tab.noErrors();
}

fn fallback(stand: Stand) !void {
    // Without support a button never appears.
    {
        const tab = try Tab.open(stand.browser, .{ .script =
            \\delete Element.prototype.requestPointerLock;
            \\Object.defineProperty(Document.prototype, "fullscreenEnabled", { get: () => false });
        });
        defer tab.close();
        try stand.console(tab, "/console.html");
        try tab.until("all('[data-burin-action]').length === 2 && !all('[data-burin-action]').some(shown)", .{});
        try tab.noErrors();
    }
    const tab = try Tab.open(stand.browser, .{ .has_scripts = false });
    defer tab.close();
    try tab.goto(try stand.url(tab, "/console.html"));
    try tab.is("!all('[data-burin-action]').some(shown)", .{});
    try tab.click("role('link', 'Signal room')");
    try tab.until("location.pathname === '/signal.html'", .{});
}

/// The console page with a second button for the same embed, which has its own hint.
fn twice(arena: std.mem.Allocator, page: []const u8) ![]const u8 {
    const start = std.mem.find(u8, page, "<button") orelse return error.MissingButton;
    const end = (std.mem.findPos(u8, page, start, "</button>") orelse return error.MissingButton) + "</button>".len;
    const renamed = try std.mem.replaceOwned(u8, arena, page[start..end], "Full screen", "Wide view");
    const second = try std.mem.replaceOwned(u8, arena, renamed, "Press Esc to exit fullscreen", "Esc leaves the wide view");
    return std.mem.concat(arena, u8, &.{ page[0..end], second, page[end..] });
}

pub fn main(init: std.process.Init) !void {
    const args = try tabs.arguments(init, 1);
    const arena = init.arena.allocator();
    var dir = try std.Io.Dir.cwd().openDir(init.io, args[0], .{});
    defer dir.close(init.io);
    const page = try dir.readFileAlloc(init.io, "console.html", arena, .unlimited);
    const server = try loupe.Server.start(init.gpa, init.io, .{ .dir = dir, .headers = &headers, .files = &.{
        .{ .path = "signal.html", .body = signal_page },
        .{ .path = "signal.css", .body = signal_style },
        .{ .path = "signal.js", .body = signal_script },
        .{ .path = "console-twice.html", .body = try twice(arena, page) },
    } });
    defer server.deinit();
    var browser = try tabs.launch(init);
    defer browser.deinit();
    const stand: Stand = .{ .browser = &browser, .server = server };
    inline for (.{ forwarding, fullscreen, ownFullscreen, pointerLock, disabled }, .{ "forwarding", "fullscreen", "own fullscreen", "pointer lock", "disabled" }) |check, name| {
        const tab = try Tab.open(&browser, .{});
        defer tab.close();
        try check(stand, tab);
        try tab.noErrors();
        std.debug.print("{s} passed\n", .{name});
    }
    try touch(stand);
    std.debug.print("touch passed\n", .{});
    try fallback(stand);
    std.debug.print("fallback passed\n", .{});
}
