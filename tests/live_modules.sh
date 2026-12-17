#!/bin/sh
set -eu
mkdir -p out
for n in 1 2 3 4 5; do
    echo "pub const revision: u32 = $n;" >out/settings-$n.zig
    optimize=-OReleaseSmall
    set -- "-Msettings=out/settings-$n.zig"
    if [ "${LIVE_SCENE:-0}" = 1 ]; then
        echo 'pub const scene = @import("scene");' >>out/settings-$n.zig
        optimize="-OReleaseFast -fstrip"
        set -- --dep scene "$@" -Mscene=src/web_workloads.zig
    fi
    zig build-exe -target wasm32-freestanding $optimize -fno-entry -rdynamic --dep replacement --dep settings -Mroot=tests/live_behavior.zig -Mreplacement=src/replacement.zig "$@" -femit-bin=out/live-$n.wasm
done
zig build-exe -target wasm32-freestanding -OReleaseSmall -fno-entry -rdynamic src/replacement_wasm.zig -femit-bin=out/policy.wasm
zig build-exe -target wasm32-freestanding -OReleaseFast -fno-entry -rdynamic src/web_workloads.zig -femit-bin=out/workload.wasm
ls -l out/*.wasm
cp tests/live_refresh/live.h tests/live_refresh/live_socket.c tests/live_refresh/modules.zig out/
python3 - <<'PY'
from pathlib import Path
for i, line in enumerate(Path("tests/live_refresh/offers.hex").read_text().splitlines(), 1):
    Path(f"out/offer-{i}.bin").write_bytes(bytes.fromhex(line))
PY
if [ "${LIVE_REMOTE:-0}" = 1 ]; then
    python3 tests/live_refresh/pins.py
    if [ "${LIVE_SCENE:-0}" = 1 ]; then
        echo 'pub const scene = true;' >>out/modules.zig
    fi
    cp tests/live_refresh/live_socket.c out/live_socket.c.inc
    cp tests/live_refresh/remote_socket.c out/live_socket.c
fi
