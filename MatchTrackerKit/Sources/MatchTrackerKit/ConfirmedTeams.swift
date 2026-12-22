import Foundation

/// The teams the server has confirmed. Every change goes through here and under one lock, so two changes
/// made at the same moment (the queue's and the main thread's) can't overwrite each other.
public final class ConfirmedTeams: @unchecked Sendable {
    private let lock = NSLock()
    private let read: @Sendable () -> [String]
    private let write: @Sendable ([String]) -> Void

    public init(read: @escaping @Sendable () -> [String], write: @escaping @Sendable ([String]) -> Void) {
        self.read = read
        self.write = write
    }

    public var codes: [String] { lock.withLock { read() } }

    public func replace(with codes: [String]) { lock.withLock { write(codes) } }

    public func change(_ edit: (inout [String]) -> Void) {
        lock.withLock {
            var codes = read()
            edit(&codes)
            write(codes)
        }
    }
}
