//! The command palette, popovers and toasts, with the real Wasm router.
//! Arguments: the sites of examples/commands.zig and of tests/components_empty_select.zig,
//! _disclosures.zig, _headerless.zig, _high_ids.zig and _command_free.zig, built with the base `./`.

const std = @import("std");
const loupe = @import("loupe");
const tabs = @import("tab.zig");
const Tab = tabs.Tab;

const origin = "http://localhost/";
const launcher = "role('button', 'Commands')";
const query = "role('combobox')";
const no_dialog = "role('dialog').length === 0";

fn commands(browser: *loupe.Browser, site: *tabs.Site, is_live: bool) !void {
    const tab = try Tab.open(browser, .{ .has_scripts = is_live, .width = 360, .height = 640, .script = tabs.fake_clock, .route = .of(site) });
    defer tab.close();
    try tab.goto(origin);
    if (!is_live) {
        try tab.is("all('[data-burin-commands]').length === 0", .{});
        try tab.click("id(2)");
        return tab.title("Archive");
    }

    try tab.until("shown(one(role('button', 'Commands')))", .{});
    try tab.run(
        \\async () => {
        \\  window.sameDocument = true;
        \\  const { BurinDomHost, BurinWebGL2Island } = await import("/burin_dom.mjs");
        \\  const root = document.createElement("div"), canvas = document.createElement("canvas");
        \\  document.body.append(root);
        \\  canvas.dataset.nodeId = canvas.dataset.burinIslandId = "700";
        \\  canvas.style.cssText = "width:100%;height:60px";
        \\  root.append(canvas);
        \\  const host = new BurinDomHost({ root });
        \\  const island = new BurinWebGL2Island(canvas);
        \\  window.checkFrame = () => {
        \\    island.drawInstances(canvas.clientWidth, 60, new Uint8Array(), [0, 1, 0, 1]);
        \\    const pixel = new Uint8Array(4);
        \\    island.gl.readPixels(0, 0, 1, 1, island.gl.RGBA, island.gl.UNSIGNED_BYTE, pixel);
        \\    return host.islands.get(700) === canvas && pixel[1] === 255;
        \\  };
        \\  window.releaseSurface = () => { island.destroy(); host.destroy(); root.remove(); };
        \\}
    , .{});
    try tab.is("checkFrame()", .{});
    const query_has_focus = "focused(role('combobox'))";
    const launcher_has_focus = "focused(role('button', 'Commands'))";
    const toast = "one('[data-burin-commands=toast]')";
    try tab.fill("id(3)", "draft");
    try tab.pressOn("id(3)", "ArrowUp");
    // Native Control+K edits text on macOS. Check that Burin leaves the
    // editor event unconsumed without invoking an OS-specific binding.
    try tab.is("id(3).dispatchEvent(new KeyboardEvent('keydown', { bubbles: true, cancelable: true, key: 'k', ctrlKey: true }))", .{});
    try tab.until("focused(id(3)) && role('dialog').length === 0", .{});
    try tab.click(launcher);
    try tab.until(query_has_focus, .{});
    try tab.until("role('option').length === 4", .{});
    try tab.is("checkFrame()", .{});
    try tab.until("role('option').at(-1).getAttribute('aria-disabled') === 'true' && all('kbd', role('option').at(-1)).length === 0", .{});
    try tab.clickAnyway("role('option').at(-1)");
    try tab.until("shown(one(role('combobox')))", .{});
    try tab.fill(query, "oar");
    try tab.until("role('option').length === 1 && role('option')[0].textContent.includes('Open archive')", .{});
    try tab.fill(query, "é漢");
    try tab.until("role('option').length === 0", .{});
    try tab.fill(query, "");
    try tab.until("role('option').length === 4", .{});
    try tab.run(
        \\() => {
        \\  const el = one(role("combobox"));
        \\  el.dispatchEvent(new KeyboardEvent("keydown", { bubbles: true, cancelable: true, composed: true, key: "Enter", isComposing: true }));
        \\  el.dispatchEvent(new KeyboardEvent("keydown", { bubbles: true, cancelable: true, composed: true, key: "ArrowDown", repeat: true }));
        \\}
    , .{});
    try tab.until("role('option')[0].getAttribute('aria-selected') === 'true'", .{});
    try tab.pressOn(query, "ArrowDown");
    try tab.until("role('option')[1].getAttribute('aria-selected') === 'true'", .{});
    try tab.press("Enter");
    try tab.until("one(role('dialog', 'Details')).textContent.includes('Saved locally.') && role('option').length === 1", .{});
    try tab.click("role('option')[0]");
    try tab.until(toast ++ ".textContent.includes('Saved')", .{});
    const dismiss = "role('button', undefined, " ++ toast ++ ")";
    try tab.click(dismiss);
    try tab.until("!shown(" ++ toast ++ ") && id(3).value === 'draft'", .{});

    try tab.focus(launcher);
    try tab.press("Control+d");
    try tab.until("role('dialog', 'Details').length === 1", .{});
    try tab.is("(() => { const box = one(role('dialog')).getBoundingClientRect(); return box.x >= 0 && box.x <= 360 - box.width; })()", .{});
    try tab.clickAt(1, 1);
    try tab.until(no_dialog ++ " && " ++ launcher_has_focus, .{});
    try tab.press("Meta+k");
    try tab.until(query_has_focus, .{});
    try tab.press("Escape");
    try tab.until(launcher_has_focus, .{});
    try tab.run(
        \\() => {
        \\  window.pushes = [];
        \\  new MutationObserver((records) => { for (const record of records) for (const node of record.addedNodes) pushes.push(node.textContent); })
        \\    .observe(one("[data-burin-commands=announcement]"), { childList: true });
        \\}
    , .{});
    // Two toasts in a row: the dismissal of the first must not end the second.
    try tab.press("Control+n");
    try tab.until(toast ++ ".textContent.includes('Saved')", .{});
    try tab.run("() => { window.oldDismiss = one(" ++ dismiss ++ "); skipTime(2000); }", .{});
    try tab.press("Control+n");
    try tab.run("oldDismiss.click()", .{});
    try tab.until("shown(" ++ toast ++ ")", .{});
    try tab.run("skipTime(500)", .{});
    try tab.click(dismiss);
    try tab.until("shown(" ++ toast ++ ")", .{});
    try tab.run("skipTime(600)", .{});
    try tab.until("!shown(" ++ toast ++ ")", .{});
    try tab.is("same(pushes, ['Saved', 'Saved'])", .{});

    try tab.focus("id(2)");
    try tab.press("Control+k");
    try tab.until(query_has_focus, .{});
    try tab.press("Escape");
    try tab.until("focused(id(2))", .{});
    try tab.run("() => { const link = id(2), details = document.createElement('details'); link.before(details); details.append(link); }", .{});
    try tab.click(launcher);
    try tab.until("role('option')[0].getAttribute('aria-disabled') === 'true'", .{});
    try tab.pressOn(query, "Escape");
    try tab.run("() => { id(2).parentElement.open = true; }", .{});
    try tab.click(launcher);
    try tab.until("role('option')[0].getAttribute('aria-selected') === 'true'", .{});
    try tab.pressOn(query, "Escape");
    // Reuse the existing action ID to exercise the host's select adapter.
    try tab.run(
        \\() => {
        \\  const link = id(2), select = document.createElement("select");
        \\  link.parentElement.replaceWith(link);
        \\  select.dataset.burinId = "2";
        \\  select.add(new Option("Alpha", "a"));
        \\  select.add(new Option("Bravo", "b"));
        \\  window.changes = [];
        \\  select.onchange = () => window.changes.push(select.value);
        \\  document.body.prepend(select);
        \\}
    , .{});
    try tab.focus(launcher);
    try tab.press("Control+j");
    try tab.press("Control+j");
    try tab.is("same(changes, ['b', 'a'])", .{});
    try tab.run("document.body.firstElementChild.remove()", .{});
    try tab.press("Control+k");
    try tab.fill(query, "arch");
    try tab.until("role('option').length === 1", .{});
    try tab.pressOn(query, "Enter");
    try tab.title("Archive");
    try tab.until(no_dialog, .{});
    try tab.click(launcher);
    try tab.until(query_has_focus, .{});
    try tab.back();
    try tab.title("Inbox");
    try tab.until(no_dialog, .{});
    try tab.press("Control+j");
    try tab.title("Archive");
    try tab.is("sameDocument && checkFrame()", .{});
    try tab.run("releaseSurface()", .{});
    try tab.noErrors();
}

fn emptySelect(browser: *loupe.Browser, site: *tabs.Site, is_live: bool) !void {
    const tab = try Tab.open(browser, .{ .has_scripts = is_live, .width = 599, .height = 700, .route = .of(site) });
    defer tab.close();
    try tab.goto(origin);
    if (is_live) try tab.ready();
    try tab.until("!enabled(one('form [name=absent]')) && enabled(one('form [name=blank]'))", .{});
    try tab.pressOn("'form [name=sort]'", "Tab");
    try tab.until("focused('form [name=blank]')", .{});
    try tab.is(
        \\() => {
        \\  const form = one("form"), needed = form.elements.namedItem("needed"), data = new FormData(form);
        \\  return needed.options.length === 0 && needed.validity.valueMissing && !form.checkValidity() &&
        \\    !data.has("absent") && !data.has("needed") && data.get("blank") === "";
        \\}
    , .{});
    if (!is_live) {
        try tab.click("role('button', 'Save')");
        // The empty choice is required, so nothing may be sent.
        try tab.sleep(100);
        try tab.address(origin);
        return tab.expect(tab.requests.items.len == tab.countRequests("GET", "") and tab.countDocuments("") == 1, "the form was sent", .{});
    }
    try tab.click(launcher);
    try tab.until("['Cycle absent', 'Cycle needed'].every((name) => !enabled(one(role('option', name))))", .{});
    try tab.until("one(role('option', 'Cycle sort')).getAttribute('aria-selected') === 'true'", .{});
    try tab.pressOn("role('combobox', undefined, one(role('dialog')))", "Enter");
    try tab.until("one('form [name=sort]').value === 'date'", .{});
    try tab.noErrors();
}

fn disclosures(browser: *loupe.Browser, site: *tabs.Site, is_live: bool) !void {
    const tab = try Tab.open(browser, .{ .has_scripts = is_live, .width = 400, .height = 700, .route = .of(site) });
    defer tab.close();
    const outer = "'details > summary[data-burin-id=\"2\"]'";
    const inner = "'details details > summary[data-burin-id=\"3\"]'";
    try tab.goto(origin);
    if (is_live) try tab.ready();
    try tab.until("norm(one('details > summary[data-burin-id=\"2\"]').textContent) === 'Settings' && norm(one('details details > summary[data-burin-id=\"3\"]').textContent) === 'Preferences'", .{});
    try tab.is("all('details[open]').length === 0", .{});
    const note = "role('textbox', 'Note')";
    if (!is_live) {
        try tab.is("all('[data-burin-commands]').length === 0", .{});
        try tab.click(outer);
        try tab.click(inner);
        try tab.until("shown(one(role('textbox', 'Note')))", .{});
        try tab.click(outer);
        return tab.until("role('textbox', 'Note').length === 0", .{});
    }

    const search = "role('combobox', undefined, one(role('dialog')))";
    const preferences_off = "!enabled(one(role('option', 'Toggle preferences')))";
    const cycle_off = "!enabled(one(role('option', 'Cycle sort')))";
    // Disabled commands precede the first reachable summary in the palette.
    try tab.click(launcher);
    try tab.until(preferences_off ++ " && " ++ cycle_off ++ " && one(role('option', 'Toggle settings')).getAttribute('aria-selected') === 'true'", .{});
    try tab.pressOn(search, "Enter");
    try tab.until("shown(one('details details > summary[data-burin-id=\"3\"]'))", .{});
    try tab.click(launcher);
    try tab.until(cycle_off ++ " && one(role('option', 'Toggle preferences')).getAttribute('aria-selected') === 'true'", .{});
    try tab.pressOn(search, "Enter");
    try tab.fill(note, "draft");

    // Leave the inner details open while its ancestor blocks both shortcuts.
    try tab.click(outer);
    try tab.until("all('details:not([open]) > details[open]').length === 1", .{});
    try tab.click(launcher);
    try tab.until(preferences_off ++ " && " ++ cycle_off, .{});
    try tab.pressOn(search, "Escape");
    try tab.pressOn(launcher, "Control+i");
    try tab.pressOn(launcher, "Control+j");
    try tab.until("all('details details[open]').length === 1 && one('select[data-burin-id=\"5\"]').value === 'name'", .{});
    try tab.pressOn(launcher, "Control+e");
    try tab.until("one(role('textbox', 'Note')).value === 'draft'", .{});
    try tab.click(launcher);
    try tab.until("(() => { const el = one(role('option', 'Cycle sort')); return el.getAttribute('aria-selected') === 'true' && one(role('combobox', undefined, one(role('dialog')))).getAttribute('aria-activedescendant') === el.id; })()", .{});
    try tab.pressOn(search, "Escape");
    try tab.pressOn(launcher, "Control+j");
    try tab.until("one('select[data-burin-id=\"5\"]').value === 'date' && one(role('textbox', 'Note')).value === 'draft'", .{});
    try tab.noErrors();
}

fn headerless(browser: *loupe.Browser, site: *tabs.Site) !void {
    const tab = try Tab.open(browser, .{ .width = 240, .height = 700, .route = .of(site) });
    defer tab.close();
    try tab.goto(origin);
    try tab.until("shown(one('[data-burin-commands=launcher]'))", .{});
    // The launcher must not cover the field.
    try tab.is("(() => { const el = one('input[name=note]'), box = el.getBoundingClientRect(); return document.elementFromPoint(box.right - 8, box.y + box.height / 2) === el; })()", .{});
    try tab.click("'[data-burin-commands=launcher]'");
    try tab.until("focused(role('combobox'))", .{});
    try tab.noErrors();
}

const has_unique_ids =
    \\() => {
    \\  const ids = all("[id]").map((el) => el.id);
    \\  if (new Set(ids).size !== ids.length) return false;
    \\  for (const el of all("[data-burin-commands]")) for (const key of ["aria-labelledby", "aria-controls", "aria-activedescendant"]) {
    \\    const id = el.getAttribute(key);
    \\    if (id && !document.querySelector("dialog[data-burin-commands]").contains(document.getElementById(id))) return false;
    \\  }
    \\  return true;
    \\}
;

/// IDs above the signed 32-bit range survive shortcuts, focus and anchoring.
fn highIds(browser: *loupe.Browser, site: *tabs.Site) !void {
    const tab = try Tab.open(browser, .{ .width = 400, .height = 700, .route = .of(site) });
    defer tab.close();
    try tab.goto(origin);
    try tab.run("window.sameHighIdDocument = true", .{});
    try tab.until("shown(one(role('button', 'Commands')))", .{});
    try tab.is(has_unique_ids, .{});
    try tab.click(launcher);
    try tab.until("role('option').length >= 2 && role('option').slice(0, 2).every((el) => el.getAttribute('aria-disabled') !== 'true')", .{});
    try tab.is(has_unique_ids, .{});
    try tab.click("role('option')[1]");
    try tab.until("id(2147483649).checked", .{});
    try tab.focus("id(2147483649)");
    try tab.press("Control+k");
    try tab.until("focused(role('combobox')) && id(2147483649).checked", .{});
    try tab.press("Escape");
    try tab.until("focused(id(2147483649)) && id(2147483649).checked", .{});
    try tab.focus(launcher);
    try tab.press("Control+e");
    try tab.until("!id(2147483649).checked", .{});
    // High IDs must also survive native focus synchronization and anchoring.
    try tab.focus("id(4294967295)");
    try tab.run("one(role('button', 'Commands')).click()", .{});
    try tab.pressOn(query, "Escape");
    try tab.until("focused(id(4294967295))", .{});
    try tab.focus(launcher);
    try tab.press("Control+d");
    try tab.until("role('dialog', 'Details').length === 1", .{});
    try tab.is(
        \\() => {
        \\  const anchor = id(4294967295).getBoundingClientRect(), box = one(role("dialog")).getBoundingClientRect(), below = anchor.bottom + 8;
        \\  const top = below + box.height <= 692 ? below : anchor.y - box.height - 8;
        \\  return near(box.x, Math.max(8, Math.min(anchor.x, 400 - box.width - 8)), 1.01) && near(box.y, Math.max(8, Math.min(top, 700 - box.height - 8)), 1.01);
        \\}
    , .{});
    try tab.press("Escape");
    try tab.click(launcher);
    try tab.click("role('option')[0]");
    try tab.title("Archive");
    try tab.is(has_unique_ids, .{});
    try tab.is("sameHighIdDocument", .{});
    try tab.back();
    try tab.title("Home");
    try tab.focus(launcher);
    try tab.press("Control+j");
    try tab.title("Archive");
    try tab.is(has_unique_ids, .{});
    try tab.is("sameHighIdDocument", .{});
    try tab.noErrors();
}

/// Serves pages, router and module that need not belong together.
const Mixed = struct {
    site: *tabs.Site,
    page: []const u8,
    script: []const u8,
    module: []const u8,

    pub fn route(self: *Mixed, request: tabs.Request) !tabs.Action {
        const path = request.path();
        if (std.mem.eql(u8, path, "/")) return .{ .respond = .{ .body = self.page } };
        if (std.mem.eql(u8, path, "/_burin/views.wasm")) return .{ .respond = .{ .content_type = "application/wasm", .body = self.module } };
        if (std.mem.eql(u8, path, "/_burin/navigation-v1.js")) return .{ .respond = .{ .content_type = "text/javascript", .body = self.script } };
        return self.site.route(request);
    }
};

/// Commands need the module that the page was generated with.
fn mismatchedCommands(browser: *loupe.Browser, init: std.process.Init, site: *tabs.Site, plain: *tabs.Site) !void {
    const arena = init.arena.allocator();
    const read = struct {
        fn read(from: *tabs.Site, name: []const u8) ![]const u8 {
            const action = try from.file(name);
            return if (action.respond.status == 200) action.respond.body else error.FileNotFound;
        }
    }.read;
    const page = try arena.dupe(u8, try read(site, "index.html"));
    const wasm = try arena.dupe(u8, try read(site, "_burin/views.wasm"));
    const script = try std.mem.concat(arena, u8, &.{ "window.bootstrap = ", try read(site, "_burin/navigation-v1.js") });
    const plain_page = try arena.dupe(u8, try read(plain, "index.html"));
    const plain_wasm = try arena.dupe(u8, try read(plain, "_burin/views.wasm"));
    const other = try std.mem.replaceOwned(u8, arena, wasm, "Open archive", "Open account");
    if (std.mem.eql(u8, other, wasm)) return error.UnchangedModule;
    const without_digest = try std.mem.replaceOwned(u8, arena, page, "data-burin-wasm", "data-old");

    // The page names its own module. Put the digest of the other one there.
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(plain_wasm, &digest, .{});
    var encoded: [44]u8 = undefined;
    const stale = try arena.dupe(u8, page);
    var from: usize = 0;
    while (std.mem.findPos(u8, stale, from, "sha256-")) |at| : (from = at + 1) @memcpy(stale[at + "sha256-".len ..][0..44], std.base64.standard.Encoder.encode(&encoded, &digest));
    if (from == 0) return error.MissingDigest;

    const Case = struct { []const u8, []const u8, bool };
    for ([_]Case{
        .{ page, other, false },
        .{ without_digest, wasm, false },
        .{ without_digest, plain_wasm, false },
        .{ stale, plain_wasm, false },
        .{ try std.mem.replaceOwned(u8, arena, plain_page, "data-burin-wasm", "data-old"), plain_wasm, true },
    }) |case| {
        var mixed: Mixed = .{ .site = site, .page = case[0], .script = script, .module = case[1] };
        const is_activated = case[2];
        const tab = try Tab.open(browser, .{ .route = .of(&mixed) });
        defer tab.close();
        try tab.goto(origin);
        try tab.until("window.bootstrap !== undefined", .{});
        try tab.run("window.bootstrap.then(() => 0)", .{});
        try tab.until("(count) => all('[data-burin-commands]').length === 0 && all('[data-burin-ready]').length === count", .{@intFromBool(is_activated)});
        try tab.run("window.samePlainDocument = true", .{});
        try tab.click("id(2)");
        try tab.title("Archive");
        if (is_activated) try tab.is("samePlainDocument", .{});
    }
}

pub fn main(init: std.process.Init) !void {
    const args = try tabs.arguments(init, 6);
    var sites: [6]tabs.Site = undefined;
    for (&sites, args) |*site, path| site.* = try .init(init, path);
    defer for (&sites) |*site| site.deinit();
    sites[0].extra = &.{.{ "burin_dom.mjs", "hosts/web/burin_dom.mjs" }};
    var browser = try tabs.launch(init);
    defer browser.deinit();
    for ([_]bool{ false, true }) |is_live| {
        try commands(&browser, &sites[0], is_live);
        try emptySelect(&browser, &sites[1], is_live);
        try disclosures(&browser, &sites[2], is_live);
        std.debug.print("commands, empty choices and disclosures {s} passed\n", .{if (is_live) "with Wasm" else "as HTML"});
    }
    try headerless(&browser, &sites[3]);
    std.debug.print("headerless passed\n", .{});
    try highIds(&browser, &sites[4]);
    std.debug.print("high IDs passed\n", .{});
    try mismatchedCommands(&browser, init, &sites[0], &sites[5]);
    std.debug.print("mismatched modules passed\n", .{});
}
