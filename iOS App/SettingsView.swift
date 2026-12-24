// SettingsView.swift
// MatchTracker

import CoreLocation
import StoreKit
import SwiftUI
import MatchTrackerKit

struct SettingsView: View {
    @EnvironmentObject private var environment: AppEnvironment
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var uploads: UploadService
    @EnvironmentObject private var matches: MatchStore
    @EnvironmentObject private var fields: FieldsModel
    @Environment(BacklogImporter.self) private var backlogImporter
    @Environment(EntitlementStore.self) private var entitlements
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.isPresented) private var isPresented

    @State private var playerName = ""
    @FocusState private var isNameFocused: Bool

    @State private var showingFields = false
    @State private var showingImport = false
    @State private var showingPaywall = false
    /// Guardian consent is for teams with players under 13, which 1.0 doesn't have.
    private static let showsMinorSettings = false

    @State private var showingConsentSheet = false
    @State private var showingDeletionConfirmation = false
    /// One preparation at a time, and the words the dialog opened with: they don't change while it is open.
    @State private var isPreparingDeletion = false
    @State private var deletionMessageShown = ""
    @State private var managingSubscription = false
    @State private var privacyMessage: String?
    /// What to know about the file just made. Shown under its button, not with the deletion messages.
    @State private var exportMessage: String?
    /// A request to delete the server data is waiting. Follows the upload service, so a screen left open updates.
    private var isDeletionWaiting: Bool { uploads.deletionHold != .none }
    @State private var isExporting = false
    @State private var exportedFile: ExportedFile?
    /// Holds the exported file until the share sheet is done with it.
    @State private var exportDirectory: URL?
    /// Build the watch last reported over WatchConnectivity; empty until it does.
    @AppStorage(AppGroup.DefaultsKey.watchVersion, store: AppGroup.defaults) private var watchVersion = ""
#if DEBUG
    @State private var serverOverride = ""
    @State private var isGeneratingDemo = false
    @State private var demoMessage: String?
#endif

    var body: some View {
        NavigationStack {
            Form {
                profileSection
                unitsSection
                afterMatchSection
                fieldsSection
                permissionsSection
                dataSection
                connectionsSection
                privacySection
                aboutSection
#if DEBUG
                developerSection
#endif
            }
            .readableFormWidth()
            .background(Theme.background.ignoresSafeArea())
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if isPresented {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
            }
            .onAppear {
                playerName = settings.playerName
#if DEBUG
                serverOverride = settings.serverURLOverride
#endif
            }
            // Committed when you finish, not per keystroke: the watch and the server would otherwise
            // see half-typed names.
            .onChange(of: isNameFocused) { commitProfile() }
            .onDisappear { commitProfile() }
            .task { await backlogImporter.scanIfNeeded() }
            .sheet(isPresented: $showingImport) { BacklogImportView() }
            .paywall(isPresented: $showingPaywall, tier: .plus)
            .sheet(isPresented: $showingConsentSheet) {
                GuardianConsentSheet { guardianName in
                    Task { await recordConsent(guardianName: guardianName) }
                }
            }
            .tint(Theme.turf)
            .fullScreenCover(isPresented: $showingFields) {
                NavigationStack {
                    FieldsView()
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Close", systemImage: "xmark") { showingFields = false }
                                    .tint(.primary)
                            }
                        }
                }
            }
        }
        // The rest of the app changes once it can be seen, rather than from under this sheet.
        .onDisappear { settings.dressEverything() }
    }

    // MARK: Profile

    private var profileSection: some View {
        Section {
            LabeledContent("Name") {
                TextField("Player name", text: $playerName)
                    .textInputAutocapitalization(.words)
                    .textContentType(.name)
                    .multilineTextAlignment(dynamicTypeSize.isAccessibilitySize ? .leading : .trailing)
                    .submitLabel(.done)
                    .focused($isNameFocused)
            }
            NavigationLink { KitPickerView() } label: {
                LabeledContent("Team Color", value: KitColors.title(of: settings.kitID))
            }
            if entitlements.tier >= .plus {
                Button("Manage Subscription") { managingSubscription = true }
                    .manageSubscriptionsSheet(isPresented: $managingSubscription)
            } else {
                DisclosureRow(title: String(localized: "Match Tracks Plus"), value: String(localized: "Not subscribed")) { showingPaywall = true }
            }
            Button("Restore Purchases") { Task { await entitlements.restorePurchases() } }
        } header: {
            Text("Profile")
        } footer: {
            Text("Teammates see exactly this name. Your teams are in the Team tab.")
        }
    }

    private func commitProfile() {
        let name = playerName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name != settings.playerName else { return }
        settings.rename(player: name)
        environment.settingsChanged()
    }

    // MARK: After a match

    private var afterMatchSection: some View {
        Section {
            Toggle("Ask how matches end", isOn: .init(get: { settings.asksAfterMatches }, set: { asks in
                settings.asksAfterMatches = asks
                if asks { Task { _ = await MatchReminders.shared.askToRemind() } }
            }))
        } footer: {
            Text("A reminder to check the goals you logged, or add the score, once a match reaches this iPhone.")
        }
    }

    // MARK: Units

    private var unitsSection: some View {
        Section {
            Picker("Units", selection: .init(get: { settings.units }, set: { units in
                settings.units = units
                environment.settingsChanged()
                SystemSurfaces.publish(digests: matches.playedDigests)
            })) {
                Text("Automatic").tag(UnitsPreference.automatic)
                Text("Miles and yards").tag(UnitsPreference.imperial)
                Text("Kilometers and meters").tag(UnitsPreference.metric)
            }
        } footer: {
            if settings.units == .automatic {
                Text(UnitSystem.preferred() == .metric
                     ? "Your region uses kilometers and meters." : "Your region uses miles and yards.")
            }
        }
    }

    // MARK: Fields

    private var fieldsSection: some View {
        Section {
            DisclosureRow(title: String(localized: "Fields"), value: fields.fields.isEmpty ? String(localized: "None") : fields.fields.count.formatted()) {
                showingFields = true
            }
            NavigationLink("Fixtures") { FixturesListView() }
        } footer: {
            Text("Where you play. Match Tracks lines your heat map up with the field’s outline.")
        }
    }

    // MARK: Permissions

    private var permissionsSection: some View {
        Section("Health and permissions") {
            NavigationLink("Health") { HealthAccessView() }
            LocationAccessRow()
            LabeledContent("Apple Watch", value: watchStatus)
        }
    }

    private var watchStatus: String {
        switch environment.connectivity.isWatchAppInstalled {
        case true?: return String(localized: "Ready")
        case false?: return String(localized: "App not installed")
        case nil: return String(localized: "Not connected")
        }
    }

    // MARK: Data

    private var dataSection: some View {
        Section("Data") {
            DisclosureRow(title: String(localized: "Import history"),
                          value: backlogImporter.pendingCount > 0 ? backlogImporter.pendingCount.formatted() : nil) {
                showingImport = true
            }
            if !matches.matches.isEmpty {
                if entitlements.isLocked(.exports, matches: matches) {
                    Button("Export Matches") { showingPaywall = true }
                } else {
                    ShareLink("Export Matches",
                              item: MatchHistoryExport(matches: matches.matches, digests: matches.digests,
                                                       fieldNames: fieldNames),
                              preview: SharePreview("Match Tracks matches"))
                        .labelStyle(.titleOnly)
                }
            }
            if uploads.refusedUploadCount > 0 {
                Text(uploads.refusedUploadCount == 1 ? "The server refused 1 upload. It stays on this phone."
                     : "The server refused \(uploads.refusedUploadCount) uploads. They stay on this phone.")
                    .font(.footnote).foregroundStyle(Theme.secondaryLabel)
            }
            if uploads.pendingUploadCount > 0 {
                LabeledContent {
                    Button("Try Again") { Task { await uploads.flushQueue() } }
                        .buttonStyle(.borderless)
                } label: {
                    Text(uploads.pendingUploadCount == 1 ? "1 upload is waiting"
                         : "\(uploads.pendingUploadCount) uploads are waiting")
                }
            }
            // Matches waiting for a team to take this phone are not uploads waiting on the network.
            ForEach(uploads.heldMatchesMessages.keys.sorted(), id: \.self) { code in
                if let message = uploads.heldMatchesMessages[code] {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(settings.teamName(code, sharedName: nil) ?? settings.leftTeamNames.name(forTeam: code) ?? String(localized: "Unknown team")).font(.footnote.weight(.semibold))
                        HeldMatchesNote(message: message, teamCode: code)
                    }
                }
            }
        }
    }

    // MARK: Connections

    /// A place held for Strava until there's a developer account to connect with.
    private var connectionsSection: some View {
        Section {
            LabeledContent("Strava", value: "Coming soon")
                .foregroundStyle(.secondary)
                .disabled(true)
                .accessibilityElement(children: .combine)
        } header: {
            Text("Connections")
        } footer: {
            Text("For now, share a match’s FIT file from Export Data and upload it on Strava’s website.")
        }
    }

    private var fieldNames: [UUID: String] {
        Dictionary(fields.fields.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
    }

    // MARK: Privacy

    private var privacySection: some View {
        Section {
            Toggle("Share fields", isOn: .init(get: { settings.contributeDetectedFields },
                                                        set: { settings.contributeDetectedFields = $0 }))
            if Self.showsMinorSettings {
                if let acknowledgedAt = settings.consentAcknowledgedAt {
                    LabeledContent("Guardian consent",
                                   value: acknowledgedAt.formatted(date: .abbreviated, time: .omitted))
                } else {
                    Button("Record Guardian Consent") { showingConsentSheet = true }
                }
            }
            if UnreadableBlocksNotice.showsBlockedPeople(hasBlocks: !TeamSafetyStore.shared.blockList.entries.isEmpty, notice: TeamSafetyStore.shared.unreadableNotice) {
                NavigationLink("Blocked People") { BlockedPeopleView() }
            }
            Link("Privacy Policy", destination: LegalLinks.privacyPolicy)
            Button { Task { await exportData() } } label: {
                HStack {
                    Text("Export My Data")
                    if isExporting { Spacer(); ProgressView().accessibilityLabel("Exporting") }
                }
            }
            .disabled(isExporting)
            .sheet(item: $exportedFile, onDismiss: removeExport) { ExportShareSheet(items: [$0.url]).ignoresSafeArea() }
            if let exportMessage {
                Text(exportMessage).font(.subheadline).foregroundStyle(Theme.secondaryLabel)
            }
            Text("Every match on this iPhone with its score, events and notes, and what our server has. It leaves out team codes, other people’s names and ids that our server holds, map locations, heart rate and purchase records. Write to us if you want your own map locations, heart rate or purchase records. What you or your coach typed is kept as it is. Routes and heart rate are in Apple Health, except for a match your watch had to recover. Match Tracks can’t read this file back in yet.")
                .font(.footnote).foregroundStyle(Theme.secondaryLabel)
            Button(role: .destructive) {
                // What is held is asked again first, for two seconds at most; the dialog shows what there is, and deleting is never held up.
                guard !isPreparingDeletion else { return }
                isPreparingDeletion = true
                Task {
                    await entitlements.refreshEntitlements(waitingAtMost: 2)
                    deletionMessageShown = deletionMessage
                    isPreparingDeletion = false
                    showingDeletionConfirmation = true
                }
            } label: {
                HStack {
                    Text("Delete My Server Data")
                    if isPreparingDeletion { ProgressView().accessibilityLabel("Checking your subscriptions") }
                }
            }
            .disabled(isPreparingDeletion)
                .onAppear { uploads.refreshDeletionState() }
                .confirmationDialog("Delete everything this iPhone has uploaded?",
                                    isPresented: $showingDeletionConfirmation, titleVisibility: .visible) {
                    Button("Delete Server Data", role: .destructive) { Task { await requestDeletion() } }
                } message: {
                    Text(deletionMessageShown)
                }
            ForEach(payerWarningLines, id: \.self) { line in
                Text(line).font(.subheadline).foregroundStyle(Theme.secondaryLabel)
            }
            if !payerWarningLines.isEmpty {
                Link("Contact Us", destination: PayerHelpEmail.url(for: payerHoldings, among: settings.teamsForEmail))
                    .accessibilityLabel("Contact us about moving the subscription")
            }
            if let privacyMessage {
                Text(privacyMessage).font(.subheadline).foregroundStyle(Theme.secondaryLabel)
            }
            if uploads.deletionHold.isStuck {
                ServerDeletionHoldNotice().font(.subheadline).foregroundStyle(Theme.secondaryLabel)
            }
            if uploads.deletionHold == .retrying {
                Button("Try Again") { Task { await requestDeletion() } }
            }
            if uploads.isDeletionNotConfirmed {
                Text("Your earlier request to delete server data was not confirmed. Contact us.")
                    .font(.subheadline).foregroundStyle(Theme.secondaryLabel)
                Button("Contact Us") { openURL(DeletionHelpEmail.url(teams: settings.teamsForEmail)) }
            }
        } header: {
            Text("Privacy")
        } footer: {
            Text("Matches aren't sent to us unless you share them with a team. The Team tab says who sees what. Sharing fields sends only their outlines, so other players don’t have to draw them. That includes fields the app finds near you.")
        }
    }

    private var payerHoldings: PayerHoldings {
        PayerWarning.holdings(of: entitlements.serverEntitlements, memberships: settings.teamMemberships)
    }

    private var payerWarningLines: [String] { PayerWarning.lines(for: payerHoldings) }

    private var deletionMessage: String {
        let base = String(localized: "Your matches, fields and live updates are deleted from our live systems right away. Copies may remain in backups for a limited time. You leave your teams. What’s on this iPhone stays.")
        return ([base] + payerWarningLines).joined(separator: "\n\n")
    }

    /// A hold that can't be answered won't end by itself, so nothing is promised for "after that".
    private func pausedText(_ waiting: String) -> String {
        uploads.deletionHold.isStuck
            ? String(localized: "We couldn’t confirm that your data is deleted. Write to us and we’ll delete it.")
            : waiting
    }

    private func recordConsent(guardianName: String) async {
        do {
            try await uploads.postConsent(guardianName: guardianName)
            settings.consentGuardianName = guardianName
            settings.consentAcknowledgedAt = Date()
            privacyMessage = nil
        } catch {
            privacyMessage = isDeletionWaiting
                ? pausedText(String(localized: "Match Tracks is waiting for our server to confirm that your data is deleted. Consent can be recorded after that."))
                : String(localized: "Couldn’t record consent. Check your connection and try again.")
        }
    }

    /// Every match on this iPhone with what the player entered, and what our server has when it can be
    /// asked, as a file to share. The phone's part never depends on the server: with no connection, no
    /// registration or a deletion waiting, the file is still made and says why the server's part isn't there.
    private func exportData() async {
        isExporting = true
        exportMessage = nil
        defer { isExporting = false }
        // A list that is still being read would leave out matches that are only in Health.
        for _ in 0..<20 where !matches.didCompleteInitialLoad || matches.isLoading { try? await Task.sleep(nanoseconds: 250_000_000) }
        // Not complete while it is still loading, failed, or isn't read from Health at all (the age question is unanswered).
        let isListComplete = matches.didCompleteInitialLoad && !matches.isLoading && matches.loadError == nil
            && AgeStatus.maySetUp(isThirteenOrOver: settings.isThirteenOrOver)
        let listed = matches.matches.map { $0.exportSource(distanceMeters: matches.distanceMeters(for: $0)) }
        let deletedWhenListed = matches.deletedMatches
        let fieldNames = Dictionary(fields.fields.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let uploads = uploads
        let unavailable = await uploads.serverExportUnavailable()
        // Asked while the phone's records are read; the player waits at most ten seconds for it.
        let serverTask = Task { await MatchExport.serverPart(unavailable: unavailable) { try await uploads.exportServerData() } }
        do {
            // Read, joined, encoded and written off the main actor: records carry their whole route.
            let made = try await Task.detached(priority: .userInitiated) { () -> (url: URL, directory: URL, unreadable: Int, server: MatchExport.ServerPart) in
                let phone = MatchExport.readPhoneRecords(in: AppGroup.matchesDirectory, waitingIn: AppGroup.receivedFromWatchDirectory)
                var deleted = deletedWhenListed
                deleted.writtenDown.formUnion(AppGroup.deletedMatchRecords.ids)
                let joined = MatchExport.sources(listed: listed, phone: phone, deleted: deleted)
                let server = await serverTask.value
                let data = try MatchExport.data(matches: joined.sources, unreadableMatches: joined.unreadableMatches,
                                                fieldNames: fieldNames, server: server, appVersion: AppVersion.current)
                let name = "Match Tracks data \(Date().formatted(.iso8601.year().month().day())).json"
                // Every match and its notes: a folder of its own, locked when the phone is, and
                // removed when the share sheet closes.
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                        attributes: [.protectionKey: FileProtectionType.complete])
                do {
                    let url = directory.appendingPathComponent(name)
                    try data.write(to: url, options: [.atomic, .completeFileProtection])
                    return (url, directory, joined.unreadableMatches, server)
                } catch {
                    try? FileManager.default.removeItem(at: directory)
                    throw error
                }
            }.value
            exportDirectory = made.directory
            exportedFile = ExportedFile(url: made.url)
            exportMessage = exportNotes(server: made.server, unreadable: made.unreadable, isListComplete: isListComplete)
        } catch {
            removeExport()
            exportMessage = String(localized: "Couldn’t prepare your export. Try again.")
        }
    }

    /// What the player should know about the file, beside the button, since the file itself is fine.
    private func exportNotes(server: MatchExport.ServerPart, unreadable: Int, isListComplete: Bool) -> String? {
        var notes: [String] = []
        if case .missing(let reason) = server { notes.append(serverMissingMessage(reason)) }
        if unreadable == 1 {
            notes.append(String(localized: "What was saved for 1 match couldn’t be read, so its score, events and notes may be missing from the file. Don’t delete the app."))
        } else if unreadable > 1 {
            notes.append(String(localized: "What was saved for \(unreadable) matches couldn’t be read, so their score, events and notes may be missing from the file. Don’t delete the app."))
        }
        if !isListComplete {
            notes.append(String(localized: "The match list couldn’t be loaded completely, so a match that is only in Apple Health may be missing from the file."))
        }
        return notes.isEmpty ? nil : notes.joined(separator: "\n")
    }

    private func serverMissingMessage(_ reason: MatchExport.ServerMissing) -> String {
        let saved = String(localized: "Your matches are in the file.")
        let notThere = saved + " " + String(localized: "The part from our server isn’t:") + " "
        switch reason {
        case .noConnection: return notThere + String(localized: "there was no connection to our server, or it took too long to answer.")
        case .notAllowedNow: return notThere + String(localized: "Match Tracks isn’t allowed to contact our server from this iPhone now.")
        case .notRegistered: return notThere + String(localized: "we couldn’t confirm this iPhone’s registration with our server. If you shared matches before, contact us.")
        case .deletionWaiting: return notThere + String(localized: "our server hasn’t yet confirmed that your data is deleted.")
        case .deletionNotConfirmed: return notThere + String(localized: "we couldn’t confirm that your server data is deleted.")
        case .identityChanged: return saved + " " + String(localized: "We couldn’t reach this iPhone’s earlier data. Contact us and we’ll help.")
        case .couldNotBeReached: return notThere + String(localized: "our server couldn’t be asked just now. Try again later.")
        case .unreadableAnswer: return notThere + String(localized: "our server’s answer couldn’t be read.")
        }
    }

    private func removeExport() {
        guard let exportDirectory else { return }
        try? FileManager.default.removeItem(at: exportDirectory)
        self.exportDirectory = nil
    }

    private func requestDeletion() async {
        do {
            let outcome = try await uploads.requestServerDeletion()
            SystemSurfaces.erase()
            for membership in settings.teamMemberships { environment.leaveTeam(membership.code) }
            settings.leftTeams = []
            if case .deleted(let teamEventsRemoved?) = outcome {
                privacyMessage = String(localized: "The server has deleted what this iPhone uploaded, including \(teamEventsRemoved) team events. Your matches stay on this iPhone, and you’re no longer on any team.")
            } else {
                privacyMessage = String(localized: "The server has deleted what this iPhone uploaded. Your matches stay on this iPhone, and you’re no longer on any team.")
            }
        } catch {
            privacyMessage = error as? DeviceRegistrationError == .identityChanged
                ? String(localized: "The deletion isn’t confirmed. Your data may still be on our server. Contact us and we’ll delete it.")
                : ServerDataDeletion.isRevoked(error)
                ? String(localized: "This iPhone can no longer reach our server, so the deletion can’t be sent from here. Write to us and we’ll delete your data.")
                : isDeletionWaiting && ServerDataDeletion.isLastingRefusal(error)
                ? String(localized: "The server hasn’t confirmed the deletion, so nothing is known to be deleted there. Uploads waiting on this iPhone were thrown away and nothing new will be sent. If this doesn’t change, write to us.")
                : isDeletionWaiting
                ? String(localized: "The server hasn’t confirmed the deletion yet, so nothing is known to be deleted there. Uploads waiting on this iPhone were thrown away, nothing new will be sent, and Match Tracks will keep trying.")
                : String(localized: "Couldn’t reach the server, so nothing was deleted. Check your connection and try again.")
        }
    }

    // MARK: About

    private var aboutSection: some View {
        Section {
            LabeledContent("iPhone build", value: AppVersion.current)
            LabeledContent("Watch build", value: watchVersion.isEmpty ? "Not reported yet" : watchVersion)
            Link("Help and Support", destination: LegalLinks.support)
            Link("Send Feedback", destination: LegalLinks.feedbackMail())
            Link("Terms of Use", destination: LegalLinks.termsOfUse)
        } header: {
            Text("About")
        } footer: {
            // A watch build behind the phone's means the install didn't land, which has repeatedly
            // made a fix look like it didn't work.
            if !watchVersion.isEmpty, watchVersion != AppVersion.current {
                Text("Your watch has a different build. Reinstall Match Tracks from the Watch app to match.")
            }
        }
    }

#if DEBUG
    // MARK: Developer

    /// Synthetic-data tools for testers. Generates full HealthKit workouts + routes + match records
    /// so every screen has realistic data without an Apple Watch. Compiled out of Release builds.
    private var developerSection: some View {
        Section {
            TextField("Server URL override", text: $serverOverride)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .onSubmit { settings.serverURLOverride = serverOverride }
            Button("Upload All Matches and Fields") { Task { await uploads.uploadAll() } }
                .disabled(uploads.isUploading)
            if let status = uploads.status {
                Text(status).font(.footnote).foregroundStyle(Theme.secondaryLabel)
            }
            // Shown whenever registration is stopped, whatever the status line says.
            RegistrationTryAgainButton()

            Button {
                runDemo { try await makeDemoFactory().generateMatch(daysAgo: 1) }
            } label: {
                Label("Add Sample Match", systemImage: "plus.circle")
            }
            .disabled(isGeneratingDemo)

            Button {
                runDemo {
                    try await makeDemoFactory().generateSeason()
                    return nil
                }
            } label: {
                Label("Generate Sample Season (5)", systemImage: "calendar.badge.plus")
            }
            .disabled(isGeneratingDemo)

            Button {
                runDemo { try await makeDemoFactory().generateIndoorSession(daysAgo: 3) }
            } label: {
                Label("Add Indoor Session", systemImage: "house")
            }
            .disabled(isGeneratingDemo)

            if isGeneratingDemo {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Generating…").foregroundStyle(.secondary)
                }
                .font(.subheadline)
            }
            if let demoMessage {
                Text(demoMessage).font(.footnote).foregroundStyle(Theme.secondaryLabel)
            }

            // Diagnostic archive: export this device's full match history to one shareable file, or
            // load a shared archive into a simulator so analysis bugs reproduce against real data.
            DiagnosticArchiveControls(
                healthKit: environment.matches.healthKit,
                summariesProvider: { environment.matches.matches },
                fieldsProvider: { environment.fields.fields },
                settingsSnapshot: {
                    AnalysisSettingsSnapshot(
                        measurementSystem: Self.measurementSystemName,
                        localeIdentifier: Locale.current.identifier,
                        contributeDetectedFields: settings.contributeDetectedFields
                    )
                },
                onImported: { await environment.matches.refresh(); environment.fields.reload() }
            )
        } header: {
            Text("Developer")
        } footer: {
            Text("Creates synthetic soccer matches (HealthKit workout, GPS route, and match record) that flow through the real analysis pipeline. DEBUG builds only.")
        }
    }

    /// Locale measurement system as a stable token for the diagnostic settings snapshot.
    private static var measurementSystemName: String {
        switch Locale.current.measurementSystem {
        case .metric: return "metric"
        case .us: return "us"
        case .uk: return "uk"
        default: return Locale.current.measurementSystem.identifier
        }
    }

    private func makeDemoFactory() -> DemoMatchFactory {
        DemoMatchFactory(
            healthKit: environment.matches.healthKit,
            fields: environment.fields,
            teamCode: settings.teamCode.isEmpty ? "TEST01" : settings.teamCode
        )
    }

    /// Runs a generator closure with progress/disabled state, then refreshes the match list so new
    /// matches appear immediately. An optional returned UUID is surfaced in the result caption.
    private func runDemo(_ work: @escaping () async throws -> UUID?) {
        isGeneratingDemo = true
        demoMessage = nil
        Task {
            do {
                let id = try await work()
                if let id {
                    demoMessage = "Added sample match \(id.uuidString.prefix(8))."
                } else {
                    demoMessage = "Generated sample season (5 matches)."
                }
                await environment.matches.refresh()
            } catch {
                demoMessage = "Failed: \(error.localizedDescription)"
            }
            isGeneratingDemo = false
        }
    }
#endif
}

/// A row that looks like a navigation link but presents something instead.
private struct DisclosureRow: View {
    let title: String
    var value: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                LabeledContent {
                    if let value { Text(value).foregroundStyle(Theme.secondaryLabel) }
                } label: {
                    Text(title).foregroundStyle(Color(.label))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Color(.tertiaryLabel))
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}

// MARK: - Health

/// What MatchTracker can honestly say about Health access, and how to change it.
struct HealthAccessView: View {
    @EnvironmentObject private var environment: AppEnvironment
    @EnvironmentObject private var matches: MatchStore
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var isUnanswered = false
    @State private var canSave = false
    @State private var requestFailed = false

    private var healthKit: HealthKitService { environment.matches.healthKit }

    var body: some View {
        Form {
            if !healthKit.isHealthDataAvailable {
                Text("Health isn’t available on this device.")
            } else if isUnanswered {
                Section {
                    Button("Connect Health", action: connect)
                } footer: {
                    Text("Match Tracks hasn’t been set up with Health yet. It reads your soccer workouts, routes, distance, energy and heart rate, and saves the matches you record.")
                }
            } else {
                Section {
                    LabeledContent("Save matches", value: canSave ? "On" : "Off")
                    LabeledContent("Matches found", value: matches.matches.count.formatted())
                } footer: {
                    if let from = matches.matchesReadableFrom {
                        LimitedHealthNote(from: from)
                    } else {
                        Text("iOS keeps reading permission private, so Match Tracks can’t tell whether it’s on. If matches are missing, it’s probably off.")
                    }
                }
                if matches.matchesReadableFrom == nil || !canSave {
                    Section(canSave ? "If matches are missing" : "If matches are missing or can’t be saved") {
                        if #available(iOS 27, *) {
                            Text("1. Open the Settings app and tap Privacy & Security.")
                            Text("2. Tap Health, then Match Tracks.")
                            Text("3. Tap Change Access and turn everything on.")
                        } else {
                            Text("1. Open the Health app and tap your picture.")
                            Text("2. Tap Apps, then Match Tracks.")
                            Text("3. Turn everything on.")
                            Button("Open Health") {
                                if let url = URL(string: "x-apple-health://") { openURL(url) }
                            }
                        }
                    }
                }
                Section {
                    Button("Check Again") { Task { await matches.refresh() } }
                        .disabled(matches.isLoading)
                } footer: {
                    if matches.loadError != nil { Text("Couldn’t read Health. Try again in a moment.") }
                }
            }
        }
        .readableFormWidth()
        .background(Theme.background.ignoresSafeArea())
        .navigationTitle("Health")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: scenePhase) { await update() }
        .alert("Couldn’t Connect Health", isPresented: $requestFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Health didn’t respond. Try again in a moment.")
        }
    }

    private func update() async {
        isUnanswered = await healthKit.hasUnansweredPermissions()
        canSave = healthKit.canSaveWorkouts
    }

    private func connect() {
        Task {
            do {
                try await healthKit.requestAuthorization(userInitiated: true)
                await matches.refresh()
            } catch {
                requestFailed = true
            }
            await update()
        }
    }
}

// MARK: - Location

/// Location is optional: the Fields map uses it on the phone and the watch records routes with it. This says whether
/// it is on, and links to the switch.
private struct LocationAccessRow: View {
    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var status = CLLocationManager().authorizationStatus

    var body: some View {
        Group {
            if status == .notDetermined {
                LabeledContent("Location", value: "Asks when you use it")
            } else {
                DisclosureRow(title: String(localized: "Location"), value: isOn ? String(localized: "While using the app") : String(localized: "Off")) {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
                .accessibilityHint("Opens Settings")
                if LocationHelp.saysWatchCannotRecordRoutes(phoneAnswer: answer, isWatchAppInstalled: environment.connectivity.isWatchAppInstalled) {
                    Text("With location off here, the watch can’t record routes.")
                        .font(.footnote).foregroundStyle(Theme.secondaryLabel)
                }
            }
        }
        .onChange(of: scenePhase) { status = CLLocationManager().authorizationStatus }
    }

    private var isOn: Bool { status == .authorizedWhenInUse || status == .authorizedAlways }

    private var answer: LocationAnswer {
        if status == .notDetermined { return .notAsked }
        return isOn ? .allowed : .turnedDown
    }
}

// MARK: - Guardian consent

/// A parent or guardian's acknowledgment for youth-team players.
private struct GuardianConsentSheet: View {
    let onSubmit: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var guardianName = ""

    private var trimmedName: String { guardianName.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Parent or guardian’s name", text: $guardianName)
                        .textInputAutocapitalization(.words)
                        .textContentType(.name)
                } footer: {
                    Text("By submitting, you agree as this player’s parent or guardian that their match data may be shared with their team.")
                }
            }
            .navigationTitle("Guardian Consent")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Submit") {
                        onSubmit(trimmedName)
                        dismiss()
                    }
                    .disabled(trimmedName.isEmpty)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
