"""Test zig build navigation using Python Playwright + Chromium."""
import os
import subprocess
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from threading import Thread
from urllib.parse import parse_qs

from playwright.sync_api import expect, sync_playwright


def compare_native(page, action=None):
    """Compare actual DOM text and computed styles to the linked native library."""
    probe = os.getenv("BURIN_COMPONENT_PROBE")
    if not probe:
        return
    command = [probe] if action is None else [probe, str(action)]
    native = subprocess.check_output(command, text=True).splitlines()
    actual = page.locator(".burin").evaluate("""root => {
        const color = css => {
            const parts = css.match(/[.0-9]+/g).map(Number);
            const alpha = Math.round(255 * (parts[3] ?? 1));
            return [...parts.slice(0,3), alpha].map(x => x.toString(16).padStart(2, "0")).join("");
        };
        const lines = [];
        for (const el of root.querySelectorAll("b,main,h1,h2,p,small,[data-burin-id]")) {
            if (el.matches("main")) lines.push(["page", document.title, location.pathname]);
            else if (!el.dataset.burinId) lines.push(["text", el.textContent]);
            else {
                const style = getComputedStyle(el);
                const label = el.labels?.[0]?.firstChild.textContent ?? el.textContent;
                lines.push(["control", el.dataset.burinId, label, color(style.color),
                    color(style.backgroundColor), parseFloat(style.fontSize), style.fontWeight,
                    parseFloat(style.borderRadius), parseFloat(style.borderTopWidth)]);
            }
        }
        return lines.map(fields => fields.join("\\t"));
    }""")
    assert actual == native, (actual, native)


def exercise(browser, mode, width):
    page = browser.new_page(java_script_enabled=mode != "disabled",
                            viewport={"width": width, "height": 720})
    page.set_default_timeout(5000)
    errors, requests = [], []
    page.on("pageerror", lambda error: errors.append(str(error)))
    page.on("request", lambda r: requests.append(r))
    if mode == "missing":
        page.route("**/_burin/navigation-v1.js", lambda route: route.abort())
    if mode == "no-wasm":
        page.route("**/_burin/views.wasm", lambda route: route.abort())
    page.goto(origin + "/")
    enhanced = mode == "enabled"
    main = page.locator("main")
    assert page.locator("html").evaluate("(el) => el.scrollWidth <= innerWidth")
    draft = page.locator("textarea[name=body]")
    send = page.locator('[value="send"]')
    expect(send).to_have_css("background-color", "rgb(20, 63, 63)")
    expect(send).to_have_css("border-radius", "14px")
    expect(page.locator('[value="draft"]')).to_have_css("background-color", "rgb(255, 255, 255)")
    message = "Blue & gold + 5%\nNext line — 東京"
    expect(main).to_contain_text("Inbox")
    if enhanced:
        expect(main).to_have_attribute("data-burin-ready", "")
        page.context.set_offline(True)
    compare_native(page)
    draft.fill(message)
    page.get_by_role("link", name="Sent", exact=True).click()
    expect(page).to_have_title("Sent")
    expect(main).to_contain_text("Sent")
    compare_native(page, 2)
    if enhanced:
        expect(main).to_be_focused()
        expect(draft).to_have_value(message)
        assert not any(r.is_navigation_request() and r.url.endswith("/sent.html") for r in requests)
    page.go_back()
    expect(page).to_have_title("Inbox")
    page.go_forward()
    expect(page).to_have_title("Sent")
    if enhanced:
        expect(draft).to_have_value(message)
        assert not any(r.url.endswith("/sent.html") for r in requests)
        page.context.set_offline(False)
    draft.fill("")
    page.locator('[value="send"]').click()
    expect(draft).to_be_focused()
    assert not any(r.method == "POST" for r in requests)
    for intent, text in (("draft", ""), ("send", message)):
        draft.fill(text)
        page.locator(f'[value="{intent}"]').click()
        expect(page).to_have_url(origin + "/sent.html?intent=" + intent)
        if enhanced:
            expect(main).to_be_focused()
        post = [r for r in requests if r.method == "POST"][-1]
        assert post.is_navigation_request() != enhanced
        assert parse_qs(post.post_data, keep_blank_values=True) == {
            "intent": [intent], "body": [text.replace("\n", "\r\n")]}
    page.go_back()
    expect(page).to_have_url(origin + "/sent.html?intent=draft")
    expect(page).to_have_title("Sent")
    page.get_by_role("link", name="Account").click()
    expect(page).to_have_title("Account")
    assert any(r.is_navigation_request() and r.url.endswith("/account.html") for r in requests)
    assert sum(r.method == "POST" for r in requests) == 2
    assert not errors, errors
    page.close()
    print(f"{mode} at {width}px passed")


def exercise_edges(browser):
    page = browser.new_page(viewport={"width": 390, "height": 360})
    page.set_default_timeout(5000)
    pages = []
    page.on("request", lambda r: pages.append(r) if r.is_navigation_request() else None)
    page.goto(origin + "/")
    main = page.locator("main")
    expect(main).to_have_attribute("data-burin-ready", "")
    # Keep the focused link at the top while scrolling down with the keyboard.
    page.get_by_role("link", name="Sent", exact=True).focus()
    page.evaluate("window.scrollTo(0, 120)")
    page.keyboard.press("Enter")
    expect(page).to_have_title("Sent")
    length = page.evaluate("history.length")
    page.get_by_role("link", name="Sent", exact=True).click()
    assert page.evaluate("history.length") == length
    page.go_back()
    expect(page).to_have_title("Inbox")
    page.wait_for_function("scrollY === 120")

    # Exercise the browser's form encoder and GET query replacement offline.
    page.context.set_offline(True)
    page.locator("aside").evaluate("""el => el.insertAdjacentHTML("beforeend",
        '<form data-burin-nav method="get" action="/sent.html?discard=1">' +
        '<input name="q" value="road &amp; rail"><button name="sort" value="date">Find</button></form>')""")
    page.get_by_text("Find", exact=True).click()
    expect(page).to_have_url(origin + "/sent.html?q=road+%26+rail&sort=date")
    expect(main).to_contain_text("Sent")
    assert len(pages) == 1
    page.context.set_offline(False)

    # Keep the response pending while Back changes the view under the compose dock.
    pending = []
    page.route("**/messages", lambda route: pending.append(route))
    draft = page.locator("textarea[name=body]")
    draft.fill("keep this draft")
    with page.expect_request("**/messages"):
        page.locator('[value="draft"]').click()
    page.go_back()
    expect(page).to_have_title("Inbox")
    assert len(pending) == 1
    pending[0].fulfill(status=503, body="Unavailable")
    expect(page.get_by_role("alert")).to_contain_text("Could not confirm")
    expect(page).to_have_url(origin + "/")
    expect(draft).to_have_value("keep this draft")
    page.unroute("**/messages")

    # A stalled write only locks its own form. A round trip must invalidate
    # a late redirect even if the URL happens to match the original again.
    page.clock.install()
    pending.clear()
    page.route("**/messages", lambda route: pending.append(route))
    submit = page.locator('[value="draft"]')
    with page.expect_request("**/messages"):
        submit.click()
    submit.click()
    page.get_by_role("link", name="Sent", exact=True).click()
    expect(page).to_have_title("Sent")
    page.get_by_role("link", name="Inbox", exact=True).click()
    expect(page).to_have_title("Inbox")
    assert len(pending) == 1
    pending.pop().fulfill(status=303, headers={"Location": "/sent.html?stale=1"})
    form = page.locator("aside form[method=post]")
    expect(form).not_to_have_attribute("aria-busy", "true")
    expect(page).to_have_url(origin + "/")
    with page.expect_request("**/messages"):
        submit.click()
    page.clock.fast_forward(16000)
    expect(page.get_by_role("alert")).to_contain_text("Could not confirm")
    expect(form).not_to_have_attribute("aria-busy", "true")
    expect(draft).to_have_value("keep this draft")
    pending.pop().abort()  # Release the intercepted request after the client abort.
    page.unroute("**/messages")

    # A dropped POST must never produce a second submission.
    posts = []
    def drop(route):
        posts.append(route.request)
        route.abort()
    page.route("**/messages", drop)
    page.locator('[value="draft"]').click()
    expect(page.get_by_role("alert")).to_contain_text("Could not confirm")
    assert len(posts) == 1
    page.close()
    print("scroll restoration, offline GET and failed POST passed")


def exercise_remounted_form(browser):
    page = browser.new_page()
    page.set_default_timeout(5000)
    page.goto(origin + "/")
    main = page.locator("main")
    expect(main).to_have_attribute("data-burin-ready", "")
    pending = []
    page.route("**/messages", lambda route: pending.append(route))

    # Recreate a page-owned form just as the renderer does after navigation.
    markup = """<form method="post" action="/messages" data-burin-nav data-burin-form="0-1">
        <button name="intent" value="draft">Save page</button></form>"""
    main.evaluate("(el, html) => el.insertAdjacentHTML('beforeend', html)", markup)
    submit = main.get_by_role("button", name="Save page")
    with page.expect_request("**/messages"):
        submit.click()
    page.get_by_role("link", name="Sent", exact=True).click()
    page.get_by_role("link", name="Inbox", exact=True).click()
    main.evaluate("(el, html) => el.insertAdjacentHTML('beforeend', html)", markup)
    submit.click()
    expect(main.locator("form")).not_to_have_attribute("aria-busy", "true")

    # Same endpoint, different form. The persistent compose dock stays usable.
    with page.expect_request("**/messages"):
        page.locator('aside [value="draft"]').click()
    assert len(pending) == 2
    pending[1].fulfill(status=503, body="Unavailable")
    expect(page.locator("aside [role=alert]")).to_be_visible()
    pending[0].fulfill(status=503, body="Unavailable")
    expect(page.locator("main + [role=alert]")).to_be_visible()
    with page.expect_request("**/messages"):
        submit.click()
    assert len(pending) == 3
    pending[2].fulfill(status=503, body="Unavailable")
    expect(main.locator("[role=alert]")).to_be_visible()
    page.close()
    print("Remounted page form lock and independent panel passed")


def run():
    with sync_playwright() as pw:
        browser = pw.chromium.launch(executable_path=os.getenv("CHROME"))
        for width in (320, 390, 768, 1440):
            for mode in ("enabled", "disabled", "missing", "no-wasm"):
                exercise(browser, mode, width)
        exercise_edges(browser)
        exercise_remounted_form(browser)
        browser.close()


class Files(SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory="zig-out/mail", **kwargs)

    def end_headers(self):
        self.send_header("Content-Security-Policy",
                         "default-src 'self'; script-src 'self' 'wasm-unsafe-eval'; "
                         "base-uri 'none'; form-action 'self'")
        super().end_headers()

    def log_message(self, *args):
        pass

    def do_POST(self):
        if self.path != "/messages":
            return self.send_error(404)
        fields = parse_qs(self.rfile.read(int(self.headers["Content-Length"])).decode())
        intent = fields.get("intent")
        if intent not in (["send"], ["draft"]):
            return self.send_error(400)
        self.send_response(303)
        self.send_header("Location", "/sent.html?intent=" + intent[0])
        self.end_headers()


if __name__ == "__main__":
    with ThreadingHTTPServer(("127.0.0.1", 0), Files) as server:
        origin = f"http://127.0.0.1:{server.server_port}"
        Thread(target=server.serve_forever, daemon=True).start()
        try:
            run()
        finally:
            server.shutdown()
