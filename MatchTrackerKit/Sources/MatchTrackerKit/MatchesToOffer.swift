import Foundation

/// The matches still to be offered to the upload: the ones announced as new from the watch, and the ones an upload found Health
/// had stopped sharing the route of. An id stays until the match is marked as sent (queued), deleted, or goes to no team.
/// A match that arrived before it could be announced, such as an older one, is never put on the list.
public enum MatchesToOffer {
    /// What stays on the list after the matches were looked at.
    /// - Parameters:
    ///   - waiting: the ids on the list.
    ///   - sent: the ids marked as sent: queued, or sent.
    ///   - deleted: the ids the player deleted.
    ///   - notForATeam: the ids that go to no team now.
    /// - Returns: `waiting` without any of those. A match the phone can't list for a moment stays: it isn't known to be done.
    public static func stillToOffer(waiting: Set<UUID>, sent: Set<UUID>, deleted: Set<UUID>, notForATeam: Set<UUID>) -> Set<UUID> {
        waiting.subtracting(sent).subtracting(deleted).subtracting(notForATeam)
    }

    /// The list after a match moved to another id: the entry goes with it.
    public static func moving(_ waiting: Set<UUID>, from oldID: UUID, to newID: UUID) -> Set<UUID> {
        guard waiting.contains(oldID) else { return waiting }
        return waiting.subtracting([oldID]).union([newID])
    }
}
