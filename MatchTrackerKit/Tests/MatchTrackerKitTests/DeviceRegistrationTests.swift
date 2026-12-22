import XCTest
import CryptoKit
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import MatchTrackerKit

// MARK: - Test doubles

/// A server that answers by route, recording every request it sees.
final class RoutedURLProtocol: URLProtocol {
    struct Reply { var status: Int; var body: String }
    typealias Handler = @Sendable (URLRequest, Data?) -> Reply

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handler: Handler = { _, _ in Reply(status: 500, body: "{}") }
    nonisolated(unsafe) private static var seen: [(request: URLRequest, body: Data?)] = []

    static func reset(_ handler: @escaping Handler) {
        lock.lock(); defer { lock.unlock() }
        self.handler = handler
        seen = []
    }

    static var requests: [(request: URLRequest, body: Data?)] {
        lock.lock(); defer { lock.unlock() }
        return seen
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        var body = request.httpBody
        if body == nil, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(buffer, count: count)
            }
            body = data
        }
        Self.lock.lock()
        Self.seen.append((request, body))
        let handler = Self.handler
        Self.lock.unlock()
        let reply = handler(request, body)
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class StubAttestation: DeviceAttestation, @unchecked Sendable {
    let isSupported: Bool
    private let lock = NSLock()
    private var generated = 0
    private(set) var hashes: [Data] = []
    var failNextAttestWith: Error?

    init(isSupported: Bool = true) { self.isSupported = isSupported }

    var keysGenerated: Int { lock.lock(); defer { lock.unlock() }; return generated }

    func generateKey() async throws -> String {
        lock.lock(); defer { lock.unlock() }
        generated += 1
        return "key-\(generated)"
    }

    func attestKey(_ keyID: String, clientDataHash: Data) async throws -> Data {
        lock.lock(); defer { lock.unlock() }
        hashes.append(clientDataHash)
        if let failure = failNextAttestWith { failNextAttestWith = nil; throw failure }
        return Data("attestation-for-\(keyID)".utf8)
    }
}

class MemoryCredentialStore: DeviceCredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storedDeviceID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
    private var storedSecret: String?
    private var storedKeyID: String?
    private var storedBackoff: DeviceRegistrationBackoff?

    var deviceID: UUID { get { lock.withLock { storedDeviceID } } set { lock.withLock { storedDeviceID = newValue } } }
    var secret: String? { get { lock.withLock { storedSecret } } set { lock.withLock { storedSecret = newValue } } }
    var attestKeyID: String? { get { lock.withLock { storedKeyID } } set { lock.withLock { storedKeyID = newValue } } }
    var backoff: DeviceRegistrationBackoff? { get { lock.withLock { storedBackoff } } set { lock.withLock { storedBackoff = newValue } } }
}

/// A store whose Keychain writes silently fail.
final class ForgetfulCredentialStore: MemoryCredentialStore, @unchecked Sendable {
    override var secret: String? { get { nil } set {} }
}

// MARK: - Tests

final class DeviceRegistrationTests: XCTestCase {
    private let clock = Date(timeIntervalSince1970: 1_000_000)
    private let originalDeviceID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!

    private func makeRegistrar(attestation: StubAttestation = StubAttestation(), store: MemoryCredentialStore = MemoryCredentialStore(),
                               allowsUnattested: Bool = false, isPermitted: Bool = true, permitsOnlyServerDeletion: Bool = false,
                               sharedKey: String? = nil,
                               deviceIDChanged: @escaping @Sendable () -> Void = {}) -> DeviceRegistrar {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RoutedURLProtocol.self]
        let now = clock
        return DeviceRegistrar(baseURL: { URL(string: "https://example.test")! }, attestation: attestation, store: store,
                               allowsUnattested: allowsUnattested, isPermitted: { isServerDeletion in isPermitted || (permitsOnlyServerDeletion && isServerDeletion) },
                               sharedKey: { sharedKey }, deviceIDChanged: deviceIDChanged,
                               session: URLSession(configuration: config), now: { now }, jitter: { 1 })
    }

    private func path(_ request: URLRequest) -> String { "\(request.httpMethod ?? "") \(request.url?.path ?? "")" }
    private func paths() -> [String] { RoutedURLProtocol.requests.map { path($0.request) } }
    private func json(_ data: Data?) -> [String: Any] {
        (data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
    }

    /// A server with one secret to give and a challenge to hand out.
    private func healthyServer(secret: String = "s3cret") {
        RoutedURLProtocol.reset { request, _ in
            switch (request.httpMethod ?? "", request.url?.path ?? "") {
            case ("GET", "/devices/challenge"): return .init(status: 200, body: #"{"challenge":"Chal-lenge_1","expires_at":"x"}"#)
            case ("POST", let path) where path.hasSuffix("/secret"): return .init(status: 201, body: #"{"secret":"\#(secret)"}"#)
            default: return .init(status: 200, body: "{}")
            }
        }
    }

    func testHappyPathRegistersOnceAndStoresSecretAndKey() async throws {
        healthyServer()
        let store = MemoryCredentialStore()
        let registrar = makeRegistrar(store: store)

        let secret = try await registrar.ensureRegistered()

        XCTAssertEqual(secret, "s3cret")
        XCTAssertEqual(store.secret, "s3cret")
        XCTAssertEqual(store.attestKeyID, "key-1")
        XCTAssertNil(store.backoff)
        XCTAssertEqual(paths(), ["GET /devices/challenge", "POST /devices/11111111-1111-1111-1111-111111111111/secret"])
        let issue = try XCTUnwrap(RoutedURLProtocol.requests.last)
        XCTAssertEqual(json(issue.body)["key_id"] as? String, "key-1")
        XCTAssertEqual(json(issue.body)["attestation"] as? String, Data("attestation-for-key-1".utf8).base64EncodedString())
        XCTAssertEqual(json(issue.body)["challenge"] as? String, "Chal-lenge_1")
        XCTAssertEqual(issue.request.value(forHTTPHeaderField: "X-Device-ID"), originalDeviceID.uuidString)
        XCTAssertNil(issue.request.value(forHTTPHeaderField: "Authorization"))

        // Already registered: nothing more is asked of the server.
        _ = try await registrar.ensureRegistered()
        XCTAssertEqual(RoutedURLProtocol.requests.count, 2)
    }

    func testClientDataHashIsSHA256OfChallengeUTF8() async throws {
        healthyServer()
        let attestation = StubAttestation()
        _ = try await makeRegistrar(attestation: attestation).ensureRegistered()
        XCTAssertEqual(attestation.hashes, [Data(SHA256.hash(data: Data("Chal-lenge_1".utf8)))])
    }

    func testAlreadyIssuedRotatesWithAFreshAttestation() async throws {
        RoutedURLProtocol.reset { request, _ in
            switch (request.httpMethod ?? "", request.url?.path ?? "") {
            case ("GET", "/devices/challenge"): return .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#)
            case ("POST", let path) where path.hasSuffix("/secret/rotate"): return .init(status: 200, body: #"{"secret":"rotated"}"#)
            case ("POST", let path) where path.hasSuffix("/secret"): return .init(status: 409, body: #"{"reason":"secret_already_issued"}"#)
            default: return .init(status: 500, body: "{}")
            }
        }
        let attestation = StubAttestation()
        let store = MemoryCredentialStore()
        let secret = try await makeRegistrar(attestation: attestation, store: store).ensureRegistered()

        XCTAssertEqual(secret, "rotated")
        XCTAssertEqual(store.deviceID, originalDeviceID, "keeps the device id")
        XCTAssertEqual(paths().filter { $0.hasSuffix("/secret/rotate") }.count, 1)
        let rotate = try XCTUnwrap(RoutedURLProtocol.requests.last)
        XCTAssertNotNil(json(rotate.body)["attestation"])
        XCTAssertNil(rotate.request.value(forHTTPHeaderField: "X-Device-Secret"))
        XCTAssertEqual(attestation.keysGenerated, 2, "each attestation uses a key of its own")
        XCTAssertEqual(store.attestKeyID, "key-2")
    }

    func testInvalidKeyMakesANewKeyAndAttestsAgain() async throws {
        healthyServer()
        let attestation = StubAttestation()
        attestation.failNextAttestWith = DeviceAttestationError.invalidKey
        let store = MemoryCredentialStore()
        _ = try await makeRegistrar(attestation: attestation, store: store).ensureRegistered()
        XCTAssertEqual(attestation.keysGenerated, 2)
        XCTAssertEqual(store.attestKeyID, "key-2")
        XCTAssertEqual(store.secret, "s3cret")
    }

    func testServerSayingAttestationInvalidMakesANewKey() async throws {
        let issued = Counter()
        RoutedURLProtocol.reset { request, _ in
            switch (request.httpMethod ?? "", request.url?.path ?? "") {
            case ("GET", "/devices/challenge"): return .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#)
            case ("POST", _):
                return issued.next() == 1 ? .init(status: 403, body: #"{"reason":"attestation_invalid"}"#) : .init(status: 201, body: #"{"secret":"ok"}"#)
            default: return .init(status: 500, body: "{}")
            }
        }
        let attestation = StubAttestation()
        let store = MemoryCredentialStore()
        _ = try await makeRegistrar(attestation: attestation, store: store).ensureRegistered()
        XCTAssertEqual(attestation.keysGenerated, 2)
        XCTAssertEqual(store.attestKeyID, "key-2")
    }

    func testRevokedSecretStopsWithoutBecomingANewDevice() async throws {
        RoutedURLProtocol.reset { request, _ in
            request.value(forHTTPHeaderField: "X-Device-Secret") == "old"
                ? .init(status: 403, body: #"{"reason":"device_secret_revoked"}"#) : .init(status: 200, body: "{}")
        }
        let store = MemoryCredentialStore()
        store.secret = "old"
        let changed = Counter()
        let registrar = makeRegistrar(store: store, deviceIDChanged: { _ = changed.next() })

        do { try await registrar.perform { try await $0.requestDeletion() }; XCTFail("should be revoked") } catch {
            XCTAssertEqual(error as? DeviceRegistrationError, .revoked)
        }
        XCTAssertEqual(store.deviceID, originalDeviceID, "a banned install doesn't come back as a new device")
        XCTAssertEqual(store.secret, "old")
        XCTAssertEqual(changed.value, 0)
        let isRevoked = await registrar.isRevoked
        XCTAssertTrue(isRevoked)

        // From then on nothing is sent at all.
        let before = RoutedURLProtocol.requests.count
        do { try await registrar.perform { try await $0.requestDeletion() }; XCTFail() } catch {
            XCTAssertEqual(error as? DeviceRegistrationError, .revoked)
        }
        XCTAssertEqual(RoutedURLProtocol.requests.count, before)
    }

    func testRevokedWhileRotatingOrAttestingIsFinalToo() async throws {
        RoutedURLProtocol.reset { request, _ in
            let path = request.url?.path ?? ""
            if path == "/devices/challenge" { return .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#) }
            return .init(status: 403, body: #"{"reason":"device_secret_revoked"}"#)
        }
        let store = MemoryCredentialStore()
        do { _ = try await makeRegistrar(store: store).ensureRegistered(); XCTFail() } catch {
            XCTAssertEqual(error as? DeviceRegistrationError, .revoked)
        }
        XCTAssertEqual(store.deviceID, originalDeviceID)
        XCTAssertNil(store.backoff, "not a transient failure")
    }

    func testTheNoSecretReasonIsDeviceAuthRequired() async throws {
        RoutedURLProtocol.reset { _, _ in .init(status: 401, body: #"{"reason":"device_auth_required"}"#) }
        let client = APIClient(baseURL: URL(string: "https://example.test")!, deviceID: originalDeviceID, session: stubbedSession())
        do { try await client.requestDeletion(); XCTFail() } catch {
            guard case APIError.deviceSecret(.required) = error else { return XCTFail("\(error)") }
        }
    }

    func testCallsRejectedTogetherShareOneRotationAndKeepTheNewSecret() async throws {
        // The server has moved on from s1 for ordinary calls; it lets s1 rotate once, into s2.
        let rotations = Counter()
        RoutedURLProtocol.reset { request, _ in
            let path = request.url?.path ?? ""
            let presented = request.value(forHTTPHeaderField: "X-Device-Secret")
            if path.hasSuffix("/secret/rotate") {
                return presented == "s1" && rotations.next() == 1
                    ? .init(status: 200, body: #"{"secret":"s2"}"#) : .init(status: 403, body: #"{"reason":"device_secret_invalid"}"#)
            }
            return presented == "s2" ? .init(status: 200, body: "{}") : .init(status: 403, body: #"{"reason":"device_secret_invalid"}"#)
        }
        let store = MemoryCredentialStore()
        store.secret = "s1"
        let registrar = makeRegistrar(store: store)

        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<6 { group.addTask { try await registrar.perform { try await $0.requestDeletion() } } }
            try await group.waitForAll()
        }

        XCTAssertEqual(store.secret, "s2")
        XCTAssertEqual(paths().filter { $0.hasSuffix("/secret/rotate") }.count, 1)
        XCTAssertFalse(paths().contains("GET /devices/challenge"), "nothing needed re-earning")
    }

    func testAServerThatKeepsRefusingIsNotRotatedAgainstForEveryCall() async throws {
        RoutedURLProtocol.reset { request, _ in
            (request.url?.path ?? "").hasSuffix("/secret/rotate")
                ? .init(status: 200, body: #"{"secret":"fresh"}"#) : .init(status: 403, body: #"{"reason":"device_secret_invalid"}"#)
        }
        let store = MemoryCredentialStore()
        store.secret = "stale"
        let registrar = makeRegistrar(store: store)

        for _ in 0..<4 { do { try await registrar.perform { try await $0.requestDeletion() }; XCTFail() } catch {} }

        XCTAssertEqual(paths().filter { $0.hasSuffix("/secret/rotate") }.count, 1)
        XCTAssertNotNil(store.backoff)
    }

    func testAForeignRefusalDoesNotWipeTheSecret() async throws {
        RoutedURLProtocol.reset { request, _ in
            (request.url?.path ?? "").hasSuffix("/secret/rotate")
                ? .init(status: 403, body: "<html>Please sign in to the Wi-Fi</html>") : .init(status: 403, body: #"{"reason":"device_secret_invalid"}"#)
        }
        let store = MemoryCredentialStore()
        store.secret = "mine"
        do { try await makeRegistrar(store: store).perform { try await $0.requestDeletion() }; XCTFail() } catch {}
        XCTAssertEqual(store.secret, "mine")
        XCTAssertFalse(paths().contains("GET /devices/challenge"), "no re-attestation either")
        XCTAssertEqual(store.backoff?.failureCount, 1)
    }

    func testNothingWithCredentialsGoesOverPlainHTTP() async throws {
        RoutedURLProtocol.reset { _, _ in .init(status: 200, body: "{}") }
        for url in ["http://example.test", "ftp://example.test", "http://192.168.1.5:8000"] {
            let client = APIClient(baseURL: URL(string: url)!, deviceID: originalDeviceID, deviceSecret: "s", session: stubbedSession())
            do { try await client.requestDeletion(); XCTFail(url) } catch {
                guard case APIError.insecureTransport = error else { return XCTFail("\(error)") }
            }
        }
        XCTAssertTrue(RoutedURLProtocol.requests.isEmpty)
        #if DEBUG
        let local = APIClient(baseURL: URL(string: "http://localhost:8000")!, deviceID: originalDeviceID, deviceSecret: "s", session: stubbedSession())
        try await local.requestDeletion()
        let loopback = APIClient(baseURL: URL(string: "http://127.0.0.1:8000")!, deviceID: originalDeviceID, deviceSecret: "s", session: stubbedSession())
        try await loopback.requestDeletion()
        XCTAssertEqual(RoutedURLProtocol.requests.count, 2)
        #endif
    }

    func testRedirectsOnlyStayOnTheSameHost() {
        let origin = URL(string: "https://api.example.test/devices/x")
        func request(_ url: String) -> URLRequest { URLRequest(url: URL(string: url)!) }
        XCTAssertNotNil(CredentialRedirectGuard.allowedRedirect(request("https://api.example.test/elsewhere"), from: origin))
        XCTAssertNil(CredentialRedirectGuard.allowedRedirect(request("https://evil.test/x"), from: origin))
        XCTAssertNil(CredentialRedirectGuard.allowedRedirect(request("http://api.example.test/x"), from: origin))
        XCTAssertNil(CredentialRedirectGuard.allowedRedirect(request("https://api.example.test:8443/x"), from: origin))
        XCTAssertNil(CredentialRedirectGuard.allowedRedirect(request("https://api.example.test/x"), from: nil))
    }

    func testInvalidSecretRotatesWithTheCurrentOneAndRetriesOnce() async throws {
        RoutedURLProtocol.reset { request, _ in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/secret/rotate") { return .init(status: 200, body: #"{"secret":"new"}"#) }
            return request.value(forHTTPHeaderField: "X-Device-Secret") == "new"
                ? .init(status: 200, body: "{}") : .init(status: 403, body: #"{"reason":"device_secret_invalid"}"#)
        }
        let store = MemoryCredentialStore()
        store.secret = "stale"
        try await makeRegistrar(store: store).perform { try await $0.requestDeletion() }
        XCTAssertEqual(store.secret, "new")
        XCTAssertEqual(paths().count, 3)
    }

    func testSecretThatCannotRotateIsReEarnedByAttestation() async throws {
        RoutedURLProtocol.reset { request, _ in
            let path = request.url?.path ?? ""
            if path == "/devices/challenge" { return .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#) }
            if request.value(forHTTPHeaderField: "X-Device-Secret") == "stale" { return .init(status: 403, body: #"{"reason":"device_secret_invalid"}"#) }
            if path.hasSuffix("/secret/rotate") { return .init(status: 200, body: #"{"secret":"re-earned"}"#) }
            if path.hasSuffix("/secret") { return .init(status: 409, body: #"{"reason":"secret_already_issued"}"#) }
            return request.value(forHTTPHeaderField: "X-Device-Secret") == "re-earned" ? .init(status: 200, body: "{}") : .init(status: 500, body: "{}")
        }
        let store = MemoryCredentialStore()
        store.secret = "stale"
        try await makeRegistrar(store: store).perform { try await $0.requestDeletion() }
        XCTAssertEqual(store.secret, "re-earned")
    }

    func testFailureBacksOffAndIsPersistedAcrossRegistrars() async throws {
        RoutedURLProtocol.reset { _, _ in .init(status: 503, body: #"{"reason":"attestation_unconfigured"}"#) }
        let store = MemoryCredentialStore()
        do { _ = try await makeRegistrar(store: store).ensureRegistered(); XCTFail("should fail") } catch {}
        // Delay is 30s, jitter pinned to 1 → the whole 30s.
        XCTAssertEqual(store.backoff, DeviceRegistrationBackoff(failureCount: 1, nextAttempt: clock.addingTimeInterval(30)))

        // A relaunch (a new registrar on the same store) waits it out without asking the server.
        let requestsBefore = RoutedURLProtocol.requests.count
        do {
            _ = try await makeRegistrar(store: store).ensureRegistered()
            XCTFail("should be backing off")
        } catch let error as DeviceRegistrationError {
            XCTAssertEqual(error, .backingOff(until: clock.addingTimeInterval(30)))
        }
        XCTAssertEqual(RoutedURLProtocol.requests.count, requestsBefore)

        // Later, it fails again: the delay doubles.
        store.backoff = DeviceRegistrationBackoff(failureCount: 1, nextAttempt: clock.addingTimeInterval(-1))
        do { _ = try await makeRegistrar(store: store).ensureRegistered() } catch {}
        XCTAssertEqual(store.backoff?.failureCount, 2)
        XCTAssertEqual(store.backoff?.nextAttempt, clock.addingTimeInterval(60))
    }

    func testAppleServerUnavailableBacksOffWithoutDowngrading() async throws {
        healthyServer()
        let attestation = StubAttestation()
        attestation.failNextAttestWith = DeviceAttestationError.serverUnavailable
        let store = MemoryCredentialStore()
        do { _ = try await makeRegistrar(attestation: attestation, store: store).ensureRegistered(); XCTFail() } catch {
            XCTAssertEqual(error as? DeviceAttestationError, .serverUnavailable)
        }
        XCTAssertNil(store.secret)
        XCTAssertEqual(store.backoff?.failureCount, 1)
        XCTAssertFalse(paths().contains { $0.hasSuffix("/secret") }, "never falls back to an unattested request")
    }

    func testUnsupportedDeviceMakesNoNetworkCallEvenWithASharedKey() async throws {
        healthyServer()
        let registrar = makeRegistrar(attestation: StubAttestation(isSupported: false), sharedKey: "shared")
        do {
            try await registrar.perform { try await $0.requestDeletion() }
            XCTFail("should be unavailable")
        } catch {
            XCTAssertEqual(error as? DeviceRegistrationError, .unsupported)
        }
        XCTAssertTrue(RoutedURLProtocol.requests.isEmpty)
    }

    func testWhileADeletionWaitsOnlyTheDeletionIsSent() async throws {
        healthyServer()
        let store = MemoryCredentialStore()
        store.secret = "already-registered"
        let registrar = makeRegistrar(store: store, isPermitted: false, permitsOnlyServerDeletion: true)
        do {
            try await registrar.perform { try await $0.exportData() }
            XCTFail("held")
        } catch {
            XCTAssertEqual(error as? DeviceRegistrationError, .notPermitted)
        }
        XCTAssertTrue(RoutedURLProtocol.requests.isEmpty)
        try await registrar.perform(isServerDeletion: true) { try await $0.requestDeletion() }
        XCTAssertEqual(paths().filter { $0.hasPrefix("DELETE") }.count, 1)
    }

    func testADeletionThatTheServerTurnsAwayForItsSecretIsMendedAndSentAgain() async throws {
        RoutedURLProtocol.reset { request, _ in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/secret/rotate") { return .init(status: 200, body: #"{"secret":"new"}"#) }
            return request.value(forHTTPHeaderField: "X-Device-Secret") == "new"
                ? .init(status: 202, body: "{}") : .init(status: 403, body: #"{"reason":"device_secret_invalid"}"#)
        }
        let store = MemoryCredentialStore()
        store.secret = "stale"
        try await makeRegistrar(store: store, isPermitted: false, permitsOnlyServerDeletion: true)
            .perform(isServerDeletion: true) { try await $0.requestDeletion() }
        XCTAssertEqual(paths().filter { $0.hasPrefix("DELETE") }.count, 2)
        XCTAssertEqual(store.secret, "new")
    }

    func testTheDeletionAnswerSaysHowManyTeamEventsWereRemoved() async throws {
        RoutedURLProtocol.reset { _, _ in .init(status: 202, body: #"{"deletion_id":"d","deleted_team_events":7}"#) }
        let store = MemoryCredentialStore()
        store.secret = "s"
        let removed = try await makeRegistrar(store: store).perform(isServerDeletion: true) { try await $0.requestDeletion() }
        XCTAssertEqual(removed, 7)
    }

    func testWhenNothingMayBeSentNoRequestIsMadeEvenWithASecretAndASharedKey() async throws {
        healthyServer()
        let store = MemoryCredentialStore()
        store.secret = "already-registered"
        let registrar = makeRegistrar(store: store, isPermitted: false, sharedKey: "shared")
        XCTAssertFalse(registrar.canRegister)
        do {
            try await registrar.perform { try await $0.requestDeletion() }
            XCTFail("should not be permitted")
        } catch {
            XCTAssertEqual(error as? DeviceRegistrationError, .notPermitted)
        }
        do {
            try await registrar.ensureRegistered()
            XCTFail("should not be permitted")
        } catch {
            XCTAssertEqual(error as? DeviceRegistrationError, .notPermitted)
        }
        XCTAssertTrue(RoutedURLProtocol.requests.isEmpty)
    }

    func testDebugBuildRegistersUnattestedWithAnEmptyBody() async throws {
        healthyServer()
        let store = MemoryCredentialStore()
        let attestation = StubAttestation(isSupported: false)
        _ = try await makeRegistrar(attestation: attestation, store: store, allowsUnattested: true).ensureRegistered()
        XCTAssertEqual(paths(), ["POST /devices/11111111-1111-1111-1111-111111111111/secret"])
        XCTAssertEqual(json(RoutedURLProtocol.requests[0].body).count, 0)
        XCTAssertEqual(attestation.keysGenerated, 0)
        XCTAssertEqual(store.secret, "s3cret")
    }

    func testRegisteredDeviceSendsNoAuthorizationHeader() async throws {
        healthyServer()
        let store = MemoryCredentialStore()
        store.secret = "mine"
        try await makeRegistrar(store: store, sharedKey: "shared").perform { try await $0.requestDeletion() }
        let request = try XCTUnwrap(RoutedURLProtocol.requests.last).request
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Device-Secret"), "mine")
    }

    func testWithoutASecretYetTheSharedKeyStillWorks() async throws {
        RoutedURLProtocol.reset { request, _ in
            (request.url?.path ?? "").hasPrefix("/devices/challenge") || (request.url?.path ?? "").hasSuffix("/secret")
                ? .init(status: 503, body: "{}") : .init(status: 200, body: "{}")
        }
        try await makeRegistrar(sharedKey: "shared").perform { try await $0.requestDeletion() }
        let request = try XCTUnwrap(RoutedURLProtocol.requests.last).request
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "APIKey shared")
        XCTAssertNil(request.value(forHTTPHeaderField: "X-Device-Secret"))
    }

    // MARK: Teams

    func testCreateTeamSendsTheSameIdempotencyKeyOnRetry() async throws {
        let attempts = Counter()
        RoutedURLProtocol.reset { _, _ in
            attempts.next() == 1 ? .init(status: 503, body: "{}")
                : .init(status: 201, body: #"{"team":{"code":"AB12CD34","name":"Red Dragons","requires_consent":false}}"#)
        }
        let client = APIClient(baseURL: URL(string: "https://example.test")!, deviceID: originalDeviceID, deviceSecret: "s", session: stubbedSession())
        let key = UUID()
        do { _ = try await client.createTeam(name: "Red Dragons", idempotencyKey: key); XCTFail() } catch {
            guard case APIError.httpStatus(503) = error else { return XCTFail("\(error)") }
        }
        let created = try await client.createTeam(name: "Red Dragons", idempotencyKey: key)

        XCTAssertEqual(created, TeamCreated(code: "AB12CD34", name: "Red Dragons"))
        let sent = RoutedURLProtocol.requests
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent.map { $0.request.value(forHTTPHeaderField: "Idempotency-Key") }, [key.uuidString, key.uuidString])
        XCTAssertEqual(json(sent[1].body)["name"] as? String, "Red Dragons")
        XCTAssertNil(json(sent[1].body)["code"], "the server picks the code")
    }

    func testJoiningAnUnknownCodeIsATypedError() async throws {
        RoutedURLProtocol.reset { _, _ in .init(status: 404, body: #"{"reason":"team_not_found"}"#) }
        let client = APIClient(baseURL: URL(string: "https://example.test")!, deviceID: originalDeviceID, deviceSecret: "s", session: stubbedSession())
        do { try await client.joinTeam(code: "NOPE"); XCTFail() } catch {
            guard case APIError.teamNotFound = error else { return XCTFail("\(error)") }
        }
        // Other 404s stay plain status errors.
        RoutedURLProtocol.reset { _, _ in .init(status: 404, body: #"{"reason":"something_else"}"#) }
        do { try await client.joinTeam(code: "NOPE"); XCTFail() } catch {
            guard case APIError.httpStatus(404) = error else { return XCTFail("\(error)") }
        }
    }

    // MARK: Team code migration

    func testMigrationSwapsTheCodeEverywhereItWasHeld() {
        let memberships = [TeamMembership(code: "OLD123", name: "Reds", captainName: "Ben", isCoach: true, joinedAt: Date(timeIntervalSince1970: 5)),
                           TeamMembership(code: "OTHER1", name: "Blues", captainName: "Maya")]
        let outcome = TeamCodeMigration.apply(TeamCreated(code: "NEW12345", name: "Reds"), replacing: "OLD123",
                                              memberships: memberships, teamCode: "OLD123", viewedTeam: "OLD123")
        XCTAssertEqual(outcome.memberships.map(\.code), ["NEW12345", "OTHER1"])
        XCTAssertEqual(outcome.memberships[0].captainName, "Ben")
        XCTAssertTrue(outcome.memberships[0].isCoach)
        XCTAssertEqual(outcome.memberships[0].joinedAt, Date(timeIntervalSince1970: 5))
        XCTAssertEqual(outcome.teamCode, "NEW12345")
        XCTAssertEqual(outcome.viewedTeam, "NEW12345")
        XCTAssertEqual(outcome.change, TeamCodeChange(oldCode: "OLD123", newCode: "NEW12345", teamName: "Reds"))
    }

    func testMigrationLeavesTheCurrentTeamAloneWhenAnotherWasMigrated() {
        let memberships = [TeamMembership(code: "OLD123"), TeamMembership(code: "KEEP99")]
        let outcome = TeamCodeMigration.apply(TeamCreated(code: "NEW12345", name: nil), replacing: "OLD123",
                                              memberships: memberships, teamCode: "KEEP99", viewedTeam: "KEEP99")
        XCTAssertEqual(outcome.teamCode, "KEEP99")
        XCTAssertEqual(outcome.viewedTeam, "KEEP99")
    }

    func testOnlyTheCaptainRecreatesATeam() {
        XCTAssertTrue(TeamCodeMigration.startedHere(TeamMembership(code: "A", captainName: "Ben"), playerName: " Ben "))
        XCTAssertFalse(TeamCodeMigration.startedHere(TeamMembership(code: "A", captainName: "Maya"), playerName: "Ben"))
        XCTAssertFalse(TeamCodeMigration.startedHere(TeamMembership(code: "A"), playerName: "Ben"))
        XCTAssertFalse(TeamCodeMigration.startedHere(TeamMembership(code: "A", captainName: ""), playerName: ""))
    }

    func testARecordedOriginBeatsTheNameGuess() {
        // Joined through an invite whose captain happens to share the player's name.
        XCTAssertFalse(TeamCodeMigration.startedHere(TeamMembership(code: "A", captainName: "Ben", startedHere: false), playerName: "Ben"))
        XCTAssertTrue(TeamCodeMigration.startedHere(TeamMembership(code: "A", startedHere: true), playerName: "Ben"))
        let data = try! JSONEncoder().encode(TeamMembership(code: "A", startedHere: true))
        XCTAssertEqual(try JSONDecoder().decode(TeamMembership.self, from: data).startedHere, true)
        XCTAssertNil(try JSONDecoder().decode(TeamMembership.self, from: Data(#"{"code":"A"}"#.utf8)).startedHere)
    }

    func testQueuedMatchesFollowATeamToItsNewCode() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("queue-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = UploadQueue(directory: directory, client: makeRegistrar())
        func payload(team: String?) -> MatchPayload {
            MatchPayload(uuid: UUID(), recordedAt: Date(timeIntervalSince1970: 1), coordinates: [], events: [], fieldUUID: nil, teamCode: team, stats: MatchStats(totalDistanceMeters: 1))
        }
        try queue.enqueue(match: payload(team: "OLD123"))
        try queue.enqueue(match: payload(team: "KEEP99"))

        queue.replaceTeamCode("OLD123", with: "NEW12345")

        let codes = Set(queue.pending.compactMap { item in
            (try? { () -> MatchPayload in
                let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
                return try decoder.decode(MatchPayload.self, from: item.payloadJSON)
            }())?.teamCode
        })
        XCTAssertEqual(codes, ["NEW12345", "KEEP99"])
        // And it was written through, so a relaunch sees the same.
        XCTAssertEqual(UploadQueue(directory: directory, client: makeRegistrar()).pending.count, 2)
    }

    func testASecretTheStoreCannotKeepIsAFailureNotASuccess() async throws {
        healthyServer()
        let store = ForgetfulCredentialStore()
        do { _ = try await makeRegistrar(store: store).ensureRegistered(); XCTFail() } catch {
            XCTAssertEqual(error as? DeviceRegistrationError, .storageFailed)
        }
        XCTAssertEqual(store.backoff?.failureCount, 1, "backs off instead of attesting again on every call")
        let before = RoutedURLProtocol.requests.count
        do { _ = try await makeRegistrar(store: store).ensureRegistered(); XCTFail() } catch {
            XCTAssertEqual(error as? DeviceRegistrationError, .backingOff(until: clock.addingTimeInterval(30)))
        }
        XCTAssertEqual(RoutedURLProtocol.requests.count, before)
    }

    // MARK: Support

    private func stubbedSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RoutedURLProtocol.self]
        return URLSession(configuration: config)
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    @discardableResult func next() -> Int { lock.withLock { count += 1; return count } }
    var value: Int { lock.withLock { count } }
}
