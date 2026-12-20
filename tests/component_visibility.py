"""Chromium coverage for generated HTML and Wasm command visibility.

Build first with:
    zig build navigation "-Dcomponent-app=examples/visibility.zig" -Dout-dir=visibility -Dsluice=false -j1
"""
import os
from pathlib import Path
from urllib.parse import parse_qsl

from playwright.sync_api import expect, sync_playwright


def resize(page, width):
    page.set_viewport_size({"width": width, "height": 720})
    # Let the browser deliver resize and update focus before sending keys.
    if page.locator("main[data-burin-ready]").count():
        page.evaluate("""() => new Promise(done =>
            requestAnimationFrame(() => requestAnimationFrame(() => done())))""")


def geometry(page, width):
    resize(page, width)
    row = page.locator("form > .row")
    layout = row.evaluate("""row => {
        const style = getComputedStyle(row);
        const rect = row.getBoundingClientRect();
        return {
            left: rect.left + parseFloat(style.paddingLeft) + row.clientLeft,
            right: rect.left + row.clientLeft + row.clientWidth - parseFloat(style.paddingRight),
            gap: parseFloat(style.columnGap),
            panes: Array.from(row.children, child => {
                const box = child.getBoundingClientRect();
                return [box.left, box.right];
            })
        };
    }""")
    sidebar, draft, inspector = layout["panes"]
    left, right, gap = layout["left"], layout["right"], layout["gap"]
    if width >= 600:
        assert sidebar == [left, left + 140], (width, layout)
        left += 140 + gap
    else:
        assert sidebar == [0, 0], (width, layout)
    if width >= 900:
        assert inspector == [right - 190, right], (width, layout)
        right -= 190 + gap
    else:
        assert inspector == [0, 0], (width, layout)
    assert draft == [left, right] and right > left, (width, layout)
    assert page.locator('[data-burin-id="1"]').is_visible() == (width >= 600)
    assert page.locator('[name="compact"]').is_visible() == (600 <= width < 900)
    assert page.locator('[name="note"]').is_visible() == (width >= 900)
    hidden = page.locator('input[type=hidden][name=workspace]')
    assert hidden.input_value() == "main" and hidden.is_hidden()
    assert hidden.get_attribute("data-burin-id") is None
    assert hidden.evaluate("el => new FormData(el.form).get(el.name)") == "main"


def commands(page):
    compact = page.locator('[name="compact"]')
    launcher = page.locator('[data-burin-commands="launcher"]')
    option = page.get_by_role("option", name="Toggle compact")
    launcher.focus()
    page.keyboard.press("Control+j")
    assert not compact.is_checked()
    page.keyboard.press("Control+k")
    query = page.get_by_role("combobox")
    query.fill("compact")
    expect(option).to_have_count(0)
    page.keyboard.press("Enter")
    expect(query).to_be_focused()
    assert not compact.is_checked()
    assert query.get_attribute("aria-activedescendant") is None

    def expect_compact_selected():
        expect(option).to_be_enabled()
        expect(option).to_have_attribute("aria-selected", "true")
        expect(query).to_have_attribute("aria-activedescendant", option.get_attribute("id"))

    resize(page, 899)
    expect_compact_selected()
    resize(page, 599)
    expect(option).to_have_count(0)
    assert query.get_attribute("aria-activedescendant") is None
    resize(page, 600)
    expect_compact_selected()
    page.keyboard.press("Enter")
    expect(compact).to_be_checked()
    page.keyboard.press("Control+j")
    expect(compact).not_to_be_checked()

    # A visible opener regains focus. A vanished one must yield to the launcher.
    compact.focus()
    page.keyboard.press("Control+k")
    resize(page, 899)
    page.keyboard.press("Escape")
    expect(compact).to_be_focused()
    page.keyboard.press("Control+k")
    resize(page, 900)
    page.keyboard.press("Escape")
    expect(launcher).to_be_focused()

    page.keyboard.press("Control+d")
    popup = page.locator('[data-burin-commands="popover"]')
    expect(popup).to_be_visible()
    for width in (899, 599, 600):
        resize(page, width)
        anchor = page.locator('[name="draft"]').bounding_box()
        box = popup.bounding_box()
        expected = max(8, min(anchor["x"], width - box["width"] - 8))
        assert abs(box["x"] - expected) < 1, (width, anchor, box)
        assert option.is_enabled() == (width >= 600)
        if width < 600:
            page.keyboard.press("Enter")
            expect(popup).to_be_visible()
            assert not compact.is_checked()
    page.keyboard.press("Escape")


def submissions(page, origin, live):
    draft = page.locator('[name="draft"]')
    note = page.locator('[name="note"]')
    compact = page.locator('[name="compact"]')
    save = page.get_by_role("button", name="Save")
    draft_text = "Draft + revisions"
    note_text = "Inspector & café = ready"
    resize(page, 900)
    note.fill(note_text)
    draft.fill(draft_text)

    for checked in (True, False):
        resize(page, 600)
        compact.set_checked(checked)
        for width in (599, 600, 899, 900):
            # Keep focus on a field that survives every breakpoint.
            draft.focus()
            resize(page, width)
            expect(draft).to_be_focused()
            if live and width in (599, 900):
                save.focus()
                page.keyboard.press("Control+j")
                expect(save).to_be_focused()
            assert compact.is_checked() == checked
            assert draft.input_value() == draft_text
            assert note.input_value() == note_text

            expected = [("workspace", "main")]
            if checked:
                expected.append(("compact", "yes"))
            expected.extend([("draft", draft_text), ("note", note_text), ("action", "save")])
            with page.expect_response(lambda r: r.request.method == "POST") as sent:
                save.click()
            response = sent.value
            request = response.request
            assert request.url == origin and response.status == 204
            assert request.resource_type == ("fetch" if live else "document")
            fields = parse_qsl(request.post_data, keep_blank_values=True, strict_parsing=True)
            assert fields == expected, (width, checked, fields)
            expect(page.locator("form")).not_to_have_attribute("aria-busy", "true")


def check(browser, live, scale):
    root = Path("zig-out/visibility")
    origin = "http://localhost/"
    files = {origin + p.relative_to(root).as_posix(): p for p in root.rglob("*") if p.is_file()}
    files[origin] = files[origin + "?start"] = root / "index.html"

    def serve(route):
        # No replacement document or redirect. Reuse the edits across submissions.
        if route.request.method == "POST" and route.request.url == origin:
            return route.fulfill(status=204)
        path = files.get(route.request.url)
        if not path:
            return route.fulfill(status=404)
        types = {".wasm": "application/wasm", ".js": "text/javascript"}
        route.fulfill(path=path, content_type=types.get(path.suffix))

    page = browser.new_page(java_script_enabled=live, device_scale_factor=scale,
                            viewport={"width": 901, "height": 720})
    page.set_default_timeout(5000)
    errors = []
    page.on("pageerror", lambda error: errors.append(str(error)))
    page.route("**/*", serve)
    page.goto(origin + "?start")
    launcher = page.locator('[data-burin-commands="launcher"]')
    if live:
        expect(page.locator("main[data-burin-ready]")).to_be_visible()
        expect(launcher).to_be_visible()
        # Navigate without moving focus to the link. Back will restore the
        # Inspector only if it still participates in the current layout.
        for width in (900, 899):
            page.get_by_label("Inspector").focus()
            page.get_by_role("link", name="Sidebar").evaluate("link => link.click()")
            page.wait_for_url(origin)
            expect(page.locator("main")).to_be_focused()
            geometry(page, width)
            page.get_by_role("button", name="Save").focus()
            page.go_back()
            page.wait_for_url(origin + "?start")
            target = page.get_by_label("Inspector") if width == 900 else page.locator("main")
            expect(target).to_be_focused()
            resize(page, 901)
    else:
        expect(launcher).to_have_count(0)
    assert page.evaluate("devicePixelRatio") == scale
    draft = page.get_by_label("Draft", exact=True)
    note = page.get_by_label("Inspector", exact=True)
    assert draft.get_attribute("data-burin-id") == "2"
    assert note.get_attribute("data-burin-id") == "3"
    assert page.get_by_role("button", name="Save").get_attribute("data-burin-id") == "4"
    draft.fill("First edit")
    note.fill("Second edit")
    for _ in range(2):
        note.focus()
        focused = note
        for width in (901, 900, 899, 601, 600, 599, 600, 601, 899, 900, 901):
            geometry(page, width)
            assert draft.input_value() == "First edit"
            assert note.input_value() == "Second edit"
            if focused is note and width < 900:
                expect(note).not_to_be_focused()
                page.keyboard.press("Tab")
                expect(page.get_by_role("button", name="Save")).to_be_focused()
                page.keyboard.press("Shift+Tab")
                focused = draft
            expect(focused).to_be_focused()
    if live:
        commands(page)
    submissions(page, origin, live)
    assert not errors, errors
    page.close()
    print("Visibility passed", "Wasm" if live else "HTML", "scale", scale)


if __name__ == "__main__":
    with sync_playwright() as driver:
        browser = driver.chromium.launch(executable_path=os.getenv("CHROME"))
        for scale in (1, 2):
            for live in (False, True):
                check(browser, live, scale)
        browser.close()
