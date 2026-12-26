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
        static let teamRejoin = "teamRejoin"
        static let leftTeamNames = "leftTeamNames"
        static let openTeamChoice = "openTeamChoice"
        static let chosenBeforeWaiting = "chosenBeforeWaiting"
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
        let defaults = defaults ?? UserDefaults(suiteName: AppGroup.identifier) ?? .standard
        self.defaults = defaults
        #if DEBUG
        // A test of what waits for the answer starts with the question open, whatever an earlier run answered.
        if ProcessInfo.processInfo.arguments.contains("-leaveAgeUnanswered") { defaults.removeObject(forKey: Key.isThirteenOrOver) }
        #endif
        confirmed = ConfirmedTeams(read: { defaults.stringArray(forKey: Key.confirmedTeams) ?? [] },
                                   write: { defaults.set($0, forKey: Key.confirmedTeams) })
        rejoin = TeamRejoinHolder(read: { defaults.data(forKey: Key.teamRejoin).flatMap { try? JSONDecoder().decode(TeamRejoinState.self, from: $0) } ?? TeamRejoinState() },
                                  write: { defaults.set(try? JSONEncoder().encode($0), forKey: Key.teamRejoin) })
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
        get { storedTeamCode.code }
        set { share(with: newValue); bump() }
    }

    /// When sharing last moved to another team, or to nobody.
    var teamChosenAt: Date? { storedTeamCode.chosenAt }

    /// The question left open when the server took the player off the team new matches went to. Nothing chooses a team
    /// for the player until they answer it.
    var openTeamChoice: OpenTeamChoice? {
        get { defaults.data(forKey: Key.openTeamChoice).flatMap { try? JSONDecoder().decode(OpenTeamChoice.self, from: $0) } }
        set {
            if let newValue { defaults.set(try? JSONEncoder().encode(newValue), forKey: Key.openTeamChoice) } else { defaults.removeObject(forKey: Key.openTeamChoice) }
            bump()
        }
    }

    /// The team new matches went to when it went back to waiting for its captain: if it is then declined, the question is asked.
    /// A code, kept here only, never shown.
    var chosenBeforeWaiting: String {
        get { defaults.string(forKey: Key.chosenBeforeWaiting) ?? "" }
        set { defaults.set(newValue, forKey: Key.chosenBeforeWaiting); bump() }
    }

    /// The player chose where new matches go (a team, or nobody with an empty code): that answers an open question.
    func chooseTeam(_ code: String) {
        openTeamChoice = nil
        chosenBeforeWaiting = ""
        storedTeamCode.store(code, aliases: teamAliases, isPlayersPick: true)
        bump()
    }

    /// The last choices with their dates, oldest first.
    var teamChoices: [TeamChoice] { storedTeamCode.choices }

    /// The one place the team code is stored: the watch is told whenever it really changes.
    private lazy var storedTeamCode = TeamCodeStore(defaults: defaults, codeKey: Key.teamCode, chosenAtKey: Key.teamChosenAt) { _ in
        Task { @MainActor in AppEnvironment.current?.teamCodeChanged() }
    }

    private func share(with code: String) {
        storedTeamCode.store(code, aliases: teamAliases)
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
            let inviteCodeOnWatch = inviteCode(teamCode)
            if let data = try? MatchTrackerJSON.encoder().encode(newValue) {
                defaults.set(data, forKey: Key.teamMemberships)
            }
            // Keep the legacy default-team code in sync for the watch + uploads.
            storedTeamCode.followMemberships(newValue.map(\.code), aliases: teamAliases)
            if openTeamChoice != nil, RemovedPlayerChoice.afterTeamsChanged(teams: newValue.count, open: openTeamChoice) == nil {
                openTeamChoice = nil
            }
            if inviteCode(teamCode) != inviteCodeOnWatch {
                Task { @MainActor in AppEnvironment.current?.teamCodeChanged() }
            }
            bump()
        }
    }

    /// A team held under another code now: written as one step, in the order the outcome gives.
    func apply(_ outcome: TeamCodeMigration.Outcome) {
        for step in outcome.steps {
            switch step {
            case .alias(let old, let new):
                teamAliases[old] = new
                chosenBeforeWaiting = RemovedPlayerChoice.rekeyed(chosenBeforeWaiting, from: old, to: new)
            case .teamCode(let code): teamCode = code
            case .memberships(let memberships): teamMemberships = memberships
            case .viewedTeam(let code): viewedTeam = code
            }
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
        get { confirmed.codes }
        set {
            confirmed.replace(with: newValue)
            settleRejoining()
        }
    }

    /// Changes to the list go through here, so two at the same moment can't overwrite each other.
    func changeConfirmedTeams(_ edit: (inout [String]) -> Void) {
        confirmed.change(edit)
        settleRejoining()
    }

    private let confirmed: ConfirmedTeams

    /// A team the server now says this phone is active on no longer needs joining again.
    private func settleRejoining() {
        let confirmed = confirmed
        if rejoin.settle(readingConfirmed: { confirmed.codes }) { tellViewsOnMainThread() }
    }

    private let rejoin: TeamRejoinHolder

    /// The teams this phone has to join again because it became a new device, and who has been told about being listed twice.
    var teamRejoin: TeamRejoinState { rejoin.state }

    /// Every change goes through here. Whatever `edit` needs from this store is read before the call, never inside it.
    func changeTeamRejoin(_ edit: (inout TeamRejoinState) -> Void) {
        guard rejoin.change(edit) else { return }
        tellViewsOnMainThread()
    }

    /// The id changed: see `TeamRejoinHolder.beginAfterIdChange`.
    func beginRejoiningAfterIdChange(restoredFlag: inout Bool) {
        let teams = teamMemberships, codes = confirmed.codes
        if rejoin.beginAfterIdChange(restoredFlag: &restoredFlag, memberships: teams, confirmed: codes) { tellViewsOnMainThread() }
    }

    private func tellViewsOnMainThread() {
        if Thread.isMainThread { bump() } else { DispatchQueue.main.async { [weak self] in self?.bump() } }
    }

    /// The teams for an email: every code this phone still knows is there, so none can end up in a name.
    var teamsForEmail: [TeamMembership] {
        DeletionHelpEmail.withKnownCodes(teamMemberships, aliases: teamAliases, leftCodes: leftTeams + endedTeams)
    }

    /// Names of teams left, while matches are still held for them.
    var leftTeamNames: LeftTeamNames {
        get { defaults.data(forKey: Key.leftTeamNames).flatMap { try? JSONDecoder().decode(LeftTeamNames.self, from: $0) } ?? LeftTeamNames() }
        set { defaults.set(try? JSONEncoder().encode(newValue), forKey: Key.leftTeamNames) }
    }

    func needsRejoining(_ code: String) -> Bool { teamRejoin.needsRejoining(code, confirmed: confirmedTeams) }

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

    /// Codes a team was once held under, and the key it is held under now. Matches recorded under
    /// an old code still go to the team.
    var teamAliases: [String: String] {
        get { defaults.dictionary(forKey: "teamAliases") as? [String: String] ?? [:] }
        set { defaults.set(newValue, forKey: "teamAliases") }
    }

    /// What the player is told about a team the server couldn't find, until they have seen it. The team stays.
    var teamNotFoundNotices: [String: TeamNotFoundNotice] {
        get { defaults.data(forKey: "teamNotFoundNotices").flatMap { try? JSONDecoder().decode([String: TeamNotFoundNotice].self, from: $0) } ?? [:] }
        set { defaults.set(try? JSONEncoder().encode(newValue), forKey: "teamNotFoundNotices"); bump() }
    }

    /// Teams an earlier build recorded as left. Their leaves wait for the server's own list before anything is sent.
    var teamsLeftInEarlierBuild: [String] {
        get { defaults.stringArray(forKey: "teamsLeftInEarlierBuild") ?? [] }
        set { defaults.set(newValue, forKey: "teamsLeftInEarlierBuild") }
    }

    /// Notes the leaves already recorded the first time this build runs; a fresh install has none.
    /// Once, before anything is sent: a waiting match for a team the earlier build recorded leaving is recorded as ended.
    func recordEarlierBuildEndingsOnce(queuedTeamCodes: Set<String>) {
        guard !defaults.bool(forKey: "earlierBuildEndingsRecorded") else { return }
        let codes = EarlierBuildEndings.codesToEnd(queuedTeamCodes: queuedTeamCodes, memberships: teamMemberships,
                                                   aliases: teamAliases, leftInEarlierBuild: teamsLeftInEarlierBuild)
        for code in codes where !endedTeams.contains(code) { endedTeams.append(code) }
        defaults.set(true, forKey: "earlierBuildEndingsRecorded")
    }

    func recordEarlierBuildLeavesOnce() {
        guard !defaults.bool(forKey: "earlierBuildLeavesRecorded") else { return }
        teamsLeftInEarlierBuild = leftTeams
        defaults.set(true, forKey: "earlierBuildLeavesRecorded")
    }

    /// Teams the player left on this phone that the server still lists them on, until they answer. Asked again at each launch.
    var stillOnTeamQuestions: [StillOnTeamQuestion] = [] { didSet { bump() } }

    /// Which of those the player captains, as far as the server said.
    var stillOnTeamCaptains: Set<String> = []

    /// Whether the one pass that marks what an earlier build held as known or not known to the server has run.
    var knownTeamsMarked: Bool {
        get { defaults.bool(forKey: "knownTeamsMarked") }
        set { defaults.set(newValue, forKey: "knownTeamsMarked") }
    }

    /// Teams that ended for this player: left or deleted by them, or declined, removed or closed by the server.
    /// A match held for one is dropped; a team missing for any other reason keeps its matches.
    var endedTeams: [String] {
        get { defaults.stringArray(forKey: "endedTeams") ?? [] }
        set { defaults.set(newValue, forKey: "endedTeams") }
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
            // Tests of what waits for the answer start with the question open, and answer it themselves.
            if arguments.contains("-leaveAgeUnanswered") { return defaults.object(forKey: Key.isThirteenOrOver) as? Bool }
            if let answer = arguments.firstIndex(of: "-isThirteenOrOver"), arguments.dropFirst(answer + 1).first == "NO" { return false }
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
            if self.isUnderThirteen { SystemSurfaces.eraseForUnderThirteen() }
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
