//! The generated mail demo: Wasm navigation, its HTML fallback, forms and drafts.
//! Arguments: the site of examples/navigation.zig, and tests/components_probe.c
//! linked with the same app, which prints the controls through the C ABI.

const std = @import("std");
const loupe = @import("loupe");
const tabs = @import("tab.zig");
const Tab = tabs.Tab;

const policy = [_]tabs.Header{.{
    .name = "Content-Security-Policy",
    .value = "default-src 'self'; script-src 'self' 'wasm-unsafe-eval'; base-uri 'none'; form-action 'self'",
}};
const draft = "'textarea[name=body]'";
const send_button = "'[value=send]'";
const draft_button = "'[value=draft]'";

/// The file server has no form handler, so the test answers posts itself.
const Mail = struct {
    /// Answered as if the network had dropped it.
    missing: []const u8 = "",
    posts: enum { redirect, hold, abort } = .redirect,
    dropped: usize = 0,
    location: [64]u8 = undefined,
    headers: [2]tabs.Header = undefined,

    pub fn route(self: *Mail, request: tabs.Request) !tabs.Action {
        const path = request.path();
        if (self.missing.len > 0 and std.mem.eql(u8, path, self.missing)) return .abort;
        if (!std.mem.eql(u8, request.method, "POST")) return .pass;
        if (!std.mem.eql(u8, path, "/messages")) return .not_found;
        switch (self.posts) {
            .hold => return .hold,
            .abort => {
                self.dropped += 1;
                return .abort;
            },
            .redirect => {
                const intent = for ([_][]const u8{ "send", "draft" }) |name| {
                    var field: [16]u8 = undefined;
                    if (std.mem.endsWith(u8, request.body, try std.mem.print(&field, "&intent={s}", .{name}))) break name;
                } else return .{ .respond = .{ .status = 400 } };
                self.headers = .{ .{ .name = "Location", .value = try std.mem.print(&self.location, "/sent.html?intent={s}", .{intent}) }, policy[0] };
                return .{ .respond = .{ .status = 303, .headers = &self.headers } };
            },
        }
    }
};

const unavailable: tabs.Action = .{ .respond = .{ .status = 503, .body = "Unavailable" } };

const Stand = struct {
    init: std.process.Init,
    browser: *loupe.Browser,
    origin: []const u8,
    probe: []const u8,

    fn url(self: Stand, tab: *Tab, path: []const u8) ![]const u8 {
        return std.mem.concat(tab.arena(), u8, &.{ self.origin, path });
    }

    /// The text and computed styles on the page are those of the linked native library.
    fn compareNative(self: Stand, tab: *Tab, action: ?[]const u8) !void {
        // Without scripts the page is a new document, whose styles come later.
        try tab.waitLoaded();
        const native = try std.process.run(tab.arena(), self.init.io, .{ .argv = if (action) |own| &.{ self.probe, own } else &.{self.probe} });
        try tab.expect(native.term == .exited and native.term.exited == 0, "the probe failed: {s}", .{native.stderr});
        const lines = try tab.get([]const u8,
            \\() => {
            \\  const color = (value) => {
            \\    const parts = value.match(/[.0-9]+/g).map(Number);
            \\    return [...parts.slice(0, 3), Math.round(255 * (parts[3] ?? 1))].map((x) => x.toString(16).padStart(2, "0")).join("");
            \\  };
            \\  return all("b,main,h1,h2,p,small,[data-burin-id]", one(".burin")).map((el) => {
            \\    if (el.matches("main")) return ["page", document.title, location.pathname];
            \\    if (!el.dataset.burinId) return ["text", el.textContent];
            \\    const style = getComputedStyle(el);
            \\    return ["control", el.dataset.burinId, el.labels?.[0]?.firstChild.textContent ?? el.textContent, color(style.color),
            \\      color(style.backgroundColor), parseFloat(style.fontSize), style.fontWeight, parseFloat(style.borderRadius), parseFloat(style.borderTopWidth)];
            \\  }).map((fields) => fields.join("\t") + "\n").join("");
            \\}
        , .{});
        try tab.expect(std.mem.eql(u8, native.stdout, lines), "the page has\n{s}\nand the library\n{s}", .{ lines, native.stdout });
    }
};

const Mode = enum { enabled, disabled, missing, no_wasm };

fn exercise(stand: Stand, mode: Mode, width: u32) !void {
    var mail: Mail = .{ .missing = switch (mode) {
        .enabled, .disabled => "",
        .missing => "/_burin/navigation-v1.js",
        .no_wasm => "/_burin/views.wasm",
    } };
    const tab = try Tab.open(stand.browser, .{ .has_scripts = mode != .disabled, .width = width, .route = .of(&mail) });
    defer tab.close();
    const is_live = mode == .enabled;
    const message = "Blue & gold + 5%\nNext line — 東京";
    const has_message = "(text) => one('textarea[name=body]').value === text";
    try tab.goto(try stand.url(tab, "/"));
    try tab.is("document.documentElement.scrollWidth <= innerWidth", .{});
    try tab.until("css('[value=send]', 'background-color') === 'rgb(20, 63, 63)' && css('[value=send]', 'border-top-left-radius') === '14px'", .{});
    try tab.until("css('[value=draft]', 'background-color') === 'rgb(255, 255, 255)'", .{});
    try tab.until("one('main').textContent.includes('Inbox')", .{});
    if (is_live) {
        try tab.ready();
        try tab.setOffline(true);
    }
    try stand.compareNative(tab, null);
    try tab.fill(draft, message);
    try tab.click("role('link', 'Sent')");
    try tab.title("Sent");
    try tab.until("one('main').textContent.includes('Sent')", .{});
    try stand.compareNative(tab, "2");
    if (is_live) {
        try tab.until("focused('main')", .{});
        try tab.until(has_message, .{message});
    }
    try tab.back();
    try tab.title("Inbox");
    try tab.forward();
    try tab.title("Sent");
    if (is_live) {
        try tab.until(has_message, .{message});
        try tab.expect(tab.countRequests("GET", "/sent.html") == 0, "the page was requested", .{});
        try tab.setOffline(false);
    }
    try tab.fill(draft, "");
    try tab.click(send_button);
    try tab.until("focused('textarea[name=body]')", .{});
    try tab.expect(tab.countRequests("POST", "") == 0, "an empty message was sent", .{});
    for ([_][3][]const u8{ .{ "draft", draft_button, "" }, .{ "send", send_button, message } }) |case| {
        const intent, const button, const typed = case;
        try tab.fill(draft, typed);
        try tab.click(button);
        try tab.address(try stand.url(tab, try std.mem.concat(tab.arena(), u8, &.{ "/sent.html?intent=", intent })));
        try tab.waitLoaded();
        if (is_live) try tab.until("focused('main')", .{});
        const post = tab.lastRequest("POST", "/messages") orelse return tab.fail("nothing was sent", .{});
        try tab.expect(post.is_document != is_live, "sent as a document: {}", .{post.is_document});
        try tabs.expectFields(tab, post.body, &.{ .{ "body", try std.mem.replaceOwned(u8, tab.arena(), typed, "\n", "\r\n") }, .{ "intent", intent } });
    }
    try tab.back();
    try tab.address(try stand.url(tab, "/sent.html?intent=draft"));
    try tab.title("Sent");
    try tab.click("role('link', 'Account')");
    try tab.title("Account");
    try tab.expect(tab.countDocuments("/account.html") > 0, "the account page was not loaded in full", .{});
    try tab.expect(tab.countRequests("POST", "") == 2, "{d} posts", .{tab.countRequests("POST", "")});
    try tab.noErrors();
}

const could_not_confirm = "one(role('alert')).textContent.includes('Could not confirm')";

fn exerciseEdges(stand: Stand) !void {
    var mail: Mail = .{};
    const tab = try Tab.open(stand.browser, .{ .width = 390, .height = 360, .route = .of(&mail) });
    defer tab.close();
    const keep = "one('textarea[name=body]').value === 'keep this draft'";
    const home = try stand.url(tab, "/");
    try tab.goto(home);
    try tab.ready();
    // Keep the focused link at the top while scrolling down with the keyboard.
    try tab.focus("role('link', 'Sent')");
    try tab.run("scrollTo(0, 120)", .{});
    try tab.press("Enter");
    try tab.title("Sent");
    const length = try tab.get(usize, "history.length", .{});
    try tab.click("role('link', 'Sent')");
    try tab.is("(length) => history.length === length", .{length});
    try tab.back();
    try tab.title("Inbox");
    try tab.until("scrollY === 120", .{});

    // Exercise the browser's form encoder and GET query replacement offline.
    try tab.setOffline(true);
    try tab.run(
        \\() => one("aside").insertAdjacentHTML("beforeend",
        \\  '<form data-burin-nav method="get" action="/sent.html?discard=1">' +
        \\  '<input name="q" value="road &amp; rail"><button name="sort" value="date">Find</button></form>')
    , .{});
    try tab.click("role('button', 'Find')");
    try tab.address(try stand.url(tab, "/sent.html?q=road+%26+rail&sort=date"));
    try tab.until("one('main').textContent.includes('Sent')", .{});
    try tab.expect(tab.countDocuments("") == 1, "{d} documents were loaded", .{tab.countDocuments("")});
    try tab.setOffline(false);

    // Keep the response pending while Back changes the view under the compose dock.
    mail.posts = .hold;
    try tab.fill(draft, "keep this draft");
    try tab.click(draft_button);
    try tab.waitHeld(1);
    try tab.back();
    try tab.title("Inbox");
    try tab.expect(tab.held.items.len == 1, "{d} posts are pending", .{tab.held.items.len});
    try tab.release("/messages", unavailable);
    try tab.until(could_not_confirm, .{});
    try tab.address(home);
    try tab.until(keep, .{});

    // A stalled write only locks its own form. A round trip must invalidate
    // a late redirect even if the URL happens to match the original again.
    const is_free = "one('aside form[method=post]').getAttribute('aria-busy') !== 'true'";
    try tab.run(tabs.fake_clock, .{});
    try tab.click(draft_button);
    try tab.waitHeld(1);
    try tab.click(draft_button);
    try tab.click("role('link', 'Sent')");
    try tab.title("Sent");
    try tab.click("role('link', 'Inbox')");
    try tab.title("Inbox");
    try tab.expect(tab.held.items.len == 1, "{d} posts are pending", .{tab.held.items.len});
    try tab.release("/messages", .{ .respond = .{ .status = 303, .headers = &.{.{ .name = "Location", .value = "/sent.html?stale=1" }} } });
    try tab.until(is_free, .{});
    try tab.address(home);
    try tab.click(draft_button);
    try tab.waitHeld(1);
    try tab.is("!(" ++ is_free ++ ")", .{});
    try tab.run("skipTime(16000)", .{});
    try tab.until(could_not_confirm, .{});
    try tab.until(is_free, .{});
    try tab.until(keep, .{});
    // The page gave this one up already.
    try tab.release("/messages", .abort);

    // A dropped POST must never produce a second submission.
    mail.posts = .abort;
    try tab.click(draft_button);
    try tab.until(could_not_confirm, .{});
    try tab.until(is_free, .{});
    try tab.expect(mail.dropped == 1, "sent {d} times", .{mail.dropped});
    try tab.noErrors();
}

fn exerciseRemountedForm(stand: Stand) !void {
    var mail: Mail = .{ .posts = .hold };
    const tab = try Tab.open(stand.browser, .{ .route = .of(&mail) });
    defer tab.close();
    // Recreate a page-owned form just as the renderer does after navigation.
    const mount =
        \\() => one("main").insertAdjacentHTML("beforeend",
        \\  '<form method="post" action="/messages" data-burin-nav data-burin-form="0-1"><button name="intent" value="draft">Save page</button></form>')
    ;
    const save = "role('button', 'Save page')";
    try tab.goto(try stand.url(tab, "/"));
    try tab.ready();
    try tab.run(mount, .{});
    try tab.click(save);
    try tab.waitHeld(1);
    try tab.click("role('link', 'Sent')");
    try tab.title("Sent");
    try tab.click("role('link', 'Inbox')");
    try tab.title("Inbox");
    try tab.run(mount, .{});
    try tab.click(save);
    try tab.until("one('main form').getAttribute('aria-busy') !== 'true'", .{});

    // Same endpoint, different form. The persistent compose dock stays usable.
    try tab.click("'aside [value=draft]'");
    try tab.waitHeld(2);
    try tab.expect(tab.held.items.len == 2, "{d} posts are pending", .{tab.held.items.len});
    const page_post = tab.held.orderedRemove(0);
    try tab.release("/messages", unavailable);
    try tab.until("shown(one('aside [role=alert]'))", .{});
    try tab.held.append(tab.arena(), page_post);
    try tab.release("/messages", unavailable);
    try tab.until("shown(one('main + [role=alert]'))", .{});
    try tab.click(save);
    try tab.waitHeld(1);
    try tab.release("/messages", unavailable);
    try tab.until("shown(one('main [role=alert]'))", .{});
    try tab.noErrors();
}

pub fn main(init: std.process.Init) !void {
    const args = try tabs.arguments(init, 2);
    const server = try loupe.serveDir(init.gpa, init.io, args[0], &policy);
    defer server.deinit();
    var browser = try tabs.launch(init);
    defer browser.deinit();
    const stand: Stand = .{ .init = init, .browser = &browser, .origin = try server.url(init.arena.allocator(), ""), .probe = args[1] };
    for ([_]u32{ 320, 390, 768, 1440 }) |width| {
        for (std.enums.values(Mode)) |mode| {
            try exercise(stand, mode, width);
            std.debug.print("navigation with scripts {t} at {d}px passed\n", .{ mode, width });
        }
    }
    try exerciseEdges(stand);
    std.debug.print("scroll restoration, offline GET and failed POST passed\n", .{});
    try exerciseRemountedForm(stand);
    std.debug.print("remounted page form lock and independent panel passed\n", .{});
}
