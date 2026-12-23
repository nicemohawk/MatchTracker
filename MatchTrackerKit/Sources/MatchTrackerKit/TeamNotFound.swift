import Foundation

/// What the player is told when the server has no team with a team's invite code. Nothing is
/// removed and nothing is made by itself: the team, its matches and its queued uploads stay.
public enum TeamNotFoundNotice: String, Codable, Equatable, Sendable {
    /// Started on this phone, and the server is known not to have it (`isKnownToServer == false`).
    /// Only the player starting it again, after asking, makes a new one.
    case mayStartAgain
    /// Started on this phone, and the server has known it.
    case askCaptainOrContactSupport
    /// Somebody else's team, which the server is known not to have.
    case askForNewInvite
    /// Somebody else's team, which the server has known.
    case askCaptainForCurrentCode

    public static func notice(for membership: TeamMembership, playerName: String) -> TeamNotFoundNotice {
        let startedHere = TeamCodeMigration.startedHere(membership, playerName: playerName)
        // Not recorded (nil) counts as known: nothing offers to make a team on a guess.
        switch (startedHere, membership.isKnownToServer != false) {
        case (true, false): return .mayStartAgain
        case (true, true): return .askCaptainOrContactSupport
        case (false, false): return .askForNewInvite
        case (false, true): return .askCaptainForCurrentCode
        }
    }

    /// Whether the notice comes with a Start Again button.
    public var offersStartingAgain: Bool { self == .mayStartAgain }
}

/// What the server is known to have. Nothing here ever makes a team by itself, and a mark that isn't
/// recorded (nil) counts as known.
public enum TeamKnownToServer {
    /// The one pass over what an earlier build held, run once at launch before anything can empty
    /// `confirmed`: a membership with no mark gets true if it was confirmed, and false if it was
    /// started on this phone and never was. A waiting request, and a team somebody else started, stay unmarked.
    public static func firstMarking(_ memberships: [TeamMembership], confirmed: [String], playerName: String) -> [TeamMembership] {
        memberships.map { membership in
            var marked = membership
            guard marked.isKnownToServer == nil else { return marked }
            if confirmed.contains(membership.code) {
                marked.isKnownToServer = true
            } else if !membership.isPending, TeamCodeMigration.startedHere(membership, playerName: playerName) {
                marked.isKnownToServer = false
            }
            return marked
        }
    }

    /// `firstMarking`, only when it hasn't run: nil afterwards, so a later launch with `confirmed` emptied marks nothing.
    public static func firstMarkingOnce(_ memberships: [TeamMembership], confirmed: [String], playerName: String, hasRun: Bool) -> [TeamMembership]? {
        hasRun ? nil : firstMarking(memberships, confirmed: confirmed, playerName: playerName)
    }

    /// A team the server lists as active is known to it, whatever was marked before.
    public static func marking(_ memberships: [TeamMembership], listedActive rows: [DeviceTeam]) -> [TeamMembership] {
        memberships.map { membership in
            var marked = membership
            if rows.contains(where: { $0.status == .active && $0.teamCode.caseInsensitiveCompare(membership.code) == .orderedSame }) {
                marked.isKnownToServer = true
            }
            return marked
        }
    }
}

/// What came of one try at joining a team the server hasn't confirmed.
public enum TeamJoinResult: Sendable {
    case joined(JoinResult)
    /// The server has no team with that invite code. Nothing is sent again until the code changes.
    case notFound(TeamNotFoundNotice)
    case declinedRecently
    case failed(Error)
}

public enum TeamJoiner {
    /// Joins `membership` with its invite code, unless the plan says it isn't time. Nil: nothing was sent.
    /// A refused invite code is never sent again until it changes, including after a relaunch, and
    /// no team is made here whatever the answer.
    public static func join(_ membership: TeamMembership, playerName: String, client: APIPerforming,
                            plan: TeamJoinPlan) async -> TeamJoinResult? {
        let joinCode = membership.codeToShare
        guard plan.mayTry(membership.code, joinCode: joinCode) else { return nil }
        do {
            let result = try await client.perform { try await $0.joinTeam(code: joinCode) }
            plan.succeeded(membership.code)
            return .joined(result)
        } catch APIError.teamNotFound {
            plan.record(APIError.teamNotFound, for: membership.code, joinCode: joinCode)
            return .notFound(TeamNotFoundNotice.notice(for: membership, playerName: playerName))
        } catch APIError.joinDeclinedRecently {
            return .declinedRecently
        } catch {
            return .failed(error)
        }
    }
}

/// The player's own, confirmed choice to make a new team where the server couldn't find theirs.
public enum TeamStartAgain {
    /// One request to make the team and one to join it. `idempotencyKey` is kept by the caller and
    /// sent again after a lost answer, so that never leaves two teams.
    public static func start(name: String, idempotencyKey: UUID, client: APIPerforming) async throws -> (created: TeamCreated, joined: JoinResult?) {
        let created = try await client.perform { try await $0.createTeam(name: name, idempotencyKey: idempotencyKey) }
        let joined = try? await client.perform { try await $0.joinTeam(code: created.joinCode) }
        return (created, joined)
    }
}

/// What came of asking again about a request to join that was still waiting.
public enum PendingRequestAnswer: Sendable {
    case letIn
    /// The request's reference, when the server says what it is: a new one if the last request had run out.
    case stillWaiting(memberID: String?)
    /// The captain said no, or the team isn't taking requests: the request ends, and it is said once.
    case declined
    /// The server has no team with that invite code. The request, its matches and its queued uploads
    /// stay, and the team is marked not found.
    case notFound
    case failed(Error)
}

public enum PendingRequest {
    public static func askAgain(joinCode: String, client: APIPerforming) async -> PendingRequestAnswer {
        do {
            let result = try await client.perform { try await $0.joinTeam(code: joinCode) }
            switch result.outcome {
            case .joined: return .letIn
            case .pending: return .stillWaiting(memberID: result.memberID)
            }
        } catch APIError.joinDeclinedRecently {
            return .declined
        } catch APIError.teamNotFound {
            return .notFound
        } catch {
            return .failed(error)
        }
    }
}
