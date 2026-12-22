import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import MatchTrackerKit

/// Leaving a team lets go of its matches under every code they carry, and counts what is waiting.
final class LeavingATeamTests: XCTestCase {
    private final class States: @unchecked Sendable {
        private let lock = NSLock()
        private var states: [String: UploadTeamState] = [:]
        subscript(code: String) -> UploadTeamState {
            get { lock.withLock { states[code] ?? .active } }
            set { lock.withLock { states[code] = newValue } }
        }
    }

    private let states = States()

    private func queue(untagged: [UUID] = []) -> UploadQueue {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RoutedURLProtocol.self]
        let body = untagged.map { "\"\($0.uuidString.lowercased())\"" }.joined(separator: ",")
        RoutedURLProtocol.reset { _, _ in .init(status: 200, body: #"{"added_sessions": [], "untagged_sessions": [\#(body)], "rejected_sessions": [], "rejected_events": []}"#) }
        let client = APIClient(baseURL: URL(string: "https://example.test")!, deviceID: UUID(), deviceSecret: "s", session: URLSession(configuration: config))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("leaving-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let states = states
        return UploadQueue(directory: directory, client: client, appBuild: "1", teamState: { states[$0] }, membershipToken: { _ in "t" })
    }

    private func match(_ team: String?, id: UUID = UUID()) -> MatchPayload {
        MatchPayload(uuid: id, recordedAt: Date(timeIntervalSince1970: 0), events: [], fieldUUID: nil, teamCode: team, stats: MatchStats())
    }

    func testEveryCodeOfATeamIsKnownEvenAfterTheMembershipIsGone() {
        let team = TeamMembership(code: "BLUES1", joinCode: "BLUE-JOIN")
        let aliases = ["OLD111": "BLUES1", "OTHER9": "REDS22"]
        XCTAssertEqual(HeldMatchesMessage.codes(ofTeam: "BLUES1", membership: team, aliases: aliases), ["BLUES1", "BLUE-JOIN", "OLD111"])
        XCTAssertEqual(HeldMatchesMessage.codes(ofTeam: "BLUES1", membership: nil, aliases: aliases), ["BLUES1", "OLD111"])
    }

    func testLettingGoDropsMatchesUnderEveryCodeAndNoOthers() throws {
        states["BLUES1"] = .notOnTeam
        states["OLD111"] = .notOnTeam
        states["BLUE-JOIN"] = .notOnTeam
        let queue = queue()
        for code in ["BLUES1", "OLD111", "blue-join", "REDS22"] { try queue.enqueue(match: match(code)) }
        queue.discardMatches(teamCodes: ["BLUES1", "OLD111", "BLUE-JOIN"])
        XCTAssertEqual(queue.queuedMatchTeamCodes, ["REDS22"])
    }

    func testTheCountIncludesMatchesQueuedButNotHeld() throws {
        states["BLUES1"] = .active
        states["OLD111"] = .waitingForApproval
        let queue = queue()
        for code in ["BLUES1", "BLUES1", "OLD111", "REDS22"] { try queue.enqueue(match: match(code)) }
        XCTAssertEqual(queue.heldMatches["BLUES1"]?.count, nil, "queued, not held")
        XCTAssertEqual(queue.waitingMatchCount(teamCodes: ["BLUES1", "OLD111"]), 3)
    }

    func testTheCountLeavesOutMatchesThatWereSentWithoutTheTeam() async throws {
        states["BLUES1"] = .active
        let stored = UUID()
        let queue = queue(untagged: [stored])
        try queue.enqueue(match: match("BLUES1", id: stored))
        _ = await queue.flush()
        queue.release(teamCode: "BLUES1")
        _ = await queue.flush()
        XCTAssertEqual(queue.heldMatches["BLUES1"]?.state, .storedWithoutTeam)
        try queue.enqueue(match: match("BLUES1"))
        XCTAssertEqual(queue.waitingMatchCount(teamCodes: ["BLUES1"]), 1, "only the one still to be sent")
    }
}
