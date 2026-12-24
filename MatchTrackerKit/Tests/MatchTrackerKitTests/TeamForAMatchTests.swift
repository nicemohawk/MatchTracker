import XCTest
@testable import MatchTrackerKit

/// Which team a match goes to, and what the upload queue does with a match whose team can't have it yet.
final class TeamForAMatchTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000_000)
    private let before = Date(timeIntervalSince1970: 900_000)
    private let after = Date(timeIntervalSince1970: 1_100_000)

    private func team(_ code: String, joinedAt: Date? = nil, status: MembershipStatus = .active) -> TeamMembership {
        TeamMembership(code: code, joinedAt: joinedAt, status: status)
    }

    private func code(recorded: String? = nil, chosen: String = "", chosenAt: Date? = nil,
                      memberships: [TeamMembership], aliases: [String: String] = [:],
                      isMissingEvents: Bool = false) -> String? {
        TeamSharing.code(recorded: recorded, chosen: chosen, chosenAt: chosenAt, start: start, memberships: memberships, aliases: aliases,
                         isMissingEvents: isMissingEvents)
    }

    /// Sending by itself, again by hand and Upload All ask `code`; a refresh and joining a team have a list before it.
    func testAMatchMissingEventsGoesToNobody() {
        XCTAssertNil(code(chosen: "BLUES1", chosenAt: before, memberships: [team("BLUES1")], isMissingEvents: true))
        XCTAssertNil(code(recorded: "BLUES1", chosen: "BLUES1", memberships: [team("BLUES1")], isMissingEvents: true))
        XCTAssertNil(code(recorded: "BLUES1", chosen: "REDS22", chosenAt: after, memberships: [team("BLUES1"), team("REDS22")], isMissingEvents: true), "after a change of team")
        let match = UUID()
        XCTAssertTrue(MatchesToOffer.stillToOffer(waiting: [match], sent: [], deleted: [], notForATeam: [match]).isEmpty, "not offered at a refresh")
        let joined = DeviceTeam(teamCode: "BLUES1", joinCode: nil)
        XCTAssertTrue(TeamMatchRequeue.matchesToSendAgain([(match, nil)], team: joined, leftAs: "BLUES1", aliases: [:]).isEmpty, "nor sent again on joining")
    }

    func testTheChosenTeamWhenItWasChosenBeforeKickoff() {
        XCTAssertEqual(code(chosen: "BLUES1", chosenAt: before, memberships: [team("BLUES1")]), "BLUES1")
    }

    func testTheTeamTheWatchRecordedWhenNothingWasChosenAfterwards() {
        XCTAssertEqual(code(recorded: "BLUES1", chosen: "BLUES1", memberships: [team("BLUES1"), team("REDS22")]), "BLUES1")
    }

    func testNobodyChosenMeansNoTeam() {
        XCTAssertNil(code(recorded: "", chosen: "", memberships: [team("BLUES1")]))
        XCTAssertNil(code(recorded: nil, chosen: "", memberships: [team("BLUES1")]))
        XCTAssertNil(code(recorded: "", chosen: "BLUES1", chosenAt: after, memberships: [team("BLUES1")]), "chosen later: what the watch knew stands")
    }

    func testOnNoTeamNothingIsSent() {
        XCTAssertNil(code(recorded: "BLUES1", chosen: "BLUES1", chosenAt: before, memberships: []))
    }

    func testAMatchFromBeforeThePlayerJoinedGoesToNobody() {
        XCTAssertNil(code(chosen: "BLUES1", chosenAt: before, memberships: [team("BLUES1", joinedAt: after)]))
        XCTAssertEqual(code(chosen: "BLUES1", chosenAt: before, memberships: [team("BLUES1", joinedAt: start)]), "BLUES1", "joined at kickoff")
        XCTAssertEqual(code(chosen: "BLUES1", chosenAt: before, memberships: [team("BLUES1", joinedAt: nil)]), "BLUES1")
    }

    func testATeamKnownByAnEarlierCodeIsFoundUnderItsCurrentOne() {
        XCTAssertEqual(code(recorded: "OLD111", chosen: "NEW222", memberships: [team("NEW222")], aliases: ["OLD111": "NEW222"]), "NEW222")
        XCTAssertNil(code(recorded: "OLD111", chosen: "NEW222", memberships: [team("NEW222")]), "no alias, no team")
    }

    func testATeamThePlayerHasLeftIsNotReturned() {
        XCTAssertNil(code(recorded: "BLUES1", chosen: "BLUES1", chosenAt: before, memberships: [team("REDS22")]))
    }

    // MARK: A team that hasn't confirmed the player yet

    func testATeamNotConfirmedYetIsReturnedAndTheQueueHoldsIt() async throws {
        let waiting = team("BLUES1", status: .pending)
        let unconfirmed = team("REDS22")
        for membership in [waiting, unconfirmed] {
            XCTAssertEqual(code(recorded: membership.code, chosen: membership.code, memberships: [waiting, unconfirmed]), membership.code, "queued, not skipped")
        }
        XCTAssertEqual(UploadTeamState.standing(ofTeam: "BLUES1", memberships: [waiting, unconfirmed], aliases: [:], confirmed: [], ended: []), .waitingForApproval)
        XCTAssertEqual(UploadTeamState.standing(ofTeam: "REDS22", memberships: [waiting, unconfirmed], aliases: [:], confirmed: [], ended: []), .unknown)

        for state in [UploadTeamState.waitingForApproval, .unknown, .needsRejoin, .notOnTeam] {
            StubURLProtocol.reset(statusCode: 204)
            let queue = try makeQueue(state: state)
            try queue.enqueue(match: payload(team: "BLUES1"))
            _ = await queue.flush()
            XCTAssertTrue(StubURLProtocol.recorder.requests.isEmpty, "\(state): nothing is sent")
            XCTAssertEqual(queue.pending.count, 1, "\(state): held, not dropped")
        }
    }

    func testOnceTheTeamHasConfirmedThePlayerTheHeldMatchGoes() async throws {
        StubURLProtocol.reset(statusCode: 204)
        let queue = try makeQueue(state: .active)
        try queue.enqueue(match: payload(team: "BLUES1"))
        _ = await queue.flush()
        XCTAssertEqual(StubURLProtocol.recorder.requests.count, 1)
        XCTAssertTrue(queue.pending.isEmpty)
    }

    // MARK: A team the player has left

    func testAMatchAlreadyQueuedForATeamThePlayerHasLeftIsNeverSent() async throws {
        let left = UploadTeamState.standing(ofTeam: "BLUES1", memberships: [team("REDS22")], aliases: [:], confirmed: ["REDS22"], ended: ["BLUES1"])
        XCTAssertEqual(left, .gone)
        StubURLProtocol.reset(statusCode: 204)
        let queue = try makeQueue(state: left)
        try queue.enqueue(match: payload(team: "BLUES1"))
        _ = await queue.flush()
        XCTAssertTrue(StubURLProtocol.recorder.requests.isEmpty)
        XCTAssertTrue(queue.pending.isEmpty, "dropped: it goes to nobody")
    }

    private func payload(team: String) -> MatchPayload {
        MatchPayload(uuid: UUID(), recordedAt: start, events: [], fieldUUID: nil, teamCode: team, stats: MatchStats())
    }

    private func makeQueue(state: UploadTeamState) throws -> UploadQueue {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let client = APIClient(baseURL: URL(string: "https://example.test")!, deviceID: UUID(), deviceSecret: "s", session: URLSession(configuration: config))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("teamfor-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return UploadQueue(directory: directory, client: client, teamState: { _ in state })
    }
}
