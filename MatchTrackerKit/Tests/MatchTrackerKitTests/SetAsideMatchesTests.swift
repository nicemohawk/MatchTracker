import XCTest
@testable import MatchTrackerKit

final class SetAsideMatchesTests: XCTestCase {
    private var directory: URL!
    private var setAside: SetAsideMatches { SetAsideMatches(directory: directory.appendingPathComponent("setAside")) }
    private let now = Date(timeIntervalSince1970: 1_000_000_000)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("set-aside-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: directory) }

    private func record(_ id: UUID = UUID()) -> MatchRecord {
        MatchRecord(id: id, startDate: now, endDate: now, fieldID: nil, events: [MatchEvent(kind: .goalForUs, date: now)], teamCode: nil)
    }

    /// Puts the watch's file for a running match aside, last written so long before now. An unreadable one is cut off halfway.
    private func putAside(_ record: MatchRecord, isReadable: Bool, age: TimeInterval = 60, on day: Date? = nil) throws {
        let file = directory.appendingPathComponent("inProgressMatch.json")
        let data = try MatchTrackerJSON.encoder().encode(record)
        try (isReadable ? data : data.prefix(data.count / 2)).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: now - age], ofItemAtPath: file.path)
        try setAside.setAside(file, now: day ?? now)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "the next match can write its own")
    }

    private var filesKept: Int {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.appendingPathComponent("setAside").path)) ?? [])
            .filter { $0.hasSuffix(".json") }.count
    }

    func testAFileThatCanBeReadLaterIsAMatchWithWhenItWasLastSeen() throws {
        let match = record()
        try putAside(match, isReadable: true, age: 600)
        let readable = setAside.readable(now: now)
        XCTAssertEqual(readable.map(\.record.id), [match.id])
        XCTAssertEqual(readable.first?.record.events.count, 1)
        XCTAssertEqual(readable.first?.lastSeen, now - 600)
    }

    func testItIsEmptyWithoutAFileWhateverWasSaved() throws {
        XCTAssertTrue(setAside.isEmpty, "nothing was ever set aside")
        setAside.noteSaved([UUID()], now: now)
        XCTAssertTrue(setAside.isEmpty)
        try putAside(record(), isReadable: false)
        XCTAssertFalse(setAside.isEmpty)
        XCTAssertTrue(setAside.readable(now: now + SetAsideMatches.keptFor).isEmpty)
        XCTAssertTrue(setAside.isEmpty, "it was too old")
    }

    func testItIsNotEmptyWhenTheFolderCantBeListed() throws {
        // A file where the folder should be: listing fails, whatever the reason in real life.
        try Data().write(to: directory.appendingPathComponent("setAside"))
        XCTAssertFalse(setAside.isEmpty)
    }

    func testAnUnreadableFileIsKeptAndTriedAgain() throws {
        try putAside(record(), isReadable: false)
        XCTAssertTrue(setAside.readable(now: now).isEmpty)
        XCTAssertEqual(filesKept, 1)
    }

    func testAMatchThatWasSavedIsNeverSavedAgain() throws {
        let match = record(), savedUnderItsWorkout = UUID()
        setAside.noteSaved([savedUnderItsWorkout, match.id], now: now - 86400)
        try putAside(match, isReadable: true, age: 90000)
        XCTAssertTrue(setAside.readable(now: now).isEmpty)
        XCTAssertEqual(filesKept, 0)
    }

    /// It went on under the same id without its file: the player's version stands.
    func testAMatchThatWentOnWithoutItsFileIsNotSavedTwice() throws {
        let match = record()
        try putAside(match, isReadable: true)
        XCTAssertFalse(setAside.isSaved(match.id))
        setAside.noteSaved([UUID(), match.id], now: now)
        XCTAssertTrue(setAside.isSaved(match.id))
        XCTAssertTrue(setAside.readable(now: now).isEmpty)
        XCTAssertEqual(filesKept, 0)
    }

    /// Saved under another id, or the app closed before the id was noted: the finished record itself says so.
    func testAMatchWithAFinishedRecordOnTheWatchIsNotSavedAgain() throws {
        let match = record()
        try putAside(match, isReadable: true)
        XCTAssertTrue(setAside.readable(now: now) { $0.id == match.id }.isEmpty)
        XCTAssertEqual(filesKept, 0)
    }

    func testAnIDOutlivesEveryFileThatCouldBeTheSameMatch() throws {
        let day: TimeInterval = 86400
        // While any file is here no id goes, also when the watch's date was a year ahead for a while.
        let match = record()
        setAside.noteSaved([match.id], now: now)
        try putAside(match, isReadable: true)
        for later in [61 * day, 365 * day, -365 * day] { setAside.noteSaved([UUID()], now: now + later) }
        XCTAssertTrue(setAside.readable(now: now).isEmpty)

        // With no file left, ids go after sixty days, twice as long as an unreadable file stays.
        let kept = record(), dropped = record()
        setAside.noteSaved([dropped.id], now: now)
        setAside.noteSaved([kept.id], now: now + 1)
        setAside.noteSaved([UUID()], now: now + 60 * day)
        try putAside(kept, isReadable: true)
        try putAside(dropped, isReadable: true)
        XCTAssertEqual(setAside.readable(now: now).map(\.record.id), [dropped.id])
    }

    func testThreeUnreadableFilesAreKeptForThirtyDaysFromWhenTheyWereSetAside() throws {
        for day in 0..<4 { try putAside(record(), isReadable: false, age: 90 * 86400, on: now + TimeInterval(day) * 86400) }
        XCTAssertTrue(setAside.readable(now: now + 4 * 86400).isEmpty)
        XCTAssertEqual(filesKept, 3, "however long ago the match was")
        XCTAssertTrue(setAside.readable(now: now + 31 * 86400).isEmpty)
        XCTAssertEqual(filesKept, 2)
    }

    func testOneThatCanBeReadIsNeverTooOldOrTooMany() throws {
        let old = record()
        try putAside(old, isReadable: true, age: 90 * 86400)
        for day in 1..<4 { try putAside(record(), isReadable: false, on: now + TimeInterval(day) * 86400) }
        XCTAssertEqual(setAside.readable(now: now + 365 * 86400).map(\.record.id), [old.id])
    }
}
