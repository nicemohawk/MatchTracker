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
    public var payloadJSON: Data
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

    public enum Kind: String, Codable, Sendable { case match, fields }

    public init(id: UUID, kind: Kind, payloadJSON: Data, attempts: Int = 0,
                nextAttempt: Date = Date(), lastError: String? = nil, refusal: String? = nil,
                refusalCount: Int = 0, refusedAt: Date? = nil, refusedInBuild: String? = nil) {
        self.id = id
        self.kind = kind
        self.payloadJSON = payloadJSON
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
                  refusedInBuild: try values.decodeIfPresent(String.self, forKey: .refusedInBuild))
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
    private let client: APIPerforming
    private let breaker: CircuitBreaker
    private let appBuild: String
    private let isAllowed: @Sendable (PendingUpload.Kind) -> Bool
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
    public init(directory: URL, client: APIPerforming, breaker: CircuitBreaker = CircuitBreaker(),
                appBuild: String = AppVersion.current,
                isAllowed: @escaping @Sendable (PendingUpload.Kind) -> Bool = { _ in true }) {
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
        lock.lock()
        defer { lock.unlock() }
        return storage.filter { $0.isDue(inBuild: appBuild) }.count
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
            guard var payload = try? Self.payloadDecoder.decode(MatchPayload.self, from: item.payloadJSON),
                  payload.teamCode == oldCode else { continue }
            payload.teamCode = newCode
            guard let data = try? Self.payloadEncoder.encode(payload) else { continue }
            var updated = item
            updated.payloadJSON = data
            update(updated)
        }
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

    /// Drops matches waiting to go to a team, for somebody who has left it.
    public func discardMatches(teamCode: String) {
        for item in pending where item.kind == .match {
            guard let payload = try? Self.payloadDecoder.decode(MatchPayload.self, from: item.payloadJSON),
                  payload.teamCode == teamCode else { continue }
            remove(id: item.id)
        }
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
            await sendDueItems()
        } while continueFlushing()
        return retryableCount
    }

    private func sendDueItems() async {
        // Endpoint tripped the breaker recently: leave everything queued and try again after the
        // cooldown rather than firing a fresh storm of doomed connections.
        guard breaker.allowsRequest() else { return }
        for item in dueItems(asOf: Date()) {
            // A transport failure mid-flush trips the breaker; stop hammering the rest immediately.
            guard breaker.allowsRequest(), !suspended, !Task.isCancelled else { break }
            // Dropped since the flush began: its player left the team.
            guard isQueued(item.id) else { continue }
            // Said no to since it was queued.
            guard isAllowed(item.kind) else {
                remove(id: item.id)
                continue
            }
            do {
                switch item.kind {
                case .match:
                    let payload = try Self.payloadDecoder.decode(MatchPayload.self, from: item.payloadJSON)
                    try await client.perform { try await $0.post(matches: [payload]) }
                case .fields:
                    let fields = try Self.payloadDecoder.decode([FieldModel].self, from: item.payloadJSON)
                    try await client.perform { try await $0.post(fields: fields) }
                }
                breaker.recordSuccess()
                remove(id: item.id)
            } catch {
                // Cut short (a background task ran out of time): not the server's doing, so no backoff.
                if Task.isCancelled { break }
                breaker.recordFailure(transportLevel: CircuitBreaker.isTransportFailure(error))
                recordFailure(id: item.id, error: error)
            }
        }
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

    private func isQueued(_ id: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return storage.contains { $0.id == id }
    }

    // MARK: - Persistence

    private static let payloadEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let payloadDecoder: JSONDecoder = {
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

    private func recordFailure(id: UUID, error: Error) {
        lock.lock()
        defer { lock.unlock() }
        guard let index = storage.firstIndex(where: { $0.id == id }) else { return }
        var item = storage[index]
        let now = Date()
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
        loaded.sort { $0.nextAttempt < $1.nextAttempt }
        lock.lock()
        storage = loaded
        lock.unlock()
    }
}
