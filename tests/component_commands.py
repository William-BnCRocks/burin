"""Exercise the generated commands example with its real Zig Wasm router."""
import os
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
        page.keyboard.press("Control+n")
        expect(toast).to_contain_text("Saved")
        page.clock.fast_forward(2000)
        page.keyboard.press("Control+n")
        page.clock.fast_forward(500)
        toast.get_by_role("button").click()
        expect(toast).to_be_visible()
        page.clock.fast_forward(600)
        expect(toast).to_be_hidden()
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


if __name__ == "__main__":
    with sync_playwright() as driver:
        browser = driver.chromium.launch(executable_path=os.getenv("CHROME"))
        commands(browser)
        browser.close()
