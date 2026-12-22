import Foundation

/// Putting a phone's team list back from the server's, for a phone that has the identity but no teams
/// (it was reinstalled, or its local data was lost).
public enum TeamRebuild {
    /// Whether to ask the server what teams this device is on.
    public static func isNeeded(memberships: [TeamMembership], isRegistered: Bool, ageIsAnswered: Bool) -> Bool {
        memberships.isEmpty && isRegistered && ageIsAnswered
    }

    public struct Result: Equatable, Sendable {
        public var memberships: [TeamMembership]
        /// The team to show, only when exactly one is active: with more, the player picks.
        public var teamToShow: String?
    }

    /// Active and waiting rows become memberships. Declined and expired ones are not teams yet.
    /// - Parameter leaving: codes this phone has left and the server hasn't heard about.
    public static func memberships(from rows: [DeviceTeam], leaving: [String] = []) -> Result {
        let wanted = rows.filter { row in
            (row.status == .active || row.status == .pending) && !leaving.contains { $0.caseInsensitiveCompare(row.teamCode) == .orderedSame }
        }
        let memberships = wanted.map { row in
            TeamMembership(code: row.teamCode, joinCode: row.joinCode, name: row.teamName, status: row.status, isKnownToServer: true)
        }
        let active = memberships.filter { $0.status == .active }
        return Result(memberships: memberships, teamToShow: active.count == 1 ? active[0].code : nil)
    }
}
