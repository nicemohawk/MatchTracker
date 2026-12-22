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
# The UI tests need a signed app: never let them pick up the unsigned build.
DERIVED_SIGNED="$ROOT/build/ci-local/DerivedData-signed"
LOGS="$ROOT/build/ci-local/logs"
# No single step may run longer than this, so a hang can't eat the whole job.
STEP_LIMIT="${CI_LOCAL_STEP_LIMIT:-1200}"
RUN_UI=false
case "${1:-}" in
    "") ;;
    --ui) RUN_UI=true ;;
    *) echo "usage: scripts/ci-local.sh [--ui]" >&2; exit 2 ;;
esac
mkdir -p "$LOGS"
[ -d "$DEVELOPER_DIR" ] || { echo "No Xcode at $DEVELOPER_DIR; set DEVELOPER_DIR." >&2; exit 1; }

PHONE_ID=""
WATCH_ID=""
PAIR_ID=""
CHILD=""
WATCHDOG=""
kill_tree() { # Every process under a pid, deepest first, then the pid itself.
    local child
    for child in $(pgrep -P "$1" 2>/dev/null); do kill_tree "$child"; done
    kill -TERM "$1" 2>/dev/null
}
stop_watchdog() {
    [ -n "$WATCHDOG" ] || return 0
    # Its sleep first known, then the watchdog itself, so it never wakes to act on a finished step.
    local sleeper
    sleeper=$(pgrep -P "$WATCHDOG" 2>/dev/null)
    kill -TERM "$WATCHDOG" 2>/dev/null
    [ -n "$sleeper" ] && kill -TERM $sleeper 2>/dev/null
    WATCHDOG=""
}
cleanup() {
    stop_watchdog
    # Processes first, so nothing is still using the simulators when they're deleted.
    if [ -n "$CHILD" ]; then
        kill_tree "$CHILD"
        wait "$CHILD" 2>/dev/null
    fi
    # Only what this run made: never a shared or named device of anyone else's.
    [ -n "$PAIR_ID" ] && xcrun simctl unpair "$PAIR_ID" >/dev/null 2>&1
    for device in "$PHONE_ID" "$WATCH_ID"; do
        [ -n "$device" ] || continue
        xcrun simctl shutdown "$device" >/dev/null 2>&1
        xcrun simctl delete "$device" >/dev/null 2>&1
    done
}
trap cleanup EXIT
# Each step runs in the background and the script waits on it, so a cancelled job reaches these
# traps at once instead of after the step finishes.
trap 'exit 130' INT
trap 'exit 143' TERM

SUMMARY=()
FAILED=0
step() { # name, command...
    local name=$1; shift
    local log="$LOGS/$(echo "$name" | tr ' A-Z' '-a-z').log"
    local started=$SECONDS status
    "$@" >"$log" 2>&1 &
    CHILD=$!
    ( sleep "$STEP_LIMIT"
      if kill -0 "$CHILD" 2>/dev/null; then echo "ci-local: $name ran past ${STEP_LIMIT}s" >>"$log"; kill_tree "$CHILD"; fi ) &
    WATCHDOG=$!
    wait "$CHILD"; status=$?
    stop_watchdog
    CHILD=""
    if [ "$status" = 0 ]; then
        SUMMARY+=("pass  $name ($((SECONDS - started))s)$(detail "$log")")
    else
        SUMMARY+=("FAIL  $name ($((SECONDS - started))s)$(detail "$log")  log: ${log#$ROOT/}")
        FAILED=1
        grep -E "error:|failed|FAIL|ran past" "$log" | sort -u | head -20
    fi
}
detail() { # The test count, where the step ran tests.
    local counts
    counts=$(grep -Eo "Executed [0-9]+ tests?, with [0-9]+ tests? skipped and [0-9]+ failures?|Executed [0-9]+ tests?, with [0-9]+ failures?" "$1" | tail -1)
    [ -n "$counts" ] && echo ": $counts"
}
simulator() { # name, device type: made for this run, or the run stops.
    local id
    id=$(xcrun simctl create "$1" "$2") || { echo "Couldn't create the $1 simulator." >&2; exit 1; }
    echo "$id"
}

step "Repository checks" python3 scripts/ci-checks.py

if [ -f MatchTrackerKit/Package.swift ]; then
    step "Kit tests" swift test --package-path MatchTrackerKit
    # Plain builds, unsigned: nothing here runs, so CloudKit never meets the missing signature.
    step "iOS build" xcodebuild build -scheme MatchTracker -destination "generic/platform=iOS Simulator" \
        -derivedDataPath "$DERIVED" -skipPackagePluginValidation COMPILER_INDEX_STORE_ENABLE=NO CODE_SIGNING_ALLOWED=NO
    step "Watch build" xcodebuild build -scheme "MatchTracker Watch App" -destination "generic/platform=watchOS Simulator" \
        -derivedDataPath "$DERIVED" -skipPackagePluginValidation COMPILER_INDEX_STORE_ENABLE=NO CODE_SIGNING_ALLOWED=NO

    if $RUN_UI; then
        # Fresh, paired simulators for this run only, deleted by the EXIT trap.
        PHONE_ID=$(simulator "MatchTracker-checks-$$" "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro") || exit 1
        WATCH_ID=$(simulator "MatchTracker-checks-watch-$$" "com.apple.CoreSimulator.SimDeviceType.Apple-Watch-Series-11-46mm") || exit 1
        PAIR_ID=$(xcrun simctl pair "$WATCH_ID" "$PHONE_ID") || { echo "Couldn't pair the simulators." >&2; exit 1; }
        # Signed for the simulator (the default): an unsigned app crashes in CloudKit before any test starts.
        # No parallel testing: it clones simulators this script wouldn't know to delete.
        step "Phone smoke tests" xcodebuild test -scheme MatchTracker -destination "id=$PHONE_ID" \
            -derivedDataPath "$DERIVED_SIGNED" -only-testing:"MatchTracker UITests/SmokeTests" -parallel-testing-enabled NO \
            -test-timeouts-enabled YES -maximum-test-execution-time-allowance 300
        step "Watch UI tests" xcodebuild test -scheme "MatchTracker Watch App" -destination "id=$WATCH_ID" \
            -derivedDataPath "$DERIVED_SIGNED" -only-testing:"MatchTracker Watch UITests/WatchSmokeTests" -parallel-testing-enabled NO \
            -test-timeouts-enabled YES -maximum-test-execution-time-allowance 600
    fi
elif [ -d "iOS App" ] || grep -q "iOS Widgets" MatchTracker.xcodeproj/project.pbxproj 2>/dev/null; then
    SUMMARY+=("FAIL  The app is here but MatchTrackerKit isn't: nothing was built")
    FAILED=1
else
    # Only master before the rewrite lands: the 2019 app, which this script doesn't build.
    SUMMARY+=("skip  Kit tests and builds: the 2019 app, nothing for this script to build")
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
