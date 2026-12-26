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
    /// What to say about matches waiting for their team to take this device, by team code.
    @Published private(set) var heldMatchesMessages: [String: HeldMatchesMessage] = [:]
    private var heldMatches: [String: (state: UploadTeamState, count: Int)] = [:]

    /// What is held for a team, whichever of its codes the matches carry.
    func heldMessage(for membership: TeamMembership) -> HeldMatchesMessage? {
        HeldMatchesMessage.message(forTeam: membership, held: heldMatches, aliases: settings.teamAliases)
    }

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
    /// The one place the marks of matches sent are changed, from the main thread and the queue alike.
    private let marks: UploadedMatchMarks

    init(settings: SettingsStore, fields: FieldsModel, matches: MatchStore) {
        self.settings = settings
        self.fields = fields
        self.matches = matches
        self.defaults = Self.appGroupDefaults()
        let markedDefaults = defaults, markedKey = uploadedKey
        marks = UploadedMatchMarks(read: { markedDefaults.stringArray(forKey: markedKey) ?? [] },
                                   write: { markedDefaults.set($0, forKey: markedKey) })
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
        heldMatches = queue?.heldMatches ?? [:]
        heldMatchesMessages = heldMatches.compactMapValues { HeldMatchesMessage.message(for: $0.state, count: $0.count) }
        var leftNames = settings.leftTeamNames
        leftNames.keepOnly(heldCodes: heldMatchesMessages.keys)
        if leftNames != settings.leftTeamNames { settings.leftTeamNames = leftNames }
    }

    /// Where this device stands with a team: a match tagged with it goes only while it is an active member.
    nonisolated private static func uploadState(of code: String) -> UploadTeamState {
        let settings = SettingsStore.shared
        return UploadTeamState.standing(ofTeam: code, memberships: settings.teamMemberships, aliases: settings.teamAliases,
                                        confirmed: settings.confirmedTeams, ended: settings.endedTeams, rejoin: settings.teamRejoin)
    }

    /// Names this device's membership of a team, which changes when the team is joined again or the id changes.
    nonisolated private static func membershipToken(of code: String) -> String? {
        let settings = SettingsStore.shared
        let key = settings.teamAliases[code] ?? code
        let joined = (settings.teamMemberships.first { $0.code == key } ?? settings.teamMemberships.first { $0.code == code })?.joinedAt
        return "\(DeviceRegistration.credentials.deviceID?.uuidString ?? "")|\(joined?.timeIntervalSince1970 ?? 0)"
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
        } catch let error as DeviceRegistrationError where error == .stopped || error == .updateNeeded {
            // Remembered across launches; the player asks again (Try Again). Uploads stay queued.
            status = TeamService.explain(error)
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
                                isAllowed: { [defaults] kind in kind != .fields || SettingsStore.sharesFields(in: defaults) },
                                teamState: { Self.uploadState(of: $0) },
                                // Stored without its team: the membership isn't confirmed, so it is joined again first.
                                didComeBackUntagged: { code in
                                    let key = SettingsStore.shared.teamAliases[code] ?? code
                                    SettingsStore.shared.changeConfirmedTeams { $0.removeAll { $0 == key } }
                                },
                                reissueField: { [weak self] id, newID in
                                    await MainActor.run {
                                        guard let self, let renewed = self.fields.reissueUUID(of: id, as: newID) else { return nil }
                                        self.matches.replaceFieldID(id, with: renewed.id)
                                        return renewed
                                    }
                                },
                                didDropMatch: { [marks] id in
                                    // No longer marked as sent: a later join sends it under the usual rules.
                                    marks.unmark([id])
                                },
                                membershipToken: { Self.membershipToken(of: $0) })
        self.queue = queue
        // A match deleted while there was no queue, or by an earlier build, goes before anything can flush.
        queue.discardDeletedMatches { [matches] in matches.isDeleted(id: $0) }
        // A launch after a crash between saving a renamed field and deleting the old one keeps the new one.
        let reissues = queue.fieldReissues
        fields.dropReissuedOriginals(reissues)
        for (old, new) in reissues { matches.replaceFieldID(old, with: new) }
        // A field missing from a list that isn't complete is not one that was deleted.
        Task { [fields] in
            guard await fields.isComplete else { return }
            await queue.finishInterruptedReissues(fieldIDs: Set(await fields.fields.map(\.id)))
        }
        settings.recordEarlierBuildEndingsOnce(queuedTeamCodes: queue.queuedMatchTeamCodes)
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
        let idBefore = DeviceRegistration.credentials.deviceID
        let marksBefore = settings.teamRejoin
        await serverDeletion?.stopWaiting { await DeviceRegistration.registrar.startAsNewDevice(insteadOf: $0) }
        // What was announced before the player asked to delete is never sent. Matches played during the wait were not
        // offered either, as before the list existed.
        matchesToOffer = []
        idsHeldByUploads = []
        // Giving up on a deletion is not a new phone: only what this change marked goes. Nothing goes when the id stayed.
        if TeamRejoin.clearsMarksAfterStoppingWaiting(idBefore: idBefore, idAfter: DeviceRegistration.credentials.deviceID) {
            settings.changeTeamRejoin { $0.undoMarks(addedSince: marksBefore) }
        }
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
        // The leaving above saved the names again.
        settings.leftTeamNames.forgetAll()
    }

    /// The server has deleted: what this phone remembers it telling the server is no longer so.
    private func forgetServerView() {
        // The server has erased this id: nothing may bring it back, so the next ask makes a new one.
        DeviceRegistration.credentials.forgetIdentity()
        matchesToOffer = []
        idsHeldByUploads = []
        pendingUploadCount = 0
        refusedUploadCount = 0
        settings.confirmedTeams = []
        settings.openTeamChoice = nil
        settings.chosenBeforeWaiting = ""
        settings.changeTeamRejoin { $0.forgetAll() }
        settings.leftTeamNames.forgetAll()
        NotificationCenter.default.post(name: .serverIdentityForgotten, object: nil)
        marks.removeAll()
        // Usage counts start over under a new random id the next launch (see `TelemetryDeckAnalytics.stop`).
        TelemetryDeckAnalytics.stop()
    }

    /// Attempt everything due in the retry queue; safe to call anytime.
    func flushQueue() async {
        await finishPendingServerDeletion()
        guard !isHoldingForServerDeletion else { return }
        makeQueueIfNeeded()
        guard let queue else { return }
        let held = Set(queue.heldMatches.keys)
        if breaker.allowsRequest() { await TeamService.tellServerAboutTeams() }
        // A team that has taken this device since: what waited for it is due now.
        for code in held where Self.uploadState(of: code) == .active { queue.release(teamCode: code) }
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
        guard let client, let teamCode = liveTeamCode(for: update), liveStep(for: teamCode) != .wait,
              let first = liveRelay.offer(update) else { return }
        Task { await sendLive(first, client: client) }
    }

    /// The team that sees this match live: the one it will go to when it's finished. Choosing nobody stops it at once.
    func liveTeamCode(for update: LiveMatchUpdate) -> String? {
        let start = update.matchStart ?? update.timestamp.addingTimeInterval(-update.elapsed)
        guard !settings.teamCode.isEmpty, let code = teamCode(recorded: update.teamCode, start: start, end: update.timestamp),
              settings.team(code)?.isPending != true else { return nil }
        return code
    }

    private func liveStep(for teamCode: String) -> LiveUpdateGate.Step {
        liveUpdateGate.step(for: teamCode, known: TeamService.knownFeatures?(teamCode), now: Date())
    }

    /// One request at a time: while this is in flight only the newest update that arrives is kept, and
    /// it goes next, so a slow connection never stacks tasks up or delivers an older state late. For the first 30
    /// seconds of asking the server about the team, none is kept.
    private func sendLive(_ first: LiveMatchUpdate, client: DeviceRegistrar) async {
        var current: LiveMatchUpdate? = first
        while let update = current {
            // Asked for each: the one that waited may be the next match's, and the player may have left the team.
            guard let teamCode = liveTeamCode(for: update) else { return liveRelay.cancel() }
            switch liveStep(for: teamCode) {
            case .send: break
            case .wait: return liveRelay.cancel()
            case .ask:
                liveUpdateGate.asked(about: teamCode, at: Date(), answered: false)
                let answered = await TeamService.askForFeatures?(teamCode) ?? false
                liveUpdateGate.asked(about: teamCode, at: Date(), answered: answered)
                // From the start: the player may have left the team or picked nobody meanwhile.
                continue
            }
            do {
                let matchUUID = update.matchID ?? deviceScopedLiveMatchID
                try await client.perform { try await $0.postLive(update, matchUUID: matchUUID, teamCode: teamCode) }
                breaker.recordSuccess()
                current = liveRelay.finished()
            } catch APIError.teamSubscriptionRequired {
                // The team doesn't have Team, so nobody there can watch. Ask again in a while, not every tick.
                liveUpdateGate.asked(about: teamCode, at: Date())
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

    private var liveUpdateGate = LiveUpdateGate()

    /// The live endpoint keys rows by device; a stable per-session UUID groups this match's
    /// updates until the finished record replaces it.
    private lazy var deviceScopedLiveMatchID = UUID()

    // MARK: - Matches

    /// Upload matches not yet sent. Called after new records arrive.
    func autoUpload(_ summaries: [MatchSummary]) {
        guard DeviceRegistration.isSendingPermitted, !isHoldingForServerDeletion else { return }
        // Only a team can see matches, so without one they stay on the phone.
        // One that an upload is being made for is left to it: the age answer must not send a match twice.
        let candidates = summaries.filter { !beingOffered.contains($0.id) }
        let pending = candidates.filter { !uploadedIDs.contains($0.id) && teamCode(for: $0) != nil }
        // Done with: sent already, or for no team.
        matchesToOffer.subtract(candidates.map(\.id).filter { id in !pending.contains { $0.id == id } })
        guard !pending.isEmpty else { return }
        beingOffered.formUnion(pending.map(\.id))
        Task {
            await upload(summaries: pending, markUploaded: true, onlyToTeams: true)
            beingOffered.subtract(pending.map(\.id))
        }
    }

    /// Matches an upload is being made for, so a refresh that comes meanwhile doesn't offer them a second time.
    private var beingOffered: Set<UUID> = []

    /// Matches that arrived from the watch and are not queued yet: Health had stopped sharing them, the app was closed
    /// before they were offered, the watch's record was missing, or sending wasn't possible. Offered again after each refresh until each is queued
    /// or turns out to go to no team. (The key keeps the name it had when it held only the first case.)
    private var matchesToOffer: Set<UUID> {
        get { Set((defaults.stringArray(forKey: "matchesWaitingForHealth") ?? []).compactMap(UUID.init(uuidString:))) }
        set { if newValue != matchesToOffer { defaults.set(newValue.map(\.uuidString), forKey: "matchesWaitingForHealth") } }
    }

    /// A match the phone moved to its workout's id is still to be offered, under the new id.
    func matchMoved(from oldID: UUID, to newID: UUID) {
        matchesToOffer = MatchesToOffer.moving(matchesToOffer, from: oldID, to: newID, held: idsHeldByUploads, sent: uploadedIDs)
        if uploadsLoadingDetails > 0 { idsMovedWhileLoading.insert(oldID) }
    }

    /// Uploads that are loading match details now, and the ids matches left while they did: an upload that began
    /// with the old id doesn't send it, the entry under the new id is offered at the next refresh.
    private var uploadsLoadingDetails = 0
    private var idsMovedWhileLoading: Set<UUID> = []
    /// The ids the running uploads hold, from when they begin loading until none is running.
    private var idsHeldByUploads: Set<UUID> = []

    /// Written down before a match is announced as new, so it is still offered if nothing came of it this time.
    func rememberToOffer(_ summaries: [MatchSummary]) {
        matchesToOffer.formUnion(summaries.map(\.id))
    }

    /// Offers the matches still waiting once more. One attempt for each refresh.
    func sendMatchesReadableAgain() {
        guard !matchesToOffer.isEmpty, !isUploading else { return }
        let waiting = matchesToOffer
        let listed = matches.matches.filter { waiting.contains($0.id) && !beingOffered.contains($0.id) }
        matchesToOffer = MatchesToOffer.stillToOffer(waiting: waiting, sent: uploadedIDs,
                                                     deleted: Set(listed.filter(matches.isDeleted).map(\.id)),
                                                     notForATeam: Set(listed.filter { teamCode(for: $0) == nil }.map(\.id)))
        autoUpload(listed.filter { matchesToOffer.contains($0.id) })
    }

    /// Matches recorded for a team the player has stayed on are sent again: they were marked sent to a team
    /// the phone had left. The queue holds them until the team has this device.
    func requeueMatches(team: DeviceTeam, leftAs: String) {
        let ids = TeamMatchRequeue.matchesToSendAgain(matches.matches.map { ($0.id, $0.record?.teamCode) }, team: team,
                                                      leftAs: leftAs, aliases: settings.teamAliases)
        marks.unmark(ids)
        autoUpload(matches.matches)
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
        let waiting = Set(summaries.filter {
            MatchesToOffer.waitsForItsRecord(isOurs: $0.isOurs, record: $0.record,
                                             end: $0.workout?.endDate ?? $0.startDate.addingTimeInterval($0.duration))
        }.map(\.id))
        // Offered again after each refresh, until the record is there or the day is over.
        matchesToOffer.formUnion(waiting)
        let summaries = summaries.filter { !waiting.contains($0.id) }
        guard !summaries.isEmpty else { return }
        isUploading = true
        defer { isUploading = false }

        var payloads: [MatchPayload] = []
        var sentIDs: [UUID] = []
        var missingRoute: [UUID] = []
        uploadsLoadingDetails += 1
        idsHeldByUploads.formUnion(summaries.map(\.id))
        for summary in summaries {
            let detail = matches.detailModel(for: summary)
            await detail.load()
            // An unreadable match would upload as an empty one. It isn't marked, and one that was announced stays on
            // `matchesToOffer`, so it is tried again after the next refresh; one that wasn't is not tried again by itself.
            guard detail.state == .loaded else { continue }
            guard await !matches.isMissingRoute(detail) else {
                missingRoute.append(summary.id)
                continue
            }
            payloads.append(buildPayload(summary: summary, detail: detail))
            sentIDs.append(summary.id)
        }

        uploadsLoadingDetails -= 1
        let movedWhileLoading = idsMovedWhileLoading
        if uploadsLoadingDetails == 0 {
            idsMovedWhileLoading = []
            idsHeldByUploads = []
        }
        missingRoute = MatchesToOffer.stillTheSameMatch(missingRoute, movedAway: movedWhileLoading).filter { !matches.isDeleted(id: $0) }
        // Kept to be offered again, unless the player asked for their server data to go while the details loaded:
        // that cleared the list for good.
        if discardCount == discardedAllUploadsCount, deletionCount == ServerDataDeletion.requestCount(in: defaults), !isHoldingForServerDeletion {
            matchesToOffer.formUnion(missingRoute)
        }
        // Loading takes a while, and the player may have left the team meanwhile.
        for (index, summary) in summaries.filter({ sentIDs.contains($0.id) }).enumerated().reversed() {
            payloads[index].teamCode = teamCode(for: summary)
            if onlyToTeams, payloads[index].teamCode == nil {
                payloads.remove(at: index)
                sentIDs.remove(at: index)
                matchesToOffer.remove(summary.id)
            }
        }
        // Loading takes a while, and a match may have moved to its workout's id meanwhile: the entry under that id is offered later.
        for (index, summary) in summaries.filter({ sentIDs.contains($0.id) }).enumerated().reversed() where movedWhileLoading.contains(summary.id) {
            payloads.remove(at: index)
            sentIDs.remove(at: index)
        }
        // Loading takes a while, and the player may have deleted a match meanwhile.
        for (index, summary) in summaries.filter({ sentIDs.contains($0.id) }).enumerated().reversed() where matches.isDeleted(summary) {
            payloads.remove(at: index)
            sentIDs.remove(at: index)
            matchesToOffer.remove(summary.id)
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
        teamCode(recorded: summary.record?.teamCode, start: summary.startDate,
                 end: summary.workout?.endDate ?? summary.record?.endDate ?? summary.startDate.addingTimeInterval(summary.duration),
                 isMissingEvents: summary.record?.isMissingEvents ?? false)
    }

    private func teamCode(recorded: String?, start: Date, end: Date, isMissingEvents: Bool = false) -> String? {
        TeamSharing.code(recorded: recorded, chosen: settings.teamCode, chosenAt: settings.teamChosenAt,
                         start: start, end: end, choices: settings.teamChoices,
                         memberships: settings.teamMemberships, aliases: settings.teamAliases,
                         isMissingEvents: isMissingEvents)
    }

    /// Every code a team's matches may carry, for a team the player is on or has left.
    func codes(ofTeam code: String) -> Set<String> {
        HeldMatchesMessage.codes(ofTeam: code, membership: settings.team(code), aliases: settings.teamAliases)
    }

    /// Matches still waiting to go to a team this player has left stay here: under any of its codes.
    func discardUploads(teamCodes: Set<String>) {
        makeQueueIfNeeded()
        queue?.discardMatches(teamCodes: teamCodes)
        updateCounts()
    }

    /// A match the player deleted is no longer sent, held for a team or waiting offline, under any of its ids.
    func discardUploads(of ids: Set<UUID>) {
        makeQueueIfNeeded()
        queue?.discardMatches(ids: ids)
        matchesToOffer.subtract(ids)
        updateCounts()
    }

    /// How many matches wait for a team, held or not.
    func waitingMatchCount(for membership: TeamMembership) -> Int {
        queue?.waitingMatchCount(teamCodes: codes(ofTeam: membership.code)) ?? 0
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
            hasEveryEvent: summary.record?.hasEveryEvent == true,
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

    /// Why the server's part of an export shouldn't be asked for now. The player's matches don't depend on it.
    func serverExportUnavailable() async -> MatchExport.ServerMissing? {
        if isHoldingForServerDeletion { return deletionHold.isStuck ? .deletionNotConfirmed : .deletionWaiting }
        // Given up on by the player and never confirmed: explains why nothing can be asked, but doesn't stop asking later.
        let notConfirmed: MatchExport.ServerMissing? = isDeletionNotConfirmed ? .deletionNotConfirmed : nil
        guard let client else { return notConfirmed ?? .notAllowedNow }
        return await client.hasSecret ? nil : notConfirmed ?? .notRegistered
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

    private var uploadedIDs: Set<UUID> { marks.ids }

    private func markIDs(_ ids: [UUID]) {
        marks.mark(ids)
        matchesToOffer.subtract(ids)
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
