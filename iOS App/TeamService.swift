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
        }
    }

    // MARK: Starting and joining

    /// Whether this device can use teams at all: it has to prove it's a real install. The
    /// debug screens and stubs work without any network, so they always can.
    static var isAvailable: Bool {
        #if DEBUG
        if usesNoNetwork { return true }
        #endif
        return DeviceRegistration.registrar.canRegister
    }

    #if DEBUG
    /// Screenshot and UI-test runs (`-TeamStub`, `-TeamScreen`) never reach the server.
    static var usesNoNetwork: Bool { TeamStub.current != nil || TeamDebugGallery.screen != nil }
    #endif

    /// Makes a team on the server, which picks its code. `idempotencyKey` stays the same across
    /// retries of one attempt.
    static func create(name: String, idempotencyKey: UUID) async throws -> TeamCreated {
        #if DEBUG
        if usesNoNetwork { return TeamCreated(code: TeamInvite.newCode(), name: name) }
        #endif
        return try await run { try await $0.createTeam(name: name, idempotencyKey: idempotencyKey) }
    }

    /// Asks the server to put this device on a team. Throws `APIError.teamNotFound` for a code
    /// nobody has made.
    static func join(code: String) async throws {
        #if DEBUG
        if usesNoNetwork { return }
        #endif
        try await run { try await $0.joinTeam(code: code) }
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

    private static func tell() async {
        let settings = SettingsStore.shared
        guard DeviceRegistration.registrar.canRegister else { return }
        for code in settings.leftTeams {
            guard settings.leftTeams.contains(code) else { continue }
            do {
                try await run { try await $0.leaveTeam(code: code) }
            } catch APIError.httpStatus(404) {
                // Never knew about it.
            } catch { continue }
            settings.leftTeams.removeAll { $0 == code }
        }
        for code in settings.teamMemberships.map(\.code) where !settings.confirmedTeams.contains(code) {
            do {
                try await run { try await $0.joinTeam(code: code) }
                // Left while this was on its way? Then leaving is what stands.
                if settings.teamMemberships.contains(where: { $0.code == code }) { settings.confirmedTeams.append(code) }
            } catch APIError.teamNotFound {
                await remakeIfStartedHere(code)
            } catch {
                MatchLog.error("Joining a team on the server failed: \(error.localizedDescription)", category: "team")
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
            MatchLog.error("The server has no team \(code)", category: "team")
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
            try? await run { try await $0.joinTeam(code: created.code) }
            if settings.teamMemberships.contains(where: { $0.code == created.code }) {
                await MainActor.run { settings.confirmedTeams.append(created.code) }
            }
        } catch APIError.httpStatus(409) {
            // The team an earlier try made is gone: the next try is a new attempt.
            AppGroup.defaults.removeObject(forKey: keyName)
        } catch {
            MatchLog.error("Making team \(code) on the server failed: \(error.localizedDescription)", category: "team")
        }
    }

    static func sendReceipt(_ jws: String) async {
        #if DEBUG
        if TeamStub.current != nil { return }
        #endif
        try? await run { try await $0.postReceipt(jws: jws) }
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
        case DeviceRegistrationError.unsupported:
            return String(localized: "Teams aren't available on this device.")
        case DeviceRegistrationError.revoked, APIError.deviceSecret(.revoked):
            return String(localized: "This device can't use teams anymore. Contact support.")
        case is DeviceRegistrationError, APIError.deviceSecret:
            return String(localized: "Team features are still setting up on this device. Try again in a moment.")
        case APIError.teamNotFound:
            return String(localized: "No team has that code. Check it with whoever sent it.")
        case APIError.httpStatus(401), APIError.httpStatus(403):
            return String(localized: "This team isn't sharing with you. You may have been taken off it, or the code may be wrong.")
        default:
            return String(localized: "The team service isn't answering. Your own matches are safe.")
        }
    }

    /// Whether the server says this player isn't on the team.
    static func isTurnedAway(_ error: Error) -> Bool {
        guard case APIError.httpStatus(let status) = error else { return false }
        return status == 401 || status == 403
    }

    static func explainNote(_ error: Error) -> String {
        switch error {
        case APIError.httpStatus(402), APIError.httpStatus(403):
            return String(localized: "MatchTracker couldn't confirm your subscription yet. Try again in a minute.")
        default: return explain(error)
        }
    }
}

extension Notification.Name {
    /// A team's code changed on the server; `userInfo` has `oldCode` and `newCode`.
    static let teamCodeMigrated = Notification.Name("teamCodeMigrated")
}
