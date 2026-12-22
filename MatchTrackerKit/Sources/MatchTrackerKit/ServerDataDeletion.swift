import Foundation

/// Deleting what the server holds about this player, in a way that survives the app being killed.
///
/// A marker is written before the request goes out, and what waits in the upload queue is thrown
/// away with it. The marker stays until the server has answered, and while it is set nothing but
/// this request is sent (`allowsSending`): not uploads, not live updates, not team calls. If the app
/// is killed, or the answer is lost, the next launch asks again (deleting twice is harmless).
public final class ServerDataDeletion: @unchecked Sendable {
    public enum DeletionError: Error, Equatable, Sendable {
        /// Another request is already on its way.
        case alreadyInProgress
    }

    public enum Outcome: Equatable, Sendable {
        /// The server deleted, and said how many team events it removed if it counted them.
        case deleted(teamEventsRemoved: Int?)
        /// A retry found the server no longer knows this device: an earlier request did it.
        case alreadyGone
    }

    private static let markerKey = "serverDeletionRequestedAt"
    private static let requestCountKey = "serverDeletionRequestCount"
    private static let awaitsTeamUseKey = "serverDeletionAwaitsTeamUse"
    private static let nextAttemptKey = "serverDeletionNextAttempt"
    private static let failureCountKey = "serverDeletionFailureCount"
    private static let firstWait: TimeInterval = 60
    private static let longestWait: TimeInterval = 3600

    private let defaults: UserDefaults
    private let queue: UploadQueue
    private let request: @Sendable () async throws -> Int?
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var isRunning = false

    /// - Parameter request: sends the deletion to the server. Answers how many team events were removed, if told.
    public init(defaults: UserDefaults, queue: UploadQueue, now: @escaping @Sendable () -> Date = { Date() },
                request: @escaping @Sendable () async throws -> Int?) {
        self.defaults = defaults
        self.queue = queue
        self.now = now
        self.request = request
        // A kill left a request unanswered: nothing is sent until it has been.
        if Self.isPending(in: defaults) { queue.stopSending() }
    }

    /// Whether a deletion was asked for and hasn't been answered. Uploads and registration wait.
    public static func isPending(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: markerKey) != nil
    }

    public var isPending: Bool { Self.isPending(in: defaults) }

    /// The registrar's answer for a call: nothing goes while a deletion waits, except the deletion.
    public static func allowsSending(in defaults: UserDefaults, isServerDeletion: Bool) -> Bool {
        isServerDeletion || !isPending(in: defaults)
    }

    /// How many deletions have been asked for. An upload that was being prepared compares it before
    /// queueing, to see that one began meanwhile.
    public static func requestCount(in defaults: UserDefaults) -> Int {
        defaults.integer(forKey: requestCountKey)
    }

    /// After a deletion the device isn't registered again until the player uses a team feature.
    public static func awaitsTeamUse(in defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: awaitsTeamUseKey)
    }

    public static func endAwaitingTeamUse(in defaults: UserDefaults) {
        defaults.removeObject(forKey: awaitsTeamUseKey)
    }

    /// Asks the server to delete everything. Whatever waits in the queue is gone from the moment this
    /// starts.
    /// - Throws: what the server or the network said. Whatever it was, the marker stays and so does
    ///   the hold, until a later attempt gets an answer.
    @discardableResult
    public func run() async throws -> Outcome {
        guard begin() else { throw DeletionError.alreadyInProgress }
        defer { end() }
        let isRetry = isPending
        if !isRetry {
            defaults.set(Date(), forKey: Self.markerKey)
            defaults.set(Self.requestCount(in: defaults) + 1, forKey: Self.requestCountKey)
        }
        await queue.suspend()
        queue.discardAll()
        do {
            return finish(.deleted(teamEventsRemoved: try await request()))
        } catch where isRetry && Self.meansAlreadyGone(error) {
            return finish(.alreadyGone)
        } catch {
            waitBeforeAskingAgain()
            throw error
        }
    }

    /// At launch and on return to the app: asks again if the last request never got an answer, unless
    /// the wait after the last failure isn't over. The player's own tap (`run`) never waits.
    /// - Returns: the outcome, or nil when nothing was pending or it still isn't known.
    @discardableResult
    public func finishIfPending() async -> Outcome? {
        guard isPending else { return nil }
        if let next = defaults.object(forKey: Self.nextAttemptKey) as? Date, next > now() { return nil }
        return try? await run()
    }

    private func waitBeforeAskingAgain() {
        let failures = defaults.integer(forKey: Self.failureCountKey) + 1
        defaults.set(failures, forKey: Self.failureCountKey)
        let wait = min(Self.firstWait * pow(2, Double(failures - 1)), Self.longestWait)
        defaults.set(now().addingTimeInterval(wait), forKey: Self.nextAttemptKey)
    }

    private func finish(_ outcome: Outcome) -> Outcome {
        defaults.set(true, forKey: Self.awaitsTeamUseKey)
        defaults.removeObject(forKey: Self.markerKey)
        defaults.removeObject(forKey: Self.nextAttemptKey)
        defaults.removeObject(forKey: Self.failureCountKey)
        queue.resume()
        return outcome
    }

    /// On a retry: the server says it has no such device, which is what an earlier request that did
    /// delete leaves. Only that: a refused secret, a revoked device and a device that can't attest
    /// all leave the data where it is.
    static func meansAlreadyGone(_ error: Error) -> Bool {
        switch error {
        case APIError.httpStatus(let status), APIError.rejected(let status, _):
            return status == 404 || status == 410
        default:
            return false
        }
    }

    /// The server turned the request down for a reason that waiting won't change by itself. It stays
    /// waiting, and the player is told to write to us.
    public static func isLastingRefusal(_ error: Error) -> Bool {
        switch error {
        case APIError.deviceSecret(let problem): return problem != .revoked
        case APIError.httpStatus(let status), APIError.rejected(let status, _):
            return (400..<500).contains(status) && ![401, 404, 408, 410, 429].contains(status)
        default: return false
        }
    }

    /// This device is revoked: it can no longer reach the server, so the app can't delete for it.
    public static func isRevoked(_ error: Error) -> Bool {
        if case DeviceRegistrationError.revoked = error { return true }
        if case APIError.deviceSecret(.revoked) = error { return true }
        return false
    }

    private func begin() -> Bool {
        lock.withLock {
            guard !isRunning else { return false }
            isRunning = true
            return true
        }
    }

    private func end() {
        lock.withLock { isRunning = false }
    }
}
