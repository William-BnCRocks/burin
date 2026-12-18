"""Verify Burin WebP media, ratio sizing, WOFF2 font faces, letter spacing, and SVG sprites in real Chromium.

Sprite cells are checked pixel by pixel for bleed from neighbouring cells.

Requires pip dependencies:
    pip install playwright Pillow fonttools brotli
"""
import argparse
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from io import BytesIO
import math
import os
from pathlib import Path
import shutil
import tempfile
from threading import Thread
import time
from urllib.parse import urljoin, urlparse

from fontTools.ttLib import TTFont
from PIL import Image, ImageDraw
from playwright.sync_api import expect, sync_playwright

LAST_CELL_RGB = (24, 184, 96)
ROOT_PHOTO_RGB = (217, 72, 72)
GALLERY_PHOTO_RGB = (40, 100, 216)
ROOT_SPRITE_RGB = (212, 154, 26)
GALLERY_SPRITE_RGB = (138, 52, 201)
ROOT_PANEL_PHOTO_RGB = (28, 148, 138)
GALLERY_PANEL_PHOTO_RGB = (196, 62, 148)
WIDE_RGB = (52, 120, 88)
PAIR_RED = (255, 0, 0)
PAIR_BLUE = (0, 0, 255)
# Name, CSS box, cell colour and the box rows the cell covers (contain
# letterboxes a wide cell). Every covered pixel must be the cell colour exactly.
SPRITE_EDGES = (
    ("Red cell", (100, 100), PAIR_RED, (0, 100)),
    ("Blue cell", (100, 100), PAIR_BLUE, (0, 100)),
    ("Odd blue cell", (37, 37), PAIR_BLUE, (0, 37)),
    ("Wide blue contain", (100, 100), PAIR_BLUE, (25, 75)),
    ("Wide red cover", (100, 100), PAIR_RED, (0, 100)),
    ("Wide red by width", (100, 50), PAIR_RED, (0, 50)),
    ("Downscaled blue cell", (16, 16), PAIR_BLUE, (0, 16)),
    ("Downscaled wide red", (32, 32), PAIR_RED, (8, 24)),
)
CELL_COLORS = (
    "#c93838", "#3b6fc2", "#c88a22", "#6b47b8",
    "#b8478a", "#3f7d8c", "#9c5a2d", "#55606e",
    "#8f2d56", "#2f528f", "#a6761d", "#18b860",
)
FONT_DIRS = (
    "/usr/share/fonts/truetype/dejavu",
    "/usr/share/fonts/dejavu-serif-fonts",
    "/usr/share/fonts/dejavu-sans-fonts",
    "/usr/share/fonts/dejavu",
    "/usr/share/fonts/TTF",
    "/usr/local/share/fonts",
)
VIEWPORTS = (
    ("desktop", {"width": 1280, "height": 800}),
    ("mobile", {"width": 390, "height": 844}),
)


def write_sample_webp(dest):
    image = Image.new("RGB", (240, 240), "#d9e8f5")
    draw = ImageDraw.Draw(image)
    draw.ellipse((32, 32, 208, 208), fill="#143f3f")
    draw.rectangle((20, 20, 79, 79), fill="#d97724")
    image.save(dest, format="WEBP", lossless=True)


def write_solid_webp(dest, size, rgb):
    image = Image.new("RGB", size, rgb)
    image.save(dest, format="WEBP", lossless=True)


def write_icons_webp(dest, last_cell_rgb=LAST_CELL_RGB):
    image = Image.new("RGB", (128, 96))
    draw = ImageDraw.Draw(image)
    for row in range(3):
        for col in range(4):
            x0, y0 = col * 32, row * 32
            fill = last_cell_rgb if (row, col) == (2, 3) else CELL_COLORS[row * 4 + col]
            draw.rectangle((x0, y0, x0 + 31, y0 + 31), fill=fill)
    image.save(dest, format="WEBP", lossless=True)


def write_pair_webp(dest, cell):
    image = Image.new("RGB", (2 * cell, cell), PAIR_RED)
    image.paste(PAIR_BLUE, (cell, 0, 2 * cell, cell))
    image.save(dest, format="WEBP", lossless=True)


def find_dejavu(candidates):
    for name in candidates:
        for directory in FONT_DIRS:
            path = Path(directory) / name
            if path.is_file():
                return path
    roots = (Path("/usr/share/fonts"), Path("/usr/local/share/fonts"), Path.home() / ".local/share/fonts")
    for name in candidates:
        for root in roots:
            if root.is_dir():
                hit = next(root.rglob(name), None)
                if hit and hit.is_file():
                    return hit
    raise FileNotFoundError(f"Could not locate local DejaVu font ({', '.join(candidates)})")


def transcode_woff2(source, dest):
    font = TTFont(source)
    try:
        font.flavor = "woff2"
        font.save(dest)
    finally:
        font.close()
    assert dest.read_bytes()[:4] == b"wOF2", dest


def stage_site(source, dest):
    shutil.copytree(source, dest)
    assets = dest / "assets"
    gallery_assets = dest / "gallery" / "assets"
    fonts = dest / "fonts"
    assets.mkdir(parents=True, exist_ok=True)
    gallery_assets.mkdir(parents=True, exist_ok=True)
    fonts.mkdir(parents=True, exist_ok=True)
    write_sample_webp(assets / "sample.webp")
    write_icons_webp(assets / "icons.webp", LAST_CELL_RGB)
    write_solid_webp(assets / "photo.webp", (48, 48), ROOT_PHOTO_RGB)
    write_solid_webp(gallery_assets / "photo.webp", (48, 48), GALLERY_PHOTO_RGB)
    write_icons_webp(assets / "sprite.webp", ROOT_SPRITE_RGB)
    write_icons_webp(gallery_assets / "sprite.webp", GALLERY_SPRITE_RGB)
    write_solid_webp(assets / "panel.webp", (32, 32), ROOT_PANEL_PHOTO_RGB)
    write_solid_webp(gallery_assets / "panel.webp", (32, 32), GALLERY_PANEL_PHOTO_RGB)
    write_solid_webp(assets / "wide.webp", (160, 80), WIDE_RGB)
    write_solid_webp(assets / "banner.webp", (800, 400), WIDE_RGB)
    write_pair_webp(assets / "pair.webp", 1)
    write_pair_webp(assets / "pair-large.webp", 64)
    transcode_woff2(find_dejavu(("DejaVuSerif.ttf", "DejaVuSans.ttf", "DejaVuSansMono.ttf")), fonts / "book.woff2")
    transcode_woff2(find_dejavu(("DejaVuSans-Bold.ttf", "DejaVuSerif-Bold.ttf", "DejaVuSans.ttf")), fonts / "display.woff2")


def first_family(css_value):
    return css_value.split(",")[0].strip(" \"'")


def rgb_close(actual, expected, tolerance=2):
    return all(abs(a - b) <= tolerance for a, b in zip(actual, expected))


def capture_pixels(locator, expected_size, points, expected_rgb, timeout=2.0):
    deadline = time.monotonic() + timeout
    last_pixels = None
    while True:
        with Image.open(BytesIO(locator.screenshot(animations="disabled"))) as shot:
            # CSS dimensions are exact above. Chromium rounds screenshot clip
            # edges outwards when the origin lands between device pixels.
            assert all(size in (expected_size, expected_size + 1) for size in shot.size), (shot.size, expected_size)
            rgb_shot = shot.convert("RGB")
            last_pixels = tuple(rgb_shot.getpixel(point) for point in points)
        if all(rgb_close(rgb, expected_rgb) for rgb in last_pixels):
            return last_pixels
        if time.monotonic() >= deadline:
            assert False, (points, last_pixels, expected_rgb)
        time.sleep(0.05)


def check_media(page, origin):
    assert page.locator("html").evaluate("el => el.scrollWidth <= window.innerWidth")
    assert page.evaluate(
        "Array.from(document.styleSheets).some(s => s.href && s.href.endsWith('/_burin/components.css'))"
    )

    fonts = page.evaluate("""async () => {
        await document.fonts.ready;
        const loaded = [...document.fonts]
            .filter(f => f.status === "loaded")
            .map(f => ({ family: f.family.replace(/^['"]|['"]$/g, ""), weight: String(f.weight) }));
        return {
            loaded,
            book: document.fonts.check('400 16px "Book"'),
            display: document.fonts.check('700 32px "Display"'),
        };
    }""")
    assert fonts["book"] and fonts["display"], fonts
    assert any(f["family"] == "Book" for f in fonts["loaded"]), fonts
    assert any(f["family"] == "Display" and f["weight"] in ("700", "bold") for f in fonts["loaded"]), fonts

    typo = page.evaluate("""() => {
        const h1 = getComputedStyle(document.querySelector("main h1"));
        const p = getComputedStyle(document.querySelector("main p"));
        return {
            bodyFamily: p.fontFamily,
            headingFamily: h1.fontFamily,
            headingWeight: h1.fontWeight,
            headingSize: parseFloat(h1.fontSize),
            letterSpacing: h1.letterSpacing,
        };
    }""")
    assert first_family(typo["bodyFamily"]) == "Book", typo
    assert first_family(typo["headingFamily"]) == "Display", typo
    assert typo["headingWeight"] == "700", typo
    assert typo["letterSpacing"] != "normal", typo
    expected_ls = -0.045 * typo["headingSize"]
    assert abs(float(typo["letterSpacing"].removesuffix("px")) - expected_ls) < 0.15, (typo, expected_ls)

    sample = page.locator('main img[alt="A sample"]')
    expect(sample).to_have_count(1)
    expect(page.locator("main").get_by_role("img", name="A sample")).to_have_count(1)
    sample_info = sample.evaluate("""async img => {
        if (!img.complete) await new Promise((ok, err) => {
            img.addEventListener("load", ok, { once: true });
            img.addEventListener("error", () => err(new Error("sample image failed")), { once: true });
        });
        if (img.decode) await img.decode();
        const cs = getComputedStyle(img);
        const r = img.getBoundingClientRect();
        return {
            alt: img.getAttribute("alt"),
            src: img.getAttribute("src"),
            attrWidth: img.getAttribute("width"),
            attrHeight: img.getAttribute("height"),
            complete: img.complete,
            naturalWidth: img.naturalWidth,
            naturalHeight: img.naturalHeight,
            objectFit: cs.objectFit,
            mixBlendMode: cs.mixBlendMode,
            width: r.width,
            height: r.height,
        };
    }""")
    assert sample_info["alt"] == "A sample", sample_info
    assert urljoin(page.url, sample_info["src"]) == origin + "/assets/sample.webp", sample_info
    assert sample_info["attrWidth"] == "120" and sample_info["attrHeight"] == "80", sample_info
    assert sample_info["complete"] and sample_info["naturalWidth"] == 240 and sample_info["naturalHeight"] == 240, sample_info
    assert sample_info["objectFit"] == "cover", sample_info
    assert sample_info["mixBlendMode"] == "multiply", sample_info
    assert sample_info["width"] == 120 and sample_info["height"] == 80, sample_info

    figure = page.locator("main figure")
    expect(figure).to_have_count(1)
    caption = figure.locator("figcaption")
    expect(caption).to_have_text("Selected icon")
    expect(caption).to_be_visible()

    icon = figure.get_by_role("img", name="Icon")
    expect(icon).to_have_count(1)
    sprite = icon.evaluate("""el => {
        const r = el.getBoundingClientRect();
        const inner = el.firstElementChild;
        const img = inner ? inner.firstElementChild : null;
        return {
            tag: el.localName,
            role: el.getAttribute("role"),
            ariaLabel: el.getAttribute("aria-label"),
            width: el.getAttribute("width"),
            height: el.getAttribute("height"),
            viewBox: el.getAttribute("viewBox"),
            childCount: el.children.length,
            rectWidth: r.width,
            rectHeight: r.height,
            inner: inner ? {
                tag: inner.localName,
                width: inner.getAttribute("width"),
                height: inner.getAttribute("height"),
                overflow: inner.getAttribute("overflow"),
                childCount: inner.children.length,
            } : null,
            image: img ? {
                tag: img.localName,
                x: img.getAttribute("x"),
                y: img.getAttribute("y"),
                width: img.getAttribute("width"),
                height: img.getAttribute("height"),
                preserveAspectRatio: img.getAttribute("preserveAspectRatio"),
                imageRendering: getComputedStyle(img).imageRendering,
                href: img.getAttribute("href"),
            } : null,
        };
    }""")
    assert sprite["tag"] == "svg", sprite
    assert sprite["role"] == "img", sprite
    assert sprite["ariaLabel"] == "Icon", sprite
    assert sprite["width"] == "32" and sprite["height"] == "32", sprite
    assert sprite["viewBox"] == "0 0 1 1", sprite
    assert sprite["childCount"] == 1, sprite
    assert sprite["rectWidth"] == 32 and sprite["rectHeight"] == 32, sprite
    assert sprite["inner"] == {
        "tag": "svg",
        "width": "1",
        "height": "1",
        "overflow": "hidden",
        "childCount": 1,
    }, sprite
    assert urljoin(page.url, sprite["image"].pop("href")) == origin + "/assets/icons.webp", sprite
    assert sprite["image"] == {
        "tag": "image",
        "x": "-3",
        "y": "-2",
        "width": "4",
        "height": "3",
        "preserveAspectRatio": "none",
        "imageRendering": "pixelated",
    }, sprite

    with Image.open(BytesIO(icon.screenshot(animations="disabled"))) as shot:
        # CSS dimensions are exact above. Chromium rounds screenshot clip
        # edges outwards when the origin lands between device pixels.
        assert all(size in (32, 33) for size in shot.size), shot.size
        rgb_shot = shot.convert("RGB")
        for x, y in ((4, 4), (16, 16), (27, 27)):
            rgb = rgb_shot.getpixel((x, y))
            assert all(abs(a - b) <= 2 for a, b in zip(rgb, LAST_CELL_RGB)), ((x, y), rgb, LAST_CELL_RGB)


def check_sizing(page, tracked):
    """A missing length follows the image's ratio, not the flex line, without
    breaking tracks, row alignment or narrow columns."""
    page.wait_for_function("[...document.querySelectorAll('main img')].every(img => img.complete && img.naturalWidth)")
    boxes = page.evaluate("""() => {
        const out = {};
        for (const el of document.querySelectorAll("main [data-burin-fit]")) {
            const r = el.getBoundingClientRect();
            const p = el.parentElement, pr = p.getBoundingClientRect(), cs = getComputedStyle(p);
            const name = el.getAttribute("alt") ?? el.getAttribute("aria-label");
            out[name] = {
                left: r.left, top: r.top, width: r.width, height: r.height,
                fit: getComputedStyle(el).objectFit,
                parent: {
                    left: pr.left + parseFloat(cs.borderLeftWidth) + parseFloat(cs.paddingLeft),
                    top: pr.top + parseFloat(cs.borderTopWidth) + parseFloat(cs.paddingTop),
                    width: p.clientWidth - parseFloat(cs.paddingLeft) - parseFloat(cs.paddingRight),
                },
            };
        }
        return out;
    }""")

    def close(a, b):
        return abs(a - b) < 0.5

    def size(name, width, height):
        box = boxes[name]
        assert close(box["width"], width) and close(box["height"], height), (name, box, width, height)
        return box

    # The column is far wider than the image, so a stretched box would show.
    cover = size("Cover by height", 80, 40)
    column = cover["parent"]
    assert close(column["width"], 400) if tracked else column["width"] > 300, column
    assert cover["fit"] == "cover", cover
    size("Contain by height", 80, 40)
    size("By width", 100, 50)
    size("Natural", 160, 80)
    size("Sprite by height", 80, 40)
    size("Sprite by width", 60, 30)
    # A natural size wider than the column shrinks to it at the same ratio.
    clamped = size("Clamped natural", column["width"], column["width"] / 2)
    assert column["width"] < 800, column
    for name in ("Cover by height", "Contain by height", "By width", "Natural", "Clamped natural",
                 "Sprite by height", "Sprite by width"):
        assert close(boxes[name]["left"], column["left"]), (name, boxes[name])
    assert clamped["parent"] == column, clamped

    # Tracks still size their own axis. Collapsed, they are natural again.
    track = size("Track natural", 120 if tracked else 160, 60 if tracked else 80)
    assert close(track["left"], track["parent"]["left"]) and close(track["top"], track["parent"]["top"]), track
    tall = boxes["Track by height"]
    assert close(tall["height"], 100), tall
    if tracked:
        row = track["parent"]
        assert close(tall["left"] + tall["width"], row["left"] + row["width"]) and tall["width"] > 200, tall
    else:
        size("Track by height", 200, 100)

    # An ordinary row still centres its items across the line.
    small = size("Row by width", 40, 20)
    large = size("Row by height", 160, 80)
    assert close(small["top"] + 10, large["top"] + 40), (small, large)

    sprite = page.locator("main").get_by_role("img", name="Sprite by height", exact=True)
    with Image.open(BytesIO(sprite.screenshot(animations="disabled"))) as shot:
        assert shot.size[0] in (80, 81) and shot.size[1] in (40, 41), shot.size
        rgb_shot = shot.convert("RGB")
        for point in ((4, 4), (40, 20), (75, 35)):
            assert rgb_close(rgb_shot.getpixel(point), LAST_CELL_RGB), (point, rgb_shot.getpixel(point))


def snapped_shot(page, locator, width, height):
    """Capture exactly the device pixels replaced content paints into.

    Element screenshots round fractional clip edges outwards, which would
    mix page pixels into an edge row. Chromium pixel-snaps a replaced box by
    rounding its edges, so clip the page to that same rounded rectangle."""
    locator.scroll_into_view_if_needed()
    left, top, right, bottom = locator.evaluate(
        "el => { const r = el.getBoundingClientRect(); return [r.left, r.top, r.right, r.bottom]; }"
    )
    assert abs(right - left - width) < 0.01 and abs(bottom - top - height) < 0.01, (left, top, right, bottom)
    x, y = math.floor(left + 0.5), math.floor(top + 0.5)
    clip = {"x": x, "y": y, "width": math.floor(right + 0.5) - x, "height": math.floor(bottom + 0.5) - y}
    assert (clip["width"], clip["height"]) == (width, height), clip
    with Image.open(BytesIO(page.screenshot(clip=clip, animations="disabled"))) as shot:
        assert shot.size == (width, height), shot.size
        return shot.convert("RGB")


def check_sprite_edges(page, timeout=2.0):
    """Magnified, odd-scaled, aspect-fitted and downscaled cells of a red|blue
    sheet keep every pixel, edges included, exactly their own colour. Smoothed
    sampling blends the neighbour across the whole 1px cell and mipmapped
    downscales blend the shared edge, so any bleed leaves a stray colour."""
    main = page.locator("main")
    for name, (width, height), rgb, (top, bottom) in SPRITE_EDGES:
        locator = main.get_by_role("img", name=name, exact=True)
        expect(locator).to_have_count(1)
        assert locator.evaluate("el => getComputedStyle(el.querySelector('image')).imageRendering") == "pixelated", name
        deadline = time.monotonic() + timeout
        while True:
            shot = snapped_shot(page, locator, width, height)
            pixels = shot.load()
            stray = {pixels[x, y] for y in range(top, bottom) for x in range(width)} - {rgb}
            # Contain's letterbox shows only the backdrop, untouched by either cell.
            letterbox = {pixels[x, y] for y in (*range(top), *range(bottom, height)) for x in range(width)}
            clean = not stray and len(letterbox) <= 1 and not letterbox & {PAIR_RED, PAIR_BLUE}
            if clean:
                break
            if time.monotonic() >= deadline:
                assert False, (name, rgb, sorted(stray)[:8], len(stray), sorted(letterbox)[:8])
            time.sleep(0.05)


def exercise(browser, origin, mode, label, viewport):
    enhanced = mode == "enhanced-wasm"
    page = browser.new_page(
        java_script_enabled=enhanced,
        viewport=viewport,
        device_scale_factor=1,
    )
    page.set_default_timeout(5000)
    errors, failed, requests, statuses, mime_types, bad = [], [], [], {}, {}, []

    def on_response(res):
        path = urlparse(res.url).path
        statuses[path] = res.status
        ctype = res.headers.get("content-type", "").split(";", 1)[0].strip().lower()
        if ctype:
            mime_types[path] = ctype
        if path != "/favicon.ico" and res.status >= 400:
            bad.append((path, res.status))

    page.on("pageerror", lambda err: errors.append(str(err)))
    page.on("requestfailed", lambda req: failed.append((req.url, req.failure)))
    page.on("request", lambda req: requests.append(req))
    page.on("response", on_response)

    page.goto(origin + "/")
    main = page.locator("main")
    expect(main).to_contain_text("Media specimen")
    if enhanced:
        expect(main).to_have_attribute("data-burin-ready", "")
    check_media(page, origin)
    tracked = viewport["width"] >= 700
    check_sizing(page, tracked)
    check_sprite_edges(page)

    required = {
        "/_burin/components.css": "text/css",
        "/fonts/book.woff2": "font/woff2",
        "/fonts/display.woff2": "font/woff2",
        "/assets/sample.webp": "image/webp",
        "/assets/icons.webp": "image/webp",
        "/assets/pair.webp": "image/webp",
        "/assets/pair-large.webp": "image/webp",
    }
    if enhanced:
        required["/_burin/navigation-v1.js"] = "text/javascript"
        required["/_burin/views.wasm"] = "application/wasm"
    for asset, expected_mime in required.items():
        asset = urlparse(origin).path + asset
        assert statuses.get(asset) == 200, (asset, statuses)
        assert mime_types.get(asset) == expected_mime, (asset, mime_types.get(asset), expected_mime)

    before = len(requests)
    page.get_by_role("link", name="Detail", exact=True).click()
    expect(page).to_have_title("Detail")
    expect(main).to_contain_text("Detail")
    page.wait_for_load_state("load")
    detail_nav = any(r.is_navigation_request() and r.url.endswith("/gallery/detail.html") for r in requests)
    assert detail_nav != enhanced, (mode, detail_nav)
    check_media(page, origin)

    # Route-relative images must resolve against the incoming page even
    # before pushState. The overview already loaded its different sprite.webp,
    # so reusing the cached outgoing sprite shows the wrong color.
    for name, filename, size, rgb in (
        ("Route photo", "photo.webp", 48, GALLERY_PHOTO_RGB),
        ("Route sprite", "sprite.webp", 32, GALLERY_SPRITE_RGB),
    ):
        locator = main.get_by_role("img", name=name, exact=True)
        capture_pixels(locator, size, [(size // 2, size // 2)], rgb)
        expected = origin + "/gallery/assets/" + filename
        fetched = [r.url for r in requests[before:] if r.url.endswith("/" + filename)]
        assert fetched and set(fetched) == {expected}, fetched

    # The enhanced panel survives navigation while a hard load creates
    # a new panel whose relative URL belongs to the destination.
    panel = page.locator("aside").get_by_role("img", name="Panel photo")
    capture_pixels(panel, 32, [(16, 16)], ROOT_PANEL_PHOTO_RGB if enhanced else GALLERY_PANEL_PHOTO_RGB)
    page.go_back()
    expect(page).to_have_title("Media")
    expect(main).to_contain_text("Media specimen")
    page.wait_for_load_state("load")
    check_media(page, origin)
    check_sizing(page, tracked)
    # Enhanced mode has now re-rendered the overview through the wasm view.
    check_sprite_edges(page)

    capture_pixels(panel, 32, [(16, 16)], ROOT_PANEL_PHOTO_RGB)
    assert not errors, errors
    assert not failed, failed
    assert not bad, bad
    page.close()
    print(f"{mode} on {label} ({viewport['width']}x{viewport['height']}) passed")


class Files(SimpleHTTPRequestHandler):
    extensions_map = {
        **SimpleHTTPRequestHandler.extensions_map,
        ".css": "text/css",
        ".js": "text/javascript",
        ".wasm": "application/wasm",
        ".webp": "image/webp",
        ".woff2": "font/woff2",
    }

    def end_headers(self):
        self.send_header(
            "Content-Security-Policy",
            "default-src 'self'; script-src 'self' 'wasm-unsafe-eval'; "
            "base-uri 'none'; form-action 'self'",
        )
        super().end_headers()

    def log_message(self, *args):
        pass


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("site", type=Path, nargs="?", default=Path("zig-out/media"))
    parser.add_argument("--mounted", action="store_true", help="Serve a -Dbase-path=./ build under /mounted/")
    args = parser.parse_args()
    site = args.site
    prefix = "/mounted" if args.mounted else ""
    if not site.is_dir() or not (site / "index.html").is_file():
        raise SystemExit(f"Expected built static site directory with index.html: {site}")
    with tempfile.TemporaryDirectory() as temp:
        root = Path(temp) / "site"
        stage_site(site, root / prefix.lstrip("/"))
        handler = partial(Files, directory=str(root))
        with ThreadingHTTPServer(("127.0.0.1", 0), handler) as server, sync_playwright() as pw:
            origin = f"http://127.0.0.1:{server.server_port}{prefix}"
            Thread(target=server.serve_forever, daemon=True).start()
            browser = pw.chromium.launch(executable_path=os.getenv("CHROME"))
            try:
                for label, viewport in VIEWPORTS:
                    for mode in ("no-script", "enhanced-wasm"):
                        exercise(browser, origin, mode, label, viewport)
            finally:
                browser.close()
                server.shutdown()


if __name__ == "__main__":
    main()
