import XCTest
@testable import MatchTrackerKit

/// While the age question is unanswered, or answered "under 13", the app makes no request that
/// carries personal data, even with a secret stored from before.
final class AgeGateRequestTests: XCTestCase {
    private final class Permission: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = false
        var value: Bool { get { lock.withLock { stored } } set { lock.withLock { stored = newValue } } }
    }

    func testNothingIsSentUntilThePlayerIsKnownToBe13OrOverAndThenTheQueueGoesOut() async throws {
        let permission = Permission()
        let store = MemoryCredentialStore()
        store.secret = "stored-from-before"
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RoutedURLProtocol.self]
        RoutedURLProtocol.reset { request, _ in
            if request.url?.path.hasSuffix("/sessions/") == true {
                return .init(status: 200, body: #"{"added_sessions": [], "untagged_sessions": [], "rejected_sessions": [], "rejected_events": []}"#)
            }
            if request.url?.path.hasSuffix("/fields/") == true || request.url?.absoluteString.hasSuffix("/fields/") == true {
                return .init(status: 200, body: #"{"added_fields": [], "rejected_fields": []}"#)
            }
            return .init(status: 200, body: "{}")
        }
        let registrar = DeviceRegistrar(baseURL: { URL(string: "https://example.test")! }, attestation: StubAttestation(), store: store,
                                        allowsUnattested: false, isPermitted: { _ in permission.value }, deviceIDChanged: {},
                                        session: URLSession(configuration: config), now: { Date(timeIntervalSince1970: 1_000_000) }, jitter: { 1 })
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agegate-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let queue = UploadQueue(directory: directory, client: registrar)
        let corners = makeOrientedRectangle(center: Coordinate2D(latitude: 40, longitude: -83), lengthMeters: 100, widthMeters: 60, headingDegrees: 0)
        try queue.enqueue(match: MatchPayload(uuid: UUID(), recordedAt: Date(timeIntervalSince1970: 0), events: [],
                                              fieldUUID: nil, teamCode: "ABC123", stats: MatchStats()))
        try queue.enqueue(fields: [FieldModel(id: UUID(), name: "F", createdAt: Date(timeIntervalSince1970: 0), outline: [],
                                              rectangle: corners, source: .trained, observationCount: 1)])
        let update = LiveMatchUpdate(sequence: 1, timestamp: Date(timeIntervalSince1970: 0), elapsed: 1, distanceMeters: 1, onPitch: true)
        let match = UUID()
        let operations: [(String, @Sendable (APIClient) async throws -> Void)] = [
            ("sessions", { _ = try await $0.post(matches: []) }),
            ("fields", { _ = try await $0.post(fields: []) }),
            ("live", { try await $0.postLive(update, matchUUID: match, teamCode: "ABC123") }),
            ("create", { _ = try await $0.createTeam(name: "T", idempotencyKey: UUID()) }),
            ("join", { _ = try await $0.joinTeam(code: "ABC123") }),
            ("leave", { try await $0.leaveTeam(code: "ABC123") }),
            ("teams", { _ = try await $0.deviceTeams() }),
            ("team", { _ = try await $0.team(code: "ABC123") }),
            ("stats", { _ = try await $0.teamStats(code: "ABC123") }),
            ("report", { _ = try await $0.report(.teamMember(memberID: "m", name: "N"), teamCode: "ABC123", reason: .other, note: nil) }),
            ("blocks", { _ = try await $0.blocks() }),
            ("block", { _ = try await $0.block(memberID: "m") }),
            ("receipt", { try await $0.postReceipt(jws: "x") }),
            ("entitlements", { _ = try await $0.entitlements() }),
            ("export", { _ = try await $0.exportData() }),
            ("delete", { _ = try await $0.requestDeletion() }),
            ("consent", { try await $0.postConsent(guardianName: "G") }),
        ]
        for (name, operation) in operations {
            do {
                try await registrar.perform { try await operation($0) }
                XCTFail("\(name) was sent")
            } catch DeviceRegistrationError.notPermitted {
            }
        }
        do { _ = try await registrar.ensureRegistered(); XCTFail("registered") } catch DeviceRegistrationError.notPermitted {}
        await queue.flush()
        XCTAssertTrue(RoutedURLProtocol.requests.isEmpty, "no request at all: \(RoutedURLProtocol.requests.map { $0.request.url?.path ?? "" })")
        XCTAssertEqual(queue.pending.count, 2, "both still queued")

        permission.value = true
        queue.makeDue()   // the tries above backed it off
        queue.makeDue()   // the refused tries above backed it off
        let remaining = await queue.flush()
        XCTAssertEqual(remaining, 0)
        XCTAssertEqual(RoutedURLProtocol.requests.count, 2, "now the queue goes out")
    }
}
