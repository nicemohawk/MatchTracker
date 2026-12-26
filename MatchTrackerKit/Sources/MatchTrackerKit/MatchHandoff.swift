import CryptoKit
import Foundation

/// The watch hands each finished match record to the phone, and keeps its own copy until the phone
/// says it has the record saved. These types hold the decisions on both sides, so they can be tested
/// without a watch.
///
/// The phone's word is an acknowledgement sent by record id, with a digest of the exact bytes it
/// saved, so a record that changed on the watch since (the final score, say) isn't mistaken for the
/// one the phone has. A watch never gives up on a record: it sends again every hour for the first
/// `hourlySends` sends and then once a day, and starts over when something changes on the phone's
/// side. A phone that has never acknowledged anything (an older build) is only tried once a day.
/// The watch never deletes what wasn't acknowledged.
public enum MatchHandoff {
    /// The `transferUserInfo` key the phone's acknowledgement travels under.
    public static let acknowledgementKey = "matchRecordAck"
    /// Sends of one unacknowledged record that are spaced `minimumResendInterval` apart.
    public static let hourlySends = 4
    /// Time between the first few sends of the same record.
    public static let minimumResendInterval: TimeInterval = 3600
    /// Time between later sends, and between all sends to a phone that has never acknowledged.
    public static let dailyResendInterval: TimeInterval = 86400
    /// A reset (the phone became reachable, was updated or acknowledged something) doesn't send
    /// again a record that went out more recently than this.
    public static let restartGracePeriod: TimeInterval = 600

    public struct Acknowledgement: Equatable, Sendable {
        public let recordID: UUID
        public let digest: String

        public init(recordID: UUID, digest: String) {
            self.recordID = recordID
            self.digest = digest
        }

        /// A property-list dictionary for `transferUserInfo`.
        public var userInfo: [String: Any] {
            [MatchHandoff.acknowledgementKey: ["id": recordID.uuidString, "digest": digest]]
        }

        public init?(userInfo: [String: Any]) {
            guard let body = userInfo[MatchHandoff.acknowledgementKey] as? [String: String],
                  let id = body["id"].flatMap(UUID.init(uuidString:)), let digest = body["digest"] else { return nil }
            self.init(recordID: id, digest: digest)
        }
    }

    public static func digest(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Removes the acknowledged record, unless it was replaced since the watch last looked at it.
    ///
    /// The digest is checked again here, with `lock` held (the lock the writer of this file holds
    /// while it replaces it), so a newer copy can't be deleted by the acknowledgement of an older one.
    /// - Returns: whether the file was removed.
    @discardableResult
    public static func removeIfUnchanged(_ file: URL, digest: String, lock: NSLocking) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let current = try? Data(contentsOf: file), Self.digest(of: current) == digest else { return false }
        return (try? FileManager.default.removeItem(at: file)) != nil
    }

    /// Whether a record the phone has saved stays on the watch a while longer: a match saved without a workout may still
    /// get one, when HealthKit hands it back late. That workout takes its end and its route from this record.
    /// - Parameter savedAt: when the record was written, which for an interrupted match can be long after its end.
    public static func mayStillGetWorkout(_ data: Data, savedAt: Date, now: Date = Date()) -> Bool {
        struct Match: Decodable { let id: UUID, originalID: UUID? }
        // Under its workout's id, a record says which id the match began with.
        guard abs(now.timeIntervalSince(savedAt)) < 86400,
              let match = try? MatchTrackerJSON.decoder().decode(Match.self, from: data) else { return false }
        return match.originalID == nil
    }

    /// What becomes of the temporary copy behind a transfer that has ended: it goes, unless the
    /// transfer failed and it may be the last one of its record.
    /// - Parameter recordID: Nil for anything but a match record.
    public static func settle(transferCopy: URL, recordID: UUID?, failed: Bool, in directory: URL, lock: NSLocking) {
        if failed, let recordID {
            keepUnlessRecordExists(transferCopy: transferCopy, recordID: recordID, in: directory, lock: lock)
        } else {
            try? FileManager.default.removeItem(at: transferCopy)
        }
    }

    /// A transfer that failed may have carried the only copy of a record (the file in the watch's
    /// record directory wasn't written, or has been removed). Moves the transfer's copy there, and
    /// deletes it only when a record is there already. A score is given last and never taken back, so
    /// a copy with one replaces a record without. One that can't be moved gets a name
    /// `keepUnsavedCopies` knows it by. Takes `lock` like any other writer of that directory.
    /// - Returns: whether the copy was kept as the record.
    @discardableResult
    public static func keepUnlessRecordExists(transferCopy: URL, recordID: UUID, in directory: URL, lock: NSLocking) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let destination = directory.appendingPathComponent("\(recordID.uuidString).json")
        let recordExists = FileManager.default.fileExists(atPath: destination.path)
        if recordExists, hasScore(transferCopy) != true || hasScore(destination) != false {
            try? FileManager.default.removeItem(at: transferCopy)
            return false
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if recordExists {
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: transferCopy)
            } else {
                try FileManager.default.moveItem(at: transferCopy, to: destination)
            }
            return true
        } catch {
            if !transferCopy.lastPathComponent.hasPrefix(unsavedPrefix) {
                let name = "\(unsavedPrefix)\(recordID.uuidString)-\(UUID().uuidString).json"
                try? FileManager.default.moveItem(at: transferCopy, to: transferCopy.deletingLastPathComponent().appendingPathComponent(name))
            }
            return false
        }
    }

    /// Nil if the record can't be read.
    private static func hasScore(_ record: URL) -> Bool? {
        struct Score: Decodable { let finalScore: FinalScore? }
        return (try? Data(contentsOf: record)).flatMap { try? MatchTrackerJSON.decoder().decode(Score.self, from: $0) }.map { $0.finalScore != nil }
    }

    private static let unsavedPrefix = "unsaved-"

    /// Tries again to keep the copies `keepUnlessRecordExists` couldn't move, and only those: any other
    /// file left in the folder may be of a match the phone has had for long. The newest goes first,
    /// because the score is often in a second copy.
    /// - Returns: how many were kept as a record.
    @discardableResult
    public static func keepUnsavedCopies(from temporaryDirectory: URL, in directory: URL, lock: NSLocking) -> Int {
        func modified(_ file: URL) -> Date {
            (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        }
        let files = (try? FileManager.default.contentsOfDirectory(
            at: temporaryDirectory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files.filter { $0.lastPathComponent.hasPrefix(unsavedPrefix) }
            .sorted { modified($0) > modified($1) }
            .filter { copy in
                guard let id = UUID(uuidString: String(copy.lastPathComponent.dropFirst(unsavedPrefix.count).prefix(36))) else { return false }
                return keepUnlessRecordExists(transferCopy: copy, recordID: id, in: directory, lock: lock)
            }.count
    }
}

// MARK: - Deleted on the phone

/// The ids of matches the player deleted on the phone, kept for good. A watch that still holds a
/// deleted match (it sends it again before it has heard the first acknowledgement) must not bring
/// it back, but must still be told it may delete its copy.
public struct DeletedMatchRecords: Sendable {
    private let file: URL
    private static let lock = NSLock()

    public init(file: URL) {
        self.file = file
    }

    public func contains(_ id: UUID) -> Bool {
        Self.lock.withLock { load()?.contains(id) ?? false }
    }

    /// Every id written down. Empty when the list can't be read.
    public var ids: Set<UUID> {
        Self.lock.withLock { load() ?? [] }
    }

    /// Remembers the ids. A list that can't be read is kept beside the new one rather than overwritten.
    /// Reinstalling the app loses the list: a watch that still holds a record the player deleted
    /// before that brings it back.
    /// - Returns: whether the ids are on disk.
    @discardableResult
    public func insert(_ ids: UUID...) -> Bool { insert(Set(ids)) }

    @discardableResult
    public func insert(_ ids: Set<UUID>) -> Bool {
        Self.lock.withLock {
            var known = load() ?? []
            if load() == nil, FileManager.default.fileExists(atPath: file.path) {
                let kept = file.appendingPathExtension("unreadable")
                try? FileManager.default.removeItem(at: kept)
                try? FileManager.default.moveItem(at: file, to: kept)
            }
            known.formUnion(ids)
            guard let data = try? JSONEncoder().encode(known), (try? data.write(to: file, options: .atomic)) != nil else {
                MatchLog.error("deleted match ids not saved", category: "connectivity")
                return false
            }
            return true
        }
    }

    /// Nil when the file is there but can't be read. Callers hold the lock.
    private func load() -> Set<UUID>? {
        guard let data = try? Data(contentsOf: file) else { return [] }
        // One damaged entry doesn't cost the others: they are ids as text, and only readable ones count.
        guard let entries = try? JSONDecoder().decode([String].self, from: data) else { return nil }
        return Set(entries.compactMap(UUID.init(uuidString:)))
    }
}

/// Every match the player deleted on the phone, for what lists matches: written down as deleted, or hidden because
/// its workout couldn't be removed from Health. A deleted match isn't listed, whatever is left of it.
public struct DeletedMatches: Equatable, Sendable {
    public var writtenDown: Set<UUID>
    public var hidden: Set<UUID>

    public init(writtenDown: Set<UUID>, hidden: Set<UUID>) {
        self.writtenDown = writtenDown
        self.hidden = hidden
    }

    /// Whether this id was deleted. For a workout, or a record that knows its first id, ask `containsMatch`.
    public func contains(_ id: UUID) -> Bool { writtenDown.contains(id) || hidden.contains(id) }

    /// Whether a workout or a record belongs to a deleted match. One that only shares the first id with it had its own
    /// row in the list (an interrupted recording can leave two), so it stays, unless the match was hidden under that
    /// id: then no workout of it was there to be shown.
    /// - Parameters:
    ///   - id: the id the match has on the phone, which is its workout's.
    ///   - firstID: the id the watch gave it at kickoff, when that is known.
    public func containsMatch(_ id: UUID, firstID: UUID?) -> Bool {
        contains(id) || firstID.map(hidden.contains) == true
    }

    /// A match in the list, for deciding what deleting one covers.
    public struct Row: Sendable {
        public let id: UUID
        let recordFirstID: UUID?
        let workoutFirstID: UUID?
        let start: Date

        /// The id the watch gave the match at kickoff, as its record and its workout have it. Nil when that isn't known.
        public init(id: UUID, recordFirstID: UUID?, workoutFirstID: UUID?, start: Date) {
            self.id = id
            self.recordFirstID = recordFirstID
            self.workoutFirstID = workoutFirstID
            self.start = start
        }
    }

    /// The id the list has a match under now, when it has moved to its workout's since the player chose to delete it.
    /// Nil when it was deleted already, or when two rows could be it: a row beside it is never deleted in its place.
    public func currentID(of chosen: UUID, in rows: [Row]) -> UUID? {
        if rows.contains(where: { $0.id == chosen }) { return chosen }
        let moved = contains(chosen) ? [] : rows.filter { $0.recordFirstID == chosen }
        return moved.count == 1 ? moved[0].id : nil
    }

    /// The ids a deletion is written down under: the row's, and the one the watch sent the match with, so that it
    /// doesn't come back when the watch sends it again. Not when another row has that one too: the player kept that row,
    /// and what the watch still sends may be its record.
    public static func ids(of id: UUID, firstIDs: [UUID?], others: [Row]) -> Set<UUID> {
        Set(firstIDs.compactMap { $0 }.filter { firstID in
            !others.contains { [$0.id, $0.recordFirstID, $0.workoutFirstID].contains(firstID) }
        } + [id])
    }

    /// Whether every workout named after a match may be left out with it. Only when no other row can be one of them:
    /// the player deleted the row they chose, not the ones beside it. A row whose first id isn't known counts when it
    /// starts within an hour of the match, since a recording that was interrupted goes on soon after.
    public static func coversEveryWorkout(of id: UUID, start: Date, end: Date, others: [Row]) -> Bool {
        let around = start.addingTimeInterval(-3600)...max(start, end).addingTimeInterval(3600)
        return !others.contains { other in
            let firstIDs = [other.recordFirstID, other.workoutFirstID].compactMap { $0 }
            return firstIDs.isEmpty ? around.contains(other.start) : firstIDs.contains(id)
        }
    }
}

/// Which workouts are still to be removed from Health, when the app was closed while a match was being deleted.
///
/// A workout counts only when its own id is written down as deleted: never by time, by overlap or because it carries the
/// match's id, which another workout can share, and never because it is merely hidden. It stays while its match is still
/// on the phone under the id from kickoff: then the player deleted only one of two copies. What Health refuses is still
/// written down, so the next launch tries it again. This one doesn't.
public struct DeletionCleanup: Sendable {
    public struct Workout: Sendable {
        let id: UUID
        let firstID: UUID?
        let sourceIdentifier: String

        /// - Parameter firstID: the id the watch gave its match at kickoff.
        public init(id: UUID, firstID: UUID?, sourceIdentifier: String) {
            self.id = id
            self.firstID = firstID
            self.sourceIdentifier = sourceIdentifier
        }
    }

    /// Off, until the removal has been tried on a real iPhone: it takes workouts out of the player's Health for good.
    /// On only for a launch of a development build with `-finishDeletions YES`.
    public static func isOn(launchArguments: [String]) -> Bool {
        #if DEBUG
        guard let option = launchArguments.firstIndex(of: "-finishDeletions") else { return false }
        return launchArguments.dropFirst(option + 1).first == "YES"
        #else
        return false
        #endif
    }

    private let isOn: Bool
    private var isDone = false

    public init(isOn: Bool) {
        self.isOn = isOn
    }

    /// The workouts to remove from Health. None the second time: this launch has done its part.
    /// - Parameter hasRecord: whether a record is saved on the phone under this id.
    public mutating func workoutsToRemove(among workouts: [Workout], deleted: DeletedMatches, hasRecord: (UUID) -> Bool) -> Set<UUID> {
        guard isOn, !isDone else { return [] }
        isDone = true
        return Set(workouts.filter { workout in
            deleted.writtenDown.contains(workout.id) && WorkoutSpan.isOurs(workout.sourceIdentifier)
                && workout.firstID.map { !deleted.contains($0) && hasRecord($0) } != true
        }.map(\.id))
    }
}

// MARK: - Phone

/// Where the phone keeps what the watch sent, until it has become a record.
///
/// The bytes are written down first, before anything reads them, and are removed only once the
/// record they hold has been saved. So a file the phone can't read yet (a newer watch build) or
/// can't save (a full disk) stays here and is tried again, and nothing is acknowledged until it is
/// saved.
public struct MatchRecordInbox: Sendable {
    public enum Outcome: Equatable, Sendable {
        /// Saved as a record: the watch may be told.
        case saved(record: UUID, acknowledgement: MatchHandoff.Acknowledgement)
        /// The player deleted this match on the phone: nothing was saved, and the watch is told it may
        /// delete its copy.
        case discarded(acknowledgement: MatchHandoff.Acknowledgement)
        /// The bytes are kept but aren't a record this build can read. Not acknowledged.
        case unreadable
        /// The record couldn't be written. The bytes are kept if they could be. Not acknowledged.
        case notSaved
    }

    private let directory: URL
    private let deletedRecords: DeletedMatchRecords?

    /// - Parameter deletedRecords: matches the player deleted. What the watch sends for one of those
    ///   is acknowledged without being saved.
    public init(directory: URL, deletedRecords: DeletedMatchRecords? = nil) {
        self.directory = directory
        self.deletedRecords = deletedRecords
    }

    /// Keeps `data` and turns it into a record at `recordURL(id)`, merged over any edits already there.
    /// A record with nothing saved yet is written exactly as it arrived, so what this build doesn't
    /// know about it survives. Merging over an existing record goes through this build's model, which
    /// drops fields it doesn't know.
    public func receive(_ data: Data, recordURL: (UUID) -> URL) -> Outcome {
        let digest = MatchHandoff.digest(of: data)
        let file = directory.appendingPathComponent("\(digest).json")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
        } catch {
            MatchLog.error("watch record not kept (\(data.count) bytes): \(error.localizedDescription)", category: "connectivity")
            return .notSaved
        }
        return process(file, recordURL: recordURL)
    }

    /// Tries again what an earlier attempt couldn't finish.
    public func retryWaiting(recordURL: (UUID) -> URL) -> [Outcome] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.map { process($0, recordURL: recordURL) }
    }

    /// How many received files still wait to become records.
    public var waitingCount: Int {
        ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }.count
    }

    private func process(_ file: URL, recordURL: (UUID) -> URL) -> Outcome {
        guard let data = try? Data(contentsOf: file),
              let received = try? MatchTrackerJSON.decoder().decode(MatchRecord.self, from: data) else {
            removeIfSuperseded(file, recordURL: recordURL)
            MatchLog.error("watch record can't be read by this build; kept for later", category: "connectivity")
            return .unreadable
        }
        let acknowledgement = MatchHandoff.Acknowledgement(recordID: received.id, digest: MatchHandoff.digest(of: data))
        func isDeleted() -> Bool {
            deletedRecords?.contains(received.id) == true || received.originalID.map { deletedRecords?.contains($0) == true } == true
        }
        if isDeleted() {
            try? FileManager.default.removeItem(at: file)
            return .discarded(acknowledgement: acknowledgement)
        }
        let url = recordURL(received.id)
        let existingData = try? Data(contentsOf: url)
        let existing = existingData.flatMap { try? MatchTrackerJSON.decoder().decode(MatchRecord.self, from: $0) }
        do {
            // Identical bytes are written as they are: merging would drop what this build doesn't know.
            let bytes = existingData == data ? data
                : try existing.map { try MatchTrackerJSON.encoder().encode(received.keepingEdits(from: $0)) } ?? data
            try bytes.write(to: url, options: .atomic)
        } catch {
            MatchLog.error("watch record \(received.id) not saved: \(error.localizedDescription)", category: "connectivity")
            return .notSaved
        }
        // Deleted while this was being written: nothing stays behind.
        if isDeleted() {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: file)
            return .discarded(acknowledgement: acknowledgement)
        }
        try? FileManager.default.removeItem(at: file)
        return .saved(record: received.id, acknowledgement: acknowledgement)
    }

    /// A file this build can't read is kept for a newer build, unless the record it holds has been
    /// saved since from a copy the watch sent later (and so was acknowledged).
    private func removeIfSuperseded(_ file: URL, recordURL: (UUID) -> URL) {
        struct Header: Decodable { let id: UUID }
        guard let header = (try? Data(contentsOf: file)).flatMap({ try? JSONDecoder().decode(Header.self, from: $0) }),
              let received = modificationDate(of: file),
              let saved = modificationDate(of: recordURL(header.id)), saved > received else { return }
        try? FileManager.default.removeItem(at: file)
    }

    private func modificationDate(of url: URL) -> Date? {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }
}

// MARK: - Watch

/// What the watch has sent and heard back about each finished record, kept in a file so it survives
/// a relaunch. It decides, for each record still on the watch, whether to delete it, send it, or
/// leave it be.
public final class HandoffLedger: @unchecked Sendable {
    public enum Decision: Equatable, Sendable {
        /// The phone has exactly this record saved.
        case delete
        case send
        case wait
    }

    private struct Entry: Codable {
        var sends = 0
        var lastSentAt: Date?
        var acknowledgedDigest: String?
    }

    /// What is kept in the file. A file written by an earlier build is just the entries.
    private struct Stored: Codable {
        var entries: [UUID: Entry] = [:]
        var everAcknowledged = false
        var phoneVersion: String?
        var reachabilityRestartedAt: Date?
    }

    private let file: URL
    private let lock = NSLock()
    private var entries: [UUID: Entry]
    private var everAcknowledged: Bool
    private var phoneVersion: String?
    private var reachabilityRestartedAt: Date?

    public init(file: URL) {
        self.file = file
        let data = try? Data(contentsOf: file)
        let stored = data.flatMap { try? MatchTrackerJSON.decoder().decode(Stored.self, from: $0) }
            ?? Stored(entries: data.flatMap { try? MatchTrackerJSON.decoder().decode([UUID: Entry].self, from: $0) } ?? [:])
        entries = stored.entries
        everAcknowledged = stored.everAcknowledged
        phoneVersion = stored.phoneVersion
        reachabilityRestartedAt = stored.reachabilityRestartedAt
    }

    public func recordSend(of id: UUID, at date: Date = Date()) {
        update(id) { entry in
            entry.sends += 1
            entry.lastSentAt = date
        }
    }

    /// The phone says it saved the record whose bytes have `digest`. Hearing again lets a changed
    /// record be sent afresh. A phone that answers at all is working, so every record's wait starts over.
    public func recordAcknowledgement(_ acknowledgement: MatchHandoff.Acknowledgement, at date: Date = Date()) {
        lock.withLock {
            everAcknowledged = true
            startOver(asOf: date)
            var entry = entries[acknowledgement.recordID] ?? Entry()
            entry.acknowledgedDigest = acknowledgement.digest
            entry.sends = 0
            entries[acknowledgement.recordID] = entry
            save()
        }
    }

    /// The phone became reachable: whatever it didn't take before may go now. Only for a phone that
    /// has acknowledged something before (one that never has is on its daily schedule), at most once
    /// an hour, and never while a match is being recorded.
    public func phoneBecameReachable(at date: Date = Date(), whileRecording: Bool = false) {
        lock.withLock {
            guard everAcknowledged, !whileRecording else { return }
            if let last = reachabilityRestartedAt, date.timeIntervalSince(last) < MatchHandoff.minimumResendInterval { return }
            reachabilityRestartedAt = date
            startOver(asOf: date)
            save()
        }
    }

    /// The phone reports the build it runs. A different one may understand what the last couldn't.
    public func phoneReported(version: String, at date: Date = Date()) {
        lock.withLock {
            guard phoneVersion != version else { return }
            phoneVersion = version
            startOver(asOf: date)
            save()
        }
    }

    /// Callers hold the lock. Records sent only moments ago keep waiting.
    private func startOver(asOf date: Date) {
        for (id, var entry) in entries where entry.sends > 0 {
            guard let lastSentAt = entry.lastSentAt,
                  date.timeIntervalSince(lastSentAt) >= MatchHandoff.restartGracePeriod else { continue }
            entry.sends = 0
            entries[id] = entry
        }
    }

    public func forget(_ id: UUID) {
        lock.withLock {
            entries[id] = nil
            save()
        }
    }

    /// Forgets records that are no longer on the watch.
    public func forgetAll(except ids: Set<UUID>) {
        lock.withLock {
            let stale = entries.keys.filter { !ids.contains($0) }
            guard !stale.isEmpty else { return }
            stale.forEach { entries[$0] = nil }
            save()
        }
    }

    /// What to do with the record still on the watch, whose bytes have `currentDigest`. Only an
    /// acknowledgement of exactly these bytes deletes anything. The digest is worked out only when
    /// an acknowledgement exists to compare it with.
    public func decision(for id: UUID, currentDigest: @autoclosure () -> String, now: Date = Date()) -> Decision {
        let (entry, everAcknowledged) = lock.withLock { (entries[id] ?? Entry(), self.everAcknowledged) }
        if let acknowledged = entry.acknowledgedDigest, acknowledged == currentDigest() { return .delete }
        guard entry.sends > 0, let lastSentAt = entry.lastSentAt else { return .send }
        let interval = everAcknowledged && entry.sends < MatchHandoff.hourlySends
            ? MatchHandoff.minimumResendInterval : MatchHandoff.dailyResendInterval
        return now.timeIntervalSince(lastSentAt) >= interval ? .send : .wait
    }

    private func update(_ id: UUID, _ change: (inout Entry) -> Void) {
        lock.withLock {
            var entry = entries[id] ?? Entry()
            change(&entry)
            entries[id] = entry
            save()
        }
    }

    /// Callers hold the lock.
    private func save() {
        let stored = Stored(entries: entries, everAcknowledged: everAcknowledged, phoneVersion: phoneVersion,
                            reachabilityRestartedAt: reachabilityRestartedAt)
        guard let data = try? MatchTrackerJSON.encoder().encode(stored) else { return }
        try? data.write(to: file, options: .atomic)
    }
}
