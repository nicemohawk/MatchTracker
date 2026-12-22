# fastlane

Nothing here runs by itself. Lanes that talk to App Store Connect refuse to start unless `MT_ALLOW_UPLOAD=1`.

## Install

```bash
bundle config set --local path vendor/bundle
bundle install
bundle exec fastlane lanes
```

Prefix everything with `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer` if the active developer directory is the Command Line Tools.

## Lanes

| Lane | What it does | Environment |
|---|---|---|
| `test` | `swift test` in `MatchTrackerKit`, then the `MatchTracker UITests/SmokeTests` class on an iPhone 17 Pro simulator. Result bundle in `fastlane/test_output`. Never sets `CODE_SIGNING_ALLOWED=NO` (the app crashes in CloudKit without its entitlements). | none |
| `beta` | Sets the build number to the latest TestFlight build plus one, builds the `MatchTracker` scheme for the App Store, uploads to TestFlight without waiting for processing. `beta_features:true` adds the calibration walk and the beta-only onboarding question; never submit such a build to App Review. | `MT_ALLOW_UPLOAD=1`, `MT_ASC_KEY_ID`, `MT_ASC_ISSUER_ID`, `MT_ASC_KEY_PATH` |
| `screenshots` | Runs chosen UI capture tests per device and exports the screenshots to `fastlane/screenshots/<locale>/<device>/`. Options: `locale:en-US`, `device:"iPad 13"`. | none |
| `metadata` | `deliver` with no binary, screenshots included, never submits for review. | `MT_ALLOW_UPLOAD=1`, `MT_ASC_KEY_ID`, `MT_ASC_ISSUER_ID`, `MT_ASC_KEY_PATH` |

`MT_ASC_KEY_PATH` is the path to the `.p8` App Store Connect API key file. Keep the key outside the repo. `MT_APPLE_ID` is optional and only read by `Appfile`; the lanes use the API key.

### Build number

The project holds `CURRENT_PROJECT_VERSION` in 12 build configurations and does not use Apple Generic versioning, so `increment_build_number` (agvtool) would change nothing. `beta` rewrites those values in `project.pbxproj` directly, which leaves a 12-line diff that you can commit or discard.

## Screenshots

There is no `snapshot` test target. The store screenshots come from the existing XCTest capture tests, which attach full-screen images through a local `screenshot(_:)` helper. The lane runs those tests with `scan`, then pulls the attachments out of the `.xcresult` with `xcrun xcresulttool export attachments` and renames them by the name given to `screenshot("…")` (for example `01-summary.png`), so reruns overwrite the same files. No test code changed. The alternative, adding `SnapshotHelper.swift` and calling `snapshot()` from the helper, edits two test helpers and adds a vendored file for no gain here.

| Folder | Simulator | Tests | App Store size |
|---|---|---|---|
| `iPhone 6.9` | iPhone 17 Pro Max | `DesignCapture`: testWalk, testRuns, testIndoor, testKit, testSettings | 1320 × 2868 |
| `iPad 13` | iPad Pro 13-inch (M5) | `DesignCapture`: testPad | 2064 × 2752 |
| `Apple Watch Ultra 3` | Apple Watch Ultra 3 (49mm) | `WatchSmokeTests`: testCaptureMatchDesign | 422 × 514 |

Edit the lists at the top of `Fastfile` to add or drop tests (testShare, testFirstRun, testEffort and the rest are in `DesignCapture.swift`).

### What the simulators need first

These tests do not make their own data. Each one expects a simulator that is already set up:

- **iPhone and iPad:** a simulator with the same name as in the table, with HealthKit access granted (run `DesignCapture/testGrantHealth` once; on iPad `testPadGrantHealth`), then demo data made by the app's own generators. Open Settings, then the Developer section, and tap **Generate Sample Season (5)** and **Add Indoor Session** (and **Add Sample Match** if wanted). That section exists in Debug builds only, which is what `scan` builds. The generator (`DemoMatchFactory`) is deterministic and synthetic, so nobody's real matches appear. Do not use a simulator that holds a real history. `testWalk` and `testIndoor` read the Summary tab and the Matches list, `testRuns` opens the fourth match, `testIndoor` looks for a row named "Indoor".
- **Watch:** `testCaptureMatchDesign` records a real match on the watch simulator, so it needs no seed, but the simulator needs HealthKit and location permission handled (the test taps the prompts) and takes several minutes.
- The tests use fixed sleeps and, for the iPad, tap coordinates, so a slow machine can miss a screen. The lane keeps the screenshots that were taken before a failure (`fail_build: false`).
- `testKit`, `testSettings` and `testFirstRun` set `-serverURLOverride http://127.0.0.1:9` so nothing goes to the backend. Screens that show a team need `-TeamStub` or `-TeamScreen` launch arguments (see `iOS App/TeamDebugGallery.swift`); pass them through `APP_ARGUMENTS` if you add such a test.
- Check every PNG by eye before uploading. Screenshots come out of the simulator at its native size and the lane does not frame or caption them.

Screenshots are git-ignored. `metadata` uploads whatever is in `fastlane/screenshots`.

## Metadata

`fastlane/metadata/en-US/*.txt` is a first draft written from the app's features. Limits: name 30, subtitle 30, keywords 100, promotional text 170, description 4000 characters. Read the draft against what ships before using it, in particular the referee line and the team line.

## What needs the owner

- An App Store Connect API key (Users and Access, Integrations, App Store Connect API) with App Manager access, saved as a `.p8` file.
- Confirm `GYV9U8338K` in `Appfile` is the right team.
- Create the App Store Connect app record for `com.nicemohawk.MatchTracker` before the first `beta` or `metadata` run.
- Run `bundle install` once (fastlane was not installed when these files were written, so no lane has been run).
