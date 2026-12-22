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
    /// Bumped by every change made here, so a sync can tell the server's answer is out of date.
    @ObservationIgnored private var changeCount = 0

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
        changeCount += 1
        blockList.block(name: name, memberID: memberID, teamCode: teamCode)
        save()
        guard let memberID, talksToServer else { return }
        Task { await sendBlock(memberID) }
    }

    func unblock(_ member: BlockedMember) {
        changeCount += 1
        blockList.unblock(member)
        save()
        guard let memberID = member.memberID, talksToServer else { return }
        Task { await sendUnblock(memberID) }
    }

    private func sendBlock(_ memberID: String) async {
        do {
            try await DeviceRegistration.registrar.perform { try await $0.block(memberID: memberID) }
            changeCount += 1
            blockList.didBlockOnServer(memberID: memberID)
        } catch let error as APIError where error.refusesMember {
            // The server says it has no such member (or it's this device's own): the name is all that hides them.
            changeCount += 1
            blockList.keepByNameOnly(memberID: memberID)
        } catch {
            return // Anything else says nothing about them: sent again at the next sync.
        }
        save()
    }

    private func sendUnblock(_ memberID: String) async {
        guard (try? await DeviceRegistration.registrar.perform({ try await $0.unblock(memberID: memberID) })) != nil else { return }
        changeCount += 1
        blockList.didUnblockOnServer(memberID)
        save()
    }

    /// Brings this device's list in line with the server's, and sends what the server hasn't heard.
    /// Blocks are only ever added here: one the server lacks is sent again, never dropped.
    func sync() async {
        guard talksToServer else { return }
        blockList.bindToServer(deviceID: DeviceRegistration.credentials.deviceID)
        for memberID in blockList.memberIDsToUnblock { await sendUnblock(memberID) }
        let startedAt = changeCount
        guard let remote = try? await DeviceRegistration.registrar.perform({ try await $0.blocks() }) else { return }
        // Blocked or unblocked while that was on its way: its list can't be trusted to be the latest.
        let unsent = blockList.reconcile(with: remote, remoteIsCurrent: changeCount == startedAt)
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
        try await DeviceRegistration.registrar.perform {
            try await $0.report(target, teamCode: teamCode, reason: reason, note: note)
        }
    }

    /// What went wrong, for a person.
    static func explain(_ error: Error) -> String {
        switch error {
        case let error as URLError where [.notConnectedToInternet, .dataNotAllowed, .networkConnectionLost].contains(error.code):
            return String(localized: "You're offline. Connect and try again.")
        case DeviceRegistrationError.revoked, APIError.deviceSecret(.revoked):
            return TeamService.explain(DeviceRegistrationError.revoked)
        case is DeviceRegistrationError, APIError.deviceSecret:
            return String(localized: "Reporting is still setting up on this device. Try again in a moment.")
        case APIError.rejected(429, "report_limit_reached"):
            return String(localized: "You've reached today's report limit. Try again later, or contact support.")
        case APIError.rateLimited:
            return TeamService.explain(error)
        default:
            return String(localized: "The report didn't go through. Try again in a moment.")
        }
    }
}

/// The ids the server has given the names on a team screen. Two teammates can share a name (or both
/// be "No name"), so a name only stands for an id when exactly one person has been seen with it.
/// Rows that come with their own `memberID` should use that instead.
struct MemberDirectory {
    private var idsByName: [String: Set<String>] = [:]

    mutating func note(name: String, memberID: String?) {
        guard let memberID else { return }
        idsByName[name, default: []].insert(memberID)
    }

    func memberID(forName name: String) -> String? {
        guard let ids = idsByName[name], ids.count == 1 else { return nil }
        return ids.first
    }
}
