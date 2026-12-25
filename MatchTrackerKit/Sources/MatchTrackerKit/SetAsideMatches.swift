import Foundation

/// Matches whose file on the watch couldn't be read when the app came back, or that couldn't be saved when they ended.
/// The next match writes to the same file, so such a one is kept here and tried again at each launch, instead of being
/// written over.
///
/// It becomes a match of its own only if no match with its id was saved. It is never merged into one: a goal entered
/// again can't be told from a second goal.
public struct SetAsideMatches: Sendable {
    /// For files that still can't be read. One that can is a match again, however old.
    public static let limit = 3
    public static let keptFor: TimeInterval = 30 * 86400

    private let directory: URL
    /// An empty file for each id: whatever makes a match unreadable can't make this list unreadable too.
    private var savedIDs: URL { directory.appendingPathComponent("saved", isDirectory: true) }
    private static let lock = NSLock()

    public init(directory: URL) {
        self.directory = directory
    }

    /// Moves the file here. Its modification date, when the match was last known alive, goes with it.
    public func setAside(_ file: URL, now: Date = Date()) throws {
        try Self.lock.withLock {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: file, to: directory.appendingPathComponent("\(Int(now.timeIntervalSince1970))_\(UUID().uuidString).json"))
        }
    }

    /// Notes a match that was saved, under every id it has had. An id outlives any file that could be the same match:
    /// none is dropped while a file is here, whatever the watch's clock says.
    public func noteSaved(_ ids: [UUID], now: Date = Date()) {
        Self.lock.withLock {
            try? FileManager.default.createDirectory(at: savedIDs, withIntermediateDirectories: true)
            for id in ids {
                FileManager.default.createFile(atPath: savedIDs.appendingPathComponent(id.uuidString).path, contents: nil,
                                               attributes: [.modificationDate: now])
            }
            guard let files, files.isEmpty else { return }
            for id in (try? Self.contents(of: savedIDs)) ?? [] where now.timeIntervalSince(Self.modified(id) ?? now) >= 2 * Self.keptFor {
                try? FileManager.default.removeItem(at: id)
            }
        }
    }

    /// Whether this match was saved, also once its record has left the watch.
    public func isSaved(_ id: UUID) -> Bool {
        FileManager.default.fileExists(atPath: savedIDs.appendingPathComponent(id.uuidString).path)
    }

    /// The ones that can be read now and weren't saved otherwise, with when each was last known alive. Drops what was
    /// saved already, and unreadable ones that are too old or too many.
    /// - Parameter isSaved: whether a finished record of this match is on the watch.
    public func readable(now: Date = Date(), isSaved: (MatchRecord) -> Bool = { _ in false }) -> [(file: URL, record: MatchRecord, lastSeen: Date)] {
        Self.lock.withLock {
            var unreadable = 0
            // Newest first, by the date in the name.
            return (files ?? []).sorted { $0.lastPathComponent > $1.lastPathComponent }.compactMap { file in
                guard let record = (try? Data(contentsOf: file)).flatMap({ try? MatchTrackerJSON.decoder().decode(MatchRecord.self, from: $0) }) else {
                    unreadable += 1
                    let setAside = file.lastPathComponent.split(separator: "_").first.flatMap { TimeInterval($0) } ?? now.timeIntervalSince1970
                    if unreadable > Self.limit || now.timeIntervalSince1970 - setAside >= Self.keptFor { try? FileManager.default.removeItem(at: file) }
                    return nil
                }
                if self.isSaved(record.id) || isSaved(record) {
                    try? FileManager.default.removeItem(at: file)
                    return nil
                }
                return (file, record, Self.modified(file) ?? record.startDate)
            }
        }
    }

    /// Whether no file is waiting here. False when that can't be told.
    public var isEmpty: Bool {
        !FileManager.default.fileExists(atPath: directory.path) || files?.isEmpty == true
    }

    /// Nil when the folder can't be listed.
    private var files: [URL]? {
        try? Self.contents(of: directory).filter { $0.pathExtension == "json" }
    }

    private static func contents(of folder: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])
    }

    private static func modified(_ file: URL) -> Date? {
        (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }
}
