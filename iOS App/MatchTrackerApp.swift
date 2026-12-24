// MatchTrackerApp.swift
// MatchTracker

import SwiftUI
import BackgroundTasks
import MatchTrackerKit

@main
struct MatchTrackerApp: App {
    @StateObject private var environment: AppEnvironment
    @Environment(\.scenePhase) private var scenePhase

    init() {
        Self.registerBackgroundRefresh()
        // Nothing is counted until the player has said they're 13 or over.
        if SettingsStore.shared.isThirteenOrOver == true {
            AnalyticsCenter.shared = TelemetryDeckAnalytics.configuredAnalytics()
        }
        DiagnosticsCollector.shared.start()
        LiveActivityController.shared.observeMirroredMatches()
        MatchReminders.shared.start()
        BarType.apply()
        // Not left to the first window: the watch wakes the app in the background, without one.
        let environment = AppEnvironment()
        environment.connectivity.start()
        _environment = StateObject(wrappedValue: environment)
    }

    var body: some Scene {
        WindowGroup {
            RootTabView()
                // Inside the environment below, which they read.
                .teamCodeChangeNotice()
                .stillOnTeamAlert()
                .environmentObject(environment)
                .environmentObject(environment.settings)
                .environmentObject(environment.fields)
                .environmentObject(environment.matches)
                .environmentObject(environment.uploads)
                .environment(environment.liveMatches)
                .environment(environment.entitlements)
                .environment(environment.joinApprovals)
                .environment(environment.seeder)
                .environment(environment.backlogImporter)
                .task { await environment.bootstrap() }
                .onChange(of: scenePhase) { _, phase in
                    switch phase {
                    case .active:
                        LiveActivityController.shared.appBecameActive()
                        environment.fields.reloadWhileIncomplete()
                        Task { await TeamSafetyStore.shared.syncAndRetryOnce() }
                        Task { await AppEnvironment.current?.reconcile() }
                    case .background:
                        // Debounced cache writes flush now, before a possible process kill.
                        AppEnvironment.current?.matches.flushPendingPersists()
                    default:
                        break
                    }
                }
        }
    }

    static let backgroundRefreshIdentifier = "com.nicemohawk.MatchTracker.refresh"

    /// Registration must happen before launch finishes; the handler reconciles matches (in case
    /// a watch transfer was dropped) and flushes queued uploads.
    private static func registerBackgroundRefresh() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: backgroundRefreshIdentifier,
                                        using: nil) { task in
            scheduleBackgroundRefresh()
            let completion = BackgroundTaskCompletion(task)
            let work = Task { @MainActor in
                guard let environment = AppEnvironment.current else { return completion.finish(success: false) }
                await environment.reconcile()
                completion.finish(success: !Task.isCancelled)
            }
            // Out of time: stop what's running (an upload cut short isn't counted as a failure) and say so.
            task.expirationHandler = {
                work.cancel()
                completion.finish(success: false)
            }
        }
        scheduleBackgroundRefresh()
    }

    static func scheduleBackgroundRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: backgroundRefreshIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 4 * 60 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }
}

/// Completes a background task once, whichever of the work finishing and the system's expiry gets there first.
private final class BackgroundTaskCompletion: @unchecked Sendable {
    private let task: BGTask
    private let lock = NSLock()
    private var isFinished = false

    init(_ task: BGTask) { self.task = task }

    func finish(success: Bool) {
        let isFirst = lock.withLock { () -> Bool in
            defer { isFinished = true }
            return !isFinished
        }
        if isFirst { task.setTaskCompleted(success: success) }
    }
}

/// Owns and wires together the app's stores/services and the watch connectivity bridge.
@MainActor
final class AppEnvironment: ObservableObject {
    /// The single instance, reachable from background-task handlers that have no view context.
    static private(set) var current: AppEnvironment?
    private var pendingTeamCodePush: Task<Void, Never>?

    let settings = SettingsStore.shared
    let fields: FieldsModel
    let matches: MatchStore
    let uploads: UploadService
    let connectivity: ConnectivityManager
    let liveMatches = LiveMatchStore()
    let entitlements = EntitlementStore()
    let joinApprovals = JoinApprovals()
    let seeder: NearbyFieldSeeder
    let backlogImporter: BacklogImporter

    init() {
        // Persistent lifecycle journal (this device's half; the watch ships its own after each
        // match) — both ride along in diagnostic exports so sessions can be reconstructed.
        MatchLog.enableJournal(
            at: AppGroup.containerURL.appendingPathComponent("journal-phone.jsonl"),
            deviceTag: "phone")
        // Before anything reads the device id: a new identity forgets the confirmed teams this marks.
        TeamService.markKnownTeams()
        // A phone that answered "under 13" before this build still has what it made for widgets, Siri and Spotlight.
        if !AgeStatus.mayShowMatchesOutsideTheApp(isThirteenOrOver: settings.isThirteenOrOver) { SystemSurfaces.eraseForUnderThirteen() }
        let fields = FieldsModel()
        let matches = MatchStore(fields: fields)
        let uploads = UploadService(settings: settings, fields: fields, matches: matches)
        let connectivity = ConnectivityManager(fields: fields, settings: settings)

        self.fields = fields
        self.matches = matches
        self.uploads = uploads
        self.connectivity = connectivity
        self.seeder = NearbyFieldSeeder(fields: fields, uploads: uploads, settings: settings)
        self.backlogImporter = BacklogImporter(matches: matches, fields: fields)

        fields.onFieldsChanged = { [weak connectivity, weak uploads, weak matches] in
            connectivity?.pushContext()
            // A field's geometry may have changed (corner edit) — reproject every match that resolves
            // to it. One mechanism for both the Fields tab's own corner
            // editor and a match's Adjust Field flow, since both save through `FieldsModel`.
            matches?.invalidateForFieldChange()
            Task { await uploads?.uploadFields() }
            Task { @MainActor in SettingsStore.shared.askToShareFieldsIfUndecided() }
        }
        matches.willAnnounceNewMatches = { [weak uploads] summaries in uploads?.rememberToOffer(summaries) }
        matches.onNewMatches = { [weak uploads] summaries in
            uploads?.autoUpload(summaries)
        }
        matches.onMatchMoved = { [weak uploads] oldID, newID in uploads?.matchMoved(from: oldID, to: newID) }
        matches.onMatchDeleted = { [weak uploads] summary in uploads?.discardUploads(of: summary) }
        matches.onRefreshed = { [weak uploads] in uploads?.sendMatchesReadableAgain() }
        connectivity.onMatchRecordReceived = { [weak matches] record in
            LiveActivityController.shared.matchFinished(record)
            MatchReminders.shared.matchArrived(record)
            Task { await matches?.refresh() }
        }
        connectivity.onFieldReceived = { [weak fields] in
            fields?.reload()
            Task { @MainActor in SettingsStore.shared.askToShareFieldsIfUndecided() }
        }
        connectivity.onLiveUpdate = { [weak self] update in
            guard let self else { return }
            liveMatches.ingest(update)
            LiveActivityController.shared.show(liveMatches.state)
            uploads.relayLive(update)
        }
        joinApprovals.onTeamInfo = { [weak entitlements] info, code in entitlements?.record(info, for: code) }
        AppEnvironment.current = self
        #if DEBUG
        seedFinishedMatchIfAsked()
        #endif
    }

    #if DEBUG
    /// `-seedFinishedMatch YES`: a match from the watch with no score, that ended a few minutes ago, arrives a few
    /// seconds after launch: what a match played while the age question is still open looks like.
    private func seedFinishedMatchIfAsked() {
        guard ProcessInfo.processInfo.arguments.contains("-seedFinishedMatch") else { return }
        let end = Date().addingTimeInterval(-120)
        let record = MatchRecord(id: UUID(), startDate: end.addingTimeInterval(-45 * 60), endDate: end, fieldID: nil,
                                 events: [], teamCode: nil)
        let encoder = MatchTrackerJSON.encoder()
        guard let data = try? encoder.encode(record) else { return }
        try? data.write(to: AppGroup.matchRecordURL(for: record.id), options: .atomic)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3))
            self?.connectivity.onMatchRecordReceived?(record)
        }
    }
    #endif

    func bootstrap() async {
        // All of these send nothing until the player has said they're 13 or over.
        await uploads.registerDevice()
        await TeamService.rebuildTeamsIfNeeded()
        await TeamService.reconcileTeamCodes()
#if DEBUG
        // Headless diagnostic import: `-ImportDiagnostics YES` loads Documents/diagnostics-import.
        // matchtrackerdiag into HealthKit + the app group before the first match refresh.
        await DiagnosticArchiveImport.runHeadlessIfRequested(healthKit: matches.healthKit) { [weak self] in
            await self?.fields.reload()
        }
#endif
        await matches.refresh()
#if DEBUG
        // Headless diagnostic export: `-ExportDiagnostics YES` writes the full history to
        // Documents/diagnostics-export.matchtrackerdiag after the first refresh has the match list.
        await DiagnosticArchive.runHeadlessExportIfRequested(
            summaries: matches.matches, fields: fields.fields,
            settings: .current(contributeDetectedFields: settings.contributeDetectedFields),
            healthKit: matches.healthKit
        )
#endif
        await uploads.flushQueue()
    }

    /// Foreground / background-refresh reconciliation: matches vs HealthKit + queued uploads.
    func reconcile() async {
        await matches.refresh()
        await uploads.flushQueue()
        // Renewals, grace periods and refunds reach the server from Apple, which is what decides.
        await entitlements.refreshEntitlements()
        await TeamService.rebuildTeamsIfNeeded()
        await TeamService.reconcileTeamCodes()
        // A captain's newest requests, and whether this player's own has been answered.
        await TeamService.refreshWaitingTeams()
        await joinApprovals.refresh(learningCaptaincy: true)
    }

    /// The player has just said they're 13 or over, so what waited for it can start: the device
    /// registers, fields get their names, and matches, fields and a subscription from before the
    /// answer are sent.
    func ageAnsweredThirteenOrOver() async {
        // Nothing here waits for the network or for Apple's Health sheet, so first come the things the player is waiting
        // for: a plan they already pay for, and the question about a match that is already on this phone.
        async let store: Void = entitlements.startLoading()
        for summary in matches.matches { if let record = summary.record { MatchReminders.shared.matchArrived(record) } }
        fields.nameUnnamedFields()
        await uploads.registerDevice()
        await reconcile()
        uploads.autoUpload(matches.matches)
        await uploads.uploadFields()
        await store
    }

    /// Re-push settings-derived context to the watch (team/player changes).
    func settingsChanged() {
        connectivity.pushContext()
    }

    /// The team code was stored. Several steps that follow each other, such as a team rebuilt and then shown, send one
    /// push with the code they end on.
    func teamCodeChanged() {
        pendingTeamCodePush?.cancel()
        pendingTeamCodePush = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            self?.settingsChanged()
        }
    }
}

struct RootTabView: View {
    @Environment(LiveMatchStore.self) private var liveMatches
    @Environment(JoinApprovals.self) private var joinApprovals
    @Environment(EntitlementStore.self) private var entitlements
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var uploads: UploadService
    @State private var selectedTab = AppTab.summary
    @State private var showingLive = false
    @State private var openedMatch: UUID?
    // First-run onboarding gate. Written once the cover finishes; existing installs (and the UI
    // tests that walk them) skip the cover entirely.
    @AppStorage("hasOnboarded") private var hasOnboarded = false

    private enum AppTab: Hashable { case summary, matches, team, search }

    var body: some View {
        // One source of truth: under 13 the whole app is the blocked screen. A sheet answered into a
        // cover in the same moment can lose the second presentation.
        if hasOnboarded && settings.isUnderThirteen {
            AgeBlockedView().background(Theme.background.ignoresSafeArea())
        } else {
            app
        }
    }

    private var app: some View {
        tabs
            .id(settings.dressedKitID)
            .systemLinks(showingLive: $showingLive,
                         openMatch: { id in
                             selectedTab = .summary
                             openedMatch = id
                         },
                         openSeason: { selectedTab = .summary },
                         openTeam: { selectedTab = .team })
            .sheet(isPresented: .init(get: { hasOnboarded && settings.isThirteenOrOver == nil }, set: { _ in })) {
                AgeQuestionSheet()
            }
            .alert("Share your fields’ outlines so teammates and nearby players get them automatically?",
                   isPresented: .init(get: { settings.isAskingToShareFields && settings.isThirteenOrOver == true },
                                      set: { if !$0 && settings.isAskingToShareFields { settings.answerShareFieldsQuestion(share: false) } })) {
                Button("Share") {
                    settings.answerShareFieldsQuestion(share: true)
                    Task { await uploads.uploadFields() }
                }
                Button("Not Now", role: .cancel) {}
            } message: {
                Text("This includes fields the app finds near you. You can turn it off in Settings.")
            }
            .sheet(item: Bindable(entitlements).teamChoice) { TeamChoiceSheet(choice: $0) }
            .alert("Team", isPresented: .init(get: { entitlements.attachMessage != nil }, set: { if !$0 { entitlements.attachMessage = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(entitlements.attachMessage ?? "")
            }
            .fullScreenCover(isPresented: .init(get: { !hasOnboarded },
                                                set: { if $0 { hasOnboarded = false } })) {
                OnboardingView()
            }
            .tint(Theme.turf)
    }

    private var teamBadge: Int { joinApprovals.waitingCount + (settings.isAskingForATeam ? 1 : 0) }

    @ViewBuilder
    private var tabs: some View {
        if #available(iOS 18.0, *) {
            TabView(selection: $selectedTab) {
                Tab("Summary", systemImage: "soccerball", value: AppTab.summary) { HomeView(openedMatch: $openedMatch) }
                Tab("Matches", systemImage: "list.bullet", value: AppTab.matches) { MatchesView() }
                Tab("Team", systemImage: "person.3.fill", value: AppTab.team) { TeamView() }
                    .badge(teamBadge)
                Tab(value: AppTab.search, role: .search) { MatchesView(isSearchTab: true) }
            }
            .modifier(LiveAccessoryPresenter(isLive: liveMatches.isLive, showingLive: $showingLive))
        } else {
            TabView(selection: $selectedTab) {
                HomeView(openedMatch: $openedMatch).tabItem { Label("Summary", systemImage: "soccerball") }.tag(AppTab.summary)
                MatchesView().tabItem { Label("Matches", systemImage: "list.bullet") }.tag(AppTab.matches)
                TeamView().tabItem { Label("Team", systemImage: "person.3.fill") }.tag(AppTab.team)
                    .badge(teamBadge)
            }
        }
    }
}

/// Mounts the live match above the tab bar, and only while there is one: an empty accessory would
/// reserve an empty bar. One branch per system, whatever is live, or the tabs would start over
/// (sheets, drafts and all) each time a match began or went quiet.
private struct LiveAccessoryPresenter: ViewModifier {
    let isLive: Bool
    @Binding var showingLive: Bool

    func body(content: Content) -> some View {
        if #available(iOS 26.1, *) {
            content
                .tabBarMinimizeBehavior(.onScrollDown)
                .tabViewBottomAccessory(isEnabled: isLive) { LiveMatchAccessory(isPresented: $showingLive) }
        } else if #available(iOS 26.0, *) {
            content.tabBarMinimizeBehavior(.onScrollDown)
        } else {
            content
        }
    }
}
