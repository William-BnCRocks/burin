"""Exercise the generated commands example with its real Zig Wasm router."""
import os
import base64
import hashlib
import re
import subprocess
from pathlib import Path

from playwright.sync_api import expect, sync_playwright


def commands(browser):
    root = Path("zig-out/commands")
    origin = "http://localhost/"
    paths = {origin + path.relative_to(root).as_posix(): path
             for path in root.rglob("*") if path.is_file()}
    paths[origin] = root / "index.html"
    paths[origin + "burin_dom.mjs"] = Path("hosts/web/burin_dom.mjs")

    def serve(route):
        path = paths.get(route.request.url)
        if not path:
            return route.fulfill(status=404)
        types = {".wasm": "application/wasm", ".mjs": "text/javascript"}
        route.fulfill(path=path, content_type=types.get(path.suffix))

    for live in (False, True):
        page = browser.new_page(java_script_enabled=live, viewport={"width": 360, "height": 640})
        page.set_default_timeout(5000)
        errors = []
        page.on("pageerror", lambda error: errors.append(str(error)))
        page.route("**/*", serve)
        if live:
            page.clock.install()
        page.goto(origin)
        launcher = page.get_by_role("button", name="Commands", exact=True)
        if not live:
            expect(page.locator("[data-burin-commands]")).to_have_count(0)
            page.locator('[data-burin-id="2"]').click()
            expect(page).to_have_title("Archive")
            page.close()
            continue

        expect(launcher).to_be_visible()
        page.evaluate("""async () => {
            window.sameDocument = true;
            const { BurinDomHost, BurinWebGL2Island } = await import('/burin_dom.mjs');
            const root = document.createElement('div');
            document.body.append(root);
            const canvas = document.createElement('canvas');
            canvas.dataset.nodeId = '700';
            canvas.dataset.burinIslandId = '700';
            canvas.style.cssText = 'width:100%;height:60px';
            root.append(canvas);
            const host = new BurinDomHost({root});
            const island = new BurinWebGL2Island(canvas);
            window.checkFrame = () => {
                island.drawInstances(canvas.clientWidth, 60, new Uint8Array(), [0,1,0,1]);
                const pixel = new Uint8Array(4);
                island.gl.readPixels(0,0,1,1,island.gl.RGBA,island.gl.UNSIGNED_BYTE,pixel);
                return host.islands.get(700) === canvas && pixel[1] === 255;
            };
            window.releaseSurface = () => { island.destroy(); host.destroy(); root.remove(); };
        }""")
        assert page.evaluate("checkFrame()")
        query = page.get_by_role("combobox")
        items = page.get_by_role("option")
        overlay = page.get_by_role("dialog")
        toast = page.locator('[data-burin-commands="toast"]')
        field = page.locator('[data-burin-id="3"]')
        field.fill("draft")
        field.press("ArrowUp")
        # Native Control+K edits text on macOS. Check that Burin leaves the
        # editor event unconsumed without invoking an OS-specific binding.
        assert field.evaluate("""el => el.dispatchEvent(new KeyboardEvent("keydown", {
            bubbles: true, cancelable: true, key: "k", ctrlKey: true
        }))""")
        expect(field).to_be_focused()
        expect(overlay).to_have_count(0)
        launcher.click()
        expect(query).to_be_focused()
        expect(items).to_have_count(4)
        assert page.evaluate("checkFrame()")
        expect(items.last).to_have_attribute("aria-disabled", "true")
        expect(items.last.locator("kbd")).to_have_count(0)
        items.last.click(force=True)
        expect(query).to_be_visible()
        query.fill("oar")
        expect(items).to_have_count(1)
        expect(items.first).to_contain_text("Open archive")
        query.fill("é漢")
        expect(items).to_have_count(0)
        query.fill("")
        query.dispatch_event("keydown", {"key": "Enter", "isComposing": True})
        query.dispatch_event("keydown", {"key": "ArrowDown", "repeat": True})
        expect(items.first).to_have_attribute("aria-selected", "true")
        query.press("ArrowDown")
        expect(items.nth(1)).to_have_attribute("aria-selected", "true")
        query.press("Enter")
        expect(overlay).to_have_accessible_name("Details")
        expect(overlay).to_contain_text("Saved locally.")
        expect(items).to_have_count(1)
        items.first.click()
        expect(toast).to_contain_text("Saved")
        toast.get_by_role("button").click()
        expect(toast).to_be_hidden()
        expect(field).to_have_value("draft")

        launcher.focus()
        page.keyboard.press("Control+d")
        expect(overlay).to_have_accessible_name("Details")
        box = overlay.bounding_box()
        assert 0 <= box["x"] <= 360 - box["width"]
        page.mouse.click(1, 1)
        expect(overlay).to_have_count(0)
        expect(launcher).to_be_focused()
        page.keyboard.press("Meta+k")
        expect(query).to_be_focused()
        query.press("Escape")
        expect(launcher).to_be_focused()
        page.evaluate("""() => {
            window.pushes = [];
            new MutationObserver(records => {
                for (const record of records)
                    for (const node of record.addedNodes) pushes.push(node.textContent);
            }).observe(document.querySelector('[data-burin-commands="announcement"]'), {childList: true});
        }""")
        page.keyboard.press("Control+n")
        expect(toast).to_contain_text("Saved")
        old_dismiss = toast.get_by_role("button").element_handle()
        page.clock.fast_forward(2000)
        page.keyboard.press("Control+n")
        old_dismiss.evaluate("el => el.click()")
        expect(toast).to_be_visible()
        page.clock.fast_forward(500)
        toast.get_by_role("button").click()
        expect(toast).to_be_visible()
        page.clock.fast_forward(600)
        expect(toast).to_be_hidden()
        assert page.evaluate("pushes") == ["Saved", "Saved"]

        archive = page.locator('[data-burin-id="2"]')
        archive.focus()
        page.keyboard.press("Control+k")
        query.press("Escape")
        expect(archive).to_be_focused()
        archive.evaluate("""link => {
            const details = document.createElement("details");
            link.before(details);
            details.append(link);
        }""")
        launcher.click()
        expect(items.first).to_have_attribute("aria-disabled", "true")
        query.press("Escape")
        archive.evaluate("link => link.parentElement.open = true")
        launcher.click()
        expect(items.first).to_have_attribute("aria-selected", "true")
        query.press("Escape")
        archive.evaluate("link => link.parentElement.replaceWith(link)")
        # Reuse the existing action ID to exercise the host's select adapter.
        page.evaluate("""() => {
            const select = document.createElement("select");
            select.dataset.burinId = "2";
            select.add(new Option("Alpha", "a"));
            select.add(new Option("Bravo", "b"));
            window.changes = [];
            select.onchange = () => window.changes.push(select.value);
            document.body.prepend(select);
        }""")
        launcher.focus()
        page.keyboard.press("Control+j")
        page.keyboard.press("Control+j")
        assert page.evaluate("window.changes") == ["b", "a"]
        page.evaluate("document.body.firstElementChild.remove()")
        page.keyboard.press("Control+k")
        query.fill("arch")
        query.press("Enter")
        expect(page).to_have_title("Archive")
        expect(overlay).to_have_count(0)
        launcher.click()
        expect(query).to_be_focused()
        page.go_back()
        expect(page).to_have_title("Inbox")
        expect(overlay).to_have_count(0)
        page.keyboard.press("Control+j")
        expect(page).to_have_title("Archive")
        assert page.evaluate("window.sameDocument && checkFrame()")
        page.evaluate("releaseSurface()")
        assert not errors, errors
        page.close()


def unique_command_ids(page):
    assert page.evaluate("""() => {
        const ids = [...document.querySelectorAll('[id]')].map(el => el.id);
        if (new Set(ids).size !== ids.length) return false;
        for (const el of document.querySelectorAll('[data-burin-commands]')) {
            for (const key of ['aria-labelledby', 'aria-controls', 'aria-activedescendant']) {
                const id = el.getAttribute(key);
                if (id && !document.querySelector('dialog[data-burin-commands]').contains(document.getElementById(id))) return false;
            }
        }
        return true;
    }""")


def fixture_page(browser, name, width, *, live=True):
    subprocess.run([
        "zig", "build", "navigation", f"-Dcomponent-app=tests/components_{name}.zig",
        f"-Dout-dir={name}", "-Dbase-path=./", "-Dsluice=false", "-j2",
    ], check=True)
    root = Path("zig-out") / name
    page = browser.new_page(java_script_enabled=live, viewport={"width": width, "height": 700})
    errors = []
    page.on("pageerror", lambda error: errors.append(str(error)))

    def serve(route):
        path = route.request.url.split("/", 3)[-1] or "index.html"
        types = {".wasm": "application/wasm", ".js": "text/javascript"}
        target = root / path
        if not target.is_file():
            return route.fulfill(status=404)
        route.fulfill(path=target, content_type=types.get(target.suffix))

    page.route("**/*", serve)
    page.goto("http://localhost/")
    return page, errors


def empty_select(browser):
    for live in (False, True):
        page, errors = fixture_page(browser, "empty_select", 599, live=live)
        form = page.locator("form")
        sort = form.locator('[name="sort"]')
        blank = form.locator('[name="blank"]')
        expect(form.locator('[name="absent"]')).to_be_disabled()
        expect(blank).to_be_enabled()
        sort.press("Tab")
        expect(blank).to_be_focused()
        assert form.evaluate("""form => {
            const needed = form.elements.namedItem("needed");
            const data = new FormData(form);
            return needed.options.length === 0 && needed.validity.valueMissing &&
                !form.checkValidity() && !data.has("absent") && !data.has("needed") &&
                data.get("blank") === "";
        }""")
        if not live:
            form.get_by_role("button", name="Save").click()
            expect(page).to_have_url("http://localhost/")
        else:
            page.get_by_role("button", name="Commands", exact=True).click()
            dialog = page.get_by_role("dialog")
            for name in ("Cycle absent", "Cycle needed"):
                expect(dialog.get_by_role("option", name=name)).to_be_disabled()
            expect(dialog.get_by_role("option", name="Cycle sort")).to_have_attribute("aria-selected", "true")
            dialog.get_by_role("combobox").press("Enter")
            expect(sort).to_have_value("date")
        assert not errors, errors
        page.close()


def disclosures(browser):
    for live in (False, True):
        page, errors = fixture_page(browser, "disclosures", 400, live=live)
        outer = page.locator('details > summary[data-burin-id="2"]')
        inner = page.locator('details details > summary[data-burin-id="3"]')
        expect(outer).to_have_text("Settings")
        expect(inner).to_have_text("Preferences")
        expect(page.locator("details[open]")).to_have_count(0)
        note = page.get_by_role("textbox", name="Note")
        if not live:
            expect(page.locator("[data-burin-commands]")).to_have_count(0)
            outer.click()
            inner.click()
            expect(note).to_be_visible()
            outer.click()
            expect(note).to_be_hidden()
            page.close()
            continue

        launcher = page.get_by_role("button", name="Commands", exact=True)
        dialog = page.get_by_role("dialog")
        search = dialog.get_by_role("combobox")
        settings = dialog.get_by_role("option", name="Toggle settings")
        preferences = dialog.get_by_role("option", name="Toggle preferences")
        cycle = dialog.get_by_role("option", name="Cycle sort")
        sort = page.locator('select[data-burin-id="5"]')

        # Disabled commands precede the first reachable summary in the palette.
        launcher.click()
        expect(preferences).to_be_disabled()
        expect(cycle).to_be_disabled()
        expect(settings).to_have_attribute("aria-selected", "true")
        search.press("Enter")
        expect(inner).to_be_visible()
        launcher.click()
        expect(cycle).to_be_disabled()
        expect(preferences).to_have_attribute("aria-selected", "true")
        search.press("Enter")
        note.fill("draft")

        # Leave the inner details open while its ancestor blocks both shortcuts.
        outer.click()
        expect(page.locator("details:not([open]) > details[open]")).to_have_count(1)
        launcher.click()
        expect(preferences).to_be_disabled()
        expect(cycle).to_be_disabled()
        search.press("Escape")
        launcher.press("Control+i")
        launcher.press("Control+j")
        expect(page.locator("details details[open]")).to_have_count(1)
        expect(sort).to_have_value("name")
        launcher.press("Control+e")
        expect(note).to_have_value("draft")
        launcher.click()
        expect(cycle).to_have_attribute("aria-selected", "true")
        expect(search).to_have_attribute("aria-activedescendant", cycle.get_attribute("id"))
        search.press("Escape")
        launcher.press("Control+j")
        expect(sort).to_have_value("date")
        expect(note).to_have_value("draft")
        assert not errors, errors
        page.close()


def headerless(browser):
    page, errors = fixture_page(browser, "headerless", 240)
    launcher = page.locator('[data-burin-commands="launcher"]')
    expect(launcher).to_be_visible()
    note = page.locator('input[name="note"]')
    assert note.evaluate("""el => {
        const r = el.getBoundingClientRect();
        return document.elementFromPoint(r.right - 8, r.y + r.height / 2) === el;
    }""")
    launcher.click()
    expect(page.get_by_role("combobox")).to_be_focused()
    assert not errors, errors
    page.close()


def high_ids(browser):
    page, errors = fixture_page(browser, "high_ids", 400)
    page.evaluate("window.sameHighIdDocument = true")
    launcher = page.get_by_role("button", name="Commands", exact=True)
    expect(launcher).to_be_visible()
    unique_command_ids(page)
    items = page.get_by_role("option")
    launcher.click()
    unique_command_ids(page)
    expect(items.nth(0)).not_to_have_attribute("aria-disabled", "true")
    expect(items.nth(1)).not_to_have_attribute("aria-disabled", "true")
    items.nth(1).click()
    enabled = page.locator('[data-burin-id="2147483649"]')
    expect(enabled).to_be_checked()
    enabled.focus()
    page.keyboard.press("Control+k")
    search = page.get_by_role("combobox")
    expect(search).to_be_focused()
    expect(enabled).to_be_checked()
    search.press("Escape")
    expect(enabled).to_be_focused()
    expect(enabled).to_be_checked()
    launcher.focus()
    page.keyboard.press("Control+e")
    expect(enabled).not_to_be_checked()
    # High IDs must also survive native focus synchronization and anchoring.
    note = page.locator('[data-burin-id="4294967295"]')
    note.focus()
    launcher.evaluate("el => el.click()")
    page.get_by_role("combobox").press("Escape")
    expect(note).to_be_focused()
    launcher.focus()
    page.keyboard.press("Control+d")
    dialog = page.get_by_role("dialog")
    expect(dialog).to_have_accessible_name("Details")
    anchor = note.bounding_box()
    box = dialog.bounding_box()
    assert abs(box["x"] - max(8, min(anchor["x"], 400 - box["width"] - 8))) <= 1
    below = anchor["y"] + anchor["height"] + 8
    top = below if below + box["height"] <= 692 else anchor["y"] - box["height"] - 8
    assert abs(box["y"] - max(8, min(top, 700 - box["height"] - 8))) <= 1
    page.keyboard.press("Escape")
    launcher.click()
    items.first.click()
    expect(page).to_have_title("Archive")
    unique_command_ids(page)
    assert page.evaluate("window.sameHighIdDocument")
    page.go_back()
    expect(page).to_have_title("Home")
    launcher.focus()
    page.keyboard.press("Control+j")
    expect(page).to_have_title("Archive")
    unique_command_ids(page)
    assert page.evaluate("window.sameHighIdDocument")
    assert not errors, errors
    page.close()


def mismatched_commands(browser):
    subprocess.run([
        "zig", "build", "navigation", "-Dcomponent-app=tests/components_command_free.zig",
        "-Dout-dir=command-free", "-Dbase-path=./", "-Dsluice=false", "-j2",
    ], check=True)
    root = Path("zig-out/commands")
    html = (root / "index.html").read_text()
    script = (root / "_burin/navigation-v1.js").read_text()
    wasm = (root / "_burin/views.wasm").read_bytes()
    plain = Path("zig-out/command-free")
    plain_wasm = (plain / "_burin/views.wasm").read_bytes()
    other = wasm.replace(b"Open archive", b"Open account")
    assert other != wasm
    without_digest = html.replace("data-burin-wasm", "data-old")
    digest = "sha256-" + base64.b64encode(hashlib.sha256(plain_wasm).digest()).decode()
    stale_digest = re.sub(r'sha256-[A-Za-z0-9+/]{43}=', digest, html)
    cases = [
        (html, other, False),
        (without_digest, wasm, False),
        (without_digest, plain_wasm, False),
        (stale_digest, plain_wasm, False),
        ((plain / "index.html").read_text().replace("data-burin-wasm", "data-old"), plain_wasm, True),
    ]
    for document, module, activates in cases:
        page = browser.new_page()

        def serve(route):
            path = route.request.url.split("/", 3)[-1]
            if not path:
                return route.fulfill(body=document, content_type="text/html")
            if path == "_burin/views.wasm":
                return route.fulfill(body=module, content_type="application/wasm")
            if path == "_burin/navigation-v1.js":
                return route.fulfill(body="window.bootstrap = " + script, content_type="text/javascript")
            route.fulfill(path=root / path)

        page.route("**/*", serve)
        page.goto("http://localhost/")
        page.wait_for_function("window.bootstrap !== undefined")
        page.evaluate("window.bootstrap")
        expect(page.locator("[data-burin-commands]")).to_have_count(0)
        expect(page.locator("[data-burin-ready]")).to_have_count(int(activates))
        page.evaluate("window.samePlainDocument = true")
        page.locator('[data-burin-id="2"]').click()
        expect(page).to_have_title("Archive")
        if activates:
            assert page.evaluate("window.samePlainDocument")
        page.close()


if __name__ == "__main__":
    with sync_playwright() as driver:
        # Hosted workers need an explicit WebGL backend. These are correctness tests.
        args = ["--use-gl=angle", "--use-angle=swiftshader"] if os.getenv("GITHUB_ACTIONS") == "true" else []
        browser = driver.chromium.launch(executable_path=os.getenv("CHROME"), args=args)
        commands(browser)
        empty_select(browser)
        disclosures(browser)
        headerless(browser)
        high_ids(browser)
        mismatched_commands(browser)
        browser.close()
