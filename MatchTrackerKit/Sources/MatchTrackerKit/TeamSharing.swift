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
}
