import XCTest
import CoreGraphics
@testable import MatchTrackerKit

final class MatchAnalysisTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_790_000_000)
    private let rectangle = makeOrientedRectangle(center: Coordinate2D(latitude: 40, longitude: -83),
                                                  lengthMeters: 100, widthMeters: 60, headingDegrees: 30)
    private lazy var field = FieldModel(id: UUID(), name: "Home", createdAt: start, outline: [], rectangle: rectangle,
                                        source: .trained, observationCount: 1)

    private func place(long: Double, short: Double) -> Coordinate2D {
        let frame = ENUFrame(reference: rectangle.center)
        let radians = rectangle.headingDegrees * .pi / 180
        let along = (long - 0.5) * rectangle.lengthMeters, across = (short - 0.5) * rectangle.widthMeters
        return frame.unproject(CGPoint(x: along * sin(radians) + across * cos(radians),
                                       y: along * cos(radians) - across * sin(radians)))
    }

    private func point(_ second: Double, long: Double, short: Double = 0.5, speed: Double = 1.5) -> TrackPoint {
        TrackPoint(coordinate: place(long: long, short: short), timestamp: start.addingTimeInterval(second),
                   speedMetersPerSecond: speed, courseDegrees: -1, horizontalAccuracy: 5)
    }

    /// 40 minutes attacking the high end from the left, ten minutes standing, 40 attacking the low
    /// end — from the right as the field is laid out, which is still the player's left.
    private func twoHalves() -> [TrackPoint] {
        (0..<(90 * 60)).map { second in
            let wobble = 0.1 * sin(Double(second) / 40)
            switch second {
            case ..<2400: return point(Double(second), long: 0.7 + wobble, short: 0.2)
            case ..<3000: return point(Double(second), long: 0.5, short: 0.5, speed: 0)
            default: return point(Double(second), long: 0.3 + wobble, short: 0.8)
            }
        }
    }

    private func analyze(_ track: [TrackPoint], format: MatchFormat = .match, events: [MatchEvent] = [],
                         positions: [ReportedPosition]? = nil, flips: Bool? = nil, minutes: Double = 90,
                         heartRate: [HeartRateSample] = [], health: Double? = nil) throws -> MatchAnalytics {
        try XCTUnwrap(MatchAnalyzer.analyze(MatchAnalysisInput(
            interval: DateInterval(start: start, duration: minutes * 60), format: format, events: events,
            reportedPositions: positions, flipsAttack: flips, track: track, heartRate: heartRate,
            healthDistanceMeters: health, savedField: field)))
    }

    // MARK: - Direction

    func testSecondHalfIsTurnedAround() throws {
        let analytics = try analyze(twoHalves(), positions: [ReportedPosition(role: .forward)])
        XCTAssertEqual(try XCTUnwrap(analytics.halftime).start.timeIntervalSince(start), 2400, accuracy: 40)
        XCTAssertTrue(analytics.isDirectionConfident)
        // Halftime's edges are only known to the nearest half minute.
        let played = analytics.pitchPath.filter { $0.onPitch && !(2340...3060).contains($0.t) }
        XCTAssertTrue(played.allSatisfy { $0.y > 0.55 && $0.x < 0.3 }, "both halves attack up, from the left")
        XCTAssertEqual(try XCTUnwrap(analytics.thirds).defensive, 0, accuracy: 0.01)
        XCTAssertFalse(analytics.heat[(analytics.heat.count / 2)...].contains { $0 > 0.2 }, "row 0 is the attacking end")
    }

    func testHeatBuildsUpToTheWholeMatch() throws {
        let analytics = try analyze(twoHalves())
        let steps = PitchHeat.buildUp(analytics, steps: 20)
        XCTAssertEqual(steps.count, 20)
        XCTAssertEqual(steps.last, PitchHeat(analytics))
        for (before, after) in zip(steps, steps.dropFirst()) {
            XCTAssertTrue(zip(before.values, after.values).allSatisfy { $0 <= $1 + 0.0001 }, "heat only ever grows")
        }
        XCTAssertFalse(try XCTUnwrap(steps.first).isEmpty)
    }

    func testPickupIsNotTurnedAround() throws {
        let analytics = try analyze(twoHalves(), format: .smallSided)
        XCTAssertNil(analytics.halftime)
        XCTAssertFalse(analytics.isDirectionConfident)
        XCTAssertLessThan(try XCTUnwrap(analytics.pitchPath.last).y, 0.5)
    }

    func testDefenderEvidenceFlipsTheDirection() throws {
        let analytics = try analyze(twoHalves(), positions: [ReportedPosition(role: .defender)])
        XCTAssertTrue(analytics.attackDirection.flipsAttack)
        XCTAssertTrue(analytics.pitchPath.filter { $0.onPitch && !(2340...3060).contains($0.t) }.allSatisfy { $0.y < 0.45 })
    }

    func testScoringSettlesTheDirection() throws {
        let track = twoHalves()
        let goal = MatchEvent(kind: .goalMine, date: start.addingTimeInterval(100))
        XCTAssertTrue(try analyze(track, events: [goal]).isDirectionConfident)
        XCTAssertFalse(try analyze(track, events: [goal]).attackDirection.flipsAttack)
        XCTAssertFalse(try analyze(track).isDirectionConfident)
    }

    func testTheWearersAnswerWins() throws {
        let analytics = try analyze(twoHalves(), positions: [ReportedPosition(role: .forward)], flips: true)
        XCTAssertTrue(analytics.attackDirection.flipsAttack)
        XCTAssertTrue(analytics.isDirectionConfident)
        XCTAssertFalse(try analyze(twoHalves(), flips: false).attackDirection.flipsAttack)
    }

    func testTwoHalvesWithoutAHalftimeAreNeverConfident() throws {
        let track = twoHalves().map { point in
            var point = point
            point.speedMetersPerSecond = 1.5
            return point
        }
        XCTAssertFalse(try analyze(track, positions: [ReportedPosition(role: .forward)], flips: true).isDirectionConfident)
    }

    func testPathIsDecimated() throws {
        let path = try analyze(twoHalves()).pitchPath
        XCTAssertEqual(Double(path.count), 2700, accuracy: 30)
        XCTAssertEqual(path.first?.t, 0)
    }

    // MARK: - One number each

    func testDistanceIsHealthKitsWhenThereIsOne() throws {
        let analytics = try analyze(twoHalves(), health: 6400)
        XCTAssertEqual(analytics.distanceMeters, 6400)
        XCTAssertEqual(analytics.workrate.totalDistanceMeters, 6400)
        XCTAssertEqual(analytics.metersPerMinute.reduce(0, +), 6400, accuracy: 0.1)
        XCTAssertEqual(analytics.metersPerMinute.count, 90)
        XCTAssertEqual(try XCTUnwrap(try analyze(twoHalves()).distanceMeters), 80 * 60 * 1.5, accuracy: 10)
    }

    func testHalftimeIsNotTimeOnPitch() throws {
        XCTAssertEqual(try analyze(twoHalves()).workrate.timeOnPitch / 60, 80, accuracy: 1)
    }

    func testTrimDecidesWhatCounts() throws {
        let heartRate = (0..<90).map { HeartRateSample(date: start.addingTimeInterval(Double($0) * 60), bpm: $0 <= 40 ? 150 : 90) }
        let analytics = try analyze(twoHalves(), minutes: 40, heartRate: heartRate)
        XCTAssertEqual(try XCTUnwrap(analytics.distanceMeters), 2400 * 1.5, accuracy: 10)
        XCTAssertEqual(analytics.averageHeartRate, 150)
    }

    func testTopSpeedAndRunsStopAtTheTouchline() throws {
        var track = twoHalves()
        for index in 100..<110 { track[index].speedMetersPerSecond = 6.5 }
        for index in 200..<210 {
            track[index].speedMetersPerSecond = 9
            track[index].coordinate = place(long: 1.4, short: 0.5)
        }
        let analytics = try analyze(track)
        XCTAssertEqual(analytics.topSpeedMetersPerSecond, 6.5)
        XCTAssertEqual(analytics.runs.sprintCount, 1)
        XCTAssertEqual(analytics.keyRuns.first?.peakSpeed, analytics.topSpeedMetersPerSecond)
        XCTAssertEqual(analytics.keyRuns.first?.points.isEmpty, false)
    }

    func testForgottenRecordingStopsCountingWithThePlay() throws {
        let track = twoHalves() + (5400..<30_000).filter { $0.isMultiple(of: 6) }.map {
            point(Double($0), long: 0.5, speed: -1)
        }
        XCTAssertLessThan(try analyze(track, minutes: 500).workrate.timeOnPitch / 60, 85)
    }

    func testWithoutARouteOnlyHeartRateSpeaks() throws {
        let heartRate = (0..<600).map { HeartRateSample(date: start.addingTimeInterval(Double($0) * 5), bpm: 150) }
        let analytics = try analyze([], heartRate: heartRate, health: 5000)
        XCTAssertFalse(analytics.hasRoute)
        let digest = MatchDigest(id: UUID(), interval: analytics.interval, format: .match, record: nil, analytics: analytics)
        XCTAssertNil(digest.topSpeedMetersPerSecond)
        XCTAssertNil(digest.sprintCount)
        XCTAssertNil(digest.heat)
        XCTAssertNotNil(digest.effort)
        XCTAssertEqual(digest.distanceMeters, 5000)
        XCTAssertNil(MatchAnalyzer.analyze(MatchAnalysisInput(interval: analytics.interval, format: .match)))
    }

    // MARK: - Speed invariants

    /// A speed-only oddity: a spike, a car, lost fixes, a run over the touchline, a hole in the fixes.
    private func awkwardTrack(seed: UInt64) -> [TrackPoint] {
        var generator = MatchTrackerKitTests.SeededGenerator(seed: seed)
        var second = 0.0, speed = 1.0, long = 0.5
        return (0..<2400).map { _ in
            second += Int.random(in: 0..<200, using: &generator) == 0 ? 12 : 1
            speed = min(max(speed + Double.random(in: -1.6...1.6, using: &generator), 0), 7)
            long = min(max(long + Double.random(in: -0.02...0.02, using: &generator), 0.02), 0.98)
            var point = point(second, long: long, speed: speed)
            switch Int.random(in: 0..<60, using: &generator) {
            case 0: point.speedMetersPerSecond = Double.random(in: 6...9, using: &generator)
            case 1: point.speedMetersPerSecond = 14
            case 2: point.speedMetersPerSecond = -1
            case 3: point.coordinate = place(long: long, short: 1.3)
            default: break
            }
            return point
        }
    }

    private func assertOneSpeedStory(_ analytics: MatchAnalytics, file: StaticString = #filePath, line: UInt = #line) throws {
        let load = try XCTUnwrap(analytics.loadMetrics, file: file, line: line)
        let fastest = analytics.runs.map(\.peakSpeed).max()
        let top = analytics.topSpeedMetersPerSecond ?? 0
        if top >= SpeedThresholds.running || fastest != nil {
            XCTAssertEqual(top, fastest, "top speed is the fastest run's", file: file, line: line)
        }
        XCTAssertEqual(load.topSpeedMetersPerSecond, top, file: file, line: line)
        XCTAssertEqual(load.sprintDistanceMeters, analytics.runs.sprintDistanceMeters, accuracy: 1e-6, file: file, line: line)
        XCTAssertEqual(load.sprintDistanceMeters > 0, analytics.runs.sprintCount > 0, file: file, line: line)
        XCTAssertEqual(analytics.workrate.sprintCount, analytics.runs.sprintCount, file: file, line: line)
        for run in analytics.runs {
            XCTAssertGreaterThanOrEqual(run.peakSpeed, SpeedThresholds.running, file: file, line: line)
            XCTAssertEqual(run.intensity == .sprint, run.peakSpeed >= SpeedThresholds.sprinting, file: file, line: line)
            XCTAssertLessThanOrEqual(run.sprintDistanceMeters, run.distanceMeters + 1e-6, file: file, line: line)
        }
        if let key = analytics.keyRuns.first(where: { $0.categories.contains(.fastest) }) {
            XCTAssertEqual(key.peakSpeed, top, file: file, line: line)
        }
        let digest = MatchDigest(id: UUID(), interval: analytics.interval, format: .match, record: nil, analytics: analytics)
        XCTAssertEqual(digest.topSpeedMetersPerSecond, analytics.topSpeedMetersPerSecond, file: file, line: line)
        XCTAssertEqual(digest.sprintCount, analytics.runs.sprintCount, file: file, line: line)
    }

    func testEveryMatchTellsOneSpeedStory() throws {
        for seed in 1...25 {
            try assertOneSpeedStory(try analyze(awkwardTrack(seed: UInt64(seed)), minutes: 60))
        }
        try assertOneSpeedStory(try analyze(twoHalves()))
    }

    func testASpikeTooBriefToBeARunIsNotTheTopSpeed() throws {
        var track = twoHalves()
        for index in 100..<102 { track[index].speedMetersPerSecond = 6.7 }   // 1.5, 6.7, 6.7, 1.5: nobody does that
        for (offset, speed) in [3.4, 4.6, 5.3, 5.3, 4.2, 3.3].enumerated() { track[500 + offset].speedMetersPerSecond = speed }
        let analytics = try analyze(track)
        XCTAssertEqual(analytics.topSpeedMetersPerSecond, 5.3)
        XCTAssertEqual(analytics.runs.count, 1)
        XCTAssertEqual(analytics.runs.sprintCount, 0)
        XCTAssertEqual(analytics.loadMetrics?.sprintDistanceMeters, 0)
        try assertOneSpeedStory(analytics)
    }

    func testASprintWhileItIsBuildingIsOneRun() throws {
        var track = twoHalves()
        for (offset, speed) in [3.4, 5, 6.6, 6.7, 5, 3.4].enumerated() { track[500 + offset].speedMetersPerSecond = speed }
        let analytics = try analyze(track)
        XCTAssertEqual(analytics.runs.count, 1)
        XCTAssertEqual(analytics.topSpeedMetersPerSecond, 6.6)
        XCTAssertEqual(try XCTUnwrap(analytics.loadMetrics).sprintDistanceMeters, 6.6 + 6.7, accuracy: 0.01)
    }

    func testARunOverTheTouchlineIsStillOneRun() throws {
        var track = twoHalves()
        for (offset, speed) in [3.4, 6, 6.6, 6.7, 6.2, 3.4].enumerated() {
            track[500 + offset].speedMetersPerSecond = speed
            if offset >= 2 { track[500 + offset].coordinate = place(long: 0.5, short: -0.17) }   // ten meters out
        }
        // The same beside the pitch, never on it.
        for index in 800..<806 {
            track[index].speedMetersPerSecond = 7.5
            track[index].coordinate = place(long: 0.5, short: -0.17)
        }
        let analytics = try analyze(track)
        XCTAssertEqual(analytics.topSpeedMetersPerSecond, 6.6)
        XCTAssertEqual(analytics.runs.sprintCount, 1)
        try assertOneSpeedStory(analytics)
    }

    func testARunnerUpIsNotCalledTheFastest() throws {
        var track = twoHalves()
        for index in 100..<103 { track[index].speedMetersPerSecond = 5.4 }   // the fastest, but a few yards
        for index in 500..<510 { track[index].speedMetersPerSecond = 4.5 }
        let analytics = try analyze(track)
        XCTAssertEqual(analytics.keyRuns.map(\.categories), [[.longest]])
        try assertOneSpeedStory(analytics)
    }

    // MARK: - Waiting

    func testStandingAboutLeavesNoHeat() throws {
        var track = twoHalves()
        // Ten minutes by the corner flag, fixes wandering a few meters, speeds reported as noise.
        for index in 600..<1200 {
            track[index].coordinate = place(long: 0.05 + 0.02 * sin(Double(index)), short: 0.05 + 0.03 * cos(Double(index) * 1.7))
            track[index].speedMetersPerSecond = index.isMultiple(of: 3) ? 0.6 : 0.2
        }
        let analytics = try analyze(track, flips: false)
        let corner = analytics.heat.enumerated().filter { index, _ in
            index / analytics.heatColumns >= analytics.heatRows - 6 && index % analytics.heatColumns < 6
        }.map(\.element)
        XCTAssertLessThan(try XCTUnwrap(corner.max()), 0.05)
        XCTAssertFalse(try XCTUnwrap(analytics.pitchPath.first { $0.t > 900 }).onPitch)
        XCTAssertEqual(analytics.workrate.timeOnPitch / 60, 70, accuracy: 2, "ten minutes still by the touchline is off")
    }

    func testAGoalkeeperStandsInGoal() throws {
        func heatInGoal(_ track: [TrackPoint], positions: [ReportedPosition]?) throws -> Float {
            let analytics = try analyze(track, positions: positions, flips: false)
            return try XCTUnwrap(analytics.heat.enumerated().filter { index, _ in
                index / analytics.heatColumns >= analytics.heatRows - 6 && (9..<15).contains(index % analytics.heatColumns)
            }.map(\.element).max())
        }
        var briefly = twoHalves()
        for index in 600..<1200 { briefly[index] = point(Double(index), long: 0.05, speed: 0.2) }
        XCTAssertLessThan(try heatInGoal(briefly, positions: nil), 0.05)
        XCTAssertGreaterThan(try heatInGoal(briefly, positions: [ReportedPosition(role: .goalkeeper)]), 0.5)
        var keeping = twoHalves()
        for index in 0..<2400 { keeping[index] = point(Double(index), long: 0.05, speed: 0.2) }
        XCTAssertEqual(try heatInGoal(keeping, positions: nil), 1)
    }

    func testWaitingNeedsToBeLongAndStill() {
        let still = (0..<40).map { point(Double($0), long: 0.5, speed: 0.1) }
        XCTAssertFalse(WaitingDetector.isWaiting(still).contains(true), "40 s is a throw-in")
        let walking = (0..<120).map { point(Double($0), long: 0.2 + Double($0) * 0.01, speed: 1) }
        XCTAssertFalse(WaitingDetector.isWaiting(walking).contains(true))
        let duel = (0..<120).map { point(Double($0), long: 0.5 + 0.02 * sin(Double($0)), speed: 1.6) }
        XCTAssertFalse(WaitingDetector.isWaiting(duel).contains(true), "quick feet in a small space is play")
        XCTAssertTrue(WaitingDetector.isWaiting((0..<90).map { point(Double($0), long: 0.5, speed: 0.3) }).allSatisfy { $0 })
        XCTAssertTrue(WaitingDetector.isWaiting([]).isEmpty)
    }

    // MARK: - Digest

    func testDigestMatchesTheAnalysis() throws {
        let analytics = try analyze(twoHalves(), health: 6400)
        var record = MatchRecord(id: UUID(), startDate: start, endDate: nil, fieldID: nil, events: [
            MatchEvent(kind: .goalMine, date: start), MatchEvent(kind: .goalAgainstUs, date: start)
        ], teamCode: nil)
        record.opponent = "Rovers"
        let digest = MatchDigest(id: record.id, interval: analytics.interval, format: .match, record: record, analytics: analytics)
        XCTAssertEqual(digest.distanceMeters, analytics.distanceMeters)
        XCTAssertEqual(digest.topSpeedMetersPerSecond, analytics.topSpeedMetersPerSecond)
        XCTAssertEqual(digest.fieldName, "Home")
        XCTAssertEqual(digest.opponent, "Rovers")
        XCTAssertEqual(digest.result, .drawn)
        XCTAssertEqual(digest.heat?.count, 12 * 18)
        XCTAssertEqual(digest.heat?.max(), 1)
        XCTAssertEqual(try JSONDecoder().decode(MatchDigest.self, from: JSONEncoder().encode(digest)), digest)
    }

    func testOldDigestsStillDecode() throws {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(
            MatchDigest(id: UUID(), startDate: start, endDate: start, format: .match))) as? [String: Any])
        object["heat"] = nil
        object["heatIsDirected"] = nil
        XCTAssertNoThrow(try JSONDecoder().decode(MatchDigest.self, from: JSONSerialization.data(withJSONObject: object)))
    }

    /// Health can stop sharing a match the phone still has a record of. Opening it then must not cost its numbers.
    func testAnIncompleteDigestKeepsWhatWasMeasured() throws {
        let id = UUID(), end = start.addingTimeInterval(5400)
        func digest(_ change: (inout MatchDigest) -> Void = { _ in }) -> MatchDigest {
            var digest = MatchDigest(id: id, startDate: start, endDate: end, format: .match)
            change(&digest)
            return digest
        }
        func entry(_ digest: MatchDigest, isIncomplete: Bool) -> DigestCache.Entry {
            .init(digest: digest, record: nil, center: nil, fields: [], isIncomplete: isIncomplete)
        }
        let measured = entry(digest { $0.hasRoute = true; $0.distanceMeters = 7200; $0.averageHeartRate = 151; $0.effort = 60 },
                             isIncomplete: false)

        let scored = entry(digest { $0.goalsUs = 3; $0.goalsThem = 1 }, isIncomplete: true).completed(by: measured)
        XCTAssertEqual(scored.digest.distanceMeters, 7200)
        XCTAssertEqual(scored.digest.averageHeartRate, 151)
        XCTAssertEqual(scored.digest.result, .won, "A score added since still shows")

        // The route came with the record; only the heart rate is out of reach.
        let routed = entry(digest { $0.hasRoute = true; $0.distanceMeters = 7100; $0.effort = 40 }, isIncomplete: true)
        XCTAssertEqual(routed.completed(by: measured).digest.distanceMeters, 7100)
        XCTAssertEqual(routed.completed(by: measured).digest.averageHeartRate, 151)
        XCTAssertEqual(routed.completed(by: measured).digest.effort, 60)
        var rounded = routed
        rounded.digest.endDate += 0.4
        XCTAssertEqual(rounded.completed(by: measured).digest.averageHeartRate, 151, "Dates are saved in whole seconds")
        var trimmed = routed
        trimmed.digest.endDate = start.addingTimeInterval(2700)
        XCTAssertNil(trimmed.completed(by: measured).digest.averageHeartRate, "That was the whole match's")

        let cache = try JSONDecoder().decode(DigestCache.self, from: JSONEncoder().encode(DigestCache(entries: [id: scored])))
        XCTAssertTrue(cache.isCurrent(id, record: nil, fields: [], isReadable: false))
        XCTAssertFalse(cache.isCurrent(id, record: nil, fields: []), "Computed again once Health shares it")

        let emptied = entry(digest(), isIncomplete: false)
        XCTAssertNil(emptied.completed(by: measured).digest.distanceMeters, "A complete one stands, whatever it says")
    }

    func testCacheEntryGoesStaleWithItsRecordOrItsField() throws {
        var record = MatchRecord(id: UUID(), startDate: start, endDate: start.addingTimeInterval(5400), fieldID: nil, events: [], teamCode: nil)
        let digest = MatchDigest(id: record.id, startDate: start, endDate: start, format: .match)
        var cache = DigestCache()
        cache.entries[record.id] = .init(digest: digest, record: record, center: rectangle.center, fields: [field])
        cache = try JSONDecoder().decode(DigestCache.self, from: JSONEncoder().encode(cache))
        XCTAssertTrue(cache.isCurrent(record.id, record: record, fields: [field]))

        var far = field
        far.rectangle = makeOrientedRectangle(center: Coordinate2D(latitude: 41, longitude: -83), lengthMeters: 100,
                                              widthMeters: 60, headingDegrees: 0)
        far.id = UUID()
        XCTAssertTrue(cache.isCurrent(record.id, record: record, fields: [field, far]))
        var widened = field
        widened.rectangle.widthMeters += 5
        XCTAssertFalse(cache.isCurrent(record.id, record: record, fields: [widened]))

        record.notes = "Wet"
        XCTAssertTrue(cache.isCurrent(record.id, record: record, fields: [field]))
        record.trimmedEnd = start.addingTimeInterval(4000)
        XCTAssertFalse(cache.isCurrent(record.id, record: record, fields: [field]))
        XCTAssertFalse(cache.isCurrent(record.id, record: nil, fields: [field]))

        var outdated = cache
        outdated.entries[record.id]?.digest.version = 0
        XCTAssertFalse(outdated.isCurrent(record.id, record: nil, fields: [field]))
    }

    /// The app can close after an edit is saved and before its digest is.
    func testADigestFromBeforeAnEditTakesTheResultFromTheRecord() {
        var record = MatchRecord(id: UUID(), startDate: start, endDate: start.addingTimeInterval(5400), fieldID: nil, events: [], teamCode: nil)
        var digest = MatchDigest(id: record.id, startDate: start, endDate: start.addingTimeInterval(5400), format: .match)
        digest.distanceMeters = 7200
        let entry = DigestCache.Entry(digest: digest, record: record, center: nil, fields: [])

        record.finalScore = FinalScore(us: 7, them: 0, mine: 2)
        record.opponent = "Rovers"
        let updated = entry.digest(with: record)
        XCTAssertEqual([updated.goalsUs, updated.goalsThem, updated.myGoals], [7, 0, 2])
        XCTAssertEqual(updated.opponent, "Rovers")
        XCTAssertEqual(updated.distanceMeters, 7200, "What was measured stays")

        let scored = DigestCache.Entry(digest: updated, record: record, center: nil, fields: [])
        record.keepsScore = false
        XCTAssertNil(scored.digest(with: record).result, "A score taken away goes too")
    }

    func testADigestOfTheRecordAsItIsStaysAsStored() {
        var record = MatchRecord(id: UUID(), startDate: start, endDate: start.addingTimeInterval(5400), fieldID: nil, events: [], teamCode: nil)
        record.finalScore = FinalScore(us: 1, them: 1)
        var digest = MatchDigest(id: record.id, startDate: start, endDate: start.addingTimeInterval(5400), format: .match)
        (digest.goalsUs, digest.goalsThem) = (4, 2)
        XCTAssertEqual(DigestCache.Entry(digest: digest, record: record, center: nil, fields: []).digest(with: record), digest)
    }

    func testADigestFromBeforeTheWatchsHeartRateWasReadIsComputedAgain() throws {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        var record = MatchRecord(id: UUID(), startDate: start, endDate: start.addingTimeInterval(3600), fieldID: nil, events: [], teamCode: nil)
        let digest = MatchDigest(id: record.id, interval: DateInterval(start: start, duration: 3600), format: .match, record: record, analytics: nil)
        func isCurrent(stamp: String? = nil) -> Bool {
            var entry = DigestCache.Entry(digest: digest, record: record, center: nil, fields: [])
            if let stamp { entry.recordStamp = stamp }
            return DigestCache(entries: [record.id: entry]).isCurrent(record.id, record: record, fields: [])
        }
        let earlier = record.digestStamp
        XCTAssertTrue(earlier.hasPrefix("0-"), "without a copy the stamp is what it always was")
        record.recoveredHeartRates = [HeartRateSample(date: start, bpm: 140)]
        XCTAssertTrue(record.digestStamp.hasPrefix("0h1-"))
        XCTAssertFalse(isCurrent(stamp: earlier))
        XCTAssertTrue(isCurrent())
    }

    func testOneBadCacheEntryDoesNotCostTheRest() throws {
        let digest = MatchDigest(id: UUID(), startDate: start, endDate: start, format: .match)
        let data = try JSONEncoder().encode(DigestCache(entries: [digest.id: .init(digest: digest, record: nil, center: nil, fields: [])]))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object[UUID().uuidString] = ["digest": "nonsense"]
        let decoded = try JSONDecoder().decode(DigestCache.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(Array(decoded.entries.keys), [digest.id])
    }

    // MARK: - Season

    private func digest(daysAgo: Double, effort: Double, minutes: Double = 90) -> MatchDigest {
        let date = start.addingTimeInterval(-daysAgo * 86_400)
        var digest = MatchDigest(id: UUID(), startDate: date, endDate: date.addingTimeInterval(minutes * 60), format: .match)
        digest.effort = effort
        return digest
    }

    func testLoadRatioComparesAWeekWithTheUsualWeek() throws {
        let weekly = [1, 8, 15, 22, 29].map { digest(daysAgo: $0, effort: 50) }
        XCTAssertEqual(try XCTUnwrap(SeasonSummary(weekly).loadRatio(asOf: start)), 1, accuracy: 0.001)
        let heavy = weekly + [digest(daysAgo: 2, effort: 50)]
        XCTAssertEqual(try XCTUnwrap(SeasonSummary(heavy).loadRatio(asOf: start)), 1.6, accuracy: 0.001)
    }

    func testLoadRatioNeedsAMonthToCompareWith() {
        XCTAssertNil(SeasonSummary([1, 3, 5, 9].map { digest(daysAgo: $0, effort: 50) }).loadRatio(asOf: start))
        XCTAssertNil(SeasonSummary([1, 8, 40].map { digest(daysAgo: $0, effort: 50) }).loadRatio(asOf: start))
    }

    func testAverageEffortIsWindowedAndExcludes() {
        let mine = digest(daysAgo: 1, effort: 90)
        let season = SeasonSummary([mine, digest(daysAgo: 10, effort: 40), digest(daysAgo: 20, effort: 60), digest(daysAgo: 40, effort: 0)])
        XCTAssertEqual(season.averageEffort(days: 28, asOf: start, excluding: mine.id), 50)
    }
}
