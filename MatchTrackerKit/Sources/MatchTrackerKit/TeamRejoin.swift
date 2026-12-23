import Foundation

/// A team this phone has to join again, and the one note about being listed twice.
public struct TeamRejoinState: Codable, Equatable, Sendable {
    /// Teams that were active here before this phone became a new device, until the server says it is
    /// active on them again.
    public private(set) var needing: [String] = []
    /// Teams that are active again and haven't been told about being listed twice.
    public private(set) var noteDue: [String] = []
    /// Teams that have been told.
    public private(set) var noteShown: [String] = []
    /// This phone became a new device, whether or not it had teams. Until Delete My Server Data.
    public private(set) var phoneIsNew = false

    public init() {}

    private enum CodingKeys: String, CodingKey { case needing, noteDue, noteShown, phoneIsNew }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        needing = try container.decodeIfPresent([String].self, forKey: .needing) ?? []
        noteDue = try container.decodeIfPresent([String].self, forKey: .noteDue) ?? []
        noteShown = try container.decodeIfPresent([String].self, forKey: .noteShown) ?? []
        phoneIsNew = try container.decodeIfPresent(Bool.self, forKey: .phoneIsNew) ?? false
    }

    /// Whether `code` needs joining again: the server has yet to say this phone is active on it.
    public func needsRejoining(_ code: String, confirmed: [String]) -> Bool {
        needing.contains(code) && !confirmed.contains(code)
    }

    /// - Parameter phoneIsNew: the change of id belongs to a restore.
    public mutating func begin(_ codes: [String], phoneIsNew: Bool = false) {
        if phoneIsNew { self.phoneIsNew = true }
        for code in codes where !needing.contains(code) { needing.append(code) }
    }

    /// Takes back the marks made since `before` was taken, and keeps the ones from earlier.
    public mutating func undoMarks(addedSince before: TeamRejoinState) {
        needing.removeAll { !before.needing.contains($0) }
        phoneIsNew = before.phoneIsNew
    }

    /// A team the server now lists as active stops needing it, and is due the note unless it has had it.
    public mutating func settle(confirmed: [String]) {
        for code in needing where confirmed.contains(code) {
            needing.removeAll { $0 == code }
            if !noteShown.contains(code), !noteDue.contains(code) { noteDue.append(code) }
        }
    }

    public mutating func noteSeen(_ code: String) {
        noteDue.removeAll { $0 == code }
        if !noteShown.contains(code) { noteShown.append(code) }
    }

    /// The team ended for this player, or is held under another code now.
    public mutating func forget(_ code: String) {
        needing.removeAll { $0 == code }
        noteDue.removeAll { $0 == code }
    }

    public mutating func forgetAll() {
        needing = []
        noteDue = []
        phoneIsNew = false
    }

    public mutating func rename(_ code: String, to newCode: String) {
        guard code != newCode else { return }
        needing = needing.map { $0 == code ? newCode : $0 }.uniqued()
        noteDue = noteDue.map { $0 == code ? newCode : $0 }.uniqued()
    }
}

private extension Array where Element: Hashable {
    func uniqued() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}

public enum TeamRejoin {
    /// Giving up on a deletion clears what the new id just marked, and only when the id really changed:
    /// when it didn't, what was marked before is still true.
    public static func clearsMarksAfterStoppingWaiting(idBefore: UUID?, idAfter: UUID?) -> Bool {
        idBefore != nil && idAfter != nil && idBefore != idAfter
    }

    /// `teamsToRejoin` for the change of id that belongs to a restore, which uses the restore up: the flag
    /// is cleared in the same step, so a later change of id marks nothing.
    public static func teamsToRejoinUsing(restoredFlag: inout Bool, memberships: [TeamMembership], confirmed: [String]) -> [String] {
        defer { restoredFlag = false }
        return teamsToRejoin(memberships: memberships, confirmed: confirmed, becameNewDevice: restoredFlag)
    }

    /// The teams to join again when this phone becomes a new device: those the server had as active
    /// here. Nothing for a phone that didn't come from another one, for a team still waiting for its
    /// first yes, or for one the server never had.
    public static func teamsToRejoin(memberships: [TeamMembership], confirmed: [String], becameNewDevice: Bool) -> [String] {
        guard becameNewDevice else { return [] }
        return memberships.filter { !$0.isPending && $0.isKnownToServer != false && confirmed.contains($0.code) }.map(\.code)
    }
}

/// What to tell a player about a team they have to join again.
public enum TeamRejoinNote: Equatable, Sendable {
    /// The server hasn't answered this phone's request yet.
    case notRejoinedYet
    /// The captain has been asked, and is somebody else.
    case askCaptain
    /// The captain has been asked, and could be this player.
    case captainOrContactUs

    public static func note(for membership: TeamMembership, playerName: String) -> TeamRejoinNote {
        guard membership.isPending else { return .notRejoinedYet }
        return couldBeCaptain(membership, playerName: playerName) ? .captainOrContactUs : .askCaptain
    }

    /// Whether this player started the team, or was its captain as far as this phone knows.
    public static func couldBeCaptain(_ membership: TeamMembership, playerName: String) -> Bool {
        if TeamCodeMigration.startedHere(membership, playerName: playerName) { return true }
        let captain = membership.captainName?.trimmingCharacters(in: .whitespaces) ?? ""
        return !captain.isEmpty && captain == playerName.trimmingCharacters(in: .whitespaces)
    }

    public var offersContact: Bool { self == .captainOrContactUs }
}

/// The email a player can send to get back onto a team from a new phone. The player sees it before
/// sending. It holds the team's name and, when the server gave one, the request's member id: never a
/// team or invite code, a device id, a player's name or anything about matches.
public enum TeamRejoinHelpEmail {
    public static let subject = "Match Tracks on a new phone"

    /// - Parameter asCaptain: the player was the team's captain and asks for this phone to be made captain.
    public static func body(for team: TeamMembership, among teams: [TeamMembership], asCaptain: Bool = false) -> String {
        var lines = [asCaptain ? "I was this team's captain and my old phone is gone. Please make this phone captain."
                               : "I have a new phone and I'm not on my team's list yet. Please help me get back on."]
        if let name = DeletionHelpEmail.name(of: team, among: teams) { lines.append("My team: \(name).") }
        if let memberID = safeMemberID(of: team, among: teams) { lines.append("Member id: \(memberID).") }
        return lines.joined(separator: "\n\n") + "\n"
    }

    public static func url(for team: TeamMembership, among teams: [TeamMembership], asCaptain: Bool = false) -> URL {
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = DeletionHelpEmail.address
        components.queryItems = [URLQueryItem(name: "subject", value: subject),
                                 URLQueryItem(name: "body", value: body(for: team, among: teams, asCaptain: asCaptain))]
        return components.url!
    }

    private static func safeMemberID(of team: TeamMembership, among teams: [TeamMembership]) -> String? {
        guard let memberID = team.requestMemberID?.trimmingCharacters(in: .whitespacesAndNewlines), !memberID.isEmpty,
              !DeletionHelpEmail.codes(of: teams).contains(where: { memberID.caseInsensitiveCompare($0) == .orderedSame }) else { return nil }
        return memberID
    }
}

/// The rejoin state, read, changed and written back under one lock, so changes made at the same moment
/// (the upload queue's and the main thread's) can't overwrite each other. Nothing run under the lock may call
/// back into whatever owns this.
public final class TeamRejoinHolder: @unchecked Sendable {
    private let lock = NSLock()
    private let read: @Sendable () -> TeamRejoinState
    private let write: @Sendable (TeamRejoinState) -> Void

    public init(read: @escaping @Sendable () -> TeamRejoinState, write: @escaping @Sendable (TeamRejoinState) -> Void) {
        self.read = read
        self.write = write
    }

    public var state: TeamRejoinState { lock.withLock { read() } }

    /// - Returns: whether the state changed (and so was written).
    @discardableResult
    public func change(_ edit: (inout TeamRejoinState) -> Void) -> Bool {
        lock.withLock {
            let before = read()
            var after = before
            edit(&after)
            guard after != before else { return false }
            write(after)
            return true
        }
    }

    /// Settles against the confirmed teams as they are when the change is made, under the same lock.
    @discardableResult
    public func settle(readingConfirmed confirmed: () -> [String]) -> Bool {
        change { $0.settle(confirmed: confirmed()) }
    }

    /// The id changed: the teams that were active here are the ones to join again, and a restore is used up.
    /// - Returns: whether the state changed.
    @discardableResult
    public func beginAfterIdChange(restoredFlag: inout Bool, memberships: [TeamMembership], confirmed: [String]) -> Bool {
        let wasRestore = restoredFlag
        let codes = TeamRejoin.teamsToRejoinUsing(restoredFlag: &restoredFlag, memberships: memberships, confirmed: confirmed)
        return change { $0.begin(codes, phoneIsNew: wasRestore) }
    }
}
