#!/bin/sh
# Builds a debug APK around the production BurinHostView, JNI shim and Zig static library,
# and hands it to the checker (check.zig), which installs it (adb install -R, only if absent) on one
# explicitly named x86_64 emulator or opted-in USB lab unit, judges the stages and uninstalls only
# that install.
# --build-only stops after signing and never touches adb.
set -eu

usage() {
    cat >&2 <<'EOF'
usage: sh tests/android_image_runtime/run.sh --serial emulator-NNNN --out DIR [options]
       sh tests/android_image_runtime/run.sh --build-only [--abi arm64-v8a] --out DIR [options]
       sh tests/android_image_runtime/run.sh --lab-arm64 --abi arm64-v8a --serial S --out DIR [options]
  --serial S         adb serial of the emulator or lab unit (required, never auto-selected)
  --out DIR          new or empty directory for evidence and build scratch (required)
  --abi A            x86_64 (default) or arm64-v8a
  --build-only       build and sign DIR/burin-atlas-runtime-ABI.apk; no adb, no device
  --lab-arm64        physical arm64-v8a lab unit named by --serial instead of an emulator
  --sdk DIR          Android SDK (default $ANDROID_HOME, then $ANDROID_SDK_ROOT)
  --ndk DIR          Android NDK (default $ANDROID_NDK_HOME, $ANDROID_NDK_ROOT, newest SDK ndk/*)
  --build-tools DIR  build-tools (default SDK build-tools/35.0.0, else newest 35.*)
  --java-home DIR    JDK 17 (default $JAVA_HOME, else a jdk* directory beside the SDK)
  --zig PATH         Zig 0.17.x (default $ZIG, else zig on PATH)
  --adb PATH         adb (default SDK platform-tools/adb); ADB_SERVER_SOCKET is honoured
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

serial= out= sdk= ndk= bt= java_home= zig=${ZIG:-zig} adb=
modes=cpu,gpu skip_surface=0 control=0 stage_timeout=30 keep=0 abi=x86_64 build_only=0 lab=0
while [ $# -gt 0 ]; do
    case $1 in
        --skip-surface) skip_surface=1; shift; continue ;;
        --control-no-atlas) control=1; shift; continue ;;
        --keep-build) keep=1; shift; continue ;;
        --build-only) build_only=1; shift; continue ;;
        --lab-arm64) lab=1; shift; continue ;;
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
        --modes) modes=$2 ;;
        --stage-timeout) stage_timeout=$2 ;;
        --abi) abi=$2 ;;
        *) usage ;;
    esac
    shift 2
done
[ -n "$out" ] || usage
case $abi in
    x86_64) zig_target=x86_64-linux-android clang_triple=x86_64-linux-android30 ;;
    arm64-v8a) zig_target=aarch64-linux-android clang_triple=aarch64-linux-android30 ;;
    *) die "--abi takes x86_64 or arm64-v8a" ;;
esac
if [ "$build_only" = 1 ]; then
    [ -z "$serial" ] && [ "$lab" = 0 ] || die "--build-only takes no --serial or --lab-arm64"
else
    [ -n "$serial" ] || usage
    if [ "$lab" = 1 ]; then
        [ "$abi" = arm64-v8a ] || die "--lab-arm64 requires --abi arm64-v8a"
    else
        [ "$abi" = x86_64 ] || die "device runs with --abi $abi need --lab-arm64 (or use --build-only)"
    fi
fi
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
cc=$ndk/toolchains/llvm/prebuilt/linux-x86_64/bin/$clang_triple-clang
[ -x "$cc" ] || die "missing NDK clang $cc"
[ -n "$java_home" ] || java_home=${JAVA_HOME:-}
[ -n "$java_home" ] || java_home=$(newest "$(dirname "$sdk")"/jdk*)
[ -x "$java_home/bin/java" ] && [ -x "$java_home/bin/keytool" ] || die "set --java-home or JAVA_HOME to a JDK 17"
JAVA_HOME=$java_home
PATH=$java_home/bin:$PATH
export JAVA_HOME PATH
[ -n "$adb" ] || adb=$sdk/platform-tools/adb
[ "$build_only" = 1 ] || [ -x "$adb" ] || die "missing adb $adb"
case $("$zig" version) in 0.17.*) ;; *) die "Zig 0.17.x required at $zig" ;; esac
kotlinc=${KOTLIN_COMPILE:-kotlinc}
kotlinc_path=$(command -v "$kotlinc") || die "set KOTLIN_COMPILE or put kotlinc on PATH"
stdlib=${KOTLIN_STDLIB:-$(dirname "$(readlink -f "$kotlinc_path")")/../lib/kotlin-stdlib.jar}
[ -f "$stdlib" ] || die "set KOTLIN_STDLIB to a kotlin-stdlib jar (looked for $stdlib)"

made=
if [ -e "$out" ]; then
    [ -z "$(ls -A "$out")" ] || die "--out $out is not empty"
else
    made=1
fi
mkdir -p "$out"
out=$(cd "$out" && pwd)
tmp=$out/tmp
cleanup() {
    status=$?
    [ "$keep" = 1 ] || rm -rf "$tmp"
    # A refused target leaves no directory behind. rmdir keeps one that holds anything.
    [ -z "$made" ] || rmdir "$out" 2>/dev/null || :
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT TERM
mkdir -p "$tmp/dex" "$tmp/obj"

echo "==> checker" >&2
check=$tmp/check
"$zig" build-exe -j2 -O ReleaseSafe -femit-bin="$check" --cache-dir "$tmp/zig-cache" "$here/check.zig" </dev/null
[ -x "$check" ] || die "zig build-exe produced no $check"

lab_flag=
[ "$lab" = 0 ] || lab_flag=--lab-arm64
if [ "$build_only" = 0 ]; then
    # The checker owns every target rule (emulator or lab unit) and refuses an installed test package.
    "$check" --preflight $lab_flag --adb "$adb" --serial "$serial" --package "$pkg" ||
        die "preflight refused the target"
fi

echo "==> libburin.a ($zig_target)" >&2
"$zig" build lib -j2 -Dtarget="$zig_target" -Dsluice=false -Doptimize=ReleaseSafe \
    --prefix "$tmp/zig-out" --cache-dir "$tmp/zig-cache" </dev/null
archive=$tmp/zig-out/lib/libburin.a
[ -f "$archive" ] || die "zig build produced no $archive"

echo "==> lib$lib_name.so" >&2
"$cc" -std=c11 -fPIC -O2 -Iinclude -Ihosts/android -c hosts/android/burin_android_jni.c \
    -o "$tmp/obj/burin_android_jni.o"
"$cc" -std=c11 -fPIC -O2 -Wall -Wextra -Werror -Iinclude -Ihosts/android \
    -c "$here/atlas_runtime.c" -o "$tmp/obj/atlas_runtime.o"
"$zig" build-obj -j2 "$here/frame.zig" -target "$zig_target" -O ReleaseSafe -fPIC \
    --cache-dir "$tmp/zig-cache" -femit-bin="$tmp/obj/frame.o" </dev/null
"$cc" -shared -o "$tmp/lib$lib_name.so" "$tmp/obj/burin_android_jni.o" "$tmp/obj/atlas_runtime.o" \
    "$tmp/obj/frame.o" "$archive" -Wl,--no-undefined -Wl,-z,max-page-size=16384 -lm
# 16 KiB page devices: every LOAD segment must be 16 KiB aligned, and the ELF must match --abi.
"$check" --check-elf "$tmp/lib$lib_name.so" --abi "$abi" || die "lib$lib_name.so rejected"

echo "==> classes.dex" >&2
"$kotlinc" -classpath "$jar:$stdlib" -jvm-target 11 -no-reflect -d "$tmp/classes.jar" \
    hosts/android/BurinHostView.kt "$here/AtlasRuntimeActivity.kt" </dev/null
"$bt/d8" --release --min-api 30 --lib "$jar" --output "$tmp/dex" "$tmp/classes.jar" "$stdlib" </dev/null
[ -f "$tmp/dex/classes.dex" ] || die "d8 produced no classes.dex"

echo "==> APK" >&2
if [ -x "$bt/aapt2" ]; then
    aapt=$bt/aapt2
    "$aapt" link -o "$tmp/unsigned.apk" -I "$jar" --manifest "$here/AndroidManifest.xml" </dev/null
elif [ -x "$bt/aapt" ]; then
    aapt=$bt/aapt
    "$aapt" package -f -M "$here/AndroidManifest.xml" -I "$jar" -F "$tmp/unsigned.apk" </dev/null
else
    die "missing $bt/aapt2 and $bt/aapt"
fi
set --
for dex in "$tmp"/dex/classes*.dex; do set -- "$@" "$(basename "$dex")=$dex"; done
"$check" --add-to-apk "$tmp/unsigned.apk" "$@" "lib/$abi/lib$lib_name.so=$tmp/lib$lib_name.so" ||
    die "could not add the dex files and library to the APK"
"$bt/zipalign" -f -p 4 "$tmp/unsigned.apk" "$tmp/aligned.apk"
keytool -genkeypair -keystore "$tmp/debug.keystore" -storepass android -keypass android \
    -alias androiddebugkey -keyalg RSA -keysize 2048 -validity 2 \
    -dname "CN=Burin image atlas runtime test" </dev/null >/dev/null 2>&1
"$bt/apksigner" sign --ks "$tmp/debug.keystore" --ks-pass pass:android --key-pass pass:android \
    --out "$tmp/signed.apk" "$tmp/aligned.apk" </dev/null

if [ "$build_only" = 1 ]; then
    cp "$tmp/signed.apk" "$out/burin-atlas-runtime-$abi.apk"
    echo "built $out/burin-atlas-runtime-$abi.apk (no device touched)" >&2
    exit 0
fi

# The checker reads the APK manifest package with $aapt (dump badging), installs with -R only if
# $pkg is absent and matches it, and uninstalls only what it installed.
echo "==> install and run" >&2
set -- --adb "$adb" --serial "$serial" --out "$out" --package "$pkg" --apk "$tmp/signed.apk" --install \
    --aapt "$aapt" \
    --modes "$modes" --stage-timeout "$stage_timeout" $lab_flag
if [ "$skip_surface" = 1 ]; then set -- "$@" --skip-surface; fi
if [ "$control" = 1 ]; then set -- "$@" --control-no-atlas; fi
# A foreground command delays shell traps. Forward cancellation from an
# interruptible wait, then reap the checker before EXIT removes its scratch.
checker=
pending=
cancel_checker() {
    pending=$1
    [ -n "$checker" ] || return 0
    trap '' INT TERM
    kill -s "$pending" "$checker" 2>/dev/null || :
    wait "$checker" || exit "$?"
    exit 0
}
trap 'cancel_checker TERM' TERM
trap 'cancel_checker INT' INT
"$check" "$@" &
checker=$!
if [ -n "$pending" ]; then cancel_checker "$pending"; fi
wait "$checker"
