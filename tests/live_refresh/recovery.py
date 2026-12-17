"""Fault-injected delivery test. Use 'serve PORT' and 'run PORT LIB' across runners."""
import pathlib
import socket
import socketserver
import subprocess
import sys
import threading
import time
import peer


class Faults(socketserver.BaseRequestHandler):
    def handle(self):
        s = self.request
        s.settimeout(15)
        case = self.server.attempt % 4
        self.server.attempt += 1
        first = peer.offers[0]
        packet = peer.remote_packet(first, peer.modules[0])
        if case < 3:
            if peer.exact(s, 1) != b'\x01':
                raise ValueError("unexpected revision after disconnect")
            if case == 0:
                s.sendall(packet[:100])
            elif case == 1:
                s.sendall(packet[:-1] + bytes([packet[-1] ^ 1]))
            else:
                s.sendall(peer.remote_packet(first, peer.modules[1]))
            return
        # Leave the sequence byte for Trial to validate.
        if s.recv(1, socket.MSG_PEEK) != bytes([1]):
            raise ValueError("missing first recovery request")
        time.sleep(.35)
        peer.Trial(self.request, self.client_address, self.server)
        self.server.completed += 1
        s.sendall(b"V")  # All four acknowledgements verified by this peer.


def run(port, lib):
    subprocess.run(["cc", "-O2", "-std=c11", "-DLIVE_TEST_ACK_GATE", "-Wall", "-Wextra", "-Werror", "-Iout",
                    "tests/live_refresh/recovery.c", "out/live_socket.c", "out/x86_64-linux-gnu.a",
                    "-lm", "-ldl", "-pthread", "-o", "out/recovery"], check=True)
    for width in (2560, 3840):
        for scene in (0, 1):
            for rate in (120, 144):
                subprocess.run(["out/recovery", lib, str(port), str(rate), str(scene), str(width)],
                               timeout=45, check=True)


if __name__ == "__main__":
    mode, arg = sys.argv[1:3]
    if mode == "run":
        run(int(arg), sys.argv[3])
    elif mode in ("ci", "serve"):
        peer.offers = [pathlib.Path(f"out/offer-{n}.bin").read_bytes() for n in range(1, 5)]
        peer.modules = [pathlib.Path(f"out/live-{n}.wasm").read_bytes() for n in range(2, 6)]
        with socketserver.TCPServer(("127.0.0.1", 0 if mode == "ci" else int(arg)), Faults) as server:
            server.attempt = server.completed = 0
            if mode == "serve":
                server.serve_forever()
            else:
                worker = threading.Thread(target=server.serve_forever)
                worker.start()
                try:
                    run(server.server_address[1], arg)
                finally:
                    server.shutdown()
                    worker.join()
                if server.completed != 8:
                    raise RuntimeError("missing acknowledgements")
    else:
        raise ValueError(mode)
