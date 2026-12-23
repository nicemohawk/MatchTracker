import XCTest
@testable import MatchTrackerKit

/// A match goes to the team it had at kickoff. What the player changes during play, or afterwards, belongs to later matches,
/// and the app never picks another of the player's teams for a match.
final class MatchKeepsItsTeamTests: XCTestCase {
    private let long = Date(timeIntervalSince1970: 500_000)
    private let kickoff = Date(timeIntervalSince1970: 1_000_000)
    private let duringPlay = Date(timeIntervalSince1970: 1_001_800)

    /// The phone's side as `SettingsStore` keeps it: what is chosen, when it last changed, and the teams.
    private struct Phone {
        var chosen: String
        var chosenAt: Date?
        var teams: [TeamMembership]
        var aliases: [String: String] = [:]

        mutating func choose(_ code: String, at date: Date) {
            guard code != chosen else { return }
            if TeamSharing.isNewChoice(from: chosen, to: code, aliases: aliases) { chosenAt = date }
            chosen = code
        }

        /// A team list that changed: the chosen one moves when it is gone, as the settings do.
        mutating func setTeams(_ teams: [TeamMembership], at date: Date) {
            self.teams = teams
            if let code = TeamSharing.fallbackCode(chosen: chosen, among: teams.map(\.code)) { choose(code, at: date) }
        }

        func team(recorded: String?, start: Date) -> String? {
            TeamSharing.code(recorded: recorded, chosen: chosen, chosenAt: chosenAt, start: start, memberships: teams, aliases: aliases)
        }
    }

    private func team(_ code: String, joinedAt: Date? = nil) -> TeamMembership { TeamMembership(code: code, joinedAt: joinedAt ?? long) }

    private func phone(on code: String, among teams: [String]) -> Phone {
        Phone(chosen: code, chosenAt: long, teams: teams.map { team($0) })
    }

    func testSwitchingToAnotherTeamDuringTheMatchKeepsTheKickoffTeamWithTheWatchInReach() {
        // The watch heard about B in the middle of the match, but stamped the match with what it knew at kickoff.
        var phone = phone(on: "AAAAA1", among: ["AAAAA1", "BBBBB2"])
        phone.choose("BBBBB2", at: duringPlay)
        XCTAssertEqual(phone.team(recorded: "AAAAA1", start: kickoff), "AAAAA1")
        XCTAssertEqual(phone.team(recorded: "AAAAA1", start: duringPlay.addingTimeInterval(3600)), "BBBBB2", "a match that starts later goes by the choice")
    }

    func testSwitchingDuringTheMatchWithTheWatchOutOfReachGivesTheSame() {
        // The watch never heard about B: it stamped A at kickoff and kept it.
        var phone = phone(on: "AAAAA1", among: ["AAAAA1", "BBBBB2"])
        phone.choose("BBBBB2", at: duringPlay.addingTimeInterval(7200))
        XCTAssertEqual(phone.team(recorded: "AAAAA1", start: kickoff), "AAAAA1")
    }

    func testATeamJoinedDuringTheMatchDoesNotTakeIt() {
        var phone = phone(on: "AAAAA1", among: ["AAAAA1"])
        phone.setTeams([team("AAAAA1"), team("BBBBB2", joinedAt: duringPlay)], at: duringPlay)
        phone.choose("BBBBB2", at: duringPlay)
        XCTAssertEqual(phone.team(recorded: "AAAAA1", start: kickoff), "AAAAA1")
        XCTAssertNil(phone.team(recorded: "BBBBB2", start: kickoff), "even a watch that stamped B can't send it there: B was joined after kickoff")
    }

    func testLeavingTheKickoffTeamDuringTheMatchSendsItToNobody() {
        var phone = phone(on: "AAAAA1", among: ["AAAAA1", "CCCCC3"])
        phone.setTeams([team("CCCCC3")], at: duringPlay)
        XCTAssertEqual(phone.chosen, "CCCCC3", "the settings moved to the team that is left")
        XCTAssertNil(phone.team(recorded: "AAAAA1", start: kickoff), "C gets nothing: A is gone, and C was never the match's team")
    }

    func testLeavingTheOnlyTeamDuringTheMatchSendsItToNobody() {
        var phone = phone(on: "AAAAA1", among: ["AAAAA1"])
        phone.setTeams([], at: duringPlay)
        XCTAssertNil(phone.team(recorded: "AAAAA1", start: kickoff))
    }

    func testAMatchTheWatchNeverKnewTheTeamOfIsNotGivenOneAfterTheChoiceChanged() {
        var phone = phone(on: "AAAAA1", among: ["AAAAA1", "BBBBB2"])
        phone.choose("BBBBB2", at: duringPlay)
        XCTAssertNil(phone.team(recorded: nil, start: kickoff), "nil: not known, so nobody")
        XCTAssertNil(phone.team(recorded: "", start: kickoff), "empty: nobody")
    }

    func testTheServerGivingTheTeamAnotherCodeIsNotAChoice() {
        var phone = phone(on: "OLD111", among: ["OLD111"])
        phone.aliases = ["OLD111": "NEW222"]
        phone.setTeams([team("NEW222")], at: duringPlay)
        XCTAssertEqual(phone.chosenAt, long, "no new choice: older matches keep the team they were recorded for")
        XCTAssertEqual(phone.team(recorded: "OLD111", start: kickoff), "NEW222")
    }

    // MARK: A watch that still has an old team

    func testAWatchWithAnOldTeamCannotMakeAMatchGoToATeamThePlayerHasLeft() {
        // The phone is on C only and chose it long ago; the watch still stamps A, which was left.
        let phone = phone(on: "CCCCC3", among: ["CCCCC3"])
        XCTAssertEqual(phone.team(recorded: "CCCCC3", start: kickoff), "CCCCC3")
        XCTAssertEqual(phone.team(recorded: "AAAAA1", start: kickoff), "CCCCC3", "chosen before kickoff, so what the player meant")
        var neverChosen = Phone(chosen: "", chosenAt: nil, teams: [team("CCCCC3")])
        XCTAssertNil(neverChosen.team(recorded: "AAAAA1", start: kickoff), "A is not a team here: nothing is sent to it")
        neverChosen.teams = []
        XCTAssertNil(neverChosen.team(recorded: "CCCCC3", start: kickoff))
    }

    func testTheQueueDoesNotSendAMatchForATeamLeftAfterItWasQueued() async throws {
        for state in [UploadTeamState.gone, .notOnTeam] {
            StubURLProtocol.reset(statusCode: 204)
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubURLProtocol.self]
            let client = APIClient(baseURL: URL(string: "https://example.test")!, deviceID: UUID(), deviceSecret: "s", session: URLSession(configuration: config))
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("keepsteam-\(UUID().uuidString)", isDirectory: true)
            addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
            let queue = UploadQueue(directory: directory, client: client, teamState: { _ in state })
            try queue.enqueue(match: MatchPayload(uuid: UUID(), recordedAt: kickoff, events: [], fieldUUID: nil, teamCode: "AAAAA1", stats: MatchStats()))
            _ = await queue.flush()
            XCTAssertTrue(StubURLProtocol.recorder.requests.isEmpty, "\(state): nothing is sent")
        }
    }
}
