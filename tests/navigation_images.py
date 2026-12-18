"""Restore Back scroll offsets clamped by delayed images and fonts, in real Chromium.

Requires the same pip dependencies as tests/component_media.py. Build the site first:
    zig build navigation -Dcomponent-app=tests/navigation_images.zig -Dout-dir=images -Dsluice=false
"""
import json
import os
import struct
import sys
import time
import zlib
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from io import BytesIO
from threading import Thread

from component_media import find_dejavu
from fontTools.ttLib import TTFont
from playwright.sync_api import expect, sync_playwright


def png(width, height):
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    row = b"\0" + b"\x30\x64\xd8" * width
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)) +
            chunk(b"IDAT", zlib.compress(row * height)) + chunk(b"IEND", b""))


def wide_woff2():
    # A real WOFF2 face whose glyphs advance five times as far as DejaVu's, so
    # the same words wrap onto many more lines once it swaps in.
    font = TTFont(find_dejavu(("DejaVuSans.ttf", "DejaVuSerif.ttf", "DejaVuSansMono.ttf")))
    try:
        metrics = font["hmtx"].metrics
        for name, (advance, lsb) in metrics.items():
            metrics[name] = (min(advance * 5, 0xFFFF), lsb)
        font.flavor = "woff2"
        out = BytesIO()
        font.save(out)
    finally:
        font.close()
    assert out.getvalue()[:4] == b"wOF2"
    return out.getvalue()


IMAGE = png(400, 2400)
# Short enough that a view without its tall image still fits the viewport.
ASIDE = png(400, 8)
WIDE = wide_woff2()
PANE = '[data-burin-scroll="5"]'
TEXT_PANE = '[data-burin-scroll="6"]'
LOADED = "[...document.images].every(img => img.complete && img.naturalHeight)"
TARGET = f"scrollY === 900 && document.querySelector('{PANE}')?.scrollTop === 700"
TEXT_TARGET = f"scrollY === 900 && document.querySelector('{TEXT_PANE}')?.scrollTop === 700"
FONTS_LOADED = "document.fonts.status === 'loaded' && [...document.fonts].every(f => f.status !== 'loading')"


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
    # Only Burin’s passive capture listeners. Playwright adds nonpassive pointer handlers.
    found = []
    for target, types in (("window", ("keydown", "pointerdown", "pointercancel", "wheel")), ("document", ("load", "error"))):
        handle = cdp.send("Runtime.evaluate", {"expression": target})["result"]["objectId"]
        found += [(target, l["type"]) for l in cdp.send("DOMDebugger.getEventListeners", {"objectId": handle})["listeners"]
                  if l["type"] in types and l["passive"] and l["useCapture"]]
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
    # now cached does not revive the old offsets. Ctrl+Home scrolls as well.
    for kind, gesture in (("wheel", lambda: page.mouse.wheel(0, -40)), ("keydown", lambda: page.keyboard.press("Home")),
                          ("keydown", lambda: page.keyboard.press("Control+Home"))):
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
    previous = page.evaluate("history.state.burinEntry")
    page.evaluate("sessionStorage.setItem('burin-history:' + location.origin + '/', '{invalid')")
    page.reload()
    ready(page)
    page.go_forward()
    expect(page).to_have_title("Overview")
    wait_for(page, TARGET)
    stored = page.evaluate("Object.keys(sessionStorage)")
    assert stored == ["burin-history:" + origin + "/"], stored
    ids = page.evaluate(f"JSON.parse(sessionStorage.getItem({stored[0]!r})).map(([id]) => id)")
    assert ids == [page.evaluate("history.state.burinEntry"), previous], ids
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


def static_fallback(browser, origin):
    # A route longer than the Wasm route buffer cannot render, so it stays a
    # static page. Back to it reloads that page, and hiding the view left must
    # neither save over the destination entry nor lose the view left.
    page = browser.new_page(viewport={"width": 1024, "height": 720}, device_scale_factor=1)
    page.set_default_timeout(5000)
    errors, loads = [], []
    page.on("pageerror", lambda error: errors.append(str(error)))
    page.on("request", lambda r: loads.append(r.url) if r.is_navigation_request() else None)
    page.route("**/assets/*.png", serve)
    static = origin + "/other.html?" + "x" * 3000
    page.goto(static)
    ready(page)
    wait_for(page, LOADED)
    page.evaluate("scrollTo(0, 300)")
    page.get_by_role("link", name="Overview", exact=True).evaluate("a => a.click()")
    expect(page).to_have_title("Overview")
    wait_for(page, LOADED)
    page.evaluate(f"scrollTo(0, 900); document.querySelector('{PANE}').scrollTop = 700")
    loads.clear()
    page.go_back()
    # The failed render leaves the outgoing title, so this is the reloaded page.
    expect(page).to_have_title("Other")
    ready(page)
    assert loads == [static], loads
    wait_for(page, f"{LOADED} && scrollY === 300")
    quiet(page)
    assert page.evaluate("scrollY") == 300
    page.go_forward()
    expect(page).to_have_title("Overview")
    ready(page)
    wait_for(page, TARGET)
    print("static fallback on Back passed")
    assert not errors, errors
    page.close()


def overlong_link(browser, origin):
    # A link whose route overflows the Wasm buffer loads in full. Leaving while
    # images still clamp the view must save its targets, not the clamped offsets.
    page = browser.new_page(viewport={"width": 1024, "height": 720}, device_scale_factor=1)
    page.set_default_timeout(5000)
    cdp = page.context.new_cdp_session(page)
    errors = []
    page.on("pageerror", lambda error: errors.append(str(error)))
    held, hold, wait_held, release = held_images(page)
    page.goto(origin + "/")
    ready(page)
    wait_for(page, LOADED)
    page.evaluate(f"scrollTo(0, 900); document.querySelector('{PANE}').scrollTop = 700")
    page.get_by_role("link", name="Other", exact=True).evaluate("a => a.click()")
    expect(page).to_have_title("Other")
    wait_for(page, LOADED)
    hold[0] = True
    cdp.send("Network.clearBrowserCache")
    page.go_back()
    expect(page).to_have_title("Overview")
    wait_held(2)
    hold[0] = False
    assert offsets(page) == [0, 0], offsets(page)
    page.evaluate("""href => {
        const a = Object.assign(document.createElement("a"), { href, textContent: "Long" });
        a.dataset.burinNav = "";
        document.body.append(a);
        a.click();
    }""", origin + "/other.html?" + "x" * 3000)
    expect(page).to_have_title("Other")
    ready(page)
    # Finish the intercepted routes after the old document has left.
    while held:
        held.pop().abort()
    page.go_back()
    expect(page).to_have_title("Overview")
    ready(page)
    wait_for(page, f"{LOADED} && {TARGET}")
    quiet(page)
    assert offsets(page) == [900, 700], offsets(page)
    print("overlong link during delayed images passed")
    assert not errors, errors
    page.close()


def stale_storage(browser, origin):
    # A record left in storage by a failed write must not win over the newer
    # offsets the entry's own history state holds.
    page = browser.new_page(viewport={"width": 1024, "height": 720}, device_scale_factor=1)
    page.set_default_timeout(5000)
    errors = []
    page.on("pageerror", lambda error: errors.append(str(error)))
    page.route("**/assets/*.png", serve)
    key = "burin-history:" + origin + "/"
    page.goto(origin + "/other.html")
    ready(page)
    page.get_by_role("link", name="Overview", exact=True).evaluate("a => a.click()")
    expect(page).to_have_title("Overview")
    wait_for(page, LOADED)
    page.evaluate(f"scrollTo(0, 900); document.querySelector('{PANE}').scrollTop = 700")
    page.reload()
    ready(page)
    wait_for(page, f"{LOADED} && {TARGET}")
    quiet(page)
    page.evaluate("scrollTo(0, 500)")
    page.get_by_role("link", name="Other", exact=True).evaluate("a => a.click()")
    expect(page).to_have_title("Other")
    page.evaluate("() => { Storage.prototype.setItem = () => { throw new DOMException('denied', 'QuotaExceededError') }; }")
    page.reload()
    ready(page)
    stale = page.evaluate("key => JSON.parse(sessionStorage.getItem(key)).map(([, s]) => s.viewport)", key)
    assert stale == [[0, 900]], stale
    page.go_back()
    expect(page).to_have_title("Overview")
    wait_for(page, f"{LOADED} && scrollY === 500")
    quiet(page)
    assert offsets(page) == [500, 700], offsets(page)
    print("stale storage after failed write passed")
    assert not errors, errors
    page.close()


def fonts(browser, origin):
    # The text page has no image of its own. Its web font alone makes the
    # saved offsets reachable, and only once it swaps in after layout.
    page = browser.new_page(viewport={"width": 1024, "height": 720}, device_scale_factor=1)
    page.set_default_timeout(5000)
    cdp = page.context.new_cdp_session(page)
    errors, fonts_held, font_hold = [], [], [False]
    page.on("pageerror", lambda error: errors.append(str(error)))
    held, hold, wait_held, release = held_images(page)
    page.route("**/external", lambda route: route.fulfill(content_type="text/html", body="<title>External</title>"))

    def serve_font(route):
        route.fulfill(status=200, content_type="font/woff2", headers={"Cache-Control": "no-store"}, body=WIDE)

    def font(route):
        if font_hold[0]:
            fonts_held.append(route)
        else:
            serve_font(route)

    def release_font():
        font_hold[0] = False
        while fonts_held:
            serve_font(fonts_held.pop())

    def text_offsets():
        return page.evaluate(f"[scrollY, document.querySelector('{TEXT_PANE}')?.scrollTop]")

    def scrolled():
        # Polling also waits for the font that makes these offsets reachable.
        wait_for(page, f"(scrollTo(0, 900), document.querySelector('{TEXT_PANE}').scrollTop = 700, {TEXT_TARGET})")

    def back_clamped(images=False):
        # Leave by full navigation, then come Back to a load of the page whose
        # font is held, and with it the panel's image if asked.
        page.goto(origin + "/external")
        expect(page).to_have_title("External")
        font_hold[0] = True
        hold[0] = images
        page.go_back(wait_until="commit")
        expect(page).to_have_title("Text")
        deadline = time.monotonic() + 5
        while not fonts_held or len(held) < images:
            assert time.monotonic() < deadline, (fonts_held, held)
            page.wait_for_timeout(10)
        hold[0] = False
        ready(page)
        quiet(page)
        at = text_offsets()
        assert at[0] < 900 and at[1] < 700, at

    page.route("**/fonts/wide.woff2", font)
    page.goto(origin + "/")
    ready(page)
    page.get_by_role("link", name="Text", exact=True).evaluate("a => a.click()")
    expect(page).to_have_title("Text")

    # With every image already complete, the font alone retries the offsets.
    scrolled()
    back_clamped()
    release_font()
    wait_for(page, TEXT_TARGET)
    stopped_following(page, cdp)
    print("delayed font restoration passed")

    # An image finishing first leaves the font to finish the restoration.
    back_clamped(images=True)
    release("aside.png")
    wait_for(page, LOADED)
    quiet(page)
    at = text_offsets()
    assert at[0] < 900 and at[1] < 700, at
    assert following(cdp)
    release_font()
    wait_for(page, TEXT_TARGET)
    stopped_following(page, cdp)
    print("image before font passed")

    # Scrolling input while the font loads drops the targets for good.
    back_clamped()
    page.mouse.move(400, 400)
    page.evaluate("() => { window.sawInput = false; addEventListener('wheel', () => sawInput = true, {once: true, capture: true}) }")
    page.mouse.wheel(0, -40)
    wait_for(page, "sawInput")
    stopped_following(page, cdp)
    release_font()
    wait_for(page, FONTS_LOADED)
    quiet(page)
    at = text_offsets()
    assert at[0] < 900 and at[1] < 700, at
    page.get_by_role("link", name="Other", exact=True).evaluate("a => a.click()")
    expect(page).to_have_title("Other")
    page.go_back()
    expect(page).to_have_title("Text")
    quiet(page)
    at = text_offsets()
    assert at[0] < 900 and at[1] < 700, at
    print("scrolling input during font load passed")

    # The next navigation stops waiting, so the font cannot replay the
    # targets there, yet the entry left keeps them for Back.
    scrolled()
    back_clamped()
    assert following(cdp)
    page.get_by_role("link", name="Other", exact=True).evaluate("a => a.click()")
    expect(page).to_have_title("Other")
    stopped_following(page, cdp)
    release_font()
    wait_for(page, f"{FONTS_LOADED} && {LOADED}")
    quiet(page)
    assert page.evaluate("scrollY") == 0
    page.go_back()
    expect(page).to_have_title("Text")
    wait_for(page, TEXT_TARGET)
    print("navigation during font load passed")
    assert not held, [r.request.url for r in held]
    assert not fonts_held
    assert not errors, errors
    page.close()


def fragments(browser, origin):
    # Native fragment hops, #top included, stay the browser's own. Under manual
    # restoration Back and Forward still find each entry's viewport and pane.
    page = browser.new_page(viewport={"width": 1024, "height": 720}, device_scale_factor=1)
    page.set_default_timeout(5000)
    errors = []
    page.on("pageerror", lambda error: errors.append(str(error)))
    page.route("**/assets/*.png", serve)
    page.goto(origin + "/other.html")
    ready(page)
    page.get_by_role("link", name="Overview", exact=True).evaluate("a => a.click()")
    expect(page).to_have_title("Overview")
    wait_for(page, LOADED)
    page.evaluate(f"scrollTo(0, 900); document.querySelector('{PANE}').scrollTop = 700")
    prevented = page.evaluate("""() => {
        const a = Object.assign(document.createElement("a"), { href: "#top", textContent: "Top" });
        a.dataset.burinNav = "";
        document.body.append(a);
        let prevented;
        addEventListener("click", event => prevented = event.defaultPrevented, { once: true });
        a.click();
        return prevented;
    }""")
    assert prevented is False
    expect(page).to_have_url(origin + "/#top")
    wait_for(page, "scrollY === 0")
    page.evaluate(f"document.querySelector('{PANE}').scrollTop = 300")
    assert page.evaluate("history.scrollRestoration") == "manual"
    for _ in range(2):
        page.go_back()
        expect(page).to_have_url(origin + "/")
        wait_for(page, TARGET)
        page.go_forward()
        expect(page).to_have_url(origin + "/#top")
        wait_for(page, f"scrollY === 0 && document.querySelector('{PANE}').scrollTop === 300")
    print("fragment hops passed")
    assert not errors, errors
    page.close()


def startup(browser, origin):
    # The reader can scroll before the Wasm arrives. Startup restoration then
    # leaves each region touched, and the focus, alone and restores the rest.
    page = browser.new_page(viewport={"width": 1024, "height": 720}, device_scale_factor=1)
    page.set_default_timeout(5000)
    cdp = page.context.new_cdp_session(page)
    errors, wasm, hold = [], [], [False]
    page.on("pageerror", lambda error: errors.append(str(error)))
    page.route("**/assets/*.png", serve)
    page.route("**/_burin/views.wasm", lambda route: wasm.append(route) if hold[0] else route.continue_())
    pane = f"document.querySelector('{PANE}').scrollTop"

    def held_reload():
        page.evaluate(f"scrollTo(0, 900); {pane} = 700")
        hold[0] = True
        page.reload(wait_until="commit")
        deadline = time.monotonic() + 5
        while not wasm:
            assert time.monotonic() < deadline
            page.wait_for_timeout(10)
        hold[0] = False
        wait_for(page, LOADED)
        assert following(cdp)

    def moved(expression):
        wait_for(page, f"{expression} > 0")
        last = None
        while last != (now := page.evaluate(expression)):
            last = now
            page.wait_for_timeout(50)
        return now

    page.goto(origin + "/other.html")
    ready(page)
    page.get_by_role("link", name="Overview", exact=True).evaluate("a => a.click()")
    expect(page).to_have_title("Overview")
    wait_for(page, LOADED)
    page.evaluate(f"scrollTo(0, 900); {pane} = 700")
    page.reload()
    ready(page)
    wait_for(page, TARGET)

    for region, other in ((pane, "scrollY === 900"), ("scrollY", f"{pane} === 700")):
        held_reload()
        box = page.locator(PANE).bounding_box()
        page.mouse.move(box["x"] + 100, box["y"] + (100 if region == pane else box["height"] + 50))
        page.mouse.wheel(0, 100)
        at = moved(region)
        wasm.pop().continue_()
        ready(page)
        wait_for(page, other)
        quiet(page)
        assert page.evaluate(region) == at, (region, offsets(page))
        assert page.evaluate("document.activeElement === document.body")
    print("scrolling before startup passed")

    # A failed load drops the tracking listeners.
    held_reload()
    wasm.pop().abort()
    stopped_following(page, cdp)
    assert page.evaluate("!document.querySelector('main').hasAttribute('data-burin-ready')")
    print("startup failure cleanup passed")
    assert not errors, errors
    page.close()


def lifecycle(browser, origin):
    # bfcache is disabled here, so synthetic page transition events stand in
    # for hiding into it and showing from it, while other loads write storage.
    page = browser.new_page(viewport={"width": 1024, "height": 720}, device_scale_factor=1)
    page.set_default_timeout(5000)
    cdp = page.context.new_cdp_session(page)
    errors = []
    page.on("pageerror", lambda error: errors.append(str(error)))
    held, hold, wait_held, release = held_images(page)
    key = "burin-history:" + origin + "/"
    watching = [("window", t) for t in ("keydown", "pointerdown", "pointercancel", "wheel")]

    def transition(kind):
        page.evaluate(f"dispatchEvent(new PageTransitionEvent('{kind}', {{persisted: true}}))")

    def ids():
        return page.evaluate("key => (JSON.parse(sessionStorage.getItem(key)) || []).map(([id]) => id)", key)

    def clamped_forward():
        page.go_back()
        expect(page).to_have_title("Other")
        hold[0] = True
        cdp.send("Network.clearBrowserCache")
        page.go_forward()
        expect(page).to_have_title("Overview")
        wait_held(2)
        hold[0] = False
        assert offsets(page) == [0, 0], offsets(page)

    page.goto(origin + "/other.html")
    ready(page)
    page.get_by_role("link", name="Overview", exact=True).evaluate("a => a.click()")
    expect(page).to_have_title("Overview")
    wait_for(page, LOADED)
    page.evaluate(f"scrollTo(0, 900); document.querySelector('{PANE}').scrollTop = 700")
    overview = page.evaluate("history.state.burinEntry")
    page.go_back()
    expect(page).to_have_title("Other")
    other = page.evaluate("history.state.burinEntry")
    transition("pagehide")
    assert ids() == [overview], ids()

    # Older records from other loads come first, so this page's entry is among
    # the 50 kept. Records written while it is shown survive its next hide too,
    # and its own changes, the dropped entry included, land last.
    page.evaluate("([key, records]) => sessionStorage.setItem(key, JSON.stringify("
                  "[...records, ...JSON.parse(sessionStorage.getItem(key))]))",
                  [key, [[f"f{i}", {"viewport": [0, i], "panes": []}] for i in range(60)]])
    transition("pageshow")
    page.go_forward()
    expect(page).to_have_title("Overview")
    wait_for(page, TARGET)
    page.evaluate("([key, record]) => sessionStorage.setItem(key, JSON.stringify("
                  "[...JSON.parse(sessionStorage.getItem(key)), record]))", [key, ["late", {"viewport": [0, 1], "panes": []}]])
    transition("pagehide")
    assert ids() == [f"f{i}" for i in range(12, 60)] + ["late", other], ids()
    assert page.evaluate("history.state.burin.viewport") == [0, 900]
    transition("pageshow")
    print("pagehide storage merge passed")

    # Showing the page again resumes the clamped targets with one set of listeners.
    clamped_forward()
    transition("pagehide")
    assert sorted(following(cdp)) == sorted(watching), following(cdp)
    transition("pageshow")
    assert sorted(following(cdp)) == sorted(watching + [("document", "load"), ("document", "error")]), following(cdp)
    release()
    wait_for(page, TARGET)
    stopped_following(page, cdp)

    # Targets the reader dropped stay dropped.
    clamped_forward()
    page.mouse.move(400, 400)
    page.evaluate("() => { window.sawInput = false; addEventListener('wheel', () => sawInput = true, {once: true, capture: true}) }")
    page.mouse.wheel(0, -40)
    wait_for(page, "sawInput")
    stopped_following(page, cdp)
    transition("pagehide")
    transition("pageshow")
    assert not following(cdp), following(cdp)
    release()
    wait_for(page, LOADED)
    quiet(page)
    assert offsets(page) == [0, 0], offsets(page)
    print("pageshow rearm passed")
    assert not held, [r.request.url for r in held]
    assert not errors, errors
    page.close()


def storage_failures(browser, origin):
    # Storage that cannot be read or written on one hide must keep what other
    # loads stored, and this page's changes must land once it works again.
    page = browser.new_page(viewport={"width": 1024, "height": 720}, device_scale_factor=1)
    page.set_default_timeout(5000)
    errors = []
    page.on("pageerror", lambda error: errors.append(str(error)))
    page.route("**/assets/*.png", serve)
    key = "burin-history:" + origin + "/"
    existing = [
        ["e0", {"viewport": [0, 120], "panes": [], "control": "1"}],
        ["e1", {"viewport": [0, 340], "panes": [], "control": "2"}],
    ]

    def transition(kind):
        page.evaluate(f"dispatchEvent(new PageTransitionEvent('{kind}', {{persisted: true}}))")

    def ids():
        return page.evaluate("key => (JSON.parse(sessionStorage.getItem(key)) || []).map(([id]) => id)", key)

    def raw():
        return page.evaluate("key => sessionStorage.getItem(key)", key)

    def revisit(y):
        # Forward and Back again, leaving Overview at y, so this page has changes to write.
        page.go_forward()
        expect(page).to_have_title("Overview")
        wait_for(page, TARGET)
        page.evaluate(f"scrollTo(0, {y})")
        page.go_back()
        expect(page).to_have_title("Other")

    page.goto(origin + "/other.html")
    ready(page)
    page.get_by_role("link", name="Overview", exact=True).evaluate("a => a.click()")
    expect(page).to_have_title("Overview")
    wait_for(page, LOADED)
    page.evaluate(f"scrollTo(0, 900); document.querySelector('{PANE}').scrollTop = 700")
    overview = page.evaluate("history.state.burinEntry")
    page.go_back()
    expect(page).to_have_title("Other")
    transition("pagehide")
    transition("pageshow")
    page.evaluate("([key, records]) => sessionStorage.setItem(key, JSON.stringify(records))", [key, existing])
    revisit(900)

    # A storage exception, even SyntaxError, says nothing about the stored JSON.
    for name in ("SecurityError", "SyntaxError"):
        page.evaluate("""([key, name]) => {
            const proto = Storage.prototype;
            const { getItem, setItem, removeItem } = proto;
            window.calls = { reads: 0, writes: 0 };
            proto.getItem = function (k) {
                if (this !== sessionStorage || k !== key) return getItem.call(this, k);
                calls.reads++;
                if (name === "SyntaxError") throw new SyntaxError("blocked");
                throw new DOMException("blocked", name);
            };
            for (const method of ["setItem", "removeItem"]) {
                const original = proto[method];
                proto[method] = function (k, ...args) {
                    if (this === sessionStorage && k === key) calls.writes++;
                    return original.call(this, k, ...args);
                };
            }
            window.unpatch = () => Object.assign(proto, { getItem, setItem, removeItem });
        }""", [key, name])
        transition("pagehide")
        calls = page.evaluate("unpatch(), calls")
        assert calls == {"reads": 1, "writes": 0}, (name, calls)
        assert json.loads(raw()) == existing
        transition("pageshow")
    transition("pagehide")
    assert json.loads(raw())[:2] == existing
    assert overview in ids(), ids()
    transition("pageshow")
    print("blocked storage read passed")

    # Failed writes, quota or not, neither evict the key nor shrink its records.
    revisit(500)
    for name in ("SecurityError", "QuotaExceededError"):
        before = raw()
        page.evaluate("""name => {
            const proto = Storage.prototype, set = proto.setItem, remove = proto.removeItem;
            window.calls = { set: 0, remove: 0 };
            proto.setItem = function () {
                calls.set++;
                throw new DOMException("denied", name);
            };
            proto.removeItem = function (...args) {
                calls.remove++;
                return remove.apply(this, args);
            };
            window.unpatch = () => Object.assign(proto, { setItem: set, removeItem: remove });
        }""", name)
        transition("pagehide")
        calls = page.evaluate("unpatch(), calls")
        assert calls["set"] >= 1 and calls["remove"] == 0, (name, calls)
        assert raw() == before, (name, raw(), before)
        transition("pageshow")

    # Once writes work again, the held changes land over the kept records.
    transition("pagehide")
    assert ids()[:2] == ["e0", "e1"], ids()
    viewport = page.evaluate("([key, id]) => JSON.parse(sessionStorage.getItem(key)).find(([k]) => k === id)?.[1].viewport",
                             [key, overview])
    assert viewport == [0, 500], viewport
    print("failed storage writes passed")
    assert not errors, errors
    page.close()


def startup_focus(browser, origin):
    # The reader can focus and type into a field before the Wasm arrives.
    # Startup restoration under manual mode then leaves that focus alone.
    page = browser.new_page(viewport={"width": 1024, "height": 720}, device_scale_factor=1)
    page.set_default_timeout(5000)
    errors, wasm, hold = [], [], [False]
    page.on("pageerror", lambda error: errors.append(str(error)))
    # Short images keep the page within the viewport.
    page.route("**/assets/*.png", lambda route: route.fulfill(
        status=200, content_type="image/png", headers={"Cache-Control": "no-store"}, body=ASIDE))
    page.route("**/_burin/views.wasm", lambda route: wasm.append(route) if hold[0] else route.continue_())
    field = page.locator("#early")

    page.goto(origin + "/other.html")
    ready(page)
    page.get_by_role("link", name="Overview", exact=True).evaluate("a => a.click()")
    expect(page).to_have_title("Overview")
    page.go_back()
    expect(page).to_have_title("Other")
    hold[0] = True
    page.reload(wait_until="commit")
    deadline = time.monotonic() + 5
    while not wasm:
        assert time.monotonic() < deadline
        page.wait_for_timeout(10)
    hold[0] = False
    assert page.evaluate("history.scrollRestoration") == "manual"
    page.evaluate("""() => {
        const input = Object.assign(document.createElement("input"), { id: "early" });
        input.setAttribute("aria-label", "Early");
        document.querySelector("main").prepend(input);
        input.focus({ preventScroll: true });
    }""")
    expect(field).to_be_in_viewport()
    page.keyboard.type("abc")
    assert page.evaluate("scrollY") == 0
    wasm.pop().continue_()
    ready(page)
    quiet(page)
    expect(field).to_be_focused()
    page.keyboard.type("def")
    expect(field).to_have_value("abcdef")
    assert page.evaluate("scrollY") == 0
    print("focus before startup passed")
    assert not errors, errors
    page.close()


def bounded_drops(browser, origin):
    # Entries left by a link after Back and Forward are dropped from storage.
    # While writes fail those drops are held, and must stay bounded.
    page = browser.new_page(viewport={"width": 1024, "height": 720}, device_scale_factor=1)
    page.set_default_timeout(5000)
    cdp = page.context.new_cdp_session(page)
    errors = []
    page.on("pageerror", lambda error: errors.append(str(error)))
    page.route("**/assets/*.png", serve)
    key = "burin-history:" + origin + "/"

    def transition(kind):
        page.evaluate(f"dispatchEvent(new PageTransitionEvent('{kind}', {{persisted: true}}))")

    def drops():
        # Held drops are the only records with a version and nothing else.
        maps = cdp.send("Runtime.evaluate", {"expression": "Map.prototype"})["result"]["objectId"]
        found = cdp.send("Runtime.queryObjects", {"prototypeObjectId": maps})["objects"]["objectId"]
        return cdp.send("Runtime.callFunctionOn", {"objectId": found, "returnByValue": True, "functionDeclaration": """
            function () {
                const drop = v => v && typeof v === "object" && Object.keys(v).join() === "version";
                return Math.max(0, ...this.map(m => [...m.values()].filter(drop).length));
            }"""})["result"]["value"]

    def click(title):
        page.get_by_role("link", name=title, exact=True).evaluate("a => a.click()")
        expect(page).to_have_title(title)

    page.goto(origin + "/other.html")
    ready(page)
    click("Overview")
    click("Other")
    page.evaluate("""() => {
        Storage.prototype.setItem = () => { throw new DOMException("full", "QuotaExceededError"); };
    }""")
    for _ in range(60):
        page.go_back()
        expect(page).to_have_title("Overview")
        page.go_forward()
        expect(page).to_have_title("Other")
        click("Overview")
        click("Other")
        transition("pagehide")
        transition("pageshow")
    assert page.evaluate("key => sessionStorage.getItem(key)", key) is None
    count = drops()
    assert 0 < count <= 50, count
    print("bounded drops passed")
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
            static_fallback(browser, f"http://127.0.0.1:{server.server_port}")
            overlong_link(browser, f"http://127.0.0.1:{server.server_port}")
            stale_storage(browser, f"http://127.0.0.1:{server.server_port}")
            fonts(browser, f"http://127.0.0.1:{server.server_port}")
            fragments(browser, f"http://127.0.0.1:{server.server_port}")
            startup(browser, f"http://127.0.0.1:{server.server_port}")
            lifecycle(browser, f"http://127.0.0.1:{server.server_port}")
            storage_failures(browser, f"http://127.0.0.1:{server.server_port}")
            startup_focus(browser, f"http://127.0.0.1:{server.server_port}")
            bounded_drops(browser, f"http://127.0.0.1:{server.server_port}")
        finally:
            browser.close()
            server.shutdown()
