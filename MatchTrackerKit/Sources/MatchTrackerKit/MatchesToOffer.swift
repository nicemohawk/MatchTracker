import Foundation

/// The matches that arrived from the watch and still have to be offered to the upload, until each is queued or
/// turns out not to go to a team. Older matches that were never announced are never on the list.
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
}
