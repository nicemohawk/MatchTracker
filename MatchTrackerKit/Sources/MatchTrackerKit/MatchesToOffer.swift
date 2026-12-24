import Foundation

/// The matches still to be offered to the upload: the ones announced as new from the watch, and the ones an upload found Health
/// had stopped sharing the route of. An id stays until the match is marked as sent (queued), deleted, or goes to no team.
/// A refresh never puts an older match on the list; only an upload does: one that couldn't read its route, one that left it waiting for the watch's record, or one that held it when it moved.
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

    /// Whether a match isn't sent yet because the watch's record of it, with its events, hasn't arrived: without it the
    /// match would go out with none, and count as sent when the record comes. That holds for a day after the match,
    /// since a record can also never come. An end more than five minutes from now is a wrong clock, and holds nothing.
    /// - Parameters:
    ///   - isOurs: recorded with Match Tracks. Another app's workout never has a record.
    ///   - record: one the iPhone made, for an edit or to leave out the way home, isn't the watch's.
    public static func waitsForItsRecord(isOurs: Bool, record: MatchRecord?, end: Date, now: Date = Date()) -> Bool {
        isOurs && (record == nil || record?.startedOnPhone == true) && (-300..<86_400).contains(now.timeIntervalSince(end))
    }

    /// The ids an upload may still use after loading: those of matches that have not moved to another id since it began.
    /// A match that moved is offered under its new id at the next refresh.
    public static func stillTheSameMatch(_ ids: [UUID], movedAway: Set<UUID>) -> [UUID] {
        ids.filter { !movedAway.contains($0) }
    }

    /// The list after a match moved to another id: the entry goes with it. A match that was not on the list, but that a running
    /// upload held under its old id and has not sent, is put on it under the new id: that upload no longer sends it.
    /// - Parameters:
    ///   - held: the ids the running uploads hold.
    ///   - sent: the ids marked as sent.
    public static func moving(_ waiting: Set<UUID>, from oldID: UUID, to newID: UUID, held: Set<UUID> = [], sent: Set<UUID> = []) -> Set<UUID> {
        // Sent already: the new id, which may have waited for the record, has nothing left to send.
        if sent.contains(oldID) { return waiting.subtracting([oldID, newID]) }
        guard waiting.contains(oldID) || held.contains(oldID) else { return waiting }
        return waiting.subtracting([oldID]).union([newID])
    }
}
