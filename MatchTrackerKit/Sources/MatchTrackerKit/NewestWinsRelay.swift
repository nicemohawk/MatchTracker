import Foundation

/// Keeps a stream of state updates to one request in flight at a time, newest first: while one is
/// being sent, only the latest that arrives is remembered, and it goes next. Nothing stacks up on a
/// slow connection, and an older state is never sent after a newer one.
///
/// A plain value for the owner to keep: it does no sending and no locking of its own, so use it from
/// one actor.
public struct NewestWinsRelay<Value> {
    private var isSending = false
    private var newest: Value?

    public init() {}

    /// A new state has arrived. Returns it when nothing is in flight, so the caller should send it
    /// now; otherwise it is kept (replacing any older one waiting) and nil comes back.
    public mutating func offer(_ value: Value) -> Value? {
        guard !isSending else {
            newest = value
            return nil
        }
        isSending = true
        return value
    }

    /// The request in flight is over. Returns the newest state that arrived meanwhile, to send next,
    /// or nil when the relay is idle again.
    public mutating func finished() -> Value? {
        guard let next = newest else {
            isSending = false
            return nil
        }
        newest = nil
        return next
    }

    /// Forgets anything waiting and goes idle, for when sending should stop for a while.
    public mutating func cancel() {
        newest = nil
        isSending = false
    }
}
