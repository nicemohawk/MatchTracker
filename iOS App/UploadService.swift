// UploadService.swift
// MatchTracker

import Foundation
import MatchTrackerKit

/// Uploads matches and fields to the backend via the Kit `APIClient`.
/// Calls go out through `DeviceRegistration.registrar`, which carries this device's secret.
@MainActor
final class UploadService: ObservableObject {
    @Published private(set) var status: String?
    @Published private(set) var isUploading = false
    /// Uploads waiting in the persistent retry queue (surfaced in Settings).
    @Published private(set) var pendingUploadCount = 0
    /// Uploads the server refused. They stay on the phone and aren't sent again until the app is updated.
    @Published private(set) var refusedUploadCount = 0

    /// What a waiting deletion of the server data is doing, for the screens that say so.
    @Published private(set) var deletionHold = ServerDataDeletion.Hold.none
    /// An earlier request to delete server data was given up on without the server's answer.
    @Published private(set) var isDeletionNotConfirmed = false

    /// Persistent retry queue; created once an API key exists (it needs a live client).
    private var queue: UploadQueue?

    /// Deleting the player's server data. Its marker holds uploads and registration until the server has answered.
    private var serverDeletion: ServerDataDeletion?

    /// Shared transport circuit breaker: a run of TLS/unreachable-host failures on any path (queue
    /// flush or live relay) suspends further attempts for a cooldown, so a misconfigured endpoint
    /// isn't hammered per-fieldsChanged / per-live-tick.
    private let breaker = CircuitBreaker()

    private let settings: SettingsStore
    private let fields: FieldsModel
    private unowned let matches: MatchStore

    private let defaults: UserDefaults
    private let uploadedKey = "uploadedMatchIDs"

    init(settings: SettingsStore, fields: FieldsModel, matches: MatchStore) {
        self.settings = settings
        self.fields = fields
        self.matches = matches
        self.defaults = Self.appGroupDefaults()
        // The id exists from first launch, for the watch and widgets as well as the backend.
        _ = DeviceRegistration.credentials.deviceID
        refreshDeletionState()
        // The shared key older builds fetched from CloudKit: the server no longer takes it.
        KeychainHelper.remove(forKey: "apiKey")
        teamCodeObserver = NotificationCenter.default.addObserver(forName: .teamCodeMigrated, object: nil, queue: .main) { [weak self] note in
            guard let old = note.userInfo?["oldCode"] as? String, let new = note.userInfo?["newCode"] as? String else { return }
            MainActor.assumeIsolated { self?.replaceQueuedTeamCode(old, with: new) }
        }
        fieldSharingObserver = NotificationCenter.default.addObserver(forName: .fieldSharingTurnedOff, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.discardQueuedFields() }
        }
    }

    private var fieldSharingObserver: NSObjectProtocol?

    /// The player stopped sharing: field outlines already queued don't go.
    private func discardQueuedFields() {
        makeQueueIfNeeded()
        queue?.discard(kind: .fields)
        updateCounts()
    }

    private func updateCounts() {
        pendingUploadCount = queue?.retryableCount ?? 0
        refusedUploadCount = queue?.refusedCount ?? 0
    }

    /// Whether a request to delete the server data has gone unanswered. Nothing is sent meanwhile.
    private var isHoldingForServerDeletion: Bool {
        ServerDataDeletion.isPending(in: defaults)
    }

    private static func isRevoked(_ error: Error) -> Bool {
        if case DeviceRegistrationError.revoked = error { return true }
        return false
    }

    private var teamCodeObserver: NSObjectProtocol?

    /// Matches still waiting go to the team's new code.
    private func replaceQueuedTeamCode(_ oldCode: String, with newCode: String) {
        makeQueueIfNeeded()
        queue?.replaceTeamCode(oldCode, with: newCode)
    }

    // MARK: - Device registration

    /// Gets this device its secret at launch, so the first team call doesn't wait for it. Best-effort.
    func registerDevice() async {
        guard DeviceRegistration.isSendingPermitted else { return }
        await finishPendingServerDeletion()
        // After a deletion the device is registered again when the player next uses a team.
        guard !isHoldingForServerDeletion, !ServerDataDeletion.awaitsTeamUse(in: defaults) else { return }
        #if DEBUG
        if TeamService.usesNoNetwork { return }
        #endif
        do {
            try await DeviceRegistration.registrar.ensureRegistered()
        } catch DeviceRegistrationError.unsupported {
            // Nothing to try on this device; everything but teams works without.
        } catch DeviceRegistrationError.revoked {
            // Nothing more to try, ever: teams and uploads stay off and the rest keeps working.
        } catch DeviceRegistrationError.notPermitted {
            // The player hasn't said they're 13 or over: nothing is sent.
        } catch {
            MatchLog.error("Device registration failed: \(error.localizedDescription)", category: "register")
        }
    }

    /// Nil where this device can't register, so nothing is queued that could never be sent.
    private var client: DeviceRegistrar? {
        DeviceRegistration.registrar.canRegister ? DeviceRegistration.registrar : nil
    }

    /// Whether the deletion in progress was asked for by the player's tap just now.
    private static let isPlayerAskingNow = LockedBoolean()

    /// For the request to delete the server data, which a waiting deletion doesn't stop: the device
    /// has to be able to attest and the player to have said they're 13 or over.
    private var deletionClient: DeviceRegistrar? {
        DeviceRegistration.registrar.canRequestServerDeletion ? DeviceRegistration.registrar : nil
    }

    // MARK: - Persistent queue

    private func makeQueueIfNeeded() {
        guard queue == nil, let client = deletionClient else { return }
        let queue = UploadQueue(directory: AppGroup.containerURL, client: client, breaker: breaker,
                                isAllowed: { [defaults] kind in kind != .fields || SettingsStore.sharesFields(in: defaults) })
        self.queue = queue
        serverDeletion = ServerDataDeletion(defaults: defaults, queue: queue, deviceID: { DeviceRegistration.credentials.deviceID }) { [defaults] in
            try await client.requestServerDeletion(askedBy: ServerDataDeletion.askingDeviceID(in: defaults),
                                                   ignoringBackoff: Self.isPlayerAskingNow.value)
        }
        updateCounts()
    }

    func refreshDeletionState() {
        deletionHold = ServerDataDeletion.hold(in: defaults, currentDeviceID: DeviceRegistration.credentials.deviceID)
        isDeletionNotConfirmed = ServerDataDeletion.isNotConfirmed(in: defaults)
    }

    /// The player gave up waiting for a deletion the server can't answer: the hold ends as after a
    /// deletion, and nothing is sent until the player next uses a team. Never says it was deleted.
    /// A phone whose own id the server refuses becomes a new device; a restored one already is.
    func stopWaitingForServerDeletion() async {
        makeQueueIfNeeded()
        defer { refreshDeletionState() }
        await serverDeletion?.stopWaiting { await DeviceRegistration.registrar.startAsNewDevice(insteadOf: $0) }
    }

    /// If the app was closed while a deletion was waiting for the server, asks again before anything is sent.
    private func finishPendingServerDeletion() async {
        defer { refreshDeletionState() }
        guard isHoldingForServerDeletion else { return }
        makeQueueIfNeeded()
        guard await serverDeletion?.finishIfPending() != nil else { return }
        forgetServerView()
        SystemSurfaces.erase()
        for membership in settings.teamMemberships { AppEnvironment.current?.leaveTeam(membership.code) }
        settings.leftTeams = []
    }

    /// The server has deleted: what this phone remembers it telling the server is no longer so.
    private func forgetServerView() {
        pendingUploadCount = 0
        refusedUploadCount = 0
        settings.confirmedTeams = []
        NotificationCenter.default.post(name: .serverIdentityForgotten, object: nil)
        defaults.removeObject(forKey: uploadedKey)
        // Usage counts start over under a new random id the next launch (see `TelemetryDeckAnalytics.stop`).
        TelemetryDeckAnalytics.stop()
    }

    /// Attempt everything due in the retry queue; safe to call anytime.
    func flushQueue() async {
        await finishPendingServerDeletion()
        guard !isHoldingForServerDeletion else { return }
        makeQueueIfNeeded()
        guard let queue else { return }
        if breaker.allowsRequest() { await TeamService.tellServerAboutTeams() }
        let remaining = await queue.flush()
        updateCounts()
        if await DeviceRegistration.registrar.isRevoked {
            status = TeamService.explain(DeviceRegistrationError.revoked)
        } else if remaining > 0 {
            status = String(localized: "\(remaining) uploads pending retry")
        }
    }

    /// Relay one live update to the backend, best-effort (sideline dashboards).
    func relayLive(_ update: LiveMatchUpdate) {
        // Per-tick relay: skip entirely while the breaker is open so a broken endpoint isn't hit on
        // every live update.
        guard breaker.allowsRequest(), !isHoldingForServerDeletion else { return }
        guard let client,
              let teamCode = settings.teamCode.isEmpty ? nil : settings.teamCode,
              settings.team(teamCode)?.isPending != true,
              liveRelayPausedUntil[teamCode].map({ $0 < Date() }) ?? true else { return }
        guard let first = liveRelay.offer(update) else { return }
        Task { await sendLive(first, client: client, teamCode: teamCode) }
    }

    /// One request at a time: while this is in flight only the newest update that arrives is kept, and
    /// it goes next, so a slow connection never stacks tasks up or delivers an older state late.
    private func sendLive(_ first: LiveMatchUpdate, client: DeviceRegistrar, teamCode: String) async {
        var current: LiveMatchUpdate? = first
        while let update = current {
            do {
                let matchUUID = update.matchID ?? deviceScopedLiveMatchID
                try await client.perform { try await $0.postLive(update, matchUUID: matchUUID, teamCode: teamCode) }
                breaker.recordSuccess()
                current = liveRelay.finished()
            } catch APIError.teamSubscriptionRequired {
                // The team doesn't have Team, so nobody there can watch. Ask again in a while, not every tick.
                liveRelayPausedUntil[teamCode] = Date().addingTimeInterval(300)
                TeamService.teamIsLocked(teamCode)
                liveRelay.cancel()
                current = nil
            } catch {
                breaker.recordFailure(transportLevel: CircuitBreaker.isTransportFailure(error))
                MatchLog.error("Live relay failed: \(error.localizedDescription)", category: "live")
                // The next tick brings a newer state; this one isn't worth a retry.
                liveRelay.cancel()
                current = nil
            }
        }
    }

    private var liveRelay = NewestWinsRelay<LiveMatchUpdate>()

    /// Teams the server said have no Team, so there's no point telling them about a live match yet.
    private var liveRelayPausedUntil: [String: Date] = [:]

    /// The live endpoint keys rows by device; a stable per-session UUID groups this match's
    /// updates until the finished record replaces it.
    private lazy var deviceScopedLiveMatchID = UUID()

    // MARK: - Matches

    /// Upload matches not yet sent. Called after new records arrive.
    func autoUpload(_ summaries: [MatchSummary]) {
        guard DeviceRegistration.isSendingPermitted, !isHoldingForServerDeletion else { return }
        // Only a team can see matches, so without one they stay on the phone.
        let pending = summaries.filter { !uploadedIDs.contains($0.id) && teamCode(for: $0) != nil }
        guard !pending.isEmpty else { return }
        Task { await upload(summaries: pending, markUploaded: true, onlyToTeams: true) }
    }

    /// Manual re-upload of a single match (ignores the uploaded set).
    func reupload(_ summary: MatchSummary) async {
        await upload(summaries: [summary], markUploaded: true, onlyToTeams: true)
    }

    /// Upload every known match.
    func uploadAll() async {
        await upload(summaries: matches.matches, markUploaded: true, onlyToTeams: true)
        await uploadFields()
    }

    private func upload(summaries: [MatchSummary], markUploaded: Bool, onlyToTeams: Bool = false) async {
        let discardCount = discardedAllUploadsCount
        let deletionCount = ServerDataDeletion.requestCount(in: defaults)
        guard !isHoldingForServerDeletion else { return }
        guard let client else {
            status = String(localized: "Teams aren't available on this device")
            return
        }
        guard !summaries.isEmpty else { return }
        isUploading = true
        defer { isUploading = false }

        var payloads: [MatchPayload] = []
        var sentIDs: [UUID] = []
        for summary in summaries {
            let detail = matches.detailModel(for: summary)
            await detail.load()
            // An unreadable match would upload as an empty one; it isn't marked, so it's tried again.
            guard detail.state == .loaded else { continue }
            payloads.append(buildPayload(summary: summary, detail: detail))
            sentIDs.append(summary.id)
        }

        // Loading takes a while, and the player may have left the team meanwhile.
        for (index, summary) in summaries.filter({ sentIDs.contains($0.id) }).enumerated().reversed() {
            payloads[index].teamCode = teamCode(for: summary)
            if onlyToTeams, payloads[index].teamCode == nil {
                payloads.remove(at: index)
                sentIDs.remove(at: index)
            }
        }
        guard !payloads.isEmpty else { status = String(localized: "Nothing to upload"); return }
        // Loading takes a while: if the player deleted their server data meanwhile, nothing is queued now.
        guard discardCount == discardedAllUploadsCount, deletionCount == ServerDataDeletion.requestCount(in: defaults),
              !isHoldingForServerDeletion else { return }

        // Route through the persistent queue: an immediate flush sends them now when the network
        // cooperates, and anything that fails survives relaunches and retries with backoff.
        makeQueueIfNeeded()
        if let queue {
            do {
                for payload in payloads {
                    try queue.enqueue(match: payload)
                }
                if markUploaded { markIDs(sentIDs) }
                // A team only takes matches from its members.
                if breaker.allowsRequest(), !isHoldingForServerDeletion { await TeamService.tellServerAboutTeams() }
                let remaining = await queue.flush()
                updateCounts()
                // What the server turned away isn't uploaded, whatever the queue now holds.
                let refused = queue.pending.filter { upload in upload.refusal != nil && sentIDs.contains(upload.id) }.count
                status = if remaining > 0 {
                    String(localized: "\(remaining) uploads queued for retry")
                } else if refused > 0 {
                    String(localized: "The server refused \(refused) of \(payloads.count) matches")
                } else {
                    String(localized: "Uploaded \(payloads.count) matches")
                }
            } catch {
                status = Self.isRevoked(error) ? TeamService.explain(error) : String(localized: "Upload failed: \(error.localizedDescription)")
            }
        } else {
            // Nothing queued: send directly.
            do {
                try await client.perform { try await $0.post(matches: payloads) }
                if markUploaded { markIDs(sentIDs) }
                status = String(localized: "Uploaded \(payloads.count) matches")
            } catch {
                status = Self.isRevoked(error) ? TeamService.explain(error) : String(localized: "Upload failed: \(error.localizedDescription)")
            }
        }
    }

    /// The team a match goes to, or nil for nobody. The watch may not have heard yet that its player
    /// left a team, and a match can reach the phone long after it was played.
    private func teamCode(for summary: MatchSummary) -> String? {
        let code = TeamSharing.code(recorded: summary.record?.teamCode, chosen: settings.teamCode,
                                    chosenAt: settings.teamChosenAt, start: summary.startDate)
        // Nothing goes to a team that hasn't let this player in.
        guard let team = settings.teamMemberships.first(where: { $0.code == code && !$0.isPending }),
              summary.startDate >= team.joinedAt ?? .distantPast else { return nil }
        return team.code
    }

    /// Matches still waiting to go to a team this player has left stay here.
    func discardUploads(teamCode: String) {
        makeQueueIfNeeded()
        queue?.discardMatches(teamCode: teamCode)
        updateCounts()
    }

    /// Nothing waiting is sent.
    func discardAllUploads() {
        discardedAllUploadsCount += 1
        makeQueueIfNeeded()
        queue?.discardAll()
        updateCounts()
    }

    /// Counts the times everything was discarded, so an upload that was being prepared can tell.
    private var discardedAllUploadsCount = 0

    private func buildPayload(summary: MatchSummary, detail: MatchDetailModel) -> MatchPayload {
        let report = detail.analytics?.workrate ?? WorkrateReport()
        let position = detail.analytics?.position
        let playerName = settings.playerName.isEmpty ? nil : settings.playerName
        return MatchPayload(
            uuid: summary.id,
            recordedAt: summary.startDate,
            events: summary.record?.events ?? [],
            fieldUUID: summary.record?.fieldID,
            teamCode: teamCode(for: summary),
            playerName: playerName,
            sportID: summary.record?.sportID,
            stats: MatchStats(report: report, position: position, fieldSource: detail.analytics?.fieldSource)
        )
    }

    // MARK: - Privacy passthroughs

    enum PrivacyError: Error { case unavailableOnThisDevice }

    func postConsent(guardianName: String) async throws {
        guard let client else { throw PrivacyError.unavailableOnThisDevice }
        try await client.perform { try await $0.postConsent(guardianName: guardianName) }
    }

    func exportServerData() async throws -> Data {
        guard let client else { throw PrivacyError.unavailableOnThisDevice }
        return try await client.perform(requiringSameDevice: true) { try await $0.exportData() }
    }

    /// Nothing is sent from the moment this is asked: a queued upload landing after the server has
    /// deleted would put the data back, so a marker is written first and holds uploads and registration
    /// even if the app is closed (see `ServerDataDeletion`). When it's done, whatever was waiting is
    /// discarded from the start. Until the server answers, whatever happens, nothing else is sent and it
    /// is asked again at the next launch.
    @discardableResult
    func requestServerDeletion() async throws -> ServerDataDeletion.Outcome {
        guard deletionClient != nil else { throw PrivacyError.unavailableOnThisDevice }
        makeQueueIfNeeded()
        guard let serverDeletion else { throw PrivacyError.unavailableOnThisDevice }
        // The player's own tap isn't held back by the wait an earlier failure left (once per tap).
        Self.isPlayerAskingNow.value = true
        defer { Self.isPlayerAskingNow.value = false }
        // Analytics stops as soon as the player asks, not when the server answers.
        TelemetryDeckAnalytics.stop()
        defer { refreshDeletionState() }
        let outcome = try await serverDeletion.run()
        discardAllUploads()
        forgetServerView()
        return outcome
    }

    /// Whether the server hasn't yet answered the player's request to delete.
    var isServerDeletionPending: Bool { isHoldingForServerDeletion }

    // MARK: - Fields

    func uploadFields() async {
        guard DeviceRegistration.isSendingPermitted, settings.contributeDetectedFields, !isHoldingForServerDeletion else { return }
        guard let client else { status = String(localized: "Teams aren't available on this device"); return }
        let toUpload = fields.fields
        guard !toUpload.isEmpty else { return }
        makeQueueIfNeeded()
        if let queue {
            try? queue.enqueue(fields: toUpload)
            _ = await queue.flush()
            updateCounts()
        } else {
            do {
                try await client.perform { try await $0.post(fields: toUpload) }
            } catch {
                status = Self.isRevoked(error) ? TeamService.explain(error) : String(localized: "Field upload failed: \(error.localizedDescription)")
            }
        }
    }

    /// Contribute on-device satellite-detected pitches to the community field database as
    /// low-confidence seeds. Enqueues through the persistent queue WITHOUT touching the personal
    /// field list, and only when the user has opted in. Best-effort — failures survive in the
    /// queue and retry later.
    func contributeSeeds(_ seeds: [FieldModel]) async {
        // Nothing is queued while a deletion waits, or after one until the player uses a team.
        guard DeviceRegistration.isSendingPermitted, settings.contributeDetectedFields,
              ServerDataDeletion.allowsSending(in: defaults, isServerDeletion: false) else { return }
        guard !seeds.isEmpty else { return }
        makeQueueIfNeeded()
        guard let queue else { return }
        do {
            try queue.enqueue(fields: seeds)
            _ = await queue.flush()
            updateCounts()
        } catch {
            MatchLog.error("Seed contribution failed: \(error.localizedDescription)", category: "seed")
        }
    }

    // MARK: - Uploaded set

    private var uploadedIDs: Set<UUID> {
        let strings = defaults.stringArray(forKey: uploadedKey) ?? []
        return Set(strings.compactMap(UUID.init))
    }

    private func markIDs(_ ids: [UUID]) {
        var set = uploadedIDs
        ids.forEach { set.insert($0) }
        defaults.set(set.map(\.uuidString), forKey: uploadedKey)
    }

    /// App-group `UserDefaults`, or `.standard` if the suite can't be opened (entitlement not
    /// granted). The fallback quietly diverges from the watch/widgets, so make it loud in DEBUG.
    private static func appGroupDefaults() -> UserDefaults {
        if let defaults = UserDefaults(suiteName: AppGroup.identifier) {
            return defaults
        }
        #if DEBUG
        MatchLog.error("UserDefaults(suiteName: \(AppGroup.identifier)) is nil — falling back to .standard; uploaded-set and deviceID will diverge from the shared container.", category: "appgroup")
        #endif
        return .standard
    }
}

/// A flag read from the deletion's request while the tap that set it is still waiting.
private final class LockedBoolean: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false
    var value: Bool {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
