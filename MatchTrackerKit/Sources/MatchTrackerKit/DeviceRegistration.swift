import Foundation
import CryptoKit
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - Credentials policy

/// How the app still talks to a server that hasn't dropped the shared key yet.
///
/// This enum, the `sharedKey` parameter of `DeviceRegistrar`, and the CloudKit key bootstrap in
/// the iOS app's `UploadService` exist ONLY for the dual-accept window. Once the server accepts the
/// device secret alone, delete all three and the fallback branch in `DeviceRegistrar.perform`.
public enum BackendCredentials {
    /// Send the shared key even when this device has a secret. Off: a registered device sends no
    /// `Authorization` header at all.
    public static let sendsSharedKeyWithDeviceSecret = false

    /// While a device has no secret yet (registration unfinished or failing), send the shared key
    /// so the app behaves as it did before registration existed.
    public static let fallsBackToSharedKeyWithoutDeviceSecret = true
}

// MARK: - Seams

/// What App Attest has to offer, so the flow can be tested without a device.
public protocol DeviceAttestation: Sendable {
    /// False on the Simulator and on Macs.
    var isSupported: Bool { get }
    /// A new key in the Secure Enclave; its id is a base64 string.
    func generateKey() async throws -> String
    /// Apple's attestation object (CBOR) for `keyID`, bound to `clientDataHash`.
    func attestKey(_ keyID: String, clientDataHash: Data) async throws -> Data
}

/// App Attest failures the flow reacts to, as the iOS wrapper maps them from `DCError`.
public enum DeviceAttestationError: Error, Equatable, Sendable {
    /// The key is gone or was already used: make another.
    case invalidKey
    /// Apple's servers couldn't be reached right now: try again later.
    case serverUnavailable
}

/// Where the secret and the rest of this device's registration live. The iOS app keeps the secret
/// and key id in the Keychain (readable after first unlock, never restored from a backup) and the
/// rest in the app group's defaults.
public protocol DeviceCredentialStore: AnyObject, Sendable {
    /// What the server knows this device as. The same UUID the watch and widgets use as their own.
    var deviceID: UUID { get set }
    var secret: String? { get set }
    /// The App Attest key that earned the current secret.
    var attestKeyID: String? { get set }
    var backoff: DeviceRegistrationBackoff? { get set }
}

/// When registration may next be tried after failing, kept so a relaunch doesn't start over.
public struct DeviceRegistrationBackoff: Codable, Equatable, Sendable {
    public var failureCount: Int
    public var nextAttempt: Date

    public init(failureCount: Int, nextAttempt: Date) {
        self.failureCount = failureCount
        self.nextAttempt = nextAttempt
    }
}

public enum DeviceRegistrationError: Error, Equatable, Sendable {
    /// This device can't attest and this isn't a build that may go without. No request was made.
    case unsupported
    /// A recent attempt failed; nothing is tried before this.
    case backingOff(until: Date)
    /// The operator has revoked this device. There is no way back for this install: teams and
    /// uploads stay off, and everything on the device itself keeps working.
    case revoked
    /// The secret couldn't be saved (the Keychain refused it), so it can't be used next time.
    case storageFailed
    /// The app has said nothing may be sent from this device (the player hasn't said they're 13 or
    /// over). No request was made.
    case notPermitted
}

/// Anything that can run a call against the backend with this device's credentials.
public protocol APIPerforming: Sendable {
    func perform<T>(_ operation: @Sendable (APIClient) async throws -> T) async throws -> T
}

extension APIClient: APIPerforming {
    public func perform<T>(_ operation: @Sendable (APIClient) async throws -> T) async throws -> T {
        try await operation(self)
    }
}

// MARK: - Registrar

/// Gets this device a secret from the backend through App Attest, keeps it good, and hands out
/// clients that carry it.
public actor DeviceRegistrar: APIPerforming {
    private let baseURL: @Sendable () -> URL
    private let attestation: DeviceAttestation
    private let store: DeviceCredentialStore
    private let allowsUnattested: Bool
    private let isPermitted: @Sendable (_ isServerDeletion: Bool) -> Bool
    private let sharedKey: @Sendable () -> String?
    private let session: URLSession
    private let now: @Sendable () -> Date
    private let jitter: @Sendable () -> Double
    private let deviceIDChanged: @Sendable () -> Void
    private var registration: Task<String, Error>?
    private var mending: (rejected: String, task: Task<Void, Error>)?
    private var revoked = false

    private static let firstDelay: TimeInterval = 30
    private static let longestDelay: TimeInterval = 21600

    /// - Parameters:
    ///   - allowsUnattested: DEBUG builds only. Register with no attestation on a device that can't
    ///     attest, against a server that allows it.
    ///   - isPermitted: asked before every registration and every call, with whether the call is the
    ///     request to delete the player's server data. While it says no, nothing is sent at all: this
    ///     is the one place the app's "send nothing" rule is enforced.
    ///   - sharedKey: the CloudKit key, for the dual-accept window only (`BackendCredentials`).
    ///   - deviceIDChanged: called when the server has revoked this device and it starts over as a
    ///     new one, so the caller can forget what it told the server about the old one.
    public init(baseURL: @escaping @Sendable () -> URL, attestation: DeviceAttestation, store: DeviceCredentialStore,
                allowsUnattested: Bool = false, isPermitted: @escaping @Sendable (_ isServerDeletion: Bool) -> Bool = { _ in true },
                sharedKey: @escaping @Sendable () -> String? = { nil },
                deviceIDChanged: @escaping @Sendable () -> Void = {}) {
        self.init(baseURL: baseURL, attestation: attestation, store: store, allowsUnattested: allowsUnattested,
                  isPermitted: isPermitted, sharedKey: sharedKey, deviceIDChanged: deviceIDChanged,
                  session: APIClient.makeSession(),
                  now: { Date() }, jitter: { Double.random(in: 0..<1) })
    }

    /// Testability seam: a stubbed session, a clock, and no randomness.
    init(baseURL: @escaping @Sendable () -> URL, attestation: DeviceAttestation, store: DeviceCredentialStore,
         allowsUnattested: Bool = false, isPermitted: @escaping @Sendable (_ isServerDeletion: Bool) -> Bool = { _ in true },
         sharedKey: @escaping @Sendable () -> String? = { nil },
         deviceIDChanged: @escaping @Sendable () -> Void = {}, session: URLSession,
         now: @escaping @Sendable () -> Date, jitter: @escaping @Sendable () -> Double) {
        self.baseURL = baseURL
        self.attestation = attestation
        self.store = store
        self.allowsUnattested = allowsUnattested
        self.isPermitted = isPermitted
        self.sharedKey = sharedKey
        self.deviceIDChanged = deviceIDChanged
        self.session = session
        self.now = now
        self.jitter = jitter
    }

    /// Whether this device could register at all, whatever the app allows at the moment.
    public nonisolated var canAttest: Bool { attestation.isSupported || allowsUnattested }

    /// Whether this device can register, and the app allows an ordinary call to the backend now.
    public nonisolated var canRegister: Bool { isPermitted(false) && canAttest }

    /// Whether the request to delete the player's server data may go: the device can attest and the
    /// player has said they're 13 or over. A deletion that is waiting doesn't stop this one.
    public nonisolated var canRequestServerDeletion: Bool { isPermitted(true) && canAttest }

    public var deviceID: UUID { store.deviceID }
    public var hasSecret: Bool { store.secret != nil }
    /// The server has revoked this device for good (it learns this from a refusal, once per launch).
    public var isRevoked: Bool { revoked }

    /// The device's secret, registering first if it has none. Throws `unsupported` without any
    /// request when this device can't attest, and `backingOff` while a recent failure is cooling.
    @discardableResult
    public func ensureRegistered(isServerDeletion: Bool = false) async throws -> String {
        guard isPermitted(isServerDeletion) else { throw DeviceRegistrationError.notPermitted }
        if revoked { throw DeviceRegistrationError.revoked }
        if let secret = store.secret { return secret }
        if let registration { return try await registration.value }
        if let backoff = store.backoff, backoff.nextAttempt > now() {
            throw DeviceRegistrationError.backingOff(until: backoff.nextAttempt)
        }
        guard canAttest else { throw DeviceRegistrationError.unsupported }
        let task = Task { try await self.register() }
        registration = task
        defer { registration = nil }
        return try await task.value
    }

    /// Run `operation` with a client that carries this device's secret. A secret the server turns
    /// away is mended once and the call made again. The request to delete the player's server data
    /// (`isServerDeletion`) is mended the same way, under its own permission, and a refusal that
    /// persists is never taken for a deletion.
    public func perform<T>(_ operation: @Sendable (APIClient) async throws -> T) async throws -> T {
        try await perform(isServerDeletion: false, operation)
    }

    public func perform<T>(isServerDeletion: Bool, _ operation: @Sendable (APIClient) async throws -> T) async throws -> T {
        let secret: String
        do {
            secret = try await ensureRegistered(isServerDeletion: isServerDeletion)
        } catch DeviceRegistrationError.unsupported {
            throw DeviceRegistrationError.unsupported
        } catch DeviceRegistrationError.revoked {
            throw DeviceRegistrationError.revoked
        } catch DeviceRegistrationError.notPermitted {
            throw DeviceRegistrationError.notPermitted
        } catch {
            // Dual-accept window only: with no secret yet, the shared key still works.
            guard BackendCredentials.fallsBackToSharedKeyWithoutDeviceSecret, let key = sharedKey() else { throw error }
            return try await operation(makeClient(secret: nil, apiKey: key))
        }
        do {
            return try await operation(makeClient(secret: secret))
        } catch APIError.deviceSecret(let problem) {
            try await mend(after: problem, rejecting: secret, isServerDeletion: isServerDeletion)
            let mended = try await ensureRegistered(isServerDeletion: isServerDeletion)
            do {
                let result = try await operation(makeClient(secret: mended))
                store.backoff = nil
                return result
            } catch APIError.deviceSecret(.revoked) {
                revoked = true
                throw DeviceRegistrationError.revoked
            } catch let error as APIError {
                // Still refused with a secret that was just made: don't mend again for every call.
                if case .deviceSecret = error { recordFailure() }
                throw error
            }
        }
    }

    private func makeClient(secret: String?, apiKey: String? = nil) -> APIClient {
        let key = apiKey ?? (BackendCredentials.sendsSharedKeyWithDeviceSecret ? sharedKey() : nil)
        return APIClient(baseURL: baseURL(), apiKey: key, deviceID: store.deviceID, deviceSecret: secret, session: session)
    }

    // MARK: Registering

    private func register() async throws -> String {
        do {
            let secret = attestation.isSupported ? try await attested(rotating: false) : try await unattested()
            try save(secret)
            store.backoff = nil
            return secret
        } catch DeviceRegistrationError.revoked {
            throw DeviceRegistrationError.revoked
        } catch {
            recordFailure()
            throw error
        }
    }

    /// Challenge, key, attestation, then the secret: issued, or rotated when the server already
    /// has one for this device id that the Keychain no longer holds.
    private func attested(rotating startsRotating: Bool) async throws -> String {
        var rotating = startsRotating
        var spent: Set<Remedy> = []
        while true {
            // No secret header: a rotation here is proven by the attestation alone.
            let client = makeClient(secret: nil)
            do {
                let challenge = try await client.deviceChallenge()
                let keyID = try await attestation.generateKey()
                // Hashed from the challenge exactly as received.
                let hash = Data(SHA256.hash(data: Data(challenge.utf8)))
                let attestationObject = try await attestation.attestKey(keyID, clientDataHash: hash)
                let proof = DeviceAttestationProof(keyID: keyID, attestation: attestationObject, challenge: challenge)
                let secret = rotating ? try await client.rotateDeviceSecret(proof: proof) : try await client.issueDeviceSecret(proof: proof)
                store.attestKeyID = keyID
                return secret
            } catch {
                if case APIError.rejected(403, "device_secret_revoked") = error {
                    revoked = true
                    throw DeviceRegistrationError.revoked
                }
                guard let remedy = Self.remedy(for: error, rotating: rotating), spent.insert(remedy).inserted else { throw error }
                switch remedy {
                case .newKey, .newChallenge: store.attestKeyID = nil
                case .rotate: rotating = true
                case .issue: rotating = false
                }
            }
        }
    }

    /// DEBUG only, against a server that allows it.
    private func unattested() async throws -> String {
        var startedOver = false
        while true {
            do {
                return try await makeClient(secret: nil).issueDeviceSecret(proof: nil)
            } catch APIError.rejected(status: 409, reason: "secret_already_issued") where !startedOver {
                // Nothing to prove ownership with, so this install becomes a new device.
                startedOver = true
                startAsNewDevice()
            }
        }
    }

    private enum Remedy { case newKey, newChallenge, rotate, issue }

    private static func remedy(for error: Error, rotating: Bool) -> Remedy? {
        if let error = error as? DeviceAttestationError, error == .invalidKey { return .newKey }
        guard case APIError.rejected(let status, let reason) = error else { return nil }
        switch (status, reason) {
        case (403, "attestation_invalid"): return .newKey
        case (409, "challenge_invalid_or_used"): return .newChallenge
        case (409, "secret_already_issued") where !rotating: return .rotate
        case (404, "no_secret_issued") where rotating: return .issue
        default: return nil
        }
    }

    private func startAsNewDevice() {
        store.secret = nil
        store.attestKeyID = nil
        store.deviceID = UUID()
        deviceIDChanged()
    }

    /// Stores `secret` and checks it stuck: a store that quietly loses it would make every later call
    /// register all over again.
    private func save(_ secret: String) throws {
        store.secret = secret
        guard store.secret == secret else { throw DeviceRegistrationError.storageFailed }
    }

    private func recordFailure() {
        let failures = (store.backoff?.failureCount ?? 0) + 1
        let delay = min(Self.firstDelay * pow(2, Double(failures - 1)), Self.longestDelay)
        // Between half and the whole delay, so a fleet that failed together doesn't return together.
        store.backoff = DeviceRegistrationBackoff(failureCount: failures, nextAttempt: now().addingTimeInterval(delay * (0.5 + 0.5 * jitter())))
    }

    // MARK: Mending

    /// The server turned `rejected` away: get a working secret. The current one rotates itself and
    /// a lost one is re-earned by attestation. A revoked one is final (`revoked`), because
    /// revocation is for abuse and there is no way back from it.
    ///
    /// Calls that were all turned away with the same secret share one mend.
    private func mend(after problem: DeviceSecretProblem, rejecting rejected: String, isServerDeletion: Bool) async throws {
        if problem == .revoked {
            revoked = true
            throw DeviceRegistrationError.revoked
        }
        if let mending, mending.rejected == rejected { return try await mending.task.value }
        // Another call has already replaced it: nothing to mend, the caller tries the new one.
        guard store.secret == rejected else { return }
        // A server that keeps refusing doesn't get a rotation per queued upload.
        if let backoff = store.backoff, backoff.nextAttempt > now() {
            throw DeviceRegistrationError.backingOff(until: backoff.nextAttempt)
        }
        let task = Task { try await self.rotate(rejecting: rejected, isServerDeletion: isServerDeletion) }
        mending = (rejected, task)
        defer { mending = nil }
        try await task.value
    }

    /// The reasons that mean the server doesn't hold a usable secret for this device. Anything
    /// else (a captive portal's page, a proxy's 403, a 5xx) says nothing about the secret.
    private static let secretReasons: Set<String> = [
        "device_secret_invalid", "no_secret_issued", "device_auth_required", "device_secret_required",
    ]

    private func rotate(rejecting rejected: String, isServerDeletion: Bool) async throws {
        do {
            let rotated = try await makeClient(secret: rejected).rotateDeviceSecret()
            // The server now knows only this one; whatever was stored beside it is dead.
            do { try save(rotated) } catch { recordFailure(); throw error }
        } catch APIError.rejected(let status, let reason) {
            if reason == "device_secret_revoked" {
                revoked = true
                throw DeviceRegistrationError.revoked
            }
            guard let reason, Self.secretReasons.contains(reason) else {
                recordFailure()
                throw APIError.rejected(status: status, reason: reason)
            }
            // Never wipe a secret another call stored while this one was away.
            if store.secret == rejected { store.secret = nil }
            // The old secret is no use: re-earn one through the attestation.
            if store.secret == nil { try await ensureRegistered(isServerDeletion: isServerDeletion) }
        }
    }
}
