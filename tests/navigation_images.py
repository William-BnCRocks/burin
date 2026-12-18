"""Restore Back scroll offsets clamped by delayed images, in real Chromium.

Build the site first:
    zig build navigation -Dcomponent-app=tests/navigation_images.zig -Dout-dir=images -Dsluice=false
"""
import os
import struct
import sys
import time
import zlib
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from threading import Thread

from playwright.sync_api import expect, sync_playwright


def png(width, height):
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    row = b"\0" + b"\x30\x64\xd8" * width
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)) +
            chunk(b"IDAT", zlib.compress(row * height)) + chunk(b"IEND", b""))


IMAGE = png(400, 2400)
# Short enough that a view without its tall image still fits the viewport.
ASIDE = png(400, 8)
PANE = '[data-burin-scroll="5"]'
LOADED = "[...document.images].every(img => img.complete && img.naturalHeight)"
TARGET = f"scrollY === 900 && document.querySelector('{PANE}')?.scrollTop === 700"


# Bypass Chromium’s in-document image reuse as well as HTTP caching.
def serve(route):
    body = ASIDE if route.request.url.endswith("/assets/aside.png") else IMAGE
    route.fulfill(status=200, content_type="image/png", headers={"Cache-Control": "no-store"}, body=body)


def wait_for(page, expression):
    deadline = time.monotonic() + 5
    while not page.evaluate(expression):
        assert time.monotonic() < deadline, (expression, offsets(page))
        page.wait_for_timeout(10)


def offsets(page):
    return page.evaluate(f"[scrollY, document.querySelector('{PANE}')?.scrollTop]")


def ready(page):
    expect(page.locator("main")).to_have_attribute("data-burin-ready", "")


def quiet(page):
    page.evaluate("new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r)))")


def held_images(page):
    # Requests arrive through the route handler, which holds them while hold[0].
    held, hold = [], [False]

    def image(route):
        if hold[0]:
            held.append(route)
        else:
            serve(route)

    def wait(count):
        deadline = time.monotonic() + 5
        while len(held) < count:
            assert time.monotonic() < deadline, [r.request.url for r in held]
            page.wait_for_timeout(10)

    def release(name=None):
        for route in [r for r in held if name is None or r.request.url.endswith("/assets/" + name)]:
            held.remove(route)
            serve(route)

    page.route("**/assets/*.png", image)
    return held, hold, wait, release


def following(cdp):
    # Listeners Burin adds while it follows images or watches reader input.
    found = []
    for target, types in (("window", ("keydown", "pointerdown", "pointercancel", "wheel")), ("document", ("load", "error"))):
        handle = cdp.send("Runtime.evaluate", {"expression": target})["result"]["objectId"]
        found += [(target, l["type"]) for l in cdp.send("DOMDebugger.getEventListeners", {"objectId": handle})["listeners"]
                  if l["type"] in types]
    return found


def stopped_following(page, cdp):
    deadline = time.monotonic() + 5
    while following(cdp):
        assert time.monotonic() < deadline, following(cdp)
        page.wait_for_timeout(10)


def exercise(browser, origin):
    page = browser.new_page(viewport={"width": 1024, "height": 720}, device_scale_factor=1)
    page.set_default_timeout(5000)
    cdp = page.context.new_cdp_session(page)
    errors, held, hold = [], [], [False]
    page.on("pageerror", lambda error: errors.append(str(error)))

    def image(route):
        if hold[0]:
            held.append(route)
        else:
            serve(route)

    def wait_held(count):
        deadline = time.monotonic() + 5
        while len(held) < count:
            assert time.monotonic() < deadline, ("image requests were not repeated", [r.request.url for r in held])
            page.wait_for_timeout(10)

    def release(name, fail=False):
        route = next(r for r in held if r.request.url.endswith("/assets/" + name))
        held.remove(route)
        if fail:
            route.abort()
        else:
            serve(route)

    def wait_for(expression):
        deadline = time.monotonic() + 5
        while not page.evaluate(expression):
            assert time.monotonic() < deadline, expression
            page.wait_for_timeout(10)

    def offsets():
        return page.evaluate(f"[scrollY, document.querySelector('{PANE}')?.scrollTop]")

    def quiet():
        # Let any queued load handlers and scrolls run before asserting nothing moved.
        page.evaluate("new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r)))")

    def scrolled():
        wait_for("[...document.images].every(img => img.complete && img.naturalHeight)")
        page.evaluate(f"scrollTo(0, 900); document.querySelector('{PANE}').scrollTop = 700")
        assert offsets() == [900, 700], offsets()

    def back_pending():
        page.get_by_role("link", name="Other", exact=True).evaluate("a => a.click()")
        expect(page).to_have_title("Other")
        wait_for("document.querySelector('main img').complete")
        hold[0] = True
        cdp.send("Network.clearBrowserCache")
        page.go_back()
        expect(page).to_have_title("Overview")
        wait_held(2)
        hold[0] = False

    page.route("**/assets/*.png", image)
    page.goto(origin + "/")
    expect(page.locator("main")).to_have_attribute("data-burin-ready", "")
    page.evaluate("""() => {
        window.settled = 0;
        for (const type of ["load", "error"])
            document.addEventListener(type, e => { if (e.target.localName === "img") settled++; }, true);
    }""")

    # Back restores at once, clamped, then follows each region's own image.
    scrolled()
    back_pending()
    assert offsets() == [0, 0], offsets()
    release("tall.png")
    wait_for("scrollY === 900")
    assert offsets() == [900, 0], offsets()
    release("pane.png")
    wait_for(f"document.querySelector('{PANE}').scrollTop === 700")
    assert offsets() == [900, 700], offsets()
    print("delayed viewport and scroll region restoration passed")

    # Reader input before the images arrive wins over the saved offsets.
    back_pending()
    page.mouse.move(400, 400)
    page.evaluate("window.addEventListener('wheel', () => window.sawWheel = true, {once:true})")
    page.mouse.wheel(0, 40)
    wait_for("window.sawWheel")
    page.evaluate("settled = 0")
    release("tall.png")
    release("pane.png")
    wait_for("settled >= 2")
    quiet()
    assert offsets() == [0, 0], offsets()
    print("user intervention passed")

    # A newer route ignores the stale restoration, yet the history entry keeps
    # the intended offsets rather than the clamped ones.
    scrolled()
    back_pending()
    hold[0] = True
    cdp.send("Network.clearBrowserCache")
    page.get_by_role("link", name="Other", exact=True).evaluate("a => a.click()")
    expect(page).to_have_title("Other")
    wait_held(3)
    hold[0] = False
    page.evaluate("settled = 0")
    release("tall.png")
    release("pane.png")
    release("other.png")
    wait_for("settled >= 1 && document.querySelector('main img').complete")
    quiet()
    assert page.evaluate("scrollY") == 0
    page.go_back()
    expect(page).to_have_title("Overview")
    wait_for(f"scrollY === 900 && document.querySelector('{PANE}').scrollTop === 700")
    print("stale route and saved history state passed")

    # Scrolling input at the clamped top drops the targets though nothing
    # moved. Leaving again saves where the reader is, so Back with the images
    # now cached does not revive the old offsets.
    for kind, gesture in (("wheel", lambda: page.mouse.wheel(0, -40)), ("keydown", lambda: page.keyboard.press("Home"))):
        scrolled()
        back_pending()
        assert offsets() == [0, 0], offsets()
        page.mouse.move(400, 400)
        page.evaluate("type => { window.sawInput = false; addEventListener(type, () => sawInput = true, {once: true, capture: true}) }", kind)
        gesture()
        wait_for("sawInput")
        page.evaluate("settled = 0")
        release("tall.png")
        release("pane.png")
        wait_for("settled >= 2")
        quiet()
        assert offsets() == [0, 0], (kind, offsets())
        page.get_by_role("link", name="Other", exact=True).evaluate("a => a.click()")
        expect(page).to_have_title("Other")
        page.go_back()
        expect(page).to_have_title("Overview")
        wait_for("[...document.images].every(img => img.complete && img.naturalHeight)")
        quiet()
        assert offsets() == [0, 0], (kind, offsets())
    print("scrolling input at the clamped top passed")

    # Other input only stops following. Leaving before anything moves, here by
    # a pointer activating a link, keeps the intended offsets for Back.
    scrolled()
    back_pending()
    page.get_by_role("link", name="Other", exact=True).click()
    expect(page).to_have_title("Other")
    release("tall.png")
    release("pane.png")
    page.go_back()
    expect(page).to_have_title("Overview")
    wait_for(f"scrollY === 900 && document.querySelector('{PANE}').scrollTop === 700")
    print("pointer link activation passed")

    # Likewise for input that starts Back: the shortcut's keydown or the mouse
    # Back button. Untrusted copies stand in so the browser itself stays put.
    for event in ("new KeyboardEvent('keydown', {key: 'ArrowLeft', altKey: true, bubbles: true})",
                  "new PointerEvent('pointerdown', {button: 3, buttons: 8, bubbles: true})"):
        page.get_by_role("link", name="Other", exact=True).evaluate("a => a.click()")
        expect(page).to_have_title("Other")
        page.get_by_role("link", name="Overview", exact=True).evaluate("a => a.click()")
        expect(page).to_have_title("Overview")
        scrolled()
        back_pending()
        page.evaluate(f"document.activeElement.dispatchEvent({event})")
        page.go_back()
        expect(page).to_have_title("Other")
        release("tall.png")
        release("pane.png")
        page.go_forward()
        expect(page).to_have_title("Overview")
        wait_for(f"scrollY === 900 && document.querySelector('{PANE}').scrollTop === 700")
    print("input before Back passed")

    # A failed image ends its own wait without blocking the other region.
    back_pending()
    page.evaluate("settled = 0")
    release("tall.png", fail=True)
    release("pane.png")
    wait_for("settled >= 2")
    wait_for(f"document.querySelector('{PANE}').scrollTop === 700")
    quiet()
    assert offsets() == [0, 700], offsets()
    print("failed image passed")

    assert not held, [r.request.url for r in held]
    assert not errors, errors
    page.close()


def full_navigation(browser, origin):
    # Without bfcache, Back from a full page loads the document again, yet its
    # entry still opts out of browser restoration after a Wasm visit.
    page = browser.new_page(viewport={"width": 1024, "height": 720}, device_scale_factor=1)
    page.set_default_timeout(5000)
    errors = []
    page.on("pageerror", lambda error: errors.append(str(error)))
    page.route("**/assets/*.png", serve)

    def wait_for(expression):
        deadline = time.monotonic() + 5
        while not page.evaluate(expression):
            assert time.monotonic() < deadline, page.evaluate(f"[scrollY, document.querySelector('{PANE}')?.scrollTop]")
            page.wait_for_timeout(10)

    page.route("**/external", lambda route: route.fulfill(content_type="text/html", body="<title>External</title>"))
    page.goto(origin + "/")
    expect(page.locator("main")).to_have_attribute("data-burin-ready", "")
    page.get_by_role("link", name="Other", exact=True).evaluate("a => a.click()")
    expect(page).to_have_title("Other")
    page.get_by_role("link", name="Overview", exact=True).evaluate("a => a.click()")
    expect(page).to_have_title("Overview")
    wait_for("[...document.images].every(img => img.complete && img.naturalHeight)")
    page.evaluate(f"scrollTo(0, 900); document.querySelector('{PANE}').scrollTop = 700")
    page.goto(origin + "/external")
    expect(page).to_have_title("External")
    page.go_back()
    expect(page).to_have_title("Overview")
    expect(page.locator("main")).to_have_attribute("data-burin-ready", "")
    wait_for(f"scrollY === 900 && document.querySelector('{PANE}').scrollTop === 700")
    print("full navigation without bfcache passed")
    assert not errors, errors
    page.close()


def panel_image(browser, origin):
    # A full load fetches the persistent panel's image again. It sits below the
    # view, so until it loads the bottom of the page stays out of reach.
    page = browser.new_page(viewport={"width": 1024, "height": 720}, device_scale_factor=1)
    page.set_default_timeout(5000)
    errors = []
    page.on("pageerror", lambda error: errors.append(str(error)))
    held, hold, wait_held, release = held_images(page)
    page.route("**/external", lambda route: route.fulfill(content_type="text/html", body="<title>External</title>"))
    page.goto(origin + "/")
    ready(page)
    page.get_by_role("link", name="Other", exact=True).evaluate("a => a.click()")
    expect(page).to_have_title("Other")
    page.get_by_role("link", name="Overview", exact=True).evaluate("a => a.click()")
    expect(page).to_have_title("Overview")
    wait_for(page, LOADED)
    bottom = page.evaluate(f"scrollTo(0, 1e6); document.querySelector('{PANE}').scrollTop = 700; scrollY")
    page.goto(origin + "/external")
    expect(page).to_have_title("External")
    hold[0] = True
    page.go_back(wait_until="commit")
    expect(page).to_have_title("Overview")
    wait_held(3)
    hold[0] = False
    ready(page)
    release("tall.png")
    release("pane.png")
    wait_for(page, "[...document.querySelectorAll('main img')].every(img => img.complete && img.naturalHeight)")
    wait_for(page, f"document.querySelector('{PANE}').scrollTop === 700")
    quiet(page)
    assert page.evaluate("scrollY") < bottom, (offsets(page), bottom)
    release("aside.png")
    wait_for(page, f"scrollY === {bottom}")
    print("delayed panel image after full navigation passed")
    assert not held, [r.request.url for r in held]
    assert not errors, errors
    page.close()


def reloads(browser, origin):
    # A reload drops the document but not the tab's history. Forward still
    # finds where the view left by popstate was, and in no other storage key.
    page = browser.new_page(viewport={"width": 1024, "height": 720}, device_scale_factor=1)
    page.set_default_timeout(5000)
    cdp = page.context.new_cdp_session(page)
    errors = []
    page.on("pageerror", lambda error: errors.append(str(error)))
    held, hold, wait_held, release = held_images(page)

    def hold_all():
        hold[0] = True
        cdp.send("Network.clearBrowserCache")

    def release_all():
        hold[0] = False
        release()

    page.goto(origin + "/other.html")
    ready(page)
    page.get_by_role("link", name="Overview", exact=True).evaluate("a => a.click()")
    expect(page).to_have_title("Overview")
    wait_for(page, LOADED)
    page.evaluate(f"scrollTo(0, 900); document.querySelector('{PANE}').scrollTop = 700")
    page.go_back()
    expect(page).to_have_title("Other")
    page.reload()
    ready(page)
    page.go_forward()
    expect(page).to_have_title("Overview")
    wait_for(page, TARGET)
    stored = page.evaluate("Object.keys(sessionStorage)")
    assert stored == ["burin-history:" + origin + "/"], stored
    ids = page.evaluate(f"JSON.parse(sessionStorage.getItem({stored[0]!r})).map(([id]) => id)")
    assert ids == [page.evaluate("history.state.burinEntry")], ids
    print("Forward after reload passed")

    # Rapid Back and Forward while the images are still held keep the targets.
    hold_all()
    for _ in range(3):
        page.go_back()
        expect(page).to_have_title("Other")
        page.go_forward()
        expect(page).to_have_title("Overview")
    assert offsets(page) == [0, 0], offsets(page)
    release_all()
    wait_for(page, TARGET)
    stopped_following(page, cdp)
    print("rapid Back and Forward passed")

    # Scrolling input cancels a restoration after reload, and the reader's
    # position is what Back and Forward keep from then on.
    page.go_back()
    expect(page).to_have_title("Other")
    page.reload()
    ready(page)
    hold_all()
    page.go_forward()
    expect(page).to_have_title("Overview")
    wait_held(2)
    assert offsets(page) == [0, 0], offsets(page)
    page.mouse.move(400, 400)
    page.evaluate("() => { window.sawInput = false; addEventListener('wheel', () => sawInput = true, {once: true, capture: true}) }")
    page.mouse.wheel(0, -40)
    wait_for(page, "sawInput")
    stopped_following(page, cdp)
    release_all()
    wait_for(page, LOADED)
    quiet(page)
    assert offsets(page) == [0, 0], offsets(page)
    page.go_back()
    expect(page).to_have_title("Other")
    page.reload()
    ready(page)
    page.go_forward()
    expect(page).to_have_title("Overview")
    wait_for(page, LOADED)
    quiet(page)
    assert offsets(page) == [0, 0], offsets(page)
    print("scroll cancellation after reload passed")
    assert not held, [r.request.url for r in held]
    assert not errors, errors
    page.close()


def full_storage(browser, origin):
    # Without room in storage, entries last only as long as the page.
    page = browser.new_page(viewport={"width": 1024, "height": 720}, device_scale_factor=1)
    page.set_default_timeout(5000)
    errors = []
    page.on("pageerror", lambda error: errors.append(str(error)))
    page.route("**/assets/*.png", serve)
    page.goto(origin + "/other.html")
    ready(page)
    page.evaluate("""() => {
        let n = 0;
        for (const size of [1 << 20, 1 << 10, 1])
            try { for (;;) sessionStorage.setItem("fill" + n++, "x".repeat(size)); } catch {}
    }""")
    page.get_by_role("link", name="Overview", exact=True).evaluate("a => a.click()")
    expect(page).to_have_title("Overview")
    wait_for(page, LOADED)
    page.evaluate(f"scrollTo(0, 900); document.querySelector('{PANE}').scrollTop = 700")
    page.go_back()
    expect(page).to_have_title("Other")
    page.go_forward()
    expect(page).to_have_title("Overview")
    wait_for(page, TARGET)
    page.go_back()
    expect(page).to_have_title("Other")
    page.reload()
    ready(page)
    page.go_forward()
    expect(page).to_have_title("Overview")
    wait_for(page, LOADED)
    quiet(page)
    assert offsets(page) == [0, 0], offsets(page)
    assert not page.evaluate("Object.keys(sessionStorage).some(key => key.startsWith('burin-history:'))")
    print("full storage passed")
    assert not errors, errors
    page.close()


def anchored_forward(browser, origin):
    # Every image is tall here. The panel can make 900 reachable before the
    # main image loads, then scroll anchoring can shift the viewport again.
    page = browser.new_page(viewport={"width": 1024, "height": 720}, device_scale_factor=1)
    page.set_default_timeout(5000)
    errors = []
    page.on("pageerror", lambda error: errors.append(str(error)))
    page.route("**/assets/*.png", lambda route: route.fulfill(content_type="image/png", body=IMAGE))

    def wait_for(expression):
        deadline = time.monotonic() + 5
        while not page.evaluate(expression):
            assert time.monotonic() < deadline, page.evaluate(f"[scrollY, document.querySelector('{PANE}')?.scrollTop]")
            page.wait_for_timeout(10)


    page.goto(origin + "/")
    expect(page.locator("main")).to_have_attribute("data-burin-ready", "")
    page.get_by_role("link", name="Other", exact=True).evaluate("a => a.click()")
    expect(page).to_have_title("Other")
    page.get_by_role("link", name="Overview", exact=True).evaluate("a => a.click()")
    expect(page).to_have_title("Overview")
    wait_for("[...document.images].every(img => img.complete && img.naturalHeight)")
    page.evaluate(f"scrollTo(0, 900); document.querySelector('{PANE}').scrollTop = 700")
    page.go_back()
    expect(page).to_have_title("Other")
    page.reload()
    expect(page.locator("main")).to_have_attribute("data-burin-ready", "")
    page.go_forward()
    expect(page).to_have_title("Overview")
    expect(page.locator("main")).to_have_attribute("data-burin-ready", "")
    wait_for(f"scrollY === 900 && document.querySelector('{PANE}').scrollTop === 700")
    wait_for(LOADED)
    quiet(page)
    assert offsets(page) == [900, 700], offsets(page)
    print("anchored Forward after reload passed")
    assert not errors, errors
    page.close()


class Files(SimpleHTTPRequestHandler):
    def end_headers(self):
        self.send_header("Content-Security-Policy",
                         "default-src 'self'; script-src 'self' 'wasm-unsafe-eval'; "
                         "base-uri 'none'; form-action 'self'")
        super().end_headers()

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    site = sys.argv[1] if len(sys.argv) > 1 else "zig-out/images"
    with ThreadingHTTPServer(("127.0.0.1", 0), partial(Files, directory=site)) as server, sync_playwright() as pw:
        Thread(target=server.serve_forever, daemon=True).start()
        browser = pw.chromium.launch(executable_path=os.getenv("CHROME"), args=["--disable-back-forward-cache"])
        try:
            exercise(browser, f"http://127.0.0.1:{server.server_port}")
            anchored_forward(browser, f"http://127.0.0.1:{server.server_port}")
            full_navigation(browser, f"http://127.0.0.1:{server.server_port}")
            panel_image(browser, f"http://127.0.0.1:{server.server_port}")
            reloads(browser, f"http://127.0.0.1:{server.server_port}")
            full_storage(browser, f"http://127.0.0.1:{server.server_port}")
        finally:
            browser.close()
            server.shutdown()
