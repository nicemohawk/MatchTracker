#!/bin/bash
# The Mac checks: the same steps on a developer's Mac, an agent's session and the self-hosted runner.
#
#   scripts/ci-local.sh            Linux checks, Kit tests, iOS and watch builds, and both apps opened on this
#                                  repo's own simulators
#   scripts/ci-local.sh --quick    Linux checks and Kit tests only: run before every push
#   scripts/ci-local.sh --watch    also the watch's other tests, without the two that drive off the pitch
#   scripts/ci-local.sh --driving  also those two, which are played in real time
#   scripts/ci-local.sh --ui       everything: also the phone smoke tests
#
# Exits non-zero if any step fails. Ends with a summary block to paste into the pull request.
set -uo pipefail

cd "$(dirname "$0")/.."
ROOT=$(pwd)
# xcode-select on the mini points at the Command Line Tools; never rely on it.
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
# Signed for the simulator: the UI tests need that, so never build unsigned into it.
DERIVED_SIGNED="$ROOT/build/ci-local/DerivedData-signed"
LOGS="$ROOT/build/ci-local/logs"
# No single step may run longer than this, so a hang can't eat the whole job.
STEP_LIMIT="${CI_LOCAL_STEP_LIMIT:-1200}"
# One simulator's boot, usually under a minute, and any other question to a simulator, usually a second.
BOOT_LIMIT="${CI_LOCAL_BOOT_LIMIT:-240}"
SIMULATOR_LIMIT="${CI_LOCAL_SIMULATOR_LIMIT:-60}"
OPTION="${1:-}"
RUN_BUILDS=true
RUN_PHONE_SMOKE=false
RUN_WATCH=false
RUN_DRIVING=false
case "$OPTION" in
    "") ;;
    --quick) RUN_BUILDS=false ;;
    --watch) RUN_WATCH=true ;;
    --driving) RUN_WATCH=true; RUN_DRIVING=true ;;
    --ui) RUN_PHONE_SMOKE=true; RUN_WATCH=true; RUN_DRIVING=true ;;
    *) echo "usage: scripts/ci-local.sh [--quick | --watch | --driving | --ui]" >&2; exit 2 ;;
esac
# The runner and local runs have their own simulators, so neither disturbs the other.
SIMULATOR="MatchTracker-$([ "${GITHUB_ACTIONS:-}" = true ] && echo ci || echo local)"
# The mini is shared by every product: leave cores for the others.
TEST_JOBS=4
BUILD_JOBS=6
mkdir -p "$LOGS"
[ -d "$DEVELOPER_DIR" ] || { echo "No Xcode at $DEVELOPER_DIR; set DEVELOPER_DIR." >&2; exit 1; }

PHONE_ID=""
WATCH_ID=""
SIMULATOR_LOCK=""
CHILD=""
WATCHDOG=""
CANCELLED=false
process_tree() { # pid: it, then every process under it.
    ps -Ao pid=,ppid= | awk -v root="$1" '
        { parent[$1] = $2 }
        END { print root; for (pid in parent) { up = parent[pid]; while (up > 1 && up != root) up = parent[up]; if (up == root) print pid } }'
}
stop_tree() { # pid, seconds: ends it and every process under it, by force if they're still there after that long.
    local tree tries
    # All known before the first is stopped, and the parent first, or it carries on with its next command.
    tree=$(process_tree "$1")
    kill -TERM $tree 2>/dev/null
    for ((tries = $2 * 10; tries > 0; tries--)); do
        kill -0 $tree 2>/dev/null || return 0
        sleep 0.1
    done
    kill -KILL $tree 2>/dev/null
}
stop_watchdog() {
    [ -n "$WATCHDOG" ] || return 0
    # Its sleep first known, then the watchdog itself, so it never wakes to act on a finished step.
    local sleeper
    sleeper=$(pgrep -P "$WATCHDOG" 2>/dev/null)
    kill -TERM "$WATCHDOG" 2>/dev/null
    [ -n "$sleeper" ] && kill -TERM $sleeper 2>/dev/null
    wait "$WATCHDOG" 2>/dev/null # If it's stopping a command, it finishes that first.
    WATCHDOG=""
}
limited() { # seconds, command...: stops it when the time is up. In the background, because a trap waits for a foreground command to end, and one that hangs never does.
    local limit=$1 status; shift
    "$@" &
    CHILD=$!
    ( sleep "$limit"
      trap '' TERM
      if kill -0 "$CHILD" 2>/dev/null; then echo "ci-local: ran past ${limit}s: ${*:1:4}" >&2; stop_tree "$CHILD" 5; fi ) &
    WATCHDOG=$!
    wait "$CHILD"; status=$?
    while kill -0 "$CHILD" 2>/dev/null; do # A signal during the cleanup ends the wait before the command.
        ! $CANCELLED || stop_tree "$CHILD" 1
        wait "$CHILD"; status=$?
    done
    stop_watchdog
    CHILD=""
    return "$status"
}
# Never inside $(...): a trap waits for that to end too. Its answer goes to a file.
ANSWER="$LOGS/simctl-answer.txt"
simctl() { limited "$SIMULATOR_LIMIT" xcrun simctl "$@"; }
cleanup() {
    # A second signal mustn't stop this halfway. Not ignored: what's started here would ignore it too, and couldn't be stopped.
    trap 'CANCELLED=true' INT TERM
    # Kept for the next run, because a new simulator's first boot is slow and heavy: take the app
    # off and shut it down, never erase or delete it. Only this repo's own devices.
    # A cancelled job has under eight seconds before the runner kills everything, so then it shuts them
    # down first, both at once, and leaves the app on.
    local device app limit=$SIMULATOR_LIMIT shutdowns=()
    for device in "$PHONE_ID" "$WATCH_ID"; do
        [ -n "$device" ] || continue
        for app in $(app_ids); do $CANCELLED || simctl uninstall "$device" "$app" >/dev/null 2>&1; done
        xcrun simctl shutdown "$device" >/dev/null 2>&1 &
        shutdowns+=($!)
    done
    stop_watchdog
    [ -z "$CHILD" ] || stop_tree "$CHILD" 1
    while [ ${#shutdowns[@]} != 0 ] && kill -0 "${shutdowns[@]}" 2>/dev/null; do # Again if a signal ends the wait.
        ! $CANCELLED || limit=4
        ( sleep "$limit"; kill -TERM "${shutdowns[@]}" 2>/dev/null; sleep 1; kill -KILL "${shutdowns[@]}" 2>/dev/null ) &
        WATCHDOG=$!
        wait "${shutdowns[@]}"
        stop_watchdog
    done
    [ -n "$SIMULATOR_LOCK" ] && rm -rf "$SIMULATOR_LOCK"
}
app_ids() { # The app and its UI test runners, on either device.
    echo com.nicemohawk.MatchTracker com.nicemohawk.MatchTracker.watchkitapp
    grep -Eo 'PRODUCT_BUNDLE_IDENTIFIER = "?[A-Za-z0-9.-]*[Tt]ests' MatchTracker.xcodeproj/project.pbxproj | sed -E 's/.*= "?//; s/$/.xctrunner/' | sort -u
}
trap cleanup EXIT
# Each step runs in the background and the script waits on it, so a cancelled job reaches these
# traps at once instead of after the step finishes.
trap 'CANCELLED=true; exit 130' INT
trap 'CANCELLED=true; exit 143' TERM

SUMMARY=()
FAILED=0
step() { # name, command...: succeeds if the command did
    local name=$1; shift
    local log="$LOGS/$(echo "$name" | tr 'A-Z ' 'a-z-').log"
    local started=$SECONDS status
    limited "$STEP_LIMIT" "$@" >"$log" 2>&1; status=$?
    if [ "$status" = 0 ]; then
        SUMMARY+=("pass  $name ($((SECONDS - started))s)$(detail "$log")")
    else
        SUMMARY+=("FAIL  $name ($((SECONDS - started))s)$(detail "$log")  log: ${log#$ROOT/}")
        FAILED=1
        grep -E "error:|failed|FAIL|ran past" "$log" | sort -u | head -20
    fi
    return "$status"
}
detail() { # The test count, where the step ran tests.
    local counts
    counts=$(grep -Eo "Executed [0-9]+ tests?, with [0-9]+ tests? skipped and [0-9]+ failures?|Executed [0-9]+ tests?, with [0-9]+ failures?" "$1" | tail -1)
    [ -n "$counts" ] && echo ": $counts"
}
ran_tests() { # step name: xcodebuild also succeeds when it finds no test to run.
    # The last line is the total; each class has a line of its own before it.
    grep -E "Executed [0-9]+ tests?," "$LOGS/$(echo "$1" | tr 'A-Z ' 'a-z-').log" | tail -1 | grep -qE "Executed [1-9][0-9]* tests?, with [0-9]+ failure" ||
        { SUMMARY+=("FAIL  $1: none ran, or some were skipped"); FAILED=1; }
}
left_out() { # step name, whether it was asked for: asked for and not run is a failure, never a silent pass
    if $2; then SUMMARY+=("FAIL  $1: should have run, but a build it needs failed"); FAILED=1; else SUMMARY+=("skip  $1: not asked for"); fi
}
simulator() { # name, device type: finds this repo's long-lived device, made only the first time, and puts its id in DEVICE_ID.
    # Without an answer it could exist already, and a second one of the same name would be made.
    simctl list devices available >"$ANSWER" || { echo "Couldn't list the simulators." >&2; exit 1; }
    DEVICE_ID=$(sed -nE "s/^ *$1 \(([0-9A-F-]{36})\).*/\1/p" "$ANSWER" | head -1)
    [ -z "$DEVICE_ID" ] || return 0
    simctl create "$1" "$2" >"$ANSWER" || { echo "Couldn't create the $1 simulator." >&2; exit 1; }
    DEVICE_ID=$(cat "$ANSWER")
}
lock_simulators() { # One run at a time: the first to finish would shut them down under the other.
    local lock="/tmp/$SIMULATOR.lock"
    if ! mkdir "$lock" 2>/dev/null; then
        if kill -0 "$(cat "$lock/pid" 2>/dev/null)" 2>/dev/null; then
            echo "Another run (process $(cat "$lock/pid")) is using the $SIMULATOR simulators. Try again when it ends." >&2; exit 1
        fi
        # Left by a run that was killed outright.
        rm -rf "$lock"; mkdir "$lock" || exit 1
    fi
    echo $$ >"$lock/pid"
    SIMULATOR_LOCK=$lock
}
boot_simulators() { # Before the tests, or xcodebuild boots the phone during the watch's and they sync apps under it.
    local device
    for device in "$PHONE_ID" "$WATCH_ID"; do
        limited "$BOOT_LIMIT" xcrun simctl bootstatus "$device" -b && continue
        # Now and then a boot never finishes, and a fresh one does.
        simctl shutdown "$device"
        limited "$BOOT_LIMIT" xcrun simctl bootstatus "$device" -b || return 1
    done
}
location() { # grant or reset, for both apps on both simulators
    local device app
    for device in "$PHONE_ID" "$WATCH_ID"; do
        for app in com.nicemohawk.MatchTracker com.nicemohawk.MatchTracker.watchkitapp; do
            simctl privacy "$device" "$1" location "$app" || true
        done
    done
}
watch_tests() { # name, xcodebuild's test selection...
    local name=$1; shift
    # Longer than any other step: these matches are played out.
    STEP_LIMIT=2400 step "$name" xcodebuild test-without-building -scheme "MatchTracker Watch App" -destination "id=$WATCH_ID" \
        -derivedDataPath "$DERIVED_SIGNED" "$@" -parallel-testing-enabled NO \
        -test-timeouts-enabled YES -maximum-test-execution-time-allowance 900
    ran_tests "$name"
}
pair_simulators() { # Together, even if the watch is still paired with a phone that's gone.
    local pair
    simctl list pairs >"$ANSWER"
    pair=$(grep -B1 -A1 "Watch: .*$WATCH_ID" "$ANSWER")
    case "$pair" in *"$PHONE_ID"*) return 0 ;; esac
    [ -z "$pair" ] || simctl unpair "$(head -1 <<<"$pair" | grep -Eo '[0-9A-F-]{36}')" >/dev/null
    simctl pair "$WATCH_ID" "$PHONE_ID" >/dev/null || { echo "Couldn't pair the simulators." >&2; exit 1; }
}

finish() { # The summary to paste into the pull request, and the exit status.
    echo
    echo "### Mac checks (scripts/ci-local.sh${OPTION:+ $OPTION})"
    echo '```'
    echo "commit  $(git rev-parse --short HEAD)$(git diff --quiet HEAD -- . ':!build' || echo ' (with uncommitted changes)')"
    echo "xcode   $(xcodebuild -version 2>/dev/null | tr '\n' ' ')"
    echo "macOS   $(sw_vers -productVersion 2>/dev/null)"
    printf '%s\n' "${SUMMARY[@]}"
    echo "result  $([ $FAILED = 0 ] && echo PASS || echo FAIL)$($RUN_BUILDS || echo ' (quick: the apps were not built)')"
    echo '```'
    exit $FAILED
}

step "Repository checks" python3 scripts/ci-checks.py

if [ -f MatchTrackerKit/Package.swift ]; then
    step "Kit tests" swift test --package-path MatchTrackerKit --jobs "$TEST_JOBS"
    if $RUN_BUILDS; then
        lock_simulators
        simulator "$SIMULATOR" "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro"; PHONE_ID=$DEVICE_ID
        simulator "$SIMULATOR-watch" "com.apple.CoreSimulator.SimDeviceType.Apple-Watch-Series-11-46mm"; WATCH_ID=$DEVICE_ID
        pair_simulators
        if ! step "Boot simulators" boot_simulators; then
            SUMMARY+=("FAIL  Builds and app tests: not run, because a simulator didn't start")
            finish
        fi
        # A cancelled run leaves it allowed, and then the launch tests couldn't see an app that asks too early.
        location reset
        IOS_BUILT=false
        # Signed for the simulator (the default, which needs no certificate): an unsigned app crashes in CloudKit.
        if step "iOS build" xcodebuild build-for-testing -scheme MatchTracker -destination "id=$PHONE_ID" -jobs "$BUILD_JOBS" \
            -derivedDataPath "$DERIVED_SIGNED" -only-testing:"MatchTracker UITests" -skipPackagePluginValidation COMPILER_INDEX_STORE_ENABLE=NO; then
            IOS_BUILT=true
            # A build and the Kit tests can both be green on an app that crashes when it opens.
            # In series: parallel testing clones simulators this script wouldn't know to shut down.
            step "Launch tests" xcodebuild test-without-building -scheme MatchTracker -destination "id=$PHONE_ID" \
                -derivedDataPath "$DERIVED_SIGNED" -only-testing:"MatchTracker UITests/LaunchTests" -parallel-testing-enabled NO \
                -test-timeouts-enabled YES -maximum-test-execution-time-allowance 300
            ran_tests "Launch tests"
        else
            left_out "Launch tests" true
        fi
        WATCH_BUILT=false
        # Opened only with the phone app on the paired phone: without it, watchOS takes the watch app off.
        if step "Watch build" xcodebuild build-for-testing -scheme "MatchTracker Watch App" -destination "id=$WATCH_ID" -jobs "$BUILD_JOBS" \
            -derivedDataPath "$DERIVED_SIGNED" -only-testing:"MatchTracker Watch UITests" -skipPackagePluginValidation COMPILER_INDEX_STORE_ENABLE=NO &&
            $IOS_BUILT; then
            WATCH_BUILT=true
            step "Watch launch tests" xcodebuild test-without-building -scheme "MatchTracker Watch App" -destination "id=$WATCH_ID" \
                -derivedDataPath "$DERIVED_SIGNED" -only-testing:"MatchTracker Watch UITests/WatchLaunchTests" -parallel-testing-enabled NO \
                -test-timeouts-enabled YES -maximum-test-execution-time-allowance 300
            ran_tests "Watch launch tests"
        else
            left_out "Watch launch tests" true
        fi
        if $RUN_PHONE_SMOKE && $IOS_BUILT; then
            step "Phone smoke tests" xcodebuild test-without-building -scheme MatchTracker -destination "id=$PHONE_ID" \
                -derivedDataPath "$DERIVED_SIGNED" -only-testing:"MatchTracker UITests/SmokeTests" -parallel-testing-enabled NO \
                -test-timeouts-enabled YES -maximum-test-execution-time-allowance 300
            ran_tests "Phone smoke tests"
        else
            left_out "Phone smoke tests" $RUN_PHONE_SMOKE
        fi
        # Always in this order, so a test that leaves something behind shows up the same way every time.
        if $RUN_WATCH && $WATCH_BUILT; then
            # Without location the tests get no route. Granted, not reset: the pair brings an old answer back after a reset.
            location grant
            driving=(testDrivingOffEndsAtThePitch testDrivingAwayAndBackKeepsTheMatch)
            # Whatever isn't left out runs, so a new or renamed class can't be missed.
            watch_tests "Watch smoke tests" -only-testing:"MatchTracker Watch UITests" \
                -skip-testing:"MatchTracker Watch UITests/WatchLaunchTests" "${driving[@]/#/-skip-testing:MatchTracker Watch UITests/WatchSmokeTests/}"
            if $RUN_DRIVING; then
                watch_tests "Watch driving tests" "${driving[@]/#/-only-testing:MatchTracker Watch UITests/WatchSmokeTests/}"
            else
                left_out "Watch driving tests" false
            fi
            # While the apps are there it holds: the next run's launch tests must not find location allowed.
            location reset
        else
            left_out "Watch smoke tests" $RUN_WATCH
            left_out "Watch driving tests" $RUN_DRIVING
        fi
    else
        SUMMARY+=("skip  iOS and watch builds: --quick")
    fi
elif [ -d "iOS App" ] || grep -q "iOS Widgets" MatchTracker.xcodeproj/project.pbxproj 2>/dev/null; then
    SUMMARY+=("FAIL  The app is here but MatchTrackerKit isn't: nothing was built")
    FAILED=1
else
    # Only master before the rewrite lands: the 2019 app, which this script doesn't build.
    SUMMARY+=("skip  Kit tests and builds: the 2019 app, nothing for this script to build")
fi

finish
