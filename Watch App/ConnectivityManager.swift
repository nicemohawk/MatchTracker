//
//  ConnectivityManager.swift
//  MatchTracker
//

import Foundation
import Observation
import WatchConnectivity
import WidgetKit
import MatchTrackerKit

/// Bridges the watch to the phone over `WCSession`.
///
/// Inbound: the phone mirrors the field database, team code and player name via
/// `applicationContext`. Outbound: newly trained/inferred fields and finished match records are
/// pushed with `transferFile` (WCSession queues these when the phone is unreachable, so nothing
/// is dropped). A finished record is never given up on: it is sent again, hourly and then daily,
/// until the phone acknowledges it.
@Observable
final class ConnectivityManager: NSObject {
    static let shared = ConnectivityManager()

    /// Bumped whenever the mirrored field list changes so views can refresh field detection.
    var fieldsRevision = 0
    /// The team color last heard from the phone.
    var kitID = KitColors.current.id
    /// The code players share to join the team. Matches are saved with `AppGroupStorage.teamCode`, which isn't shown.
    var inviteCode: String? = AppGroupStorage.inviteCode
    var playerName: String? = AppGroupStorage.playerName
    /// Whether this watch may record, from what the phone said about the player's age.
    var recordingPermission = AppGroupStorage.recordingPermission

    enum ContextKey {
        static let fields = "fields"
        /// The phone lost some of its fields and asks which ones are here.
        static let needsFields = "needsFields"
        static let teamCode = "teamCode"
        static let inviteCode = "inviteCode"
        static let playerName = "playerName"
        static let units = "units"
        static let formatsWithoutScore = "formatsWithoutScore"
        static let ageStatus = "ageStatus"
        /// The phone's build, so a phone that was updated gets another try at what it couldn't take.
        static let phoneVersion = "phoneVersion"
    }

    enum TransferType {
        static let key = "type"
        static let field = "field"
        static let fieldList = "fieldList"
        static let matchRecord = "matchRecord"
        static let journal = "journal"
        /// Key for the watch's own build report (userInfo, not a file transfer).
        static let watchVersion = "watchVersion"
        /// Rides along with a match-record transfer so the phone's acknowledgement can be matched
        /// to the copy kept here.
        static let recordID = "recordID"
    }

    /// What was sent and acknowledged for each finished record. A record leaves the watch only when
    /// the phone has acknowledged the very bytes held here.
    private let handoffLedger = HandoffLedger(file: AppGroupStorage.containerURL.appendingPathComponent("handoff-ledger.json"))

    /// One resend run at a time: two at once could send the same record twice.
    private let resendQueue = DispatchQueue(label: "resend-match-records", qos: .utility)
    /// How long after activation the first resend waits, for the acknowledgements the phone queued
    /// meanwhile to arrive. Without them, a match deleted on the phone looks unsent.
    private static let activationGracePeriod: TimeInterval = 5

    /// Ship the watch's lifecycle journal to the phone (called after each match ends) so a
    /// phone-side diagnostic export can reconstruct what happened on the watch.
    func sendJournal() {
        guard WCSession.default.activationState == .activated else { return }
        DispatchQueue.global(qos: .utility).async {
            MatchLog.flushJournal()
            let journalURL = AppGroupStorage.containerURL.appendingPathComponent("journal-watch.jsonl")
            guard let data = try? Data(contentsOf: journalURL), !data.isEmpty else { return }
            let temp = FileManager.default.temporaryDirectory
                .appendingPathComponent("journal-\(UUID().uuidString).jsonl")
            guard (try? data.write(to: temp, options: .atomic)) != nil else { return }
            WCSession.default.transferFile(temp, metadata: [TransferType.key: TransferType.journal])
        }
    }

    /// Tell the phone which build is actually on the watch.
    ///
    /// Queued rather than sent, so it survives an unreachable phone. The phone shows it beside its
    /// own build: the install hop from phone to watch fails quietly often enough that "which build
    /// am I actually testing?" has cost real debugging time.
    func reportVersion() {
        guard WCSession.default.activationState == .activated else { return }
        WCSession.default.transferUserInfo([TransferType.watchVersion: AppVersion.current])
    }

    private override init() {
        super.init()
    }

    #if DEBUG
    /// `-simulatePhoneAgeAnswer over|under`: starts as a watch the phone hasn't answered for, then a few seconds
    /// after launch (`-phoneAnswersAfter 90`) hands over what the phone sends when the player answers the age question.
    static var simulatedPhoneAnswer: String? {
        let arguments = ProcessInfo.processInfo.arguments
        return arguments.firstIndex(of: "-simulatePhoneAgeAnswer").flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
    }

    private func simulatePhoneAnswerIfAsked() {
        guard let answer = Self.simulatedPhoneAnswer else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(UserDefaults.standard.string(forKey: "phoneAnswersAfter").flatMap(Double.init) ?? 15))
            apply(context: [ContextKey.ageStatus: answer])
        }
    }
    #endif

    func activate() {
        #if DEBUG
        // Without the real phone, which may have answered already.
        guard Self.simulatedPhoneAnswer == nil else { return simulatePhoneAnswerIfAsked() }
        #endif
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
    }

    // MARK: - Outbound transfers

    func send(field: FieldModel) {
        guard let url = writeTemporaryJSON(field, prefix: "field") else { return }
        WCSession.default.transferFile(url, metadata: [TransferType.key: TransferType.field])
    }

    /// Every field here, for a phone that lost some. Not while the file here can't be read: an empty list would
    /// end the phone's asking. Of a damaged one, what can still be read.
    private func sendFieldList() {
        let store = AppGroupStorage.fieldStore
        guard !WCSession.default.outstandingFileTransfers.contains(where: { $0.file.metadata?[TransferType.key] as? String == TransferType.fieldList }),
              (try? store.load()) != nil, let url = writeTemporaryJSON(store.fields, prefix: "fields") else { return }
        WCSession.default.transferFile(url, metadata: [TransferType.key: TransferType.fieldList])
    }

    func send(matchRecord: MatchRecord) {
        guard WCSession.default.activationState == .activated else { return }
        // Encode + temp-file write off the main queue: this fires as the match ends, right as the
        // summary's celebration animates in. transferFile itself just enqueues.
        DispatchQueue.global(qos: .utility).async {
            guard let url = self.writeTemporaryJSON(matchRecord, prefix: "match") else { return }
            WCSession.default.transferFile(url, metadata: [TransferType.key: TransferType.matchRecord,
                                                           TransferType.recordID: matchRecord.id.uuidString])
            self.handoffLedger.recordSend(of: matchRecord.id)
        }
    }

    /// Send finished records the phone hasn't acknowledged, and delete those it has.
    ///
    /// A record stays in the app group until the phone says it has saved these exact bytes, so
    /// whatever is still sitting in that directory is by definition not safely handed over. Each
    /// transfer is a copy: WCSession deletes nothing of ours, and the record is never the file in
    /// flight. A phone that never acknowledges (an older build) is tried hourly, then daily, and the
    /// record stays here.
    func resendPendingMatchRecords(limit: Int = 10, after delay: TimeInterval = 0) {
        guard WCSession.default.activationState == .activated else { return }
        resendQueue.asyncAfter(deadline: .now() + delay) {
            let manager = FileManager.default
            // First, so that what is kept is sent below.
            let kept = MatchHandoff.keepUnsavedCopies(from: manager.temporaryDirectory, in: AppGroupStorage.finishedMatchesDirectory,
                                                      lock: AppGroupStorage.finishedRecordsLock)
            if kept > 0 { MatchLog.info("kept match record(s) from failed transfers", category: "connectivity") }
            guard let urls = try? manager.contentsOfDirectory(
                at: AppGroupStorage.finishedMatchesDirectory,
                includingPropertiesForKeys: [.contentModificationDateKey]) else { return }

            // Already queued from an earlier launch: a second copy can arrive after the phone has
            // renamed the first, and come back as a duplicate match.
            let queued = Set(WCSession.default.outstandingFileTransfers
                .compactMap { $0.file.metadata?[TransferType.recordID] as? String })
            let files = urls.filter { $0.pathExtension == "json" }
            self.handoffLedger.forgetAll(except: Set(files.compactMap { UUID(uuidString: $0.deletingPathExtension().lastPathComponent) }))
            var sent = 0
            for url in files.sorted(by: { self.modified($0) > self.modified($1) }) {
                let id = url.deletingPathExtension().lastPathComponent
                guard let recordID = UUID(uuidString: id), !queued.contains(id) else { continue }
                // Read and hashed only when the ledger has an acknowledgement to compare with, or a send is due.
                var data: Data?
                let decision = self.handoffLedger.decision(for: recordID, currentDigest: {
                    data = try? Data(contentsOf: url)
                    return data.map(MatchHandoff.digest(of:)) ?? ""
                }())
                switch decision {
                case .delete:
                    if let data, MatchHandoff.mayStillGetWorkout(data, savedAt: self.modified(url)) { continue }
                    // Checked again under the writer's lock: the file may have been replaced since.
                    if let acknowledged = data.map(MatchHandoff.digest(of:)),
                       MatchHandoff.removeIfUnchanged(url, digest: acknowledged, lock: AppGroupStorage.finishedRecordsLock) {
                        self.handoffLedger.forget(recordID)
                    }
                case .send where sent < limit:
                    guard let bytes = data ?? (try? Data(contentsOf: url)),
                          let copy = self.writeTemporaryCopy(of: bytes, prefix: "match") else { continue }
                    if sent == 0 { MatchLog.info("resending unacknowledged match record(s)", category: "connectivity") }
                    WCSession.default.transferFile(copy, metadata: [TransferType.key: TransferType.matchRecord,
                                                                    TransferType.recordID: id])
                    self.handoffLedger.recordSend(of: recordID)
                    sent += 1
                default:
                    break
                }
            }
        }
    }

    private func modified(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }

    private func writeTemporaryJSON<T: Encodable>(_ value: T, prefix: String) -> URL? {
        guard let data = try? MatchTrackerJSON.encoder().encode(value) else { return nil }
        return writeTemporaryCopy(of: data, prefix: prefix)
    }

    private func writeTemporaryCopy(of data: Data, prefix: String) -> URL? {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString).json")
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    // MARK: - Inbound context

    /// Has the complications, and the places and times the Smart Stack was given, read again after an answer about age.
    static func reloadComplications() {
        WidgetCenter.shared.reloadAllTimelines()
        if #available(watchOS 11.0, *) { WidgetCenter.shared.invalidateRelevance(ofKind: "StartMatchWidget") }
    }

    /// Called on WCSession's background queue: the JSON decode (the expensive part of a mirror)
    /// stays here, and only the store/UI updates hop to main.
    private func apply(context: [String: Any]) {
        let decodedFields = (context[ContextKey.fields] as? Data)
            .flatMap { try? MatchTrackerJSON.decoder().decode([FieldModel].self, from: $0) }
        let needsFields = context[ContextKey.needsFields] as? Bool == true
        let teamCode = context[ContextKey.teamCode] as? String
        let inviteCode = context[ContextKey.inviteCode] as? String
        let playerName = context[ContextKey.playerName] as? String
        let kit = (context["kit"] as? String).flatMap(KitColors.init)
        let units = context[ContextKey.units] as? String
        let formatsWithoutScore = context[ContextKey.formatsWithoutScore] as? [String]
        let ageStatus = (context[ContextKey.ageStatus] as? String).flatMap(AgeStatus.init(rawValue:))
        if let phoneVersion = context[ContextKey.phoneVersion] as? String {
            handoffLedger.phoneReported(version: phoneVersion)
        }
        DispatchQueue.main.async {
            // "automatic" (or anything unknown) means the region's own convention.
            if let kit, kit != .current {
                KitColors.wear(kit)
                self.kitID = kit.id
                WidgetCenter.shared.reloadAllTimelines()
            }
            if let units { WatchSettings.unitOverride = UnitSystem(rawValue: units) }
            if let formatsWithoutScore { WatchSettings.setFormatsWithoutScore(formatsWithoutScore) }
            if let decodedFields {
                self.replaceStoredFields(with: decodedFields)
            }
            if needsFields { self.sendFieldList() }
            if let ageStatus {
                let before = AppGroupStorage.ageStatus
                AppGroupStorage.ageStatus = .kept(before, received: ageStatus)
                // Complications read the answer where they read everything else: they change when it does.
                if AgeStatus.mayShowMatchesOutsideTheApp(received: before) != AgeStatus.mayShowMatchesOutsideTheApp(received: AppGroupStorage.ageStatus) {
                    Self.reloadComplications()
                }
                self.recordingPermission = AppGroupStorage.recordingPermission
                if self.recordingPermission.endsRecording {
                    WorkoutManager.shared.routeRecorder.coolDown()
                    Task { await WorkoutManager.shared.endMatch() }
                }
            }
            if let teamCode { AppGroupStorage.teamCode = teamCode }
            if let inviteCode {
                AppGroupStorage.inviteCode = inviteCode
                self.inviteCode = inviteCode
            }
            if let playerName {
                AppGroupStorage.playerName = playerName
                self.playerName = playerName
            }
        }
    }

    /// Replace the local field store contents with the phone's authoritative list: one persist
    /// for the whole list, and only when it actually changed — a no-op mirror must not bump
    /// `fieldsRevision` and retrigger the start screen's location lookup.
    private func replaceStoredFields(with fields: [FieldModel]) {
        let store = AppGroupStorage.fieldStore
        guard fields != store.fields else { return }
        try? store.replaceAll(fields)
        fieldsRevision += 1
    }
}

// MARK: - WCSessionDelegate

extension ConnectivityManager: WCSessionDelegate {
    func session(_ session: WCSession,
                 activationDidCompleteWith activationState: WCSessionActivationState,
                 error: Error?) {
        // Ship the journal on every launch, not just after a match. A session that ended badly —
        // a freeze cleared with a force quit — never reaches the summary, so the journal worth
        // reading is exactly the one that used to stay stranded on the watch.
        if activationState == .activated {
            reportVersion()
            sendJournal()
            // After the phone's queued acknowledgements have had time to arrive.
            resendPendingMatchRecords(after: Self.activationGracePeriod)
        }
        let context = session.receivedApplicationContext
        guard !context.isEmpty else { return }
        apply(context: context)
    }

    func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        apply(context: applicationContext)
    }

    /// The phone is in reach again: what it didn't take before may go now.
    func sessionReachabilityDidChange(_ session: WCSession) {
        guard session.isReachable else { return }
        handoffLedger.phoneBecameReachable(whileRecording: AppGroupStorage.isMatchInProgress)
        resendPendingMatchRecords()
        // Still asked: an earlier answer didn't arrive, or couldn't be saved.
        if session.receivedApplicationContext[ContextKey.needsFields] as? Bool == true {
            DispatchQueue.main.async { self.sendFieldList() }
        }
    }

    /// Clean up the temporary copy that backed a finished transfer. Only ever that copy: the record
    /// itself stays until the phone acknowledges it (see `session(_:didReceiveUserInfo:)`). A copy
    /// whose transfer failed is kept as the record if there is none; if it can't be moved, it is tried
    /// again at the next resend.
    func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
        let file = fileTransfer.file.fileURL
        guard file.deletingLastPathComponent().standardizedFileURL == FileManager.default.temporaryDirectory.standardizedFileURL else { return }
        MatchHandoff.settle(transferCopy: file,
                            recordID: (fileTransfer.file.metadata?[TransferType.recordID] as? String).flatMap(UUID.init(uuidString:)),
                            failed: error != nil,
                            in: AppGroupStorage.finishedMatchesDirectory, lock: AppGroupStorage.finishedRecordsLock)
    }

    /// The phone saying it has a match record saved. The copy here goes only if it is those same
    /// bytes; a record changed since (the final score) is sent again instead.
    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        guard let acknowledgement = MatchHandoff.Acknowledgement(userInfo: userInfo) else { return }
        handoffLedger.recordAcknowledgement(acknowledgement)
        resendPendingMatchRecords()
    }
}
