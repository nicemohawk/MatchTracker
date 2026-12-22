import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import MatchTrackerKit

/// The files build 18's own upload queue leaves on a phone (made-up data, written with build 18's types),
/// found by the current build.
final class Build18QueueTests: XCTestCase {
    private let oldID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!

    private func copyOfBuild18Queue() throws -> URL {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/Build18")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("build18-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.copyItem(at: source, to: directory)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func sessionRequests() -> [(request: URLRequest, body: Data?)] {
        RoutedURLProtocol.requests.filter { $0.request.url?.path.hasSuffix("/sessions") == true }
    }

    private func registrar(store: MemoryCredentialStore) -> DeviceRegistrar {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RoutedURLProtocol.self]
        return DeviceRegistrar(baseURL: { URL(string: "https://example.test")! }, attestation: StubAttestation(), store: store,
                               buildID: { "100" }, session: URLSession(configuration: config), now: { Date(timeIntervalSince1970: 1_000_000) }, jitter: { 1 })
    }

    private func answers() {
        RoutedURLProtocol.reset { request, _ in
            let path = request.url?.path ?? ""
            if path == "/devices/challenge" { return .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#) }
            if path.hasSuffix("/secret") { return .init(status: 201, body: #"{"secret":"issued"}"#) }
            return .init(status: 200, body: #"{"added_sessions": [], "untagged_sessions": [], "rejected_sessions": [], "rejected_events": []}"#)
        }
    }

    func testBuild18sFilesLoad() throws {
        let queue = UploadQueue(directory: try copyOfBuild18Queue(), client: registrar(store: MemoryCredentialStore()), appBuild: "19")
        XCTAssertEqual(queue.pending.count, 3)
        XCTAssertEqual(queue.pending.filter { $0.kind == .match }.count, 2)
        XCTAssertEqual(queue.pending.filter { $0.kind == .fields }.count, 1)
        XCTAssertTrue(queue.pending.allSatisfy { $0.refusal == nil })
    }

    func testNothingGoesBeforeThePhoneIsRegisteredAndTheServerIsUnreachable() async throws {
        RoutedURLProtocol.reset { _, _ in .failing(.notConnectedToInternet) }
        let queue = UploadQueue(directory: try copyOfBuild18Queue(), client: registrar(store: MemoryCredentialStore()), appBuild: "19")
        _ = await queue.flush()
        XCTAssertTrue(sessionRequests().isEmpty)
        XCTAssertEqual(queue.pending.count, 3, "all kept")
    }

    func testOnceRegisteredTheyGoUnderTheOldIdWithTheTeamCodeNoRouteAndOnlyTheFiveStats() async throws {
        answers()
        let store = MemoryCredentialStore()
        store.deviceID = oldID
        let queue = UploadQueue(directory: try copyOfBuild18Queue(), client: registrar(store: store), appBuild: "19")

        _ = await queue.flush()

        XCTAssertEqual(store.deviceID, oldID)
        let sent = sessionRequests()
        XCTAssertEqual(sent.count, 2, "both matches, one request each")
        for request in sent {
            XCTAssertEqual(request.request.value(forHTTPHeaderField: "X-Device-ID"), oldID.uuidString)
            let body = try XCTUnwrap(request.body.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any])
            let session = try XCTUnwrap((body["sessions"] as? [[String: Any]])?.first)
            XCTAssertEqual(session["team_code"] as? String, "K7QM2P")
            XCTAssertEqual((session["track"] as? [String: Any])?["coordinates"] as? [[Double]], [], "the route is not sent")
            let stats = try XCTUnwrap(session["stats"] as? [String: Any])
            XCTAssertEqual(Set(stats.keys), ["total_distance_m", "time_on_pitch_s", "sprint_count", "mean_x", "mean_y"])
        }
        XCTAssertEqual(RoutedURLProtocol.requests.filter { $0.request.url?.path.hasSuffix("/fields") == true }.count, 1)
        XCTAssertTrue(queue.pending.isEmpty)
    }

    func testABackoffAnEarlierBuildSetIsClearedOnceAndTheNewBuildsOwnIsKept() async throws {
        answers()
        let directory = try copyOfBuild18Queue()
        let store = MemoryCredentialStore()
        let first = UploadQueue(directory: directory, client: registrar(store: store), appBuild: "19")
        XCTAssertTrue(first.pending.allSatisfy { $0.nextAttempt < Date() }, "everything due on the first launch of this build")
        let backedOff = first.pending.filter { $0.attempts > 0 }
        XCTAssertEqual(backedOff.count, 1, "the attempt count stays")

        // This build then sets a wait of its own; a relaunch of the same build keeps it.
        var waiting = try XCTUnwrap(backedOff.first)
        waiting.nextAttempt = Date().addingTimeInterval(3600)
        let data = try { let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; return try encoder.encode(waiting) }()
        try data.write(to: directory.appendingPathComponent("uploads/\(waiting.id.uuidString).json"))
        let second = UploadQueue(directory: directory, client: registrar(store: store), appBuild: "19")
        XCTAssertGreaterThan(try XCTUnwrap(second.pending.first { $0.id == waiting.id }).nextAttempt, Date())

        // The next build clears it once more.
        let third = UploadQueue(directory: directory, client: registrar(store: store), appBuild: "20")
        XCTAssertTrue(third.pending.allSatisfy { $0.nextAttempt < Date() })
    }

    func testWithANewIdTheMatchesAreHeldUntilTheTeamTakesThePhoneAgain() async throws {
        answers()
        let state = LockedFlag(false)
        let store = MemoryCredentialStore()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RoutedURLProtocol.self]
        let queue = UploadQueue(directory: try copyOfBuild18Queue(), client: registrar(store: store), appBuild: "19",
                                teamState: { _ in state.value ? .active : .needsRejoin })

        _ = await queue.flush()
        XCTAssertTrue(sessionRequests().isEmpty, "held")
        XCTAssertEqual(queue.heldMatches["K7QM2P"]?.count, 2)
        XCTAssertEqual(queue.pending.count, 2, "the fields went; the two matches are kept")

        state.value = true
        _ = await queue.flush()
        XCTAssertEqual(sessionRequests().count, 2)
    }
}
