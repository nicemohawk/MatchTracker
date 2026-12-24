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

    /// Puts the watch's file for a running match aside, last written so long ago. An unreadable one is cut off halfway.
    private func putAside(_ record: MatchRecord, isReadable: Bool, age: TimeInterval = 60) throws {
        let file = directory.appendingPathComponent("inProgressMatch.json")
        let data = try MatchTrackerJSON.encoder().encode(record)
        try (isReadable ? data : data.prefix(data.count / 2)).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: now - age], ofItemAtPath: file.path)
        try setAside.setAside(file)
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

    func testAnIDOutlivesEveryFileThatCouldBeTheSameMatch() throws {
        let day: TimeInterval = 86400
        // Saved, and its file dated later than that: a day short of the limit it still can't come back.
        let match = record()
        setAside.noteSaved([match.id], now: now)
        try putAside(match, isReadable: true, age: -10 * day)
        setAside.noteSaved([UUID()], now: now + 39 * day)
        XCTAssertTrue(setAside.readable(now: now + 39 * day).isEmpty)

        // The watch's date was a year ahead for a while: other matches saved then don't push the id out.
        let other = record()
        setAside.noteSaved([other.id], now: now)
        try putAside(other, isReadable: true)
        setAside.noteSaved([UUID()], now: now + 365 * day)
        XCTAssertTrue(setAside.readable(now: now).isEmpty)

        // With no file left, ids go after sixty days.
        let last = record()
        setAside.noteSaved([last.id], now: now)
        setAside.noteSaved([UUID()], now: now + 59 * day)
        setAside.noteSaved([UUID()], now: now + 60 * day)
        try putAside(last, isReadable: true)
        XCTAssertEqual(setAside.readable(now: now).map(\.record.id), [last.id])
    }

    func testThreeUnreadableFilesAreKeptForThirtyDays() throws {
        for age in [100, 200, 300, 400] { try putAside(record(), isReadable: false, age: TimeInterval(age)) }
        let oldest = record()
        try putAside(oldest, isReadable: true, age: 500)
        XCTAssertEqual(setAside.readable(now: now).map(\.record.id), [oldest.id], "one that can be read isn't dropped for others that can't")
        XCTAssertEqual(filesKept, 4)
        XCTAssertTrue(setAside.readable(now: now + 30 * 86400).isEmpty)
        XCTAssertEqual(filesKept, 0)
    }

    /// It is a match like any other then: the under-13 answer stops it where it stops every other one.
    func testAMatchMadeFromAFileSetAsideIsNotSentUnderThirteen() async throws {
        let match = record()
        try putAside(match, isReadable: true)
        let found = try XCTUnwrap(setAside.readable(now: now).first?.record)

        RoutedURLProtocol.reset { _, _ in .init(status: 200, body: "{}") }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RoutedURLProtocol.self]
        let registrar = DeviceRegistrar(baseURL: { URL(string: "https://example.test")! }, attestation: StubAttestation(),
                                        store: MemoryCredentialStore(), allowsUnattested: false, isPermitted: { _ in false }, deviceIDChanged: {},
                                        session: URLSession(configuration: config), now: { Date(timeIntervalSince1970: 1_000_000) }, jitter: { 1 })
        let queue = UploadQueue(directory: directory.appendingPathComponent("queue"), client: registrar)
        try queue.enqueue(match: MatchPayload(uuid: found.id, recordedAt: found.startDate, events: [], fieldUUID: nil, teamCode: nil,
                                              stats: MatchStats(totalDistanceMeters: 1)))
        await queue.flush()
        XCTAssertTrue(RoutedURLProtocol.requests.isEmpty)
    }
}
