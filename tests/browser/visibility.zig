//! Controls that show only at some widths: layout, focus, commands and what forms send.
//! Argument: the site of examples/visibility.zig.

const std = @import("std");
const loupe = @import("loupe");
const tabs = @import("tab.zig");
const Tab = tabs.Tab;

const origin = "http://localhost/";
const save = "role('button', 'Save')";
const draft = "'[name=draft]'";
const note = "'[name=note]'";
const compact = "'[name=compact]'";
const launcher = "'[data-burin-commands=launcher]'";
const query = "role('combobox')";
const option = "role('option', 'Toggle compact')";

/// Answers posts with nothing, so that the edits stay for the next submission.
const Host = struct {
    site: tabs.Site,

    pub fn route(self: *Host, request: tabs.Request) !tabs.Action {
        if (std.mem.eql(u8, request.method, "POST") and std.mem.eql(u8, request.url, origin)) return .{ .respond = .{ .status = 204 } };
        return self.site.route(request);
    }
};

fn resize(tab: *Tab, width: u32, dpr: f64) !void {
    try tab.setViewport(width, 720, dpr);
    // Let the browser deliver resize and update focus before sending keys.
    if (try tab.holds("all('main[data-burin-ready]').length", .{})) try tab.run("settled", .{});
}

fn geometry(tab: *Tab, width: u32, dpr: f64) !void {
    try resize(tab, width, dpr);
    try tab.is(
        \\(width) => {
        \\  const row = one("form > .row"), style = getComputedStyle(row), rect = row.getBoundingClientRect();
        \\  let left = rect.left + parseFloat(style.paddingLeft) + row.clientLeft;
        \\  let right = rect.left + row.clientLeft + row.clientWidth - parseFloat(style.paddingRight);
        \\  const gap = parseFloat(style.columnGap);
        \\  const panes = [...row.children].map((child) => { const box = child.getBoundingClientRect(); return [box.left, box.right]; });
        \\  const expected = [[0, 0], null, [0, 0]];
        \\  if (width >= 600) { expected[0] = [left, left + 140]; left += 140 + gap; }
        \\  if (width >= 900) { expected[2] = [right - 190, right]; right -= 190 + gap; }
        \\  expected[1] = [left, right];
        \\  if (!same(panes, expected) || right <= left) throw Error(JSON.stringify({ width, panes, expected }));
        \\  const hidden = one("input[type=hidden][name=workspace]");
        \\  return shown(id(1)) === width >= 600 && shown(one("[name=compact]")) === (width >= 600 && width < 900) &&
        \\    shown(one("[name=note]")) === width >= 900 && hidden.value === "main" && !shown(hidden) &&
        \\    !hidden.hasAttribute("data-burin-id") && new FormData(hidden.form).get(hidden.name) === "main";
        \\}
    , .{width});
}

fn commands(tab: *Tab, dpr: f64) !void {
    const is_off = "!one('[name=compact]').checked";
    const is_on = "one('[name=compact]').checked";
    const is_selected =
        \\() => {
        \\  const option = one(role("option", "Toggle compact"));
        \\  return enabled(option) && option.getAttribute("aria-selected") === "true" && one(role("combobox")).getAttribute("aria-activedescendant") === option.id;
        \\}
    ;
    const is_unselected = "role('option', 'Toggle compact').length === 0 && !one(role('combobox')).hasAttribute('aria-activedescendant')";
    try tab.focus(launcher);
    try tab.press("Control+j");
    try tab.is(is_off, .{});
    try tab.press("Control+k");
    try tab.fill(query, "compact");
    try tab.until(is_unselected, .{});
    try tab.press("Enter");
    try tab.until("focused(role('combobox'))", .{});
    try tab.is(is_off, .{});
    try tab.is(is_unselected, .{});
    try resize(tab, 899, dpr);
    try tab.until(is_selected, .{});
    try resize(tab, 599, dpr);
    try tab.until(is_unselected, .{});
    try resize(tab, 600, dpr);
    try tab.until(is_selected, .{});
    try tab.press("Enter");
    try tab.until(is_on, .{});
    try tab.press("Control+j");
    try tab.until(is_off, .{});

    // A visible opener regains focus. A vanished one must yield to the launcher.
    try tab.focus(compact);
    try tab.press("Control+k");
    try resize(tab, 899, dpr);
    try tab.press("Escape");
    try tab.until("focused('[name=compact]')", .{});
    try tab.press("Control+k");
    try resize(tab, 900, dpr);
    try tab.press("Escape");
    try tab.until("focused('[data-burin-commands=launcher]')", .{});

    try tab.press("Control+d");
    try tab.until("shown(one('[data-burin-commands=popover]'))", .{});
    for ([_]u32{ 899, 599, 600 }) |width| {
        try resize(tab, width, dpr);
        try tab.is(
            \\(width) => {
            \\  const anchor = one("[name=draft]").getBoundingClientRect(), box = one("[data-burin-commands=popover]").getBoundingClientRect();
            \\  return near(box.x, Math.max(8, Math.min(anchor.x, width - box.width - 8))) && enabled(one(role("option", "Toggle compact"))) === width >= 600;
            \\}
        , .{width});
        if (width < 600) {
            try tab.press("Enter");
            try tab.until("shown(one('[data-burin-commands=popover]'))", .{});
            try tab.is(is_off, .{});
        }
    }
    try tab.press("Escape");
}

fn submissions(tab: *Tab, is_live: bool, dpr: f64) !void {
    const draft_text = "Draft + revisions";
    const note_text = "Inspector & café = ready";
    try resize(tab, 900, dpr);
    try tab.fill(note, note_text);
    try tab.fill(draft, draft_text);
    for ([_]bool{ true, false }) |is_checked| {
        try resize(tab, 600, dpr);
        try tab.setChecked(compact, is_checked);
        for ([_]u32{ 599, 600, 899, 900 }) |width| {
            // Keep focus on a field that survives every breakpoint.
            try tab.focus(draft);
            try resize(tab, width, dpr);
            try tab.until("focused('[name=draft]')", .{});
            if (is_live and (width == 599 or width == 900)) {
                try tab.focus(save);
                try tab.press("Control+j");
                try tab.until("focused(role('button', 'Save'))", .{});
            }
            try tab.is("(on, draft, note) => one('[name=compact]').checked === on && one('[name=draft]').value === draft && one('[name=note]').value === note", .{ is_checked, draft_text, note_text });

            tab.requests.clearRetainingCapacity();
            try tab.click(save);
            const post = try answered(tab);
            try tab.expect(std.mem.eql(u8, post.url, origin) and post.status == 204, "{s} got {d}", .{ post.url, post.status });
            try tab.expect(post.is_fetch == is_live and post.is_document != is_live, "sent the wrong way", .{});
            const all_fields = [_][2][]const u8{ .{ "workspace", "main" }, .{ "compact", "yes" }, .{ "draft", draft_text }, .{ "note", note_text }, .{ "action", "save" } };
            const plain_fields = [_][2][]const u8{ all_fields[0], all_fields[2], all_fields[3], all_fields[4] };
            try tabs.expectFields(tab, post.body, if (is_checked) &all_fields else &plain_fields);
            try tab.until("one('form').getAttribute('aria-busy') !== 'true'", .{});
        }
    }
}

/// The post that was just sent, once it has its answer.
fn answered(tab: *Tab) !tabs.Request {
    for (0..300) |_| {
        if (tab.lastRequest("POST", "")) |post| if (post.status != 0) return post;
        try tab.sleep(15);
        try tab.noErrors();
    }
    return tab.fail("the post has no answer", .{});
}

fn check(browser: *loupe.Browser, host: *Host, is_live: bool, dpr: f64) !void {
    const tab = try Tab.open(browser, .{ .has_scripts = is_live, .dpr = dpr, .width = 901, .route = .of(host) });
    defer tab.close();
    try tab.goto(origin ++ "?start");
    if (is_live) {
        try tab.until("shown(one('main[data-burin-ready]')) && shown(one('[data-burin-commands=launcher]'))", .{});
        // Navigate without moving focus to the link. Back will restore the
        // Inspector only if it still participates in the current layout.
        for ([_]u32{ 900, 899 }) |width| {
            try tab.focus(note);
            try tab.run("one(role('link', 'Sidebar')).click()", .{});
            try tab.address(origin);
            try tab.until("focused('main')", .{});
            try geometry(tab, width, dpr);
            try tab.focus(save);
            try tab.back();
            try tab.address(origin ++ "?start");
            try tab.until(if (width == 900) "focused('[name=note]')" else "focused('main')", .{});
            try resize(tab, 901, dpr);
        }
    } else try tab.is("all('[data-burin-commands=launcher]').length === 0", .{});
    try tab.is("(dpr) => devicePixelRatio === dpr", .{dpr});
    try tab.is("role('textbox', 'Draft').length === 1 && one(role('textbox', 'Draft')) === id(2) && one(role('textbox', 'Inspector')) === id(3) && one(role('button', 'Save')) === id(4)", .{});
    try tab.fill(draft, "First edit");
    try tab.fill(note, "Second edit");
    for (0..2) |_| {
        try tab.focus(note);
        var focused: []const u8 = note;
        for ([_]u32{ 901, 900, 899, 601, 600, 599, 600, 601, 899, 900, 901 }) |width| {
            try geometry(tab, width, dpr);
            try tab.is("one('[name=draft]').value === 'First edit' && one('[name=note]').value === 'Second edit'", .{});
            if (std.mem.eql(u8, focused, note) and width < 900) {
                try tab.until("!focused('[name=note]')", .{});
                try tab.press("Tab");
                try tab.until("focused(role('button', 'Save'))", .{});
                try tab.press("Shift+Tab");
                focused = draft;
            }
            try tab.until(try std.mem.concat(tab.arena(), u8, &.{ "focused(", focused, ")" }), .{});
        }
    }
    if (is_live) try commands(tab, dpr);
    try submissions(tab, is_live, dpr);
    try tab.noErrors();
}

pub fn main(init: std.process.Init) !void {
    const args = try tabs.arguments(init, 1);
    var host: Host = .{ .site = try .init(init, args[0]) };
    defer host.site.deinit();
    var browser = try tabs.launch(init);
    defer browser.deinit();
    for ([_]f64{ 1, 2 }) |dpr| for ([_]bool{ false, true }) |is_live| {
        try check(&browser, &host, is_live, dpr);
        std.debug.print("visibility {s} at scale {d} passed\n", .{ if (is_live) "with Wasm" else "as HTML", dpr });
    };
}
