// TeamSafety.swift
// MatchTracker

import Foundation
import MatchTrackerKit
import os

/// Who this device has blocked, and sending reports. Blocking hides somebody here at once and tells
/// the server when it can; the server then leaves their comments and events out for this device.
/// A note a coach added to somebody else's event isn't covered, so a blocked coach's notes can still
/// show there; Report Note is how to flag one.
@Observable
@MainActor
final class TeamSafetyStore {
    static let shared = TeamSafetyStore()

    private(set) var blockList: BlockList
    @ObservationIgnored private let defaults: UserDefaults?
    /// Bumped by every change made here, so a sync can tell the server's answer is out of date.
    @ObservationIgnored private var changeCount = 0

    private static let defaultsKey = "teamBlockList"
    private static let seenKey = "teamSeenMembers"
    private static let unreadableKey = "teamBlockList.unreadable"
    private static let lastUnreadableKey = "teamBlockList.lastUnreadableDigest"
    private static let unreadableSeenKey = "teamBlockList.unreadableSeen"
    @ObservationIgnored private var seenMembers = SeenMembers()
    @ObservationIgnored private var retryIsScheduled = false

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
        let saved = BlockListStorage.read(AppGroup.defaults.data(forKey: Self.defaultsKey))
        blockList = saved.list
        let wasSeen = AppGroup.defaults.bool(forKey: Self.unreadableSeenKey)
        if !UnreadableBlocksNotice.isSeen(afterReading: saved.unreadable, lastUnreadableDigest: AppGroup.defaults.data(forKey: Self.lastUnreadableKey), wasSeen: wasSeen) && wasSeen {
            AppGroup.defaults.removeObject(forKey: Self.unreadableSeenKey)
        }
        if let unreadable = saved.unreadable { AppGroup.defaults.set(UnreadableBlocksNotice.digest(of: unreadable), forKey: Self.lastUnreadableKey) }
        if let unreadable = saved.unreadable {
            // Kept beside the list that replaces it, never written over; the first one stays.
            if AppGroup.defaults.data(forKey: Self.unreadableKey) == nil { AppGroup.defaults.set(unreadable, forKey: Self.unreadableKey) }
            Logger(subsystem: "MatchTracker", category: "blocks").error("The saved list of blocks could not be read; it was kept aside (\(unreadable.count) bytes).")
        }
        seenMembers = AppGroup.defaults.data(forKey: Self.seenKey).flatMap { try? JSONDecoder().decode(SeenMembers.self, from: $0) } ?? SeenMembers()
        // A team held under a new code keeps its blocks.
        NotificationCenter.default.addObserver(forName: .teamCodeMigrated, object: nil, queue: .main) { [weak self] note in
            guard let old = note.userInfo?["oldCode"] as? String, let new = note.userInfo?["newCode"] as? String else { return }
            MainActor.assumeIsolated {
                self?.blockList.moveTeam(from: old, to: new)
                self?.save()
            }
        }
    }

    /// What Blocked People says about a saved list that could not be read, if it could not.
    var unreadableNotice: UnreadableBlocksNotice? {
        UnreadableBlocksNotice.of(savedListWasUnreadable: defaults?.data(forKey: Self.unreadableKey) != nil,
                                  hasBeenSeen: defaults?.bool(forKey: Self.unreadableSeenKey) ?? false, in: blockList)
    }

    /// The player has had the notice in front of them: it goes once the server's blocks have been read.
    func unreadableNoticeWasSeen() {
        guard unreadableNotice != nil else { return }
        defaults?.set(true, forKey: Self.unreadableSeenKey)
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

    /// Lifts every block of this person, on every team.
    func unblock(_ person: BlockedPerson) {
        changeCount += 1
        let ids = person.entries.compactMap(\.memberID)
        blockList.unblock(person)
        save()
        guard talksToServer else { return }
        Task { await sendUnblocks(ids) }
    }

    func unblock(_ member: BlockedMember) {
        changeCount += 1
        blockList.unblock(member)
        save()
        guard let memberID = member.memberID, talksToServer else { return }
        Task { await sendUnblocks([memberID]) }
    }

    private func sendBlock(_ memberID: String) async {
        let outcome = await BlockSendOutcome.of { try await DeviceRegistration.registrar.perform { try await $0.block(memberID: memberID) } }
        guard blockList.apply(outcome, toBlockOf: memberID) else { return }
        changeCount += 1
        save()
    }

    /// - Returns: whether the server lifted a block. That takes every block of the person.
    private func sendUnblock(_ memberID: String) async -> Bool {
        let outcome = await UnblockOutcome.of { try await DeviceRegistration.registrar.perform { try await $0.unblock(memberID: memberID) } }
        guard blockList.apply(outcome, toUnblockOf: memberID) else { return false }
        if outcome == .lifted { blockList.didLift() }
        changeCount += 1
        save()
        return outcome == .lifted
    }

    /// Then reads the list again, so blocks of the same person on other teams that the server lifted with them aren't sent again.
    private func sendUnblocks(_ memberIDs: [String]) async {
        var didLift = false
        for memberID in memberIDs {
            if await sendUnblock(memberID) { didLift = true }
        }
        if didLift { await sync(afterLifting: true) }
    }

    /// Brings this device's list in line with the server's, and sends what the server hasn't heard.
    /// Blocks are only ever added here: one the server lacks is sent again, never dropped. After a new
    /// device id they wait until the person is seen on a team (see `BlockList.bindToServer`).
    /// - Returns: whether the blocks are known to be read: true too when there was no need to read them.
    @discardableResult
    func sync(afterLifting: Bool = false) async -> Bool {
        guard talksToServer else { return true }
        guard let deviceID = DeviceRegistration.credentials.deviceID else { return false }
        if blockList.bindToServer(deviceID: deviceID) {
            // Everybody is new to a device the server hasn't met: each person's block goes when they are next seen.
            seenMembers = SeenMembers()
            defaults?.set(try? JSONEncoder().encode(seenMembers), forKey: Self.seenKey)
        }
        guard blockList.needsRead(hasTeam: SettingsStore.shared.teamMemberships.contains { !$0.isPending }) else { return true }
        var didLift = afterLifting
        for memberID in blockList.memberIDsToUnblock {
            if await sendUnblock(memberID) { didLift = true }
        }
        let startedAt = changeCount
        guard let remote = try? await DeviceRegistration.registrar.perform({ try await $0.blocks() }) else { return false }
        blockList.didRead()
        // Blocked or unblocked while that was on its way: its list can't be trusted to be the latest.
        let unsent = blockList.reconcile(with: remote, remoteIsCurrent: changeCount == startedAt, afterLifting: didLift)
        save()
        for memberID in unsent { await sendBlock(memberID) }
        return true
    }

    /// Reads the server's blocks, and once more soon if that failed, so the team shows meanwhile.
    func syncAndRetryOnce() async {
        guard talksToServer, DeviceRegistration.credentials.deviceID != nil else { return }
        let didRead = await sync()
        guard !didRead, !retryIsScheduled else { return }
        retryIsScheduled = true
        try? await Task.sleep(for: .seconds(30))
        retryIsScheduled = false
        await sync()
    }

    /// A member id not seen on this team before: the blocks are read first, so nobody blocked is shown for a moment.
    /// The ids count as seen only once that read has worked, so a failed one is made again the next time.
    /// A block the server didn't know whose id appears is sent once more.
    func noteMembers(_ memberIDs: [String], teamCode: String) async {
        guard talksToServer else { return }
        if !seenMembers.unseen(memberIDs, inTeam: teamCode).isEmpty, await sync() {
            seenMembers.note(memberIDs, inTeam: teamCode)
            defaults?.set(try? JSONEncoder().encode(seenMembers), forKey: Self.seenKey)
        }
        let again = blockList.membersToTryAgain(seen: Set(memberIDs))
        guard !again.isEmpty else { return }
        save()
        for memberID in again { await sendBlock(memberID) }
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
