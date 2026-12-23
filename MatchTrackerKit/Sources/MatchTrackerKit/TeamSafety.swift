import Foundation
import CryptoKit
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - Reporting and blocking on teams (client side of /devices/{id}/reports and /blocks)

/// What a report points at.
public enum ReportTarget: Sendable, Equatable {
    case matchEvent(UUID)
    /// The note a teammate added to an event; the event's id.
    case coachAnnotation(UUID)
    case teamName(String)
    /// A teammate. `memberID` is nil when the server never said.
    case teamMember(memberID: String?, name: String)
    /// A teammate confirming that a new phone is the team's captain; the id is the new phone's member id.
    case captainRecovery(memberID: String)

    /// The wire `target_type` / `target_id`, plus a line for the note when the server has no id to point at.
    var wire: (type: String, id: String?, noteLine: String?) {
        switch self {
        case .matchEvent(let id): return ("match_event", id.uuidString.lowercased(), nil)
        case .coachAnnotation(let id): return ("coach_annotation", id.uuidString.lowercased(), nil)
        case .teamName(let name): return ("team_name", nil, "Team name: \(name)")
        case .teamMember(let memberID?, _): return ("team_member", memberID, nil)
        case .teamMember(nil, let name): return ("other", nil, "Player: \(name)")
        case .captainRecovery(let memberID): return ("captain_recovery", memberID, nil)
        }
    }
}

/// Why somebody is reporting. The raw value is what the server stores.
public enum ReportReason: String, CaseIterable, Identifiable, Sendable {
    case offensive, spam, impersonation, other

    public var id: String { rawValue }
}

/// One block the server holds. Every field but `member_id` is optional.
public struct RemoteBlock: Codable, Equatable, Sendable {
    public var memberID: String
    public var teamCode: String?
    /// The name the server has for them, if it says.
    public var playerName: String?
    /// The id they have now on the team, when they have left and joined again under a new one.
    public var currentMemberID: String?
    /// The ids they have now on every team both of you are on, when the server says. Nil when it doesn't.
    public var currentMemberIDs: [String]?
    public var createdAt: Date?

    public init(memberID: String, teamCode: String? = nil, playerName: String? = nil, currentMemberID: String? = nil,
                currentMemberIDs: [String]? = nil, createdAt: Date? = nil) {
        self.memberID = memberID
        self.teamCode = teamCode
        self.playerName = playerName
        self.currentMemberID = currentMemberID
        self.currentMemberIDs = currentMemberIDs
        self.createdAt = createdAt
    }

    private enum CodingKeys: String, CodingKey {
        case memberID = "member_id"
        case teamCode = "team_code"
        case playerName = "player_name"
        case currentMemberID = "current_member_id"
        case currentMemberIDs = "current_member_ids"
        case createdAt = "created_at"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        memberID = try container.decode(String.self, forKey: .memberID)
        teamCode = try? container.decodeIfPresent(String.self, forKey: .teamCode)
        playerName = try? container.decodeIfPresent(String.self, forKey: .playerName)
        currentMemberID = try? container.decodeIfPresent(String.self, forKey: .currentMemberID)
        currentMemberIDs = try? container.decodeIfPresent([String].self, forKey: .currentMemberIDs)
        createdAt = (try? container.decodeIfPresent(String.self, forKey: .createdAt)).flatMap { APIClient.timestamp($0) }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(memberID, forKey: .memberID)
        try container.encodeIfPresent(teamCode, forKey: .teamCode)
        try container.encodeIfPresent(playerName, forKey: .playerName)
        try container.encodeIfPresent(currentMemberID, forKey: .currentMemberID)
        try container.encodeIfPresent(currentMemberIDs, forKey: .currentMemberIDs)
        try container.encodeIfPresent(createdAt.map { ISO8601DateFormatter().string(from: $0) }, forKey: .createdAt)
    }
}

/// The reasons the block route gives when it won't take a member at all.
private let refusedMemberReasons: Set<String> = ["member_not_found", "cannot_block_self"]
/// The `410` reason for a member whose data has been erased.
private let memberErasedReason = "member_erased"
/// The `429` reasons that have a line of their own.
private let keptRateLimitReasons: Set<String> = ["report_limit_reached", "recovery_limit"]
/// The reasons the unblock route gives when there is nothing to remove.
private let nothingToUnblockReasons: Set<String> = ["block_not_found", "member_not_found"]

extension APIError {
    /// The server turned this member down for good: it has no such member, or it's this device's own.
    /// Any other refusal (a missing route, a proxy, a busy server) says nothing about the member.
    public var refusesMember: Bool {
        guard case .rejected(_, let reason?) = self else { return false }
        return refusedMemberReasons.contains(reason)
    }

    /// The server says this member has been erased (`410`), so a block of them has nothing left to hide.
    public var isMemberErased: Bool {
        guard case .rejected(410, let reason?) = self else { return false }
        return reason == memberErasedReason
    }
}

// MARK: Reports and blocks (as calls on APIClient, so they go through `DeviceRegistrar.perform`)

private struct ReportBody: Encodable {
    var targetType: String
    var targetID: String?
    var teamCode: String?
    /// Nil for a confirmation, which has none.
    var reason: String?
    var note: String?

    enum CodingKeys: String, CodingKey {
        case targetType = "target_type"
        case targetID = "target_id"
        case teamCode = "team_code"
        case reason
        case note
    }
}

private struct BlockBody: Encodable {
    var memberID: String

    enum CodingKeys: String, CodingKey { case memberID = "member_id" }
}

private struct BlocksEnvelope: Decodable {
    var blocks: [RemoteBlock]

    private enum CodingKeys: String, CodingKey { case blocks }

    /// A row that can't be read is left out, not the whole list: the blocks that can be read still hide people.
    init(from decoder: Decoder) throws {
        let rows = try decoder.container(keyedBy: CodingKeys.self).decode([Row].self, forKey: .blocks)
        blocks = rows.compactMap(\.block)
    }

    private struct Row: Decodable {
        var block: RemoteBlock?
        init(from decoder: Decoder) throws { block = try? RemoteBlock(from: decoder) }
    }
}

extension APIClient {
    /// What may stand in a path segment: unreserved characters only, so a `/`, `.`-run, `?` or `#`
    /// in an id can't change which route is called.
    static let pathSegmentAllowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.~")

    /// `segment` made safe for a path, or `APIError.invalidPath` for one that can't be.
    static func pathSegment(_ segment: String) throws -> String {
        guard !segment.isEmpty, segment != ".", segment != "..",
              let encoded = segment.addingPercentEncoding(withAllowedCharacters: pathSegmentAllowed) else { throw APIError.invalidPath }
        return encoded
    }

    func reportRequest(_ target: ReportTarget, teamCode: String?, reason: ReportReason?, note: String?) throws -> URLRequest {
        let wire = target.wire
        let written = (note ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = [wire.noteLine, written.isEmpty ? nil : written].compactMap { $0 }
        let body = ReportBody(targetType: wire.type, targetID: wire.id, teamCode: teamCode, reason: reason?.rawValue,
                              note: lines.isEmpty ? nil : lines.joined(separator: "\n"))
        return try safetyRequest("POST", "/reports", body: body)
    }

    /// A teammate says the new phone is the captain's (`POST /devices/{id}/reports`, `201`, or `200` when this phone already had).
    /// Refusals keep the server's reason: see `CaptainConfirmation.problem(for:)`.
    /// - Returns: what the server answered, or nil when the answer can't be read.
    public func confirmCaptain(memberID: String, teamCode: String) async throws -> CaptainConfirmationReceipt? {
        let data = try await sendSafety(reportRequest(.captainRecovery(memberID: memberID), teamCode: teamCode, reason: nil, note: nil))
        return try? Self.jsonDecoder().decode(CaptainConfirmationReceipt.self, from: data)
    }

    func blockRequest(memberID: String) throws -> URLRequest {
        try safetyRequest("POST", "/blocks", body: BlockBody(memberID: memberID))
    }

    func unblockRequest(memberID: String) throws -> URLRequest {
        try safetyRequest("DELETE", "/blocks/\(Self.pathSegment(memberID))")
    }

    func blocksRequest() throws -> URLRequest {
        try safetyRequest("GET", "/blocks")
    }

    private func safetyRequest(_ method: String, _ path: String, body: (any Encodable)? = nil) throws -> URLRequest {
        guard let url = URL(string: baseURL.absoluteString + "/devices/\(deviceID.uuidString)" + path) else { throw APIError.invalidPath }
        var request = URLRequest(url: url)
        request.httpMethod = method
        try applyHeaders(to: &request)
        if let body { request.httpBody = try JSONEncoder().encode(body) }
        return request
    }

    public func report(_ target: ReportTarget, teamCode: String?, reason: ReportReason, note: String?) async throws {
        try await sendSafety(reportRequest(target, teamCode: teamCode, reason: reason, note: note))
    }

    /// Succeeds when the member was already blocked. Throws `APIError.rejected` with the server's
    /// reason when it turns the member down (`APIError.refusesMember`).
    /// - Returns: the block as the server describes it, or nil when the answer can't be read.
    @discardableResult
    public func block(memberID: String) async throws -> RemoteBlock? {
        let data = try await sendSafety(blockRequest(memberID: memberID))
        return try? JSONDecoder().decode(RemoteBlock.self, from: data)
    }

    /// Succeeds when there was no such block.
    /// - Returns: true when the server lifted a block. That takes every block of the person, so other
    ///   blocks of them here may be gone too: read the list again.
    @discardableResult
    public func unblock(memberID: String) async throws -> Bool {
        do {
            try await sendSafety(unblockRequest(memberID: memberID))
            return true
        } catch APIError.rejected(404, let reason?) where nothingToUnblockReasons.contains(reason) {
            return false
        } catch let error as APIError where error.isMemberErased {
            return false
        }
    }

    public func blocks() async throws -> [RemoteBlock] {
        let data = try await sendSafety(blocksRequest())
        return try JSONDecoder().decode(BlocksEnvelope.self, from: data).blocks
    }

    /// Like the other calls, a refused secret is `APIError.deviceSecret`; any other refusal keeps its reason.
    @discardableResult
    private func sendSafety(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            let reason = Self.reason(in: data)
            if http.statusCode == 401 || http.statusCode == 403, let problem = reason.flatMap(DeviceSecretProblem.init(rawValue:)) {
                throw APIError.deviceSecret(problem)
            }
            if http.statusCode == 429, !keptRateLimitReasons.contains(reason ?? "") {
                throw APIError.rateLimited(retryAfter: Self.retryAfter(in: http))
            }
            throw APIError.rejected(status: http.statusCode, reason: reason)
        }
        return data
    }
}

// MARK: - What came of sending a block or an unblock

/// What the server did with a block that was sent, so one place decides what the list does next.
public enum BlockSendOutcome: Equatable, Sendable {
    /// Taken: the answer, if it could be read.
    case sent(RemoteBlock?)
    /// The server turned this member down for good.
    case refused
    /// The server says they have been erased.
    case erased
    /// Anything else says nothing about the member: nothing changes, and it is sent again at the next sync.
    case tryAgainLater

    public static func of(_ send: () async throws -> RemoteBlock?) async -> BlockSendOutcome {
        do {
            return .sent(try await send())
        } catch let error as APIError where error.isMemberErased {
            return .erased
        } catch let error as APIError where error.refusesMember {
            return .refused
        } catch {
            return .tryAgainLater
        }
    }
}

/// What the server did with an unblock.
public enum UnblockOutcome: Equatable, Sendable {
    /// A block was lifted, with every other block of the person.
    case lifted
    /// There was nothing to lift: done.
    case nothingToLift
    /// Not done: kept, and sent again at the next sync.
    case tryAgainLater

    public static func of(_ send: () async throws -> Bool) async -> UnblockOutcome {
        do { return try await send() ? .lifted : .nothingToLift } catch { return .tryAgainLater }
    }
}

// MARK: - Who this device has blocked

/// A teammate this device has blocked.
public struct BlockedMember: Codable, Equatable, Identifiable, Sendable {
    /// What the server calls them, when it has told us.
    public var memberID: String?
    /// The id they have now on the team, when the server says they came back under a new one.
    public var currentMemberID: String?
    /// Their ids on every team both of you are on now, the last time the server said. The original `memberID` is kept besides.
    public var currentMemberIDs: Set<String>
    public var teamCode: String
    /// The name this phone had for them when it blocked them.
    public var name: String?
    /// The name the server has for them, if it says.
    public var serverName: String?
    /// When this phone blocked them, or the server's date for the block.
    public var blockedAt: Date?
    /// The server has this block, so it's the server's to keep or drop.
    public var isOnServer: Bool
    /// The server said it has no such member: the block is kept and keeps hiding them, but isn't sent again.
    public var serverDoesNotKnow: Bool
    /// Sent once more after the id turned up among a team's members.
    public var hasBeenTriedAgain: Bool

    /// The name to show: the server's, else this phone's, and nil when neither says who they are.
    public var displayName: String? {
        [serverName, name].compactMap { $0 }.first { Self.identifies($0) }
    }

    public var id: String { memberID.map { "member|\($0)" } ?? "name|\(teamCode)|\(Self.nameKey(name ?? ""))" }

    /// Every id that stands for this person.
    public var memberIDs: Set<String> { Set([memberID, currentMemberID].compactMap { $0 }).union(currentMemberIDs) }

    public init(memberID: String? = nil, currentMemberID: String? = nil, currentMemberIDs: Set<String> = [], teamCode: String, name: String? = nil, serverName: String? = nil,
                blockedAt: Date? = nil, isOnServer: Bool = false, serverDoesNotKnow: Bool = false, hasBeenTriedAgain: Bool = false) {
        self.memberID = memberID
        self.currentMemberID = currentMemberID
        self.currentMemberIDs = currentMemberIDs
        self.teamCode = teamCode
        self.name = name
        self.serverName = serverName
        self.blockedAt = blockedAt
        self.isOnServer = isOnServer
        self.serverDoesNotKnow = serverDoesNotKnow
        self.hasBeenTriedAgain = hasBeenTriedAgain
    }

    static func nameKey(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// What the server calls a player who has no name. Many players can be "No name", so it never
    /// identifies one of them.
    static let unnamedKey = "no name"

    /// Whether a name says who somebody is, closely enough to hide people by it.
    static func identifies(_ name: String) -> Bool {
        let key = nameKey(name)
        return !key.isEmpty && key != unnamedKey
    }

    private enum CodingKeys: String, CodingKey {
        case memberID, currentMemberID, currentMemberIDs, teamCode, name, serverName, blockedAt, isOnServer, serverDoesNotKnow, hasBeenTriedAgain
    }

    /// Tolerant: a field added or missing in a saved list must not lose the list.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        memberID = try container.decodeIfPresent(String.self, forKey: .memberID)
        currentMemberID = try container.decodeIfPresent(String.self, forKey: .currentMemberID)
        currentMemberIDs = try container.decodeIfPresent(Set<String>.self, forKey: .currentMemberIDs) ?? []
        teamCode = try container.decodeIfPresent(String.self, forKey: .teamCode) ?? ""
        name = try container.decodeIfPresent(String.self, forKey: .name)
        serverName = try container.decodeIfPresent(String.self, forKey: .serverName)
        blockedAt = try container.decodeIfPresent(Date.self, forKey: .blockedAt)
        isOnServer = try container.decodeIfPresent(Bool.self, forKey: .isOnServer) ?? false
        serverDoesNotKnow = try container.decodeIfPresent(Bool.self, forKey: .serverDoesNotKnow) ?? false
        hasBeenTriedAgain = try container.decodeIfPresent(Bool.self, forKey: .hasBeenTriedAgain) ?? false
    }
}

/// One person this device has blocked, whatever teams and ids the blocks are under.
public struct BlockedPerson: Identifiable, Equatable, Sendable {
    public var id: String
    /// From the server, else from this phone; nil when neither has one (shown as "Blocked player").
    public var name: String?
    public var date: Date?
    public var entries: [BlockedMember]
}

/// Hides blocked teammates at once, before the server has heard, and keeps hiding them offline.
/// Keyed by the server's member id when there is one, otherwise by team code and name.
public struct BlockList: Codable, Equatable, Sendable {
    public private(set) var entries: [BlockedMember] = []
    /// Unblocked here, but the server hasn't been told yet.
    public private(set) var memberIDsToUnblock: [String] = []
    /// The device id the server holds `isOnServer` blocks under. A different id means a different
    /// device to the server, which knows none of them.
    public private(set) var serverDeviceID: String?

    public init() {}

    private enum CodingKeys: String, CodingKey { case entries, memberIDsToUnblock, serverDeviceID, readAsDeviceID, liftAwaitsRead }

    /// Tolerant: every field is optional on the way in, so adding one later never empties the list.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        entries = try container.decodeIfPresent([BlockedMember].self, forKey: .entries) ?? []
        memberIDsToUnblock = try container.decodeIfPresent([String].self, forKey: .memberIDsToUnblock) ?? []
        serverDeviceID = try container.decodeIfPresent(String.self, forKey: .serverDeviceID)
        readAsDeviceID = try container.decodeIfPresent(String.self, forKey: .readAsDeviceID)
        liftAwaitsRead = try container.decodeIfPresent(Bool.self, forKey: .liftAwaitsRead) ?? false
    }

    /// Call with the device id the server knows this device as. When it isn't the id the blocks were
    /// sent under, the server has none of them for this device. They keep hiding people here, and
    /// nothing about them is sent: each goes once, when its person's id turns up among the members of
    /// a team this device is on (`membersToTryAgain`). Unblocks still waiting were for the old id.
    /// - Returns: whether the id was a different one from before.
    @discardableResult
    public mutating func bindToServer(deviceID: UUID) -> Bool {
        guard serverDeviceID != deviceID.uuidString else { return false }
        let isNewDevice = serverDeviceID != nil
        if isNewDevice {
            for index in entries.indices where entries[index].memberID != nil {
                entries[index].isOnServer = false
                entries[index].serverDoesNotKnow = true
                entries[index].hasBeenTriedAgain = false
            }
            memberIDsToUnblock = []
        }
        serverDeviceID = deviceID.uuidString
        return isNewDevice
    }

    /// The one place that decides whether somebody is hidden: their id is the block's `member_id` or
    /// its `current_member_id`, or (for a block with no id) their name on that team.
    public func isBlocked(name: String, memberID: String?, teamCode: String) -> Bool {
        entry(name: name, memberID: memberID, teamCode: teamCode) != nil
    }

    /// The block that hides this person, if there is one.
    public func entry(name: String, memberID: String?, teamCode: String) -> BlockedMember? {
        let key = BlockedMember.nameKey(name)
        return entries.first { entry in
            // Two people with ids are told apart by them, however alike their names.
            if let memberID, !entry.memberIDs.isEmpty { return entry.memberIDs.contains(memberID) }
            guard let blockedName = entry.name ?? entry.serverName, entry.teamCode == teamCode else { return false }
            return BlockedMember.identifies(name) && BlockedMember.nameKey(blockedName) == key
        }
    }

    /// Splits anything saved by name (a lineup's places) into what may be shown and what a block hides.
    /// The hidden part is for keeping, so that unblocking brings it back; it is never shown.
    public func splitHidden<Item>(_ items: [Item], teamCode: String, name: (Item) -> String,
                                  memberID: (Item) -> String? = { _ in nil }) -> (shown: [Item], hidden: [Item]) {
        var shown: [Item] = [], hidden: [Item] = []
        for item in items {
            if isBlocked(name: name(item), memberID: memberID(item), teamCode: teamCode) { hidden.append(item) } else { shown.append(item) }
        }
        return (shown, hidden)
    }

    /// - Returns: whether the list changed, and so should be saved.
    @discardableResult
    public mutating func apply(_ outcome: BlockSendOutcome, toBlockOf memberID: String) -> Bool {
        switch outcome {
        case .sent(let answer): didBlockOnServer(memberID: memberID, answer: answer)
        case .refused: didNotFindMemberOnServer(memberID)
        case .erased: didFindMemberErased(memberID)
        case .tryAgainLater: return false
        }
        return true
    }

    /// - Returns: whether the list changed, and so should be saved.
    @discardableResult
    public mutating func apply(_ outcome: UnblockOutcome, toUnblockOf memberID: String) -> Bool {
        guard outcome != .tryAgainLater else { return false }
        didUnblockOnServer(memberID)
        return true
    }

    /// The device id the server's list was last read under.
    public private(set) var readAsDeviceID: String?

    /// An unblock lifted blocks of that person that this list still holds, and no read has worked since:
    /// until one has, nothing about them is sent again, and the first current read drops what the server lost.
    public private(set) var liftAwaitsRead = false

    /// The server lifted a block (with every other block of the person).
    public mutating func didLift() { liftAwaitsRead = true }

    /// Whether the server's blocks are worth reading: not when there is no team, nothing blocked and nothing
    /// to unblock, unless they haven't been read under this device id yet (a restored phone has blocks on the server and none here).
    public func needsRead(hasTeam: Bool) -> Bool {
        guard hasTeam else { return false }
        return !entries.isEmpty || !memberIDsToUnblock.isEmpty || readAsDeviceID != serverDeviceID
    }

    /// The server's blocks were read.
    public mutating func didRead() { readAsDeviceID = serverDeviceID }

    /// The server's blocks have been read under this device id.
    public var hasReadServerBlocks: Bool { serverDeviceID != nil && readAsDeviceID == serverDeviceID }

    /// The team is now held under another code: its blocks follow.
    public mutating func moveTeam(from oldCode: String, to newCode: String) {
        for index in entries.indices where entries[index].teamCode == oldCode { entries[index].teamCode = newCode }
    }

    public func entries(inTeam teamCode: String) -> [BlockedMember] {
        entries.filter { $0.teamCode == teamCode }
    }

    public mutating func block(name: String, memberID: String?, teamCode: String, at date: Date = Date()) {
        memberIDsToUnblock.removeAll { $0 == memberID }
        if let index = entries.firstIndex(where: { isSame($0, name: name, memberID: memberID, teamCode: teamCode) }) {
            entries[index].memberID = entries[index].memberID ?? memberID
            entries[index].name = name
        } else {
            entries.append(BlockedMember(memberID: memberID, teamCode: teamCode, name: name, blockedAt: date))
        }
    }

    public mutating func unblock(_ member: BlockedMember) {
        entries.removeAll { $0.id == member.id }
        if let memberID = member.memberID, !memberIDsToUnblock.contains(memberID) { memberIDsToUnblock.append(memberID) }
    }

    /// Lifts every block of this person, on every team: each one still here is unblocked.
    public mutating func unblock(_ person: BlockedPerson) {
        for member in person.entries where entries.contains(where: { $0.id == member.id }) { unblock(member) }
    }

    /// The server has dealt with this unblock, or never had the block.
    public mutating func didUnblockOnServer(_ memberID: String) {
        memberIDsToUnblock.removeAll { $0 == memberID }
    }

    /// The server said it has no such member. The block stays, keeps hiding them, and isn't sent again
    /// (it stays removable by hand). It is never turned into a block by name.
    public mutating func didNotFindMemberOnServer(_ memberID: String) {
        for index in entries.indices where entries[index].memberID == memberID {
            entries[index].isOnServer = false
            entries[index].serverDoesNotKnow = true
        }
    }

    /// The server says this member has been erased: nothing is left to hide, so the block goes, and the name stored with it.
    public mutating func didFindMemberErased(_ memberID: String) {
        entries.removeAll { $0.memberID == memberID }
        memberIDsToUnblock.removeAll { $0 == memberID }
    }

    /// Blocks the server didn't know whose id now turns up among a team's members: each is sent once more.
    /// - Returns: the member ids to send.
    public mutating func membersToTryAgain(seen memberIDs: Set<String>) -> [String] {
        var again: [String] = []
        for index in entries.indices {
            let entry = entries[index]
            guard entry.serverDoesNotKnow, !entry.hasBeenTriedAgain, let memberID = entry.memberID,
                  !entry.memberIDs.isDisjoint(with: memberIDs) else { continue }
            entries[index].hasBeenTriedAgain = true
            entries[index].serverDoesNotKnow = false
            again.append(memberID)
        }
        return again
    }

    /// Takes in what the server holds and says what it hasn't heard. A block the server doesn't list
    /// is never dropped: it is sent again (a server that was reset, or a device that was deleted,
    /// forgets blocks the person still wants). Only an unblock from this device removes one.
    ///
    /// - Parameters:
    ///   - remoteIsCurrent: false when the list may predate a change made while it was being fetched, so a
    ///     block it lacks proves nothing, and one it has that isn't here is not added.
    ///   - afterLifting: an unblock just succeeded, and it lifts every block of that person, so a block
    ///     the server had and no longer lists was lifted by it: it goes, and isn't sent again.
    /// - Returns: the member ids the server hasn't heard about yet, to send again.
    @discardableResult
    public mutating func reconcile(with remote: [RemoteBlock], remoteIsCurrent: Bool = true, afterLifting: Bool = false) -> [String] {
        let remote = remote.filter { !memberIDsToUnblock.contains($0.memberID) }
        let remoteIDs = Set(remote.map(\.memberID))
        let afterLifting = afterLifting || liftAwaitsRead
        if remoteIsCurrent {
            liftAwaitsRead = false
            var liftedIDs: Set<String> = []
            for index in entries.indices {
                if let memberID = entries[index].memberID, entries[index].isOnServer, !remoteIDs.contains(memberID) {
                    entries[index].isOnServer = false
                    liftedIDs.insert(memberID)
                }
            }
            if afterLifting { entries.removeAll { $0.memberID.map(liftedIDs.contains) ?? false } }
        }
        for block in remote {
            if let index = entries.firstIndex(where: { $0.memberID == block.memberID }) {
                entries[index].isOnServer = true
                entries[index].serverDoesNotKnow = false
                take(block, into: index)
            } else if remoteIsCurrent {
                // A list that may be out of date confirms what is here and adds nothing.
                entries.append(BlockedMember(memberID: block.memberID, currentMemberID: block.currentMemberID,
                                             currentMemberIDs: Set(block.currentMemberIDs ?? []), teamCode: block.teamCode ?? "",
                                             serverName: block.playerName, blockedAt: block.createdAt, isOnServer: true))
            }
        }
        // Nothing is sent about anyone while a lift is waiting for a read that worked.
        if liftAwaitsRead { return [] }
        return entries.compactMap { $0.isOnServer || $0.serverDoesNotKnow ? nil : $0.memberID }
    }

    /// What the server says about a block, over what is known: a new set of current ids replaces the old one,
    /// and an answer without it changes nothing. The original `memberID` is never touched.
    private mutating func take(_ block: RemoteBlock, into index: Int) {
        entries[index].isOnServer = true
        entries[index].serverDoesNotKnow = false
        entries[index].currentMemberID = block.currentMemberID ?? entries[index].currentMemberID
        if let currentMemberIDs = block.currentMemberIDs { entries[index].currentMemberIDs = Set(currentMemberIDs) }
        entries[index].serverName = block.playerName ?? entries[index].serverName
        entries[index].blockedAt = entries[index].blockedAt ?? block.createdAt
        if entries[index].teamCode.isEmpty, let teamCode = block.teamCode { entries[index].teamCode = teamCode }
    }

    /// - Parameter answer: the block as the server sent it back, if it could be read.
    public mutating func didBlockOnServer(memberID: String, answer: RemoteBlock? = nil) {
        for index in entries.indices where entries[index].memberID == memberID {
            if let answer, answer.memberID == memberID { take(answer, into: index) } else { entries[index].isOnServer = true }
        }
    }

    /// One row per person: blocks that share an id (a member id, or the id they have now) are one person.
    public func people() -> [BlockedPerson] {
        var groups: [[BlockedMember]] = []
        for entry in entries {
            let ids = entry.memberIDs
            let matching = groups.indices.filter { index in
                groups[index].contains { other in
                    if !ids.isEmpty { return !other.memberIDs.isDisjoint(with: ids) }
                    return other.memberIDs.isEmpty && other.teamCode == entry.teamCode && other.id == entry.id
                }
            }
            guard let first = matching.first else { groups.append([entry]); continue }
            groups[first].append(entry)
            for index in matching.dropFirst().reversed() {
                groups[first].append(contentsOf: groups[index])
                groups.remove(at: index)
            }
        }
        return groups.map { group in
            let name = group.compactMap(\.serverName).first { BlockedMember.identifies($0) } ?? group.compactMap(\.name).first { BlockedMember.identifies($0) }
            return BlockedPerson(id: group[0].id, name: name, date: group.compactMap(\.blockedAt).min(), entries: group)
        }
    }

    private func isSame(_ entry: BlockedMember, name: String, memberID: String?, teamCode: String) -> Bool {
        if let memberID, entry.memberIDs.contains(memberID) { return true }
        // Both have ids and they differ: two people who happen to share a name.
        if memberID != nil, !entry.memberIDs.isEmpty { return false }
        return entry.teamCode == teamCode && BlockedMember.identifies(name)
            && entry.name.map { BlockedMember.nameKey($0) == BlockedMember.nameKey(name) } ?? false
    }
}

/// Reads the saved list. One that can't be read isn't thrown away: the bytes are handed back to be kept beside it.
public enum BlockListStorage {
    public static func read(_ data: Data?) -> (list: BlockList, unreadable: Data?) {
        guard let data else { return (BlockList(), nil) }
        guard let list = try? JSONDecoder().decode(BlockList.self, from: data) else { return (BlockList(), data) }
        return (list, nil)
    }
}

/// The members seen on each team, so a read of the server's blocks can come before somebody new is shown.
public struct SeenMembers: Codable, Equatable, Sendable {
    private var idsByTeam: [String: Set<String>] = [:]

    public init() {}

    /// The ids not noted on that team yet, without noting them: note them once the blocks have been read.
    public func unseen(_ memberIDs: [String], inTeam teamCode: String) -> [String] {
        let known = idsByTeam[teamCode] ?? []
        return memberIDs.filter { !known.contains($0) }
    }

    /// Notes who is on a team now. - Returns: the ids not seen on that team before.
    @discardableResult
    public mutating func note(_ memberIDs: [String], inTeam teamCode: String) -> [String] {
        let known = idsByTeam[teamCode] ?? []
        let new = memberIDs.filter { !known.contains($0) }
        idsByTeam[teamCode] = known.union(memberIDs)
        return new
    }
}

/// What Blocked People says when the saved list could not be read (it is kept aside, and a new one started).
public enum UnreadableBlocksNotice: Equatable, Sendable {
    /// People blocked on the server are hidden: true once a read of the server's blocks has worked.
    case serverBlocksStillHidden
    /// Nothing more is promised until that read has worked.
    case justUnreadable

    /// Whether the notice counts as seen after the saved list was read. An unreadable list that differs from the last
    /// one that was noticed brings the notice back; the same bytes at the next launch don't.
    public static func isSeen(afterReading unreadable: Data?, lastUnreadableDigest: Data?, wasSeen: Bool) -> Bool {
        guard let unreadable else { return wasSeen }
        return digest(of: unreadable) == lastUnreadableDigest ? wasSeen : false
    }

    /// What is kept to tell whether unreadable bytes are the same as last time: a SHA-256 digest, not a second copy.
    public static func digest(of bytes: Data) -> Data { Data(SHA256.hash(data: bytes)) }

    /// Blocked People can be opened when somebody is blocked, and when there is a notice to read.
    public static func showsBlockedPeople(hasBlocks: Bool, notice: UnreadableBlocksNotice?) -> Bool { hasBlocks || notice != nil }

    /// Nil when the saved list was readable, or the player has seen the notice and the server's blocks have been read.
    public static func of(savedListWasUnreadable: Bool, hasBeenSeen: Bool = false, in list: BlockList) -> UnreadableBlocksNotice? {
        guard savedListWasUnreadable else { return nil }
        if hasBeenSeen, list.hasReadServerBlocks { return nil }
        return list.hasReadServerBlocks ? .serverBlocksStillHidden : .justUnreadable
    }
}

/// How a blocked person is shown. Everywhere a block hides them, except where a captain or coach manages the team.
public enum BlockedPresentation: Equatable, Sendable {
    case shown, hidden
    /// A plain "Blocked" mark in place of hiding.
    case markedBlocked

    /// - Parameters:
    ///   - isHiddenByList: this device's own list hides them (`BlockList.isBlocked`).
    ///   - serverMarksBlocked: the server's roster or join request says `blocked: true`.
    ///   - viewerManagesTeam: this device is the team's captain or a coach.
    ///   - onManagementScreen: Manage Team's members, or Waiting to Join.
    /// A waiting request as the captain sees it on the Waiting to Join screen.
    public static func of(_ request: JoinRequest, in list: BlockList, teamCode: String) -> BlockedPresentation {
        of(isHiddenByList: list.isBlocked(name: request.playerName, memberID: request.memberID, teamCode: teamCode),
           serverMarksBlocked: request.isBlocked, viewerManagesTeam: true, onManagementScreen: true)
    }

    public static func of(isHiddenByList: Bool, serverMarksBlocked: Bool, viewerManagesTeam: Bool, onManagementScreen: Bool) -> BlockedPresentation {
        if onManagementScreen, viewerManagesTeam, isHiddenByList || serverMarksBlocked { return .markedBlocked }
        return isHiddenByList ? .hidden : .shown
    }
}
