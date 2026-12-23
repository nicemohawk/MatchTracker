import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import MatchTrackerKit

/// The first request for a secret is kept, and sent again as it was, until an answer arrives.
final class RegistrationRetryTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000_000)
    private let clock = Clock()

    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var date = Date(timeIntervalSince1970: 1_000_000)
        var now: Date { get { lock.withLock { date } } set { lock.withLock { date = newValue } } }
    }

    /// One launch of the app: a new registrar over the same store.
    private func launch(_ store: MemoryCredentialStore) -> DeviceRegistrar {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RoutedURLProtocol.self]
        let clock = clock
        return DeviceRegistrar(baseURL: { URL(string: "https://example.test")! }, attestation: StubAttestation(), store: store,
                               buildID: { "100" }, session: URLSession(configuration: config), now: { clock.now }, jitter: { 1 })
    }

    private func secretRequests() -> [Data?] {
        RoutedURLProtocol.requests.filter { $0.request.httpMethod == "POST" && $0.request.url?.path.hasSuffix("/secret") == true }.map(\.body)
    }

    private func challenges() -> Int {
        RoutedURLProtocol.requests.filter { $0.request.url?.path == "/devices/challenge" }.count
    }

    /// A server whose answers to the secret request come from `answers`, in order; the last one is used again and again.
    private func server(secretAnswers answers: [RoutedURLProtocol.Reply]) {
        let secretCalls = Counter()
        let challengeCalls = Counter()
        RoutedURLProtocol.reset { request, _ in
            if request.url?.path == "/devices/challenge" {
                return .init(status: 200, body: #"{"challenge":"challenge-\#(challengeCalls.next())","expires_at":"x"}"#)
            }
            guard request.httpMethod == "POST", request.url?.path.hasSuffix("/secret") == true else { return .init(status: 200, body: "{}") }
            return answers[min(secretCalls.next(), answers.count) - 1]
        }
    }

    private let secretIssued = RoutedURLProtocol.Reply(status: 201, body: #"{"secret":"s3cret"}"#)

    func testALostAnswerIsAskedForAgainWithTheSameBytesAfterARelaunch() async throws {
        server(secretAnswers: [.failing(.timedOut), secretIssued])
        let store = MemoryCredentialStore()
        let id = store.deviceID

        do { _ = try await launch(store).ensureRegistered(); XCTFail("no answer arrived") } catch {}
        XCTAssertNotNil(store.pendingSecretRequest, "kept, since the answer never arrived")
        XCTAssertNil(store.secret)
        let wait = try XCTUnwrap(store.backoff).nextAttempt.timeIntervalSince(start)
        XCTAssertLessThanOrEqual(wait, 30, "the first repeat comes soon")

        clock.now = start.addingTimeInterval(31)
        let secret = try await launch(store).ensureRegistered()

        XCTAssertEqual(secret, "s3cret")
        let sent = secretRequests()
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent[0], sent[1], "the very same bytes")
        XCTAssertEqual(challenges(), 1, "no new challenge, key or attestation")
        XCTAssertEqual(store.deviceID, id)
        XCTAssertEqual(store.secret, "s3cret")
        XCTAssertNil(store.pendingSecretRequest, "done with once the secret is kept")
        XCTAssertNil(store.backoff)
    }

    func testEveryAnswerThatIsNoAnswerKeepsTheRequest() async throws {
        let unreadable = RoutedURLProtocol.Reply(status: 201, body: "not json")
        let lost: [RoutedURLProtocol.Reply] = [.failing(.networkConnectionLost), .init(status: 500, body: "{}"), .init(status: 408, body: "{}"),
                                                .init(status: 429, body: "{}", headers: ["Retry-After": "90"]), unreadable]
        for reply in lost {
            server(secretAnswers: [reply, secretIssued])
            clock.now = start
            let store = MemoryCredentialStore()
            do { _ = try await launch(store).ensureRegistered(); XCTFail("\(reply.status)") } catch {}
            XCTAssertNotNil(store.pendingSecretRequest, "\(reply.status)")
            XCTAssertNil(store.registrationStop, "\(reply.status)")
            XCTAssertEqual(store.deviceID, UUID(uuidString: "11111111-1111-1111-1111-111111111111"))

            clock.now = start.addingTimeInterval(86_400)
            let secret = try await launch(store).ensureRegistered()
            XCTAssertEqual(secret, "s3cret", "\(reply.status)")
            let sent = secretRequests()
            XCTAssertEqual(sent.count, 2, "\(reply.status)")
            XCTAssertEqual(sent[0], sent[1], "\(reply.status): the very same bytes")
            XCTAssertEqual(challenges(), 1, "\(reply.status)")
        }
    }

    func testASecretThatCouldNotBeSavedIsAskedForAgainNotMadeANewDevice() async throws {
        server(secretAnswers: [secretIssued, secretIssued])
        let store = ForgetfulCredentialStore()
        let id = store.deviceID
        do { _ = try await launch(store).ensureRegistered(); XCTFail("the secret couldn't be kept") } catch {
            XCTAssertEqual(error as? DeviceRegistrationError, .keychainLocked)
        }
        XCTAssertNotNil(store.pendingSecretRequest)

        clock.now = start.addingTimeInterval(3600)
        do { _ = try await launch(store).ensureRegistered() } catch {}

        let sent = secretRequests()
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent[0], sent[1])
        XCTAssertEqual(challenges(), 1)
        XCTAssertEqual(store.deviceID, id)
    }

    func testARequestThatCanNoLongerBeUsedMakesOneNewChallengeForTheSameDevice() async throws {
        server(secretAnswers: [.failing(.timedOut), .init(status: 409, body: #"{"reason":"challenge_invalid_or_used"}"#), secretIssued])
        let store = MemoryCredentialStore()
        let id = store.deviceID
        do { _ = try await launch(store).ensureRegistered() } catch {}

        clock.now = start.addingTimeInterval(31)
        let secret = try await launch(store).ensureRegistered()

        XCTAssertEqual(secret, "s3cret")
        XCTAssertEqual(challenges(), 2, "one more challenge, once")
        let sent = secretRequests()
        XCTAssertEqual(sent.count, 3)
        XCTAssertEqual(sent[0], sent[1])
        XCTAssertNotEqual(sent[1], sent[2], "a new request, from the new challenge")
        XCTAssertEqual(store.deviceID, id)
        XCTAssertNil(store.pendingSecretRequest)
    }

    func testARequestThatWasAlreadyAnsweredMakesANewDeviceOnce() async throws {
        server(secretAnswers: [.failing(.timedOut), .init(status: 409, body: #"{"reason":"secret_already_issued"}"#), secretIssued])
        let store = MemoryCredentialStore()
        let id = store.deviceID
        do { _ = try await launch(store).ensureRegistered() } catch {}

        clock.now = start.addingTimeInterval(31)
        _ = try await launch(store).ensureRegistered()

        XCTAssertNotEqual(store.deviceID, id)
        XCTAssertNil(store.pendingSecretRequest)
        XCTAssertEqual(secretRequests().count, 3)
        let fresh = try XCTUnwrap(store.deviceID).uuidString
        XCTAssertEqual(RoutedURLProtocol.requests.last?.request.url?.path, "/devices/\(fresh)/secret")
        XCTAssertEqual(Set(RoutedURLProtocol.requests.compactMap { $0.request.url?.path }.filter { $0.hasSuffix("/secret") }).count, 2,
                       "the old id and one new one")
    }

    func testASecondRefusalStops() async throws {
        let alreadyAnswered = RoutedURLProtocol.Reply(status: 409, body: #"{"reason":"secret_already_issued"}"#)
        server(secretAnswers: [.failing(.timedOut), alreadyAnswered, alreadyAnswered])
        let store = MemoryCredentialStore()
        let id = store.deviceID
        do { _ = try await launch(store).ensureRegistered() } catch {}

        clock.now = start.addingTimeInterval(31)
        do { _ = try await launch(store).ensureRegistered(); XCTFail("no second start") } catch {
            XCTAssertEqual(error as? DeviceRegistrationError, .stopped)
        }

        let stop = try XCTUnwrap(store.registrationStop)
        XCTAssertEqual(stop.status, 409)
        XCTAssertEqual(stop.deviceID, store.deviceID)
        XCTAssertNotEqual(store.deviceID, id)
        XCTAssertNil(store.pendingSecretRequest)
        do { _ = try await launch(store).ensureRegistered(); XCTFail("still stopped") } catch {
            XCTAssertEqual(error as? DeviceRegistrationError, .stopped)
        }
        XCTAssertEqual(secretRequests().count, 3, "no request after the stop")
        XCTAssertEqual(Set(RoutedURLProtocol.requests.compactMap { $0.request.url?.path }.filter { $0.hasSuffix("/secret") }).count, 2)
    }

    func testARequestSavedForAnotherDeviceIsNeverSent() async throws {
        server(secretAnswers: [secretIssued])
        let store = MemoryCredentialStore()
        let other = UUID()
        let stale = Data("saved-for-someone-else".utf8)
        store.pendingSecretRequest = PendingSecretRequest(deviceID: other, keyID: "old", body: stale, savedAt: start)

        _ = try await launch(store).ensureRegistered()

        XCTAssertFalse(secretRequests().contains { $0 == stale })
        XCTAssertEqual(challenges(), 1, "a request of its own was made")
        XCTAssertNil(store.pendingSecretRequest)
    }

    func testARequestThatCannotBeKeptIsNotSent() async throws {
        server(secretAnswers: [secretIssued])
        let store = CannotKeepRequestStore()
        do { _ = try await launch(store).ensureRegistered(); XCTFail() } catch {
            XCTAssertEqual(error as? DeviceRegistrationError, .keychainLocked)
        }
        XCTAssertTrue(secretRequests().isEmpty)
    }

    func testAnErasureInProgressIsNoneOfRegistrationsBusiness() async throws {
        server(secretAnswers: [.init(status: 409, body: #"{"reason":"erasure_in_progress"}"#)])
        let store = MemoryCredentialStore()
        let id = store.deviceID
        do { _ = try await launch(store).ensureRegistered(); XCTFail() } catch {
            guard case APIError.erasureInProgress = error else { return XCTFail("\(error)") }
        }
        XCTAssertNil(store.registrationStop)
        XCTAssertNotNil(store.pendingSecretRequest, "the request stays")
        XCTAssertNil(store.backoff, "and no wait is set")
        XCTAssertEqual(store.deviceID, id, "no new id")
        XCTAssertFalse(store.restoredFromAnotherPhone)
        XCTAssertEqual(secretRequests().count, 1)
        XCTAssertEqual(challenges(), 1)
    }
}

/// A store whose Keychain refuses to keep the saved request.
private final class CannotKeepRequestStore: MemoryCredentialStore, @unchecked Sendable {
    override var pendingSecretRequest: PendingSecretRequest? { get { nil } set {} }
}

/// The saved request for a first secret next to a deletion of the player's server data.
final class SavedRequestAndDeletionTests: XCTestCase {
    private final class Clock: @unchecked Sendable { var now = Date(timeIntervalSince1970: 1_000_000) }
    private let clock = Clock()
    private var defaults: UserDefaults!
    private var directory: URL!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: "saved-request-\(UUID().uuidString)")!
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("saved-request-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private func launch(_ store: MemoryCredentialStore, permitted: @escaping @Sendable (Bool) -> Bool = { _ in true }) -> (DeviceRegistrar, ServerDataDeletion) {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RoutedURLProtocol.self]
        let (defaults, clock) = (defaults!, clock)
        let registrar = DeviceRegistrar(baseURL: { URL(string: "https://example.test")! }, attestation: StubAttestation(), store: store,
                                        isPermitted: { permitted($0) && ServerDataDeletion.allowsSending(in: defaults, isServerDeletion: $0) },
                                        buildID: { "100" }, session: URLSession(configuration: config), now: { clock.now }, jitter: { 1 })
        let deletion = ServerDataDeletion(defaults: defaults, queue: UploadQueue(directory: directory, client: registrar),
                                          deviceID: { store.deviceID }, now: { clock.now }) {
            try await registrar.requestServerDeletion(askedBy: ServerDataDeletion.askingDeviceID(in: defaults))
        }
        return (registrar, deletion)
    }

    private func secretBodies() -> [Data?] {
        RoutedURLProtocol.requests.filter { $0.request.httpMethod == "POST" && $0.request.url?.path.hasSuffix("/secret") == true }.map(\.body)
    }

    func testADeletionWhoseDeviceLostItsFirstAnswerSendsTheSavedRequestForTheSameId() async throws {
        let secretCalls = Counter()
        RoutedURLProtocol.reset { request, _ in
            let path = request.url?.path ?? ""
            if path == "/devices/challenge" { return .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#) }
            if path.hasSuffix("/secret") { return secretCalls.next() == 1 ? .failing(.timedOut) : .init(status: 201, body: #"{"secret":"issued"}"#) }
            return .init(status: 202, body: "{}")
        }
        let store = MemoryCredentialStore()
        let id = store.deviceID
        let first = launch(store)
        do { _ = try await first.0.ensureRegistered(); XCTFail("lost") } catch {}
        XCTAssertNotNil(store.pendingSecretRequest)

        // The player asks to delete after the wait.
        clock.now.addTimeInterval(31)
        let outcome = try await launch(store).1.run()

        XCTAssertEqual(outcome, .deleted(teamEventsRemoved: 0))
        let bodies = secretBodies()
        XCTAssertEqual(bodies.count, 2)
        XCTAssertEqual(bodies[0], bodies[1], "the saved request, as it was")
        XCTAssertEqual(RoutedURLProtocol.requests.filter { $0.request.url?.path == "/devices/challenge" }.count, 1)
        XCTAssertEqual(store.deviceID, id, "no new device")
        XCTAssertEqual(RoutedURLProtocol.requests.last?.request.url?.path, "/devices/\(id!.uuidString)")
    }

    func testASecretReceivedWhileADeletionStartsIsKeptAndTheDeletionUsesItForTheSameId() async throws {
        let allowed = LockedFlag(true)
        RoutedURLProtocol.reset { request, _ in
            let path = request.url?.path ?? ""
            if path == "/devices/challenge" { return .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#) }
            if path.hasSuffix("/secret") { allowed.value = false; return .init(status: 201, body: #"{"secret":"issued"}"#) }
            return .init(status: 202, body: "{}")
        }
        let store = MemoryCredentialStore()
        let id = store.deviceID
        let registrar = launch(store, permitted: { isDeletion in isDeletion || allowed.value }).0
        do { _ = try await registrar.ensureRegistered(); XCTFail("a deletion was asked for meanwhile") } catch {
            XCTAssertEqual(error as? DeviceRegistrationError, .notPermitted)
        }
        XCTAssertEqual(store.secret, "issued", "it is kept")
        XCTAssertNil(store.pendingSecretRequest)
        XCTAssertEqual(store.deviceID, id)

        // The deletion uses it as it is: no second secret request, the same id.
        let secret = try await registrar.ensureRegistered(isServerDeletion: true, sameDevice: true)
        XCTAssertEqual(secret, "issued")
        XCTAssertEqual(secretBodies().count, 1)
        XCTAssertEqual(store.deviceID, id)

        _ = try await registrar.requestServerDeletion(askedBy: id)
        let deletion = try XCTUnwrap(RoutedURLProtocol.requests.last?.request)
        XCTAssertEqual(deletion.url?.path, "/devices/\(id!.uuidString)")
        XCTAssertEqual(deletion.httpMethod, "DELETE")
        XCTAssertEqual(deletion.value(forHTTPHeaderField: "X-Device-Secret"), "issued")
        XCTAssertEqual(secretBodies().count, 1, "still no second secret request")
    }

    /// The saved request has to fit the identity rules: dropped when the phone becomes a new device,
    /// kept by a registration that is held back, and sent again by a deletion for the same id.
    func testASavedRequestIsDroppedByANewDeviceKeptByAHeldRegistrationAndResentByADeletion() async throws {
        RoutedURLProtocol.reset { request, _ in
            let path = request.url?.path ?? ""
            if path == "/devices/challenge" { return .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#) }
            if path.hasSuffix("/secret") { return .init(status: 201, body: #"{"secret":"issued"}"#) }
            return .init(status: 202, body: "{}")
        }
        // Held: an ordinary registration that isn't permitted sends nothing and keeps the request.
        let heldStore = MemoryCredentialStore()
        let heldID = try XCTUnwrap(heldStore.deviceID)
        heldStore.pendingSecretRequest = PendingSecretRequest(deviceID: heldID, keyID: "key-1", body: Data("saved".utf8), savedAt: clock.now)
        let held = launch(heldStore, permitted: { isDeletion in isDeletion }).0
        do { _ = try await held.ensureRegistered(); XCTFail() } catch { XCTAssertEqual(error as? DeviceRegistrationError, .notPermitted) }
        XCTAssertTrue(secretBodies().isEmpty, "nothing sent")
        XCTAssertNotNil(heldStore.pendingSecretRequest)

        // Resent: the deletion sends exactly the saved bytes, for the same id.
        _ = try await held.ensureRegistered(isServerDeletion: true, sameDevice: true)
        XCTAssertEqual(secretBodies(), [Data("saved".utf8)])
        XCTAssertEqual(heldStore.deviceID, heldID)

        // Dropped: becoming a new device forgets a request made for the old id.
        let store = MemoryCredentialStore()
        let id = try XCTUnwrap(store.deviceID)
        store.pendingSecretRequest = PendingSecretRequest(deviceID: id, keyID: "key-2", body: Data("old".utf8), savedAt: clock.now)
        let registrar = launch(store).0
        await registrar.startAsNewDevice(insteadOf: id)
        XCTAssertNil(store.pendingSecretRequest)
        XCTAssertNotEqual(store.deviceID, id)

        // The same through the server's answer.
        let answers = Counter()
        RoutedURLProtocol.reset { request, _ in
            let path = request.url?.path ?? ""
            if path == "/devices/challenge" { return .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#) }
            if path.hasSuffix("/secret") {
                return answers.next() == 1 ? .init(status: 409, body: #"{"reason":"secret_already_issued"}"#) : .failing(.timedOut)
            }
            return .init(status: 202, body: "{}")
        }
        let answeredStore = MemoryCredentialStore()
        let answeredID = try XCTUnwrap(answeredStore.deviceID)
        let oldBody = Data("old".utf8)
        answeredStore.pendingSecretRequest = PendingSecretRequest(deviceID: answeredID, keyID: "key-3", body: oldBody, savedAt: clock.now)
        do { _ = try await launch(answeredStore).0.ensureRegistered(); XCTFail("no answer to the new request") } catch {}
        XCTAssertEqual(secretBodies().first, oldBody, "the saved request was sent first")
        XCTAssertEqual(secretBodies().filter { $0 == oldBody }.count, 1, "and never again")
        XCTAssertNotEqual(answeredStore.deviceID, answeredID)
        let saved = try XCTUnwrap(answeredStore.pendingSecretRequest)
        XCTAssertEqual(saved.deviceID, answeredStore.deviceID)
        XCTAssertNotEqual(saved.body, oldBody)
    }

    func testADeletionNeverDropsTheSavedRequestWhenTheAnswerIsThatItWasAlreadyAnswered() async throws {
        RoutedURLProtocol.reset { request, _ in
            let path = request.url?.path ?? ""
            if path == "/devices/challenge" { return .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#) }
            if path.hasSuffix("/secret") { return .init(status: 409, body: #"{"reason":"secret_already_issued"}"#) }
            return .init(status: 202, body: "{}")
        }
        let store = MemoryCredentialStore()
        let id = store.deviceID
        store.pendingSecretRequest = PendingSecretRequest(deviceID: id!, keyID: "key-1", body: Data("saved".utf8), savedAt: clock.now)
        do { _ = try await launch(store).0.requestServerDeletion(askedBy: id); XCTFail() } catch {
            XCTAssertEqual(error as? DeviceRegistrationError, .identityChanged)
        }
        XCTAssertEqual(store.deviceID, id, "a deletion never makes a new device")
        XCTAssertNotNil(store.pendingSecretRequest, "nothing was wiped")
    }

    func testADeletionWhoseIdCannotBeReadYetStaysRetrying() async throws {
        RoutedURLProtocol.reset { _, _ in .failing(.timedOut) }
        let store = MemoryCredentialStore()
        store.secret = "s"
        let first = launch(store)
        do { _ = try await first.1.run(); XCTFail() } catch {}

        store.isLocked = true
        store.deviceID = nil
        let relaunched = launch(store)
        do { _ = try await relaunched.1.run(); XCTFail() } catch {
            XCTAssertEqual(error as? DeviceRegistrationError, .keychainLocked, "not an identity change")
        }
        XCTAssertEqual(ServerDataDeletion.hold(in: defaults, currentDeviceID: nil), .retrying)
    }
}
