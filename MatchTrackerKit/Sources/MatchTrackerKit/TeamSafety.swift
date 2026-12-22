import Foundation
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

    /// The wire `target_type` / `target_id`, plus a line for the note when the server has no id to point at.
    var wire: (type: String, id: String?, noteLine: String?) {
        switch self {
        case .matchEvent(let id): return ("match_event", id.uuidString.lowercased(), nil)
        case .coachAnnotation(let id): return ("coach_annotation", id.uuidString.lowercased(), nil)
        case .teamName(let name): return ("team_name", nil, "Team name: \(name)")
        case .teamMember(let memberID?, _): return ("team_member", memberID, nil)
        case .teamMember(nil, let name): return ("other", nil, "Player: \(name)")
        }
    }
}

/// Why somebody is reporting. The raw value is what the server stores.
public enum ReportReason: String, CaseIterable, Identifiable, Sendable {
    case offensive, spam, impersonation, other

    public var id: String { rawValue }
}

/// One block the server holds. It has no name: the server only knows the opaque member id.
public struct RemoteBlock: Codable, Equatable, Sendable {
    public var memberID: String
    public var teamCode: String?

    public init(memberID: String, teamCode: String? = nil) {
        self.memberID = memberID
        self.teamCode = teamCode
    }

    private enum CodingKeys: String, CodingKey {
        case memberID = "member_id"
        case teamCode = "team_code"
    }
}

/// The reasons the block route gives when it won't take a member at all (`blocks.py`).
private let refusedMemberReasons: Set<String> = ["member_not_found", "cannot_block_self"]
/// The `429` reason for the 21st report in 24 hours.
private let reportLimitReason = "report_limit_reached"
/// The reasons the unblock route gives when there is nothing to remove.
private let nothingToUnblockReasons: Set<String> = ["block_not_found", "member_not_found"]

extension APIError {
    /// The server turned this member down for good: it has no such member, or it's this device's own.
    /// Any other refusal (a missing route, a proxy, a busy server) says nothing about the member.
    public var refusesMember: Bool {
        guard case .rejected(_, let reason?) = self else { return false }
        return refusedMemberReasons.contains(reason)
    }
}

// MARK: Reports and blocks (as calls on APIClient, so they go through `DeviceRegistrar.perform`)

private struct ReportBody: Encodable {
    var targetType: String
    var targetID: String?
    var teamCode: String?
    var reason: String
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

    func reportRequest(_ target: ReportTarget, teamCode: String?, reason: ReportReason, note: String?) throws -> URLRequest {
        let wire = target.wire
        let written = (note ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = [wire.noteLine, written.isEmpty ? nil : written].compactMap { $0 }
        let body = ReportBody(targetType: wire.type, targetID: wire.id, teamCode: teamCode, reason: reason.rawValue,
                              note: lines.isEmpty ? nil : lines.joined(separator: "\n"))
        return try safetyRequest("POST", "/reports", body: body)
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
    public func block(memberID: String) async throws {
        try await sendSafety(blockRequest(memberID: memberID))
    }

    /// Succeeds when there was no such block.
    public func unblock(memberID: String) async throws {
        do {
            try await sendSafety(unblockRequest(memberID: memberID))
        } catch APIError.rejected(404, let reason?) where nothingToUnblockReasons.contains(reason) {}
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
            if http.statusCode == 429, reason != reportLimitReason {
                throw APIError.rateLimited(retryAfter: Self.retryAfter(in: http))
            }
            throw APIError.rejected(status: http.statusCode, reason: reason)
        }
        return data
    }
}

// MARK: - Who this device has blocked

/// A teammate this device has blocked.
public struct BlockedMember: Codable, Equatable, Identifiable, Sendable {
    /// What the server calls them, when it has told us.
    public var memberID: String?
    public var teamCode: String
    /// Nil for a block that came from the server, which never says.
    public var name: String?
    /// The server has this block, so it's the server's to keep or drop.
    public var isOnServer: Bool

    public var id: String { memberID.map { "member|\($0)" } ?? "name|\(teamCode)|\(Self.nameKey(name ?? ""))" }

    public init(memberID: String? = nil, teamCode: String, name: String? = nil, isOnServer: Bool = false) {
        self.memberID = memberID
        self.teamCode = teamCode
        self.name = name
        self.isOnServer = isOnServer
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

    private enum CodingKeys: String, CodingKey { case memberID, teamCode, name, isOnServer }

    /// Tolerant: a field added or missing in a saved list must not lose the list.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        memberID = try container.decodeIfPresent(String.self, forKey: .memberID)
        teamCode = try container.decodeIfPresent(String.self, forKey: .teamCode) ?? ""
        name = try container.decodeIfPresent(String.self, forKey: .name)
        isOnServer = try container.decodeIfPresent(Bool.self, forKey: .isOnServer) ?? false
    }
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

    private enum CodingKeys: String, CodingKey { case entries, memberIDsToUnblock, serverDeviceID }

    /// Tolerant: every field is optional on the way in, so adding one later never empties the list.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        entries = try container.decodeIfPresent([BlockedMember].self, forKey: .entries) ?? []
        memberIDsToUnblock = try container.decodeIfPresent([String].self, forKey: .memberIDsToUnblock) ?? []
        serverDeviceID = try container.decodeIfPresent(String.self, forKey: .serverDeviceID)
    }

    /// Call with the device id the server knows this device as. When it isn't the id the blocks were
    /// sent under, none of them are on the server any more and they all go again.
    public mutating func bindToServer(deviceID: UUID) {
        guard serverDeviceID != deviceID.uuidString else { return }
        if serverDeviceID != nil {
            for index in entries.indices { entries[index].isOnServer = false }
        }
        serverDeviceID = deviceID.uuidString
    }

    public func isBlocked(name: String, memberID: String?, teamCode: String) -> Bool {
        entry(name: name, memberID: memberID, teamCode: teamCode) != nil
    }

    /// The block that hides this person, if there is one.
    public func entry(name: String, memberID: String?, teamCode: String) -> BlockedMember? {
        let key = BlockedMember.nameKey(name)
        return entries.first { entry in
            // Two people with ids are told apart by them, however alike their names.
            if let memberID, let blockedID = entry.memberID { return blockedID == memberID }
            guard let blockedName = entry.name, entry.teamCode == teamCode else { return false }
            return BlockedMember.identifies(name) && BlockedMember.nameKey(blockedName) == key
        }
    }

    public func entries(inTeam teamCode: String) -> [BlockedMember] {
        entries.filter { $0.teamCode == teamCode }
    }

    public mutating func block(name: String, memberID: String?, teamCode: String) {
        memberIDsToUnblock.removeAll { $0 == memberID }
        if let index = entries.firstIndex(where: { isSame($0, name: name, memberID: memberID, teamCode: teamCode) }) {
            entries[index].memberID = entries[index].memberID ?? memberID
            entries[index].name = name
        } else {
            entries.append(BlockedMember(memberID: memberID, teamCode: teamCode, name: name))
        }
    }

    public mutating func unblock(_ member: BlockedMember) {
        entries.removeAll { $0.id == member.id }
        if let memberID = member.memberID, !memberIDsToUnblock.contains(memberID) { memberIDsToUnblock.append(memberID) }
    }

    /// The server has dealt with this unblock, or never had the block.
    public mutating func didUnblockOnServer(_ memberID: String) {
        memberIDsToUnblock.removeAll { $0 == memberID }
    }

    /// The server turned this block down for good (no such member), so only the name keeps them hidden.
    public mutating func keepByNameOnly(memberID: String) {
        for index in entries.indices where entries[index].memberID == memberID {
            entries[index].memberID = nil
            entries[index].isOnServer = false
        }
    }

    /// Takes in what the server holds and says what it hasn't heard. A block the server doesn't list
    /// is never dropped: it is sent again (a server that was reset, or a device that was deleted,
    /// forgets blocks the person still wants). Only an unblock from this device removes one.
    ///
    /// - Parameter remoteIsCurrent: false when the list may predate a change made while it was being
    ///   fetched, so a block it lacks proves nothing.
    /// - Returns: the member ids the server hasn't heard about yet, to send again.
    @discardableResult
    public mutating func reconcile(with remote: [RemoteBlock], remoteIsCurrent: Bool = true) -> [String] {
        let remote = remote.filter { !memberIDsToUnblock.contains($0.memberID) }
        let remoteIDs = Set(remote.map(\.memberID))
        if remoteIsCurrent {
            for index in entries.indices {
                if let memberID = entries[index].memberID, entries[index].isOnServer, !remoteIDs.contains(memberID) {
                    entries[index].isOnServer = false
                }
            }
        }
        for block in remote {
            if let index = entries.firstIndex(where: { $0.memberID == block.memberID }) {
                entries[index].isOnServer = true
            } else {
                entries.append(BlockedMember(memberID: block.memberID, teamCode: block.teamCode ?? "", isOnServer: true))
            }
        }
        return entries.compactMap { $0.isOnServer ? nil : $0.memberID }
    }

    public mutating func didBlockOnServer(memberID: String) {
        for index in entries.indices where entries[index].memberID == memberID { entries[index].isOnServer = true }
    }

    private func isSame(_ entry: BlockedMember, name: String, memberID: String?, teamCode: String) -> Bool {
        if let memberID, entry.memberID == memberID { return true }
        // Both have ids and they differ: two people who happen to share a name.
        if memberID != nil, entry.memberID != nil { return false }
        return entry.teamCode == teamCode && BlockedMember.identifies(name)
            && entry.name.map { BlockedMember.nameKey($0) == BlockedMember.nameKey(name) } ?? false
    }
}
