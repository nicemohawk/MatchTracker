import Foundation

/// The email a player can send when a deletion of their server data can't be confirmed. The player
/// sees it before sending. It says what is asked and, for someone on a team, the team's name: never a
/// team or invite code, a device id or anything about matches.
public enum DeletionHelpEmail {
    public static let address = "info@nicemohawk.com"
    public static let subject = "Delete my Match Tracks server data"

    public static func body(teams: [TeamMembership]) -> String {
        var lines = ["Please delete the data Match Tracks holds on your server for me. The app couldn't confirm the deletion."]
        // A name the player or the server gave; one that holds any team's code is left out.
        let names = teams.compactMap { team -> String? in
            guard let name = team.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty,
                  !teams.contains(where: { name.localizedCaseInsensitiveContains($0.code) }) else { return nil }
            return name
        }
        if !names.isEmpty { lines.append("I'm on this team: " + names.joined(separator: ", ") + ".") }
        return lines.joined(separator: "\n\n") + "\n"
    }

    public static func url(teams: [TeamMembership]) -> URL {
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = address
        components.queryItems = [URLQueryItem(name: "subject", value: subject), URLQueryItem(name: "body", value: body(teams: teams))]
        return components.url!
    }
}
