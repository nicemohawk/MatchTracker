# Privacy policy: paragraphs to change or add

**Draft, not reviewed by counsel.**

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
> five percent), whether the route was recorded completely, whether heart rate was recorded (not any
> reading), and whether the match had to be recovered. For teams: that a team was created, an invite was sent or its link was shared, a member
> joined, and that the team plan screen was viewed (with the size of the team and how many of them
> have recorded a match from a watch) or bought. In test builds only, the answer to a question about
> whether the watch is allowed in a match.
>
> What is not counted: your name, your team's name or code, matches, scores, places, routes, heart
> rate readings, Health data, contacts, or anything you type. Nothing in these counts says who you are.
>
> Counts are grouped under a random identifier that Match Tracks makes on your iPhone, after you have
> said you are 13 or over. It isn't derived from your device or your account, it isn't shared with
> our other apps, it isn't backed up or synced, a reinstall makes a new one, and Delete My Server Data
> stops the counting at once and deletes it, along with what TelemetryDeck's software kept on your
> iPhone (the next start makes a new one). TelemetryDeck scrambles it again before it is stored.
>
> TelemetryDeck's software also adds these to every event: the app version, build and bundle name,
> whether it is a TestFlight or App Store build, the system name and version, the device model and
> processor type, the time zone (as an offset from UTC), the language and region, the screen size, scale
> and orientation, light or dark appearance and layout direction, these accessibility settings (reduce
> motion, bold text, inverted or darker colours, reduced transparency, differentiate without colour,
> text size), the day of the week, month and year, the week, whether it is a weekend and the hour of
> the day, and how often and for how long the app has been used (number of sessions, days used, average
> session length, the date of the first session, and whether it is a new install). None of it says who
> you are. It isn't shared with advertisers and isn't used to follow you across other apps or sites.
> We don't track you.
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
> before we asked, your watch keeps recording until you answer. Nothing from those matches is sent to
> us before then. If you are 13 or over and on a team, they are then shared with your team like any
> other match.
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
- The list of fields TelemetryDeck adds to every event was taken from SDK 3.0.1's default processors
  (`Package.resolved`). Check it again if the SDK is updated. The random identifier is made by
  `AnalyticsInstallIdentifier` (a file in the app's own Application Support folder, excluded from
  backup) and passed to the SDK as its default user; the SDK's own default is derived from the vendor
  identifier, which our other apps share, and isn't used.
- The sentence below is in the future tense because routes sent by earlier test versions are
  deleted when the updated server goes live. It becomes past tense ("Routes sent by earlier test
  versions have been deleted") once the product owner confirms the clearing step has run, and the
  policy isn't published before that. After that it can become "We never receive or store your
  route." Never write that a route "never leaves your devices": it is
  saved to Apple Health, which can sync through the player's iCloud, and backups hold the app's data.

## Add: Reports and blocks (teams)

> **Reporting and blocking people on a team**
>
> If you report a teammate or a note, Match Tracks sends the report to our server. It holds the team
> code, who or which note it is about, the reason you picked (offensive, spam, impersonation or
> other), anything you add in the optional note, and the registration of your device. Blocks are sent
> too, as an anonymous member number, so blocked teammates stay hidden for you. We read reports to
> keep teams safe. The person you report or block is not told it was you.

(Confirm with the backend how long reports are kept, and put the period here.)

## Add: Location (new section)

> **Location**
>
> If you allow it, the app on your Apple Watch uses your location to recognize the field you start on,
> to record your route while you play or referee, to notice when you come off, go back on or leave the
> pitch, and to trace a field when you walk its edge. For a match, it starts when you open the start
> screen, so that GPS is ready at kickoff, and stops if you leave the app before you start. Once a match
> or a walk has started, it carries on with your wrist down until the match or the walk ends in the app.
> Indoor matches have no route. Your watch may also suggest starting a match when you are at one of your
> fields. To do that, the app gives your watch's system the location of up to ten of your fields.
>
> The app on your iPhone uses your location to show where you are on the Fields map. If you turn on
> Share fields, the app sends our server the outlines of your fields, including ones it worked out from
> where you played. It also looks for fields near you when you open that map, and sends the outlines of
> those. It doesn't send the position of your iPhone to our server, but the fields it finds near you
> show roughly where you were, and when. If you turn Share fields off, the app stops sending outlines,
> apart from any already on their way. The ones already shared stay on our server. What we receive about
> your matches is listed below.
>
> Maps, satellite pictures and field names come from Apple Maps. To get them, your iPhone tells Apple
> which area to show or look up: the part of the map you are looking at, the area around a field or a
> match, or, with Share fields on, the area around you. Your route itself isn't sent to Apple Maps.
>
> Location is optional. Without it, or with Precise Location turned off, matches are recorded without a
> route, a heat map or sprints. You can turn it off at any time in the Settings app.

## Change: What is stored on our server

Check the existing wording still matches. The app sends to the Match Tracks server, only when you
join or share with a team, or turn on Share fields:

- the matches you share with a team: the distance you covered (from Apple Health when the workout
  has one, otherwise from GPS), your sprints and your minutes on the pitch, and, when the app has
  recognised the pitch, your average position on it, which is relative to the pitch and not a map
  coordinate (a match without GPS, or played indoors, sends none). Your team's members see these, and
  the average position in the team's formation. Also the match's start time, its sport and the field
  it was played on (a number, not a name; if that field's outline has been shared with us, the number
  shows where you played), and every event of the match: the goals, cards, flags and
  notes you log, and the substitutions, half time, start and end that the app detects.
- The app doesn't send your route to our server. Routes sent by earlier test versions will be
  deleted when our updated server goes live. The only location the app sends is the outline of a pitch, and only if you turn on Share fields.
  A field you walked, saved or adjusted counts. Pitches the app finds near you in satellite images count too. Field names are not sent.
- While you play for a team, the app also sends our server the match clock, the score, your distance,
  whether you're on the pitch, and the match's events as they happen: the ones you log and the ones the
  app detects. Your team's members see them if your team has Team.
- no heart rate is sent, as readings or as an average, and no effort score either. Distance is the only
  value that comes from Apple Health.
- your team memberships, display name and a device registration that proves the request comes from a
  real iPhone running Match Tracks (App Attest). Every request carries a device number.
- team comments and coach notes you write (with your display name), team names, requests to join a
  team, and the signed purchase record Apple gives for a team subscription.
- the outline of a field, if "Share fields" is on.
- reports and blocks (above).
- Our server keeps the time your iPhone last contacted it, at most once an hour, so that support can
  help if someone asks to take over a team.
- When someone leaves a team, we keep their member number, device and team for 90 days so that blocks
  keep working. When someone deletes their data, we keep only a random number for 90 days, with
  nothing that says who it was.

Matches aren't sent to our server unless you share them with a team.

> **Health, iCloud and backups**
>
> Match Tracks saves your route to Apple Health on your devices, with the workout. It follows your own
> iCloud and backup settings, which Apple manages. Heart rate is saved with the workout in the same way.

## Change: Your choices, export and deletion

> **Export and delete**
>
> In Settings, under Privacy, **Export My Data** gives you a file with every match on your iPhone (score, events and notes) and what our server holds about it. The file leaves out team codes, other people’s names and ids that our server holds, map locations, heart rate and purchase records. Write to us if you want your own map locations, heart rate or purchase records. What you or your coach typed is kept as it is. **Delete My Server Data** removes your matches, fields and live updates from our server and
> takes you off your teams. We delete your data from our live systems right away. Copies may remain in
> backups for a limited time; we are confirming how long and will state it here. What is on your iPhone
> stays until you delete it or the app. Usage statistics are anonymous and can't be tied to you, so
> there is nothing to export or delete there.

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
| Other Usage Data | App Functionality | Yes | No |

Health stays on the list, for one thing: the distance of your workout, read from Apple Health, which
goes to your team with a match you share and is seen by that team's members. No heart rate, energy
or other Health reading leaves the device. Precise Location stays, for field outlines (the route is not sent). Fitness stays, for the match figures.

Device ID is one row because Apple takes one answer per data type. It covers two things: the device
registration the Match Tracks server uses to accept team requests (App Functionality, linked to the
device's team membership), and the random identifier the usage counts are grouped under (Analytics).
The manifest declares the same: one Device ID entry, linked, with both purposes. Apple takes one
"linked" answer per data type, and the registration use is linked, so the answer for Device ID is Yes
even though the analytics identifier is random, made on the install, and is never combined with the
registration device number on our side. Product Interaction, Crash Data and Performance Data stay
unlinked: they carry only that random identifier. Other Usage Data (App Functionality, linked) is the
time of a device's last request. Apple Watch and widget targets collect nothing of their own.
