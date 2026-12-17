"""Run each Win32 experiment in its own process and verify every peer response."""
import argparse
from pathlib import Path
import subprocess
import sys
import time

from report import collect
import json


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("wasmtime", type=Path)
    parser.add_argument("--assets", type=Path, default=Path("out"))
    parser.add_argument("--results", type=Path, default=Path("out/windows-live"))
    parser.add_argument("--remote-port", type=int, help="forwarded remote Wasm delivery peer")
    parser.add_argument("--adapter", type=int, default=0, help="1-based DXGI index, 0 for WARP")
    opts = parser.parse_args()
    if opts.remote_port is not None and not 1 <= opts.remote_port <= 65535:
        parser.error("invalid remote port")
    if opts.adapter < 0 or (opts.adapter and not opts.remote_port):
        parser.error("hardware requires --remote-port and a positive --adapter")
    assets = opts.assets.resolve(strict=True)
    vm = opts.wasmtime.resolve(strict=True)
    results = opts.results
    results.mkdir(parents=True, exist_ok=False)
    if opts.remote_port:
        widths = (2560, 3840)
        with (results / "windows.log").open("w") as log:
            for policy in (0, 2, 1):
                for width in widths:
                    for mode in (1, 2, 0):
                        for scene in range(2):
                            path = results / f"run-{width}-{scene}-{mode}-{policy}.csv"
                            args = (scene, mode, policy, width, width * 9 // 16,
                                    opts.adapter, opts.remote_port)
                            with path.open("w") as data:
                                subprocess.run(
                                    [assets / "windows-live.exe", assets / "live.dll", vm,
                                     *map(str, args)],
                                    stdout=data, stderr=log, check=True, timeout=180,
                                )
        summary = json.dumps(collect(results, widths, True), indent=2)
        (results / "summary.json").write_text(summary + "\n")
        print(summary)
        return
    log = results / "acks.log"
    with log.open("w") as output:
        peer = subprocess.Popen(
            [sys.executable, "tests/live_refresh/peer.py", assets, "18906"],
            stdout=output, stderr=output,
        )
        try:
            time.sleep(0.5)
            if peer.poll() is not None:
                raise RuntimeError("Local offer peer failed to start")
            for mode in range(3):
                for scene in range(2):
                    for live in range(2):
                        path = results / f"run-1920-{scene}-{mode}-{live}.csv"
                        with path.open("w") as data:
                            subprocess.run(
                                [assets / "windows-live.exe", assets / "live.dll", vm,
                                 str(scene), str(mode), str(live)],
                                stdout=data, check=True, timeout=180,
                            )
            for _ in range(50):
                if log.read_text().splitlines() == ["verified four acks"] * 6:
                    break
                time.sleep(0.1)
            else:
                raise RuntimeError("Peer did not confirm all 24 replacements")
        finally:
            if peer.poll() is None:
                peer.terminate()
            peer.wait()
    summary = json.dumps(collect(results), indent=2)
    (results / "summary.json").write_text(summary + "\n")
    print(summary)


if __name__ == "__main__":
    main()
