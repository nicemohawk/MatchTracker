//
//  AppGroupStorage.swift
//  MatchTracker
//

import Foundation
import MatchTrackerKit

/// Shared app-group locations and lightweight persistence used across the watch app.
///
/// The app group container is the single source of truth for the offline field database
/// (via `FieldStore`), the in-progress match record (crash safety), finished match records,
/// and the small pieces of team/player metadata mirrored from the phone.
enum AppGroupStorage {
    static let identifier = MatchTrackerKit.AppGroup.identifier

    /// App-group container directory. Falls back to the app's own documents directory when the
    /// group container is unavailable (e.g. previews / unit hosts) so nothing crashes.
    ///
    /// Resolved once. `containerURL(forSecurityApplicationGroupIdentifier:)` is a containermanagerd
    /// XPC round-trip, and this was being re-resolved on every access — including from the match
    /// start/end paths on the main thread, where a slow daemon freezes the whole UI.
    static let containerURL: URL = {
        if let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier) {
            return url
        }
        #if DEBUG
        MatchLog.error("App group \(identifier) unavailable on watch — falling back to Documents. Field DB / match records won't be shared with the phone. Check the app group is enabled on the watch App ID and provisioning profile.", category: "appgroup")
        #endif
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }()

    static var inProgressMatchURL: URL {
        containerURL.appendingPathComponent("inProgressMatch.json")
    }

    static var finishedMatchesDirectory: URL {
        containerURL.appendingPathComponent("matches", isDirectory: true)
    }

    /// Shared preferences, opened once for the same reason as `containerURL`: `UserDefaults(
    /// suiteName:)` talks to cfprefsd, and SwiftUI view bodies read these settings on every
    /// render (referee mode, double-tap action, sport). Once open, reads are in-memory.
    static let defaults: UserDefaults = {
        if let defaults = UserDefaults(suiteName: identifier) {
            return defaults
        }
        #if DEBUG
        MatchLog.error("UserDefaults(suiteName: \(identifier)) is nil on watch — falling back to .standard; team/player metadata won't match the phone.", category: "appgroup")
        #endif
        return .standard
    }()

    enum DefaultsKey {
        static let teamCode = "teamCode"
        static let inviteCode = "inviteCode"
        static let playerName = "playerName"
        static let ageStatus = "ageStatus"
    }

    static var teamCode: String? {
        get { defaults.string(forKey: DefaultsKey.teamCode) }
        set { defaults.set(newValue, forKey: DefaultsKey.teamCode) }
    }

    static var inviteCode: String? {
        get { defaults.string(forKey: DefaultsKey.inviteCode) }
        set { defaults.set(newValue, forKey: DefaultsKey.inviteCode) }
    }

    static var playerName: String? {
        get { defaults.string(forKey: DefaultsKey.playerName) }
        set { defaults.set(newValue, forKey: DefaultsKey.playerName) }
    }

    /// What the phone last said about the player's age; nil if it never has.
    static var ageStatus: AgeStatus? {
        get { defaults.string(forKey: DefaultsKey.ageStatus).flatMap(AgeStatus.init(rawValue:)) }
        set { defaults.set(newValue?.rawValue, forKey: DefaultsKey.ageStatus) }
    }

    /// Whether this watch may record, from what the phone said and whether it has recorded before.
    static var recordingPermission: AgeStatus.WatchRecording {
        AgeStatus.watchRecording(received: ageStatus, hasRecordedBefore: WatchSettings.hasRecordedBefore)
    }

    /// A single shared field store bound to the app-group container. Loaded once on first use.
    static let fieldStore: FieldStore = {
        let store = FieldStore(directory: containerURL)
        try? store.load()
        return store
    }()

    // MARK: - Match record persistence

    /// Overwrites the crash-safe in-progress record after every event.
    static func persistInProgress(_ record: MatchRecord) {
        guard let data = try? MatchTrackerJSON.encoder().encode(record) else { return }
        try? data.write(to: inProgressMatchURL, options: .atomic)
    }

    /// Reads a previously persisted in-progress record (used during session recovery).
    static func loadInProgress() -> MatchRecord? {
        guard let data = try? Data(contentsOf: inProgressMatchURL) else { return nil }
        return try? MatchTrackerJSON.decoder().decode(MatchRecord.self, from: data)
    }

    /// Matches whose file couldn't be read, or that couldn't be saved, tried again at each launch.
    static let setAsideMatches = SetAsideMatches(directory: containerURL.appendingPathComponent("setAsideMatches", isDirectory: true))

    /// There is a match on disk, but not one that can be read.
    static var isInProgressUnreadable: Bool { isMatchInProgress && loadInProgress() == nil }

    /// Whether a match is being recorded (or was, and hasn't been settled yet).
    static var isMatchInProgress: Bool {
        FileManager.default.fileExists(atPath: inProgressMatchURL.path)
    }

    /// When the in-progress match was last known to be recording.
    static var inProgressTouched: Date? {
        (try? FileManager.default.attributesOfItem(atPath: inProgressMatchURL.path))?[.modificationDate] as? Date
    }

    static func touchInProgress() {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: inProgressMatchURL.path)
    }

    static func hasFinished(id: UUID) -> Bool {
        FileManager.default.fileExists(
            atPath: finishedMatchesDirectory.appendingPathComponent("\(id.uuidString).json").path)
    }

    /// The finished record of the match a recovered workout belongs to, if it is still on the watch.
    static func finishedRecord(of workout: RecoveredWorkout) -> MatchRecord? {
        func load(_ url: URL) -> MatchRecord? {
            (try? Data(contentsOf: url)).flatMap { try? MatchTrackerJSON.decoder().decode(MatchRecord.self, from: $0) }
        }
        let urls = (try? FileManager.default.contentsOfDirectory(at: finishedMatchesDirectory,
                                                                 includingPropertiesForKeys: nil)) ?? []
        // Records are megabytes: only the one that is wanted is kept.
        let matches = urls.compactMap { url in
            autoreleasepool { load(url).map { (url: url, match: RecoveredWorkout.Match($0)) } }
        }
        guard let match = workout.match(among: matches.map(\.match)) else { return nil }
        return matches.first { $0.match == match }.flatMap { load($0.url) }
    }

    /// The match thrown away last. If the app is closed before its workout is gone too, the next launch must not save it.
    static var discardedMatchID: UUID? {
        get { defaults.string(forKey: "discardedMatchID").flatMap(UUID.init(uuidString:)) }
        set { defaults.set(newValue?.uuidString, forKey: "discardedMatchID") }
    }

    static func clearInProgress() {
        try? FileManager.default.removeItem(at: inProgressMatchURL)
    }

    /// Held while a finished record is written, replaced or removed, so a removal that was decided
    /// on older bytes can check them again first (`MatchHandoff.removeIfUnchanged`).
    static let finishedRecordsLock = NSLock()

    /// Writes the final record for a finished match, keyed by workout UUID. Nil if it didn't land.
    @discardableResult
    static func persistFinished(_ record: MatchRecord) -> URL? {
        #if DEBUG
        // `-failFinishedSaves YES`: a watch with no room for a finished match, for the UI tests. With `unscored`, there is
        // room again once the score is given.
        let failing = UserDefaults.standard.string(forKey: "failFinishedSaves")
        guard failing != "YES", failing != "unscored" || record.finalScore != nil else { return nil }
        #endif
        finishedRecordsLock.lock()
        defer { finishedRecordsLock.unlock() }
        let directory = finishedMatchesDirectory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("\(record.id.uuidString).json")
        guard let data = try? MatchTrackerJSON.encoder().encode(record),
              (try? data.write(to: url, options: .atomic)) != nil else {
            MatchLog.error("Finished record write failed", category: "workout")
            return nil
        }
        setAsideMatches.noteSaved([record.id, record.originalID].compactMap { $0 })
        return url
    }

    static func removeFinished(id: UUID) {
        finishedRecordsLock.lock()
        defer { finishedRecordsLock.unlock() }
        try? FileManager.default.removeItem(
            at: finishedMatchesDirectory.appendingPathComponent("\(id.uuidString).json"))
    }
}

/// One finished match's record on disk, and the result the wearer may give at any moment while it's
/// being saved. One lock, so whichever copy ends up on disk has the result in it, and only one does.
final class FinishedRecordFile: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: MatchRecord?
    private var idOnDisk: UUID?
    private var isFinal = false
    private var givenScore: FinalScore?

    var finalScore: FinalScore? {
        lock.withLock { givenScore }
    }

    /// Whether any copy of the record was written.
    var isSaved: Bool {
        lock.withLock { idOnDisk != nil }
    }

    /// Write a record in place of the copy before it. Off the main thread: records are megabytes.
    func write(_ record: MatchRecord, isFinal: Bool) -> (record: MatchRecord, saved: Bool) {
        lock.withLock {
            var record = record
            record.finalScore = givenScore
            latest = record
            self.isFinal = isFinal
            return (record, persist(record))
        }
    }

    /// Add the result to the copy on disk. Returns the record to send again, or nil if the save
    /// that will send it is still to come.
    func setFinalScore(_ score: FinalScore) -> MatchRecord? {
        lock.withLock {
            givenScore = score
            guard var record = latest else { return nil }
            record.finalScore = score
            latest = record
            _ = persist(record)
            return isFinal ? record : nil
        }
    }

    private func persist(_ record: MatchRecord) -> Bool {
        guard AppGroupStorage.persistFinished(record) != nil else { return false }
        // At once: two copies on disk at the next launch would reach the phone as two matches.
        if let idOnDisk, idOnDisk != record.id { AppGroupStorage.removeFinished(id: idOnDisk) }
        idOnDisk = record.id
        return true
    }
}
