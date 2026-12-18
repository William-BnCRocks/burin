#!/bin/sh
# Builds a debug APK around the production BurinHostView, JNI shim and Zig static library,
# installs it on one explicitly named emulator, runs check.py and uninstalls it again.
set -eu

usage() {
    cat >&2 <<'EOF'
usage: sh tests/android_image_runtime/run.sh --serial emulator-NNNN --out DIR [options]
  --serial S         adb serial of a running emulator (required, never auto-selected)
  --out DIR          new or empty directory for evidence and build scratch (required)
  --sdk DIR          Android SDK (default $ANDROID_HOME, then $ANDROID_SDK_ROOT)
  --ndk DIR          Android NDK (default $ANDROID_NDK_HOME, $ANDROID_NDK_ROOT, newest SDK ndk/*)
  --build-tools DIR  build-tools (default SDK build-tools/35.0.0, else newest 35.*)
  --java-home DIR    JDK 17 (default $JAVA_HOME, else a jdk* directory beside the SDK)
  --zig PATH         Zig 0.17.x (default $ZIG, else zig on PATH)
  --adb PATH         adb (default SDK platform-tools/adb); ADB_SERVER_SOCKET is honoured
  --python PATH      Python 3 (default $PYTHON, else python3)
  --modes LIST       cpu,gpu (default), cpu or gpu
  --skip-surface     omit the hide/show and resize recovery stages
  --control-no-atlas diagnostic GPU control without any image atlas (needs --modes gpu)
  --stage-timeout S  per-stage deadline in seconds (default 30)
  --keep-build       keep DIR/tmp after the run
Kotlin: KOTLIN_COMPILE names a kotlinc-compatible compiler (default kotlinc) and
KOTLIN_STDLIB the kotlin-stdlib jar to dex (default <compiler>/../lib/kotlin-stdlib.jar).
EOF
    exit 2
}

die() {
    echo "android_image_runtime: $*" >&2
    exit 1
}

serial= out= sdk= ndk= bt= java_home= zig=${ZIG:-zig} adb= python=${PYTHON:-python3}
modes=cpu,gpu skip_surface=0 control=0 stage_timeout=30 keep=0
while [ $# -gt 0 ]; do
    case $1 in
        --skip-surface) skip_surface=1; shift; continue ;;
        --control-no-atlas) control=1; shift; continue ;;
        --keep-build) keep=1; shift; continue ;;
        -h|--help) usage ;;
    esac
    [ $# -ge 2 ] || usage
    case $1 in
        --serial) serial=$2 ;;
        --out) out=$2 ;;
        --sdk) sdk=$2 ;;
        --ndk) ndk=$2 ;;
        --build-tools) bt=$2 ;;
        --java-home) java_home=$2 ;;
        --zig) zig=$2 ;;
        --adb) adb=$2 ;;
        --python) python=$2 ;;
        --modes) modes=$2 ;;
        --stage-timeout) stage_timeout=$2 ;;
        *) usage ;;
    esac
    shift 2
done
[ -n "$serial" ] && [ -n "$out" ] || usage
[ "$control" = 0 ] || [ "$modes" = gpu ] || die "--control-no-atlas requires --modes gpu"

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
cd "$root"
pkg=dev.burin.imageatlasruntime
lib_name=burinatlastest

newest() {
    for candidate in "$@"; do [ -e "$candidate" ] && printf '%s\n' "$candidate"; done | sort -V | tail -n 1
}

grep -q 'fun setImageAtlas(' hosts/android/BurinHostView.kt ||
    die "hosts/android/BurinHostView.kt has no setImageAtlas: the Android image atlas port is not in this tree"
grep -q 'burin_android_session_set_image_atlas' hosts/android/burin_android_host.h ||
    die "burin_android_host.h declares no burin_android_session_set_image_atlas: the port is not in this tree"

[ -n "$sdk" ] || sdk=${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}
[ -n "$sdk" ] && [ -d "$sdk" ] || die "set --sdk or ANDROID_HOME"
jar=$sdk/platforms/android-35/android.jar
[ -f "$jar" ] || die "missing $jar"
if [ -z "$bt" ]; then
    if [ -d "$sdk/build-tools/35.0.0" ]; then bt=$sdk/build-tools/35.0.0; else bt=$(newest "$sdk"/build-tools/35.*); fi
fi
for tool in d8 zipalign apksigner; do [ -x "$bt/$tool" ] || die "missing $bt/$tool"; done
[ -n "$ndk" ] || ndk=${ANDROID_NDK_HOME:-${ANDROID_NDK_ROOT:-}}
[ -n "$ndk" ] || ndk=$(newest "$sdk"/ndk/*)
cc=$ndk/toolchains/llvm/prebuilt/linux-x86_64/bin/x86_64-linux-android30-clang
[ -x "$cc" ] || die "missing NDK clang $cc"
[ -n "$java_home" ] || java_home=${JAVA_HOME:-}
[ -n "$java_home" ] || java_home=$(newest "$(dirname "$sdk")"/jdk*)
[ -x "$java_home/bin/java" ] && [ -x "$java_home/bin/keytool" ] || die "set --java-home or JAVA_HOME to a JDK 17"
JAVA_HOME=$java_home
PATH=$java_home/bin:$PATH
export JAVA_HOME PATH
[ -n "$adb" ] || adb=$sdk/platform-tools/adb
[ -x "$adb" ] || die "missing adb $adb"
case $("$zig" version) in 0.17.*) ;; *) die "Zig 0.17.x required at $zig" ;; esac
kotlinc=${KOTLIN_COMPILE:-kotlinc}
kotlinc_path=$(command -v "$kotlinc") || die "set KOTLIN_COMPILE or put kotlinc on PATH"
stdlib=${KOTLIN_STDLIB:-$(dirname "$(readlink -f "$kotlinc_path")")/../lib/kotlin-stdlib.jar}
[ -f "$stdlib" ] || die "set KOTLIN_STDLIB to a kotlin-stdlib jar (looked for $stdlib)"
command -v "$python" >/dev/null || die "missing $python"

adb_() {
    "$adb" -s "$serial" "$@" </dev/null
}
prop() {
    adb_ shell getprop "$1" | tr -d '\r'
}
[ "$(adb_ get-state 2>/dev/null)" = device ] || die "$serial is not an attached device on this adb server"
[ "$(prop ro.kernel.qemu)" = 1 ] || [ "$(prop ro.boot.qemu)" = 1 ] || die "$serial is not an emulator"
api=$(prop ro.build.version.sdk)
[ "$api" -ge 35 ] 2>/dev/null || die "$serial reports API $api, API 35 or later required"
[ "$(prop ro.product.cpu.abi)" = x86_64 ] || die "$serial is not an x86_64 emulator"

if [ -e "$out" ] && [ -n "$(ls -A "$out")" ]; then die "--out $out is not empty"; fi
mkdir -p "$out"
out=$(cd "$out" && pwd)
tmp=$out/tmp
installed=0
cleanup() {
    status=$?
    if [ "$installed" = 1 ]; then
        adb_ uninstall "$pkg" >/dev/null 2>&1 || echo "android_image_runtime: could not uninstall $pkg" >&2
    fi
    [ "$keep" = 1 ] || rm -rf "$tmp"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT TERM
mkdir -p "$tmp/dex" "$tmp/obj"

echo "==> libburin.a (x86_64-linux-android)" >&2
"$zig" build lib -Dtarget=x86_64-linux-android -Dsluice=false -Doptimize=ReleaseSafe \
    --prefix "$tmp/zig-out" --cache-dir "$tmp/zig-cache" </dev/null
archive=$tmp/zig-out/lib/libburin.a
[ -f "$archive" ] || die "zig build produced no $archive"

echo "==> lib$lib_name.so" >&2
"$cc" -std=c11 -fPIC -O2 -Iinclude -Ihosts/android -c hosts/android/burin_android_jni.c \
    -o "$tmp/obj/burin_android_jni.o"
"$cc" -std=c11 -fPIC -O2 -Wall -Wextra -Werror -Iinclude -Ihosts/android \
    -c "$here/atlas_runtime.c" -o "$tmp/obj/atlas_runtime.o"
"$cc" -shared -o "$tmp/lib$lib_name.so" "$tmp/obj/burin_android_jni.o" "$tmp/obj/atlas_runtime.o" \
    "$archive" -Wl,--no-undefined -lm

echo "==> classes.dex" >&2
"$kotlinc" -classpath "$jar:$stdlib" -jvm-target 11 -no-reflect -d "$tmp/classes.jar" \
    hosts/android/BurinHostView.kt "$here/AtlasRuntimeActivity.kt" </dev/null
"$bt/d8" --release --min-api 30 --lib "$jar" --output "$tmp/dex" "$tmp/classes.jar" "$stdlib" </dev/null
[ -f "$tmp/dex/classes.dex" ] || die "d8 produced no classes.dex"

echo "==> APK" >&2
if [ -x "$bt/aapt2" ]; then
    "$bt/aapt2" link -o "$tmp/unsigned.apk" -I "$jar" --manifest "$here/AndroidManifest.xml" </dev/null
elif [ -x "$bt/aapt" ]; then
    "$bt/aapt" package -f -M "$here/AndroidManifest.xml" -I "$jar" -F "$tmp/unsigned.apk" </dev/null
else
    die "missing $bt/aapt2 and $bt/aapt"
fi
"$python" -I -c '
import pathlib, sys, zipfile
apk, dex, lib, name = sys.argv[1:5]
with zipfile.ZipFile(apk, "a", zipfile.ZIP_DEFLATED) as z:
    for f in sorted(pathlib.Path(dex).glob("classes*.dex")):
        z.write(f, f.name)
    z.write(lib, "lib/x86_64/" + name)
' "$tmp/unsigned.apk" "$tmp/dex" "$tmp/lib$lib_name.so" "lib$lib_name.so"
"$bt/zipalign" -f -p 4 "$tmp/unsigned.apk" "$tmp/aligned.apk"
keytool -genkeypair -keystore "$tmp/debug.keystore" -storepass android -keypass android \
    -alias androiddebugkey -keyalg RSA -keysize 2048 -validity 2 \
    -dname "CN=Burin image atlas runtime test" </dev/null >/dev/null 2>&1
"$bt/apksigner" sign --ks "$tmp/debug.keystore" --ks-pass pass:android --key-pass pass:android \
    --out "$tmp/signed.apk" "$tmp/aligned.apk" </dev/null

echo "==> install $pkg on $serial" >&2
if adb_ shell pm path "$pkg" 2>/dev/null | grep -q '^package:'; then adb_ uninstall "$pkg" >/dev/null; fi
installed=1
adb_ install --no-incremental "$tmp/signed.apk" >/dev/null

echo "==> run" >&2
set -- --adb "$adb" --serial "$serial" --out "$out" --package "$pkg" --apk "$tmp/signed.apk" \
    --modes "$modes" --stage-timeout "$stage_timeout"
if [ "$skip_surface" = 1 ]; then set -- "$@" --skip-surface; fi
if [ "$control" = 1 ]; then set -- "$@" --control-no-atlas; fi
"$python" -I "$here/check.py" "$@"
