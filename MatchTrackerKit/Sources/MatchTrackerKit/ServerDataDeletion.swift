import Foundation

/// Deleting what the server holds about this player, in a way that survives the app being killed.
///
/// A marker is written before the request goes out and stays until the outcome is known. While it is
/// set nothing is uploaded: a queued upload that landed after the server deleted would put the data
/// back. If the app is killed, or the answer is lost, the next launch asks again (deleting twice is
/// harmless) before anything is sent.
public final class ServerDataDeletion: @unchecked Sendable {
    public enum DeletionError: Error, Equatable, Sendable {
        /// Another request is already on its way.
        case alreadyInProgress
    }

    private static let markerKey = "serverDeletionRequestedAt"

    private let defaults: UserDefaults
    private let queue: UploadQueue
    private let request: @Sendable () async throws -> Void
    private let lock = NSLock()
    private var isRunning = false

    /// - Parameter request: sends the deletion to the server.
    public init(defaults: UserDefaults, queue: UploadQueue, request: @escaping @Sendable () async throws -> Void) {
        self.defaults = defaults
        self.queue = queue
        self.request = request
        // A kill left a request unanswered: nothing is sent until it has been.
        if Self.isPending(in: defaults) { Task { await queue.suspend() } }
    }

    /// Whether a deletion was asked for and hasn't been answered. Uploads and registration wait.
    public static func isPending(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: markerKey) != nil
    }

    public var isPending: Bool { Self.isPending(in: defaults) }

    /// Asks the server to delete everything. On success what waits in the queue is discarded as well.
    /// - Throws: what the server or the network said. After a definite refusal, sending resumes. After
    ///   an answer that doesn't say whether it happened (no connection, a timeout, a server error), the
    ///   marker stays and so does the hold, until a later attempt gets an answer.
    public func run() async throws {
        guard begin() else { throw DeletionError.alreadyInProgress }
        defer { end() }
        if !isPending { defaults.set(Date(), forKey: Self.markerKey) }
        await queue.suspend()
        do {
            try await request()
            queue.discardAll()
            defaults.removeObject(forKey: Self.markerKey)
            queue.resume()
        } catch {
            if Self.wasDefinitelyRefused(error) {
                defaults.removeObject(forKey: Self.markerKey)
                queue.resume()
            }
            throw error
        }
    }

    /// At launch, and before anything is sent: asks again if the last request never got an answer.
    /// - Returns: whether the server deleted now. False when nothing was pending, or it still isn't known.
    @discardableResult
    public func finishIfPending() async -> Bool {
        guard isPending else { return false }
        return (try? await run()) != nil
    }

    /// Answers where the server certainly didn't delete, so uploads may go on: it said no, or the
    /// request never left the device.
    static func wasDefinitelyRefused(_ error: Error) -> Bool {
        switch error {
        case APIError.httpStatus(let status), APIError.rejected(let status, _):
            return (400..<500).contains(status) && status != 408 && status != 429
        case is APIError:
            return true
        case DeviceRegistrationError.backingOff:
            return false
        case is DeviceRegistrationError:
            return true
        default:
            return false
        }
    }

    private func begin() -> Bool {
        lock.withLock {
            guard !isRunning else { return false }
            isRunning = true
            return true
        }
    }

    private func end() {
        lock.withLock { isRunning = false }
    }
}
