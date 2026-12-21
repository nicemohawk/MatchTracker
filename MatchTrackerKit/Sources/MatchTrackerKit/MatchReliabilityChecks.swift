import Foundation

/// Whether a stream of timestamped readings (GPS fixes, heart rate) covers a match.
public enum MatchReliabilityChecks {
    /// The longest silence a match can have in a reading and still count as covered.
    public static let longestAcceptableGap: TimeInterval = 120

    /// True when no two neighbouring readings, nor the start and the first reading, nor the last
    /// reading and the end, are further apart than `longestAcceptableGap`. No readings at all is a gap.
    public static func covers(_ dates: [Date], from start: Date, to end: Date,
                              longestGap: TimeInterval = longestAcceptableGap) -> Bool {
        guard end > start else { return !dates.isEmpty }
        let inside = dates.filter { $0 >= start && $0 <= end }.sorted()
        guard !inside.isEmpty else { return false }
        let edges = [start] + inside + [end]
        return zip(edges, edges.dropFirst()).allSatisfy { $1.timeIntervalSince($0) <= longestGap }
    }

    /// GPS only counts outdoors. Indoors there is none to be missing, so it is complete.
    public static func gpsComplete(fixTimes: [Date], isOutdoor: Bool, from start: Date, to end: Date) -> Bool {
        !isOutdoor || covers(fixTimes, from: start, to: end)
    }
}
