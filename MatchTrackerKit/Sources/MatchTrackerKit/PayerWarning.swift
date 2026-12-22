import Foundation

/// A team whose plan this player's own subscription covers.
public struct PaidTeam: Equatable, Sendable {
    public var teamCode: String
    /// Nil when this phone holds no name for the team.
    public var name: String?
}

/// Deleting server data ends the plan access of the teams the player pays for. It warns, and never blocks.
public enum PayerWarning {
    /// The teams covered by a paid-up Team subscription of this player's own, as the server last said.
    public static func teams(paidFor entitlements: ServerEntitlements?, memberships: [TeamMembership], at now: Date = Date()) -> [PaidTeam] {
        var seen = Set<String>()
        return (entitlements?.activeTeamSubscriptions(at: now) ?? []).compactMap { subscription -> PaidTeam? in
            guard let code = subscription.teamCode?.lowercased(), seen.insert(code).inserted else { return nil }
            let membership = memberships.first { $0.answers(to: code) }
            let name = membership?.name?.trimmingCharacters(in: .whitespacesAndNewlines)
            return PaidTeam(teamCode: subscription.teamCode ?? code, name: (name?.isEmpty ?? true) ? nil : name)
        }
    }
}

/// What the player pays for, as the server last said, and so what deleting server data unlinks.
public struct PayerHoldings: Equatable, Sendable {
    /// Team plans that cover a team.
    public var teams: [PaidTeam]
    /// Paid-up Team plans that are not on a team.
    public var unattachedTeamPlans: Int
    public var hasPlus: Bool

    public var isEmpty: Bool { teams.isEmpty && unattachedTeamPlans == 0 && !hasPlus }
}

/// How the warning names a team it has no name for.
public enum PayerSubject: Equatable, Sendable {
    case named(String)
    /// One team without a name here.
    case yourTeam
    /// Several teams without names here.
    case yourTeams
}

extension PayerWarning {
    public static func holdings(of entitlements: ServerEntitlements?, memberships: [TeamMembership], at now: Date = Date()) -> PayerHoldings {
        PayerHoldings(teams: teams(paidFor: entitlements, memberships: memberships, at: now),
                      unattachedTeamPlans: entitlements?.activeTeamSubscriptions(at: now).filter { $0.teamCode == nil }.count ?? 0,
                      hasPlus: entitlements?.holdsPlus(at: now) ?? false)
    }

    /// What to call the teams: the names this phone holds, then one phrase for those without a name.
    public static func subjects(of teams: [PaidTeam]) -> [PayerSubject] {
        let unnamedCount = teams.filter { $0.name == nil }.count
        var subjects = teams.compactMap(\.name).map(PayerSubject.named)
        if unnamedCount == 1 { subjects.append(.yourTeam) }
        if unnamedCount > 1 { subjects.append(.yourTeams) }
        return subjects
    }

    /// Whether the player's own subscription covers this team.
    public static func covers(_ membership: TeamMembership, in teams: [PaidTeam]) -> Bool {
        teams.contains { membership.answers(to: $0.teamCode) }
    }
}

/// The email a player who pays for a team's plan can send to have the subscription moved. It holds the
/// team names and nothing else: never a team or invite code, a device id or anything about matches.
public enum PayerHelpEmail {
    public static let subject = "Move my Match Tracks subscription"

    /// The first line says what the player holds: a team's plan only for someone whose plan covers a team.
    public static func request(for holdings: PayerHoldings) -> String {
        switch (holdings.teams.isEmpty, holdings.unattachedTeamPlans > 0, holdings.hasPlus) {
        case (false, false, false): "Please help me move the subscription that pays for my team's plan."
        case (true, true, false): "Please help me move my Team subscription. It isn't on a team yet."
        case (true, false, true): "Please help me move my Plus subscription."
        default: "Please help me move my subscriptions."
        }
    }

    public static func body(for holdings: PayerHoldings, among memberships: [TeamMembership]) -> String {
        var lines = [request(for: holdings)]
        let codes = DeletionHelpEmail.nameFilterCodes(of: memberships) + holdings.teams.map(\.teamCode).filter { $0.count >= DeletionHelpEmail.shortestCodeThatFilters }
        let names = holdings.teams.compactMap(\.name).filter { name in !codes.contains { name.localizedCaseInsensitiveContains($0) } }
        if !names.isEmpty { lines.append("My teams: " + names.joined(separator: ", ") + ".") }
        return lines.joined(separator: "\n\n") + "\n"
    }

    public static func url(for holdings: PayerHoldings, among memberships: [TeamMembership]) -> URL {
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = DeletionHelpEmail.address
        components.queryItems = [URLQueryItem(name: "subject", value: subject),
                                 URLQueryItem(name: "body", value: body(for: holdings, among: memberships))]
        return components.url!
    }
}

/// The email a captain can send before switching phones: the team's name and nothing else.
public enum CaptainSwitchHelpEmail {
    public static let subject = "Switching phones as a team captain"

    public static func body(for team: TeamMembership, among teams: [TeamMembership]) -> String {
        var lines = ["I'm my team's captain and I'm getting a new phone. Please help me switch."]
        if let name = DeletionHelpEmail.name(of: team, among: teams) { lines.append("My team: \(name).") }
        return lines.joined(separator: "\n\n") + "\n"
    }

    public static func url(for team: TeamMembership, among teams: [TeamMembership]) -> URL {
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = DeletionHelpEmail.address
        components.queryItems = [URLQueryItem(name: "subject", value: subject),
                                 URLQueryItem(name: "body", value: body(for: team, among: teams))]
        return components.url!
    }
}
