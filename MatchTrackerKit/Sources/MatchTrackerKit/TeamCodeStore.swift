import Foundation

/// The team new matches are shared with, kept where the watch and the uploads read it. The one place that
/// stores it, so whatever changes it (the server removing the player, letting them in, giving the team a
/// new code, the list being rebuilt) tells whoever tells the watch.
public final class TeamCodeStore {
    private let defaults: UserDefaults
    private let codeKey: String
    private let chosenAtKey: String
    private let choicesKey: String
    private let now: () -> Date
    /// Called after the stored code really changed, with the code now stored (empty for nobody). Not called when
    /// the same code is stored again.
    private let didChange: (String) -> Void

    /// How many choices are kept. Plenty, since a match the player kept to themselves is known only by its pick.
    public static let choicesKept = 100

    public init(defaults: UserDefaults, codeKey: String, chosenAtKey: String, choicesKey: String = "teamChoices",
                now: @escaping () -> Date = { Date() }, didChange: @escaping (String) -> Void) {
        self.defaults = defaults
        self.codeKey = codeKey
        self.chosenAtKey = chosenAtKey
        self.choicesKey = choicesKey
        self.now = now
        self.didChange = didChange
    }

    /// The team new matches are shared with; empty when they're shared with nobody.
    public var code: String { defaults.string(forKey: codeKey) ?? "" }

    /// When sharing last moved to another team, or to nobody.
    public var chosenAt: Date? { defaults.object(forKey: chosenAtKey) as? Date }

    /// The last few choices, oldest first. What an earlier build saved, a code and the date of its last choice, is one.
    public var choices: [TeamChoice] {
        if let data = defaults.data(forKey: choicesKey), let saved = try? JSONDecoder().decode([TeamChoice].self, from: data) { return saved }
        return chosenAt.map { [TeamChoice(code: code, at: $0)] } ?? []
    }

    private func saveChoices(_ choices: [TeamChoice]) {
        defaults.set(try? JSONEncoder().encode(Array(choices.suffix(Self.choicesKept))), forKey: choicesKey)
    }

    /// The list of teams was written: when the team new matches go to is no longer on it, they go to the first
    /// team on it instead, or to nobody when it is empty.
    public func followMemberships(_ codes: [String], aliases: [String: String]) {
        if let code = TeamSharing.fallbackCode(chosen: self.code, among: codes) { store(code, aliases: aliases) }
    }

    /// - Parameter aliases: team codes the server changed, old to new. Moving to the new code of the same team isn't a
    ///   new choice: the date stays, and older matches keep the team they were recorded for.
    /// - Parameter isPlayersPick: the player chose it, rather than the app for them.
    public func store(_ code: String, aliases: [String: String], isPlayersPick: Bool = false) {
        let previousCode = self.code
        guard code != previousCode else {
            // Already so, but not by the player: their pick is written down as theirs.
            let date = now()
            if isPlayersPick { saveChoices(choices.filter { $0.at <= date } + [TeamChoice(code: code, at: date, isPlayersPick: true)]) }
            return
        }
        let isNewChoice = TeamSharing.isNewChoice(from: self.code, to: code, aliases: aliases)
        let choices = self.choices
        defaults.set(code, forKey: codeKey)
        if isNewChoice {
            let date = now()
            defaults.set(date, forKey: chosenAtKey)
            // A clock that was ahead and then corrected: choices dated after now are not from a time that has come.
            saveChoices(choices.filter { $0.at <= date } + [TeamChoice(code: code, at: date, isPlayersPick: isPlayersPick ? true : nil)])
        } else {
            // The same team under another code: the list follows, and no choice was made.
            saveChoices(choices.map { $0.code == previousCode ? TeamChoice(code: code, at: $0.at, isPlayersPick: $0.isPlayersPick) : $0 })
        }
        didChange(code)
    }
}
