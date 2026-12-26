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
zig run tests/live_refresh/peer.zig -- offers
if [ "${LIVE_REMOTE:-0}" = 1 ]; then
    zig run tests/live_refresh/peer.zig -- pins
    if [ "${LIVE_SCENE:-0}" = 1 ]; then
        echo 'pub const scene = true;' >>out/modules.zig
    fi
    cp tests/live_refresh/live_socket.c out/live_socket.c.inc
    cp tests/live_refresh/remote_socket.c out/live_socket.c
fi
