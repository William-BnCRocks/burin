#!/bin/sh
set -eu
# Run from the repository root with a JDK, Python 3, Android build-tools,
# platform-tools and NDK clang on PATH, against an x86_64 API 30+ emulator.
# MEASURE=true records timings instead of asserting. HOST_SOURCE selects
# another BurinComponents.java, such as an earlier revision, for a paired run.
: "${ANDROID_HOME:?}" "${ANDROID_SERIAL:?}" "${DEBUG_KEYSTORE:?}"
d=tests/android_reuse
case "$ANDROID_SERIAL" in emulator-[0-9]*) ;; *) echo "Select an emulator" >&2; exit 1 ;; esac
out=$(mktemp -d "${RESULTS:-${TMPDIR:-/tmp}}/burin-reuse.XXXXXXXX")
echo "Results in $out"
run=${out##*/}
host=${HOST_SOURCE:-hosts/android/BurinComponents.java}
jar=$(find "$ANDROID_HOME/platforms" -name android.jar | sort -V | tail -1)
mkdir -p "$out/classes" "$out/apk/lib/x86_64"
javac -source 11 -target 11 -cp "$jar" -d "$out/classes" "$host" tests/AndroidReuseSmoke.java
d8 --lib "$jar" --min-api 30 --output "$out/apk" "$out"/classes/com/burin/ui/*.class
x86_64-linux-android30-clang -std=c11 -O2 -shared -fPIC -Wl,-z,defs -Iinclude \
    hosts/android/burin_components_jni.c "$d/fixture.c" -o "$out/apk/lib/x86_64/libburinui.so"
aapt2 link -I "$jar" --manifest "$d/AndroidManifest.xml" -o "$out/reuse.apk"
python3 -I - "$out" <<'PY'
from pathlib import Path
from sys import argv
from zipfile import ZipFile, ZIP_DEFLATED
root = Path(argv[1])
with ZipFile(root / "reuse.apk", "a", ZIP_DEFLATED) as archive:
    for path in sorted((root / "apk").rglob("*")):
        if path.is_file():
            archive.write(path, path.relative_to(root / "apk"))
PY
zipalign -f 4 "$out/reuse.apk" "$out/aligned.apk"
apksigner sign --ks "$DEBUG_KEYSTORE" --ks-pass pass:android "$out/aligned.apk"
adb install --no-incremental -r "$out/aligned.apk"
adb shell am start -W -S -n com.burin.reuse/com.burin.ui.AndroidReuseSmoke --ez measure "${MEASURE:-false}" --es run "$run"
for _ in $(seq 1 60); do
    log=$(adb logcat -d -s BurinSmoke:I)
    case $log in
    *"Android reuse passed $run"*) echo "Android reuse passed"; exit 0 ;;
    *"Android reuse measured $run"*)
        adb exec-out run-as com.burin.reuse cat files/reuse-measure.txt > "$out/measure.txt"
        grep -q '^op=' "$out/measure.txt" || exit 1
        cat "$out/measure.txt"
        exit 0 ;;
    esac
    sleep 1
done
echo "Android reuse timed out" >&2
exit 1
