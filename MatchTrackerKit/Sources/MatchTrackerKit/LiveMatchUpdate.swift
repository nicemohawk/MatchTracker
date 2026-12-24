import Foundation

// MARK: - Live streaming (watch -> phone during a match)

/// One delta of live match state streamed from the watch to the phone (via
/// `WCSession.sendMessage` with `transferUserInfo` fallback, key `"liveUpdate"`), roughly every
/// five seconds while the phone is reachable.
///
/// The wire keys match the backend `POST /devices/{id}/live` contract (see
/// `docs/BACKEND_UPGRADE_PROMPT_V2.md` §1): `elapsed_s`, `heart_rate`, `distance_m`,
/// `current_speed`, `on_pitch`, `us_goals`, `them_goals`. `latestPoints` / `newEvents` exist ONLY
/// for the watch -> phone link (so the phone can extend its track and event list live); the phone
/// strips them before relaying to the backend (see `APIClient.postLive`).
public struct LiveMatchUpdate: Codable, Sendable {
    /// Which match this belongs to (watch -> phone only). Nil from watches that predate it.
    public var matchID: UUID?
    /// The match's kickoff, and the team the watch believed in then, empty for nobody (watch -> phone only).
    /// Nil from watches that predate them.
    public var matchStart: Date?
    public var teamCode: String?
    /// Always higher than the one before in the same match (see `LiveSequence`): what isn't is taken for old news.
    public var sequence: Int
    public var timestamp: Date
    public var elapsed: TimeInterval
    public var heartRate: Double?
    public var distanceMeters: Double
    public var currentSpeed: Double?
    public var onPitch: Bool
    /// Small delta batch of new track points since the last update (watch -> phone only, <= ~10).
    public var latestPoints: [TrackPoint]
    /// Events logged since the last update (watch -> phone only).
    public var newEvents: [MatchEvent]
    /// Current scoreline, stored as two optional Ints (`us_goals` / `them_goals`); both nil until
    /// the wearer records a goal.
    public var usGoals: Int?
    public var themGoals: Int?
    /// Events sent before and undone since (watch -> phone only).
    public var removedEventIDs: [UUID]?

    public init(matchID: UUID? = nil, matchStart: Date? = nil, teamCode: String? = nil, sequence: Int, timestamp: Date, elapsed: TimeInterval, heartRate: Double? = nil,
                distanceMeters: Double, currentSpeed: Double? = nil, onPitch: Bool,
                latestPoints: [TrackPoint] = [], newEvents: [MatchEvent] = [],
                usGoals: Int? = nil, themGoals: Int? = nil, removedEventIDs: [UUID]? = nil) {
        self.removedEventIDs = removedEventIDs
        self.matchID = matchID
        self.matchStart = matchStart
        self.teamCode = teamCode
        self.sequence = sequence
        self.timestamp = timestamp
        self.elapsed = elapsed
        self.heartRate = heartRate
        self.distanceMeters = distanceMeters
        self.currentSpeed = currentSpeed
        self.onPitch = onPitch
        self.latestPoints = latestPoints
        self.newEvents = newEvents
        self.usGoals = usGoals
        self.themGoals = themGoals
    }

    private enum CodingKeys: String, CodingKey {
        case matchID = "match_id"
        case matchStart = "match_start"
        case teamCode = "team_code"
        case sequence
        case timestamp
        case elapsed = "elapsed_s"
        case heartRate = "heart_rate"
        case distanceMeters = "distance_m"
        case currentSpeed = "current_speed"
        case onPitch = "on_pitch"
        case latestPoints = "latest_points"
        case newEvents = "new_events"
        case usGoals = "us_goals"
        case themGoals = "them_goals"
        case removedEventIDs = "removed_event_ids"
    }
}

public extension LiveMatchUpdate {
    /// Whether this opens another match than `previous`. Watches that don't send a match id give
    /// themselves away by counting from the start again.
    func startsNewMatch(after previous: LiveMatchUpdate) -> Bool {
        guard timestamp > previous.timestamp else { return false }
        if let matchID, let previousID = previous.matchID { return matchID != previousID }
        return sequence <= previous.sequence && elapsed < previous.elapsed
    }

    /// Whether this is newer news of the same match.
    func follows(_ previous: LiveMatchUpdate) -> Bool {
        if let matchID, let previousID = previous.matchID, matchID != previousID { return false }
        return sequence > previous.sequence
    }
}

/// Numbers live updates. It counts on from one match and one launch to the next: starting over in a match picked up
/// after a restart would make all its updates old news, to the phone and to the team.
public struct LiveSequence {
    private let defaults: UserDefaults
    private static let key = "liveSequence"

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    /// The seconds since 2001, unless that isn't higher: updates go out more slowly than that, so it is right without the
    /// stored number too, and the stored number is right when the clock was set back.
    public func next(now: Date = Date()) -> Int {
        let number = max(defaults.integer(forKey: Self.key) + 1, Int(now.timeIntervalSinceReferenceDate))
        defaults.set(number, forKey: Self.key)
        return number
    }
}

/// Counts sprints as points arrive, by the same rule as `RunDetector`: an effort of two seconds
/// that holds sprint speed for about one. An effort counts once.
public struct LiveSprintCounter: Sendable {
    public private(set) var count = 0
    private var last: TrackPoint?
    private var effortStart: Date?
    private var hasHeldSprint = false
    private var isCounted = false

    public init() {}

    public mutating func add(_ point: TrackPoint) {
        // Redelivered points were counted the first time.
        guard last.map({ point.timestamp > $0.timestamp }) ?? true else { return }
        defer { last = point }
        let speed = point.speedMetersPerSecond
        let follows = last.map { point.timestamp.timeIntervalSince($0.timestamp) <= 2.5 } ?? false
        guard (SpeedThresholds.running * 0.8...SpeedThresholds.plausibleMaximum).contains(speed), follows || last == nil else {
            (effortStart, hasHeldSprint, isCounted) = (nil, false, false)
            return
        }
        let start = effortStart ?? point.timestamp
        if effortStart != nil, let last, min(speed, last.speedMetersPerSecond) >= SpeedThresholds.sprinting {
            hasHeldSprint = true
        }
        effortStart = start
        if hasHeldSprint, !isCounted, point.timestamp.timeIntervalSince(start) >= 2 {
            isCounted = true
            count += 1
        }
    }
}
