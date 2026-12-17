#!/bin/sh
# Run from the repository root on a dedicated GTK 3 display.
set -eu
: "${WASMTIME_LIB:?Set an absolute path to the native Wasmtime library}"
d=tests/gtk_live
out=out/gtk-live
mkdir -p "$out"
cc -std=c11 -O3 -Wall -Wextra -Werror $(pkg-config --cflags gtk+-3.0 epoxy) \
    -Iout "$d/gtk_live.c" out/live_socket.c out/x86_64-linux-gnu.a \
    $(pkg-config --libs gtk+-3.0 epoxy) -ldl -lm -lpthread -o "$out/gtk-live"
for mode in 0 1 2; do
    for scene in 0 1; do
        for live in 0 1; do
            "$out/gtk-live" "$WASMTIME_LIB" "$scene" "$mode" "$live" 1920 1080 \
                > "$out/run-1920-$scene-$mode-$live.csv"
        done
    done
done
python3 "$d/report.py" "$out"
