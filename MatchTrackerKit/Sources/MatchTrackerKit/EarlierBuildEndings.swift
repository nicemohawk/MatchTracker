import Foundation

/// Teams a player left in an earlier build that did not record endings. Run once, at the first launch of
/// a build that does, before anything is sent.
public enum EarlierBuildEndings {
    /// The codes of waiting matches to record as ended ("left"): the team has no membership here, isn't
    /// an old code of one, and an earlier build recorded the player leaving it. A match for a team with
    /// no such record isn't in the answer: it stays held, and the player decides.
    public static func codesToEnd(queuedTeamCodes: Set<String>, memberships: [TeamMembership], aliases: [String: String],
                                  leftInEarlierBuild: [String]) -> [String] {
        queuedTeamCodes.sorted().filter { code in
            let key = aliases[code] ?? code
            let hasMembership = memberships.contains { $0.code == code || $0.code == key }
            return !hasMembership && leftInEarlierBuild.contains { $0.caseInsensitiveCompare(code) == .orderedSame || $0.caseInsensitiveCompare(key) == .orderedSame }
        }
    }
}
