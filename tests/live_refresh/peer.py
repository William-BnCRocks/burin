"""Loopback peer for a pre-negotiated benchmark route. One connection per trial."""
import pathlib
import socket
import socketserver
import struct
import zlib
import sys

def remote_packet(offer, wasm, limit=65536):
    if len(offer) != 96 or not 0 < len(wasm) <= limit:
        raise ValueError('invalid benchmark artifact')
    record = bytearray(offer + wasm)
    struct.pack_into('<II', record, 12, len(record) - 64, 0)
    struct.pack_into('<I', record, 16, zlib.crc32(record))
    return bytes(record)

def exact(s, n):
    data = bytearray()
    while len(data) < n:
        part = s.recv(n - len(data))
        if not part:
            raise EOFError("short record")
        data.extend(part)
    return data

def ack_for(packet, seq):
    b = bytearray(packet)
    b[64:68] = b'BUA1'
    struct.pack_into('<I', b, 76, seq + 1)
    b[16:20] = bytes(4)
    struct.pack_into('<I', b, 16, zlib.crc32(b))
    return b

modules = []

class Trial(socketserver.BaseRequestHandler):
    def handle(self):
        self.request.settimeout(120 if modules else 30)
        self.request.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        for seq, packet in enumerate(offers, 1):
            if exact(self.request, 1) != bytes([seq]):
                raise ValueError('wrong sequence')
            self.request.sendall(remote_packet(packet, modules[seq-1], getattr(self.server, "limit", 65536)) if modules else packet)
            if exact(self.request, 96) != ack_for(packet, seq):
                raise ValueError('incorrect live generation')
        print('verified four acks', flush=True)

if __name__ == '__main__':
    offers = [(pathlib.Path(sys.argv[1]) / f'offer-{n}.bin').read_bytes() for n in range(1, 5)]
    if "--remote" in sys.argv:
        modules = [(pathlib.Path(sys.argv[1]) / f"live-{n}.wasm").read_bytes() for n in range(2, 6)]
    with socketserver.ThreadingTCPServer(('127.0.0.1', int(sys.argv[2])), Trial) as server:
        server.serve_forever()
