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
    opts = parser.parse_args()
    assets = opts.assets.resolve(strict=True)
    vm = opts.wasmtime.resolve(strict=True)
    results = opts.results
    results.mkdir(parents=True, exist_ok=False)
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
