import Foundation

/// The team new matches are shared with, kept where the watch and the uploads read it. The one place that
/// stores it, so whatever changes it (the server removing the player, letting them in, giving the team a
/// new code, the list being rebuilt) tells whoever tells the watch.
public final class TeamCodeStore {
    private let defaults: UserDefaults
    private let codeKey: String
    private let chosenAtKey: String
    private let now: () -> Date
    /// Called after the stored code really changed, with the code now stored (empty for nobody). Not called when
    /// the same code is stored again.
    private let didChange: (String) -> Void

    public init(defaults: UserDefaults, codeKey: String, chosenAtKey: String, now: @escaping () -> Date = { Date() },
                didChange: @escaping (String) -> Void) {
        self.defaults = defaults
        self.codeKey = codeKey
        self.chosenAtKey = chosenAtKey
        self.now = now
        self.didChange = didChange
    }

    /// The team new matches are shared with; empty when they're shared with nobody.
    public var code: String { defaults.string(forKey: codeKey) ?? "" }

    /// When sharing last moved to another team, or to nobody.
    public var chosenAt: Date? { defaults.object(forKey: chosenAtKey) as? Date }

    /// - Parameter aliases: team codes the server changed, old to new. Moving to the new code of the same team isn't a
    ///   new choice: the date stays, and older matches keep the team they were recorded for.
    public func store(_ code: String, aliases: [String: String]) {
        guard code != self.code else { return }
        let isNewChoice = TeamSharing.isNewChoice(from: self.code, to: code, aliases: aliases)
        defaults.set(code, forKey: codeKey)
        if isNewChoice { defaults.set(now(), forKey: chosenAtKey) }
        didChange(code)
    }
}
