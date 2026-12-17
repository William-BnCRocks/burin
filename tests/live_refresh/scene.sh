#!/bin/sh
# Run at the repository root on Linux. Replaces generated out/ fixture files.
set -eu
: "${1:?Supply the path to the Wasmtime shared library}"
LIVE_SCENE=1 LIVE_REMOTE=1 sh tests/live_modules.sh
sh tests/live_refresh/native.sh linux
cc -O2 -std=c11 -DLIVE_SCENE -Wall -Wextra -Werror -Iout \
    tests/live_refresh/scene.c out/live_socket.c out/x86_64-linux-gnu.a \
    -lm -ldl -pthread -o out/scene
python3 -B tests/live_refresh/scene.py "$1"
