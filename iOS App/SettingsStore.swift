// SettingsStore.swift
// MatchTracker

import Foundation
import Combine
import MatchTrackerKit

/// Which units the player sees. `automatic` follows the region.
enum UnitsPreference: String, CaseIterable, Identifiable {
    case automatic, imperial, metric

    var id: String { rawValue }

    var system: UnitSystem? {
        switch self {
        case .automatic: return nil
        case .imperial: return .imperial
        case .metric: return .metric
        }
    }
}

extension Notification.Name {
    /// The player stopped sharing field outlines.
    static let fieldSharingTurnedOff = Notification.Name("fieldSharingTurnedOff")
}

/// User-facing settings persisted to the app-group `UserDefaults` so the watch can read them too.
final class SettingsStore: ObservableObject {
    static let shared = SettingsStore()

    private let defaults: UserDefaults

    private enum Key {
        static let playerName = "playerName"
        static let teamCode = "teamCode"
        static let serverURLOverride = "serverURLOverride"
        static let teamMemberships = "teamMemberships"
        static let viewedTeam = "viewedTeam"
        static let confirmedTeams = "confirmedTeams"
        static let leftTeams = "leftTeams"
        static let consentGuardianName = "consentGuardianName"
        static let consentAcknowledgedAt = "consentAcknowledgedAt"
        static let contributeDetectedFields = "contributeDetectedFields"
        static let askedToShareFields = "askedToShareFields"
        static let asksAfterMatches = "asksAfterMatches"
        static let playHabits = "playHabits"
        static let units = "units"
        static let teamChosenAt = "teamChosenAt"
        static let pendingTeamCodeChange = "pendingTeamCodeChange"
        static let joinNotice = "joinNotice"
        static let isThirteenOrOver = "isThirteenOrOver"
    }

    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults ?? UserDefaults(suiteName: AppGroup.identifier) ?? .standard
        UnitSystem.override = units.system
    }

    @Published var didChange = 0
    /// The kit chosen, and the one everything on screen was drawn in. They differ while it's being
    /// chosen, so the app isn't rebuilt under the picker.
    @Published var kitID = KitColors.current.id
    @Published private(set) var dressedKitID = KitColors.current.id

    var kitAnnouncement: Task<Void, Never>?

    func dressEverything() { dressedKitID = kitID }

    var playerName: String {
        get { defaults.string(forKey: Key.playerName) ?? "" }
        set { defaults.set(newValue, forKey: Key.playerName); bump() }
    }

    /// The team new matches are shared with; empty when they're shared with nobody.
    var teamCode: String {
        get { defaults.string(forKey: Key.teamCode) ?? "" }
        set { share(with: newValue); bump() }
    }

    /// When sharing last moved to another team, or to nobody.
    var teamChosenAt: Date? { defaults.object(forKey: Key.teamChosenAt) as? Date }

    private func share(with code: String) {
        guard code != teamCode else { return }
        defaults.set(code, forKey: Key.teamCode)
        defaults.set(Date(), forKey: Key.teamChosenAt)
    }

    var serverURLOverride: String {
        get { defaults.string(forKey: Key.serverURLOverride) ?? "" }
        set { defaults.set(newValue, forKey: Key.serverURLOverride); bump() }
    }

    /// Miles and yards, or kilometers and meters. Applied app-wide through `UnitSystem.override`.
    var units: UnitsPreference {
        get { defaults.string(forKey: Key.units).flatMap(UnitsPreference.init) ?? .automatic }
        set {
            defaults.set(newValue.rawValue, forKey: Key.units)
            UnitSystem.override = newValue.system
            bump()
        }
    }

    /// Effective backend base URL: the Kit default, or in DEBUG builds the override if valid. A
    /// release build never reads the override, so a leftover value can't redirect the device's secret.
    var baseURL: URL {
        #if DEBUG
        if let url = URL(string: serverURLOverride), url.scheme != nil { return url }
        #endif
        return APIClient.defaultBaseURL
    }

    /// How each kind of match is played, as far as the player has said.
    var playHabits: PlayHabits {
        get { defaults.data(forKey: Key.playHabits).flatMap { try? JSONDecoder().decode(PlayHabits.self, from: $0) } ?? PlayHabits() }
        set {
            defaults.set(try? JSONEncoder().encode(newValue), forKey: Key.playHabits)
            bump()
        }
    }

    /// Whether to ask how a match ended once it arrives. On until turned off.
    var asksAfterMatches: Bool {
        get { defaults.object(forKey: Key.asksAfterMatches) == nil || defaults.bool(forKey: Key.asksAfterMatches) }
        set { defaults.set(newValue, forKey: Key.asksAfterMatches); bump() }
    }

    /// Whether the outlines of this player's fields, and pitches detected nearby from satellite imagery,
    /// are shared with the community field database. Off until the player says yes, once, in the
    /// question that comes with their first field (`askToShareFieldsIfUndecided`) or here in Settings.
    /// Detected pitches never touch the personal field list.
    var contributeDetectedFields: Bool {
        get { Self.sharesFields(in: defaults) }
        set {
            defaults.set(newValue, forKey: Key.contributeDetectedFields)
            defaults.set(true, forKey: Key.askedToShareFields)
            // Fields already waiting to be sent are not sent either.
            if !newValue { NotificationCenter.default.post(name: .fieldSharingTurnedOff, object: nil) }
            bump()
        }
    }

    /// Readable from anywhere (the upload queue asks just before it sends).
    static func sharesFields(in defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: Key.contributeDetectedFields)
    }

    /// Whether the question about sharing a field's outline is on screen.
    @Published private(set) var isAskingToShareFields = false

    /// Asks, once, when a field has been created or found, unless the player has already chosen.
    func askToShareFieldsIfUndecided() {
        guard !defaults.bool(forKey: Key.askedToShareFields),
              defaults.object(forKey: Key.contributeDetectedFields) == nil else { return }
        isAskingToShareFields = true
    }

    /// The answer to that question. Not answering (dismissing it) counts as no, and it isn't asked again.
    func answerShareFieldsQuestion(share: Bool) {
        isAskingToShareFields = false
        contributeDetectedFields = share
    }

    // MARK: - Team memberships (multi-team)

    /// Every team this player belongs to. A code on its own, from versions where one could be typed
    /// into Settings, counts as one too.
    var teamMemberships: [TeamMembership] {
        get {
            let saved = defaults.data(forKey: Key.teamMemberships)
                .flatMap { try? MatchTrackerJSON.decoder().decode([TeamMembership].self, from: $0) } ?? []
            guard !teamCode.isEmpty, !saved.contains(where: { $0.code == teamCode }) else { return saved }
            return saved + [TeamMembership(code: teamCode)]
        }
        set {
            if let data = try? MatchTrackerJSON.encoder().encode(newValue) {
                defaults.set(data, forKey: Key.teamMemberships)
            }
            // Keep the legacy default-team code in sync for the watch + uploads.
            if let first = newValue.first, !teamCode.isEmpty, !newValue.contains(where: { $0.code == teamCode }) {
                share(with: first.code)
            }
            if newValue.isEmpty {
                share(with: "")
            }
            bump()
        }
    }

    /// The team on the Team tab. Looking at one team doesn't change who new matches go to.
    var viewedTeam: String {
        get {
            let codes = teamMemberships.map(\.code)
            return [defaults.string(forKey: Key.viewedTeam), teamCode].compactMap { $0 }.first(where: codes.contains) ?? codes.first ?? ""
        }
        set { defaults.set(newValue, forKey: Key.viewedTeam); bump() }
    }

    /// Teams the server knows this device is on, and teams it has yet to hear this device left.
    var confirmedTeams: [String] {
        get { defaults.stringArray(forKey: Key.confirmedTeams) ?? [] }
        set { defaults.set(newValue, forKey: Key.confirmedTeams) }
    }

    /// A team's code the server changed, until the player has been told.
    var pendingTeamCodeChange: TeamCodeChange? {
        get { defaults.data(forKey: Key.pendingTeamCodeChange).flatMap { try? JSONDecoder().decode(TeamCodeChange.self, from: $0) } }
        set {
            defaults.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: Key.pendingTeamCodeChange)
            bump()
        }
    }

    /// Something to tell the player once about a team they asked to join, such as that the captain said no.
    var joinNotice: String? {
        get { defaults.string(forKey: Key.joinNotice) }
        set { defaults.set(newValue, forKey: Key.joinNotice); bump() }
    }

    var leftTeams: [String] {
        get { defaults.stringArray(forKey: Key.leftTeams) ?? [] }
        set { defaults.set(newValue, forKey: Key.leftTeams) }
    }

    // MARK: - Age gate

    /// Whether the player's birth month and year make them 13 or over; nil until they've been asked.
    /// Only the answer is kept, never the month or year it came from.
    var isThirteenOrOver: Bool? {
        get {
            #if DEBUG
            // Screenshot and UI tests skip onboarding, and so the question.
            let arguments = ProcessInfo.processInfo.arguments
            if ["-hasOnboarded", "-isThirteenOrOver"].contains(where: {
                arguments.firstIndex(of: $0).map { arguments.indices.contains($0 + 1) && arguments[$0 + 1] == "YES" } ?? false
            }) { return true }
            #endif
            return defaults.object(forKey: Key.isThirteenOrOver) as? Bool
        }
        set { defaults.set(newValue, forKey: Key.isThirteenOrOver); bump() }
    }

    var isUnderThirteen: Bool { isThirteenOrOver == false }

    /// Records the answer to the birth month and year question, and starts analytics for anyone old
    /// enough. Asked once: the answer is kept, so going back and answering again changes nothing.
    func answerAge(birthMonth: Int, birthYear: Int) {
        guard isThirteenOrOver == nil else { return }
        let today = Calendar.current.dateComponents([.year, .month], from: Date())
        isThirteenOrOver = AgeGate.isThirteenOrOver(birthMonth: birthMonth, birthYear: birthYear,
                                                    currentMonth: today.month ?? 1, currentYear: today.year ?? birthYear)
        if isThirteenOrOver == true {
            AnalyticsCenter.shared = TelemetryDeckAnalytics.configuredAnalytics()
        }
        // Tells the watch, which stops recording for anyone under 13.
        Task { @MainActor in
            AppEnvironment.current?.settingsChanged()
            if self.isThirteenOrOver == true { await AppEnvironment.current?.ageAnsweredThirteenOrOver() }
        }
    }

    // MARK: - Guardian consent (minors privacy)

    var consentGuardianName: String? {
        get { defaults.string(forKey: Key.consentGuardianName) }
        set { defaults.set(newValue, forKey: Key.consentGuardianName); bump() }
    }

    var consentAcknowledgedAt: Date? {
        get { defaults.object(forKey: Key.consentAcknowledgedAt) as? Date }
        set { defaults.set(newValue, forKey: Key.consentAcknowledgedAt); bump() }
    }

    private func bump() {
        objectWillChange.send()
        didChange &+= 1
    }
}
