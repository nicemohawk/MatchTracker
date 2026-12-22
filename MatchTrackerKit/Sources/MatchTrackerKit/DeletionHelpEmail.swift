import Foundation

/// The email a player can send when a deletion of their server data can't be confirmed. The player
/// sees it before sending. It says what is asked and, for someone on a team, the team's name: never a
/// team or invite code, a device id or anything about matches.
public enum DeletionHelpEmail {
    public static let address = "info@nicemohawk.com"
    public static let subject = "Delete my Match Tracks server data"

    public static func body(teams: [TeamMembership]) -> String {
        var lines = ["Please delete the data Match Tracks holds on your server for me. The app couldn't confirm the deletion."]
        let teamNames = names(of: teams)
        if !teamNames.isEmpty { lines.append("I'm on this team: " + teamNames.joined(separator: ", ") + ".") }
        return lines.joined(separator: "\n\n") + "\n"
    }

    /// A name the player or the server gave; one that holds any team's team or invite code is left out.
    public static func names(of teams: [TeamMembership]) -> [String] {
        teams.compactMap { name(of: $0, among: teams) }
    }

    public static func name(of team: TeamMembership, among teams: [TeamMembership]) -> String? {
        guard let name = team.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty,
              !nameFilterCodes(of: teams).contains(where: { name.localizedCaseInsensitiveContains($0) }) else { return nil }
        return name
    }

    /// A code shorter than this would match inside ordinary names, so it isn't used to drop one.
    public static let shortestCodeThatFilters = 5

    /// The codes a name is checked against: the ones long enough to mean something.
    public static func nameFilterCodes(of teams: [TeamMembership]) -> [String] {
        codes(of: teams).filter { $0.count >= shortestCodeThatFilters }
    }

    /// The teams, and beside them every other code this phone still knows (an old code of a team, a team that was left),
    /// so a name holding any of them is left out of an email.
    public static func withKnownCodes(_ teams: [TeamMembership], aliases: [String: String], leftCodes: [String]) -> [TeamMembership] {
        let held = Set(codes(of: teams).map { $0.lowercased() })
        let others = (Array(aliases.keys) + Array(aliases.values) + leftCodes).filter { !$0.isEmpty && !held.contains($0.lowercased()) }
        return teams + Set(others).sorted().map { TeamMembership(code: $0) }
    }

    /// Every team code and invite code held, which no email may carry.
    static func codes(of teams: [TeamMembership]) -> [String] {
        teams.flatMap { [$0.code, $0.joinCode].compactMap { $0 }.filter { !$0.isEmpty } }
    }

    public static func url(teams: [TeamMembership]) -> URL {
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = address
        components.queryItems = [URLQueryItem(name: "subject", value: subject), URLQueryItem(name: "body", value: body(teams: teams))]
        return components.url!
    }
}
