//! Scroll offsets that Back restores although late images and fonts clamp them.
//! Argument: the site of tests/navigation_images.zig, built with the base `/`.

const std = @import("std");
const loupe = @import("loupe");
const samples = @import("samples.zig");
const tabs = @import("tab.zig");
const Tab = tabs.Tab;

const policy = [_]tabs.Header{.{
    .name = "Content-Security-Policy",
    .value = "default-src 'self'; script-src 'self' 'wasm-unsafe-eval'; base-uri 'none'; form-action 'self'",
}};
const pane = "one('[data-burin-scroll=\"5\"]').scrollTop";
const text_pane = "one('[data-burin-scroll=\"6\"]').scrollTop";
const loaded = "[...document.images].every((el) => el.complete && el.naturalHeight)";
const target = "scrollY === 900 && " ++ pane ++ " === 700";
const text_target = "scrollY === 900 && " ++ text_pane ++ " === 700";
const text_clamped = "scrollY < 900 && " ++ text_pane ++ " < 700";
const fonts_loaded = "document.fonts.status === 'loaded' && [...document.fonts].every((face) => face.status !== 'loading')";
const long_query = "?" ++ @as([3000]u8, @splat('x'));

/// Pictures and fonts that the site leaves out, and what a test holds back.
const Files = struct {
    origin: []const u8,
    tall: []const u8,
    /// Short enough that a view without its tall image still fits the viewport.
    short: []const u8,
    font: []const u8,
};

const Visit = struct {
    files: *const Files,
    tab: *Tab,
    holds_images: bool = false,
    holds_fonts: bool = false,
    holds_wasm: bool = false,
    /// By default only the panel's image is short.
    pictures: enum { by_name, all_tall, all_short } = .by_name,

    fn open(self: *Visit, files: *const Files, browser: *loupe.Browser) !void {
        self.* = .{ .files = files, .tab = undefined };
        self.tab = try Tab.open(browser, .{ .width = 1024, .height = 720, .route = .of(self) });
    }

    /// Ends the test, which must have used up every request that it held.
    fn finish(self: *Visit) !void {
        try self.tab.expect(self.tab.held.items.len == 0, "{d} requests are still held", .{self.tab.held.items.len});
        try self.tab.noErrors();
    }

    pub fn route(self: *Visit, request: tabs.Request) !tabs.Action {
        const path = request.path();
        if (std.mem.eql(u8, path, "/external")) return .{ .respond = .{ .body = "<title>External</title>" } };
        if (std.mem.eql(u8, path, "/_burin/views.wasm")) return if (self.holds_wasm) .hold else .pass;
        if (std.mem.eql(u8, path, "/fonts/wide.woff2")) return if (self.holds_fonts) .hold else self.file(path);
        if (std.mem.startsWith(u8, path, "/assets/")) return if (self.holds_images) .hold else self.file(path);
        return .pass;
    }

    fn file(self: *Visit, path: []const u8) tabs.Action {
        if (std.mem.endsWith(u8, path, ".woff2")) return .{ .respond = .{ .content_type = "font/woff2", .body = self.files.font } };
        const is_tall = switch (self.pictures) {
            .by_name => !std.mem.endsWith(u8, path, "/aside.png"),
            .all_tall => true,
            .all_short => false,
        };
        return .{ .respond = .{ .content_type = "image/png", .body = if (is_tall) self.files.tall else self.files.short } };
    }

    fn release(self: *Visit, name: []const u8) !void {
        try self.tab.release(name, self.file(name));
    }

    /// Answers everything that is held, and holds no more.
    fn releaseAll(self: *Visit) !void {
        self.holds_images = false;
        self.holds_fonts = false;
        while (self.tab.held.items.len > 0) {
            const url = self.tab.held.items[0].url;
            try self.tab.release(url, self.file(url));
        }
    }

    fn holdImages(self: *Visit) !void {
        self.holds_images = true;
        // Otherwise the page would take the images from its own memory.
        try self.tab.command("Network.clearBrowserCache", struct {}{});
    }

    /// Opens a page of the site in full.
    fn start(self: *Visit, path: []const u8) !void {
        try self.tab.goto(try std.mem.concat(self.tab.arena(), u8, &.{ self.files.origin, path }));
        if (!std.mem.eql(u8, path, "/external")) try self.tab.ready();
    }

    /// Follows a link of the page without a mouse, so that no input is seen.
    fn follow(self: *Visit, title: []const u8) !void {
        try self.tab.run("(name) => one(role('link', name)).click()", .{title});
        try self.tab.title(title);
    }

    fn go(self: *Visit, by: i64, title: []const u8) !void {
        try self.tab.travel(by);
        try self.tab.title(title);
    }

    fn offsets(self: *Visit, y: f64, inner: f64) !void {
        try self.tab.is("(y, inner) => same([scrollY, " ++ pane ++ "], [y, inner])", .{ y, inner });
    }

    fn quiet(self: *Visit) !void {
        // Let any queued load handlers and scrolls run before asserting nothing moved.
        try self.tab.run("settled", .{});
    }

    fn scroll(self: *Visit) !void {
        try self.tab.until(loaded, .{});
        try self.tab.run("() => { scrollTo(0, 900); " ++ pane ++ " = 700; }", .{});
        try self.offsets(900, 700);
    }

    /// Goes Back to the overview, whose two images stay away.
    fn backClamped(self: *Visit) !void {
        try self.follow("Other");
        try self.tab.until("one('main img').complete", .{});
        try self.holdImages();
        try self.go(-1, "Overview");
        try self.tab.waitHeld(2);
        self.holds_images = false;
    }

    fn countSettled(self: *Visit) !void {
        try self.tab.run(
            \\() => {
            \\  if (window.finished === undefined) for (const type of ["load", "error"])
            \\    document.addEventListener(type, (event) => { if (event.target.localName === "img") finished++; }, true);
            \\  window.finished = 0;
            \\}
        , .{});
    }

    /// Input that the page sees, on a spot of the view that has no control.
    fn act(self: *Visit, kind: []const u8, gesture: union(enum) { wheel: f64, key: []const u8 }) !void {
        try self.tab.moveTo(400, 400);
        try self.tab.run("(kind) => { window.sawInput = false; addEventListener(kind, () => { sawInput = true; }, { once: true, capture: true }); }", .{kind});
        switch (gesture) {
            .wheel => |by| try self.tab.wheel(by),
            .key => |name| try self.tab.press(name),
        }
        try self.tab.until("sawInput", .{});
    }

    fn transition(self: *Visit, kind: []const u8) !void {
        try self.tab.run("(kind) => { dispatchEvent(new PageTransitionEvent(kind, { persisted: true })); }", .{kind});
    }

    /// The listeners that wait for late content, and only those: passive and capturing.
    fn following(self: *Visit) ![]const u8 {
        const arena = self.tab.arena();
        var found: std.ArrayList([]const u8) = .empty;
        for ([_]struct { []const u8, []const []const u8 }{
            .{ "document", &.{ "load", "error" } },
            .{ "window", &.{ "keydown", "pointerdown", "pointercancel", "wheel" } },
        }) |place| {
            const member = loupe.connection.member;
            const string = loupe.connection.string;
            const object = member(try self.tab.call(arena, "Runtime.evaluate", .{ .expression = place[0] }), "result");
            const listeners = member(try self.tab.call(arena, "DOMDebugger.getEventListeners", .{ .objectId = string(member(object, "objectId")) orelse return error.UnexpectedReply }), "listeners");
            for ((listeners orelse return error.UnexpectedReply).array.items) |listener| {
                if (!member(listener, "passive").?.bool or !member(listener, "useCapture").?.bool) continue;
                const kind = string(member(listener, "type")).?;
                for (place[1]) |own| {
                    if (std.mem.eql(u8, kind, own)) try found.append(arena, own);
                }
            }
        }
        std.mem.sort([]const u8, found.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);
        return std.mem.join(arena, " ", found.items);
    }

    fn isFollowing(self: *Visit, expected: []const u8) !void {
        const found = try self.following();
        try self.tab.expect(std.mem.eql(u8, found, expected), "it listens to {s}, and not {s}", .{ found, expected });
    }

    fn stoppedFollowing(self: *Visit) !void {
        for (0..500) |_| {
            if ((try self.following()).len == 0) return;
            try self.tab.sleep(10);
        }
        return self.tab.fail("it still listens to {s}", .{try self.following()});
    }
};

const all_listeners = "error keydown load pointercancel pointerdown wheel";
const input_listeners = "keydown pointercancel pointerdown wheel";

fn restores(visit: *Visit) !void {
    const tab = visit.tab;
    try visit.start("/");
    try visit.countSettled();

    // Back restores at once, clamped, then follows each region's own image.
    try visit.scroll();
    try visit.backClamped();
    try visit.offsets(0, 0);
    try visit.release("/assets/tall.png");
    try tab.until("scrollY === 900", .{});
    try visit.offsets(900, 0);
    try visit.release("/assets/pane.png");
    try tab.until(pane ++ " === 700", .{});
    try visit.offsets(900, 700);
}

fn readerWins(visit: *Visit) !void {
    const tab = visit.tab;
    try visit.start("/");
    // Reader input before the images arrive wins over the saved offsets.
    try visit.scroll();
    try visit.backClamped();
    try visit.act("wheel", .{ .wheel = 40 });
    try visit.countSettled();
    try visit.release("/assets/tall.png");
    try visit.release("/assets/pane.png");
    try tab.until("finished >= 2", .{});
    try visit.quiet();
    try visit.offsets(0, 0);

    // A newer route ignores the stale restoration, yet the history entry keeps
    // the intended offsets rather than the clamped ones.
    try visit.scroll();
    try visit.backClamped();
    try visit.holdImages();
    try visit.follow("Other");
    try tab.waitHeld(3);
    visit.holds_images = false;
    try visit.countSettled();
    for ([_][]const u8{ "/assets/tall.png", "/assets/pane.png", "/assets/other.png" }) |name| try visit.release(name);
    try tab.until("finished >= 1 && one('main img').complete", .{});
    try visit.quiet();
    try tab.is("scrollY === 0", .{});
    try visit.go(-1, "Overview");
    try tab.until(target, .{});
}

fn inputAtTheTop(visit: *Visit) !void {
    const tab = visit.tab;
    try visit.start("/");
    // Scrolling input at the clamped top drops the targets though nothing
    // moved. Leaving again saves where the reader is, so Back with the images
    // now cached does not revive the old offsets. Ctrl+Home scrolls as well.
    for (0..3) |index| {
        try visit.scroll();
        try visit.backClamped();
        try visit.offsets(0, 0);
        switch (index) {
            0 => try visit.act("wheel", .{ .wheel = -40 }),
            1 => try visit.act("keydown", .{ .key = "Home" }),
            else => try visit.act("keydown", .{ .key = "Control+Home" }),
        }
        try visit.countSettled();
        try visit.release("/assets/tall.png");
        try visit.release("/assets/pane.png");
        try tab.until("finished >= 2", .{});
        try visit.quiet();
        try visit.offsets(0, 0);
        try visit.follow("Other");
        try visit.go(-1, "Overview");
        try tab.until(loaded, .{});
        try visit.quiet();
        try visit.offsets(0, 0);
    }
}

fn otherInput(visit: *Visit) !void {
    const tab = visit.tab;
    try visit.start("/");
    // Other input only stops following. Leaving before anything moves, here by
    // a pointer activating a link, keeps the intended offsets for Back.
    try visit.scroll();
    try visit.backClamped();
    try tab.click("role('link', 'Other')");
    try tab.title("Other");
    try visit.release("/assets/tall.png");
    try visit.release("/assets/pane.png");
    try visit.go(-1, "Overview");
    try tab.until(target, .{});

    // Likewise for input that starts Back: the shortcut's keydown or the mouse
    // Back button. Untrusted copies stand in so the browser itself stays put.
    for ([_][]const u8{
        "() => { document.activeElement.dispatchEvent(new KeyboardEvent('keydown', { key: 'ArrowLeft', altKey: true, bubbles: true })); }",
        "() => { document.activeElement.dispatchEvent(new PointerEvent('pointerdown', { button: 3, buttons: 8, bubbles: true })); }",
    }) |event| {
        try visit.follow("Other");
        try visit.follow("Overview");
        try visit.scroll();
        try visit.backClamped();
        try tab.run(event, .{});
        try visit.go(-1, "Other");
        try visit.release("/assets/tall.png");
        try visit.release("/assets/pane.png");
        try visit.go(1, "Overview");
        try tab.until(target, .{});
    }

    // A failed image ends its own wait without blocking the other region.
    try visit.countSettled();
    try visit.backClamped();
    try visit.countSettled();
    try tab.release("/assets/tall.png", .abort);
    try visit.release("/assets/pane.png");
    try tab.until("finished >= 2", .{});
    try tab.until(pane ++ " === 700", .{});
    try visit.quiet();
    try visit.offsets(0, 700);
}

fn fullNavigation(visit: *Visit) !void {
    const tab = visit.tab;
    // Back from a full page loads the document again, yet its entry still
    // opts out of the browser's restoration after a Wasm visit.
    try visit.start("/");
    try visit.follow("Other");
    try visit.follow("Overview");
    try visit.scroll();
    try visit.start("/external");
    try visit.go(-1, "Overview");
    try tab.ready();
    try tab.until(target, .{});
}

fn panelImage(visit: *Visit) !void {
    const tab = visit.tab;
    // A full load fetches the persistent panel's image again. It sits below the
    // view, so until it loads the bottom of the page stays out of reach.
    try visit.start("/");
    try visit.follow("Other");
    try visit.follow("Overview");
    try tab.until(loaded, .{});
    const bottom = try tab.get(f64, "() => { scrollTo(0, 1e6); " ++ pane ++ " = 700; return scrollY; }", .{});
    try visit.start("/external");
    visit.holds_images = true;
    try visit.go(-1, "Overview");
    try tab.waitHeld(3);
    visit.holds_images = false;
    try tab.ready();
    try visit.release("/assets/tall.png");
    try visit.release("/assets/pane.png");
    try tab.until("all('main img').every((el) => el.complete && el.naturalHeight)", .{});
    try tab.until(pane ++ " === 700", .{});
    try visit.quiet();
    try tab.is("(bottom) => scrollY < bottom", .{bottom});
    try visit.release("/assets/aside.png");
    try tab.until("(bottom) => scrollY === bottom", .{bottom});
}

fn reloads(visit: *Visit) !void {
    const tab = visit.tab;
    // A reload drops the document but not the tab's history. Forward still
    // finds where the view left by popstate was, and in no other storage key.
    try visit.start("/other.html");
    try visit.follow("Overview");
    try visit.scroll();
    try visit.go(-1, "Other");
    const previous = try tab.get([]const u8, "String(history.state.burinEntry)", .{});
    try tab.run("sessionStorage.setItem('burin-history:' + location.origin + '/', '{invalid')", .{});
    try tab.reload();
    try tab.ready();
    try visit.go(1, "Overview");
    try tab.until(target, .{});
    try tab.is(
        \\(previous) => {
        \\  const keys = Object.keys(sessionStorage);
        \\  if (!same(keys, ["burin-history:" + location.origin + "/"])) throw Error(JSON.stringify(keys));
        \\  const ids = JSON.parse(sessionStorage.getItem(keys[0])).map(([id]) => String(id));
        \\  if (!same(ids, [String(history.state.burinEntry), previous])) throw Error(JSON.stringify(ids));
        \\  return true;
        \\}
    , .{previous});

    // Rapid Back and Forward while the images are still held keep the targets.
    try visit.holdImages();
    for (0..3) |_| {
        try visit.go(-1, "Other");
        try visit.go(1, "Overview");
    }
    try visit.offsets(0, 0);
    try visit.releaseAll();
    try tab.until(target, .{});
    try visit.stoppedFollowing();

    // Scrolling input cancels a restoration after reload, and the reader's
    // position is what Back and Forward keep from then on.
    try visit.go(-1, "Other");
    try tab.reload();
    try tab.ready();
    try visit.holdImages();
    try visit.go(1, "Overview");
    try tab.waitHeld(2);
    try visit.offsets(0, 0);
    try visit.act("wheel", .{ .wheel = -40 });
    try visit.stoppedFollowing();
    try visit.releaseAll();
    try tab.until(loaded, .{});
    try visit.quiet();
    try visit.offsets(0, 0);
    try visit.go(-1, "Other");
    try tab.reload();
    try tab.ready();
    try visit.go(1, "Overview");
    try tab.until(loaded, .{});
    try visit.quiet();
    try visit.offsets(0, 0);
}

fn fullStorage(visit: *Visit) !void {
    const tab = visit.tab;
    // Without room in storage, entries last only as long as the page.
    try visit.start("/other.html");
    try tab.run(
        \\() => {
        \\  let count = 0;
        \\  for (const size of [1 << 20, 1 << 10, 1]) try { for (;;) sessionStorage.setItem("fill" + count++, "x".repeat(size)); } catch {}
        \\}
    , .{});
    try visit.follow("Overview");
    try visit.scroll();
    try visit.go(-1, "Other");
    try visit.go(1, "Overview");
    try tab.until(target, .{});
    try visit.go(-1, "Other");
    try tab.reload();
    try tab.ready();
    try visit.go(1, "Overview");
    try tab.until(loaded, .{});
    try visit.quiet();
    try visit.offsets(0, 0);
    try tab.is("!Object.keys(sessionStorage).some((key) => key.startsWith('burin-history:'))", .{});
}

fn anchoredForward(visit: *Visit) !void {
    const tab = visit.tab;
    // Every image is tall here. The panel can make 900 reachable before the
    // main image loads, then scroll anchoring can shift the viewport again.
    visit.pictures = .all_tall;
    try visit.start("/");
    try visit.follow("Other");
    try visit.follow("Overview");
    try visit.scroll();
    try visit.go(-1, "Other");
    try tab.reload();
    try tab.ready();
    try visit.go(1, "Overview");
    try tab.ready();
    try tab.until(target, .{});
    try tab.until(loaded, .{});
    try visit.quiet();
    try visit.offsets(900, 700);
}

fn staticFallback(visit: *Visit) !void {
    const tab = visit.tab;
    // A route longer than the Wasm route buffer cannot render, so it stays a
    // static page. Back to it reloads that page, and hiding the view left must
    // neither save over the destination entry nor lose the view left.
    try visit.start("/other.html" ++ long_query);
    try tab.until(loaded, .{});
    try tab.run("scrollTo(0, 300)", .{});
    try visit.follow("Overview");
    try visit.scroll();
    const before = tab.countDocuments("");
    // The failed render leaves the outgoing title, so this is the reloaded page.
    try visit.go(-1, "Other");
    try tab.ready();
    try tab.expect(tab.countDocuments("") == before + 1 and tab.countDocuments("/other.html" ++ long_query) == 2, "{d} documents were loaded", .{tab.countDocuments("") - before});
    try tab.until(loaded ++ " && scrollY === 300", .{});
    try visit.quiet();
    try tab.is("scrollY === 300", .{});
    try visit.go(1, "Overview");
    try tab.ready();
    try tab.until(target, .{});
}

fn overlongLink(visit: *Visit) !void {
    const tab = visit.tab;
    // A link whose route overflows the Wasm buffer loads in full. Leaving while
    // images still clamp the view must save its targets, not the clamped offsets.
    try visit.start("/");
    try visit.scroll();
    try visit.follow("Other");
    try tab.until(loaded, .{});
    try visit.holdImages();
    try visit.go(-1, "Overview");
    try tab.waitHeld(2);
    visit.holds_images = false;
    try visit.offsets(0, 0);
    try tab.run(
        \\(query) => {
        \\  const link = Object.assign(document.createElement("a"), { href: "/other.html" + query, textContent: "Long" });
        \\  link.dataset.burinNav = "";
        \\  document.body.append(link);
        \\  link.click();
        \\}
    , .{long_query});
    try tab.title("Other");
    try tab.ready();
    // The old document has left.
    while (tab.held.items.len > 0) try tab.release("", .abort);
    try visit.go(-1, "Overview");
    try tab.ready();
    try tab.until(loaded ++ " && " ++ target, .{});
    try visit.quiet();
    try visit.offsets(900, 700);
}

const storage_key = "('burin-history:' + location.origin + '/')";
const stored_ids = "(JSON.parse(sessionStorage.getItem(" ++ storage_key ++ ")) ?? []).map(([id]) => String(id))";

fn staleStorage(visit: *Visit) !void {
    const tab = visit.tab;
    // A record left in storage by a failed write must not win over the newer
    // offsets the entry's own history state holds.
    try visit.start("/other.html");
    try visit.follow("Overview");
    try visit.scroll();
    try tab.reload();
    try tab.ready();
    try tab.until(loaded ++ " && " ++ target, .{});
    try visit.quiet();
    try tab.run("scrollTo(0, 500)", .{});
    try visit.follow("Other");
    try tab.run("() => { Storage.prototype.setItem = () => { throw new DOMException('denied', 'QuotaExceededError'); }; }", .{});
    try tab.reload();
    try tab.ready();
    try tab.is("same(JSON.parse(sessionStorage.getItem(" ++ storage_key ++ ")).map(([, state]) => state.viewport), [[0, 900]])", .{});
    try visit.go(-1, "Overview");
    try tab.until(loaded ++ " && scrollY === 500", .{});
    try visit.quiet();
    try visit.offsets(500, 700);
}

/// Leaves by full navigation, then comes Back to a load of the text page whose
/// font is held, and with it the panel's image if asked.
fn backWithoutFont(visit: *Visit, holds_images: bool) !void {
    const tab = visit.tab;
    try visit.start("/external");
    visit.holds_fonts = true;
    visit.holds_images = holds_images;
    try visit.go(-1, "Text");
    try tab.waitHeld(1 + @as(usize, @intFromBool(holds_images)));
    visit.holds_images = false;
    try tab.ready();
    try visit.quiet();
    try tab.is(text_clamped, .{});
}

fn fonts(visit: *Visit) !void {
    const tab = visit.tab;
    // The text page has no image of its own. Its web font alone makes the
    // saved offsets reachable, and only once it swaps in after layout.
    // Polling also waits for the font that makes these offsets reachable.
    const scroll_text = "(scrollTo(0, 900), " ++ text_pane ++ " = 700, " ++ text_target ++ ")";
    try visit.start("/");
    try visit.follow("Text");

    // With every image already complete, the font alone retries the offsets.
    try tab.until(scroll_text, .{});
    try backWithoutFont(visit, false);
    try visit.releaseAll();
    try tab.until(text_target, .{});
    try visit.stoppedFollowing();

    // An image finishing first leaves the font to finish the restoration.
    try backWithoutFont(visit, true);
    try visit.release("/assets/aside.png");
    try tab.until(loaded, .{});
    try visit.quiet();
    try tab.is(text_clamped, .{});
    try tab.expect((try visit.following()).len > 0, "it does not wait for the font", .{});
    try visit.releaseAll();
    try tab.until(text_target, .{});
    try visit.stoppedFollowing();

    // Scrolling input while the font loads drops the targets for good.
    try backWithoutFont(visit, false);
    try visit.act("wheel", .{ .wheel = -40 });
    try visit.stoppedFollowing();
    try visit.releaseAll();
    try tab.until(fonts_loaded, .{});
    try visit.quiet();
    try tab.is(text_clamped, .{});
    try visit.follow("Other");
    try visit.go(-1, "Text");
    try visit.quiet();
    try tab.is(text_clamped, .{});

    // The next navigation stops waiting, so the font cannot replay the
    // targets there, yet the entry left keeps them for Back.
    try tab.until(scroll_text, .{});
    try backWithoutFont(visit, false);
    try tab.expect((try visit.following()).len > 0, "it does not wait for the font", .{});
    try visit.follow("Other");
    try visit.stoppedFollowing();
    try visit.releaseAll();
    try tab.until(fonts_loaded ++ " && " ++ loaded, .{});
    try visit.quiet();
    try tab.is("scrollY === 0", .{});
    try visit.go(-1, "Text");
    try tab.until(text_target, .{});
}

fn fragments(visit: *Visit) !void {
    const tab = visit.tab;
    // Native fragment hops, #top included, stay the browser's own. Under manual
    // restoration Back and Forward still find each entry's viewport and pane.
    try visit.start("/other.html");
    try visit.follow("Overview");
    try visit.scroll();
    try tab.is(
        \\() => {
        \\  const link = Object.assign(document.createElement("a"), { href: "#top", textContent: "Top" });
        \\  link.dataset.burinNav = "";
        \\  document.body.append(link);
        \\  let isPrevented;
        \\  addEventListener("click", (event) => { isPrevented = event.defaultPrevented; }, { once: true });
        \\  link.click();
        \\  return isPrevented === false;
        \\}
    , .{});
    const home = try std.mem.concat(tab.arena(), u8, &.{ visit.files.origin, "/" });
    const top = try std.mem.concat(tab.arena(), u8, &.{ home, "#top" });
    try tab.address(top);
    try tab.until("scrollY === 0", .{});
    try tab.run("() => { " ++ pane ++ " = 300; }", .{});
    try tab.is("history.scrollRestoration === 'manual'", .{});
    for (0..2) |_| {
        try tab.travel(-1);
        try tab.address(home);
        try tab.until(target, .{});
        try tab.travel(1);
        try tab.address(top);
        try tab.until("scrollY === 0 && " ++ pane ++ " === 300", .{});
    }
}

/// Scrolls, and loads the page again without its Wasm.
fn reloadWithoutWasm(visit: *Visit) !void {
    const tab = visit.tab;
    try tab.run("() => { scrollTo(0, 900); " ++ pane ++ " = 700; }", .{});
    visit.holds_wasm = true;
    try tab.startReload();
    try tab.waitHeld(1);
    visit.holds_wasm = false;
    try tab.until(loaded, .{});
    try tab.expect((try visit.following()).len > 0, "it does not notice the reader", .{});
}

fn startup(visit: *Visit) !void {
    const tab = visit.tab;
    // The reader can scroll before the Wasm arrives. Startup restoration then
    // leaves each region touched, and the focus, alone and restores the rest.
    try visit.start("/other.html");
    try visit.follow("Overview");
    try visit.scroll();
    try tab.reload();
    try tab.ready();
    try tab.until(target, .{});
    for ([_]struct { []const u8, []const u8, f64 }{
        .{ pane, "scrollY === 900", 100 },
        .{ "scrollY", pane ++ " === 700", 250 },
    }) |case| {
        const region, const other, const below = case;
        try reloadWithoutWasm(visit);
        const x, const y = try tab.get([2]f64, "() => { const box = one('[data-burin-scroll=\"5\"]').getBoundingClientRect(); return [box.x, box.y]; }", .{});
        try tab.moveTo(x + 100, y + below);
        try tab.wheel(100);
        try tab.until(try std.mem.concat(tab.arena(), u8, &.{ region, " > 0" }), .{});
        var at: f64 = -1;
        while (true) {
            const now = try tab.get(f64, region, .{});
            if (now == at) break;
            at = now;
            try tab.sleep(50);
        }
        try tab.release("/_burin/views.wasm", .pass);
        try tab.ready();
        try tab.until(other, .{});
        try visit.quiet();
        try tab.is(try std.mem.concat(tab.arena(), u8, &.{ "(at) => ", region, " === at" }), .{at});
        try tab.is("document.activeElement === document.body", .{});
    }

    // A failed load drops the tracking listeners.
    try reloadWithoutWasm(visit);
    try tab.release("/_burin/views.wasm", .abort);
    try visit.stoppedFollowing();
    try tab.is("!one('main').hasAttribute('data-burin-ready')", .{});
}

fn forwardClamped(visit: *Visit) !void {
    try visit.go(-1, "Other");
    try visit.holdImages();
    try visit.go(1, "Overview");
    try visit.tab.waitHeld(2);
    visit.holds_images = false;
    try visit.offsets(0, 0);
}

fn lifecycle(visit: *Visit) !void {
    const tab = visit.tab;
    // The back/forward cache is off, so synthetic page transition events stand
    // in for hiding into it and showing from it, while other loads write storage.
    const entry = "String(history.state.burinEntry)";
    try visit.start("/other.html");
    try visit.follow("Overview");
    try visit.scroll();
    const overview = try tab.get([]const u8, entry, .{});
    try visit.go(-1, "Other");
    const other = try tab.get([]const u8, entry, .{});
    try visit.transition("pagehide");
    try tab.is("(id) => same(" ++ stored_ids ++ ", [id])", .{overview});

    // Older records from other loads come first, so this page's entry is among
    // the 50 kept. Records written while it is shown survive its next hide too,
    // and its own changes, the dropped entry included, land last.
    try tab.run("() => { const key = " ++ storage_key ++ ", older = Array.from({ length: 60 }, (_, i) => [`f${i}`, { viewport: [0, i], panes: [] }]);" ++
        " sessionStorage.setItem(key, JSON.stringify([...older, ...JSON.parse(sessionStorage.getItem(key))])); }", .{});
    try visit.transition("pageshow");
    try visit.go(1, "Overview");
    try tab.until(target, .{});
    try tab.run("() => { const key = " ++ storage_key ++ "; sessionStorage.setItem(key, JSON.stringify([...JSON.parse(sessionStorage.getItem(key)), ['late', { viewport: [0, 1], panes: [] }]])); }", .{});
    try visit.transition("pagehide");
    try tab.is("(other) => same(" ++ stored_ids ++ ", [...Array.from({ length: 48 }, (_, i) => `f${i + 12}`), 'late', other])", .{other});
    try tab.is("same(history.state.burin.viewport, [0, 900])", .{});
    try visit.transition("pageshow");

    // Showing the page again resumes the clamped targets with one set of listeners.
    try forwardClamped(visit);
    try visit.transition("pagehide");
    try visit.isFollowing(input_listeners);
    try visit.transition("pageshow");
    try visit.isFollowing(all_listeners);
    try visit.releaseAll();
    try tab.until(target, .{});
    try visit.stoppedFollowing();

    // Targets the reader dropped stay dropped.
    try forwardClamped(visit);
    try visit.act("wheel", .{ .wheel = -40 });
    try visit.stoppedFollowing();
    try visit.transition("pagehide");
    try visit.transition("pageshow");
    try visit.isFollowing("");
    try visit.releaseAll();
    try tab.until(loaded, .{});
    try visit.quiet();
    try visit.offsets(0, 0);
}

/// Goes Forward and Back again, leaving the overview at `y`, so that the page has something to write.
fn revisit(visit: *Visit, y: u32) !void {
    try visit.go(1, "Overview");
    try visit.tab.until(target, .{});
    try visit.tab.run("(y) => scrollTo(0, y)", .{y});
    try visit.go(-1, "Other");
}

fn storageFailures(visit: *Visit) !void {
    const tab = visit.tab;
    // Storage that cannot be read or written on one hide must keep what other
    // loads stored, and this page's changes must land once it works again.
    const existing = "[['e0', { viewport: [0, 120], panes: [], control: '1' }], ['e1', { viewport: [0, 340], panes: [], control: '2' }]]";
    const raw = "sessionStorage.getItem(" ++ storage_key ++ ")";
    try visit.start("/other.html");
    try visit.follow("Overview");
    try visit.scroll();
    const overview = try tab.get([]const u8, "String(history.state.burinEntry)", .{});
    try visit.go(-1, "Other");
    try visit.transition("pagehide");
    try visit.transition("pageshow");
    try tab.run("sessionStorage.setItem(" ++ storage_key ++ ", JSON.stringify(" ++ existing ++ "))", .{});
    try revisit(visit, 900);

    // A storage exception, even SyntaxError, says nothing about the stored JSON.
    for ([_][]const u8{ "SecurityError", "SyntaxError" }) |name| {
        try tab.run("(name) => { const key = " ++ storage_key ++
            \\;
            \\  const proto = Storage.prototype, { getItem, setItem, removeItem } = proto;
            \\  window.calls = { reads: 0, writes: 0 };
            \\  proto.getItem = function (own) {
            \\    if (this !== sessionStorage || own !== key) return getItem.call(this, own);
            \\    calls.reads++;
            \\    throw name === "SyntaxError" ? new SyntaxError("blocked") : new DOMException("blocked", name);
            \\  };
            \\  for (const [method, original] of [["setItem", setItem], ["removeItem", removeItem]]) proto[method] = function (own, ...args) {
            \\    if (this === sessionStorage && own === key) calls.writes++;
            \\    return original.call(this, own, ...args);
            \\  };
            \\  window.unpatch = () => { Object.assign(proto, { getItem, setItem, removeItem }); };
            \\}
        , .{name});
        try visit.transition("pagehide");
        try tab.run("unpatch()", .{});
        try tab.is("same(calls, { reads: 1, writes: 0 })", .{});
        try tab.is("same(JSON.parse(" ++ raw ++ "), " ++ existing ++ ")", .{});
        try visit.transition("pageshow");
    }
    try visit.transition("pagehide");
    try tab.is("same(JSON.parse(" ++ raw ++ ").slice(0, 2), " ++ existing ++ ")", .{});
    try tab.is("(id) => " ++ stored_ids ++ ".includes(id)", .{overview});
    try visit.transition("pageshow");

    // Failed writes, quota or not, neither evict the key nor shrink its records.
    try revisit(visit, 500);
    for ([_][]const u8{ "SecurityError", "QuotaExceededError" }) |name| {
        try tab.run("(name) => { window.before = " ++ raw ++
            \\;
            \\  const proto = Storage.prototype, { setItem, removeItem } = proto;
            \\  window.calls = { set: 0, remove: 0 };
            \\  proto.setItem = () => { calls.set++; throw new DOMException("denied", name); };
            \\  proto.removeItem = function (...args) { calls.remove++; return removeItem.apply(this, args); };
            \\  window.unpatch = () => { Object.assign(proto, { setItem, removeItem }); };
            \\}
        , .{name});
        try visit.transition("pagehide");
        try tab.run("unpatch()", .{});
        try tab.is("calls.set >= 1 && calls.remove === 0 && " ++ raw ++ " === before", .{});
        try visit.transition("pageshow");
    }

    // Once writes work again, the held changes land over the kept records.
    try visit.transition("pagehide");
    try tab.is("same(" ++ stored_ids ++ ".slice(0, 2), ['e0', 'e1'])", .{});
    try tab.is("(id) => same(JSON.parse(" ++ raw ++ ").find(([own]) => String(own) === id)?.[1].viewport, [0, 500])", .{overview});
}

fn startupFocus(visit: *Visit) !void {
    const tab = visit.tab;
    // The reader can focus and type into a field before the Wasm arrives.
    // Startup restoration under manual mode then leaves that focus alone.
    // Short images keep the page within the viewport.
    visit.pictures = .all_short;
    try visit.start("/other.html");
    try visit.follow("Overview");
    try visit.go(-1, "Other");
    visit.holds_wasm = true;
    try tab.startReload();
    try tab.waitHeld(1);
    visit.holds_wasm = false;
    try tab.is("history.scrollRestoration === 'manual'", .{});
    try tab.run(
        \\() => {
        \\  const input = Object.assign(document.createElement("input"), { id: "early" });
        \\  input.setAttribute("aria-label", "Early");
        \\  one("main").prepend(input);
        \\  input.focus({ preventScroll: true });
        \\}
    , .{});
    try tab.is("() => { const box = one('#early').getBoundingClientRect(); return box.top >= 0 && box.bottom <= innerHeight; }", .{});
    try tab.typeText("abc");
    try tab.is("scrollY === 0", .{});
    try tab.release("/_burin/views.wasm", .pass);
    try tab.ready();
    try visit.quiet();
    try tab.until("focused('#early')", .{});
    try tab.typeText("def");
    try tab.until("one('#early').value === 'abcdef'", .{});
    try tab.is("scrollY === 0", .{});
}

fn boundedDrops(visit: *Visit) !void {
    const tab = visit.tab;
    // Entries left by a link after Back and Forward are dropped from storage.
    // While writes fail those drops are held, and must stay bounded.
    try visit.start("/other.html");
    try visit.follow("Overview");
    try visit.follow("Other");
    try tab.run("() => { Storage.prototype.setItem = () => { throw new DOMException('full', 'QuotaExceededError'); }; }", .{});
    for (0..60) |_| {
        try visit.go(-1, "Overview");
        try visit.go(1, "Other");
        try visit.follow("Overview");
        try visit.follow("Other");
        try visit.transition("pagehide");
        try visit.transition("pageshow");
    }
    try tab.is("sessionStorage.getItem(" ++ storage_key ++ ") === null", .{});

    // Held drops are the only records with a version and nothing else.
    const member = loupe.connection.member;
    const string = loupe.connection.string;
    const arena = tab.arena();
    const maps = member(try tab.call(arena, "Runtime.evaluate", .{ .expression = "Map.prototype" }), "result");
    const found = member(try tab.call(arena, "Runtime.queryObjects", .{ .prototypeObjectId = string(member(maps, "objectId")).? }), "objects");
    const reply = try tab.call(arena, "Runtime.callFunctionOn", .{
        .objectId = string(member(found, "objectId")).?,
        .returnByValue = true,
        .functionDeclaration =
        \\function () {
        \\  const isDrop = (value) => value && typeof value === "object" && Object.keys(value).join() === "version";
        \\  return Math.max(0, ...this.map((map) => [...map.values()].filter(isDrop).length));
        \\}
        ,
    });
    const count = loupe.connection.integer(member(member(reply, "result"), "value")) orelse return error.UnexpectedReply;
    try tab.expect(count > 0 and count <= 50, "{d} drops are held", .{count});
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try tabs.arguments(init, 1);
    const server = try loupe.serveDir(init.gpa, init.io, args[0], &policy);
    defer server.deinit();
    const color: samples.Rgb = .{ 0x30, 0x64, 0xd8 };
    const files: Files = .{
        .origin = try server.url(arena, ""),
        .tall = try samples.png(arena, 400, 2400, color),
        .short = try samples.png(arena, 400, 8, color),
        // The same words wrap onto many more lines once this font swaps in.
        .font = try samples.woff2(arena, try samples.dejavu(init, &.{ "DejaVuSans.ttf", "DejaVuSerif.ttf", "DejaVuSansMono.ttf" }), 5),
    };
    var browser = try tabs.launch(init);
    defer browser.deinit();
    for ([_]struct { []const u8, *const fn (*Visit) anyerror!void }{
        .{ "delayed viewport and scroll region", restores },
        .{ "reader input and stale routes", readerWins },
        .{ "scrolling input at the clamped top", inputAtTheTop },
        .{ "other input and a failed image", otherInput },
        .{ "anchored Forward after reload", anchoredForward },
        .{ "full navigation", fullNavigation },
        .{ "delayed panel image", panelImage },
        .{ "reloads and rapid travel", reloads },
        .{ "full storage", fullStorage },
        .{ "static fallback", staticFallback },
        .{ "overlong link during delayed images", overlongLink },
        .{ "stale storage", staleStorage },
        .{ "delayed fonts", fonts },
        .{ "fragment hops", fragments },
        .{ "scrolling before startup", startup },
        .{ "page lifecycle", lifecycle },
        .{ "storage failures", storageFailures },
        .{ "focus before startup", startupFocus },
        .{ "bounded drops", boundedDrops },
    }) |check| {
        var visit: Visit = undefined;
        try visit.open(&files, &browser);
        defer visit.tab.close();
        errdefer std.debug.print("in {s}\n", .{check[0]});
        try check[1](&visit);
        try visit.finish();
        std.debug.print("{s} passed\n", .{check[0]});
    }
}
