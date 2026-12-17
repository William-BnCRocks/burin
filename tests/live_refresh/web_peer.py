"""Serve only fixed benchmark revisions via a loopback WebSocket."""
import argparse
import hashlib
import json
from pathlib import Path

from websockets.sync.server import serve
from peer import ack_for, remote_packet


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("assets", type=Path)
    parser.add_argument("--port", type=int, default=27381)
    parser.add_argument("--client-port", type=int, default=27382)
    parser.add_argument("--pins", action="store_true", help="print digests from trusted local build and exit")
    args = parser.parse_args()
    modules = [(args.assets / f"live-{i}.wasm").read_bytes() for i in range(2, 6)]
    if args.pins:
        print(json.dumps([hashlib.sha256(m).hexdigest() for m in modules]))
        return
    offers = [(args.assets / f"offer-{i}.bin").read_bytes() for i in range(1, 5)]
    packets = [remote_packet(o, m) for o, m in zip(offers, modules)]

    def trial(socket):
        if socket.request.path != "/live":
            return
        for i, (offer, packet) in enumerate(zip(offers, packets), 1):
            if socket.recv(timeout=30) != "next":
                raise ValueError("unexpected request")
            socket.send(packet)
            if socket.recv(timeout=10) != ack_for(offer, i):
                raise ValueError("invalid acknowledgement")
            socket.send("ok")
        print("verified four remote acks", flush=True)

    with serve(trial, "127.0.0.1", args.port, compression=None, max_size=96,
               origins=[f"http://127.0.0.1:{args.client_port}"]) as server:
        server.serve_forever()


if __name__ == "__main__":
    main()
