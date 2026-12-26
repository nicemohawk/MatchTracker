import Foundation

/// What the server says once a teammate has confirmed (`201`, or `200` when this phone already had).
public struct CaptainConfirmationReceipt: Decodable, Equatable, Sendable {
    public var earliestActionAt: Date?

    public init(earliestActionAt: Date? = nil) { self.earliestActionAt = earliestActionAt }

    private enum CodingKeys: String, CodingKey { case earliestActionAt = "earliest_action_at" }

    public init(from decoder: Decoder) throws {
        earliestActionAt = (try? decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(Date.self, forKey: .earliestActionAt)) ?? nil
    }
}

/// A teammate confirming that a new phone is the team's captain.
public enum CaptainConfirmation {
    public enum Standing: Equatable, Sendable {
        /// This phone isn't an active member of a team.
        case notOnTeam
        /// The team's roster has this phone as captain.
        case captain
        /// The team's roster couldn't be read, so it isn't known whether this phone is captain.
        case unknown
        /// May confirm. `teamName` is the team's own name as this phone knows it, never anything from the link.
        case mayConfirm(teamName: String?)
    }

    /// The teams the request can be for. The link doesn't say which: with more than one, the teammate does.
    public static func teams(among memberships: [TeamMembership]) -> [TeamMembership] { memberships.filter { !$0.isPending } }

    /// The only one, or the one the teammate picked. Nil until they pick.
    public static func team(among memberships: [TeamMembership], pickedCode: String?) -> TeamMembership? {
        let teams = teams(among: memberships)
        return teams.count > 1 ? teams.first { $0.code == pickedCode } : teams.first
    }

    /// `membership` is the team the request is taken to be for, and `team` its roster as read from the server, nil when it couldn't be.
    public static func standing(in membership: TeamMembership?, team: TeamInfo?) -> Standing {
        guard let membership, !membership.isPending else { return .notOnTeam }
        guard let team else { return .unknown }
        if team.isCaptain { return .captain }
        // The name this phone has, else the one the server's roster has. Never anything from the link.
        let name = [membership.name, team.name].lazy.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty }.first
        return .mayConfirm(teamName: name)
    }

    public static var notOnTeamText: String {
        String(localized: "Only someone on this team can confirm this.", bundle: .module)
    }

    public static var captainText: String {
        String(localized: "You're this team's captain. If this is your own new phone, approve it, then use Make Someone Else Captain in Manage Team.", bundle: .module)
    }

    public static var unknownText: String {
        String(localized: "We couldn't check this team just now. Try again.", bundle: .module)
    }

    /// What to know before confirming.
    public static func warningLines(teamName: String?) -> [String] {
        let team = teamName ?? String(localized: "this team", bundle: .module)
        return [String(localized: "Someone on a new phone says they're the captain of \(team). Only confirm if you've spoken to them yourself and they sent you this link.", bundle: .module),
                String(localized: "If the current captain doesn't object within three days, we can make that phone captain.", bundle: .module)]
    }

    /// What the teammate reads once confirmed.
    public static func thanksLines(receipt: CaptainConfirmationReceipt?, locale: Locale = .current, timeZone: TimeZone = .current) -> [String] {
        var lines = [String(localized: "Thanks. You've confirmed it.", bundle: .module)]
        if let date = receipt?.earliestActionAt {
            let when = CaptainRequestStatus.when(date, locale: locale, timeZone: timeZone)
            lines.append(String(localized: "If the captain doesn't object, we can make that phone captain from \(when).", bundle: .module))
        }
        return lines
    }

    /// What to tell the teammate when the call failed. Nil: the usual line for a team action.
    public static func problem(for error: Error) -> String? {
        switch error {
        case APIError.rejected(400, "cannot_confirm_self"): String(localized: "You can't confirm your own request.", bundle: .module)
        case APIError.rejected(403, "not_a_member"): notOnTeamText
        case APIError.rejected(403, "joined_after_request"):
            String(localized: "Only someone who was on the team before this request can confirm it.", bundle: .module)
        case APIError.rejected(404, "unknown_request"):
            String(localized: "This request isn't waiting for this team. Check which team it's for, or ask them for a new link.", bundle: .module)
        case APIError.rejected(409, "captain_objected"): String(localized: "The team's captain said this isn't them.", bundle: .module)
        case APIError.rejected(409, "recovery_already_open"): String(localized: "Another request is already open for this team.", bundle: .module)
        case APIError.rejected(429, "recovery_limit"):
            String(localized: "That phone's request can't be confirmed again yet. Ask them to contact us.", bundle: .module)
        // No answer came: it may or may not have gone through, and confirming again does no harm.
        case is URLError: String(localized: "We couldn't confirm it. Try again; confirming twice does no harm.", bundle: .module)
        default: nil
        }
    }
}
