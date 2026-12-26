import Foundation

/// What someone has paid for. Each tier includes the ones below it.
public enum EntitlementTier: Int, Comparable, Sendable {
    case free
    case plus
    case team

    public static func < (lhs: EntitlementTier, rhs: EntitlementTier) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// The App Store products and what each one buys.
public enum SubscriptionProduct {
    public static let plusYearly = "com.nicemohawk.MatchTracker.plus.yearly"
    public static let plusMonthly = "com.nicemohawk.MatchTracker.plus.monthly"
    public static let teamYearly = "com.nicemohawk.MatchTracker.team.yearly"
    /// No longer sold. People who still pay for it keep Team.
    public static let teamMonthlyRetired = "com.nicemohawk.MatchTracker.team.monthly"

    /// What the store offers for sale today.
    public static let plusForSale = [plusYearly, plusMonthly]
    public static let teamForSale = [teamYearly]

    public static func tier(forProductID productID: String) -> EntitlementTier {
        switch productID {
        case plusYearly, plusMonthly: .plus
        case teamYearly, teamMonthlyRetired: .team
        default: .free
        }
    }

    /// The best tier among everything someone currently holds.
    public static func tier(holding productIDs: some Sequence<String>) -> EntitlementTier {
        productIDs.map(tier(forProductID:)).max() ?? .free
    }
}

/// Everything a tier can unlock. The one table of what needs what is `requiredTier`: change a
/// line there and the app follows. Anything not listed here is free and never gated.
public enum GatedFeature: CaseIterable, Sendable {
    /// `runBreakdown` covers the per-run breakdown and the key runs; they share one lock.
    case seasonTrends, personalBests, trainingLoad, runBreakdown, videoClips, exports, replayExport
    case liveMatch, coachDashboard, formation, momentNotes

    public var requiredTier: EntitlementTier {
        switch self {
        case .seasonTrends, .personalBests, .trainingLoad, .runBreakdown, .videoClips, .exports, .replayExport:
            .plus
        case .liveMatch, .coachDashboard, .formation, .momentNotes:
            .team
        }
    }
}

/// How a gated feature should look right now.
public enum GateState: Equatable, Sendable {
    /// Use it.
    case open
    /// Show a preview with one button that opens the paywall.
    case locked
}

public enum PaywallPolicy {
    /// Nobody meets a lock before there's something to see: until then everything simply shows. For Plus that's the
    /// player's first match. For a team's features it's the first match anyone shared with that team, whoever is
    /// looking: a coach may never record one. `teamHasMatches` is nil when no team is involved.
    public static func state(of feature: GatedFeature, tier: EntitlementTier, hasRecordedMatch: Bool,
                             teamHasMatches: Bool? = nil) -> GateState {
        let hasStarted = feature.requiredTier == .team ? teamHasMatches ?? hasRecordedMatch : hasRecordedMatch
        guard hasStarted else { return .open }
        return tier >= feature.requiredTier ? .open : .locked
    }
}

// MARK: - What the server says

/// Where a subscription stands on the server, which hears from Apple even when the app isn't open.
public enum SubscriptionStatus: String, Codable, Sendable {
    case active, grace, billingRetry = "billing_retry", expired, refunded, revoked

    /// Whether it still buys anything. A grace period does: Apple is retrying the payment.
    public var grantsAccess: Bool { self == .active || self == .grace }

    public init(from decoder: Decoder) throws {
        // A status this build doesn't know buys nothing.
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = SubscriptionStatus(rawValue: raw) ?? .expired
    }
}

/// What the server holds for this device (`GET /devices/{id}/entitlements`, and the answer to a receipt or an attach).
public struct ServerEntitlements: Codable, Equatable, Sendable {
    public struct Plus: Codable, Equatable, Sendable {
        public var productID: String
        public var status: SubscriptionStatus
        public var expiresAt: Date?
        /// Where Apple sold it (`Production`, `Sandbox`, ...). Any string decodes, and nothing here depends on it.
        public var environment: String?

        public init(productID: String, status: SubscriptionStatus, expiresAt: Date? = nil, environment: String? = nil) {
            self.productID = productID
            self.status = status
            self.expiresAt = expiresAt
            self.environment = environment
        }

        private enum CodingKeys: String, CodingKey {
            case productID = "product_id"
            case status
            case expiresAt = "expires_at"
            case environment
        }
    }

    /// One Team subscription this device pays for, and the team it covers.
    public struct TeamSubscription: Codable, Equatable, Identifiable, Sendable {
        public var id: String { originalTransactionID }
        /// Apple's id for the subscription, which every attach and detach names.
        public var originalTransactionID: String
        public var productID: String
        public var status: SubscriptionStatus
        public var expiresAt: Date?
        /// Nil until it is attached to a team.
        public var teamCode: String?
        /// Where Apple sold it (`Production`, `Sandbox`, ...). Any string decodes, and nothing here depends on it.
        public var environment: String?

        public init(originalTransactionID: String, productID: String, status: SubscriptionStatus, expiresAt: Date? = nil, teamCode: String? = nil,
                    environment: String? = nil) {
            self.originalTransactionID = originalTransactionID
            self.productID = productID
            self.status = status
            self.expiresAt = expiresAt
            self.teamCode = teamCode
            self.environment = environment
        }

        private enum CodingKeys: String, CodingKey {
            case originalTransactionID = "original_transaction_id"
            case productID = "product_id"
            case status
            case expiresAt = "expires_at"
            case teamCode = "team_code"
            case environment
        }
    }

    public var plus: Plus?
    public var teamSubscriptions: [TeamSubscription]

    public init(plus: Plus? = nil, teamSubscriptions: [TeamSubscription] = []) {
        self.plus = plus
        self.teamSubscriptions = teamSubscriptions
    }

    private enum CodingKeys: String, CodingKey {
        case plus
        case teamSubscriptions = "team_subscriptions"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        plus = try container.decodeIfPresent(Plus.self, forKey: .plus)
        // Older servers answer with only the `team` summary, which says nothing about which team.
        teamSubscriptions = try container.decodeIfPresent([TeamSubscription].self, forKey: .teamSubscriptions) ?? []
    }

    /// How long past its stated end a subscription that the server last called paid up keeps working,
    /// when the server can't be reached to say otherwise. A lost signal doesn't take Plus away, but not
    /// for ever: renewals and a refresh normally move `expiresAt` on well before this runs out.
    public static let expiryGrace: TimeInterval = 3 * 24 * 60 * 60

    private static func grantsAccess(_ status: SubscriptionStatus, expiresAt: Date?, at now: Date) -> Bool {
        guard status.grantsAccess else { return false }
        guard let expiresAt else { return true }
        return expiresAt.addingTimeInterval(expiryGrace) > now
    }

    public var hasPlus: Bool { holdsPlus(at: Date()) }

    public func holdsPlus(at now: Date) -> Bool {
        plus.map { Self.grantsAccess($0.status, expiresAt: $0.expiresAt, at: now) } ?? false
    }

    /// The Team subscriptions that are paid up.
    public var activeTeamSubscriptions: [TeamSubscription] { activeTeamSubscriptions(at: Date()) }

    public func activeTeamSubscriptions(at now: Date) -> [TeamSubscription] {
        teamSubscriptions.filter { Self.grantsAccess($0.status, expiresAt: $0.expiresAt, at: now) }
    }

    /// The best this device pays for.
    public var tier: EntitlementTier { tier(at: Date()) }

    public func tier(at now: Date) -> EntitlementTier {
        if !activeTeamSubscriptions(at: now).isEmpty { return .team }
        return holdsPlus(at: now) ? .plus : .free
    }

    /// Paid-up Team subscriptions that don't cover a team yet.
    public var unattachedTeamSubscriptions: [TeamSubscription] { activeTeamSubscriptions.filter { $0.teamCode == nil } }
}

/// Why the server wouldn't put a Team subscription on a team.
public enum TeamAttachProblem: String, Sendable {
    /// Somebody else pays for it.
    case notPayer = "not_payer"
    /// The payer isn't the captain of that team.
    case notTeamCaptain = "not_team_captain"
    /// Lapsed, refunded or revoked.
    case entitlementInactive = "entitlement_inactive"
    /// Another subscription already covers that team.
    case teamAlreadyCovered = "team_already_covered"

    public init?(_ error: Error) {
        guard case APIError.rejected(_, let reason?) = error, let problem = TeamAttachProblem(rawValue: reason) else { return nil }
        self = problem
    }
}

/// Why the server wouldn't keep a signed transaction.
public enum ReceiptProblem: String, Sendable {
    /// It was bought by someone else and shared with this Apple Account. Family Sharing isn't supported,
    /// nothing is stored, and the paywall stays.
    case familySharedNotSupported = "family_shared_not_supported"
    /// The subscription is linked to another phone's identity, in any of the three ways the server says so.
    case accountTokenMismatch = "account_token_mismatch"
    case subscriptionClaimed = "subscription_claimed"
    case accountTokenConflict = "account_token_conflict"
    /// The transaction is from an environment the server doesn't take (a test build's, say). Nothing for the player to do.
    case environmentNotAllowed = "environment_not_allowed"

    /// Whether the player can act on it: the subscription is linked to another phone, and support can move it.
    public var isLinkedToAnotherPhone: Bool {
        switch self {
        case .accountTokenMismatch, .subscriptionClaimed, .accountTokenConflict: true
        case .familySharedNotSupported, .environmentNotAllowed: false
        }
    }

    public init?(_ error: Error) {
        guard case APIError.rejected(_, let reason?) = error, let problem = ReceiptProblem(rawValue: reason) else { return nil }
        self = problem
    }
}

/// Whether a team has Team features, and until when.
public struct TeamFeatures: Codable, Equatable, Sendable {
    public var isActive: Bool
    public var until: Date?
    /// When the answer came, by this device's clock. Nil in answers kept by earlier versions.
    public var answeredAt: Date?

    public init(isActive: Bool, until: Date? = nil, answeredAt: Date? = nil) {
        self.isActive = isActive
        self.until = until
        self.answeredAt = answeredAt
    }

    /// Whether the team has Team at `date`, going by this answer.
    public func isOn(at date: Date) -> Bool {
        guard isActive, let until, until < date else { return isActive }
        // The server said "active" after the end by this device's clock, so that clock is probably ahead: the answer counts for a day.
        guard let answeredAt, answeredAt > until else { return false }
        return abs(date.timeIntervalSince(answeredAt)) < 86_400
    }

    /// Whether the time in this answer is over although the server called it active: a renewal may have come since.
    public func needsAsking(at date: Date) -> Bool { isActive && !isOn(at: date) }
}

/// Whether a live update goes out. On a team without Team nobody can watch, so nothing is sent there: the server is asked
/// now and then whether that has changed.
public struct LiveUpdateGate: Sendable {
    public enum Step: Sendable { case send, ask, wait }

    private struct Question: Sendable {
        let date: Date
        /// How long to wait before the next one: only a moment when it gave no usable answer.
        let wait: TimeInterval
    }

    private var lastAsked: [String: Question] = [:]

    public init() {}

    /// `known` is the last answer about the team, nil when there is none: then the update goes out and the server decides.
    public func step(for teamCode: String, known: TeamFeatures?, now: Date) -> Step {
        guard let known, !known.isOn(at: now) else { return .send }
        guard let last = lastAsked[teamCode], abs(now.timeIntervalSince(last.date)) < last.wait else { return .ask }
        return .wait
    }

    /// The server is being asked, has answered, or has just refused an update for this team. `answered` is false until the
    /// answer is in, and when the question didn't get through.
    public mutating func asked(about teamCode: String, at date: Date, answered: Bool = true) {
        lastAsked[teamCode] = Question(date: date, wait: answered ? 300 : 30)
    }
}

/// The server's answer to "does this team have Team?". Every member of a team that somebody's Team
/// subscription covers gets Team features, whoever pays.
public protocol TeamCoverage: Sendable {
    /// Throws when the server can't be asked, so a lost signal never takes Team away.
    func teamFeatures(teamCode: String) async throws -> TeamFeatures
}

/// Asks the server (`GET /teams/{code}`). A server that doesn't gate yet doesn't say, and then
/// nobody is locked out.
public struct ServerTeamCoverage: TeamCoverage {
    private let performer: any APIPerforming

    public init(performer: any APIPerforming) {
        self.performer = performer
    }

    public func teamFeatures(teamCode: String) async throws -> TeamFeatures {
        let info = try await performer.perform { try await $0.team(code: teamCode) }
        return TeamFeatures(isActive: info.teamFeatures ?? true, until: info.teamFeaturesUntil)
    }
}

/// Teams somebody has shared a match with, as last seen, by team code. Once in, a team stays: the server is asked for
/// this season's matches only, and a new season starts empty.
public struct TeamsWithMatches: Equatable, Sendable {
    public private(set) var codes: Set<String>

    public init(codes: Set<String> = []) { self.codes = codes }

    public func contains(_ teamCode: String) -> Bool { codes.contains(teamCode) }

    public mutating func note(_ stats: TeamStats, for teamCode: String) {
        if stats.hasMatches { codes.insert(teamCode) }
    }

    /// Events reach back past the start of the season, so they know of matches the season's numbers don't.
    public mutating func note(_ events: [TeamEvent], for teamCode: String) {
        if !TeamMinutes.matches(from: events).isEmpty { codes.insert(teamCode) }
    }

    public mutating func note(_ lastMatch: TeamMatchMinutes?, for teamCode: String) {
        if lastMatch != nil { codes.insert(teamCode) }
    }

    /// The team is held under a new code.
    public mutating func move(from oldCode: String, to newCode: String) {
        if codes.remove(oldCode) != nil { codes.insert(newCode) }
    }
}

/// What a team's live screen has to show when nobody is on it.
public enum TeamLivePhase: Equatable, Sendable {
    case loading, loaded, needsTeam, failed(String)

    /// `players` is nil when the server refused because the team doesn't have Team, which isn't nobody playing.
    public func answered(_ players: [LivePlayerStatus]?) -> TeamLivePhase { players == nil ? .needsTeam : .loaded }

    /// A lost signal doesn't replace an answer already given.
    public func failing(_ message: String) -> TeamLivePhase {
        switch self {
        case .loaded, .needsTeam: self
        case .loading, .failed: .failed(message)
        }
    }
}
