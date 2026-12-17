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


if __name__ == "__main__":
    with sync_playwright() as driver:
        browser = driver.chromium.launch(executable_path=os.getenv("CHROME"))
        page = browser.new_page(java_script_enabled=False)
        page.goto(Path("zig-out/proofs/index.html").resolve().as_uri())
        for size in [(390, 844), (699, 720), (700, 720), (1024, 768), (1280, 900),
                     (1920, 1080), (2560, 1440), (3840, 2160), (390, 844)]:
            geometry(page, *size)
            print("Proof room passed", size)
        browser.close()
