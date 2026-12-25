import XCTest
@testable import MatchTrackerKit

final class MatchLeftoversTests: XCTestCase {
    private var directory: URL!
    private let now = Date(timeIntervalSince1970: 1_000_000_000)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("leftovers-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: directory) }

    private var names: Set<String> { Set((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []) }

    private func date(_ name: String, age: TimeInterval) throws {
        try FileManager.default.setAttributes([.modificationDate: now - age], ofItemAtPath: directory.appendingPathComponent(name).path)
    }

    /// Written by the journals themselves, so a change to their names fails here.
    private func writeFiles(of id: UUID, age: TimeInterval) throws {
        let before = names
        let fix = RouteFix(point: TrackPoint(coordinate: Coordinate2D(latitude: 0, longitude: 0), timestamp: now, speedMetersPerSecond: 1,
                                            courseDegrees: 0, horizontalAccuracy: 5), altitude: 0, verticalAccuracy: 5)
        try RouteJournal(directory: directory, matchID: id).append([fix])
        try MatchCheckpointJournal(directory: directory, matchID: id)
            .checkpoint(heartRates: [], activeEnergyKilocalories: 1, motion: nil, at: now)
        XCTAssertEqual(names.subtracting(before).count, 2)
        for name in names.subtracting(before) { try date(name, age: age) }
    }

    func testFilesOfAMatchThatIsGoneAreRemoved() throws {
        try writeFiles(of: UUID(), age: MatchLeftovers.minimumAge)
        XCTAssertEqual(MatchLeftovers.remove(from: directory, now: now) { _ in false }.count, 2)
        XCTAssertTrue(names.isEmpty)
    }

    func testFilesOfAMatchOnTheWatchStay() throws {
        let kept = UUID()
        try writeFiles(of: kept, age: MatchLeftovers.minimumAge)
        XCTAssertEqual(MatchLeftovers.remove(from: directory, now: now) { $0 == kept }.count, 0)
        XCTAssertEqual(names.count, 2)
    }

    func testRecentFilesStay() throws {
        try writeFiles(of: UUID(), age: MatchLeftovers.minimumAge - 1)
        XCTAssertEqual(MatchLeftovers.remove(from: directory, now: now) { _ in false }.count, 0)
        XCTAssertEqual(names.count, 2)
    }

    func testNothingElseInTheFolderIsTouched() throws {
        let others: Set = ["fields.json", "journal-watch.jsonl", "inProgressMatch.json", "route-notes.jsonl", "journal-\(UUID().uuidString).jsonl",
                           "route-\(UUID().uuidString).json"]
        for name in others {
            try Data().write(to: directory.appendingPathComponent(name))
            try date(name, age: 100 * 86400)
        }
        XCTAssertEqual(MatchLeftovers.remove(from: directory, now: now) { _ in false }.count, 0)
        XCTAssertEqual(names, others)
    }
}
