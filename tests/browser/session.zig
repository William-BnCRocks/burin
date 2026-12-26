//! Sessions that keep their state in the browser: tasks, and disclosures with fields.
//! Arguments: the sites of examples/tasks.zig and tests/session_disclosures.zig, built with the base `/`.

const std = @import("std");
const loupe = @import("loupe");
const tabs = @import("tab.zig");
const Tab = tabs.Tab;

const origin = "http://localhost/";

/// JavaScript for the control with this ID.
fn control(tab: *Tab, key: u32) ![]const u8 {
    return std.fmt.allocPrint(tab.arena(), "id({d})", .{key});
}

fn hasValue(tab: *Tab, key: u32, value: []const u8) !void {
    try tab.until("(key, value) => id(key).value === value", .{ key, value });
}

fn isGone(tab: *Tab, key: u32) !void {
    try tab.until("(key) => all(`[data-burin-id=\"${key}\"]`).length === 0", .{key});
}

fn checkTaskWidths(tab: *Tab) !void {
    for ([_]u32{ 320, 390, 599, 600, 601, 768, 899, 900, 901, 1440, 960 }) |width| {
        try tab.setViewport(width, 480, 1);
        try tab.until("(width) => innerWidth === width", .{width});
        const clipped = try tab.get([]const []const u8,
            \\all("main :is(button,a,input:not([type=hidden]),textarea)").filter((el) => {
            \\  const box = el.getBoundingClientRect();
            \\  return !box.height || box.left < -0.5 || box.right > innerWidth + 0.5 || (el.matches("button") && el.scrollWidth > el.clientWidth + 1);
            \\}).map((el) => el.dataset.burinId ?? el.localName)
        , .{});
        try tab.expect(clipped.len == 0, "clipped at {d}px: {f}", .{ width, std.json.fmt(clipped, .{}) });
        try tab.is("document.documentElement.scrollWidth <= innerWidth", .{});
    }
}

/// Everything after the first page has to come from the module.
fn stayedLocal(tab: *Tab) !void {
    try tab.expect(tab.countDocuments("") == 1, "{d} documents were loaded", .{tab.countDocuments("")});
    for (tab.requests.items) |request| {
        try tab.expect(std.mem.eql(u8, request.method, "GET"), "{s} {s}", .{ request.method, request.url });
    }
    try tab.noErrors();
}

/// The page names the hash of the module that belongs to it.
fn hasIntegrity(tab: *Tab, site: *tabs.Site) !void {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash((try site.file("_burin/views.wasm")).respond.body, &digest, .{});
    var text: [64]u8 = undefined;
    try tab.is("(hash) => one('.burin[data-burin-session]').dataset.burinWasm === 'sha256-' + hash", .{std.base64.standard.Encoder.encode(&text, &digest)});
}

fn openTab(browser: *loupe.Browser, site: *tabs.Site, has_scripts: bool) !*Tab {
    const tab = try Tab.open(browser, .{ .has_scripts = has_scripts, .width = 960, .height = 480, .route = .of(site) });
    errdefer tab.close();
    try tab.goto(origin);
    return tab;
}

fn staticTasks(browser: *loupe.Browser, site: *tabs.Site) !void {
    const tab = try openTab(browser, site, false);
    defer tab.close();
    try hasIntegrity(tab, site);
    try tab.until("shown(one('form[action] button[type=submit][data-burin-id=\"2\"]'))", .{});
    try tab.until("shown(one(exact('0 of 2 completed')))", .{});
    try checkTaskWidths(tab);
    try tab.click("id(7)");
    try tab.until("shown(id(8))", .{});
    try tab.noErrors();
}

fn staticDisclosures(browser: *loupe.Browser, site: *tabs.Site) !void {
    const tab = try openTab(browser, site, false);
    defer tab.close();
    try hasIntegrity(tab, site);
    try tab.click("'summary[data-burin-id=\"2\"]'");
    try tab.click("'summary[data-burin-id=\"3\"]'");
    try tab.until("one('input[name=note]').value === 'Original'", .{});
    try tab.noErrors();
}

const no_commands = "all('[data-burin-command-ui], [data-burin-commands], [data-burin-palette]').length === 0";
const no_alert = "role('alert').length === 0";
const has_alert = "shown(one(role('alert')))";
const preview_shows = "shown(one(exact('Preview text')))";
const preview_hides = "exact('Preview text').every((el) => !shown(el))";
const field = "id(8)";

/// The same field as before, with its text, its focus and its selection.
fn keptField(tab: *Tab) !void {
    try hasValue(tab, 8, "a draft!");
    try tab.is(
        \\() => { const el = id(8); return el === window.original && document.activeElement === el &&
        \\  el.selectionStart === 2 && el.selectionEnd === 7 && el.selectionDirection === "backward"; }
    , .{});
}

fn leavesShortcutAlone(tab: *Tab) !void {
    try tab.until(no_commands, .{});
    try tab.is("document.dispatchEvent(new KeyboardEvent('keydown', { key: 'k', ctrlKey: true, cancelable: true }))", .{});
}

fn disclosures(browser: *loupe.Browser, site: *tabs.Site) !void {
    const tab = try openTab(browser, site, true);
    defer tab.close();
    try tab.ready();
    try tab.setOffline(true);

    try tab.until(no_commands, .{});
    try tab.until(preview_shows, .{});
    try tab.until("!shown(id(3))", .{});
    try hasValue(tab, 4, "Original");
    try tab.click("id(1)");
    try tab.title("Help");
    try tab.back();
    try tab.title("Notes");
    try tab.until("!shown(id(3))", .{});
    try tab.click("id(5)");
    try tab.until(preview_hides, .{});
    try tab.until("shown(id(4))", .{});
    try hasValue(tab, 4, "Original");
    try tab.fill("id(4)", "Nested draft");
    try tab.click("id(3)");
    try tab.click("id(2)");
    try tab.click("id(6)");
    try tab.until(has_alert, .{});
    try tab.until("!shown(id(3))", .{});
    try tab.click("id(5)");
    try tab.until(no_alert, .{});
    try tab.until(preview_shows, .{});
    try tab.click("id(5)");
    try tab.until(preview_hides, .{});
    // Both explicit closures override the new open defaults.
    try tab.until("!shown(id(3))", .{});
    try tab.click("id(2)");
    try tab.until("!shown(id(4))", .{});
    try tab.click("id(1)");
    try tab.title("Help");
    try tab.back();
    try tab.until("shown(id(3)) && !shown(id(4))", .{});
    try tab.click("id(3)");
    try hasValue(tab, 4, "Nested draft");

    // Programmatic activation leaves the field focused during dispatch.
    try hasValue(tab, 8, "First");
    try tab.fill(field, "a draft!");
    try tab.run("() => { window.original = id(8); original.setSelectionRange(2, 7, 'backward'); }", .{});
    try tab.run("id(6).click()", .{});
    try tab.until(has_alert, .{});
    try keptField(tab);
    try tab.run("id(9).click()", .{});
    try tab.until(no_alert, .{});
    try keptField(tab);

    try tab.run("id(8).addEventListener('input', (event) => { original.sawComposition = event.isComposing; }, { once: true })", .{});
    try tab.command("Input.imeSetComposition", .{ .text = "候補", .selectionStart = 0, .selectionEnd = 2 });
    try hasValue(tab, 8, "a 候補!");
    try tab.is("() => { const el = id(8); return el.sawComposition && el.selectionStart === 2 && el.selectionEnd === 4; }", .{});
    try tab.run("id(10).click()", .{});
    try hasValue(tab, 8, "Second");
    try tab.is(
        \\() => { const el = id(8); return !original.isConnected && el !== original && document.activeElement !== el && el.selectionStart === el.selectionEnd; }
    , .{});
    try tab.focus(field);
    try tab.run("id(8).setSelectionRange(6, 6)", .{});
    try tab.command("Input.insertText", .{ .text = "!" });
    try hasValue(tab, 8, "Second!");

    try tab.run("id(1).click()", .{});
    try tab.title("Help");
    try tab.back();
    try tab.title("Notes");
    try tab.until("focused(id(8))", .{});
    try hasValue(tab, 8, "Second!");

    try tab.run("id(1).click()", .{});
    try tab.title("Help");
    try tab.until("norm(id(11).textContent) === 'Show first'", .{});
    try tab.click("id(11)");
    try tab.until("norm(id(11).textContent) === 'Show second'", .{});
    try tab.back();
    try tab.title("Notes");
    try tab.until("focused('main[data-burin-view]')", .{});
    try hasValue(tab, 8, "First");

    // The fixture traps if the host passes the no-control sentinel to identity.
    const wasm = (try site.file("_burin/views.wasm")).respond.body;
    const encoder = std.base64.standard.Encoder;
    try tab.is(
        \\async (encoded) => {
        \\  const { instance } = await WebAssembly.instantiate(Uint8Array.from(atob(encoded), (c) => c.charCodeAt(0)));
        \\  const owner = instance.exports.burin_ui_session_owner;
        \\  return owner(8, 0) !== 0n && owner(0, 0) === 0n && owner(0, 1) === 0n;
        \\}
    , .{encoder.encode(try tab.arena().alloc(u8, encoder.calcSize(wasm.len)), wasm)});

    const launcher = "role('button', 'Record commands')";
    try leavesShortcutAlone(tab);
    for (0..2) |_| {
        try tab.click("id(10)");
        try hasValue(tab, 8, "Second");
        try tab.until("shown(one(" ++ launcher ++ "))", .{});
        try tab.click("id(9)");
        try tab.until("one(" ++ launcher ++ ").getAttribute('aria-expanded') === 'false'", .{});
        try tab.click(launcher);
        try tab.until("focused(role('combobox'))", .{});
        try tab.until("id(12).getAttribute('aria-expanded') === 'true'", .{});
        try tab.press("Escape");
        try tab.until("focused(" ++ launcher ++ ")", .{});
        try tab.press("Control+k");
        try tab.until("all('dialog').length === 1", .{});
        try tab.until("shown(one(role('option', 'Return to first')))", .{});
        try tab.press("Enter");
        try hasValue(tab, 8, "First");
        try tab.until("focused('main[data-burin-view]')", .{});
        try leavesShortcutAlone(tab);
    }
    try stayedLocal(tab);
}

/// Fields of the task rows, from the top.
fn rows(tab: *Tab) ![]const u32 {
    return tab.get([]const u32, "all('input[data-burin-id],textarea[data-burin-id]').map((el) => +el.dataset.burinId).filter((key) => key >= 10 && key % 10 === 0)", .{});
}

fn add(tab: *Tab, value: []const u8) !u32 {
    const before = try rows(tab);
    try tab.fill("id(1)", value);
    try tab.click("id(2)");
    try hasValue(tab, 1, "");
    const after = try rows(tab);
    try tab.expect(after.len == before.len + 1, "{d} rows after {d}", .{ after.len, before.len });
    const added = for (after) |key| {
        if (std.mem.findScalar(u32, before, key) == null) break key;
    } else return tab.fail("no new row", .{});
    try hasValue(tab, added, value);
    return added;
}

/// More than a field of the session holds.
fn oversized(byte: u8) [4097]u8 {
    return @splat(byte);
}

const refusal = "exact('Could not keep unsaved changes, so this page stayed open.')";

/// A draft that the session cannot take keeps the reader on this entry.
fn stayed(tab: *Tab, address: []const u8, length: usize) !void {
    try tab.until("shown(one(" ++ refusal ++ ")) && one(" ++ refusal ++ ").getAttribute('role') === 'alert'", .{});
    try tab.address(address);
    try tab.title("Tasks");
    try tab.is("(length) => history.length === length", .{length});
}

/// Routes that this module does not render still leave natively. Observes the
/// click without allowing a real offline navigation.
fn leavesNatively(tab: *Tab) !void {
    for ([_][]const u8{ ".missing", "?" ++ @as([2048]u8, @splat('x')) }) |suffix| try tab.is(
        \\(suffix) => {
        \\  const link = id(7), href = link.href;
        \\  link.href += suffix;
        \\  const before = JSON.stringify([history.length, history.state, location.href]);
        \\  let delegated = false;
        \\  window.addEventListener("click", (event) => { delegated = !event.defaultPrevented; event.preventDefault(); }, { once: true });
        \\  link.click();
        \\  link.href = href;
        \\  return delegated && before === JSON.stringify([history.length, history.state, location.href]);
        \\}
    , .{suffix});
}

fn tasks(browser: *loupe.Browser, site: *tabs.Site) !void {
    const tab = try openTab(browser, site, true);
    defer tab.close();
    try tab.ready();
    try tab.setOffline(true);

    try tab.run("id(1).setCustomValidity('blocked')", .{});
    try tab.click("id(2)");
    try tab.until("focused(id(1))", .{});
    try tab.run("id(1).setCustomValidity('')", .{});
    const before = try rows(tab);
    try tab.fill("id(1)", &oversized('x'));
    try tab.click("id(2)");
    try hasValue(tab, 1, &oversized('x'));
    try tab.expect(std.mem.eql(u32, before, try rows(tab)), "an oversized title was added", .{});
    try tab.run("window.sameDocument = true", .{});
    const home = try tab.get([]const u8, "location.href", .{});
    var length = try tab.get(usize, "history.length", .{});
    try tab.click("id(7)");
    try stayed(tab, home, length);
    try hasValue(tab, 1, &oversized('x'));
    try leavesNatively(tab);
    try tab.fill("id(1)", "within capacity");
    try tab.click("id(7)");
    try tab.title("Task help");
    try tab.until(refusal ++ ".length === 0", .{});
    try tab.back();
    try tab.title("Tasks");
    try hasValue(tab, 1, "within capacity");
    try leavesNatively(tab);

    const reviewed = "Review <b> & \"notes\"";
    const first = try add(tab, reviewed);
    const second = try add(tab, "Second");
    const order = try rows(tab);
    const is_first_upper = std.mem.findScalar(u32, order, first).? < std.mem.findScalar(u32, order, second).?;
    const upper = if (is_first_upper) first else second;
    const lower = if (is_first_upper) second else first;
    const upper_field = try control(tab, upper);
    const lower_field = try control(tab, lower);

    const kept_editor = "document.activeElement === editor && editor.selectionStart === 2 && editor.selectionEnd === 6";
    try tab.fill(upper_field, "unsaved draft");
    try tab.run(
        \\(key) => {
        \\  window.editor = id(key);
        \\  editor.focus();
        \\  editor.setSelectionRange(2, 6);
        \\  editor.setCustomValidity("retain this error");
        \\  window.offset = scrollY;
        \\}
    , .{upper});
    try tab.run("(key) => id(key).click()", .{lower + 3});
    const moved = try rows(tab);
    try tab.expect(std.mem.findScalar(u32, moved, lower).? < std.mem.findScalar(u32, moved, upper).?, "the row did not move up", .{});
    try hasValue(tab, upper, "unsaved draft");
    try tab.until("(key) => focused(id(key))", .{upper});
    try tab.is(kept_editor ++ " && scrollY === offset", .{});
    try tab.is("(key) => id(key).validity.customError", .{upper});
    try checkTaskWidths(tab);
    try tab.is(kept_editor, .{});
    try hasValue(tab, upper, "unsaved draft");
    try tab.run("editor.setCustomValidity('')", .{});
    try tab.click(try control(tab, upper + 1));
    try hasValue(tab, upper, "unsaved draft");
    try tab.click(try control(tab, upper + 2));
    try tab.fill(lower_field, "pending rename");
    try tab.click("id(5)");
    try tab.expect(std.mem.eql(u32, try rows(tab), &.{upper}), "the filter shows other rows", .{});
    try tab.until("shown(one(exact('1 of 4 completed')))", .{});
    try tab.click("id(4)");
    try isGone(tab, upper);
    try hasValue(tab, lower, "pending rename");
    try tab.click("id(3)");
    try hasValue(tab, upper, "unsaved draft");
    try tab.fill(lower_field, "draft across history");
    try tab.click("id(7)");
    try tab.until("shown(id(8))", .{});
    try tab.title("Task help");
    try tab.back();
    try hasValue(tab, lower, "draft across history");
    try tab.fill(lower_field, "edited before forward");
    try tab.forward();
    try tab.until("shown(id(8))", .{});
    try tab.back();
    try tab.title("Tasks");
    try hasValue(tab, lower, "edited before forward");
    try hasValue(tab, upper, "unsaved draft");

    // Forward and Back return to the entry left, without new entries.
    length = try tab.get(usize, "history.length", .{});
    try tab.fill(lower_field, &oversized('y'));
    try tab.forward();
    try stayed(tab, home, length);
    try hasValue(tab, lower, &oversized('y'));
    try hasValue(tab, upper, "unsaved draft");
    try tab.fill(lower_field, "edited before forward");
    try tab.forward();
    try tab.title("Task help");
    try tab.until(refusal ++ ".length === 0", .{});
    try tab.click("id(8)");
    try tab.title("Tasks");
    length = try tab.get(usize, "history.length", .{});
    try tab.fill(upper_field, &oversized('z'));
    try tab.back();
    try stayed(tab, home, length);
    try hasValue(tab, upper, &oversized('z'));
    try hasValue(tab, lower, "edited before forward");
    try tab.fill(upper_field, "unsaved draft");
    try tab.back();
    try tab.title("Task help");
    try tab.forward();
    try tab.title("Tasks");
    try hasValue(tab, upper, "unsaved draft");
    try hasValue(tab, lower, "edited before forward");
    try tab.is("(length) => history.length === length", .{length});

    const delete_lower = try control(tab, lower + 4);
    try tab.run("(key) => id(key).setCustomValidity('blocked')", .{lower});
    try tab.click(delete_lower);
    try tab.until("(key) => focused(id(key))", .{lower});
    try tab.run("(key) => id(key).setCustomValidity('')", .{lower});
    try tab.click(delete_lower);
    try isGone(tab, lower);
    try tab.click("id(6)");
    try hasValue(tab, lower, if (lower == second) "Second" else reviewed);
    try tab.is("(key) => id(key).validity.valid", .{lower});
    // The kept field takes the saved title, so its old selection is dropped.
    try tab.fill(lower_field, "  spaced title  ");
    try tab.run("(key) => { window.editor = id(key); editor.focus(); editor.setSelectionRange(0, 4); }", .{lower});
    try tab.run("(key) => id(key).click()", .{lower + 1});
    try hasValue(tab, lower, "spaced title");
    try tab.is("document.activeElement === editor && editor.selectionStart === 12 && editor.selectionEnd === 12", .{});
    try tab.is("window.sameDocument === true", .{});
    try stayedLocal(tab);
}

pub fn main(init: std.process.Init) !void {
    const args = try tabs.arguments(init, 2);
    var browser = try tabs.launch(init);
    defer browser.deinit();
    const suites = .{
        .{ "tasks", staticTasks, tasks },
        .{ "disclosures", staticDisclosures, disclosures },
    };
    inline for (suites, args) |suite, path| {
        const name, const checkStatic, const checkLive = suite;
        var site = try tabs.Site.init(init, path);
        defer site.deinit();
        try checkStatic(&browser, &site);
        std.debug.print("{s} without scripts passed\n", .{name});
        try checkLive(&browser, &site);
        std.debug.print("{s} offline passed\n", .{name});
    }
}
