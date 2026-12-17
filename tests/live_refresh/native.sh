#!/bin/sh
# Invoke from the checkout after sh tests/live_modules.sh.
set -eu
case "${1:-}" in
    windows)
        zig build-lib -OReleaseFast -target x86_64-windows-gnu -dynamic -lc --dep modules \
            -Mroot=src/live_workload.zig -Mmodules=out/modules.zig -femit-bin=out/live.dll
        exit ;;
    linux) target=x86_64-linux-gnu; archive=out/x86_64-linux-gnu.a ;;
    mac) target=aarch64-macos; archive=out/liblive.a ;;
    ios) target=aarch64-ios-simulator; archive=out/liblive-wasm-ios.a ;;
    android) target=x86_64-linux-android; archive=out/liblive-android.a ;;
    *) echo "expected windows, linux, mac, ios or android" >&2; exit 1 ;;
esac
case "$1" in
    mac|linux)
        zig build-lib -OReleaseFast -target "$target" -lc --dep modules \
            -Mroot=src/live_workload.zig -Mmodules=out/modules.zig -femit-bin="$archive"
        exit ;;
esac
: "${WASM3_DIR:?Set WASM3_DIR to a wasm3 v0.5.0 checkout}"
test -f src/replacement_mobile_engine.zig || { echo "Bundled mobile interpreter required" >&2; exit 1; }
zig build-lib -OReleaseFast -target "$target" -fPIC --dep modules \
    -Mroot=src/live_workload.zig -Mmodules=out/modules.zig -femit-bin="out/$target.a"
objects="out/$target-objects"
mkdir -p "$objects"
set -- "$target"
for file in "$WASM3_DIR"/source/m3_*.c; do
    case "$file" in */m3_api_*) continue;; esac
    obj="$objects/$(basename "$file" .c).o"
    if [ "$target" = aarch64-ios-simulator ]; then
        xcrun --sdk iphonesimulator clang -target arm64-apple-ios18.0-simulator -O3 -std=gnu11 \
            -Dd_m3MaxDuplicateFunctionImpl=16 -I"$WASM3_DIR/source" -c "$file" -o "$obj"
    else
        x86_64-linux-android30-clang -fPIC -O3 -std=gnu11 \
            -Dd_m3MaxDuplicateFunctionImpl=16 -I"$WASM3_DIR/source" -c "$file" -o "$obj"
    fi
    set -- "$@" "$obj"
done
shift
if [ "$target" = aarch64-ios-simulator ]; then
    xcrun libtool -static -o "$archive" "out/$target.a" "$@"
else
    cp "out/$target.a" "$archive"
    llvm-ar rcs "$archive" "$@"
fi
