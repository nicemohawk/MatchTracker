import Foundation

/// The question left open when the server took the player off the team their new matches went to: they go to nobody
/// until the player chooses. Kept in the settings with the team's name for the text, never its code.
public struct OpenTeamChoice: Codable, Equatable, Sendable {
    /// The team the player is no longer on, when it had a name.
    public var teamName: String?

    public init(teamName: String?) {
        self.teamName = teamName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? teamName : nil
    }
}

/// What is chosen when the server takes the player off a team (removed, closed, a request declined), and when the
/// open question ends. A player who leaves a team themselves is not covered: they are told where new matches go.
public enum RemovedPlayerChoice {
    public struct Outcome: Equatable, Sendable {
        /// The team new matches go to from now on; empty for nobody.
        public var chosen: String
        /// The question left open, if any.
        public var open: OpenTeamChoice?
    }

    /// - Parameters:
    ///   - removedCode: the team the player was taken off.
    ///   - name: its name, if it has one.
    ///   - chosen: the team new matches go to now; empty for nobody.
    ///   - aliases: team codes the server changed, old to new.
    ///   - teamsLeft: how many other teams the player is on and can choose from: not the ones still waiting for a captain.
    ///   - open: the question already open.
    /// - Returns: To be applied before the membership goes, so nothing else is chosen on the way.
    public static func afterRemoval(of removedCode: String, named name: String?, chosen: String, aliases: [String: String],
                                    teamsLeft: Int, open: OpenTeamChoice?) -> Outcome {
        let wentThere = !chosen.isEmpty && (aliases[chosen] ?? chosen) == (aliases[removedCode] ?? removedCode)
        // Another team, or nobody, was chosen: nothing changes.
        guard wentThere else { return Outcome(chosen: chosen, open: teamsLeft == 0 ? nil : open) }
        // Nobody to choose from: nothing is asked.
        return Outcome(chosen: "", open: teamsLeft == 0 ? nil : OpenTeamChoice(teamName: name))
    }

    /// Whether a team that is let in, or one that is left over, may become the team new matches go to by itself.
    /// While the question is open, nothing chooses for the player.
    public static func mayChooseForThePlayer(chosen: String, open: OpenTeamChoice?) -> Bool {
        chosen.isEmpty && open == nil
    }

    /// The question after the teams changed: it ends when there is no team left to choose from.
    public static func afterTeamsChanged(teamsLeft: Int, open: OpenTeamChoice?) -> OpenTeamChoice? {
        teamsLeft == 0 ? nil : open
    }
}
