import XCTest
import CryptoKit
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import MatchTrackerKit

// MARK: - Test doubles

/// A server that answers by route, recording every request it sees.
final class RoutedURLProtocol: URLProtocol {
    struct Reply {
        var status: Int; var body: String; var headers: [String: String] = [:]
        /// Instead of an answer: the request fails before reaching a server.
        var transportFailure: URLError.Code?
        static func failing(_ code: URLError.Code) -> Reply { Reply(status: 0, body: "", transportFailure: code) }
    }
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
        if let code = reply.transportFailure {
            client?.urlProtocol(self, didFailWithError: URLError(code))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!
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
    private var storedDeviceID: UUID? = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
    private var storedLocked = false
    private var storedRestored = false
    private var storedStop: RegistrationStop?
    private var storedSecret: String?
    private var storedKeyID: String?
    private var storedBackoff: DeviceRegistrationBackoff?
    private var storedPending: PendingSecretRequest?

    var deviceID: UUID? { get { lock.withLock { storedDeviceID } } set { lock.withLock { storedDeviceID = newValue } } }
    var isLocked: Bool { get { lock.withLock { storedLocked } } set { lock.withLock { storedLocked = newValue } } }
    var restoredFromAnotherPhone: Bool { get { lock.withLock { storedRestored } } set { lock.withLock { storedRestored = newValue } } }
    var registrationStop: RegistrationStop? { get { lock.withLock { storedStop } } set { lock.withLock { storedStop = newValue } } }
    func forgetIdentity() { lock.withLock { storedDeviceID = nil; storedSecret = nil; storedKeyID = nil; storedBackoff = nil; storedRestored = false; storedPending = nil; storedStop = nil } }
    var pendingSecretRequest: PendingSecretRequest? { get { lock.withLock { storedPending } } set { lock.withLock { storedPending = newValue } } }
    var secret: String? { get { lock.withLock { storedSecret } } set { lock.withLock { storedSecret = newValue } } }
    var attestKeyID: String? { get { lock.withLock { storedKeyID } } set { lock.withLock { storedKeyID = newValue } } }
    var backoff: DeviceRegistrationBackoff? { get { lock.withLock { storedBackoff } } set { lock.withLock { storedBackoff = newValue } } }
    var secretState: DeviceSecretState { isLocked ? .unavailable : (secret == nil ? .missing : .found) }
}

/// A store whose Keychain writes silently fail.
final class ForgetfulCredentialStore: MemoryCredentialStore, @unchecked Sendable {
    override var secret: String? { get { nil } set {} }
}

/// A store whose Keychain can't be read, as before the first unlock.
final class LockedCredentialStore: MemoryCredentialStore, @unchecked Sendable {
    override var secret: String? { get { nil } set {} }
    override var secretState: DeviceSecretState { .unavailable }
}

// MARK: - Tests

final class DeviceRegistrationTests: XCTestCase {
    private let clock = Date(timeIntervalSince1970: 1_000_000)
    private let originalDeviceID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!

    private func makeRegistrar(attestation: StubAttestation = StubAttestation(), store: MemoryCredentialStore = MemoryCredentialStore(),
                               allowsUnattested: Bool = false, isPermitted: Bool = true, permitsOnlyServerDeletion: Bool = false,
                               permission: (@Sendable (_ isServerDeletion: Bool) -> Bool)? = nil,
                               deviceIDChanged: @escaping @Sendable () -> Void = {},
                               build: String = "100") -> DeviceRegistrar {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RoutedURLProtocol.self]
        let now = clock
        return DeviceRegistrar(baseURL: { URL(string: "https://example.test")! }, attestation: attestation, store: store,
                               allowsUnattested: allowsUnattested, isPermitted: permission ?? { isServerDeletion in isPermitted || (permitsOnlyServerDeletion && isServerDeletion) },
                               deviceIDChanged: deviceIDChanged, buildID: { build },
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

    func testAnIdTheServerWontRegisterIsReplacedOnce() async throws {
        RoutedURLProtocol.reset { request, _ in
            switch (request.httpMethod ?? "", request.url?.path ?? "") {
            case ("GET", "/devices/challenge"): return .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#)
            case ("POST", let path) where path.contains(self.originalDeviceID.uuidString) && path.hasSuffix("/secret"):
                return .init(status: 409, body: #"{"reason":"secret_already_issued"}"#)
            case ("POST", let path) where path.hasSuffix("/secret"): return .init(status: 201, body: #"{"secret":"fresh"}"#)
            default: return .init(status: 500, body: "{}")
            }
        }
        let attestation = StubAttestation()
        let store = MemoryCredentialStore()
        let changed = Counter()
        let secret = try await makeRegistrar(attestation: attestation, store: store, deviceIDChanged: { _ = changed.next() }).ensureRegistered()

        XCTAssertEqual(secret, "fresh")
        XCTAssertNotEqual(store.deviceID, originalDeviceID, "this is a new device")
        XCTAssertEqual(changed.value, 1)
        XCTAssertTrue(store.restoredFromAnotherPhone, "marked, so the app can say so")
        XCTAssertEqual(attestation.keysGenerated, 2, "each attestation uses a key of its own")
    }

    func testAReinstallWithItsSecretMakesNoRequestAtAll() async throws {
        healthyServer()
        let store = MemoryCredentialStore()
        store.secret = "kept-in-the-keychain"
        let attestation = StubAttestation()
        let secret = try await makeRegistrar(attestation: attestation, store: store).ensureRegistered()
        XCTAssertEqual(secret, "kept-in-the-keychain")
        XCTAssertEqual(RoutedURLProtocol.requests.count, 0)
        XCTAssertEqual(attestation.keysGenerated, 0)
    }

    func testALockedKeychainRegistersNothingAndChangesNothing() async throws {
        healthyServer()
        let store = MemoryCredentialStore()
        store.isLocked = true
        let registrar = makeRegistrar(store: store)
        do { try await registrar.ensureRegistered(); XCTFail() } catch { XCTAssertEqual(error as? DeviceRegistrationError, .keychainLocked) }
        do { try await registrar.perform { try await $0.requestDeletion() }; XCTFail() } catch { XCTAssertEqual(error as? DeviceRegistrationError, .keychainLocked) }
        XCTAssertEqual(RoutedURLProtocol.requests.count, 0)
        XCTAssertEqual(store.deviceID, originalDeviceID)

        store.deviceID = nil
        store.isLocked = false
        store.deviceID = nil
        do { try await registrar.ensureRegistered(); XCTFail() } catch { XCTAssertEqual(error as? DeviceRegistrationError, .keychainLocked, "no id: nothing is made up") }
    }

    // MARK: Registration that stops

    private func keyAndSecretRequests() -> Int { paths().filter { $0.hasSuffix("/secret") && $0.hasPrefix("POST") }.count }

    func testAnUnrecognised409IsOneAttemptAndThenStopsForGoodUntilAsked() async throws {
        for reply in [#"{"reason":"something_new"}"#, "{}"] {
            RoutedURLProtocol.reset { request, _ in
                (request.url?.path ?? "") == "/devices/challenge" ? .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#)
                    : .init(status: 409, body: reply)
            }
            let attestation = StubAttestation()
            let store = MemoryCredentialStore()
            let registrar = makeRegistrar(attestation: attestation, store: store)
            do { try await registrar.ensureRegistered(); XCTFail() } catch { XCTAssertEqual(error as? DeviceRegistrationError, .stopped) }
            XCTAssertEqual(keyAndSecretRequests(), 1)
            XCTAssertEqual(attestation.keysGenerated, 1, "no new key")
            XCTAssertEqual(store.deviceID, originalDeviceID, "no new id")
            XCTAssertNil(store.backoff, "nothing schedules a retry")
            XCTAssertEqual(store.registrationStop?.build, "100")
            let requestsAfterFirstAttempt = RoutedURLProtocol.requests.count

            // Foreground, background refresh and queued uploads all come through here.
            for _ in 0..<3 {
                do { try await registrar.ensureRegistered(); XCTFail() } catch { XCTAssertEqual(error as? DeviceRegistrationError, .stopped) }
                do { try await registrar.perform { try await $0.requestDeletion() }; XCTFail() } catch { XCTAssertEqual(error as? DeviceRegistrationError, .stopped) }
            }
            // A relaunch: a new registrar over the saved state.
            do { try await makeRegistrar(attestation: attestation, store: store).ensureRegistered(); XCTFail() } catch { XCTAssertEqual(error as? DeviceRegistrationError, .stopped) }
            XCTAssertEqual(RoutedURLProtocol.requests.count, requestsAfterFirstAttempt)
            let stopped = await registrar.isStopped
            XCTAssertTrue(stopped)
        }
    }

    func testOneTapOnTryAgainMakesOneAttempt() async throws {
        RoutedURLProtocol.reset { request, _ in
            (request.url?.path ?? "") == "/devices/challenge" ? .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#)
                : .init(status: 409, body: #"{"reason":"something_new"}"#)
        }
        let store = MemoryCredentialStore()
        let registrar = makeRegistrar(store: store)
        _ = try? await registrar.ensureRegistered()
        XCTAssertEqual(keyAndSecretRequests(), 1)
        do { try await registrar.tryAgain(); XCTFail() } catch { XCTAssertEqual(error as? DeviceRegistrationError, .stopped) }
        XCTAssertEqual(keyAndSecretRequests(), 2, "one tap, one attempt")
        XCTAssertEqual(store.deviceID, originalDeviceID)

        healthyServer()
        let secret = try await registrar.tryAgain()
        XCTAssertEqual(secret, "s3cret")
        XCTAssertNil(store.registrationStop)
    }

    func testAnUpdateClearsAStopOnceAndThenItStaysUnderTheNewBuild() async throws {
        RoutedURLProtocol.reset { request, _ in
            (request.url?.path ?? "") == "/devices/challenge" ? .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#)
                : .init(status: 409, body: #"{"reason":"something_new"}"#)
        }
        let store = MemoryCredentialStore()
        _ = try? await makeRegistrar(store: store, build: "100").ensureRegistered()
        XCTAssertEqual(keyAndSecretRequests(), 1)
        let update = makeRegistrar(store: store, build: "101")
        for _ in 0..<3 { do { try await update.ensureRegistered(); XCTFail() } catch { XCTAssertEqual(error as? DeviceRegistrationError, .stopped) } }
        XCTAssertEqual(keyAndSecretRequests(), 2, "the new build tried once more, and stopped again")
        XCTAssertEqual(store.registrationStop?.build, "101")
    }

    func testAStopAndItsEndArePublishedSoAScreenFollowsWithoutAsking() async throws {
        RoutedURLProtocol.reset { request, _ in
            (request.url?.path ?? "") == "/devices/challenge" ? .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#)
                : .init(status: 409, body: #"{"reason":"something_new"}"#)
        }
        let heard = Counter()
        let observer = NotificationCenter.default.addObserver(forName: .registrationStopChanged, object: nil, queue: nil) { _ in _ = heard.next() }
        defer { NotificationCenter.default.removeObserver(observer) }
        let registrar = makeRegistrar(store: MemoryCredentialStore())
        _ = try? await registrar.ensureRegistered()
        XCTAssertEqual(heard.value, 1, "registration stopped")
        healthyServer()
        _ = try? await registrar.tryAgain()
        XCTAssertEqual(heard.value, 2, "and started again")
    }

    func testAStopDoesNotOutliveTheIdItWasFor() async throws {
        RoutedURLProtocol.reset { request, _ in
            (request.url?.path ?? "") == "/devices/challenge" ? .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#)
                : .init(status: 409, body: #"{"reason":"something_new"}"#)
        }
        let store = MemoryCredentialStore()
        let registrar = makeRegistrar(store: store)
        _ = try? await registrar.ensureRegistered()
        var stopped = await registrar.isStopped
        XCTAssertTrue(stopped)

        // A different id (a deletion, or an identity that was forgotten): the stop doesn't carry over.
        store.deviceID = UUID()
        stopped = await registrar.isStopped
        XCTAssertFalse(stopped)
        healthyServer()
        let secret = try await registrar.ensureRegistered()
        XCTAssertEqual(secret, "s3cret", "registered under the new id, not refused untried")
        XCTAssertNil(store.registrationStop)

        // And forgetting the identity clears it outright.
        store.registrationStop = RegistrationStop(build: "100", reason: "x")
        store.forgetIdentity()
        XCTAssertNil(store.registrationStop)
    }

    func testAnUpdateNeededAnswerIsItsOwnErrorAndIsTriedAgainOnlyOnceADay() async throws {
        let attempts = Counter()
        RoutedURLProtocol.reset { request, _ in
            if (request.url?.path ?? "") == "/devices/challenge" { return .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#) }
            _ = attempts.next()
            return .init(status: 426, body: "{}")
        }
        let store = MemoryCredentialStore()
        let registrar = makeRegistrar(store: store)
        do { try await registrar.ensureRegistered(); XCTFail() } catch { XCTAssertEqual(error as? DeviceRegistrationError, .updateNeeded) }
        XCTAssertEqual(attempts.value, 1)
        do { try await registrar.ensureRegistered(); XCTFail() } catch { XCTAssertEqual(error as? DeviceRegistrationError, .updateNeeded) }
        XCTAssertEqual(attempts.value, 1, "not asked again within the day")
        let stopped = await registrar.isStopped
        XCTAssertTrue(stopped, "Try Again is there whenever registration is stopped")

        // A day later, by the same build.
        store.registrationStop = store.registrationStop.map { RegistrationStop(build: $0.build, reason: $0.reason, deviceID: $0.deviceID, status: 426, date: clock.addingTimeInterval(-90_000)) }
        _ = try? await registrar.ensureRegistered()
        XCTAssertEqual(attempts.value, 2)
    }

    func testANewDeviceThatIsRefusedTheSameWayStopsInsteadOfBecomingAnother() async throws {
        let issued = Counter()
        RoutedURLProtocol.reset { request, _ in
            if (request.url?.path ?? "") == "/devices/challenge" { return .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#) }
            _ = issued.next()
            return .init(status: 409, body: #"{"reason":"secret_already_issued"}"#)
        }
        let store = MemoryCredentialStore()
        do { try await makeRegistrar(store: store).ensureRegistered(); XCTFail() } catch { XCTAssertEqual(error as? DeviceRegistrationError, .stopped) }
        XCTAssertEqual(issued.value, 2, "the old id, then one new one")
        XCTAssertNotEqual(store.deviceID, originalDeviceID)
        XCTAssertTrue(store.restoredFromAnotherPhone)
        XCTAssertEqual(Set(paths().filter { $0.contains("/secret") }).count, 2)
    }

    func testEveryAnswerHasOneStep() {
        typealias Policy = RegistrationAnswerPolicy
        XCTAssertEqual(Policy.step(status: 400, reason: "attestation_required"), .stop)
        XCTAssertEqual(Policy.step(status: 400, reason: nil), .stop)
        XCTAssertEqual(Policy.step(status: 401, reason: "device_auth_required"), .stop)
        XCTAssertEqual(Policy.step(status: 403, reason: "attestation_invalid"), .newKey)
        XCTAssertEqual(Policy.step(status: 403, reason: "device_secret_revoked"), .stop)
        XCTAssertEqual(Policy.step(status: 403, reason: nil), .stop)
        XCTAssertEqual(Policy.step(status: 404, reason: nil), .retryLater)
        XCTAssertEqual(Policy.step(status: 409, reason: "attest_key_already_registered"), .newKey)
        XCTAssertEqual(Policy.step(status: 409, reason: "challenge_invalid_or_used"), .newChallenge)
        XCTAssertEqual(Policy.step(status: 409, reason: "secret_already_issued"), .newDevice)
        XCTAssertEqual(Policy.step(status: 409, reason: "erasure_in_progress"), .retryLater)
        XCTAssertEqual(Policy.step(status: 409, reason: "never_heard_of_it"), .stop)
        XCTAssertEqual(Policy.step(status: 409, reason: nil), .stop)
        XCTAssertEqual(Policy.step(status: 410, reason: nil), .stop)
        XCTAssertEqual(Policy.step(status: 429, reason: "too_many_outstanding_challenges"), .retryLater)
        for status in [500, 502, 503, 504] { XCTAssertEqual(Policy.step(status: status, reason: "attestation_unconfigured"), .retryLater) }
    }

    func testNoRemedyIsTakenTwiceSoNoTwoCanAlternateForever() {
        typealias Policy = RegistrationAnswerPolicy
        XCTAssertEqual(Policy.step(status: 409, reason: "secret_already_issued", tried: [.newDevice]), .stop)
        XCTAssertEqual(Policy.step(status: 409, reason: "secret_already_issued", tried: [.newDevice, .newKey]), .stop)
        XCTAssertEqual(Policy.step(status: 403, reason: "attestation_invalid", tried: [.newKey]), .retryLater)
        XCTAssertEqual(Policy.step(status: 409, reason: "challenge_invalid_or_used", tried: [.newChallenge]), .retryLater)
        let all: Set<RegistrationStep> = [.newKey, .newChallenge, .newDevice]
        for status in [400, 401, 403, 404, 409, 410, 429, 500, 503] {
            for reason in [nil, "attestation_invalid", "attest_key_already_registered", "challenge_invalid_or_used",
                           "secret_already_issued", "erasure_in_progress", "other"] {
                XCTAssertFalse(all.contains(Policy.step(status: status, reason: reason, tried: all)), "\(status) \(reason ?? "-")")
            }
        }
    }

    func testAnAlreadyRegisteredKeyMakesANewKeyAndNeverTriesTheSameOneTwice() async throws {
        let issued = Counter()
        RoutedURLProtocol.reset { request, _ in
            switch (request.httpMethod ?? "", request.url?.path ?? "") {
            case ("GET", "/devices/challenge"): return .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#)
            case ("POST", _):
                return issued.next() == 1 ? .init(status: 409, body: #"{"reason":"attest_key_already_registered"}"#) : .init(status: 201, body: #"{"secret":"ok"}"#)
            default: return .init(status: 500, body: "{}")
            }
        }
        let attestation = StubAttestation()
        let store = MemoryCredentialStore()
        _ = try await makeRegistrar(attestation: attestation, store: store).ensureRegistered()
        XCTAssertEqual(attestation.keysGenerated, 2)
        XCTAssertEqual(store.attestKeyID, "key-2")
        let attested = RoutedURLProtocol.requests.filter { $0.request.httpMethod == "POST" }.map { json($0.body)["key_id"] as? String }
        XCTAssertEqual(attested, ["key-1", "key-2"])
        XCTAssertEqual(store.deviceID, originalDeviceID)
    }

    func testAServerThatKeepsRefusingKeysIsAskedOnceMoreAndThenLeftAlone() async throws {
        RoutedURLProtocol.reset { request, _ in
            (request.url?.path ?? "") == "/devices/challenge"
                ? .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#) : .init(status: 409, body: #"{"reason":"attest_key_already_registered"}"#)
        }
        let store = MemoryCredentialStore()
        let registrar = makeRegistrar(store: store)
        for _ in 0..<3 { do { _ = try await registrar.ensureRegistered(); XCTFail() } catch {} }
        XCTAssertEqual(paths().filter { $0.hasSuffix("/secret") }.count, 2, "one new key, then it waits out the backoff")
        XCTAssertNotNil(store.backoff)
    }

    func testTooManyChallengesBacksOffForAsLongAsTheServerSaysAndIsNotAskedAgain() async throws {
        RoutedURLProtocol.reset { _, _ in
            .init(status: 429, body: #"{"message":"rate limit exceeded","reason":"too_many_outstanding_challenges"}"#, headers: ["Retry-After": "240"])
        }
        let store = MemoryCredentialStore()
        let registrar = makeRegistrar(store: store)

        do { _ = try await registrar.ensureRegistered(); XCTFail() } catch {
            guard case APIError.rateLimited(retryAfter: 240) = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(store.backoff?.nextAttempt, clock.addingTimeInterval(240), "longer than the 30 seconds it would have waited")

        let requestsBefore = RoutedURLProtocol.requests.count
        for _ in 0..<3 {
            do { _ = try await registrar.ensureRegistered(); XCTFail() } catch let error as DeviceRegistrationError {
                XCTAssertEqual(error, .backingOff(until: clock.addingTimeInterval(240)))
            }
        }
        XCTAssertEqual(RoutedURLProtocol.requests.count, requestsBefore)
    }

    func testAPlainRateLimitWithoutARetryAfterStillBacksOff() async throws {
        RoutedURLProtocol.reset { _, _ in .init(status: 429, body: #"{"message":"rate limit exceeded"}"#) }
        let store = MemoryCredentialStore()
        do { _ = try await makeRegistrar(store: store).ensureRegistered(); XCTFail() } catch {
            guard case APIError.rateLimited(retryAfter: nil) = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(store.backoff, DeviceRegistrationBackoff(failureCount: 1, nextAttempt: clock.addingTimeInterval(30)))
        XCTAssertEqual(paths(), ["GET /devices/challenge"])
    }

    func testASecretTheServerRefusesWith401IsRegisteredForAgainAndNeverLoops() async throws {
        // A server that wants a secret it will never accept: it turns away every call, whatever it carries.
        RoutedURLProtocol.reset { request, _ in
            let path = request.url?.path ?? ""
            if path == "/devices/challenge" { return .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#) }
            if path.hasSuffix("/secret") && request.httpMethod == "POST" {
                // The server won't register this id.
                return path.contains("11111111")
                    ? .init(status: 409, body: #"{"reason":"secret_already_issued"}"#)
                    : .init(status: 201, body: #"{"secret":"registered-again"}"#)
            }
            return .init(status: 401, body: #"{"reason":"device_auth_required"}"#)
        }
        let attestation = StubAttestation()
        let store = MemoryCredentialStore()
        store.secret = "refused"
        let registrar = makeRegistrar(attestation: attestation, store: store)

        do { try await registrar.perform { try await $0.requestDeletion() }; XCTFail() } catch {
            guard case APIError.deviceSecret(.required) = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(paths().filter { $0.hasSuffix("/secret") && $0.hasPrefix("POST") }.count, 2, "the server wouldn't issue a second secret for the id, so it registered once more as a new device")
        XCTAssertEqual(attestation.keysGenerated, 2, "each with an attestation of its own")
        XCTAssertEqual(store.secret, "registered-again")
        XCTAssertNotEqual(store.deviceID, originalDeviceID)

        // Later calls don't register again while the server keeps refusing.
        let requestsBefore = RoutedURLProtocol.requests.count
        for _ in 0..<3 { do { try await registrar.perform { try await $0.requestDeletion() }; XCTFail() } catch {} }
        XCTAssertEqual(paths().filter { $0.hasSuffix("/secret") && $0.hasPrefix("POST") }.count, 2)
        XCTAssertNotNil(store.backoff)
        XCTAssertEqual(RoutedURLProtocol.requests.count - requestsBefore, 3, "one refused call each: no rotation and no registration")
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

    func testRevokedWhileAttestingIsFinalToo() async throws {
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

    func testCallsRejectedTogetherShareOneRegistrationAndKeepTheNewSecret() async throws {
        // The server has moved on from s1: it turns it away, and issues s2 once.
        let registrations = Counter()
        RoutedURLProtocol.reset { request, _ in
            let path = request.url?.path ?? ""
            let presented = request.value(forHTTPHeaderField: "X-Device-Secret")
            if path == "/devices/challenge" { return .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#) }
            if path.hasSuffix("/secret") { _ = registrations.next(); return .init(status: 201, body: #"{"secret":"s2"}"#) }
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
        XCTAssertEqual(registrations.value, 1)
    }

    func testACallThatFindsNoSecretWhileAnotherRegistersWaitsForThatRegistration() async throws {
        let issued = Counter()
        RoutedURLProtocol.reset { request, _ in
            let path = request.url?.path ?? ""
            if path == "/devices/challenge" { return .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#) }
            if path.hasSuffix("/secret") {
                if path.contains("11111111") { return .init(status: 409, body: #"{"reason":"secret_already_issued"}"#) }
                return .init(status: 201, body: #"{"secret":"n\#(issued.next())"}"#)
            }
            return request.value(forHTTPHeaderField: "X-Device-Secret") == "refused"
                ? .init(status: 403, body: #"{"reason":"device_secret_invalid"}"#) : .init(status: 200, body: "{}")
        }
        let store = MemoryCredentialStore()
        store.secret = "refused"
        // The other call comes while the first is still registering.
        let (moments, moment) = AsyncStream.makeStream(of: Task<String, Error>.self)
        let box = RegistrarBox()
        let registrar = makeRegistrar(store: store, deviceIDChanged: { moment.yield(Task { try await box.registrar!.ensureRegistered() }) })
        box.registrar = registrar

        _ = try await registrar.perform { try await $0.requestDeletion() }
        moment.finish()
        var iterator = moments.makeAsyncIterator()
        let other = await iterator.next()
        let secret = try await XCTUnwrap(other).value

        XCTAssertEqual(issued.value, 1)
        XCTAssertEqual(secret, store.secret)
    }

    func testACallAfterStartingAgainIsNotRefusedForTheRegistrationItWaitedFor() async throws {
        let (arrivals, arrival) = AsyncStream.makeStream(of: Void.self)
        let answer = DispatchSemaphore(value: 0)
        RoutedURLProtocol.reset { request, _ in
            let path = request.url?.path ?? ""
            if path == "/devices/challenge" { return .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#) }
            if path.hasSuffix("/secret") {
                guard path.contains("11111111") else { return .init(status: 201, body: #"{"secret":"second"}"#) }
                arrival.yield()
                _ = answer.wait(timeout: .now() + 10)
                return .init(status: 201, body: #"{"secret":"first"}"#)
            }
            return .init(status: 403, body: #"{"reason":"device_secret_invalid"}"#)
        }
        let store = MemoryCredentialStore()
        store.secret = "refused"
        let registrar = makeRegistrar(store: store)
        let first = Task { try? await registrar.perform { try await $0.requestDeletion() } }
        var iterator = arrivals.makeAsyncIterator()
        await iterator.next()

        await registrar.startAsNewDevice(insteadOf: try XCTUnwrap(store.deviceID))
        let other = Task { try await registrar.ensureRegistered() }
        try await Task.sleep(for: .milliseconds(200)) // for the other call to be waiting
        answer.signal()

        let secret = try await other.value
        XCTAssertEqual(secret, "second")
        _ = await first.value
    }

    func testAServerThatKeepsRefusingIsNotRegisteredWithAgainForEveryCall() async throws {
        let registrations = Counter()
        RoutedURLProtocol.reset { request, _ in
            let path = request.url?.path ?? ""
            if path == "/devices/challenge" { return .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#) }
            if path.hasSuffix("/secret") { _ = registrations.next(); return .init(status: 201, body: #"{"secret":"fresh"}"#) }
            return .init(status: 403, body: #"{"reason":"device_secret_invalid"}"#)
        }
        let store = MemoryCredentialStore()
        store.secret = "stale"
        let registrar = makeRegistrar(store: store)

        for _ in 0..<4 { do { try await registrar.perform { try await $0.requestDeletion() }; XCTFail() } catch {} }

        XCTAssertEqual(registrations.value, 1)
        XCTAssertNotNil(store.backoff)
    }

    func testAForeignRefusalDoesNotTouchTheSecret() async throws {
        RoutedURLProtocol.reset { _, _ in .init(status: 403, body: "<html>Please sign in to the Wi-Fi</html>") }
        let store = MemoryCredentialStore()
        store.secret = "mine"
        do { try await makeRegistrar(store: store).perform { try await $0.requestDeletion() }; XCTFail() } catch {}
        XCTAssertEqual(store.secret, "mine")
        XCTAssertFalse(paths().contains("GET /devices/challenge"), "no registration either")
        XCTAssertNil(store.backoff)
    }

    func testAStatusThatSaysNothingAboutTheSecretNeverStartsRegistration() async throws {
        for (status, body) in [(426, #"{"reason":"upgrade_required"}"#), (401, #"{"reason":"token_expired"}"#), (401, "<html></html>"), (503, "")] {
            RoutedURLProtocol.reset { _, _ in .init(status: status, body: body) }
            let store = MemoryCredentialStore()
            store.secret = "mine"
            let registrar = makeRegistrar(store: store)
            do { try await registrar.perform { try await $0.requestDeletion() }; XCTFail("\(status)") } catch {}
            XCTAssertEqual(store.secret, "mine", "\(status)")
            XCTAssertEqual(store.deviceID, originalDeviceID, "\(status)")
            XCTAssertEqual(paths().count, 1, "\(status): nothing but the call itself")
            XCTAssertNil(store.backoff, "\(status)")
        }
    }

    func testAnAnswerThatIsNotDefiniteLeavesTheRefusedSecretInPlace() async throws {
        for registrationAnswer in [(503, #"{"reason":"attestation_unconfigured"}"#), (429, "{}"), (500, "")] {
            RoutedURLProtocol.reset { request, _ in
                (request.url?.path ?? "") == "/devices/challenge"
                    ? .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#)
                    : (request.url?.path ?? "").hasSuffix("/secret")
                    ? .init(status: registrationAnswer.0, body: registrationAnswer.1)
                    : .init(status: 403, body: #"{"reason":"device_secret_invalid"}"#)
            }
            let store = MemoryCredentialStore()
            store.secret = "stale"
            do { try await makeRegistrar(store: store).perform { try await $0.requestDeletion() }; XCTFail() } catch {}
            XCTAssertEqual(store.secret, "stale", "\(registrationAnswer.0)")
            XCTAssertEqual(store.deviceID, originalDeviceID)
        }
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

    func testTheSessionTheAppMakesRefusesARedirectToAnotherHost() {
        let session = APIClient.makeSession()
        let guardian = session.delegate as? CredentialRedirectGuard
        XCTAssertNotNil(guardian, "the guard is the session's delegate")
        let task = session.dataTask(with: URLRequest(url: URL(string: "https://api.example.test/devices/x")!))
        let redirect = HTTPURLResponse(url: task.originalRequest!.url!, statusCode: 302, httpVersion: nil, headerFields: nil)!
        var followed: [String: Bool] = [:]
        for target in ["https://api.example.test/elsewhere", "https://evil.test/x"] {
            guardian?.urlSession(session, task: task, willPerformHTTPRedirection: redirect, newRequest: URLRequest(url: URL(string: target)!)) {
                followed[target] = $0 != nil
            }
        }
        XCTAssertEqual(followed, ["https://api.example.test/elsewhere": true, "https://evil.test/x": false])
    }

    func testASecretTheServerTurnsAwayIsReplacedByRegisteringAgainAndTheCallRepeatedOnce() async throws {
        RoutedURLProtocol.reset { request, _ in
            let path = request.url?.path ?? ""
            if path == "/devices/challenge" { return .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#) }
            if request.value(forHTTPHeaderField: "X-Device-Secret") == "stale" { return .init(status: 403, body: #"{"reason":"device_secret_invalid"}"#) }
            if path.hasSuffix("/secret") { return .init(status: 201, body: #"{"secret":"re-earned"}"#) }
            return request.value(forHTTPHeaderField: "X-Device-Secret") == "re-earned" ? .init(status: 200, body: "{}") : .init(status: 500, body: "{}")
        }
        let store = MemoryCredentialStore()
        store.secret = "stale"
        try await makeRegistrar(store: store).perform { try await $0.requestDeletion() }
        XCTAssertEqual(store.secret, "re-earned")
        XCTAssertEqual(paths().filter { $0.hasPrefix("DELETE") }.count, 2, "the call was repeated once")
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

    func testUnsupportedDeviceMakesNoNetworkCall() async throws {
        healthyServer()
        let registrar = makeRegistrar(attestation: StubAttestation(isSupported: false))
        do {
            try await registrar.perform { try await $0.requestDeletion() }
            XCTFail("should be unavailable")
        } catch {
            XCTAssertEqual(error as? DeviceRegistrationError, .unsupported)
        }
        XCTAssertTrue(RoutedURLProtocol.requests.isEmpty)
    }

    func testExportingNeverRunsAsANewDevice() async throws {
        // The stored secret is turned away, and the server won't register this id again.
        RoutedURLProtocol.reset { request, _ in
            let path = request.url?.path ?? ""
            if path == "/devices/challenge" { return .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#) }
            if path.hasSuffix("/secret"), request.httpMethod == "POST" {
                return path.contains("11111111") ? .init(status: 409, body: #"{"reason":"secret_already_issued"}"#)
                    : .init(status: 201, body: #"{"secret":"new-device-secret"}"#)
            }
            return .init(status: 401, body: #"{"reason":"device_secret_invalid"}"#)
        }
        let store = MemoryCredentialStore()
        store.secret = "kept"
        do {
            _ = try await makeRegistrar(store: store).perform(requiringSameDevice: true) { try await $0.exportData() }
            XCTFail("a new device has nothing to export")
        } catch {
            XCTAssertEqual(error as? DeviceRegistrationError, .identityChanged)
        }
        XCTAssertEqual(store.deviceID, originalDeviceID, "the phone didn't become a new device")
        XCTAssertEqual(store.secret, "kept", "nothing was wiped")
        XCTAssertEqual(paths().filter { $0.hasSuffix("/secret") }.count, 1, "no registration as another device")
    }

    func testADeletionForAnEarlierDeviceIdSendsNothingAndStaysUnconfirmed() async throws {
        healthyServer()
        let defaults = UserDefaults(suiteName: "identity-\(UUID().uuidString)")!
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("identity-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let store = MemoryCredentialStore()
        store.secret = "s"
        let registrar = makeRegistrar(store: store)
        let deletion = ServerDataDeletion(defaults: defaults, queue: UploadQueue(directory: directory, client: registrar),
                                          deviceID: { store.deviceID }) { throw URLError(.timedOut) }
        do { _ = try await deletion.run(); XCTFail() } catch {}
        XCTAssertTrue(ServerDataDeletion.isPending(in: defaults))

        // Later this install is a different device: an answer for that one confirms nothing about the first.
        store.deviceID = UUID()
        let requests = Counter()
        let later = ServerDataDeletion(defaults: defaults, queue: UploadQueue(directory: directory, client: registrar),
                                       deviceID: { store.deviceID }) { requests.next(); return DeviceDeletion() }
        do { _ = try await later.run(); XCTFail() } catch {
            XCTAssertEqual(error as? DeviceRegistrationError, .identityChanged)
        }
        XCTAssertEqual(requests.value, 0)
        XCTAssertTrue(ServerDataDeletion.isPending(in: defaults), "still unconfirmed, and everything else stays held")
        XCTAssertFalse(ServerDataDeletion.allowsSending(in: defaults, isServerDeletion: false))
    }

    func testAnErasureThatIsStillRunningKeepsOnlyTheDeletionGoingUntilItAnswers() async throws {
        let answers = Counter()
        RoutedURLProtocol.reset { request, _ in
            guard request.httpMethod == "DELETE" else { return .init(status: 409, body: #"{"reason":"erasure_in_progress"}"#) }
            return answers.next() < 3 ? .init(status: 409, body: #"{"reason":"erasure_in_progress"}"#)
                : .init(status: 202, body: #"{"deletion_id":"d","deleted_team_events":0}"#)
        }
        let defaults = UserDefaults(suiteName: "erasing-\(UUID().uuidString)")!
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("erasing-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let store = MemoryCredentialStore()
        store.secret = "s"
        let registrar = makeRegistrar(store: store, permission: { ServerDataDeletion.allowsSending(in: defaults, isServerDeletion: $0) })
        func launch() -> ServerDataDeletion {
            ServerDataDeletion(defaults: defaults, queue: UploadQueue(directory: directory, client: registrar), deviceID: { store.deviceID }) {
                try await registrar.perform(isServerDeletion: true) { try await $0.requestDeletion() }
            }
        }
        do { _ = try await launch().run(); XCTFail("not finished") } catch {
            guard case APIError.erasureInProgress = error else { return XCTFail("\(error)") }
        }
        let secretBefore = store.secret
        // A relaunch: the deletion is asked again, and nothing else is sent meanwhile.
        _ = try? await registrar.perform { try await $0.entitlements() }
        let relaunched = launch()
        let notYet = await relaunched.finishIfPending()
        XCTAssertNil(notYet)
        XCTAssertTrue(ServerDataDeletion.isPending(in: defaults))
        XCTAssertEqual(Set(paths().map { $0.split(separator: " ")[0] }), ["DELETE"], "only deletions went out")
        XCTAssertEqual(store.secret, secretBefore)
        XCTAssertEqual(store.deviceID, originalDeviceID)

        let finished = await launch().finishIfPending()
        XCTAssertEqual(finished, .deleted(teamEventsRemoved: 0))
        XCTAssertFalse(ServerDataDeletion.isPending(in: defaults))
        XCTAssertEqual(paths().filter { $0.hasPrefix("DELETE") }.count, 3)
    }

    func testNoNetworkAtAllIsNotAFailedRegistration() async throws {
        RoutedURLProtocol.reset { _, _ in .failing(.notConnectedToInternet) }
        let store = MemoryCredentialStore()
        let registrar = makeRegistrar(store: store)
        for _ in 0..<3 {
            do { try await registrar.ensureRegistered(); XCTFail("offline") } catch let error as URLError { XCTAssertEqual(error.code, .notConnectedToInternet) }
        }
        XCTAssertNil(store.backoff, "no wait is held against the next try")
        healthyServer()
        _ = try await registrar.ensureRegistered()
        XCTAssertNotNil(store.secret)
    }

    func testAServerThatCouldNotBeReachedStillCountsAsAFailedRegistration() async throws {
        RoutedURLProtocol.reset { _, _ in .failing(.timedOut) }
        let store = MemoryCredentialStore()
        do { try await makeRegistrar(store: store).ensureRegistered(); XCTFail() } catch {}
        XCTAssertNotNil(store.backoff)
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
            if path == "/devices/challenge" { return .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#) }
            if path.hasSuffix("/secret") { return .init(status: 201, body: #"{"secret":"new"}"#) }
            return request.value(forHTTPHeaderField: "X-Device-Secret") == "new"
                ? .init(status: 202, body: "{}") : .init(status: 403, body: #"{"reason":"device_secret_invalid"}"#)
        }
        let store = MemoryCredentialStore()
        store.secret = "stale"
        try await makeRegistrar(store: store, isPermitted: false, permitsOnlyServerDeletion: true)
            .perform(isServerDeletion: true) { try await $0.requestDeletion() }
        XCTAssertEqual(paths().filter { $0.hasPrefix("DELETE") }.count, 2)
        XCTAssertEqual(store.secret, "new")
        XCTAssertEqual(store.deviceID, originalDeviceID)
        XCTAssertFalse(paths().contains { $0.hasSuffix("/secret/rotate") }, "a secret is never rotated")

    }

    func testARefusedSecretThatTheServerWillNotReplaceNeverErasesAsAnotherDevice() async throws {
        RoutedURLProtocol.reset { request, _ in
            let path = request.url?.path ?? ""
            if path == "/devices/challenge" { return .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#) }
            if path.hasSuffix("/secret") { return .init(status: 409, body: #"{"reason":"secret_already_issued"}"#) }
            return .init(status: 403, body: #"{"reason":"device_secret_invalid"}"#)
        }
        let store = MemoryCredentialStore()
        store.secret = "stale"
        do {
            try await makeRegistrar(store: store, isPermitted: false, permitsOnlyServerDeletion: true)
                .perform(isServerDeletion: true) { try await $0.requestDeletion() }
            XCTFail("held")
        } catch DeviceRegistrationError.identityChanged {}
        XCTAssertEqual(paths().filter { $0.hasPrefix("DELETE") }.count, 1, "nothing was erased as the new device")
        XCTAssertEqual(store.deviceID, originalDeviceID)
        XCTAssertEqual(store.secret, "stale", "the secret, the id and the teams stay as they were")
        XCTAssertEqual(paths().filter { $0.hasSuffix("/secret") }.count, 1, "registered once, as this device, and refused")
    }

    func testADeletionForADeviceWithNoStoredSecretNeverStartsANewDevice() async throws {
        RoutedURLProtocol.reset { request, _ in
            let path = request.url?.path ?? ""
            if path == "/devices/challenge" { return .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#) }
            if path.hasSuffix("/secret") { return .init(status: 409, body: #"{"reason":"secret_already_issued"}"#) }
            return .init(status: 202, body: "{}")
        }
        let store = MemoryCredentialStore()
        do {
            try await makeRegistrar(store: store, isPermitted: false, permitsOnlyServerDeletion: true)
                .perform(isServerDeletion: true) { try await $0.requestDeletion() }
            XCTFail("held")
        } catch DeviceRegistrationError.identityChanged {}
        XCTAssertEqual(store.deviceID, originalDeviceID)
        XCTAssertTrue(paths().filter { $0.hasPrefix("DELETE") }.isEmpty)
    }

    func testAnOrdinaryCallStillStartsANewDeviceWhenTheServerTurnsTheIdAway() async throws {
        RoutedURLProtocol.reset { request, _ in
            let path = request.url?.path ?? ""
            if path == "/devices/challenge" { return .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#) }
            if path.hasSuffix("/secret") {
                return path.contains("11111111") ? .init(status: 409, body: #"{"reason":"secret_already_issued"}"#)
                    : .init(status: 201, body: #"{"secret":"n"}"#)
            }
            return .init(status: 200, body: "{}")
        }
        let store = MemoryCredentialStore()
        _ = try await makeRegistrar(store: store).ensureRegistered()
        XCTAssertNotEqual(store.deviceID, originalDeviceID)
    }

    func testTheDeletionIsSentOnlyAsTheIdThatAsked() async throws {
        healthyServer()
        let store = MemoryCredentialStore()
        store.secret = "s"
        let registrar = makeRegistrar(store: store)
        do {
            _ = try await registrar.perform(isServerDeletion: true, requiringDevice: UUID()) { try await $0.requestDeletion() }
            XCTFail("another id asked")
        } catch DeviceRegistrationError.identityChanged {}
        XCTAssertTrue(paths().isEmpty, "nothing was sent")
        _ = try await registrar.perform(isServerDeletion: true, requiringDevice: store.deviceID) { try await $0.requestDeletion() }
        XCTAssertEqual(paths().filter { $0.hasPrefix("DELETE") }.count, 1)
    }

    func testThePlayersTapIgnoresTheWaitLeftByAnEarlierFailureOnce() async throws {
        healthyServer()
        let store = MemoryCredentialStore()
        store.backoff = DeviceRegistrationBackoff(failureCount: 3, nextAttempt: clock.addingTimeInterval(3600))
        let registrar = makeRegistrar(store: store)
        do { try await registrar.ensureRegistered(); XCTFail("waiting") } catch DeviceRegistrationError.backingOff {}
        _ = try await registrar.ensureRegistered(ignoringBackoff: true)
        XCTAssertNotNil(store.secret)
    }

    func testASecretIssuedAsADeletionIsAskedForIsKeptForTheDeletionAndTheCallIsHeld() async throws {
        let permitted = LockedFlag(true)
        RoutedURLProtocol.reset { request, _ in
            let path = request.url?.path ?? ""
            if path == "/devices/challenge" { return .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#) }
            // The deletion is asked for while the secret is on its way.
            permitted.value = false
            return .init(status: 201, body: #"{"secret":"late"}"#)
        }
        let store = MemoryCredentialStore()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RoutedURLProtocol.self]
        let registrar = DeviceRegistrar(baseURL: { URL(string: "https://example.test")! }, attestation: StubAttestation(), store: store,
                                        isPermitted: { isDeletion in isDeletion || permitted.value },
                                        session: URLSession(configuration: config), now: { self.clock }, jitter: { 1 })
        do { try await registrar.ensureRegistered(); XCTFail("held") } catch DeviceRegistrationError.notPermitted {}
        XCTAssertEqual(store.secret, "late", "the deletion needs it")
        let device = store.deviceID!
        RoutedURLProtocol.reset { _, _ in .init(status: 202, body: "{}") }
        _ = try await registrar.requestServerDeletion(askedBy: device)
        XCTAssertEqual(paths(), ["DELETE /devices/\(device.uuidString)"])
        XCTAssertEqual(RoutedURLProtocol.requests.first?.request.value(forHTTPHeaderField: "X-Device-Secret"), "late")
    }

    func testAnOrdinaryRegistrationGivesWayToADeletionAskedForMeanwhile() async throws {
        // The deletion is asked for while the challenge is on its way, or as the server says a secret was already issued.
        for reply in ["challenge", "secret"] {
            let permitted = LockedFlag(true)
            RoutedURLProtocol.reset { request, _ in
                let isChallenge = request.url?.path == "/devices/challenge"
                if isChallenge == (reply == "challenge") { permitted.value = false }
                return isChallenge ? .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#)
                    : .init(status: 409, body: #"{"reason":"secret_already_issued"}"#)
            }
            let store = MemoryCredentialStore()
            let device = store.deviceID
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [RoutedURLProtocol.self]
            let registrar = DeviceRegistrar(baseURL: { URL(string: "https://example.test")! }, attestation: StubAttestation(), store: store,
                                            isPermitted: { isDeletion in isDeletion || permitted.value },
                                            session: URLSession(configuration: config), now: { self.clock }, jitter: { 1 })
            do { try await registrar.ensureRegistered(); XCTFail("held") } catch DeviceRegistrationError.notPermitted {}
            XCTAssertEqual(store.deviceID, device, "\(reply): the deletion is for this id")
            XCTAssertEqual(paths().filter { $0.hasSuffix("/secret") }.count, reply == "challenge" ? 0 : 1, reply)
            XCTAssertNil(store.backoff, reply)
        }
    }

    func testADeletionThatFindsAnOrdinaryRegistrationUnderWayRegistersForItself() async throws {
        let permitted = LockedFlag(true)
        let challenges = Counter()
        RoutedURLProtocol.reset { request, _ in
            if request.httpMethod == "DELETE" { return .init(status: 202, body: "{}") }
            if request.url?.path == "/devices/challenge" {
                if challenges.next() == 1 { permitted.value = false; Thread.sleep(forTimeInterval: 0.2) }
                return .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#)
            }
            return .init(status: 201, body: #"{"secret":"issued"}"#)
        }
        let store = MemoryCredentialStore()
        let device = store.deviceID
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RoutedURLProtocol.self]
        let registrar = DeviceRegistrar(baseURL: { URL(string: "https://example.test")! }, attestation: StubAttestation(), store: store,
                                        isPermitted: { isDeletion in isDeletion || permitted.value },
                                        session: URLSession(configuration: config), now: { self.clock }, jitter: { 1 })
        let ordinary = Task { try await registrar.ensureRegistered() }
        while permitted.value { try await Task.sleep(nanoseconds: 1_000_000) }
        _ = try await registrar.requestServerDeletion(askedBy: device)
        do { _ = try await ordinary.value; XCTFail("held") } catch DeviceRegistrationError.notPermitted {}
        XCTAssertEqual(paths().filter { $0.hasPrefix("DELETE") }.count, 1)
        XCTAssertEqual(paths().filter { $0.hasSuffix("/secret") }.count, 1)
        XCTAssertEqual(store.deviceID, device)
    }

    func testStartingAsANewDeviceIsOnlyInsteadOfTheIdItWasAskedFor() async {
        let store = MemoryCredentialStore()
        store.secret = "s"
        let device = store.deviceID!
        let registrar = makeRegistrar(store: store)
        await registrar.startAsNewDevice(insteadOf: UUID())
        XCTAssertEqual(store.deviceID, device)
        XCTAssertEqual(store.secret, "s")
        await registrar.startAsNewDevice(insteadOf: device)
        XCTAssertNotEqual(store.deviceID, device)
        XCTAssertNil(store.secret)
    }

    func testTheDeletionAnswerSaysHowManyTeamEventsWereRemoved() async throws {
        RoutedURLProtocol.reset { _, _ in .init(status: 202, body: #"{"deletion_id":"d","deleted_team_events":7}"#) }
        let store = MemoryCredentialStore()
        store.secret = "s"
        let removed = try await makeRegistrar(store: store).perform(isServerDeletion: true) { try await $0.requestDeletion() }
        XCTAssertEqual(removed.deletedTeamEvents, 7)
    }

    func testAfterADeletionALaunchAndAReturnToTheAppSendNothingUntilATeamIsUsed() async throws {
        RoutedURLProtocol.reset { request, _ in
            request.httpMethod == "DELETE" ? .init(status: 202, body: #"{"deletion_id":"d","deleted_team_events":0}"#) : .init(status: 200, body: "{}")
        }
        let defaults = UserDefaults(suiteName: "hold-\(UUID().uuidString)")!
        let store = MemoryCredentialStore()
        store.secret = "s"
        let registrar = makeRegistrar(store: store, permission: { ServerDataDeletion.allowsSending(in: defaults, isServerDeletion: $0) })
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hold-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let deletion = ServerDataDeletion(defaults: defaults, queue: UploadQueue(directory: directory, client: registrar)) {
            try await registrar.perform(isServerDeletion: true) { try await $0.requestDeletion() }
        }
        _ = try await deletion.run()
        XCTAssertEqual(paths().count, 1, "only the deletion went out")

        // A launch, then a return to the app: registering, a receipt, reading what the server holds.
        for _ in 0..<2 {
            _ = try? await registrar.ensureRegistered()
            _ = try? await registrar.perform { try await $0.postReceipt(jws: "signed") }
            _ = try? await registrar.perform { try await $0.entitlements() }
            XCTAssertFalse(registrar.canRegister)
        }
        XCTAssertEqual(paths().count, 1, "nothing else was sent")

        // Starting or joining a team, buying and restoring purchases lift the hold.
        ServerDataDeletion.endAwaitingTeamUse(in: defaults)
        _ = try await registrar.perform { try await $0.entitlements() }
        XCTAssertEqual(paths().count, 2)
    }

    func testWhileADeletionWaitsALaunchAndAReturnToTheAppSendNothing() async throws {
        healthyServer()
        let defaults = UserDefaults(suiteName: "hold-\(UUID().uuidString)")!
        defaults.set(Date(), forKey: "serverDeletionRequestedAt")
        let store = MemoryCredentialStore()
        store.secret = "s"
        let registrar = makeRegistrar(store: store, permission: { ServerDataDeletion.allowsSending(in: defaults, isServerDeletion: $0) })
        for _ in 0..<2 {
            _ = try? await registrar.ensureRegistered()
            _ = try? await registrar.perform { try await $0.postReceipt(jws: "signed") }
        }
        XCTAssertTrue(paths().isEmpty)
    }

    func testWhenNothingMayBeSentNoRequestIsMadeEvenWithASecret() async throws {
        healthyServer()
        let store = MemoryCredentialStore()
        store.secret = "already-registered"
        let registrar = makeRegistrar(store: store, isPermitted: false)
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
        try await makeRegistrar(store: store).perform { try await $0.requestDeletion() }
        let request = try XCTUnwrap(RoutedURLProtocol.requests.last).request
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Device-Secret"), "mine")
    }

    func testWithoutASecretNothingFallsBackToAKey() async throws {
        RoutedURLProtocol.reset { request, _ in
            (request.url?.path ?? "").hasPrefix("/devices/challenge") || (request.url?.path ?? "").hasSuffix("/secret")
                ? .init(status: 503, body: "{}") : .init(status: 200, body: "{}")
        }
        do {
            try await makeRegistrar().perform { try await $0.requestDeletion() }
            XCTFail("registration failed, so there is no secret to call with")
        } catch {}
        XCTAssertFalse(paths().contains("DELETE /devices/\(originalDeviceID.uuidString)"), "no call goes out without a secret")
        XCTAssertTrue(RoutedURLProtocol.requests.allSatisfy { $0.request.value(forHTTPHeaderField: "Authorization") == nil })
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
        // Other 404s stay errors of their own, now with the reason the server gave.
        RoutedURLProtocol.reset { _, _ in .init(status: 404, body: #"{"reason":"something_else"}"#) }
        do { try await client.joinTeam(code: "NOPE"); XCTFail() } catch {
            guard case APIError.rejected(404, "something_else") = error else { return XCTFail("\(error)") }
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
            MatchPayload(uuid: UUID(), recordedAt: Date(timeIntervalSince1970: 1), events: [], fieldUUID: nil, teamCode: team, stats: MatchStats(totalDistanceMeters: 1))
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

    func testASecretThatCannotBeReadSendsNothingAndChangesNothing() async throws {
        healthyServer()
        let store = LockedCredentialStore()
        let registrar = makeRegistrar(store: store)
        for _ in 0..<2 {
            do { _ = try await registrar.ensureRegistered(); XCTFail() } catch {
                XCTAssertEqual(error as? DeviceRegistrationError, .keychainLocked)
            }
            do { try await registrar.perform { try await $0.requestDeletion() }; XCTFail() } catch {
                XCTAssertEqual(error as? DeviceRegistrationError, .keychainLocked)
            }
        }
        XCTAssertTrue(RoutedURLProtocol.requests.isEmpty)
        XCTAssertEqual(store.deviceID, originalDeviceID)
        XCTAssertNil(store.backoff)
    }

    func testASecretTheServerIssuedAndThePhoneCouldNotKeepIsNeverReplacedByANewDevice() async throws {
        // First the server issues a secret that can't be stored; then it says one was already issued.
        let issued = Counter()
        RoutedURLProtocol.reset { request, _ in
            let path = request.url?.path ?? ""
            if path == "/devices/challenge" { return .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#) }
            return issued.next() == 1 ? .init(status: 201, body: #"{"secret":"issued"}"#)
                : .init(status: 409, body: #"{"reason":"secret_already_issued"}"#)
        }
        let store = ForgetfulCredentialStore()
        let registrar = makeRegistrar(store: store)
        for _ in 0..<2 {
            store.backoff = nil
            do { _ = try await registrar.ensureRegistered(); XCTFail() } catch {
                XCTAssertEqual(error as? DeviceRegistrationError, .keychainLocked)
            }
        }
        XCTAssertEqual(store.deviceID, originalDeviceID, "nothing that happened on the phone changes who it is")
    }

    func testASecretTheStoreCannotKeepIsAFailureNotASuccess() async throws {
        healthyServer()
        let store = ForgetfulCredentialStore()
        do { _ = try await makeRegistrar(store: store).ensureRegistered(); XCTFail() } catch {
            XCTAssertEqual(error as? DeviceRegistrationError, .keychainLocked)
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

private final class RegistrarBox: @unchecked Sendable { var registrar: DeviceRegistrar? }

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    @discardableResult func next() -> Int { lock.withLock { count += 1; return count } }
    var value: Int { lock.withLock { count } }
    func reset() { lock.withLock { count = 0 } }
}
