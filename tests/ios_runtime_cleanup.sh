#!/bin/bash
# Exercise the harness EXIT trap without running any SDK or simulator commands.
set -eu
cd "$(dirname "$0")"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/burin-cleanup.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT

# Stop at the trap registrations, before platform checks or builds.
sed '/^trap .* INT TERM HUP$/q' ios_runtime.sh >"$tmp/probe"
[[ $(tail -1 "$tmp/probe") == 'trap '*" INT TERM HUP" ]]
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
