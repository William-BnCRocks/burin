"""Exercise generated packages with their own Wasm and no server."""
import base64
import hashlib
import os
import sys
from pathlib import Path

from playwright.sync_api import expect, sync_playwright


def check_task_widths(page):
    for width in (320, 390, 599, 600, 601, 768, 899, 900, 901, 1440, 960):
        page.set_viewport_size({"width": width, "height": 480})
        clipped = page.locator("main :is(button,a,input:not([type=hidden]),textarea)").evaluate_all("""nodes =>
            nodes.filter(node => {
                const rect = node.getBoundingClientRect();
                return !rect.height || rect.left < -0.5 || rect.right > innerWidth + 0.5 ||
                    (node.matches('button') && node.scrollWidth > node.clientWidth + 1);
            }).map(node => node.dataset.burinId)""")
        assert not clipped, (width, clipped)
        assert page.evaluate("document.documentElement.scrollWidth <= innerWidth"), width


def exercise(browser, root, disclosures=False):
    origin = "http://localhost/"
    files = {origin + path.relative_to(root).as_posix(): path
             for path in root.rglob("*") if path.is_file()}
    files[origin] = root / "index.html"
    digest = hashlib.sha256((root / "_burin/views.wasm").read_bytes()).digest()
    integrity = "sha256-" + base64.b64encode(digest).decode()
    writes = []
    errors = []
    documents = []

    def serve(route):
        if route.request.is_navigation_request():
            documents.append(route.request.url)
        if route.request.method != "GET":
            return route.abort()
        path = files.get(route.request.url)
        if path is None:
            return route.fulfill(status=404)
        if path.suffix == ".wasm":
            return route.fulfill(path=path, content_type="application/wasm")
        route.fulfill(path=path)

    def open_page(live):
        page = browser.new_page(java_script_enabled=live, viewport={"width": 960, "height": 480})
        page.set_default_timeout(5000)
        page.on("pageerror", lambda error: errors.append(str(error)))
        page.on("request", lambda request: writes.append(request.url) if request.method != "GET" else None)
        page.route("**/*", serve)
        page.goto(origin)
        return page

    page = open_page(False)
    expect(page.locator(".burin[data-burin-session]")).to_have_attribute("data-burin-wasm", integrity)
    if disclosures:
        page.locator('summary[data-burin-id="2"]').click()
        page.locator('summary[data-burin-id="3"]').click()
        expect(page.locator('input[name="note"]')).to_have_value("Original")
    else:
        expect(page.locator('form[action] button[type=submit][data-burin-id="2"]')).to_be_visible()
        expect(page.get_by_text("0 of 2 completed", exact=True)).to_be_visible()
        check_task_widths(page)
        page.locator('[data-burin-id="7"]').click()
        expect(page.locator('[data-burin-id="8"]')).to_be_visible()
    page.close()

    page = open_page(True)
    expect(page.locator("main[data-burin-ready]")).to_have_count(1)
    documents.clear()
    page.context.set_offline(True)

    def control(key):
        return page.locator(f'[data-burin-id="{key}"]')

    if disclosures:
        expect(page.locator("[data-burin-command-ui], [data-burin-commands], [data-burin-palette]")).to_have_count(0)
        preview = page.get_by_text("Preview text", exact=True)
        expect(preview).to_be_visible()
        expect(control(3)).to_be_hidden()
        expect(control(4)).to_have_value("Original")
        control(1).click()
        expect(page).to_have_title("Help")
        page.go_back()
        expect(page).to_have_title("Notes")
        expect(control(3)).to_be_hidden()
        control(5).click()
        expect(preview).to_be_hidden()
        expect(control(4)).to_be_visible()
        expect(control(4)).to_have_value("Original")
        control(4).fill("Nested draft")
        control(3).click()
        control(2).click()
        control(6).click()
        expect(page.get_by_role("alert")).to_be_visible()
        expect(control(3)).to_be_hidden()
        control(5).click()
        expect(page.get_by_role("alert")).to_have_count(0)
        expect(preview).to_be_visible()
        control(5).click()
        expect(preview).to_be_hidden()
        # Both explicit closures override the new open defaults.
        expect(control(3)).to_be_hidden()
        control(2).click()
        expect(control(4)).to_be_hidden()
        control(1).click()
        expect(page).to_have_title("Help")
        page.go_back()
        expect(control(3)).to_be_visible()
        expect(control(4)).to_be_hidden()
        control(3).click()
        expect(control(4)).to_have_value("Nested draft")

        # Programmatic activation leaves the field focused during dispatch.
        field = control(8)
        expect(field).to_have_value("First")
        field.fill("a draft!")
        original = field.evaluate_handle("""node => {
            node.setSelectionRange(2, 7, "backward");
            return node;
        }""")

        def expect_original():
            expect(field).to_have_value("a draft!")
            assert field.evaluate("""(node, old) => node === old && document.activeElement === node &&
                node.selectionStart === 2 && node.selectionEnd === 7 &&
                node.selectionDirection === 'backward'""", original)

        control(6).evaluate("node => node.click()")
        expect(page.get_by_role("alert")).to_be_visible()
        expect_original()
        control(9).evaluate("node => node.click()")
        expect(page.get_by_role("alert")).to_have_count(0)
        expect_original()

        ime = page.context.new_cdp_session(page)
        field.evaluate("""node => node.addEventListener("input", event => {
            node.sawComposition = event.isComposing;
        }, {once: true})""")
        ime.send("Input.imeSetComposition", {"text": "候補", "selectionStart": 0, "selectionEnd": 2})
        expect(field).to_have_value("a 候補!")
        assert field.evaluate("node => node.sawComposition && node.selectionStart === 2 && node.selectionEnd === 4")
        control(10).evaluate("node => node.click()")
        expect(field).to_have_value("Second")
        assert field.evaluate("""(node, old) => !old.isConnected && node !== old &&
            document.activeElement !== node && node.selectionStart === node.selectionEnd""", original)
        original.dispose()
        field.focus()
        field.evaluate("node => node.setSelectionRange(6, 6)")
        ime.send("Input.insertText", {"text": "!"})
        expect(field).to_have_value("Second!")
        ime.detach()

        control(1).evaluate("node => node.click()")
        expect(page).to_have_title("Help")
        page.go_back()
        expect(page).to_have_title("Notes")
        expect(field).to_be_focused()
        expect(field).to_have_value("Second!")

        control(1).evaluate("node => node.click()")
        expect(page).to_have_title("Help")
        expect(control(11)).to_have_text("Show first")
        control(11).click()
        expect(control(11)).to_have_text("Show second")
        page.go_back()
        expect(page).to_have_title("Notes")
        expect(page.locator("main[data-burin-view]")).to_be_focused()
        expect(field).to_have_value("First")

        # The fixture traps if the host passes the no-control sentinel to identity.
        wasm = base64.b64encode((root / "_burin/views.wasm").read_bytes()).decode()
        assert page.evaluate("""async encoded => {
            const bytes = Uint8Array.from(atob(encoded), c => c.charCodeAt(0));
            const { instance } = await WebAssembly.instantiate(bytes);
            const owner = instance.exports.burin_ui_session_owner;
            return owner(8, 0) !== 0n && owner(0, 0) === 0n && owner(0, 1) === 0n;
        }""", wasm)

        def expect_no_commands():
            expect(page.locator("[data-burin-command-ui], [data-burin-commands], [data-burin-palette]")).to_have_count(0)
            assert page.evaluate("""() => document.dispatchEvent(new KeyboardEvent("keydown",
                {key: "k", ctrlKey: true, cancelable: true}))""")

        expect_no_commands()
        for _ in range(2):
            control(10).click()
            expect(field).to_have_value("Second")
            launcher = page.get_by_role("button", name="Record commands")
            expect(launcher).to_be_visible()
            control(9).click()
            expect(launcher).to_have_attribute("aria-expanded", "false")
            launcher.click()
            expect(page.get_by_role("combobox")).to_be_focused()
            expect(control(12)).to_have_attribute("aria-expanded", "true")
            page.keyboard.press("Escape")
            expect(launcher).to_be_focused()
            page.keyboard.press("Control+k")
            expect(page.locator("dialog")).to_have_count(1)
            expect(page.get_by_role("option", name="Return to first")).to_be_visible()
            page.keyboard.press("Enter")
            expect(field).to_have_value("First")
            expect(page.locator("main[data-burin-view]")).to_be_focused()
            expect_no_commands()
        assert not documents, documents
        assert not writes, writes
        assert not errors, errors
        page.close()
        return

    def rows():
        return page.locator("input[data-burin-id],textarea[data-burin-id]").evaluate_all(
            "nodes => nodes.map(n => +n.dataset.burinId).filter(id => id >= 10 && id % 10 === 0)")

    def add(value):
        before = rows()
        control(1).fill(value)
        control(2).click()
        expect(control(1)).to_have_value("")
        added, = set(rows()) - set(before)
        expect(control(added)).to_have_value(value)
        return added

    control(1).evaluate("node => node.setCustomValidity('blocked')")
    control(2).click()
    expect(control(1)).to_be_focused()
    control(1).evaluate("node => node.setCustomValidity('')")
    before = rows()
    control(1).fill("x" * 4097)
    control(2).click()
    expect(control(1)).to_have_value("x" * 4097)
    assert rows() == before
    # A draft the session cannot take keeps the reader on this entry.
    page.evaluate("window.sameDocument = true")
    refusal = page.get_by_text("Could not keep unsaved changes, so this page stayed open.", exact=True)
    tasks_url = page.url
    length = page.evaluate("history.length")

    def expect_stayed():
        expect(refusal).to_be_visible()
        expect(refusal).to_have_attribute("role", "alert")
        expect(page).to_have_url(tasks_url)
        expect(page).to_have_title("Tasks")
        assert page.evaluate("history.length") == length

    control(7).click()
    expect_stayed()
    expect(control(1)).to_have_value("x" * 4097)
    # Observe delegation without allowing a real offline navigation.
    declined = """(link, suffix) => {
        const href = link.href;
        link.href += suffix;
        const before = JSON.stringify([history.length, history.state, location.href]);
        let delegated = false;
        window.addEventListener("click", event => {
            delegated = !event.defaultPrevented;
            event.preventDefault();
        }, {once: true});
        link.click();
        link.href = href;
        return delegated && before === JSON.stringify([history.length, history.state, location.href]);
    }"""
    # Routes this module does not render still leave natively.
    assert control(7).evaluate(declined, ".missing")
    assert control(7).evaluate(declined, "?" + "x" * 2048)
    control(1).fill("within capacity")
    control(7).click()
    expect(page).to_have_title("Task help")
    expect(refusal).to_have_count(0)
    page.go_back()
    expect(page).to_have_title("Tasks")
    expect(control(1)).to_have_value("within capacity")
    length = page.evaluate("history.length")
    assert control(7).evaluate(declined, ".missing")
    assert control(7).evaluate(declined, "?" + "x" * 2048)
    first = add('Review <b> & "notes"')
    second = add("Second")
    order = rows()
    upper, lower = sorted((first, second), key=order.index)
    control(upper).fill("unsaved draft")
    control(upper).evaluate("""node => {
        node.focus();
        node.setSelectionRange(2, 6);
        node.setCustomValidity("retain this error");
        window.editor = node;
        window.offset = scrollY;
    }""")
    control(lower + 3).evaluate("node => node.click()")
    assert rows().index(lower) < rows().index(upper)
    expect(control(upper)).to_have_value("unsaved draft")
    expect(control(upper)).to_be_focused()
    assert page.evaluate("""document.activeElement === editor &&
        editor.selectionStart === 2 && editor.selectionEnd === 6 && scrollY === offset""")
    assert control(upper).evaluate("node => node.validity.customError")
    check_task_widths(page)
    assert page.evaluate("document.activeElement === editor && editor.selectionStart === 2 && editor.selectionEnd === 6")
    expect(control(upper)).to_have_value("unsaved draft")
    control(upper).evaluate("node => node.setCustomValidity('')")
    control(upper + 1).click()
    expect(control(upper)).to_have_value("unsaved draft")
    control(upper + 2).click()
    control(lower).fill("pending rename")
    control(5).click()
    assert rows() == [upper]
    expect(page.get_by_text("1 of 4 completed", exact=True)).to_be_visible()
    control(4).click()
    expect(control(upper)).to_have_count(0)
    expect(control(lower)).to_have_value("pending rename")
    control(3).click()
    expect(control(upper)).to_have_value("unsaved draft")
    control(lower).fill("draft across history")
    control(7).click()
    expect(control(8)).to_be_visible()
    expect(page).to_have_title("Task help")
    page.go_back()
    expect(control(lower)).to_have_value("draft across history")
    control(lower).fill("edited before forward")
    page.go_forward()
    expect(control(8)).to_be_visible()
    page.go_back()
    expect(page).to_have_title("Tasks")
    expect(control(lower)).to_have_value("edited before forward")
    expect(control(upper)).to_have_value("unsaved draft")
    # Forward and Back return to the entry left, without new entries.
    control(lower).fill("y" * 4097)
    page.go_forward()
    expect_stayed()
    expect(control(lower)).to_have_value("y" * 4097)
    expect(control(upper)).to_have_value("unsaved draft")
    control(lower).fill("edited before forward")
    page.go_forward()
    expect(page).to_have_title("Task help")
    expect(refusal).to_have_count(0)
    control(8).click()
    expect(page).to_have_title("Tasks")
    length = page.evaluate("history.length")
    control(upper).fill("z" * 4097)
    page.go_back()
    expect_stayed()
    expect(control(upper)).to_have_value("z" * 4097)
    expect(control(lower)).to_have_value("edited before forward")
    control(upper).fill("unsaved draft")
    page.go_back()
    expect(page).to_have_title("Task help")
    page.go_forward()
    expect(page).to_have_title("Tasks")
    expect(control(upper)).to_have_value("unsaved draft")
    expect(control(lower)).to_have_value("edited before forward")
    assert page.evaluate("history.length") == length
    control(lower).evaluate("node => node.setCustomValidity('blocked')")
    control(lower + 4).click()
    expect(control(lower)).to_be_focused()
    control(lower).evaluate("node => node.setCustomValidity('')")
    control(lower + 4).click()
    expect(control(lower)).to_have_count(0)
    control(6).click()
    expect(control(lower)).to_have_value("Second" if lower == second else 'Review <b> & "notes"')
    assert control(lower).evaluate("node => node.validity.valid")
    # The kept field takes the saved title, so its old selection is dropped.
    control(lower).fill("  spaced title  ")
    control(lower).evaluate("""node => {
        node.focus();
        node.setSelectionRange(0, 4);
        window.editor = node;
    }""")
    control(lower + 1).evaluate("node => node.click()")
    expect(control(lower)).to_have_value("spaced title")
    assert page.evaluate("document.activeElement === editor && editor.selectionStart === 12 && editor.selectionEnd === 12")
    assert page.evaluate("window.sameDocument === true")
    assert not documents, documents
    assert not writes, writes
    assert not errors, errors
    page.close()


if __name__ == "__main__":
    with sync_playwright() as driver:
        browser = driver.chromium.launch(executable_path=os.getenv("CHROME"))
        exercise(browser, Path(sys.argv[1] if len(sys.argv) > 1 else "zig-out/tasks"))
        if len(sys.argv) > 2:
            exercise(browser, Path(sys.argv[2]), disclosures=True)
        browser.close()
