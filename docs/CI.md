# CI

GitHub-hosted macOS runners aren't used: they burn minutes too fast.

- **Linux, on every pull request event:** workflow lint (`actionlint`) and `scripts/ci-checks.py` (property lists, privacy manifests, version numbers, no tracked match data, no merge markers, no unsigned test runs).
- **Mac, on the self-hosted runner on the mini:** `scripts/ci-local.sh` runs the Kit tests, builds both apps and opens them on a paired phone and watch simulator (`LaunchTests`, `WatchLaunchTests`): it fails if a first screen doesn't appear or an app closes just after it. It runs once per pull request, when the pull request carries the `ready-to-merge` label, and again on later pushes while the label stays. A job skipped for want of the label shows as skipped, which GitHub counts as passing, so check that it actually ran green on the head commit before merging.

Branch rules on `master` require one check, **CI passed**. It's green only when the Linux checks passed and, for any change that touches more than words (`docs/`, `*.md`, `LICENSE`), the Mac job ran green. So a pull request without `ready-to-merge` shows CI passed red until it's labelled and built. The gate job itself is never skipped, because GitHub counts a skipped required check as passing: any other label, or none, leaves it red. Pull requests stacked on another branch run the same jobs, but always need the Mac job, even for words only, because the comparison isn't with `master`. After retargeting one to `master`, push to it (merging `master` in does): GitHub keeps the old merge commit, and its old result, until then.

Run the Mac checks yourself with:

```sh
scripts/ci-local.sh --quick   # Linux checks and Kit tests: before every push
scripts/ci-local.sh           # also the iOS and watch builds and the launch tests
scripts/ci-local.sh --ui      # also the phone and watch smoke tests
```

It ends with a summary block (commit, Xcode, each step, test counts) for the pull request description, which should say what ran locally and what ran on the runner. The mini is shared: leave the full run to the runner when you can, don't start one while the runner is building this repository, and wait while the load is high (`uptime`).

The launch and UI tests use this repository's own paired simulators, made the first time and kept: `MatchTracker-local` and `MatchTracker-local-watch`, or `MatchTracker-ci` and `MatchTracker-ci-watch` on the runner. Afterwards it takes the app off and shuts them down (a cancelled run only shuts them down), but never deletes or erases them, because a new simulator's first boot is slow and heavy. It touches no other simulator. The smoke tests aren't part of the runner job. The watch tests need the phone app on the paired phone, or watchOS takes the watch app off, which looks like a crash.

Before the watch smoke tests the script grants the location permission on both simulators: without a location fix the tests that drive off the pitch can't pass. Resetting it isn't enough, because an old answer comes back when the watch app is installed again. From Xcode, grant it yourself, on the phone and on the watch, for `com.nicemohawk.MatchTracker` and for `com.nicemohawk.MatchTracker.watchkitapp`: `xcrun simctl privacy <simulator> grant location <app>`.
