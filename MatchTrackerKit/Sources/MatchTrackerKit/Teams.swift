import Foundation

// MARK: - Teams, chat, formation (client side of the V2 backend endpoints)

/// Whether the captain has let this device in yet.
public enum MembershipStatus: String, Codable, Sendable {
    case active
    /// Asked to join a team that approves new players, and not decided yet. Nothing of the team is
    /// visible, and nothing is sent to it.
    case pending
    /// Only in the server's list: the captain turned the request down, and the wait (`retryAfter`) isn't over.
    case declined
    /// Only in the server's list: the request went unanswered for 14 days. Asking again makes a fresh one.
    case expired
}

/// A team the device belongs to. `SettingsStore` holds `[TeamMembership]`; a `MatchRecord`'s
/// `teamCode` picks which of these a match is uploaded against.
public struct TeamMembership: Codable, Hashable, Sendable, Identifiable {
    public var id: String { code }
    /// The server's `team_code`: the team's permanent key. Never shown to players.
    public var code: String
    /// The code the team currently advertises for joining and sharing (`join_code`). Nil until the server has said.
    public var joinCode: String?
    public var name: String?
    /// Minors-privacy option: render this member as initials ("B. L.") everywhere their name would
    /// otherwise appear. The backend enforces it server-side; this flag mirrors that preference.
    public var displayInitialsOnly: Bool
    /// Who the captain is, as far as this device knows: whoever started the team, or whoever the
    /// invite named. The server doesn't keep one.
    public var captainName: String?
    /// The owner of this device coaches the team. Only changes what they see.
    public var isCoach: Bool
    /// Matches from before this stay the player's own. Nil for teams joined before it was noted.
    public var joinedAt: Date?
    /// Teams joined before captains approved new players are all active.
    public var status: MembershipStatus
    /// Whether this device made the team. Recorded when a team is made or joined; nil for teams
    /// from before that was noted, where only the captain's name says.
    public var startedHere: Bool?
    /// Whether the server has ever answered as though it has this team. Nil counts as known.
    public var isKnownToServer: Bool?
    /// The reference of this phone's request to join, when the team has asked for one and has said what it is.
    public var requestMemberID: String?
    /// When a teammate has confirmed who this player is: the first moment anyone can act on that. Nil until then.
    public var requestEarliestActionAt: Date?
    /// The team's captain has said the request isn't theirs.
    public var requestObjected: Bool?

    public var isPending: Bool { status == .pending }

    /// A request under another member id is a new one, so what was known about the last one goes. Nil: no request.
    public mutating func startRequest(memberID: String?) {
        guard memberID == nil || memberID != requestMemberID else { return }
        requestMemberID = memberID
        requestEarliestActionAt = nil
        requestObjected = nil
    }

    public init(code: String, joinCode: String? = nil, name: String? = nil, displayInitialsOnly: Bool = false, captainName: String? = nil,
                isCoach: Bool = false, joinedAt: Date? = nil, status: MembershipStatus = .active, startedHere: Bool? = nil,
                isKnownToServer: Bool? = nil, requestMemberID: String? = nil,
                requestEarliestActionAt: Date? = nil, requestObjected: Bool? = nil) {
        self.code = code
        self.joinCode = joinCode
        self.isKnownToServer = isKnownToServer
        self.name = name
        self.displayInitialsOnly = displayInitialsOnly
        self.captainName = captainName
        self.isCoach = isCoach
        self.joinedAt = joinedAt
        self.status = status
        self.startedHere = startedHere
        self.requestMemberID = requestMemberID
        self.requestEarliestActionAt = requestEarliestActionAt
        self.requestObjected = requestObjected
    }

    private enum CodingKeys: String, CodingKey {
        case code
        case joinCode = "join_code"
        case isKnownToServer = "is_known_to_server"
        case name
        case displayInitialsOnly = "initials_only"
        case captainName = "captain_name"
        case isCoach = "is_coach"
        case joinedAt = "joined_at"
        case status
        case startedHere = "started_here"
        case requestMemberID = "request_member_id"
        case requestEarliestActionAt = "request_earliest_action_at"
        case requestObjected = "request_objected"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        code = try container.decode(String.self, forKey: .code)
        joinCode = try container.decodeIfPresent(String.self, forKey: .joinCode)
        isKnownToServer = try container.decodeIfPresent(Bool.self, forKey: .isKnownToServer)
        name = try container.decodeIfPresent(String.self, forKey: .name)
        displayInitialsOnly = try container.decodeIfPresent(Bool.self, forKey: .displayInitialsOnly) ?? false
        captainName = try container.decodeIfPresent(String.self, forKey: .captainName)
        isCoach = try container.decodeIfPresent(Bool.self, forKey: .isCoach) ?? false
        joinedAt = try container.decodeIfPresent(Date.self, forKey: .joinedAt)
        status = try container.decodeIfPresent(MembershipStatus.self, forKey: .status) ?? .active
        startedHere = try container.decodeIfPresent(Bool.self, forKey: .startedHere)
        requestMemberID = try container.decodeIfPresent(String.self, forKey: .requestMemberID)
        requestEarliestActionAt = try container.decodeIfPresent(Date.self, forKey: .requestEarliestActionAt)
        requestObjected = try container.decodeIfPresent(Bool.self, forKey: .requestObjected)
    }
}


extension TeamMembership {
    /// What to send to join this team, and to put in an invite: the join code, and the key alone only
    /// when nothing else is known.
    public var codeToShare: String { joinCode ?? code }

    /// Whether `typed` is this team's key or its join code, in either case.
    public func answers(to typed: String) -> Bool {
        let wanted = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        return [code, joinCode].contains { $0?.caseInsensitiveCompare(wanted) == .orderedSame }
    }

    /// The membership a typed code or link points at, whether it names the key or the join code.
    public static func matching(_ typed: String, in memberships: [TeamMembership]) -> TeamMembership? {
        memberships.first { $0.answers(to: typed) }
    }

    /// Two memberships of one team become one: nothing the player has is lost.
    public func merging(_ other: TeamMembership) -> TeamMembership {
        var merged = self
        merged.joinCode = other.joinCode ?? joinCode
        merged.name = [name, other.name].compactMap { $0 }.first { !$0.isEmpty } ?? name
        merged.captainName = captainName ?? other.captainName
        merged.displayInitialsOnly = displayInitialsOnly || other.displayInitialsOnly
        merged.isCoach = isCoach || other.isCoach
        merged.joinedAt = [joinedAt, other.joinedAt].compactMap { $0 }.min()
        merged.status = status == .active || other.status == .active ? .active : status
        merged.startedHere = (startedHere == true || other.startedHere == true) ? true : (startedHere ?? other.startedHere)
        merged.isKnownToServer = (isKnownToServer == true || other.isKnownToServer == true) ? true : (isKnownToServer ?? other.isKnownToServer)
        // These three belong to one request, so they come from the same side.
        let request = other.requestMemberID == nil ? self : other
        merged.requestMemberID = request.requestMemberID
        merged.requestEarliestActionAt = request.requestEarliestActionAt
        merged.requestObjected = request.requestObjected
        return merged
    }
}

// MARK: - Joining with a captain's approval

/// What asking to join a team came to, and the code the server knows the team by.
public struct JoinResult: Equatable, Sendable {
    public var outcome: JoinOutcome
    /// The team's canonical `team_code`: what to keep it under, whatever was typed to join it
    /// (another case, or a join code the team has since moved on from).
    public var teamCode: String
    /// The code the team advertises now, when the answer said.
    public var joinCode: String?
    /// The reference of the request, when the answer to a request that waits for the captain says what it is.
    public var memberID: String?

    public init(outcome: JoinOutcome, teamCode: String, joinCode: String? = nil, memberID: String? = nil) {
        self.outcome = outcome
        self.teamCode = teamCode
        self.joinCode = joinCode
        self.memberID = memberID
    }
}

public enum JoinOutcome: Equatable, Sendable {
    /// On the team (or already was).
    case joined
    /// The team approves new players: the captain has been asked, and nothing of the team shows until they say yes.
    case pending
}

/// Whether new players need the captain's say-so. Teams made before approvals existed stay `open`.
public enum JoinPolicy: String, Codable, Sendable {
    /// Ask me first: each new player waits for the captain.
    case approval
    /// Anyone with the code.
    case open
}

/// One row of `GET /devices/{id}/teams`: a team this device is on, or has asked to join.
public struct DeviceTeam: Decodable, Equatable, Sendable {
    public var teamCode: String
    /// Not on `declined` and `expired` rows: a refused device never learns a changed code.
    public var joinCode: String?
    /// Nil while pending: the server tells a waiting device nothing about the team, not even its name.
    public var teamName: String?
    public var status: MembershipStatus
    public var requestedAt: Date?
    /// Seconds until a `declined` request may be made again.
    public var retryAfter: TimeInterval?
    /// The reference of a waiting request, when the server says what it is.
    public var memberID: String?
    /// A waiting request: when a teammate has confirmed it, the first moment anyone can act on that. Nil until then, and after an objection.
    public var earliestActionAt: Date?
    /// A waiting request: the team's captain said it isn't theirs.
    public var objected: Bool?

    public init(teamCode: String, joinCode: String? = nil, teamName: String? = nil, status: MembershipStatus = .active,
                requestedAt: Date? = nil, retryAfter: TimeInterval? = nil, memberID: String? = nil,
                earliestActionAt: Date? = nil, objected: Bool? = nil) {
        self.teamCode = teamCode
        self.joinCode = joinCode
        self.teamName = teamName
        self.status = status
        self.requestedAt = requestedAt
        self.retryAfter = retryAfter
        self.memberID = memberID
        self.earliestActionAt = earliestActionAt
        self.objected = objected
    }

    private enum CodingKeys: String, CodingKey {
        case teamCode = "team_code"
        case joinCode = "join_code"
        case teamName = "team_name"
        case status
        case requestedAt = "requested_at"
        case retryAfter = "retry_after"
        case memberID = "member_id"
        case earliestActionAt = "earliest_action_at"
        case objected
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        teamCode = try container.decode(String.self, forKey: .teamCode)
        joinCode = try container.decodeIfPresent(String.self, forKey: .joinCode)
        teamName = try container.decodeIfPresent(String.self, forKey: .teamName)
        // Servers from before approvals send no status; an unknown one is treated as waiting, the safe side.
        let rawStatus = try container.decodeIfPresent(String.self, forKey: .status)
        status = rawStatus.map { MembershipStatus(rawValue: $0) ?? .pending } ?? .active
        requestedAt = try container.decodeIfPresent(Date.self, forKey: .requestedAt)
        retryAfter = try container.decodeIfPresent(TimeInterval.self, forKey: .retryAfter)
        // A value of the wrong type costs the value, never the row.
        memberID = (try? container.decodeIfPresent(String.self, forKey: .memberID)) ?? nil
        earliestActionAt = (try? container.decodeIfPresent(Date.self, forKey: .earliestActionAt)) ?? nil
        objected = (try? container.decodeIfPresent(Bool.self, forKey: .objected)) ?? nil
    }
}

/// Someone waiting to join, as the captain sees them (`GET /teams/{code}/requests`).
public struct JoinRequest: Decodable, Equatable, Identifiable, Sendable {
    public var id: String { memberID }
    /// What the captain's decision names. Opaque: it is the member id the player will have.
    public var memberID: String
    public var playerName: String
    public var requestedAt: Date?
    /// The server says the captain has blocked them (`"blocked": true`, present only then).
    public var isBlocked: Bool

    public init(memberID: String, playerName: String, requestedAt: Date? = nil, isBlocked: Bool = false) {
        self.memberID = memberID
        self.playerName = playerName
        self.requestedAt = requestedAt
        self.isBlocked = isBlocked
    }

    private enum CodingKeys: String, CodingKey {
        case memberID = "member_id"
        case playerName = "player_name"
        case requestedAt = "requested_at"
        case isBlocked = "blocked"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        isBlocked = (try? container.decodeIfPresent(Bool.self, forKey: .isBlocked)) ?? false
        memberID = try container.decode(String.self, forKey: .memberID)
        playerName = try container.decodeIfPresent(String.self, forKey: .playerName) ?? "No name"
        requestedAt = try container.decodeIfPresent(Date.self, forKey: .requestedAt)
    }
}

/// `GET /teams/{code}`: what a member learns about their team.
public struct TeamInfo: Decodable, Equatable, Sendable {
    public struct Member: Decodable, Equatable, Sendable {
        public var memberID: String
        public var role: String
        /// What the roster says about each entry, when it does. None of it is needed to decode a member.
        public var playerName: String?
        public var joinedAt: Date?
        public var matchesShared: Int?

        public init(memberID: String, role: String, playerName: String? = nil, joinedAt: Date? = nil, matchesShared: Int? = nil) {
            self.memberID = memberID
            self.role = role
            self.playerName = playerName
            self.joinedAt = joinedAt
            self.matchesShared = matchesShared
        }

        private enum CodingKeys: String, CodingKey {
            case memberID = "member_id"
            case role
            case playerName = "player_name"
            case joinedAt = "joined_at"
            case matchesShared = "matches_shared"
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            memberID = try container.decode(String.self, forKey: .memberID)
            role = try container.decode(String.self, forKey: .role)
            playerName = (try? container.decodeIfPresent(String.self, forKey: .playerName)) ?? nil
            joinedAt = (try? container.decodeIfPresent(Date.self, forKey: .joinedAt)) ?? nil
            matchesShared = (try? container.decodeIfPresent(Int.self, forKey: .matchesShared)) ?? nil
        }
    }

    public var name: String?
    /// The code the team advertises for joining, as the server last said.
    public var joinCode: String?
    /// Nil from servers that predate approvals, whose teams are all open.
    public var joinPolicy: JoinPolicy?
    public var myMemberID: String?
    public var members: [Member]
    /// Whether the team has Team features, because somebody's Team subscription covers it. Nil from
    /// servers that don't gate yet.
    public var teamFeatures: Bool?
    /// When what covers it runs out, as far as the server can say.
    public var teamFeaturesUntil: Date?
    /// A new phone asking to take over as captain. Only the captain's answer has it.
    public var captainRecovery: CaptainRecovery?

    /// Whether this device is the captain, by the server's roster. False when the roster doesn't say.
    public var isCaptain: Bool { holds(roles: ["captain"]) }

    /// Whether `memberID` is the captain, by the server's roster: the only thing a captain's badge goes by.
    public func isCaptain(memberID: String?) -> Bool {
        guard let memberID else { return false }
        return members.contains { $0.memberID == memberID && $0.role == "captain" }
    }

    /// Whether this device may add a note to a teammate's event (`coach_label`): the captain and the
    /// team's coaches, by the server's roster. False when the roster doesn't say.
    public var canAddNotes: Bool { holds(roles: ["captain", "coach"]) }

    private func holds(roles: Set<String>) -> Bool {
        guard let myMemberID else { return false }
        return members.contains { $0.memberID == myMemberID && roles.contains($0.role) }
    }

    public init(name: String? = nil, joinCode: String? = nil, joinPolicy: JoinPolicy? = nil, myMemberID: String? = nil, members: [Member] = [],
                teamFeatures: Bool? = nil, teamFeaturesUntil: Date? = nil, captainRecovery: CaptainRecovery? = nil) {
        self.name = name
        self.joinCode = joinCode
        self.joinPolicy = joinPolicy
        self.myMemberID = myMemberID
        self.members = members
        self.teamFeatures = teamFeatures
        self.teamFeaturesUntil = teamFeaturesUntil
        self.captainRecovery = captainRecovery
    }

    private enum CodingKeys: String, CodingKey {
        case name
        case joinCode = "join_code"
        case joinPolicy = "join_policy"
        case myMemberID = "my_member_id"
        case members
        case teamFeatures = "team_features"
        case teamFeaturesUntil = "team_features_until"
        case captainRecovery = "captain_recovery"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decodeIfPresent(String.self, forKey: .name)
        joinCode = try container.decodeIfPresent(String.self, forKey: .joinCode)
        joinPolicy = (try? container.decodeIfPresent(JoinPolicy.self, forKey: .joinPolicy)) ?? nil
        myMemberID = try container.decodeIfPresent(String.self, forKey: .myMemberID)
        members = try container.decodeIfPresent([Member].self, forKey: .members) ?? []
        teamFeatures = try container.decodeIfPresent(Bool.self, forKey: .teamFeatures)
        teamFeaturesUntil = try container.decodeIfPresent(Date.self, forKey: .teamFeaturesUntil)
        captainRecovery = (try? container.decodeIfPresent(CaptainRecovery.self, forKey: .captainRecovery)) ?? nil
    }
}

/// One team-chat comment on a match. Wire shape is snake_case per V2 §2.
public struct MatchComment: Codable, Identifiable, Sendable {
    public var id: UUID
    public var matchUUID: UUID
    public var author: String
    public var body: String
    public var postedAt: Date

    public init(id: UUID = UUID(), matchUUID: UUID, author: String, body: String, postedAt: Date = Date()) {
        self.id = id
        self.matchUUID = matchUUID
        self.author = author
        self.body = body
        self.postedAt = postedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case matchUUID = "match_uuid"
        case author
        case body
        case postedAt = "posted_at"
    }
}

/// One event from any teammate's match, as delivered by the unified team timeline
/// (`GET /teams/{code}/events`, V2 §11). Everyone's tagged events in one feed, to any of which
/// a member can attach a note (`coachLabel`).
///
/// `kind` is decoded tolerantly: the raw wire string is preserved in `kindRawValue` (so an
/// event kind this client build doesn't know still renders), and `kind` is the parsed
/// `MatchEventKind` when recognized, else nil. `coachLabel` is the added note and is
/// kept separate from the player's own `note` — the two render side by side, never overwriting.
public struct TeamEvent: Codable, Identifiable, Sendable {
    /// The event's own uuid (stable across the player's upload and the live relay).
    public var id: UUID
    public var playerName: String
    public var matchUUID: UUID
    /// Raw wire `kind` string, preserved verbatim so unknown kinds still display.
    public var kindRawValue: String
    public var date: Date
    /// The player's own note on the event (never overwritten by `coachLabel`).
    public var note: String?
    /// A note somebody else on the team added (`coach_label`), stored separately from `note`.
    public var coachLabel: String?
    /// `manual` / `automatic` when known; decoded tolerantly (unknown strings ⇒ nil).
    public var source: MatchEventSource?
    /// The opaque id of whoever logged it, which blocking and reporting use. Nil from servers that don't send one.
    public var memberID: String?

    /// The parsed event kind, or nil when this build doesn't recognize `kindRawValue`.
    public var kind: MatchEventKind? { MatchEventKind(rawValue: kindRawValue) }

    public init(id: UUID = UUID(), playerName: String, matchUUID: UUID, kindRawValue: String,
                date: Date, note: String? = nil, coachLabel: String? = nil,
                source: MatchEventSource? = nil, memberID: String? = nil) {
        self.id = id
        self.playerName = playerName
        self.matchUUID = matchUUID
        self.kindRawValue = kindRawValue
        self.date = date
        self.note = note
        self.coachLabel = coachLabel
        self.source = source
        self.memberID = memberID
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case playerName = "player_name"
        case matchUUID = "match_uuid"
        case kindRawValue = "kind"
        case date
        case note
        case coachLabel = "coach_label"
        case source
        case memberID = "member_id"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        // Somebody who never typed a name mustn't hide the team from everyone else.
        playerName = try container.decodeIfPresent(String.self, forKey: .playerName) ?? "No name"
        matchUUID = try container.decode(UUID.self, forKey: .matchUUID)
        kindRawValue = try container.decode(String.self, forKey: .kindRawValue)
        date = try container.decode(Date.self, forKey: .date)
        note = try container.decodeIfPresent(String.self, forKey: .note)
        coachLabel = try container.decodeIfPresent(String.self, forKey: .coachLabel)
        // Tolerant: an unknown/garbage source string decodes to nil rather than throwing.
        source = (try? container.decodeIfPresent(MatchEventSource.self, forKey: .source)) ?? nil
        memberID = try container.decodeIfPresent(String.self, forKey: .memberID)
    }
}

/// Backend-computed team formation (via `GET /teams/{code}/formation`, V2 §3).
public struct TeamFormation: Codable, Sendable {
    public var name: String        // e.g. "4-4-2"
    public var confidence: Double
    public var slots: [Slot]       // player -> normalized mean point

    public init(name: String, confidence: Double, slots: [Slot]) {
        self.name = name
        self.confidence = confidence
        self.slots = slots
    }

    public struct Slot: Codable, Sendable {
        public var playerName: String
        public var x: Double
        public var y: Double
        public var role: String
        /// The opaque id blocking uses. Nil from servers that don't send one.
        public var memberID: String?

        public init(playerName: String, x: Double, y: Double, role: String, memberID: String? = nil) {
            self.playerName = playerName
            self.x = x
            self.y = y
            self.role = role
            self.memberID = memberID
        }

        private enum CodingKeys: String, CodingKey {
            case playerName = "player_name"
            case x
            case y
            case role
            case memberID = "member_id"
        }
    }
}

/// Which peer group a benchmark request compares against. Wire value goes in the `cohort` query
/// of `GET /players/me/benchmark` (V2 §12): age band from the player's optional birth year,
/// playing position from `PositionAnalyzer` uploads, or everyone.
public enum BenchmarkCohort: String, CaseIterable, Identifiable, Sendable {
    case ageBand, position, everyone

    public var id: String { rawValue }

    /// The `cohort=` query value the backend expects (`age_band` | `position` | `all`).
    public var wireValue: String {
        switch self {
        case .ageBand: return "age_band"
        case .position: return "position"
        case .everyone: return "all"
        }
    }

    /// Short chip label for the client picker.
    public var label: String {
        switch self {
        case .ageBand: return String(localized: "Age band", bundle: .module)
        case .position: return String(localized: "Position", bundle: .module)
        case .everyone: return String(localized: "Everyone", bundle: .module)
        }
    }
}

/// This player's standing within a peer cohort, from `GET /players/me/benchmark?cohort=…`
/// (V2 §12). Every `percentile` is 0–100 — the player's rank within the cohort for that metric.
///
/// k-anonymity is enforced server-side: the endpoint answers `404 insufficient_data` until a
/// cohort has ≥25 players, so a *decoded* value's `sampleSize` is always at or above that floor,
/// and the response never enumerates cohort members — only aggregates.
///
/// `contributionStreak` / `badgeCount` are optional touchline-walk contribution rewards: absent on
/// backends (or players) without any field-walk history, present as small counters otherwise.
public struct CohortBenchmark: Codable, Sendable {
    /// Human-readable cohort descriptor, e.g. "30–39 · Midfield" or "Everyone".
    public var cohort: String
    /// Number of players in the cohort (≥ the k-anonymity floor whenever this decodes).
    public var sampleSize: Int
    /// Per-metric percentiles (0–100), keyed to match the wire under `percentiles`.
    public var percentiles: Percentiles
    /// Contribution reward: the player's current touchline-walk streak, if any.
    public var contributionStreak: Int?
    /// Contribution reward: badges earned from field-walk contributions, if any.
    public var badgeCount: Int?

    public init(cohort: String, sampleSize: Int, percentiles: Percentiles,
                contributionStreak: Int? = nil, badgeCount: Int? = nil) {
        self.cohort = cohort
        self.sampleSize = sampleSize
        self.percentiles = percentiles
        self.contributionStreak = contributionStreak
        self.badgeCount = badgeCount
    }

    /// The 0–100 percentile rank for each benchmarked metric. Nested under `percentiles` on the
    /// wire, mirroring the `speed_zones` blob shape on `MatchStats`.
    public struct Percentiles: Codable, Sendable {
        public var workrate: Double
        public var distancePerMatchMeters: Double
        public var sprintDistanceMeters: Double
        public var highSpeedRunningMeters: Double
        public var topSpeedMetersPerSecond: Double

        public init(workrate: Double, distancePerMatchMeters: Double, sprintDistanceMeters: Double,
                    highSpeedRunningMeters: Double, topSpeedMetersPerSecond: Double) {
            self.workrate = workrate
            self.distancePerMatchMeters = distancePerMatchMeters
            self.sprintDistanceMeters = sprintDistanceMeters
            self.highSpeedRunningMeters = highSpeedRunningMeters
            self.topSpeedMetersPerSecond = topSpeedMetersPerSecond
        }

        private enum CodingKeys: String, CodingKey {
            case workrate
            case distancePerMatchMeters = "distance_per_match_m"
            case sprintDistanceMeters = "sprint_distance_m"
            case highSpeedRunningMeters = "high_speed_running_m"
            case topSpeedMetersPerSecond = "top_speed_ms"
        }
    }

    private enum CodingKeys: String, CodingKey {
        case cohort
        case sampleSize = "sample_size"
        case percentiles
        case contributionStreak = "contribution_streak"
        case badgeCount = "badge_count"
    }
}

/// Last-known live status for one teammate, from `GET /teams/{code}/live` (V2 §1): distance and
/// whether they are on the pitch, never where. `stale` is set by the server when `updatedAt` is older than 30 s.
public struct LivePlayerStatus: Codable, Sendable {
    public var playerName: String
    public var updatedAt: Date
    public var distanceMeters: Double
    public var onPitch: Bool
    public var stale: Bool
    /// The opaque id blocking uses. Nil from servers that don't send one.
    public var memberID: String?

    public init(playerName: String, updatedAt: Date, distanceMeters: Double, onPitch: Bool, stale: Bool, memberID: String? = nil) {
        self.playerName = playerName
        self.updatedAt = updatedAt
        self.distanceMeters = distanceMeters
        self.onPitch = onPitch
        self.stale = stale
        self.memberID = memberID
    }

    private enum CodingKeys: String, CodingKey {
        case playerName = "player_name"
        case updatedAt = "updated_at"
        case distanceMeters = "distance_m"
        case onPitch = "on_pitch"
        case stale
        case memberID = "member_id"
    }

    /// The live view has no positions or heart rates: the app never sends them, and an older server's
    /// `x`, `y` and `heart_rate` are ignored. `distance_m` may be missing or null.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        playerName = try container.decode(String.self, forKey: .playerName)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        distanceMeters = try container.decodeIfPresent(Double.self, forKey: .distanceMeters) ?? 0
        onPitch = try container.decode(Bool.self, forKey: .onPitch)
        stale = try container.decode(Bool.self, forKey: .stale)
        memberID = try container.decodeIfPresent(String.self, forKey: .memberID)
    }
}
