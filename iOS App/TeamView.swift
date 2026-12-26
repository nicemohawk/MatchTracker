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
    @State private var columnVisibility = NavigationSplitViewVisibility.automatic
    /// What's open on top of the sidebar's selection.
    @State private var detailPath: [TeamDestination] = []
    @State private var sheet: TeamSheet?
    @State private var reportDraft: ReportDraft?

    enum TeamSheet: String, Identifiable {
        case join, create, manage, newPhone
        var id: String { rawValue }
    }

    var body: some View {
        Group {
            if code.isEmpty {
                NavigationStack {
                    noTeam
                        .scrollsWhenTall()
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
        .showsTeamPaywall(teamCode: code)
        // Turning a large iPhone, or resizing on iPad, swaps the layout: stay on the same page.
        .onChange(of: horizontalSizeClass) { _, width in
            if width == .regular {
                selection = path.first ?? .leaderboard
                detailPath = Array(path.dropFirst())
            } else {
                path = [selection].compactMap { $0 == .leaderboard ? nil : $0 } + detailPath
            }
        }
        .onAppear { uploads.refreshDeletionState() }
        // The badge can learn of a request, or its end, from Manage Team or a slow answer: the notice on screen follows.
        .onChange(of: approvals.captainRecoveries) { if !isPending { Task { await team.refreshRoster() } } }
        .task(id: LoadKey(code: code, isPending: isPending)) {
            team.onRoster = { [approvals] in approvals.noteRoster($0, code: $1) }
            // A team that hasn't let this player in shows nothing, so there's nothing to read from it.
            guard !isPending else { return await TeamService.refreshWaitingTeams() }
            async let coverage = entitlements.refreshTeamCoverage(teamCode: code)
            await team.load(code: code)
            await approvals.refresh(learningCaptaincy: true)
            _ = await coverage
        }
        .task(id: LiveWatch(code: code, isActive: scenePhase == .active, isPending: isPending)) {
            while scenePhase == .active, !Task.isCancelled {
                if !isPending { await entitlements.refreshTeamCoverageIfOver(teamCode: code) }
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
            detailPath = []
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
            case .manage:
                TeamManageSheet(sharedName: team.season?.teamName, handedOver: { teamCode, memberID in
                    team.handedOver(to: memberID)
                    approvals.stoppedCaptaining(teamCode)
                }, objectedToCaptainRecovery: { team.objectedToCaptainRecovery(memberID: $0) }, refreshTeam: {
                    await team.load(code: code)
                    await approvals.refresh(learningCaptaincy: true)
                })
            case .newPhone: NewPhoneHelpView(teamCode: code, canMakeCaptain: team.canHandOver)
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
    private var captainRecoveryNotice: CaptainRecoveryNotice? {
        team.captainRecoveryNotice(teamName: settings.teamName(code, sharedName: team.season?.teamName))
    }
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
                RemovedPlayerChoiceSection()
                TeamNotFoundSection(teamCode: code)
                TeamRejoinSection(teamCode: code)
                TeamListedTwiceSection(teamCode: code)
                TeamHeldMatchesSection(teamCode: code)
                CaptainRecoveryElsewhereSection(viewedTeam: code)
                CaptainRecoveryNoticeSection(notice: captainRecoveryNotice, teamCode: code, onObjected: { team.objectedToCaptainRecovery(memberID: $0) },
                                             onRefresh: { await team.refreshRoster() })
                    .id(code)
                JoinRequestsSection(teamCode: code, onAccepted: { Task { await team.load(code: code) } }, onDeclined: { Task { await team.refreshRoster() } })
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
        NavigationSplitView(columnVisibility: $columnVisibility) {
            List(selection: Binding(get: { selection }, set: { selection = $0; detailPath = [] })) {
                RemovedPlayerChoiceSection()
                TeamNotFoundSection(teamCode: code)
                TeamRejoinSection(teamCode: code)
                TeamListedTwiceSection(teamCode: code)
                TeamHeldMatchesSection(teamCode: code)
                CaptainRecoveryElsewhereSection(viewedTeam: code)
                CaptainRecoveryNoticeSection(notice: captainRecoveryNotice, teamCode: code, onObjected: { team.objectedToCaptainRecovery(memberID: $0) },
                                             onRefresh: { await team.refreshRoster() })
                    .id(code)
                JoinRequestsSection(teamCode: code, onAccepted: { Task { await team.load(code: code) } }, onDeclined: { Task { await team.refreshRoster() } })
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
            NavigationStack(path: $detailPath) {
                destination(selection ?? .leaderboard)
                    .navigationDestination(for: TeamDestination.self, destination: destination)
            }
            .id(selection)
        }
        .navigationSplitViewStyle(.balanced)
        // The question where new matches go is in the sidebar, so a hidden one opens for it.
        .onChange(of: settings.isAskingForATeam, initial: true) { _, isAsking in
            if isAsking { columnVisibility = .all }
        }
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
                        ForEach(settings.teamMemberships) { Text($0.title).tag($0.code) }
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
                Button("Getting a New Phone?", systemImage: "iphone.gen3") { sheet = .newPhone }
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
    /// The server's roster, which alone says who the captain is.
    private var roster: TeamInfo?
    private let safety = TeamSafetyStore.shared
    /// Set when a refresh failed but there's something older to show.
    private(set) var refreshProblem: String?
    @ObservationIgnored private var code = ""

    private static let lastMatchHours = 4 * 7 * 24

    /// The id the server gave this teammate, when it has said.
    func memberID(forName name: String) -> String? { directory.memberID(forName: name) }

    /// Whether the server's roster names this teammate captain.
    func isCaptain(memberID: String?) -> Bool { roster?.isCaptain(memberID: memberID) ?? false }

    /// This player has just made `memberID` captain: the roster says so before it is read again.
    func handedOver(to memberID: String) {
        roster = roster.map { MakeCaptain.afterHandingOver($0, to: memberID) }
    }

    /// Told each roster that is read, so the badge agrees with the notice.
    @ObservationIgnored var onRoster: ((TeamInfo, String) -> Void)?

    /// A new phone asking to take over as captain, as the team's answer has it. Only the captain's answer does.
    func captainRecoveryNotice(teamName: String?) -> CaptainRecoveryNotice? {
        CaptainRecoveryNotice(team: roster, teamName: teamName)
    }

    /// This player has just objected: the roster says so before it is read again, and a failed read doesn't undo it.
    func objectedToCaptainRecovery(memberID: String) {
        roster = roster.map { CaptainRecoveryObjection.applied(to: $0, memberID: memberID) }
    }

    /// Reads the roster again, without the rest of the team.
    func refreshRoster() async {
        let readCode = code
        if let info = try? await TeamService.teamInfo(code: readCode), readCode == code {
            roster = info
            onRoster?(info, readCode)
        }
    }

    /// Whether the server's roster names members by id, so a captain can hand the team over.
    var canHandOver: Bool { MakeCaptain.isAvailable(on: roster) }

    func load(code newCode: String) async {
        guard !newCode.isEmpty else { return }
        if newCode != code {
            code = newCode
            let saved = TeamCache.load(newCode)
            if let saved {
                TeamService.noteMatches?({
                    $0.note(saved.season, for: newCode)
                    $0.note(saved.lastMatch, for: newCode)
                })
            }
            storedSeason = saved?.season
            storedLastMatch = saved?.lastMatch
            storedWeek = nil
            storedPlaying = []
            roster = nil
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
        // Read with the stats, not after them: a roster that can't be read doesn't lose the stats, and the other way round.
        // A captain is told about a new phone even when the stats can't be read (Team features off, no signal for them).
        async let rosterRead = try? TeamService.teamInfo(code: newCode)
        async let seasonStats = TeamService.stats(code: newCode, since: Self.seasonStart)
        async let weekStats = TeamService.stats(code: newCode, since: Self.weekStart)
        if let info = await rosterRead, newCode == code {
            roster = info
            onRoster?(info, newCode)
            await safety.noteMembers(info.members.map(\.memberID), teamCode: newCode)
        }
        do {
            let (newSeason, newWeek) = try await (seasonStats, weekStats)
            guard newCode == code else { return }
            await safety.noteMembers((newSeason.players + newWeek.players).compactMap(\.memberID), teamCode: newCode)
            guard newCode == code else { return }
            storedSeason = newSeason
            storedWeek = Self.isOneWeek(newWeek) ? newWeek : nil
            remember(newSeason.players + newWeek.players)
            refreshProblem = nil
            phase = .loaded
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
                SettingsStore.shared.changeConfirmedTeams { $0.removeAll { $0 == newCode } }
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
        guard phase == .loaded, let players = try? await TeamService.livePlayers(code: asked) ?? [], asked == code else { return }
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

    /// What players are told about the team: its join code, never its key.
    func inviteCode(_ code: String) -> String { team(code)?.codeToShare ?? code }

    func invite(_ code: String, sharedName: String?) -> TeamInvite {
        TeamInvite(code: inviteCode(code), name: teamName(code, sharedName: sharedName), captain: team(code)?.captainName,
                   kit: KitColors.isChosen ? KitColors.current.id : nil)
    }

    func isMe(_ name: String) -> Bool {
        let mine = playerName.trimmingCharacters(in: .whitespaces)
        return !mine.isEmpty && name.localizedCaseInsensitiveCompare(mine) == .orderedSame
    }

    /// Adds a team and shows it. New matches go to the first team joined until the player says otherwise.
    /// A team that is still `pending` gets nothing shared with it, and isn't offered new matches.
    /// `startedHere` is recorded when the player makes the team, so later decisions don't rest on a
    /// captain's name that an invite link can set.
    /// The invite names the team by its join code; `teamCode` is the key the server gave it, when it has.
    func enterTeam(_ invite: TeamInvite, teamCode key: String? = nil, status: MembershipStatus = .active, startedHere: Bool = false) {
        var memberships = teamMemberships
        let isFirst = !memberships.contains { !$0.isPending }
        let key = key ?? TeamMembership.matching(invite.code, in: memberships)?.code ?? invite.code
        if let index = memberships.firstIndex(where: { $0.code == key }) {
            memberships[index].joinCode = invite.code
            memberships[index].name = invite.name ?? memberships[index].name
            memberships[index].captainName = invite.captain ?? memberships[index].captainName
            memberships[index].status = status
            if startedHere { memberships[index].startedHere = true }
        } else {
            memberships.append(TeamMembership(code: key, joinCode: invite.code, name: invite.name, captainName: invite.captain, joinedAt: Date(),
                                              status: status, startedHere: startedHere))
        }
        teamMemberships = memberships
        endedTeams.removeAll { $0 == key || $0 == invite.code }
        ServerDataDeletion.endAwaitingTeamUse(in: AppGroup.defaults)
        TeamService.joinPlan.joinedAgain(key)
        // Joining a team is a choice when the question left by a removal is open: that team is chosen. A request that is
        // still pending answers nothing.
        let joined = RemovedPlayerChoice.afterJoining(key, isActive: status == .active, isFirstTeam: isFirst, chosen: teamCode,
                                                      chosenBeforeWaiting: chosenBeforeWaiting, open: openTeamChoice)
        if joined.chosen != teamCode { teamCode = joined.chosen }
        chosenBeforeWaiting = joined.chosenBeforeWaiting
        if joined.open != openTeamChoice { openTeamChoice = joined.open }
        leftTeams.removeAll { $0 == key || $0 == invite.code }
        teamsLeftInEarlierBuild.removeAll { $0 == key || $0 == invite.code }
        viewedTeam = key
    }

    /// The server knows the team by its own `team_code`, which may not be the case or the join code it was
    /// joined with. Everything held under `code` moves to it. Answers the code the team is now held under.
    @discardableResult
    func useServersCode(_ serverCode: String, joinCode: String? = nil, for code: String) -> String {
        guard serverCode != code else {
            if let joinCode, team(code)?.joinCode != joinCode { updateTeam(code) { $0.joinCode = joinCode } }
            return code
        }
        // A team already held under the server's code is merged with this one, not left aside.
        let outcome = TeamCodeMigration.apply(TeamCreated(code: serverCode, name: nil, teamCode: serverCode,
                                                          joinCode: joinCode ?? team(code)?.joinCode ?? code),
                                              replacing: code, memberships: teamMemberships, teamCode: teamCode, viewedTeam: viewedTeam)
        // The alias first: a reader that looks the team up in between still finds it.
        apply(outcome)
        changeTeamRejoin { $0.rename(code, to: serverCode) }
        changeConfirmedTeams { codes in
            let renamed = codes.map { $0 == code ? serverCode : $0 }
            codes = renamed.enumerated().filter { renamed.firstIndex(of: $0.element) == $0.offset }.map(\.element)
        }
        leftTeams.removeAll { $0 == serverCode }
        NotificationCenter.default.post(name: .teamCodeMigrated, object: nil, userInfo: ["oldCode": code, "newCode": serverCode])
        return serverCode
    }

    /// The captain has let this player in: the team shows, and matches from now on can go to it.
    func letIn(_ code: String) {
        guard team(code)?.isPending == true else { return }
        updateTeam(code) {
            $0.status = .active
            $0.startRequest(memberID: nil)
            // Matches played while waiting stay the team's; the date is when the request was made.
            $0.joinedAt = $0.joinedAt ?? Date()
        }
        let letIn = RemovedPlayerChoice.afterLetIn(code, chosen: teamCode, chosenBeforeWaiting: chosenBeforeWaiting, open: openTeamChoice, aliases: teamAliases)
        if letIn.chosen != teamCode { teamCode = letIn.chosen }
        chosenBeforeWaiting = letIn.chosenBeforeWaiting
        if letIn.open != openTeamChoice { openTeamChoice = letIn.open }
        changeConfirmedTeams { if !$0.contains(code) { $0.append(code) } }
        AnalyticsCenter.shared.record(.memberJoined)
    }

    /// The server turned out to want the captain's say-so: nothing is shared until they give it.
    func waitForCaptain(_ code: String) {
        updateTeam(code) { $0.status = .pending }
        changeConfirmedTeams { $0.removeAll { $0 == code } }
        // Not another team the player didn't choose: nobody, and `letIn` puts this one back. If it is declined meanwhile,
        // it is remembered that it was the chosen one.
        let waiting = RemovedPlayerChoice.afterWaiting(for: code, chosen: teamCode, chosenBeforeWaiting: chosenBeforeWaiting, aliases: teamAliases)
        if waiting.chosen != teamCode { teamCode = waiting.chosen }
        chosenBeforeWaiting = waiting.chosenBeforeWaiting
    }

    /// The captain said no, or the team is gone: forget the request, and say why once.
    /// The team ends for this player: the ending is written first, then the membership goes (see `TeamEnding`).
    func end(_ code: String) {
        // Before the membership goes, under every code of the team: every way a team ends comes through here.
        leftTeamNames.remember(teamName(code, sharedName: nil), endingTeam: code, membership: team(code), aliases: teamAliases)
        let ending = TeamEnding.of(code, endedTeams: endedTeams, memberships: teamMemberships, confirmedTeams: confirmedTeams)
        endedTeams = ending.endedTeams
        teamMemberships = ending.memberships
        changeConfirmedTeams { $0.removeAll { $0 == code } }
        changeTeamRejoin { $0.forget(code) }
        // Leaving a team that was waiting ends what was remembered of it: another team let in later is not put in its place.
        chosenBeforeWaiting = RemovedPlayerChoice.afterEnding(code, chosenBeforeWaiting: chosenBeforeWaiting, aliases: teamAliases)
    }

    func turnedAway(_ code: String, because notice: String) {
        let name = teamName(code, sharedName: nil)
        // New matches stop going to this team before it goes, and not to another team the player didn't choose.
        let outcome = RemovedPlayerChoice.afterRemoval(of: code, named: name, chosen: teamCode, chosenBeforeWaiting: chosenBeforeWaiting,
                                                       aliases: teamAliases, otherTeams: teamMemberships.filter { $0.code != code }.count,
                                                       open: openTeamChoice)
        teamCode = outcome.chosen
        chosenBeforeWaiting = outcome.chosenBeforeWaiting
        end(code)
        openTeamChoice = outcome.open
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
        // A team the server never confirmed is left here only: there is nothing to tell it, and its matches stay.
        let neverConfirmed = settings.team(code).map { !$0.isPending && $0.isKnownToServer == false && !settings.confirmedTeams.contains(code) } ?? false
        // Every code the team's matches carry, found before the membership goes.
        let codes = uploads.codes(ofTeam: code)
        settings.end(code)
        joinApprovals.clearCaptainRecovery(code)
        if !neverConfirmed { settings.leftTeams.append(code) }
        uploads.discardUploads(teamCodes: codes)
        TeamCache.remove(code)
        for code in codes {
            TeamPlan.remove(code)
            FormationBoard.remove(code)
        }
        settingsChanged()
        Task { await TeamService.tellServerAboutTeams() }
    }

    /// The player's answer to "Still on this team?". Leaving tells the server; staying puts the team back
    /// and sends again the matches recorded for it.
    func answer(_ question: StillOnTeamQuestion, stay: Bool) {
        let state = LeaveState(leftTeams: settings.leftTeams, fromEarlierBuild: settings.teamsLeftInEarlierBuild)
            .answering(question, stay: stay)
        settings.leftTeams = state.leftTeams
        settings.teamsLeftInEarlierBuild = state.fromEarlierBuild
        settings.stillOnTeamQuestions.removeAll { $0.id == question.id }
        guard stay else {
            Task { await TeamService.tellServerAboutTeams() }
            return
        }
        let row = question.row
        let existing = settings.team(row.teamCode) ?? settings.team(question.leftAs)
        var restored = StillOnTeam.membership(from: row, existing: existing)
        restored.code = row.teamCode
        var memberships = settings.teamMemberships.filter { $0.code != row.teamCode && $0.code != question.leftAs }
        memberships.append(restored)
        settings.teamMemberships = memberships
        settings.changeConfirmedTeams { if !$0.contains(row.teamCode) { $0.append(row.teamCode) } }
        if question.leftAs.caseInsensitiveCompare(row.teamCode) != .orderedSame { settings.teamAliases[question.leftAs] = row.teamCode }
        // Left alone when there's already a team that new matches go to: the existing choice decides between two.
        if RemovedPlayerChoice.mayChooseForThePlayer(chosen: settings.teamCode, open: settings.openTeamChoice, chosenBeforeWaiting: settings.chosenBeforeWaiting) { settings.teamCode = row.teamCode }
        if settings.viewedTeam.isEmpty { settings.viewedTeam = row.teamCode }
        uploads.requeueMatches(team: row, leftAs: question.leftAs)
        settingsChanged()
    }

    func joinTeam(_ invite: TeamInvite, teamCode: String? = nil, as playerName: String, status: MembershipStatus = .active, startedHere: Bool = false) {
        settings.rename(player: playerName)
        settings.enterTeam(invite, teamCode: teamCode, status: status, startedHere: startedHere)
        settingsChanged()
        Task { await TeamService.tellServerAboutTeams() }
    }
}

extension TeamStats.Player {
    /// Identifies a row: two players can share a name, so the server's id wins.
    var rowID: String { memberID ?? "name|\(name)" }
}

extension TeamMembership {
    /// What the player calls the team or, until it has a name, the code they share. Never the team's key.
    var title: String {
        if let name, !name.isEmpty { return name }
        return String(localized: "Team \(codeToShare)")
    }
}
