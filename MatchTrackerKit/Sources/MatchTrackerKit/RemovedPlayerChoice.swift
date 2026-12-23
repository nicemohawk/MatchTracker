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
        /// The team that was chosen before it went back to waiting for its captain, if it still is.
        public var chosenBeforeWaiting: String
    }

    private static func same(_ first: String, _ second: String, aliases: [String: String]) -> Bool {
        !first.isEmpty && (aliases[first] ?? first) == (aliases[second] ?? second)
    }

    /// - Parameters:
    ///   - removedCode: the team the player was taken off.
    ///   - name: its name, if it has one.
    ///   - chosen: the team new matches go to now; empty for nobody.
    ///   - chosenBeforeWaiting: the team that was chosen when it went back to waiting for its captain.
    ///   - aliases: team codes the server changed, old to new.
    ///   - otherTeams: how many other teams the player is on, whatever their state: the question stays while there are any.
    ///   - open: the question already open.
    /// - Returns: To be applied before the membership goes, so nothing else is chosen on the way.
    public static func afterRemoval(of removedCode: String, named name: String?, chosen: String, chosenBeforeWaiting: String = "",
                                    aliases: [String: String], otherTeams: Int, open: OpenTeamChoice?) -> Outcome {
        let wasChosen = same(chosen, removedCode, aliases: aliases) || same(chosenBeforeWaiting, removedCode, aliases: aliases)
        let remembered = same(chosenBeforeWaiting, removedCode, aliases: aliases) ? "" : chosenBeforeWaiting
        // Another team, or nobody, was chosen: nothing changes.
        guard wasChosen else { return Outcome(chosen: chosen, open: otherTeams == 0 ? nil : open, chosenBeforeWaiting: remembered) }
        // Nobody to choose from: nothing is asked.
        return Outcome(chosen: "", open: otherTeams == 0 ? nil : OpenTeamChoice(teamName: name), chosenBeforeWaiting: remembered)
    }

    /// A chosen team goes back to waiting for its captain: nobody is chosen, and it is remembered that it was.
    public static func afterWaiting(for code: String, chosen: String, chosenBeforeWaiting: String, aliases: [String: String]) -> (chosen: String, chosenBeforeWaiting: String) {
        same(chosen, code, aliases: aliases) ? ("", code) : (chosen, chosenBeforeWaiting)
    }

    /// A team the captain let in. Its own code, when it was the chosen one before it went back to waiting; another team
    /// only when nothing is open, nothing is remembered and nobody is chosen.
    public static func afterLetIn(_ code: String, chosen: String, chosenBeforeWaiting: String, open: OpenTeamChoice?,
                                  aliases: [String: String]) -> (chosen: String, chosenBeforeWaiting: String, open: OpenTeamChoice?) {
        if same(chosenBeforeWaiting, code, aliases: aliases) {
            // Put back only when nobody has been chosen since: a choice made meanwhile stands.
            return chosen.isEmpty ? (code, "", nil) : (chosen, "", open)
        }
        let mayChoose = chosen.isEmpty && open == nil && chosenBeforeWaiting.isEmpty
        return (mayChoose ? code : chosen, chosenBeforeWaiting, open)
    }

    /// The player joins, or starts, a team. Active, it answers an open question: that team is chosen. Pending, the question stays.
    public static func afterJoining(_ code: String, isActive: Bool, isFirstTeam: Bool, chosen: String, chosenBeforeWaiting: String,
                                    open: OpenTeamChoice?) -> (chosen: String, chosenBeforeWaiting: String, open: OpenTeamChoice?) {
        guard isActive else { return (chosen, chosenBeforeWaiting, open) }
        if open != nil { return (code, "", nil) }
        return (isFirstTeam ? code : chosen, isFirstTeam ? "" : chosenBeforeWaiting, nil)
    }

    /// Whether a team the player returns to, such as one they were put back on, may become the team new matches go to by itself.
    /// While the question is open, or a team that was chosen is only waiting, nothing chooses for the player.
    public static func mayChooseForThePlayer(chosen: String, open: OpenTeamChoice?, chosenBeforeWaiting: String = "") -> Bool {
        chosen.isEmpty && open == nil && chosenBeforeWaiting.isEmpty
    }

    /// The question after the teams changed: it ends when no team is left at all. Only a team that can be chosen is shown.
    public static func afterTeamsChanged(teams: Int, open: OpenTeamChoice?) -> OpenTeamChoice? {
        teams == 0 ? nil : open
    }

    /// A team that ends for the player in any way, such as one they cancel the request for, is no longer remembered as the chosen one.
    public static func afterEnding(_ code: String, chosenBeforeWaiting: String, aliases: [String: String]) -> String {
        same(chosenBeforeWaiting, code, aliases: aliases) ? "" : chosenBeforeWaiting
    }

    /// A team that is remembered as the chosen one follows a new code for the team.
    public static func rekeyed(_ chosenBeforeWaiting: String, from oldCode: String, to newCode: String) -> String {
        chosenBeforeWaiting == oldCode ? newCode : chosenBeforeWaiting
    }
}
