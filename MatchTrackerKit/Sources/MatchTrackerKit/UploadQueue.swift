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
    /// Why the server definitively turned this payload away, once it has. A refused upload stays on
    /// disk but is never sent again.
    public var refusal: String?

    public enum Kind: String, Codable, Sendable { case match, fields }

    public init(id: UUID, kind: Kind, payloadJSON: Data, attempts: Int = 0,
                nextAttempt: Date = Date(), lastError: String? = nil, refusal: String? = nil) {
        self.id = id
        self.kind = kind
        self.payloadJSON = payloadJSON
        self.attempts = attempts
        self.nextAttempt = nextAttempt
        self.lastError = lastError
        self.refusal = refusal
    }
}

/// Which failures are worth another try. A server that says a payload is malformed or too large will
/// say so again; one that is busy, unreachable, or doesn't yet accept this device's secret won't.
public enum UploadFailurePolicy {
    /// What to say when the server refuses for good, or nil when trying again later may work.
    public static func refusal(for error: Error) -> String? {
        if error is DecodingError { return "payload can't be read" }
        switch error as? APIError {
        case .httpStatus(let status), .rejected(let status, _):
            guard permanentStatuses.contains(status) else { return nil }
            if case .rejected(_, let reason?) = error as? APIError { return "HTTP \(status) (\(reason))" }
            return "HTTP \(status)"
        default:
            return nil
        }
    }

    /// 401 and 408/429/5xx are left out on purpose: a secret can be mended, and a busy server recovers.
    /// A 403 that isn't about the device secret (that one arrives as `APIError.deviceSecret`) is the
    /// server saying this device may not send this, such as to a team it has left.
    private static let permanentStatuses: Set<Int> = [400, 403, 413, 415, 422]
}

/// A durable, retrying upload queue. Every post is written to disk first (one JSON file per
/// `PendingUpload` under `{directory}/uploads/`) so nothing is lost if the app is killed offline;
/// `flush()` drains everything due through `APIClient` with exponential backoff on failure.
///
/// Thread-safe: the in-memory `pending` snapshot is guarded by an `NSLock`, and a file is written
/// or removed only while that lock is held, so a slow write can never bring back an item that was
/// discarded meanwhile. Only one `flush()` runs at a time.
public final class UploadQueue {
    private let directory: URL
    private let client: APIPerforming
    private let breaker: CircuitBreaker
    private let lock = NSLock()
    private var storage: [PendingUpload] = []
    private var isFlushing = false
    private var flushWasRequestedAgain = false
    private var isSuspended = false
    private var suspensionWaiters: [CheckedContinuation<Void, Never>] = []

    /// Backoff is capped at six hours.
    private static let maximumBackoff: TimeInterval = 21600

    /// - Parameter breaker: the transport circuit breaker to consult before dispatching. Pass a
    ///   shared instance so other paths on the same host (e.g. the live relay) trip together.
    public init(directory: URL, client: APIPerforming, breaker: CircuitBreaker = CircuitBreaker()) {
        self.directory = directory.appendingPathComponent("uploads", isDirectory: true)
        self.client = client
        self.breaker = breaker
        loadPersisted()
    }

    /// Snapshot of everything currently queued (thread-safe), refused uploads included.
    public var pending: [PendingUpload] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    /// How many uploads will still be tried: everything queued except what the server refused.
    public var retryableCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage.filter { $0.refusal == nil }.count
    }

    // MARK: Enqueue

    /// Queue a match upload. Keyed by the match uuid, so re-enqueuing the same match replaces the
    /// prior entry (idempotent with the backend's upsert-by-uuid semantics).
    public func enqueue(match: MatchPayload) throws {
        let data = try Self.payloadEncoder.encode(match)
        try persist(PendingUpload(id: match.uuid, kind: .match, payloadJSON: data))
    }

    /// Queue a batch of field uploads under a fresh id.
    public func enqueue(fields: [FieldModel]) throws {
        let data = try Self.payloadEncoder.encode(fields)
        try persist(PendingUpload(id: UUID(), kind: .fields, payloadJSON: data))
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

    /// Due items (`nextAttempt <= now`, not refused), oldest first. Synchronous so the lock never
    /// straddles an `await`.
    private func dueItems(asOf now: Date) -> [PendingUpload] {
        lock.lock()
        defer { lock.unlock() }
        return storage
            .filter { $0.refusal == nil && $0.nextAttempt <= now }
            .sorted { $0.nextAttempt < $1.nextAttempt }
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
        item.attempts += 1
        item.lastError = String(describing: error)
        if let refusal = UploadFailurePolicy.refusal(for: error) {
            item.refusal = refusal
            MatchLog.error("upload \(id.uuidString) refused for good (\(refusal)); kept on this device, not sent again", category: "upload")
        } else {
            let backoff = min(60 * pow(2, Double(item.attempts)), Self.maximumBackoff)
            item.nextAttempt = Date().addingTimeInterval(backoff)
        }
        storage[index] = item
        try? writeFile(item)
    }

    private func loadPersisted() {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        ) else { return }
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
