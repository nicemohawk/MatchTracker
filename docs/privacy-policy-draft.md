# Privacy policy: paragraphs to change or add

Draft wording for the policy at nicemohawk.com/matchtracker. Nothing here is published. Replace or
add the sections below, and check each statement against the app before it goes live.

The product is now called **Match Tracks**. The policy should use that name throughout. The web
address and the support email stay as they are.

## Add: Anonymous usage statistics (new section)

> **Usage statistics**
>
> Match Tracks counts a small number of things that happen in the app, using TelemetryDeck, a
> privacy-focused analytics service based in Germany. We use the counts to see which parts of the app
> are used and to find problems.
>
> What is counted: that the app was opened, that onboarding was finished, that a first match was
> recorded, that a match picture or film was shared (and which kind, such as story or replay), that
> the subscription screens were viewed, and that a trial or purchase started. How a person first
> heard of the app, if they choose to say, is counted too, as one of a few fixed answers. For each
> match the watch records, the app counts how it went in coarse terms: how many minutes it lasted,
> the watch model and watchOS version, the watch battery at the start and end (rounded to the nearest
> five percent), and whether the route and heart rate were recorded completely or the match had to be
> recovered. For teams: that a team was created, an invite was sent or its link was shared, a member
> joined, and that the team plan screen was viewed (with the size of the team and how many of them
> have recorded a match from a watch) or bought. In test builds only, the answer to a question about
> whether the watch is allowed in a match.
>
> What is not counted: your name, your team's name or code, matches, scores, places, routes, heart
> rate, Health data, contacts, or anything you type. Nothing in these counts says who you are.
>
> Each event carries the app version, the system version, the device model, and the language and
> region of the device, which TelemetryDeck's software adds to every event, and a randomly derived
> identifier that TelemetryDeck creates on the device and then scrambles before it is stored. It
> can't be used to look you up, it isn't shared with advertisers, and it isn't used to follow you
> across other apps or sites. We don't track you.
>
> We don't send any of this until you have told the app you are 13 or over. A player who says they are
> under 13 sends nothing.

## Add: Crash and slowdown reports (new section)

> **Crash and slowdown reports**
>
> When the app crashes or freezes, iOS can hand it a report. Match Tracks keeps the full report on
> your iPhone, and it only leaves your iPhone if you choose to export diagnostics and send them to us.
> On its own, the app sends a short, anonymous note through the same usage statistics service: whether
> it was a crash or a freeze, the app version, the iOS version, the kind of crash (for example
> EXC_BAD_ACCESS), and roughly how long a freeze lasted (under 2 seconds, 2 to 5, 5 to 10, or over 10).
> No call stacks, file names, match data or personal details are included.

## Change: Age requirement (new section, or replace any existing children's text)

> **Age**
>
> Match Tracks is for people 13 and over. The first time you open the app it asks for your birth month
> and year. The app uses them only to work out whether you are 13 or over, then discards them. It
> saves a single yes or no. It does not save your birth month or year, and it does not send them to
> us or to anyone else. Until you have answered, and if the answer is that you are under 13, the app
> sends nothing to our server or to usage statistics, and doesn't look up your fields in Apple Maps.
> If you are under 13, the app on the Apple Watch doesn't record. If you already used Match Tracks
> before we asked, your watch keeps recording until you answer, and those matches stay on your devices.
>
> We don't knowingly collect personal information from children under 13. If you believe a child has
> used Match Tracks, write to us at the support address and we will delete what we hold.

Notes for whoever edits the page:

- Remove any text that describes guardian consent or parent-approved accounts. The settings for that
  are hidden in 1.0 (`SettingsView.showsMinorSettings`). Bring it back only when the product has a
  real route for players under 13.
- The check uses month and year, and treats someone born in this month 13 years ago as 13 (`AgeGate`),
  so a person up to about a month short of 13 passes. Say it that precisely only if the page needs to,
  and have counsel confirm the rule.
- "Sends nothing" is enforced where the app talks to the server (`DeviceRegistrar.isPermitted`, which
  answers yes only for a recorded "13 or over"), not just on screen. It covers device registration,
  uploads, team calls, subscription receipts and the live relay, and the usage statistics are never
  started. Finding a field's name and outline in Apple Maps waits for the same answer. The one thing
  that doesn't wait is the App Store: the app asks Apple for its own subscriptions and prices, which
  tells us nothing.
- The Apple Watch records once the phone has said "13 or over". A watch that has recorded before may
  also record while the question is still open (`AgeStatus.watchRecording`), so nobody misses a match
  because the phone is out of reach. "Under 13" always stops it.
- TelemetryDeck's default event fields are described from its documentation as understood on the day
  this was written (app version, system version, device model, language and region, among other
  device settings). Check them against the SDK's current documentation (version in `Package.resolved`)
  before the page goes live, and list anything wider.

## Add: Reports and blocks (teams)

> **Reporting and blocking people on a team**
>
> If you report a teammate or a note, Match Tracks sends the report to our server. It holds the team
> code, who or which note it is about, the reason you picked (offensive, spam, impersonation or
> other), anything you add in the optional note, and the registration of your device. Blocks are sent
> too, as an anonymous member number, so blocked teammates stay hidden for you. We read reports to
> keep teams safe. The person you report or block is not told it was you.

(Confirm with the backend how long reports are kept, and put the period here.)

## Change: What is stored on our server

Check the existing wording still matches. The app sends to the Match Tracks server, only when you
join or share with a team:

- the matches you share with a team: the distance you covered (from Apple Health when the workout
  has one, otherwise from GPS), your sprints and your minutes on the pitch, and your average position
  on the pitch, which is relative to the pitch and not a map coordinate. Your team's members see these,
  and the average position in the team's formation. Also the goals, cards and notes you log.
- the part of the route that is on the pitch or within 15 metres of it, only when the pitch is a field
  the app knows (one you walked or saved, or one it found and checked): no route at all otherwise,
  and nothing from the walk to and from the pitch. The route is used to map fields and isn't shown to
  your team.
- no heart rate is sent, as readings or as an average, and no effort score either. Distance is the only
  value that comes from Apple Health.
- your team memberships, display name and a device registration that proves the request comes from a
  real iPhone running Match Tracks (App Attest).
- contributed field outlines and names, if "Share fields" is on.
- reports and blocks (above).

Matches stay on your devices unless you share them with a team.

## Change: Your choices, export and deletion

> **Export and delete**
>
> In Settings, under Privacy, **Export My Data** gives you a file with everything your iPhone has
> uploaded. **Delete My Server Data** removes your matches, fields and live updates from our server and
> takes you off your teams. What is on your iPhone stays until you delete it or the app. Usage
> statistics are anonymous and can't be tied to you, so there is nothing to export or delete there.

## Change: Services we use (third parties)

Add **TelemetryDeck** (usage statistics and anonymous crash counts) to the list of processors, next to
Apple (Health, iCloud, App Store, push). Link to their policy: https://telemetrydeck.com/privacy/.
Remove any line that says the app contains no analytics.

## Change: App Store privacy details (keep in step with `PrivacyInfo.xcprivacy`)

In App Store Connect, the "App Privacy" answers should add, for the iPhone app:

| Data type | Used for | Linked to you | Used to track you |
| --- | --- | --- | --- |
| Product Interaction | Analytics | No | No |
| Crash Data | Analytics | No | No |
| Performance Data | Analytics | No | No |
| Device ID | App Functionality, Analytics | Yes | No |

Health stays on the list, for one thing: the distance of your workout, read from Apple Health, which
goes to your team with a match you share and is seen by that team's members. No heart rate, energy
or other Health reading leaves the device. Precise Location stays, for the clipped route and for field
outlines. Fitness stays, for the match figures.

Device ID is one row because Apple takes one answer per data type. It covers two things: the device
registration the Match Tracks server uses to accept team requests (App Functionality, linked to the
device's team membership), and TelemetryDeck's scrambled identifier (Analytics, not linked to a name
or account, not used for tracking). The manifest declares the same: one Device ID entry, linked, with
both purposes. Apple Watch and widget targets collect nothing of their own.
