// FormationView.swift
// MatchTracker

import SwiftUI
import MatchTrackerKit

/// Where everyone plays: a portrait pitch, attacking up, that anyone can rearrange by dragging.
struct FormationView: View {
    let teamCode: String

    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var matches: MatchStore
    @Environment(EntitlementStore.self) private var entitlements
    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverOn
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var board: FormationBoard
    @State private var selected: String?
    @State private var chosenStyle: Style?
    @State private var isAddingName = false
    @State private var newName = ""

    private enum Style: String, CaseIterable { case pitch = "Pitch", list = "List" }

    init(teamCode: String) {
        self.teamCode = teamCode
        _board = State(initialValue: FormationBoard(teamCode: teamCode))
    }

    /// Dragging needs sight and space; the list has everything either way.
    private var style: Style {
        chosenStyle ?? (isVoiceOverOn || dynamicTypeSize.isAccessibilitySize ? .list : .pitch)
    }

    private var isLocked: Bool { entitlements.isLocked(.formation, teamCode: teamCode, matches: matches) }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .gated(.formation, teamCode: teamCode,
                   lockedNote: board.isEdited && !board.spots.isEmpty ? "Your formation is saved and comes back with Team." : nil)
            .canvasBackground()
            .navigationTitle("Formation")
            .navigationBarTitleDisplayMode(.inline)
            // Behind the lock nothing may change what's saved.
            .toolbar { if !isLocked { toolbar } }
            .task { await board.load() }
            .onChange(of: isLocked) {
                isAddingName = false
                // What was refused while it was locked is there to ask for now.
                if !isLocked { Task { await board.load() } }
            }
            .sensoryFeedback(.impact(weight: .light), trigger: board.changeCount)
            .alert("Add a Player", isPresented: $isAddingName) {
                TextField("Name", text: $newName)
                    .textInputAutocapitalization(.words)
                Button("Add") { withAnimation(.snappy) { board.add(guest: newName) } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("For someone without Match Tracks. The name isn't sent to your team.")
            }
    }

    @ViewBuilder private var content: some View {
        if !board.spots.isEmpty {
            VStack(spacing: 12) {
                header
                switch style {
                case .pitch:
                    pitch
                    selectionBar
                case .list:
                    list
                }
            }
        } else {
            switch board.phase {
            case .loading:
                ProgressView()
            case .failed(let message):
                ContentUnavailableView {
                    Label("Couldn't load the formation", systemImage: "wifi.slash")
                } description: {
                    Text(message)
                } actions: {
                    Button("Try Again") { Task { await board.load() } }
                        .buttonStyle(.prominentAction)
                    if !board.squad.isEmpty {
                        Button("Set Up by Hand") { board.setUpByHand() }
                            .buttonStyle(.bordered)
                    }
                }
            case .loaded:
                ContentUnavailableView {
                    Label("No formation yet", systemImage: "sportscourt")
                } description: {
                    Text("One appears after five teammates have shared matches. You can set one up yourself now, with anyone's name.")
                } actions: {
                    if board.squad.isEmpty {
                        Button("Add a Player") { askForName() }
                            .buttonStyle(.prominentAction)
                    } else {
                        Button("Set Up by Hand") { board.setUpByHand() }
                            .buttonStyle(.prominentAction)
                    }
                }
            }
        }
    }

    // MARK: Header

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                shapeName
                Spacer()
                stylePicker.frame(width: 160)
            }
            VStack(alignment: .leading) {
                shapeName
                stylePicker
            }
        }
        .padding(.horizontal)
        .padding(.top, 4)
    }

    private var shapeName: some View {
        Text(board.shapeName ?? String(localized: "Your lineup"))
            .font(.system(.largeTitle, weight: .heavy).width(.compressed))
            .monospacedDigit()
            .contentTransition(.numericText())
            .fixedSize()
    }

    private var stylePicker: some View {
        Picker("Show as", selection: Binding(get: { style }, set: { chosenStyle = $0 })) {
            ForEach(Style.allCases, id: \.self) { Text($0.rawValue) }
        }
        .pickerStyle(.segmented)
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            if !board.spots.isEmpty || board.canUndo {
                Button("Undo", systemImage: "arrow.uturn.backward") { withAnimation(.snappy) { board.undo() } }
                    .disabled(!board.canUndo)
            }
            if !board.spots.isEmpty {
                Menu("Add a player", systemImage: "plus") {
                    ForEach(board.bench, id: \.self) { name in
                        Button(name) { withAnimation(.snappy) { board.add(name) } }
                    }
                    Button("Someone Else…") { askForName() }
                }
                .disabled(!board.hasRoom)
                Menu("More", systemImage: "ellipsis") {
                    ShareLink("Share as Text", item: board.shareText)
                    if board.hasSuggestion {
                        Button("Use Positions from Matches", systemImage: "figure.run") {
                            withAnimation(.snappy) { board.useSuggestion() }
                        }
                        .disabled(!board.isEdited)
                    }
                }
            }
        }
    }

    private func askForName() {
        newName = ""
        isAddingName = true
    }

    // MARK: Pitch

    private var pitch: some View {
        GeometryReader { geometry in
            let rect = PortraitPitch.fittedRect(in: geometry.size)
            ZStack {
                PortraitPitch()
                    .contentShape(Rectangle())
                    .onTapGesture { selected = nil }
                ForEach(board.spots) { spot in
                    FormationMarker(spot: spot, isMe: settings.isMe(spot.name), isSelected: selected == spot.name,
                                    diameter: min(52, rect.width * 0.125), rect: rect, board: board) {
                        selected = selected == spot.name ? nil : spot.name
                    }
                }
            }
            .coordinateSpace(.named(FormationMarker.space))
        }
        .padding(.horizontal, 12)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Formation. \(board.spoken)")
    }

    private var selectionBar: some View {
        Group {
            if let spot = board.spots.first(where: { $0.name == selected }) {
                HStack {
                    VStack(alignment: .leading) {
                        TeamPlayerName(name: spot.name).font(.headline)
                        Text(spot.role).font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer()
                    swapMenu(spot.name)
                        .buttonStyle(.bordered)
                }
            } else {
                Text(board.isEdited ? "Not shared until you share it. Drop one player on another to swap."
                     : "From where everyone has played. Drag a player to move them.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
            }
        }
        .frame(minHeight: 52)
        .padding(.horizontal)
        .padding(.bottom, 8)
    }

    private func swapMenu(_ name: String) -> some View {
        Menu("Swap") {
            if !board.bench.isEmpty {
                Section("Bring on") {
                    ForEach(board.bench, id: \.self) { other in
                        Button(other) { swap(name, other) }
                    }
                }
            }
            if board.spots.count > 1 {
                Section("Swap places with") {
                    ForEach(board.spots.map(\.name).filter { $0 != name }, id: \.self) { other in
                        Button(other) { swap(name, other) }
                    }
                }
            }
            Button("Take Off") {
                withAnimation(.snappy) { board.remove(name) }
                selected = nil
            }
        }
        .accessibilityLabel("Swap \(name)")
    }

    private func swap(_ name: String, _ other: String) {
        withAnimation(.snappy) { board.swap(name, with: other) }
        if selected == name && !board.spots.contains(where: { $0.name == name }) { selected = other }
    }

    // MARK: List

    private var list: some View {
        List {
            Group {
                ForEach(board.lines, id: \.title) { line in
                    Section(line.title) {
                        ForEach(line.spots) { spot in
                            ViewThatFits(in: .horizontal) {
                                HStack {
                                    row(spot)
                                    Spacer()
                                    swapMenu(spot.name)
                                }
                                VStack(alignment: .leading) {
                                    row(spot)
                                    swapMenu(spot.name)
                                }
                            }
                        }
                    }
                }
                if !board.bench.isEmpty {
                    Section("Bench") {
                        ForEach(board.bench, id: \.self) { TeamPlayerName(name: $0) }
                    }
                }
            }
            .listRowBackground(Theme.surface)
        }
        .readableFormWidth()
    }

    private func row(_ spot: FormationBoard.Spot) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            TeamPlayerName(name: spot.name)
            Text(spot.role).font(.subheadline).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Marker

/// One player on the pitch: drag to move, tap to select, VoiceOver actions to nudge.
private struct FormationMarker: View {
    static let space = "formation"

    let spot: FormationBoard.Spot
    let isMe: Bool
    let isSelected: Bool
    let diameter: CGFloat
    let rect: CGRect
    let board: FormationBoard
    let onTap: () -> Void

    @GestureState private var translation: CGSize = .zero

    var body: some View {
        let isDragging = translation != .zero
        VStack(spacing: 3) {
            Text(RosterAvatar.initials(from: spot.name))
                .font(.system(size: diameter * 0.48, weight: .heavy).width(.compressed))
                .foregroundStyle(Theme.cloth)
                .frame(width: diameter, height: diameter)
                .background(isMe ? Color(cgColor: Knit.yarns[2]) : Theme.ivory, in: Circle())
                .overlay { Circle().strokeBorder(Theme.ivory, lineWidth: isSelected || isDragging ? 4 : 0).padding(-6) }
            Text(isMe ? String(localized: "You") : RosterAvatar.shortName(spot.name))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .fixedSize()
        }
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .contentShape(Rectangle())
        .scaleEffect(isDragging ? 1.12 : 1)
        .onTapGesture(perform: onTap)
        .gesture(
            DragGesture(minimumDistance: 4, coordinateSpace: .named(Self.space))
                .updating($translation) { value, state, _ in state = value.translation }
                .onEnded { value in
                    let start = PortraitPitch.point(x: spot.x, y: spot.y, in: rect)
                    let end = CGPoint(x: start.x + value.translation.width, y: start.y + value.translation.height)
                    drop(at: end)
                }
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(isMe ? String(localized: "\(spot.name), you") : spot.name)
        .accessibilityValue(spot.role)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(named: "Move forward") { board.move(spot.name, toX: spot.x + 0.08, y: spot.y) }
        .accessibilityAction(named: "Move back") { board.move(spot.name, toX: spot.x - 0.08, y: spot.y) }
        .accessibilityAction(named: "Move left") { board.move(spot.name, toX: spot.x, y: spot.y - 0.12) }
        .accessibilityAction(named: "Move right") { board.move(spot.name, toX: spot.x, y: spot.y + 0.12) }
        .position(PortraitPitch.point(x: spot.x, y: spot.y, in: rect))
        .offset(translation)
        .zIndex(isDragging ? 1 : 0)
    }

    private func drop(at point: CGPoint) {
        let other = board.spots.first { candidate in
            guard candidate.name != spot.name else { return false }
            let center = PortraitPitch.point(x: candidate.x, y: candidate.y, in: rect)
            return hypot(center.x - point.x, center.y - point.y) < diameter * 0.6
        }
        withAnimation(.snappy) {
            if let other {
                board.swap(spot.name, with: other.name)
            } else {
                let place = PortraitPitch.place(point, in: rect)
                board.move(spot.name, toX: place.x, y: place.y)
            }
        }
    }
}

// MARK: - Pitch drawing

/// A full pitch standing up, our goal at the bottom.
struct PortraitPitch: View {
    static let aspect = SoccerPitch.widthMeters / SoccerPitch.lengthMeters

    var body: some View {
        Canvas { context, size in
            let rect = Self.fittedRect(in: size)
            SoccerPitch.fillTurf(&context, rect: rect)
            // The shared markings lie on their side; stand them up.
            let lying = CGRect(x: -rect.height / 2, y: -rect.width / 2, width: rect.height, height: rect.width)
            context.translateBy(x: rect.midX, y: rect.midY)
            context.rotate(by: .degrees(-90))
            SoccerPitch.draw(in: &context, rect: lying, lineColor: .white.opacity(0.35))
        }
        .accessibilityHidden(true)
    }

    static func fittedRect(in size: CGSize) -> CGRect {
        let height = min(size.height, size.width / aspect)
        let width = height * aspect
        return CGRect(x: (size.width - width) / 2, y: (size.height - height) / 2, width: width, height: height)
    }

    /// `x` runs up the pitch from our goal, `y` from the left touchline to the right.
    static func point(x: Double, y: Double, in rect: CGRect) -> CGPoint {
        CGPoint(x: rect.minX + y * rect.width, y: rect.maxY - x * rect.height)
    }

    static func place(_ point: CGPoint, in rect: CGRect) -> (x: Double, y: Double) {
        ((rect.maxY - point.y) / rect.height, (point.x - rect.minX) / rect.width)
    }
}

// MARK: - Board

/// The formation on screen: suggested from matches until someone moves a player, then theirs.
/// Kept on this device until it's shared; the server has nowhere to put it.
@Observable
@MainActor
final class FormationBoard {
    struct Spot: Codable, Equatable, Identifiable {
        var name: String
        var x: Double
        var y: Double
        var id: String { name }
        var role: String { FormationShape.role(x: x, y: y) }
    }

    enum Phase: Equatable { case loading, loaded, failed(String) }

    private(set) var phase: Phase = .loading
    private(set) var spots: [Spot] = []
    /// Places of people this device has blocked: not shown or shared, but kept in the saved lineup so unblocking brings them back.
    private var hiddenSpots: [Spot] = []
    private(set) var squad: [String] = []
    private(set) var changeCount = 0
    private(set) var isEdited = false
    private var suggestion: [Spot] = []
    private var suggestedName: String?
    private var history: [[Spot]] = []
    private let teamCode: String
    private let plan: TeamPlan

    init(teamCode: String) {
        self.teamCode = teamCode
        plan = TeamPlan(teamCode: teamCode)
        if let data = AppGroup.defaults.data(forKey: storageKey), let saved = try? JSONDecoder().decode([Spot].self, from: data) {
            (spots, hiddenSpots) = Self.withoutBlocked(saved, teamCode: teamCode)
            isEdited = true
        }
    }

    private static func withoutBlocked(_ spots: [Spot], teamCode: String, memberIDs: [String: String] = [:]) -> (shown: [Spot], hidden: [Spot]) {
        TeamSafetyStore.shared.blockList.splitHidden(spots, teamCode: teamCode, name: \.name, memberID: { memberIDs[$0.name] })
    }

    private var storageKey: String { Self.storageKey(teamCode) }
    private static func storageKey(_ code: String) -> String { "formation.\(code)" }

    static func remove(_ code: String) { AppGroup.defaults.removeObject(forKey: storageKey(code)) }

    /// The team is held under a new code. What's already saved there stays.
    static func move(from oldCode: String, to newCode: String) { AppGroup.defaults.moveData(from: storageKey(oldCode), to: storageKey(newCode)) }

    var hasRoom: Bool { spots.count < FormationShape.startingPoints.count }

    var canUndo: Bool { !history.isEmpty }
    var hasSuggestion: Bool { !suggestion.isEmpty }
    var bench: [String] { squad.filter { name in !spots.contains { $0.name == name } } }

    var shapeName: String? { isEdited ? FormationShape.name(depths: spots.map(\.x)) : suggestedName }

    var lines: [(title: String, spots: [Spot])] {
        let sorted = spots.sorted { $0.y < $1.y }
        let keeper = sorted.filter { $0.role == FormationShape.goalkeeperRole }
        let outfield = sorted.filter { $0.role != FormationShape.goalkeeperRole }
        return [
            (String(localized: "Forwards"), outfield.filter { $0.x >= 0.64 }),
            (String(localized: "Midfielders"), outfield.filter { $0.x >= 0.36 && $0.x < 0.64 }),
            (String(localized: "Defenders"), outfield.filter { $0.x < 0.36 }),
            (String(localized: "Goalkeeper"), keeper)
        ].filter { !$0.1.isEmpty }
    }

    var shareText: String {
        ([shapeName].compactMap { $0 } + lines.reversed().map { "\($0.title): \($0.spots.map(\.name).formatted())" })
            .joined(separator: "\n")
    }

    var spoken: String {
        lines.reversed().map { "\($0.title): \($0.spots.map(\.name).formatted())" }.joined(separator: ". ")
    }

    func load() async {
        if spots.isEmpty { phase = .loading }
        do {
            async let formation = TeamService.formation(code: teamCode)
            async let stats = TeamService.stats(code: teamCode, since: TeamModel.seasonStart)
            let (newFormation, newStats) = try await (formation, stats)
            let safety = TeamSafetyStore.shared
            // Now that the ids are known, whoever they say is blocked leaves the places too.
            let memberIDs = Dictionary(newStats.players.compactMap { player in player.memberID.map { (player.name, $0) } }, uniquingKeysWith: { first, _ in first })
            (spots, hiddenSpots) = Self.withoutBlocked(spots + hiddenSpots, teamCode: teamCode, memberIDs: memberIDs)
            squad = plan.squad(safety.visible(newStats, teamCode: teamCode).players.map(\.name))
            suggestion = newFormation?.slots.filter { !safety.isBlocked(name: $0.playerName, memberID: $0.memberID, teamCode: teamCode) }
                .map { Spot(name: $0.playerName, x: $0.x, y: $0.y) } ?? []
            suggestedName = newFormation?.name
            if !isEdited { spots = suggestion }
            phase = .loaded
        } catch {
            // Still a board to work on, with the names this device knows.
            squad = plan.squad(TeamCache.load(teamCode).map { TeamSafetyStore.shared.visible($0.season, teamCode: teamCode).players.map(\.name) } ?? [])
            phase = .failed(TeamService.explain(error))
        }
    }

    // MARK: Changes

    /// Puts a player in the first place nobody is standing.
    func add(_ name: String) {
        guard hasRoom, !spots.contains(where: { $0.name == name }) else { return }
        let free = FormationShape.startingPoints.first { point in
            !spots.contains { hypot($0.x - point.x, $0.y - point.y) < 0.1 }
        } ?? (0.5, 0.5)
        change { spots.append(Spot(name: name, x: free.x, y: free.y)) }
    }

    func add(guest name: String) {
        guard let name = plan.add(guest: name) else { return }
        if !squad.contains(name) { squad = (squad + [name]).sorted() }
        add(name)
    }

    func remove(_ name: String) {
        change { spots.removeAll { $0.name == name } }
    }

    func move(_ name: String, toX x: Double, y: Double) {
        guard let index = spots.firstIndex(where: { $0.name == name }) else { return }
        change {
            spots[index].x = min(0.96, max(0.06, x))
            spots[index].y = min(0.92, max(0.08, y))
        }
    }

    /// Swaps two players' places, or brings `other` on for `name` from the bench.
    func swap(_ name: String, with other: String) {
        guard let index = spots.firstIndex(where: { $0.name == name }) else { return }
        change {
            if let otherIndex = spots.firstIndex(where: { $0.name == other }) {
                spots[otherIndex].name = name
            }
            spots[index].name = other
        }
    }

    func setUpByHand() {
        change {
            spots = zip(plan.picked(from: squad), FormationShape.startingPoints).map { Spot(name: $0, x: $1.x, y: $1.y) }
        }
    }

    func useSuggestion() {
        change { spots = suggestion }
        isEdited = false
        save()
    }

    func undo() {
        guard let previous = history.popLast() else { return }
        spots = previous
        isEdited = spots != suggestion && !spots.isEmpty
        changeCount += 1
        save()
    }

    private func change(_ edit: () -> Void) {
        history.append(spots)
        edit()
        isEdited = true
        changeCount += 1
        save()
    }

    private func save() {
        AppGroup.defaults.set(isEdited ? try? JSONEncoder().encode(spots + hiddenSpots) : nil, forKey: storageKey)
    }
}
