import Foundation

/// What a match had collected by one moment, beyond the events and the route that are already
/// written as they happen. Only the heart rate readings since the last checkpoint are in it; the
/// energy and the motion trace are the totals so far.
public struct MatchCheckpoint: Codable, Equatable, Sendable {
    public var date: Date
    public var heartRates: [HeartRateSample]
    public var activeEnergyKilocalories: Double?
    public var motion: MotionTrace?

    public init(date: Date, heartRates: [HeartRateSample], activeEnergyKilocalories: Double?, motion: MotionTrace?) {
        self.date = date
        self.heartRates = heartRates
        self.activeEnergyKilocalories = activeEnergyKilocalories
        self.motion = motion
    }
}

/// Everything the checkpoints on disk add up to.
public struct RecoveredCheckpoints: Equatable, Sendable {
    public var heartRates: [HeartRateSample] = []
    public var activeEnergyKilocalories: Double?
    public var motion: MotionTrace?
    public var lastCheckpoint: Date?

    public var isEmpty: Bool { lastCheckpoint == nil }
}

extension HeartRateSample: Equatable {
    public static func == (left: HeartRateSample, right: HeartRateSample) -> Bool {
        left.date == right.date && left.bpm == right.bpm
    }
}

/// Append-only, per-match log of checkpoints, like `RouteJournal` is for the route.
///
/// HealthKit keeps the heart rate, the energy and the workout, but only while its session lives.
/// After a power loss or a crash it may not, and the match is rebuilt from disk: this is what that
/// has to go on. One JSON object per line, so a killed process costs at most the line it was
/// writing. Callers serialize access.
public final class MatchCheckpointJournal: @unchecked Sendable {
    /// How often a match writes one.
    public static let interval: TimeInterval = 120

    private let url: URL
    private var handle: FileHandle?
    private var lastWrittenReading: Date?

    public init(directory: URL, matchID: UUID) {
        url = Self.url(directory: directory, matchID: matchID)
    }

    private static func url(directory: URL, matchID: UUID) -> URL {
        directory.appendingPathComponent("checkpoints-\(matchID.uuidString).jsonl")
    }

    /// Writes what the match has collected, leaving out the readings an earlier checkpoint holds.
    public func checkpoint(heartRates: [HeartRateSample], activeEnergyKilocalories: Double?,
                           motion: MotionTrace?, at date: Date = Date()) throws {
        // After a relaunch this is a new journal: find out where the old one stopped.
        if lastWrittenReading == nil { lastWrittenReading = load().heartRates.last?.date }
        let cutoff = lastWrittenReading ?? .distantPast
        let fresh = heartRates.filter { $0.date > cutoff }
        var data = try JSONEncoder().encode(MatchCheckpoint(date: date, heartRates: fresh,
                                                            activeEnergyKilocalories: activeEnergyKilocalories,
                                                            motion: motion))
        data.append(0x0A)
        try openHandle().write(contentsOf: data)
        if let newest = fresh.last?.date { lastWrittenReading = newest }
    }

    /// The match as far as its intact checkpoints go. A torn line is skipped, not fatal.
    public func load() -> RecoveredCheckpoints {
        guard let data = try? Data(contentsOf: url) else { return RecoveredCheckpoints() }
        let decoder = JSONDecoder()
        var recovered = RecoveredCheckpoints()
        for line in data.split(separator: 0x0A) {
            guard let checkpoint = try? decoder.decode(MatchCheckpoint.self, from: line) else { continue }
            recovered.heartRates += checkpoint.heartRates
            recovered.activeEnergyKilocalories = checkpoint.activeEnergyKilocalories ?? recovered.activeEnergyKilocalories
            recovered.motion = checkpoint.motion ?? recovered.motion
            recovered.lastCheckpoint = checkpoint.date
        }
        return recovered
    }

    public func remove() {
        try? handle?.close()
        handle = nil
        try? FileManager.default.removeItem(at: url)
    }

    /// For a match no journal is held for any more.
    public static func remove(directory: URL, matchID: UUID) {
        try? FileManager.default.removeItem(at: url(directory: directory, matchID: matchID))
    }

    private func openHandle() throws -> FileHandle {
        if let handle { return handle }
        if !FileManager.default.fileExists(atPath: url.path) { try Data().write(to: url) }
        let opened = try FileHandle(forUpdating: url)
        let end = try opened.seekToEnd()
        // A process killed mid-write leaves a torn last line; end it so the next checkpoint isn't glued on.
        if end > 0 {
            try opened.seek(toOffset: end - 1)
            let lastByte = try opened.read(upToCount: 1)
            try opened.seekToEnd()
            if lastByte != Data([0x0A]) { try opened.write(contentsOf: Data([0x0A])) }
        }
        handle = opened
        return opened
    }
}
