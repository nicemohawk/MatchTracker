// UploadService.swift
// MatchTracker

import Foundation
import CloudKit
import MatchTrackerKit

/// Uploads matches and fields to the backend via the Kit `APIClient`.
/// API key bootstrap ports the legacy `AppDelegate` flow: fetch the CloudKit public
/// record "default" field "apiKey", caching it in the Keychain.
@MainActor
final class UploadService: ObservableObject {
    @Published private(set) var status: String?
    @Published private(set) var isUploading = false
    /// Uploads waiting in the persistent retry queue (surfaced in Settings).
    @Published private(set) var pendingUploadCount = 0

    /// Persistent retry queue; created once an API key exists (it needs a live client).
    private var queue: UploadQueue?

    /// Shared transport circuit breaker: a run of TLS/unreachable-host failures on any path (queue
    /// flush or live relay) suspends further attempts for a cooldown, so a misconfigured endpoint
    /// isn't hammered per-fieldsChanged / per-live-tick.
    private let breaker = CircuitBreaker()

    private let settings: SettingsStore
    private let fields: FieldsModel
    private unowned let matches: MatchStore

    private var apiKey: String?
    private let deviceID: UUID

    private let defaults: UserDefaults
    private let uploadedKey = "uploadedMatchIDs"
    private let keychainKey = "apiKey"

    init(settings: SettingsStore, fields: FieldsModel, matches: MatchStore) {
        self.settings = settings
        self.fields = fields
        self.matches = matches
        self.defaults = Self.appGroupDefaults()
        self.deviceID = Self.resolveDeviceID(defaults: defaults)
        self.apiKey = KeychainHelper.string(forKey: keychainKey)
    }

    // MARK: - API key

    /// Fetch the API key from CloudKit (legacy behavior), caching to Keychain; falls back to
    /// the cached Keychain value on any failure. Best-effort — never throws to the caller.
    func bootstrapAPIKey() async {
        do {
            // Explicit identifier instead of CKContainer.default(): .default() raises an
            // uncatchable CKException (containerIdentifier nil) when entitlements are absent
            // (e.g. unsigned CI/simctl builds); the explicit form fails with a recoverable
            // error instead and we fall through to the Keychain-cached key.
            let containerID = "iCloud.\(Bundle.main.bundleIdentifier ?? "com.nicemohawk.MatchTracker")"
            let database = CKContainer(identifier: containerID).publicCloudDatabase
            let record = try await database.record(for: CKRecord.ID(recordName: "default"))
            if let key = record["apiKey"] as? String {
                apiKey = key
                KeychainHelper.set(key, forKey: keychainKey)
            }
        } catch {
            if apiKey == nil {
                apiKey = KeychainHelper.string(forKey: keychainKey)
            }
        }
    }

    private var client: APIClient? {
        guard let apiKey, !apiKey.isEmpty else { return nil }
        return APIClient(baseURL: settings.baseURL, apiKey: apiKey, deviceID: deviceID)
    }

    // MARK: - Persistent queue

    private func makeQueueIfNeeded() {
        guard queue == nil, let client else { return }
        queue = UploadQueue(directory: AppGroup.containerURL, client: client, breaker: breaker)
        pendingUploadCount = queue?.pending.count ?? 0
    }

    /// Attempt everything due in the retry queue; safe to call anytime.
    func flushQueue() async {
        makeQueueIfNeeded()
        guard let queue else { return }
        if breaker.allowsRequest() { await TeamService.tellServerAboutTeams() }
        let remaining = await queue.flush()
        pendingUploadCount = remaining
        if remaining > 0 {
            status = String(localized: "\(remaining) uploads pending retry")
        }
    }

    /// Relay one live update to the backend, best-effort (sideline dashboards).
    func relayLive(_ update: LiveMatchUpdate) {
        // Per-tick relay: skip entirely while the breaker is open so a broken endpoint isn't hit on
        // every live update.
        guard breaker.allowsRequest() else { return }
        guard let client,
              let teamCode = settings.teamCode.isEmpty ? nil : settings.teamCode else { return }
        Task {
            do {
                try await client.postLive(update, matchUUID: update.matchID ?? deviceScopedLiveMatchID, teamCode: teamCode)
                breaker.recordSuccess()
            } catch {
                breaker.recordFailure(transportLevel: CircuitBreaker.isTransportFailure(error))
                MatchLog.error("Live relay failed: \(error.localizedDescription)", category: "live")
            }
        }
    }

    /// The live endpoint keys rows by device; a stable per-session UUID groups this match's
    /// updates until the finished record replaces it.
    private lazy var deviceScopedLiveMatchID = UUID()

    // MARK: - Matches

    /// Upload matches not yet sent. Called after new records arrive.
    func autoUpload(_ summaries: [MatchSummary]) {
        // Only a team can see matches, so without one they stay on the phone.
        let pending = summaries.filter { !uploadedIDs.contains($0.id) && teamCode(for: $0) != nil }
        guard !pending.isEmpty else { return }
        Task { await upload(summaries: pending, markUploaded: true, onlyToTeams: true) }
    }

    /// Manual re-upload of a single match (ignores the uploaded set).
    func reupload(_ summary: MatchSummary) async {
        await upload(summaries: [summary], markUploaded: true)
    }

    /// Upload every known match.
    func uploadAll() async {
        await upload(summaries: matches.matches, markUploaded: true)
        await uploadFields()
    }

    private func upload(summaries: [MatchSummary], markUploaded: Bool, onlyToTeams: Bool = false) async {
        guard let client else {
            status = String(localized: "No API key yet")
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
                if breaker.allowsRequest() { await TeamService.tellServerAboutTeams() }
                let remaining = await queue.flush()
                pendingUploadCount = remaining
                status = remaining == 0
                    ? String(localized: "Uploaded \(payloads.count) matches")
                    : String(localized: "\(remaining) uploads queued for retry")
            } catch {
                status = String(localized: "Upload failed: \(error.localizedDescription)")
            }
        } else {
            // No API key yet: fall back to a direct attempt (legacy behavior).
            do {
                try await client.post(matches: payloads)
                if markUploaded { markIDs(sentIDs) }
                status = String(localized: "Uploaded \(payloads.count) matches")
            } catch {
                status = String(localized: "Upload failed: \(error.localizedDescription)")
            }
        }
    }

    /// The team a match goes to, or nil for nobody. The watch may not have heard yet that its player
    /// left a team, and a match can reach the phone long after it was played.
    private func teamCode(for summary: MatchSummary) -> String? {
        let code = TeamSharing.code(recorded: summary.record?.teamCode, chosen: settings.teamCode,
                                    chosenAt: settings.teamChosenAt, start: summary.startDate)
        guard let team = settings.teamMemberships.first(where: { $0.code == code }),
              summary.startDate >= team.joinedAt ?? .distantPast else { return nil }
        return team.code
    }

    /// Matches still waiting to go to a team this player has left stay here.
    func discardUploads(teamCode: String) {
        makeQueueIfNeeded()
        queue?.discardMatches(teamCode: teamCode)
        pendingUploadCount = queue?.pending.count ?? 0
    }

    /// Nothing waiting is sent.
    func discardAllUploads() {
        makeQueueIfNeeded()
        queue?.discardAll()
        pendingUploadCount = 0
    }

    private func buildPayload(summary: MatchSummary, detail: MatchDetailModel) -> MatchPayload {
        // Record-only matches (no HK workout / GPS route) still upload, with empty coordinates.
        let coordinates = detail.track.map { [$0.coordinate.latitude, $0.coordinate.longitude] }
        let report = detail.analytics?.workrate ?? WorkrateReport()
        let position = detail.analytics?.position
        let playerName = settings.playerName.isEmpty ? nil : settings.playerName
        return MatchPayload(
            uuid: summary.id,
            recordedAt: summary.startDate,
            coordinates: coordinates,
            events: summary.record?.events ?? [],
            fieldUUID: summary.record?.fieldID,
            teamCode: teamCode(for: summary),
            playerName: playerName,
            sportID: summary.record?.sportID,
            stats: MatchStats(report: report, position: position)
        )
    }

    // MARK: - Privacy passthroughs

    enum PrivacyError: Error { case noAPIKey }

    func postConsent(guardianName: String) async throws {
        guard let client else { throw PrivacyError.noAPIKey }
        try await client.postConsent(guardianName: guardianName)
    }

    func requestServerDeletion() async throws {
        guard let client else { throw PrivacyError.noAPIKey }
        try await client.requestDeletion()
    }

    // MARK: - Fields

    func uploadFields() async {
        guard settings.contributeDetectedFields else { return }
        guard let client else { status = String(localized: "No API key yet"); return }
        let toUpload = fields.fields
        guard !toUpload.isEmpty else { return }
        makeQueueIfNeeded()
        if let queue {
            try? queue.enqueue(fields: toUpload)
            pendingUploadCount = await queue.flush()
        } else {
            do {
                try await client.post(fields: toUpload)
            } catch {
                status = String(localized: "Field upload failed: \(error.localizedDescription)")
            }
        }
    }

    /// Contribute on-device satellite-detected pitches to the community field database as
    /// low-confidence seeds. Enqueues through the persistent queue WITHOUT touching the personal
    /// field list, and only when the user has opted in. Best-effort — failures survive in the
    /// queue and retry later.
    func contributeSeeds(_ seeds: [FieldModel]) async {
        guard settings.contributeDetectedFields else { return }
        guard !seeds.isEmpty else { return }
        makeQueueIfNeeded()
        guard let queue else { return }
        do {
            try queue.enqueue(fields: seeds)
            pendingUploadCount = await queue.flush()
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

    private static func resolveDeviceID(defaults: UserDefaults) -> UUID {
        if let string = defaults.string(forKey: "deviceID"), let id = UUID(uuidString: string) {
            return id
        }
        let id = UUID()
        defaults.set(id.uuidString, forKey: "deviceID")
        return id
    }
}
