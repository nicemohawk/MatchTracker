import XCTest
@testable import MatchTrackerKit

final class TeamMinutesTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_790_000_000)

    private func events(_ player: String, day: Double = 0, _ timeline: [(MatchEventKind, Double)]) -> [TeamEvent] {
        let match = UUID()
        return timeline.map { kind, minute in
            TeamEvent(playerName: player, matchUUID: match, kindRawValue: kind.rawValue,
                      date: base.addingTimeInterval(day * 86_400 + minute * 60))
        }
    }

    func testBenchAndHalfTimeComeOff() {
        let match = TeamMinutes.matches(from:
            events("Maya", [(.matchStart, 0), (.periodEnd, 45), (.periodStart, 60), (.matchEnd, 105)])
            + events("Sam", [(.matchStart, 2), (.subOut, 32), (.subIn, 62), (.matchEnd, 102)])
            + events("Ana", [(.matchStart, 0), (.subIn, 70), (.matchEnd, 100)])
            + events("Lou", [(.matchStart, 0), (.subOut, 40), (.periodEnd, 45), (.periodStart, 60), (.matchEnd, 105)])
        ).first
        XCTAssertEqual(match?.minutesByPlayer, ["Maya": 90, "Sam": 70, "Ana": 30, "Lou": 40])
    }

    func testAutomaticBenchStintAroundHalfTime() {
        let match = TeamMinutes.matches(from: events("Maya", [
            (.matchStart, 0), (.subOut, 45), (.periodEnd, 45), (.periodStart, 60), (.subIn, 60), (.matchEnd, 105)
        ])).first
        XCTAssertEqual(match?.minutesByPlayer["Maya"], 90)
        XCTAssertEqual(match?.lengthMinutes, 90)
    }

    func testKickoffsCloseTogetherAreOneMatch() {
        let matches = TeamMinutes.matches(from:
            events("Maya", [(.matchStart, 0), (.matchEnd, 90)])
            + events("Sam", [(.matchStart, 4), (.matchEnd, 92)])
            + events("Maya", day: 7, [(.matchStart, 0), (.matchEnd, 90)]))
        XCTAssertEqual(matches.map(\.minutesByPlayer.count), [1, 2])
    }

    func testGoalsGoWithTheMatch() {
        let match = TeamMinutes.matches(from:
            events("Maya", [(.matchStart, 0), (.goalMine, 10), (.goalMine, 80), (.matchEnd, 90)])
            + events("Sam", [(.matchStart, 0), (.goalForUs, 10), (.matchEnd, 90)])).first
        XCTAssertEqual(match?.goalsByPlayer, ["Maya": 2])
    }

    func testForgottenAndSingleEventRecordingsAreLeftOut() {
        XCTAssertTrue(TeamMinutes.matches(from: events("Maya", [(.matchStart, 0), (.matchEnd, 600)])
            + events("Sam", [(.goalMine, 10)])).isEmpty)
    }

    func testLoadInWords() {
        let matches = (0..<5).map { index in
            TeamMatchMinutes(kickoff: base.addingTimeInterval(Double(-index) * 86_400), lengthMinutes: 90,
                             minutesByPlayer: index == 0 ? ["Maya": 90, "Sam": 45, "Ana": 20] : ["Maya": 88, "Sam": 45])
        }
        XCTAssertEqual(RecentLoad(player: "Maya", matches: matches).summary, "Nearly every minute")
        XCTAssertEqual(RecentLoad(player: "Sam", matches: matches).summary, "Regular minutes")
        XCTAssertEqual(RecentLoad(player: "Ana", matches: matches).summary, "Only one match lately")
        XCTAssertEqual(RecentLoad(player: "Lou", matches: matches).summary, "Nothing recorded lately")
        XCTAssertEqual(RecentLoad(player: "Ana", matches: matches).perMatch, [nil, nil, nil, nil, 20])
        XCTAssertEqual(RecentLoad(player: "Ana", matches: []).summary, "No recent matches")
    }

    func testInviteRoundTrips() {
        let invite = TeamInvite(code: "K7QM2P", name: "Red Dragons")
        XCTAssertEqual(TeamInvite(pasted: invite.message), invite)
        let unnamed = TeamInvite(code: "ABC123", name: nil)
        XCTAssertEqual(TeamInvite(pasted: unnamed.message), unnamed)
        let full = TeamInvite(code: "K7QM2P", name: "Sam & Co: FC", captain: "Sam R.")
        XCTAssertEqual(TeamInvite(pasted: full.message), full)
        XCTAssertEqual(TeamInvite(pasted: full.link!.absoluteString), full)
        XCTAssertEqual(MatchTrackerLink(full.link!), .join(full))
        XCTAssertEqual(TeamInvite(pasted: "Join Red Dragons on MatchTracker. In the Team tab, choose Join a Team and paste this message.\nTeam code: K7QM2P"),
                       TeamInvite(code: "K7QM2P", name: "Red Dragons"), "Invites sent by earlier versions")
        XCTAssertEqual(TeamInvite(pasted: "Join Red Dragons on Match Tracks.\nTeam code: K7QM2P"),
                       TeamInvite(code: "K7QM2P", name: "Red Dragons"), "Invites sent by this version, without their link")
        XCTAssertEqual(TeamInvite(pasted: "Join Kings on Match Tracks on MatchTracker.\nTeam code: K7QM2P")?.name, "Kings on Match Tracks")
        XCTAssertTrue(invite.message.hasPrefix("Join Red Dragons on Match Tracks."))
        XCTAssertNil(TeamInvite(link: URL(string: "matchtracker-join://x?team=Too%20Short")!))
        XCTAssertNil(TeamInvite(link: URL(string: "https://K7QM2P")!))
        XCTAssertEqual(TeamInvite(link: URL(string: "matchtracker-join://K7QM2P?team=A%0AB&captain=")!),
                       TeamInvite(code: "K7QM2P", name: "A B"))
        // The server finds a code in either case, and a legacy code only as it was minted, so nothing is upper-cased here.
        XCTAssertEqual(TeamInvite(pasted: " u14-red \n"), TeamInvite(code: "u14-red", name: nil))
        XCTAssertEqual(TeamInvite(pasted: "Team code: Tigers1").map(\.code), "Tigers1")
        XCTAssertEqual(TeamInvite(link: URL(string: "matchtracker-join://k7qm2p?team=" + String(repeating: "A", count: 200))!)?.name?.count, 60,
                       "A link's names are capped")
        XCTAssertEqual(TeamInvite(link: URL(string: "matchtracker-join://k7qm2p?team=Red%E2%80%AE%00Dragons&captain=%E2%80%8B")!),
                       TeamInvite(code: "k7qm2p", name: "Red Dragons"),
                       "Direction overrides and zero-width characters are dropped, and control characters become spaces")
        XCTAssertEqual(TeamInvite(pasted: "Join " + String(repeating: "B", count: 200) + " on MatchTracker.\nTeam code: K7QM2P")?.name?.count, 60,
                       "A pasted message's team name is capped as well")
        XCTAssertNil(TeamInvite(pasted: "hello there"))
        XCTAssertNil(TeamInvite(pasted: ""))
        XCTAssertNotNil(TeamInvite(pasted: TeamInvite.newCode()))
    }

    func testFormationNameFromDepths() {
        XCTAssertEqual(FormationShape.name(depths: FormationShape.startingPoints.map(\.x)), "4-3-3")
        XCTAssertNil(FormationShape.name(depths: [0.1, 0.2, 0.3]))
    }

    func testRolesInWords() {
        XCTAssertEqual(FormationShape.role(x: 0.06, y: 0.5), "Goalkeeper")
        XCTAssertEqual(FormationShape.role(x: 0.25, y: 0.1), "Left back")
        XCTAssertEqual(FormationShape.role(x: 0.5, y: 0.5), "Central midfielder")
        XCTAssertEqual(FormationShape.role(x: 0.8, y: 0.5), "Striker")
    }
}
