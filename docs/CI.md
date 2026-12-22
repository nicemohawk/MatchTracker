# CI

GitHub-hosted macOS runners aren't used: they burn minutes too fast.

- **Linux, on every pull request event:** workflow lint (`actionlint`) and `scripts/ci-checks.py` (property lists, privacy manifests, version numbers, no tracked match data, no merge markers, no unsigned test runs).
- **Mac, on the self-hosted runner on the mini:** `scripts/ci-local.sh` runs the Kit tests and the iOS and watch builds. It runs once per pull request, when the pull request carries the `ready-to-merge` label, and again on later pushes while the label stays. A job skipped for want of the label shows as skipped, which GitHub counts as passing, so check that it actually ran green on the head commit before merging.

Branch rules on `master` require one check, **CI passed**. It's green only when the Linux checks passed and, for any change that touches more than words (`docs/`, `*.md`, `LICENSE`), the Mac job ran green. So a pull request without `ready-to-merge` shows CI passed red until it's labelled and built. The gate job itself is never skipped, because GitHub counts a skipped required check as passing: any other label, or none, leaves it red. Pull requests stacked on another branch run the same jobs, but always need the Mac job, even for words only, because the comparison isn't with `master`. After retargeting one to `master`, push to it (merging `master` in does): GitHub keeps the old merge commit, and its old result, until then.

Run the Mac checks yourself with:

```sh
scripts/ci-local.sh        # Linux checks, Kit tests, iOS and watch builds
scripts/ci-local.sh --ui   # also the phone smoke and watch UI tests
```

It ends with a summary block (commit, Xcode, each step, test counts) for the pull request description. `--ui` makes a fresh, paired iPhone and Apple Watch simulator for the run and deletes them afterwards. It never uses or touches any other simulator. The UI tests aren't part of the runner job yet, because they fail on the mini for a known reason (iOS 27's Health permission sheet).
