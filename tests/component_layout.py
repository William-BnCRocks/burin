"""Measure the generated proof-room layout in real Chromium, including the breakpoint."""
import os
from pathlib import Path

from playwright.sync_api import sync_playwright


def geometry(page, width, height):
    page.set_viewport_size({"width": width, "height": height})
    result = page.locator("main > .row").evaluate("""row => {
        const box = el => {
            const { left, top, width, height } = el.getBoundingClientRect();
            return { left, top, width, height };
        };
        const children = [...row.children];
        for (const el of children) el.scrollTop = 0;
        const nested = children[2].querySelector(".row");
        const doc = document.documentElement;
        return {
            width: doc.scrollWidth, height: doc.scrollHeight, row: box(row),
            children: children.map(box), nested: box(nested),
            inner: [...nested.children].map(box),
        };
    }""")
    assert result["width"] == width, (width, result)
    row = result["row"]
    assert row["left"] == row["top"] == 0 and row["width"] == width, (width, row)
    # Nested intrinsic + weighted tracks retain their own axis even when
    # the parent row collapses. Use measured text width to tolerate fonts.
    nested = result["nested"]
    label, value = result["inner"]
    assert label["top"] == value["top"] and label["width"] > 0
    assert value["left"] == label["left"] + label["width"] + 10
    assert abs(value["left"] + value["width"] - nested["left"] - nested["width"]) < 1
    rail, proofs, detail = result["children"]
    if width < 700:
        assert result["height"] > height, (width, result)
        for child in result["children"]:
            assert child["left"] == 0 and child["width"] == width
        assert proofs["top"] == rail["top"] + rail["height"] + 10
        assert detail["top"] == proofs["top"] + proofs["height"] + 10
        assert page.locator("main > .row > .column").evaluate_all(
            "els => els.every(el => el.scrollHeight <= el.clientHeight + 1)")
        return

    assert result["height"] == height == row["height"], (width, result)
    assert all(child["top"] == 0 and child["height"] == height for child in result["children"])
    assert rail["left"] == 0 and rail["width"] == 180
    assert proofs["left"] == 190
    # Two 10px gaps, fixed rail and 12px padding per side in each flexible track.
    expected = min(480, max(220, 24 + (width - 180 - 20 - 48) / 3))
    assert abs(proofs["width"] - expected) < 1, (width, proofs)
    assert abs(detail["left"] - proofs["left"] - proofs["width"] - 10) < 1
    assert abs(detail["left"] + detail["width"] - width) < 1
    if height <= 900:
        positions = page.locator("main > .row > .column").evaluate_all("""els => {
            const positions = () => [window.scrollY, ...els.map(el => el.scrollTop)];
            els[1].scrollTop = 103;
            const first = positions();
            els[2].scrollTop = 211;
            return [first, positions()];
        }""")
        assert positions == [[0, 0, 103, 0], [0, 0, 103, 211]], (width, positions)


def nested_regions(browser):
    # Serve generated pages and the real Wasm/GL hosts without a server process.
    root = Path("zig-out/regions")
    origin = "http://localhost/"
    paths = {origin + path.relative_to(root).as_posix(): path for path in root.rglob("*") if path.is_file()}
    paths[origin] = root / "index.html"
    paths[origin + "burin_dom.mjs"] = Path("hosts/web/burin_dom.mjs")

    def serve(route):
        path = paths.get(route.request.url)
        if not path:
            return route.fulfill(status=404)
        types = {".wasm": "application/wasm", ".mjs": "text/javascript"}
        route.fulfill(path=path, content_type=types.get(path.suffix))

    offsets = """() => Array.from(document.querySelectorAll('[data-burin-scroll]'),
        el => [el.dataset.burinScroll, el.scrollLeft, el.scrollTop])"""
    for live in (False, True):
        page = browser.new_page(java_script_enabled=live, viewport={"width": 1280, "height": 720})
        page.set_default_timeout(5000)
        errors = []
        page.on("pageerror", lambda error: errors.append(str(error)))
        page.route("**/*", serve)
        page.goto(origin)
        if live:
            # Portable links become absolute only once the Wasm router is ready.
            page.wait_for_function("document.querySelector('a').getAttribute('href').startsWith('http')")
        panes = page.locator("[data-burin-scroll]")
        assert panes.count() == 5
        positions = panes.evaluate_all("""els => {
            els[0].scrollTop = 72;
            els[1].scrollTop = 31;
            els[2].scrollTop = 55;
            els[3].scrollLeft = 173;
            els[4].scrollTop = 123;
            return els.map(el => [el.dataset.burinScroll, el.scrollLeft, el.scrollTop]);
        }""")
        assert positions == [["auto-0-2", 0, 72], ["23", 0, 31], ["37", 0, 55],
                             ["42", 173, 0], ["9", 0, 123]], positions
        page.set_viewport_size({"width": 1024, "height": 768})
        assert page.evaluate(offsets) == positions
        if not live:
            panes.last.focus()
            page.keyboard.press("PageDown")
            # JS is disabled, so poll via Playwright's isolated world.
            from time import monotonic
            deadline = monotonic() + 3
            while panes.last.evaluate("el => el.scrollTop") <= 123:
                assert monotonic() < deadline, "focused pane did not handle PageDown"
            assert page.evaluate(offsets)[:4] == positions[:4]
            page.locator("a").click()
            page.wait_for_url("**/detail.html")
            page.close()
            continue

        # An island mounted in the inner scroller stays under browser clipping.
        # This is test instrumentation; the app is authored entirely in Zig.
        page.evaluate("""async () => {
            const { BurinDomHost, BurinWebGL2Island } = await import('/burin_dom.mjs');
            const root = document.querySelector('[data-burin-scroll="37"]');
            const canvas = document.createElement('canvas');
            canvas.dataset.nodeId = '700';
            canvas.dataset.burinIslandId = '700';
            canvas.style.cssText = 'width:100%;height:80px;flex:none';
            root.insertBefore(canvas, root.querySelector(':scope > p'));
            const host = new BurinDomHost({root});
            const island = new BurinWebGL2Island(canvas);
            island.drawInstances(canvas.clientWidth, 80, new Uint8Array(), [0,1,0,1]);
            const pixel = new Uint8Array(4);
            island.gl.readPixels(0,0,1,1,island.gl.RGBA,island.gl.UNSIGNED_BYTE,pixel);
            if (host.islands.get(700) !== canvas || pixel[1] !== 255) throw Error("missing island");
            window.releaseTestSurface = () => { island.destroy(); host.destroy(); canvas.remove(); };
        }""")
        page.set_viewport_size({"width": 1110, "height": 768})
        page.wait_for_function("document.querySelector('canvas').width === Math.round(document.querySelector('canvas').getBoundingClientRect().width)")
        page.evaluate("""() => {
            const canvas = document.querySelector("canvas");
            const region = canvas.parentElement;
            const clip = region.getBoundingClientRect();
            region.scrollTop += canvas.getBoundingClientRect().top - clip.top + 20;
            const rect = canvas.getBoundingClientRect();
            if (rect.top >= clip.top || rect.bottom <= clip.top) throw Error("expected partial clipping");
            if (document.elementFromPoint(rect.left + 5, clip.top + 8) !== canvas) throw Error("visible pixels lost");
            if (document.elementFromPoint(rect.left + 5, clip.top - 8) === canvas) throw Error("canvas outside clip");
            window.releaseTestSurface();
            region.scrollTop = 55;
        }""")
        assert page.evaluate(offsets) == positions
        page.evaluate("""() => {
            window.sameDocument = true;
            const link = document.querySelector("a");
            link.focus({ preventScroll: true });
            link.click();
        }""")
        page.wait_for_url("**/detail.html")
        page.locator('[data-burin-scroll="61"]').evaluate("el => { el.focus(); el.scrollTop = 201; }")
        page.go_back()
        page.wait_for_function("document.title === 'Regions'")
        assert page.evaluate("window.sameDocument && document.activeElement.dataset.burinId") == "1"
        assert page.evaluate(offsets) == positions
        page.go_forward()
        page.wait_for_function("document.title === 'Detail'")
        assert page.evaluate(offsets) == [["61", 0, 201]]
        assert page.evaluate("document.activeElement.dataset.burinScroll") == "61"
        page.go_back()
        page.wait_for_function("document.title === 'Regions'")
        page.set_viewport_size({"width": 390, "height": 800})
        assert page.evaluate("document.documentElement.scrollWidth") == 390
        assert not errors, errors
        page.close()


def portable_home(browser):
    """Home links rendered by Wasm work on a host without directory indexes."""
    root = Path("zig-out/regions")
    site = "http://localhost/site/"
    context = browser.new_context()
    context.set_default_timeout(5000)
    requests = []

    def serve(route):
        url = route.request.url
        requests.append(url)
        path = root / url.split("?")[0].removeprefix(site)
        if not url.startswith(site) or not path.is_file():
            return route.fulfill(status=404)
        types = {".js": "text/javascript", ".wasm": "application/wasm"}
        route.fulfill(path=path, content_type=types.get(path.suffix))

    context.route("**/*", serve)
    page = context.new_page()
    errors = []
    page.on("pageerror", lambda error: errors.append(str(error)))
    page.goto(site + "index.html")
    page.locator("main[data-burin-ready]").wait_for(state="attached")
    page.get_by_role("link", name="Inspect").click()
    page.wait_for_url(site + "detail.html")
    page.wait_for_function("document.title === 'Detail'")
    assert site + "detail.html" not in requests, "expected a view rendered by Wasm"
    for name, target in (("All regions", "index.html"), ("More regions", "index.html?page=2")):
        link = page.get_by_role("link", name=name)
        assert link.get_attribute("href") == site + target, link.get_attribute("href")
        requests.clear()
        with context.expect_page() as opened:
            link.click(modifiers=["ControlOrMeta"])
        tab = opened.value
        tab.wait_for_load_state("domcontentloaded")
        tab.wait_for_function("document.title === 'Regions'")
        assert tab.url == site + target, tab.url
        assert requests[0] == site + target, requests
        tab.close()
    requests.clear()
    page.get_by_role("link", name="More regions").click()
    page.wait_for_url(site + "index.html?page=2")
    page.wait_for_function("document.title === 'Regions'")
    assert not requests and not errors, (requests, errors)
    context.close()
    print("Portable home links passed")


if __name__ == "__main__":
    with sync_playwright() as driver:
        # Hosted workers need an explicit WebGL backend. These are correctness tests.
        args = ["--use-gl=angle", "--use-angle=swiftshader"] if os.getenv("GITHUB_ACTIONS") == "true" else []
        browser = driver.chromium.launch(executable_path=os.getenv("CHROME"), args=args)
        page = browser.new_page(java_script_enabled=False)
        page.goto(Path("zig-out/proofs/index.html").resolve().as_uri())
        for size in [(390, 844), (699, 720), (700, 720), (1024, 768), (1280, 900),
                     (1920, 1080), (2560, 1440), (3840, 2160), (390, 844)]:
            geometry(page, *size)
            print("Proof room passed", size)
        nested_regions(browser)
        portable_home(browser)
        browser.close()
