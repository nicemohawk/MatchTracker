import Foundation

/// The matches marked as sent. Every change goes through here and under one lock, so a mark made on the main
/// thread and a mark taken off by the queue can't overwrite each other.
public final class UploadedMatchMarks: @unchecked Sendable {
    private let lock = NSLock()
    private let read: @Sendable () -> [String]
    private let write: @Sendable ([String]) -> Void

    public init(read: @escaping @Sendable () -> [String], write: @escaping @Sendable ([String]) -> Void) {
        self.read = read
        self.write = write
    }

    public var ids: Set<UUID> { lock.withLock { Set(read().compactMap(UUID.init)) } }

    public func mark(_ ids: [UUID]) {
        change { set in ids.forEach { set.insert($0) } }
    }

    public func unmark(_ ids: [UUID]) {
        change { set in ids.forEach { set.remove($0) } }
    }

    public func removeAll() { lock.withLock { write([]) } }

    private func change(_ edit: (inout Set<UUID>) -> Void) {
        lock.withLock {
            var set = Set(read().compactMap(UUID.init))
            edit(&set)
            write(set.map(\.uuidString))
        }
    }
}
