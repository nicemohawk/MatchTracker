import Foundation
import CryptoKit
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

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
    /// What the server knows this device as. Nil while the Keychain can't be read and there is no id yet.
    var deviceID: UUID? { get set }
    var secret: String? { get set }
    /// The App Attest key that earned the current secret.
    var attestKeyID: String? { get set }
    var backoff: DeviceRegistrationBackoff? { get set }
    /// The request for a first secret, kept from before it is sent until an answer arrives and a secret
    /// has been stored. Kept where the secret is kept, on this device only.
    var pendingSecretRequest: PendingSecretRequest? { get set }
    /// True while the Keychain can't be read (before the first unlock after a restart): nothing is
    /// known about the secret then, so nothing is registered.
    var isLocked: Bool { get }
    /// Whether there is a secret, which a store that can fail to read it has to say apart from
    /// there being none: a locked Keychain is not an empty one.
    var secretState: DeviceSecretState { get }
    /// This install became a new device because its data came from another phone, or the server
    /// won't register its id. Local data is kept.
    var restoredFromAnotherPhone: Bool { get set }
    /// Registration was stopped by an answer nothing can be done about; kept across launches.
    var registrationStop: RegistrationStop? { get set }
    /// Drops the id, the secret and the key, so that nothing brings this identity back.
    func forgetIdentity()
}

public enum DeviceSecretState: Equatable, Sendable {
    case found
    /// Read fine, and nothing is stored.
    case missing
    /// Couldn't be read (the Keychain is locked, say). Nothing is known about it.
    case unavailable
}

extension DeviceCredentialStore {
    public var isLocked: Bool { false }
    public var secretState: DeviceSecretState { isLocked ? .unavailable : (secret == nil ? .missing : .found) }
}

/// The request for a device's first secret, kept until an answer arrives.
public struct PendingSecretRequest: Codable, Equatable, Sendable {
    public var deviceID: UUID
    public var keyID: String
    public var body: Data
    public var savedAt: Date

    public init(deviceID: UUID, keyID: String, body: Data, savedAt: Date) {
        self.deviceID = deviceID
        self.keyID = keyID
        self.body = body
        self.savedAt = savedAt
    }

    /// Whether `other` is the same request: what was saved is what was read back.
    func isSameRequest(as other: PendingSecretRequest?) -> Bool {
        other?.deviceID == deviceID && other?.keyID == keyID && other?.body == body
    }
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
    /// The secret couldn't be read or saved (the Keychain is locked or refused it). Nothing was sent
    /// or changed because of it, and the next try asks again.
    case keychainLocked
    /// The call would have had to run as a different device than the one it was asked for: erasing or
    /// exporting what an earlier id holds can't be done by a new one. Nothing was sent as the new device.
    case identityChanged
    /// The app has said nothing may be sent from this device (the player hasn't said they're 13 or
    /// over). No request was made.
    case notPermitted
    /// Registration was stopped by an answer the app can't act on. Nothing is tried again until the
    /// player asks (`DeviceRegistrar.tryAgain`), or an update arrives; uploads stay queued meanwhile.
    case stopped
    /// The server asked for a newer app. Remembered like `stopped`; tried again by the next build, and by
    /// this one at most once a day.
    case updateNeeded
}

enum DeviceRegistrationBackoffPolicy {
    /// The phone has no way to reach any server right now.
    static func isNoNetwork(_ error: Error) -> Bool {
        guard let error = error as? URLError else { return false }
        return [.notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff].contains(error.code)
    }
}

/// Anything that can run a call against the backend with this device's credentials.
public protocol APIPerforming: Sendable {
    @discardableResult
    func perform<T>(_ operation: @Sendable (APIClient) async throws -> T) async throws -> T
}

extension APIClient: APIPerforming {
    @discardableResult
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
    private let session: URLSession
    private let now: @Sendable () -> Date
    private let jitter: @Sendable () -> Double
    private let deviceIDChanged: @Sendable () -> Void
    private let buildID: @Sendable () -> String
    private var registration: Task<String, Error>?
    private var mending: (rejected: String, task: Task<Void, Error>)?
    private var revoked = false
    /// The server issued a secret that couldn't be stored: it holds one this phone doesn't.
    private var couldNotKeepAnIssuedSecret = false

    private static let firstDelay: TimeInterval = 30
    private static let longestDelay: TimeInterval = 21600

    /// - Parameters:
    ///   - allowsUnattested: DEBUG builds only. Register with no attestation on a device that can't
    ///     attest, against a server that allows it.
    ///   - isPermitted: asked before every registration and every call, with whether the call is the
    ///     request to delete the player's server data. While it says no, nothing is sent at all: this
    ///     is the one place the app's "send nothing" rule is enforced.
    ///   - buildID: names this build of the app, so that a stopped registration can be cleared once by an update.
    ///   - deviceIDChanged: called when the server has revoked this device and it starts over as a
    ///     new one, so the caller can forget what it told the server about the old one.
    public init(baseURL: @escaping @Sendable () -> URL, attestation: DeviceAttestation, store: DeviceCredentialStore,
                allowsUnattested: Bool = false, isPermitted: @escaping @Sendable (_ isServerDeletion: Bool) -> Bool = { _ in true },
                deviceIDChanged: @escaping @Sendable () -> Void = {}, buildID: @escaping @Sendable () -> String = { "" }) {
        self.init(baseURL: baseURL, attestation: attestation, store: store, allowsUnattested: allowsUnattested,
                  isPermitted: isPermitted, deviceIDChanged: deviceIDChanged, buildID: buildID,
                  session: APIClient.makeSession(),
                  now: { Date() }, jitter: { Double.random(in: 0..<1) })
    }

    /// Testability seam: a stubbed session, a clock, and no randomness.
    init(baseURL: @escaping @Sendable () -> URL, attestation: DeviceAttestation, store: DeviceCredentialStore,
         allowsUnattested: Bool = false, isPermitted: @escaping @Sendable (_ isServerDeletion: Bool) -> Bool = { _ in true },
         deviceIDChanged: @escaping @Sendable () -> Void = {}, buildID: @escaping @Sendable () -> String = { "" }, session: URLSession,
         now: @escaping @Sendable () -> Date, jitter: @escaping @Sendable () -> Double) {
        self.baseURL = baseURL
        self.attestation = attestation
        self.store = store
        self.allowsUnattested = allowsUnattested
        self.isPermitted = isPermitted
        self.deviceIDChanged = deviceIDChanged
        self.buildID = buildID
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

    public var deviceID: UUID? { store.deviceID }
    public var hasSecret: Bool { store.secret != nil }
    /// The server has revoked this device for good (it learns this from a refusal, once per launch).
    public var isRevoked: Bool { revoked }
    /// Registration was stopped and is waiting for the player to ask again.
    public var isStopped: Bool {
        guard let stop = store.registrationStop else { return false }
        return stop.build == buildID() && (stop.deviceID == nil || stop.deviceID == store.deviceID)
    }

    /// Every change to the stop goes through here, and says so (`registrationStopChanged`), so a screen that shows it follows.
    private func setStop(_ stop: RegistrationStop?) {
        let isChange = (store.registrationStop == nil) != (stop == nil)
        store.registrationStop = stop
        if isChange { NotificationCenter.default.post(name: .registrationStopChanged, object: nil) }
    }

    /// One attempt at registering, when the player asked for it: clears a stop and the wait, and tries once.
    @discardableResult
    public func tryAgain() async throws -> String {
        setStop(nil)
        store.backoff = nil
        return try await ensureRegistered()
    }

    /// The device's secret, registering first if it has none. Throws `unsupported` without any
    /// request when this device can't attest, and `backingOff` while a recent failure is cooling.
    @discardableResult
    ///
    /// - Parameters:
    ///   - sameDevice: the call is about this device's own earlier data (a deletion, an export): if the
    ///     server won't register this id, it doesn't become a new device, and this throws
    ///     `identityChanged` before anything is wiped.
    ///   - ignoringBackoff: the player asked just now, so a wait left by an earlier failure doesn't stop it.
    public func ensureRegistered(isServerDeletion: Bool = false, sameDevice: Bool = false, ignoringBackoff: Bool = false) async throws -> String {
        guard isPermitted(isServerDeletion) else { throw DeviceRegistrationError.notPermitted }
        if revoked { throw DeviceRegistrationError.revoked }
        guard !store.isLocked, store.deviceID != nil else { throw DeviceRegistrationError.keychainLocked }
        if let secret = store.secret { return secret }
        if let stop = store.registrationStop {
            let isForThisID = stop.deviceID == nil || stop.deviceID == store.deviceID
            let isDueAgain = stop.needsAnUpdate && stop.date.map { now().timeIntervalSince($0) >= RegistrationStop.updateRetryInterval } == true
            if isForThisID, stop.build == buildID(), !isDueAgain {
                throw stop.needsAnUpdate ? DeviceRegistrationError.updateNeeded : DeviceRegistrationError.stopped
            }
            // A new build gets one more try, as does a new id; if it stops again, that is remembered.
            setStop(nil)
        }
        if store.secretState == .unavailable { throw DeviceRegistrationError.keychainLocked }
        let device = store.deviceID
        if let registration {
            do {
                let secret = try await registration.value
                guard isPermitted(isServerDeletion) else { throw DeviceRegistrationError.notPermitted }
                return secret
            } catch DeviceRegistrationError.notPermitted where isServerDeletion {
                // An ordinary registration gave way to this deletion, which now registers for itself,
                // unless the player has stopped waiting for it since.
                guard store.deviceID == device else { throw DeviceRegistrationError.identityChanged }
                return try await ensureRegistered(isServerDeletion: true, sameDevice: sameDevice, ignoringBackoff: ignoringBackoff)
            }
        }
        let mustStayTheSameDevice = sameDevice || isServerDeletion
        // Another call is registering already: one registration at a time. When it was for something else, this call then registers for itself.
        if let mending {
            do { try await mending.task.value }
            catch DeviceRegistrationError.notPermitted where isServerDeletion {}
            catch DeviceRegistrationError.identityChanged {}
            guard !mustStayTheSameDevice || store.deviceID == device else { throw DeviceRegistrationError.identityChanged }
            return try await ensureRegistered(isServerDeletion: isServerDeletion, sameDevice: sameDevice, ignoringBackoff: ignoringBackoff)
        }
        if !ignoringBackoff, let backoff = store.backoff, backoff.nextAttempt > now() {
            throw DeviceRegistrationError.backingOff(until: backoff.nextAttempt)
        }
        guard canAttest else { throw DeviceRegistrationError.unsupported }
        let task = Task {
            // Cleared by the task itself, so whoever waited for it never finds it again.
            defer { self.registration = nil }
            return try await self.register(isServerDeletion: isServerDeletion, sameDevice: mustStayTheSameDevice ? device : nil)
        }
        registration = task
        let secret = try await task.value
        // The secret is kept, but this call may not go if a deletion was asked for meanwhile.
        guard isPermitted(isServerDeletion) else { throw DeviceRegistrationError.notPermitted }
        return secret
    }

    /// Run `operation` with a client that carries this device's secret. A secret the server turns
    /// away is mended once and the call made again, for the request to delete the player's server data
    /// as for any other (under its own permission), and a refusal that persists is never taken for a
    /// deletion.
    ///
    /// - Parameters:
    ///   - isServerDeletion: the request to delete the player's server data.
    ///   - requiringSameDevice: for what only the device it is about can do, such as exporting. If
    ///     getting a working secret made this a different device, nothing is sent as the new one and
    ///     this throws `identityChanged`, and getting that working secret never makes the phone a new
    ///     device. Always so for a deletion.
    ///   - requiringDevice: the id the call is about, when it was fixed earlier (the id that asked for
    ///     the deletion). Checked again right before anything is sent.
    ///   - ignoringBackoff: the player asked just now (once per tap).
    @discardableResult
    public func perform<T>(_ operation: @Sendable (APIClient) async throws -> T) async throws -> T {
        try await perform(isServerDeletion: false, requiringSameDevice: false, operation)
    }

    @discardableResult
    public func perform<T>(isServerDeletion: Bool = false, requiringSameDevice: Bool = false, requiringDevice: UUID? = nil,
                           ignoringBackoff: Bool = false,
                           _ operation: @Sendable (APIClient) async throws -> T) async throws -> T {
        let device = requiringDevice ?? store.deviceID
        let mustStayTheSameDevice = isServerDeletion || requiringSameDevice || requiringDevice != nil
        func checkDevice() throws {
            guard mustStayTheSameDevice else { return }
            // An id that can't be read isn't another device: it is tried again when the Keychain opens.
            guard let current = store.deviceID else { throw DeviceRegistrationError.keychainLocked }
            if current != device { throw DeviceRegistrationError.identityChanged }
        }
        try checkDevice()
        let secret = try await ensureRegistered(isServerDeletion: isServerDeletion, sameDevice: mustStayTheSameDevice, ignoringBackoff: ignoringBackoff)
        try checkDevice()
        do {
            return try await operation(try makeClient(secret: secret))
        } catch APIError.deviceSecret(let problem) {
            do {
                try await mend(after: problem, rejecting: secret, isServerDeletion: isServerDeletion,
                               sameDevice: mustStayTheSameDevice, ignoringBackoff: ignoringBackoff)
            } catch {
                // Whatever registering answered, a changed identity is what the caller needs to know.
                try checkDevice()
                throw error
            }
            try checkDevice()
            let mended = try await ensureRegistered(isServerDeletion: isServerDeletion, sameDevice: mustStayTheSameDevice)
            try checkDevice()
            do {
                let result = try await operation(try makeClient(secret: mended))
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

    /// The request to delete this device's server data, as the device that asked for it (`askedBy`).
    /// Only the DELETE's own 404 or 410 comes back as `ServerDataDeletion.DeviceGone`.
    public func requestServerDeletion(askedBy: UUID?, ignoringBackoff: Bool = false) async throws -> DeviceDeletion {
        try await perform(isServerDeletion: true, requiringDevice: askedBy, ignoringBackoff: ignoringBackoff) { client in
            do {
                return try await client.requestDeletion()
            } catch APIError.httpStatus(let status) where status == 404 || status == 410 {
                throw ServerDataDeletion.DeviceGone()
            } catch APIError.rejected(let status, _) where status == 404 || status == 410 {
                throw ServerDataDeletion.DeviceGone()
            }
        }
    }

    private func makeClient(secret: String?) throws -> APIClient {
        guard let deviceID = store.deviceID else { throw DeviceRegistrationError.keychainLocked }
        return APIClient(baseURL: baseURL(), deviceID: deviceID, deviceSecret: secret, session: session)
    }

    // MARK: Registering

    /// - Parameter sameDevice: the id this has to stay, for a call about this device's own earlier data.
    private func register(isServerDeletion: Bool, sameDevice: UUID?) async throws -> String {
        // A secret that can't be read says nothing: no request, and nothing about the identity changes.
        guard store.secretState != .unavailable else { throw DeviceRegistrationError.keychainLocked }
        do {
            // What the server issued is kept even if a deletion was asked for meanwhile: the deletion needs it.
            let secret = attestation.isSupported
                ? try await attested(isServerDeletion: isServerDeletion, sameDevice: sameDevice)
                : try await unattested(sameDevice: sameDevice)
            try save(secret)
            // The secret is kept and read back: the request that earned it has done its work.
            store.pendingSecretRequest = nil
            store.backoff = nil
            return secret
        } catch DeviceRegistrationError.revoked {
            throw DeviceRegistrationError.revoked
        } catch DeviceRegistrationError.stopped {
            throw DeviceRegistrationError.stopped
        } catch DeviceRegistrationError.updateNeeded {
            throw DeviceRegistrationError.updateNeeded
        } catch APIError.erasureInProgress {
            // The server is erasing this device: nothing about registering is wrong.
            throw APIError.erasureInProgress
        } catch DeviceRegistrationError.identityChanged {
            throw DeviceRegistrationError.identityChanged
        } catch DeviceRegistrationError.notPermitted {
            throw DeviceRegistrationError.notPermitted
        } catch where DeviceRegistrationBackoffPolicy.isNoNetwork(error) {
            // No network at all says nothing about the server: nothing is held against the next try.
            throw error
        } catch {
            recordFailure(waitingAtLeast: (error as? APIError)?.retryAfter)
            throw error
        }
    }

    /// Challenge, key, attestation, then the secret. Each remedy is tried once: a key the server
    /// refused is never used again, and a server that keeps refusing is left alone until the backoff ends.
    private func attested(isServerDeletion: Bool, sameDevice: UUID?) async throws -> String {
        var tried: Set<RegistrationStep> = []
        while true {
            // No secret header: the attestation is the proof.
            let client = try makeClient(secret: nil)
            let device = store.deviceID
            if let sameDevice, sameDevice != device { throw DeviceRegistrationError.identityChanged }
            do {
                if let saved = store.pendingSecretRequest {
                    if saved.deviceID == device {
                        // No answer arrived to this request: it is still the one in flight.
                        guard isPermitted(isServerDeletion) else { throw DeviceRegistrationError.notPermitted }
                        let secret = try await client.issueDeviceSecret(body: saved.body)
                        // Issued for an id this phone has given up since: not this device's.
                        guard store.deviceID == device else { throw DeviceRegistrationError.identityChanged }
                        store.attestKeyID = saved.keyID
                        return secret
                    }
                    // Kept for another id: never sent.
                    store.pendingSecretRequest = nil
                }
                let challenge = try await client.deviceChallenge()
                let keyID = try await attestation.generateKey()
                // Hashed from the challenge exactly as received.
                let hash = Data(SHA256.hash(data: Data(challenge.utf8)))
                let attestationObject = try await attestation.attestKey(keyID, clientDataHash: hash)
                let proof = DeviceAttestationProof(keyID: keyID, attestation: attestationObject, challenge: challenge)
                let body = try APIClient.secretRequestBody(for: proof)
                // A deletion asked for by now goes first: the server hasn't issued anything yet.
                guard isPermitted(isServerDeletion) else { throw DeviceRegistrationError.notPermitted }
                guard store.deviceID == device else { throw DeviceRegistrationError.identityChanged }
                // Kept before it is sent. If it can't be kept, it isn't sent: a lost answer couldn't be asked for again.
                guard let deviceID = device else { throw DeviceRegistrationError.keychainLocked }
                let pending = PendingSecretRequest(deviceID: deviceID, keyID: keyID, body: body, savedAt: now())
                store.pendingSecretRequest = pending
                guard pending.isSameRequest(as: store.pendingSecretRequest) else { throw DeviceRegistrationError.keychainLocked }
                let secret = try await client.issueDeviceSecret(body: body)
                // Issued for an id this phone has given up since: not this device's.
                guard store.deviceID == device else { throw DeviceRegistrationError.identityChanged }
                store.attestKeyID = keyID
                return secret
            } catch {
                try take(Self.step(for: error, tried: tried), after: error, tried: &tried, sameDevice: sameDevice)
            }
        }
    }

    /// DEBUG only, against a server that allows it.
    private func unattested(sameDevice: UUID?) async throws -> String {
        var tried: Set<RegistrationStep> = []
        while true {
            if let sameDevice, sameDevice != store.deviceID { throw DeviceRegistrationError.identityChanged }
            do {
                return try await makeClient(secret: nil).issueDeviceSecret(proof: nil)
            } catch {
                try take(Self.step(for: error, tried: tried), after: error, tried: &tried, sameDevice: sameDevice)
            }
        }
    }

    private static func step(for error: Error, tried: Set<RegistrationStep>) -> RegistrationStep {
        if case APIError.erasureInProgress = error { return RegistrationAnswerPolicy.step(status: 409, reason: "erasure_in_progress", tried: tried) }
        if let error = error as? DeviceAttestationError, error == .invalidKey { return RegistrationAnswerPolicy.step(status: 403, reason: "attestation_invalid", tried: tried) }
        guard case APIError.rejected(let status, let reason) = error else { return .retryLater }
        return RegistrationAnswerPolicy.step(status: status, reason: reason, tried: tried)
    }

    /// Carries out `step`, or throws to end this attempt: the error itself to wait out the backoff,
    /// or `stopped`, which is remembered and isn't tried again by itself.
    private func take(_ step: RegistrationStep, after error: Error, tried: inout Set<RegistrationStep>, sameDevice: UUID?) throws {
        if case APIError.rejected(403, "device_secret_revoked") = error {
            revoked = true
            throw DeviceRegistrationError.revoked
        }
        switch step {
        case .retryLater: throw error
        case .newKey, .newChallenge:
            tried.insert(step)
            store.attestKeyID = nil
            // A definite answer to the request: it is not sent again.
            store.pendingSecretRequest = nil
        case .newDevice:
            tried.insert(step)
            // A call about this device's own data never gets here with a new device: the saved request
            // stays then, and is only dropped when the identity really changes (`startAsNewDevice`).
            try startAsNewDeviceIfSafe(sameDevice: sameDevice)
        case .stop:
            var status: Int?
            let answer = (error as? APIError).flatMap { error -> String? in
                if case .rejected(let code, let reason) = error { status = code; return reason.map { "HTTP \(code) (\($0))" } ?? "HTTP \(code)" }
                if case .httpStatus(let code) = error { status = code; return "HTTP \(code)" }
                return nil
            }
            store.pendingSecretRequest = nil
            let stop = RegistrationStop(build: buildID(), reason: answer ?? "refused", deviceID: store.deviceID, status: status, date: now())
            setStop(stop)
            store.backoff = nil
            throw stop.needsAnUpdate ? DeviceRegistrationError.updateNeeded : DeviceRegistrationError.stopped
        }
    }

    /// Only the server's definite answer changes the identity, and only when this phone knows it holds
    /// no secret: not when the Keychain can't be read, and not when this phone couldn't keep the secret it was given.
    private func startAsNewDeviceIfSafe(sameDevice: UUID?) throws {
        // A call about this device's own earlier data never starts a new device: nothing is wiped.
        if sameDevice != nil { throw DeviceRegistrationError.identityChanged }
        // Nor does an ordinary call once a deletion waits: the deletion is for the id there is now.
        guard isPermitted(false) else { throw DeviceRegistrationError.notPermitted }
        guard store.secretState != .unavailable, !couldNotKeepAnIssuedSecret else { throw DeviceRegistrationError.keychainLocked }
        startAsNewDevice()
    }

    /// The player stopped waiting for a deletion the server refuses for good: from here on this phone is
    /// a new device, registered when the player next uses a team. Nothing happens unless `device` is still
    /// this phone's id.
    public func startAsNewDevice(insteadOf device: UUID) {
        guard store.secretState != .unavailable, !revoked, store.deviceID == device else { return }
        startAsNewDevice()
        store.backoff = nil
    }

    private func startAsNewDevice() {
        setStop(nil)
        store.secret = nil
        store.attestKeyID = nil
        store.pendingSecretRequest = nil
        store.deviceID = UUID()
        store.restoredFromAnotherPhone = true
        deviceIDChanged()
    }

    /// Stores `secret` and checks it stuck: a store that quietly loses it would make every later call
    /// register all over again.
    private func save(_ secret: String) throws {
        store.secret = secret
        guard store.secret == secret else {
            couldNotKeepAnIssuedSecret = true
            throw DeviceRegistrationError.keychainLocked
        }
        couldNotKeepAnIssuedSecret = false
    }

    /// - Parameter waitingAtLeast: what the server's `Retry-After` asked for, if it did.
    private func recordFailure(waitingAtLeast retryAfter: TimeInterval? = nil) {
        let failures = (store.backoff?.failureCount ?? 0) + 1
        let delay = min(Self.firstDelay * pow(2, Double(failures - 1)), Self.longestDelay)
        // Between half and the whole delay, so a fleet that failed together doesn't return together.
        let wait = max(delay * (0.5 + 0.5 * jitter()), min(retryAfter ?? 0, Self.longestDelay))
        store.backoff = DeviceRegistrationBackoff(failureCount: failures, nextAttempt: now().addingTimeInterval(wait))
    }

    // MARK: Mending

    /// The server turned `rejected` away: register again, which is the server's definite answer on
    /// whether it will issue this device a secret. A revoked one is final (`revoked`), because
    /// revocation is for abuse and there is no way back from it.
    ///
    /// The refused secret stays where it is until registration has answered: no network, a 5xx or a
    /// 429 leave it in place, and the next call asks again. Calls that were all turned away with the
    /// same secret share one registration.
    private func mend(after problem: DeviceSecretProblem, rejecting rejected: String, isServerDeletion: Bool,
                      sameDevice: Bool, ignoringBackoff: Bool) async throws {
        if problem == .revoked {
            revoked = true
            throw DeviceRegistrationError.revoked
        }
        if let mending, mending.rejected == rejected {
            do {
                return try await mending.task.value
            } catch DeviceRegistrationError.notPermitted where isServerDeletion {
                // An ordinary call's mending gave way to this deletion, which now mends for itself.
                return try await mend(after: problem, rejecting: rejected, isServerDeletion: true, sameDevice: sameDevice, ignoringBackoff: ignoringBackoff)
            }
        }
        // Another call has already replaced it: nothing to mend, the caller tries the new one.
        guard store.secret == rejected else { return }
        // A server that keeps refusing doesn't get a registration per queued upload.
        if !ignoringBackoff, let backoff = store.backoff, backoff.nextAttempt > now() {
            throw DeviceRegistrationError.backingOff(until: backoff.nextAttempt)
        }
        guard canAttest else { throw DeviceRegistrationError.unsupported }
        let device = store.deviceID
        let task = Task {
            defer { if self.mending?.rejected == rejected { self.mending = nil } }
            _ = try await self.register(isServerDeletion: isServerDeletion, sameDevice: sameDevice ? device : nil)
        }
        mending = (rejected, task)
        try await task.value
    }
}

extension Notification.Name {
    /// Registration stopped, or started again.
    public static let registrationStopChanged = Notification.Name("registrationStopChanged")
}
