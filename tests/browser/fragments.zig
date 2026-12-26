//! Fragments of server-rendered pages: replaced in place with scripts, whole pages without.
//! Arguments: the page of examples/response_blocks.zig.

const std = @import("std");
const loupe = @import("loupe");
const tabs = @import("tab.zig");
const Tab = tabs.Tab;

const origin = "http://localhost";
const heading = "(path) => one('h2').textContent === path";
const outside = "'#outside'";
const picked = [_]tabs.Header{.{ .name = "Location", .value = "/picked" }};
const finished = [_]tabs.Header{.{ .name = "Location", .value = "/plain" }};

/// Answers like a small application around the real rendered page.
const App = struct {
    gpa: std.mem.Allocator,
    page: []const u8,
    script: []const u8,
    /// Whether `/slow` and `/save` wait for the test.
    is_holding: bool = true,
    buffer: std.Io.Writer.Allocating,

    pub fn route(self: *App, request: tabs.Request) !tabs.Action {
        const path = request.path();
        const is_post = std.mem.eql(u8, request.method, "POST");
        const eql = std.mem.eql;
        if (is_post) {
            if (eql(u8, path, "/fail")) return .{ .respond = .{ .body = "<p>Unconfirmed</p>" } };
            if (!eql(u8, path, "/save")) return .{ .respond = .{ .status = 303, .headers = if (eql(u8, path, "/finish")) &finished else &picked } };
        } else {
            if (eql(u8, path, "/_burin/fragments-v1.js")) return .{ .respond = .{ .content_type = "text/javascript", .body = self.script } };
            if (eql(u8, path, "/plain")) return .{ .respond = .{ .body = "<main>Whole page</main>" } };
        }
        if (self.is_holding and (eql(u8, path, "/slow") or eql(u8, path, "/save"))) return .hold;
        return self.render(path);
    }

    /// The real page. Only the extra test routes are synthetic.
    fn render(self: *App, own_path: []const u8) !tabs.Action {
        const path = try std.mem.replaceOwned(u8, self.gpa, own_path, "&", "&amp;");
        defer self.gpa.free(path);
        const end = std.mem.find(u8, self.page, "</div>") orelse return error.UnexpectedPage;
        self.buffer.clearRetainingCapacity();
        const out = &self.buffer.writer;
        try out.writeAll(self.page[0..end]);
        try out.print(
            \\<h2>{0s}</h2>
            \\<div id="nested" data-burin-region>{0s}</div>
            \\<a href="/inner" data-burin-fragment="nested">Inner</a>
            \\<a href="/slow" data-burin-fragment="thread">Slow</a>
            \\<a href="/plain" data-burin-fragment="thread">Plain</a>
            \\<a href="/native">Native</a>
            \\<form action="/search" data-burin-fragment="thread"><input name="q"><button>Find</button></form>
            \\<form action="/fail" method="post" data-burin-fragment="thread"><button>Fail</button></form></div>
            \\<section id="other" data-burin-region>{0s}</section>
            \\<a href="/other" data-burin-fragment="other">Other</a>
            \\<form action="/finish" method="post" data-burin-fragment="thread"><button>Finish</button></form>
        , .{path});
        try out.writeAll(self.page[end + "</div>".len ..]);
        return .{ .respond = .{ .body = self.buffer.written() } };
    }

    /// Answers the held request, and holds no more.
    fn finish(self: *App, tab: *Tab, path: []const u8) !void {
        self.is_holding = false;
        try tab.release(path, try self.render(path));
    }
};

fn whole(tab: *Tab) !void {
    try tab.until("one('main').textContent === 'Whole page'", .{});
}

fn check(browser: *loupe.Browser, app: *App, is_live: bool) !void {
    app.is_holding = is_live;
    const tab = try Tab.open(browser, .{ .has_scripts = is_live, .route = .of(app) });
    defer tab.close();
    try tab.goto(origin ++ "/");
    try tab.until("role('radio').length === 2 && text('Recommended').length === 1", .{});
    try tab.fill(outside, "draft");
    try tab.fill("'textarea'", "line 1\nline 2");
    try tab.click("text('By bike')");
    try tab.until(heading, .{"/picked"});
    const choice = tab.lastRequest("POST", "") orelse return tab.fail("nothing was picked", .{});
    try tab.expect(choice.is_document != is_live, "sent as a document: {}", .{choice.is_document});
    try tabs.expectFields(tab, choice.body, &.{ .{ "id", "42" }, .{ "note", "line 1\r\nline 2" }, .{ "option", "bike" } });
    try tab.until("(text) => one('#outside').value === text", .{if (is_live) "draft" else ""});
    if (is_live) try tab.until("focused('#thread')", .{});
    try tab.click("exact('Next')");
    try tab.until(heading, .{"/next"});
    try tab.back();
    try tab.until(heading, .{"/picked"});
    try tab.forward();
    try tab.until(heading, .{"/next"});
    try tab.fill("'[name=q]'", "a & b");
    try tab.click("exact('Find')");
    try tab.until(heading, .{"/search?q=a+%26+b"});
    var posts: usize = 1;
    if (is_live) {
        try tab.until("one('#outside').value === 'draft'", .{});
        // A newer visit replaces one that is still waiting.
        try tab.click("exact('Slow')");
        try tab.waitHeld(1);
        try tab.click("exact('Next')");
        try tab.until(heading, .{"/next"});
        try app.finish(tab, "/slow");
        try tab.run("settled()", .{});
        try tab.is(heading, .{"/next"});
        try tab.click("exact('Fail')");
        try tab.until("shown(one(role('alert')))", .{});
        posts += 1;
        try tab.expect(tab.countRequests("POST", "") == posts, "sent {d} times", .{tab.countRequests("POST", "")});
        app.is_holding = true;
    }
    // Nothing is chosen yet, so the browser does not send the form.
    try tab.click("exact('Save')");
    try tab.until("focused(all('[type=radio]')[0]) || all('[type=radio]:invalid').length > 0", .{});
    try tab.expect(tab.countRequests("POST", "") == posts, "an empty choice was sent", .{});
    try tab.focus("all('[type=radio]')[0]");
    try tab.press("ArrowRight");
    try tab.until("all('[type=radio]').at(-1).checked", .{});
    try tab.click("exact('Save')");
    if (is_live) {
        try tab.waitHeld(1);
        try tab.click("exact('Save')");
        try app.finish(tab, "/save");
    }
    try tab.until(heading, .{"/save"});
    posts += 1;
    try tab.expect(tab.countRequests("POST", "") == posts, "sent {d} times, and not {d}", .{ tab.countRequests("POST", ""), posts });
    try tabs.expectFields(tab, tab.lastRequest("POST", "/save").?.body, &.{.{ "option", "afternoon" }});
    if (is_live) {
        try tab.address(origin ++ "/next");
        try tab.click("exact('Native')");
        try tab.until("one('#outside').value === ''", .{});
        try tab.click("exact('Plain')");
        try whole(tab);
    }
    try tab.noErrors();
}

fn historyAndFocus(browser: *loupe.Browser, app: *App) !void {
    const nested = "(path) => one('#thread #nested').textContent === path";
    app.is_holding = true;
    const tab = try Tab.open(browser, .{ .route = .of(app) });
    defer tab.close();
    // Update a descendant before its ancestor. Restore both from one document.
    try tab.goto(origin ++ "/");
    try tab.click("role('link', 'Inner')");
    try tab.until(nested, .{"/inner"});
    try tab.click("exact('Next')");
    try tab.until(nested, .{"/next"});
    try tab.back();
    try tab.until(heading, .{"/inner"});
    try tab.until(nested, .{"/inner"});
    try tab.forward();
    try tab.until(nested, .{"/next"});
    try tab.goto(origin ++ "/#latest");
    try tab.fill(outside, "draft");
    try tab.click("exact('Next')");
    try tab.until(heading, .{"/next"});
    try tab.click("role('link', 'Other')");
    try tab.until("one('#other').textContent === '/other'", .{});
    try tab.back();
    try tab.until("one('#other').textContent === '/next'", .{});
    try tab.back();
    try tab.address(origin ++ "/#latest");
    try tab.until(heading, .{"/"});
    try tab.forward();
    try tab.until(heading, .{"/next"});
    try tab.until("one('#outside').value === 'draft'", .{});

    // Someone who types elsewhere keeps the focus when a slow answer comes.
    try tab.click("exact('Slow')");
    try tab.waitHeld(1);
    try tab.fill(outside, "still typing");
    try app.finish(tab, "/slow");
    try tab.until(heading, .{"/slow"});
    try tab.until("focused('#outside') && one('#outside').value === 'still typing'", .{});
    try tab.click("exact('Finish')");
    try whole(tab);
    try tab.address(origin ++ "/plain");
    try tab.expect(tab.countRequests("POST", "") == 1, "sent {d} times", .{tab.countRequests("POST", "")});
    try tab.noErrors();
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try tabs.arguments(init, 1);
    const cwd = std.Io.Dir.cwd();
    var app: App = .{
        .gpa = init.gpa,
        .page = try cwd.readFileAlloc(init.io, args[0], arena, .limited(1 << 20)),
        .script = try cwd.readFileAlloc(init.io, "src/fragments.js", arena, .limited(1 << 20)),
        .buffer = .init(init.gpa),
    };
    defer app.buffer.deinit();
    var browser = try tabs.launch(init);
    defer browser.deinit();
    for ([_]bool{ true, false }) |is_live| try check(&browser, &app, is_live);
    try historyAndFocus(&browser, &app);
    std.debug.print("fragment navigation and native fallback passed\n", .{});
}
