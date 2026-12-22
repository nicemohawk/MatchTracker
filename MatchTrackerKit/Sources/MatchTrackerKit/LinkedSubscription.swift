import Foundation

/// What to say when the server won't take a subscription because it is linked to another phone.
public enum LinkedSubscription {
    public enum Message: Equatable, Sendable {
        /// This phone is new: the other phone is the previous one.
        case previousPhone
        /// Any other phone: it may not be the player's old one.
        case anotherPhone
    }

    /// Nil for a problem the player can't act on that way.
    public static func message(for problem: ReceiptProblem?, phoneIsNew: Bool) -> Message? {
        guard problem?.isLinkedToAnotherPhone == true else { return nil }
        return phoneIsNew ? .previousPhone : .anotherPhone
    }
}

/// The subscriptions the server kept out because they are linked to another phone, by Apple's id for the
/// subscription (never the receipt). When one is taken later, the player is told once.
public struct LinkedSubscriptionIDs: Codable, Equatable, Sendable {
    public private(set) var refused: [String] = []

    public init() {}

    public mutating func refusing(_ id: String) {
        if !refused.contains(id) { refused.append(id) }
    }

    /// Whether `id` was refused before and is taken now. True only once: it is forgotten here.
    public mutating func taking(_ id: String) -> Bool {
        guard refused.contains(id) else { return false }
        refused.removeAll { $0 == id }
        return true
    }
}
