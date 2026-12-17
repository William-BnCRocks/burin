"""Open the bundled sample offline and under a subpath with real Wasm."""
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
import os
from pathlib import Path
import struct
import tempfile
from threading import Thread
import zipfile

from playwright.sync_api import expect, sync_playwright


def check(browser, base, wasm):
    page = browser.new_page()
    page.goto(base + "index.html")
    expect(page.locator("main h1")).to_have_text("Inbox")
    if wasm:
        expect(page.locator("main")).to_have_attribute("data-burin-ready", "")
        page.locator("textarea").fill("Keep this draft")
    else:
        assert page.evaluate("Array.from(document.styleSheets).some(sheet => sheet.href.endsWith('/_burin/components.css'))")
    page.get_by_role("link", name="Sent").click()
    expect(page.locator("main h1")).to_have_text("Sent")
    expect(page).to_have_url(base + "sent.html")
    page.go_back()
    expect(page.locator("main h1")).to_have_text("Inbox")
    if wasm:
        expect(page.locator("textarea")).to_have_value("Keep this draft")
    page.close()


if __name__ == "__main__":
    preview = Path("zig-out/preview")
    for width in (1280, 390):
        for name in ("index", "sent", "account"):
            png = (preview / "screenshots" / str(width) / (name + ".png")).read_bytes()
            assert png[:8] == b"\x89PNG\r\n\x1a\n"
            assert struct.unpack(">I", png[16:20])[0] == width
    with tempfile.TemporaryDirectory() as temp, sync_playwright() as pw:
        dest = Path(temp) / "mounted"
        with zipfile.ZipFile(preview / "preview.zip") as archive:
            assert archive.read("source/navigation.zig") == Path("examples/navigation.zig").read_bytes()
            assert archive.read("README.txt")
            archive.extractall(dest)
        browser = pw.chromium.launch(executable_path=os.getenv("CHROME"))
        check(browser, dest.as_uri() + "/", False)
        handler = partial(SimpleHTTPRequestHandler, directory=temp)
        with ThreadingHTTPServer(("127.0.0.1", 0), handler) as server:
            Thread(target=server.serve_forever, daemon=True).start()
            try:
                check(browser, f"http://127.0.0.1:{server.server_port}/mounted/", True)
            finally:
                server.shutdown()
        browser.close()
