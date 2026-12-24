import Foundation

// MARK: - Circuit breaker

/// A lightweight circuit breaker that trips after a run of *transport-level* failures (TLS handshake
/// failure, host unreachable, no network) and suspends further attempts for a cooldown, so a broken
/// or misconfigured endpoint isn't hammered with back-to-back doomed connections in one session.
///
/// Reaching the server at all — even a 5xx or a 4xx — counts as healthy transport and closes the
/// breaker: only failures where no server was reached count toward tripping. Thread-safe.
public final class CircuitBreaker: @unchecked Sendable {
    private let failureThreshold: Int
    private let cooldown: TimeInterval
    private let lock = NSLock()
    private var consecutiveFailures = 0
    private var openedUntil: Date?

    /// - Parameters:
    ///   - failureThreshold: consecutive transport failures required to trip (default 3).
    ///   - cooldown: how long to stay open before allowing a probe (default 5 minutes).
    public init(failureThreshold: Int = 3, cooldown: TimeInterval = 300) {
        self.failureThreshold = max(1, failureThreshold)
        self.cooldown = cooldown
    }

    /// Whether a network attempt is allowed right now. Once the cooldown elapses the breaker
    /// half-opens: the next call returns `true` (a single probe) until a success closes it or a
    /// failure re-opens it.
    public func allowsRequest(now: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let openUntil = openedUntil else { return true }
        if now >= openUntil {
            openedUntil = nil   // half-open: let one probe through
            return true
        }
        return false
    }

    /// A reached server (any HTTP response) or successful upload resets the breaker.
    public func recordSuccess() {
        lock.lock()
        defer { lock.unlock() }
        consecutiveFailures = 0
        openedUntil = nil
    }

    /// Record a failure. Only `transportLevel` failures count toward tripping; a reached-but-erroring
    /// server resets the transport counter instead.
    public func recordFailure(transportLevel: Bool, now: Date = Date()) {
        lock.lock()
        defer { lock.unlock() }
        guard transportLevel else {
            consecutiveFailures = 0
            return
        }
        consecutiveFailures += 1
        if consecutiveFailures >= failureThreshold {
            openedUntil = now.addingTimeInterval(cooldown)
        }
    }

    /// URLError codes where no server was reached — TLS failures, unreachable/unresolvable host,
    /// dropped or absent connectivity. HTTP status errors are deliberately excluded (server reached).
    public static func isTransportFailure(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        return transportFailureCodes.contains(urlError.code)
    }

    private static let transportFailureCodes: Set<URLError.Code> = [
        .secureConnectionFailed,        // TLS handshake failed (e.g. -9802 wrong cert)
        .serverCertificateUntrusted,
        .serverCertificateHasBadDate,
        .serverCertificateHasUnknownRoot,
        .serverCertificateNotYetValid,
        .clientCertificateRejected,
        .cannotConnectToHost,
        .cannotFindHost,
        .dnsLookupFailed,
        .notConnectedToInternet,
        .networkConnectionLost,
        .timedOut
    ]
}

// MARK: - Offline upload queue

/// One queued upload, persisted as a single JSON file so it survives app relaunches. `payloadJSON`
/// is the encoded body (`MatchPayload` for `.match`, `[FieldModel]` for `.fields`); the queue
/// decodes it and re-posts through `APIClient` on `flush()`.
public struct PendingUpload: Codable, Identifiable, Sendable {
    public var id: UUID
    public var kind: Kind
    public var payloadJSON: Data { didSet { teamCode = Self.teamCode(of: kind, in: payloadJSON) } }
    /// The team a match is tagged with, kept here so counting held matches decodes no payloads.
    /// Not saved: it is read from the payload when the upload is made or loaded, and again whenever the payload changes.
    public private(set) var teamCode: String?
    public var attempts: Int
    public var nextAttempt: Date
    public var lastError: String?
    /// Why the server turned this payload away, once it has. A refused upload stays on disk and
    /// isn't sent again by the build that saw it refused; a later build tries it once more.
    public var refusal: String?
    /// How often the server has refused it for a reason that might not last (see `UploadRefusal`).
    public var refusalCount: Int
    /// When, and in which app build, it was last refused.
    public var refusedAt: Date?
    public var refusedInBuild: String?
    /// The membership (`membershipToken`) this match was last stored without its team under. It is sent
    /// once more under the same one, and not after that.
    public var untaggedUnder: String?
    /// How many times it came back without its team under that membership.
    public var untaggedTimes: Int

    public enum Kind: String, Codable, Sendable { case match, fields }

    private enum CodingKeys: String, CodingKey {
        case id, kind, payloadJSON, attempts, nextAttempt, lastError, refusal, refusalCount, refusedAt, refusedInBuild, untaggedUnder, untaggedTimes
    }

    static func teamCode(of kind: Kind, in payloadJSON: Data) -> String? {
        guard kind == .match else { return nil }
        return (try? UploadQueue.payloadDecoder.decode(MatchPayload.self, from: payloadJSON))?.teamCode.flatMap { $0.isEmpty ? nil : $0 }
    }

    public init(id: UUID, kind: Kind, payloadJSON: Data, attempts: Int = 0,
                nextAttempt: Date = Date(), lastError: String? = nil, refusal: String? = nil,
                refusalCount: Int = 0, refusedAt: Date? = nil, refusedInBuild: String? = nil, untaggedUnder: String? = nil, untaggedTimes: Int = 0) {
        self.untaggedUnder = untaggedUnder
        self.untaggedTimes = untaggedTimes
        self.id = id
        self.kind = kind
        self.payloadJSON = payloadJSON
        self.teamCode = Self.teamCode(of: kind, in: payloadJSON)
        self.attempts = attempts
        self.nextAttempt = nextAttempt
        self.lastError = lastError
        self.refusal = refusal
        self.refusalCount = refusalCount
        self.refusedAt = refusedAt
        self.refusedInBuild = refusedInBuild
    }

    /// Uploads saved by earlier builds have no refusal fields.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try values.decode(UUID.self, forKey: .id),
                  kind: try values.decode(Kind.self, forKey: .kind),
                  payloadJSON: try values.decode(Data.self, forKey: .payloadJSON),
                  attempts: try values.decode(Int.self, forKey: .attempts),
                  nextAttempt: try values.decode(Date.self, forKey: .nextAttempt),
                  lastError: try values.decodeIfPresent(String.self, forKey: .lastError),
                  refusal: try values.decodeIfPresent(String.self, forKey: .refusal),
                  refusalCount: try values.decodeIfPresent(Int.self, forKey: .refusalCount) ?? 0,
                  refusedAt: try values.decodeIfPresent(Date.self, forKey: .refusedAt),
                  refusedInBuild: try values.decodeIfPresent(String.self, forKey: .refusedInBuild),
                  untaggedUnder: try values.decodeIfPresent(String.self, forKey: .untaggedUnder),
                  untaggedTimes: try values.decodeIfPresent(Int.self, forKey: .untaggedTimes) ?? 0)
    }

    /// Whether a build that is `build` should try it: not if that build already saw it refused.
    func isDue(inBuild build: String) -> Bool {
        refusal == nil || refusedInBuild != build
    }
}

/// How the server turned an upload away.
public enum UploadRefusal: Equatable, Sendable {
    /// The server says why this device may not send this (such as a team it was removed from). That
    /// holds until the app is next updated.
    case permanent(String)
    /// The server says the payload is wrong. A server that has just been deployed can say that for
    /// a while, so it counts only once it has said it again, from another build or a day later.
    case needsRepeating(String)

    public var reason: String {
        switch self {
        case .permanent(let reason), .needsRepeating(let reason): reason
        }
    }
}

/// Which failures are worth another try. A server that says a payload is malformed or too large
/// will probably say so again; one that is busy, unreachable, or doesn't yet accept this device's
/// secret won't.
public enum UploadFailurePolicy {
    /// How the server refused, or nil when trying again later may work.
    public static func refusal(for error: Error) -> UploadRefusal? {
        if error is DecodingError { return .permanent("payload can't be read") }
        switch error as? APIError {
        case .payloadTooLarge:
            // One item alone, already halved as far as it goes. Kept, like any other refusal.
            return .needsRepeating("HTTP 413")
        case .rejected(let status, let reason):
            return refusal(status: status, reason: reason)
        case .httpStatus(let status):
            return refusal(status: status, reason: nil)
        default:
            return nil
        }
    }

    private static func refusal(status: Int, reason: String?) -> UploadRefusal? {
        let description = reason.map { "HTTP \(status) (\($0))" } ?? "HTTP \(status)"
        // A 403 is the server saying this device may not send this, but only when it says why: a
        // proxy, firewall or captive portal answers 403 too, and passes.
        if status == 403 {
            guard let reason, recognisedForbiddenReasons.contains(reason) else { return nil }
            return .permanent(description)
        }
        return repeatableStatuses.contains(status) ? .needsRepeating(description) : nil
    }

    /// 401 and 408/429/5xx are left out on purpose: a secret can be mended, and a busy server recovers.
    private static let repeatableStatuses: Set<Int> = [400, 413, 415, 422]

    /// The `reason` of a 403 that is about this device and team, not about the secret (that one arrives
    /// as `APIError.deviceSecret`): a player who was taken off the team.
    private static let recognisedForbiddenReasons: Set<String> = ["removed"]
}

/// What this device knows about being on a team, for deciding whether a match tagged with it may be sent.
/// The server stores a match sent while this device isn't an active member without its team, and a
/// repeat strips the team from one already stored, so such a match waits.
public enum UploadTeamState: Equatable, Sendable {
    /// Known to be an active member.
    case active
    /// Asked to join, and the captain hasn't said yes yet.
    case waitingForApproval
    /// Was on the team before (a new id, a restored phone), and has to rejoin first.
    case needsRejoin
    /// Not known yet, or not asked yet.
    case unknown
    /// No membership here and no record that the team ended: held, never dropped, and the player decides.
    case notOnTeam
    /// Held back because the server keeps storing the match without its team under this membership: it is not sent again until the membership changes.
    case storedWithoutTeam
    /// The player left or deleted the team, or the server said removed, declined or closed: nothing
    /// waits for it any more. Only ever a recorded fact, never just the lack of a membership.
    case gone
}

extension UploadTeamState {
    /// Where this device stands with a team, from what the phone holds: its membership (nil when it
    /// isn't one here) and whether the server has confirmed it for this device's id.
    /// `isEnded`: the team was left, deleted, declined, removed or closed. Without a membership and
    /// without that record, the match is held (`notOnTeam`), not dropped.
    /// `isRejoining`: this phone became a new device and has to join the team again (`TeamRejoinState`).
    public static func standing(of membership: TeamMembership?, isConfirmed: Bool, isEnded: Bool = false,
                                isRejoining: Bool = false) -> UploadTeamState {
        guard let membership else { return isEnded ? .gone : .notOnTeam }
        if membership.isPending { return .waitingForApproval }
        if isConfirmed { return .active }
        if isRejoining { return .needsRejoin }
        // Known to the server once, but not for this id (or not since it was unconfirmed): joins again first.
        return membership.isKnownToServer == true ? .needsRejoin : .unknown
    }
}

extension UploadTeamState {
    /// The same, from what the phone holds for a team code a match carries: the code may be held under
    /// another one by now (`aliases`, old code to the one it is held under). A team found under either
    /// code counts, so a change of code half applied still finds it.
    public static func standing(ofTeam code: String, memberships: [TeamMembership], aliases: [String: String],
                                confirmed: [String], ended: [String], rejoin: TeamRejoinState = TeamRejoinState()) -> UploadTeamState {
        let key = aliases[code] ?? code
        let membership = memberships.first { $0.code == key } ?? memberships.first { $0.code == code }
        let heldAs = membership?.code ?? key
        return standing(of: membership, isConfirmed: confirmed.contains(heldAs),
                        isEnded: ended.contains(code) || ended.contains(key),
                        isRejoining: rejoin.needsRejoining(heldAs, confirmed: confirmed))
    }
}

/// What to tell a player about matches that are waiting for a team to take them.
public enum HeldMatchesMessage: Equatable, Sendable {
    /// "3 matches will be sent when your captain approves you."
    case afterApproval(Int)
    /// "3 matches are waiting for your team to let you back in."
    case backIn(Int)
    /// "3 matches will be sent when Match Tracks has checked your team."
    case afterCheck(Int)
    /// "3 matches were stored without their team, so they stay on this iPhone."
    case storedWithoutTeam(Int)
    /// "3 matches are waiting for a team you're no longer on." They are never sent without a team; the player can let them go.
    case noLongerOnTeam(Int)

    public var count: Int {
        switch self {
        case .afterApproval(let n), .backIn(let n), .afterCheck(let n), .storedWithoutTeam(let n), .noLongerOnTeam(let n): n
        }
    }

    /// Every code a team's matches may carry: the code it is held under, the invite code, and an old code
    /// (`aliases`, old to current). `membership` is nil for a team the player has left.
    public static func codes(ofTeam code: String, membership: TeamMembership?, aliases: [String: String]) -> Set<String> {
        let current = membership?.code ?? code
        return Set([current, code, membership?.joinCode, membership?.codeToShare].compactMap { $0 }
                   + aliases.filter { $0.value == current }.map(\.key))
    }

    /// The held matches of one team, whichever of its codes they carry. Nil when none.
    public static func message(forTeam membership: TeamMembership, held: [String: (state: UploadTeamState, count: Int)],
                               aliases: [String: String]) -> HeldMatchesMessage? {
        let codes = codes(ofTeam: membership.code, membership: membership, aliases: aliases)
        let found = held.filter { code, _ in codes.contains { $0.caseInsensitiveCompare(code) == .orderedSame } }
        guard let first = found.values.first else { return nil }
        let total = found.values.filter { $0.state == first.state }.reduce(0) { $0 + $1.count }
        return message(for: first.state, count: total)
    }

    /// Nil when there is nothing to say: none waiting, or active, or gone.
    public static func message(for state: UploadTeamState, count: Int) -> HeldMatchesMessage? {
        guard count > 0 else { return nil }
        switch state {
        case .waitingForApproval: return .afterApproval(count)
        case .needsRejoin: return .backIn(count)
        case .unknown: return .afterCheck(count)
        case .notOnTeam: return .noLongerOnTeam(count)
        case .storedWithoutTeam: return .storedWithoutTeam(count)
        case .active, .gone: return nil
        }
    }
}

/// A durable, retrying upload queue. Every post is written to disk first (one JSON file per
/// `PendingUpload` under `{directory}/uploads/`) so nothing is lost if the app is killed offline;
/// `flush()` drains everything due through `APIClient` with exponential backoff on failure.
///
/// A refused upload is kept but not sent again by the build that saw it refused; the next build tries
/// it once more. `refusedCount` says how many are waiting like that.
///
/// Thread-safe: the in-memory `pending` snapshot is guarded by an `NSLock`, and a file is written
/// or removed only while that lock is held, so a slow write can never bring back an item that was
/// discarded meanwhile. Only one `flush()` runs at a time.
public final class UploadQueue {
    private let directory: URL
    private let reissueField: @Sendable (UUID, UUID) async -> FieldModel?
    private let client: APIPerforming
    private let breaker: CircuitBreaker
    private let appBuild: String
    private let isAllowed: @Sendable (PendingUpload.Kind) -> Bool
    private let teamState: @Sendable (String) -> UploadTeamState
    private let didComeBackUntagged: @Sendable (String) -> Void
    private let didDropMatch: @Sendable (UUID) -> Void
    private let membershipToken: @Sendable (String) -> String?
    private let lock = NSLock()
    private var storage: [PendingUpload] = []
    private var isFlushing = false
    private var flushWasRequestedAgain = false
    private var isSuspended = false
    private var suspensionWaiters: [CheckedContinuation<Void, Never>] = []

    /// Backoff is capped at six hours.
    private static let maximumBackoff: TimeInterval = 21600

    /// The id every field batch is queued under, so uploading fields again while offline adds to the
    /// batch waiting instead of queueing the list once more.
    static let fieldsBatchID = UUID(uuidString: "00000000-0000-0000-0000-00000000F1E1")!

    /// A second refusal counts only from another build, or at least this long after the first.
    private static let refusalConfirmationDelay: TimeInterval = 86400

    /// - Parameters:
    ///   - breaker: the transport circuit breaker to consult before dispatching. Pass a
    ///     shared instance so other paths on the same host (e.g. the live relay) trip together.
    ///   - appBuild: which build this is, so a refused upload is tried once more by each new one.
    ///   - isAllowed: asked again just before each upload goes out. What the player has since said no
    ///     to is dropped, not sent.
    ///   - teamState: asked before a match with a team code goes out. Only `active` sends; a match that
    ///     waits stays on disk, takes no backoff and isn't counted as waiting on the network.
    ///   - didComeBackUntagged: told when the server stored a match without its team, so the caller
    ///     can mark the membership unconfirmed (which holds the match until it is confirmed again).
    ///   - didDropMatch: told when a match is dropped because its team is gone, so the caller can stop
    ///     counting it as sent.
    ///   - membershipToken: names this device's membership of a team, and changes when the membership does
    ///     (it was joined again, or under another id). A match the server stored without its team is sent
    ///     once more under a membership, and not again until the token changes.
    ///   - reissueField: asked for a field the server refused as another field or as taken (`different_field`,
    ///     `uuid_taken`), with its uuid and the new one: the caller keeps it under the new uuid everywhere (saving
    ///     the new before deleting the old) and returns it, or returns nil, and it is sent once more.
    ///     The pair is written down first, and matches waiting or arriving later follow it.
    public init(directory: URL, client: APIPerforming, breaker: CircuitBreaker = CircuitBreaker(),
                appBuild: String = AppVersion.current,
                isAllowed: @escaping @Sendable (PendingUpload.Kind) -> Bool = { _ in true },
                teamState: @escaping @Sendable (String) -> UploadTeamState = { _ in .active },
                didComeBackUntagged: @escaping @Sendable (String) -> Void = { _ in },
                reissueField: @escaping @Sendable (UUID, UUID) async -> FieldModel? = { _, _ in nil },
                didDropMatch: @escaping @Sendable (UUID) -> Void = { _ in },
                membershipToken: @escaping @Sendable (String) -> String? = { _ in nil }) {
        self.membershipToken = membershipToken
        self.reissueField = reissueField
        self.didDropMatch = didDropMatch
        self.teamState = teamState
        self.didComeBackUntagged = didComeBackUntagged
        self.directory = directory.appendingPathComponent("uploads", isDirectory: true)
        self.client = client
        self.breaker = breaker
        self.appBuild = appBuild
        self.isAllowed = isAllowed
        loadPersisted()
    }

    /// Snapshot of everything currently queued (thread-safe), refused uploads included.
    public var pending: [PendingUpload] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    /// How many uploads will still be tried: everything queued except what the server refused to this build.
    public var retryableCount: Int {
        forgetTokens()
        lock.lock()
        let items = storage.filter { $0.isDue(inBuild: appBuild) }
        lock.unlock()
        return items.filter { heldState(of: $0) == nil }.count
    }

    /// How many matches wait for each team to take this device, and in which state it is. Not
    /// included in `retryableCount`: trying again can't send them.
    public var heldMatches: [String: (state: UploadTeamState, count: Int)] {
        forgetTokens()
        var held: [String: (state: UploadTeamState, count: Int)] = [:]
        for item in pending where item.kind == .match && item.refusal == nil {
            guard let state = heldState(of: item), let code = item.teamCode else { continue }
            held[code] = (state, (held[code]?.count ?? 0) + 1)
        }
        return held
    }

    /// The state of the team a waiting match is tagged with, or nil when nothing holds it.
    private func heldState(of item: PendingUpload) -> UploadTeamState? {
        guard item.kind == .match, let code = item.teamCode else { return nil }
        let state = teamState(code)
        // Active, yet kept back because the server keeps storing it without its team.
        if state == .active, isKeptBackAsUntagged(item, code: code) { return .storedWithoutTeam }
        return state == .active || state == .gone ? nil : state
    }

    private func isKeptBackAsUntagged(_ item: PendingUpload, code: String) -> Bool {
        item.untaggedTimes >= 2 && item.untaggedUnder == token(for: code)
    }

    /// The membership token of a team, read once for each pass over the queue: it reads the Keychain, and a queue can hold hundreds of matches.
    private var tokenCache: [String: String] = [:]

    private func token(for code: String) -> String {
        lock.lock()
        let known = tokenCache[code]
        lock.unlock()
        if let known { return known }
        let read = membershipToken(code) ?? ""
        lock.lock()
        tokenCache[code] = read
        lock.unlock()
        return read
    }

    private func forgetTokens() {
        lock.lock()
        tokenCache = [:]
        lock.unlock()
    }

    /// The team has confirmed this device: what waited for it is due at the next flush.
    public func release(teamCode: String) {
        forgetTokens()
        for var item in pending where item.kind == .match && item.teamCode == teamCode && !isKeptBackAsUntagged(item, code: teamCode) {
            item.nextAttempt = Date(timeIntervalSince1970: 0)
            update(item)
        }
    }

    /// How many uploads the server has refused and this build won't send again.
    public var refusedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage.filter { !$0.isDue(inBuild: appBuild) }.count
    }

    // MARK: Enqueue

    /// Queue a match upload. Keyed by the match uuid, so re-enqueuing the same match replaces the
    /// prior entry (idempotent with the backend's upsert-by-uuid semantics).
    public func enqueue(match: MatchPayload) throws {
        var match = match
        match.fieldUUID = match.fieldUUID.map(currentFieldUUID)
        let data = try Self.payloadEncoder.encode(match)
        try persist(PendingUpload(id: match.uuid, kind: .match, payloadJSON: data))
    }

    /// Queue fields to upload. They join the batch already waiting (a field uploaded again replaces
    /// its earlier copy), so a phone that is offline for a while queues one batch, not one per try.
    public func enqueue(fields: [FieldModel]) throws {
        let existing = pending.first { $0.id == Self.fieldsBatchID }
        let waiting = existing.flatMap { try? Self.payloadDecoder.decode([FieldModel].self, from: $0.payloadJSON) } ?? []
        let incomingIDs = Set(fields.map(\.id))
        let data = try Self.payloadEncoder.encode(waiting.filter { !incomingIDs.contains($0.id) } + fields)
        if existing?.payloadJSON == data { return }
        try persist(PendingUpload(id: Self.fieldsBatchID, kind: .fields, payloadJSON: data))
    }

    /// Matches waiting under `oldCode` go to `newCode` instead, after the server renamed the team, so
    /// they don't make a second team under the old code.
    public func replaceTeamCode(_ oldCode: String, with newCode: String) {
        for item in pending where item.kind == .match {
            guard item.teamCode == oldCode,
                  var payload = try? Self.payloadDecoder.decode(MatchPayload.self, from: item.payloadJSON) else { continue }
            payload.teamCode = newCode
            guard let data = try? Self.payloadEncoder.encode(payload) else { continue }
            var updated = item
            updated.payloadJSON = data
            update(updated)
        }
    }

    /// Matches waiting that name the field `old` name `new` instead.
    func replaceFieldUUID(_ old: UUID, with new: UUID) {
        for item in pending where item.kind == .match {
            guard var payload = try? Self.payloadDecoder.decode(MatchPayload.self, from: item.payloadJSON),
                  payload.fieldUUID == old else { continue }
            payload.fieldUUID = new
            guard let data = try? Self.payloadEncoder.encode(payload) else { continue }
            var updated = item
            updated.payloadJSON = data
            update(updated)
        }
    }

    /// Fields given a new uuid, old to new. Kept for good: a match that turns up later under the old one follows it.
    public var fieldReissues: [UUID: UUID] {
        lock.lock()
        defer { lock.unlock() }
        return readReissues()
    }

    /// The uuid a field is under now: a match never goes out under one that was refused.
    func currentFieldUUID(_ id: UUID) -> UUID {
        let reissues = fieldReissues
        var current = id
        for _ in 0..<reissues.count + 1 { guard let next = reissues[current] else { break }; current = next }
        return current
    }

    private var fieldReissuesFile: URL { directory.appendingPathComponent("field-reissues.json") }

    private func readReissues() -> [UUID: UUID] {
        guard let data = try? Data(contentsOf: fieldReissuesFile),
              let strings = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return Dictionary(strings.compactMap { pair in UUID(uuidString: pair.key).flatMap { old in UUID(uuidString: pair.value).map { (old, $0) } } },
                          uniquingKeysWith: { first, _ in first })
    }

    private func writeReissues(_ reissues: [UUID: UUID]) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let strings = Dictionary(uniqueKeysWithValues: reissues.map { ($0.key.uuidString, $0.value.uuidString) })
        if let data = try? JSONEncoder().encode(strings) { try? data.write(to: fieldReissuesFile, options: .atomic) }
    }

    private func recordReissue(_ old: UUID, as new: UUID) {
        lock.lock()
        defer { lock.unlock() }
        writeReissues(readReissues().merging([old: new]) { _, new in new })
    }

    private func forgetReissue(_ old: UUID) {
        lock.lock()
        defer { lock.unlock() }
        var all = readReissues()
        all[old] = nil
        writeReissues(all)
    }

    /// Drops everything waiting, for somebody who wants nothing more sent.
    public func discardAll() {
        lock.lock()
        defer { lock.unlock() }
        for item in storage { try? FileManager.default.removeItem(at: fileURL(for: item.id)) }
        storage.removeAll()
    }

    /// Drops everything of one kind waiting, such as fields for somebody who has stopped sharing them.
    public func discard(kind: PendingUpload.Kind) {
        lock.lock()
        defer { lock.unlock() }
        for item in storage where item.kind == kind { try? FileManager.default.removeItem(at: fileURL(for: item.id)) }
        storage.removeAll { $0.kind == kind }
    }

    /// The team codes of the matches waiting.
    public var queuedMatchTeamCodes: Set<String> {
        Set(pending.filter { $0.kind == .match }.compactMap(\.teamCode))
    }

    /// How many matches wait to go to a team, under any of its codes: held or not. Matches the server
    /// already stored without the team are not counted: they were sent.
    public func waitingMatchCount(teamCodes: Set<String>) -> Int {
        forgetTokens()
        return pending.filter { item in
            item.kind == .match && Self.carries(item, anyOf: teamCodes) && heldState(of: item) != .storedWithoutTeam
        }.count
    }

    private static func carries(_ item: PendingUpload, anyOf codes: Set<String>) -> Bool {
        guard let code = item.teamCode else { return false }
        return codes.contains { $0.caseInsensitiveCompare(code) == .orderedSame }
    }

    /// Drops matches waiting to go to a team, under any of its codes, for somebody who has left it.
    public func discardMatches(teamCodes: Set<String>) {
        for item in pending where item.kind == .match {
            guard Self.carries(item, anyOf: teamCodes),
                  let payload = try? Self.payloadDecoder.decode(MatchPayload.self, from: item.payloadJSON) else { continue }
            remove(id: item.id)
            didDropMatch(payload.uuid)
        }
    }

    /// Drops the matches waiting under these uuids, for matches the player has deleted. A send already on its way
    /// doesn't bring one back or keep it: whatever it finds afterwards, it only changes items that are still queued.
    public func discardMatches(ids: Set<UUID>) {
        lock.lock()
        defer { lock.unlock() }
        for item in storage where item.kind == .match && ids.contains(item.id) { try? FileManager.default.removeItem(at: fileURL(for: item.id)) }
        storage.removeAll { $0.kind == .match && ids.contains($0.id) }
    }

    /// Drops the matches waiting that the player has deleted, by what `isDeleted` says of their uuid. For a queue that
    /// starts after a match was deleted while there was none, or by an earlier build.
    public func discardDeletedMatches(_ isDeleted: (UUID) -> Bool) {
        let ids = Set(pending.filter { $0.kind == .match && isDeleted($0.id) }.map(\.id))
        if !ids.isEmpty { discardMatches(ids: ids) }
    }

    // MARK: Suspending

    /// Stops sending, and returns once nothing is on its way: no request is in flight afterwards and
    /// `flush()` sends nothing until `resume()`. Queued items stay put. For the moments an upload
    /// would undo what the player has just asked for, such as deleting what the server holds.
    public func suspend() async {
        await withCheckedContinuation { continuation in
            if !markSuspended(waiting: continuation) { continuation.resume() }
        }
    }

    /// Stops new sends at once, without waiting for one that is already on its way.
    public func stopSending() {
        lock.lock()
        defer { lock.unlock() }
        isSuspended = true
    }

    public func resume() {
        lock.lock()
        defer { lock.unlock() }
        isSuspended = false
    }

    /// Whether `continuation` was kept to be resumed once the running flush ends.
    private func markSuspended(waiting continuation: CheckedContinuation<Void, Never>) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        isSuspended = true
        guard isFlushing else { return false }
        suspensionWaiters.append(continuation)
        return true
    }

    // MARK: Flush

    /// Attempts every due item (`nextAttempt <= now`) serially, oldest first. Success removes the
    /// item and its file; failure bumps `attempts`, schedules the next attempt with exponential
    /// backoff (`60 * 2^attempts` seconds, capped at 6 h), and records `lastError`. A payload the
    /// server definitively refuses (see `UploadFailurePolicy`) is kept, marked, and not sent again.
    ///
    /// Only one flush runs at a time. A call made while another is running returns at once; the
    /// running one goes round again before it finishes, so what was queued meanwhile still goes.
    /// - Returns: the number of items still to be tried afterward.
    @discardableResult
    public func flush() async -> Int {
        guard beginFlush() else { return retryableCount }
        repeat {
            forgetTokens()
            await sendDueItems()
        } while continueFlushing()
        return retryableCount
    }

    private func sendDueItems() async {
        // Endpoint tripped the breaker recently: leave everything queued and try again after the
        // cooldown rather than firing a fresh storm of doomed connections.
        guard breaker.allowsRequest() else { return }
        for due in dueItems(asOf: Date()) {
            // A transport failure mid-flush trips the breaker; stop hammering the rest immediately.
            guard breaker.allowsRequest(), !suspended, !Task.isCancelled else { break }
            // Dropped since the flush began (its player left the team) or queued again since: what is queued now is sent.
            guard let item = queuedItem(due.id) else { continue }
            // Said no to since it was queued.
            guard isAllowed(item.kind) else {
                remove(id: item.id)
                continue
            }
            if item.kind == .match, let code = item.teamCode {
                switch teamState(code) {
                case .active:
                    // Stored without its team once under this membership: not again until it changes.
                    if isKeptBackAsUntagged(item, code: code) { continue }
                // Declined or removed: the match stays on the phone and nothing is sent.
                case .gone:
                    remove(id: item.id)
                    // No longer marked as sent, so a later join sends it under the usual rules.
                    if let payload = try? Self.payloadDecoder.decode(MatchPayload.self, from: item.payloadJSON) { didDropMatch(payload.uuid) }
                    continue
                // Waits on disk, without a backoff.
                case .waitingForApproval, .needsRejoin, .unknown, .notOnTeam, .storedWithoutTeam: continue
                }
            }
            var renewedFields: [FieldModel] = [], busyFields: [FieldModel] = []
            do {
                switch item.kind {
                case .match:
                    let payload = try Self.payloadDecoder.decode(MatchPayload.self, from: item.payloadJSON)
                    let result = try await client.perform { try await $0.post(matches: [payload]) }
                    if let code = payload.teamCode, result.untaggedSessions.contains(where: { $0.caseInsensitiveCompare(payload.uuid.uuidString) == .orderedSame }) {
                        // Stored without its team: kept, and held until this device is a member again.
                        let token = self.token(for: code)
                        var marked = item
                        marked.untaggedTimes = item.untaggedUnder == token ? item.untaggedTimes + 1 : 1
                        marked.untaggedUnder = token
                        // Queued again while it was on its way: the newer one is not what the server stored, and is sent next.
                        guard update(marked, ifStillSent: item) else { continue }
                        // The first time under a membership it is joined again and sent once more; after that it waits for a new one.
                        if marked.untaggedTimes == 1 { didComeBackUntagged(code) }
                        if teamState(code) == .active { postpone(id: item.id, whileSending: item.payloadJSON) }
                        continue
                    }
                case .fields:
                    let fields = try Self.payloadDecoder.decode([FieldModel].self, from: item.payloadJSON)
                    let result = try await client.perform { try await $0.post(fields: fields) }
                    renewedFields = await newUUIDs(for: result.rejectedFields)
                    let busy = Set(result.rejectedFields.filter { FieldRefusal.isOnlyForNow(reason: $0.reason) }.compactMap { UUID(uuidString: $0.id) })
                    busyFields = fields.filter { busy.contains($0.id) }
                }
                breaker.recordSuccess()
                // An item queued again with other content while this was on its way keeps the newer content.
                removeAfterSend(item, renewed: renewedFields, busy: busyFields)
            } catch {
                // Cut short (a background task ran out of time): not the server's doing, so no backoff.
                if Task.isCancelled { break }
                breaker.recordFailure(transportLevel: CircuitBreaker.isTransportFailure(error))
                recordFailure(id: item.id, error: error, whileSending: item.payloadJSON)
            }
        }
    }

    /// A field the server refused as another field or as taken is sent once more under a new uuid; if that is
    /// refused too, it stops there. Other refusals are final, except one that is only for now (see `FieldRefusal`).
    private func newUUIDs(for rejected: [RejectedUpload]) async -> [FieldModel] {
        var renewedFields: [FieldModel] = []
        for field in rejected where FieldRefusal.mayBeSentUnderANewUUID(reason: field.reason) {
            guard let old = UUID(uuidString: field.id) else { continue }
            guard !reissuedFieldIDs.contains(old) else {
                MatchLog.info("field \(field.id) was refused again under a new uuid: not sent again", category: "upload")
                continue
            }
            // Refused again while the batch it was in went round once more: it has its new uuid already, and the pair stays.
            guard fieldReissues[old] == nil else { continue }
            let new = UUID()
            recordReissue(old, as: new)
            if let renewed = await completeReissue(of: old, as: new) { renewedFields.append(renewed) }
        }
        return renewedFields
    }

    /// Saves the field under its new uuid, and has the matches follow it. Without a field, the pair is forgotten.
    private func completeReissue(of old: UUID, as new: UUID) async -> FieldModel? {
        guard let renewed = await reissueField(old, new) else {
            forgetReissue(old)
            return nil
        }
        replaceFieldUUID(old, with: renewed.id)
        rememberReissued(renewed.id)
        return renewed
    }

    /// After a crash between noting a field's new uuid and saving it, the new uuid has no field: saves it again
    /// from the old one, and queues it to be sent.
    /// - Parameter fieldIDs: the uuids of the fields saved now.
    public func finishInterruptedReissues(fieldIDs: Set<UUID>) async {
        var renewedFields: [FieldModel] = []
        for (old, new) in fieldReissues where fieldIDs.contains(old) && !fieldIDs.contains(new) && !reissuedFieldIDs.contains(new) {
            if let renewed = await completeReissue(of: old, as: new) { renewedFields.append(renewed) }
        }
        if !renewedFields.isEmpty { try? enqueue(fields: renewedFields) }
    }

    private var reissuedFieldIDs: Set<UUID> {
        lock.lock()
        defer { lock.unlock() }
        return Set(((try? String(contentsOf: reissuedFieldsFile, encoding: .utf8)) ?? "").split(separator: "\n").compactMap { UUID(uuidString: String($0)) })
    }

    private var reissuedFieldsFile: URL { directory.appendingPathComponent("reissued-fields.txt") }

    private func rememberReissued(_ id: UUID) {
        let all = reissuedFieldIDs.union([id])
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? all.map(\.uuidString).sorted().joined(separator: "\n").write(to: reissuedFieldsFile, atomically: true, encoding: .utf8)
    }

    private func beginFlush() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if isFlushing {
            flushWasRequestedAgain = true
            return false
        }
        guard !isSuspended else { return false }
        isFlushing = true
        return true
    }

    /// Whether to go round again; otherwise the flush is over, and anybody waiting on it is told.
    private func continueFlushing() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if flushWasRequestedAgain, !isSuspended {
            flushWasRequestedAgain = false
            return true
        }
        flushWasRequestedAgain = false
        isFlushing = false
        let waiters = suspensionWaiters
        suspensionWaiters = []
        waiters.forEach { $0.resume() }
        return false
    }

    private var suspended: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isSuspended
    }

    /// Due items (`nextAttempt <= now`, not refused by this build), oldest first. Synchronous so the lock never
    /// straddles an `await`.
    private func dueItems(asOf now: Date) -> [PendingUpload] {
        lock.lock()
        defer { lock.unlock() }
        return storage
            .filter { $0.isDue(inBuild: appBuild) && $0.nextAttempt <= now }
            .sorted { $0.nextAttempt < $1.nextAttempt }
    }

    /// Lets every waiting upload be tried at the next flush, whatever its backoff says.
    func makeDue() {
        lock.lock()
        defer { lock.unlock() }
        for index in storage.indices {
            storage[index].nextAttempt = Date(timeIntervalSince1970: 0)
            try? writeFile(storage[index])
        }
    }

    /// Not tried again at once, for a match the server keeps storing without its team although this
    /// device believes it is a member.
    private func postpone(id: UUID, whileSending sent: Data) {
        lock.lock()
        defer { lock.unlock() }
        guard let index = storage.firstIndex(where: { $0.id == id }), storage[index].payloadJSON == sent else { return }
        storage[index].nextAttempt = Date().addingTimeInterval(3600)
        try? writeFile(storage[index])
    }

    private func queuedItem(_ id: UUID) -> PendingUpload? {
        lock.lock()
        defer { lock.unlock() }
        return storage.first { $0.id == id }
    }

    // MARK: - Persistence

    private static let payloadEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        // The same content gives the same bytes, which is how a payload is told from a newer one.
        encoder.outputFormatting = .sortedKeys
        return encoder
    }()

    static let payloadDecoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    private func fileURL(for id: UUID) -> URL {
        directory.appendingPathComponent("\(id.uuidString).json")
    }

    private func persist(_ upload: PendingUpload) throws {
        lock.lock()
        defer { lock.unlock() }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try writeFile(upload)
        if let index = storage.firstIndex(where: { $0.id == upload.id }) {
            storage[index] = upload
        } else {
            storage.append(upload)
        }
    }

    /// Rewrites an item that is still queued. One that was dropped meanwhile stays dropped.
    private func update(_ upload: PendingUpload) {
        lock.lock()
        defer { lock.unlock() }
        guard let index = storage.firstIndex(where: { $0.id == upload.id }) else { return }
        storage[index] = upload
        try? writeFile(upload)
    }

    /// Callers hold the lock.
    private func writeFile(_ upload: PendingUpload) throws {
        let data = try Self.payloadEncoder.encode(upload)
        try data.write(to: fileURL(for: upload.id), options: .atomic)
    }

    private func remove(id: UUID) {
        lock.lock()
        defer { lock.unlock() }
        storage.removeAll { $0.id == id }
        try? FileManager.default.removeItem(at: fileURL(for: id))
    }

    /// Takes a sent item off the queue, unless it was queued again with other content meanwhile: that stays, due at once,
    /// and the running flush goes round again to send it.
    /// Fields to be sent again take the place of the batch that was sent, together with what was queued meanwhile:
    /// - Parameters:
    ///   - renewed: under a new uuid, at the next flush.
    ///   - busy: the server can't take them just now. The batch goes in a minute at the earliest, and a copy queued
    ///     meanwhile stays as it is.
    private func removeAfterSend(_ sent: PendingUpload, renewed: [FieldModel] = [], busy: [FieldModel] = []) {
        lock.lock()
        defer { lock.unlock() }
        guard let index = storage.firstIndex(where: { $0.id == sent.id }) else { return }
        let queuedMeanwhile = storage[index].payloadJSON == sent.payloadJSON ? nil : storage[index]
        if !renewed.isEmpty || !busy.isEmpty {
            let waiting = queuedMeanwhile.flatMap { try? Self.payloadDecoder.decode([FieldModel].self, from: $0.payloadJSON) } ?? []
            let renewedIDs = Set(renewed.map(\.id))
            var fields = waiting.filter { !renewedIDs.contains($0.id) } + renewed
            let ids = Set(fields.map(\.id))
            fields += busy.filter { !ids.contains($0.id) }
            if let data = try? Self.payloadEncoder.encode(fields) {
                storage[index] = PendingUpload(id: sent.id, kind: .fields, payloadJSON: data,
                                               nextAttempt: Date().addingTimeInterval(busy.isEmpty ? 0 : 60))
                try? writeFile(storage[index])
                if queuedMeanwhile != nil { flushWasRequestedAgain = true }
                return
            }
        }
        guard queuedMeanwhile == nil else {
            storage[index].nextAttempt = Date(timeIntervalSince1970: 0)
            try? writeFile(storage[index])
            flushWasRequestedAgain = true
            return
        }
        storage.remove(at: index)
        try? FileManager.default.removeItem(at: fileURL(for: sent.id))
    }

    /// Like `update`, but only while the queue still holds the payload that was sent.
    /// - Returns: whether it did.
    private func update(_ upload: PendingUpload, ifStillSent sent: PendingUpload) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let index = storage.firstIndex(where: { $0.id == upload.id }) else { return false }
        guard storage[index].payloadJSON == sent.payloadJSON else {
            flushWasRequestedAgain = true
            return false
        }
        storage[index] = upload
        try? writeFile(upload)
        return true
    }

    /// - Parameter sent: the payload that was on its way. A failure says nothing about newer content queued meanwhile.
    private func recordFailure(id: UUID, error: Error, whileSending sent: Data) {
        lock.lock()
        defer { lock.unlock() }
        guard let index = storage.firstIndex(where: { $0.id == id }), storage[index].payloadJSON == sent else { return }
        var item = storage[index]
        let now = Date()
        // Registration is stopped, or this device can't be used: nothing was sent, and nothing is held against the upload.
        if Self.isNoReasonToWait(error) { return }
        if Self.isNotTheUploadsFault(error) {
            // The server is busy erasing: the upload waits a while, and the wait isn't held against it.
            item.nextAttempt = now.addingTimeInterval(Self.waitWhenNotTheUploadsFault)
            storage[index] = item
            try? writeFile(item)
            return
        }
        item.attempts += 1
        item.lastError = String(describing: error)
        if let refusal = UploadFailurePolicy.refusal(for: error), isSettled(&item, by: refusal, now: now) {
            MatchLog.error("upload \(id.uuidString) refused (\(refusal.reason)); kept on this device, not sent again until the next update", category: "upload")
        } else {
            // A server that says how long to leave it alone is believed, if that is longer than our own backoff.
            let backoff = min(60 * pow(2, Double(item.attempts)), Self.maximumBackoff)
            item.nextAttempt = now.addingTimeInterval(max(backoff, (error as? APIError)?.retryAfter ?? 0))
        }
        storage[index] = item
        try? writeFile(item)
    }

    /// Failures that say nothing about the upload itself, so no attempt is counted for it.
    static func isNotTheUploadsFault(_ error: Error) -> Bool {
        if case APIError.erasureInProgress = error { return true }
        // Nothing reached the server: it was held back here, or there was no network at all.
        switch error as? DeviceRegistrationError {
        case .backingOff?, .notPermitted?, .unsupported?, .keychainLocked?: return true
        default: break
        }
        return DeviceRegistrationBackoffPolicy.isNoNetwork(error)
    }

    /// Registration was stopped, the identity changed or the device was revoked: it ends only when the
    /// player or an update changes it, so the upload gets neither an attempt nor a wait.
    static func isNoReasonToWait(_ error: Error) -> Bool {
        switch error as? DeviceRegistrationError {
        case .stopped?, .updateNeeded?, .identityChanged?, .revoked?: return true
        default: return false
        }
    }

    private static let waitWhenNotTheUploadsFault: TimeInterval = 60

    /// Marks `item` refused if this refusal settles it; otherwise only notes it, and the item is retried.
    private func isSettled(_ item: inout PendingUpload, by refusal: UploadRefusal, now: Date) -> Bool {
        if case .needsRepeating = refusal, item.refusal == nil {
            // Refused before, from another build or a day ago: this is the second time.
            let isRepeat = item.refusalCount >= 1 && (item.refusedInBuild != appBuild
                || item.refusedAt.map { now.timeIntervalSince($0) >= Self.refusalConfirmationDelay } ?? true)
            guard isRepeat else {
                if item.refusalCount == 0 {
                    item.refusalCount = 1
                    item.refusedAt = now
                    item.refusedInBuild = appBuild
                }
                return false
            }
        }
        item.refusal = refusal.reason
        item.refusalCount += 1
        item.refusedAt = now
        item.refusedInBuild = appBuild
        return true
    }

    private func loadPersisted() {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        var loaded: [PendingUpload] = []
        for file in files where file.pathExtension == "json" {
            if let data = try? Data(contentsOf: file),
               let upload = try? Self.payloadDecoder.decode(PendingUpload.self, from: data) {
                loaded.append(upload)
            }
        }
        loaded = clearingBackoffsFromAnEarlierBuild(loaded)
        loaded.sort { $0.nextAttempt < $1.nextAttempt }
        lock.lock()
        storage = loaded
        lock.unlock()
    }

    /// A wait an earlier build set is not this build's: the first time a build runs, everything queued
    /// is due, and the waits it sets itself are kept from then on.
    private func clearingBackoffsFromAnEarlierBuild(_ loaded: [PendingUpload]) -> [PendingUpload] {
        let marker = directory.appendingPathComponent("build")
        guard (try? String(contentsOf: marker, encoding: .utf8)) != appBuild else { return loaded }
        let cleared = loaded.map { item -> PendingUpload in
            var item = item
            item.nextAttempt = Date(timeIntervalSince1970: 0)
            try? writeFile(item)
            return item
        }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? appBuild.write(to: marker, atomically: true, encoding: .utf8)
        return cleared
    }
}

/// What the server's refusal of a field means for sending it again.
public enum FieldRefusal {
    /// Once more under a new uuid: the server has another field under this one, or the uuid is taken.
    public static func mayBeSentUnderANewUUID(reason: String) -> Bool {
        reason == "different_field" || reason == "uuid_taken"
    }

    /// The same field again later, under the same uuid: the server can't take it just now.
    public static func isOnlyForNow(reason: String) -> Bool {
        reason == "field_busy"
    }
}
