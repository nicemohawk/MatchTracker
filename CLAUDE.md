# Match Tracks (repo: MatchTracker)

Apple Watch soccer tracker with an iPhone companion. Start with README.md; docs/ARCHITECTURE.md explains the pieces, DESIGN.md the look, docs/CI.md the checks.

## Commands
- `export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer` before `swift`, `xcodebuild` or `xcrun`.
- While working: `cd MatchTrackerKit && swift test --filter <Tests>`.
- Before every push: `scripts/ci-local.sh --quick`. The runner does the full run; see docs/CI.md before starting one yourself.

## Rules
- User-facing text says "Match Tracks". Targets, schemes, bundle and product ids, URLs and file names keep "MatchTracker".
- iOS 17 and watchOS 10 stay the minimum.
- Logic that can be tested without a device goes in MatchTrackerKit, with tests.
- What each paid tier unlocks lives in one table, `GatedFeature.requiredTier`. Views never check tiers themselves. Recording and onboarding are never locked, and nothing is before the player's first match recorded with Match Tracks. A team's features lock from the first match anyone shares with that team instead.
- Nothing is sent or registered until the player has said they're 13 or over. Use the Kit's shared backend client for every call.
- Match data is private: never commit, log or print locations, heart rate, names, team codes or keys. The repository is public.
- New user-facing strings use `String(localized:)` or a SwiftUI text literal, and go in the target's String Catalog. Don't localize anything that's parsed, stored or sent to the server.
- Never pass `CODE_SIGNING_ALLOWED=NO` to a run or a UI test.
- Simulators: use this repository's own (`MatchTracker-local`, `MatchTracker-local-watch`), which `scripts/ci-local.sh` makes and keeps. One build or simulator run at a time. Never erase them, and never touch any other.

## Pull requests and releases
- Branches: `<type>/<agent>_<description>`, such as `fix/claude_cli_upload-queue`.
- `master` needs the `CI passed` check. Read docs/CI.md before labelling a pull request or editing a workflow. Label only after a separate reviewer's findings are answered.
- Never use GitHub-hosted macOS runners.
- Feature or breaking releases, and price or product changes, wait for Ben. A release that removes or locks anything is a feature release: add it to docs/releases.
