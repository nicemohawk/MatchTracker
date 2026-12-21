// TeamSafety.swift
// MatchTracker

import Foundation
import MatchTrackerKit

/// Who this device has blocked, and sending reports. Blocking hides somebody here at once and tells
/// the server when it can; the server hides their notes and events from this device too.
@Observable
@MainActor
final class TeamSafetyStore {
    static let shared = TeamSafetyStore()

    private(set) var blockList: BlockList
    @ObservationIgnored private let defaults: UserDefaults?

    private static let defaultsKey = "teamBlockList"

    private init() {
        #if DEBUG
        // Made-up teams never touch the real list or the network.
        if TeamStub.current != nil {
            defaults = nil
            blockList = BlockList()
            return
        }
        #endif
        defaults = AppGroup.defaults
        blockList = AppGroup.defaults.data(forKey: Self.defaultsKey).flatMap { try? JSONDecoder().decode(BlockList.self, from: $0) } ?? BlockList()
    }

    private var talksToServer: Bool {
        #if DEBUG
        return TeamStub.current == nil
        #else
        return true
        #endif
    }

    private func save() {
        defaults?.set(try? JSONEncoder().encode(blockList), forKey: Self.defaultsKey)
    }

    // MARK: Hiding

    func isBlocked(name: String, memberID: String?, teamCode: String) -> Bool {
        blockList.isBlocked(name: name, memberID: memberID, teamCode: teamCode)
    }

    func visible(_ stats: TeamStats, teamCode: String) -> TeamStats {
        var stats = stats
        stats.players = stats.players.filter { !isBlocked(name: $0.name, memberID: $0.memberID, teamCode: teamCode) }
        return stats
    }

    func visible(_ match: TeamMatchMinutes, teamCode: String, memberID: (String) -> String?) -> TeamMatchMinutes {
        TeamMatchMinutes(kickoff: match.kickoff, lengthMinutes: match.lengthMinutes,
                         minutesByPlayer: match.minutesByPlayer.filter { !isBlocked(name: $0.key, memberID: memberID($0.key), teamCode: teamCode) },
                         goalsByPlayer: match.goalsByPlayer.filter { !isBlocked(name: $0.key, memberID: memberID($0.key), teamCode: teamCode) })
    }

    // MARK: Blocking

    func block(name: String, memberID: String?, teamCode: String) {
        blockList.block(name: name, memberID: memberID, teamCode: teamCode)
        save()
        guard let memberID, talksToServer else { return }
        Task { await sendBlock(memberID) }
    }

    func unblock(_ member: BlockedMember) {
        blockList.unblock(member)
        save()
        guard let memberID = member.memberID, talksToServer else { return }
        Task { await sendUnblock(memberID) }
    }

    private func sendBlock(_ memberID: String) async {
        guard let client = await Self.makeClient() else { return }
        do {
            try await client.block(memberID: memberID)
            blockList.didBlockOnServer(memberID: memberID)
        } catch TeamSafetyError.httpStatus(let status) where status == 400 || status == 404 {
            // The server won't take this one, so the name is all that hides them.
            blockList.keepByNameOnly(memberID: memberID)
        } catch {
            return // Sent again at the next sync.
        }
        save()
    }

    private func sendUnblock(_ memberID: String) async {
        guard let client = await Self.makeClient(), (try? await client.unblock(memberID: memberID)) != nil else { return }
        blockList.didUnblockOnServer(memberID)
        save()
    }

    /// Brings this device's list in line with the server's, and sends what the server hasn't heard.
    func sync() async {
        guard talksToServer, let client = await Self.makeClient() else { return }
        for memberID in blockList.memberIDsToUnblock { await sendUnblock(memberID) }
        guard let remote = try? await client.blocks() else { return }
        let unsent = blockList.reconcile(with: remote)
        save()
        for memberID in unsent { await sendBlock(memberID) }
    }

    // MARK: Reporting

    func report(_ target: ReportTarget, teamCode: String, reason: ReportReason, note: String) async throws {
        #if DEBUG
        if TeamStub.current != nil {
            try? await Task.sleep(for: .milliseconds(300))
            return
        }
        #endif
        guard let client = await Self.makeClient() else { throw TeamSafetyError.notReady }
        try await client.report(target, teamCode: teamCode, reason: reason, note: note)
    }

    /// What went wrong, for a person.
    static func explain(_ error: Error) -> String {
        switch error {
        case let error as URLError where [.notConnectedToInternet, .dataNotAllowed, .networkConnectionLost].contains(error.code):
            return String(localized: "You're offline. Connect and try again.")
        case TeamSafetyError.notReady:
            return String(localized: "Reporting is still setting up on this device. Try again in a moment.")
        default:
            return String(localized: "The report didn't go through. Try again in a moment.")
        }
    }

    // MARK: Client

    /// The one place the device's credentials meet the safety calls. Nil until the device has an id;
    /// without a secret the client refuses to send.
    /// Signed in the same way as every other team call: registered first, with this device's secret.
    private static func makeClient() async -> TeamSafetyClient? {
        guard let secret = try? await DeviceRegistration.registrar.ensureRegistered() else { return nil }
        return TeamSafetyClient(baseURL: SettingsStore.shared.baseURL,
                                deviceID: DeviceRegistration.credentials.deviceID, secret: secret)
    }

}
