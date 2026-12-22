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
        return APIClient(baseURL: baseURL, apiKey: "SECRET", deviceID: deviceID, session: URLSession(configuration: config))
    }

    private func makeDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("queuesafety-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func payload() -> MatchPayload {
        MatchPayload(uuid: UUID(), recordedAt: Date(timeIntervalSince1970: 0), coordinates: [[40, -83]],
                     events: [], fieldUUID: nil, teamCode: "ABC123", stats: MatchStats())
    }

    private func uploadFiles(in directory: URL) -> [URL] {
        let files = try? FileManager.default.contentsOfDirectory(at: directory.appendingPathComponent("uploads"), includingPropertiesForKeys: nil)
        return files ?? []
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), "timed out")
    }

    // MARK: Refusals

    func testFailuresThatWillRepeatAreRefusedAndTheRestKeepRetrying() {
        for status in [400, 403, 413, 415, 422] {
            XCTAssertNotNil(UploadFailurePolicy.refusal(for: APIError.httpStatus(status)), "\(status)")
        }
        for status in [401, 402, 404, 408, 425, 429, 500, 502, 503] {
            XCTAssertNil(UploadFailurePolicy.refusal(for: APIError.httpStatus(status)), "\(status)")
        }
        XCTAssertEqual(UploadFailurePolicy.refusal(for: APIError.rejected(status: 422, reason: "too_many_points")), "HTTP 422 (too_many_points)")
        XCTAssertNil(UploadFailurePolicy.refusal(for: APIError.rejected(status: 429, reason: "slow_down")))
        XCTAssertNil(UploadFailurePolicy.refusal(for: APIError.deviceSecret(.invalid)), "a 403 about the secret gets mended, not given up on")
        XCTAssertNil(UploadFailurePolicy.refusal(for: APIError.teamSubscriptionRequired))
        XCTAssertNil(UploadFailurePolicy.refusal(for: URLError(.notConnectedToInternet)))
        XCTAssertNotNil(UploadFailurePolicy.refusal(for: DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: ""))))
    }

    func testARefusedUploadStaysOnDiskAndIsNotSentAgain() async throws {
        StubURLProtocol.reset(statusCode: 422)
        let directory = try makeDirectory()
        let queue = UploadQueue(directory: directory, client: stubbedClient())
        try queue.enqueue(match: payload())

        let remaining = await queue.flush()
        XCTAssertEqual(remaining, 0, "nothing left to try")
        XCTAssertEqual(queue.pending.count, 1, "kept")
        XCTAssertEqual(queue.pending.first?.refusal, "HTTP 422")
        XCTAssertEqual(StubURLProtocol.recorder.requests.count, 1)

        _ = await queue.flush()
        XCTAssertEqual(StubURLProtocol.recorder.requests.count, 1, "not sent again")

        let reloaded = UploadQueue(directory: directory, client: stubbedClient())
        XCTAssertEqual(reloaded.pending.first?.refusal, "HTTP 422", "still marked after a relaunch")
        XCTAssertEqual(reloaded.retryableCount, 0)
        reloaded.discardAll()
        XCTAssertTrue(uploadFiles(in: directory).isEmpty, "deleting the player's data takes refused uploads too")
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
}
