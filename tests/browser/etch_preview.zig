//! The Etch HTML tester: three linked views of one app at three widths.
//! Arguments: the output of `etch-preview` for tests/etch_preview_fixture.zig.

const std = @import("std");
const loupe = @import("loupe");
const tabs = @import("tab.zig");
const Tab = tabs.Tab;
const eql = std.mem.eql;

const Preview = struct {
    site: tabs.Site,
    origin: []const u8,
    is_stalling: bool = true,

    pub fn route(self: *Preview, request: tabs.Request) !tabs.Action {
        const path = std.mem.cutPrefix(u8, request.url, self.origin) orelse return if (std.mem.startsWith(u8, request.url, "http")) .abort else .pass;
        // A late stylesheet must not be reported as a permanent visual mismatch.
        if (eql(u8, path, "/_burin/components.css")) return .{ .delay_ms = 400 };
        if (eql(u8, path, "/_burin/tester")) return self.html("_burin/tester");
        // The first visit outlives the tester's bound and the retry succeeds.
        if (eql(u8, path, "/slow.html")) {
            if (!self.is_stalling) return self.html("saved.html");
            self.is_stalling = false;
            return .hold;
        }
        if (eql(u8, path, "/missing.html")) return .{ .respond = .{ .status = 404, .body = "<!doctype html><title>Missing</title>" } };
        // A successful HTML page that is not a Burin document.
        if (eql(u8, path, "/plain.html")) return .{ .respond = .{ .body = "<!doctype html><title>Plain</title><p>Plain page</p>" } };
        return .pass;
    }

    fn html(self: *Preview, name: []const u8) !tabs.Action {
        var action = try self.site.file(name);
        action.respond.content_type = "text/html";
        return action;
    }
};

const Check = struct {
    tab: *Tab,
    origin: []const u8,

    /// Waits until `code`, a function of a view's document and its number, is true in every view.
    fn each(self: Check, comptime code: []const u8, args: anytype) !void {
        try self.tab.until("(...args) => { const views = all('main iframe'); return views.length === 3 && views.every((el, i) => (" ++ code ++ ")(el.contentDocument, i, ...args)); }", args);
    }

    fn footer(self: Check, part: []const u8) !void {
        try self.tab.until("(part) => one('footer').textContent.includes(part)", .{part});
    }

    fn verified(self: Check, comptime slide_name: []const u8) !void {
        try self.tab.until("/Slide " ++ slide_name ++ " of 3.*Verified/.test(one('footer').textContent)", .{});
    }

    fn panes(self: Check, widths: [3]u32) !void {
        try self.tab.until("(widths) => same(all('main iframe').map((el) => el.contentWindow.innerWidth), widths)", .{widths});
        // Exactly one caption layer paints its text on either side of the bound.
        try self.each(
            \\(doc, i, widths) => {
            \\  const captions = all('[data-burin-layer="captions"]', doc), is_wide = widths[i] >= 860;
            \\  if (all("script", doc).length || captions.length !== 2 || !shown(captions[+is_wide]) || shown(captions[+!is_wide])) return false;
            \\  const painted = all('[data-burin-layer="captions"] > *', doc).filter((el) => el.checkVisibility({ opacityProperty: true, visibilityProperty: true }));
            \\  if (painted.length !== 1 || !["Mint", "Rose", "Sky"].includes(painted[0].innerText)) return false;
            \\  return shown(one(exact("Boundary", doc))) === (widths[i] === 860);
            \\}
        , .{widths});
    }

    fn slide(self: Check, comptime index: usize) !void {
        try self.verified(std.fmt.comptimePrint("{d}", .{index + 1}));
        try self.each(
            \\(doc, i, index) => {
            \\  const label = ["Mint", "Rose", "Sky"][index];
            \\  const layer = (kind) => one(all(`[data-burin-layer="${kind}"]`, doc).filter(shown));
            \\  if (css(layer("images").children[index], "opacity") !== "1") return false;
            \\  const painted = [...layer("captions").children].filter((el) => el.checkVisibility({ opacityProperty: true, visibilityProperty: true }));
            \\  if (!same(painted.map((el) => el.innerText), [label])) return false;
            \\  const dots = all(":scope > span", layer("dots"));
            \\  return same(dots.map((el) => Number(css(el, "opacity", "::before")) > 0.99), [0, 1, 2].map((own) => own === index)) &&
            \\    one(dots.flatMap((el) => all(":checked", el))).getAttribute("aria-label") === label;
            \\}
        , .{index});
    }

    fn edits(self: Check) !void {
        try self.each("(doc) => one(role('textbox', 'Title', doc)).value === 'Sample' && one(role('textbox', 'Note', doc)).value === 'A & B' && one(role('checkbox', 'Keep', doc)).checked", .{});
    }

    fn title(self: Check, value: []const u8) !void {
        try self.each("(doc, i, value) => shown(one(role('textbox', 'Title', doc))) && one(role('textbox', 'Title', doc)).value === value", .{value});
    }

    fn disclosures(self: Check, details: bool, credits: bool) !void {
        try self.each(
            \\(doc, i, details, credits) => same(all("details", doc).map((el) => el.open), [details, credits]) &&
            \\  shown(one(exact("Swatch notes", doc))) === details && shown(one(exact("Palette credits", doc))) === credits
        , .{ details, credits });
    }

    fn saved(self: Check) !void {
        try self.each("(doc) => shown(one(role('heading', 'Saved', doc)))", .{});
    }

    /// Pages of the app that were asked for, in order.
    fn visits(self: Check, expected: []const []const u8) !void {
        var index: usize = 0;
        for (self.tab.requests.items) |request| {
            const path = std.mem.cutPrefix(u8, request.url, self.origin) orelse continue;
            if (std.mem.startsWith(u8, path, "/_burin/")) continue;
            const is_expected = index < expected.len and eql(u8, request.method, "GET") and eql(u8, path, expected[index]);
            try self.tab.expect(is_expected, "visit {d} was {s} {s}", .{ index, request.method, path });
            index += 1;
        }
        try self.tab.expect(index == expected.len, "{d} visits, and not {d}", .{ index, expected.len });
    }

    fn visit(self: Check, path: []const u8) !void {
        try self.tab.fill("role('textbox', 'App path')", path);
        try self.tab.press("Enter");
    }
};

fn view(comptime index: usize, comptime code: []const u8) []const u8 {
    return std.fmt.comptimePrint("((doc) => {s})(all('main iframe')[{d}].contentDocument)", .{ code, index });
}

const first_dot = "all('[data-burin-layer=\"dots\"]', doc).filter(shown)[0].querySelector(':scope > span')";

fn exercise(tab: *Tab, origin: []const u8) !void {
    const check: Check = .{ .tab = tab, .origin = origin };
    try tab.goto(try std.mem.concat(tab.arena(), u8, &.{ origin, "/_burin/tester" }));
    try check.footer("Verified");
    try check.panes(.{ 1440, 768, 390 });
    try check.slide(0);
    try check.disclosures(false, true);
    try tab.click(comptime view(0, "exact('Details', doc)"));
    try check.disclosures(true, true);
    try tab.click(comptime view(2, "exact('Credits', doc)"));
    try check.disclosures(true, false);
    // Delivered states must not echo back into another round of toggles.
    try tab.sleep(300);
    try check.disclosures(true, false);
    // Confirm the final edit without a noncomposing input or a blur.
    try tab.run("(text) => { const el = " ++ comptime view(1, "one(role('textbox', 'Title', doc))") ++
        \\;
        \\  el.focus();
        \\  el.dispatchEvent(new CompositionEvent("compositionstart", { bubbles: true }));
        \\  el.value = text;
        \\  el.dispatchEvent(new InputEvent("input", { bubbles: true, isComposing: true, data: text }));
        \\  el.dispatchEvent(new CompositionEvent("compositionend", { bubbles: true, data: text }));
        \\}
    , .{"東京"});
    try check.title("東京");
    try tab.until(comptime view(1, "focused(role('textbox', 'Title', doc))"), .{});
    try tab.fill(comptime view(0, "role('textbox', 'Title', doc)"), "Sample");
    try tab.fill(comptime view(1, "role('textbox', 'Note', doc)"), "A & B");
    try tab.setChecked(comptime view(2, "role('checkbox', 'Keep', doc)"), true);
    try check.edits();
    try tab.click(comptime view(2, "role('radio', 'Rose', doc)"));
    try check.slide(1);

    try tab.run(
        \\() => {
        \\  const sizes = one("#sizes");
        \\  sizes.value = one([...sizes.options].filter((el) => el.label === "859×900, 860×900, 861×900")).value;
        \\  for (const kind of ["input", "change"]) sizes.dispatchEvent(new Event(kind, { bubbles: true }));
        \\}
    , .{});
    try check.panes(.{ 859, 860, 861 });
    try check.edits();
    try check.disclosures(true, false);
    try check.slide(1);
    // The clock verifies each pane as it advances. Inspect after it stops so a
    // later step cannot race the per-pane checks.
    try tab.setReducedMotion(false);
    try check.verified("3");
    try check.verified("1");
    try tab.setReducedMotion(true);
    try tab.click(comptime view(2, first_dot));
    try check.slide(0);

    // Re-select the current slide to run verification on a damaged projection.
    try tab.run(comptime view(1, "{ one(exact('Mint', one(all('[data-burin-layer=\"captions\"]', doc).filter(shown)).parentElement).filter(shown)).textContent = 'Changed'; }"), .{});
    // The active dot uses its other label to restart the native radio timeline.
    try tab.click(comptime view(0, first_dot));
    try check.footer("Mismatch at 860px · captions");
    try check.visits(&.{"/"});
    try tab.click(comptime view(1, "role('button', 'Save', doc)"));
    try check.saved();
    const saved = "/saved.html?title=Sample&note=A+%26+B&keep=yes&action=save";
    try check.visits(&.{ "/", saved });

    try tab.click("role('button', 'Back')");
    try check.footer("Verified");
    try check.visits(&.{ "/", saved, "/" });
    try tab.fill(comptime view(0, "role('textbox', 'Title', doc)"), "Kept");
    try check.title("Kept");
    // Neither an error status nor a non-Burin page replaces the projection or its edit.
    for ([_][2][]const u8{
        .{ "/missing.html", "The app returned HTTP 404." },
        .{ "/plain.html", "Expected a script-free Burin document." },
    }) |case| {
        try check.visit(case[0]);
        try tab.until("(text) => norm(one('footer').textContent) === text", .{case[1]});
        try check.title("Kept");
    }
    // A failed request keeps the previous projection usable and the clock can
    // also drive a page with no radio group to carry the active slide.
    try check.visit("/automatic.html");
    try check.footer("Slide 1 of 3");
    try check.each("(doc) => role('radio', undefined, doc).length === 0", .{});
    try tab.setReducedMotion(false);
    try check.verified("2");
    try tab.setReducedMotion(true);
    // Two caption groups with different text verify against themselves.
    const second_shows = "(doc) => same(['Rose', 'Mint', 'Two', 'One'].map((name) => shown(one(exact(name, doc)))), [true, false, true, false])";
    try check.each(second_shows, .{});
    const history = [_][]const u8{ "/", saved, "/", "/missing.html", "/plain.html", "/automatic.html" };
    try check.visits(&history);

    // A stuck visit shows that it is busy, refuses overlapping visits, then
    // gives up within its bound and leaves the current page for a retry.
    try check.visit("/slow.html");
    try check.footer("Loading /slow.html");
    try tab.until("one('main').getAttribute('aria-busy') === 'true'", .{});
    try tab.click("role('button', 'Home')");
    try check.footer("Still loading /slow.html");
    try tab.untilWithin(8_000, "one('footer').textContent.includes('Timed out loading /slow.html')", .{});
    try tab.until("one('main').getAttribute('aria-busy') !== 'true'", .{});
    try tab.release("/slow.html", .abort);
    try check.each(second_shows, .{});
    try check.visits(&(history ++ .{"/slow.html"}));
    try tab.pressOn("role('textbox', 'App path')", "Enter");
    try check.saved();
    try tab.until("!one('footer').textContent.includes('Loading')", .{});
    try check.visits(&(history ++ .{ "/slow.html", "/slow.html" }));
    try tab.noErrors();
}

/// Initializing the compositor statically used to ship 1.5 MB of empty storage.
fn checkSize(site: *tabs.Site) !void {
    var zeros: usize = 0;
    for ((try site.file("_burin/tester.wasm")).respond.body) |byte| {
        zeros = if (byte == 0) zeros + 1 else 0;
        if (zeros == 1 << 20) {
            std.debug.print("the tester embeds a session full of zeros\n", .{});
            return error.CheckFailed;
        }
    }
}

pub fn main(init: std.process.Init) !void {
    const args = try tabs.arguments(init, 1);
    const server = try loupe.serveDir(init.gpa, init.io, args[0], &.{});
    defer server.deinit();
    var preview: Preview = .{ .site = try .init(init, args[0]), .origin = try server.url(init.arena.allocator(), "") };
    defer preview.site.deinit();
    try checkSize(&preview.site);
    var browser = try tabs.launch(init);
    defer browser.deinit();
    const tab = try Tab.open(&browser, .{ .reduced_motion = true, .route = .of(&preview) });
    defer tab.close();
    try exercise(tab, preview.origin);
    std.debug.print("three linked views passed\n", .{});
}
