import XCTest
@testable import MatchTrackerKit

final class DeviceIdentityPolicyTests: XCTestCase {
    private let mine = UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000001")!
    private let other = UUID(uuidString: "BBBBBBBB-0000-0000-0000-000000000002")!

    private func decide(_ defaultsID: UUID?, _ marker: KeychainReading, secret: KeychainReading = .missing, flag: Bool = false) -> DeviceIdentityDecision {
        DeviceIdentityPolicy.decide(defaultsID: defaultsID, marker: marker, secret: secret, flagIsSet: flag)
    }

    func testNoIdInDefaultsAndAMarkerIsAReinstall() {
        for flag in [false, true] {
            XCTAssertEqual(decide(nil, .found(mine.uuidString), flag: flag), .useKeychainID(mine))
        }
    }

    func testNoIdAnywhereIsAFreshInstall() {
        for flag in [false, true] {
            XCTAssertEqual(decide(nil, .missing, flag: flag), .newDevice(restoredFromAnotherPhone: false))
        }
    }

    func testTheSameIdIsKept() {
        for flag in [false, true] {
            XCTAssertEqual(decide(mine, .found(mine.uuidString), flag: flag), .keep(mine))
        }
    }

    func testAnotherIdInTheKeychainWins() {
        for flag in [false, true] {
            XCTAssertEqual(decide(other, .found(mine.uuidString), flag: flag), .useKeychainID(mine))
        }
    }

    func testADeviceUpdatingFromAnEarlierBuildKeepsItsIdentity() {
        XCTAssertEqual(decide(mine, .missing, flag: false), .recordInKeychain(mine))
    }

    func testDataRestoredFromAnotherPhoneBecomesANewDevice() {
        XCTAssertEqual(decide(mine, .missing, flag: true), .newDevice(restoredFromAnotherPhone: true))
    }

    func testAKeychainThatCannotBeReadChangesNothingAndMakesNoId() {
        for flag in [false, true] {
            XCTAssertEqual(decide(nil, .unavailable, flag: flag), .wait)
            XCTAssertEqual(decide(mine, .unavailable, flag: flag), .wait)
        }
    }

    func testAnIdWithItsSecretStaysThisPhonesIdWithoutTheMarker() {
        XCTAssertEqual(decide(mine, .missing, secret: .found("s"), flag: true), .recordInKeychain(mine))
    }
}

// MARK: - The keeper, with the Keychain and defaults in memory

private final class FakeKeychain: IdentityKeychain, @unchecked Sendable {
    var markerReading: KeychainReading = .missing
    var secrets: [UUID: String] = [:]
    var secretsUnreadable = false
    /// Other items in the Keychain, which the identity never looks at.
    var otherItems: [String: String] = [:]
    private(set) var writes = 0
    /// A Keychain that refuses to write or delete, as when it is full or busy.
    var failsWrites = false
    var failsDeletes = false

    func marker() -> KeychainReading { markerReading }
    func setMarker(_ id: UUID) -> Bool {
        writes += 1
        if failsWrites { return false }
        markerReading = .found(id.uuidString)
        return true
    }
    func secret(for id: UUID) -> KeychainReading {
        if secretsUnreadable { return .unavailable }
        return secrets[id].map { .found($0) } ?? .missing
    }
    var removals = 0
    func removeEverything(for id: UUID) -> Bool {
        removals += 1
        if failsDeletes { return false }
        secrets[id] = nil
        if markerReading == .found(id.uuidString) { markerReading = .missing }
        return true
    }
}

private final class FakeDefaults: IdentityDefaults, @unchecked Sendable {
    var deviceID: UUID?
    var deviceIDIsInKeychain = false
    var restoredFromAnotherPhone = false
    var forgetIsPending = false
    var erasedDeviceIDs: [UUID] = []
    var backoffCleared = 0
    func clearRegistrationBackoff() { backoffCleared += 1 }
}

/// What the app keeps beside the identity: teams, and what the server has been told about them.
private final class FakeAppData: @unchecked Sendable {
    var memberships = [TeamMembership(code: "AB12CD", name: "Sunday League"), TeamMembership(code: "ZX98YW", name: "Mid-week")]
    var confirmedTeams = ["AB12CD", "ZX98YW"]
}

final class DeviceIdentityKeeperTests: XCTestCase {
    private let mine = UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000001")!
    private let fresh = UUID(uuidString: "CCCCCCCC-0000-0000-0000-000000000003")!
    private let keychain = FakeKeychain()
    private let defaults = FakeDefaults()
    private let appData = FakeAppData()

    private func makeKeeper() -> DeviceIdentityKeeper {
        let appData = appData
        return DeviceIdentityKeeper(keychain: keychain, defaults: defaults, makeID: { [fresh] in fresh },
                                    onNewIdentity: { appData.confirmedTeams = [] })
    }

    /// Exactly what an earlier build leaves: the id in the defaults, an old key in the Keychain, and
    /// no marker, secret or flag; teams and what the server has confirmed of them.
    func testADeviceUpdatingFromAnEarlierBuildKeepsItsIdentityAndItsTeams() {
        defaults.deviceID = mine
        keychain.otherItems["apiKey"] = "an-old-shared-key"
        let keeper = makeKeeper()
        XCTAssertEqual(keeper.deviceID, mine)
        XCTAssertEqual(keychain.markerReading, .found(mine.uuidString), "the marker is written")
        XCTAssertTrue(defaults.deviceIDIsInKeychain, "and so is the flag")
        XCTAssertFalse(defaults.restoredFromAnotherPhone)
        XCTAssertEqual(appData.confirmedTeams, ["AB12CD", "ZX98YW"], "the server still knows these teams")
        XCTAssertEqual(appData.memberships.count, 2)
        XCTAssertEqual(keeper.deviceID, mine, "and it stays")
        XCTAssertEqual(keychain.otherItems["apiKey"], "an-old-shared-key", "the identity doesn't touch other items")
    }

    func testAReinstallTakesTheKeychainsIdAndForgetsNothing() {
        keychain.markerReading = .found(mine.uuidString)
        let keeper = makeKeeper()
        XCTAssertEqual(keeper.deviceID, mine)
        XCTAssertEqual(defaults.deviceID, mine)
        XCTAssertTrue(defaults.deviceIDIsInKeychain)
        XCTAssertEqual(appData.confirmedTeams, ["AB12CD", "ZX98YW"], "no id changed hands")
    }

    func testTheFlagSaysTheMarkerIsThereOnlyWhenItWasWrittenAndAFailedWriteIsTriedAgain() {
        defaults.deviceID = mine
        keychain.failsWrites = true
        let keeper = makeKeeper()
        XCTAssertEqual(keeper.deviceID, mine)
        XCTAssertFalse(defaults.deviceIDIsInKeychain, "no marker, so no flag")
        XCTAssertFalse(defaults.restoredFromAnotherPhone)
        keychain.failsWrites = false
        XCTAssertEqual(keeper.deviceID, mine, "still this device, not taken for a restore")
        XCTAssertEqual(keychain.markerReading, .found(mine.uuidString))
        XCTAssertTrue(defaults.deviceIDIsInKeychain)
    }

    func testAForgottenIdentityTheKeychainWontLetGoOfIsKeptForTheNextTryAndNotGivenOutMeanwhile() {
        keychain.markerReading = .found(mine.uuidString)
        keychain.secrets[mine] = "s"
        defaults.deviceID = mine
        defaults.deviceIDIsInKeychain = true
        let keeper = makeKeeper()
        keychain.failsDeletes = true
        keeper.forget()
        XCTAssertEqual(defaults.erasedDeviceIDs, [mine], "noted, so it is never taken back")
        XCTAssertTrue(defaults.forgetIsPending)
        XCTAssertEqual(keeper.deviceID, fresh, "the phone isn't stuck: a new id is made while the delete keeps failing")
        XCTAssertEqual(keychain.markerReading, .found(fresh.uuidString))
        XCTAssertEqual(keeper.deviceID, fresh, "and kept")
        XCTAssertTrue(defaults.forgetIsPending, "still tried again")

        // The next launch, with the Keychain working.
        keychain.failsDeletes = false
        XCTAssertEqual(makeKeeper().deviceID, fresh)
        XCTAssertNil(keychain.secrets[mine])
        XCTAssertFalse(defaults.forgetIsPending)
    }

    func testARetryOfAPendingForgetNeverTouchesTheNewId() {
        keychain.markerReading = .found(mine.uuidString)
        keychain.secrets[mine] = "old"
        defaults.deviceID = mine
        defaults.deviceIDIsInKeychain = true
        let made = Counter()
        let ids = (1...6).map { UUID(uuidString: "DDDDDDDD-0000-0000-0000-00000000000\($0)")! }
        func keeper() -> DeviceIdentityKeeper {
            DeviceIdentityKeeper(keychain: keychain, defaults: defaults, makeID: { ids[made.next() - 1] })
        }
        let first = keeper()
        keychain.failsDeletes = true
        first.forget()
        let newID = first.deviceID
        XCTAssertEqual(newID, ids[0])
        keychain.secrets[ids[0]] = "new"
        for _ in 0..<5 { XCTAssertEqual(first.deviceID, ids[0], "the same id at every read, while deletes fail") }
        XCTAssertEqual(keeper().deviceID, ids[0], "and after a restart")
        XCTAssertEqual(made.value, 1, "one new id")
        XCTAssertEqual(keychain.secrets[ids[0]], "new", "its secret is kept")
        XCTAssertEqual(keychain.markerReading, .found(ids[0].uuidString))
        XCTAssertTrue(defaults.forgetIsPending)
        XCTAssertEqual(defaults.erasedDeviceIDs, [mine], "stays listed while its removal is pending")

        // The marker can't be read during a retry: nothing is decided, then it is as it was.
        keychain.failsDeletes = false
        keychain.markerReading = .unavailable
        XCTAssertEqual(first.deviceID, ids[0], "nothing changes")
        XCTAssertTrue(defaults.forgetIsPending, "and the removal isn't counted as done")
        XCTAssertEqual(made.value, 1)
        keychain.markerReading = .found(ids[0].uuidString)

        // Deletes work again, at the next launch: the old items go, the id stays.
        XCTAssertEqual(keeper().deviceID, ids[0])
        XCTAssertNil(keychain.secrets[mine])
        XCTAssertEqual(keychain.secrets[ids[0]], "new")
        XCTAssertEqual(keychain.markerReading, .found(ids[0].uuidString))
        XCTAssertFalse(defaults.forgetIsPending)
        XCTAssertEqual(made.value, 1)
    }

    func testAnErasedIdIsRefusedWhereverItIsReadFrom() {
        defaults.erasedDeviceIDs = [mine]
        keychain.markerReading = .found(mine.uuidString)
        defaults.deviceID = mine
        defaults.deviceIDIsInKeychain = true
        XCTAssertEqual(makeKeeper().deviceID, fresh, "neither the marker nor the defaults bring it back")
    }

    func testAMarkerThatCantBeReadIsNotAMarkerThatIsGoneAndNoIdIsMadeMeanwhile() {
        defaults.deviceID = nil
        defaults.forgetIsPending = true
        keychain.markerReading = .unavailable
        let keeper = makeKeeper()
        XCTAssertNil(keeper.deviceID)
        XCTAssertTrue(defaults.forgetIsPending, "not counted as removed")
        // Unlocked: the old marker is read, found erased, and the removal goes through.
        keychain.markerReading = .found(mine.uuidString)
        defaults.erasedDeviceIDs = [mine]
        XCTAssertEqual(keeper.deviceID, fresh)
        XCTAssertFalse(defaults.forgetIsPending)
    }

    func testAForgottenIDIsNeverBroughtBack() {
        let marked = UUID(uuidString: "EEEEEEEE-0000-0000-0000-000000000005")!
        defaults.deviceID = mine
        defaults.deviceIDIsInKeychain = true
        keychain.markerReading = .unavailable
        let keeper = makeKeeper()
        keeper.forget()
        XCTAssertNil(keeper.deviceID, "no id while the marker can't be read")
        keychain.markerReading = .found(marked.uuidString)
        XCTAssertEqual(keeper.deviceID, fresh, "a new id, not the one in the marker")
        XCTAssertTrue(defaults.erasedDeviceIDs.contains(marked))
        XCTAssertEqual(keychain.markerReading, .found(fresh.uuidString))
    }

    func testAFailingRemovalIsNotTriedAtEveryRead() {
        keychain.markerReading = .found(mine.uuidString)
        defaults.deviceID = mine
        defaults.deviceIDIsInKeychain = true
        keychain.failsDeletes = true
        let keeper = makeKeeper()
        keeper.forget()
        XCTAssertEqual(keeper.deviceID, fresh)
        keychain.removals = 0
        for _ in 0..<5 { XCTAssertEqual(keeper.deviceID, fresh) }
        XCTAssertEqual(keychain.removals, 0, "not at every read")
        keeper.forget()
        XCTAssertGreaterThan(keychain.removals, 0, "tried at a new forget")
        keychain.removals = 0
        _ = makeKeeper().deviceID
        XCTAssertGreaterThan(keychain.removals, 0, "and at a new launch")
    }

    func testARemovalIsTriedAgainInTheSameLaunch() {
        defaults.deviceID = fresh
        defaults.deviceIDIsInKeychain = true
        defaults.erasedDeviceIDs = [mine]
        defaults.forgetIsPending = true
        keychain.secrets[mine] = "old"
        keychain.markerReading = .unavailable
        keychain.failsDeletes = true   // a locked Keychain gives nothing up
        let keeper = makeKeeper()
        XCTAssertEqual(keeper.deviceID, fresh)
        XCTAssertNotNil(keychain.secrets[mine], "nothing could be removed")
        keychain.failsDeletes = false
        keychain.markerReading = .found(fresh.uuidString)
        XCTAssertEqual(keeper.deviceID, fresh)
        XCTAssertNil(keychain.secrets[mine], "tried once the Keychain opened")
        XCTAssertFalse(defaults.forgetIsPending)
    }

    func testAFreshInstallMakesAnIdAndMarksIt() {
        let keeper = makeKeeper()
        XCTAssertEqual(keeper.deviceID, fresh)
        XCTAssertEqual(keychain.markerReading, .found(fresh.uuidString))
        XCTAssertTrue(defaults.deviceIDIsInKeychain)
        XCTAssertFalse(defaults.restoredFromAnotherPhone)
    }

    func testAnotherIdInTheKeychainReplacesTheOneInTheDefaults() {
        defaults.deviceID = fresh
        keychain.markerReading = .found(mine.uuidString)
        let keeper = makeKeeper()
        XCTAssertEqual(keeper.deviceID, mine)
        XCTAssertEqual(defaults.deviceID, mine)
        XCTAssertEqual(appData.confirmedTeams, [], "the server heard those teams from another id")
    }

    func testDataRestoredFromAnotherPhoneIsANewDeviceThatKeepsTheLocalData() {
        defaults.deviceID = mine
        defaults.deviceIDIsInKeychain = true
        let keeper = makeKeeper()
        XCTAssertEqual(keeper.deviceID, fresh)
        XCTAssertTrue(defaults.restoredFromAnotherPhone)
        XCTAssertEqual(defaults.backoffCleared, 1)
        XCTAssertEqual(appData.memberships.count, 2, "teams and matches stay")
        XCTAssertEqual(appData.confirmedTeams, [], "but the new id has to join them again")
    }

    func testALockedKeychainChangesNothingAndMakesNoId() {
        keychain.markerReading = .unavailable
        let keeper = makeKeeper()
        XCTAssertNil(keeper.deviceID)
        XCTAssertTrue(keeper.isLocked)
        XCTAssertNil(defaults.deviceID)
        XCTAssertEqual(keychain.writes, 0)

        defaults.deviceID = mine
        XCTAssertEqual(keeper.deviceID, mine)
        XCTAssertEqual(keychain.writes, 0)
        XCTAssertEqual(appData.confirmedTeams, ["AB12CD", "ZX98YW"])

        keychain.markerReading = .missing
        XCTAssertFalse(keeper.isLocked)
    }

    func testNothingInTheKeychainBringsAnErasedIdentityBack() {
        let ids = [fresh, UUID(uuidString: "CCCCCCCC-0000-0000-0000-000000000004")!]
        let made = Counter()
        let appData = appData
        let keeper = DeviceIdentityKeeper(keychain: keychain, defaults: defaults, makeID: { ids[made.next() - 1] },
                                          onNewIdentity: { appData.confirmedTeams = [] })
        let erased = keeper.deviceID
        XCTAssertEqual(erased, ids[0])
        keychain.secrets[fresh] = "a-secret"
        keeper.forget()
        XCTAssertNil(defaults.deviceID)
        XCTAssertEqual(keychain.markerReading, .missing)
        XCTAssertNil(keychain.secrets[fresh])
        XCTAssertFalse(defaults.deviceIDIsInKeychain)
        XCTAssertNotEqual(keeper.deviceID, mine)
        XCTAssertNotEqual(keeper.deviceID, erased, "not the id that was erased")
        XCTAssertEqual(defaults.deviceID, ids[1], "the next ask makes a new id")
    }
}

final class TeamRebuildTests: XCTestCase {
    func testOnlyAnEmptyRegisteredAndAskedDeviceRebuilds() {
        XCTAssertTrue(TeamRebuild.isNeeded(memberships: [], isRegistered: true, ageIsAnswered: true))
        XCTAssertFalse(TeamRebuild.isNeeded(memberships: [TeamMembership(code: "A")], isRegistered: true, ageIsAnswered: true))
        XCTAssertFalse(TeamRebuild.isNeeded(memberships: [], isRegistered: false, ageIsAnswered: true))
        XCTAssertFalse(TeamRebuild.isNeeded(memberships: [], isRegistered: true, ageIsAnswered: false))
    }

    func testWaitingRowsComeBackAndOneActiveTeamIsShown() {
        let rows = [DeviceTeam(teamCode: "A", teamName: "Reds", status: .active),
                    DeviceTeam(teamCode: "B", status: .pending),
                    DeviceTeam(teamCode: "C", status: .declined, retryAfter: 10),
                    DeviceTeam(teamCode: "D", status: .expired)]
        let result = TeamRebuild.memberships(from: rows)
        XCTAssertEqual(result.memberships.map(\.code), ["A", "B"])
        XCTAssertEqual(result.memberships.map(\.status), [.active, .pending])
        XCTAssertEqual(result.teamToShow, "A")
    }

    func testARebuiltTeamKeepsItsJoinCode() {
        let rows = [DeviceTeam(teamCode: "KEY111", joinCode: "JOIN22", teamName: "Reds", status: .active),
                    DeviceTeam(teamCode: "KEY333", joinCode: "JOIN44", status: .pending)]
        XCTAssertEqual(TeamRebuild.memberships(from: rows).memberships.map(\.joinCode), ["JOIN22", "JOIN44"])
    }

    func testTwoActiveTeamsLeaveTheChoiceToThePlayer() {
        let rows = [DeviceTeam(teamCode: "A", status: .active), DeviceTeam(teamCode: "B", status: .active)]
        XCTAssertNil(TeamRebuild.memberships(from: rows).teamToShow)
    }

    func testATeamLeftHereAndNotYetToldIsNotBroughtBack() {
        let rows = [DeviceTeam(teamCode: "ab12cd", status: .active)]
        XCTAssertTrue(TeamRebuild.memberships(from: rows, leaving: ["AB12CD"]).memberships.isEmpty)
    }
}

// MARK: - Registering after an update

/// The credential store the app builds from the keeper, over the same in-memory Keychain and defaults.
private final class KeeperBackedStore: DeviceCredentialStore, @unchecked Sendable {
    let keeper: DeviceIdentityKeeper
    let keychain: FakeKeychain
    let defaults: FakeDefaults
    var secret: String? {
        get { keeper.deviceID.flatMap { if case .found(let value) = keychain.secret(for: $0) { value } else { nil } } }
        set { if let id = keeper.deviceID { keychain.secrets[id] = newValue } }
    }
    var attestKeyID: String?
    var backoff: DeviceRegistrationBackoff?
    var pendingSecretRequest: PendingSecretRequest?
    var registrationStop: RegistrationStop?
    var deviceID: UUID? { get { keeper.deviceID } set { if let newValue { keeper.replace(with: newValue) } } }
    var isLocked: Bool { keeper.isLocked }
    var restoredFromAnotherPhone: Bool { get { defaults.restoredFromAnotherPhone } set { defaults.restoredFromAnotherPhone = newValue } }
    func forgetIdentity() { keeper.forget() }

    init(keychain: FakeKeychain, defaults: FakeDefaults, onNewIdentity: @escaping @Sendable () -> Void) {
        self.keychain = keychain
        self.defaults = defaults
        keeper = DeviceIdentityKeeper(keychain: keychain, defaults: defaults, onNewIdentity: onNewIdentity)
    }
}

final class EarlierBuildRegistrationTests: XCTestCase {
    private let earlierID = UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000001")!
    private let keychain = FakeKeychain()
    private let defaults = FakeDefaults()
    private let appData = FakeAppData()

    private func launch() -> (DeviceRegistrar, KeeperBackedStore) {
        let appData = appData
        let store = KeeperBackedStore(keychain: keychain, defaults: defaults, onNewIdentity: { appData.confirmedTeams = [] })
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RoutedURLProtocol.self]
        let registrar = DeviceRegistrar(baseURL: { URL(string: "https://example.test")! }, attestation: StubAttestation(), store: store,
                                        deviceIDChanged: { appData.confirmedTeams = [] }, buildID: { "100" },
                                        session: URLSession(configuration: config), now: { Date(timeIntervalSince1970: 1_000_000) }, jitter: { 1 })
        return (registrar, store)
    }

    /// The state an earlier build leaves: the id in the defaults and nothing else of ours in the Keychain.
    private func updateFromAnEarlierBuild() {
        defaults.deviceID = earlierID
        keychain.otherItems["apiKey"] = "an-old-shared-key"
    }

    private func secretPaths() -> [String] {
        RoutedURLProtocol.requests.filter { $0.request.httpMethod == "POST" && ($0.request.url?.path ?? "").hasSuffix("/secret") }
            .map { $0.request.url?.path ?? "" }
    }

    func testWhenTheServerIsOpenTheDeviceRegistersWithItsOwnIdAndKeepsItsTeams() async throws {
        updateFromAnEarlierBuild()
        RoutedURLProtocol.reset { request, _ in
            (request.url?.path ?? "") == "/devices/challenge" ? .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#)
                : .init(status: 201, body: #"{"secret":"s3cret"}"#)
        }
        let (registrar, store) = launch()
        let secret = try await registrar.ensureRegistered()
        XCTAssertEqual(secret, "s3cret")
        XCTAssertEqual(secretPaths(), ["/devices/\(earlierID.uuidString)/secret"])
        XCTAssertEqual(store.deviceID, earlierID)
        XCTAssertFalse(defaults.restoredFromAnotherPhone)
        XCTAssertEqual(appData.confirmedTeams, ["AB12CD", "ZX98YW"])
        XCTAssertEqual(appData.memberships.count, 2)
    }

    func testARegistrationTheServerTurnsDownBecomesANewDeviceOnceAndTheOldIdIsNotSentAgain() async throws {
        updateFromAnEarlierBuild()
        let oldID = earlierID.uuidString.lowercased()
        RoutedURLProtocol.reset { request, _ in
            let path = (request.url?.path ?? "").lowercased()
            if path == "/devices/challenge" { return .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#) }
            if path.contains(oldID) { return .init(status: 409, body: #"{"reason":"secret_already_issued"}"#) }
            return .init(status: 201, body: #"{"secret":"fresh"}"#)
        }
        let (registrar, store) = launch()
        let secret = try await registrar.ensureRegistered()
        XCTAssertEqual(secret, "fresh")
        let newID = try XCTUnwrap(store.deviceID)
        XCTAssertNotEqual(newID, earlierID)
        XCTAssertEqual(secretPaths(), ["/devices/\(earlierID.uuidString)/secret", "/devices/\(newID.uuidString)/secret"])
        XCTAssertTrue(defaults.restoredFromAnotherPhone)
        XCTAssertEqual(appData.memberships.count, 2, "teams and matches stay")
        XCTAssertEqual(appData.confirmedTeams, [], "the new id joins them again")

        // A relaunch, and a call after it: the old id is never sent again.
        let (relaunched, relaunchedStore) = launch()
        XCTAssertEqual(relaunchedStore.deviceID, newID)
        try await relaunched.perform { try await $0.requestDeletion() }
        XCTAssertFalse(RoutedURLProtocol.requests.dropFirst(2).contains { ($0.request.url?.path ?? "").lowercased().contains(oldID) })
        XCTAssertEqual(RoutedURLProtocol.requests.last?.request.value(forHTTPHeaderField: "X-Device-ID"), newID.uuidString)
    }
}
