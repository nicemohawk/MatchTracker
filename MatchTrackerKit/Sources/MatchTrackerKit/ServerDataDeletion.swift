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
    private static let deviceIDKey = "serverDeletionDeviceID"
    private static let lastFailureKey = "serverDeletionLastFailure"
    private static let unconfirmedKey = "serverDeletionNotConfirmed"
    private static let nextAttemptKey = "serverDeletionNextAttempt"
    private static let failureCountKey = "serverDeletionFailureCount"
    private static let refusalCountKey = "serverDeletionRefusalCount"
    private static let firstRefusalKey = "serverDeletionFirstRefusal"
    /// One refusal can come from a proxy, a sign-in page on a network, or a server being updated. Only
    /// a refusal this often, over this long, is taken for one that waiting won't change.
    private static let refusalsBeforeLasting = 3
    private static let timeBeforeLasting: TimeInterval = 86_400
    private static let firstWait: TimeInterval = 60
    private static let longestWait: TimeInterval = 3600

    private let defaults: UserDefaults
    private let queue: UploadQueue
    private let deviceID: (@Sendable () -> UUID?)?
    private let request: @Sendable () async throws -> DeviceDeletion
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var isRunning = false

    /// - Parameters:
    ///   - deviceID: the id this device has now. A deletion is for the device that asked for it, and
    ///     only the server's answer for that one confirms it: with another id there is no request.
    ///   - request: sends the deletion to the server. Answers what the server removed.
    public init(defaults: UserDefaults, queue: UploadQueue, deviceID: (@Sendable () -> UUID?)? = nil,
                now: @escaping @Sendable () -> Date = { Date() },
                request: @escaping @Sendable () async throws -> DeviceDeletion) {
        self.defaults = defaults
        self.queue = queue
        self.deviceID = deviceID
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

    /// The registrar's answer for a call: nothing goes while a deletion waits, except the deletion, and
    /// after it nothing goes until the player starts or joins a team, buys, or restores purchases.
    public static func allowsSending(in defaults: UserDefaults, isServerDeletion: Bool) -> Bool {
        isServerDeletion || !(isPending(in: defaults) || awaitsTeamUse(in: defaults))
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
        let currentDeviceID = deviceID?()?.uuidString
        // An id that can't be read now (the Keychain is locked) is no other device: the hold stays "retrying".
        if isRetry, let asked = defaults.string(forKey: Self.deviceIDKey), let currentDeviceID, asked != currentDeviceID {
            throw DeviceRegistrationError.identityChanged
        }
        if !isRetry {
            forgetAttempts()
            defaults.set(currentDeviceID, forKey: Self.deviceIDKey)
            defaults.set(Date(), forKey: Self.markerKey)
            defaults.set(Self.requestCount(in: defaults) + 1, forKey: Self.requestCountKey)
        }
        await queue.suspend()
        queue.discardAll()
        do {
            return finish(.deleted(teamEventsRemoved: try await request().deletedTeamEvents))
        } catch where isRetry && Self.meansAlreadyGone(error) {
            return finish(.alreadyGone)
        } catch {
            // The player may have stopped waiting while this was on its way: then there's nothing to note.
            guard isPending else { throw error }
            noteWhyItFailed(error)
            // A server that is still erasing has answered; asking again soon costs nothing.
            if case APIError.erasureInProgress = error {} else { waitBeforeAskingAgain() }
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
        defaults.removeObject(forKey: Self.unconfirmedKey)
        endHold()
        return outcome
    }

    private func endHold() {
        defaults.set(true, forKey: Self.awaitsTeamUseKey)
        forgetAttempts()
        defaults.removeObject(forKey: Self.markerKey)
        defaults.removeObject(forKey: Self.deviceIDKey)
        queue.resume()
    }

    /// What is remembered about the tries of one deletion says nothing about the next one.
    private func forgetAttempts() {
        for key in [Self.lastFailureKey, Self.nextAttemptKey, Self.failureCountKey, Self.refusalCountKey, Self.firstRefusalKey] {
            defaults.removeObject(forKey: key)
        }
    }

    /// The server's own answer to the DELETE: it has no such device, which is what an earlier request
    /// that did delete leaves. Thrown by `DeviceRegistrar.requestServerDeletion` only for that answer.
    public struct DeviceGone: Error, Equatable, Sendable {
        public init() {}
    }

    /// On a retry: only the DELETE's own 404 or 410 means the server has already deleted. Nothing else
    /// turns an unanswered request into a deleted one: not a 404 from registration or any other step, a
    /// refused secret, a revoked device or a device that can't attest.
    static func meansAlreadyGone(_ error: Error) -> Bool {
        error is DeviceGone
    }

    /// Why a waiting deletion can never be answered, as far as is known. Never for no network, a
    /// timeout, a 429 or a 5xx, however often they repeat: those can still get an answer.
    public enum Hold: Equatable, Sendable {
        /// Nothing is waiting.
        case none
        /// An ordinary retry can still succeed.
        case retrying
        /// The id that asked for the deletion isn't this phone's any more, or the server's refusal
        /// won't change by waiting. The player can write to us or stop waiting.
        case cannotBeAnswered
        /// The server has revoked this device. The player can write to us; there's no way to stop waiting here.
        case revoked

        public var canStopWaiting: Bool { self == .cannotBeAnswered }
        public var isStuck: Bool { self == .cannotBeAnswered || self == .revoked }
    }

    private enum Failure: String { case lastingRefusal, otherDevice, revoked }

    /// What a waiting deletion is doing: still trying, or stuck.
    public static func hold(in defaults: UserDefaults, currentDeviceID: UUID?) -> Hold {
        guard isPending(in: defaults) else { return .none }
        switch defaults.string(forKey: lastFailureKey).flatMap(Failure.init(rawValue:)) {
        case .revoked?: return .revoked
        case .lastingRefusal?, .otherDevice?: return .cannotBeAnswered
        case nil: break
        }
        if let asked = defaults.string(forKey: deviceIDKey), let current = currentDeviceID, asked != current.uuidString {
            return .cannotBeAnswered
        }
        return .retrying
    }

    private func noteWhyItFailed(_ error: Error) {
        // Revoked is final, whatever comes after it.
        guard defaults.string(forKey: Self.lastFailureKey) != Failure.revoked.rawValue else { return }
        if Self.isRevoked(error) {
            defaults.set(Failure.revoked.rawValue, forKey: Self.lastFailureKey)
        } else if case DeviceRegistrationError.identityChanged = error {
            defaults.set(Failure.otherDevice.rawValue, forKey: Self.lastFailureKey)
        } else if Self.isLastingRefusal(error) {
            noteRefusal()
        } else if Self.isAnswerThatWillChange(error) {
            defaults.removeObject(forKey: Self.lastFailureKey)
            defaults.removeObject(forKey: Self.refusalCountKey)
            defaults.removeObject(forKey: Self.firstRefusalKey)
        }
        // Anything else (no network, a 5xx) says nothing about an earlier refusal.
    }

    private func noteRefusal() {
        let count = defaults.integer(forKey: Self.refusalCountKey) + 1
        let first = defaults.object(forKey: Self.firstRefusalKey) as? Date ?? now()
        defaults.set(count, forKey: Self.refusalCountKey)
        defaults.set(first, forKey: Self.firstRefusalKey)
        if count >= Self.refusalsBeforeLasting, now().timeIntervalSince(first) >= Self.timeBeforeLasting {
            defaults.set(Failure.lastingRefusal.rawValue, forKey: Self.lastFailureKey)
        }
    }

    /// The server is erasing, or wants a newer app: it answered, and not with a refusal.
    private static func isAnswerThatWillChange(_ error: Error) -> Bool {
        switch error {
        case APIError.erasureInProgress, APIError.httpStatus(426), APIError.rejected(status: 426, reason: _): return true
        default: return false
        }
    }

    /// The hold ends without the server having answered, as after a deletion: nothing is sent until
    /// the player next uses a team. Only for a deletion that can't be answered (not a revoked device).
    /// A permanent note remains (`isNotConfirmed`) until a later deletion is completed.
    /// - Parameter startAsNewDevice: makes this phone a new device if it still has the id that asked. Only
    ///   called when the hold may end, and before it does, so nothing is sent as the old device.
    /// - Returns: whether the hold ended.
    @discardableResult
    public func stopWaiting(startAsNewDevice: @Sendable (UUID) async -> Void = { _ in }) async -> Bool {
        guard Self.hold(in: defaults, currentDeviceID: deviceID?()).canStopWaiting else { return false }
        if let asked = Self.askingDeviceID(in: defaults) { await startAsNewDevice(asked) }
        // The server may have answered in the meantime after all.
        guard isPending else { return false }
        defaults.set(true, forKey: Self.unconfirmedKey)
        // Whatever was queued before the player asked to delete is never sent.
        queue.discardAll()
        endHold()
        return true
    }

    /// An earlier request to delete server data was given up on without the server's answer.
    public static func isNotConfirmed(in defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: unconfirmedKey)
    }

    /// The id that asked for the deletion that is waiting, if one is.
    public static func askingDeviceID(in defaults: UserDefaults) -> UUID? {
        guard isPending(in: defaults) else { return nil }
        return defaults.string(forKey: deviceIDKey).flatMap(UUID.init(uuidString:))
    }

    /// The server turned the request down for a reason that waiting may not change. It stays
    /// waiting, and the player is told to write to us. A 426 isn't one: updating the app changes it.
    public static func isLastingRefusal(_ error: Error) -> Bool {
        guard !isRevoked(error) else { return false }
        switch error {
        case APIError.deviceSecret(let problem): return problem != .revoked
        case APIError.httpStatus(let status), APIError.rejected(let status, _):
            return (400..<500).contains(status) && ![401, 404, 408, 410, 426, 429].contains(status)
        default: return false
        }
    }

    /// This device is revoked: it can no longer reach the server, so the app can't delete for it.
    public static func isRevoked(_ error: Error) -> Bool {
        if case DeviceRegistrationError.revoked = error { return true }
        if case APIError.deviceSecret(.revoked) = error { return true }
        if case APIError.rejected(_, "device_secret_revoked") = error { return true }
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
