// TeamRosterViews.swift
// MatchTracker

import SwiftUI
import MatchTrackerKit

// MARK: - Metric

enum TeamMetric: String, CaseIterable, Identifiable {
    case distance, minutes, goals, assists, sprints

    var id: String { rawValue }

    var title: String {
        switch self {
        case .distance: return String(localized: "Distance")
        case .minutes: return String(localized: "Minutes")
        case .goals: return String(localized: "Goals")
        case .assists: return String(localized: "Assists")
        case .sprints: return String(localized: "Sprints")
        }
    }

    /// Nil when nobody measured it, which is not the same as zero.
    func value(_ player: TeamStats.Player) -> Double? {
        switch self {
        case .distance: return player.totalDistanceMeters > 0 ? player.totalDistanceMeters : nil
        case .minutes: return player.minutesPlayed
        case .goals: return Double(player.goals)
        case .assists: return Double(player.assists)
        case .sprints: return player.sprints.map(Double.init)
        }
    }

    func text(_ value: Double) -> String {
        switch self {
        case .distance: return UnitSystem.current.distance(value).text
        case .minutes: return String(localized: "\(Int(value.rounded())) min")
        case .goals, .assists, .sprints: return "\(Int(value.rounded()))"
        }
    }

    func spoken(_ value: Double) -> String {
        switch self {
        case .distance: return UnitSystem.current.distance(value).spoken
        case .minutes: return String(localized: "\(Int(value.rounded())) minutes")
        case .goals, .assists, .sprints:
            let count = Int(value.rounded())
            return count == 1 ? "1 \(rawValue.dropLast())" : "\(count) \(rawValue)"
        }
    }

    struct Standing: Identifiable {
        let name: String
        let rank: Int
        let value: Double
        /// What the server calls this player, so blocking and reporting reach them and nobody who shares their name.
        var memberID: String?
        var id: String { memberID ?? "name|\(name)" }
    }

    /// Best first, ties sharing a rank. Players with nothing to rank are left out.
    func standings(_ players: [TeamStats.Player]) -> [Standing] {
        let entries: [(name: String, memberID: String?, value: Double)] = players.compactMap { player in
            guard let value = value(player), value > 0 else { return nil }
            return (player.name, player.memberID, value)
        }
        let ranked = entries.sorted { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value > rhs.value }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        return ranked.map { name, memberID, value in
            Standing(name: name, rank: 1 + ranked.filter { $0.value > value }.count, value: value, memberID: memberID)
        }
    }
}

// MARK: - Leaderboard

/// The leaderboard as list sections, including its loading, empty and failed states.
struct TeamLeaderboardSections: View {
    let team: TeamModel
    let code: String
    let showsSquadLink: Bool

    @EnvironmentObject private var settings: SettingsStore
    @AppStorage("teamLeaderboardMetric") private var metric: TeamMetric = .distance

    private static let homeLimit = 5

    var body: some View {
        switch team.phase {
        case .loading:
            Section {
                ForEach(0..<5, id: \.self) { index in
                    LeaderboardRow(standing: .init(name: "Player Name", rank: index + 1, value: 10_000), best: 12_000,
                                   metric: .distance, isMe: false)
                }
                .redacted(reason: .placeholder)
                .accessibilityHidden(true)
            }
        case .failed(let message):
            Section {
                ContentUnavailableView {
                    Label("Couldn't load your team", systemImage: "wifi.slash")
                } description: {
                    Text(message)
                } actions: {
                    Button("Try Again") { Task { await team.load(code: code) } }
                        .buttonStyle(.prominentAction)
                }
            }
        case .turnedAway(let message):
            Section {
                ContentUnavailableView {
                    Label("You can't see this team", systemImage: "person.slash")
                } description: {
                    Text("\(message) Ask for a new invite, or leave it in Manage Team. The code here is \(code).")
                } actions: {
                    Button("Try Again") { Task { await TeamService.tryJoinAgain(code); await team.load(code: code) } }
                        .buttonStyle(.prominentAction)
                }
            }
        case .loaded where team.season?.players.isEmpty ?? true:
            Section {
                ContentUnavailableView {
                    Label("No matches yet", systemImage: "figure.soccer")
                } description: {
                    Text("Anyone who joins sees the team right away, with or without a watch. Players appear after their first match. Your team code is \(code).")
                } actions: {
                    inviteButton
                }
            }
        case .loaded:
            leaderboard
            if let players = team.season?.players, players.allSatisfy({ settings.isMe($0.name) }) {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Just you so far").font(.headline)
                        Text("Teammates appear after their first match.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        inviteButton
                    }
                }
            }
        }
    }

    private var inviteButton: some View {
        ShareLink(item: settings.invite(code, sharedName: team.season?.teamName).message) {
            Text("Invite Teammates")
        }
        .buttonStyle(.prominentAction)
    }

    @ViewBuilder private var leaderboard: some View {
        let isThisWeek = !(team.week?.players.isEmpty ?? true)
        let players = (isThisWeek ? team.week : team.season)?.players ?? []
        let standings = metric.standings(players)
        Section {
            header(isThisWeek ? String(localized: "This week") : TeamModel.seasonTitle,
                   note: !isThisWeek && team.week != nil ? String(localized: "Nobody has played yet this week.") : nil)
                .listRowSeparator(.hidden, edges: .bottom)
            ForEach(visible(standings)) { standing in
                LeaderboardRow(standing: standing, best: standings.first?.value ?? 0, metric: metric,
                               isMe: settings.isMe(standing.name))
                    .teamSafety(teamCode: code, name: standing.name, memberID: standing.memberID)
            }
            if standings.isEmpty {
                Text("No \(metric.title.lowercased()) recorded yet.")
                    .foregroundStyle(.secondary)
            }
            if showsSquadLink {
                NavigationLink(value: TeamDestination.squad) {
                    LabeledContent("Whole squad", value: "\(team.season?.players.count ?? players.count)")
                }
            }
        }
    }

    private func header(_ title: String, note: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    Text(title).font(.name(.title3))
                    Spacer()
                    metricPicker
                }
                VStack(alignment: .leading) {
                    Text(title).font(.name(.title3))
                    // A menu picker insets its label; line it up with the rest.
                    metricPicker.padding(.leading, -12)
                }
            }
            if let note {
                Text(note).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var metricPicker: some View {
        Picker("Ranked by", selection: $metric) {
            ForEach(TeamMetric.allCases) { Text($0.title).tag($0) }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .fixedSize()
    }

    /// The top five, and you if you're further down.
    private func visible(_ standings: [TeamMetric.Standing]) -> [TeamMetric.Standing] {
        guard showsSquadLink, standings.count > Self.homeLimit else { return standings }
        let top = standings.prefix(Self.homeLimit)
        guard let mine = standings.first(where: { settings.isMe($0.name) }), !top.contains(where: { $0.id == mine.id }) else {
            return Array(top)
        }
        return top + [mine]
    }
}

struct LeaderboardRow: View {
    let standing: TeamMetric.Standing
    let best: Double
    let metric: TeamMetric
    let isMe: Bool

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @Environment(\.colorScheme) private var colorScheme

    private var isLeader: Bool { standing.rank == 1 }

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
        VStack(alignment: .leading, spacing: 8) {
            layout {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text("\(standing.rank)")
                        .font(.body.monospacedDigit())
                        .opacity(0.7)
                        .frame(minWidth: 22, alignment: .leading)
                    TeamPlayerName(name: standing.name, isMe: isMe)
                        .font(isLeader ? .name(.title3) : .body)
                }
                if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 8) }
                if isLeader {
                    leaderFigure.fixedSize()
                } else {
                    Text(metric.text(standing.value))
                        .font(.figure(.title3))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                }
            }
            // The leader is the length everyone else is measured against.
            if !isLeader {
                ProgressView(value: best > 0 ? standing.value / best : 0)
                    .tint(isMe ? Theme.turf : Color(.systemGray2))
            }
        }
        .foregroundStyle(isLeader ? Theme.ivory : .primary)
        .padding(.bottom, isLeader ? 12 : 0)
        .environment(\.colorScheme, isLeader ? .dark : colorScheme)
        .padding(.vertical, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(isMe ? String(localized: "\(standing.rank). \(standing.name), you") : String(localized: "\(standing.rank). \(standing.name)"))
        .accessibilityValue(metric.spoken(standing.value))
        .listRowBackground(Group { if isLeader { Cloth(cornerRadius: 0) } else { Theme.surface } })
    }

    /// The unit stays small and whole beside the cut number.
    private var leaderFigure: some View {
        let parts = metric.text(standing.value).split(separator: " ", maxSplits: 1)
        return HStack(alignment: .firstTextBaseline, spacing: 3) {
            KitNumber(String(parts.first ?? ""), size: 50)
            if parts.count > 1 { Text(parts[1]).font(.subheadline.weight(.semibold)).opacity(0.8) }
        }
    }
}

/// A player's name, marked in words as well as green when it's you.
struct TeamPlayerName: View {
    let name: String
    var isMe: Bool?

    @EnvironmentObject private var settings: SettingsStore

    var body: some View {
        if isMe ?? settings.isMe(name) {
            Text("\(name) \(Text("You").foregroundStyle(Theme.turf))")
        } else {
            Text(name)
        }
    }
}

// MARK: - Last match

/// Who was in the newest match anyone shared, and for how long. Draws nothing when there isn't one.
struct TeamLastMatchSection: View {
    let match: TeamMatchMinutes?
    let isLeastFirst: Bool
    let team: TeamModel
    let code: String

    @State private var isShowingAll = false

    private static let limit = 6

    var body: some View {
        if let match, !match.minutesByPlayer.isEmpty {
            let rows = match.minutesByPlayer.sorted { lhs, rhs in
                if lhs.value == rhs.value { return lhs.key < rhs.key }
                return (lhs.value < rhs.value) == isLeastFirst
            }
            let goals = match.goalsByPlayer
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Last match").font(.name(.title3))
                    Text("\(match.kickoff.formatted(.dateTime.weekday(.wide).month().day())), \(String(localized: "\(rows.count) players"))")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .listRowSeparator(.hidden, edges: .bottom)
                ForEach(isShowingAll ? rows : Array(rows.prefix(Self.limit)), id: \.key) { name, minutes in
                    LabeledContent {
                        Text("\(Int(minutes.rounded())) min")
                            .monospacedDigit()
                            .accessibilityLabel("\(Int(minutes.rounded())) minutes")
                    } label: {
                        TeamPlayerName(name: name)
                        if let scored = goals[name] {
                            Text(scored == 1 ? "1 goal" : "\(scored) goals")
                        }
                    }
                    .teamSafety(teamCode: code, name: name, memberID: team.memberID(forName: name))
                }
                if rows.count > Self.limit, !isShowingAll {
                    Button("Show All \(rows.count)") { withAnimation { isShowingAll = true } }
                }
            } footer: {
                Text("Counted from each player's watch. Anyone without one isn't listed, but sees this too.")
            }
        }
    }
}

// MARK: - Squad

struct TeamSquadView: View {
    let team: TeamModel
    let code: String

    @EnvironmentObject private var settings: SettingsStore

    var body: some View {
        List {
            Group {
                Section {
                    ForEach(players, id: \.name) { player in
                        NavigationLink(value: TeamDestination.player(player.name)) {
                            VStack(alignment: .leading, spacing: 2) {
                                TeamPlayerName(name: player.name)
                                Text(summary(player))
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .teamSafety(teamCode: code, name: player.name, memberID: player.memberID)
                    }
                    if let captain = settings.team(code)?.captainName, !players.contains(where: { settings.isCaptain($0.name, of: code) }),
                       !TeamSafetyStore.shared.isBlocked(name: captain, memberID: nil, teamCode: code) {
                        VStack(alignment: .leading, spacing: 2) {
                            TeamPlayerName(name: captain)
                            Text("Captain, no matches yet").font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text(TeamModel.seasonTitle)
                } footer: {
                    Text("Players appear after sharing a match this season. Teammates without a watch can see the team but aren't listed yet.")
                }
                TeamBlockedSection(teamCode: code)
            }
            .listRowBackground(Theme.surface)
        }
        .canvasBackground()
        .navigationTitle("Squad")
    }

    private var players: [TeamStats.Player] {
        (team.season?.players ?? []).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func summary(_ player: TeamStats.Player) -> String {
        let played = String(localized: "\(player.matchesPlayed) matches")
        let matches = settings.isCaptain(player.name, of: code) ? String(localized: "Captain, \(played)") : played
        guard let minutes = player.minutesPlayed else { return matches }
        return String(localized: "\(matches), \(Int(minutes.rounded())) minutes")
    }
}

struct TeamPlayerView: View {
    let name: String
    let team: TeamModel
    let code: String

    @EnvironmentObject private var settings: SettingsStore

    var body: some View {
        List {
            Group {
                if let blocked = TeamSafetyStore.shared.blockList.entry(name: name, memberID: team.memberID(forName: name), teamCode: code) {
                    Section {
                        Text("You've blocked \(name). Unblocking lifts the block on every team.")
                        Button("Unblock") { TeamSafetyStore.shared.unblock(blocked) }
                    }
                }
                if settings.isCaptain(name, of: code) {
                    Section { Text("Captain") }
                }
                if let player = team.week?.players.first(where: { $0.name == name }) {
                    Section("This week") { rows(player) }
                }
                if let player = team.season?.players.first(where: { $0.name == name }) {
                    Section(TeamModel.seasonTitle) { rows(player) }
                }
            }
            .listRowBackground(Theme.surface)
        }
        .readableFormWidth()
        .canvasBackground()
        .navigationTitle(settings.isMe(name) ? String(localized: "\(name) (You)") : name)
    }

    @ViewBuilder
    private func rows(_ player: TeamStats.Player) -> some View {
        LabeledContent("Matches", value: "\(player.matchesPlayed)")
        ForEach(TeamMetric.allCases) { metric in
            LabeledContent(metric.title) {
                Text(metric.value(player).map(metric.text) ?? "—")
                    .monospacedDigit()
                    .accessibilityLabel(metric.value(player).map(metric.spoken) ?? String(localized: "Not recorded"))
            }
        }
    }
}

// MARK: - Initials

enum RosterAvatar {
    static func initials(from name: String) -> String {
        let parts = name.split { $0 == " " || $0 == "." }
        if parts.count >= 2 { return "\(parts[0].prefix(1))\(parts[parts.count - 1].prefix(1))".uppercased() }
        return parts.first.map { String($0.prefix(2)).uppercased() } ?? "?"
    }

    /// "Maya", or "M. B." as it stands when that's all there is.
    static func shortName(_ name: String) -> String {
        name.contains(".") ? name : String(name.split(separator: " ").first ?? "?")
    }
}
