#!/bin/bash
# iOS Simulator runtime verification for this Burin snapshot. Run on a Mac with
# Xcode, an installed iOS Simulator runtime and Zig 0.17.1, from anywhere:
#   bash tests/ios_runtime.sh
#
# Isolation: the simulator is created in a private device set under the output
# directory (simctl --set), so the default device set, its devices and their
# state are never listed, booted, modified or erased. No runtime is downloaded.
# The app uses a unique bundle ID per run. Zig caches and build products stay
# in the work directory; nothing is written into the source tree.
#
# Checks:
#   components   tests/components_ios.m against the default component app
#   visibility   tests/components_apple_visibility.m against examples/visibility.zig
#   viewport   tests/components_apple_viewport.m against tests/components_apple_viewport.zig
#   fonts        tests/components_fonts_apple.m against tests/components_fonts.zig
#   font-render  tests/ios_runtime_fonts.m: registered face drawn, release, re-register
#   app          tests/components_apple_pages.m in a live UIKit window, then
#                tests/ios_runtime.m for the host multiply pixel oracle,
#                atlas mutation/unbind/release, real background/foreground
#   fixture      Simulator readback vs `shader-parity --compare-multiply` oracle
#
# Environment (all optional):
#   ZIG                 zig binary (default: zig on PATH)
#   BURIN_IOS_OUT          existing output parent (default: $TMPDIR)
#   BURIN_IOS_RUNTIME      simctl runtime identifier to use (default: newest installed iOS)
#   BURIN_IOS_DEVICE_TYPE  simctl device type identifier (default: newest iPhone the runtime supports)
#   BURIN_IOS_FONT         DejaVuSansMono.ttf (default: tests/fixtures/DejaVuSansMono.ttf)
# Exit status is 0 only if every check passed. See summary.txt in the run directory
# and the *.log files next to it.
set -u

root=$(cd "$(dirname "$0")/.." && pwd)
run_id="$(date +%Y%m%d%H%M%S)-$$-$RANDOM"
out=$(mktemp -d "${BURIN_IOS_OUT:-${TMPDIR:-/tmp}}/burin-ios.XXXXXXXX") || exit 2
out="${out%/}"
work="$out/work"
devset="$out/devices"
zig="${ZIG:-zig}"
font="${BURIN_IOS_FONT:-$root/tests/fixtures/DejaVuSansMono.ttf}"
bundle_id="dev.burin.runtime.harness.r$(echo "$run_id" | tr -cd '0-9')"
min_ios=18.0
udid=""
# simctl create can commit a device without printing its ID (failure, timeout
# or interrupt). This run-unique name is the only key cleanup may look it up by.
created_name="burin-ios-$run_id"
create_pending=0
results=""
first_failure=0

mkdir -p "$out" "$work" "$devset" || exit 2
out=$(cd "$out" && pwd) || exit 2
work="$out/work"
devset="$out/devices"
summary="$out/summary.txt"
: >"$summary"

say() { echo "[burin-ios] $*" | tee -a "$summary"; }
record() {
    # record NAME PASS|FAIL|SKIP DETAIL [EXIT_STATUS]
    if [ "$2" = FAIL ] && [ "$first_failure" -eq 0 ]; then
        first_failure=${4:-1}
        if [ "$first_failure" -eq 0 ]; then first_failure=1; fi
    fi
    results="$results$1 $2
"
    say "$2 $1${3:+ - $3}"
}
die() { say "FATAL $*"; exit 2; }

# Runs a command with a time limit (no coreutils timeout on macOS).
with_timeout() {
    local limit=$1
    shift
    "$@" &
    local pid=$! waited=0
    while kill -0 "$pid" 2>/dev/null; do
        if [ "$waited" -ge "$limit" ]; then
            kill -TERM "$pid" 2>/dev/null
            sleep 2
            kill -KILL "$pid" 2>/dev/null
            wait "$pid" 2>/dev/null
            return 124
        fi
        sleep 1
        waited=$((waited + 1))
    done
    wait "$pid"
}

# Time the executable directly so a timeout reaches xcrun even in $(...).
sim() {
    local limit=$1
    shift
    with_timeout "$limit" xcrun simctl --set "$devset" "$@"
}

sim_failed() {
    local status=$?
    say "FAIL simctl $* (exit $status), see $out/simulator.log"
    exit "$status"
}

# Accepts only the canonical 8-4-4-4-12 hexadecimal device ID.
is_udid() {
    local pattern='^[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}$'
    [[ $1 =~ $pattern ]]
}

# Prints the ID of the single device named $created_name in the private set.
# Returns 3 if there is none, and 1 if the list is unavailable, unparsable,
# ambiguous or holds a malformed ID, so the outcome is unknown.
find_created() {
    local listed="$out/created-devices.json" found
    sim 60 list -j devices >"$listed" 2>>"$out/simulator.log" || return 1
    found=$(NAME="$created_name" python3 -I -c '
import json, os, sys
found = [d["udid"] for ds in json.load(sys.stdin)["devices"].values()
         for d in ds if d["name"] == os.environ["NAME"]]
if not found:
    sys.exit(3)
if len(found) != 1 or not isinstance(found[0], str):
    sys.exit(1)
print(found[0])
' <"$listed" 2>>"$out/simulator.log")
    case $? in
        0) ;;
        3) return 3 ;;
        *) return 1 ;;
    esac
    is_udid "$found" || return 1
    echo "$found"
}

cleanup() {
    local status=$? delete_status found
    if [ "$first_failure" -ne 0 ]; then status=$first_failure; fi
    if [ -z "$udid" ] && [ "$create_pending" -ne 0 ]; then
        found=$(find_created)
        case $? in
            0)
                udid=$found
                say "found private simulator $udid named $created_name" ;;
            3) say "no private simulator named $created_name in $devset" ;;
            *)
                say "FAIL UNKNOWN whether private simulator $created_name remains in $devset, see $out/simulator.log"
                if [ "$status" -eq 0 ]; then status=1; fi ;;
        esac
    fi
    if [ -n "$udid" ]; then
        sim 30 terminate "$udid" "$bundle_id" >/dev/null 2>&1
        sim 120 shutdown "$udid" >/dev/null 2>&1
        if sim 120 delete "$udid" >>"$out/simulator.log" 2>&1; then
            say "deleted private simulator $udid"
        else
            delete_status=$?
            if [ "$delete_status" -eq 124 ]; then
                say "FAIL delete private simulator $udid timed out (exit 124), see $out/simulator.log"
            else
                say "FAIL delete private simulator $udid (exit $delete_status), see $out/simulator.log"
            fi
            if [ "$status" -eq 0 ]; then status=1; fi
        fi
    fi
    rmdir "$devset" 2>/dev/null || true
    if [ "$status" -eq 0 ]; then say "ALL PASSED (logs in $out)"; fi
    # Preserve compiler outputs alongside the logs for diagnosis.
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

# ---------------------------------------------------------------------------
say "run $run_id, output $out"
[ "$(uname -s)" = Darwin ] || die "needs macOS with Xcode"
xcrun --sdk iphonesimulator --show-sdk-path >/dev/null 2>&1 || die "no iphonesimulator SDK (xcode-select an Xcode)"
command -v "$zig" >/dev/null 2>&1 || die "zig not found; set ZIG=/path/to/zig (0.17.1)"
command -v python3 >/dev/null 2>&1 || die "python3 not found (it ships with Xcode)"
[ -f "$font" ] || die "font fixture missing: $font"
say "xcode: $(xcodebuild -version 2>/dev/null | tr '\n' ' ')"
say "sdk: $(xcrun --sdk iphonesimulator --show-sdk-version)  zig: $("$zig" version)"

case "$(uname -m)" in
    arm64) zig_target=aarch64-ios-simulator; arch=arm64 ;;
    x86_64) zig_target=x86_64-ios-simulator; arch=x86_64 ;;
    *) die "unsupported host architecture $(uname -m)" ;;
esac
clang_target="$arch-apple-ios$min_ios-simulator"
sdk=$(xcrun --sdk iphonesimulator --show-sdk-path)

# ---------------------------------------------------------------------------
# Builds. --prefix and both cache dirs keep zig-out and .zig-cache out of the tree.
zig_build() {
    local log=$1
    shift
    # Zig 0.17.1 reads the cache locations from the environment.
    (cd "$root" && ZIG_LOCAL_CACHE_DIR="$work/zig-cache" ZIG_GLOBAL_CACHE_DIR="$work/zig-global" \
        "$zig" build -Dsluice=false -j4 "$@") >>"$out/$log" 2>&1
}

say "building libraries for $zig_target"
zig_build build.log lib -Doptimize=ReleaseSmall -Dtarget="$zig_target" --prefix "$work/host" ||
    die "zig build lib failed, see $out/build.log"
zig_build build.log components -Dtarget="$zig_target" -Doptimize=ReleaseSmall --prefix "$work/nav" ||
    die "zig build components failed, see $out/build.log"
zig_build build.log components -Dcomponent-app=examples/visibility.zig -Dtarget="$zig_target" \
    -Doptimize=ReleaseSmall --prefix "$work/visibility" ||
    die "zig build components (visibility) failed, see $out/build.log"
zig_build build.log components -Dcomponent-app=tests/components_apple_viewport.zig -Dtarget="$zig_target" \
    -Doptimize=ReleaseSmall --prefix "$work/viewport" ||
    die "zig build components (viewport) failed, see $out/build.log"
zig_build build.log components -Dcomponent-app=tests/components_fonts.zig -Dtarget="$zig_target" \
    -Doptimize=ReleaseSmall --prefix "$work/fonts" ||
    die "zig build components (fonts) failed, see $out/build.log"

say "exporting the multiply pixel oracle"
fixture="$work/multiply"
zig_build oracle.log shader-parity -- --export-multiply "$fixture" ||
    die "shader-parity --export-multiply failed, see $out/oracle.log"

cc_sim() {
    xcrun --sdk iphonesimulator clang -target "$clang_target" -isysroot "$sdk" \
        -fobjc-arc -Wall -Wextra -I"$root/include" "$@"
}

bin="$work/bin"
mkdir -p "$bin"
say "compiling simulator probes"
{
    cc_sim "$root/hosts/ios/BurinComponents.m" "$root/tests/components_ios.m" \
        "$work/nav/lib/libburin-components.a" -framework UIKit -framework CoreGraphics -framework Foundation -framework CoreText -framework QuartzCore \
        -o "$bin/components-ios" &&
    cc_sim "$root/hosts/ios/BurinComponents.m" "$root/tests/components_apple_visibility.m" \
        "$work/visibility/lib/libburin-components.a" -framework UIKit -framework CoreGraphics -framework Foundation -framework CoreText -framework QuartzCore \
        -o "$bin/visibility-ios" &&
    cc_sim "$root/hosts/ios/BurinComponents.m" "$root/tests/components_apple_viewport.m" \
        "$work/viewport/lib/libburin-components.a" -framework UIKit -framework CoreGraphics -framework Foundation -framework CoreText -framework QuartzCore \
        -o "$bin/viewport-ios" &&
    cc_sim "$root/hosts/ios/BurinComponents.m" "$root/tests/components_fonts_apple.m" \
        "$work/fonts/lib/libburin-components.a" -framework UIKit -framework CoreGraphics -framework Foundation -framework CoreText -framework QuartzCore \
        -o "$bin/fonts-apple" &&
    cc_sim "$root/hosts/ios/BurinComponents.m" "$root/tests/ios_runtime_fonts.m" \
        "$work/fonts/lib/libburin-components.a" -framework UIKit -framework CoreGraphics -framework Foundation -framework CoreText -framework QuartzCore \
        -o "$bin/fonts-render"
} >>"$out/compile.log" 2>&1 || die "probe compile failed, see $out/compile.log"

app="$work/BurinRuntimeHarness.app"
mkdir -p "$app"
cc_sim -I"$root/hosts/ios" "$root/tests/ios_runtime.m" "$root/hosts/ios/BurinComponents.m" \
    "$root/tests/components_apple_pages.m" "$work/host/lib/libburin.a" \
    -framework UIKit -framework CoreGraphics -framework Foundation -framework CoreText -framework Metal -framework MetalKit -framework QuartzCore \
    -o "$app/BurinRuntimeHarness" >>"$out/compile.log" 2>&1 ||
    die "app compile failed, see $out/compile.log"
cp -R "$fixture" "$app/multiply"
cat >"$app/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>$bundle_id</string>
  <key>CFBundleExecutable</key><string>BurinRuntimeHarness</string>
  <key>CFBundleName</key><string>BurinRuntimeHarness</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleSupportedPlatforms</key><array><string>iPhoneSimulator</string></array>
  <key>MinimumOSVersion</key><string>$min_ios</string>
  <key>LSRequiresIPhoneOS</key><true/>
  <key>UIDeviceFamily</key><array><integer>1</integer></array>
  <key>UILaunchScreen</key><dict/>
  <key>UIApplicationSceneManifest</key>
  <dict>
    <key>UIApplicationSupportsMultipleScenes</key><false/>
    <key>UISceneConfigurations</key>
    <dict>
      <key>UIWindowSceneSessionRoleApplication</key>
      <array>
        <dict>
          <key>UISceneConfigurationName</key><string>Default Configuration</string>
          <key>UISceneDelegateClassName</key><string>BurinRuntimeSceneDelegate</string>
        </dict>
      </array>
    </dict>
  </dict>
</dict>
</plist>
EOF
plutil -lint "$app/Info.plist" >>"$out/compile.log" 2>&1 || die "invalid Info.plist"
codesign --force --sign - --timestamp=none "$app" >>"$out/compile.log" 2>&1 || die "ad-hoc signing failed"

# ---------------------------------------------------------------------------
# Private simulator from an already installed runtime.
sim 60 list -j runtimes available >"$work/runtimes.json" 2>>"$out/simulator.log" ||
    sim_failed list
pick=$(
    BURIN_IOS_RUNTIME="${BURIN_IOS_RUNTIME:-}" BURIN_IOS_DEVICE_TYPE="${BURIN_IOS_DEVICE_TYPE:-}" MIN_IOS="$min_ios" \
    python3 -I -c '
import json, os, sys
want_rt, want_dt = os.environ["BURIN_IOS_RUNTIME"], os.environ["BURIN_IOS_DEVICE_TYPE"]
minimum = tuple(int(x) for x in os.environ["MIN_IOS"].split("."))
def version(r):
    return tuple(int(x) for x in r.get("version", "0").split(".") if x.isdigit())
runtimes = [r for r in json.load(sys.stdin)["runtimes"]
            if r.get("isAvailable") and r.get("platform", "iOS") == "iOS"
            and r["identifier"].startswith("com.apple.CoreSimulator.SimRuntime.iOS")
            and version(r) >= minimum]
if want_rt:
    runtimes = [r for r in runtimes if r["identifier"] == want_rt]
if not runtimes:
    sys.exit("no installed iOS runtime >= %s%s" % (os.environ["MIN_IOS"], " matching " + want_rt if want_rt else ""))
runtime = max(runtimes, key=version)
types = [t for t in runtime.get("supportedDeviceTypes", []) if t.get("productFamily") == "iPhone"]
if want_dt:
    dt = want_dt
elif types:
    dt = types[-1]["identifier"]
else:
    sys.exit("runtime lists no iPhone device types; set BURIN_IOS_DEVICE_TYPE")
print(runtime["identifier"], dt, runtime.get("version", "?"))
' <"$work/runtimes.json") || die "cannot choose a simulator runtime: $pick"
set -- $pick
runtime_id=$1 devtype_id=$2 runtime_version=$3
say "runtime $runtime_id ($runtime_version), device type $devtype_id"

create_pending=1
created=$(sim 120 create "$created_name" "$devtype_id" "$runtime_id" 2>>"$out/simulator.log") ||
    sim_failed create
is_udid "$created" || die "simctl create returned no valid device ID"
udid=$created
create_pending=0
say "private simulator $udid in $devset"
sim 300 bootstatus "$udid" -b >>"$out/simulator.log" 2>&1 ||
    sim_failed bootstatus

# ---------------------------------------------------------------------------
# Spawned probes. Paths on the Mac are visible inside the simulator.
spawn_check() {
    local name=$1 expect=$2
    shift 2
    local log="$out/$name.log"
    sim 180 spawn "$udid" "$@" >"$log" 2>&1
    local status=$?
    if [ "$status" -eq 0 ] && grep -Fq "$expect" "$log"; then
        record "$name" PASS "$(grep -F "$expect" "$log" | head -1)"
    else
        record "$name" FAIL "exit $status, see $log" "$status"
    fi
}

spawn_check components "UIKit palette, navigation and submission passed" "$bin/components-ios"
spawn_check visibility "Viewport visibility and retained edits passed" "$bin/visibility-ios"
spawn_check viewport "Refused viewport edits and widths passed" "$bin/viewport-ios"
# components_fonts_apple.m prints nothing on success; its exit status is the verdict.
sim 180 spawn "$udid" "$bin/fonts-apple" "$font" >"$out/fonts.log" 2>&1
status=$?
if [ "$status" -eq 0 ]; then record fonts PASS "DejaVu selected while registered, fallback after release"
else record fonts FAIL "exit $status, see $out/fonts.log" "$status"; fi
spawn_check font-render "UIKit font registration, drawing and release passed" "$bin/fonts-render" "$font"

# ---------------------------------------------------------------------------
# App: install, launch, drive a real background/foreground round trip.
app_log="$out/app.log"
: >"$app_log"
wait_for() {
    # wait_for PATTERN SECONDS
    local waited=0
    while [ "$waited" -lt "$2" ]; do
        grep -Fq "$1" "$app_log" 2>/dev/null && return 0
        grep -Fq "burin-ios: RESULT" "$app_log" 2>/dev/null && return 1
        sleep 1
        waited=$((waited + 1))
    done
    return 1
}

sim 180 install "$udid" "$app" >>"$out/simulator.log" 2>&1 ||
    sim_failed install
container=$(sim 30 get_app_container "$udid" "$bundle_id" data 2>>"$out/simulator.log") ||
    sim_failed get_app_container
[ -n "$container" ] || die "missing app container"
sim 60 launch --terminate-running-process "$udid" "$bundle_id" >>"$out/simulator.log" 2>&1 ||
    sim_failed launch
# Host /var paths can map into the simulated filesystem. Read the app's own log.
app_log="$container/Documents/runtime.log"
if wait_for "burin-ios: STAGE ready-background" 120; then
    sim 30 launch "$udid" com.apple.Preferences >>"$out/simulator.log" 2>&1 ||
        say "note: could not launch Settings to background the app"
    if wait_for "burin-ios: STAGE background" 60; then
        sleep 2
        sim 60 launch "$udid" "$bundle_id" >>"$out/simulator.log" 2>&1 ||
            sim_failed "launch (foreground)"
    fi
fi
wait_for "burin-ios: RESULT" 240
cp "$app_log" "$out/app.log" || die "missing runtime log"
grep '^burin-ios: \(PASS\|FAIL\)' "$app_log" | while read -r _ verdict name detail; do
    echo "[burin-ios]   app $verdict $name${detail:+ - $detail}"
done | tee -a "$summary"
if ! grep -Fq "burin-ios: PASS component-pages " "$app_log"; then
    record app FAIL "page checks failed or did not run, see $app_log"
elif grep -Fq "burin-ios: RESULT PASS" "$app_log"; then
    record app PASS "$(grep -c '^burin-ios: PASS' "$app_log") checks"
else
    record app FAIL "$(grep '^burin-ios: \(FAIL\|RESULT\)' "$app_log" | tr '\n' ';')"
fi

# Pixel oracle comparison of the simulator readback.
container=$(sim 30 get_app_container "$udid" "$bundle_id" data 2>>"$out/simulator.log") ||
    sim_failed "get_app_container (readback)"
readback="$out/multiply-ios-sim.rgba"
if [ -n "$container" ] && [ -f "$container/Documents/multiply.rgba" ]; then
    cp "$container/Documents/multiply.rgba" "$readback"
    [ -f "$container/Documents/result.txt" ] && cp "$container/Documents/result.txt" "$out/app-result.txt"
    if zig_build oracle.log shader-parity -- --compare-multiply "$fixture" "$readback"; then
        record fixture PASS "$(grep -F 'metal-parity: PASS=' "$out/oracle.log" | tail -1)"
    else
        record fixture FAIL "$(grep -F 'metal-parity: PASS=' "$out/oracle.log" | tail -1), see $out/oracle.log"
    fi
else
    record fixture FAIL "no readback in the app container"
fi

# ---------------------------------------------------------------------------
say "summary:"
printf '%s' "$results" | tee -a "$summary"
if printf '%s' "$results" | grep -q ' FAIL$'; then
    say "FAILED (logs in $out)"
    exit 1
fi
exit 0
