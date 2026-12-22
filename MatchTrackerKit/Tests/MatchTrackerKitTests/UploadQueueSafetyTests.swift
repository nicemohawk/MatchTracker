import XCTest
@testable import MatchTrackerKit

/// Runs each call after a pause, and counts how many ran at once, so a test can hold a flush in flight.
private final class SlowClient: APIPerforming, @unchecked Sendable {
    private let inner: APIClient
    private let delay: Duration
    private let lock = NSLock()
    private var running = 0
    private var peakConcurrency = 0
    private var startedCalls = 0

    init(inner: APIClient, delay: Duration = .milliseconds(150)) {
        self.inner = inner
        self.delay = delay
    }

    var peak: Int { lock.withLock { peakConcurrency } }
    var started: Int { lock.withLock { startedCalls } }

    private func enter() {
        lock.withLock {
            startedCalls += 1
            running += 1
            peakConcurrency = max(peakConcurrency, running)
        }
    }

    private func leave() { lock.withLock { running -= 1 } }

    func perform<T>(_ operation: @Sendable (APIClient) async throws -> T) async throws -> T {
        enter()
        defer { leave() }
        try await Task.sleep(for: delay)
        return try await operation(inner)
    }
}

final class UploadQueueSafetyTests: XCTestCase {
    private let baseURL = URL(string: "https://example.test")!
    private let deviceID = UUID(uuidString: "00000000-0000-0000-0000-0000000000DE")!

    private func stubbedClient() -> APIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return APIClient(baseURL: baseURL, deviceID: deviceID, deviceSecret: "SECRET", session: URLSession(configuration: config))
    }

    private func makeDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("queuesafety-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func payload() -> MatchPayload {
        MatchPayload(uuid: UUID(), recordedAt: Date(timeIntervalSince1970: 0), events: [], fieldUUID: nil, teamCode: "ABC123", stats: MatchStats())
    }

    private func uploadFiles(in directory: URL) -> [URL] {
        let files = try? FileManager.default.contentsOfDirectory(at: directory.appendingPathComponent("uploads"), includingPropertiesForKeys: nil)
        return (files ?? []).filter { $0.pathExtension == "json" }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), "timed out")
    }

    // MARK: Refusals

    func testOnlyFailuresThatWillRepeatCountAsRefusals() {
        for status in [400, 413, 415, 422] {
            XCTAssertEqual(UploadFailurePolicy.refusal(for: APIError.httpStatus(status)), .needsRepeating("HTTP \(status)"), "\(status)")
        }
        for status in [401, 402, 403, 404, 408, 425, 429, 500, 502, 503] {
            XCTAssertNil(UploadFailurePolicy.refusal(for: APIError.httpStatus(status)), "\(status)")
        }
        XCTAssertEqual(UploadFailurePolicy.refusal(for: APIError.rejected(status: 422, reason: "too_many_points")), .needsRepeating("HTTP 422 (too_many_points)"))
        XCTAssertNil(UploadFailurePolicy.refusal(for: APIError.rejected(status: 429, reason: "slow_down")))
        XCTAssertNil(UploadFailurePolicy.refusal(for: APIError.deviceSecret(.invalid)), "a 403 about the secret gets mended, not given up on")
        XCTAssertNil(UploadFailurePolicy.refusal(for: APIError.teamSubscriptionRequired))
        XCTAssertNil(UploadFailurePolicy.refusal(for: URLError(.notConnectedToInternet)))
        XCTAssertEqual(UploadFailurePolicy.refusal(for: DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: ""))), .permanent("payload can't be read"))
    }

    func testA403IsPermanentOnlyWithAReasonTheAppRecognises() {
        XCTAssertEqual(UploadFailurePolicy.refusal(for: APIError.rejected(status: 403, reason: "removed")), .permanent("HTTP 403 (removed)"))
        XCTAssertNil(UploadFailurePolicy.refusal(for: APIError.rejected(status: 403, reason: "something_new")))
        XCTAssertNil(UploadFailurePolicy.refusal(for: APIError.rejected(status: 403, reason: nil)))
        XCTAssertNil(UploadFailurePolicy.refusal(for: APIError.httpStatus(403)), "a proxy or captive portal")
    }

    func testAProxysForbiddenIsRetriedNotRetired() async throws {
        StubURLProtocol.reset(statusCode: 403, body: Data("<html>blocked</html>".utf8))
        let queue = UploadQueue(directory: try makeDirectory(), client: stubbedClient(), appBuild: "1")
        try queue.enqueue(match: payload())
        let remaining = await queue.flush()
        XCTAssertEqual(remaining, 1)
        XCTAssertNil(queue.pending.first?.refusal)
        XCTAssertEqual(queue.pending.first?.attempts, 1)
    }

    func testAMalformedAnswerIsRefusedOnlyWhenItRepeatsFromAnotherBuildOrADayLater() async throws {
        StubURLProtocol.reset(statusCode: 422)
        let directory = try makeDirectory()
        let queue = UploadQueue(directory: directory, client: stubbedClient(), appBuild: "1")
        try queue.enqueue(match: payload())

        _ = await queue.flush()
        XCTAssertNil(queue.pending.first?.refusal, "once may be a server mid-deploy")
        XCTAssertEqual(queue.pending.first?.refusalCount, 1)
        XCTAssertEqual(queue.retryableCount, 1)

        // The same build again, straight away, is not a second opinion.
        queue.makeDue()
        _ = await queue.flush()
        XCTAssertNil(queue.pending.first?.refusal)

        // The next build is asked again, and refused again.
        let nextBuild = UploadQueue(directory: directory, client: stubbedClient(), appBuild: "2")
        nextBuild.makeDue()
        _ = await nextBuild.flush()
        XCTAssertEqual(nextBuild.pending.first?.refusal, "HTTP 422")
        XCTAssertEqual(nextBuild.refusedCount, 1)
        XCTAssertEqual(nextBuild.retryableCount, 0, "nothing left to try")
    }

    func testARefusedUploadStaysOnDiskAndIsNotSentAgainByTheBuildThatSawItRefused() async throws {
        StubURLProtocol.reset(statusCode: 403, body: Data(#"{"reason":"removed"}"#.utf8))
        let directory = try makeDirectory()
        let queue = UploadQueue(directory: directory, client: stubbedClient(), appBuild: "1")
        try queue.enqueue(match: payload())

        let remaining = await queue.flush()
        XCTAssertEqual(remaining, 0, "nothing left to try")
        XCTAssertEqual(queue.pending.count, 1, "kept")
        XCTAssertEqual(queue.pending.first?.refusal, "HTTP 403 (removed)")
        XCTAssertEqual(queue.refusedCount, 1)
        XCTAssertEqual(StubURLProtocol.recorder.requests.count, 1)

        _ = await queue.flush()
        XCTAssertEqual(StubURLProtocol.recorder.requests.count, 1, "not sent again")

        let reloaded = UploadQueue(directory: directory, client: stubbedClient(), appBuild: "1")
        XCTAssertEqual(reloaded.pending.first?.refusal, "HTTP 403 (removed)", "still marked after a relaunch")
        XCTAssertEqual(reloaded.retryableCount, 0)

        // A new build tries it once more.
        StubURLProtocol.reset(statusCode: 204)
        let updated = UploadQueue(directory: directory, client: stubbedClient(), appBuild: "2")
        XCTAssertEqual(updated.retryableCount, 1)
        _ = await updated.flush()
        XCTAssertTrue(updated.pending.isEmpty, "it went through this time")
        XCTAssertEqual(StubURLProtocol.recorder.requests.count, 1)
    }

    func testARefusedUploadRefusedAgainByTheNextBuildWaitsForTheOneAfter() async throws {
        StubURLProtocol.reset(statusCode: 403, body: Data(#"{"reason":"removed"}"#.utf8))
        let directory = try makeDirectory()
        let first = UploadQueue(directory: directory, client: stubbedClient(), appBuild: "1")
        try first.enqueue(match: payload())
        _ = await first.flush()

        let second = UploadQueue(directory: directory, client: stubbedClient(), appBuild: "2")
        _ = await second.flush()
        XCTAssertEqual(StubURLProtocol.recorder.requests.count, 2)
        _ = await second.flush()
        XCTAssertEqual(StubURLProtocol.recorder.requests.count, 2, "once per build")
        XCTAssertEqual(second.refusedCount, 1)
    }

    func testBusyAndUnauthorisedServersAreRetried() async throws {
        for status in [401, 408, 429, 500, 503] {
            StubURLProtocol.reset(statusCode: status)
            let queue = UploadQueue(directory: try makeDirectory(), client: stubbedClient())
            try queue.enqueue(match: payload())
            let remaining = await queue.flush()
            XCTAssertEqual(remaining, 1, "\(status)")
            XCTAssertNil(queue.pending.first?.refusal, "\(status)")
            XCTAssertEqual(queue.pending.first?.attempts, 1, "\(status)")
        }
    }

    func testAPayloadThatCannotBeReadIsRefusedWithoutAskingTheServer() async throws {
        StubURLProtocol.reset(statusCode: 204)
        let directory = try makeDirectory()
        let uploads = directory.appendingPathComponent("uploads", isDirectory: true)
        try FileManager.default.createDirectory(at: uploads, withIntermediateDirectories: true)
        let broken = PendingUpload(id: UUID(), kind: .match, payloadJSON: Data("not json".utf8))
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(broken).write(to: uploads.appendingPathComponent("\(broken.id.uuidString).json"))

        let queue = UploadQueue(directory: directory, client: stubbedClient())
        _ = await queue.flush()
        XCTAssertNotNil(queue.pending.first?.refusal)
        XCTAssertTrue(StubURLProtocol.recorder.requests.isEmpty)
    }

    func testAnUploadSavedBeforeRefusalsExistedStillLoads() throws {
        let directory = try makeDirectory()
        let uploads = directory.appendingPathComponent("uploads", isDirectory: true)
        try FileManager.default.createDirectory(at: uploads, withIntermediateDirectories: true)
        let id = UUID()
        let old = """
        {"id":"\(id.uuidString)","kind":"match","payloadJSON":"","attempts":2,"nextAttempt":"2023-11-14T22:13:20Z"}
        """
        try Data(old.utf8).write(to: uploads.appendingPathComponent("\(id.uuidString).json"))
        let queue = UploadQueue(directory: directory, client: stubbedClient())
        XCTAssertEqual(queue.pending.count, 1)
        XCTAssertNil(queue.pending.first?.refusal)
    }

    // MARK: Discarding while a flush is running

    func testWhatWasDiscardedDuringAFailingFlushStaysGone() async throws {
        StubURLProtocol.reset(statusCode: 500)
        let directory = try makeDirectory()
        let slow = SlowClient(inner: stubbedClient())
        let queue = UploadQueue(directory: directory, client: slow)
        try queue.enqueue(match: payload())

        let flushing = Task { await queue.flush() }
        try await waitUntil { slow.started == 1 }
        queue.discardAll()
        _ = await flushing.value

        XCTAssertTrue(queue.pending.isEmpty)
        XCTAssertTrue(uploadFiles(in: directory).isEmpty, "the failure did not write the item back")
        XCTAssertTrue(UploadQueue(directory: directory, client: stubbedClient()).pending.isEmpty)
    }

    func testOneFlushRunsAtATimeAndNothingIsSentTwice() async throws {
        StubURLProtocol.reset(statusCode: 204)
        let slow = SlowClient(inner: stubbedClient())
        let queue = UploadQueue(directory: try makeDirectory(), client: slow)
        try queue.enqueue(match: payload())
        try queue.enqueue(match: payload())

        async let first = queue.flush()
        async let second = queue.flush()
        async let third = queue.flush()
        _ = await (first, second, third)

        XCTAssertEqual(slow.peak, 1)
        XCTAssertEqual(StubURLProtocol.recorder.requests.count, 2)
        XCTAssertTrue(queue.pending.isEmpty)
    }

    func testWhatIsQueuedWhileAFlushRunsIsStillSentByIt() async throws {
        StubURLProtocol.reset(statusCode: 204)
        let slow = SlowClient(inner: stubbedClient())
        let queue = UploadQueue(directory: try makeDirectory(), client: slow)
        try queue.enqueue(match: payload())

        let running = Task { await queue.flush() }
        try await waitUntil { slow.started == 1 }
        try queue.enqueue(match: payload())
        _ = await queue.flush()   // returns at once: one is already running
        let remaining = await running.value

        XCTAssertEqual(remaining, 0)
        XCTAssertEqual(StubURLProtocol.recorder.requests.count, 2)
    }

    // MARK: Cancelling

    func testACancelledFlushLeavesTheUploadWithoutAFailureOnRecord() async throws {
        StubURLProtocol.reset(statusCode: 204)
        let queue = UploadQueue(directory: try makeDirectory(), client: SlowClient(inner: stubbedClient(), delay: .seconds(30)))
        try queue.enqueue(match: payload())
        let flushing = Task { await queue.flush() }
        try await Task.sleep(for: .milliseconds(50))
        flushing.cancel()
        let remaining = await flushing.value

        XCTAssertEqual(remaining, 1)
        XCTAssertEqual(queue.pending.first?.attempts, 0)
        XCTAssertNil(queue.pending.first?.lastError)
    }

    // MARK: Suspending

    func testSuspendingWaitsForTheRequestInFlightAndHoldsEverythingElse() async throws {
        StubURLProtocol.reset(statusCode: 204)
        let slow = SlowClient(inner: stubbedClient())
        let queue = UploadQueue(directory: try makeDirectory(), client: slow)
        try queue.enqueue(match: payload())
        try queue.enqueue(match: payload())

        let flushing = Task { await queue.flush() }
        try await waitUntil { slow.started == 1 }
        await queue.suspend()
        XCTAssertEqual(StubURLProtocol.recorder.requests.count, 1, "the one in flight finished, the next never started")

        _ = await flushing.value
        _ = await queue.flush()
        XCTAssertEqual(StubURLProtocol.recorder.requests.count, 1, "suspended")
        XCTAssertEqual(queue.pending.count, 1)

        queue.resume()
        _ = await queue.flush()
        XCTAssertEqual(StubURLProtocol.recorder.requests.count, 2)
        XCTAssertTrue(queue.pending.isEmpty)
    }

    func testSuspendingAnIdleQueueReturnsAtOnce() async throws {
        let queue = UploadQueue(directory: try makeDirectory(), client: stubbedClient())
        await queue.suspend()
        queue.resume()
    }

    // MARK: Routes are never sent

    func testAMatchQueuedByAnEarlierBuildGoesOutWithAnEmptyTrackAndOnlyTheFiveStats() async throws {
        StubURLProtocol.reset(statusCode: 204)
        let directory = try makeDirectory()
        let uploads = directory.appendingPathComponent("uploads", isDirectory: true)
        try FileManager.default.createDirectory(at: uploads, withIntermediateDirectories: true)
        // As an earlier build wrote it: the whole route, heart rate and effort in the stats.
        let id = UUID()
        let old = """
        {"track":{"coordinates":[[40.0,-83.0],[40.1,-83.1]]},"recorded_at":"2026-01-01T10:00:00Z","uuid":"\(id.uuidString)",
         "events":[],"team_code":"ABC123","stats":{"total_distance_m":5,"time_on_pitch_s":6,"sprint_count":1,"run_count":2,
         "workrate_score":70,"speed_zones":{"standing_s":1},"avg_hr":150,"effort_source":"hr","position_role":"forward"}}
        """
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let item = PendingUpload(id: id, kind: .match, payloadJSON: Data(old.utf8))
        try encoder.encode(item).write(to: uploads.appendingPathComponent("\(id.uuidString).json"))

        let queue = UploadQueue(directory: directory, client: stubbedClient())
        _ = await queue.flush()
        let body = try XCTUnwrap(StubURLProtocol.recorder.requests.first?.body)
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let session = try XCTUnwrap((sent["sessions"] as? [[String: Any]])?.first)
        XCTAssertEqual(((session["track"] as? [String: Any])?["coordinates"] as? [Any])?.count, 0, "no route")
        XCTAssertEqual((session["stats"] as? [String: Any])?.keys.sorted(), ["sprint_count", "time_on_pitch_s", "total_distance_m"])
    }

    // MARK: Consent

    private func field(_ name: String = "Home") -> FieldModel {
        let corner = Coordinate2D(latitude: 40, longitude: -83)
        return FieldModel(id: UUID(), name: name, createdAt: Date(timeIntervalSince1970: 0), outline: [corner],
                          rectangle: OrientedRectangle(center: corner, lengthMeters: 100, widthMeters: 60, headingDegrees: 0, corners: []),
                          source: .trained, observationCount: 1)
    }

    func testFieldsQueuedBeforeSharingWasTurnedOffAreNotSent() async throws {
        StubURLProtocol.reset(statusCode: 204)
        let sharing = LockedFlag(true)
        let queue = UploadQueue(directory: try makeDirectory(), client: stubbedClient(),
                                isAllowed: { kind in kind != .fields || sharing.value })
        try queue.enqueue(fields: [field()])
        try queue.enqueue(match: payload())
        sharing.value = false

        let remaining = await queue.flush()
        XCTAssertEqual(remaining, 0)
        XCTAssertEqual(StubURLProtocol.recorder.requests.count, 1, "the match only")
        XCTAssertTrue(queue.pending.isEmpty, "the fields were dropped, not kept")
    }

    func testTurningSharingOffDiscardsQueuedFieldsAndLeavesMatches() throws {
        let queue = UploadQueue(directory: try makeDirectory(), client: stubbedClient())
        try queue.enqueue(fields: [field()])
        try queue.enqueue(match: payload())
        queue.discard(kind: .fields)
        XCTAssertEqual(queue.pending.map(\.kind), [.match])
    }

    func testUploadingFieldsAgainWhileOfflineAddsToOneBatch() throws {
        let directory = try makeDirectory()
        let queue = UploadQueue(directory: directory, client: stubbedClient())
        let first = field("First")
        try queue.enqueue(fields: [first])
        try queue.enqueue(fields: [first])
        var renamed = first
        renamed.name = "Renamed"
        try queue.enqueue(fields: [renamed, field("Second")])

        XCTAssertEqual(queue.pending.count, 1)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let batch = try decoder.decode([FieldModel].self, from: try XCTUnwrap(queue.pending.first).payloadJSON)
        XCTAssertEqual(batch.map(\.name).sorted(), ["Renamed", "Second"])
        XCTAssertEqual(uploadFiles(in: directory).count, 1)
    }

    // MARK: Deleting server data

    private func defaultsSuite() -> UserDefaults {
        let name = "deletion-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
        return UserDefaults(suiteName: name)!
    }

    func testTheDeletionMarkerHoldsUploadsAcrossAKillUntilTheServerAnswers() async throws {
        StubURLProtocol.reset(statusCode: 204)
        let directory = try makeDirectory()
        let defaults = defaultsSuite()
        let queue = UploadQueue(directory: directory, client: stubbedClient())
        try queue.enqueue(match: payload())

        // The request goes out, and no answer arrives before the app is killed.
        let silent = ServerDataDeletion(defaults: defaults, queue: queue) { throw URLError(.timedOut) }
        do { try await silent.run(); XCTFail("no answer") } catch {}
        XCTAssertTrue(ServerDataDeletion.isPending(in: defaults))
        _ = await queue.flush()
        XCTAssertTrue(StubURLProtocol.recorder.requests.isEmpty, "held")

        // The next launch asks again before sending anything, and then discards what was queued.
        let relaunched = UploadQueue(directory: directory, client: stubbedClient())
        let requests = RequestCounter()
        let deletion = ServerDataDeletion(defaults: defaults, queue: relaunched, now: { Date().addingTimeInterval(7200) }) { requests.increment(); return DeviceDeletion() }
        let deleted = await deletion.finishIfPending()
        XCTAssertEqual(deleted, .deleted(teamEventsRemoved: 0))
        XCTAssertEqual(requests.value, 1)
        XCTAssertFalse(ServerDataDeletion.isPending(in: defaults))
        XCTAssertTrue(relaunched.pending.isEmpty, "what was queued is not put back")
        XCTAssertTrue(uploadFiles(in: directory).isEmpty)
    }

    func testWritingTheMarkerThrowsAwayWhatWaitsAndAnyRefusalKeepsTheHold() async throws {
        StubURLProtocol.reset(statusCode: 204)
        let defaults = defaultsSuite()
        let directory = try makeDirectory()
        let queue = UploadQueue(directory: directory, client: stubbedClient())
        try queue.enqueue(match: payload())
        let deletion = ServerDataDeletion(defaults: defaults, queue: queue) { throw APIError.httpStatus(403) }
        do { try await deletion.run(); XCTFail("refused") } catch {}
        XCTAssertTrue(ServerDataDeletion.isPending(in: defaults), "held whatever the answer")
        XCTAssertTrue(queue.pending.isEmpty, "discarded when the request was made, not when it succeeded")
        XCTAssertTrue(uploadFiles(in: directory).isEmpty)
        XCTAssertFalse(ServerDataDeletion.allowsSending(in: defaults, isServerDeletion: false))
        XCTAssertTrue(ServerDataDeletion.allowsSending(in: defaults, isServerDeletion: true))
        _ = await queue.flush()
        XCTAssertTrue(StubURLProtocol.recorder.requests.isEmpty)
    }

    func testAnUploadThatNeverReachedTheServerIsNotCountedAgainstIt() {
        let held: [Error] = [DeviceRegistrationError.backingOff(until: Date()), DeviceRegistrationError.notPermitted,
                             DeviceRegistrationError.unsupported, DeviceRegistrationError.keychainLocked,
                             URLError(.notConnectedToInternet), APIError.erasureInProgress]
        for error in held { XCTAssertTrue(UploadQueue.isNotTheUploadsFault(error), "\(error)") }
        let counted: [Error] = [URLError(.timedOut), APIError.httpStatus(503), DeviceRegistrationError.revoked, APIError.unreadableAnswer]
        for error in counted { XCTAssertFalse(UploadQueue.isNotTheUploadsFault(error), "\(error)") }
    }

    func testARetryThatFindsTheDeviceGoneEndsTheDeletion() async throws {
        for gone: Error in [ServerDataDeletion.DeviceGone()] {
            let defaults = defaultsSuite()
            let queue = UploadQueue(directory: try makeDirectory(), client: stubbedClient())
            let answers = LockedFlag(false)
            let deletion = ServerDataDeletion(defaults: defaults, queue: queue) {
                if !answers.value { throw URLError(.timedOut) }
                throw gone
            }
            do { try await deletion.run(); XCTFail("no answer") } catch {}
            answers.value = true
            let outcome = try await deletion.run()
            XCTAssertEqual(outcome, .alreadyGone, "\(gone)")
            XCTAssertFalse(ServerDataDeletion.isPending(in: defaults))
            XCTAssertTrue(ServerDataDeletion.awaitsTeamUse(in: defaults))
        }
    }

    func testAnUploadTheServerAnswersWhileErasingStaysQueuedWithoutAnAttemptCounted() async throws {
        StubURLProtocol.reset(statusCode: 409, body: Data(#"{"reason":"erasure_in_progress"}"#.utf8))
        let queue = UploadQueue(directory: try makeDirectory(), client: stubbedClient())
        try queue.enqueue(match: payload())
        _ = await queue.flush()
        let item = try XCTUnwrap(queue.pending.first)
        XCTAssertEqual(item.attempts, 0)
        XCTAssertNil(item.refusal)
        XCTAssertEqual(StubURLProtocol.recorder.requests.count, 1)
    }

    func testARefusedSecretOrARevokedDeviceLeavesTheDeletionUnconfirmed() async throws {
        for refused: Error in [APIError.deviceSecret(.invalid), APIError.deviceSecret(.required), DeviceRegistrationError.revoked,
                               DeviceRegistrationError.unsupported] {
            let defaults = defaultsSuite()
            let queue = UploadQueue(directory: try makeDirectory(), client: stubbedClient())
            let deletion = ServerDataDeletion(defaults: defaults, queue: queue) { throw refused }
            for _ in 0..<2 { do { try await deletion.run(); XCTFail("not confirmed") } catch {} }
            XCTAssertTrue(ServerDataDeletion.isPending(in: defaults), "\(refused)")
            XCTAssertFalse(ServerDataDeletion.awaitsTeamUse(in: defaults))
        }
    }

    func testTheFirstRequestDoesNotTreatAMissingDeviceAsDone() async throws {
        let defaults = defaultsSuite()
        let queue = UploadQueue(directory: try makeDirectory(), client: stubbedClient())
        let deletion = ServerDataDeletion(defaults: defaults, queue: queue) { throw APIError.httpStatus(404) }
        do { try await deletion.run(); XCTFail("first answer") } catch {}
        XCTAssertTrue(ServerDataDeletion.isPending(in: defaults))
    }

    func testAnAnswerCarriesTheTeamEventCountAndOpensTheRequestCount() async throws {
        let defaults = defaultsSuite()
        let queue = UploadQueue(directory: try makeDirectory(), client: stubbedClient())
        let deletion = ServerDataDeletion(defaults: defaults, queue: queue) { DeviceDeletion(deletedTeamEvents: 12) }
        XCTAssertEqual(ServerDataDeletion.requestCount(in: defaults), 0)
        let outcome = try await deletion.run()
        XCTAssertEqual(outcome, .deleted(teamEventsRemoved: 12))
        XCTAssertEqual(ServerDataDeletion.requestCount(in: defaults), 1)
        ServerDataDeletion.endAwaitingTeamUse(in: defaults)
        XCTAssertFalse(ServerDataDeletion.awaitsTeamUse(in: defaults))
    }

    func testARelaunchWithAWaitingDeletionStopsSendingAtOnce() async throws {
        StubURLProtocol.reset(statusCode: 204)
        let defaults = defaultsSuite()
        defaults.set(Date(), forKey: "serverDeletionRequestedAt")
        let queue = UploadQueue(directory: try makeDirectory(), client: stubbedClient())
        _ = ServerDataDeletion(defaults: defaults, queue: queue) { DeviceDeletion() }
        try queue.enqueue(match: payload())
        _ = await queue.flush()
        XCTAssertTrue(StubURLProtocol.recorder.requests.isEmpty)
    }

    func testTwoDeletionRequestsAtOnceSendOne() async throws {
        let defaults = defaultsSuite()
        let queue = UploadQueue(directory: try makeDirectory(), client: stubbedClient())
        let requests = RequestCounter()
        let deletion = ServerDataDeletion(defaults: defaults, queue: queue) {
            requests.increment()
            try await Task.sleep(for: .milliseconds(200))
            return DeviceDeletion()
        }
        async let first = deletion.run()
        try await Task.sleep(for: .milliseconds(50))
        do {
            try await deletion.run()
            XCTFail("the second should have been turned away")
        } catch {
            XCTAssertEqual(error as? ServerDataDeletion.DeletionError, .alreadyInProgress)
        }
        _ = try await first
        XCTAssertEqual(requests.value, 1)
        XCTAssertFalse(deletion.isPending)
    }
}

final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Bool
    init(_ value: Bool) { stored = value }
    var value: Bool {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

private final class RequestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}
