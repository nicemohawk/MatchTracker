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
    /// Nobody meets a lock before they've recorded a match: until then everything simply shows.
    public static func state(of feature: GatedFeature, tier: EntitlementTier, hasRecordedMatch: Bool) -> GateState {
        guard hasRecordedMatch else { return .open }
        return tier >= feature.requiredTier ? .open : .locked
    }
}

/// The Team plan a payer has attached to one team.
public struct TeamSubscriptionPlan: Codable, Equatable, Sendable {
    public var attachedTeamCode: String?

    public init(attachedTeamCode: String? = nil) {
        self.attachedTeamCode = attachedTeamCode
    }
}

/// SEAM: the server's answer to "does this team have Team?". Once the backend can say so, a real
/// implementation makes every member of an attached team a Team user. Until then the answer is no,
/// and Team features unlock for the person who pays, on their own device.
public protocol TeamCoverage: Sendable {
    func teamHasTeamPlan(teamCode: String) async -> Bool
}

public struct LocalPayerOnlyTeamCoverage: TeamCoverage {
    public init() {}
    public func teamHasTeamPlan(teamCode: String) async -> Bool { false }
}
