"""Run with Python 3.11+, playwright and websockets 15 on a hardware Chrome runner."""
import argparse
import hashlib
import json
import struct
import threading
import zlib
from pathlib import Path
from playwright.sync_api import sync_playwright
from websockets.sync.server import serve
from websockets.http11 import Response
from websockets.datastructures import Headers

ROOT = Path(__file__).resolve().parents[2]
WEB = ROOT / "hosts/web"
HTML = """<!doctype html><html lang="en"><meta charset=utf-8><title>Live refresh</title>
<style>
body{margin:0;color:white;background:#101923;font:16px system-ui}
canvas,svg{position:fixed!important;inset:0!important;width:100vw!important;height:100vh!important;z-index:-1}
[data-node-id]:not(canvas){position:static!important;width:auto!important;height:auto!important}
[data-node-id="6"]{display:flex;gap:24px;align-items:center;background:#101923dd;padding:8px}
</style><body></body></html>"""


def verify_ack(offer, reply, n):
    expected = bytearray(offer)
    struct.pack_into("<8I", expected, 64, 0x31415542, 9, 42, n+1, 1, 1, n+1, n+1)
    struct.pack_into("<I", expected, 16, 0)
    struct.pack_into("<I", expected, 16, zlib.crc32(expected))
    if reply != expected:
        raise ValueError("Etch acknowledgement mismatch")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--assets", type=Path, default=ROOT / "out")
    parser.add_argument("--results", type=Path, default=ROOT / "zig-out/live-refresh")
    parser.add_argument("--widths", nargs="+", type=int, default=[1920, 2560, 3840])
    parser.add_argument("--rates", nargs="+", type=int, default=[0, 120, 144])
    parser.add_argument("--modes", nargs="+", default=["semantic", "hybrid", "gpu"])
    parser.add_argument("--scenes", nargs="+", type=int, default=[0, 1])
    parser.add_argument("--prestage", action="store_true",
                        help="pair blocking live runs with preparation 32 ticks ahead")
    parser.add_argument("--headed", action="store_true")
    parser.add_argument("--remote-port", type=int,
                        help="forwarded loopback peer port; requires paced --prestage and local pins")
    parser.add_argument("--client-port", type=int, default=27382)
    args = parser.parse_args()
    remote = args.remote_port is not None
    if remote and (not args.prestage or not all(rate > 0 for rate in args.rates)):
        parser.error("remote trials require --prestage and positive --rates")
    pins = json.loads((args.assets / "pins.json").read_text()) if remote else None
    if remote and (not isinstance(pins, list) or len(pins) != 4 or
                   any(not isinstance(pin, str) or len(pin) != 64 for pin in pins)):
        parser.error("expected four pinned SHA-256 digests")
    out = args.results
    out.mkdir(exist_ok=True, parents=True)
    offers = [] if remote else [(args.assets / f"offer-{n}.bin").read_bytes() for n in range(1, 5)]
    files = {"/": ("text/html", HTML.encode())}
    for name in ["workload", "policy", *(f"live-{i}" for i in range(1, 2 if remote else 6))]:
        files[f"/{name}.wasm"] = ("application/wasm", (args.assets / f"{name}.wasm").read_bytes())
    for path in [WEB / (n + ".mjs") for n in ("replacement", "burin_dom", "etch_v2_bridge")] + [Path(__file__).with_name("live.mjs")]:
        files["/" + path.name] = ("text/javascript", path.read_bytes())

    def peer(socket):
        for n, offer in enumerate(offers, 1):
            if socket.recv(timeout=60) != "next":
                raise ValueError("unexpected harness request")
            socket.send(offer)
            ack = socket.recv(timeout=10)
            verify_ack(offer, ack, n)
            (out / f"ack-{n}.bin").write_bytes(ack)
            socket.send("ok")

    def assets(connection, request):
        if not remote and request.path == "/live" and request.headers.get("Origin") == origin:
            return None
        path = request.path.removesuffix("?remote")
        if path not in files:
            return connection.respond(404, "Not found")
        mime, data = files[path]
        return Response(200, "OK", Headers({
            "Content-Type": mime, "Content-Length": str(len(data)), "Connection": "close",
            "Cross-Origin-Opener-Policy": "same-origin", "Cross-Origin-Embedder-Policy": "require-corp"}), data)

    with serve(peer, "127.0.0.1", args.client_port if remote else 0, process_request=assets, max_size=96, compression=None) as server, sync_playwright() as pw:
        port = server.socket.getsockname()[1]
        origin = f"http://127.0.0.1:{port}"
        url = f"ws://127.0.0.1:{args.remote_port if remote else port}/live"
        threading.Thread(target=server.serve_forever, daemon=True).start()
        browser = pw.chromium.launch(channel="chrome", headless=not args.headed,
            args=["--enable-gpu", "--disable-software-rasterizer"])
        features = browser.new_browser_cdp_session().send("SystemInfo.getInfo")["gpu"]["featureStatus"]
        manifest = dict(browser=browser.version, headed=args.headed, features=features,
            hashes={name: hashlib.sha256(b).hexdigest() for name, (_, b) in files.items()})
        if remote:
            manifest["pins"] = pins
        (out / "manifest.json").write_text(json.dumps(manifest, indent=2))

        for width in args.widths:
            for scene in args.scenes:
                for mode in args.modes:
                    page = browser.new_page(viewport={"width": width, "height": width * 9 // 16})
                    page.goto(origin + "/")
                    for rate in args.rates:
                        cases = ["live", "prestage"] if args.prestage else ["base", "live"]
                        if rate == 144:
                            cases.reverse()
                        trial = None
                        for variant in cases:
                            live = variant != "base"
                            data = page.evaluate("async options => (await import(options.pins ? './live.mjs?remote' : './live.mjs')).run(options)",
                                dict(scene=scene, mode=mode, live=live, rate=rate, url=url, pins=pins,
                                     prestage=(variant == "prestage") if args.prestage else None))
                            if args.prestage:
                                proof = (data["records"], data["proof"], [
                                    (e["tick"], e["selection"], e.get("after")) for e in data["events"]])
                                if trial is not None and trial != proof:
                                    raise ValueError("staged and blocking rendering disagree")
                                trial = proof
                            key = f"{width}-{scene}-{mode}-{rate}-{variant}"
                            (out / (key + ".json")).write_text(json.dumps(data))
                            if live and rate == args.rates[0]:
                                page.screenshot(path=str(out / (key + ".png")))
                            print(key, round(data["updatesPerSecond"], 2), "updates/s", flush=True)
                    page.close()
        browser.close()


if __name__ == "__main__":
    main()
