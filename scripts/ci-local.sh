#!/bin/bash
# The Mac checks: the same steps on a developer's Mac, an agent's session and the self-hosted runner.
#
#   scripts/ci-local.sh            Linux checks, Kit tests, iOS and watch builds
#   scripts/ci-local.sh --ui       also the phone smoke and watch UI tests, on simulators made for this run
#
# Exits non-zero if any step fails. Ends with a summary block to paste into the pull request.
set -uo pipefail

cd "$(dirname "$0")/.."
ROOT=$(pwd)
# xcode-select on the mini points at the Command Line Tools; never rely on it.
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
DERIVED="$ROOT/build/ci-local/DerivedData"
LOGS="$ROOT/build/ci-local/logs"
RUN_UI=false
[ "${1:-}" = "--ui" ] && RUN_UI=true
mkdir -p "$LOGS"

PHONE_ID=""
WATCH_ID=""
PAIR_ID=""
cleanup() {
    # Only what this run made: never a shared or named device of anyone else's.
    [ -n "$PAIR_ID" ] && xcrun simctl unpair "$PAIR_ID" >/dev/null 2>&1
    for device in "$PHONE_ID" "$WATCH_ID"; do
        [ -n "$device" ] || continue
        xcrun simctl shutdown "$device" >/dev/null 2>&1
        xcrun simctl delete "$device" >/dev/null 2>&1
    done
    # A cancelled run must not leave its own xcodebuild behind.
    pkill -P $$ xcodebuild >/dev/null 2>&1
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

SUMMARY=()
FAILED=0
step() { # name, command...
    local name=$1; shift
    local log="$LOGS/$(echo "$name" | tr ' A-Z' '-a-z').log"
    local started=$SECONDS
    if "$@" >"$log" 2>&1; then
        SUMMARY+=("pass  $name ($((SECONDS - started))s)$(detail "$log")")
    else
        SUMMARY+=("FAIL  $name ($((SECONDS - started))s)$(detail "$log")  log: ${log#$ROOT/}")
        FAILED=1
        grep -E "error:|failed|FAIL" "$log" | sort -u | head -20
    fi
}
detail() { # The test count, where the step ran tests.
    local counts
    counts=$(grep -Eo "Executed [0-9]+ tests?, with [0-9]+ tests? skipped and [0-9]+ failures?|Executed [0-9]+ tests?, with [0-9]+ failures?" "$1" | tail -1)
    [ -n "$counts" ] && echo ": $counts"
}

step "Repository checks" python3 scripts/ci-checks.py

if [ -f MatchTrackerKit/Package.swift ]; then
    step "Kit tests" swift test --package-path MatchTrackerKit --parallel
    # Plain builds, unsigned: nothing here runs, so CloudKit never meets the missing signature.
    step "iOS build" xcodebuild build -scheme MatchTracker -destination "generic/platform=iOS Simulator" \
        -derivedDataPath "$DERIVED" -skipPackagePluginValidation COMPILER_INDEX_STORE_ENABLE=NO CODE_SIGNING_ALLOWED=NO
    step "Watch build" xcodebuild build -scheme "MatchTracker Watch App" -destination "generic/platform=watchOS Simulator" \
        -derivedDataPath "$DERIVED" -skipPackagePluginValidation COMPILER_INDEX_STORE_ENABLE=NO CODE_SIGNING_ALLOWED=NO

    if $RUN_UI; then
        # Fresh, paired simulators for this run only, deleted by the EXIT trap.
        PHONE_ID=$(xcrun simctl create "MatchTracker-checks-$$" "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro")
        WATCH_ID=$(xcrun simctl create "MatchTracker-checks-watch-$$" "com.apple.CoreSimulator.SimDeviceType.Apple-Watch-Series-11-46mm")
        PAIR_ID=$(xcrun simctl pair "$WATCH_ID" "$PHONE_ID")
        # Signed for the simulator (the default): an unsigned app crashes in CloudKit before any test starts.
        step "Phone smoke tests" xcodebuild test -scheme MatchTracker -destination "id=$PHONE_ID" \
            -derivedDataPath "$DERIVED" -only-testing:"MatchTracker UITests/SmokeTests" \
            -test-timeouts-enabled YES -maximum-test-execution-time-allowance 300
        step "Watch UI tests" xcodebuild test -scheme "MatchTracker Watch App" -destination "id=$WATCH_ID" \
            -derivedDataPath "$DERIVED" -only-testing:"MatchTracker Watch UITests/WatchSmokeTests" \
            -test-timeouts-enabled YES -maximum-test-execution-time-allowance 600
    fi
else
    SUMMARY+=("skip  Kit tests and builds: no MatchTrackerKit in this tree")
fi

echo
echo "### Mac checks (scripts/ci-local.sh$($RUN_UI && echo ' --ui'))"
echo '```'
echo "commit  $(git rev-parse --short HEAD)$(git diff --quiet HEAD -- . ':!build' || echo ' (with uncommitted changes)')"
echo "xcode   $(xcodebuild -version 2>/dev/null | tr '\n' ' ')"
echo "macOS   $(sw_vers -productVersion 2>/dev/null)"
printf '%s\n' "${SUMMARY[@]}"
echo "result  $([ $FAILED = 0 ] && echo PASS || echo FAIL)"
echo '```'
exit $FAILED
