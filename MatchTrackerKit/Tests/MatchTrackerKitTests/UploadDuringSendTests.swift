import XCTest
@testable import MatchTrackerKit

/// Holds each call until the test opens the gate, so the queue can be changed while a send is on its way.
private final class GatedClient: APIPerforming, @unchecked Sendable {
    private let inner: APIClient
    private let lock = NSLock()
    private var isOpen = false
    private var startedCalls = 0

    init(inner: APIClient) { self.inner = inner }

    var started: Int { lock.withLock { startedCalls } }
    func open() { lock.withLock { isOpen = true } }

    func perform<T>(_ operation: @Sendable (APIClient) async throws -> T) async throws -> T {
        lock.withLock { startedCalls += 1 }
        while !lock.withLock({ isOpen }) { try await Task.sleep(for: .milliseconds(5)) }
        return try await operation(inner)
    }
}

/// What happens to the queue while a request is in flight.
final class UploadDuringSendTests: XCTestCase {
    private func makeQueue(statusCode: Int = 204, body: Data = Data()) -> (queue: UploadQueue, gate: GatedClient) {
        StubURLProtocol.reset(statusCode: statusCode, body: body)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let client = APIClient(baseURL: URL(string: "https://example.test")!, deviceID: UUID(), deviceSecret: "s", session: URLSession(configuration: config))
        let gated = GatedClient(inner: client)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("duringsend-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return (UploadQueue(directory: directory, client: gated), gated)
    }

    private func match(_ id: UUID = UUID(), team: String? = "ABC123") -> MatchPayload {
        MatchPayload(uuid: id, recordedAt: Date(timeIntervalSince1970: 0), events: [], fieldUUID: nil, teamCode: team, stats: MatchStats())
    }

    private func field(_ name: String) -> FieldModel {
        FieldModel(id: UUID(), name: name, createdAt: Date(timeIntervalSince1970: 0), outline: [],
                   rectangle: makeOrientedRectangle(center: Coordinate2D(latitude: 40, longitude: -83), lengthMeters: 100, widthMeters: 60, headingDegrees: 0),
                   source: .trained, observationCount: 0)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<400 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), "timed out")
    }

    // MARK: Deleted matches

    func testDiscardingMatchesDropsThoseIdsAndNothingElse() throws {
        let (queue, gate) = makeQueue()
        let deleted = UUID(), alsoDeleted = UUID(), kept = UUID()
        for id in [deleted, alsoDeleted, kept] { try queue.enqueue(match: match(id)) }
        try queue.enqueue(fields: [field("Waiting")])
        queue.discardMatches(ids: [deleted, alsoDeleted, UUID(), UploadQueue.fieldsBatchID])
        XCTAssertEqual(queue.pending.filter { $0.kind == .match }.map(\.id), [kept])
        XCTAssertEqual(queue.pending.filter { $0.kind == .fields }.count, 1, "the fields waiting stay, even under an id that is asked for")
    }

    func testMatchesDeletedBeforeTheQueueStartedAreDroppedAtStart() throws {
        let (queue, _) = makeQueue()
        let deleted = UUID(), kept = UUID()
        try queue.enqueue(match: match(deleted))
        try queue.enqueue(match: match(kept))
        try queue.enqueue(fields: [field("Waiting")])
        queue.discardDeletedMatches { $0 == deleted || $0 == UploadQueue.fieldsBatchID }
        XCTAssertEqual(queue.pending.filter { $0.kind == .match }.map(\.id), [kept])
        XCTAssertEqual(queue.pending.filter { $0.kind == .fields }.count, 1)
    }

    func testAMatchDiscardedWhileItsSendSucceedsStaysGone() async throws {
        let (queue, gate) = makeQueue()
        let id = UUID()
        try queue.enqueue(match: match(id))
        let flushing = Task { await queue.flush() }
        try await waitUntil { gate.started == 1 }
        queue.discardMatches(ids: [id])
        gate.open()
        _ = await flushing.value
        XCTAssertTrue(queue.pending.isEmpty)
    }

    func testAMatchDiscardedWhileItsSendFailsIsNotKeptForARetry() async throws {
        let (queue, gate) = makeQueue(statusCode: 500)
        let id = UUID()
        try queue.enqueue(match: match(id))
        let flushing = Task { await queue.flush() }
        try await waitUntil { gate.started == 1 }
        queue.discardMatches(ids: [id])
        gate.open()
        _ = await flushing.value
        XCTAssertTrue(queue.pending.isEmpty)
        XCTAssertEqual(queue.retryableCount, 0)
    }

    // MARK: Newer content queued while a request is on its way

    private func newer(_ id: UUID) -> MatchPayload {
        MatchPayload(uuid: id, recordedAt: Date(timeIntervalSince1970: 3600), events: [], fieldUUID: nil, teamCode: "ABC123", stats: MatchStats())
    }

    private func field(_ name: String) -> FieldModel {
        FieldModel(id: UUID(), name: name, createdAt: Date(timeIntervalSince1970: 0), outline: [],
                   rectangle: makeOrientedRectangle(center: Coordinate2D(latitude: 40, longitude: -83), lengthMeters: 100, widthMeters: 60, headingDegrees: 0),
                   source: .trained, observationCount: 0)
    }

    func testAMatchQueuedAgainDuringItsSendIsKeptNotRemoved() async throws {
        let (queue, gate) = makeQueue()
        let id = UUID()
        try queue.enqueue(match: match(id))
        let flushing = Task { await queue.flush() }
        try await waitUntil { gate.started == 1 }
        try queue.enqueue(match: newer(id))
        queue.stopSending()
        gate.open()
        _ = await flushing.value
        let kept = try XCTUnwrap(queue.pending.first)
        XCTAssertEqual(queue.pending.count, 1)
        let payload = try UploadQueue.payloadDecoder.decode(MatchPayload.self, from: kept.payloadJSON)
        XCTAssertEqual(payload.recordedAt, Date(timeIntervalSince1970: 3600), "the newer one")
        XCTAssertLessThanOrEqual(kept.nextAttempt, Date(), "due at once")
    }

    func testTheRunningFlushSendsTheNewerMatchAfterTheFirst() async throws {
        let (queue, gate) = makeQueue()
        let id = UUID()
        try queue.enqueue(match: match(id))
        gate.open()
        let flushing = Task { await queue.flush() }
        try await waitUntil { gate.started == 1 }
        try queue.enqueue(match: newer(id))
        _ = await flushing.value
        _ = await queue.flush()
        XCTAssertEqual(StubURLProtocol.recorder.requests.count, 2)
        XCTAssertTrue(queue.pending.isEmpty)
    }

    func testFieldsQueuedAgainDuringTheirSendAreKept() async throws {
        let (queue, gate) = makeQueue()
        let sent = field("Sent"), later = field("Later")
        try queue.enqueue(fields: [sent])
        let flushing = Task { await queue.flush() }
        try await waitUntil { gate.started == 1 }
        try queue.enqueue(fields: [later])
        queue.stopSending()
        gate.open()
        _ = await flushing.value
        let kept = try XCTUnwrap(queue.pending.first)
        let fields = try UploadQueue.payloadDecoder.decode([FieldModel].self, from: kept.payloadJSON)
        XCTAssertTrue(fields.contains { $0.id == later.id })
    }

    func testAFailedSendIsNotHeldAgainstNewerContentQueuedMeanwhile() async throws {
        let (queue, gate) = makeQueue(statusCode: 500)
        let id = UUID()
        try queue.enqueue(match: match(id))
        let flushing = Task { await queue.flush() }
        try await waitUntil { gate.started == 1 }
        try queue.enqueue(match: newer(id))
        queue.stopSending()
        gate.open()
        _ = await flushing.value
        let kept = try XCTUnwrap(queue.pending.first)
        XCTAssertEqual(kept.attempts, 0)
        XCTAssertNil(kept.lastError)
        XCTAssertLessThanOrEqual(kept.nextAttempt, Date())
    }

    func testAMatchStoredWithoutItsTeamDoesNotOverwriteNewerContent() async throws {
        let id = UUID()
        let body = Data(#"{"added_sessions": [], "untagged_sessions": ["\#(id.uuidString.lowercased())"], "rejected_sessions": [], "rejected_events": []}"#.utf8)
        let (queue, gate) = makeQueue(statusCode: 200, body: body)
        try queue.enqueue(match: match(id))
        let flushing = Task { await queue.flush() }
        try await waitUntil { gate.started == 1 }
        try queue.enqueue(match: newer(id))
        queue.stopSending()
        gate.open()
        _ = await flushing.value
        let kept = try XCTUnwrap(queue.pending.first)
        let payload = try UploadQueue.payloadDecoder.decode(MatchPayload.self, from: kept.payloadJSON)
        XCTAssertEqual(payload.recordedAt, Date(timeIntervalSince1970: 3600))
        XCTAssertEqual(kept.untaggedTimes, 0, "the newer match has not been stored without its team")
    }
}
