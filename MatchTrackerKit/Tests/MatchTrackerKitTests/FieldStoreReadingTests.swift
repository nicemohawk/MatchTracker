import XCTest
@testable import MatchTrackerKit

/// A fields file that can't be read is never overwritten, and a damaged one is kept aside before anything is written.
final class FieldStoreReadingTests: XCTestCase {
    private func directory() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("fields-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    private func field(_ name: String) -> FieldModel {
        let rectangle = makeOrientedRectangle(center: Coordinate2D(latitude: 1, longitude: 1), lengthMeters: 100, widthMeters: 60, headingDegrees: 10)
        return FieldModel(id: UUID(), name: name, createdAt: Date(timeIntervalSince1970: 1_000_000),
                          outline: rectangle.corners, rectangle: rectangle, source: .trained, observationCount: 1)
    }

    private func fileURL(_ directory: URL) -> URL { directory.appendingPathComponent("fields.json") }

    private func copies(in directory: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("fields.damaged-") }
    }

    /// Two good fields saved, then the file with one more entry that is not a field.
    private func damagedDirectory(extra: Any = ["bad": 1]) throws -> (URL, [FieldModel], Data) {
        let folder = directory()
        let saved = [field("One"), field("Two")]
        let store = FieldStore(directory: folder)
        for field in saved { try store.save(field) }
        var elements = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fileURL(folder))) as? [Any])
        elements.append(extra)
        let damaged = try JSONSerialization.data(withJSONObject: elements)
        try damaged.write(to: fileURL(folder))
        return (folder, saved, damaged)
    }

    func testAMissingFileIsNoFieldsAndComplete() throws {
        let store = FieldStore(directory: directory())
        try store.load()
        XCTAssertTrue(store.fields.isEmpty)
        XCTAssertTrue(store.isComplete)
        try store.save(field("One"))
        XCTAssertTrue(store.isComplete)
    }

    func testAFileThatCantBeReadRightNowIsNeverOverwrittenAndIsReadAgainBeforeAChange() throws {
        let folder = directory()
        // A directory where the file should be: the read fails, whatever the reason in real life.
        try FileManager.default.createDirectory(at: fileURL(folder), withIntermediateDirectories: false)
        let store = FieldStore(directory: folder)
        XCTAssertThrowsError(try store.load())
        XCTAssertFalse(store.isComplete)
        XCTAssertThrowsError(try store.save(field("New")), "nothing is written over what can't be read")
        XCTAssertThrowsError(try store.replaceAll([field("New")]))
        XCTAssertThrowsError(try store.delete(id: UUID()))
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL(folder).path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue, "untouched")
        XCTAssertTrue(copies(in: folder).isEmpty)

        // It can be read again: the next change reads it first, so what was there is kept.
        try FileManager.default.removeItem(at: fileURL(folder))
        let earlier = field("Earlier")
        try FieldStore(directory: folder).save(earlier)
        try store.save(field("New"))
        XCTAssertEqual(Set(store.fields.map(\.name)), ["Earlier", "New"])
        XCTAssertTrue(store.isComplete)
    }

    func testADamagedFileKeepsTheFieldsThatStillReadAndSaysTheListIsNotComplete() throws {
        let (folder, saved, _) = try damagedDirectory()
        let store = FieldStore(directory: folder)
        try store.load()
        XCTAssertEqual(store.fields.map(\.name), saved.map(\.name))
        XCTAssertEqual(store.unreadableFieldCount, 1)
        XCTAssertFalse(store.isComplete)
        let wholeFileNotAList = directory()
        try Data("not json at all".utf8).write(to: fileURL(wholeFileNotAList))
        let unreadable = FieldStore(directory: wholeFileNotAList)
        try unreadable.load()
        XCTAssertTrue(unreadable.fields.isEmpty)
        XCTAssertEqual(unreadable.unreadableFieldCount, 1)
        XCTAssertFalse(unreadable.isComplete)
    }

    func testTheOriginalBytesSurviveASaveAndTheListIsCompleteOnceThePlayerChangedAField() throws {
        let (folder, saved, damaged) = try damagedDirectory()
        let store = FieldStore(directory: folder)
        try store.load()
        try store.save(field("Three"), completesTheList: true)
        XCTAssertEqual(try copies(in: folder).map { try Data(contentsOf: $0) }, [damaged])
        XCTAssertTrue(store.isComplete)
        let reopened = FieldStore(directory: folder)
        try reopened.load()
        XCTAssertEqual(reopened.fields.map(\.name), saved.map(\.name) + ["Three"])
        XCTAssertTrue(reopened.isComplete)
    }

    func testAFailingCopyLeavesTheFileAsItWas() throws {
        let (folder, _, damaged) = try damagedDirectory()
        let store = FieldStore(directory: folder)
        try store.load()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        XCTAssertThrowsError(try store.save(field("Three")))
        XCTAssertEqual(try Data(contentsOf: fileURL(folder)), damaged)
        XCTAssertFalse(store.isComplete)
    }

    func testAChangeThatCouldNotBeWrittenIsNotKeptForTheNextOne() throws {
        let folder = directory()
        let store = FieldStore(directory: folder)
        let kept = field("Kept")
        try store.save(kept)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        XCTAssertThrowsError(try store.save(field("Not written")))
        XCTAssertThrowsError(try store.delete(id: kept.id))
        XCTAssertEqual(store.fields.map(\.name), ["Kept"])
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        try store.save(field("Written"))
        let reopened = FieldStore(directory: folder)
        try reopened.load()
        XCTAssertEqual(reopened.fields.map(\.name), ["Kept", "Written"])
    }

    func testTheSameDamageIsKeptOnceAndASecondOneNextToIt() throws {
        let (folder, _, damaged) = try damagedDirectory()
        let store = FieldStore(directory: folder)
        try store.load()
        try store.save(field("Three"))
        try damaged.write(to: fileURL(folder))                       // the same damage again
        try store.save(field("Four"))
        XCTAssertEqual(copies(in: folder).count, 1, "never another copy of the same bytes")
        let second = Data("[{\"another\": true}, 5]".utf8)
        try second.write(to: fileURL(folder))
        try store.save(field("Five"))
        let kept = try copies(in: folder).map { try Data(contentsOf: $0) }
        XCTAssertEqual(Set(kept), [damaged, second], "the earlier copy is never written over")
    }

    func testTheListStaysIncompleteAcrossARelaunchUntilThePlayerChangesAField() throws {
        let (folder, saved, _) = try damagedDirectory()
        let store = FieldStore(directory: folder)
        try store.load()
        // Something other than the player's change writes the file: the renamed field, say.
        XCTAssertNotNil(try store.reissue(id: saved[0].id, as: UUID()))
        let relaunched = FieldStore(directory: folder)
        try relaunched.load()
        XCTAssertEqual(relaunched.unreadableFieldCount, 0, "the file reads now")
        XCTAssertFalse(relaunched.isComplete, "but the copy aside says what was lost")
        try relaunched.delete(id: saved[1].id)
        XCTAssertTrue(relaunched.isComplete)
        let again = FieldStore(directory: folder)
        try again.load()
        XCTAssertTrue(again.isComplete)
    }

    /// A copy may hold the place of a field the player deletes.
    func testDeletingAFieldRemovesTheCopies() throws {
        let (folder, saved, _) = try damagedDirectory()
        let store = FieldStore(directory: folder)
        try store.load()
        try store.save(field("New"))
        XCTAssertEqual(copies(in: folder).count, 1)
        store.write = { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        XCTAssertThrowsError(try store.delete(id: saved[0].id))
        XCTAssertEqual(copies(in: folder).count, 1, "nothing was deleted, so nothing goes")
        store.write = { try $0.write(to: $1) }
        try store.delete(id: saved[0].id)
        XCTAssertTrue(copies(in: folder).isEmpty)
    }

    func testDeletingFromADamagedListLeavesNoCopyOfTheDeletedField() throws {
        let (folder, saved, _) = try damagedDirectory()
        let store = FieldStore(directory: folder)
        try store.load()
        try store.delete(id: saved[0].id)
        XCTAssertTrue(copies(in: folder).isEmpty)
        XCTAssertEqual(store.fields.map(\.id), [saved[1].id])
    }

    func testTheNextListFromThePhoneRemovesAnEarlierCopy() throws {
        let (folder, saved, _) = try damagedDirectory()
        let store = FieldStore(directory: folder)
        try store.load()
        try store.replaceAll(saved)
        XCTAssertEqual(copies(in: folder).count, 1)
        store.write = { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        XCTAssertThrowsError(try store.replaceAll([saved[1]]))
        XCTAssertEqual(copies(in: folder).count, 1, "nothing was replaced, so nothing goes")
        store.write = { try $0.write(to: $1) }
        try store.replaceAll([saved[1]])
        XCTAssertTrue(copies(in: folder).isEmpty)
    }

    func testACopyIsRemovedAfterThirtyDays() throws {
        let (folder, _, _) = try damagedDirectory()
        let store = FieldStore(directory: folder)
        try store.load()
        try store.save(field("New"))
        let copy = try XCTUnwrap(copies(in: folder).first)
        func age(_ days: Double) throws {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -days * 86400)], ofItemAtPath: copy.path)
        }
        try age(29)
        try store.load()
        XCTAssertEqual(copies(in: folder).count, 1)
        try age(30)
        try store.load()
        XCTAssertTrue(copies(in: folder).isEmpty)
        XCTAssertEqual(store.fields.count, 3, "the fields themselves stay")
    }

    func testThePhonesListReplacesAndCompletesAfterTheCopy() throws {
        let (folder, _, damaged) = try damagedDirectory()
        let store = FieldStore(directory: folder)
        try store.load()
        let fromPhone = [field("Phone")]
        try store.replaceAll(fromPhone)
        XCTAssertEqual(store.fields.map(\.name), ["Phone"])
        XCTAssertTrue(store.isComplete)
        XCTAssertEqual(try copies(in: folder).map { try Data(contentsOf: $0) }, [damaged])
    }

    func testEntriesThatAreNotObjectsAreUnreadableAndNeverCrashTheLoad() throws {
        let folder = directory()
        let good = field("Good")
        try FieldStore(directory: folder).save(good)
        var elements = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fileURL(folder))) as? [Any])
        elements += [5, NSNull(), "text", [1, 2]]
        try JSONSerialization.data(withJSONObject: elements).write(to: fileURL(folder))
        let store = FieldStore(directory: folder)
        try store.load()
        XCTAssertEqual(store.fields.map(\.name), ["Good"])
        XCTAssertEqual(store.unreadableFieldCount, 4)
        XCTAssertFalse(store.isComplete)
    }

    func testAnEmptyFileAnObjectAndGarbageAreDamagedWithNothingKept() throws {
        for content in ["", "{\"fields\": []}", "\u{1}\u{2}garbage"] {
            let folder = directory()
            try Data(content.utf8).write(to: fileURL(folder))
            let store = FieldStore(directory: folder)
            try store.load()
            XCTAssertTrue(store.fields.isEmpty, content)
            XCTAssertEqual(store.unreadableFieldCount, 1, content)
            XCTAssertFalse(store.isComplete, content)
        }
    }

    func testAnAutomaticSaveKeepsTheListIncompleteEvenInANewStoreAndAPlayersSaveCompletesIt() throws {
        let (folder, _, _) = try damagedDirectory()
        let store = FieldStore(directory: folder)
        try store.load()
        try store.save(field("From the watch"))
        XCTAssertFalse(store.isComplete)
        let again = FieldStore(directory: folder)
        try again.load()
        XCTAssertEqual(again.unreadableFieldCount, 0, "the file reads now")
        XCTAssertFalse(again.isComplete, "an automatic save doesn't say the list is whole")
        try again.save(field("By the player"), completesTheList: true)
        XCTAssertTrue(again.isComplete)
        let last = FieldStore(directory: folder)
        try last.load()
        XCTAssertTrue(last.isComplete)
    }
}
