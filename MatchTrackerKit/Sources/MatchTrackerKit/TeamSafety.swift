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

public enum TeamSafetyError: Error, Sendable {
    /// There's no device secret yet, so the server can't be asked.
    case notReady
    case httpStatus(Int)
}

/// Reports and blocks, signed with the device's own secret rather than the app's API key.
public struct TeamSafetyClient: Sendable {
    private let baseURL: URL
    private let deviceID: UUID
    private let secret: String?
    private let session: URLSession

    public init(baseURL: URL, deviceID: UUID, secret: String?, session: URLSession = URLSession(configuration: .default)) {
        self.baseURL = baseURL
        self.deviceID = deviceID
        self.secret = secret
        self.session = session
    }

    // MARK: Requests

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

    func reportRequest(_ target: ReportTarget, teamCode: String?, reason: ReportReason, note: String?) throws -> URLRequest {
        let wire = target.wire
        let written = (note ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = [wire.noteLine, written.isEmpty ? nil : written].compactMap { $0 }
        let body = ReportBody(targetType: wire.type, targetID: wire.id, teamCode: teamCode, reason: reason.rawValue,
                              note: lines.isEmpty ? nil : lines.joined(separator: "\n"))
        return try request("POST", "/reports", body: body)
    }

    func blockRequest(memberID: String) throws -> URLRequest {
        try request("POST", "/blocks", body: BlockBody(memberID: memberID))
    }

    func unblockRequest(memberID: String) throws -> URLRequest {
        try request("DELETE", "/blocks/\(memberID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? memberID)")
    }

    func blocksRequest() throws -> URLRequest {
        try request("GET", "/blocks")
    }

    private func request(_ method: String, _ path: String, body: (any Encodable)? = nil) throws -> URLRequest {
        var request = URLRequest(url: URL(string: baseURL.absoluteString + "/devices/\(deviceID.uuidString)" + path) ?? baseURL)
        request.httpMethod = method
        request.setValue(deviceID.uuidString, forHTTPHeaderField: "X-Device-ID")
        // No Authorization header: the device secret is the credential.
        if let secret { request.setValue(secret, forHTTPHeaderField: "X-Device-Secret") }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "content-type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        return request
    }

    // MARK: Calls

    public func report(_ target: ReportTarget, teamCode: String?, reason: ReportReason, note: String?) async throws {
        try await perform(reportRequest(target, teamCode: teamCode, reason: reason, note: note))
    }

    /// Succeeds when the member was already blocked.
    public func block(memberID: String) async throws {
        try await perform(blockRequest(memberID: memberID))
    }

    /// Succeeds when there was no such block.
    public func unblock(memberID: String) async throws {
        do {
            try await perform(unblockRequest(memberID: memberID))
        } catch TeamSafetyError.httpStatus(404) {}
    }

    public func blocks() async throws -> [RemoteBlock] {
        let data = try await perform(blocksRequest())
        return try JSONDecoder().decode(BlocksEnvelope.self, from: data).blocks
    }

    @discardableResult
    private func perform(_ request: URLRequest) async throws -> Data {
        guard secret?.isEmpty == false else { throw TeamSafetyError.notReady }
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw TeamSafetyError.httpStatus(http.statusCode)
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
}

/// Hides blocked teammates at once, before the server has heard, and keeps hiding them offline.
/// Keyed by the server's member id when there is one, otherwise by team code and name.
public struct BlockList: Codable, Equatable, Sendable {
    public private(set) var entries: [BlockedMember] = []
    /// Unblocked here, but the server hasn't been told yet.
    public private(set) var memberIDsToUnblock: [String] = []

    public init() {}

    public func isBlocked(name: String, memberID: String?, teamCode: String) -> Bool {
        entry(name: name, memberID: memberID, teamCode: teamCode) != nil
    }

    /// The block that hides this person, if there is one.
    public func entry(name: String, memberID: String?, teamCode: String) -> BlockedMember? {
        let key = BlockedMember.nameKey(name)
        return entries.first { entry in
            if let memberID, entry.memberID == memberID { return true }
            guard let blockedName = entry.name, entry.teamCode == teamCode else { return false }
            return !key.isEmpty && BlockedMember.nameKey(blockedName) == key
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

    /// The server is the truth for blocks that have a member id: its blocks appear here, and blocks it
    /// no longer holds go. Returns the member ids it hasn't heard about yet, to send again.
    @discardableResult
    public mutating func reconcile(with remote: [RemoteBlock]) -> [String] {
        let remote = remote.filter { !memberIDsToUnblock.contains($0.memberID) }
        let remoteIDs = Set(remote.map(\.memberID))
        entries.removeAll { $0.isOnServer && $0.memberID.map { !remoteIDs.contains($0) } ?? false }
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
        return entry.teamCode == teamCode && entry.name.map { BlockedMember.nameKey($0) == BlockedMember.nameKey(name) } ?? false
    }
}
