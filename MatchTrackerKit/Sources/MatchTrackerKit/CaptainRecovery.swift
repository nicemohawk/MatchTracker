import Foundation

/// A new phone asking to take over as captain, as the team's captain is told (`captain_recovery` in `GET /teams/{code}`).
/// Everything but the member id is optional, and a value that can't be read is left out.
public struct CaptainRecovery: Decodable, Equatable, Sendable {
    public var memberID: String
    /// The name the new phone uses: a claim, not a fact.
    public var playerName: String?
    public var earliestActionAt: Date?
    public var objectedAt: Date?

    public init(memberID: String, playerName: String? = nil, earliestActionAt: Date? = nil, objectedAt: Date? = nil) {
        self.memberID = memberID
        self.playerName = playerName
        self.earliestActionAt = earliestActionAt
        self.objectedAt = objectedAt
    }

    private enum CodingKeys: String, CodingKey {
        case memberID = "member_id"
        case playerName = "player_name"
        case earliestActionAt = "earliest_action_at"
        case objectedAt = "objected_at"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        memberID = try container.decode(String.self, forKey: .memberID)
        playerName = (try? container.decodeIfPresent(String.self, forKey: .playerName)) ?? nil
        earliestActionAt = (try? container.decodeIfPresent(Date.self, forKey: .earliestActionAt)) ?? nil
        objectedAt = (try? container.decodeIfPresent(Date.self, forKey: .objectedAt)) ?? nil
    }
}

/// Which of this phone's teams have a new phone asking to take over that nobody has objected to: one each,
/// for the Team tab's badge and for the line on the screens of the other teams.
public struct CaptainRecoveryAlerts: Equatable, Sendable {
    private var memberIDByTeam: [String: String] = [:]

    public init() {}

    public var count: Int { memberIDByTeam.count }

    /// What a team's answer says: a request not yet objected to counts, anything else (none, objected to, another team's captain) doesn't.
    public mutating func learn(from team: TeamInfo, code: String) {
        if let recovery = team.captainRecovery, recovery.objectedAt == nil {
            memberIDByTeam[code] = recovery.memberID
        } else {
            memberIDByTeam[code] = nil
        }
    }

    /// After an objection, a handover or leaving the team.
    public mutating func clear(_ code: String) { memberIDByTeam[code] = nil }

    /// Teams this phone is no longer on are forgotten.
    public mutating func keep(only codes: [String]) { memberIDByTeam = memberIDByTeam.filter { codes.contains($0.key) } }

    /// The teams to tell about on the screen of `code`, in a steady order.
    public func codes(besides code: String) -> [String] { memberIDByTeam.keys.filter { $0 != code }.sorted() }

    /// The one line for another team. Its name is as this phone knows it.
    public static func line(teamName: String?) -> String {
        let team = teamName?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty ?? String(localized: "another of your teams", bundle: .module)
        return String(localized: "Someone asked to take over as captain of \(team).", bundle: .module)
    }
}

/// What the team's captain is told about a new phone that asked to take over, and what objecting does.
public struct CaptainRecoveryNotice: Equatable, Sendable {
    public let memberID: String
    public let isObjected: Bool
    private let teamName: String?
    private let claimedName: String?
    private let earliestActionAt: Date?
    /// Which request this is: the same phone asking again, later, is another one.
    public var request: CaptainRecoveryObjection.Request { .init(memberID: memberID, earliestActionAt: earliestActionAt) }
    /// Whether the team's roster already lists the new phone, so there is nothing left to approve.
    private let isOnRoster: Bool

    /// Nil when the team has no such request. `teamName` is the team's own name as this phone knows it.
    public init?(team: TeamInfo?, teamName: String?) {
        guard let recovery = team?.captainRecovery else { return nil }
        isOnRoster = team?.members.contains { $0.memberID == recovery.memberID } ?? false
        memberID = recovery.memberID
        isObjected = recovery.objectedAt != nil
        self.teamName = teamName?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
        claimedName = MakeCaptain.given(recovery.playerName)
        earliestActionAt = recovery.earliestActionAt
    }

    /// What the captain reads, one line each.
    public func lines(locale: Locale = .current, timeZone: TimeZone = .current) -> [String] {
        let team = teamName ?? String(localized: "your team", bundle: .module)
        var lines = [String(localized: "Someone asked to take over as captain of \(team) from a new phone.", bundle: .module)]
        if let claimedName { lines.append(String(localized: "It uses the name \(claimedName).", bundle: .module)) }
        if isObjected {
            lines.append(String(localized: "The team's captain has objected. We won't make that phone captain.", bundle: .module))
            return lines
        }
        if isOnRoster {
            lines.append(String(localized: "If that isn't you, tap Object. If it's your new phone, use Make Someone Else Captain in Manage Team.", bundle: .module))
        } else {
            lines.append(String(localized: "If that isn't you, tap Object. If it's your new phone, approve it if it's waiting, then use Make Someone Else Captain in Manage Team.", bundle: .module))
        }
        if let earliestActionAt {
            let when = CaptainRequestStatus.when(earliestActionAt, locale: locale, timeZone: timeZone)
            lines.append(String(localized: "Unless you object, we can make the change from \(when).", bundle: .module))
        }
        return lines
    }
}

extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

/// The captain objecting (`POST /teams/{code}/captain-recovery/objection`, `204`, also when repeated).
public enum CaptainRecoveryObjection {
    /// The team as it stands once the captain has objected, shown before the team is read again.
    public static func applied(to team: TeamInfo, memberID: String, at date: Date = Date()) -> TeamInfo {
        guard var recovery = team.captainRecovery, recovery.memberID == memberID else { return team }
        var team = team
        recovery.objectedAt = recovery.objectedAt ?? date
        team.captainRecovery = recovery
        return team
    }

    /// One request: the phone's member id with the date support can act from. The same phone asking again later has another date.
    public struct Request: Hashable, Sendable {
        public var memberID: String
        public var earliestActionAt: Date?

        public init(memberID: String, earliestActionAt: Date?) {
            self.memberID = memberID
            self.earliestActionAt = earliestActionAt
        }
    }

    /// The requests this phone has objected to, until the app quits. A read that started before the objection can
    /// finish after it, and mustn't bring the button back.
    private final class Memory: @unchecked Sendable {
        private let lock = NSLock()
        private var requests: Set<Request> = []
        func insert(_ request: Request) { lock.lock(); requests.insert(request); lock.unlock() }
        var all: Set<Request> { lock.lock(); defer { lock.unlock() }; return requests }
    }
    private static let memory = Memory()

    /// The server has taken this phone's objection to the request.
    public static func remember(_ request: Request) { memory.insert(request) }

    /// A team as just read, with the objection kept when it is the same request and this phone has already objected to it.
    /// Used wherever a roster is stored.
    public static func keeping(_ team: TeamInfo, objectedTo requests: Set<Request>? = nil, at date: Date = Date()) -> TeamInfo {
        guard let recovery = team.captainRecovery, recovery.objectedAt == nil,
              (requests ?? memory.all).contains(Request(memberID: recovery.memberID, earliestActionAt: recovery.earliestActionAt)) else { return team }
        return applied(to: team, memberID: recovery.memberID, at: date)
    }

    /// Whether this team, as just read, shows the request objected to.
    public static func isDone(on team: TeamInfo?, memberID: String) -> Bool {
        guard let recovery = team?.captainRecovery, recovery.memberID == memberID else { return false }
        return recovery.objectedAt != nil
    }

    public enum Outcome: Equatable, Sendable {
        case done
        /// Nil: the usual line for a team action.
        case failed(message: String?)
    }

    /// What to say after the call failed, given the team as read since: the answer may have been lost, so a team that
    /// shows the objection has it.
    public static func outcome(of error: Error, team: TeamInfo?, memberID: String) -> Outcome {
        if isDone(on: team, memberID: memberID) { return .done }
        if let message = Refusal(error).message { return .failed(message: message) }
        return .failed(message: team == nil ? MakeCaptain.couldntConfirm : nil)
    }

    public enum Refusal: Equatable, Sendable {
        /// `403 not_captain`: somebody else is captain now.
        case notCaptain
        /// `404 unknown_recovery`: the request isn't there any more.
        case unknownRecovery
        case other

        public init(_ error: Error) {
            switch error {
            case APIError.rejected(403, "not_captain"): self = .notCaptain
            case APIError.rejected(404, "unknown_recovery"): self = .unknownRecovery
            default: self = .other
            }
        }

        /// Nil for `.other`: the usual line for a team action goes there.
        public var message: String? {
            switch self {
            case .notCaptain: MakeCaptain.Refusal.notCaptain.message
            case .unknownRecovery: String(localized: "This request isn't waiting any more.", bundle: .module)
            case .other: nil
            }
        }

        /// Whether the team on screen is out of date, so it is read again.
        public var refreshesTeam: Bool { self != .other }
    }
}
