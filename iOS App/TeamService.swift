// TeamService.swift
// MatchTracker

import Foundation
import MatchTrackerKit

/// Everything the team screens ask of the backend.
@MainActor
enum TeamService {
    static func stats(code: String, since: Date? = nil) async throws -> TeamStats {
        #if DEBUG
        if let stub = TeamStub.current { return try await stub.stats(code: code, since: since) }
        #endif
        do {
            return try await run { try await $0.teamStats(code: code, since: since) }
        } catch APIError.httpStatus(404) {
            // A code nobody has uploaded under yet is a new team, not a failure.
            return TeamStats(teamCode: code, players: [])
        }
    }

    /// Nil when there isn't enough to go on yet.
    static func formation(code: String) async throws -> TeamFormation? {
        #if DEBUG
        if let stub = TeamStub.current { return try await stub.formation() }
        #endif
        do {
            return try await run { try await $0.formation(code: code) }
        } catch APIError.httpStatus(404) {
            return nil
        } catch APIError.teamSubscriptionRequired {
            teamIsLocked(code)
            return nil
        }
    }

    /// Nil when the group is too small to compare against.
    static func benchmark(cohort: BenchmarkCohort) async throws -> CohortBenchmark? {
        #if DEBUG
        if let stub = TeamStub.current { return try await stub.benchmark(cohort: cohort) }
        #endif
        do {
            return try await run { try await $0.benchmark(cohort: cohort) }
        } catch APIError.httpStatus(404) {
            return nil
        }
    }

    static func livePlayers(code: String) async throws -> [LivePlayerStatus] {
        #if DEBUG
        if let stub = TeamStub.current { return try await stub.livePlayers() }
        #endif
        do {
            return try await run { try await $0.liveTeam(code: code) }
        } catch APIError.httpStatus(404) {
            return []
        } catch APIError.teamSubscriptionRequired {
            teamIsLocked(code)
            return []
        }
    }

    static func events(code: String, sinceHours: Int) async throws -> [TeamEvent] {
        #if DEBUG
        if let stub = TeamStub.current { return try await stub.events() }
        #endif
        do {
            return try await run { try await $0.teamEvents(code: code, sinceHours: sinceHours) }
        } catch APIError.httpStatus(404) {
            return []
        } catch APIError.teamSubscriptionRequired {
            // Events are free; a server that hasn't caught up still says 402. The caller shows no events, not a lock.
            teamIsLocked(code)
            throw APIError.teamSubscriptionRequired
        }
    }

    /// Hears that a team's Team features are off, so its screens show the lock rather than an error.
    @MainActor static var onTeamLocked: ((String) -> Void)?

    /// The server answered `402 team_subscription_required` for this team.
    static func teamIsLocked(_ code: String) {
        onTeamLocked?(code)
    }

    // MARK: Starting and joining

    /// Whether this device can use teams at all: it has to prove it's a real install. The
    /// debug screens and stubs work without any network, so they always can.
    static var isAvailable: Bool {
        #if DEBUG
        if usesNoNetwork { return true }
        #endif
        // While a deletion waits for the server nothing is sent, so no team can be started or joined.
        return DeviceRegistration.isSendingPermitted && DeviceRegistration.registrar.canAttest && !isWaitingForServerDeletion
    }

    /// The server hasn't yet said it deleted this player's data, so nothing goes to it meanwhile.
    static var isWaitingForServerDeletion: Bool { ServerDataDeletion.isPending(in: AppGroup.defaults) }

    #if DEBUG
    /// Screenshot and UI-test runs (`-TeamStub`, `-TeamScreen`) never reach the server.
    static var usesNoNetwork: Bool { TeamStub.current != nil || TeamDebugGallery.screen != nil }
    #endif

    /// The team was made but its maker isn't on it yet. Trying again with the same key finds the same
    /// team and joins it, so nobody gets the invite before its captain is on the team.
    enum CreateError: Error { case makerNotOnTeam }

    /// Makes a team on the server, which picks its code, and joins it. `idempotencyKey` stays the same
    /// across retries of one attempt. The first to join is the captain, and a team asks its captain
    /// about everyone after, so the maker joins before anybody has the code: if that doesn't work,
    /// this throws `CreateError.makerNotOnTeam` and the invite doesn't go out.
    static func create(name: String, idempotencyKey: UUID) async throws -> TeamCreated {
        #if DEBUG
        if usesNoNetwork { return TeamCreated(code: TeamInvite.newCode(), name: name) }
        #endif
        ServerDataDeletion.endAwaitingTeamUse(in: AppGroup.defaults)
        let created = try await run { try await $0.createTeam(name: name, idempotencyKey: idempotencyKey) }
        do {
            let joined = try await run { try await $0.joinTeam(code: created.code) }
            guard joined.outcome == .joined else { throw CreateError.makerNotOnTeam }
            return TeamCreated(code: joined.teamCode, name: created.name)
        } catch {
            throw CreateError.makerNotOnTeam
        }
    }

    /// Asks the server to put this device on a team. A team that approves new players answers `.pending`.
    /// Throws `APIError.teamNotFound` for a code nobody has made, and `APIError.joinDeclinedRecently`
    /// when the captain turned this device away within the week. The result's `teamCode` is the
    /// server's own code for the team, which is the one to keep it under.
    static func join(code: String) async throws -> JoinResult {
        #if DEBUG
        if usesNoNetwork { return JoinResult(outcome: .joined, teamCode: code) }
        #endif
        ServerDataDeletion.endAwaitingTeamUse(in: AppGroup.defaults)
        return try await run { try await $0.joinTeam(code: code) }
    }

    /// What the server says about a team this device is on: its name, who captains it, and whether it has Team.
    static func teamInfo(code: String) async throws -> TeamInfo {
        #if DEBUG
        if usesNoNetwork { return TeamInfo(name: nil, joinPolicy: .approval, teamFeatures: true) }
        #endif
        return try await run { try await $0.team(code: code) }
    }

    // MARK: Captain's approval

    /// Who is waiting to join `code`. Only its captain may ask.
    static func joinRequests(code: String) async throws -> [JoinRequest] {
        #if DEBUG
        if usesNoNetwork { return [] }
        #endif
        return try await run { try await $0.joinRequests(code: code) }
    }

    static func decide(_ request: JoinRequest, teamCode: String, accept: Bool) async throws {
        #if DEBUG
        if usesNoNetwork { return }
        #endif
        let memberID = request.memberID
        try await run { try await $0.decide(joinRequest: memberID, teamCode: teamCode, accept: accept) }
    }

    static func setJoinPolicy(_ policy: JoinPolicy, teamCode: String) async throws {
        #if DEBUG
        if usesNoNetwork { return }
        #endif
        try await run { try await $0.setJoinPolicy(policy, teamCode: teamCode) }
    }

    /// Finds out whether the captain has let this device in yet, for each team it is waiting to join.
    static func refreshWaitingTeams() async {
        #if DEBUG
        if usesNoNetwork { return }
        #endif
        let settings = SettingsStore.shared
        let waiting = settings.teamMemberships.filter(\.isPending).map(\.code)
        guard !waiting.isEmpty, DeviceRegistration.registrar.canRegister,
              let listed = try? await run({ try await $0.deviceTeams() }) else { return }
        for code in waiting {
            if let row = listed.first(where: { $0.teamCode.caseInsensitiveCompare(code) == .orderedSame }) {
                switch row.status {
                case .active: settings.letIn(code)
                case .declined: settings.turnedAway(code, because: String(localized: "The captain didn't accept your request to join."))
                case .pending: break
                // Asking again makes a fresh request.
                case .expired: await askAgain(code)
                }
                continue
            }
            // No longer listed: it was decided, or it was swept. Asking again is how to tell which.
            await askAgain(code)
        }
    }

    private static func askAgain(_ code: String) async {
        let settings = SettingsStore.shared
        guard joinPlan.mayTry(code) else { return }
        do {
            let result = try await run { try await $0.joinTeam(code: code) }
            joinPlan.succeeded(code)
            switch result.outcome {
            case .joined: settings.letIn(code)
            case .pending: break
            }
        } catch APIError.joinDeclinedRecently {
            settings.turnedAway(code, because: String(localized: "The captain didn't accept your request to join."))
        } catch APIError.teamNotFound {
            settings.turnedAway(code, because: String(localized: "That team isn't taking requests any more."))
        } catch {
            joinFailed(error, code: code)
        }
    }

    /// Whether this player may add notes to events: the captain and coaches, by the server's roster.
    /// False when the roster can't be read.
    static func canAddNotes(code: String) async -> Bool {
        #if DEBUG
        if TeamStub.current != nil { return true }
        #endif
        return (try? await teamInfo(code: code).canAddNotes) ?? false
    }

    static func annotate(_ event: TeamEvent, note: String) async throws {
        #if DEBUG
        if TeamStub.current != nil { return }
        #endif
        let (id, matchUUID) = (event.id, event.matchUUID)
        try await run { try await $0.annotateEvent(id: id, matchUUID: matchUUID, label: note) }
    }

    // MARK: Membership

    /// Tells the server which teams this device is on. Joining works offline; this catches up later.
    /// What it can't deliver now it tries again next time.
    static func tellServerAboutTeams() async {
        #if DEBUG
        if TeamStub.current != nil { return }
        #endif
        // One at a time: a leave and a join of the same team must arrive in order.
        let earlier = telling
        let task = Task {
            await earlier?.value
            await tell()
        }
        telling = task
        await task.value
    }

    private static var telling: Task<Void, Never>?

    /// Which teams the server has refused, and when each may be asked again.
    static let joinPlan = TeamJoinPlan(defaults: AppGroup.defaults)

    /// The player tapped Try Again on a team the server turned down: one more attempt goes out.
    static func tryJoinAgain(_ code: String) async {
        joinPlan.allowOneAttempt(code)
        await tellServerAboutTeams()
    }

    /// What to do about a join the server didn't take, beyond the cases handled where it was sent.
    private static func joinFailed(_ error: Error, code: String) {
        let settings = SettingsStore.shared
        switch joinPlan.record(error, for: code) {
        case .removed: settings.turnedAway(code, because: String(localized: "You were taken off this team."))
        case .archived: settings.turnedAway(code, because: String(localized: "This team has been closed."))
        case .refused:
            let name = settings.teamName(code, sharedName: nil)
            let notice = String(localized: "The team service turned down your request to join. Open the team and tap Try Again.")
            settings.joinNotice = name.map { "\($0): \(notice)" } ?? notice
        case .waiting: break
        }
        MatchLog.error("Joining a team on the server failed: \(error.localizedDescription)", category: "team")
    }

    private static func tell() async {
        let settings = SettingsStore.shared
        guard DeviceRegistration.registrar.canRegister, !ServerDataDeletion.awaitsTeamUse(in: AppGroup.defaults) else { return }
        for code in settings.leftTeams {
            guard settings.leftTeams.contains(code) else { continue }
            do {
                try await run { try await $0.leaveTeam(code: code) }
            } catch APIError.httpStatus(404) {
                // Never knew about it.
            } catch { continue }
            settings.leftTeams.removeAll { $0 == code }
        }
        // A team that has yet to say yes is asked about in `refreshWaitingTeams`, not asked again here.
        for code in settings.teamMemberships.filter({ !$0.isPending }).map(\.code) where !settings.confirmedTeams.contains(code) {
            guard joinPlan.mayTry(code) else { continue }
            do {
                let result = try await run { try await $0.joinTeam(code: code) }
                joinPlan.succeeded(code)
                // Left while this was on its way? Then leaving is what stands.
                guard settings.teamMemberships.contains(where: { $0.code == code }) else { continue }
                // The team is known to the server by its own code, whatever was typed to join it.
                let teamCode = settings.useServersCode(result.teamCode, for: code)
                switch result.outcome {
                case .joined: settings.confirmedTeams.append(teamCode)
                case .pending: settings.waitForCaptain(teamCode)
                }
            } catch APIError.teamNotFound {
                await remakeIfStartedHere(code)
            } catch APIError.joinDeclinedRecently {
                settings.turnedAway(code, because: String(localized: "The captain didn't accept your request to join."))
            } catch {
                joinFailed(error, code: code)
            }
        }
    }

    /// A team this phone started before the server handed out codes may never have reached it.
    /// The captain's phone makes it there, takes the code the server gives, and tells the player once.
    /// A team somebody else started stays as it is, for its player to remove.
    private static func remakeIfStartedHere(_ code: String) async {
        let settings = SettingsStore.shared
        guard let membership = settings.team(code),
              TeamCodeMigration.startedHere(membership, playerName: settings.playerName) else {
            MatchLog.error("The server has no such team", category: "team")
            return
        }
        // The same key for every try at this team, so a lost answer never makes two.
        let keyName = "teamMigrationKey.\(code)"
        let key = AppGroup.defaults.string(forKey: keyName).flatMap(UUID.init) ?? UUID()
        AppGroup.defaults.set(key.uuidString, forKey: keyName)
        let name = membership.name ?? String(localized: "Team \(code)")
        do {
            let created = try await run { try await $0.createTeam(name: name, idempotencyKey: key) }
            // The settings publish to SwiftUI, so they change on the main actor.
            await MainActor.run {
                let outcome = TeamCodeMigration.apply(created, replacing: code, memberships: settings.teamMemberships,
                                                      teamCode: settings.teamCode, viewedTeam: settings.viewedTeam)
                settings.teamMemberships = outcome.memberships
                settings.teamCode = outcome.teamCode
                settings.viewedTeam = outcome.viewedTeam
                settings.confirmedTeams.removeAll { $0 == code }
                settings.pendingTeamCodeChange = outcome.change
            }
            AppGroup.defaults.removeObject(forKey: keyName)
            // Matches already waiting to upload would otherwise start a second team under the old code.
            NotificationCenter.default.post(name: .teamCodeMigrated, object: nil,
                                            userInfo: ["oldCode": code, "newCode": created.code])
            _ = try? await run { try await $0.joinTeam(code: created.code) }
            if settings.teamMemberships.contains(where: { $0.code == created.code }) {
                await MainActor.run { settings.confirmedTeams.append(created.code) }
            }
        } catch APIError.httpStatus(409) {
            // The team an earlier try made is gone: the next try is a new attempt.
            AppGroup.defaults.removeObject(forKey: keyName)
        } catch {
            MatchLog.error("Making a team on the server failed: \(error.localizedDescription)", category: "team")
        }
    }

    // MARK: Subscriptions

    /// Shows the server a signed transaction. It answers with everything this device now holds.
    static func sendReceipt(_ jws: String) async throws -> ServerEntitlements {
        try await run { try await $0.postReceipt(jws: jws) }
    }

    static func entitlements() async throws -> ServerEntitlements {
        try await run { try await $0.entitlements() }
    }

    static func attach(originalTransactionID: String, to teamCode: String) async throws -> ServerEntitlements {
        try await run { try await $0.attachTeamSubscription(originalTransactionID: originalTransactionID, teamCode: teamCode) }
    }

    static func detach(originalTransactionID: String) async throws {
        try await run { try await $0.detachTeamSubscription(originalTransactionID: originalTransactionID) }
    }

    // MARK: Client

    /// Runs a call as this device, registering it first if it hasn't been.
    private static func run<T>(_ operation: @Sendable (APIClient) async throws -> T) async throws -> T {
        try await DeviceRegistration.registrar.perform(operation)
    }

    /// What went wrong, for a person.
    static func explain(_ error: Error) -> String {
        switch error {
        case let error as URLError where [.notConnectedToInternet, .dataNotAllowed, .networkConnectionLost].contains(error.code):
            return String(localized: "You're offline. Connect and try again.")
        case CreateError.makerNotOnTeam:
            return String(localized: "Your team is made, but you're not on it yet. Try Again.")
        case DeviceRegistrationError.unsupported:
            return String(localized: "Teams aren't available on this device.")
        case DeviceRegistrationError.revoked, APIError.deviceSecret(.revoked):
            return String(localized: "This device can't use teams anymore. Contact support.")
        case DeviceRegistrationError.notPermitted where isWaitingForServerDeletion:
            return String(localized: "Match Tracks is waiting for our server to confirm that your data is deleted. Teams will be available again after that.")
        case DeviceRegistrationError.notPermitted:
            return String(localized: "Teams aren't available until you've answered the age question in Settings.")
        case DeviceRegistrationError.identityChanged:
            return String(localized: "We couldn’t reach this iPhone’s earlier data. Contact us and we’ll help.")
        case is DeviceRegistrationError, APIError.deviceSecret:
            return String(localized: "Team features are still setting up on this device. Try again in a moment.")
        case APIError.rateLimited:
            return String(localized: "The team service is busy. Try again in a few minutes.")
        case APIError.teamNotFound:
            return String(localized: "No team has that code. Check it with whoever sent it.")
        case APIError.joinDeclinedRecently:
            return String(localized: "That team's captain didn't accept your last request. You can ask again in a week.")
        case APIError.rejected(403, "not_team_captain"), APIError.rejected(403, "not_captain"):
            return String(localized: "Only a team's captain can do that.")
        case APIError.rejected(403, "not_team_owner"):
            return String(localized: "Only the team's owner can do that.")
        case APIError.rejected(403, "consent_cannot_be_lowered"):
            return String(localized: "A team that asks for guardian consent can't stop asking.")
        case APIError.httpStatus(400), APIError.rejected(400, _):
            return String(localized: "The team service couldn't use that. Check it, update Match Tracks if it's out of date, and try again.")
        case APIError.httpStatus(401), APIError.httpStatus(403), APIError.rejected(401, _), APIError.rejected(403, _):
            return String(localized: "This team isn't sharing with you. You may have been taken off it, or the code may be wrong.")
        default:
            return String(localized: "The team service isn't answering. Your own matches are safe.")
        }
    }

    /// Why the server kept a signed transaction out, for a person. Nil when it says nothing the person can act on.
    static func explainReceipt(_ error: Error) -> String? {
        switch ReceiptProblem(error) {
        case .familySharedNotSupported: String(localized: "Family Sharing isn't supported for this subscription.")
        case .accountTokenMismatch, .subscriptionClaimed, .accountTokenConflict:
            String(localized: "This subscription is linked to another phone. If that's your old phone, contact us and we'll move it.")
        // Nothing the player can do: a log line only (see `EntitlementStore.syncWithServer`).
        case .environmentNotAllowed, nil: nil
        }
    }

    /// Why Team couldn't go on a team, for a person.
    static func explainAttach(_ error: Error) -> String {
        switch TeamAttachProblem(error) {
        case .notPayer: String(localized: "That Team subscription is paid for from another device. Open Match Tracks there to choose its team.")
        case .notTeamCaptain: String(localized: "Only a team's captain can put Team on it.")
        case .entitlementInactive: String(localized: "That Team subscription has ended. Renew it, then try again.")
        case .teamAlreadyCovered: String(localized: "That team already has Team from another subscription.")
        case nil: explain(error)
        }
    }

    /// Whether the server says this player isn't on the team.
    static func isTurnedAway(_ error: Error) -> Bool {
        guard case APIError.httpStatus(let status) = error else { return false }
        return status == 401 || status == 403
    }

    static func explainNote(_ error: Error) -> String {
        switch error {
        case APIError.teamSubscriptionRequired, APIError.httpStatus(402):
            return String(localized: "This team doesn't have Team, so it can't take notes.")
        case APIError.rejected(403, "not_allowed"):
            return String(localized: "Only the captain or a coach can add notes.")
        case APIError.httpStatus(403):
            return String(localized: "Match Tracks couldn't confirm your subscription yet. Try again in a minute.")
        default: return explain(error)
        }
    }
}

extension Notification.Name {
    /// A team's code changed on the server; `userInfo` has `oldCode` and `newCode`.
    static let teamCodeMigrated = Notification.Name("teamCodeMigrated")
}
