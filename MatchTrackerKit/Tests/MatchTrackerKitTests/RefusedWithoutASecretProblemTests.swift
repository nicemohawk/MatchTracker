import XCTest
@testable import MatchTrackerKit

/// An answer that says nothing about the secret (an old app version, a 401 for some other reason, a
/// server that is down) never makes the phone register again or change who it is, and what is queued
/// stays queued to be sent again.
final class RefusedWithoutASecretProblemTests: XCTestCase {
    private var directory: URL!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("not-a-secret-problem-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private func match() -> MatchPayload {
        MatchPayload(uuid: UUID(), recordedAt: Date(timeIntervalSince1970: 1_700_000_000), events: [], fieldUUID: nil, teamCode: nil, stats: MatchStats())
    }

    func testAnAnswerThatIsNotAboutTheSecretLeavesTheIdentityAndTheQueueAlone() async throws {
        let answers: [(Int, String)] = [
            (426, #"{"reason":"upgrade_required"}"#), (426, "<html>Upgrade Required</html>"),
            (401, #"{"reason":"proxy_authentication_required"}"#), (401, "<html>sign in to the network</html>"),
            (503, "{}"),
        ]
        for (status, body) in answers {
            RoutedURLProtocol.reset { _, _ in .init(status: status, body: body) }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [RoutedURLProtocol.self]
            let store = MemoryCredentialStore()
            store.secret = "the-secret"
            let originalID = store.deviceID
            let registrar = DeviceRegistrar(baseURL: { URL(string: "https://example.test")! }, attestation: StubAttestation(), store: store,
                                            isPermitted: { _ in true }, session: URLSession(configuration: config),
                                            now: { Date(timeIntervalSince1970: 1_000_000) }, jitter: { 1 })
            let queueDirectory = directory.appendingPathComponent("\(status)-\(UUID().uuidString)", isDirectory: true)
            let queue = UploadQueue(directory: queueDirectory, client: registrar)
            try queue.enqueue(match: match())
            _ = await queue.flush()

            let label = "\(status) \(body)"
            XCTAssertEqual(queue.pending.count, 1, "\(label): still queued")
            XCTAssertEqual(store.secret, "the-secret", label)
            XCTAssertEqual(store.deviceID, originalID, label)
            XCTAssertNil(store.backoff, "\(label): nothing about registering failed")
            let paths = RoutedURLProtocol.requests.compactMap { $0.request.url?.path }
            XCTAssertFalse(paths.isEmpty, "\(label): the upload was tried")
            XCTAssertFalse(paths.contains { $0.hasSuffix("/secret") || $0 == "/devices/challenge" }, "\(label): no registration \(paths)")
        }
    }
}
