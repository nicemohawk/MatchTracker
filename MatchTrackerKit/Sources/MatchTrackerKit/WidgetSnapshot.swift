import Foundation

/// What the iPhone's widgets, Siri answers and Spotlight know: a small file the app writes to the
/// app group, so none of them needs HealthKit or a route.
public struct WidgetSnapshot: Codable, Sendable {
    public struct Season: Codable, Equatable, Sendable {
        public var title: String
        public var matchCount: Int
        public var won: Int
        public var drawn: Int
        public var lost: Int
        public var goals: Int
        public var assists: Int
        public var distanceMeters: Double
        public var secondsOnPitch: TimeInterval
        /// The last five results, oldest first.
        public var form: [MatchDigest.Result]

        public var hasResults: Bool { won + drawn + lost > 0 }
    }

    /// The region's convention, or the override chosen in the app, which an extension can't see.
    public var units: UnitSystem
    public var lastMatch: MatchDigest?
    /// The one sentence about the last match.
    public var headline: String?
    /// Where the last match was played on the pitch, coarse enough for a thumbnail.
    public var heat: HeatmapGrid?
    public var season: Season?
    /// Newest first: what Siri and Spotlight can open.
    public var recent: [MatchDigest]

    public static let recentLimit = 100

    public static func make(from digests: [MatchDigest],
                            units: UnitSystem = .current, now: Date = Date(),
                            calendar: Calendar = .current) -> WidgetSnapshot {
        let newestFirst = digests.sorted { $0.startDate > $1.startDate }.map { digest in
            // Nothing on these surfaces shows it, so it doesn't leave the app.
            var digest = digest
            digest.averageHeartRate = nil
            return digest
        }
        return WidgetSnapshot(
            units: units,
            lastMatch: newestFirst.first,
            headline: newestFirst.first.flatMap { MatchHeadline.make(for: $0, among: newestFirst, units: units) },
            heat: newestFirst.first?.heat.flatMap(PortraitHeat.onItsSide),
            season: season(from: newestFirst, now: now, calendar: calendar),
            recent: Array(newestFirst.prefix(recentLimit)))
    }

    /// This season, or between seasons the last one played.
    private static func season(from digests: [MatchDigest], now: Date, calendar: Calendar) -> Season? {
        func term(_ date: Date) -> SeasonSummary.Term { SeasonSummary.Term(containing: date, calendar: calendar) }
        guard let latest = digests.map({ term($0.startDate) }).max() else { return nil }
        let current = term(now)
        let shown = digests.contains { term($0.startDate) == current } ? current : latest
        let summary = SeasonSummary(digests.filter { term($0.startDate) == shown })
        return Season(title: shown.title, matchCount: summary.matches.count,
                      won: summary.won, drawn: summary.drawn, lost: summary.lost,
                      goals: summary.goals, assists: summary.assists,
                      distanceMeters: summary.distanceMeters, secondsOnPitch: summary.secondsOnPitch,
                      form: Array(summary.matches.compactMap(\.result).suffix(5)))
    }

    // MARK: Storage

    public static func fileURL(in containerURL: URL) -> URL {
        containerURL.appendingPathComponent("widget-snapshot.json")
    }

    public static func load(from containerURL: URL) -> WidgetSnapshot? {
        guard let data = try? Data(contentsOf: fileURL(in: containerURL)) else { return nil }
        return try? MatchTrackerJSON.decoder().decode(WidgetSnapshot.self, from: data)
    }

    /// Returns whether anything changed, so widgets are only reloaded when there's something new.
    @discardableResult
    public func save(to containerURL: URL) throws -> Bool {
        let encoder = MatchTrackerJSON.encoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(self)
        let url = Self.fileURL(in: containerURL)
        guard data != (try? Data(contentsOf: url)) else { return false }
        try data.write(to: url, options: .atomic)
        return true
    }
}

// MARK: - Words

extension WidgetSnapshot {
    /// What Siri says about the last match.
    public var spokenLastMatch: String {
        guard let match = lastMatch else { return String(localized: "You haven't recorded a match yet.", bundle: .module) }
        var sentences = [match.spokenSummary]
        let minutes = Int((match.secondsOnPitch / 60).rounded())
        if let distance = match.distanceMeters, distance > 0 {
            sentences.append(String(localized: "You covered \(units.roughDistance(distance).spoken) in \(minutes) minutes.", bundle: .module))
        } else {
            sentences.append(String(localized: "You were on the pitch for \(minutes) minutes.", bundle: .module))
        }
        if let headline { sentences.append(headline) }
        return sentences.joined(separator: " ")
    }

    /// What Siri says about the season.
    public var spokenSeason: String {
        guard let season else { return String(localized: "You haven't recorded a match yet.", bundle: .module) }
        let played = String(localized: "\(season.matchCount) matches", bundle: .module)
        var sentences: [String] = []
        if season.hasResults {
            sentences.append(String(localized: "\(season.title): \(season.won) won, \(season.drawn) drawn, \(season.lost) lost.", bundle: .module))
            // A match nobody kept score in is played, but it isn't in the record.
            if season.won + season.drawn + season.lost < season.matchCount {
                sentences.append(String(localized: "\(played) in all.", bundle: .module))
            }
        } else {
            sentences.append(String(localized: "\(season.title): \(played).", bundle: .module))
        }
        if season.distanceMeters > 0 {
            sentences.append(String(localized: "You've covered \(units.totalDistance(season.distanceMeters).spoken).", bundle: .module))
        }
        if season.goals > 0 {
            sentences.append(String(localized: "You've scored \(season.goals) goals.", bundle: .module))
        }
        return sentences.joined(separator: " ")
    }
}

extension MatchDigest.Result {
    public var title: String {
        switch self {
        case .won: return String(localized: "Won", bundle: .module)
        case .drawn: return String(localized: "Drew", bundle: .module, comment: "Result of a match: a tie")
        case .lost: return String(localized: "Lost", bundle: .module)
        }
    }

    public var letter: String {
        switch self {
        case .won: return "W"
        case .drawn: return "D"
        case .lost: return "L"
        }
    }
}

extension MatchDigest {
    public var score: String? {
        guard let goalsUs, let goalsThem else { return nil }
        return "\(goalsUs)–\(goalsThem)"
    }

    /// What to call the match when there's only room for one line: who, else where, else what.
    public var title: String {
        if let opponent { return String(localized: "vs \(opponent)", bundle: .module) }
        if let fieldName { return fieldName }
        switch format {
        case .match: return String(localized: "Match", bundle: .module)
        case .smallSided: return String(localized: "Pickup", bundle: .module, comment: "A casual match without formal sides, like a pickup game")
        case .indoor: return String(localized: "Indoor", bundle: .module, comment: "A match played on an indoor court or dome")
        }
    }

    /// "You won 3 to 1 against Rovers on Saturday, October 3."
    public var spokenSummary: String {
        let versus = opponent.map { String(localized: " against \($0)", bundle: .module) } ?? ""
        let day = startDate.formatted(.dateTime.weekday(.wide).month(.wide).day())
        guard let goalsUs, let goalsThem, let result else { return String(localized: "You played\(versus) on \(day).", bundle: .module) }
        switch result {
        case .won: return String(localized: "You won \(goalsUs) to \(goalsThem)\(versus) on \(day).", bundle: .module)
        case .lost: return String(localized: "You lost \(goalsThem) to \(goalsUs)\(versus) on \(day).", bundle: .module)
        case .drawn: return String(localized: "You drew \(goalsUs) all\(versus) on \(day).", bundle: .module)
        }
    }
}

extension HeatmapGrid {
    /// A grid no finer than this, normalized again and rounded so it stays a few kilobytes of JSON.
    func reduced(columns targetColumns: Int, rows targetRows: Int) -> HeatmapGrid {
        guard columns > 0, rows > 0 else { return self }
        let newColumns = min(columns, targetColumns), newRows = min(rows, targetRows)
        var sums = [Double](repeating: 0, count: newColumns * newRows)
        for row in 0..<rows {
            for column in 0..<columns {
                sums[(row * newRows / rows) * newColumns + column * newColumns / columns] += self[column, row]
            }
        }
        let peak = sums.max() ?? 0
        let cells = peak > 0 ? sums.map { ($0 / peak * 100).rounded() / 100 } : sums
        return HeatmapGrid(columns: newColumns, rows: newRows, cells: cells)
    }
}
