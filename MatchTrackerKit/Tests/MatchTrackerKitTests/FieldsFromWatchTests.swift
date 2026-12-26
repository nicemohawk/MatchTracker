import XCTest
@testable import MatchTrackerKit

/// The phone's fields file was damaged, and the watch still has what was lost.
final class FieldsFromWatchTests: XCTestCase {
    private var folder: URL!
    private var deletedIDsURL: URL { folder.appendingPathComponent("fields-deleted.json") }

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("fields-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func field(_ name: String) -> FieldModel {
        let rectangle = makeOrientedRectangle(center: Coordinate2D(latitude: 1, longitude: 1), lengthMeters: 100, widthMeters: 60, headingDegrees: 10)
        return FieldModel(id: UUID(), name: name, createdAt: Date(timeIntervalSince1970: 1_000_000),
                          outline: rectangle.corners, rectangle: rectangle, source: .trained, observationCount: 1)
    }

    private func opened() throws -> FieldStore {
        let store = FieldStore(directory: folder)
        try store.load()
        return store
    }

    /// Saves the fields, lets `change` happen, then damages the file so that only the first `keeping` still read.
    private func damagedStore(_ fields: [FieldModel], keeping: Int = 1, after change: (FieldStore) throws -> Void = { _ in }) throws -> FieldStore {
        let store = try opened()
        for field in fields { try store.save(field) }
        try change(store)
        let file = folder.appendingPathComponent("fields.json")
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [Any])
        let damaged = saved.enumerated().map { $0.offset < keeping ? $0.element : ["bad": 1] }
        try JSONSerialization.data(withJSONObject: damaged).write(to: file)
        return try opened()
    }

    func testWhatWasLostComesBackAndWhatIsHereStaysAsItIs() throws {
        let fields = [field("One"), field("Two"), field("Three")]
        let store = try damagedStore(fields)
        XCTAssertTrue(store.needsWatchList)
        XCTAssertFalse(store.canReplaceWatchList)
        var older = fields[0]
        older.name = "An older name"
        XCTAssertEqual(try store.addBack(fromWatch: [older, fields[1], fields[2]]), true)
        XCTAssertEqual(store.fields, fields)
        XCTAssertFalse(store.needsWatchList)
        XCTAssertTrue(store.canReplaceWatchList, "the watch may have this list now")
        XCTAssertEqual(try opened().fields, fields)
    }

    func testACorrectionThatComesLateChangesOnlyTheOutlineOfAFieldStillHere() throws {
        let store = try opened(), original = field("From the watch")
        let outline = makeOrientedRectangle(center: original.rectangle.center, lengthMeters: 105, widthMeters: 68, headingDegrees: 12)
        XCTAssertNil(store.corrected(original, to: outline), "it isn't here")

        var renamed = original
        renamed.name = "Named since"
        try store.save(renamed)
        let corrected = try XCTUnwrap(store.corrected(original, to: outline))
        XCTAssertEqual(corrected.name, "Named since")
        XCTAssertEqual(corrected.rectangle, outline)
        XCTAssertEqual(corrected.source, .satellite)

        var moved = renamed
        moved.rectangle = makeOrientedRectangle(center: Coordinate2D(latitude: 1, longitude: 1.001), lengthMeters: 90, widthMeters: 50, headingDegrees: 10)
        try store.save(moved)
        XCTAssertNil(store.corrected(original, to: outline), "the player's own outline stays")
    }

    func testAFieldDeletedOrGivenAnotherIdIsKnownByItsOldOne() throws {
        let store = try opened(), kept = field("Kept"), deleted = field("Deleted"), moved = field("Moved")
        for field in [kept, deleted, moved] { try store.save(field) }
        try store.delete(id: deleted.id)
        let newID = UUID()
        _ = try store.reissue(id: moved.id, as: newID)
        let reopened = try opened()
        XCTAssertEqual([kept.id, deleted.id, moved.id, newID].map(reopened.isDeleted), [false, true, true, false])
        XCTAssertNil(reopened.corrected(moved, to: moved.rectangle))
    }

    func testAFieldDeletedBeforeTheDamageStaysDeleted() throws {
        let fields = [field("One"), field("Two"), field("Deleted")]
        let store = try damagedStore(fields) { try $0.delete(id: fields[2].id) }
        XCTAssertEqual(try store.addBack(fromWatch: fields), true)
        XCTAssertEqual(store.fields.map(\.name), ["One", "Two"])
    }

    func testAFieldDeletedWhileTheWatchIsAskedStaysDeletedAndTheRestStillComesBack() throws {
        let fields = [field("One"), field("Two"), field("Three")]
        let store = try damagedStore(fields)
        try store.delete(id: fields[0].id)
        XCTAssertTrue(store.isComplete)
        let relaunched = try opened()
        XCTAssertTrue(relaunched.needsWatchList, "the player's change doesn't end the asking")
        XCTAssertFalse(relaunched.canReplaceWatchList, "or the watch would lose them too")
        XCTAssertEqual(try relaunched.addBack(fromWatch: fields), true)
        XCTAssertEqual(relaunched.fields.map(\.name), ["Two", "Three"])
    }

    func testAFieldThatWasGivenAnotherIDDoesNotReturnUnderTheOldOne() throws {
        let fields = [field("One"), field("Two")]
        let newID = UUID()
        let store = try damagedStore(fields, keeping: 2) {
            XCTAssertNotNil(try $0.reissue(id: fields[0].id, as: newID))
            try $0.save(self.field("Lost"))
        }
        XCTAssertEqual(try store.addBack(fromWatch: fields), false, "one is still missing")
        XCTAssertEqual(Set(store.fields.map(\.id)), [newID, fields[1].id])
    }

    func testTheOriginalDroppedAfterACrashDoesNotReturn() throws {
        let original = field("One")
        var renewed = original
        renewed.id = UUID()
        let store = try damagedStore([original, renewed, field("Lost")]) { $0.dropReissuedOriginals([original.id: renewed.id]) }
        try store.addBack(fromWatch: [original])
        XCTAssertEqual(store.fields.map(\.id), [renewed.id])
    }

    func testAnAnswerNobodyAskedForChangesNothing() throws {
        let store = try opened()
        try store.save(field("One"))
        XCTAssertNil(try store.addBack(fromWatch: [field("Two")]))
        XCTAssertEqual(store.fields.map(\.name), ["One"])
    }

    func testAnEmptyAnswerEndsTheAskingAndSaysTheyAreStillMissing() throws {
        let store = try damagedStore([field("One"), field("Two")])
        XCTAssertEqual(try store.addBack(fromWatch: []), false)
        XCTAssertFalse(try opened().needsWatchList)
    }

    func testNothingComesBackWhenTheDeletedOnesArentKnown() throws {
        let fields = [field("One"), field("Two")]
        let store = try damagedStore(fields)
        let unreadable = Data("{".utf8)
        try unreadable.write(to: deletedIDsURL)
        try store.delete(id: fields[0].id)
        XCTAssertEqual(try Data(contentsOf: deletedIDsURL), unreadable, "or the ones in it would seem never deleted")
        XCTAssertEqual(try store.addBack(fromWatch: fields), false)
        XCTAssertEqual(store.fields, [])
        XCTAssertFalse(store.needsWatchList)
    }

    func testAFieldWhoseIDCantBeWrittenDownIsNotDeleted() throws {
        let store = try opened()
        let kept = field("One")
        try store.save(kept)
        store.write = { data, url in
            if url.lastPathComponent == "fields-deleted.json" { throw CocoaError(.fileWriteOutOfSpace) }
            try data.write(to: url)
        }
        XCTAssertThrowsError(try store.delete(id: kept.id))
        XCTAssertEqual(try opened().fields, [kept])
    }

    func testAnAnswerThatCantBeSavedLeavesTheAskingOn() throws {
        let fields = [field("One"), field("Two")]
        let store = try damagedStore(fields)
        store.write = { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        XCTAssertThrowsError(try store.addBack(fromWatch: fields))
        XCTAssertTrue(try opened().needsWatchList)
    }

    func testWhatAnEarlierVersionLostIsAskedForOnce() throws {
        let kept = field("One"), lost = field("Two")
        try opened().save(kept)
        // What that version left: the marker, empty, and a list saved without the lost field.
        try Data().write(to: folder.appendingPathComponent("fields.incomplete"))
        let store = try opened()
        XCTAssertFalse(store.canReplaceWatchList)
        XCTAssertEqual(try store.addBack(fromWatch: [kept, lost]), false, "how many it lost isn't known")
        XCTAssertEqual(store.fields, [kept, lost])
        XCTAssertFalse(try opened().needsWatchList)
    }

    func testTheWatchKeepsItsListWhileTheAskingCantBeWrittenDown() throws {
        try opened().save(field("One"))
        try Data().write(to: folder.appendingPathComponent("fields.incomplete"))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        let store = try opened()
        XCTAssertFalse(store.needsWatchList)
        XCTAssertFalse(store.canReplaceWatchList)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        try store.save(field("By the player"), completesTheList: true)
        XCTAssertTrue(store.needsWatchList)
        XCTAssertTrue(try store.addBack(fromWatch: []) != nil && store.canReplaceWatchList)
    }

    func testDamageWhileTheWholeListIsInMemoryCostsNothing() throws {
        let store = try opened()
        try store.save(field("One"))
        try Data("[".utf8).write(to: folder.appendingPathComponent("fields.json"))
        try store.save(field("Two"))
        XCTAssertEqual(try store.addBack(fromWatch: []), true)
        XCTAssertEqual(try opened().fields.map(\.name), ["One", "Two"])
    }

    func testAFileCutOffDoesNotSayTheyAllCameBack() throws {
        let fields = [field("One"), field("Two")]
        let store = try opened()
        for field in fields { try store.save(field) }
        let file = folder.appendingPathComponent("fields.json")
        try Data(contentsOf: file).dropLast(20).write(to: file)
        XCTAssertEqual(try opened().addBack(fromWatch: [fields[0]]), false)
    }

    func testDamageThatIsLookedAtTwiceIsCountedOnce() throws {
        let fields = [field("One"), field("Two")]
        let store = try damagedStore(fields)
        store.write = { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        XCTAssertThrowsError(try store.save(field("Not saved")))
        XCTAssertThrowsError(try store.save(field("Not saved")))
        XCTAssertEqual(try opened().addBack(fromWatch: fields), true)
    }

    func testAFieldWhoseDeletionFailedIsNotWrittenDown() throws {
        let fields = [field("One"), field("Two")]
        let store = try damagedStore(fields) { store in
            let write = store.write
            store.write = { data, url in
                if url.lastPathComponent == "fields.json" { throw CocoaError(.fileWriteOutOfSpace) }
                try write(data, url)
            }
            XCTAssertThrowsError(try store.delete(id: fields[1].id))
        }
        XCTAssertEqual(try store.addBack(fromWatch: fields), true)
        XCTAssertEqual(store.fields, fields)
    }

    func testDeletedIDsThatCantBeReadNowLeaveTheAskingOn() throws {
        let fields = [field("One"), field("Two")]
        let store = try damagedStore(fields)
        // A folder in its place exists and can't be read as a file.
        try FileManager.default.createDirectory(at: deletedIDsURL, withIntermediateDirectories: true)
        XCTAssertThrowsError(try store.delete(id: fields[0].id))
        XCTAssertThrowsError(try store.addBack(fromWatch: fields))
        XCTAssertTrue(store.needsWatchList)
    }

    func testAFieldThatCantBeReadIsLeftOutOfAnAnswer() throws {
        let sent = field("One")
        let list = [try JSONSerialization.jsonObject(with: MatchTrackerJSON.encoder().encode(sent)), ["bad": 1]]
        XCTAssertEqual(FieldStore.readableFields(in: try JSONSerialization.data(withJSONObject: list)).fields, [sent])
    }

    func testADeletedFieldIsNeitherInTheUploadNorInTheListForTheWatch() async throws {
        let fields = [field("One"), field("Deleted")]
        let store = try opened()
        for field in fields { try store.save(field) }
        try store.delete(id: fields[1].id)
        XCTAssertTrue(try String(contentsOf: deletedIDsURL, encoding: .utf8).contains(fields[1].id.uuidString))

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RoutedURLProtocol.self]
        RoutedURLProtocol.reset { _, _ in .init(status: 200, body: #"{"added_fields": [], "rejected_fields": []}"#) }
        let client = APIClient(baseURL: URL(string: "https://example.test")!, deviceID: UUID(), deviceSecret: "secret",
                               session: URLSession(configuration: configuration))
        try await client.post(fields: store.fields)
        let uploaded = RoutedURLProtocol.requests.compactMap(\.body).map { String(decoding: $0, as: UTF8.self).uppercased() }
        XCTAssertEqual(uploaded.count, 1)
        XCTAssertTrue(uploaded[0].contains(fields[0].id.uuidString))
        XCTAssertFalse(uploaded[0].contains(fields[1].id.uuidString))
        let toWatch = String(decoding: try MatchTrackerJSON.encoder().encode(store.fields), as: UTF8.self)
        XCTAssertFalse(toWatch.contains(fields[1].id.uuidString))
    }
}
