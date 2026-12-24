import XCTest
@testable import MatchTrackerKit

final class MatchCheckpointTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
    }

    /// The watch loses power 17 minutes in, with a checkpoint every two. Rebuilt from disk alone,
    /// less than five minutes of heart rate may be gone.
    func testKillMidMatchLosesUnderFiveMinutesOfHeartRate() throws {
        let matchID = UUID()
        let start = Date(timeIntervalSinceReferenceDate: 1_000_000)
        let killedAt = start.addingTimeInterval(17 * 60)

        var heartRates: [HeartRateSample] = []
        var motion = MotionTrace(start: start)
        var journal: MatchCheckpointJournal? = MatchCheckpointJournal(directory: directory, matchID: matchID)
        var lastCheckpoint = start
        var energy = 0.0
        for second in stride(from: 5, through: 17 * 60, by: 5) {
            let now = start.addingTimeInterval(TimeInterval(second))
            heartRates.append(HeartRateSample(date: now, bpm: 120 + Double(second % 40)))
            motion.append(0.3, at: now)
            energy += 0.2
            if now.timeIntervalSince(lastCheckpoint) >= MatchCheckpointJournal.interval {
                try journal?.checkpoint(heartRates: heartRates, activeEnergyKilocalories: energy, motion: motion, at: now)
                lastCheckpoint = now
            }
        }

        // The kill: nothing in memory survives.
        journal = nil
        heartRates = []
        motion = MotionTrace(start: start)
        energy = 0

        let rebuilt = MatchCheckpointJournal(directory: directory, matchID: matchID).load()
        let newest = try XCTUnwrap(rebuilt.heartRates.last)
        XCTAssertLessThan(killedAt.timeIntervalSince(newest.date), 5 * 60)
        XCTAssertEqual(rebuilt.heartRates.first?.date, start.addingTimeInterval(5))
        XCTAssertEqual(rebuilt.heartRates.count, Set(rebuilt.heartRates.map(\.date)).count, "No reading twice")
        XCTAssertGreaterThan(try XCTUnwrap(rebuilt.activeEnergyKilocalories), 0)
        let lastCheckpointedMotion = try XCTUnwrap(rebuilt.motion)
        XCTAssertNotNil(lastCheckpointedMotion.level(at: start.addingTimeInterval(16 * 60)))
        XCTAssertNil(lastCheckpointedMotion.level(at: killedAt))
    }

    func testCheckpointsAfterARelaunchContinueWithoutRepeating() throws {
        let matchID = UUID()
        let start = Date(timeIntervalSinceReferenceDate: 2_000_000)
        func readings(_ range: ClosedRange<Int>) -> [HeartRateSample] {
            range.map { HeartRateSample(date: start.addingTimeInterval(TimeInterval($0)), bpm: 130) }
        }
        let first = MatchCheckpointJournal(directory: directory, matchID: matchID)
        try first.checkpoint(heartRates: readings(1...10), activeEnergyKilocalories: 5, motion: nil)
        let second = MatchCheckpointJournal(directory: directory, matchID: matchID)
        try second.checkpoint(heartRates: readings(1...20), activeEnergyKilocalories: 9, motion: nil)

        let rebuilt = second.load()
        XCTAssertEqual(rebuilt.heartRates.count, 20)
        XCTAssertEqual(rebuilt.activeEnergyKilocalories, 9)
    }

    func testTornLastLineIsSkippedAndRemoveLeavesNothing() throws {
        let matchID = UUID()
        let journal = MatchCheckpointJournal(directory: directory, matchID: matchID)
        let reading = HeartRateSample(date: Date(timeIntervalSinceReferenceDate: 3_000_000), bpm: 140)
        try journal.checkpoint(heartRates: [reading], activeEnergyKilocalories: 1, motion: nil)
        let file = directory.appendingPathComponent("checkpoints-\(matchID.uuidString).jsonl")
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"date":1,"heartRa"#.utf8))
        try handle.close()

        XCTAssertEqual(MatchCheckpointJournal(directory: directory, matchID: matchID).load().heartRates, [reading])
        journal.remove()
        XCTAssertTrue(journal.load().isEmpty)
    }
}

final class MatchReliabilityChecksTests: XCTestCase {
    private let start = Date(timeIntervalSinceReferenceDate: 5_000_000)

    private func times(every seconds: Int, until minutes: Int) -> [Date] {
        stride(from: 0, through: minutes * 60, by: seconds).map { start.addingTimeInterval(TimeInterval($0)) }
    }

    func testSteadyReadingsCoverTheMatch() {
        let end = start.addingTimeInterval(60 * 60)
        XCTAssertTrue(MatchReliabilityChecks.covers(times(every: 5, until: 60), from: start, to: end))
    }

    func testAGapOverTwoMinutesIsNotCovered() {
        let end = start.addingTimeInterval(30 * 60)
        let dates = times(every: 5, until: 10) + times(every: 5, until: 30).filter { $0 >= start.addingTimeInterval(13 * 60) }
        XCTAssertFalse(MatchReliabilityChecks.covers(dates, from: start, to: end))
    }

    func testReadingsThatStopEarlyOrStartLateAreNotCovered() {
        let end = start.addingTimeInterval(30 * 60)
        XCTAssertFalse(MatchReliabilityChecks.covers(times(every: 5, until: 20), from: start, to: end))
        XCTAssertFalse(MatchReliabilityChecks.covers(times(every: 5, until: 30).filter { $0 >= start.addingTimeInterval(5 * 60) },
                                                     from: start, to: end))
        XCTAssertFalse(MatchReliabilityChecks.covers([], from: start, to: end))
    }

    func testIndoorGPSIsCompleteWithoutFixes() {
        let end = start.addingTimeInterval(30 * 60)
        XCTAssertTrue(MatchReliabilityChecks.gpsComplete(fixTimes: [], isOutdoor: false, from: start, to: end))
        XCTAssertFalse(MatchReliabilityChecks.gpsComplete(fixTimes: [], isOutdoor: true, from: start, to: end))
    }

    func testTheWatchsCopyStandsInOnlyWhenHealthHasClearlyFewerReadings() {
        func readings(_ count: Int, bpm: Double) -> [HeartRateSample] {
            (0..<count).map { HeartRateSample(date: start.addingTimeInterval(Double($0) * 5), bpm: bpm) }
        }
        let copy = readings(100, bpm: 150)
        func source(health count: Int, copy: [HeartRateSample]?) -> Double? {
            HeartRateSample.moreComplete(health: readings(count, bpm: 120), copy: copy).first?.bpm
        }
        XCTAssertEqual(source(health: 0, copy: copy), 150)
        XCTAssertEqual(source(health: 40, copy: copy), 150, "Health stopped part of the way")
        XCTAssertEqual(source(health: 95, copy: copy), 120, "about as many: Health's own")
        XCTAssertEqual(source(health: 100, copy: nil), 120, "a match that wasn't interrupted has no copy")
        XCTAssertNil(source(health: 0, copy: nil))
        XCTAssertEqual(HeartRateSample.moreComplete(health: [], copy: copy.reversed()).map(\.date), copy.map(\.date), "in order")
    }
}
