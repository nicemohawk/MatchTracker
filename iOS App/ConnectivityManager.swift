// ConnectivityManager.swift
// MatchTracker

import Foundation
import MatchTrackerKit
#if canImport(WatchConnectivity)
import WatchConnectivity
#endif

/// Bridges WatchConnectivity: receives transferred field/match files from the watch and
/// mirrors the field list + settings back via `updateApplicationContext`.
final class ConnectivityManager: NSObject, ObservableObject {
    let fields: FieldsModel
    let settings: SettingsStore
    /// Where what the watch sends is kept until it has become a saved record.
    private let matchRecordInbox = MatchRecordInbox(directory: AppGroup.receivedFromWatchDirectory,
                                                     deletedRecords: AppGroup.deletedMatchRecords)

    /// Invoked (on the main actor) when a new match record arrives so the app can refresh + upload.
    var onMatchRecordReceived: ((MatchRecord) -> Void)?
    /// Invoked (on the main actor) when a field was received and saved.
    var onFieldReceived: (() -> Void)?
    /// Invoked (on the main actor) for each live in-match update streamed from the watch.
    var onLiveUpdate: ((LiveMatchUpdate) -> Void)?

    init(fields: FieldsModel, settings: SettingsStore) {
        self.fields = fields
        self.settings = settings
        super.init()
    }

    func start() {
        #if canImport(WatchConnectivity)
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
        #endif
    }

    /// Whether a paired watch has the app, or nil when that can't be known yet.
    var isWatchAppInstalled: Bool? {
        #if canImport(WatchConnectivity)
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else { return nil }
        return WCSession.default.isPaired && WCSession.default.isWatchAppInstalled
        #else
        return nil
        #endif
    }

    /// Whether fields were lost here and the watch may still hand them back. A watch app of another build may not know how.
    @MainActor var isWaitingForFields: Bool {
        fields.needsWatchList && isWatchAppInstalled == true
            && AppGroup.defaults.string(forKey: AppGroup.DefaultsKey.watchVersion) == AppVersion.current
    }

    /// Push the current field list + team/player settings so the watch can auto-detect fields offline.
    ///
    /// Guarded on `isPaired && isWatchAppInstalled`: without a paired watch running the counterpart
    /// app, `updateApplicationContext` fails with "WCSession counterpart app not installed" and the
    /// call is doomed. We re-push from `sessionWatchStateDidChange` once a watch actually appears, so
    /// nothing is lost — we just stop hammering when there's no receiver.
    func pushContext() {
        #if canImport(WatchConnectivity)
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated else { return }
        guard session.isPaired, session.isWatchAppInstalled else { return }

        Task { @MainActor in
            var context: [String: Any] = [
                "teamCode": settings.teamCode,
                // What the watch shows: the code players share, never the team's key.
                "inviteCode": settings.inviteCode(settings.teamCode),
                "playerName": settings.playerName,
                // "automatic", "imperial" or "metric".
                "units": settings.units.rawValue,
                // "unanswered", "over" or "under": the watch records only on "over".
                "ageStatus": AgeStatus(isThirteenOrOver: settings.isThirteenOrOver).rawValue,
                "kit": KitColors.current.id,
                // So a watch that gave up on a record, for an older build, tries again.
                "phoneVersion": AppVersion.current,
                "formatsWithoutScore": MatchTrackerKit.MatchFormat.allCases.filter { settings.playHabits[$0].keepsScore == false }.map(\.rawValue)
            ]
            if let data = fields.encodedFields() {
                context["fields"] = data
            }
            if fields.needsWatchList {
                context["needsFields"] = true
            }
            do {
                try session.updateApplicationContext(context)
            } catch {
                MatchLog.error("updateApplicationContext failed: \(error.localizedDescription)", category: "connectivity")
            }
        }
        #endif
    }
}

#if canImport(WatchConnectivity)
extension ConnectivityManager: WCSessionDelegate {
    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        guard activationState == .activated else { return }
        pushContext()
        // Records an earlier launch couldn't read or save yet, such as after an update.
        finish(matchRecordOutcomes: matchRecordInbox.retryWaiting(recordURL: AppGroup.matchRecordURL(for:)))
    }

    func sessionDidBecomeInactive(_ session: WCSession) {}

    func sessionDidDeactivate(_ session: WCSession) {
        WCSession.default.activate()
    }

    /// Pairing / watch-app-install state changed. If a usable watch just appeared, push the context
    /// we were suppressing while there was no receiver.
    func sessionWatchStateDidChange(_ session: WCSession) {
        if session.isPaired, session.isWatchAppInstalled {
            pushContext()
        }
    }

    func session(_ session: WCSession, didReceive file: WCSessionFile) {
        let type = file.metadata?["type"] as? String
        // Copy out of the transfer sandbox synchronously before the URL is invalidated.
        let data = try? Data(contentsOf: file.fileURL)

        switch type {
        case "field":
            handleField(data: data)
        case "fieldList":
            handleFieldList(data: data)
        case "matchRecord":
            handleMatchRecord(data: data)
        case "journal":
            // The watch's lifecycle journal snapshot — stored whole (it's the watch's rotating
            // window, so replacing avoids duplicate lines) for diagnostic export.
            if let data {
                try? data.write(to: AppGroup.containerURL.appendingPathComponent("journal-watch.jsonl"),
                                options: .atomic)
                MatchLog.info("received watch journal (\(data.count) bytes)", category: "connectivity")
            }
        default:
            // Best-effort: try to decode as either.
            handleField(data: data)
        }
    }

    private func handleField(data: Data?) {
        guard let data else { return }
        guard let field = try? MatchTrackerJSON.decoder().decode(FieldModel.self, from: data) else { return }
        Task { @MainActor in
            fields.save(field, pushToWatch: false)
            onFieldReceived?()
            pushContext()
            snapInferredField(field)
        }
    }

    /// The fields the watch still has, asked for because some were lost here. One that can't be read is left out, and an
    /// answer with none ends the asking too: the watch would only send the same again.
    private func handleFieldList(data: Data?) {
        guard let data else { return }
        let watchFields = FieldStore.readableFields(in: data).fields
        Task { @MainActor in
            fields.addBack(fromWatch: watchFields)
            pushContext()
        }
    }

    /// Architecture contract: a GPS-inferred field received from the watch is sharpened against
    /// Apple Maps satellite imagery on-device. Best-effort and fire-and-forget — on a hit we
    /// replace the noisy rectangle with the crisp one, upgrade the source to `.satellite`, save,
    /// and mirror the updated field list back to the watch. Failures fall back silently.
    private func snapInferredField(_ field: FieldModel) {
        // Fetching the imagery tells Apple Maps where the field is, so it waits for the age answer.
        guard field.source == .inferred, DeviceRegistration.isSendingPermitted else { return }
        Task { [weak self] in
            guard let snapped = await SatelliteFieldDetector().snap(rectangle: field.rectangle) else { return }
            guard let self else { return }
            await MainActor.run {
                var updated = field
                updated.rectangle = snapped
                updated.source = .satellite
                self.fields.save(updated, pushToWatch: false)
                self.onFieldReceived?()
                self.pushContext()
            }
        }
    }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        handleLiveUpdate(message["liveUpdate"] as? Data)
    }

    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        handleLiveUpdate(userInfo["liveUpdate"] as? Data)
        if let watchVersion = userInfo["watchVersion"] as? String {
            MatchLog.info("watch reports build \(watchVersion)", category: "connectivity")
            AppGroup.defaults.set(watchVersion, forKey: AppGroup.DefaultsKey.watchVersion)
        }
    }

    private func handleLiveUpdate(_ data: Data?) {
        guard let data,
              let update = try? MatchTrackerJSON.decoder().decode(LiveMatchUpdate.self, from: data) else { return }
        Task { @MainActor in
            onLiveUpdate?(update)
        }
    }

    /// One reliability event per finished match. The watch can send a match twice, first as saved on
    /// the way out and again once HealthKit answers, under a different id, so what's remembered
    /// is when it started: the same for both.
    private func reportReliability(of record: MatchRecord) {
        // Not remembered while nothing is listening, so it goes out if analytics starts later.
        guard AnalyticsCenter.isActive, let reliability = record.reliability, record.endDate != nil else { return }
        let key = "reliabilityReportedMatches"
        let matchKey = String(Int(record.startDate.timeIntervalSince1970))
        var reported = AppGroup.defaults.stringArray(forKey: key) ?? []
        guard !reported.contains(matchKey) else { return }
        reported = Array((reported + [matchKey]).suffix(200))
        AppGroup.defaults.set(reported, forKey: key)
        AnalyticsCenter.shared.record(.matchFinished(reliability))
    }

    /// What the watch sent is written down first, and the watch is told only once it is a saved
    /// record. A record this build can't read, or can't save, stays in the inbox and unacknowledged,
    /// so the watch keeps its copy.
    private func handleMatchRecord(data: Data?) {
        guard let data else {
            MatchLog.error("watch record couldn't be read from the transfer; the watch keeps its copy", category: "connectivity")
            return
        }
        finish(matchRecordOutcomes: [matchRecordInbox.receive(data, recordURL: AppGroup.matchRecordURL(for:))])
    }

    private func finish(matchRecordOutcomes: [MatchRecordInbox.Outcome]) {
        for outcome in matchRecordOutcomes {
            // A match the player deleted is acknowledged too, so the watch lets go of its copy.
            if case .discarded(let acknowledgement) = outcome {
                WCSession.default.transferUserInfo(acknowledgement.userInfo)
                continue
            }
            guard case .saved(let id, let acknowledgement) = outcome else { continue }
            WCSession.default.transferUserInfo(acknowledgement.userInfo)
            guard let record = MatchStore.decodeRecord(from: AppGroup.matchRecordURL(for: id)) else { continue }
            reportReliability(of: record)
            Task { @MainActor in
                onMatchRecordReceived?(record)
            }
        }
    }
}
#endif
