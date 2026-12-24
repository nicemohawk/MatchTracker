import XCTest
@testable import MatchTrackerKit

final class TeamFollowUpTests: XCTestCase {
    private let membership = TeamMembership(code: "AAA111", name: "Sunday League", startedHere: true, isKnownToServer: false)

    func testAskingAgainAndGettingNotFoundKeepsTheTeamAndSaysItOnce() {
        let first = AskAgainWrites.after(.notFound, membership: membership, hasNotice: false, playerName: "Sam")
        XCTAssertFalse(first.endsTeam, "the request, its matches and its uploads stay")
        XCTAssertTrue(first.recordsNotFound)
        XCTAssertNotNil(first.notice)
        let again = AskAgainWrites.after(.notFound, membership: membership, hasNotice: true, playerName: "Sam")
        XCTAssertNil(again.notice, "said once")
        XCTAssertTrue(again.recordsNotFound)
    }

    func testTheOtherAnswersToAskingAgain() {
        XCTAssertTrue(AskAgainWrites.after(.letIn, membership: membership, hasNotice: false, playerName: "Sam").letIn)
        XCTAssertTrue(AskAgainWrites.after(.declined, membership: membership, hasNotice: false, playerName: "Sam").endsTeam)
        XCTAssertEqual(AskAgainWrites.after(.stillWaiting(memberID: nil), membership: membership, hasNotice: false, playerName: "Sam"),
                       { var writes = AskAgainWrites(); writes.succeeded = true; return writes }())
    }

    func testAnEndingNamesTheTeamOnceAndTakesItOutOfTheMembershipsAndTheConfirmedTeams() {
        let ending = TeamEnding.of("AAA111", endedTeams: ["OLD999"], memberships: [membership, TeamMembership(code: "BBB222")], confirmedTeams: ["AAA111", "BBB222"])
        XCTAssertEqual(ending.endedTeams, ["OLD999", "AAA111"])
        XCTAssertEqual(ending.memberships.map(\.code), ["BBB222"])
        XCTAssertEqual(ending.confirmedTeams, ["BBB222"])
        XCTAssertEqual(TeamEnding.of("AAA111", endedTeams: ending.endedTeams, memberships: [], confirmedTeams: []).endedTeams, ["OLD999", "AAA111"], "once")
    }

    func testAChangeOfCodeWritesTheAliasFirstAndTheChosenTeamBeforeTheList() {
        let outcome = TeamCodeMigration.apply(TeamCreated(code: "KKK333", name: nil, teamCode: "KKK333", joinCode: "KKK333"),
                                              replacing: "XXX111", memberships: [TeamMembership(code: "XXX111")], teamCode: "XXX111", viewedTeam: "XXX111")
        let kinds = outcome.steps.map { step -> String in
            switch step {
            case .alias: "alias"
            case .teamCode: "teamCode"
            case .memberships: "memberships"
            case .viewedTeam: "viewedTeam"
            }
        }
        XCTAssertEqual(kinds, ["alias", "teamCode", "memberships", "viewedTeam"])
    }

    func testWhatsSavedForATeamFollowsItToItsNewCode() throws {
        let name = "TeamFollowUpTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(Data([1]), forKey: "formation.OLD")
        defaults.moveData(from: "formation.OLD", to: "formation.NEW")
        XCTAssertEqual(defaults.data(forKey: "formation.NEW"), Data([1]))
        XCTAssertNil(defaults.data(forKey: "formation.OLD"))

        defaults.set(Data([2]), forKey: "formation.OTHER")
        defaults.moveData(from: "formation.OTHER", to: "formation.NEW")
        XCTAssertEqual(defaults.data(forKey: "formation.NEW"), Data([1]), "one already saved there stays")
        XCTAssertEqual(defaults.data(forKey: "formation.OTHER"), Data([2]))
    }
}
