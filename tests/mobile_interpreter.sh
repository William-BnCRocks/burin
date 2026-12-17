#!/bin/sh
set -eu
: "${WASM3_DIR:?Set WASM3_DIR to an existing wasm3 v0.5.0 checkout}"
dir=zig-out/mobile-interpreter
mkdir -p "$dir"
for i in 0 1 2 3 4; do
    echo "pub const variant: u32 = $i;" > "$dir/settings-$i.zig"
    zig build-exe -target wasm32-freestanding -fno-entry -rdynamic -OReleaseSmall \
        --dep replacement --dep settings -Mroot=tests/replacement_fixture.zig \
        -Mreplacement=src/replacement.zig -Msettings="$dir/settings-$i.zig" \
        -femit-bin="$dir/$i.wasm"
done
for source in "$WASM3_DIR"/source/m3_*.c; do
    case "$source" in */m3_api_*) continue;; esac
    cc -std=gnu11 -O2 -Dd_m3MaxDuplicateFunctionImpl=16 -I"$WASM3_DIR/source" \
        -c "$source" -o "$dir/$(basename "$source" .c).o"
done
zig build-exe -OReleaseSafe -lc -lm "$dir"/m3_*.o --dep replacement_native \
    -Mroot=tests/interpreter_main.zig -Mreplacement_native=src/replacement_native.zig \
    -femit-bin="$dir/check"
"$dir/check" "" "$dir/0.wasm" "$dir/1.wasm" "$dir/2.wasm" "$dir/3.wasm" "$dir/4.wasm"
echo 'pub const enable_sluice = false;' > "$dir/options.zig"
zig build-exe -OReleaseSafe -lc -lm "$dir"/m3_*.o --dep burin \
    -Mroot=tests/interpreter_loopback.zig --dep burin_build_options -Mburin=src/root.zig \
    -Mburin_build_options="$dir/options.zig" -femit-bin="$dir/loopback"
"$dir/loopback" "" "$dir/0.wasm" "$dir/1.wasm" "$dir/2.wasm" "$dir/3.wasm" "$dir/4.wasm"
