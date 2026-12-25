"""Real Chromium checks for embedded pages, fullscreen and pointer lock.

Usage: surface.py <site built from examples/surface.zig>
"""
import os
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from threading import Thread
from urllib.parse import urlsplit

from playwright.sync_api import Error, expect, sync_playwright

ROOT = Path(sys.argv[1])
TYPES = {".html": "text/html; charset=utf-8", ".css": "text/css", ".js": "text/javascript", ".wasm": "application/wasm"}
# The embedded page stands in for a game: two canvases, keys and movement.
SIGNAL = b"""<!doctype html><title>Signal</title><style>body{margin:0}canvas{display:block}</style>
<canvas id="small" width="50" height="40"></canvas><canvas id="big" width="300" height="200"></canvas>
<script>
    var keys = [], moves = 0;
    addEventListener("keydown", event => keys.push(event.code));
    addEventListener("mousemove", event => { if (document.pointerLockElement) moves += Math.abs(event.movementX); });
</script>"""
requests = []


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        path = urlsplit(self.path).path
        requests.append(self.path)
        name = "index.html" if path == "/" else path[1:]
        file = ROOT / name
        data = SIGNAL if name == "signal.html" else file.read_bytes() if file.is_file() else None
        if self.path == "/console.html?twice":
            # A second button for the same embed, with its own hint.
            start = data.index(b"<button")
            end = data.index(b"</button>", start) + 9
            data = data[:end] + data[start:end].replace(b"Full screen", b"Wide view").replace(
                b"Press Esc to exit fullscreen", b"Esc leaves the wide view") + data[end:]
        self.send_response(200 if data is not None else 404)
        self.send_header("Content-Type", TYPES.get(file.suffix, "text/plain"))
        self.send_header("Cross-Origin-Opener-Policy", "same-origin")
        self.send_header("Cross-Origin-Embedder-Policy", "require-corp")
        self.send_header("Content-Security-Policy", "default-src 'self'; script-src 'self' 'wasm-unsafe-eval'"
                         if name != "signal.html" else "frame-ancestors 'self'")
        self.send_header("Content-Length", str(len(data or b"")))
        self.end_headers()
        self.wfile.write(data or b"")


def until(frame, condition, timeout=5):
    # The page's policy forbids the eval behind Playwright's own polling.
    deadline = time.monotonic() + timeout
    while True:
        try:
            value = frame.evaluate(condition)
        except Error:  # The document is changing.
            value = None
        if value:
            return value
        if time.monotonic() > deadline:
            raise AssertionError(condition)
        time.sleep(.02)


LOADED = "document.querySelector('iframe').contentDocument?.querySelector('#big') && true"


def console(page, origin, target="/console.html"):
    page.goto(origin + target)
    until(page, LOADED)
    return page.frames[1]


def forwarding(page, origin):
    requests.clear()
    page.goto(origin)
    page.wait_for_load_state("networkidle")
    assert "/_burin/views.wasm" in requests and not any("surface" in path for path in requests), requests
    assert "surface" not in page.content()
    # The router hands the page over, so its own document and script load.
    page.locator("main[data-burin-ready]").wait_for(state="attached")
    page.evaluate("window.kept = true")
    page.get_by_role("link", name="Console").click()
    page.wait_for_url("**/console.html?band=7&note=a%20b")
    until(page, LOADED)
    assert page.evaluate("window.kept") is None
    assert "/_burin/surface-v1.js" in requests and "/signal.html?band=7&note=a%20b" in requests, requests

    frame = console(page, origin, "/console.html?band=7#dial")
    assert frame.url == origin + "/signal.html?band=7#dial"
    assert frame.evaluate("crossOriginIsolated"), "isolation did not reach the frame"
    before = page.evaluate("history.length")
    frame.evaluate("window.kept = true")
    page.evaluate("location.hash = 'room'")
    until(frame, "location.hash === '#room'")
    page.evaluate("history.back()")
    until(frame, "location.hash === '#dial'")
    page.evaluate("location.hash = ''")
    until(frame, "location.hash === ''")
    assert frame.evaluate("window.kept") and page.evaluate("history.length") == before + 1
    # Leaving for a plain page works through the router again.
    page.locator("main[data-burin-ready]").wait_for(state="attached")
    page.evaluate("window.kept = true")
    page.get_by_role("link", name="All stations").click()
    page.wait_for_url("**/?from=console")
    expect(page.get_by_role("heading")).to_have_text("Station")
    assert page.evaluate("window.kept"), "the router did not open the plain page"


def typed(page, frame, key):
    page.keyboard.press(key)
    until(frame, f"keys.at(-1) === '{key}'")


FILLS = """() => {
    const surface = document.querySelector('[data-burin-surface]');
    const box = surface.querySelector('iframe').getBoundingClientRect();
    return document.fullscreenElement === surface && box.x === 0 && box.y === 0 &&
        box.width === innerWidth && box.height === innerHeight;
}"""
# Every point of the old bar and the corners belongs to the embedded page.
CLEAR = """() => [[5, 5], [innerWidth / 2, 20], [innerWidth / 2, 45], [innerWidth - 5, 5], [innerWidth / 2, innerHeight - 5]]
    .every(([x, y]) => document.elementFromPoint(x, y)?.localName === 'iframe')"""


def fullscreen(page, origin):
    frame = console(page, origin)
    typed(page, frame, "KeyW")  # Focused without a click.
    button = page.locator("[data-burin-action=fullscreen]")
    bar = page.get_by_role("link", name="All stations")
    expect(button).to_have_attribute("aria-pressed", "false")
    # The browser handles a real Escape before the page and injected keys never
    # reach it. Leaving by script sends the page the same change event.
    for wait in (True, False):
        button.click()
        start = time.monotonic()
        until(page, FILLS)
        hint = page.locator("[data-burin-exit]")
        expect(hint).to_have_text("Press Esc to exit fullscreen")
        assert hint.evaluate("el => el.localName + getComputedStyle(el).pointerEvents") == "divnone"
        expect(button).to_have_attribute("aria-pressed", "true")
        assert button.text_content() == "Exit full screen"
        typed(page, frame, "KeyA")
        # The hint fades by itself and leaves nothing over the embedded page.
        if wait:
            expect(hint).to_have_count(0, timeout=6000)
            assert 2.5 < time.monotonic() - start < 5, "hint lasted the wrong time"
            assert page.evaluate(CLEAR), "something still covers the embed"
            assert page.locator("[data-burin-surface] > *").count() == 2  # The frame and its noscript.
        page.evaluate("document.exitFullscreen()")
        until(page, "!document.fullscreenElement")
        expect(hint).to_have_count(0)
        expect(bar).to_be_visible()
        assert bar.evaluate("el => { const b = el.getBoundingClientRect(); return document.elementFromPoint(b.x + 5, b.y + 5) === el; }")
        expect(button).to_have_attribute("aria-pressed", "false")
        expect(button).to_have_text("Full screen")
        typed(page, frame, "KeyD" if wait else "KeyS")


def own_fullscreen(page, origin):
    """The embedded page fills the screen itself, without the outer button."""
    frame = console(page, origin, "/console.html?twice")
    button = page.locator("[data-burin-action=fullscreen]").first
    frame.evaluate("document.querySelector('#big').onclick = event => event.target.requestFullscreen(); 0")
    for key in ("KeyW", "KeyA"):
        frame.locator("#big").click()
        until(page, "document.fullscreenElement?.localName === 'iframe'")
        expect(button).to_have_attribute("aria-pressed", "true")
        assert button.text_content() == "Exit full screen"
        assert not page.locator("[data-burin-exit]").count()
        # The outer button leaves instead of asking again.
        button.evaluate("el => el.click()")
        until(page, "!document.fullscreenElement")
        expect(button).to_have_attribute("aria-pressed", "false")
        typed(page, frame, key)
    page.get_by_role("button", name="Wide view").click()
    expect(page.locator("[data-burin-exit]")).to_have_text("Esc leaves the wide view")
    page.evaluate("document.exitFullscreen()")
    until(page, "!document.fullscreenElement")


def pointer_lock(page, origin):
    frame = console(page, origin)
    button = page.locator("[data-burin-action=pointer_lock]")

    def state(on):
        expect(button).to_have_attribute("aria-pressed", str(on).lower())
        expect(button).to_have_text("Mouse locked" if on else "Lock mouse")

    def press():
        # Chrome refuses a new lock for about a second after a release.
        for _ in range(12):
            button.click()
            try:
                return until(frame, "document.pointerLockElement?.id", .4)
            except AssertionError:
                state(False)
        raise AssertionError("the lock never started")

    state(False)
    assert press() == "big", "expected the largest canvas"
    state(True)
    page.mouse.move(300, 300)
    page.mouse.move(340, 300)
    until(frame, "moves > 0")
    typed(page, frame, "KeyW")
    # The embedded page releases it, then takes another target itself.
    frame.evaluate("document.exitPointerLock()")
    state(False)
    frame.locator("#small").evaluate("el => el.onclick = () => el.requestPointerLock()")
    for _ in range(12):
        frame.locator("#small").click()
        if page.evaluate("!!document.querySelector('iframe').contentDocument.pointerLockElement"):
            break
        time.sleep(.2)
    state(True)
    frame.evaluate("document.exitPointerLock()")
    state(False)
    assert press() == "small", "expected the page's own target"
    state(True)
    # A reload drops the lock and brings a new document to follow.
    frame.evaluate("location.reload()")
    state(False)
    until(page, "document.querySelector('iframe').contentDocument?.readyState === 'complete'")
    assert press() == "big"
    state(True)
    frame.evaluate("document.exitPointerLock()")
    state(False)
    # Refusals: a rejected promise, and an older browser that only sends an event.
    for refusal in ("() => Promise.reject(Error())",
                    "() => { document.dispatchEvent(new Event('pointerlockerror')); }", "() => { throw Error(); }"):
        frame.evaluate(f"HTMLElement.prototype.requestPointerLock = {refusal}; 0")
        button.click()
        state(False)


def disabled(page, origin):
    frame = console(page, origin, "/chart.html?band=7")
    assert frame.url == origin + "/signal.html"
    button = page.get_by_role("button", name="Lock mouse")
    expect(button).to_be_visible()
    expect(button).to_be_disabled()
    assert float(button.evaluate("el => getComputedStyle(el).opacity")) < 1
    button.click(force=True)
    assert not frame.evaluate("document.pointerLockElement")
    assert page.evaluate("document.activeElement === document.body"), "focus = false took the keyboard"
    allow = page.locator("iframe").get_attribute("allow")
    assert allow == "fullscreen 'none'; microphone 'none'; gamepad 'none'; autoplay 'none'", allow
    assert not frame.evaluate("document.fullscreenEnabled")


def touch(browser, origin):
    context = browser.new_context(has_touch=True, is_mobile=True, viewport={"width": 390, "height": 780})
    page = context.new_page()
    console(page, origin)
    if page.evaluate("matchMedia('(any-pointer: fine)').matches"):
        print("skipped: this browser reports a fine pointer on a touch device")
    else:
        expect(page.locator("[data-burin-action=pointer_lock]")).to_be_hidden()
    assert page.evaluate("matchMedia('(pointer: coarse)').matches")
    page.locator("[data-burin-action=fullscreen]").tap()
    until(page, "document.fullscreenElement")
    leave = page.get_by_role("button", name="Exit fullscreen")
    expect(leave).to_be_visible()
    leave.tap()
    until(page, "!document.fullscreenElement")
    expect(page.get_by_role("link", name="All stations")).to_be_visible()
    context.close()


def fallback(browser, origin):
    # Without support a button never appears.
    page = browser.new_page()
    page.add_init_script("""delete Element.prototype.requestPointerLock;
        Object.defineProperty(Document.prototype, 'fullscreenEnabled', { get: () => false });""")
    console(page, origin)
    expect(page.locator("[data-burin-action]")).to_have_count(2)
    assert not page.locator("[data-burin-action]:visible").count()
    page.close()
    page = browser.new_page(java_script_enabled=False)
    page.goto(origin + "/console.html")
    assert not page.locator("[data-burin-action]:visible").count()
    page.get_by_role("link", name="Signal room").click()
    page.wait_for_url("**/signal.html")
    page.close()


if __name__ == "__main__":
    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server, sync_playwright() as driver:
        Thread(target=server.serve_forever, daemon=True).start()
        origin = "http://127.0.0.1:%d" % server.server_port
        # The full browser. The headless shell has no fullscreen window.
        options = {"executable_path": os.environ["CHROME"]} if os.getenv("CHROME") else {"channel": "chromium"}
        browser = driver.chromium.launch(**options)
        try:
            for check in (forwarding, fullscreen, own_fullscreen, pointer_lock, disabled):
                page = browser.new_page()
                errors = []
                page.on("pageerror", lambda error: errors.append(str(error)))
                check(page, origin)
                assert not errors, errors
                page.close()
                print(check.__name__, "passed")
            for check in (touch, fallback):
                check(browser, origin)
                print(check.__name__, "passed")
        finally:
            browser.close()
            server.shutdown()
