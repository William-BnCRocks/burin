"""Exercise the generated Pocket atlas with and without the Wasm router."""
import os
import time
from pathlib import Path

from playwright.sync_api import expect, sync_playwright

ROOT = Path("zig-out/slides")
ORIGIN = "http://localhost/"
NAMES = ["Estonia", "Austria", "Lithuania"]


def frame(clock, index):
    # Read the painted stripes, text and pseudo-elements together, including fades.
    deadline = time.monotonic() + 5
    while True:
        state = clock.evaluate("""clock => {
            const [flags, titles, controls] = clock.children;
            const dots = [...controls.querySelectorAll('span')];
            const box = el => {
                const {x, y, width, height} = el.getBoundingClientRect();
                return [x, y, width, height];
            };
            // Hidden layers also leave the tab order. Report them below zero.
            const opacity = el => el.checkVisibility({visibilityProperty:true})
                ? +getComputedStyle(el).opacity : -1 - getComputedStyle(el).opacity;
            return {
                flags: [...flags.children].map(opacity),
                titles: [...titles.children].map(opacity),
                dots: dots.map(el => {
                    const dot = getComputedStyle(el, '::before');
                    return opacity(el) > 0 && parseFloat(dot.width) > 0 ? +dot.opacity : -1;
                }),
                colors: [...flags.children].map(el => getComputedStyle(el.firstElementChild).backgroundColor),
                names: [...titles.children].map(el => el.textContent.split(' ')[0]),
                boxes: [...flags.children, ...titles.children, ...dots].map(box),
                width: innerWidth, overflow: document.documentElement.scrollWidth > innerWidth
            };
        }""")
        active = [1 if i == index else -1 for i in range(3)]
        dots = [round(value, 2) for value in state["dots"]]
        if state["flags"] == state["titles"] == active and dots == [1 if on > 0 else .28 for on in active]:
            break
        assert time.monotonic() < deadline, (index, state)
        time.sleep(.02)

    assert state["names"] == NAMES
    assert state["colors"] == ["rgb(0, 114, 206)", "rgb(237, 41, 57)", "rgb(255, 184, 28)"]
    boxes = state["boxes"]
    assert boxes[:3] == [boxes[0]] * 3 and boxes[3:6] == [boxes[3]] * 3, boxes
    assert not state["overflow"] and boxes[0][3] >= 216, state
    assert all(0 <= x and 0 < w <= state["width"] - x and h > 0 for x, _, w, h in boxes)
    assert boxes[0][1] + boxes[0][3] <= boxes[3][1] < boxes[6][1], boxes
    return boxes


def standalone(browser, width):
    page = browser.new_page(java_script_enabled=False, reduced_motion="reduce",
                            viewport={"width": width, "height": 844})
    page.goto((ROOT / "index.html").resolve().as_uri())
    clock = page.locator("[data-burin-layer=clock]")
    assert [clock.locator(f"[data-burin-layer={name}]").count() for name in ("images", "captions", "dots")] == [1, 1, 1]
    assert not page.locator("a[href^='#'], [id^=burin-]").count()
    bounds = frame(clock, 0)
    assert not clock.evaluate("el => el.getAnimations({subtree:true}).length")
    for i in (1, 2, 0):
        clock.get_by_role("radio", name=NAMES[i]).click()
        assert frame(clock, i) == bounds
        assert not clock.evaluate("el => el.getAnimations({subtree:true}).length")

    # Let the real clock cross a tick itself, without sleeping for an interval.
    page.emulate_media(reduced_motion="no-preference")
    seek = """(el, before) => {
        const [cycle] = el.getAnimations();
        if (cycle.playState !== 'running') throw Error(cycle.playState);
        cycle.currentTime = cycle.effect.getTiming().duration / 3 - before;
        return cycle.animationName;
    }"""
    clock.evaluate(seek, 150)
    assert frame(clock, 1) == bounds

    # Choosing Austria restarts the timeline there. After it advances on its
    # own, choosing Austria again restarts it through the other radio bank.
    dot = clock.locator("[data-burin-layer=dots]>span").nth(1)
    dot.click()
    assert frame(clock, 1) == bounds
    chosen = clock.evaluate(seek, 150)
    assert frame(clock, 2) == bounds
    expect(clock.get_by_role("radio", name=NAMES[1])).to_be_checked()
    dot.click()
    assert frame(clock, 1) == bounds
    again = clock.evaluate("el => [el.getAnimations()[0].animationName, el.getAnimations()[0].currentTime]")
    assert again[0] != chosen and again[1] < 3000, (chosen, again)
    clock.evaluate(seek, 150)
    assert frame(clock, 2) == bounds

    page.emulate_media(reduced_motion="reduce")
    page.reload()
    page.keyboard.press("Tab")
    focused = clock.locator("input:focus-visible")
    expect(focused).to_have_accessible_name(NAMES[0])
    assert focused.evaluate("el => getComputedStyle(el.parentElement.parentElement).outlineStyle !== 'none'")
    page.keyboard.press("ArrowRight")
    assert frame(clock, 1) == bounds
    expect(focused).to_have_accessible_name(NAMES[1])
    page.keyboard.press("ArrowLeft")
    assert frame(clock, 0) == bounds
    page.keyboard.press("Tab")
    expect(page.get_by_role("link", name="Study tip")).to_be_focused()
    page.close()


def linked(browser, width):
    page = browser.new_page(viewport={"width": width, "height": 844})
    paths = {ORIGIN + p.relative_to(ROOT).as_posix(): p for p in ROOT.rglob("*") if p.is_file()}
    paths[ORIGIN] = ROOT / "index.html"
    documents = []

    def serve(route):
        if route.request.is_navigation_request():
            documents.append(route.request.url)
        path = paths.get(route.request.url)
        if not path:
            return route.fulfill(status=404)
        route.fulfill(path=path, content_type="application/wasm" if path.suffix == ".wasm" else None)

    page.route("**/*", serve)
    page.goto(ORIGIN)
    expect(page.locator("main")).to_have_attribute("data-burin-ready", "")
    clock = page.locator("[data-burin-layer=clock]")
    tip = page.get_by_role("link", name="Study tip")
    expect(tip).to_be_in_viewport()
    original = page.evaluate_handle("[document, ...document.querySelectorAll('main, main *')]")
    bounds = frame(clock, 0)
    for i in (1, 2, 0):
        clock.get_by_role("radio", name=NAMES[i]).click()
        assert frame(clock, i) == bounds
    assert page.url == ORIGIN

    # A preview host pins a step: no animation, the step and its radio.
    for i, bank in ((2, 1), (1, 0), (0, 1)):
        clock.evaluate("""(el, [step, value]) => {
            el.style.animation = 'none';
            el.style.setProperty('--burin-step', step);
            el.querySelector(`input[name=burin-slide][value="${value}"]`).checked = true;
        }""", [i, 2 * i + bank])
        assert not clock.evaluate("el => el.getAnimations({subtree:true}).some(a => a instanceof CSSAnimation)")
        assert frame(clock, i) == bounds
        tip.focus()
        page.keyboard.press("Shift+Tab")
        expect(clock.get_by_role("radio", name=NAMES[i])).to_be_focused()
        expect(clock.get_by_role("radio", name=NAMES[i])).to_be_checked()
        page.keyboard.press("Tab")
        expect(tip).to_be_focused()
    assert page.url == ORIGIN
    assert original.evaluate("nodes => nodes.every(node => node.isConnected)")
    assert documents == [ORIGIN], documents
    expect(tip).to_be_visible()
    page.close()


if __name__ == "__main__":
    with sync_playwright() as driver:
        browser = driver.chromium.launch(executable_path=os.getenv("CHROME"))
        for check in (linked, standalone):
            for width in (390, 768, 1440):
                check(browser, width)
                print("Pocket atlas passed", check.__name__, width)
        browser.close()
