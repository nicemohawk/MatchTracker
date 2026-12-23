import Foundation

/// A captain handing the team to a teammate (`POST /teams/{code}/captain`).
public enum MakeCaptain {
    /// Whether the team's answer names members by id, which is what handing over needs.
    /// A team whose answer doesn't gets "Contact us" in the help for a new phone.
    public static func isAvailable(on team: TeamInfo?) -> Bool {
        guard let team else { return false }
        return team.myMemberID != nil && !team.members.isEmpty
    }

    /// One entry in the team's roster that the captain can hand the team to.
    public struct Candidate: Equatable, Identifiable, Sendable {
        public var memberID: String
        public var name: String?
        public var joinedAt: Date?
        public var matchesShared: Int?
        /// The player's own entry has this name too: probably their new phone.
        public var hasYourName: Bool
        /// Another entry on the team has this name too, so only the dates tell them apart.
        public var hasSameNameAsAnother: Bool

        public var id: String { memberID }

        /// "No matches yet", "1 match", "5 matches". Nil when the roster doesn't say.
        public var matchesText: String? {
            guard let matchesShared else { return nil }
            switch matchesShared {
            case ..<1: return String(localized: "No matches yet", bundle: .module)
            case 1: return String(localized: "1 match", bundle: .module)
            default: return String(localized: "\(matchesShared) matches", bundle: .module)
            }
        }

        /// What to ask: "Make Maya captain?", and with no name, "Make this player captain?".
        public var question: String {
            let shown = name ?? String(localized: "this player", bundle: .module)
            return String(localized: "Make \(shown) captain?", bundle: .module)
        }

        /// What handing over costs, and when two entries share the name, which one this is.
        public func consequence(locale: Locale = .current, timeZone: TimeZone = .current) -> String {
            let base = String(localized: "You'll stop being captain. Only the new captain can change that.", bundle: .module)
            guard hasSameNameAsAnother, let joinedAt else { return base }
            let joined = MakeCaptain.joined(joinedAt, locale: locale, timeZone: timeZone)
            return base + " " + String(localized: "This entry joined \(joined).", bundle: .module)
        }
    }

    /// "23 December 2026", in the person's own language and calendar.
    public static func joined(_ date: Date, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        date.formatted(Date.FormatStyle(date: .long, time: .none, locale: locale, timeZone: timeZone))
    }

    /// The entries to choose from, newest first: everyone but this player's own entry and the captain's.
    /// `playerName` is this player's name, for when the roster doesn't give it for their own entry.
    public static func candidates(on team: TeamInfo?, playerName: String? = nil) -> [Candidate] {
        guard let team, team.isCaptain else { return [] }
        let own = team.members.first { $0.memberID == team.myMemberID }
        let ownName = key(own?.playerName) ?? key(playerName)
        var namesCount: [String: Int] = [:]
        for member in team.members { if let name = key(member.playerName) { namesCount[name, default: 0] += 1 } }
        return team.members
            .filter { $0.memberID != team.myMemberID && $0.role != "captain" }
            .map { member in
                let name = key(member.playerName)
                return Candidate(memberID: member.memberID, name: given(member.playerName),
                                 joinedAt: member.joinedAt, matchesShared: member.matchesShared,
                                 hasYourName: name != nil && name == ownName,
                                 hasSameNameAsAnother: name.map { namesCount[$0, default: 0] > 1 } ?? false)
            }
            .sorted {
                switch ($0.joinedAt, $1.joinedAt) {
                case let (first?, second?) where first != second: return first > second
                case (_?, nil): return true
                case (nil, _?): return false
                default: return $0.memberID < $1.memberID
                }
            }
    }

    /// A name to compare by: trimmed and lowercased, nil when there is none.
    private static func key(_ name: String?) -> String? { given(name)?.lowercased() }

    /// The name a member gave. The server sends "No name" for one who gave none.
    static func given(_ name: String?) -> String? {
        guard let name = name?.trimmingCharacters(in: .whitespaces), !name.isEmpty, name != "No name" else { return nil }
        return name
    }

    /// The team as it stands once `memberID` has been made captain: this player is one of the players now.
    /// Applied straight away, before the team is read again, so what only a captain sees goes at once (a new phone's request included).
    /// A team that member isn't in stays as it is.
    public static func afterHandingOver(_ team: TeamInfo, to memberID: String) -> TeamInfo {
        guard team.members.contains(where: { $0.memberID == memberID }) else { return team }
        var team = team
        // Only the captain is told, and this player no longer is.
        team.captainRecovery = nil
        for index in team.members.indices {
            if team.members[index].memberID == memberID {
                team.members[index].role = "captain"
            } else if team.members[index].role == "captain" {
                team.members[index].role = "player"
            }
        }
        return team
    }

    /// Whether this team, as just read, has `memberID` as its captain.
    public static func isDone(on team: TeamInfo?, memberID: String) -> Bool {
        team?.isCaptain(memberID: memberID) ?? false
    }

    /// What to say after the call failed, given the team as read since. Its answer may have been lost, so a member who
    /// is captain now was made captain, even when a second try was refused.
    public enum Outcome: Equatable, Sendable {
        case done
        /// Nil: the usual line for a team action.
        case failed(message: String?)
    }

    public static func outcome(of error: Error, team: TeamInfo?, memberID: String) -> Outcome {
        if isDone(on: team, memberID: memberID) { return .done }
        if let message = Refusal(error).message { return .failed(message: message) }
        return .failed(message: team == nil ? couldntConfirm : nil)
    }

    /// When the call failed and the team can't be read to see whether it went through.
    static var couldntConfirm: String {
        String(localized: "We couldn't confirm it. When you have a connection, try again.", bundle: .module)
    }

    /// What the server can refuse with, by its `reason`.
    public enum Refusal: Equatable, Sendable {
        /// `403 not_captain`: somebody else is captain now.
        case notCaptain
        /// `404 unknown_member`: that player has left the team.
        case unknownMember
        /// Anything else, which includes a server that doesn't have the route yet.
        case other

        public init(_ error: Error) {
            switch error {
            case APIError.rejected(403, "not_captain"): self = .notCaptain
            case APIError.rejected(404, "unknown_member"): self = .unknownMember
            default: self = .other
            }
        }

        /// What to tell the player. Nil for `.other`: the usual line for a team action goes there.
        public var message: String? {
            switch self {
            case .notCaptain: String(localized: "You're not this team's captain any more.", bundle: .module)
            case .unknownMember: String(localized: "This player isn't on the team any more.", bundle: .module)
            case .other: nil
            }
        }

        /// Whether the team on screen is out of date, so it is read again.
        public var refreshesTeam: Bool { self != .other }
    }
}
