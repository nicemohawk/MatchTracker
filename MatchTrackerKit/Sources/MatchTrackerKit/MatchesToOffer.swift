import Foundation

/// The matches still to be offered to the upload: the ones announced as new from the watch, and the ones an upload found Health
/// had stopped sharing the route of. An id stays until the match is marked as sent (queued), deleted, or goes to no team.
/// A refresh never puts an older match on the list; only an upload that couldn't read its route does.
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

    /// The ids an upload may still use after loading: those of matches that have not moved to another id since it began.
    /// A match that moved is offered under its new id at the next refresh.
    public static func stillTheSameMatch(_ ids: [UUID], movedAway: Set<UUID>) -> [UUID] {
        ids.filter { !movedAway.contains($0) }
    }

    /// The list after a match moved to another id: the entry goes with it. A match that was not on the list, but that an
    /// upload in progress held under its old id, is put on it under the new id: that upload no longer sends it.
    public static func moving(_ waiting: Set<UUID>, from oldID: UUID, to newID: UUID, heldByAnUpload: Bool = false) -> Set<UUID> {
        guard waiting.contains(oldID) || heldByAnUpload else { return waiting }
        return waiting.subtracting([oldID]).union([newID])
    }
}
