import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import MatchTrackerKit

/// A leave an earlier build recorded is not sent until the server's own list agrees.
final class EarlierBuildLeavesTests: XCTestCase {
    private let deviceID = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!

    private func client() -> APIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RoutedURLProtocol.self]
        return APIClient(baseURL: URL(string: "https://example.test")!, deviceID: deviceID, deviceSecret: "s",
                         session: URLSession(configuration: config))
    }

    private func teamsList(_ rows: String) {
        RoutedURLProtocol.reset { request, _ in
            request.httpMethod == "GET" ? .init(status: 200, body: #"{"teams":[\#(rows)]}"#) : .init(status: 204, body: "")
        }
    }

    private func deletes() -> [String] {
        RoutedURLProtocol.requests.filter { $0.request.httpMethod == "DELETE" }.map { $0.request.url?.path ?? "" }
    }

    private let activeRow = #"{"team_code":"KEY111","join_code":"JOIN22","team_name":"Reds","status":"active","requested_at":"2026-01-05T10:00:00Z"}"#

    func testWithTheListUnreadableNothingIsSentNotEvenAfterARelaunch() async {
        RoutedURLProtocol.reset { _, _ in .failing(.timedOut) }
        let state = LeaveState(leftTeams: ["KEY111"], fromEarlierBuild: ["KEY111"])
        for _ in 0..<3 {
            let result = await LeaveSync.run(state, client: client())
            XCTAssertEqual(result, LeaveSyncResult())
        }
        XCTAssertTrue(deletes().isEmpty)
    }

    func testATeamTheServerStillListsAsActiveIsAQuestionAndNothingIsSentUntilAnswered() async {
        teamsList(activeRow)
        let state = LeaveState(leftTeams: ["JOIN22"], fromEarlierBuild: ["JOIN22"])
        let first = await LeaveSync.run(state, client: client())
        XCTAssertEqual(first.questions.map(\.row.teamCode), ["KEY111"], "found by the join code it was left under")
        XCTAssertEqual(first.questions.first?.leftAs, "JOIN22")
        XCTAssertTrue(first.finished.isEmpty)

        // Unanswered, and the app launches again: the same question, still nothing sent.
        let second = await LeaveSync.run(state, client: client())
        XCTAssertEqual(second.questions, first.questions)
        XCTAssertTrue(deletes().isEmpty)
    }

    func testATeamTheServerDoesNotListIsDroppedQuietlyAndOneAskingToJoinIsNotLeft() async {
        teamsList(#"{"team_code":"OTHER9","status":"active"},{"team_code":"WAIT77","status":"pending"}"#)
        let state = LeaveState(leftTeams: ["GONE11", "WAIT77"], fromEarlierBuild: ["GONE11", "WAIT77"])
        let result = await LeaveSync.run(state, client: client())
        XCTAssertEqual(Set(result.finished), ["GONE11", "WAIT77"])
        XCTAssertTrue(result.questions.isEmpty)
        XCTAssertTrue(deletes().isEmpty)
    }

    func testLeavingIsTheOnlyAnswerThatSendsALeaveAndItGoesUnderTheTeamsKey() async {
        teamsList(activeRow)
        let state = LeaveState(leftTeams: ["JOIN22"], fromEarlierBuild: ["JOIN22"])
        let question = await LeaveSync.run(state, client: client()).questions[0]

        let answered = state.answering(question, stay: false)
        let result = await LeaveSync.run(answered, client: client())

        XCTAssertEqual(deletes(), ["/devices/\(deviceID.uuidString)/teams/KEY111"])
        XCTAssertEqual(result.finished, ["KEY111"])
        XCTAssertTrue(result.questions.isEmpty)
    }

    func testStayingSendsNothingAndForgetsTheLeave() async {
        teamsList(activeRow)
        let state = LeaveState(leftTeams: ["JOIN22", "NEW333"], fromEarlierBuild: ["JOIN22"])
        let question = await LeaveSync.run(state, client: client()).questions[0]
        let stayed = state.answering(question, stay: true)
        XCTAssertEqual(stayed.leftTeams, ["NEW333"])
        XCTAssertTrue(stayed.fromEarlierBuild.isEmpty)
        XCTAssertEqual(deletes(), ["/devices/\(deviceID.uuidString)/teams/NEW333"], "only this build's own leave went")
    }

    func testALeaveFromThisBuildGoesAtOnceWithoutAskingTheList() async {
        teamsList(activeRow)
        let result = await LeaveSync.run(LeaveState(leftTeams: ["MINE88"]), client: client())
        XCTAssertEqual(result.finished, ["MINE88"])
        XCTAssertEqual(RoutedURLProtocol.requests.map(\.request.httpMethod), ["DELETE"])
    }

    func testAnUnreachableServerKeepsAThisBuildLeaveForNextTime() async {
        RoutedURLProtocol.reset { _, _ in .failing(.notConnectedToInternet) }
        let result = await LeaveSync.run(LeaveState(leftTeams: ["MINE88"]), client: client())
        XCTAssertTrue(result.finished.isEmpty)
    }

    func testStayingPutsTheTeamBackUnderTheServersCodesWithItsOwnJoinDate() throws {
        let row = DeviceTeam(teamCode: "KEY111", joinCode: "JOIN22", teamName: "Reds", status: .active,
                             requestedAt: Date(timeIntervalSince1970: 1_000))
        let restored = StillOnTeam.membership(from: row, existing: nil)
        XCTAssertEqual(restored.code, "KEY111")
        XCTAssertEqual(restored.joinCode, "JOIN22")
        XCTAssertEqual(restored.joinedAt, Date(timeIntervalSince1970: 1_000))
        XCTAssertEqual(restored.status, .active)
        XCTAssertEqual(restored.isKnownToServer, true)

        let undated = StillOnTeam.membership(from: DeviceTeam(teamCode: "KEY111", status: .active), existing: nil)
        XCTAssertNil(undated.joinedAt, "no date that could leave a match out")

        let kept = StillOnTeam.membership(from: row, existing: TeamMembership(code: "KEY111", captainName: "Sam", joinedAt: Date(timeIntervalSince1970: 500)))
        XCTAssertEqual(kept.captainName, "Sam")
        XCTAssertEqual(kept.joinedAt, Date(timeIntervalSince1970: 500), "the earlier date stays")
    }
}

final class TeamMatchRequeueTests: XCTestCase {
    private let row = DeviceTeam(teamCode: "KEY111", joinCode: "JOIN22", teamName: "Reds", status: .active)
    private func id(_ n: Int) -> UUID { UUID(uuidString: "00000000-0000-0000-0000-00000000000\(n)")! }

    func testOnlyMatchesRecordedForThatTeamAreSentAgainWhateverCodeTheyCarry() {
        let matches: [(id: UUID, recordedTeamCode: String?)] = [
            (id(1), "KEY111"), (id(2), "JOIN22"), (id(3), "join22"), (id(4), "OLDCODE"),
            (id(5), "OTHER9"), (id(6), nil), (id(7), ""),
        ]
        let result = TeamMatchRequeue.matchesToSendAgain(matches, team: row, leftAs: "JOIN22", aliases: ["OLDCODE": "KEY111"])
        XCTAssertEqual(Set(result), [id(1), id(2), id(3), id(4)], "the key, the invite code (any case), and a code held under before")
    }

    func testAMatchRecordedForAnotherTeamIsNeverTouchedEvenIfThatTeamIsAliased() {
        let result = TeamMatchRequeue.matchesToSendAgain([(id(1), "OTHER9")], team: row, leftAs: "KEY111", aliases: ["OTHER9": "ELSE55"])
        XCTAssertTrue(result.isEmpty)
    }

    func testAQuestionAnsweredWhileTheListWasOnItsWayIsNotAskedAgain() {
        let row = DeviceTeam(teamCode: "KEY111", joinCode: "JOIN22", teamName: "Reds", status: .active)
        let question = StillOnTeamQuestion(leftAs: "JOIN22", row: row)
        let waiting = LeaveState(leftTeams: ["JOIN22"], fromEarlierBuild: ["JOIN22"])
        XCTAssertTrue(question.isUnanswered(in: waiting))
        XCTAssertFalse(question.isUnanswered(in: waiting.answering(question, stay: true)))
        XCTAssertFalse(question.isUnanswered(in: waiting.answering(question, stay: false)))
    }
}
