import XCTest
@testable import MatchTrackerKit

/// A deletion the server hasn't answered, asked again the way the app does: a registrar behind the
/// app's own gate, then new objects as after a relaunch.
final class ServerDeletionRetryTests: XCTestCase {
    private final class Clock: @unchecked Sendable { var now = Date(timeIntervalSince1970: 1_000_000) }

    private let deviceID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
    private let clock = Clock()
    private var defaults: UserDefaults!
    private var directory: URL!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: "deletion-retry-\(UUID().uuidString)")!
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("deletion-retry-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    /// What the app does at launch.
    private func launch(store: MemoryCredentialStore, attestation: StubAttestation = StubAttestation()) -> (registrar: DeviceRegistrar, deletion: ServerDataDeletion?) {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RoutedURLProtocol.self]
        let defaults = defaults!
        let clock = clock
        let registrar = DeviceRegistrar(baseURL: { URL(string: "https://example.test")! }, attestation: attestation, store: store,
                                        isPermitted: { ServerDataDeletion.allowsSending(in: defaults, isServerDeletion: $0) },
                                        session: URLSession(configuration: config), now: { clock.now }, jitter: { 1 })
        guard registrar.canRequestServerDeletion else { return (registrar, nil) }
        let deletion = ServerDataDeletion(defaults: defaults, queue: UploadQueue(directory: directory, client: registrar),
                                          now: { clock.now }) {
            try await registrar.perform(isServerDeletion: true) { try await $0.requestDeletion() }
        }
        return (registrar, deletion)
    }

    private func deletions() -> Int { RoutedURLProtocol.requests.filter { $0.request.httpMethod == "DELETE" }.count }

    /// A server that answers the first `failures` deletions with a 503, then 202. Registration works.
    private func server(failing failures: Int) {
        let asked = Counter()
        RoutedURLProtocol.reset { request, _ in
            let path = request.url?.path ?? ""
            if path == "/devices/challenge" { return .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#) }
            if path.hasSuffix("/secret") { return .init(status: 201, body: #"{"secret":"issued"}"#) }
            if request.httpMethod == "DELETE" { return asked.next() <= failures ? .init(status: 503, body: "{}") : .init(status: 202, body: "{}") }
            return .init(status: 200, body: "{}")
        }
    }

    func testAnUnansweredDeletionIsAskedAgainAfterARelaunch() async throws {
        server(failing: 1)
        let store = MemoryCredentialStore()
        store.secret = "s"
        let first = launch(store: store)
        do { _ = try await XCTUnwrap(first.deletion).run(); XCTFail("no answer") } catch {}
        XCTAssertTrue(ServerDataDeletion.isPending(in: defaults))

        // A relaunch: ordinary calls are held, and the deletion is still asked.
        let relaunched = launch(store: store)
        XCTAssertFalse(relaunched.registrar.canRegister)
        XCTAssertTrue(relaunched.registrar.canRequestServerDeletion)
        let deletion = try XCTUnwrap(relaunched.deletion)
        let tooSoon = await deletion.finishIfPending()
        XCTAssertNil(tooSoon, "the wait after a failure is kept")
        XCTAssertEqual(deletions(), 1)
        clock.now.addTimeInterval(61)
        let outcome = await deletion.finishIfPending()
        XCTAssertEqual(outcome, .deleted(teamEventsRemoved: nil))
        XCTAssertEqual(deletions(), 2)
        XCTAssertFalse(ServerDataDeletion.isPending(in: defaults))
    }

    func testAnUnansweredDeletionOfADeviceWithNoStoredSecretIsAskedAgain() async throws {
        server(failing: 1)
        let store = MemoryCredentialStore()
        let first = launch(store: store)
        do { _ = try await XCTUnwrap(first.deletion).run(); XCTFail("no answer") } catch {}
        XCTAssertTrue(ServerDataDeletion.isPending(in: defaults))
        XCTAssertEqual(deletions(), 1, "registered, then asked")

        store.secret = nil
        let relaunched = launch(store: store)
        clock.now.addTimeInterval(61)
        let relaunchedDeletion = try XCTUnwrap(relaunched.deletion)
        let outcome = await relaunchedDeletion.finishIfPending()
        XCTAssertEqual(outcome, .deleted(teamEventsRemoved: nil))
        XCTAssertEqual(deletions(), 2)
        XCTAssertFalse(ServerDataDeletion.isPending(in: defaults))
    }

    func testThePlayersTapAsksAtOnceWhateverTheWait() async throws {
        server(failing: 1)
        let store = MemoryCredentialStore()
        store.secret = "s"
        do { _ = try await XCTUnwrap(launch(store: store).deletion).run(); XCTFail() } catch {}
        let outcome = try await XCTUnwrap(launch(store: store).deletion).run()
        XCTAssertEqual(outcome, .deleted(teamEventsRemoved: nil))
        XCTAssertEqual(deletions(), 2)
    }

    func testTheWaitBetweenAutomaticTriesGrows() async throws {
        server(failing: 10)
        let store = MemoryCredentialStore()
        store.secret = "s"
        do { _ = try await XCTUnwrap(launch(store: store).deletion).run(); XCTFail() } catch {}
        for expectedWait in [60.0, 120.0] {
            let deletion = try XCTUnwrap(launch(store: store).deletion)
            clock.now.addTimeInterval(expectedWait - 1)
            let before = deletions()
            _ = await deletion.finishIfPending()
            XCTAssertEqual(deletions(), before, "still waiting \(expectedWait)")
            clock.now.addTimeInterval(2)
            _ = await deletion.finishIfPending()
            XCTAssertEqual(deletions(), before + 1)
        }
    }

    func testADeviceThatCannotAttestCannotDelete() {
        let unsupported = StubAttestation(isSupported: false)
        let launched = launch(store: MemoryCredentialStore(), attestation: unsupported)
        XCTAssertNil(launched.deletion)
        XCTAssertFalse(launched.registrar.canRequestServerDeletion)
    }

    func testARefusedSecretIsMendedThenTheDeletionIsSentAgainAfterARelaunch() async throws {
        let asked = Counter()
        RoutedURLProtocol.reset { request, _ in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/secret/rotate") { return .init(status: 200, body: #"{"secret":"new"}"#) }
            guard request.httpMethod == "DELETE" else { return .init(status: 200, body: "{}") }
            if asked.next() == 1 { return .init(status: 503, body: "{}") }
            return request.value(forHTTPHeaderField: "X-Device-Secret") == "new"
                ? .init(status: 202, body: "{}") : .init(status: 401, body: #"{"reason":"device_secret_invalid"}"#)
        }
        let store = MemoryCredentialStore()
        store.secret = "stale"
        do { _ = try await XCTUnwrap(launch(store: store).deletion).run(); XCTFail("no answer") } catch {}
        let deletion = try XCTUnwrap(launch(store: store).deletion)
        clock.now.addTimeInterval(61)
        let outcome = await deletion.finishIfPending()
        XCTAssertEqual(outcome, .deleted(teamEventsRemoved: nil))
        XCTAssertFalse(ServerDataDeletion.isPending(in: defaults))
        XCTAssertEqual(store.secret, "new")
    }

    func testASecretThatStaysRefusedLeavesTheDeletionWaitingAndNeverDeleted() async throws {
        RoutedURLProtocol.reset { request, _ in
            (request.url?.path ?? "").hasSuffix("/secret/rotate")
                ? .init(status: 200, body: #"{"secret":"also-refused"}"#) : .init(status: 403, body: #"{"reason":"device_secret_invalid"}"#)
        }
        let store = MemoryCredentialStore()
        store.secret = "stale"
        for _ in 0..<2 {
            clock.now.addTimeInterval(86_400)
            let deletion = try XCTUnwrap(launch(store: store).deletion)
            do { _ = try await deletion.run(); XCTFail("refused") } catch {
                XCTAssertTrue(ServerDataDeletion.isLastingRefusal(error), "\(error)")
            }
            XCTAssertTrue(ServerDataDeletion.isPending(in: defaults))
            XCTAssertFalse(ServerDataDeletion.awaitsTeamUse(in: defaults))
        }
    }

    func testARevokedDeviceStaysWaitingAndIsToldSo() async throws {
        RoutedURLProtocol.reset { _, _ in .init(status: 403, body: #"{"reason":"device_secret_revoked"}"#) }
        let store = MemoryCredentialStore()
        store.secret = "s"
        for _ in 0..<2 {
            let deletion = try XCTUnwrap(launch(store: store).deletion)
            do { _ = try await deletion.run(); XCTFail("revoked") } catch {
                XCTAssertTrue(ServerDataDeletion.isRevoked(error), "\(error)")
            }
            XCTAssertTrue(ServerDataDeletion.isPending(in: defaults))
        }
    }

    func testADeviceThatCannotRegisterNeverCountsAsDeleted() {
        for error: Error in [DeviceRegistrationError.unsupported, DeviceRegistrationError.revoked, APIError.deviceSecret(.invalid),
                             APIError.deviceSecret(.required), URLError(.timedOut)] {
            XCTAssertFalse(ServerDataDeletion.meansAlreadyGone(error), "\(error)")
        }
        XCTAssertTrue(ServerDataDeletion.meansAlreadyGone(APIError.httpStatus(404)))
        XCTAssertTrue(ServerDataDeletion.meansAlreadyGone(APIError.httpStatus(410)))
    }

    func testAnotherRefusalStaysWaitingAndAsksTheServerAgainOnlyWhenTold() async throws {
        RoutedURLProtocol.reset { _, _ in .init(status: 400, body: #"{"reason":"bad_request"}"#) }
        let store = MemoryCredentialStore()
        store.secret = "s"
        let deletion = try XCTUnwrap(launch(store: store).deletion)
        do { _ = try await deletion.run(); XCTFail() } catch {
            XCTAssertTrue(ServerDataDeletion.isLastingRefusal(error))
        }
        XCTAssertTrue(ServerDataDeletion.isPending(in: defaults))
        XCTAssertFalse(ServerDataDeletion.isLastingRefusal(APIError.httpStatus(429)))
        XCTAssertFalse(ServerDataDeletion.isLastingRefusal(URLError(.timedOut)))
    }
}
