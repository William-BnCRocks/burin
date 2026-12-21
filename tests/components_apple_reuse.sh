#!/bin/bash
# Run from the repository root with --mac-only or a booted simulator UDID.
set -eu
device=${1:?expected --mac-only or simulator UDID}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
flags=(-fobjc-arc -Wall -Wextra -Werror -Iinclude tests/components_apple_reuse.m -framework QuartzCore)
xcrun --sdk macosx clang "${flags[@]}" hosts/macos/BurinComponents.m -framework AppKit -o "$work/mac"
"$work/mac"
if [[ $device == --mac-only ]]; then exit 0; fi
xcrun --sdk iphonesimulator clang -target "$(uname -m)-apple-ios15.0-simulator" \
    -isysroot "$(xcrun --sdk iphonesimulator --show-sdk-path)" "${flags[@]}" \
    hosts/ios/BurinComponents.m -framework UIKit -framework Foundation -framework CoreGraphics \
    -framework CoreText -o "$work/ios"
xcrun simctl spawn "$device" "$work/ios"
