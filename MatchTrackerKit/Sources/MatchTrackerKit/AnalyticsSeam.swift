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
    /// How big the team is, and how many on it have recorded a match from a watch.
    case teamPaywallViewed(rosterSize: Int, membersWithWatchMatches: Int)
    case teamPurchased
    /// The post-match "Invite a teammate" link went out through the share sheet.
    case inviteLinkShared
    /// The last onboarding question: one of `AcquisitionSource`'s raw values.
    case acquisitionAnswered(source: String)
    /// Beta-only onboarding question: "yes", "no" or "notSure".
    case watchAllowedAnswered(answer: String)
    /// One per finished match, for the beta's reliability gate.
    case matchFinished(MatchReliability)
    /// A crash or hang report from the system, reduced to coarse fields. `kind` is "crash" or "hang";
    /// `exceptionType` is the crash's exception or signal, "none" for a hang; `hangDurationBucket` is
    /// from `hangDurationBucket(seconds:)`, "none" for a crash. No call stacks.
    case diagnosticReceived(kind: String, appVersion: String, osVersion: String,
                            exceptionType: String, hangDurationBucket: String)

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
        case .inviteLinkShared: "inviteLinkShared"
        case .acquisitionAnswered: "acquisitionAnswered"
        case .watchAllowedAnswered: "watchAllowedAnswered"
        case .matchFinished: "matchFinished"
        case .diagnosticReceived: "diagnosticReceived"
        }
    }

    /// The small, fixed set of details that go with the event. Never anything free-form.
    public var parameters: [String: String] {
        switch self {
        case .matchShared(let format):
            ["format": format]
        case .teamPaywallViewed(let rosterSize, let membersWithWatchMatches):
            ["rosterSize": String(rosterSize), "membersWithWatchMatches": String(membersWithWatchMatches)]
        case .acquisitionAnswered(let source):
            ["source": source]
        case .watchAllowedAnswered(let answer):
            ["answer": answer]
        case .matchFinished(let match):
            match.parameters
        case .diagnosticReceived(let kind, let appVersion, let osVersion, let exceptionType, let hangDurationBucket):
            ["kind": kind, "appVersion": appVersion, "osVersion": osVersion,
             "exceptionType": exceptionType, "hangDurationBucket": hangDurationBucket]
        default:
            [:]
        }
    }

    /// Coarse bucket for how long the app was unresponsive, so exact timings never leave the device.
    public static func hangDurationBucket(seconds: Double) -> String {
        switch seconds {
        case ..<2: "under2s"
        case ..<5: "2to5s"
        case ..<10: "5to10s"
        default: "over10s"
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
    private nonisolated(unsafe) static var isStopped = false

    public static var shared: any Analytics {
        get {
            lock.lock()
            defer { lock.unlock() }
            return current
        }
        set {
            lock.lock()
            // Once stopped, nothing but "nothing" is accepted until the app starts again.
            if !isStopped || newValue is NoAnalytics { current = newValue }
            lock.unlock()
        }
    }

    /// Analytics is off until the next launch: what is listening is dropped, and nothing set up later
    /// in this run is accepted. For the moment the player asks to delete their server data.
    public static func stopUntilNextLaunch() {
        lock.lock()
        isStopped = true
        current = NoAnalytics()
        lock.unlock()
    }

    /// Whether `stopUntilNextLaunch` has been called in this run. Nothing new (an id, say) is made then.
    public static var isStoppedUntilNextLaunch: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isStopped
    }

    /// Lets tests start again.
    static func resumeForTests() {
        lock.lock()
        isStopped = false
        current = NoAnalytics()
        lock.unlock()
    }

    /// Whether anything is listening: false until analytics is set up, and for good for someone under 13
    /// or a build without an app id. Once-only flags are left alone while it's false, so they aren't
    /// spent on events nobody received.
    public static var isActive: Bool { !(shared is NoAnalytics) }

    private static func onceKey(for event: AnalyticsEvent) -> String { "analyticsRecordedOnce.\(event.name)" }

    /// Records `event` the first time only, remembering it in `defaults`, and only when `analytics` is
    /// actually listening. Returns whether it was recorded.
    @discardableResult
    public static func recordOnce(_ event: AnalyticsEvent,
                                  defaults: UserDefaults,
                                  analytics: any Analytics = AnalyticsCenter.shared) -> Bool {
        guard !(analytics is NoAnalytics) else { return false }
        let key = onceKey(for: event)
        guard !defaults.bool(forKey: key) else { return false }
        defaults.set(true, forKey: key)
        analytics.record(event)
        return true
    }

    /// Spends the once-only flag without sending, for an event that should never be sent: the first match
    /// of someone who was already playing before this was counted.
    public static func markRecordedOnce(_ event: AnalyticsEvent, defaults: UserDefaults) {
        defaults.set(true, forKey: onceKey(for: event))
    }
}

/// Where someone first heard of the app, asked once at the end of onboarding.
public enum AcquisitionSource: String, CaseIterable, Sendable {
    case teammateInvite, sharedPicture, appStoreSearch, other
}

/// How one recorded match went, in coarse terms: no places and no identifiers of its own (the SDK adds the time and day an event is sent).
/// The watch fills it in and the phone sends it once the match arrives.
public struct MatchReliability: Codable, Equatable, Sendable {
    public var durationMinutes: Int
    /// Such as "Watch6,1"; the hardware model, never a name.
    public var watchModel: String
    public var watchOSVersion: String
    /// Battery percent at start and end, rounded to the nearest 5.
    public var batteryAtStart: Int?
    public var batteryAtEnd: Int?
    public var gpsComplete: Bool
    public var heartRateComplete: Bool
    public var recoveryRan: Bool

    public init(durationMinutes: Int, watchModel: String, watchOSVersion: String, batteryAtStart: Int?,
                batteryAtEnd: Int?, gpsComplete: Bool, heartRateComplete: Bool, recoveryRan: Bool) {
        self.durationMinutes = durationMinutes
        self.watchModel = watchModel
        self.watchOSVersion = watchOSVersion
        self.batteryAtStart = batteryAtStart.map(Self.roundedToFive)
        self.batteryAtEnd = batteryAtEnd.map(Self.roundedToFive)
        self.gpsComplete = gpsComplete
        self.heartRateComplete = heartRateComplete
        self.recoveryRan = recoveryRan
    }

    static func roundedToFive(_ percent: Int) -> Int { Int((Double(percent) / 5).rounded()) * 5 }

    var parameters: [String: String] {
        ["durationMinutes": String(durationMinutes), "watchModel": watchModel, "watchOSVersion": watchOSVersion,
         "batteryAtStart": batteryAtStart.map(String.init) ?? "unknown",
         "batteryAtEnd": batteryAtEnd.map(String.init) ?? "unknown",
         "gpsComplete": String(gpsComplete), "heartRateComplete": String(heartRateComplete),
         "recoveryRan": String(recoveryRan)]
    }
}
