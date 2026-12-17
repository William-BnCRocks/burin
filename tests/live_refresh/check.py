"""Verify both workloads, including all eight TCP acknowledgements."""
import pathlib
import socketserver
import subprocess
import sys
import threading

import peer

peer.offers = [pathlib.Path(f"out/offer-{n}.bin").read_bytes() for n in range(1, 5)]
subprocess.run(["cc", "-O2", "-Iout", "tests/live_refresh/smoke.c", "out/live_socket.c",
                "out/x86_64-linux-gnu.a", "-lm", "-ldl", "-lpthread", "-o", "out/check-live"], check=True)


class Verified(peer.Trial):
    completed = 0

    def handle(self):
        super().handle()
        Verified.completed += 1


with socketserver.TCPServer(("127.0.0.1", 0), Verified) as server:
    worker = threading.Thread(target=server.serve_forever)
    worker.start()
    try:
        subprocess.run(["out/check-live", sys.argv[1], str(server.server_address[1])],
                       check=True, timeout=90)
    finally:
        server.shutdown()
        worker.join()
    if Verified.completed != 2:
        raise RuntimeError("missing verified replacement session")
