import Foundation

// MARK: - What the Keychain said

/// What a Keychain read came back with. A locked Keychain (before the first unlock after a restart)
/// is not an empty one, and nothing may be decided from it.
public enum KeychainReading: Equatable, Sendable {
    case found(String)
    case missing
    case unavailable
}

// MARK: - The decision

/// What to do with the device id, given what the app group's defaults and the Keychain hold.
public enum DeviceIdentityDecision: Equatable, Sendable {
    /// The id in the defaults stands.
    case keep(UUID)
    /// The Keychain holds an id the defaults don't (or hold another): the Keychain's is this phone's.
    case useKeychainID(UUID)
    /// The defaults hold the id and the Keychain doesn't yet: write it there.
    case recordInKeychain(UUID)
    /// Make a new id. `restoredFromAnotherPhone` is true when the defaults came from a backup of another phone.
    case newDevice(restoredFromAnotherPhone: Bool)
    /// The Keychain can't be read right now: change nothing, and make no id.
    case wait
}

public enum DeviceIdentityPolicy {
    /// - Parameters:
    ///   - defaultsID: the id in the app group's defaults, which a backup carries to another phone.
    ///   - marker: the id the Keychain holds, which stays on this phone.
    ///   - secret: the secret the Keychain holds for `defaultsID`, also this-phone-only.
    ///   - flagIsSet: `deviceIDIsInKeychain` in the defaults: whether this build has ever written the marker.
    ///   - erased: ids that were erased. They are refused wherever they are read from, as if not there.
    public static func decide(defaultsID storedID: UUID?, marker: KeychainReading, secret: KeychainReading, flagIsSet: Bool,
                              erased: Set<UUID> = []) -> DeviceIdentityDecision {
        if marker == .unavailable { return .wait }
        let defaultsID = storedID.flatMap { erased.contains($0) ? nil : $0 }
        let markedID: UUID? = if case .found(let value) = marker { UUID(uuidString: value).flatMap { erased.contains($0) ? nil : $0 } } else { nil }
        guard let defaultsID else {
            if let markedID { return .useKeychainID(markedID) }
            return .newDevice(restoredFromAnotherPhone: false)
        }
        if let markedID { return markedID == defaultsID ? .keep(defaultsID) : .useKeychainID(markedID) }
        // No marker. The secret for this id being here means this is the phone that registered it.
        switch secret {
        case .found, .unavailable: return .recordInKeychain(defaultsID)
        case .missing: break
        }
        // A device updating from an earlier build has never written the marker; a restore has the flag but not the marker.
        return flagIsSet ? .newDevice(restoredFromAnotherPhone: true) : .recordInKeychain(defaultsID)
    }
}

// MARK: - Keeping it

/// The Keychain items the id depends on. All of them stay on this phone and are readable after first unlock.
public protocol IdentityKeychain: Sendable {
    func marker() -> KeychainReading
    /// Whether the marker was written.
    @discardableResult func setMarker(_ id: UUID) -> Bool
    func secret(for id: UUID) -> KeychainReading
    /// Removes the marker, and the secret and attestation key filed under `id`. Whether all of it is gone.
    @discardableResult func removeEverything(for id: UUID) -> Bool
}

/// What the app group's defaults hold. A backup carries these to another phone.
public protocol IdentityDefaults: AnyObject, Sendable {
    var deviceID: UUID? { get set }
    /// Written whenever the marker is: this build has put the id in the Keychain.
    var deviceIDIsInKeychain: Bool { get set }
    var restoredFromAnotherPhone: Bool { get set }
    /// Forgetting the identity couldn't remove everything from the Keychain: it is tried again at the next ask.
    var forgetIsPending: Bool { get set }
    /// Ids that were erased, kept (a few) so that none is taken back from wherever it is still readable.
    var erasedDeviceIDs: [UUID] { get set }
    /// A new id starts with a clean retry schedule.
    func clearRegistrationBackoff()
}

/// Decides, each time the id is asked for, whether the stored one stands (see `DeviceIdentityPolicy`),
/// and carries the decision out.
public final class DeviceIdentityKeeper: @unchecked Sendable {
    private let keychain: IdentityKeychain
    private let defaults: IdentityDefaults
    private let makeID: @Sendable () -> UUID
    private let onNewIdentity: @Sendable () -> Void
    private let lock = NSLock()
    /// A removal that keeps failing is tried once per launch and at each forget, not at every read.
    private var removalTriedThisLaunch = false

    /// - Parameter onNewIdentity: called when the id changed to one the server may not have heard of,
    ///   so the caller can forget what it told the server about the old one.
    public init(keychain: IdentityKeychain, defaults: IdentityDefaults, makeID: @escaping @Sendable () -> UUID = { UUID() },
                onNewIdentity: @escaping @Sendable () -> Void = {}) {
        self.keychain = keychain
        self.defaults = defaults
        self.makeID = makeID
        self.onNewIdentity = onNewIdentity
    }

    /// Nil while the Keychain can't be read and there is no id yet: none is made until it can be.
    public var deviceID: UUID? {
        let (id, isNew) = lock.withLock { resolve() }
        if isNew { onNewIdentity() }
        return id
    }

    /// Whether the Keychain can't be read right now (the phone hasn't been unlocked since it started).
    public var isLocked: Bool {
        lock.withLock { keychain.marker() == .unavailable }
    }

    /// Takes `id` as this device's, in the defaults and the Keychain.
    public func replace(with id: UUID) {
        lock.withLock { write(id) }
    }

    /// Nothing is left that could bring the current id back: the next ask makes a new one.
    /// The id is noted as erased first, so if the Keychain won't give up what it holds the id is still never
    /// taken back, a new one is made, and the removal is tried again at the next ask. While the Keychain
    /// can't be read at all, no id is made.
    public func forget() {
        lock.withLock {
            var ids = defaults.erasedDeviceIDs
            if let id = defaults.deviceID { ids.append(id) }
            if case .found(let value) = keychain.marker(), let marked = UUID(uuidString: value) { ids.append(marked) }
            defaults.erasedDeviceIDs = ids.reduce(into: [UUID]()) { if !$0.contains($1) { $0.append($1) } }
            // The id no longer stands, whether or not the Keychain lets go of what it holds.
            defaults.deviceID = nil
            defaults.deviceIDIsInKeychain = false
            defaults.restoredFromAnotherPhone = false
            defaults.clearRegistrationBackoff()
            retryRemoval()
        }
    }

    /// Called with the lock held. Tries to remove what belongs to the erased ids, and only that: neither the
    /// current id nor the other defaults are touched, and the marker goes only while it holds an erased id.
    /// An id stays in the list while its removal is pending.
    private func retryRemoval() {
        let markerCanBeRead = keychain.marker() != .unavailable
        if markerCanBeRead { removalTriedThisLaunch = true }
        var removed = markerCanBeRead   // a marker that can't be read is not a marker that is gone
        for id in defaults.erasedDeviceIDs { removed = keychain.removeEverything(for: id) && removed }
        defaults.forgetIsPending = !removed
        if removed, defaults.erasedDeviceIDs.count > Self.erasedIDsKept {
            defaults.erasedDeviceIDs = Array(defaults.erasedDeviceIDs.suffix(Self.erasedIDsKept))
        }
    }

    private static let erasedIDsKept = 8

    /// Called with the lock held.
    private func resolve() -> (UUID?, isNew: Bool) {
        // A forgotten identity that is still in the Keychain is tried again; it is not given out again either way.
        let stored = defaults.deviceID
        if defaults.forgetIsPending {
            // What was forgotten stays forgotten.
            if stored == nil, case .found(let value) = keychain.marker(), let marked = UUID(uuidString: value),
               !defaults.erasedDeviceIDs.contains(marked) {
                defaults.erasedDeviceIDs.append(marked)
            }
            if !removalTriedThisLaunch || stored == nil { retryRemoval() }
        }
        let marker = keychain.marker()
        let secret = stored.map { keychain.secret(for: $0) } ?? .missing
        switch DeviceIdentityPolicy.decide(defaultsID: stored, marker: marker, secret: secret, flagIsSet: defaults.deviceIDIsInKeychain,
                                            erased: Set(defaults.erasedDeviceIDs)) {
        case .keep(let id):
            if !defaults.deviceIDIsInKeychain { defaults.deviceIDIsInKeychain = true }
            return (id, false)
        case .useKeychainID(let id):
            write(id)
            // With no id before, nothing was told to the server under another one.
            return (id, stored != nil)
        case .recordInKeychain(let id):
            write(id)
            return (id, false)
        case .newDevice(let restored):
            let id = makeID()
            defaults.clearRegistrationBackoff()
            if restored { defaults.restoredFromAnotherPhone = true }
            write(id)
            return (id, stored != nil)
        case .wait:
            return (stored, false)
        }
    }

    private func write(_ id: UUID) {
        defaults.deviceID = id
        // The flag says the marker is there: only true when it was written.
        defaults.deviceIDIsInKeychain = keychain.setMarker(id)
    }
}
