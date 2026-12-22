import Foundation

/// What to write after asking again about a request to join that was waiting. The app applies it as it stands.
public struct AskAgainWrites: Equatable, Sendable {
    public var letIn = false
    /// The request ended: see `TeamEnding`.
    public var endsTeam = false
    /// The server has no team with that code: the plan records it, and `notice` is set when there is none yet.
    public var recordsNotFound = false
    public var notice: TeamNotFoundNotice?
    /// The plan is told the request is still fine.
    public var succeeded = false

    public static func after(_ answer: PendingRequestAnswer, membership: TeamMembership?, hasNotice: Bool, playerName: String) -> AskAgainWrites {
        var writes = AskAgainWrites()
        switch answer {
        case .letIn: writes.letIn = true; writes.succeeded = true
        case .stillWaiting: writes.succeeded = true
        case .declined: writes.endsTeam = true
        case .notFound:
            // The request, its matches and its queued uploads stay. Said once.
            writes.recordsNotFound = true
            if let membership, !hasNotice { writes.notice = TeamNotFoundNotice.notice(for: membership, playerName: playerName) }
        case .failed: break
        }
        return writes
    }
}

/// A team ending for this player: left, deleted, declined, removed or closed.
public struct TeamEnding: Equatable, Sendable {
    public var endedTeams: [String]
    public var memberships: [TeamMembership]
    public var confirmedTeams: [String]

    /// All three, to be written in this order: the ending is recorded before the membership goes, so a matches
    /// reader that finds no membership always finds the record.
    public static func of(_ code: String, endedTeams: [String], memberships: [TeamMembership], confirmedTeams: [String]) -> TeamEnding {
        TeamEnding(endedTeams: endedTeams.contains(code) ? endedTeams : endedTeams + [code],
                   memberships: memberships.filter { $0.code != code },
                   confirmedTeams: confirmedTeams.filter { $0 != code })
    }
}
