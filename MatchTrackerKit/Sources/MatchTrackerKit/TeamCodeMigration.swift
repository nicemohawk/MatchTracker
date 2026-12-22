import Foundation

/// A team's code after the server gave it a new one.
public struct TeamCodeChange: Codable, Equatable, Identifiable, Sendable {
    public var id: String { newCode }
    public var oldCode: String
    public var newCode: String
    public var teamName: String?

    public init(oldCode: String, newCode: String, teamName: String?) {
        self.oldCode = oldCode
        self.newCode = newCode
        self.teamName = teamName
    }
}

/// Teams this phone started before the server handed out codes exist only here. When the server
/// says it has never heard of one, the team is made there and takes the server's code.
public enum TeamCodeMigration {
    /// Whether this device started the team. A team made or joined since `startedHere` was recorded
    /// says so. Older memberships carry no better record than naming this player as captain, which
    /// an invite link can also say, so that guess is only for those.
    public static func startedHere(_ membership: TeamMembership, playerName: String) -> Bool {
        if let recorded = membership.startedHere { return recorded }
        let captain = membership.captainName?.trimmingCharacters(in: .whitespaces) ?? ""
        return !captain.isEmpty && captain == playerName.trimmingCharacters(in: .whitespaces)
    }

    public struct Outcome: Equatable, Sendable {
        public var memberships: [TeamMembership]
        public var teamCode: String
        public var viewedTeam: String
        public var change: TeamCodeChange
    }

    /// Everything that held `oldCode` holds the server's code instead; the rest of each membership
    /// (captain, coach, join date, privacy) stays.
    public static func apply(_ created: TeamCreated, replacing oldCode: String, memberships: [TeamMembership],
                             teamCode: String, viewedTeam: String) -> Outcome {
        var updated: [TeamMembership] = []
        var teamName: String?
        for membership in memberships {
            guard membership.code == oldCode else { updated.append(membership); continue }
            teamName = membership.name
            // Already on the new code somehow: keep that one, drop this.
            guard !memberships.contains(where: { $0.code == created.code }) else { continue }
            var renewed = membership
            renewed.code = created.code
            updated.append(renewed)
        }
        return Outcome(memberships: updated,
                       teamCode: teamCode == oldCode ? created.code : teamCode,
                       viewedTeam: viewedTeam == oldCode ? created.code : viewedTeam,
                       change: TeamCodeChange(oldCode: oldCode, newCode: created.code, teamName: teamName ?? created.name))
    }
}
