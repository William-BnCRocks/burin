#!/bin/bash
set -eu
# Run from the project root. Supply live.h, live_socket.c and the target
# liblive archive in LIVE_DIR; run the loopback peer before starting.
dir="${LIVE_DIR:-out}"
dest="${RESULT_DIR:-out/apple-live}"
mkdir -p "$dest"
flags=(-O3 -Wall -Wextra -Werror -fobjc-arc -Iinclude -Ihosts "-I$dir"
  hosts/apple_live.m tests/apple_live.m "$dir/live_socket.c"
  -framework Foundation -framework CoreGraphics -framework QuartzCore -framework Metal)
params=("$PWD/shaders/uber.metal" "${WASMTIME_LIBRARY:--}" "${LIVE_PORT:-18904}" "${2:-full}")
case "${1:-}" in
  mac)
    : "${WASMTIME_LIBRARY:?supply the Wasmtime library path}"
    xcrun clang "${flags[@]}" "$dir/liblive.a" -framework AppKit -o "$dest/mac"
    "$dest/mac" "${params[@]}"
    ;;
  ios)
    : "${SIMULATOR_ID:?supply a booted simulator UDID}"
    xcrun --sdk iphonesimulator clang -target arm64-apple-ios18.0-simulator \
      "${flags[@]}" "$dir/liblive-wasm-ios.a" -framework UIKit -o "$dest/ios"
    xcrun simctl spawn "$SIMULATOR_ID" "$(cd "$dest" && pwd)/ios" "${params[@]}"
    ;;
  *) echo 'usage: bash tests/apple_live.sh mac|ios [pilot|full|remote|remote-pilot]' >&2; exit 1 ;;
esac
