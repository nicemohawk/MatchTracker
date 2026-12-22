import Foundation

/// The names of teams the player left, kept only while matches are still held for them,
/// so the held rows in Settings can say which team they are for.
public struct LeftTeamNames: Codable, Equatable, Sendable {
    private var names: [String: String] = [:]

    public init() {}

    public mutating func remember(_ name: String?, forTeam code: String) {
        guard let name, !name.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        names[code] = name
    }

    /// A team is ending: its name is kept under every code its matches may carry, found before the membership goes.
    public mutating func remember(_ name: String?, endingTeam code: String, membership: TeamMembership?, aliases: [String: String]) {
        for teamCode in HeldMatchesMessage.codes(ofTeam: code, membership: membership, aliases: aliases) {
            remember(name, forTeam: teamCode)
        }
    }

    public func name(forTeam code: String) -> String? {
        names.first { $0.key.caseInsensitiveCompare(code) == .orderedSame }?.value
    }

    /// Lets go of every name no match is held for any more. `heldCodes` are the codes matches are held under.
    public mutating func keepOnly(heldCodes: some Collection<String>) {
        names = names.filter { entry in heldCodes.contains { $0.caseInsensitiveCompare(entry.key) == .orderedSame } }
    }

    public mutating func forgetAll() { names = [:] }
}
