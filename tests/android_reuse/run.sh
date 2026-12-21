#!/bin/sh
set -eu
# Run from the repository root with a JDK, Android build-tools, platform-tools
# and NDK clang on PATH, against an x86_64 emulator with API 30 or later.
# MEASURE=true records timings instead of asserting. HOST_SOURCE selects
# another BurinComponents.java, such as an earlier revision, for a paired run.
: "${ANDROID_HOME:?}" "${ANDROID_SERIAL:?}" "${DEBUG_KEYSTORE:?}"
d=tests/android_reuse
out=${RESULTS:-out/android-reuse}
host=${HOST_SOURCE:-hosts/android/BurinComponents.java}
jar=$(find "$ANDROID_HOME/platforms" -name android.jar | sort -V | tail -1)
rm -rf "$out/classes" "$out/apk"
mkdir -p "$out/classes" "$out/apk/lib/x86_64"
javac -source 11 -target 11 -cp "$jar" -d "$out/classes" "$host" tests/AndroidReuseSmoke.java
d8 --lib "$jar" --min-api 30 --output "$out/apk" "$out"/classes/com/burin/ui/*.class
x86_64-linux-android30-clang -std=c11 -O2 -shared -fPIC -Wl,-z,defs -Iinclude \
    hosts/android/burin_components_jni.c "$d/fixture.c" -o "$out/apk/lib/x86_64/libburinui.so"
aapt package -f -M "$d/AndroidManifest.xml" -I "$jar" -F "$out/reuse.apk"
(cd "$out/apk" && zip -q -r ../reuse.apk classes.dex lib)
zipalign -f 4 "$out/reuse.apk" "$out/aligned.apk"
apksigner sign --ks "$DEBUG_KEYSTORE" --ks-pass pass:android "$out/aligned.apk"
adb install --no-incremental -r "$out/aligned.apk"
adb logcat -c
adb shell am start -W -S -n com.burin.reuse/com.burin.ui.AndroidReuseSmoke --ez measure "${MEASURE:-false}"
for _ in $(seq 1 60); do
    log=$(adb logcat -d -s BurinSmoke:I AndroidRuntime:E)
    case $log in
    *"FATAL EXCEPTION"*) printf '%s\n' "$log" >&2; exit 1 ;;
    *"Android reuse passed"*) echo "Android reuse passed"; exit 0 ;;
    *"Android reuse measured"*)
        adb exec-out run-as com.burin.reuse cat files/reuse-measure.txt | tee "$out/measure.txt"
        exit 0 ;;
    esac
    sleep 1
done
echo "Android reuse timed out" >&2
exit 1
