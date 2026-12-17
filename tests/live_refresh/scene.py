"""Paired Linux CPU deadlines with Wasm-generated draw records."""
import csv
from pathlib import Path
import statistics
import subprocess
import sys
import threading
import socketserver
import peer


class Verified(peer.Trial):
    def handle(self):
        super().handle()
        self.server.completed += 1


def run(lib):
    peer.offers = [Path(f"out/offer-{n}.bin").read_bytes() for n in range(1, 5)]
    peer.modules = [Path(f"out/live-{n}.wasm").read_bytes() for n in range(2, 6)]
    with socketserver.TCPServer(("127.0.0.1", 0), Verified) as server, open("out/scene.csv", "w") as log:
        server.limit = 131072
        server.completed = 0
        thread = threading.Thread(target=server.serve_forever)
        thread.start()
        try:
            print("width,scene,rate,worker,tick,generation,boundary_ms,late,miss", file=log, flush=True)
            for width in (2560, 3840):
                for scene in (0, 1):
                    for rate in (120, 144):
                        for worker in ((0, 1) if rate == 120 else (1, 0)):
                            subprocess.run(["out/scene", lib, str(width), str(scene), str(rate),
                                            str(worker), str(server.server_address[1])],
                                           timeout=45, stdout=log, check=True)
        finally:
            server.shutdown()
            thread.join()
        if server.completed != 16:
            raise RuntimeError("missing acknowledgements")
    summarize("out/scene.csv")


def summarize(path):
    with open(path) as log:
        trials = list(csv.DictReader(log))
    for worker in ("0", "1"):
        rows = [r for r in trials if r["worker"] == worker]
        activations = [r for r in rows if float(r["boundary_ms"])]
        swaps = [float(r["boundary_ms"]) for r in activations]
        on_time = sum(r["late"] == "0" and r["miss"] == "0" for r in activations)
        ticks = [r for r in rows if int(r["tick"]) < 256]
        if len(swaps) != 32 or len(ticks) != 2048:
            raise RuntimeError("incomplete comparison")
        print("worker", worker, "misses", sum(int(r["miss"]) for r in ticks),
              "deferred swaps", sum(int(r["late"]) for r in activations),
              "target deadlines met", on_time, "of", len(swaps),
              "p95 ms", statistics.quantiles(swaps, n=20, method="inclusive")[-1])


if __name__ == "__main__":
    run(sys.argv[1])
