#!/bin/bash
# Run from the repository root with an already booted iOS simulator.
set -eu
test "$(zig version)" = 0.17.1
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fixture() {
    zig build components -Dcomponent-app=tests/components_choices.zig -Dsluice=false \
        -Doptimize=ReleaseSmall -j2 "$@"
}

fixture --prefix "$work/mac"
xcrun --sdk macosx clang -fobjc-arc -Wall -Wextra -Werror -Iinclude \
    hosts/macos/BurinComponents.m tests/components_apple_choices.m \
    "$work/mac/lib/libburin-components.a" -framework AppKit -framework QuartzCore \
    -o "$work/choices-mac"
"$work/choices-mac"

arch=$(uname -m)
case "$arch" in
    arm64) target=aarch64-ios-simulator ;;
    x86_64) target=x86_64-ios-simulator ;;
    *) echo "Unsupported architecture $arch" >&2; exit 1 ;;
esac
fixture -Dtarget="$target" --prefix "$work/ios"
xcrun --sdk iphonesimulator clang -target "$arch-apple-ios15.0-simulator" \
    -isysroot "$(xcrun --sdk iphonesimulator --show-sdk-path)" \
    -fobjc-arc -Wall -Wextra -Iinclude hosts/ios/BurinComponents.m tests/components_apple_choices.m \
    "$work/ios/lib/libburin-components.a" -framework UIKit -framework CoreGraphics \
    -framework Foundation -framework CoreText -framework QuartzCore -o "$work/choices-ios"
xcrun simctl spawn "${1:-booted}" "$work/choices-ios"
