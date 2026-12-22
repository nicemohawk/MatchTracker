import Foundation

/// A team this phone has left, which the server still lists the device on: the player decides.
public struct StillOnTeamQuestion: Equatable, Identifiable, Sendable {
    public var id: String { row.teamCode }
    /// The code the phone had recorded the leave under.
    public var leftAs: String
    public var row: DeviceTeam

    public init(leftAs: String, row: DeviceTeam) {
        self.leftAs = leftAs
        self.row = row
    }
}

/// The teams this phone has left and the server hasn't heard about, and which of those an earlier
/// build recorded. What an earlier build recorded isn't trusted until the server's own list agrees.
public struct LeaveState: Codable, Equatable, Sendable {
    public var leftTeams: [String]
    public var fromEarlierBuild: [String]

    public init(leftTeams: [String], fromEarlierBuild: [String] = []) {
        self.leftTeams = leftTeams
        self.fromEarlierBuild = fromEarlierBuild
    }

    /// The player's answer. Stay: the team is no longer left. Leave: the leave is the player's now, and
    /// goes to the server under the team's own key.
    public func answering(_ question: StillOnTeamQuestion, stay: Bool) -> LeaveState {
        var state = self
        state.leftTeams.removeAll { LeaveSync.same($0, question.leftAs) }
        state.fromEarlierBuild.removeAll { LeaveSync.same($0, question.leftAs) }
        if !stay { state.leftTeams.append(question.row.teamCode) }
        return state
    }
}

extension StillOnTeamQuestion {
    /// Whether the player still has to answer: a leave an earlier build recorded is still waiting for it.
    public func isUnanswered(in state: LeaveState) -> Bool {
        state.leftTeams.contains { LeaveSync.same($0, leftAs) } && state.fromEarlierBuild.contains { LeaveSync.same($0, leftAs) }
    }
}

public struct LeaveSyncResult: Equatable, Sendable {
    /// Codes that need nothing more: left on the server, never known to it, or not active there.
    public var finished: [String] = []
    public var questions: [StillOnTeamQuestion] = []
}

public enum LeaveSync {
    static func same(_ a: String, _ b: String) -> Bool { a.caseInsensitiveCompare(b) == .orderedSame }

    /// Tells the server about each leave that is the player's own. A leave an earlier build recorded is
    /// held until `GET /devices/{id}/teams` has answered: a team the server doesn't list is dropped, one
    /// it lists as active becomes a question, and until the player answers nothing is sent for it (the
    /// question comes back at each launch). If the list can't be read, nothing is decided and nothing sent.
    public static func run(_ state: LeaveState, client: APIPerforming) async -> LeaveSyncResult {
        var result = LeaveSyncResult()
        let earlier = state.leftTeams.filter { code in state.fromEarlierBuild.contains { same($0, code) } }
        var held: Set<String> = Set(earlier)
        if !earlier.isEmpty, let rows = try? await client.perform({ try await $0.deviceTeams() }) {
            for code in earlier {
                let listed = rows.first { same($0.teamCode, code) || ($0.joinCode.map { same($0, code) } ?? false) }
                if let listed, listed.status == .active {
                    result.questions.append(StillOnTeamQuestion(leftAs: code, row: listed))
                } else {
                    // Not on the server's list, or only asking to join: nothing to leave.
                    result.finished.append(code)
                    held.remove(code)
                }
            }
        }
        for code in state.leftTeams where !held.contains(code) && !result.finished.contains(code) {
            do {
                try await client.perform { try await $0.leaveTeam(code: code) }
            } catch APIError.httpStatus(404) {
                // Never knew about it.
            } catch { continue }
            result.finished.append(code)
        }
        return result
    }
}

public enum StillOnTeam {
    /// What staying puts back: the team under the server's key and join code, with the join date it
    /// had (the server's when it says, else none, so no match is left out by a date), kept apart from
    /// anything already held for it.
    public static func membership(from row: DeviceTeam, existing: TeamMembership?) -> TeamMembership {
        var restored = TeamMembership(code: row.teamCode, joinCode: row.joinCode, name: row.teamName, joinedAt: row.requestedAt,
                                      status: .active, isKnownToServer: true)
        if let existing {
            restored = existing.merging(restored)
            restored.status = .active
            restored.isKnownToServer = true
        }
        return restored
    }
}

public enum TeamMatchRequeue {
    /// The matches to send again after the player stayed on a team: only those recorded for that team,
    /// whatever code was on them (the team's key, its invite code, or a code it was left under or held
    /// under before). Matches recorded for another team, or for none, are never touched.
    public static func matchesToSendAgain(_ matches: [(id: UUID, recordedTeamCode: String?)], team row: DeviceTeam,
                                          leftAs: String, aliases: [String: String]) -> [UUID] {
        let theTeam = Set(([row.teamCode, leftAs] + [row.joinCode].compactMap { $0 }).map { $0.uppercased() })
        return matches.compactMap { match in
            guard let recorded = match.recordedTeamCode, !recorded.isEmpty else { return nil }
            let resolved = aliases.first { $0.key.caseInsensitiveCompare(recorded) == .orderedSame }?.value ?? recorded
            return theTeam.contains(recorded.uppercased()) || theTeam.contains(resolved.uppercased()) ? match.id : nil
        }
    }
}
