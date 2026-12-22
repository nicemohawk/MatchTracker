import CryptoKit
import Foundation

/// The watch hands each finished match record to the phone, and keeps its own copy until the phone
/// says it has the record saved. These types hold the decisions on both sides, so they can be tested
/// without a watch.
///
/// The phone's word is an acknowledgement sent by record id, with a digest of the exact bytes it
/// saved, so a record that changed on the watch since (the final score, say) isn't mistaken for the
/// one the phone has. A watch talking to a phone that never acknowledges (an older build) keeps its
/// copies and stops resending after `maximumSends`; it never deletes what wasn't acknowledged.
public enum MatchHandoff {
    /// The `transferUserInfo` key the phone's acknowledgement travels under.
    public static let acknowledgementKey = "matchRecordAck"
    /// Transfers of one unacknowledged record before the watch stops sending it again.
    public static let maximumSends = 4
    /// Least time between two sends of the same record.
    public static let minimumResendInterval: TimeInterval = 3600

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
        /// The bytes are kept but aren't a record this build can read. Not acknowledged.
        case unreadable
        /// The record couldn't be written. The bytes are kept if they could be. Not acknowledged.
        case notSaved
    }

    private let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    /// Keeps `data` and turns it into a record at `recordURL(id)`, merged over any edits already there.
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
            MatchLog.error("watch record can't be read by this build; kept for later", category: "connectivity")
            return .unreadable
        }
        let url = recordURL(received.id)
        let existing = (try? Data(contentsOf: url)).flatMap { try? MatchTrackerJSON.decoder().decode(MatchRecord.self, from: $0) }
        let record = existing.map(received.keepingEdits(from:)) ?? received
        do {
            try MatchTrackerJSON.encoder().encode(record).write(to: url, options: .atomic)
        } catch {
            MatchLog.error("watch record \(received.id) not saved: \(error.localizedDescription)", category: "connectivity")
            return .notSaved
        }
        try? FileManager.default.removeItem(at: file)
        return .saved(record: record.id,
                      acknowledgement: MatchHandoff.Acknowledgement(recordID: received.id, digest: MatchHandoff.digest(of: data)))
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

    private let file: URL
    private let lock = NSLock()
    private var entries: [UUID: Entry]

    public init(file: URL) {
        self.file = file
        let stored = (try? Data(contentsOf: file)).flatMap { try? MatchTrackerJSON.decoder().decode([UUID: Entry].self, from: $0) }
        entries = stored ?? [:]
    }

    public func recordSend(of id: UUID, at date: Date = Date()) {
        update(id) { entry in
            entry.sends += 1
            entry.lastSentAt = date
        }
    }

    /// The phone says it saved the record whose bytes have `digest`. Hearing again lets a changed
    /// record be sent afresh.
    public func recordAcknowledgement(_ acknowledgement: MatchHandoff.Acknowledgement) {
        update(acknowledgement.recordID) { entry in
            entry.acknowledgedDigest = acknowledgement.digest
            entry.sends = 0
        }
    }

    public func forget(_ id: UUID) {
        lock.withLock {
            entries[id] = nil
            save()
        }
    }

    /// What to do with the record still on the watch, whose bytes have `currentDigest`.
    /// Only an acknowledgement of exactly these bytes deletes anything.
    public func decision(for id: UUID, currentDigest: String, now: Date = Date()) -> Decision {
        let entry = lock.withLock { entries[id] ?? Entry() }
        if entry.acknowledgedDigest == currentDigest { return .delete }
        guard entry.sends > 0, let lastSentAt = entry.lastSentAt else { return .send }
        guard entry.sends < MatchHandoff.maximumSends,
              now.timeIntervalSince(lastSentAt) >= MatchHandoff.minimumResendInterval else { return .wait }
        return .send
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
        guard let data = try? MatchTrackerJSON.encoder().encode(entries) else { return }
        try? data.write(to: file, options: .atomic)
    }
}
