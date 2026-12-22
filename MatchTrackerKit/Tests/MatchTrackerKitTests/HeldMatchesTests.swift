import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import MatchTrackerKit

/// A match tagged with a team goes only while this device is known to be an active member: the server
/// stores one sent otherwise without its team, and a repeat strips the team from one already stored.
final class HeldMatchesTests: XCTestCase {
    private final class States: @unchecked Sendable {
        private let lock = NSLock()
        private var states: [String: UploadTeamState] = [:]
        private var came: [String] = []
        subscript(code: String) -> UploadTeamState {
            get { lock.withLock { states[code] ?? .gone } }
            set { lock.withLock { states[code] = newValue } }
        }
        var cameBackUntagged: [String] { lock.withLock { came } }
        func noteUntagged(_ code: String) { lock.withLock { came.append(code) } }
    }

    private let states = States()

    private func queue(untaggedOnFirst untagged: Bool = false) throws -> UploadQueue {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RoutedURLProtocol.self]
        let client = APIClient(baseURL: URL(string: "https://example.test")!, deviceID: UUID(), deviceSecret: "s",
                               session: URLSession(configuration: config))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("held-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let states = states
        return UploadQueue(directory: directory, client: client, appBuild: "1", teamState: { states[$0] },
                           didComeBackUntagged: { code in states.noteUntagged(code); states[code] = .needsRejoin })
    }

    private func match(team: String?) -> MatchPayload {
        MatchPayload(uuid: UUID(), recordedAt: Date(timeIntervalSince1970: 0), events: [], fieldUUID: nil, teamCode: team, stats: MatchStats())
    }

    func testAnItemKeepsItsTeamCodeInMemoryAndFollowsTheCodeWhenThePayloadChanges() throws {
        let encoder = JSONEncoder.uploadEncoder
        var item = PendingUpload(id: UUID(), kind: .match, payloadJSON: try encoder.encode(match(team: "OLD111")))
        XCTAssertEqual(item.teamCode, "OLD111")
        item.payloadJSON = try encoder.encode(match(team: "NEW222"))
        XCTAssertEqual(item.teamCode, "NEW222", "updated wherever the payload's code changes")
        item.payloadJSON = try encoder.encode(match(team: ""))
        XCTAssertNil(item.teamCode)
        let saved = try encoder.encode(PendingUpload(id: UUID(), kind: .match, payloadJSON: try encoder.encode(match(team: "OLD111"))))
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains("\"teamCode\""), "not a second copy on disk")
        XCTAssertEqual(try JSONDecoder.uploadDecoder.decode(PendingUpload.self, from: saved).teamCode, "OLD111", "found again after a restart")
        XCTAssertNil(PendingUpload(id: UUID(), kind: .fields, payloadJSON: Data("[]".utf8)).teamCode)
    }

    private func sent() -> Int {
        RoutedURLProtocol.requests.filter { $0.request.httpMethod == "POST" && $0.request.url?.path.hasSuffix("/sessions") == true }.count
    }

    private func everythingStored() {
        RoutedURLProtocol.reset { _, _ in .init(status: 200, body: #"{"added_sessions": [], "untagged_sessions": [], "rejected_sessions": [], "rejected_events": []}"#) }
    }

    func testAMatchWaitsForAnyStateButActiveWithoutBackoffAndWithoutBeingCountedAsWaitingForTheNetwork() async throws {
        everythingStored()
        let queue = try queue()
        let waiting = match(team: "AAA111"), returning = match(team: "BBB222"), unknown = match(team: "CCC333"), own = match(team: nil)
        states["AAA111"] = .waitingForApproval
        states["BBB222"] = .needsRejoin
        states["CCC333"] = .unknown
        for payload in [waiting, returning, unknown, own] { try queue.enqueue(match: payload) }

        let remaining = await queue.flush()

        XCTAssertEqual(sent(), 1, "only the match with no team went")
        XCTAssertEqual(remaining, 0, "nothing is waiting on the network")
        XCTAssertEqual(queue.retryableCount, 0)
        XCTAssertEqual(queue.pending.count, 3, "kept on disk")
        XCTAssertTrue(queue.pending.allSatisfy { $0.attempts == 0 }, "no backoff")
        XCTAssertEqual(queue.heldMatches["AAA111"]?.count, 1)
        XCTAssertEqual(queue.heldMatches["AAA111"]?.state, .waitingForApproval)
        XCTAssertEqual(queue.heldMatches["BBB222"]?.state, .needsRejoin)
        XCTAssertEqual(queue.heldMatches["CCC333"]?.state, .unknown)
    }

    func testWhenTheTeamConfirmsTheDeviceTheHeldMatchesGoAndTheCountDropsToZero() async throws {
        everythingStored()
        let queue = try queue()
        states["AAA111"] = .waitingForApproval
        for _ in 0..<3 { try queue.enqueue(match: match(team: "AAA111")) }
        _ = await queue.flush()
        XCTAssertEqual(queue.heldMatches["AAA111"]?.count, 3)
        XCTAssertEqual(HeldMatchesMessage.message(for: .waitingForApproval, count: 3), .afterApproval(3))

        states["AAA111"] = .active
        queue.release(teamCode: "AAA111")
        _ = await queue.flush()

        XCTAssertEqual(sent(), 3)
        XCTAssertTrue(queue.pending.isEmpty)
        XCTAssertNil(queue.heldMatches["AAA111"])
    }

    func testAMatchForATeamThatDeclinedOrRemovedThePlayerIsNotSentAndNotHeld() async throws {
        everythingStored()
        let queue = try queue()
        states["AAA111"] = .gone
        try queue.enqueue(match: match(team: "AAA111"))
        _ = await queue.flush()
        XCTAssertEqual(sent(), 0)
        XCTAssertTrue(queue.pending.isEmpty)
        XCTAssertTrue(queue.heldMatches.isEmpty)
    }

    func testAMatchTheServerStoredWithoutItsTeamIsKeptAndHeldUntilTheDeviceIsConfirmedAgain() async throws {
        let first = LockedFlag(true)
        let uuid = UUID()
        RoutedURLProtocol.reset { _, _ in
            // The first answer lists the uuid in upper case, as another server version might.
            first.value
                ? .init(status: 200, body: #"{"added_sessions": [], "untagged_sessions": ["\#(uuid.uuidString.uppercased())"], "rejected_sessions": [], "rejected_events": []}"#)
                : .init(status: 200, body: #"{"added_sessions": ["\#(uuid.uuidString.lowercased())"], "untagged_sessions": [], "rejected_sessions": [], "rejected_events": []}"#)
        }
        let queue = try queue()
        states["AAA111"] = .active
        try queue.enqueue(match: MatchPayload(uuid: uuid, recordedAt: Date(timeIntervalSince1970: 0), events: [], fieldUUID: nil,
                                              teamCode: "AAA111", stats: MatchStats()))

        _ = await queue.flush()
        XCTAssertEqual(sent(), 1)
        XCTAssertEqual(queue.pending.count, 1, "kept")
        XCTAssertEqual(states.cameBackUntagged, ["AAA111"], "the membership is marked unconfirmed")
        XCTAssertEqual(queue.heldMatches["AAA111"]?.state, .needsRejoin)

        _ = await queue.flush()
        XCTAssertEqual(sent(), 1, "held: not sent again while unconfirmed")

        first.value = false
        states["AAA111"] = .active
        queue.release(teamCode: "AAA111")
        _ = await queue.flush()
        XCTAssertEqual(sent(), 2)
        XCTAssertTrue(queue.pending.isEmpty)
    }

    func testTheMessageDependsOnWhereThePlayerStandsAndIsGoneWithNothingWaiting() {
        XCTAssertEqual(HeldMatchesMessage.message(for: .waitingForApproval, count: 3), .afterApproval(3))
        XCTAssertEqual(HeldMatchesMessage.message(for: .needsRejoin, count: 3), .backIn(3))
        XCTAssertNil(HeldMatchesMessage.message(for: .active, count: 3))
        XCTAssertEqual(HeldMatchesMessage.message(for: .unknown, count: 3), .afterCheck(3), "waiting in silence is not allowed")
        XCTAssertNil(HeldMatchesMessage.message(for: .unknown, count: 0))
        XCTAssertNil(HeldMatchesMessage.message(for: .gone, count: 3))
        XCTAssertNil(HeldMatchesMessage.message(for: .waitingForApproval, count: 0))
        XCTAssertNil(HeldMatchesMessage.message(for: .needsRejoin, count: 0))
    }
}

final class UploadTeamStandingTests: XCTestCase {
    func testWhereTheDeviceStandsComesFromTheMembershipAndTheServersConfirmation() {
        func standing(_ membership: TeamMembership?, _ confirmed: Bool) -> UploadTeamState {
            UploadTeamState.standing(of: membership, isConfirmed: confirmed)
        }
        XCTAssertEqual(standing(nil, false), .notOnTeam, "no membership and no record: held, never dropped")
        XCTAssertEqual(UploadTeamState.standing(of: nil, isConfirmed: false, isEnded: true), .gone)
        XCTAssertEqual(standing(TeamMembership(code: "A", status: .pending), false), .waitingForApproval)
        XCTAssertEqual(standing(TeamMembership(code: "A"), true), .active)
        XCTAssertEqual(standing(TeamMembership(code: "A", isKnownToServer: true), false), .needsRejoin)
        XCTAssertEqual(standing(TeamMembership(code: "A"), false), .unknown)
        XCTAssertEqual(standing(TeamMembership(code: "A", isKnownToServer: nil), false), .unknown, "nil is not 'gone'")
    }

    func testATeamInTheMiddleOfChangingItsCodeIsFoundByEitherCodeInEitherOrder() {
        let team = TeamMembership(code: "OLD111", status: .active)
        let moved = TeamMembership(code: "NEW222", status: .active)
        func standing(_ memberships: [TeamMembership], aliases: [String: String]) -> UploadTeamState {
            UploadTeamState.standing(ofTeam: "OLD111", memberships: memberships, aliases: aliases, confirmed: ["OLD111", "NEW222"], ended: [])
        }
        XCTAssertEqual(standing([team], aliases: [:]), .active)
        XCTAssertEqual(standing([team], aliases: ["OLD111": "NEW222"]), .active, "alias first: the team is still under its old code")
        XCTAssertEqual(standing([moved], aliases: [:]), .notOnTeam, "membership first: held, not dropped")
        XCTAssertEqual(standing([moved], aliases: ["OLD111": "NEW222"]), .active)
    }

    func testAChangeOfCodeCarriesTheAliasItNeedsToBeAppliedBeforeTheMemberships() {
        let outcome = TeamCodeMigration.apply(TeamCreated(code: "NEW12345", name: nil), replacing: "OLD123",
                                              memberships: [TeamMembership(code: "OLD123")], teamCode: "OLD123", viewedTeam: "OLD123")
        XCTAssertEqual(outcome.aliases, ["OLD123": "NEW12345"])
    }

    func testAMatchForATeamThatIsGoneIsDroppedAndNoLongerCountedAsSentButOneHeldIsKept() async throws {
        RoutedURLProtocol.reset { _, _ in .init(status: 200, body: #"{"added_sessions": [], "untagged_sessions": [], "rejected_sessions": [], "rejected_events": []}"#) }
        let dropped = LockedList<UUID>()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("held-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RoutedURLProtocol.self]
        let client = APIClient(baseURL: URL(string: "https://example.test")!, deviceID: UUID(), deviceSecret: "s",
                               session: URLSession(configuration: config))
        let queue = UploadQueue(directory: directory, client: client, appBuild: "1",
                                teamState: { $0 == "GONE11" ? .gone : .unknown }, didDropMatch: { dropped.append($0) })
        func match(_ team: String) -> MatchPayload {
            MatchPayload(uuid: UUID(), recordedAt: Date(timeIntervalSince1970: 0), events: [], fieldUUID: nil, teamCode: team, stats: MatchStats())
        }
        let goneMatch = match("GONE11"), held = match("HELD22")
        try queue.enqueue(match: goneMatch)
        try queue.enqueue(match: held)
        _ = await queue.flush()
        XCTAssertEqual(dropped.values, [goneMatch.uuid])
        XCTAssertEqual(queue.pending.count, 1, "the held one stays")
        XCTAssertTrue(RoutedURLProtocol.requests.isEmpty)
    }
}

/// A stopped registration isn't the upload's fault: it gets no attempt and no wait, so it goes at the
/// next flush after Try Again.
final class StoppedRegistrationQueueTests: XCTestCase {
    private struct Failing: APIPerforming {
        let error: Error
        func perform<T>(_ operation: @Sendable (APIClient) async throws -> T) async throws -> T { throw error }
    }

    func testStoppedIdentityChangedAndRevokedCountNoAttemptAndAddNoWait() async throws {
        for error in [DeviceRegistrationError.stopped, .updateNeeded, .identityChanged, .revoked] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("stopped-\(UUID().uuidString)", isDirectory: true)
            addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
            let queue = UploadQueue(directory: directory, client: Failing(error: error), appBuild: "1")
            try queue.enqueue(match: MatchPayload(uuid: UUID(), recordedAt: Date(timeIntervalSince1970: 0), events: [], fieldUUID: nil,
                                                  teamCode: nil, stats: MatchStats()))
            for _ in 0..<3 { _ = await queue.flush() }
            let item = try XCTUnwrap(queue.pending.first)
            XCTAssertEqual(item.attempts, 0, "\(error)")
            XCTAssertLessThanOrEqual(item.nextAttempt, Date(), "\(error): no wait")
        }
    }
}

/// A match the server keeps storing without its team isn't sent at every flush.
final class UntaggedLoopTests: XCTestCase {
    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var value: String
        private var untagged = 0
        init(_ value: String) { self.value = value }
        var token: String { get { lock.withLock { value } } set { lock.withLock { value = newValue } } }
        func noteUntagged() { lock.withLock { untagged += 1 } }
        var timesUntagged: Int { lock.withLock { untagged } }
    }

    private func makeQueue(box: Box) -> (UploadQueue, URL) {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RoutedURLProtocol.self]
        let client = APIClient(baseURL: URL(string: "https://example.test")!, deviceID: UUID(), deviceSecret: "s",
                               session: URLSession(configuration: config))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("untagged-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let queue = UploadQueue(directory: directory, client: client, appBuild: "1", teamState: { _ in .active },
                                didComeBackUntagged: { _ in box.noteUntagged() }, membershipToken: { _ in box.token })
        return (queue, directory)
    }

    private func sent() -> Int {
        RoutedURLProtocol.requests.filter { $0.request.httpMethod == "POST" && $0.request.url?.path.hasSuffix("/sessions") == true }.count
    }

    func testAMatchStoredWithoutItsTeamIsSentOnceMoreUnderAMembershipAndAgainOnlyWhenTheMembershipChanges() async throws {
        let uuid = UUID()
        RoutedURLProtocol.reset { _, _ in
            .init(status: 200, body: #"{"added_sessions": [], "untagged_sessions": ["\#(uuid.uuidString.lowercased())"], "rejected_sessions": [], "rejected_events": []}"#)
        }
        let box = Box("joined-1")
        let (queue, _) = makeQueue(box: box)
        try queue.enqueue(match: MatchPayload(uuid: uuid, recordedAt: Date(timeIntervalSince1970: 0), events: [], fieldUUID: nil, teamCode: "AAA111", stats: MatchStats()))

        _ = await queue.flush()
        XCTAssertEqual(sent(), 1)
        XCTAssertEqual(box.timesUntagged, 1, "the membership is marked unconfirmed the first time")

        // Confirmed again: once more.
        queue.release(teamCode: "AAA111")
        _ = await queue.flush()
        XCTAssertEqual(sent(), 2)

        // Confirmed again and again, with nothing changed: no more.
        for _ in 0..<4 {
            queue.release(teamCode: "AAA111")
            _ = await queue.flush()
        }
        XCTAssertEqual(sent(), 2, "not at every flush")
        XCTAssertEqual(box.timesUntagged, 1, "and not marked unconfirmed again")
        XCTAssertEqual(queue.heldMatches["AAA111"]?.count, 1, "still held")
        XCTAssertEqual(queue.heldMatches["AAA111"]?.state, .storedWithoutTeam, "and said to be stored without its team, not as waiting to be sent")
        XCTAssertEqual(HeldMatchesMessage.message(for: .storedWithoutTeam, count: 1), .storedWithoutTeam(1))

        // The membership changed (joined again).
        box.token = "joined-2"
        queue.release(teamCode: "AAA111")
        _ = await queue.flush()
        XCTAssertEqual(sent(), 3)
    }

    func testHeldCountsLeaveOutWhatTheServerRefused() async throws {
        let box = Box("t")
        let (queue, directory) = makeQueue(box: box)
        let payload = MatchPayload(uuid: UUID(), recordedAt: Date(timeIntervalSince1970: 0), events: [], fieldUUID: nil, teamCode: "AAA111", stats: MatchStats())
        try queue.enqueue(match: payload)
        // A team that holds its matches, and one of them refused by this build.
        let file = directory.appendingPathComponent("uploads/\(payload.uuid.uuidString).json")
        let data = try Data(contentsOf: file)
        var upload = try JSONDecoder.uploadDecoder.decode(PendingUpload.self, from: data)
        upload.refusal = "rejected"
        upload.refusedInBuild = "1"
        try JSONEncoder.uploadEncoder.encode(upload).write(to: file)
        let reloaded = UploadQueue(directory: directory, client: APIClient(baseURL: URL(string: "https://example.test")!, deviceID: UUID(), deviceSecret: "s"),
                                   appBuild: "1", teamState: { _ in .waitingForApproval })
        XCTAssertEqual(reloaded.refusedCount, 1)
        XCTAssertTrue(reloaded.heldMatches.isEmpty, "counted as refused, not as held")
    }
}

private extension JSONDecoder {
    static var uploadDecoder: JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }
}
private extension JSONEncoder {
    static var uploadEncoder: JSONEncoder { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e }
}


final class EarlierBuildEndingsTests: XCTestCase {
    func testOnlyAMatchForATeamThePlayerLeftInTheEarlierBuildIsRecordedAsEnded() {
        let codes = EarlierBuildEndings.codesToEnd(
            queuedTeamCodes: ["LEFT11", "NOREC2", "KEPT33", "MOVED4"],
            memberships: [TeamMembership(code: "KEPT33"), TeamMembership(code: "NEWMV5")],
            aliases: ["MOVED4": "NEWMV5"],
            leftInEarlierBuild: ["left11", "KEPT33", "MOVED4"])
        XCTAssertEqual(codes, ["LEFT11"], "no record: stays held; a membership, or an old code of one: kept")
    }

    func testAMatchWithNoRecordOfTheTeamEndingIsHeldWithATrueTextAndNeverGoesOutWithoutATeam() async throws {
        XCTAssertEqual(HeldMatchesMessage.message(for: .notOnTeam, count: 2), .noLongerOnTeam(2))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RoutedURLProtocol.self]
        RoutedURLProtocol.reset { _, _ in .init(status: 200, body: #"{"added_sessions": [], "untagged_sessions": [], "rejected_sessions": [], "rejected_events": []}"#) }
        let client = APIClient(baseURL: URL(string: "https://example.test")!, deviceID: UUID(), deviceSecret: "s", session: URLSession(configuration: config))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("held-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let queue = UploadQueue(directory: folder, client: client, teamState: { _ in .notOnTeam })
        try queue.enqueue(match: MatchPayload(uuid: UUID(), recordedAt: Date(timeIntervalSince1970: 1_000_000), events: [], fieldUUID: nil, teamCode: "GONE11", stats: MatchStats()))
        _ = await queue.flush()
        XCTAssertEqual(queue.heldMatches["GONE11"]?.state, .notOnTeam)
        XCTAssertEqual(RoutedURLProtocol.requests.count, 0, "held, not sent")
        _ = await queue.flush()
        XCTAssertEqual(RoutedURLProtocol.requests.count, 0, "never sent without a team, however often it is tried")
        queue.discardMatches(teamCodes: ["GONE11"])
        XCTAssertTrue(queue.heldMatches.isEmpty, "the player can let them go")
    }
}

final class MembershipTokenReadTests: XCTestCase {
    func testTheTokenOfATeamIsReadOnceForEachPassOverTheQueue() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tokens-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let client = APIClient(baseURL: URL(string: "https://example.test")!, deviceID: UUID(), deviceSecret: "s")
        let writer = UploadQueue(directory: folder, client: client)
        for _ in 0..<20 {
            let payload = MatchPayload(uuid: UUID(), recordedAt: Date(timeIntervalSince1970: 0), events: [], fieldUUID: nil, teamCode: "AAA111", stats: MatchStats())
            try writer.enqueue(match: payload)
            let file = folder.appendingPathComponent("uploads/\(payload.uuid.uuidString).json")
            var upload = try JSONDecoder.uploadDecoder.decode(PendingUpload.self, from: Data(contentsOf: file))
            upload.untaggedTimes = 2
            upload.untaggedUnder = "t"
            try JSONEncoder.uploadEncoder.encode(upload).write(to: file)
        }
        let reads = Counter()
        let queue = UploadQueue(directory: folder, client: client, teamState: { _ in .active }, membershipToken: { _ in reads.next(); return "t" })
        XCTAssertEqual(queue.heldMatches["AAA111"]?.count, 20)
        XCTAssertEqual(queue.heldMatches["AAA111"]?.state, .storedWithoutTeam)
        XCTAssertEqual(reads.value, 2, "twenty matches, one team: one read for each of the two passes")
    }
}

final class HeldMatchesLookupTests: XCTestCase {
    func testMatchesAreFoundForATeamUnderAnyOfItsCodes() {
        let team = TeamMembership(code: "KEY111", joinCode: "JOIN22")
        let held: [String: (state: UploadTeamState, count: Int)] = ["OLD333": (.needsRejoin, 2), "join22": (.needsRejoin, 1), "OTHER4": (.unknown, 5)]
        let message = HeldMatchesMessage.message(forTeam: team, held: held, aliases: ["OLD333": "KEY111"])
        XCTAssertEqual(message, .backIn(3), "an old code and the invite code both count")
        XCTAssertEqual(HeldMatchesMessage.message(forTeam: team, held: ["KEY111": (.needsRejoin, 4)], aliases: [:]), .backIn(4))
        XCTAssertNil(HeldMatchesMessage.message(forTeam: team, held: ["OTHER4": (.unknown, 5)], aliases: [:]))
        XCTAssertEqual(HeldMatchesMessage.backIn(7).count, 7)
    }
}
