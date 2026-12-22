import Foundation

/// When this device may ask the server to join a team again, per team, kept across launches so a
/// refused join isn't sent at every sync.
///
/// The server's answers sort into five: a refusal that stands (`removed`, `team_archived`: only the
/// player joining again changes it), a code nobody has (`team_not_found`: not sent again until the
/// code changes), another definite refusal (the player taps Try Again, and one attempt goes out per
/// tap), a rate limit (wait as long as the server said) and no answer or a server error (wait a
/// growing while, then try by itself).
public final class TeamJoinPlan: @unchecked Sendable {
    public enum Verdict: Equatable, Sendable {
        /// The player was taken off the team. Final.
        case removed
        /// The team has been closed. Final.
        case archived
        /// The server has no team with that invite code. Not sent again until the code changes.
        case notFound
        /// Another refusal that isn't about timing: the player decides whether to ask again.
        case refused
        /// Will be tried again by itself, later.
        case waiting
    }

    private struct Entry: Codable, Equatable {
        enum Kind: String, Codable { case removed, archived, notFound, refused, oneAttempt, waiting }
        var kind: Kind
        var until: Date?
        var failures: Int
        /// The invite code a `notFound` answer was about.
        var joinCode: String?
    }

    private static let firstWait: TimeInterval = 60
    private static let longestWait: TimeInterval = 6 * 3600

    private let defaults: UserDefaults
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private let storageKey = "teamJoinPlan"

    public init(defaults: UserDefaults, now: @escaping @Sendable () -> Date = { Date() }) {
        self.defaults = defaults
        self.now = now
    }

    /// Whether to send the join for `code` now, with `joinCode` (the invite code it would be sent with).
    public func mayTry(_ code: String, joinCode: String? = nil) -> Bool {
        lock.withLock {
            guard let entry = entries()[code] else { return true }
            switch entry.kind {
            case .removed, .archived, .refused: return false
            case .notFound:
                guard let joinCode, let refused = entry.joinCode else { return false }
                return refused.caseInsensitiveCompare(joinCode) != .orderedSame
            case .oneAttempt: return true
            case .waiting: return entry.until.map { $0 <= now() } ?? true
            }
        }
    }

    /// What `error`, the answer to a join of `code`, means for asking again.
    @discardableResult
    public func record(_ error: Error, for code: String, joinCode: String? = nil) -> Verdict {
        // A join that never left the phone (no network at all, a locked Keychain, a call held back) is no
        // failure and doesn't lengthen the wait.
        if Self.neverLeftThePhone(error) { return .waiting }
        return lock.withLock {
            var all = entries()
            let failures = (all[code]?.failures ?? 0) + 1
            let verdict: Verdict
            var entry = Entry(kind: .waiting, until: nil, failures: failures)
            switch Self.reading(error) {
            case .removed: (verdict, entry.kind) = (.removed, .removed)
            case .archived: (verdict, entry.kind) = (.archived, .archived)
            case .notFound: (verdict, entry.kind, entry.joinCode) = (.notFound, .notFound, joinCode)
            case .refused: (verdict, entry.kind) = (.refused, .refused)
            case .rateLimited(let retryAfter):
                (verdict, entry.until) = (.waiting, now().addingTimeInterval(max(retryAfter ?? 0, Self.growingWait(failures))))
            case .noAnswer:
                (verdict, entry.until) = (.waiting, now().addingTimeInterval(Self.growingWait(failures)))
            }
            all[code] = entry
            save(all)
            return verdict
        }
    }

    /// The team took the player.
    public func succeeded(_ code: String) { forget(code) }

    /// Whether the server turned down this team's invite code, and nothing has changed since.
    public func isNotFound(_ code: String) -> Bool {
        lock.withLock { entries()[code]?.kind == .notFound }
    }

    /// The player joined again themselves: whatever was held against the earlier try no longer is.
    public func joinedAgain(_ code: String) { forget(code) }

    /// The player tapped Try Again: one attempt goes out.
    public func allowOneAttempt(_ code: String) {
        lock.withLock {
            var all = entries()
            guard var entry = all[code], entry.kind == .refused else { return }
            entry.kind = .oneAttempt
            all[code] = entry
            save(all)
        }
    }

    /// Whether the last answer was a refusal that waits for the player to tap Try Again.
    public func awaitsTryAgain(_ code: String) -> Bool {
        lock.withLock { entries()[code]?.kind == .refused }
    }

    private func forget(_ code: String) {
        lock.withLock {
            var all = entries()
            guard all.removeValue(forKey: code) != nil else { return }
            save(all)
        }
    }

    /// No request reached any server: nothing about the team or the server is learned.
    public static func neverLeftThePhone(_ error: Error) -> Bool {
        if DeviceRegistrationBackoffPolicy.isNoNetwork(error) { return true }
        switch error as? DeviceRegistrationError {
        case .backingOff?, .keychainLocked?, .notPermitted?, .unsupported?: return true
        default: return false
        }
    }

    /// Whether joining got no answer worth acting on: the phone is offline or the server didn't say
    /// (a timeout, a 5xx, a page that isn't an answer), or the call was held back here. Such a join
    /// goes on waiting and is never taken for done. Any other failure is an answer: the team isn't joined.
    public static func joinGotNoAnswer(_ error: Error) -> Bool {
        if error is URLError { return true }
        switch error {
        case DeviceRegistrationError.backingOff, DeviceRegistrationError.keychainLocked: return true
        case APIError.unreadableAnswer: return true
        case APIError.httpStatus(let status), APIError.rejected(let status, _): return status >= 500 || status == 408
        default: return false
        }
    }

    private enum Reading {
        case removed, archived, notFound, refused, noAnswer
        case rateLimited(TimeInterval?)
    }

    private static func reading(_ error: Error) -> Reading {
        switch error {
        case APIError.rejected(403, "removed"): return .removed
        case APIError.rejected(409, "team_archived"): return .archived
        case APIError.teamNotFound: return .notFound
        case APIError.rateLimited(let retryAfter): return .rateLimited(retryAfter)
        case APIError.rejected(let status, _), APIError.httpStatus(let status):
            // 401 is a secret to mend, 404 and 408 are handled or timing; everything else in the 4xx is an answer.
            guard (400..<500).contains(status), ![401, 404, 408, 429].contains(status) else { return .noAnswer }
            return .refused
        default:
            return .noAnswer
        }
    }

    private static func growingWait(_ failures: Int) -> TimeInterval {
        min(firstWait * pow(2, Double(max(failures - 1, 0))), longestWait)
    }

    private func entries() -> [String: Entry] {
        defaults.data(forKey: storageKey).flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
    }

    private func save(_ all: [String: Entry]) {
        defaults.set(try? JSONEncoder().encode(all), forKey: storageKey)
    }
}
