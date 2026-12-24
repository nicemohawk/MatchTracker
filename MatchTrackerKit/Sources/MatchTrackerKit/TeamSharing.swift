import Foundation

/// A team chosen, or nobody (empty), and when.
public struct TeamChoice: Codable, Equatable, Sendable {
    public var code: String
    public var at: Date
    /// The player picked it. Nil when the app chose for them, or an earlier build wrote it.
    public var isPlayersPick: Bool?

    public init(code: String, at: Date, isPlayersPick: Bool? = nil) {
        self.code = code
        self.at = at
        self.isPlayersPick = isPlayersPick
    }
}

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
    ///   - choices: The last few choices with their dates, oldest first. The one that stood at kickoff, when the phone
    ///     has it, is the team of the match, whatever the watch heard. Without one, the rules below apply.
    /// - Returns: Nil for nobody.
    public static func code(recorded: String?, chosen: String, chosenAt: Date?, start: Date, choices: [TeamChoice] = []) -> String? {
        let code: String?
        if let standing = choices.filter({ $0.at <= start }).max(by: { $0.at < $1.at }) {
            code = standing.code
        } else if let chosenAt, chosenAt <= start {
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

    /// Whether the player's last pick between kickoff and the end was nobody. That keeps the match to themselves,
    /// whatever stood at kickoff; the app choosing nobody, such as for a team waiting for its captain, doesn't.
    static func isKeptByThePlayer(start: Date, end: Date, choices: [TeamChoice]) -> Bool {
        choices.filter { $0.isPlayersPick == true && $0.at > start && $0.at <= end }.max { $0.at < $1.at }?.code.isEmpty ?? false
    }

    /// The team a match goes to, as the phone holds it, or nil for nobody: the code the match is decided to
    /// carry (see `code(recorded:chosen:chosenAt:start:)`), found among the memberships under it or an earlier
    /// code, and only if the player had joined by the time the match started. A team that hasn't let this
    /// player in yet is returned: the upload queue holds its matches. A team the player has left is not.
    /// - Parameters:
    ///   - end: when it ended, or the time of the update for one still being played.
    ///   - memberships: the teams this phone is on or has asked to join.
    ///   - aliases: team codes the server has changed, old to new.
    ///   - isMissingEvents: its goals and playing time are incomplete (see `MatchRecord.isMissingEvents`). It goes to
    ///     nobody: a result given later doesn't correct them for the team.
    /// - Returns: the code the membership is held under.
    public static func code(recorded: String?, chosen: String, chosenAt: Date?, start: Date, end: Date? = nil,
                            choices: [TeamChoice] = [], memberships: [TeamMembership], aliases: [String: String],
                            isMissingEvents: Bool = false) -> String? {
        guard !isMissingEvents, !isKeptByThePlayer(start: start, end: end ?? start, choices: choices) else { return nil }
        let code = code(recorded: recorded, chosen: chosen, chosenAt: chosenAt, start: start, choices: choices)
        // A code the team was once held under still finds it.
        let key = code.map { aliases[$0] ?? $0 }
        guard let team = memberships.first(where: { $0.code == key }),
              start >= team.joinedAt ?? .distantPast else { return nil }
        return team.code
    }
}
