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
        let flushing = Task { await queue.flush() }
        try await waitUntil { gate.started == 1 }
        try queue.enqueue(match: newer(id))
        gate.open()
        _ = await flushing.value
        XCTAssertEqual(StubURLProtocol.recorder.requests.count, 2, "no second flush: the running one went round again")
        XCTAssertTrue(queue.pending.isEmpty)
    }

    func testTheRoundSendsWhatIsQueuedNowNotWhatWasQueuedWhenItBegan() async throws {
        let (queue, gate) = makeQueue()
        let first = UUID(), second = UUID()
        try queue.enqueue(match: match(first))
        try queue.enqueue(match: match(second))
        let flushing = Task { await queue.flush() }
        try await waitUntil { gate.started == 1 }
        // The second is queued again while the first is on its way, and has not been sent yet.
        try queue.enqueue(match: newer(second))
        gate.open()
        _ = await flushing.value
        let sent = StubURLProtocol.recorder.requests.compactMap { $0.body }.compactMap { String(data: $0, encoding: .utf8) }
        XCTAssertEqual(sent.count, 2)
        XCTAssertTrue(sent.contains { $0.contains("1970-01-01T01:00:00Z") }, "the newer copy went, not the one from the start of the round")
        XCTAssertFalse(sent.contains { $0.contains(second.uuidString.lowercased()) && $0.contains("1970-01-01T00:00:00Z") })
    }

    func testTheSameContentGivesTheSameBytesWithSortedKeys() throws {
        let (queue, _) = makeQueue()
        let id = UUID()
        try queue.enqueue(match: match(id))
        let first = try XCTUnwrap(queue.pending.first).payloadJSON
        try queue.enqueue(match: match(id))
        XCTAssertEqual(try XCTUnwrap(queue.pending.first).payloadJSON, first)
        let text = try XCTUnwrap(String(data: first, encoding: .utf8))
        let keys = ["\"events\"", "\"recorded_at\"", "\"stats\"", "\"team_code\"", "\"uuid\""]
        let positions = keys.compactMap { text.range(of: $0)?.lowerBound }
        XCTAssertEqual(positions.count, keys.count)
        XCTAssertEqual(positions, positions.sorted(), "keys in alphabetical order")
    }

    func testAFileAnEarlierBuildWroteStillLoadsAndIsSentOnce() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("earlier-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let uploads = directory.appendingPathComponent("uploads", isDirectory: true)
        try FileManager.default.createDirectory(at: uploads, withIntermediateDirectories: true)
        let id = UUID()
        // Keys in the order an earlier build wrote them.
        let old = #"{"uuid":"\#(id.uuidString)","recorded_at":"1970-01-01T00:00:00Z","events":[],"team_code":"ABC123","stats":{"total_distance_m":0,"time_on_pitch_s":0,"sprint_count":0,"run_count":0,"workrate_score":0}}"#
        let item = PendingUpload(id: id, kind: .match, payloadJSON: Data(old.utf8))
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(item).write(to: uploads.appendingPathComponent("\(id.uuidString).json"))
        StubURLProtocol.reset(statusCode: 204)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let client = APIClient(baseURL: URL(string: "https://example.test")!, deviceID: UUID(), deviceSecret: "s", session: URLSession(configuration: config))
        let reloaded = UploadQueue(directory: directory, client: client)
        XCTAssertEqual(reloaded.pending.first?.payloadJSON, Data(old.utf8))
        _ = await reloaded.flush()
        XCTAssertEqual(StubURLProtocol.recorder.requests.count, 1)
        XCTAssertTrue(reloaded.pending.isEmpty, "the stored bytes are compared with themselves, so it is removed")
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

    // MARK: A refused field renamed while its batch goes round again

    func testARefusedFieldRenamedWhileItsBatchGoesRoundAgainKeepsItsFirstNewUUID() async throws {
        let old = field("Old")
        let renamed = LockedList<UUID>()
        let box = QueueBox()
        RoutedURLProtocol.reset { _, body in
            let sent = body.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            let uuids = (sent?["fields"] as? [[String: Any]])?.compactMap { $0["uuid"] as? String } ?? []
            let refused = uuids.filter { $0.caseInsensitiveCompare(old.id.uuidString) == .orderedSame }
            let list = refused.map { #"{"uuid":"\#($0)","reason":"different_field"}"# }.joined(separator: ",")
            return .init(status: 200, body: #"{"rejected_fields":[\#(list)]}"#)
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RoutedURLProtocol.self]
        let client = APIClient(baseURL: URL(string: "https://example.test")!, deviceID: UUID(), deviceSecret: "s", session: URLSession(configuration: config))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rename-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let queue = UploadQueue(directory: directory, client: client, reissueField: { oldID, newID in
            renamed.append(newID)
            let renewed = self.field("New")
            var kept = renewed; kept.id = newID
            // As the app does: the renamed field is saved and another upload of the fields starts.
            try? box.queue?.enqueue(fields: [kept])
            return kept
        })
        box.queue = queue
        try queue.enqueue(fields: [old])
        _ = await queue.flush()
        _ = await queue.flush()
        XCTAssertEqual(renamed.values.count, 1, "the second refusal of the old field is not renamed again")
        XCTAssertEqual(queue.fieldReissues[old.id], renamed.values.first, "the pair is still there")
    }
}

private final class QueueBox: @unchecked Sendable { var queue: UploadQueue? }
