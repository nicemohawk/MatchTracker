import Foundation

/// Which team a match goes to.
public enum TeamSharing {
    /// The team to share with when the one chosen is no longer in the list: the first, or none.
    /// Nil when the chosen team is still there, or nothing is chosen.
    public static func fallbackCode(chosen: String, among codes: [String]) -> String? {
        guard !chosen.isEmpty, !codes.contains(chosen) else { return nil }
        return codes.first ?? ""
    }

    /// Whether moving the team new matches go to from `old` to `new` is a new choice. The server giving
    /// the same team another key (`aliases`, old to new) is not, so the date of the choice stays and
    /// older matches keep the team they were recorded for.
    public static func isNewChoice(from old: String, to new: String, aliases: [String: String]) -> Bool {
        old != new && aliases[old] != new
    }

    /// - Parameters:
    ///   - recorded: The team the watch believed in at kickoff. Empty for nobody, nil when it isn't known.
    ///   - chosen: The phone's choice now. Empty for nobody.
    ///   - chosenAt: When that was chosen, if it's known.
    /// - Returns: Nil for nobody.
    public static func code(recorded: String?, chosen: String, chosenAt: Date?, start: Date) -> String? {
        let code: String?
        if let chosenAt, chosenAt <= start {
            // Chosen before kickoff, so it's what was meant, whether or not the watch had heard.
            code = chosen
        } else if chosenAt != nil {
            // Changed since. What the watch knew at the time stands, and what nobody knew isn't shared.
            code = recorded
        } else {
            code = recorded ?? chosen
        }
        return code.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The team a match goes to, as the phone holds it, or nil for nobody: the code the match is decided to
    /// carry (see `code(recorded:chosen:chosenAt:start:)`), found among the memberships under it or an earlier
    /// code, and only if the player had joined by the time the match started. A team that hasn't let this
    /// player in yet is returned: the upload queue holds its matches. A team the player has left is not.
    /// - Parameters:
    ///   - memberships: the teams this phone is on or has asked to join.
    ///   - aliases: team codes the server has changed, old to new.
    /// - Returns: the code the membership is held under.
    public static func code(recorded: String?, chosen: String, chosenAt: Date?, start: Date,
                            memberships: [TeamMembership], aliases: [String: String]) -> String? {
        let code = code(recorded: recorded, chosen: chosen, chosenAt: chosenAt, start: start)
        // A code the team was once held under still finds it.
        let key = code.map { aliases[$0] ?? $0 }
        guard let team = memberships.first(where: { $0.code == key }),
              start >= team.joinedAt ?? .distantPast else { return nil }
        return team.code
    }
}
