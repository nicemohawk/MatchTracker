import XCTest
@testable import MatchTrackerKit

final class TeamSharingTests: XCTestCase {
    private let kickoff = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private var before: Date { kickoff.addingTimeInterval(-3600) }
    private var after: Date { kickoff.addingTimeInterval(3600) }

    private func code(_ recorded: String?, _ chosen: String, at chosenAt: Date?) -> String? {
        TeamSharing.code(recorded: recorded, chosen: chosen, chosenAt: chosenAt, start: kickoff)
    }

    func testNobodyStaysNobodyWhenATeamIsChosenAfterwards() {
        XCTAssertNil(code("", "A", at: after))
        XCTAssertNil(code(nil, "A", at: after))
    }

    func testNobodyOnThePhoneBeatsAWatchThatHadNotHeard() {
        XCTAssertNil(code("A", "", at: before))
    }

    func testATeamChosenBeforeKickoffBeatsAWatchThatHadNotHeard() {
        XCTAssertEqual(code("", "B", at: before), "B")
        XCTAssertEqual(code("A", "B", at: before), "B")
    }

    func testTheTeamAtTheTimeStandsWhenItsChangedAfterwards() {
        XCTAssertEqual(code("A", "B", at: after), "A")
        XCTAssertEqual(code("A", "", at: after), "A")
    }

    func testChoicesMadeBeforeTheyWereDated() {
        XCTAssertEqual(code("A", "B", at: nil), "A")
        XCTAssertEqual(code(nil, "B", at: nil), "B")
        XCTAssertNil(code("", "B", at: nil))
    }

    func testAHandTypedCodeMakesAnInviteWithoutALink() {
        let invite = TeamInvite(code: "TIGERS FC", name: "Tigers")
        XCTAssertNil(invite.link)
        XCTAssertTrue(invite.message.contains("TIGERS FC"))
        XCTAssertNotNil(TeamInvite(code: "K7QM2P", name: "Tigers").link)
    }

    func testTheServerGivingTheChosenTeamAnotherKeyIsNotANewChoice() {
        XCTAssertFalse(TeamSharing.isNewChoice(from: "OLD111", to: "NEW222", aliases: ["OLD111": "NEW222"]), "the choice date stays")
        XCTAssertFalse(TeamSharing.isNewChoice(from: "A", to: "A", aliases: [:]))
        XCTAssertTrue(TeamSharing.isNewChoice(from: "A", to: "B", aliases: [:]))
        XCTAssertTrue(TeamSharing.isNewChoice(from: "A", to: "", aliases: ["A": "B"]), "to nobody is a choice")
    }
}

/// The settings' two setters, driven by the order the Kit gives, over the store the settings use.
final class ChosenTeamRekeyTests: XCTestCase {
    private struct Settings {
        let store: TeamCodeStore
        var aliases: [String: String] = [:]

        init(teamCode: String, memberships: [TeamMembership]) {
            let defaults = UserDefaults(suiteName: "ChosenTeamRekeyTests-\(UUID())")!
            defaults.set(teamCode, forKey: "teamCode")
            store = TeamCodeStore(defaults: defaults, codeKey: "teamCode", chosenAtKey: "teamChosenAt") { _ in }
            self.memberships = memberships
        }

        var teamCode: String { store.code }
        var choices: Int { store.choices.count }
        var memberships: [TeamMembership] = []

        mutating func setMemberships(_ new: [TeamMembership]) {
            memberships = new
            store.followMemberships(new.map(\.code), aliases: aliases)
        }
        mutating func apply(_ steps: [TeamCodeMigration.Outcome.Step]) {
            for step in steps {
                switch step {
                case .alias(let old, let new): aliases[old] = new
                case .teamCode(let code): store.store(code, aliases: aliases)
                case .memberships(let new): setMemberships(new)
                case .viewedTeam: break
                }
            }
        }
    }

    func testAKeyForTheChosenTeamIsNeverANewChoiceWhereverItStandsInTheList() {
        for chosenIsSecond in [false, true] {
            let others = TeamMembership(code: "BBB222"), chosen = TeamMembership(code: "XXX111")
            let list = chosenIsSecond ? [others, chosen] : [chosen, others]
            let outcome = TeamCodeMigration.apply(TeamCreated(code: "KKK333", name: nil, teamCode: "KKK333", joinCode: "KKK333"),
                                                  replacing: "XXX111", memberships: list, teamCode: "XXX111", viewedTeam: "XXX111")
            var settings = Settings(teamCode: "XXX111", memberships: list)
            settings.apply(outcome.steps)
            XCTAssertEqual(settings.teamCode, "KKK333")
            XCTAssertEqual(settings.choices, 0, "chosen team \(chosenIsSecond ? "second" : "first"): the date of the choice stays")
            XCTAssertEqual(settings.memberships.map(\.code).sorted(), ["BBB222", "KKK333"])
        }
    }

    func testTheOldOrderCountedTwoChoicesWhenTheChosenTeamWasSecond() {
        let list = [TeamMembership(code: "BBB222"), TeamMembership(code: "XXX111")]
        let outcome = TeamCodeMigration.apply(TeamCreated(code: "KKK333", name: nil, teamCode: "KKK333", joinCode: "KKK333"),
                                              replacing: "XXX111", memberships: list, teamCode: "XXX111", viewedTeam: "XXX111")
        var settings = Settings(teamCode: "XXX111", memberships: list)
        settings.aliases = outcome.aliases
        settings.setMemberships(outcome.memberships)      // memberships first, as before
        settings.store.store(outcome.teamCode, aliases: settings.aliases)
        XCTAssertEqual(settings.choices, 2)
    }
}
