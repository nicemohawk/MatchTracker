// DeviceRegistration.swift
// MatchTracker

import Foundation
import DeviceCheck
import MatchTrackerKit

/// This install's backend credentials: one registrar for the whole app. Only the phone app talks to
/// the backend; the watch and widgets never register, and App Attest doesn't work in extensions.
enum DeviceRegistration {
    static let credentials = KeychainDeviceCredentialStore(onNewIdentity: forgetConfirmedTeams)

    static let registrar = DeviceRegistrar(
        baseURL: { SettingsStore.shared.baseURL },
        attestation: AppAttestService(),
        store: credentials,
        // Simulator builds can't attest. Only DEBUG may go without, against a server set up to allow it.
        allowsUnattested: allowsUnattested,
        // The one gate for everything the phone sends: nothing leaves until the player has said
        // they're 13 or over, so under 13 and not yet asked both send nothing at all.
        // While a deletion of the player's server data waits, only that request goes.
        isPermitted: { isServerDeletion in
            isSendingPermitted && ServerDataDeletion.allowsSending(in: AppGroup.defaults, isServerDeletion: isServerDeletion)
        },
        // A new device id has told the server nothing yet: every team has to be joined again.
        deviceIDChanged: forgetConfirmedTeams
    )

    /// Whether anything at all may be sent to the backend from this phone.
    static var isSendingPermitted: Bool { SettingsStore.shared.isThirteenOrOver == true }

    private static let forgetConfirmedTeams: @Sendable () -> Void = {
        SettingsStore.shared.confirmedTeams = []
        NotificationCenter.default.post(name: .serverIdentityForgotten, object: nil)
    }

    private static var allowsUnattested: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }
}

/// The real App Attest, with `DCError` reduced to what the registration flow reacts to.
struct AppAttestService: DeviceAttestation {
    var isSupported: Bool { DCAppAttestService.shared.isSupported }

    func generateKey() async throws -> String {
        do {
            return try await DCAppAttestService.shared.generateKey()
        } catch {
            throw Self.translated(error)
        }
    }

    func attestKey(_ keyID: String, clientDataHash: Data) async throws -> Data {
        do {
            return try await DCAppAttestService.shared.attestKey(keyID, clientDataHash: clientDataHash)
        } catch {
            throw Self.translated(error)
        }
    }

    private static func translated(_ error: Error) -> Error {
        guard let error = error as? DCError else { return error }
        switch error.code {
        case .invalidKey: return DeviceAttestationError.invalidKey
        case .serverUnavailable: return DeviceAttestationError.serverUnavailable
        default: return error
        }
    }
}

/// The secret and its App Attest key live in the Keychain, readable after first unlock (background
/// refresh uploads while the phone is locked) and never restored from a backup. Both are filed under
/// the device id. The id and the retry schedule are in the app group, which a backup does restore,
/// so the Keychain also holds a marker of the id it belongs to (also this-device-only): an id that
/// comes back without its marker or secret is a restored phone, and it becomes a new device rather
/// than taking over the old phone's identity.
final class KeychainDeviceCredentialStore: DeviceCredentialStore, @unchecked Sendable {
    private let defaults = AppGroup.defaults
    private let deviceIDKey = "deviceID"
    private let backoffKey = "deviceRegistrationBackoff"
    private let markerKey = "deviceIDMarker"
    private let lock = NSLock()
    private let onNewIdentity: @Sendable () -> Void

    /// - Parameter onNewIdentity: called when the id was replaced because this install was restored
    ///   from a backup, so the caller can forget what it told the server about the old one.
    init(onNewIdentity: @escaping @Sendable () -> Void = {}) {
        self.onNewIdentity = onNewIdentity
    }

    /// Minted on first use. The watch and widgets keep their own use of it; none of it is the backend's.
    var deviceID: UUID {
        get {
            let (id, isNew) = lock.withLock { currentDeviceID() }
            if isNew { onNewIdentity() }
            return id
        }
        set {
            lock.withLock {
                defaults.set(newValue.uuidString, forKey: deviceIDKey)
                markKeychain(as: newValue)
            }
        }
    }

    var secret: String? {
        get { KeychainHelper.string(forKey: key("deviceSecret")) }
        set { store(newValue, forKey: key("deviceSecret")) }
    }

    var secretState: DeviceSecretState {
        switch KeychainHelper.lookup(forKey: key("deviceSecret")) {
        case .found: .found
        case .missing: .missing
        case .unavailable: .unavailable
        }
    }

    var attestKeyID: String? {
        get { KeychainHelper.string(forKey: key("attestKeyID")) }
        set { store(newValue, forKey: key("attestKeyID")) }
    }

    var backoff: DeviceRegistrationBackoff? {
        get { defaults.data(forKey: backoffKey).flatMap { try? JSONDecoder().decode(DeviceRegistrationBackoff.self, from: $0) } }
        set { defaults.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: backoffKey) }
    }

    private func key(_ name: String) -> String { "\(name).\(deviceID.uuidString)" }

    /// The id to use, and whether it was just replaced. Called with the lock held.
    private func currentDeviceID() -> (UUID, isNew: Bool) {
        guard let id = defaults.string(forKey: deviceIDKey).flatMap(UUID.init) else { return (mintDeviceID(), false) }
        switch KeychainHelper.lookup(forKey: markerKey) {
        case .found(let marked):
            return marked == id.uuidString ? (id, false) : (mintDeviceID(), true)
        case .missing:
            // An id from before the marker, with its secret still in the Keychain, is this install.
            switch KeychainHelper.lookup(forKey: "deviceSecret.\(id.uuidString)") {
            case .found:
                markKeychain(as: id)
                return (id, false)
            case .unavailable:
                return (id, false)
            case .missing:
                return (mintDeviceID(), true)
            }
        case .unavailable:
            // Locked: nothing is known, so nothing is changed.
            return (id, false)
        }
    }

    private func mintDeviceID() -> UUID {
        let id = UUID()
        defaults.set(id.uuidString, forKey: deviceIDKey)
        defaults.removeObject(forKey: backoffKey)
        markKeychain(as: id)
        return id
    }

    private func markKeychain(as id: UUID) {
        KeychainHelper.set(id.uuidString, forKey: markerKey, staysOnThisDevice: true)
    }

    /// A write that fails leaves the old value, which the registrar notices by reading it back.
    private func store(_ value: String?, forKey key: String) {
        if let value {
            KeychainHelper.set(value, forKey: key, staysOnThisDevice: true)
        } else {
            KeychainHelper.remove(forKey: key)
        }
    }
}
