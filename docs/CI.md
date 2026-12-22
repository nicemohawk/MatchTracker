# CI

GitHub-hosted macOS runners aren't used: they burn minutes too fast.

- **Linux, on every push and pull request:** workflow lint (`actionlint`) and `scripts/ci-checks.py` (property lists, privacy manifests, version numbers, no tracked match data, no merge markers, no unsigned test runs).
- **Mac, on the self-hosted runner on the mini:** `scripts/ci-local.sh` runs the Kit tests and the iOS and watch builds. It runs once per pull request, when the pull request carries the `ready-to-merge` label, and again on later pushes while the label stays. A job skipped for want of the label shows as skipped, which GitHub counts as passing, so check that it actually ran green on the head commit before merging.

Run the Mac checks yourself with:

```sh
scripts/ci-local.sh        # Linux checks, Kit tests, iOS and watch builds
scripts/ci-local.sh --ui   # also the phone smoke and watch UI tests
```

It ends with a summary block (commit, Xcode, each step, test counts) for the pull request description. `--ui` makes a fresh, paired iPhone and Apple Watch simulator for the run and deletes them afterwards. It never uses or touches any other simulator. The UI tests aren't part of the runner job yet, because they fail on the mini for a known reason (iOS 27's Health permission sheet).
