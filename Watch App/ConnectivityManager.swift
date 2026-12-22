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
/// is dropped).
@Observable
final class ConnectivityManager: NSObject {
    static let shared = ConnectivityManager()

    /// Bumped whenever the mirrored field list changes so views can refresh field detection.
    var fieldsRevision = 0
    /// The team color last heard from the phone.
    var kitID = KitColors.current.id
    var teamCode: String? = AppGroupStorage.teamCode
    var playerName: String? = AppGroupStorage.playerName
    /// Whether this watch may record, from what the phone said about the player's age.
    var recordingPermission = AppGroupStorage.recordingPermission

    enum ContextKey {
        static let fields = "fields"
        static let teamCode = "teamCode"
        static let playerName = "playerName"
        static let units = "units"
        static let formatsWithoutScore = "formatsWithoutScore"
        static let ageStatus = "ageStatus"
    }

    enum TransferType {
        static let key = "type"
        static let field = "field"
        static let matchRecord = "matchRecord"
        static let journal = "journal"
        /// Key for the watch's own build report (userInfo, not a file transfer).
        static let watchVersion = "watchVersion"
        /// Rides along with a match-record transfer so the queued copy on disk can be cleared
        /// once the phone actually has it.
        static let recordID = "recordID"
    }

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

    func activate() {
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

    func send(matchRecord: MatchRecord) {
        guard WCSession.default.activationState == .activated else { return }
        // Encode + temp-file write off the main queue: this fires as the match ends, right as the
        // summary's celebration animates in. transferFile itself just enqueues.
        DispatchQueue.global(qos: .utility).async {
            guard let url = self.writeTemporaryJSON(matchRecord, prefix: "match") else { return }
            WCSession.default.transferFile(url, metadata: [TransferType.key: TransferType.matchRecord,
                                                           TransferType.recordID: matchRecord.id.uuidString])
        }
    }

    /// Re-send finished records the phone never acknowledged.
    ///
    /// A record used to leave the watch only from the summary screen, so a match whose ending
    /// didn't finish cleanly kept its record — events, format, field and the redundant track —
    /// stranded on the watch forever, even though the HealthKit workout saved fine. Records are
    /// deleted from the app group only once their transfer lands, so whatever is still sitting
    /// in that directory is by definition unsent.
    func resendPendingMatchRecords(limit: Int = 10) {
        guard WCSession.default.activationState == .activated else { return }
        DispatchQueue.global(qos: .utility).async {
            let manager = FileManager.default
            guard let urls = try? manager.contentsOfDirectory(
                at: AppGroupStorage.finishedMatchesDirectory,
                includingPropertiesForKeys: [.contentModificationDateKey]) else { return }

            // Already queued from an earlier launch: a second copy can arrive after the phone has
            // renamed the first, and come back as a duplicate match.
            let queued = Set(WCSession.default.outstandingFileTransfers
                .compactMap { $0.file.metadata?[TransferType.recordID] as? String })
            let pending = urls.filter { $0.pathExtension == "json" }
                .filter { !queued.contains($0.deletingPathExtension().lastPathComponent) }
                .sorted { self.modified($0) > self.modified($1) }
                .prefix(limit)
            guard !pending.isEmpty else { return }

            MatchLog.info("resending \(pending.count) unsent match record(s)", category: "connectivity")
            for url in pending {
                let id = url.deletingPathExtension().lastPathComponent
                WCSession.default.transferFile(url, metadata: [TransferType.key: TransferType.matchRecord,
                                                               TransferType.recordID: id])
            }
        }
    }

    private func modified(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }

    private func writeTemporaryJSON<T: Encodable>(_ value: T, prefix: String) -> URL? {
        guard let data = try? MatchTrackerJSON.encoder().encode(value) else { return nil }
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

    /// Called on WCSession's background queue: the JSON decode (the expensive part of a mirror)
    /// stays here, and only the store/UI updates hop to main.
    private func apply(context: [String: Any]) {
        let decodedFields = (context[ContextKey.fields] as? Data)
            .flatMap { try? MatchTrackerJSON.decoder().decode([FieldModel].self, from: $0) }
        let teamCode = context[ContextKey.teamCode] as? String
        let playerName = context[ContextKey.playerName] as? String
        let kit = (context["kit"] as? String).flatMap(KitColors.init)
        let units = context[ContextKey.units] as? String
        let formatsWithoutScore = context[ContextKey.formatsWithoutScore] as? [String]
        let ageStatus = (context[ContextKey.ageStatus] as? String).flatMap(AgeStatus.init(rawValue:))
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
            if let ageStatus {
                AppGroupStorage.ageStatus = ageStatus
                self.recordingPermission = AppGroupStorage.recordingPermission
            }
            if let teamCode {
                AppGroupStorage.teamCode = teamCode
                self.teamCode = teamCode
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
            resendPendingMatchRecords()
        }
        let context = session.receivedApplicationContext
        guard !context.isEmpty else { return }
        apply(context: context)
    }

    func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        apply(context: applicationContext)
    }

    /// Clean up the temporary JSON file backing a completed transfer. On success the file has
    /// been delivered and can be removed; on failure it is left in place so WCSession can retry.
    func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
        guard error == nil else { return }
        // The copy in the app group is the retry source for a record the phone hasn't got yet, so
        // it goes only now that this transfer has actually landed — unless it has been added to
        // since (the final score), in which case a newer copy is on its way.
        if let id = fileTransfer.file.metadata?[TransferType.recordID] as? String {
            let record = AppGroupStorage.finishedMatchesDirectory.appendingPathComponent("\(id).json")
            if modified(record) <= modified(fileTransfer.file.fileURL) {
                try? FileManager.default.removeItem(at: record)
            }
        }
        try? FileManager.default.removeItem(at: fileTransfer.file.fileURL)
    }
}
