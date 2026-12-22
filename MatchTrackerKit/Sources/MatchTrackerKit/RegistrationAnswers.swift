import Foundation

/// What to do about one refused registration request.
public enum RegistrationStep: Equatable, Sendable {
    /// A server or network problem: wait out the backoff and try again by itself.
    case retryLater
    case newChallenge
    case newKey
    /// The server won't register this id: this install becomes a new device.
    case newDevice
    /// Nothing the app does by itself will help. No new id, no new key, no retry until the player
    /// asks (or an update arrives).
    case stop
}

/// Where a stopped registration is remembered, so a relaunch doesn't start again by itself.
public struct RegistrationStop: Codable, Equatable, Sendable {
    /// The build that stopped. A different build clears it, once.
    public var build: String
    public var reason: String
    /// The id that was stopped: a stop never outlives it.
    public var deviceID: UUID?
    /// The answer's status, and when it came.
    public var status: Int?
    public var date: Date?

    public init(build: String, reason: String, deviceID: UUID? = nil, status: Int? = nil, date: Date? = nil) {
        self.build = build
        self.reason = reason
        self.deviceID = deviceID
        self.status = status
        self.date = date
    }

    /// The server wants a newer app: asking again changes nothing until there is one.
    public var needsAnUpdate: Bool { status == 426 }
    /// A stop that needs an update is tried again once a day by the same build.
    public static let updateRetryInterval: TimeInterval = 86_400
}

public enum RegistrationAnswerPolicy {
    /// The one table of what an answer from the registration routes means.
    /// - Parameter tried: the steps already taken in this attempt. A remedy is never taken twice, so
    ///   two of them can't alternate forever: a second new device is a stop, and a second key or
    ///   challenge is left to the backoff.
    public static func step(status: Int, reason: String?, tried: Set<RegistrationStep> = []) -> RegistrationStep {
        let step = base(status: status, reason: reason)
        guard tried.contains(step) else { return step }
        return step == .newDevice ? .stop : .retryLater
    }

    private static func base(status: Int, reason: String?) -> RegistrationStep {
        switch (status, reason) {
        case (409, "attest_key_already_registered"), (403, "attestation_invalid"): return .newKey
        case (409, "challenge_invalid_or_used"): return .newChallenge
        case (409, "secret_already_issued"): return .newDevice
        // The server is erasing this device's data: nothing is wrong with the request, and nothing changes.
        case (409, "erasure_in_progress"): return .retryLater
        // A 409 this build doesn't know, or one with no reason, is not something to guess at.
        case (409, _): return .stop
        case (408, _), (429, _): return .retryLater
        case (500..<600, _): return .retryLater
        // The route may be missing during a rollout.
        case (404, _): return .retryLater
        // A refusal that sending the same thing again won't change, including a revoked device.
        case (400..<500, _): return .stop
        default: return .retryLater
        }
    }
}
