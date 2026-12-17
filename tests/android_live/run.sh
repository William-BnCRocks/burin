#!/bin/sh
set -eu
# Run from the repository root, with Android tools and NDK clang on PATH.
: "${ANDROID_HOME:?}" "${ANDROID_SERIAL:?}" "${DEBUG_KEYSTORE:?}"
d=tests/android_live
out=${RESULTS:-out/android-live}
jar="$ANDROID_HOME/platforms/android-35/android.jar"
mkdir -p "$out/classes" "$out/apk/lib/x86_64"
javac -source 11 -target 11 -cp "$jar" -d "$out/classes" "$d/Refresh.java"
d8 --lib "$jar" --min-api 30 --output "$out/apk" "$out"/classes/org/burin/refresh/*.class
if [ "${STAGED:-false}" = true ] && [ "${LIVE_REMOTE:-0}" != 1 ]; then
    echo "Staging requires LIVE_REMOTE=1 and remote fixtures" >&2
    exit 1
fi
remote=""
if [ "${LIVE_REMOTE:-0}" = 1 ]; then remote=-DLIVE_REMOTE; fi
x86_64-linux-android30-clang $remote -O3 -shared -fPIC -Wl,--no-undefined -o "$out/apk/lib/x86_64/librefresh.so" \
    "$d/refresh.c" -Iout out/live_socket.c out/liblive-android.a -lm -lc -pthread
aapt package -f -M "$d/AndroidManifest.xml" -I "$jar" -F "$out/refresh.apk"
(cd "$out/apk" && zip -q -r ../refresh.apk classes.dex lib)
zipalign -f 4 "$out/refresh.apk" "$out/aligned.apk"
apksigner sign --ks "$DEBUG_KEYSTORE" --ks-pass pass:android "$out/aligned.apk"
adb install --no-incremental -r "$out/aligned.apk"
adb reverse tcp:18904 "tcp:${PEER_PORT:-18904}"
# A Surface connected to the software producer cannot be rebound to HWUI.
# Start each renderer with its own process and surface.
: > "$out/refresh.jsonl"
for mode in 0 1 2; do
    adb shell pm clear org.burin.refresh >/dev/null
    adb shell am start -W -S -n org.burin.refresh/.Refresh --ei mode "$mode" --ez staged "${STAGED:-false}" \
        --ei width "${SURFACE_WIDTH:-640}" --ei height "${SURFACE_HEIGHT:-360}"
    file="files/refresh-$mode.jsonl"
    for _ in $(seq 1 1200); do
        adb exec-out run-as org.burin.refresh cat "$file" > "$out/current-$mode.jsonl" || true
        if [ "$(wc -l < "$out/current-$mode.jsonl")" = 4 ]; then break; fi
        adb shell pidof org.burin.refresh >/dev/null || exit 1
        sleep 2
    done
    test "$(wc -l < "$out/current-$mode.jsonl")" = 4
    cat "$out/current-$mode.jsonl" >> "$out/refresh.jsonl"
done
python3 "$d/report.py" "$out/refresh.jsonl"
