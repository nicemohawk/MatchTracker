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
        deviceIDChanged: forgetConfirmedTeams,
        // An update clears a stopped registration once.
        buildID: { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "" }
    )

    /// Whether anything at all may be sent to the backend from this phone.
    static var isSendingPermitted: Bool { SettingsStore.shared.isThirteenOrOver == true }

    private static let forgetConfirmedTeams: @Sendable () -> Void = {
        let settings = SettingsStore.shared
        // Before the confirmations go: the teams that were active here are the ones to join again.
        var restored = credentials.restoredFromAnotherPhone
        settings.beginRejoiningAfterIdChange(restoredFlag: &restored)
        credentials.restoredFromAnotherPhone = restored
        settings.confirmedTeams = []
        NotificationCenter.default.post(name: .serverIdentityForgotten, object: nil)
        // A stop belongs to the id that was stopped: with a new id it no longer applies.
        NotificationCenter.default.post(name: .registrationStopChanged, object: nil)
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
/// so the Keychain also holds a marker of the id (also this-device-only). What to do when the
/// two disagree is decided in `DeviceIdentityPolicy`: devices updating from earlier builds keep
/// their identity, and an id restored from another phone becomes a new device.
final class KeychainDeviceCredentialStore: DeviceCredentialStore, @unchecked Sendable {
    private let defaults = AppGroup.defaults
    private let backoffKey = "deviceRegistrationBackoff"
    private let keeper: DeviceIdentityKeeper

    /// - Parameter onNewIdentity: called when the id was replaced, so the caller can forget what it
    ///   told the server about the old one.
    init(onNewIdentity: @escaping @Sendable () -> Void = {}) {
        keeper = DeviceIdentityKeeper(keychain: KeychainIdentity(), defaults: AppGroupIdentityDefaults(backoffKey: backoffKey),
                                      onNewIdentity: onNewIdentity)
    }

    /// Minted on first use, and nil while the Keychain can't be read and there is none yet.
    var deviceID: UUID? {
        get { keeper.deviceID }
        set { if let newValue { keeper.replace(with: newValue) } }
    }

    var isLocked: Bool { keeper.isLocked }

    var restoredFromAnotherPhone: Bool {
        get { defaults.bool(forKey: AppGroupIdentityDefaults.restoredKey) }
        set { defaults.set(newValue, forKey: AppGroupIdentityDefaults.restoredKey) }
    }

    var secret: String? {
        get { keychainKey("deviceSecret").flatMap { KeychainHelper.string(forKey: $0) } }
        set { store(newValue, forKey: keychainKey("deviceSecret")) }
    }

    var secretState: DeviceSecretState {
        guard let key = keychainKey("deviceSecret") else { return .unavailable }
        return switch KeychainHelper.lookup(forKey: key) {
        case .found: .found
        case .missing: .missing
        case .unavailable: .unavailable
        }
    }

    var attestKeyID: String? {
        get { keychainKey("attestKeyID").flatMap { KeychainHelper.string(forKey: $0) } }
        set { store(newValue, forKey: keychainKey("attestKeyID")) }
    }

    private static let pendingSecretRequestKey = "pendingSecretRequest"

    /// The request for the first secret, kept until a secret is stored. In the Keychain beside the secret,
    /// on this device only; never logged or exported.
    var pendingSecretRequest: PendingSecretRequest? {
        get {
            KeychainHelper.string(forKey: Self.pendingSecretRequestKey)
                .flatMap { Data($0.utf8) }.flatMap { try? JSONDecoder().decode(PendingSecretRequest.self, from: $0) }
        }
        set {
            if let newValue, let data = try? JSONEncoder().encode(newValue), let text = String(data: data, encoding: .utf8) {
                KeychainHelper.set(text, forKey: Self.pendingSecretRequestKey, staysOnThisDevice: true)
            } else {
                KeychainHelper.remove(forKey: Self.pendingSecretRequestKey)
            }
        }
    }

    var registrationStop: RegistrationStop? {
        get { defaults.data(forKey: "deviceRegistrationStop").flatMap { try? JSONDecoder().decode(RegistrationStop.self, from: $0) } }
        set { defaults.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: "deviceRegistrationStop") }
    }

    var backoff: DeviceRegistrationBackoff? {
        get { defaults.data(forKey: backoffKey).flatMap { try? JSONDecoder().decode(DeviceRegistrationBackoff.self, from: $0) } }
        set { defaults.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: backoffKey) }
    }

    /// After the server has erased this device: nothing in the Keychain or the defaults brings it back.
    func forgetIdentity() {
        pendingSecretRequest = nil
        registrationStop = nil
        NotificationCenter.default.post(name: .registrationStopChanged, object: nil)
        keeper.forget()
    }

    private func keychainKey(_ name: String) -> String? { deviceID.map { "\(name).\($0.uuidString)" } }

    /// A write that fails leaves the old value, which the registrar notices by reading it back.
    private func store(_ value: String?, forKey key: String?) {
        guard let key else { return }
        if let value {
            KeychainHelper.set(value, forKey: key, staysOnThisDevice: true)
        } else {
            KeychainHelper.remove(forKey: key)
        }
    }
}

/// The Keychain items the identity depends on.
private struct KeychainIdentity: IdentityKeychain {
    private let markerKey = "deviceIDMarker"

    func marker() -> KeychainReading { Self.reading(KeychainHelper.lookup(forKey: markerKey)) }
    func setMarker(_ id: UUID) -> Bool { KeychainHelper.set(id.uuidString, forKey: markerKey, staysOnThisDevice: true) }
    func secret(for id: UUID) -> KeychainReading { Self.reading(KeychainHelper.lookup(forKey: "deviceSecret.\(id.uuidString)")) }

    func removeEverything(for id: UUID) -> Bool {
        let secret = KeychainHelper.remove(forKey: "deviceSecret.\(id.uuidString)")
        let key = KeychainHelper.remove(forKey: "attestKeyID.\(id.uuidString)")
        // The marker goes only while it holds this id: a newer id's marker is never taken.
        var marker = true
        switch KeychainHelper.lookup(forKey: markerKey) {
        case .found(let value) where value.caseInsensitiveCompare(id.uuidString) == .orderedSame: marker = KeychainHelper.remove(forKey: markerKey)
        case .unavailable: marker = false
        default: break
        }
        return secret && key && marker
    }

    private static func reading(_ lookup: KeychainHelper.Lookup) -> KeychainReading {
        switch lookup {
        case .found(let value): .found(value)
        case .missing: .missing
        case .unavailable: .unavailable
        }
    }
}

/// The identity's part of the app group's defaults.
private final class AppGroupIdentityDefaults: IdentityDefaults, @unchecked Sendable {
    static let restoredKey = "restoredFromAnotherPhone"
    private let defaults = AppGroup.defaults
    private let backoffKey: String

    init(backoffKey: String) { self.backoffKey = backoffKey }

    var deviceID: UUID? {
        get { defaults.string(forKey: "deviceID").flatMap(UUID.init) }
        set { defaults.set(newValue?.uuidString, forKey: "deviceID") }
    }

    var deviceIDIsInKeychain: Bool {
        get { defaults.bool(forKey: "deviceIDIsInKeychain") }
        set { defaults.set(newValue, forKey: "deviceIDIsInKeychain") }
    }

    var forgetIsPending: Bool {
        get { defaults.bool(forKey: "deviceIdentityForgetPending") }
        set { defaults.set(newValue, forKey: "deviceIdentityForgetPending") }
    }

    var erasedDeviceIDs: [UUID] {
        get { (defaults.stringArray(forKey: "erasedDeviceIDs") ?? []).compactMap(UUID.init) }
        set { defaults.set(newValue.map(\.uuidString), forKey: "erasedDeviceIDs") }
    }

    var restoredFromAnotherPhone: Bool {
        get { defaults.bool(forKey: Self.restoredKey) }
        set { defaults.set(newValue, forKey: Self.restoredKey) }
    }

    func clearRegistrationBackoff() { defaults.removeObject(forKey: backoffKey) }
}
