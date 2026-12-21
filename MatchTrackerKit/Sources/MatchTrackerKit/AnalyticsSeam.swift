import Foundation

/// Something that happened in the app worth counting. Cases carry nothing that identifies a
/// person, a match or a place.
public enum AnalyticsEvent: Equatable, Sendable {
    case onboardingCompleted
    case firstMatchRecorded
    /// `format` is the kind of picture or film shared, such as "story" or "replay".
    case matchShared(format: String)
    case paywallViewed
    case trialStarted
    case purchased
    // The captain funnel: starting a team through to paying for it.
    case teamCreated
    case inviteSent
    case memberJoined
    case teamPaywallViewed
    case teamPurchased

    /// The event without its details, stable enough to key "only once" flags.
    public var name: String {
        switch self {
        case .onboardingCompleted: "onboardingCompleted"
        case .firstMatchRecorded: "firstMatchRecorded"
        case .matchShared: "matchShared"
        case .paywallViewed: "paywallViewed"
        case .trialStarted: "trialStarted"
        case .purchased: "purchased"
        case .teamCreated: "teamCreated"
        case .inviteSent: "inviteSent"
        case .memberJoined: "memberJoined"
        case .teamPaywallViewed: "teamPaywallViewed"
        case .teamPurchased: "teamPurchased"
        }
    }
}

/// Where events go. The app picks an implementation at launch; until it does, nothing is sent.
public protocol Analytics: Sendable {
    func record(_ event: AnalyticsEvent)
}

public struct NoAnalytics: Analytics {
    public init() {}
    public func record(_ event: AnalyticsEvent) {}
}

/// The single place the app reaches analytics from. Set `shared` once at launch.
public enum AnalyticsCenter {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var current: any Analytics = NoAnalytics()

    public static var shared: any Analytics {
        get {
            lock.lock()
            defer { lock.unlock() }
            return current
        }
        set {
            lock.lock()
            current = newValue
            lock.unlock()
        }
    }

    /// Records `event` the first time only, remembering it in `defaults`. Returns whether it was recorded.
    @discardableResult
    public static func recordOnce(_ event: AnalyticsEvent,
                                  defaults: UserDefaults,
                                  analytics: any Analytics = AnalyticsCenter.shared) -> Bool {
        let key = "analyticsRecordedOnce.\(event.name)"
        guard !defaults.bool(forKey: key) else { return false }
        defaults.set(true, forKey: key)
        analytics.record(event)
        return true
    }
}
