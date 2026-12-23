# Export My Data: file format

Settings → Privacy → **Export My Data** makes one JSON file, `Match Tracks data YYYY-MM-DD.json`. It holds every match on the iPhone with what the player entered, and, when it can be asked, what our server has. It is the player's own copy to keep. Match Tracks can't read it back in yet; a later version will.

The code is `MatchTrackerKit/Sources/MatchTrackerKit/MatchExport.swift` (the file) and `MatchExportServer.swift` (the server's part). The file has its own types with fixed keys, so changing how the app stores a match never changes this format.

## Rules for readers
- **Ignore keys you don't know.** Later versions add keys without changing `version`. `version` rises only when a key changes meaning or goes away.
- **Ignore enum values you don't know** (`kind`, `format`, `source`, `role`, `side`, `outcome`). They are plain strings.
- A key that is absent means "not set", which is not the same as zero or false.
- Dates are ISO 8601 in UTC with fractional seconds, such as `2026-12-22T18:30:00.250Z`. IDs are upper-case UUID strings. Keys are sorted and the file is pretty printed.

## What is left out
The file leaves out team codes, other people's names and ids that our server holds, map locations, heart rate and purchase records. Players can write to us for their own map locations, heart rate or purchase records. What the player or their coach typed (opponent, notes, event notes, coach labels) is kept as it is.

In `server`, these are taken out wherever they are nested: team codes, device ids, the player's own member id, other people's names and ids (including the names of people the player blocked), the whole list of purchases (`entitlements`) and any transaction id or token, routes and other coordinates, field outlines, and heart rate and effort. The player's own average position on the pitch (`mean_x`, `mean_y`, 0 to 1) is kept. `serverLeftOut` says which kinds the server held.

Not in `matches`: the GPS track and device headings, heart rate and energy, motion and reliability numbers. The route and heart rate are in Apple Health, except for a match the watch had to recover without its workout: those are only in the app.

## Top level
| Key | Type | Meaning |
|---|---|---|
| `format` | string | Always `"match-tracks-export"`. |
| `version` | integer | `1`. |
| `exportedAt` | date | When the file was made. |
| `appVersion` | string | The app version that made it. |
| `matches` | array of match | Newest first. Every match in the list, including ones with no saved record, and every other readable record on the iPhone that the player hasn't deleted (such as a duplicate workout the list leaves out, or a record that arrived while the file was made). |
| `unreadableMatches` | integer | Match files on the iPhone, and files waiting from the watch, that couldn't be read or saved. They are not in `matches` (but see `recordUnreadable`), and are still on the iPhone. |
| `server` | any JSON | What our server sent, nested (not a string), without what `serverLeftOut` names. The player's blocks are replaced by `blockCount`, a number. Absent when `serverMissing` is present. |
| `serverLeftOut` | array of `{kind, held}` | One entry per kind taken out of `server`, always all of them, in this order: Team codes; Device and member ids; Other people's names and ids; Routes and field outlines from earlier versions; Heart rate and effort from earlier versions; Purchase records; Other internal details. `held` is `true` when the server held a non-empty value of that kind (an empty list, empty object or null doesn't count). Present with `server`. |
| `serverMissing` | string | Why `server` isn't there, in plain English: no connection or too slow; Match Tracks isn't allowed to contact the server from this iPhone now; we couldn't confirm this iPhone's registration; a deletion is waiting, or couldn't be confirmed; earlier data can't be reached; the server couldn't be asked; the answer wasn't readable. It says nothing about what the server holds. The rest of the file is complete without it. |

## Match
| Key | Type | Meaning |
|---|---|---|
| `id` | UUID | The match's id (its Health workout's id when there is one). |
| `start` | date | When the recording began. |
| `end` | date, optional | When it ended. |
| `format` | string | `match`, `smallSided` or `indoor`. |
| `fieldID` | UUID, optional | The field it was played on. |
| `fieldName` | string, optional | That field's name on this iPhone. |
| `distanceMeters` | number, optional | Distance, when known. Absent, not 0, when nothing measured it. |
| `durationSeconds` | number, optional | Time played, as the match list shows it (after any trim). |
| `isOurs` | boolean | Recorded with Match Tracks, not another app's workout. |
| `record` | object, optional | What the iPhone saved for the match. Absent when only a workout is known, or when the record couldn't be read (`recordUnreadable`). |
| `recordUnreadable` | boolean, optional | `true` when the match's record is on the iPhone but couldn't be read, so `record` is missing though something was saved. Absent otherwise. |

## Record
| Key | Type | Meaning |
|---|---|---|
| `events` | array of event | Everything logged or detected. |
| `finalScore` | score, optional | The result as the player gave it. |
| `keepsScore` | boolean, optional | `false` when nobody was counting: goals are the player's own and there is no result. |
| `myGoals`, `myAssists` | integer, optional | The player's own, when not every one was logged. |
| `games` | array of game, optional | The games of a session that held several, as the player settled them. |
| `opponent`, `notes` | string, optional | What the player typed. |
| `trimmedStart`, `trimmedEnd` | date, optional | Where the match really started and ended within the recording. |
| `trimmedAutomatically` | boolean, optional | The trim was the app's doing. |
| `keepsWholeRecording` | boolean, optional | The player asked for all of it, so nothing is trimmed again. |
| `reportedPositions` | array of position, optional | Positions the player says they played. An empty array means "set to none"; absent means never set. |
| `flipsAttack` | boolean, optional | Which way the team attacked in the first half, when the player said. |
| `rejectedSubOuts` | integer, optional | Automatic substitutions the player said were wrong. |
| `reviewedAt` | date, optional | When the player last said how it went. |
| `startedOnPhone` | boolean, optional | The iPhone made the record for a workout whose record hadn't come from the watch. |
| `detectionVersion` | integer, optional | Which version of the automatic detection last ran. |
| `originalID` | UUID, optional | The id the watch sent the record under, when the iPhone moved it to its workout's id. |
| `sportID` | string, optional | Absent means soccer. |

## Event
| Key | Type | Meaning |
|---|---|---|
| `id` | UUID | |
| `kind` | string | `matchStart`, `matchEnd`, `periodStart`, `periodEnd`, `subIn`, `subOut`, `goalFor` (a goal for us), `goalAgainst`, `goalMine` (the player scored), `assist`, `flag`, `yellowCard`, `redCard`, `foul`, `turnover`, `timeout`. |
| `date` | date | |
| `source` | string | `manual` (the player logged it) or `automatic` (the app inferred it). |
| `note` | string, optional | |

## Score, game, position
- **score**: `us`, `them` (integers) and `mine` (how many of `us` the player scored).
- **game**: `id`, `start`, `end`, optional `score`, and optional `outcome` (`won`, `drawn`, `lost`) for when only that is remembered.
- **position**: `role` (`goalkeeper`, `defender`, `midfielder`, `forward`) and optional `side` (`left`, `center`, `right`).
