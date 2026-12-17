"""Generate a receiver module with revision one and only digests for later revisions."""
import hashlib
from pathlib import Path

base = Path("out")
with (base / "modules.zig").open("w") as output:
    print('pub const bytes = [_][]const u8{@embedFile("live-1.wasm")};', file=output)
    print('pub const pins = [_][32]u8{', file=output)
    for n in range(2, 6):
        digest = hashlib.sha256((base / f"live-{n}.wasm").read_bytes()).digest()
        print('.{' + ','.join(map(str, digest)) + '},', file=output)
    print('};', file=output)
