#!/bin/sh
# From the repository root, with Zig 0.17.1 on the exporting host:
#   zig build shader-parity -Dsluice=false -- --export-metal fixture
#   tests/metal_parity.sh fixture metal.rgba    # macOS with Xcode, no Zig required
#   zig build shader-parity -Dsluice=false -- --compare-metal fixture metal.rgba
set -eu

tmp=$(mktemp -d "${TMPDIR:-/tmp}/burin-metal.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
trap 'exit 1' HUP INT TERM

parity() {
    zig build shader-parity -Dsluice=false -j2 -- "$@" >"$tmp/log" 2>&1
}

accept() {
    parity "$@" || { cat "$tmp/log" >&2; exit 1; }
}

reject() {
    reason=$1
    shift
    if parity "$@" || ! grep -Fq "$reason" "$tmp/log"; then
        cat "$tmp/log" >&2
        echo "expected failure: $reason" >&2
        exit 1
    fi
}

if [ "$#" -eq 1 ] && [ "$1" = --test ]; then
    fixture="$tmp/fixture"
    cpu="$fixture/cpu.rgba"
    out="$tmp/readback"
    reject MissingMetalPath --compare-metal "$fixture"
    accept --export-metal "$fixture"
    reject PathAlreadyExists --export-metal "$fixture"
    cp "$cpu" "$out"
    accept --compare-metal "$fixture" "$out"
    grep -F 'metal-parity: PASS=true pixels=15360 mismatched=0 max_delta=0 mae=0.0000' "$tmp/log"

    { printf '\023'; tail -c +2 "$cpu"; } >"$out"
    accept --compare-metal "$fixture" "$out"
    grep -F 'metal-parity: PASS=true pixels=15360 mismatched=0 max_delta=2' "$tmp/log"

    # Alter only alpha, straddling the 0.5% mismatch boundary (76 vs 77 pixels).
    for count in 76 77; do
        {
            i=0
            while [ "$i" -lt "$count" ]; do
                printf '\021\023\027\000'
                i=$((i + 1))
            done
            tail -c "+$((count * 4 + 1))" "$cpu"
        } >"$out"
        if [ "$count" = 76 ]; then
            accept --compare-metal "$fixture" "$out"
            grep -F 'metal-parity: PASS=true pixels=15360 mismatched=76 max_delta=255 mae=0.3154' "$tmp/log"
        else
            reject MetalParityFailed --compare-metal "$fixture" "$out"
            grep -F 'metal-parity: PASS=false pixels=15360 mismatched=77 max_delta=255 mae=0.3196' "$tmp/log"
        fi
    done

    tail -c +2 "$cpu" >"$out"
    reject InvalidMetalFileSize --compare-metal "$fixture" "$out"
    printf 'xx' >>"$out"
    reject InvalidMetalFileSize --compare-metal "$fixture" "$out"
    rm "$out"
    reject FileNotFound --compare-metal "$fixture" "$out"
    cp "$cpu" "$out"
    { printf '\000'; tail -c +2 "$out"; } >"$cpu"
    reject InvalidMetalFixture --compare-metal "$fixture" "$out"
    cp "$out" "$cpu"
    cp "$fixture/glyph.r8" "$fixture/image.rgba"
    reject InvalidMetalFixture --compare-metal "$fixture" "$out"

    multiply="$tmp/multiply"
    ref="$multiply/reference.rgba"
    reject MissingMetalPath --compare-multiply "$multiply"
    accept --export-multiply "$multiply"
    reject PathAlreadyExists --export-multiply "$multiply"
    cp "$ref" "$out"
    accept --compare-multiply "$multiply" "$out"
    grep -F 'metal-parity: PASS=true pixels=15360 mismatched=0 max_delta=0 mae=0.0000' "$tmp/log"
    # The last pixel is outside every draw, so it has no rounding budget.
    { head -c 61439 "$ref"; printf '\001'; } >"$out"
    reject MetalParityFailed --compare-multiply "$multiply" "$out"
    grep -F 'metal-parity: PASS=false pixels=15360 mismatched=1 max_delta=1' "$tmp/log"
    cp "$cpu" "$out"
    reject InvalidMetalFixture --compare-multiply "$fixture" "$out"
    reject InvalidMetalFixture --compare-metal "$multiply" "$out"
    cp "$ref" "$out"
    { printf '\001'; tail -c +2 "$out"; } >"$ref"
    reject InvalidMetalFixture --compare-multiply "$multiply" "$out"
    echo 'Metal fixture tests passed'
    exit 0
fi

if [ "$#" -ne 2 ] && ! { [ "$#" -eq 3 ] && [ "$3" = --multiply ]; }; then
    echo "usage: $0 FIXTURE_DIR OUTPUT.rgba [--multiply] | --test" >&2
    exit 1
fi
xcrun --sdk macosx clang -fobjc-arc -Wall -Wextra -Werror -framework Foundation -framework Metal \
    tests/metal_parity.m -o "$tmp/metal_parity"
"$tmp/metal_parity" "$@"
