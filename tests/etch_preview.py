"""Run after zig build etch-preview "-Dcomponent-app=tests/etch_preview_fixture.zig" -Dsluice=false -j1."""
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import os
import re
import time
from threading import Thread

from playwright.sync_api import expect, sync_playwright


class Preview(SimpleHTTPRequestHandler):
    stalls = 1

    def do_GET(self):
        # A late stylesheet must not be reported as a permanent visual mismatch.
        if self.path == "/_burin/components.css":
            time.sleep(0.4)
            try:
                return super().do_GET()
            except (BrokenPipeError, ConnectionResetError):
                # Reprojection can discard a pane while its sheet is delayed.
                return
        # The first visit outlives the tester's bound and the retry succeeds.
        if self.path == "/slow.html":
            if Preview.stalls:
                Preview.stalls -= 1
                time.sleep(6.5)
                return  # The client aborted. Do not write to the closed socket.
            self.path = "/saved.html"
        # A successful HTML page that is not a Burin document.
        if self.path == "/plain.html":
            body = b"<!doctype html><title>Plain</title><p>Plain page</p>"
            self.send_response(200)
            self.send_header("Content-Type", "text/html")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        return super().do_GET()

    def log_message(self, *args):
        pass

    def guess_type(self, path):
        if path.endswith("/_burin/tester"):
            return "text/html"
        return super().guess_type(path)


def panes(page, widths):
    frames = page.locator("main iframe")
    expect(frames).to_have_count(3)
    assert frames.evaluate_all("fs => fs.map(f => f.contentWindow.innerWidth)") == widths
    views = [frames.nth(i).content_frame for i in range(3)]
    for view, width in zip(views, widths):
        expect(view.locator("script")).to_have_count(0)
        captions = view.locator('[data-burin-layer="captions"]')
        expect(captions).to_have_count(2)
        expect(captions.nth(int(width >= 860))).to_be_visible()
        expect(captions.nth(int(width < 860))).to_be_hidden()
        # Exactly one caption layer paints its text on either side of the bound.
        shown = view.locator('[data-burin-layer="captions"] > *').evaluate_all("""nodes => nodes.filter(n =>
            n.checkVisibility({opacityProperty: true, visibilityProperty: true})).map(n => n.innerText)""")
        assert len(shown) == 1 and shown[0] in ("Mint", "Rose", "Sky"), (width, shown)
        boundary = view.get_by_text("Boundary", exact=True)
        expect(boundary).to_have_count(1)
        expect(boundary).to_be_visible(visible=width == 860)
    return views


def slide(page, views, index):
    expect(page.locator("footer")).to_have_text(re.compile(fr"Slide {index + 1} of 3.*Verified"))
    label = ("Mint", "Rose", "Sky")[index]
    for view in views:
        images = view.locator('[data-burin-layer="images"]:visible > *')
        expect(images.nth(index)).to_have_css("opacity", "1")
        captions = view.locator('[data-burin-layer="captions"]:visible > *')
        assert captions.evaluate_all("""nodes => nodes.filter(n =>
            n.checkVisibility({opacityProperty: true, visibilityProperty: true})).map(n => n.innerText)""") == [label]
        dots = view.locator('[data-burin-layer="dots"]:visible > span')
        active = dots.evaluate_all("""nodes => nodes.map(n =>
            Number(getComputedStyle(n, '::before').opacity) > 0.99)""")
        assert active == [i == index for i in range(3)], active
        expect(dots.locator(":checked")).to_have_attribute("aria-label", label)


def edits(views):
    for view in views:
        expect(view.get_by_label("Title")).to_have_value("Sample")
        expect(view.get_by_label("Note")).to_have_value("A & B")
        expect(view.get_by_label("Keep")).to_be_checked()


def disclosures(views, details, credits):
    for view in views:
        expect(view.locator("details").nth(0)).to_have_js_property("open", details)
        expect(view.locator("details").nth(1)).to_have_js_property("open", credits)
        expect(view.get_by_text("Swatch notes")).to_be_visible(visible=details)
        expect(view.get_by_text("Palette credits")).to_be_visible(visible=credits)


def compose(view, text):
    # Confirm the final edit without a noncomposing input or a blur.
    view.get_by_label("Title").evaluate("""(node, text) => {
        node.focus();
        node.dispatchEvent(new CompositionEvent("compositionstart", {bubbles: true}));
        node.value = text;
        node.dispatchEvent(new InputEvent("input", {bubbles: true, isComposing: true, data: text}));
        node.dispatchEvent(new CompositionEvent("compositionend", {bubbles: true, data: text}));
    }""", text)


def check(browser, base):
    page = browser.new_page(reduced_motion="reduce")
    requests, errors = [], []
    page.on("pageerror", lambda error: errors.append(str(error)))

    def local_only(route):
        request = route.request
        if not request.url.startswith(base + "/"):
            return route.abort()
        path = request.url.removeprefix(base)
        if not path.startswith("/_burin/"):
            requests.append((request.method, path))
        route.continue_()

    page.route("**/*", local_only)
    page.goto(base + "/_burin/tester")
    expect(page.locator("footer")).to_contain_text("Verified")
    views = panes(page, [1440, 768, 390])
    slide(page, views, 0)
    disclosures(views, False, True)
    views[0].get_by_text("Details", exact=True).click()
    disclosures(views, True, True)
    views[2].get_by_text("Credits", exact=True).click()
    disclosures(views, True, False)
    # Delivered states must not echo back into another round of toggles.
    page.wait_for_timeout(300)
    disclosures(views, True, False)
    compose(views[1], "東京")
    for view in views:
        expect(view.get_by_label("Title")).to_have_value("東京")
    expect(views[1].get_by_label("Title")).to_be_focused()
    views[0].get_by_label("Title").fill("Sample")
    views[1].get_by_label("Note").fill("A & B")
    views[2].get_by_label("Keep").check()
    edits(views)
    views[2].get_by_role("radio", name="Rose").click()
    slide(page, views, 1)

    page.locator("#sizes").select_option(label="859×900, 860×900, 861×900")
    views = panes(page, [859, 860, 861])
    edits(views)
    disclosures(views, True, False)
    slide(page, views, 1)
    # The clock verifies each pane as it advances. Inspect after it stops so a
    # later step cannot race the per-pane checks.
    footer = page.locator("footer")
    page.emulate_media(reduced_motion="no-preference")
    expect(footer).to_have_text(re.compile(r"Slide 3 of 3.*Verified"))
    expect(footer).to_have_text(re.compile(r"Slide 1 of 3.*Verified"))
    page.emulate_media(reduced_motion="reduce")
    views[2].locator('[data-burin-layer="dots"]:visible > span').first.click()
    slide(page, views, 0)

    # Re-select the current slide to run verification on a damaged projection.
    views[1].locator('[data-burin-layer="captions"]:visible').get_by_text("Mint").evaluate(
        "node => node.textContent = 'Changed'")
    # The active dot uses its other label to restart the native radio timeline.
    views[0].locator('[data-burin-layer="dots"]:visible > span').first.click()
    expect(page.locator("footer")).to_contain_text("Mismatch at 860px · captions")
    initial = [("GET", "/")]
    assert requests == initial, requests
    views[1].get_by_role("button", name="Save").click()
    for view in views:
        expect(view.get_by_role("heading", name="Saved")).to_be_visible()
    saved = "/saved.html?title=Sample&note=A+%26+B&keep=yes&action=save"
    assert requests == initial + [("GET", saved)], requests

    page.get_by_role("button", name="Back").click()
    expect(page.locator("footer")).to_contain_text("Verified")
    assert requests[-1] == ("GET", "/")
    views[0].get_by_label("Title").fill("Kept")
    for view in views:
        expect(view.get_by_label("Title")).to_have_value("Kept")
    path = page.get_by_label("App path")
    # Neither an error status nor a non-Burin page replaces the projection or its edit.
    for target, message in (("/missing.html", "The app returned HTTP 404."),
                            ("/plain.html", "Expected a script-free Burin document.")):
        path.fill(target)
        path.press("Enter")
        expect(footer).to_have_text(message)
        for view in views:
            title = view.get_by_label("Title")
            expect(title).to_be_visible()
            expect(title).to_have_value("Kept")
    # A failed request keeps the previous projection usable and the clock can
    # also drive a page with no radio group to carry the active slide.
    path.fill("/automatic.html")
    path.press("Enter")
    expect(page.locator("footer")).to_contain_text("Slide 1 of 3")
    for view in views:
        expect(view.get_by_role("radio")).to_have_count(0)
    page.emulate_media(reduced_motion="no-preference")
    expect(page.locator("footer")).to_have_text(re.compile(r"Slide 2 of 3.*Verified"))
    page.emulate_media(reduced_motion="reduce")
    # Two caption groups with different text verify against themselves.
    for view in views:
        expect(view.get_by_text("Rose", exact=True)).to_be_visible()
        expect(view.get_by_text("Mint", exact=True)).to_be_hidden()
        expect(view.get_by_text("Two", exact=True)).to_be_visible()
        expect(view.get_by_text("One", exact=True)).to_be_hidden()
    history = initial + [("GET", saved), ("GET", "/"), ("GET", "/missing.html"), ("GET", "/plain.html"),
                         ("GET", "/automatic.html")]
    assert requests == history, requests

    # A stuck visit shows that it is busy, refuses overlapping visits, then
    # gives up within its bound and leaves the current page for a retry.
    path.fill("/slow.html")
    path.press("Enter")
    expect(footer).to_contain_text("Loading /slow.html")
    expect(page.locator("main")).to_have_attribute("aria-busy", "true")
    page.get_by_role("button", name="Home").click()
    expect(footer).to_contain_text("Still loading /slow.html")
    expect(footer).to_contain_text("Timed out loading /slow.html", timeout=8000)
    expect(page.locator("main")).not_to_have_attribute("aria-busy", "true")
    for view in views:
        expect(view.get_by_text("Rose", exact=True)).to_be_visible()
    assert requests == history + [("GET", "/slow.html")], requests
    path.press("Enter")
    for view in views:
        expect(view.get_by_role("heading", name="Saved")).to_be_visible()
    expect(footer).not_to_contain_text("Loading")
    assert requests == history + [("GET", "/slow.html")] * 2, requests
    assert not errors, errors
    page.close()


if __name__ == "__main__":
    root = Path("zig-out/etch-preview")
    # Initializing the compositor statically used to ship 1.5 MB of empty storage.
    wasm = (root / "_burin/tester.wasm").read_bytes()
    assert bytes(1024 * 1024) not in wasm, "The preview embeds a zero-filled session"
    handler = partial(Preview, directory=str(root))
    with ThreadingHTTPServer(("127.0.0.1", 0), handler) as server, sync_playwright() as pw:
        Thread(target=server.serve_forever, daemon=True).start()
        try:
            browser = pw.chromium.launch(executable_path=os.getenv("CHROME"))
            check(browser, f"http://127.0.0.1:{server.server_port}")
            browser.close()
        finally:
            server.shutdown()
