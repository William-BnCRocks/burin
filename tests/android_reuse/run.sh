#!/bin/sh
set -eu
# Run from the repository root with a JDK, Python 3, Android build-tools,
# platform-tools and NDK clang on PATH, against an x86_64 API 30+ emulator.
# MEASURE=true records timings instead of asserting. HOST_SOURCE selects
# another BurinComponents.java, such as an earlier revision, for a paired run.
# Pass --tasks to link examples/tasks.zig with Zig and run AndroidSessionSmoke.
case "$#:${1-}" in
    0:) activity=AndroidReuseSmoke ;;
    1:--tasks) activity=AndroidSessionSmoke ;;
    *) echo "Usage: $0 [--tasks]" >&2; exit 1 ;;
esac
: "${ANDROID_HOME:?}" "${ANDROID_SERIAL:?}" "${DEBUG_KEYSTORE:?}"
d=tests/android_reuse
case "$ANDROID_SERIAL" in emulator-[0-9]*) ;; *) echo "Select an emulator" >&2; exit 1 ;; esac
out=$(mktemp -d "${RESULTS:-${TMPDIR:-/tmp}}/burin-reuse.XXXXXXXX")
echo "Results in $out"
run=${out##*/}
host=${HOST_SOURCE:-hosts/android/BurinComponents.java}
jar=$(find "$ANDROID_HOME/platforms" -name android.jar | sort -V | tail -1)
mkdir -p "$out/classes" "$out/apk/lib/x86_64"
javac -source 11 -target 11 -cp "$jar" -d "$out/classes" "$host" "tests/$activity.java"
d8 --lib "$jar" --min-api 30 --output "$out/apk" "$out"/classes/com/burin/ui/*.class
package=com.burin.reuse
manifest=$d/AndroidManifest.xml
set -- "$d/fixture.c"
if [ "$activity" = AndroidSessionSmoke ]; then
    package=com.burin.session.run${run##*.}
    sed "s/com[.]burin[.]reuse/$package/; s/AndroidReuseSmoke/$activity/" "$manifest" > "$out/AndroidManifest.xml"
    manifest=$out/AndroidManifest.xml
    zig build components -Dcomponent-app=examples/tasks.zig -Dtarget=x86_64-linux-android \
        -Doptimize=ReleaseSmall -Dsluice=false -j2 --prefix "$out/tasks"
    set -- "$out/tasks/lib/libburin-components.a" -lm
fi
x86_64-linux-android30-clang -std=c11 -O2 -shared -fPIC -Wl,-z,defs -Iinclude \
    hosts/android/burin_components_jni.c "$@" -o "$out/apk/lib/x86_64/libburinui.so"
aapt2 link -I "$jar" --manifest "$manifest" -o "$out/reuse.apk"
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
if [ "$activity" = AndroidSessionSmoke ]; then
    adb install --no-incremental "$out/aligned.apk"
    trap 'adb uninstall "$package" >/dev/null' EXIT
    mode=tasks
else
    adb install --no-incremental -r "$out/aligned.apk"
    mode=reuse
fi
adb shell am start -W -S -n "$package/com.burin.ui.$activity" --ez measure "${MEASURE:-false}" --es run "$run"
for _ in $(seq 1 60); do
    log=$(adb logcat -d -s BurinSmoke:I)
    case $log in
    *"Android $mode passed $run"*) echo "Android $mode passed"; exit 0 ;;
    *"Android reuse measured $run"*)
        [ "$activity" = AndroidReuseSmoke ] || exit 1
        adb exec-out run-as "$package" cat files/reuse-measure.txt > "$out/measure.txt"
        grep -q '^op=' "$out/measure.txt" || exit 1
        cat "$out/measure.txt"
        exit 0 ;;
    esac
    sleep 1
done
echo "Android $mode timed out" >&2
exit 1
