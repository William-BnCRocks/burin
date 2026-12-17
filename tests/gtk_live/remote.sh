#!/bin/sh
set -eu
: "${WASMTIME_LIB:?}"
: "${LIVE_PORT:?}"
export LIVE_STAGED=1
d=tests/gtk_live
out=out/gtk-live
mkdir -p "$out"
cc -std=c11 -O3 -Wall -Wextra -Werror $(pkg-config --cflags gtk+-3.0 epoxy) \
    -Iout "$d/gtk_live.c" out/live_socket.c out/x86_64-linux-gnu.a \
    $(pkg-config --libs gtk+-3.0 epoxy) -ldl -lm -lpthread -o "$out/gtk-live"
for width in 2560 3840; do
    height=$((width * 9 / 16))
    for mode in 0 1 2; do
        for scene in 0 1; do
            for live in 1 0; do
                echo "$width $scene $mode $live"
                "$out/gtk-live" "$WASMTIME_LIB" "$scene" "$mode" "$live" "$width" "$height" \
                    > "$out/run-$width-$scene-$mode-$live.csv"
            done
        done
    done
done
python3 "$d/report.py" "$out" --remote
