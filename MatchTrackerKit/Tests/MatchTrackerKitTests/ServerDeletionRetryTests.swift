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
                                          deviceID: { store.deviceID }, now: { clock.now }) {
            try await registrar.requestServerDeletion(askedBy: ServerDataDeletion.askingDeviceID(in: defaults))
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
        XCTAssertEqual(outcome, .deleted(teamEventsRemoved: 0))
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
        XCTAssertEqual(outcome, .deleted(teamEventsRemoved: 0))
        XCTAssertEqual(deletions(), 2)
        XCTAssertFalse(ServerDataDeletion.isPending(in: defaults))
    }

    func testThePlayersTapAsksAtOnceWhateverTheWait() async throws {
        server(failing: 1)
        let store = MemoryCredentialStore()
        store.secret = "s"
        do { _ = try await XCTUnwrap(launch(store: store).deletion).run(); XCTFail() } catch {}
        let outcome = try await XCTUnwrap(launch(store: store).deletion).run()
        XCTAssertEqual(outcome, .deleted(teamEventsRemoved: 0))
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
            if path == "/devices/challenge" { return .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#) }
            if path.hasSuffix("/secret") { return .init(status: 201, body: #"{"secret":"new"}"#) }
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
        XCTAssertEqual(outcome, .deleted(teamEventsRemoved: 0))
        XCTAssertFalse(ServerDataDeletion.isPending(in: defaults))
        XCTAssertEqual(store.secret, "new")
    }

    func testASecretThatStaysRefusedLeavesTheDeletionWaitingAndNeverDeleted() async throws {
        RoutedURLProtocol.reset { request, _ in
            let path = request.url?.path ?? ""
            if path == "/devices/challenge" { return .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#) }
            if path.hasSuffix("/secret") { return .init(status: 201, body: #"{"secret":"also-refused"}"#) }
            return .init(status: 403, body: #"{"reason":"device_secret_invalid"}"#)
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

    func testATooManyRequestsAnswerIsNeverARefusalOrADeletion() {
        let tooMany: [Error] = [APIError.httpStatus(429), APIError.rejected(status: 429, reason: "rate_limited"),
                                APIError.rateLimited(retryAfter: 30), APIError.rateLimited(retryAfter: nil)]
        for error in tooMany {
            XCTAssertFalse(ServerDataDeletion.isLastingRefusal(error), "\(error)")
            XCTAssertFalse(ServerDataDeletion.meansAlreadyGone(error), "\(error)")
            XCTAssertFalse(ServerDataDeletion.isRevoked(error), "\(error)")
        }
        XCTAssertFalse(ServerDataDeletion.isLastingRefusal(APIError.erasureInProgress))
    }

    func testARevokedDeviceIsToldSoInEveryForm() {
        let revoked: [Error] = [DeviceRegistrationError.revoked, APIError.deviceSecret(.revoked),
                                APIError.rejected(status: 403, reason: "device_secret_revoked")]
        for error in revoked {
            XCTAssertTrue(ServerDataDeletion.isRevoked(error), "\(error)")
            XCTAssertFalse(ServerDataDeletion.isLastingRefusal(error), "\(error)")
        }
    }

    func testADeviceThatCannotRegisterNeverCountsAsDeleted() {
        for error: Error in [DeviceRegistrationError.unsupported, DeviceRegistrationError.revoked, APIError.deviceSecret(.invalid),
                             APIError.deviceSecret(.required), URLError(.timedOut)] {
            XCTAssertFalse(ServerDataDeletion.meansAlreadyGone(error), "\(error)")
        }
        XCTAssertFalse(ServerDataDeletion.meansAlreadyGone(APIError.httpStatus(404)), "a 404 from any other step")
        XCTAssertTrue(ServerDataDeletion.meansAlreadyGone(ServerDataDeletion.DeviceGone()))
    }

    func testOnlyTheDeletesOwn404Or410EndsTheHold() async throws {
        for status in [404, 410] {
            let store = MemoryCredentialStore()
            store.secret = "s"
            // The first request gets no answer; on the retry the DELETE itself says the device is gone.
            let asked = Counter()
            RoutedURLProtocol.reset { request, _ in
                request.httpMethod == "DELETE" ? (asked.next() == 1 ? .failing(.timedOut) : .init(status: status, body: "{}")) : .init(status: 200, body: "{}")
            }
            do { _ = try await XCTUnwrap(launch(store: store).deletion).run(); XCTFail() } catch {}
            let outcome = try await XCTUnwrap(launch(store: store).deletion).run()
            XCTAssertEqual(outcome, .alreadyGone, "\(status)")
            XCTAssertFalse(ServerDataDeletion.isPending(in: defaults))
            defaults = UserDefaults(suiteName: "deletion-retry-\(UUID().uuidString)")!
        }
    }

    func testA404FromRegistrationOnARetryKeepsTheHold() async throws {
        // No stored secret, so the retry registers first; that answers 404.
        RoutedURLProtocol.reset { request, _ in
            request.httpMethod == "DELETE" ? .failing(.timedOut) : .init(status: 404, body: #"{"reason":"not_found"}"#)
        }
        let store = MemoryCredentialStore()
        store.secret = "s"
        do { _ = try await XCTUnwrap(launch(store: store).deletion).run(); XCTFail() } catch {}
        store.secret = nil
        let deletion = try XCTUnwrap(launch(store: store).deletion)
        do { _ = try await deletion.run(); XCTFail("not an answer to the DELETE") } catch {
            XCTAssertFalse(ServerDataDeletion.meansAlreadyGone(error), "\(error)")
        }
        XCTAssertTrue(ServerDataDeletion.isPending(in: defaults))
        XCTAssertFalse(ServerDataDeletion.awaitsTeamUse(in: defaults))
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

    // MARK: A hold that can never be answered

    private func hold(_ store: MemoryCredentialStore) -> ServerDataDeletion.Hold {
        ServerDataDeletion.hold(in: defaults, currentDeviceID: store.deviceID)
    }

    func testAnAnswerThatCanStillComeIsNeverAHoldThatCannotBeAnswered() async throws {
        let failures: [(String, RoutedURLProtocol.Reply)] = [
            ("no network", .failing(.notConnectedToInternet)), ("timeout", .failing(.timedOut)),
            ("429", .init(status: 429, body: "{}")), ("503", .init(status: 503, body: "{}")),
            ("426", .init(status: 426, body: #"{"reason":"upgrade_required"}"#)),
            ("erasing", .init(status: 409, body: #"{"reason":"erasure_in_progress"}"#))]
        for (label, reply) in failures {
            RoutedURLProtocol.reset { _, _ in reply }
            let store = MemoryCredentialStore()
            store.secret = "s"
            for _ in 0..<5 {
                clock.now.addTimeInterval(86_400)
                let deletion = try XCTUnwrap(launch(store: store).deletion)
                do { _ = try await deletion.run(); XCTFail(label) } catch {}
                XCTAssertEqual(hold(store), .retrying, label)
                await assertStopWaiting(try XCTUnwrap(launch(store: store).deletion), ends: false, "\(label): not offered")
            }
            XCTAssertTrue(ServerDataDeletion.isPending(in: defaults), label)
            defaults = UserDefaults(suiteName: "deletion-retry-\(UUID().uuidString)")!
        }
    }

    private func assertStopWaiting(_ deletion: ServerDataDeletion, ends: Bool, _ message: String = "", line: UInt = #line) async {
        let ended = await deletion.stopWaiting()
        XCTAssertEqual(ended, ends, message, line: line)
    }

    func testStoppingWaitingMakesANewDeviceOnlyWhenTheHoldMayEnd() async throws {
        for (body, ends) in [(#"{"reason":"device_secret_revoked"}"#, false), (#"{"reason":"not_allowed"}"#, true)] {
            RoutedURLProtocol.reset { _, _ in .init(status: 403, body: body) }
            let store = MemoryCredentialStore()
            store.secret = "s"
            let device = store.deviceID
            let deletion = try XCTUnwrap(launch(store: store).deletion)
            await refuseForGood(deletion)
            // New objects, as after a relaunch: only what is stored says the device is revoked.
            let relaunched = launch(store: store)
            let ended = await relaunched.deletion?.stopWaiting { await relaunched.registrar.startAsNewDevice(insteadOf: $0) }
            XCTAssertEqual(ended, ends, body)
            XCTAssertEqual(store.deviceID != device, ends, body)
            XCTAssertEqual(ServerDataDeletion.isPending(in: defaults), !ends, body)
            defaults = UserDefaults(suiteName: "deletion-retry-\(UUID().uuidString)")!
        }
    }

    func testADeletionUnderWayRegistersNothingOnceThePlayerStoppedWaiting() async throws {
        let challenges = Counter()
        RoutedURLProtocol.reset { request, _ in
            if request.url?.path == "/devices/challenge" {
                _ = challenges.next()
                Thread.sleep(forTimeInterval: 0.2)
                return .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#)
            }
            if request.url?.path.hasSuffix("/secret") == true { return .init(status: 201, body: #"{"secret":"new"}"#) }
            return .init(status: 403, body: #"{"reason":"device_secret_invalid"}"#)
        }
        let store = MemoryCredentialStore()
        store.secret = "refused"
        let (registrar, _) = launch(store: store)
        let device = store.deviceID!
        let running = Task { try await registrar.requestServerDeletion(askedBy: device) }
        while !RoutedURLProtocol.requests.contains(where: { $0.request.url?.path == "/devices/challenge" }) { try await Task.sleep(nanoseconds: 1_000_000) }
        await registrar.startAsNewDevice(insteadOf: device)
        do { _ = try await running.value; XCTFail() } catch { XCTAssertEqual(error as? DeviceRegistrationError, .identityChanged) }
        XCTAssertFalse(RoutedURLProtocol.requests.contains { $0.request.url?.path.hasSuffix("/secret") == true })
        XCTAssertNil(store.secret)
    }

    /// The same refusal three times, a day apart in all.
    private func refuseForGood(_ deletion: ServerDataDeletion) async {
        for _ in 0..<3 {
            do { _ = try await deletion.run(); XCTFail("refused") } catch {}
            clock.now.addTimeInterval(43_200)
        }
    }

    func testARefusalCountsAsLastingOnlyAfterThreeOverADay() async throws {
        // Any of these can come from a proxy, a sign-in page or a server being updated.
        for (status, body) in [(400, "<html></html>"), (403, ""), (403, #"{"reason":"attestation_invalid"}"#), (409, #"{"reason":"challenge_invalid_or_used"}"#)] {
            RoutedURLProtocol.reset { _, _ in .init(status: status, body: body) }
            let store = MemoryCredentialStore()
            store.secret = "s"
            let deletion = try XCTUnwrap(launch(store: store).deletion)
            for _ in 0..<5 { do { _ = try await deletion.run(); XCTFail() } catch {} }
            XCTAssertEqual(hold(store), .retrying, "\(status): many tries in a moment")
            await assertStopWaiting(deletion, ends: false)
            clock.now.addTimeInterval(86_400)
            do { _ = try await deletion.run(); XCTFail() } catch {}
            XCTAssertEqual(hold(store), .cannotBeAnswered, "\(status)")
            defaults = UserDefaults(suiteName: "deletion-retry-\(UUID().uuidString)")!
        }
        let store = MemoryCredentialStore()
        store.secret = "s"
        RoutedURLProtocol.reset { _, _ in .init(status: 400, body: "{}") }
        let deletion = try XCTUnwrap(launch(store: store).deletion)
        do { _ = try await deletion.run(); XCTFail() } catch {}
        clock.now.addTimeInterval(172_800)
        do { _ = try await deletion.run(); XCTFail() } catch {}
        XCTAssertEqual(hold(store), .retrying, "twice, days apart")
    }

    func testALastingRefusalStaysThroughNoNetworkAndEndsWithAnAnswerThatWillChange() async throws {
        let reply = LockedReply(.init(status: 400, body: #"{"reason":"bad_request"}"#))
        RoutedURLProtocol.reset { _, _ in reply.value }
        let store = MemoryCredentialStore()
        store.secret = "s"
        let deletion = try XCTUnwrap(launch(store: store).deletion)
        await refuseForGood(deletion)
        XCTAssertEqual(hold(store), .cannotBeAnswered)
        reply.value = .failing(.timedOut)
        do { _ = try await deletion.run(); XCTFail() } catch {}
        XCTAssertEqual(hold(store), .cannotBeAnswered, "no network says nothing about the refusal")
        reply.value = .init(status: 409, body: #"{"reason":"erasure_in_progress"}"#)
        do { _ = try await deletion.run(); XCTFail() } catch {}
        XCTAssertEqual(hold(store), .retrying)
    }

    func testStoppingWaitingWhileARequestIsOnItsWayLeavesNothingForTheNextDeletion() async throws {
        let reply = LockedReply(.init(status: 400, body: "{}"))
        let isAsked = LockedFlag(false)
        RoutedURLProtocol.reset { _, _ in
            if isAsked.value { Thread.sleep(forTimeInterval: 0.2) }
            isAsked.value = true
            return reply.value
        }
        let store = MemoryCredentialStore()
        store.secret = "s"
        let deletion = try XCTUnwrap(launch(store: store).deletion)
        await refuseForGood(deletion)
        let count = deletions()
        let running = Task { try await deletion.run() }
        while deletions() == count { try await Task.sleep(nanoseconds: 1_000_000) }
        await assertStopWaiting(deletion, ends: true)
        do { _ = try await running.value; XCTFail() } catch {}
        XCTAssertFalse(ServerDataDeletion.isPending(in: defaults))
        // A new deletion starts from the beginning.
        reply.value = .failing(.timedOut)
        do { _ = try await deletion.run(); XCTFail() } catch {}
        XCTAssertEqual(hold(store), .retrying)
        clock.now.addTimeInterval(61)
        reply.value = .init(status: 202, body: "{}")
        let outcome = await deletion.finishIfPending()
        XCTAssertNotNil(outcome, "the first wait is a minute, not what the last deletion had reached")
    }

    func testAPhoneThatIsNotTheOneThatAskedCannotBeAnswered() async throws {
        RoutedURLProtocol.reset { _, _ in .failing(.timedOut) }
        let store = MemoryCredentialStore()
        store.secret = "s"
        do { _ = try await XCTUnwrap(launch(store: store).deletion).run(); XCTFail() } catch {}
        XCTAssertEqual(hold(store), .retrying)
        store.deviceID = UUID()
        XCTAssertEqual(hold(store), .cannotBeAnswered)
    }

    func testStoppingWaitingEndsTheHoldWithoutSayingDeletedAndKeepsANote() async throws {
        RoutedURLProtocol.reset { _, _ in .init(status: 400, body: #"{"reason":"bad_request"}"#) }
        let store = MemoryCredentialStore()
        store.secret = "s"
        let deletion = try XCTUnwrap(launch(store: store).deletion)
        await refuseForGood(deletion)
        await assertStopWaiting(deletion, ends: true)
        XCTAssertFalse(ServerDataDeletion.isPending(in: defaults))
        XCTAssertTrue(ServerDataDeletion.awaitsTeamUse(in: defaults), "nothing is sent until the player uses a team")
        XCTAssertTrue(ServerDataDeletion.isNotConfirmed(in: defaults))
        XCTAssertFalse(ServerDataDeletion.allowsSending(in: defaults, isServerDeletion: false))
        XCTAssertEqual(hold(store), .none)
        // It survives a launch, and goes only when a later deletion is completed.
        XCTAssertTrue(ServerDataDeletion.isNotConfirmed(in: defaults))
        ServerDataDeletion.endAwaitingTeamUse(in: defaults)
        XCTAssertTrue(ServerDataDeletion.isNotConfirmed(in: defaults), "using a team doesn't clear it")
        RoutedURLProtocol.reset { _, _ in .init(status: 202, body: "{}") }
        _ = try await XCTUnwrap(launch(store: store).deletion).run()
        XCTAssertFalse(ServerDataDeletion.isNotConfirmed(in: defaults))
    }

    func testARevokedDeviceIsOnlyToldToWriteToUs() async throws {
        RoutedURLProtocol.reset { _, _ in .init(status: 403, body: #"{"reason":"device_secret_revoked"}"#) }
        let store = MemoryCredentialStore()
        store.secret = "s"
        let deletion = try XCTUnwrap(launch(store: store).deletion)
        do { _ = try await deletion.run(); XCTFail() } catch {}
        XCTAssertEqual(hold(store), .revoked)
        XCTAssertTrue(hold(store).isStuck)
        await assertStopWaiting(deletion, ends: false)
        // Nothing after it makes it look otherwise.
        for reply: RoutedURLProtocol.Reply in [.failing(.timedOut), .init(status: 400, body: "{}")] {
            RoutedURLProtocol.reset { _, _ in reply }
            await refuseForGood(try XCTUnwrap(launch(store: store).deletion))
            XCTAssertEqual(hold(store), .revoked)
        }
        XCTAssertTrue(ServerDataDeletion.isPending(in: defaults))
    }

    func testTheEmailToUsNamesTheTeamAndNeverACode() {
        let teams = [TeamMembership(code: "QX7K2M", name: "Sunday Rovers"), TeamMembership(code: "ZZ9PLA", name: "zz9pla"),
                     TeamMembership(code: "NONAME")]
        let body = DeletionHelpEmail.body(teams: teams)
        XCTAssertTrue(body.contains("Sunday Rovers"))
        for code in ["QX7K2M", "ZZ9PLA", "NONAME"] { XCTAssertFalse(body.localizedCaseInsensitiveContains(code), code) }
        let url = DeletionHelpEmail.url(teams: teams).absoluteString.removingPercentEncoding ?? ""
        XCTAssertTrue(url.hasPrefix("mailto:info@nicemohawk.com"))
        for code in ["QX7K2M", "ZZ9PLA", "NONAME"] { XCTAssertFalse(url.localizedCaseInsensitiveContains(code), code) }
        XCTAssertFalse(DeletionHelpEmail.body(teams: []).contains("team"))
    }
}

private final class LockedReply: @unchecked Sendable {
    private let lock = NSLock()
    private var reply: RoutedURLProtocol.Reply
    init(_ reply: RoutedURLProtocol.Reply) { self.reply = reply }
    var value: RoutedURLProtocol.Reply {
        get { lock.withLock { reply } }
        set { lock.withLock { reply = newValue } }
    }
}
