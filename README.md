# Match Tracks

Match Tracks records soccer matches on Apple Watch (GPS route, heart rate, score and events) and shows them on iPhone: heatmaps, runs, positions and season trends. Teams can share matches through a backend, and a captain's team works without a coach.

The product is called Match Tracks. The repository, targets, schemes and bundle ids keep the older name, MatchTracker.

## Structure

```
MatchTracker.xcodeproj    # all targets; folders are synchronized, so new files need no project edit
MatchTrackerKit/          # Swift package: models, analysis, backend client. Builds and tests on macOS
iOS App/                  # iPhone and iPad app (scheme "MatchTracker")
iOS Widgets/              # widgets and the Live Activity
iOS Shared/               # views and types the app and its widgets share
Watch App/                # watch app (scheme "MatchTracker Watch App"), embedded in the iOS app
Watch Widgets/            # complications and Smart Stack
MatchTracker UITests/, MatchTracker Watch UITests/
fastlane/                 # test, beta, screenshots and metadata lanes, and the store text
scripts/                  # ci-local.sh, ci-checks.py and helpers
docs/                     # architecture, CI, roadmap, release notes, research
```

- iOS 17 and watchOS 10 or later. Xcode 27 or later; the team builds with 27.2.
- One third-party dependency: TelemetryDeck, in the iOS app only. It sends nothing until its app ID is configured.
- User-facing text goes through String Catalogs, one per target and one for the Kit.

## Build and test

`xcodebuild` and `swift` need full Xcode. If `xcode-select -p` shows the Command Line Tools, set `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`.

```bash
scripts/ci-local.sh                                  # the Mac checks CI runs: Kit tests, both builds, both apps opened
cd MatchTrackerKit && swift test --filter AgeGate    # a quick, targeted run while working
python3 scripts/ci-checks.py                         # the checks that need no Xcode
```

The backend contract tests are skipped unless `MT_BACKEND_URL` points at a local backend.

Never pass `CODE_SIGNING_ALLOWED=NO` when running the app or its UI tests: the unsigned app crashes in CloudKit. Plain builds are fine unsigned.

How pull requests are checked, and why nothing runs on GitHub's Macs, is in [docs/CI.md](docs/CI.md).

## Release

`fastlane/README.md` has the lanes. Uploads need `MT_ALLOW_UPLOAD=1` and an App Store Connect API key, passed in the environment and never committed. Changes between releases that remove or lock something are listed in [docs/releases](docs/releases).

## More

- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md): how the pieces fit, and the Kit's API.
- [DESIGN.md](DESIGN.md): the Woven design language.
- [docs/ROADMAP.md](docs/ROADMAP.md)
