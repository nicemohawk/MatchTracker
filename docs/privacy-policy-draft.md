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
> the subscription screens were viewed, and that a trial or purchase started. For teams: that a team
> was created, an invite was sent, a member joined, and that the team plan screen was viewed or
> bought.
>
> What is not counted: your name, your team's name or code, matches, scores, places, routes, heart
> rate, Health data, contacts, or anything you type. Nothing in these counts says who you are.
>
> Each event carries the app and system version and a randomly derived identifier that TelemetryDeck
> creates on the device and then scrambles before it is stored. It can't be used to look you up, it
> isn't shared with advertisers, and it isn't used to follow you across other apps or sites. We don't
> track you.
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
> Match Tracks is for people 13 and over. The first time you open the app it asks for your birth year.
> The app uses the year only to work out whether you are 13 or over, then discards it. It saves a
> single yes or no. It does not save your birth year, and it does not send your birth year to us or to
> anyone else. If the answer is that you are under 13, the app stops and nothing is recorded or sent.
> The app on the Apple Watch stops recording too.
>
> We don't knowingly collect personal information from children under 13. If you believe a child has
> used Match Tracks, write to us at the support address and we will delete what we hold.

Notes for whoever edits the page:

- Remove any text that describes guardian consent or parent-approved accounts. The settings for that
  are hidden in 1.0 (`SettingsView.showsMinorSettings`). Bring it back only when the product has a
  real route for players under 13.
- The year-only check treats someone born 13 calendar years ago as 13 (`AgeGate`). Say "born in the
  year 13 years ago or earlier" only if the page needs that precision.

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

- the matches you share with a team, with their route, average heart rate and effort. The route is
  also used to map fields. These aren't shown to your team.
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

TelemetryDeck's hashed identifier is created on the device and isn't linked to a name or account. If
Apple's review asks about it, answer that it is a Device ID used only for analytics, not linked and
not used for tracking. Apple Watch and widget targets collect nothing of their own.
