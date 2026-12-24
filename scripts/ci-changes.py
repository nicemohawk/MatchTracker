#!/usr/bin/env python3
"""Which checks a change needs. Reads the changed paths from standard input, one a line, and prints
`name=true|false` lines for the workflow. With --self-test, checks its own lists instead."""
import os
import sys

# Words alone don't need a Mac; everything else, the CI itself included, does.
WORDS = ("docs/",)

CI_ITSELF = (".github/workflows/", "scripts/ci-local.sh", "scripts/ci-changes.py")

# The watch app, its tests and what they're built from. The driving tests aren't in this set.
WATCH = CI_ITSELF + (
    "Watch App/",
    "Watch Widgets/",
    "MatchTracker Watch UITests/",
    "MatchTrackerKit/",
    "MatchTracker.xcodeproj/",
)

# What decides how a match is recorded, when it ends and where, and what the driving tests touch on
# their way. They're played in real time (about 21 minutes), so they run only for these. When in doubt, add it.
DRIVING = CI_ITSELF + (
    "MatchTracker Watch UITests/WatchSmokeTests.swift",
    "MatchTracker Watch UITests/WatchUITestHelpers.swift",
    "MatchTracker.xcodeproj/",
    "MatchTrackerKit/Package.swift",
    "Watch App/AppGroupStorage.swift",
    "Watch App/ConnectivityManager.swift",
    "Watch App/ControlsView.swift",
    "Watch App/CountdownView.swift",
    "Watch App/EventsView.swift",
    "Watch App/Info.plist",
    "Watch App/LiveStreamer.swift",
    "Watch App/MatchTracker Watch App.entitlements",
    "Watch App/MatchTrackerWatchApp.swift",
    "Watch App/MetricsView.swift",
    "Watch App/MotionRecorder.swift",
    "Watch App/RouteRecorder.swift",
    "Watch App/SessionView.swift",
    "Watch App/StartView.swift",
    "Watch App/SummaryView.swift",
    "Watch App/WatchSettings.swift",
    "Watch App/WatchTheme.swift",
    "Watch App/WorkoutManager.swift",
    # The phone takes over a finished match, and the watch then lets go of its copy.
    "iOS App/ConnectivityManager.swift",
) + tuple("MatchTrackerKit/Sources/MatchTrackerKit/" + name for name in (
    "AgeGate.swift",
    "Analytics.swift",
    "AutoSubDetector.swift",
    "FieldModel.swift",
    "FieldStore.swift",
    "Geometry.swift",
    "GeometrySupport.swift",
    "IndoorSubDetector.swift",
    "MatchCheckpoint.swift",
    "MatchContext.swift",
    "MatchHandoff.swift",
    "MatchRepair.swift",
    "MotionTrace.swift",
    "PeriodDetector.swift",
    "RouteJournal.swift",
    "Sharing.swift",
    "SportProfile.swift",
    "StillPlaying.swift",
    "Track.swift",
    "TrackSmoother.swift",
    "Units.swift",
))


def is_words(path):
    return path.startswith(WORDS) or path.endswith(".md") or path == "LICENSE"


def touches(paths, listed):
    return any(path.startswith(entry) if entry.endswith("/") else path == entry
               for path in paths for entry in listed)


def needs(paths):
    built = [path for path in paths if not is_words(path)]
    driving = touches(built, DRIVING)
    return {"builds": bool(built), "watch": driving or touches(built, WATCH), "driving": driving}


def self_test():
    # A renamed file must not drop out of a list unnoticed.
    missing = [entry for entry in WATCH + DRIVING if not os.path.exists(entry)]
    assert not missing, f"listed in scripts/ci-changes.py but not in the repository: {missing}"

    def names(*paths):
        return [name for name, needed in needs(paths).items() if needed]

    assert names() == []
    assert names("docs/CI.md", "README.md", "MatchTrackerKit/README.md") == []
    assert names("iOS App/SettingsView.swift") == ["builds"]
    assert names("docs/CI.md", "Watch App/WatchSettingsView.swift") == ["builds", "watch"]
    assert names("MatchTrackerKit/Sources/MatchTrackerKit/Teams.swift") == ["builds", "watch"]
    for path in DRIVING:
        assert names(path + "file" if path.endswith("/") else path) == ["builds", "watch", "driving"], path


if __name__ == "__main__":
    if "--self-test" in sys.argv:
        self_test()
        print("ci-changes: self-test passed")
    else:
        for name, needed in needs([line for line in sys.stdin.read().splitlines() if line]).items():
            print(f"{name}={'true' if needed else 'false'}")
