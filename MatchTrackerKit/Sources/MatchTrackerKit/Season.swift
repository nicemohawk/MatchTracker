import Foundation

// MARK: - Match digest

/// Everything a list, a season or a comparison needs to know about one match, small enough to
/// persist for every match ever played. Computed once from the full analysis; nothing that reads
/// it has to open a route.
public struct MatchDigest: Codable, Identifiable, Equatable, Sendable {
    /// Bump when a definition changes, so stale digests are recomputed rather than compared.
    public static let currentVersion = 8

    public var version: Int
    public var id: UUID
    public var startDate: Date
    public var endDate: Date
    public var format: MatchFormat
    public var fieldID: UUID?
    public var fieldName: String?
    public var opponent: String?

    /// Nil when no score was logged — not the same as 0–0.
    public var goalsUs: Int?
    public var goalsThem: Int?
    public var myGoals: Int
    public var myAssists: Int

    public var distanceMeters: Double?
    public var secondsOnPitch: TimeInterval
    public var effort: Double?
    public var topSpeedMetersPerSecond: Double?
    public var sprintCount: Int?
    /// Sprints are runs too. Nil without a route.
    public var runCount: Int?
    public var averageHeartRate: Double?
    public var hasRoute: Bool
    /// Where the match was played, as a portrait `PortraitHeat` thumbnail. Nil without a route.
    public var heat: [Float]?
    /// Whether the top of `heat` is known to be the attacking end.
    public var heatIsDirected: Bool?
    /// `Stints`, for a match without a route. Nil when the heart rate couldn't tell.
    /// How the games went, when the session held several.
    public var games: GameTally?
    public var strip: [Float]?
    public var stintCount: Int?
    public var longestStintSeconds: TimeInterval?
    public var recoveryBPM: Double?

    public init(id: UUID, startDate: Date, endDate: Date, format: MatchFormat) {
        version = Self.currentVersion
        self.id = id
        self.startDate = startDate
        self.endDate = endDate
        self.format = format
        myGoals = 0
        myAssists = 0
        secondsOnPitch = endDate.timeIntervalSince(startDate)
        hasRoute = false
    }

    /// Whether `fuller` followed a route or knew a distance that this had to do without.
    public func isMissingRoute(of fuller: MatchDigest) -> Bool {
        (fuller.hasRoute && !hasRoute) || (fuller.distanceMeters != nil && distanceMeters == nil)
    }

    /// This digest with what couldn't be measured this time taken from an earlier one of the same match.
    func filledIn(from earlier: MatchDigest) -> MatchDigest {
        if isMissingRoute(of: earlier) {
            // The earlier numbers go together, minutes and all; only what the player wrote down is newer.
            var digest = earlier
            digest.version = version
            digest.opponent = opponent
            digest.goalsUs = goalsUs
            digest.goalsThem = goalsThem
            digest.myGoals = myGoals
            digest.myAssists = myAssists
            digest.games = games
            if let fieldID, fieldID != earlier.fieldID { (digest.fieldID, digest.fieldName) = (fieldID, fieldName) }
            return digest
        }
        // Another stretch of the match has another heart rate. Dates come back from disk in whole seconds.
        guard averageHeartRate == nil, earlier.averageHeartRate != nil,
              abs(startDate.timeIntervalSince(earlier.startDate)) < 1,
              abs(endDate.timeIntervalSince(earlier.endDate)) < 1 else { return self }
        var digest = self
        digest.averageHeartRate = earlier.averageHeartRate
        digest.effort = earlier.effort
        if !hasRoute {
            digest.secondsOnPitch = earlier.secondsOnPitch
            digest.strip = earlier.strip
            digest.stintCount = earlier.stintCount
            digest.longestStintSeconds = earlier.longestStintSeconds
            digest.recoveryBPM = earlier.recoveryBPM
        }
        return digest
    }

    public enum Result: String, Codable, Sendable { case won, drawn, lost }

    /// More won than lost, over several games.
    public var result: Result? {
        if let games { return games.won > games.lost ? .won : games.won < games.lost ? .lost : .drawn }
        guard let goalsUs, let goalsThem else { return nil }
        return goalsUs > goalsThem ? .won : goalsUs < goalsThem ? .lost : .drawn
    }

    /// How many runs this match would usually have held, by how often the player ran in the last few
    /// of its kind. Nil with too few to say.
    public func usualRuns(among history: [MatchDigest]) -> Double? {
        let rates = history
            .filter { $0.id != id && $0.startDate < startDate && $0.format == format && $0.secondsOnPitch > 600 }
            .sorted { $0.startDate > $1.startDate }
            .compactMap { digest in digest.runCount.map { Double($0) / digest.secondsOnPitch } }
            .prefix(8)
        guard rates.count >= 3 else { return nil }
        return rates.reduce(0, +) / Double(rates.count) * secondsOnPitch
    }

    public var distancePerHour: Double? {
        guard let distanceMeters, secondsOnPitch > 600 else { return nil }
        // Minutes played indoors are only known for matches with a close heart rate; the booking is
        // the same length either way.
        let seconds = format == .indoor ? endDate.timeIntervalSince(startDate) : secondsOnPitch
        return distanceMeters / seconds * 3600
    }
}

// MARK: - Personal bests

public enum PersonalBest: String, CaseIterable, Codable, Sendable {
    case topSpeed, distance, sprints, goals, longestMatch, recovery

    public func value(in digest: MatchDigest) -> Double? {
        switch self {
        case .topSpeed: return digest.topSpeedMetersPerSecond
        case .distance: return digest.distanceMeters
        case .sprints: return digest.sprintCount.map(Double.init)
        case .goals: return digest.myGoals > 0 ? Double(digest.myGoals) : nil
        // Forgotten matches run for hours; nobody's longest match is one of those.
        // Nor one where rests couldn't be told from play.
        case .longestMatch:
            guard digest.secondsOnPitch < 3 * 3600, digest.format != .indoor || digest.stintCount != nil else { return nil }
            return digest.secondsOnPitch
        case .recovery: return digest.recoveryBPM
        }
    }
}

// MARK: - Season

/// A run of matches summarized: record, totals, bests and how the recent ones compare.
public struct SeasonSummary: Equatable, Sendable {
    public let matches: [MatchDigest]   // oldest first

    public init(_ digests: [MatchDigest]) {
        matches = digests.sorted { $0.startDate < $1.startDate }
    }

    /// Every game counts, whether it had a night to itself or not.
    public var won: Int { matches.reduce(0) { $0 + ($1.games?.won ?? ($1.result == .won ? 1 : 0)) } }
    public var drawn: Int { matches.reduce(0) { $0 + ($1.games?.drawn ?? ($1.result == .drawn ? 1 : 0)) } }
    public var lost: Int { matches.reduce(0) { $0 + ($1.games?.lost ?? ($1.result == .lost ? 1 : 0)) } }
    public var hasResults: Bool { won + drawn + lost > 0 }

    public var distanceMeters: Double { matches.compactMap(\.distanceMeters).reduce(0, +) }
    public var secondsOnPitch: TimeInterval { matches.map(\.secondsOnPitch).reduce(0, +) }
    public var goals: Int { matches.map(\.myGoals).reduce(0, +) }
    public var assists: Int { matches.map(\.myAssists).reduce(0, +) }

    /// The match holding a best, if at least two matches compete for it.
    public func holder(of best: PersonalBest) -> (digest: MatchDigest, value: Double)? {
        let contenders = matches.compactMap { digest in best.value(in: digest).map { (digest, $0) } }
        guard contenders.count >= 2 else { return nil }
        // The earliest wins a tie: equalling a best isn't beating it.
        return contenders.reduce(contenders[0]) { $1.1 > $0.1 ? $1 : $0 }
    }

    /// Bests set by this match against everything before it.
    public func bestsSet(by id: UUID) -> [PersonalBest] {
        guard let index = matches.firstIndex(where: { $0.id == id }), index >= 2 else { return [] }
        let earlier = matches[..<index]
        return PersonalBest.allCases.filter { best in
            guard let value = best.value(in: matches[index]),
                  let previous = earlier.compactMap({ best.value(in: $0) }).max() else { return false }
            return value > previous
        }
    }

    /// Where these matches were played, together. Only the ones whose direction is known: averaged
    /// in upside down, a match would cancel another out.
    public var heat: [Float]? {
        PortraitHeat.average(matches.filter { $0.heatIsDirected == true }.compactMap(\.heat))
    }

    /// Mean effort over the `days` up to a date.
    public func averageEffort(days: Int, asOf date: Date, excluding id: UUID? = nil) -> Double? {
        let efforts = played(days: days, asOf: date).filter { $0.id != id }.compactMap(\.effort)
        return efforts.isEmpty ? nil : efforts.reduce(0, +) / Double(efforts.count)
    }

    /// The last week's load against the usual week's: effort times minutes, summed over 7 days,
    /// over the weekly mean of the last 28. Nil until there are four weeks and four matches to
    /// call usual; a ratio made of less says more about the gaps than about the player.
    public func loadRatio(asOf date: Date) -> Double? {
        guard let first = matches.first, date.timeIntervalSince(first.startDate) >= 28 * 86_400 else { return nil }
        func load(_ digests: [MatchDigest]) -> Double {
            digests.reduce(0) { $0 + ($1.effort ?? 0) * $1.secondsOnPitch / 60 }
        }
        let month = played(days: 28, asOf: date).filter { $0.effort != nil }
        guard month.count >= 4, load(month) > 0 else { return nil }
        return load(played(days: 7, asOf: date)) / (load(month) / 4)
    }

    private func played(days: Int, asOf date: Date) -> [MatchDigest] {
        matches.filter { $0.startDate <= date && date.timeIntervalSince($0.startDate) < Double(days) * 86_400 }
    }

    /// Seasons as most leagues run them: spring is January–June, fall July–December.
    public struct Term: Hashable, Comparable, Sendable {
        public let year: Int
        public let isFall: Bool

        public init(containing date: Date, calendar: Calendar = .current) {
            year = calendar.component(.year, from: date)
            isFall = calendar.component(.month, from: date) >= 7
        }

        public var title: String {
            isFall ? String(localized: "Fall \(String(year))", bundle: .module) : String(localized: "Spring \(String(year))", bundle: .module)
        }

        public static func < (lhs: Term, rhs: Term) -> Bool {
            (lhs.year, lhs.isFall ? 1 : 0) < (rhs.year, rhs.isFall ? 1 : 0)
        }
    }
}

// MARK: - The one sentence

/// Says the most interesting true thing about a match, in words a teammate would use.
/// Deterministic: the same match always reads the same.
public enum MatchHeadline {
    public static func make(for digest: MatchDigest, among history: [MatchDigest],
                            units: UnitSystem = .current) -> String? {
        let season = SeasonSummary(history.filter { $0.id != digest.id && $0.startDate < digest.startDate } + [digest])
        let bests = season.bestsSet(by: digest.id)
        if bests.contains(.topSpeed), let speed = digest.topSpeedMetersPerSecond {
            return String(localized: "Your fastest yet: \(units.speed(speed).text).", bundle: .module)
        }
        if bests.contains(.distance), let distance = digest.distanceMeters {
            return String(localized: "The most ground you've covered in a match: \(units.distance(distance).text).", bundle: .module)
        }
        if let scoring = scoring(digest) { return scoring }
        if bests.contains(.recovery), let recovery = digest.recoveryBPM {
            return String(localized: "Your quickest recovery yet: \(Int(recovery)) beats in a minute.", bundle: .module)
        }
        if bests.contains(.sprints), let sprints = digest.sprintCount {
            return String(localized: "More sprints than any match before: \(sprints).", bundle: .module)
        }

        // Against the same kind of match, per hour played: a 60-minute indoor game and a
        // 90-minute match, or a half on the bench, aren't otherwise comparable.
        let peers = history
            .filter { $0.id != digest.id && $0.startDate < digest.startDate && $0.format == digest.format }
            .sorted { $0.startDate > $1.startDate }
            .prefix(8)
            .compactMap(\.distancePerHour)
        guard peers.count >= 3, let pace = digest.distancePerHour else { return nil }
        let usual = peers.reduce(0, +) / Double(peers.count)
        let seconds = digest.format == .indoor ? digest.endDate.timeIntervalSince(digest.startDate) : digest.secondsOnPitch
        let difference = (pace - usual) * seconds / 3600
        // As usual isn't news.
        guard abs(pace - usual) / usual >= 0.05 else { return nil }
        let amount = units.distance(abs(difference)).text
        return difference > 0 ? String(localized: "You covered \(amount) more than usual.", bundle: .module) : String(localized: "You covered \(amount) less than usual.", bundle: .module)
    }

    private static func scoring(_ digest: MatchDigest) -> String? {
        switch (digest.myGoals, digest.myAssists) {
        case (0, 0): return nil
        case (0, 1): return String(localized: "You set up a goal.", bundle: .module)
        case (0, let assists): return String(localized: "You set up \(assists) goals.", bundle: .module)
        case (3, _): return String(localized: "A hat-trick.", bundle: .module)
        case (1, 0): return String(localized: "You scored.", bundle: .module)
        case (2, 0): return String(localized: "You scored twice.", bundle: .module)
        case (let goals, 0): return String(localized: "You scored \(goals).", bundle: .module)
        case (1, 1): return String(localized: "You scored and set one up.", bundle: .module)
        case (let goals, let assists):
            return goals == 2 ? String(localized: "You scored twice and set up \(assists).", bundle: .module)
                : String(localized: "You scored \(goals) and set up \(assists).", bundle: .module)
        }
    }
}
