// TeamView.swift
// MatchTracker

import SwiftUI
import MatchTrackerKit

/// Where the Team tab can go.
enum TeamDestination: Hashable {
    case leaderboard, squad, formation, matches, whosIn, comparison, fixtures
    case player(String)
}

/// The Team tab: the same for everyone on the team. A stack on iPhone; on iPad the tab itself is the
/// split view, so every page gets the detail column rather than a split view pushed inside a stack.
struct TeamView: View {
    @EnvironmentObject private var settings: SettingsStore
    /// Followed so that this screen changes when a waiting deletion ends.
    @EnvironmentObject private var uploads: UploadService
    @Environment(EntitlementStore.self) private var entitlements
    @Environment(JoinApprovals.self) private var approvals
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.scenePhase) private var scenePhase

    @State private var team = TeamModel()
    @State private var path: [TeamDestination] = []
    @State private var selection: TeamDestination? = .leaderboard
    @State private var sheet: TeamSheet?
    @State private var reportDraft: ReportDraft?

    enum TeamSheet: String, Identifiable {
        case join, create, manage
        var id: String { rawValue }
    }

    var body: some View {
        Group {
            if code.isEmpty {
                NavigationStack {
                    ViewThatFits(in: .vertical) {
                        noTeam
                        ScrollView { noTeam }
                    }
                    .navigationTitle("Team")
                }
            } else if let waiting = settings.team(code), waiting.isPending {
                PendingTeamView(membership: waiting)
            } else if horizontalSizeClass == .regular {
                splitView
            } else {
                NavigationStack(path: $path) {
                    home
                        .navigationDestination(for: TeamDestination.self, destination: destination)
                }
            }
        }
        .onAppear { uploads.refreshDeletionState() }
        .task(id: LoadKey(code: code, isPending: isPending)) {
            // A team that hasn't let this player in shows nothing, so there's nothing to read from it.
            guard !isPending else { return await TeamService.refreshWaitingTeams() }
            async let coverage: Void = entitlements.refreshTeamCoverage(teamCode: code)
            await team.load(code: code)
            await approvals.refresh(learningCaptaincy: true)
            await coverage
        }
        .task(id: LiveWatch(code: code, isActive: scenePhase == .active, isPending: isPending)) {
            while scenePhase == .active, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled else { return }
                if isPending {
                    await TeamService.refreshWaitingTeams()
                } else {
                    await team.refreshPlaying()
                    await approvals.refresh(learningCaptaincy: false)
                }
            }
        }
        .onChange(of: code) {
            path = []
            selection = .leaderboard
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, !isPending { Task { await team.load(code: code) } }
        }
        .alert("About your request", isPresented: Binding(get: { settings.joinNotice != nil }, set: { if !$0 { settings.joinNotice = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(settings.joinNotice ?? "")
        }
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .join: TeamJoinSheet()
            case .create: TeamCreateSheet()
            case .manage: TeamManageSheet(sharedName: team.season?.teamName)
            }
        }
        .sheet(item: $reportDraft) { ReportSheet(draft: $0) }
    }

    private struct LoadKey: Equatable {
        let code: String
        let isPending: Bool
    }

    private struct LiveWatch: Equatable {
        let code: String
        let isActive: Bool
        let isPending: Bool
    }

    private var code: String { settings.viewedTeam }
    private var isPending: Bool { settings.team(code)?.isPending ?? false }
    private var teamName: String { settings.teamName(code, sharedName: team.season?.teamName) ?? String(localized: "Your team") }
    private var isCoach: Bool { settings.team(code)?.isCoach ?? false }

    /// A name typed on this phone is the player's own; only one the server supplied is somebody else's to report.
    private var teamNameToReport: String? {
        guard settings.team(code)?.name?.isEmpty ?? true, let name = team.season?.teamName, !name.isEmpty else { return nil }
        return name
    }

    // MARK: No team

    @ViewBuilder
    private var noTeam: some View {
        if TeamService.isAvailable {
            teamless
        } else if TeamService.isWaitingForServerDeletion {
            ContentUnavailableView {
                Label("Teams are paused", systemImage: "person.3")
            } description: {
                ServerDeletionHoldNotice()
            }
            .canvasBackground()
        } else {
            ContentUnavailableView {
                Label("Teams aren't available on this device", systemImage: "person.3")
            } description: {
                Text("Teams need to check that this is a real iPhone running Match Tracks, and this device can't. Your matches and everything else still work.")
            }
            .canvasBackground()
        }
    }

    private var teamless: some View {
        ContentUnavailableView {
            Label { Text("Play with your team") } icon: { ClothSwatch() }
        } description: {
            Text("See who played and who covered the most ground. Free for everyone, with no account and no coach needed.")
        } actions: {
            VStack(spacing: 12) {
                Button { sheet = .create } label: {
                    Text("Start a Team").frame(minWidth: 200)
                }
                .buttonStyle(.prominentAction)
                Button { sheet = .join } label: {
                    Text("Join a Team").frame(minWidth: 200)
                }
                .buttonStyle(.bordered)
            }
            .controlSize(.large)
        }
        .canvasBackground()
    }

    // MARK: iPhone

    private var home: some View {
        List {
            Group {
                JoinRequestsSection(teamCode: code) { Task { await team.load(code: code) } }
                teamSections(showsSquadLink: true)
                Section {
                    ForEach(Self.pages, id: \.destination) { page in
                        NavigationLink(value: page.destination) { label(page) }
                    }
                }
                inviteSection
            }
            .listRowBackground(Theme.surface)
        }
        .canvasBackground()
        .navigationTitle(teamName)
        .toolbar { toolbar }
        .refreshable { await team.load(code: code) }
    }

    // MARK: iPad

    private var splitView: some View {
        NavigationSplitView {
            List(selection: $selection) {
                JoinRequestsSection(teamCode: code) { Task { await team.load(code: code) } }
                Section {
                    Label("Leaderboard", systemImage: "list.number").tag(TeamDestination.leaderboard)
                    ForEach(Self.pages, id: \.destination) { page in
                        label(page).tag(page.destination)
                    }
                }
                if let players = team.season?.players, !players.isEmpty {
                    Section("Squad") {
                        ForEach(players.sorted { $0.name < $1.name }, id: \.rowID) { player in
                            TeamPlayerName(name: player.name).tag(TeamDestination.player(player.name))
                                .teamSafety(teamCode: code, name: player.name, memberID: player.memberID)
                        }
                    }
                }
                inviteSection
            }
            .navigationTitle(teamName)
            .navigationBarTitleDisplayMode(.large)
            .toolbar { toolbar }
        } detail: {
            NavigationStack {
                destination(selection ?? .leaderboard)
                    .navigationDestination(for: TeamDestination.self, destination: destination)
            }
            .id(selection)
        }
        .navigationSplitViewStyle(.balanced)
    }

    // MARK: Shared pieces

    private struct Page {
        let destination: TeamDestination
        let title: String
        let systemImage: String
    }

    private static let pages = [
        Page(destination: .matches, title: String(localized: "Team matches"), systemImage: "clock"),
        Page(destination: .formation, title: String(localized: "Formation"), systemImage: "sportscourt"),
        Page(destination: .whosIn, title: String(localized: "Who's in"), systemImage: "checklist"),
        Page(destination: .fixtures, title: String(localized: "Fixtures"), systemImage: "calendar"),
        Page(destination: .comparison, title: String(localized: "How you compare"), systemImage: "chart.bar")
    ]

    /// Who's playing, the leaderboard and the last match. A coach sees the minutes first.
    @ViewBuilder
    private func teamSections(showsSquadLink: Bool) -> some View {
        if let problem = team.refreshProblem {
            Section {
                Text("\(problem) This is from last time.").foregroundStyle(.secondary)
            }
        }
        if !team.playing.isEmpty {
            Section {
                NavigationLink(value: TeamDestination.matches) {
                    Label("\(TeamModel.listed(team.playing)) playing now", systemImage: "dot.radiowaves.left.and.right")
                }
            }
        }
        if isCoach { TeamLastMatchSection(match: team.lastMatch, isLeastFirst: true, team: team, code: code) }
        TeamLeaderboardSections(team: team, code: code, showsSquadLink: showsSquadLink)
        if !isCoach { TeamLastMatchSection(match: team.lastMatch, isLeastFirst: false, team: team, code: code) }
    }

    @ViewBuilder
    private func label(_ page: Page) -> some View {
        let label = Label(page.title, systemImage: page.systemImage)
        if page.destination == .fixtures, let next = FixtureStore.shared.next {
            label.badge(Text(next.relativeDay))
        } else {
            label
        }
    }

    /// Nobody can invite people to a team that has turned them away.
    @ViewBuilder private var inviteSection: some View {
        if case .turnedAway = team.phase {} else {
            Section {
                ShareLink(item: settings.invite(code, sharedName: team.season?.teamName).message) {
                    Label("Invite teammates", systemImage: "square.and.arrow.up")
                }
            }
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if settings.teamMemberships.count > 1 {
            ToolbarItem(placement: .topBarTrailing) {
                Menu("Switch team", systemImage: "arrow.left.arrow.right") {
                    Picker("Team", selection: Binding(get: { code }, set: { settings.viewedTeam = $0 })) {
                        ForEach(settings.teamMemberships) { Text($0.name ?? $0.code).tag($0.code) }
                    }
                }
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Menu("More", systemImage: "ellipsis.circle") {
                if let name = teamNameToReport {
                    Button("Report Team Name…", systemImage: "flag") {
                        reportDraft = ReportDraft(target: .teamName(name), teamCode: code, subject: name)
                    }
                }
                Link(destination: LegalLinks.support) { Label("Contact Support", systemImage: "questionmark.circle") }
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button("Manage team", systemImage: "person.2.badge.gearshape") { sheet = .manage }
        }
    }

    @ViewBuilder
    private func destination(_ destination: TeamDestination) -> some View {
        switch destination {
        case .leaderboard:
            List {
                Group {
                    teamSections(showsSquadLink: false)
                }
                .listRowBackground(Theme.surface)
            }
            .readableFormWidth()
            .canvasBackground()
            .navigationTitle("Leaderboard")
            .refreshable { await team.load(code: code) }
        case .squad:
            TeamSquadView(team: team, code: code)
        case .formation:
            FormationView(teamCode: code)
                .gated(.formation, teamCode: code)
        case .matches:
            TeamMatchesView(teamCode: code)
        case .whosIn:
            TeamWhosInView(teamCode: code, sharedName: team.season?.teamName)
        case .comparison:
            CohortBenchmarkView()
        case .fixtures:
            FixturesListView()
        case .player(let name):
            TeamPlayerView(name: name, team: team, code: code)
        }
    }
}

// MARK: - Model

@Observable
@MainActor
final class TeamModel {
    enum Phase: Equatable {
        case loading, loaded, failed(String)
        /// The server says this player isn't on the team.
        case turnedAway(String)
    }

    private(set) var phase: Phase = .loading
    /// What the screens show: everything below, less anyone this device has blocked.
    var season: TeamStats? { storedSeason.map { safety.visible($0, teamCode: code) } }
    /// Nil when the server can't say what happened this week.
    var week: TeamStats? { storedWeek.map { safety.visible($0, teamCode: code) } }
    /// The newest match anyone shared in the last few weeks, and who was in it.
    var lastMatch: TeamMatchMinutes? {
        storedLastMatch.map { safety.visible($0, teamCode: code) { self.directory.memberID(forName: $0) } }
    }
    /// Teammates with a match going right now.
    var playing: [String] { storedPlaying.filter { !safety.isBlocked(name: $0, memberID: memberID(forName: $0), teamCode: code) } }
    private var storedSeason: TeamStats?
    private var storedWeek: TeamStats?
    private var storedLastMatch: TeamMatchMinutes?
    private var storedPlaying: [String] = []
    private var directory = MemberDirectory()
    private let safety = TeamSafetyStore.shared
    /// Set when a refresh failed but there's something older to show.
    private(set) var refreshProblem: String?
    @ObservationIgnored private var code = ""

    private static let lastMatchHours = 4 * 7 * 24

    /// The id the server gave this teammate, when it has said.
    func memberID(forName name: String) -> String? { directory.memberID(forName: name) }

    func load(code newCode: String) async {
        guard !newCode.isEmpty else { return }
        if newCode != code {
            code = newCode
            let saved = TeamCache.load(newCode)
            storedSeason = saved?.season
            storedLastMatch = saved?.lastMatch
            storedWeek = nil
            storedPlaying = []
            directory = MemberDirectory()
            remember(saved?.season.players ?? [])
            refreshProblem = nil
            phase = storedSeason == nil ? .loading : .loaded
        }
        if storedSeason == nil { phase = .loading }
        await TeamService.tellServerAboutTeams()
        // That may have found the team wants the captain's say-so first.
        guard SettingsStore.shared.team(newCode)?.isPending != true else { return }
        Task { await safety.sync() }
        do {
            async let seasonStats = TeamService.stats(code: newCode, since: Self.seasonStart)
            async let weekStats = TeamService.stats(code: newCode, since: Self.weekStart)
            let (newSeason, newWeek) = try await (seasonStats, weekStats)
            guard newCode == code else { return }
            storedSeason = newSeason
            storedWeek = Self.isOneWeek(newWeek) ? newWeek : nil
            remember(newSeason.players + newWeek.players)
            refreshProblem = nil
            phase = .loaded
            // Worth having, not worth failing for.
            if let events = try? await TeamService.events(code: newCode, sinceHours: Self.lastMatchHours), newCode == code {
                storedLastMatch = TeamMinutes.matches(from: events).first
                for event in events { directory.note(name: event.playerName, memberID: event.memberID) }
            }
            guard newCode == code else { return }
            TeamCache(season: newSeason, lastMatch: storedLastMatch).save(newCode)
            await refreshPlaying()
        } catch is CancellationError {
        } catch let error as URLError where error.code == .cancelled {
        } catch {
            guard newCode == code else { return }
            if TeamService.isTurnedAway(error) {
                // Perhaps it never heard; say so again next time.
                SettingsStore.shared.confirmedTeams.removeAll { $0 == newCode }
                TeamCache.remove(newCode)
                storedSeason = nil
                storedWeek = nil
                storedLastMatch = nil
                storedPlaying = []
                phase = .turnedAway(TeamService.explain(error))
            } else if storedSeason == nil {
                phase = .failed(TeamService.explain(error))
            } else {
                refreshProblem = TeamService.explain(error)
            }
        }
    }

    func refreshPlaying() async {
        let asked = code
        guard phase == .loaded, let players = try? await TeamService.livePlayers(code: asked), asked == code else { return }
        for player in players { directory.note(name: player.playerName, memberID: player.memberID) }
        storedPlaying = players.filter { !$0.stale }.map(\.playerName).sorted()
    }

    private func remember(_ players: [TeamStats.Player]) {
        for player in players { directory.note(name: player.name, memberID: player.memberID) }
    }

    /// "Maya is", "Maya and Sam are", "Maya, Sam and 3 others are".
    static func listed(_ names: [String]) -> String {
        let shown = names.count > 3 ? Array(names.prefix(2)) + [String(localized: "\(names.count - 2) others")] : names
        return names.count == 1 ? String(localized: "\(shown.formatted()) is") : String(localized: "\(shown.formatted()) are")
    }

    static var weekStart: Date { Calendar.current.dateInterval(of: .weekOfYear, for: Date())?.start ?? Date() }

    static var seasonStart: Date {
        let term = SeasonSummary.Term(containing: Date())
        return Calendar.current.date(from: DateComponents(year: term.year, month: term.isFall ? 7 : 1, day: 1)) ?? .distantPast
    }

    static var seasonTitle: String { SeasonSummary.Term(containing: Date()).title }

    /// A server that ignores `since` sends everything ever recorded; don't call that a week.
    private static func isOneWeek(_ stats: TeamStats) -> Bool {
        stats.players.allSatisfy { ($0.minutesPlayed ?? 0) < 14 * 60 && $0.matchesPlayed <= 10 }
    }
}

/// What the team looked like last time, for when there's no signal.
struct TeamCache: Codable {
    let season: TeamStats
    let lastMatch: TeamMatchMinutes?

    private static func url(_ code: String) -> URL {
        AppGroup.containerURL.appendingPathComponent("team-\(code).json")
    }

    static func load(_ code: String) -> TeamCache? {
        (try? Data(contentsOf: url(code))).flatMap { try? JSONDecoder().decode(TeamCache.self, from: $0) }
    }

    func save(_ code: String) {
        try? JSONEncoder().encode(self).write(to: Self.url(code), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    static func remove(_ code: String) {
        try? FileManager.default.removeItem(at: url(code))
    }
}

// MARK: - Settings

extension SettingsStore {
    func team(_ code: String) -> TeamMembership? { teamMemberships.first { $0.code == code } }

    func updateTeam(_ code: String, _ change: (inout TeamMembership) -> Void) {
        var memberships = teamMemberships
        guard let index = memberships.firstIndex(where: { $0.code == code }) else { return }
        change(&memberships[index])
        teamMemberships = memberships
    }

    /// What this player calls the team, else what the server calls it. Never the code: a code isn't a name.
    func teamName(_ code: String, sharedName: String?) -> String? {
        [team(code)?.name, sharedName].compactMap { $0 }.first { !$0.isEmpty }
    }

    func invite(_ code: String, sharedName: String?) -> TeamInvite {
        TeamInvite(code: code, name: teamName(code, sharedName: sharedName), captain: team(code)?.captainName,
                   kit: KitColors.isChosen ? KitColors.current.id : nil)
    }

    func isMe(_ name: String) -> Bool {
        let mine = playerName.trimmingCharacters(in: .whitespaces)
        return !mine.isEmpty && name.localizedCaseInsensitiveCompare(mine) == .orderedSame
    }

    func isCaptain(_ name: String, of code: String) -> Bool {
        team(code)?.captainName.map { name.localizedCaseInsensitiveCompare($0) == .orderedSame } ?? false
    }

    /// Adds a team and shows it. New matches go to the first team joined until the player says otherwise.
    /// A team that is still `pending` gets nothing shared with it, and isn't offered new matches.
    /// `startedHere` is recorded when the player makes the team, so later decisions don't rest on a
    /// captain's name that an invite link can set.
    func enterTeam(_ invite: TeamInvite, status: MembershipStatus = .active, startedHere: Bool = false) {
        var memberships = teamMemberships
        let isFirst = !memberships.contains { !$0.isPending }
        if let index = memberships.firstIndex(where: { $0.code == invite.code }) {
            memberships[index].name = invite.name ?? memberships[index].name
            memberships[index].captainName = invite.captain ?? memberships[index].captainName
            memberships[index].status = status
            if startedHere { memberships[index].startedHere = true }
        } else {
            memberships.append(TeamMembership(code: invite.code, name: invite.name, captainName: invite.captain, joinedAt: Date(),
                                              status: status, startedHere: startedHere))
        }
        teamMemberships = memberships
        ServerDataDeletion.endAwaitingTeamUse(in: AppGroup.defaults)
        TeamService.joinPlan.joinedAgain(invite.code)
        if isFirst, status == .active { teamCode = invite.code }
        leftTeams.removeAll { $0 == invite.code }
        viewedTeam = invite.code
    }

    /// The server knows the team by its own `team_code`, which may not be the case or the join code it was
    /// joined with. Everything held under `code` moves to it. Answers the code the team is now held under.
    @discardableResult
    func useServersCode(_ serverCode: String, for code: String) -> String {
        guard serverCode != code, !teamMemberships.contains(where: { $0.code == serverCode }) else { return code }
        let outcome = TeamCodeMigration.apply(TeamCreated(code: serverCode, name: nil), replacing: code, memberships: teamMemberships,
                                              teamCode: teamCode, viewedTeam: viewedTeam)
        teamMemberships = outcome.memberships
        teamCode = outcome.teamCode
        viewedTeam = outcome.viewedTeam
        confirmedTeams = confirmedTeams.map { $0 == code ? serverCode : $0 }
        leftTeams.removeAll { $0 == serverCode }
        NotificationCenter.default.post(name: .teamCodeMigrated, object: nil, userInfo: ["oldCode": code, "newCode": serverCode])
        return serverCode
    }

    /// The captain has let this player in: the team shows, and matches from now on can go to it.
    func letIn(_ code: String) {
        guard team(code)?.isPending == true else { return }
        updateTeam(code) {
            $0.status = .active
            $0.joinedAt = Date()
        }
        if teamCode.isEmpty { teamCode = code }
        if !confirmedTeams.contains(code) { confirmedTeams.append(code) }
        AnalyticsCenter.shared.record(.memberJoined)
    }

    /// The server turned out to want the captain's say-so: nothing is shared until they give it.
    func waitForCaptain(_ code: String) {
        updateTeam(code) { $0.status = .pending }
        confirmedTeams.removeAll { $0 == code }
        if teamCode == code { teamCode = teamMemberships.first { !$0.isPending && $0.code != code }?.code ?? "" }
    }

    /// The captain said no, or the team is gone: forget the request, and say why once.
    func turnedAway(_ code: String, because notice: String) {
        let name = teamName(code, sharedName: nil)
        teamMemberships = teamMemberships.filter { $0.code != code }
        confirmedTeams.removeAll { $0 == code }
        TeamCache.remove(code)
        joinNotice = name.map { "\($0): \(notice)" } ?? notice
    }

    /// The teams this player captains follow their new name.
    func rename(player newName: String) {
        for membership in teamMemberships where membership.captainName == playerName && !newName.isEmpty {
            updateTeam(membership.code) { $0.captainName = newName }
        }
        playerName = newName
    }
}

extension AppEnvironment {
    /// Off the team here at once, and on the server as soon as it can be told.
    func leaveTeam(_ code: String) {
        settings.teamMemberships = settings.teamMemberships.filter { $0.code != code }
        settings.confirmedTeams.removeAll { $0 == code }
        settings.leftTeams.append(code)
        uploads.discardUploads(teamCode: code)
        TeamCache.remove(code)
        TeamPlan.remove(code)
        FormationBoard.remove(code)
        settingsChanged()
        Task { await TeamService.tellServerAboutTeams() }
    }

    func joinTeam(_ invite: TeamInvite, as playerName: String, status: MembershipStatus = .active, startedHere: Bool = false) {
        settings.rename(player: playerName)
        settings.enterTeam(invite, status: status, startedHere: startedHere)
        settingsChanged()
        Task { await TeamService.tellServerAboutTeams() }
    }
}

extension TeamStats.Player {
    /// Identifies a row: two players can share a name, so the server's id wins.
    var rowID: String { memberID ?? "name|\(name)" }
}
