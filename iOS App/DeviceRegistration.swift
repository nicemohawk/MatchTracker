// DeviceRegistration.swift
// MatchTracker

import Foundation
import DeviceCheck
import MatchTrackerKit

/// This install's backend credentials: one registrar for the whole app. Only the phone app talks to
/// the backend; the watch and widgets never register, and App Attest doesn't work in extensions.
enum DeviceRegistration {
    static let credentials = KeychainDeviceCredentialStore()

    static let registrar = DeviceRegistrar(
        baseURL: { SettingsStore.shared.baseURL },
        attestation: AppAttestService(),
        store: credentials,
        // Simulator builds can't attest. Only DEBUG may go without, against a server set up to allow it.
        allowsUnattested: allowsUnattested,
        // Dual-accept window only (see `BackendCredentials`): the CloudKit key `UploadService` fetches.
        sharedKey: { KeychainHelper.string(forKey: UploadService.sharedKeyKeychainKey) },
        // A new device id has told the server nothing yet: every team has to be joined again.
        deviceIDChanged: { SettingsStore.shared.confirmedTeams = [] }
    )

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
/// refresh uploads while the phone is locked) and never restored from a backup, so a restored phone
/// registers afresh. Both are filed under the device id, so an id that came back without them (a
/// reinstall) finds nothing and registers again. The id and the retry schedule are in the app group.
final class KeychainDeviceCredentialStore: DeviceCredentialStore, @unchecked Sendable {
    private let defaults = AppGroup.defaults
    private let deviceIDKey = "deviceID"
    private let backoffKey = "deviceRegistrationBackoff"

    /// Minted on first use. The watch and widgets keep their own use of it; none of it is the backend's.
    var deviceID: UUID {
        get {
            if let id = defaults.string(forKey: deviceIDKey).flatMap(UUID.init) { return id }
            let id = UUID()
            defaults.set(id.uuidString, forKey: deviceIDKey)
            return id
        }
        set { defaults.set(newValue.uuidString, forKey: deviceIDKey) }
    }

    var secret: String? {
        get { KeychainHelper.string(forKey: key("deviceSecret")) }
        set { store(newValue, forKey: key("deviceSecret")) }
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

    private func store(_ value: String?, forKey key: String) {
        if let value {
            KeychainHelper.set(value, forKey: key, staysOnThisDevice: true)
        } else {
            KeychainHelper.remove(forKey: key)
        }
    }
}
