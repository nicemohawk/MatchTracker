import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import MatchTrackerKit

/// Refusals of field and match uploads, and the small things that go in a request.
final class SmallerPointsTests: XCTestCase {
    private let deviceID = UUID(uuidString: "44444444-4444-4444-4444-444444444444")!

    private func client(base: String = "https://example.test") -> APIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RoutedURLProtocol.self]
        return APIClient(baseURL: URL(string: base)!, deviceID: deviceID, deviceSecret: "s", session: URLSession(configuration: config))
    }

    private func directory() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("points-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func field(_ id: UUID = UUID()) -> FieldModel {
        let rectangle = makeOrientedRectangle(center: Coordinate2D(latitude: 1, longitude: 1), lengthMeters: 100, widthMeters: 60, headingDegrees: 10)
        return FieldModel(id: id, name: "Made-up Pitch", createdAt: Date(timeIntervalSince1970: 1_000_000),
                          outline: rectangle.corners, rectangle: rectangle, source: .trained, observationCount: 1)
    }

    private func sentFieldUUIDs() -> [String] {
        RoutedURLProtocol.requests.filter { $0.request.url?.absoluteString.hasSuffix("/fields/") == true }.compactMap { sent in
            let body = sent.body.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            return ((body?["fields"] as? [[String: Any]])?.first?["uuid"] as? String)
        }
    }

    private func answer(fieldStatus: Int = 200, fieldBody: @escaping @Sendable (String) -> String) {
        RoutedURLProtocol.reset { request, body in
            let sent = body.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            let uuid = ((sent?["fields"] as? [[String: Any]])?.first?["uuid"] as? String) ?? ""
            return .init(status: fieldStatus, body: fieldBody(uuid))
        }
    }

    // MARK: Fields refused as another field, or as taken

    func testADifferentFieldIsSentOnceMoreUnderANewUUIDAndThenStops() async throws {
        answer { #"{"rejected_fields":[{"uuid":"\#($0)","reason":"different_field"}]}"# }
        let reissued = LockedList<UUID>()
        let queue = UploadQueue(directory: directory(), client: client(), reissueField: { old, _ in
            let renewed = self.field(); reissued.append(old); return renewed
        })
        try queue.enqueue(fields: [field()])
        _ = await queue.flush()
        _ = await queue.flush()
        _ = await queue.flush()
        XCTAssertEqual(sentFieldUUIDs().count, 2, "the first and one more, then it stops")
        XCTAssertEqual(Set(sentFieldUUIDs()).count, 2, "the second under a new uuid")
        XCTAssertEqual(reissued.values.count, 1)
        XCTAssertTrue(queue.pending.isEmpty)
    }

    func testATakenUUIDIsHandledTheSameAndOtherRefusalsAreFinal() async throws {
        answer { #"{"rejected_fields":[{"uuid":"\#($0)","reason":"uuid_taken"}]}"# }
        var queue = UploadQueue(directory: directory(), client: client(), reissueField: { _, _ in self.field() })
        try queue.enqueue(fields: [field()])
        _ = await queue.flush(); _ = await queue.flush()
        XCTAssertEqual(sentFieldUUIDs().count, 2)

        answer { #"{"rejected_fields":[{"uuid":"\#($0)","reason":"outline_not_fittable"}]}"# }
        queue = UploadQueue(directory: directory(), client: client(), reissueField: { _, _ in XCTFail("not for this reason"); return nil })
        try queue.enqueue(fields: [field()])
        _ = await queue.flush(); _ = await queue.flush()
        XCTAssertEqual(sentFieldUUIDs().count, 1)
    }

    private func waitingFields(_ queue: UploadQueue) throws -> [FieldModel] {
        try UploadQueue.payloadDecoder.decode([FieldModel].self, from: XCTUnwrap(queue.pending.first).payloadJSON)
    }

    func testABusyFieldGoesAgainLaterUnderTheSameUUID() async throws {
        answer { #"{"rejected_fields":[{"uuid":"\#($0.uppercased())","reason":"field_busy"}]}"# }
        let folder = directory(), pitch = field()
        var queue = UploadQueue(directory: folder, client: client(), reissueField: { _, _ in XCTFail("not for this reason"); return nil })
        try queue.enqueue(fields: [pitch, field()])
        _ = await queue.flush(); _ = await queue.flush()
        XCTAssertEqual(sentFieldUUIDs().count, 1, "not again at once")
        XCTAssertEqual(try waitingFields(queue).map(\.id), [pitch.id], "the other one was taken")
        XCTAssertGreaterThan(try XCTUnwrap(queue.pending.first).nextAttempt, Date().addingTimeInterval(50))

        // Still waiting after a relaunch, and done once the server takes it.
        queue = UploadQueue(directory: folder, client: client())
        queue.makeDue()
        _ = await queue.flush()
        XCTAssertEqual(sentFieldUUIDs().map { UUID(uuidString: $0) }, [pitch.id, pitch.id])
        answer { _ in "{}" }
        queue.makeDue()
        _ = await queue.flush()
        XCTAssertTrue(queue.pending.isEmpty)
    }

    func testABusyFieldChangedMeanwhileGoesAsItIsNow() async throws {
        let busy = field()
        var changed = busy
        changed.name = "Another Made-up Pitch"
        let edited = changed, holder = LockedList<UploadQueue>()
        RoutedURLProtocol.reset { _, _ in
            try? holder.values.first?.enqueue(fields: [edited])
            return .init(status: 200, body: #"{"rejected_fields":[{"uuid":"\#(busy.id)","reason":"field_busy"}]}"#)
        }
        let queue = UploadQueue(directory: directory(), client: client())
        try queue.enqueue(fields: [busy])
        holder.append(queue)
        _ = await queue.flush()
        XCTAssertEqual(try waitingFields(queue).map(\.name), [edited.name])
    }

    func testABusyFieldAndARefusedOneInTheSameBatchBothWait() async throws {
        let busy = field(), refused = field()
        RoutedURLProtocol.reset { _, _ in
            .init(status: 200, body: #"{"rejected_fields":[{"uuid":"\#(busy.id)","reason":"field_busy"},{"uuid":"\#(refused.id)","reason":"different_field"}]}"#)
        }
        let queue = UploadQueue(directory: directory(), client: client(), reissueField: { _, new in self.field(new) })
        try queue.enqueue(fields: [busy, refused])
        _ = await queue.flush(); _ = await queue.flush()
        XCTAssertEqual(sentFieldUUIDs().count, 1)
        XCTAssertEqual(Set(try waitingFields(queue).map(\.id)), [busy.id, try XCTUnwrap(queue.fieldReissues[refused.id])])
        XCTAssertGreaterThan(try XCTUnwrap(queue.pending.first).nextAttempt, Date().addingTimeInterval(50))
    }

    func testABusyFieldDoesNotComeBackAfterTheQueueWasEmptied() async throws {
        let holder = LockedList<UploadQueue>(), pitch = field()
        RoutedURLProtocol.reset { _, _ in
            holder.values.first?.discardAll()
            return .init(status: 200, body: #"{"rejected_fields":[{"uuid":"\#(pitch.id)","reason":"field_busy"}]}"#)
        }
        let queue = UploadQueue(directory: directory(), client: client())
        try queue.enqueue(fields: [pitch])
        holder.append(queue)
        _ = await queue.flush()
        XCTAssertTrue(queue.pending.isEmpty)
    }

    func testTheReissuedUUIDIsRememberedAcrossARelaunch() async throws {
        answer { #"{"rejected_fields":[{"uuid":"\#($0)","reason":"different_field"}]}"# }
        let folder = directory()
        let renewed = field()
        var queue = UploadQueue(directory: folder, client: client(), reissueField: { _, _ in renewed })
        try queue.enqueue(fields: [field()])
        _ = await queue.flush()
        queue = UploadQueue(directory: folder, client: client(), reissueField: { _, _ in XCTFail("only once"); return nil })
        _ = await queue.flush()
        XCTAssertEqual(sentFieldUUIDs().count, 2)
    }

    func testACrashBetweenNotingANewUUIDAndSavingItIsFinishedAtTheNextLaunch() async throws {
        answer { #"{"rejected_fields":[{"uuid":"\#($0)","reason":"different_field"}]}"# }
        let folder = directory()
        let original = field()
        let newID = UUID()
        // The pair was written, then the app stopped: the field is still saved under the old uuid only.
        let uploads = folder.appendingPathComponent("uploads", isDirectory: true)
        try FileManager.default.createDirectory(at: uploads, withIntermediateDirectories: true)
        try JSONEncoder().encode([original.id.uuidString: newID.uuidString]).write(to: uploads.appendingPathComponent("field-reissues.json"))

        let saved = LockedList<UUID>()
        let queue = UploadQueue(directory: folder, client: client(), reissueField: { old, new in saved.append(new); return self.field(new) })
        await queue.finishInterruptedReissues(fieldIDs: [original.id])
        XCTAssertEqual(saved.values, [newID], "saved again from the old one")
        XCTAssertEqual(queue.pending.count, 1, "and queued to be sent")
        await queue.finishInterruptedReissues(fieldIDs: [newID])
        await queue.finishInterruptedReissues(fieldIDs: [original.id])
        XCTAssertEqual(saved.values.count, 1, "once")
    }

    func testMatchesFollowTheRenamedFieldWhetherWaitingOrArrivingLater() async throws {
        answer { #"{"rejected_fields":[{"uuid":"\#($0)","reason":"different_field"}]}"# }
        let original = field()
        let queue = UploadQueue(directory: directory(), client: client(), teamState: { $0 == "HELD" ? .unknown : .active },
                                reissueField: { _, new in self.field(new) })
        func match(team: String?) -> MatchPayload {
            MatchPayload(uuid: UUID(), recordedAt: Date(timeIntervalSince1970: 1_000_000), events: [], fieldUUID: original.id, teamCode: team, stats: MatchStats())
        }
        func mentions(_ id: UUID, _ item: PendingUpload) -> Bool {
            String(decoding: item.payloadJSON, as: UTF8.self).range(of: id.uuidString, options: .caseInsensitive) != nil
        }
        try queue.enqueue(match: match(team: "HELD"))     // waiting, so it is still in the queue when the field is refused
        try queue.enqueue(fields: [original])
        _ = await queue.flush()
        let renewedID = try XCTUnwrap(queue.fieldReissues[original.id])
        let waiting = try XCTUnwrap(queue.pending.first { $0.kind == .match })
        XCTAssertFalse(mentions(original.id, waiting), "the waiting match no longer names the refused uuid")
        XCTAssertTrue(mentions(renewedID, waiting))
        // One that arrives later, from the watch for example, still names the old uuid.
        try queue.enqueue(match: match(team: "HELD"))
        XCTAssertTrue(queue.pending.filter { $0.kind == .match }.allSatisfy { !mentions(original.id, $0) && mentions(renewedID, $0) })
    }

    func testANewUUIDForAFieldTakesTheOldOnesPlaceOnDiskAndAFailedSaveChangesNothing() throws {
        let folder = directory()
        let store = FieldStore(directory: folder)
        let original = field()
        try store.save(original)
        let newID = UUID()
        let renewed = try XCTUnwrap(store.reissue(id: original.id, as: newID))
        XCTAssertEqual(store.fields.map(\.id), [newID])
        XCTAssertEqual(renewed.name, original.name)
        let reloaded = FieldStore(directory: folder)
        try reloaded.load()
        XCTAssertEqual(reloaded.fields.map(\.id), [newID])
        XCTAssertNil(try store.reissue(id: UUID(), as: UUID()), "no such field")

        // A save that can't be written leaves the field as it was.
        let blocked = FieldStore(directory: folder.appendingPathComponent("blocked"))
        try blocked.save(original)
        try FileManager.default.removeItem(at: folder.appendingPathComponent("blocked"))
        FileManager.default.createFile(atPath: folder.appendingPathComponent("blocked").path, contents: Data())
        XCTAssertThrowsError(try blocked.reissue(id: original.id, as: UUID()))
        XCTAssertEqual(blocked.fields.map(\.id), [original.id])
    }

    func testTheNewFieldIsOnDiskBeforeTheOldOneGoes() throws {
        struct DiskFull: Error {}
        let folder = directory()
        let store = FieldStore(directory: folder)
        let original = field(), newID = UUID()
        try store.save(original)
        let write = store.write
        var writes = 0
        store.write = { data, url in
            writes += 1
            if writes == 2 { throw DiskFull() }
            try write(data, url)
        }
        XCTAssertNotNil(try store.reissue(id: original.id, as: newID))
        XCTAssertEqual(writes, 2)
        let reloaded = FieldStore(directory: folder)
        try reloaded.load()
        XCTAssertEqual(reloaded.fields.map(\.id), [original.id, newID], "stopped halfway, both are there")
    }

    func testAfterACrashBetweenSavingAndDeletingTheNewFieldIsKeptAndTheOldDropped() throws {
        func ids(onDisk folder: URL) throws -> [UUID] {
            let reloaded = FieldStore(directory: folder)
            try reloaded.load()
            return reloaded.fields.map(\.id)
        }
        let folder = directory()
        let store = FieldStore(directory: folder)
        let old = field(), new = field()
        try store.save(old); try store.save(new)
        XCTAssertEqual(try ids(onDisk: folder), [old.id, new.id], "the crash left both")
        store.dropReissuedOriginals([old.id: new.id])
        XCTAssertEqual(store.fields.map(\.id), [new.id])
        XCTAssertEqual(try ids(onDisk: folder), [new.id])
        store.dropReissuedOriginals([old.id: new.id])     // and the new one alone is never dropped
        XCTAssertEqual(store.fields.map(\.id), [new.id])
        XCTAssertEqual(try ids(onDisk: folder), [new.id])
    }

    // MARK: field_busy

    func testFieldBusyKeepsTheSameUUIDAndWaitsLongerEachTime() async throws {
        answer(fieldStatus: 409) { _ in #"{"reason":"field_busy"}"# }
        let queue = UploadQueue(directory: directory(), client: client(), reissueField: { _, _ in XCTFail("never a new uuid"); return nil })
        let original = field()
        try queue.enqueue(fields: [original])
        _ = await queue.flush()
        let first = try XCTUnwrap(queue.pending.first)
        XCTAssertEqual(queue.refusedCount, 0, "not a refusal")
        XCTAssertEqual(first.attempts, 1)
        queue.makeDue()
        _ = await queue.flush()
        let second = try XCTUnwrap(queue.pending.first)
        XCTAssertEqual(second.attempts, 2)
        XCTAssertGreaterThan(second.nextAttempt, first.nextAttempt)
        XCTAssertEqual(Set(sentFieldUUIDs()), [original.id.uuidString], "always the same uuid")
    }

    // MARK: Matches refused as uuid_taken

    func testAMatchTheServerLeavesOutIsDoneSilentlyAndNeverCountedAsRefused() async throws {
        RoutedURLProtocol.reset { _, _ in
            .init(status: 200, body: #"{"rejected_sessions":[{"uuid":"B18A0000-0000-0000-0000-000000000001","reason":"uuid_taken"}],"rejected_events":[{"id":"e1","reason":"uuid_taken"}]}"#)
        }
        let queue = UploadQueue(directory: directory(), client: client())
        try queue.enqueue(match: MatchPayload(uuid: UUID(uuidString: "B18A0000-0000-0000-0000-000000000001")!, recordedAt: Date(timeIntervalSince1970: 1_000_000),
                                              events: [], fieldUUID: nil, teamCode: nil, stats: MatchStats()))
        _ = await queue.flush(); _ = await queue.flush()
        XCTAssertTrue(queue.pending.isEmpty)
        XCTAssertEqual(queue.refusedCount, 0)
        XCTAssertEqual(RoutedURLProtocol.requests.count, 1, "not retried")
    }

    // MARK: Request details

    func testAFieldMatchGoesWithItsFieldUUIDWhenKnownAndWithoutOneWhenNot() throws {
        let known = MatchPayload(uuid: UUID(), recordedAt: Date(), events: [], fieldUUID: UUID(uuidString: "B18F0000-0000-0000-0000-000000000001"), teamCode: nil, stats: MatchStats())
        let unknown = MatchPayload(uuid: UUID(), recordedAt: Date(), events: [], fieldUUID: nil, teamCode: nil, stats: MatchStats())
        func keys(_ payload: MatchPayload) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(payload)) as? [String: Any])
        }
        XCTAssertEqual(try keys(known)["field_uuid"] as? String, "B18F0000-0000-0000-0000-000000000001")
        XCTAssertNil(try keys(unknown)["field_uuid"])
    }

    func testTheFourCornersGoInOrderAroundThePitch() {
        let corners = field().rectangle.corners
        XCTAssertEqual(corners.count, 4)
        func meters(_ a: Coordinate2D, _ b: Coordinate2D) -> Double {
            let dLat = (a.latitude - b.latitude) * 111_000
            let dLon = (a.longitude - b.longitude) * 111_000 * cos(a.latitude * .pi / 180)
            return (dLat * dLat + dLon * dLon).squareRoot()
        }
        let sides = (0..<4).map { meters(corners[$0], corners[($0 + 1) % 4]) }
        XCTAssertEqual(sides[0], sides[2], accuracy: 0.5)
        XCTAssertEqual(sides[1], sides[3], accuracy: 0.5)
        XCTAssertEqual(Set([sides[0].rounded(), sides[1].rounded()]), [100, 60], "each step is a side, never a diagonal")
    }

    func testABaseURLEndingInASlashBuildsPathsWithoutADoubledOne() async throws {
        RoutedURLProtocol.reset { request, _ in .init(status: 200, body: request.url?.path.hasSuffix("/blocks") == true ? #"{"blocks":[]}"# : #"{"teams":[]}"#) }
        _ = try await client(base: "https://example.test/").deviceTeams()
        _ = try await client(base: "https://example.test//").blocks()
        let paths = RoutedURLProtocol.requests.compactMap { $0.request.url?.absoluteString }
        XCTAssertEqual(paths, ["https://example.test/devices/\(deviceID.uuidString)/teams", "https://example.test/devices/\(deviceID.uuidString)/blocks"])
    }
}

final class LockedList<Element>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Element] = []
    func append(_ element: Element) { lock.lock(); storage.append(element); lock.unlock() }
    var values: [Element] { lock.lock(); defer { lock.unlock() }; return storage }
}
