"""Run after zig build etch-preview -Dcomponent-app=tests/etch_preview_fixture.zig -Dsluice=false -j1."""
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
import os
import re
import time
from threading import Thread

from playwright.sync_api import expect, sync_playwright


class Preview(SimpleHTTPRequestHandler):
    def do_GET(self):
        # A late stylesheet must not be reported as a permanent visual mismatch.
        if self.path == "/_burin/components.css":
            time.sleep(0.4)
        return super().do_GET()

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
    views[0].get_by_label("Title").fill("Sample")
    views[1].get_by_label("Note").fill("A & B")
    views[2].get_by_label("Keep").check()
    edits(views)
    views[2].get_by_role("radio", name="Rose").click()
    slide(page, views, 1)

    page.locator("#sizes").select_option(label="859×900, 860×900, 861×900")
    views = panes(page, [859, 860, 861])
    edits(views)
    slide(page, views, 1)
    page.emulate_media(reduced_motion="no-preference")
    slide(page, views, 2)
    slide(page, views, 0)
    page.emulate_media(reduced_motion="reduce")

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
    path = page.get_by_label("App path")
    path.fill("/missing.html")
    path.press("Enter")
    expect(page.locator("footer")).to_contain_text("Expected a script-free Burin document.")
    for view in views:
        expect(view.get_by_label("Title")).to_be_visible()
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
    for view in views:
        expect(view.get_by_text("Rose", exact=True)).to_be_visible()
        expect(view.get_by_text("Mint", exact=True)).to_be_hidden()
    assert requests == initial + [("GET", saved), ("GET", "/"), ("GET", "/missing.html"),
                                  ("GET", "/automatic.html")], requests
    assert not errors, errors
    page.close()


if __name__ == "__main__":
    handler = partial(Preview, directory="zig-out/etch-preview")
    with ThreadingHTTPServer(("127.0.0.1", 0), handler) as server, sync_playwright() as pw:
        Thread(target=server.serve_forever, daemon=True).start()
        try:
            browser = pw.chromium.launch(executable_path=os.getenv("CHROME"))
            check(browser, f"http://127.0.0.1:{server.server_port}")
            browser.close()
        finally:
            server.shutdown()
