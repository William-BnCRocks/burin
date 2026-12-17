"""Build a deterministic portable preview or capture its static routes."""
from pathlib import Path
import os
import shutil
import sys
import tempfile
import zipfile


def bundle(root, app, output):
    files = {p.relative_to(root).as_posix(): p.read_bytes()
             for p in root.rglob("*") if p.is_file()}
    files["source/" + app.name] = app.read_bytes()
    first = "index.html" if "index.html" in files else min(k for k in files if k.endswith(".html"))
    files["README.txt"] = (
        f"Extract the full archive. Open {first} for static HTML and CSS.\n"
        "To use live client Wasm, serve this directory with a static HTTP server.\n"
        "For example, run python3 -m http.server 8765 --bind 127.0.0.1\n"
        f"and visit http://127.0.0.1:8765/{first}\n"
        "This is a preview. Form actions may require an application server.\n"
        "source/ contains the entry point only. Imported files are not included.\n"
    ).encode()
    with zipfile.ZipFile(output, "w") as archive:
        for name in sorted(files):
            info = zipfile.ZipInfo(name)
            info.external_attr = 0o100644 << 16
            info.create_system = 3
            archive.writestr(info, files[name], compress_type=zipfile.ZIP_DEFLATED)


def screenshots(root, widths, output):
    from playwright.sync_api import sync_playwright

    sizes = list(dict.fromkeys(int(w) for w in widths.split(",")))
    if not 1 <= len(sizes) <= 32 or any(not 1 <= w <= 8192 for w in sizes):
        raise ValueError("Expected up to 32 widths in the range 1 to 8192")
    with sync_playwright() as driver:
        browser = driver.chromium.launch(executable_path=os.getenv("CHROME"))
        try:
            for width in sizes:
                page = browser.new_page(viewport={"width": width, "height": 900},
                                        reduced_motion="reduce", device_scale_factor=1)
                for path in sorted(root.rglob("*.html")):
                    if not path.is_file():
                        continue
                    page.goto(path.as_uri())
                    page.locator("main[data-burin-view]").wait_for(state="attached")
                    page.evaluate("document.fonts.ready")
                    if not page.evaluate("Array.from(document.styleSheets).some(sheet => sheet.href?.endsWith('/_burin/components.css'))"):
                        raise RuntimeError(f"Missing stylesheet on {path.name}")
                    dest = output / str(width) / path.relative_to(root).with_suffix(".png")
                    dest.parent.mkdir(exist_ok=True, parents=True)
                    page.screenshot(path=dest, full_page=True, animations="disabled")
                page.close()
        finally:
            browser.close()


if __name__ == "__main__":
    site, wasm, script, source = map(Path, sys.argv[1:5])
    with tempfile.TemporaryDirectory() as temp:
        root = Path(temp) / "preview"
        shutil.copytree(site, root)
        shutil.copyfile(wasm, root / "_burin/views.wasm")
        shutil.copyfile(script, root / "_burin/navigation-v1.js")
        if len(sys.argv) == 6:
            bundle(root, source, Path(sys.argv[5]))
        else:
            screenshots(root, sys.argv[5], Path(sys.argv[6]))
