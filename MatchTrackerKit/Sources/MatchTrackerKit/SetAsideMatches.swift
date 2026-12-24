import Foundation

/// Matches whose file on the watch couldn't be read when the app came back. The next match writes to the same file, so
/// an unreadable one is kept here and tried again at each launch, instead of being written over.
///
/// It becomes a match of its own only if no match with its id was saved. It is never merged into one: a goal entered
/// again can't be told from a second goal.
public struct SetAsideMatches: Sendable {
    public static let limit = 3
    public static let keptFor: TimeInterval = 30 * 86400

    private let directory: URL
    private var savedList: URL { directory.appendingPathComponent("saved.plist") }
    private static let lock = NSLock()

    public init(directory: URL) {
        self.directory = directory
    }

    /// Moves the file here. Its modification date, when the match was last known alive, goes with it.
    public func setAside(_ file: URL) throws {
        try Self.lock.withLock {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: file, to: directory.appendingPathComponent("\(UUID().uuidString).json"))
        }
    }

    /// Notes a match that was saved, under every id it has had. An id outlives any file that could be the same match:
    /// none is dropped while a file is here, whatever the watch's clock says.
    public func noteSaved(_ ids: [UUID], now: Date = Date()) {
        Self.lock.withLock {
            var saved = savedDates
            if files.isEmpty { saved = saved.filter { now.timeIntervalSince($0.value) < 2 * Self.keptFor } }
            for id in ids { saved[id.uuidString] = now }
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? PropertyListEncoder().encode(saved).write(to: savedList, options: .atomic)
        }
    }

    /// The ones that can be read now and weren't saved otherwise, with when each was last known alive. Drops what is
    /// too old or saved already, and the oldest unreadable ones past the limit.
    public func readable(now: Date = Date()) -> [(file: URL, record: MatchRecord, lastSeen: Date)] {
        Self.lock.withLock {
            let files = files
                .map { (file: $0, lastSeen: (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? now) }
                .sorted { $0.lastSeen > $1.lastSeen }
            let saved = savedDates
            var unreadable = 0
            return files.compactMap { file, lastSeen in
                let record = (try? Data(contentsOf: file)).flatMap { try? MatchTrackerJSON.decoder().decode(MatchRecord.self, from: $0) }
                if record == nil { unreadable += 1 }
                guard now.timeIntervalSince(lastSeen) < Self.keptFor, unreadable <= Self.limit || record != nil,
                      record.map({ saved[$0.id.uuidString] == nil }) ?? true else {
                    try? FileManager.default.removeItem(at: file)
                    return nil
                }
                return record.map { (file, $0, lastSeen) }
            }
        }
    }

    private var files: [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.pathExtension == "json" }
    }

    private var savedDates: [String: Date] {
        (try? Data(contentsOf: savedList)).flatMap { try? PropertyListDecoder().decode([String: Date].self, from: $0) } ?? [:]
    }
}
