"""Real Chromium checks for the optional server-rendered fragment host."""
from html import escape
import os
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from threading import Event, Thread
from urllib.parse import parse_qs

from playwright.sync_api import expect, sync_playwright

SCRIPT = Path(__file__).resolve().parents[1].joinpath("src/fragments.js").read_bytes()
PAGE = Path(sys.argv[1]).read_text()
posts = []
hold, started = Event(), Event()


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def send(self, data, mime="text/html; charset=utf-8"):
        self.send_response(200)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        try:
            self.wfile.write(data)
        except (ConnectionResetError, BrokenPipeError):
            pass  # Superseding a pending GET can close its socket.

    def do_GET(self):
        if self.path == "/_burin/fragments-v1.js":
            return self.send(SCRIPT, "text/javascript")
        if self.path == "/slow":
            started.set()
            hold.wait(5)
        if self.path == "/plain":
            return self.send(b"<main>Whole page</main>")
        self.page()

    def do_POST(self):
        posts.append(parse_qs(self.rfile.read(int(self.headers["Content-Length"])).decode()))
        if self.path == "/fail":
            return self.send(b"<p>Unconfirmed</p>")
        if self.path == "/save":
            started.set()
            hold.wait(5)
            return self.page()
        self.send_response(303)
        self.send_header("Location", "/plain" if self.path == "/finish" else "/picked")
        self.end_headers()

    def page(self):
        path = escape(self.path)
        # Use the real Zig-rendered page. Only the extra test routes are synthetic.
        probe = f"""<h2>{path}</h2>
              <div id="nested" data-burin-region>{path}</div>
              <a href="/inner" data-burin-fragment="nested">Inner</a>
              <a href="/slow" data-burin-fragment="thread">Slow</a>
              <a href="/plain" data-burin-fragment="thread">Plain</a>
              <a href="/native">Native</a>
              <form action="/search" data-burin-fragment="thread"><input name="q"><button>Find</button></form>
              <form action="/fail" method="post" data-burin-fragment="thread"><button>Fail</button></form>"""
        extra = f"""<section id="other" data-burin-region>{path}</section>
            <a href="/other" data-burin-fragment="other">Other</a>
            <form action="/finish" method="post" data-burin-fragment="thread"><button>Finish</button></form>"""
        self.send(PAGE.replace("</div>", probe + "</div>" + extra, 1).encode())


def check(browser, origin, enabled):
    page = browser.new_page(java_script_enabled=enabled)
    errors = []
    page.on("pageerror", lambda error: errors.append(str(error)))
    page.goto(origin)
    expect(page.get_by_role("radio")).to_have_count(2)
    expect(page.get_by_text("Recommended")).to_have_count(1)
    page.locator("#outside").fill("draft")
    page.locator("textarea").fill("line 1\nline 2")
    page.get_by_text("By bike").click()
    expect(page.locator("h2")).to_have_text("/picked")
    assert posts.pop() == {"option": ["bike"], "id": ["42"], "note": ["line 1\r\nline 2"]}
    expect(page.locator("#outside")).to_have_value("draft" if enabled else "")
    if enabled:
        expect(page.locator("#thread")).to_be_focused()
    page.get_by_text("Next").click()
    expect(page.locator("h2")).to_have_text("/next")
    page.go_back()
    expect(page.locator("h2")).to_have_text("/picked")
    page.go_forward()
    expect(page.locator("h2")).to_have_text("/next")
    page.locator("[name=q]").fill("a & b")
    page.get_by_text("Find").click()
    expect(page.locator("h2")).to_have_text("/search?q=a+%26+b")
    if enabled:
        expect(page.locator("#outside")).to_have_value("draft")
        page.get_by_text("Slow").click()
        assert started.wait(2)
        page.get_by_text("Next").click()
        expect(page.locator("h2")).to_have_text("/next")
        hold.set()
        page.get_by_text("Fail").click()
        expect(page.get_by_role("alert")).to_be_visible()
        assert posts == [{}]
        posts.clear()
        hold.clear()
        started.clear()
    page.get_by_text("Save").click()
    assert not posts
    page.locator("[type=radio]").first.focus()
    page.keyboard.press("ArrowRight")
    expect(page.locator("[type=radio]").last).to_be_checked()
    if enabled:
        page.get_by_text("Save").click()
        assert started.wait(2)
        page.get_by_text("Save").click()
    hold.set()
    if not enabled:
        page.get_by_text("Save").click()
    expect(page.locator("h2")).to_have_text("/save")
    assert posts == [{"option": ["afternoon"]}]
    posts.clear()
    if enabled:
        expect(page).to_have_url(origin + "/next")
        page.get_by_text("Native").click()
        expect(page.locator("#outside")).to_have_value("")
        page.get_by_text("Plain").click()
        expect(page.locator("main")).to_have_text("Whole page")
    assert not errors, errors
    page.close()


def history_and_focus(browser, origin):
    page = browser.new_page()
    # Update a descendant before its ancestor. Restore both from one document.
    page.goto(origin)
    page.get_by_role("link", name="Inner").click()
    expect(page.locator("#thread #nested")).to_have_text("/inner")
    page.get_by_text("Next").click()
    expect(page.locator("#thread #nested")).to_have_text("/next")
    page.go_back()
    expect(page.locator("h2")).to_have_text("/inner")
    expect(page.locator("#thread #nested")).to_have_text("/inner")
    page.go_forward()
    expect(page.locator("#thread #nested")).to_have_text("/next")
    page.goto(origin + "/#latest")
    page.locator("#outside").fill("draft")
    page.get_by_text("Next").click()
    expect(page.locator("h2")).to_have_text("/next")
    page.get_by_role("link", name="Other").click()
    expect(page.locator("#other")).to_have_text("/other")
    page.go_back()
    expect(page.locator("#other")).to_have_text("/next")
    page.go_back()
    expect(page).to_have_url(origin + "/#latest")
    expect(page.locator("h2")).to_have_text("/")
    page.go_forward()
    expect(page.locator("h2")).to_have_text("/next")
    expect(page.locator("#outside")).to_have_value("draft")

    hold.clear()
    started.clear()
    page.get_by_text("Slow").click()
    assert started.wait(2)
    page.locator("#outside").fill("still typing")
    hold.set()
    expect(page.locator("h2")).to_have_text("/slow")
    expect(page.locator("#outside")).to_be_focused()
    expect(page.locator("#outside")).to_have_value("still typing")
    page.get_by_text("Finish").click()
    expect(page.locator("main")).to_have_text("Whole page")
    expect(page).to_have_url(origin + "/plain")
    assert posts == [{}]
    page.close()


if __name__ == "__main__":
    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server, sync_playwright() as driver:
        Thread(target=server.serve_forever, daemon=True).start()
        try:
            browser = driver.chromium.launch(executable_path=os.getenv("CHROME"))
            for enabled in (True, False):
                check(browser, "http://127.0.0.1:%d" % server.server_port, enabled)
            history_and_focus(browser, "http://127.0.0.1:%d" % server.server_port)
            browser.close()
            print("Fragment navigation and native fallback passed")
        finally:
            hold.set()
            server.shutdown()
