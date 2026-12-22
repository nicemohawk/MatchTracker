import Foundation
import CoreGraphics
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - Backend

/// Summary statistics uploaded alongside a match. Encodes the exact `stats` blob shape the
/// backend expects (see docs/BACKEND_UPGRADE_PROMPT.md): snake_case keys, a nested `speed_zones`
/// object, and optional heart-rate / position fields.
public struct MatchStats: Codable, Sendable {
    public var totalDistanceMeters: Double
    public var timeOnPitch: TimeInterval
    public var sprintCount: Int
    public var runCount: Int
    public var workrateScore: Double
    public var speedZones: SpeedZones
    public var averageHeartRate: Double?
    public var positionRole: PositionRole?
    public var positionSide: PositionSide?
    /// Normalized field-space mean point (0–1 along long/short axes), sent so the backend formation
    /// clustering (V2 §3) can place each player without the raw track.
    public var meanX: Double?
    public var meanY: Double?
    /// Which signals fed `workrateScore` (`"gps+hr"` / `"gps"` / `"hr"`); wire `effort_source`.
    public var effortSource: String?
    /// Positions the wearer hand-reported for this match (wire `reported_positions`), omitted when
    /// nil. Ground truth the player supplied, distinct from the inferred `position_role`/`side`.
    public var reportedPositions: [ReportedPosition]?

    public init(totalDistanceMeters: Double = 0, timeOnPitch: TimeInterval = 0, sprintCount: Int = 0, runCount: Int = 0, workrateScore: Double = 0, speedZones: SpeedZones = SpeedZones(), averageHeartRate: Double? = nil, positionRole: PositionRole? = nil, positionSide: PositionSide? = nil, meanX: Double? = nil, meanY: Double? = nil, effortSource: String? = nil, reportedPositions: [ReportedPosition]? = nil) {
        self.totalDistanceMeters = totalDistanceMeters
        self.timeOnPitch = timeOnPitch
        self.sprintCount = sprintCount
        self.runCount = runCount
        self.workrateScore = workrateScore
        self.speedZones = speedZones
        self.averageHeartRate = averageHeartRate
        self.positionRole = positionRole
        self.positionSide = positionSide
        self.meanX = meanX
        self.meanY = meanY
        self.effortSource = effortSource
        self.reportedPositions = reportedPositions
    }

    /// Derive the upload stats from the Kit's analytics outputs. This is the single place the
    /// wire summary is assembled from a `WorkrateReport` (+ optional `PositionEstimate`). The
    /// wearer's hand-`reportedPositions` (from the `MatchRecord`, not analytics) pass through here.
    public init(report: WorkrateReport, position: PositionEstimate? = nil, reportedPositions: [ReportedPosition]? = nil) {
        self.init(
            totalDistanceMeters: report.totalDistanceMeters,
            timeOnPitch: report.timeOnPitch,
            sprintCount: report.sprintCount,
            runCount: report.runCount,
            workrateScore: report.workrateScore,
            speedZones: report.speedZones,
            averageHeartRate: report.averageHeartRate,
            positionRole: position?.role,
            positionSide: position?.side,
            meanX: position.map { Double($0.meanPoint.x) },
            meanY: position.map { Double($0.meanPoint.y) },
            effortSource: report.effortSource,
            reportedPositions: reportedPositions
        )
    }

    private enum CodingKeys: String, CodingKey {
        case totalDistanceMeters = "total_distance_m"
        case timeOnPitch = "time_on_pitch_s"
        case sprintCount = "sprint_count"
        case runCount = "run_count"
        case workrateScore = "workrate_score"
        case speedZones = "speed_zones"
        case averageHeartRate = "avg_hr"
        case positionRole = "position_role"
        case positionSide = "position_side"
        case meanX = "mean_x"
        case meanY = "mean_y"
        case effortSource = "effort_source"
        case reportedPositions = "reported_positions"
    }

    /// Wire shape of `speed_zones`: seconds per zone with `_s`-suffixed keys.
    private enum SpeedZoneKeys: String, CodingKey {
        case standing = "standing_s"
        case walking = "walking_s"
        case jogging = "jogging_s"
        case running = "running_s"
        case sprinting = "sprinting_s"
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(totalDistanceMeters, forKey: .totalDistanceMeters)
        try container.encode(timeOnPitch, forKey: .timeOnPitch)
        try container.encode(sprintCount, forKey: .sprintCount)
        try container.encode(runCount, forKey: .runCount)
        try container.encode(workrateScore, forKey: .workrateScore)
        try container.encodeIfPresent(averageHeartRate, forKey: .averageHeartRate)
        try container.encodeIfPresent(positionRole, forKey: .positionRole)
        try container.encodeIfPresent(positionSide, forKey: .positionSide)
        try container.encodeIfPresent(meanX, forKey: .meanX)
        try container.encodeIfPresent(meanY, forKey: .meanY)
        try container.encodeIfPresent(effortSource, forKey: .effortSource)
        try container.encodeIfPresent(reportedPositions, forKey: .reportedPositions)

        var zones = container.nestedContainer(keyedBy: SpeedZoneKeys.self, forKey: .speedZones)
        try zones.encode(speedZones.standing, forKey: .standing)
        try zones.encode(speedZones.walking, forKey: .walking)
        try zones.encode(speedZones.jogging, forKey: .jogging)
        try zones.encode(speedZones.running, forKey: .running)
        try zones.encode(speedZones.sprinting, forKey: .sprinting)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        totalDistanceMeters = try container.decodeIfPresent(Double.self, forKey: .totalDistanceMeters) ?? 0
        timeOnPitch = try container.decodeIfPresent(TimeInterval.self, forKey: .timeOnPitch) ?? 0
        sprintCount = try container.decodeIfPresent(Int.self, forKey: .sprintCount) ?? 0
        runCount = try container.decodeIfPresent(Int.self, forKey: .runCount) ?? 0
        workrateScore = try container.decodeIfPresent(Double.self, forKey: .workrateScore) ?? 0
        averageHeartRate = try container.decodeIfPresent(Double.self, forKey: .averageHeartRate)
        positionRole = try container.decodeIfPresent(PositionRole.self, forKey: .positionRole)
        positionSide = try container.decodeIfPresent(PositionSide.self, forKey: .positionSide)
        meanX = try container.decodeIfPresent(Double.self, forKey: .meanX)
        meanY = try container.decodeIfPresent(Double.self, forKey: .meanY)
        effortSource = try container.decodeIfPresent(String.self, forKey: .effortSource)
        reportedPositions = try container.decodeIfPresent([ReportedPosition].self, forKey: .reportedPositions)

        if let zones = try? container.nestedContainer(keyedBy: SpeedZoneKeys.self, forKey: .speedZones) {
            speedZones = SpeedZones(
                standing: try zones.decodeIfPresent(TimeInterval.self, forKey: .standing) ?? 0,
                walking: try zones.decodeIfPresent(TimeInterval.self, forKey: .walking) ?? 0,
                jogging: try zones.decodeIfPresent(TimeInterval.self, forKey: .jogging) ?? 0,
                running: try zones.decodeIfPresent(TimeInterval.self, forKey: .running) ?? 0,
                sprinting: try zones.decodeIfPresent(TimeInterval.self, forKey: .sprinting) ?? 0
            )
        } else {
            speedZones = SpeedZones()
        }
    }
}

/// Mirrors the legacy "sessions" wire shape:
/// `{ "track": {"coordinates": [[lat,lon],...]}, "recorded_at": ISO8601, "uuid": "..." }`
/// plus `events`, `field_uuid`, `team_code`, `stats`.
public struct MatchPayload: Codable, Sendable {
    public var uuid: UUID
    public var recordedAt: Date
    public var coordinates: [[Double]]   // [[lat, lon], ...]
    public var events: [MatchEvent]
    public var fieldUUID: UUID?
    public var teamCode: String?
    public var playerName: String?
    /// Sport this match was played as (wire `sport_id`); nil ≡ soccer, matching the backend default.
    public var sportID: String?
    /// Match format wire value (`match` / `small_sided` / `indoor`, wire `format`); nil ≡ match.
    /// Set from `MatchFormat.wireValue` so `smallSided` serializes as `small_sided`.
    public var format: String?
    public var stats: MatchStats

    public init(uuid: UUID, recordedAt: Date, coordinates: [[Double]], events: [MatchEvent], fieldUUID: UUID?, teamCode: String?, playerName: String? = nil, sportID: String? = nil, format: String? = nil, stats: MatchStats) {
        self.uuid = uuid
        self.recordedAt = recordedAt
        self.coordinates = coordinates
        self.events = events
        self.fieldUUID = fieldUUID
        self.teamCode = teamCode
        self.playerName = playerName
        self.sportID = sportID
        self.format = format
        self.stats = stats
    }

    private enum CodingKeys: String, CodingKey {
        case track
        case recordedAt = "recorded_at"
        case uuid
        case events
        case fieldUUID = "field_uuid"
        case teamCode = "team_code"
        case playerName = "player_name"
        case sportID = "sport_id"
        case format
        case stats
    }

    private enum TrackKeys: String, CodingKey {
        case coordinates
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        var track = container.nestedContainer(keyedBy: TrackKeys.self, forKey: .track)
        try track.encode(coordinates, forKey: .coordinates)
        try container.encode(recordedAt, forKey: .recordedAt)
        try container.encode(uuid, forKey: .uuid)
        try container.encode(events, forKey: .events)
        try container.encodeIfPresent(fieldUUID, forKey: .fieldUUID)
        try container.encodeIfPresent(teamCode, forKey: .teamCode)
        try container.encodeIfPresent(playerName, forKey: .playerName)
        try container.encodeIfPresent(sportID, forKey: .sportID)
        try container.encodeIfPresent(format, forKey: .format)
        try container.encode(stats, forKey: .stats)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let track = try container.nestedContainer(keyedBy: TrackKeys.self, forKey: .track)
        coordinates = try track.decode([[Double]].self, forKey: .coordinates)
        recordedAt = try container.decode(Date.self, forKey: .recordedAt)
        uuid = try container.decode(UUID.self, forKey: .uuid)
        events = try container.decodeIfPresent([MatchEvent].self, forKey: .events) ?? []
        fieldUUID = try container.decodeIfPresent(UUID.self, forKey: .fieldUUID)
        teamCode = try container.decodeIfPresent(String.self, forKey: .teamCode)
        playerName = try container.decodeIfPresent(String.self, forKey: .playerName)
        sportID = try container.decodeIfPresent(String.self, forKey: .sportID)
        format = try container.decodeIfPresent(String.self, forKey: .format)
        stats = try container.decode(MatchStats.self, forKey: .stats)
    }
}

/// Per-player team aggregates returned by the backend.
public struct TeamStats: Codable, Sendable {
    public struct Player: Codable, Sendable {
        public var name: String
        public var matchesPlayed: Int
        public var totalDistanceMeters: Double
        public var averageWorkrateScore: Double
        public var goals: Int
        public var assists: Int
        public var minutesPlayed: Double?
        public var sprints: Int?
        /// The opaque id blocking and reporting use. Nil from servers that don't send one.
        public var memberID: String?

        public init(name: String, matchesPlayed: Int, totalDistanceMeters: Double, averageWorkrateScore: Double, goals: Int, assists: Int, minutesPlayed: Double? = nil, sprints: Int? = nil, memberID: String? = nil) {
            self.name = name
            self.matchesPlayed = matchesPlayed
            self.totalDistanceMeters = totalDistanceMeters
            self.averageWorkrateScore = averageWorkrateScore
            self.goals = goals
            self.assists = assists
            self.minutesPlayed = minutesPlayed
            self.sprints = sprints
            self.memberID = memberID
        }

        private enum CodingKeys: String, CodingKey {
            case name = "player_name"
            case matchesPlayed = "matches_played"
            case totalDistanceMeters = "total_distance_m"
            case averageWorkrateScore = "avg_workrate_score"
            case goals
            case assists
            case minutesPlayed = "total_minutes"
            case sprints = "total_sprints"
            case memberID = "member_id"
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            // Somebody who never typed a name mustn't hide the team from everyone else.
            name = try container.decodeIfPresent(String.self, forKey: .name) ?? "No name"
            matchesPlayed = try container.decode(Int.self, forKey: .matchesPlayed)
            totalDistanceMeters = try container.decode(Double.self, forKey: .totalDistanceMeters)
            averageWorkrateScore = try container.decodeIfPresent(Double.self, forKey: .averageWorkrateScore) ?? 0
            goals = try container.decode(Int.self, forKey: .goals)
            assists = try container.decode(Int.self, forKey: .assists)
            minutesPlayed = try container.decodeIfPresent(Double.self, forKey: .minutesPlayed)
            sprints = try container.decodeIfPresent(Int.self, forKey: .sprints)
            memberID = try container.decodeIfPresent(String.self, forKey: .memberID)
        }
    }

    public var teamCode: String
    public var teamName: String?
    public var players: [Player]

    public init(teamCode: String, teamName: String? = nil, players: [Player]) {
        self.teamCode = teamCode
        self.teamName = teamName
        self.players = players
    }

    private enum CodingKeys: String, CodingKey {
        case teamCode = "team_code"
        case teamName = "team_name"
        case players
    }
}

public struct APIClient: Sendable {
    public static let defaultBaseURL = URL(string: "https://match-tracks.service.nicemohawk.com")!

    let baseURL: URL
    /// The shared key, sent as `Authorization` only while a device has no secret of its own yet.
    /// See `BackendCredentials`.
    private let apiKey: String?
    let deviceID: UUID
    /// The per-device secret, sent as `X-Device-Secret` once the device has registered.
    private let deviceSecret: String?
    let session: URLSession

    public init(baseURL: URL, apiKey: String? = nil, deviceID: UUID, deviceSecret: String? = nil) {
        self.init(baseURL: baseURL, apiKey: apiKey, deviceID: deviceID, deviceSecret: deviceSecret,
                  session: Self.makeSession())
    }

    /// A session that never carries credentials to another host (see `CredentialRedirectGuard`) and
    /// keeps nothing on disk: team responses carry names and stats, so there's no URL cache or cookies.
    static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration, delegate: CredentialRedirectGuard(), delegateQueue: nil)
    }

    /// Testability seam: inject a `URLSession` (e.g. one backed by a `URLProtocol` stub). Not part
    /// of the public API surface.
    init(baseURL: URL, apiKey: String? = nil, deviceID: UUID, deviceSecret: String? = nil, session: URLSession) {
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.deviceID = deviceID
        self.deviceSecret = deviceSecret
        self.session = session
    }

    public func post(fields: [FieldModel]) async throws {
        guard !fields.isEmpty else { return }
        let wire = fields.map { field -> FieldWire in
            let coordinates = field.outline.map { [$0.latitude, $0.longitude] }
            return FieldWire(track: .init(coordinates: coordinates), recordedAt: field.createdAt,
                             uuid: field.id, sportID: field.sportID)
        }
        try await send(path: "/devices/\(deviceID.uuidString)/fields", body: FieldsEnvelope(fields: wire))
    }

    public func post(matches: [MatchPayload]) async throws {
        guard !matches.isEmpty else { return }
        try await send(path: "/devices/\(deviceID.uuidString)/sessions", body: SessionsEnvelope(sessions: matches))
    }

    /// Per-player totals (`GET /teams/{code}/stats?since=`); everything ever recorded when `since` is nil.
    public func teamStats(code: String, since: Date? = nil) async throws -> TeamStats {
        let query = since.map { "?since=\(Self.wholeSecondsFormatter.string(from: $0))" } ?? ""
        let data = try await get(path: "/teams/\(code)/stats\(query)")
        return try Self.jsonDecoder().decode(TeamStats.self, from: data)
    }

    // MARK: - V2 team & live endpoints

    /// Put this device on a team (`POST /devices/{id}/teams`, V2 §6): what lets it read the team
    /// and upload to it. Idempotent. A team that approves new players answers `202`: the device is
    /// `.pending` until the captain decides.
    /// Throws `APIError.teamNotFound` when the server has no team with that code, and
    /// `APIError.joinDeclinedRecently` when the captain turned this device away within the week.
    @discardableResult
    public func joinTeam(code: String) async throws -> JoinOutcome {
        let (_, status) = try await sendJSON(method: "POST", path: "/devices/\(deviceID.uuidString)/teams",
                                             body: TeamPost(teamCode: code), mapsTeamNotFound: true, keepsReason: false)
        return status == 202 ? .pending : .joined
    }

    /// This device's teams, including the ones it is still waiting to join
    /// (`GET /devices/{id}/teams`).
    public func deviceTeams() async throws -> [DeviceTeam] {
        let data = try await get(path: "/devices/\(deviceID.uuidString)/teams")
        return try Self.jsonDecoder().decode(DeviceTeamsEnvelope.self, from: data).teams
    }

    /// A team's name, join policy, members and whether it has Team features (`GET /teams/{code}`).
    /// Members only: someone still waiting to be let in gets `403`.
    public func team(code: String) async throws -> TeamInfo {
        let data = try await get(path: "/teams/\(code)")
        return try Self.jsonDecoder().decode(TeamInfo.self, from: data)
    }

    /// Who is waiting to join, for the captain (`GET /teams/{code}/requests`).
    public func joinRequests(code: String) async throws -> [JoinRequest] {
        let data = try await get(path: "/teams/\(code)/requests")
        return try Self.jsonDecoder().decode(JoinRequestsEnvelope.self, from: data).requests
    }

    /// Let someone in, or turn them away (`POST /teams/{code}/requests/{memberID}`), captain only.
    /// A declined device can't ask again for a week.
    public func decide(joinRequest memberID: String, teamCode: String, accept: Bool) async throws {
        _ = try await sendJSON(method: "POST", path: "/teams/\(teamCode)/requests/\(try Self.pathSegment(memberID))", body: DecisionPost(accept: accept))
    }

    /// Whether new players need the captain's say-so (`PUT /teams/{code}/join-policy`), captain only.
    public func setJoinPolicy(_ policy: JoinPolicy, teamCode: String) async throws {
        _ = try await sendJSON(method: "PUT", path: "/teams/\(teamCode)/join-policy", body: JoinPolicyPost(joinPolicy: policy))
    }

    /// Start a team (`POST /teams`). The server picks the code. `idempotencyKey` is made once per
    /// attempt and sent again on every retry of it, so a lost response never leaves two teams.
    public func createTeam(name: String, idempotencyKey: UUID) async throws -> TeamCreated {
        var request = URLRequest(url: makeURL("/teams"))
        request.httpMethod = "POST"
        try applyHeaders(to: &request)
        request.setValue(idempotencyKey.uuidString, forHTTPHeaderField: "Idempotency-Key")
        request.httpBody = try Self.jsonEncoder().encode(TeamCreatePost(name: name, requiresConsent: false))
        let (data, response) = try await session.data(for: request)
        try Self.validate(response, data: data)
        return try Self.jsonDecoder().decode(TeamCreatedEnvelope.self, from: data).team
    }

    // MARK: - Device registration (see DeviceRegistrar)

    /// One-time challenge to put in an App Attest request (`GET /devices/challenge`).
    public func deviceChallenge() async throws -> String {
        let data = try await registrationRequest(method: "GET", path: "/devices/challenge", body: nil)
        return try Self.jsonDecoder().decode(DeviceChallengeResponse.self, from: data).challenge
    }

    /// Ask for this device's secret, once (`POST /devices/{id}/secret`). `proof` is nil only for
    /// DEBUG builds on hardware that can't attest, against a server that allows it.
    public func issueDeviceSecret(proof: DeviceAttestationProof?) async throws -> String {
        let data = try await registrationRequest(method: "POST", path: "/devices/\(deviceID.uuidString)/secret",
                                                 body: try proof.map { try Self.jsonEncoder().encode($0) } ?? Data("{}".utf8))
        return try Self.jsonDecoder().decode(DeviceSecretResponse.self, from: data).secret
    }

    /// Swap the secret for a new one, proving ownership with the current secret
    /// (`POST /devices/{id}/secret/rotate`).
    public func rotateDeviceSecret() async throws -> String {
        let data = try await registrationRequest(method: "POST", path: "/devices/\(deviceID.uuidString)/secret/rotate", body: nil)
        return try Self.jsonDecoder().decode(DeviceSecretResponse.self, from: data).secret
    }

    /// Swap the secret for a new one when the old one was lost, proving ownership with a fresh
    /// attestation.
    public func rotateDeviceSecret(proof: DeviceAttestationProof) async throws -> String {
        let data = try await registrationRequest(method: "POST", path: "/devices/\(deviceID.uuidString)/secret/rotate",
                                                 body: try Self.jsonEncoder().encode(proof))
        return try Self.jsonDecoder().decode(DeviceSecretResponse.self, from: data).secret
    }

    /// Take this device off a team (`DELETE /devices/{id}/teams/{code}`, V2 §6).
    public func leaveTeam(code: String) async throws {
        try await delete(path: "/devices/\(deviceID.uuidString)/teams/\(code)")
    }

    /// Show the server a StoreKit 2 signed transaction (`POST /devices/{id}/receipt`). The server reads
    /// the `originalTransactionId` from the signed transaction itself, so `jws` is the whole body.
    /// Answers with what this device now holds.
    @discardableResult
    public func postReceipt(jws: String) async throws -> ServerEntitlements {
        let (data, _) = try await sendJSON(method: "POST", path: "/devices/\(deviceID.uuidString)/receipt", body: ReceiptPost(jws: jws))
        return try Self.jsonDecoder().decode(ServerEntitlements.self, from: data)
    }

    /// What this device holds: Plus, and each Team subscription it pays for with the team it covers
    /// (`GET /devices/{id}/entitlements`).
    public func entitlements() async throws -> ServerEntitlements {
        let data = try await get(path: "/devices/\(deviceID.uuidString)/entitlements")
        return try Self.jsonDecoder().decode(ServerEntitlements.self, from: data)
    }

    /// Put a Team subscription on a team the payer captains
    /// (`PUT /devices/{id}/entitlements/{originalTransactionID}/team`), or move it there.
    /// Refusals arrive as `APIError.rejected` with a `TeamAttachProblem` reason.
    public func attachTeamSubscription(originalTransactionID: String, teamCode: String) async throws -> ServerEntitlements {
        let transaction = try Self.pathSegment(originalTransactionID)
        let (data, _) = try await sendJSON(method: "PUT", path: "/devices/\(deviceID.uuidString)/entitlements/\(transaction)/team",
                                           body: TeamPost(teamCode: teamCode))
        return try Self.jsonDecoder().decode(ServerEntitlements.self, from: data)
    }

    /// Take a Team subscription off its team (`DELETE /devices/{id}/entitlements/{originalTransactionID}/team`).
    public func detachTeamSubscription(originalTransactionID: String) async throws {
        try await delete(path: "/devices/\(deviceID.uuidString)/entitlements/\(try Self.pathSegment(originalTransactionID))/team", keepsReason: true)
    }

    /// Team chat for a match (`GET /matches/{uuid}/comments`), oldest-first.
    public func comments(match: UUID) async throws -> [MatchComment] {
        let data = try await get(path: "/matches/\(match.uuidString)/comments")
        return try Self.jsonDecoder().decode(CommentsEnvelope.self, from: data).comments
    }

    /// Post a comment (`POST /matches/{uuid}/comments`). Idempotent by `comment.id`; the server
    /// stamps `posted_at` and resolves the author from the device, using the sent `author` only as a
    /// fallback.
    public func postComment(_ comment: MatchComment, match: UUID) async throws {
        let body = CommentPost(id: comment.id, body: comment.body, author: comment.author)
        try await postJSON(path: "/matches/\(match.uuidString)/comments", body: body)
    }

    /// Backend-computed formation over the team's recent matches
    /// (`GET /teams/{code}/formation?window_days=`).
    public func formation(code: String, windowDays: Int = 30) async throws -> TeamFormation {
        let data = try await get(path: "/teams/\(code)/formation?window_days=\(windowDays)")
        return try Self.jsonDecoder().decode(TeamFormation.self, from: data)
    }

    /// This player's peer-cohort standing (`GET /players/me/benchmark?cohort=…`, V2 §12).
    /// `cohort` selects the comparison group (age band / position / everyone). Idempotent GET.
    /// The backend enforces k-anonymity, answering `404` (`insufficient_data`) until the cohort
    /// reaches ≥25 players — callers surface that as a quiet "unlocks as the community grows"
    /// state, never an error. Any non-2xx throws `APIError.httpStatus`.
    public func benchmark(cohort: BenchmarkCohort) async throws -> CohortBenchmark {
        let data = try await get(path: "/players/me/benchmark?cohort=\(cohort.wireValue)")
        return try Self.jsonDecoder().decode(CohortBenchmark.self, from: data)
    }

    /// Last-known live status for every teammate (`GET /teams/{code}/live`).
    public func liveTeam(code: String) async throws -> [LivePlayerStatus] {
        let data = try await get(path: "/teams/\(code)/live")
        return try Self.jsonDecoder().decode(LiveEnvelope.self, from: data).players
    }

    /// Unified team event timeline (`GET /teams/{code}/events?since_hours=`, V2 §11): every
    /// teammate's tagged events from recent matches, coalesced and ordered oldest-first.
    public func teamEvents(code: String, sinceHours: Int = 6) async throws -> [TeamEvent] {
        let data = try await get(path: "/teams/\(code)/events?since_hours=\(sinceHours)")
        return try Self.jsonDecoder().decode(TeamEventsEnvelope.self, from: data).events
    }

    /// Attach (or overwrite) a note on one team event
    /// (`POST /matches/{match_uuid}/events/{id}/annotation`, V2 §11). Idempotent: re-posting a
    /// different label replaces `coach_label`; the player's own note is never touched.
    public func annotateEvent(id: UUID, matchUUID: UUID, label: String) async throws {
        try await postJSON(path: "/matches/\(matchUUID.uuidString)/events/\(id.uuidString)/annotation",
                           body: AnnotationPost(label: label))
    }

    /// Relay one live update to the backend (`POST /devices/{id}/live`, V2 §1). The watch->phone-only
    /// `latestPoints` (raw track) are stripped, but `newEvents` are forwarded as `new_events` so live
    /// events reach the team-scoped event log (V2 §11); `matchUUID` and `teamCode` are added.
    public func postLive(_ update: LiveMatchUpdate, matchUUID: UUID, teamCode: String) async throws {
        try await postJSON(path: "/devices/\(deviceID.uuidString)/live",
                           body: LiveWire(update: update, matchUUID: matchUUID, teamCode: teamCode))
    }

    /// Record guardian consent for a minor (`POST /devices/{id}/consent`, V2 §5).
    public func postConsent(guardianName: String) async throws {
        try await postJSON(path: "/devices/\(deviceID.uuidString)/consent",
                           body: ConsentPost(guardianName: guardianName, acknowledged: true))
    }

    /// Everything the server holds about this device (`GET /devices/{id}/export`), as the JSON the
    /// server sent, so nothing is dropped by decoding.
    public func exportData() async throws -> Data {
        try await get(path: "/devices/\(deviceID.uuidString)/export")
    }

    /// Request full server-side deletion of this device's data (`DELETE /devices/{id}`, V2 §5).
    /// - Returns: how many team events the server removed, when its answer says.
    @discardableResult
    public func requestDeletion() async throws -> Int? {
        let answer = try await delete(path: "/devices/\(deviceID.uuidString)")
        return (try? JSONSerialization.jsonObject(with: answer) as? [String: Any])?["team_events_removed"] as? Int
    }

    // MARK: - Private wire helpers

    private struct ConsentPost: Encodable {
        var guardianName: String
        var acknowledged: Bool
        enum CodingKeys: String, CodingKey {
            case guardianName = "guardian_name"
            case acknowledged
        }
    }

    private struct TeamPost: Encodable {
        var teamCode: String
        enum CodingKeys: String, CodingKey { case teamCode = "team_code" }
    }
    private struct ReceiptPost: Encodable { var jws: String }
    private struct DecisionPost: Encodable { var accept: Bool }
    private struct JoinPolicyPost: Encodable {
        var joinPolicy: JoinPolicy
        enum CodingKeys: String, CodingKey { case joinPolicy = "join_policy" }
    }
    private struct DeviceTeamsEnvelope: Decodable { var teams: [DeviceTeam] }
    private struct JoinRequestsEnvelope: Decodable { var requests: [JoinRequest] }

    private struct TeamCreatePost: Encodable {
        var name: String
        var requiresConsent: Bool
        enum CodingKeys: String, CodingKey {
            case name
            case requiresConsent = "requires_consent"
        }
    }
    private struct TeamCreatedEnvelope: Decodable { var team: TeamCreated }
    private struct DeviceChallengeResponse: Decodable { var challenge: String }
    private struct DeviceSecretResponse: Decodable { var secret: String }

    private struct FieldsEnvelope: Encodable { var fields: [FieldWire] }
    private struct SessionsEnvelope: Encodable { var sessions: [MatchPayload] }
    private struct CommentsEnvelope: Decodable { var comments: [MatchComment] }
    private struct LiveEnvelope: Decodable { var players: [LivePlayerStatus] }
    private struct TeamEventsEnvelope: Decodable { var events: [TeamEvent] }

    /// Note body: just the text. The server keys the event by the path uuids.
    private struct AnnotationPost: Encodable { var label: String }

    /// Minimal comment POST body: the backend derives `posted_at` and (usually) the author.
    private struct CommentPost: Encodable { var id: UUID; var body: String; var author: String }

    /// `LiveMatchUpdate` reduced to the backend contract: the raw track delta (`latestPoints`) is
    /// dropped, and so are heart rate and speed: they're nobody else's to see. `newEvents` are forwarded as `new_events` so the server can append them to the
    /// team-scoped live event log (V2 §1/§11). Routing keys `matchUUID` / `teamCode` are added.
    private struct LiveWire: Encodable {
        var matchUUID: UUID
        var teamCode: String
        var sequence: Int
        var timestamp: Date
        var elapsedSeconds: TimeInterval
        var distanceMeters: Double
        var onPitch: Bool
        var usGoals: Int?
        var themGoals: Int?
        /// Events logged since the last update, forwarded verbatim via `MatchEvent`'s own Codable.
        var newEvents: [MatchEvent]

        init(update: LiveMatchUpdate, matchUUID: UUID, teamCode: String) {
            self.matchUUID = matchUUID
            self.teamCode = teamCode
            self.sequence = update.sequence
            self.timestamp = update.timestamp
            self.elapsedSeconds = update.elapsed
            self.distanceMeters = update.distanceMeters
            self.onPitch = update.onPitch
            self.usGoals = update.usGoals
            self.themGoals = update.themGoals
            self.newEvents = update.newEvents
        }

        enum CodingKeys: String, CodingKey {
            case matchUUID = "match_uuid"
            case teamCode = "team_code"
            case sequence
            case timestamp
            case elapsedSeconds = "elapsed_s"
            case distanceMeters = "distance_m"
            case onPitch = "on_pitch"
            case usGoals = "us_goals"
            case themGoals = "them_goals"
            case newEvents = "new_events"
        }
    }

    private struct FieldWire: Encodable {
        struct Track: Encodable { var coordinates: [[Double]] }
        var track: Track
        var recordedAt: Date
        var uuid: UUID
        var sportID: String?

        enum CodingKeys: String, CodingKey {
            case track
            case recordedAt = "recorded_at"
            case uuid
            case sportID = "sport_id"
        }
    }

    /// The device secret and the shared key only ever travel over HTTPS. DEBUG builds may also talk
    /// to a server on this machine.
    static func requireSecureTransport(_ url: URL) throws {
        let scheme = url.scheme?.lowercased()
        if scheme == "https" { return }
        #if DEBUG
        if scheme == "http", let host = url.host?.lowercased(), host == "localhost" || host == "127.0.0.1" { return }
        #endif
        throw APIError.insecureTransport
    }

    func applyHeaders(to request: inout URLRequest) throws {
        try Self.requireSecureTransport(baseURL)
        if let apiKey { request.setValue("APIKey \(apiKey)", forHTTPHeaderField: "Authorization") }
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        // Team reads are for members: the device is who it says it is by its secret.
        request.setValue(deviceID.uuidString, forHTTPHeaderField: "X-Device-ID")
        if let deviceSecret { request.setValue(deviceSecret, forHTTPHeaderField: "X-Device-Secret") }
    }

    /// The registration routes report why in a `reason`, and the registrar acts on it.
    private func registrationRequest(method: String, path: String, body: Data?) async throws -> Data {
        var request = URLRequest(url: makeURL(path))
        request.httpMethod = method
        try applyHeaders(to: &request)
        request.httpBody = body
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw APIError.rejected(status: http.statusCode, reason: Self.reason(in: data))
        }
        return data
    }

    private func send<Body: Encodable>(path: String, body: Body) async throws {
        let url = baseURL.appendingPathComponent(path)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        try applyHeaders(to: &request)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        request.httpBody = try encoder.encode(body)
        let (data, response) = try await session.data(for: request)
        // The reason is kept: the upload queue acts on it (see `UploadFailurePolicy`).
        try Self.validate(response, data: data, keepsReason: true)
    }

    /// Builds a request URL, preserving any query string in `path` (which `appendingPathComponent`
    /// would percent-escape).
    private func makeURL(_ path: String) -> URL {
        URL(string: baseURL.absoluteString + path) ?? baseURL.appendingPathComponent(path)
    }

    private func get(path: String) async throws -> Data {
        var request = URLRequest(url: makeURL(path))
        request.httpMethod = "GET"
        try applyHeaders(to: &request)
        let (data, response) = try await session.data(for: request)
        try Self.validate(response, data: data)
        return data
    }

    @discardableResult
    private func delete(path: String, keepsReason: Bool = false) async throws -> Data {
        var request = URLRequest(url: makeURL(path))
        request.httpMethod = "DELETE"
        try applyHeaders(to: &request)
        let (data, response) = try await session.data(for: request)
        try Self.validate(response, data: data, keepsReason: keepsReason)
        return data
    }

    private func postJSON<Body: Encodable>(path: String, body: Body, mapsTeamNotFound: Bool = false) async throws {
        _ = try await sendJSON(method: "POST", path: path, body: body, mapsTeamNotFound: mapsTeamNotFound, keepsReason: false)
    }

    /// A request with a JSON body. Answers with the body and the status. Anything but a 2xx throws.
    /// `keepsReason` keeps the server's `reason` (`APIError.rejected`) for the calls whose refusals the app explains.
    private func sendJSON<Body: Encodable>(method: String, path: String, body: Body, mapsTeamNotFound: Bool = false,
                                           keepsReason: Bool = true) async throws -> (Data, Int) {
        var request = URLRequest(url: makeURL(path))
        request.httpMethod = method
        try applyHeaders(to: &request)
        request.httpBody = try Self.jsonEncoder().encode(body)
        let (data, response) = try await session.data(for: request)
        try Self.validate(response, data: data, mapsTeamNotFound: mapsTeamNotFound, keepsReason: keepsReason)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 200)
    }

    private static func jsonEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    /// Backend timestamps are ISO-8601 UTC with a trailing `Z`, in two precisions: fractional
    /// seconds (`recorded_at` → "2026-07-14T12:09:58.558671Z") and whole seconds (`created_at`
    /// et al. → "2026-07-14T12:09:58Z"). Plain `.iso8601` rejects the fractional form, so the
    /// strategy tries fractional first and falls back to whole-second. Internal (not private)
    /// so tests can decode wire samples through the exact production strategy.
    static func jsonDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            if let date = fractionalSecondsFormatter.date(from: string)
                ?? wholeSecondsFormatter.date(from: string) {
                return date
            }
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "Unrecognized ISO-8601 timestamp: \(string)")
        }
        return decoder
    }

    // ISO8601DateFormatter is documented thread-safe; both are shared across requests.
    private static let fractionalSecondsFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let wholeSecondsFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private static func validate(_ response: URLResponse, data: Data = Data(), mapsTeamNotFound: Bool = false,
                                 keepsReason: Bool = false) throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard (200..<300).contains(http.statusCode) else {
            let reason = Self.reason(in: data)
            if http.statusCode == 401 || http.statusCode == 403,
               let problem = reason.flatMap(DeviceSecretProblem.init(rawValue:)) {
                throw APIError.deviceSecret(problem)
            }
            if mapsTeamNotFound, http.statusCode == 404, reason == "team_not_found" {
                throw APIError.teamNotFound
            }
            if http.statusCode == 402, reason == "team_subscription_required" {
                throw APIError.teamSubscriptionRequired
            }
            if http.statusCode == 429, reason == "join_declined_recently" {
                throw APIError.joinDeclinedRecently(retryAfter: retryAfter(in: data))
            }
            if keepsReason {
                throw APIError.rejected(status: http.statusCode, reason: reason)
            }
            throw APIError.httpStatus(http.statusCode)
        }
    }

    /// How many seconds the server says to wait before asking again, if it said.
    private static func retryAfter(in data: Data) -> TimeInterval? {
        ((try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["retry_after"] as? NSNumber)?.doubleValue
    }

    /// The server's short machine-readable `reason` for a refusal, if it gave one.
    static func reason(in data: Data) -> String? {
        (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["reason"] as? String
    }
}

public enum APIError: Error, Sendable {
    case httpStatus(Int)
    /// Joining a code the server has no team for.
    case teamNotFound
    /// The server doesn't accept this device's secret (or there isn't one).
    case deviceSecret(DeviceSecretProblem)
    /// From the device registration, report and block routes, which act on the reason, and from the
    /// subscription and join routes, whose refusals the app explains.
    case rejected(status: Int, reason: String?)
    /// `402 team_subscription_required`: the team doesn't have Team, so show the lock, not an error.
    case teamSubscriptionRequired
    /// `429 join_declined_recently`: the captain turned this device away. It can ask again after
    /// `retryAfter` seconds (a week from the decision).
    case joinDeclinedRecently(retryAfter: TimeInterval?)
    /// The base URL isn't HTTPS, so nothing was sent: credentials never go out in the clear.
    case insecureTransport
    /// An id that can't be put in a path safely.
    case invalidPath
}

/// Keeps `X-Device-Secret` (and the shared key) from following a redirect to somewhere else:
/// `URLSession` keeps custom headers across hosts, so a redirect is only followed when it stays on
/// the same scheme, host and port. Anything else is refused and the redirect response comes back
/// as an ordinary error.
final class CredentialRedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static func allowedRedirect(_ proposed: URLRequest, from original: URL?) -> URLRequest? {
        guard let target = proposed.url, let origin = original,
              target.scheme?.lowercased() == origin.scheme?.lowercased(),
              target.host?.lowercased() == origin.host?.lowercased(),
              target.port == origin.port else { return nil }
        return proposed
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(Self.allowedRedirect(request, from: task.originalRequest?.url))
    }
}

/// Why the server turned a device's secret away.
public enum DeviceSecretProblem: String, Sendable {
    case required = "device_auth_required"
    case invalid = "device_secret_invalid"
    case revoked = "device_secret_revoked"
}

/// A team the server just made: its code is the server's, not ours.
public struct TeamCreated: Decodable, Equatable, Sendable {
    public let code: String
    public let name: String?

    public init(code: String, name: String?) {
        self.code = code
        self.name = name
    }
}

/// What App Attest proved about this install, in the wire shape of the issue and rotate routes.
public struct DeviceAttestationProof: Encodable, Equatable, Sendable {
    public let keyID: String
    public let attestation: Data
    public let challenge: String

    public init(keyID: String, attestation: Data, challenge: String) {
        self.keyID = keyID
        self.attestation = attestation
        self.challenge = challenge
    }

    private enum CodingKeys: String, CodingKey {
        case keyID = "key_id"
        case attestation
        case challenge
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(keyID, forKey: .keyID)
        try container.encode(attestation.base64EncodedString(), forKey: .attestation)
        try container.encode(challenge, forKey: .challenge)
    }
}
