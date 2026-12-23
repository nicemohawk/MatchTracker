import Foundation

/// Everywhere a widget, Live Activity, control or shortcut can send someone. Both apps handle the
/// `matchtracker://` form.
public enum MatchTrackerLink: Hashable, Sendable {
    /// Start a match on the watch.
    case start
    case live
    case season
    case latestMatch
    case match(UUID)
    /// The match that kicked off around this moment. A Live Activity ends before the phone knows
    /// the finished match's identity, so kickoff is what it links by.
    case matchStarting(Date)
    /// Saying how that match went.
    case review(startingAt: Date)
    /// Joining a team. With `confirmCaptain`, the only ones another app can open; see `TeamInvite.scheme`.
    case join(TeamInvite)
    /// A teammate confirming that a new phone is the team's captain. Goes by the same scheme as an invite, with a host no invite has.
    case confirmCaptain(CaptainRequestLink)

    public static let scheme = "matchtracker"

    public var url: URL {
        let path: String
        switch self {
        case .start: path = "start"
        case .live: path = "live"
        case .season: path = "season"
        case .latestMatch: path = "match/latest"
        case .match(let id): path = "match/\(id.uuidString)"
        case .matchStarting(let date): path = "match/at/\(Int(date.timeIntervalSince1970))"
        case .review(let date): path = "match/at/\(Int(date.timeIntervalSince1970))/review"
        case .join(let invite):
            if let link = invite.link { return link }
            path = "season"
        case .confirmCaptain(let link): return link.url
        }
        return URL(string: "\(Self.scheme)://\(path)")!
    }

    public init?(_ url: URL) {
        if let request = CaptainRequestLink(link: url) {
            self = .confirmCaptain(request)
            return
        }
        if let invite = TeamInvite(link: url) {
            self = .join(invite)
            return
        }
        guard url.scheme == Self.scheme else { return nil }
        let path = url.pathComponents.filter { $0 != "/" }
        switch (url.host(), path.count) {
        case ("start", 0): self = .start
        case ("live", 0): self = .live
        case ("season", 0): self = .season
        case ("match", 1) where path[0] == "latest": self = .latestMatch
        case ("match", 1):
            guard let id = UUID(uuidString: path[0]) else { return nil }
            self = .match(id)
        case ("match", 2) where path[0] == "at":
            guard let seconds = TimeInterval(path[1]) else { return nil }
            self = .matchStarting(Date(timeIntervalSince1970: seconds))
        case ("match", 3) where path[0] == "at" && path[2] == "review":
            guard let seconds = TimeInterval(path[1]) else { return nil }
            self = .review(startingAt: Date(timeIntervalSince1970: seconds))
        default: return nil
        }
    }
}
