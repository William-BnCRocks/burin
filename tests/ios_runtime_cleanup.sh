#!/bin/bash
# Exercise the harness EXIT trap without running any SDK or simulator commands.
set -eu
cd "$(dirname "$0")"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/burin-cleanup.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT

# Stop at the trap registrations, before platform checks or builds.
sed '/^trap .* INT TERM HUP$/q' ios_runtime.sh >"$tmp/probe"
[[ $(tail -1 "$tmp/probe") == 'trap '*" INT TERM HUP" ]]
cp "$tmp/probe" "$tmp/devices"
cat >>"$tmp/probe" <<'PROBE'
udid=fake-device
sleep() { /bin/sleep 0.01; }
xcrun() {
    [[ $1 == simctl && $2 == --set && $3 == "$out/devices" && $5 == fake-device ]] || exit 99
    echo "$4" >>"$out/calls"
    case $4 in
        terminate|shutdown) return 3 ;; # best effort
        delete)
            echo "fake deletion diagnostic"
            if [[ $delete_result == timeout ]]; then exec /bin/sleep 10; fi
            return "$delete_result" ;;
        *) return 99 ;;
    esac
}
delete_result=$1
exit "$2"
PROBE

check() {
    local parent="$tmp/$1-$2" status=0
    mkdir "$parent"
    BURIN_IOS_OUT="$parent" bash "$tmp/probe" "$1" "$2" >"$parent/output" || status=$?
    [[ $status == "$3" ]]
    local run
    for run in "$parent"/burin-ios.*; do
        [[ $(cat "$run/calls") == $'terminate\nshutdown\ndelete' ]]
        grep -Fq 'fake deletion diagnostic' "$run/simulator.log"
        grep -Fq "$4" "$run/summary.txt"
        grep -Fq "$4" "$parent/output"
        if [[ $status == 0 ]]; then
            grep -Fq 'ALL PASSED' "$run/summary.txt"
        else
            if grep -Fq 'ALL PASSED' "$run/summary.txt"; then exit 1; fi
        fi
    done
    echo "PASS delete=$1 prior=$2 exit=$status"
}
check 0 0 0 'deleted private simulator fake-device'
check 9 0 1 'FAIL delete private simulator fake-device (exit 9)'
check 9 2 2 'FAIL delete private simulator fake-device (exit 9)'
check timeout 0 1 'timed out (exit 124)'
check 0 130 130 'deleted private simulator fake-device'
check timeout 130 130 'timed out (exit 124)'

# Run the real device section and EXIT trap with builds and xcrun replaced.
# Emit valid stdout even on failure to catch callers that trust partial output.
cat >>"$tmp/devices" <<'PROBE'
fail_at=$1
failure=$2
delete_result=$3
create_mode=$4
mine=0A1B2C3D-0000-4000-8000-00000000C0DE
# Unrelated devices share the set; generic, prefixed and suffixed names must never match.
devices="$work/fake-devices"
printf '%s\n' '0A1B2C3D-0000-4000-8000-000000000001 burin-ios' \
    '0A1B2C3D-0000-4000-8000-000000000002 burin-ios-other' >"$devices"
bin=$work/bin app=$work/app fixture=$work/fixture
data="$work/container with spaces"
mkdir -p "$data/Documents"
{
    if [[ $fail_at != missing-pages ]]; then echo 'burin-ios: PASS component-pages ok'; fi
    printf 'burin-ios: %s\n' 'STAGE ready-background' 'STAGE background' 'RESULT PASS'
} >"$data/Documents/runtime.log"
echo pixels >"$data/Documents/multiply.rgba"
zig_build() {
    [[ $(cat "$readback") == pixels ]] || return 1
    echo 'metal-parity: PASS=1' >"$out/oracle.log"
}
sleep() { /bin/sleep 0.005; }
xcrun() {
    [[ $1 == simctl && $2 == --set && $3 == "$out/devices" ]] || exit 99
    shift 3
    local op=$1
    case $op in
        list)
            if [[ $3 == devices ]]; then
                op=list-devices
                [[ $create_mode != listfail ]] || { echo list-devices >>"$out/calls"; return 5; }
                printf '{"devices":{"rt":['
                local id name sep=''
                while read -r id name; do
                    printf '%s{"name":"%s","udid":"%s"}' "$sep" "$name" "$id"
                    sep=,
                done <"$devices"
                echo ']}}'
            else
                echo '{"runtimes":[{"isAvailable":true,"identifier":"com.apple.CoreSimulator.SimRuntime.iOS-18-0","version":"18.0","supportedDeviceTypes":[{"productFamily":"iPhone","identifier":"phone"}]}]}'
            fi ;;
        create)
            [[ $2 == burin-ios-?* && $2 == "$created_name" ]] || exit 95
            echo "x$2 0A1B2C3D-0000-4000-8000-000000000003" >>"$devices"
            echo "0A1B2C3D-0000-4000-8000-000000000004 $2x" >>"$devices"
            case $create_mode in
                nocommit) ;;
                baddash) echo "0A1B2C3D-0000-4000-8000-0000000-C0DE $2" >>"$devices" ;;
                badid) echo '$(touch${IFS}pwned)' "$2" >>"$devices" ;;
                dup) printf '%s\n' "0A1B2C3D-0000-4000-8000-00000000C0DF $2" "$mine $2" >>"$devices" ;;
                *) echo "$mine $2" >>"$devices" ;;
            esac
            case $create_mode in
                ok) echo "$mine" ;;
                garbage) echo 'Invalid device type: phone' ;;
            esac ;;
        *)
            if [[ $2 == --terminate-running-process ]]; then shift; op=initial; fi
            [[ $2 == "$mine" ]] || { echo "touched $2" >>"$out/calls"; exit 98; }
            case $op in
                spawn)
                    echo 'UIKit palette, navigation and submission passed'
                    echo 'Viewport visibility and retained edits passed'
                    if [[ $3 == "$bin/viewport-ios" && $fail_at != missing-viewport ]]; then
                        echo 'Refused viewport edits and widths passed'
                    fi
                    echo 'UIKit font registration, drawing and release passed' ;;
                get_app_container)
                    if [[ -f $work/queried ]]; then op=readback; fi
                    : >"$work/queried"
                    echo "$data" ;;
                launch)
                    if [[ $3 == com.apple.Preferences ]]; then op=settings; else op=foreground; fi ;;
                initial|install|bootstatus|terminate|shutdown|delete) ;;
                *) exit 97 ;;
            esac ;;
    esac
    echo "$op" >>"$out/calls"
    if [[ $op == delete ]]; then return "$delete_result"; fi
    if [[ $op == "$fail_at" ]]; then
        if [[ $failure == timeout ]]; then exec /bin/sleep 15; fi
        return "$failure"
    fi
    return 0
}
PROBE
sed -n '/^# Private simulator from an already installed runtime/,$p' ios_runtime.sh >>"$tmp/devices"

device_check() {
    local parent="$tmp/$1-$2-$3" status=0 run
    mkdir "$parent"
    BURIN_IOS_OUT="$parent" BURIN_IOS_RUNTIME='' BURIN_IOS_DEVICE_TYPE='' \
        bash "$tmp/devices" "$1" "$2" "$3" ok >"$parent/output" || status=$?
    [[ $status == "$4" ]] || { echo "FAIL $1 $2 expected $4 got $status"; cat "$parent/output"; exit 1; }
    for run in "$parent"/burin-ios.*; do
        if grep -q touched "$run/calls"; then exit 1; fi
        if [[ $1 == list ]]; then
            [[ $(tail -1 "$run/calls") == "$1" ]]
        else
            [[ $(tail -3 "$run/calls") == $'terminate\nshutdown\ndelete' ]]
            grep -Fq 'private simulator 0A1B2C3D-0000-4000-8000-00000000C0DE' "$run/summary.txt"
        fi
        # create committed the device but failed: cleanup finds it by exact name.
        if [[ $1 == create ]]; then
            [[ $(cat "$run/calls") == $'list\ncreate\nlist-devices\nterminate\nshutdown\ndelete' ]]
            grep -Fq 'found private simulator' "$run/summary.txt"
        fi
        if [[ $status == 0 ]]; then
            grep -Fq 'ALL PASSED' "$run/summary.txt"
            grep -Fq 'PASS viewport - Refused viewport edits and widths passed' "$run/summary.txt"
            grep -Fq 'PASS fixture' "$run/summary.txt"
            [[ $(cat "$run/calls") == $'list\ncreate\nbootstatus\nspawn\nspawn\nspawn\nspawn\nspawn\ninstall\nget_app_container\ninitial\nsettings\nforeground\nreadback\nterminate\nshutdown\ndelete' ]]
        else
            if [[ $1 == missing-viewport ]]; then
                grep -Fq 'FAIL viewport - exit 0, see ' "$run/summary.txt"
            elif [[ $1 == missing-pages ]]; then
                grep -Fq 'FAIL app - page checks failed or did not run' "$run/summary.txt"
            else
                grep -Fq "exit $status" "$run/summary.txt"
            fi
            if grep -Fq 'ALL PASSED' "$run/summary.txt"; then exit 1; fi
        fi
        if [[ $3 != 0 ]]; then grep -Fq 'FAIL delete' "$run/summary.txt"; fi
    done
    echo "PASS operation=$1 result=$2 delete=$3 exit=$status"
}
device_check none 0 0 0
# A generic success line cannot cover a missing component-page fixture.
device_check missing-pages 0 0 1
device_check missing-viewport 0 0 1
for op in list create bootstatus install get_app_container initial foreground readback; do
    device_check "$op" 37 0 37
    device_check "$op" timeout 0 124
done
device_check settings 37 0 0
device_check settings timeout 0 0
device_check spawn 41 9 41
device_check foreground 37 9 37
device_check readback timeout 9 124
device_check create 37 9 37
device_check create timeout 9 124

# create commits the device and exits 0 without a usable ID, or the lookup is
# unsafe. Only the exactly named device may be deleted; otherwise fail closed.
create_check() {
    local parent="$tmp/create-$1-$2" status=0 run
    mkdir "$parent"
    BURIN_IOS_OUT="$parent" BURIN_IOS_RUNTIME='' BURIN_IOS_DEVICE_TYPE='' \
        bash "$tmp/devices" none 0 "$2" "$1" >"$parent/output" || status=$?
    [[ $status == "$3" ]] || { echo "FAIL create $1 expected $3 got $status"; cat "$parent/output"; exit 1; }
    for run in "$parent"/burin-ios.*; do
        [[ $(cat "$run/calls") == "$4" ]] || { echo "FAIL create $1 calls"; cat "$run/calls"; exit 1; }
        grep -Fq "$5" "$run/summary.txt"
        grep -Fq 'no valid device ID' "$run/summary.txt"
        if grep -Fq 'ALL PASSED' "$run/summary.txt"; then exit 1; fi
        [[ ! -e pwned && ! -e $run/pwned && ! -e $run/work/pwned ]]
    done
    echo "PASS create=$1 delete=$2 exit=$status"
}
deleted=$'list\ncreate\nlist-devices\nterminate\nshutdown\ndelete'
create_check nouuid 0 2 "$deleted" 'deleted private simulator 0A1B2C3D-0000-4000-8000-00000000C0DE'
create_check garbage 0 2 "$deleted" 'deleted private simulator 0A1B2C3D-0000-4000-8000-00000000C0DE'
create_check nouuid 9 2 "$deleted" 'FAIL delete private simulator 0A1B2C3D-0000-4000-8000-00000000C0DE (exit 9)'
create_check nocommit 0 2 $'list\ncreate\nlist-devices' 'no private simulator named burin-ios-'
create_check dup 0 2 $'list\ncreate\nlist-devices' 'FAIL UNKNOWN whether private simulator burin-ios-'
create_check badid 0 2 $'list\ncreate\nlist-devices' 'FAIL UNKNOWN whether private simulator burin-ios-'
create_check baddash 0 2 $'list\ncreate\nlist-devices' 'FAIL UNKNOWN whether private simulator burin-ios-'
create_check listfail 0 2 $'list\ncreate\nlist-devices' 'FAIL UNKNOWN whether private simulator burin-ios-'
