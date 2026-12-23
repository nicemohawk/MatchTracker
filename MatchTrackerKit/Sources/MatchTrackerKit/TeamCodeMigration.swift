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
        /// Old code to the code the team is now held under. Applied before `memberships`, so a reader
        /// that looks the team up by either code finds it in between.
        public var aliases: [String: String]

        /// What to write, in the order to write it, as one step. The team new matches go to is set before the
        /// list of teams, so that list never lacks the chosen team while it is written: a setter that finds
        /// it missing would pick another team, and the key it is then given would count as a second choice.
        public var steps: [Step] {
            aliases.sorted { $0.key < $1.key }.map { Step.alias(old: $0.key, new: $0.value) }
                + [.teamCode(teamCode), .memberships(memberships), .viewedTeam(viewedTeam)]
        }

        public enum Step: Equatable, Sendable {
            case alias(old: String, new: String)
            case teamCode(String)
            case memberships([TeamMembership])
            case viewedTeam(String)
        }
    }

    /// Everything that held `oldCode` holds the server's `team_code` instead; the rest of each membership
    /// (captain, coach, join date, privacy) stays. A team already held under the new code is merged
    /// with it, so nothing either one had is lost.
    public static func apply(_ created: TeamCreated, replacing oldCode: String, memberships: [TeamMembership],
                             teamCode: String, viewedTeam: String) -> Outcome {
        let newCode = created.teamCode
        guard let moving = memberships.first(where: { $0.code == oldCode }) else {
            return Outcome(memberships: memberships, teamCode: teamCode, viewedTeam: viewedTeam,
                           change: TeamCodeChange(oldCode: oldCode, newCode: created.joinCode, teamName: created.name),
                           aliases: [:])
        }
        var renewed = moving
        renewed.code = newCode
        renewed.joinCode = created.joinCode
        var updated: [TeamMembership] = []
        var placed = false
        for membership in memberships where membership.code != oldCode {
            if membership.code == newCode {
                var merged = membership.merging(renewed)
                merged.joinCode = created.joinCode
                updated.append(merged)
                placed = true
            } else {
                updated.append(membership)
            }
        }
        if !placed {
            let index = memberships.firstIndex { $0.code == oldCode } ?? updated.endIndex
            updated.insert(renewed, at: min(index, updated.endIndex))
        }
        return Outcome(memberships: updated,
                       teamCode: teamCode == oldCode ? newCode : teamCode,
                       viewedTeam: viewedTeam == oldCode ? newCode : viewedTeam,
                       change: TeamCodeChange(oldCode: oldCode, newCode: created.joinCode, teamName: moving.name ?? created.name),
                       aliases: oldCode == newCode ? [:] : [oldCode: newCode])
    }
}

/// Teams the server lists under a different code than this phone holds them under, found by comparing
/// the phone's memberships with `GET /devices/{id}/teams`.
public enum TeamCodeReconciliation {
    public struct Plan: Equatable, Sendable {
        /// Held under a code the server now calls the team's join code: move to its `team_code`.
        public var rekeys: [Rekey] = []
        /// The server's current join code for teams it lists under the key held here.
        public var joinCodes: [String: String] = [:]
        /// Not listed at all: join again with `joinCode`, and keep the team under the `team_code` in the answer.
        public var rejoins: [Rejoin] = []
    }

    public struct Rekey: Equatable, Sendable {
        public var from: String
        public var to: String
        public var joinCode: String?
    }

    public struct Rejoin: Equatable, Sendable {
        public var code: String
        public var joinCode: String
    }

    /// Declined and expired rows carry no join code and aren't teams yet, so they decide nothing.
    public static func plan(memberships: [TeamMembership], rows: [DeviceTeam]) -> Plan {
        let listed = rows.filter { $0.status == .active || $0.status == .pending }
        var plan = Plan()
        for membership in memberships {
            func same(_ a: String?, _ b: String) -> Bool { a?.caseInsensitiveCompare(b) == .orderedSame }
            if let row = listed.first(where: { same($0.teamCode, membership.code) }) {
                if let joinCode = row.joinCode, joinCode != membership.joinCode { plan.joinCodes[membership.code] = joinCode }
            } else if let row = listed.first(where: { same($0.joinCode, membership.code) }) {
                plan.rekeys.append(Rekey(from: membership.code, to: row.teamCode, joinCode: row.joinCode))
            } else if !membership.isPending {
                plan.rejoins.append(Rejoin(code: membership.code, joinCode: membership.codeToShare))
            }
        }
        return plan
    }
}

extension UserDefaults {
    /// Moves what's kept under `oldKey`. Anything already under `newKey` stays, and so does what couldn't move.
    public func moveData(from oldKey: String, to newKey: String) {
        guard oldKey != newKey, let saved = data(forKey: oldKey), data(forKey: newKey) == nil else { return }
        set(saved, forKey: newKey)
        removeObject(forKey: oldKey)
    }
}
