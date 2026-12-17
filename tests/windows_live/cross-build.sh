#!/bin/sh
# From the project root, after the shared fixture builder and offer generator.
set -eu
sh tests/live_refresh/native.sh windows
zig cc -target x86_64-windows-gnu -std=c11 -Wall -Wextra -Werror -O2 \
    -Itests/live_refresh tests/windows_live/desktop.c -ld3d11 -ld2d1 -ldwrite \
    -ldxgi -lgdi32 -lgdiplus -luser32 -lws2_32 -luuid -lole32 -o out/windows-live.exe
