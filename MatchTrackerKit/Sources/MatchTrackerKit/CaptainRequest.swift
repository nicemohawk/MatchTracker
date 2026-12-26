import Foundation

/// The link a player sends a teammate so the teammate can confirm that a new phone is its team's captain.
/// Its host holds a dot, which no invite code can, so an invite is never read as it and it is never read as an invite.
public struct CaptainRequestLink: Hashable, Identifiable, Sendable {
    public static let host = "captain.recovery"

    /// The request the server is holding. The teammate's phone knows the team.
    public let memberID: String
    public var id: String { url.absoluteString }

    public init?(memberID: String) {
        guard !memberID.isEmpty else { return nil }
        self.memberID = memberID
    }

    /// The id is percent-encoded down to letters, digits and `-._~`, so any character survives the trip.
    public var url: URL {
        URL(string: "\(TeamInvite.scheme)://\(Self.host)?member_id=\(Self.encoded(memberID))")!
    }

    /// Reads the member id and ignores anything else in the link.
    public init?(link: URL) {
        guard link.scheme?.lowercased() == TeamInvite.scheme, link.host()?.lowercased() == Self.host,
              let query = URLComponents(url: link, resolvingAgainstBaseURL: false)?.percentEncodedQuery else { return nil }
        let name = "member_id="
        guard let memberID = query.split(separator: "&").first(where: { $0.hasPrefix(name) })?.dropFirst(name.count).removingPercentEncoding
        else { return nil }
        self.init(memberID: memberID)
    }

    /// Accepts the link, or the message it was sent in.
    public init?(pasted text: String) {
        guard let range = text.range(of: "\(TeamInvite.scheme)://\\S+", options: [.regularExpression, .caseInsensitive]),
              let link = URL(string: String(text[range])) else { return nil }
        self.init(link: link)
    }

    private static func encoded(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")) ?? ""
    }
}

/// What a waiting player is told about asking to be made captain again.
public enum CaptainRequest {
    /// Only while a team is waiting and its request has a member id.
    public static func isAvailable(for membership: TeamMembership) -> Bool {
        membership.isPending && link(for: membership) != nil
    }

    public static func link(for membership: TeamMembership) -> CaptainRequestLink? {
        guard let memberID = membership.requestMemberID?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        return CaptainRequestLink(memberID: memberID)
    }

    /// What goes with the link. The team's name only when it is known and safe to send; no player's name.
    public static func shareText(for membership: TeamMembership, among teams: [TeamMembership]) -> String? {
        guard let link = link(for: membership) else { return nil }
        // A name with a colon can hold an invite's link or its "code:", and the message mustn't be read as an invite.
        // Nothing but a full stop follows the name, so a name that ends in "Code" can't make "code:" either.
        let name = DeletionHelpEmail.name(of: membership, among: teams).flatMap { $0.contains(":") ? nil : $0 }
        return """
        I'm on a new phone. Please confirm in Match Tracks that I'm the captain of \(name ?? "our team"). Open this link: \(link.url.absoluteString)
        If the link doesn't open, open Manage Team in the Team tab, choose Join Another Team and paste this whole message.
        """
    }
}

/// Where a waiting captain's request stands, from the server's row for it.
public enum CaptainRequestStatus: Equatable, Sendable {
    case noTeammateYet
    /// A teammate has confirmed; support can act from this moment.
    case confirmed(canActFrom: Date)
    /// The team's captain said it isn't them.
    case objected

    public init(membership: TeamMembership) {
        if membership.requestObjected == true {
            self = .objected
        } else if let date = membership.requestEarliestActionAt {
            self = .confirmed(canActFrom: date)
        } else {
            self = .noTeammateYet
        }
    }

    public func text(now: Date, locale: Locale, timeZone: TimeZone) -> String {
        switch self {
        case .noTeammateYet:
            return String(localized: "No teammate has confirmed yet.", bundle: .module)
        case .objected:
            return String(localized: "The team's captain said this isn't them. If that's wrong, contact us.", bundle: .module)
        case .confirmed(let date) where date <= now:
            return String(localized: "A teammate has confirmed, and the wait is over. Write to us if you haven't yet.", bundle: .module)
        case .confirmed(let date):
            let when = Self.when(date, locale: locale, timeZone: timeZone)
            return String(localized: "A teammate has confirmed. If the captain doesn't object, we can make you captain from \(when).", bundle: .module)
        }
    }

    /// "Friday, 25 December 2026 at 9:00 AM", in the person's own language, calendar and time zone.
    static func when(_ date: Date, locale: Locale, timeZone: TimeZone) -> String {
        date.formatted(Date.FormatStyle(date: .complete, time: .shortened, locale: locale, timeZone: timeZone))
    }
}
