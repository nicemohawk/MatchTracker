import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import MatchTrackerKit

/// Runs the app's real backend client against a real server. Skipped unless `MT_BACKEND_URL` is set:
///
///     MT_BACKEND_URL=http://127.0.0.1:8765 swift test --filter BackendContractTests
///
/// The server must be a dev one that accepts unattested registration (`ATTEST_ALLOW_UNVERIFIED`), at
/// the contract in the backend's `docs/BACKEND_DEVICE_REGISTRATION.md`.
/// Every run uses fresh device ids, so it can be repeated against a long-lived server. Joins are
/// limited to 10 an hour per device and 60 an hour per address, and a run makes about a dozen, so a
/// burst of runs against one server can meet `429 rate_limited`.
///
/// Receipts need a server that skips Apple's signature check (`ENTITLEMENT_ALLOW_UNVERIFIED`). Without
/// one, `testReceiptsAttachAndTeamFeatures` is skipped; point `MT_BACKEND_RECEIPTS_URL` at such a
/// server to run it.
///
/// The server lets one address make 20 bootstrap calls a minute by default, which this suite is spaced to stay under;
/// a server started with a higher `RATE_LIMIT_BOOTSTRAP_PER_MINUTE` can be told so with `MT_BACKEND_BOOTSTRAP_PER_MINUTE`.
///
/// `testATypedCodeIsSentAsTyped` needs a server with test data: give the code of one of its teams, written with
/// capitals, in `MT_BACKEND_SECOND_TEAM` (and its address in `MT_BACKEND_SECOND_URL` if that is another), or it is skipped.
final class BackendContractTests: XCTestCase {
    private var baseURL: URL!

    override func setUpWithError() throws {
        guard let address = ProcessInfo.processInfo.environment["MT_BACKEND_URL"], let url = URL(string: address) else {
            throw XCTSkip("Set MT_BACKEND_URL to run the contract tests against a real backend.")
        }
        baseURL = url
        continueAfterFailure = true
    }

    fileprivate struct Device {
        let store: MemoryCredentialStore
        let registrar: DeviceRegistrar
        var deviceID: UUID { store.deviceID! }
        var secret: String { store.secret ?? "" }
    }

    private func makeDevice(on url: URL? = nil) -> Device {
        BootstrapBudget.spend(1)
        let store = MemoryCredentialStore()
        store.deviceID = UUID()
        let serverURL = url ?? baseURL!
        let registrar = DeviceRegistrar(baseURL: { serverURL }, attestation: StubAttestation(isSupported: false),
                                        store: store, allowsUnattested: true)
        return Device(store: store, registrar: registrar)
    }

    private func samplePayload(teamCode: String?, event: MatchEvent? = nil) -> MatchPayload {
        let start = Date().addingTimeInterval(-3600)
        var events = [MatchEvent(kind: .matchStart, date: start), MatchEvent(kind: .matchEnd, date: start.addingTimeInterval(1800))]
        if let event { events.append(event) }
        let stats = MatchStats(totalDistanceMeters: 4200, timeOnPitch: 1800, sprintCount: 3, meanX: 0.4, meanY: 0.5)
        return MatchPayload(uuid: UUID(), recordedAt: start, events: events,
                            fieldUUID: nil, teamCode: teamCode, playerName: "Contract Tester", stats: stats)
    }

    private func expectError<T>(_ description: String, _ matches: (Error) -> Bool, file: StaticString = #filePath, line: UInt = #line,
                                _ operation: () async throws -> T) async {
        do {
            _ = try await operation()
            XCTFail("\(description): expected an error, got success", file: file, line: line)
        } catch {
            XCTAssertTrue(matches(error), "\(description): unexpected error \(error)", file: file, line: line)
        }
    }

    /// Events are free: a team without Team gets them, with notes and coach labels left out. Answers them.
    @discardableResult
    private func expectFreeEvents(of code: String, by device: Device, file: StaticString = #filePath, line: UInt = #line) async throws -> [TeamEvent] {
        let events = try await device.registrar.perform { try await $0.teamEvents(code: code) }
        XCTAssertTrue(events.allSatisfy { ($0.note ?? "").isEmpty && ($0.coachLabel ?? "").isEmpty },
                      "events of a team without Team carry no notes or coach labels", file: file, line: line)
        return events
    }

    private func exportJSON(_ device: Device) async throws -> [String: Any] {
        let data = try await device.registrar.perform { try await $0.exportData() }
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testFullContractAgainstRealBackend() async throws {
        // 1. challenge -> unattested registration
        let first = makeDevice()
        let challenge = try await APIClient(baseURL: baseURL, deviceID: first.deviceID).deviceChallenge()
        XCTAssertFalse(challenge.isEmpty, "challenge")
        let firstSecret = try await first.registrar.ensureRegistered()
        XCTAssertFalse(firstSecret.isEmpty)
        XCTAssertEqual(first.store.secret, firstSecret)
        XCTAssertNil(first.store.backoff)

        // 2. authenticated upload through the registrar, the way the app does it
        try await first.registrar.perform { try await $0.post(matches: [self.samplePayload(teamCode: nil)]) }

        // 3. create a team, and again with the same Idempotency-Key
        let key = UUID()
        let created = try await first.registrar.perform { try await $0.createTeam(name: "Contract FC", idempotencyKey: key) }
        XCTAssertFalse(created.code.isEmpty)
        XCTAssertEqual(created.name, "Contract FC")
        let replayed = try await first.registrar.perform { try await $0.createTeam(name: "Contract FC", idempotencyKey: key) }
        XCTAssertEqual(replayed.code, created.code, "asking again with the same key shows the team made first")
        let another = try await first.registrar.perform { try await $0.createTeam(name: "Contract FC", idempotencyKey: UUID()) }
        XCTAssertNotEqual(another.code, created.code, "a new key makes a new team")

        // 4. join it; an unknown code is teamNotFound
        let code = created.code
        try await first.registrar.perform { try await $0.joinTeam(code: code) }
        try await first.registrar.perform { try await $0.joinTeam(code: code) } // idempotent
        await expectError("join unknown code", { if case APIError.teamNotFound = $0 { return true } else { return false } }) {
            try await first.registrar.perform { try await $0.joinTeam(code: "NOSUCHCODE") }
        }

        // 5. a second device joins; the first reports and blocks it
        let second = makeDevice()
        try await second.registrar.ensureRegistered()
        // A new team asks its captain about everyone after the first, so the captain lets this one in.
        let outcome = try await second.registrar.perform { try await $0.joinTeam(code: code) }.outcome
        XCTAssertEqual(outcome, .pending)
        let waiting = try await first.registrar.perform { try await $0.joinRequests(code: code) }
        let request = try XCTUnwrap(waiting.first)
        try await first.registrar.perform { try await $0.decide(joinRequest: request.memberID, teamCode: code, accept: true) }
        let goal = MatchEvent(kind: .goalMine, date: Date().addingTimeInterval(-600), note: "contract goal")
        try await second.registrar.perform { try await $0.post(matches: [self.samplePayload(teamCode: code, event: goal)]) }
        try await first.registrar.perform { try await $0.post(matches: [self.samplePayload(teamCode: code)]) }

        // Response shapes the app decodes.
        let stats = try await first.registrar.perform { try await $0.teamStats(code: code) }
        XCTAssertEqual(stats.teamCode, code)
        XCTAssertEqual(stats.teamName, "Contract FC")
        XCTAssertEqual(stats.players.count, 2, "both devices uploaded a match to the team")
        XCTAssertTrue(stats.players.allSatisfy { $0.memberID?.isEmpty == false }, "stats carry member_id")
        XCTAssertTrue(stats.players.allSatisfy { $0.matchesPlayed == 1 })
        // Events are free. Until the backend catches up a team without Team may still be told 402; once it has, the
        // events come back with notes and coach labels stripped.
        try await expectFreeEvents(of: code, by: first)

        // Device 2's member id: from the roster, which every member reads for free.
        let roster = try await first.registrar.perform { try await $0.team(code: code) }
        XCTAssertEqual(roster.members.count, 2)
        XCTAssertTrue(roster.isCaptain)
        let secondMemberID = try XCTUnwrap(roster.members.first { $0.memberID != roster.myMemberID }?.memberID)
        let secondStatsMemberID = stats.players.first { $0.memberID == secondMemberID }
        XCTAssertNotNil(secondStatsMemberID, "the roster and stats name device 2 by the same member id")

        let safety = SafetyCalls(registrar: first.registrar)
        try await safety.report(.teamMember(memberID: secondMemberID, name: "Contract Tester"), teamCode: code,
                                reason: .offensive, note: "contract test")
        try await safety.report(.coachAnnotation(goal.id), teamCode: code, reason: .spam, note: nil)
        try await safety.report(.matchEvent(goal.id), teamCode: code, reason: .other, note: nil)
        try await safety.report(.teamName("Contract FC"), teamCode: code, reason: .impersonation, note: nil)
        try await safety.report(.teamMember(memberID: nil, name: "Nameless"), teamCode: code, reason: .other, note: nil)

        try await safety.block(memberID: secondMemberID)
        try await safety.block(memberID: secondMemberID) // already blocked is fine
        var blocks = try await safety.blocks()
        XCTAssertEqual(blocks.map(\.memberID), [secondMemberID])
        XCTAssertEqual(blocks.first?.teamCode, code, "blocks come back with the team code the app sent/knows")
        try await safety.unblock(memberID: secondMemberID)
        try await safety.unblock(memberID: secondMemberID) // no such block is fine
        blocks = try await safety.blocks()
        XCTAssertTrue(blocks.isEmpty)
        await expectError("block self", { if case APIError.rejected(400, "cannot_block_self") = $0 { return true } else { return false } }) {
            let ownMemberID = try XCTUnwrap(stats.players.first { $0.memberID != secondMemberID }?.memberID)
            try await safety.block(memberID: ownMemberID)
        }
        await expectError("block unknown member", { if case APIError.rejected(404, "member_not_found") = $0 { return true } else { return false } }) {
            try await safety.block(memberID: UUID().uuidString)
        }
        await expectError("unsigned safety call", { if case APIError.deviceSecret(.required) = $0 { return true } else { return false } }) {
            _ = try await APIClient(baseURL: self.baseURL, deviceID: first.deviceID).blocks()
        }

        // 6. export
        let exported = try await exportJSON(first)
        XCTAssertEqual((exported["device_id"] as? String)?.lowercased(), first.deviceID.uuidString.lowercased())
        XCTAssertFalse(exported.isEmpty)
        XCTAssertEqual((exported["matches"] as? [Any])?.count, 2, "two uploaded matches")
        let memberships = try XCTUnwrap(exported["memberships"] as? [[String: Any]])
        XCTAssertEqual(memberships.first?["team_code"] as? String, code)
        XCTAssertNotNil(memberships.first?["member_id"] as? String)
        XCTAssertEqual((exported["reports"] as? [Any])?.count, 5, "five reports were filed")

        // 7. a wrong secret is refused, and none at all too
        let secret = first.secret
        await expectError("a wrong secret", { if case APIError.deviceSecret(.invalid) = $0 { return true } else { return false } }) {
            try await APIClient(baseURL: self.baseURL, deviceID: first.deviceID, deviceSecret: "not-the-secret").exportData()
        }
        await expectError("no secret at all", { if case APIError.deviceSecret(.required) = $0 { return true } else { return false } }) {
            try await APIClient(baseURL: self.baseURL, deviceID: first.deviceID).exportData()
        }

        // The registrar mends a secret the server turned away (here: lost) by registering again.
        let lost = makeDevice()
        try await lost.registrar.ensureRegistered()
        let lostDeviceID = lost.deviceID
        lost.store.secret = "not-the-real-secret"
        try await lost.registrar.perform { try await $0.post(matches: [self.samplePayload(teamCode: nil)]) }
        XCTAssertNotEqual(lost.deviceID, lostDeviceID, "an unattested device that lost its secret starts over as a new one")
        XCTAssertNotEqual(lost.store.secret, "not-the-real-secret")

        // 8. delete the device; afterwards its secret is gone
        try await first.registrar.perform { try await $0.requestDeletion() }
        await expectError("export after deletion", { if case APIError.deviceSecret = $0 { return true } else { return false } }) {
            try await APIClient(baseURL: self.baseURL, deviceID: first.deviceID, deviceSecret: secret).exportData()
        }
        // Device 2 no longer sees device 1 in the team.
        let afterDeletion = try await second.registrar.perform { try await $0.teamStats(code: code) }
        XCTAssertEqual(afterDeletion.players.count, 1)
        try await second.registrar.perform { try await $0.requestDeletion() }
    }

    // MARK: - Captain-approved joins

    private func newTeam(by captain: Device, name: String = "Approval FC") async throws -> String {
        try await captain.registrar.ensureRegistered()
        let created = try await captain.registrar.perform { try await $0.createTeam(name: name, idempotencyKey: UUID()) }
        let outcome = try await captain.registrar.perform { try await $0.joinTeam(code: created.code) }
        XCTAssertEqual(outcome.outcome, .joined, "the first to join is the captain, with nobody to ask")
        XCTAssertEqual(outcome.teamCode, created.code)
        return created.code
    }

    private func isStatus(_ status: Int, _ reason: String) -> (Error) -> Bool {
        { if case APIError.rejected(status, reason) = $0 { return true } else { return false } }
    }

    func testJoinApprovalFlow() async throws {
        let captain = makeDevice()
        let code = try await newTeam(by: captain)

        let captainView = try await captain.registrar.perform { try await $0.team(code: code) }
        XCTAssertTrue(captainView.isCaptain)
        XCTAssertEqual(captainView.joinPolicy, .approval, "new teams ask first")
        XCTAssertEqual(captainView.members.count, 1)

        // A joiner is pending, however often it asks.
        let joiner = makeDevice()
        try await joiner.registrar.ensureRegistered()
        for _ in 0..<2 {
            let outcome = try await joiner.registrar.perform { try await $0.joinTeam(code: code) }
            XCTAssertEqual(outcome, JoinResult(outcome: .pending, teamCode: code, joinCode: code), "a new team advertises the code it was made with")
        }
        // Pending sees nothing of the team: the reads are refused, and its own list says why.
        let notAMember: (Error) -> Bool = { if case APIError.httpStatus(403) = $0 { return true } else { return false } }
        await expectError("pending reads the team", notAMember) { try await joiner.registrar.perform { try await $0.team(code: code) } }
        await expectError("pending reads stats", notAMember) { try await joiner.registrar.perform { try await $0.teamStats(code: code) } }
        let rows = try await joiner.registrar.perform { try await $0.deviceTeams() }
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.status, .pending)
        XCTAssertNil(rows.first?.teamName, "a waiting device isn't told the team's name")
        XCTAssertNotNil(rows.first?.requestedAt)

        // Only the captain sees the requests and decides them.
        await expectError("pending lists requests", notAMember) {
            try await joiner.registrar.perform { try await $0.joinRequests(code: code) }
        }
        let requests = try await captain.registrar.perform { try await $0.joinRequests(code: code) }
        XCTAssertEqual(requests.count, 1)
        let request = try XCTUnwrap(requests.first)
        await expectError("pending decides itself", isStatus(403, "not_captain")) {
            try await joiner.registrar.perform { try await $0.decide(joinRequest: request.memberID, teamCode: code, accept: true) }
        }

        // Accepted: the same device now reads the team, as a player, and the captain's list is empty.
        try await captain.registrar.perform { try await $0.decide(joinRequest: request.memberID, teamCode: code, accept: true) }
        let afterAccept = try await joiner.registrar.perform { try await $0.deviceTeams() }
        XCTAssertEqual(afterAccept.map(\.status), [.active])
        XCTAssertEqual(afterAccept.first?.teamName, "Approval FC")
        let joinerView = try await joiner.registrar.perform { try await $0.team(code: code) }
        XCTAssertFalse(joinerView.isCaptain)
        XCTAssertEqual(joinerView.members.count, 2)
        XCTAssertEqual(joinerView.myMemberID, request.memberID, "the request id is the member id")
        let remaining = try await captain.registrar.perform { try await $0.joinRequests(code: code) }
        XCTAssertTrue(remaining.isEmpty)
        let again = try await joiner.registrar.perform { try await $0.joinTeam(code: code) }
        XCTAssertEqual(again.outcome, .joined, "asking again once in is a quiet yes")
        await expectError("deciding a request that is gone", isStatus(404, "unknown_request")) {
            try await captain.registrar.perform { try await $0.decide(joinRequest: request.memberID, teamCode: code, accept: true) }
        }

        // Declined: no way back in for a week.
        let declined = makeDevice()
        try await declined.registrar.ensureRegistered()
        _ = try await declined.registrar.perform { try await $0.joinTeam(code: code) }
        let toDecline = try await captain.registrar.perform { try await $0.joinRequests(code: code) }
        try await captain.registrar.perform { try await $0.decide(joinRequest: toDecline[0].memberID, teamCode: code, accept: false) }
        await expectError("rejoin after decline", { if case APIError.joinDeclinedRecently(let wait?) = $0 { return wait > 6 * 86_400 && wait <= 7 * 86_400 } else { return false } }) {
            try await declined.registrar.perform { try await $0.joinTeam(code: code) }
        }
        // The row stays while the wait lasts, with no join code and no request time, so a rotated code isn't learned.
        let afterDecline = try await declined.registrar.perform { try await $0.deviceTeams() }
        XCTAssertEqual(afterDecline.map(\.status), [.declined])
        XCTAssertEqual(afterDecline.first?.teamCode, code)
        XCTAssertGreaterThan(afterDecline.first?.retryAfter ?? 0, 6 * 86_400)
        XCTAssertNil(afterDecline.first?.requestedAt)

        // Cancelling a request is leaving: the captain's list forgets it.
        let cancelling = makeDevice()
        try await cancelling.registrar.ensureRegistered()
        _ = try await cancelling.registrar.perform { try await $0.joinTeam(code: code) }
        let beforeCancel = try await captain.registrar.perform { try await $0.joinRequests(code: code) }
        XCTAssertEqual(beforeCancel.count, 1)
        try await cancelling.registrar.perform { try await $0.leaveTeam(code: code) }
        let afterCancel = try await captain.registrar.perform { try await $0.joinRequests(code: code) }
        XCTAssertTrue(afterCancel.isEmpty)
        let cancelledRows = try await cancelling.registrar.perform { try await $0.deviceTeams() }
        XCTAssertTrue(cancelledRows.isEmpty)

        // Anyone with the code: joins at once. Only the captain can switch it.
        await expectError("player switches policy", isStatus(403, "not_captain")) {
            try await joiner.registrar.perform { try await $0.setJoinPolicy(.open, teamCode: code) }
        }
        try await captain.registrar.perform { try await $0.setJoinPolicy(.open, teamCode: code) }
        let openView = try await captain.registrar.perform { try await $0.team(code: code) }
        XCTAssertEqual(openView.joinPolicy, .open)
        let walkIn = makeDevice()
        try await walkIn.registrar.ensureRegistered()
        let walkedIn = try await walkIn.registrar.perform { try await $0.joinTeam(code: code) }
        XCTAssertEqual(walkedIn.outcome, .joined)
        _ = try await walkIn.registrar.perform { try await $0.team(code: code) }
        try await captain.registrar.perform { try await $0.setJoinPolicy(.approval, teamCode: code) }
    }

    /// A pending device that tags an upload with the team's code. The client never does this (it holds uploads
    /// for a team that hasn't let the player in), so this records what the server does when something does.
    /// The server used to auto-join such a device; now it stores the match untagged.
    func testPendingDeviceUploadsDoNotBypassApproval() async throws {
        let captain = makeDevice()
        let code = try await newTeam(by: captain, name: "Upload FC")
        let pending = makeDevice()
        try await pending.registrar.ensureRegistered()
        _ = try await pending.registrar.perform { try await $0.joinTeam(code: code) }
        let tagged = samplePayload(teamCode: code)
        let result = try await pending.registrar.perform { try await $0.post(matches: [tagged]) }
        XCTAssertEqual(result.untaggedSessions, [tagged.uuid.uuidString.lowercased()], "stored, but not as the team's")
        let rows = try await pending.registrar.perform { try await $0.deviceTeams() }
        XCTAssertEqual(rows.map(\.status), [.pending], "still waiting")
        await expectError("pending reads the team's stats", { if case APIError.httpStatus(403) = $0 { return true } else { return false } }) {
            try await pending.registrar.perform { try await $0.teamStats(code: code) }
        }
    }

    // MARK: - Team features

    func testGatedRoutesAnswer402ForATeamWithoutTeam() async throws {
        let captain = makeDevice()
        let code = try await newTeam(by: captain, name: "Gated FC")
        let isLock: (Error) -> Bool = { if case APIError.teamSubscriptionRequired = $0 { return true } else { return false } }

        let info = try await captain.registrar.perform { try await $0.team(code: code) }
        XCTAssertEqual(info.teamFeatures, false, "no Team subscription covers it")
        XCTAssertNil(info.teamFeaturesUntil)
        let coverage = ServerTeamCoverage(performer: captain.registrar)
        let features = try await coverage.teamFeatures(teamCode: code)
        XCTAssertFalse(features.isActive)

        await expectError("live", isLock) { try await captain.registrar.perform { try await $0.liveTeam(code: code) } }
        try await expectFreeEvents(of: code, by: captain)
        await expectError("formation", isLock) { try await captain.registrar.perform { try await $0.formation(code: code) } }
        let update = LiveMatchUpdate(sequence: 1, timestamp: Date(), elapsed: 60, distanceMeters: 100, onPitch: true)
        await expectError("live relay", isLock) {
            try await captain.registrar.perform { try await $0.postLive(update, matchUUID: UUID(), teamCode: code) }
        }
        // Free: the roster, the leaderboard and uploads.
        let stats = try await captain.registrar.perform { try await $0.teamStats(code: code) }
        XCTAssertEqual(stats.teamCode, code)
        try await captain.registrar.perform { try await $0.post(matches: [self.samplePayload(teamCode: code)]) }

        // The membership check comes first: somebody off the team is refused, not asked to pay.
        let outsider = makeDevice()
        try await outsider.registrar.ensureRegistered()
        await expectError("outsider reads live", { if case APIError.httpStatus(403) = $0 { return true } else { return false } }) {
            try await outsider.registrar.perform { try await $0.liveTeam(code: code) }
        }
    }

    // MARK: - Subscriptions

    /// A StoreKit-shaped signed transaction. The signature is rubbish: only a server that skips Apple's check takes it.
    private func signedTransaction(originalTransactionID: String, product: String = SubscriptionProduct.teamYearly,
                                   expires: Date = Date().addingTimeInterval(86_400 * 30), ownership: String = "PURCHASED") -> String {
        func segment(_ object: [String: Any]) -> String {
            let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
            return data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        let claims: [String: Any] = ["productId": product, "originalTransactionId": originalTransactionID, "transactionId": originalTransactionID,
                                     "expiresDate": Int(expires.timeIntervalSince1970 * 1000), "bundleId": "com.nicemohawk.MatchTracker",
                                     "environment": "Sandbox", "signedDate": Int(Date().timeIntervalSince1970 * 1000),
                                     "inAppOwnershipType": ownership]
        return [segment(["alg": "ES256"]), segment(claims), "signature"].joined(separator: ".")
    }

    func testEntitlementsAndReceiptRefusals() async throws {
        let device = makeDevice()
        try await device.registrar.ensureRegistered()
        let held = try await device.registrar.perform { try await $0.entitlements() }
        XCTAssertNil(held.plus)
        XCTAssertEqual(held.teamSubscriptions, [])
        XCTAssertEqual(held.tier, .free)

        await expectError("receipt that isn't one", isStatus(400, "invalid_receipt")) {
            try await device.registrar.perform { try await $0.postReceipt(jws: "not-a-jws") }
        }
        await expectError("unknown subscription attach", isStatus(404, "unknown_entitlement")) {
            try await device.registrar.perform { try await $0.attachTeamSubscription(originalTransactionID: "nope", teamCode: "NOSUCH") }
        }
        await expectError("unknown subscription detach", isStatus(404, "unknown_entitlement")) {
            try await device.registrar.perform { try await $0.detachTeamSubscription(originalTransactionID: "nope") }
        }
    }

    func testReceiptsAttachAndTeamFeatures() async throws {
        let receiptsURL = ProcessInfo.processInfo.environment["MT_BACKEND_RECEIPTS_URL"].flatMap(URL.init) ?? baseURL!
        func makeDevice(on url: URL) -> Device {
            let store = MemoryCredentialStore()
            store.deviceID = UUID()
            return Device(store: store, registrar: DeviceRegistrar(baseURL: { url }, attestation: StubAttestation(isSupported: false),
                                                                    store: store, allowsUnattested: true))
        }
        let captain = makeDevice(on: receiptsURL)
        try await captain.registrar.ensureRegistered()
        do {
            _ = try await captain.registrar.perform { try await $0.postReceipt(jws: self.signedTransaction(originalTransactionID: UUID().uuidString)) }
        } catch APIError.rejected(503, "verifier_unavailable") {
            throw XCTSkip("This server checks Apple's signature. Run one with ENTITLEMENT_ALLOW_UNVERIFIED and set MT_BACKEND_RECEIPTS_URL.")
        }

        // A device that captains two teams: Team isn't placed by the server, so the app asks which.
        let created = try await captain.registrar.perform { try await $0.createTeam(name: "Covered FC", idempotencyKey: UUID()) }
        let other = try await captain.registrar.perform { try await $0.createTeam(name: "Other FC", idempotencyKey: UUID()) }
        for code in [created.code, other.code] { _ = try await captain.registrar.perform { try await $0.joinTeam(code: code) } }

        let teamID = "team-\(UUID().uuidString)"
        let held = try await captain.registrar.perform { try await $0.postReceipt(jws: self.signedTransaction(originalTransactionID: teamID)) }
        let subscription = try XCTUnwrap(held.teamSubscriptions.first { $0.originalTransactionID == teamID })
        XCTAssertEqual(subscription.status, .active)
        XCTAssertNotNil(subscription.environment, "the server says where Apple sold it")
        XCTAssertNil(subscription.teamCode, "two teams to choose from, so nothing was attached")
        XCTAssertTrue(held.unattachedTeamSubscriptions.contains { $0.originalTransactionID == teamID })
        XCTAssertEqual(held.tier, .team)

        // A subscription shared by family is refused and stored nowhere, so the paywall stays.
        let shared = "family-\(UUID().uuidString)"
        do {
            _ = try await captain.registrar.perform { try await $0.postReceipt(jws: self.signedTransaction(originalTransactionID: shared, ownership: "FAMILY_SHARED")) }
            XCTFail("a family-shared subscription is not taken")
        } catch {
            XCTAssertEqual(ReceiptProblem(error), .familySharedNotSupported)
        }
        let afterShared = try await captain.registrar.perform { try await $0.entitlements() }
        XCTAssertNil(afterShared.teamSubscriptions.first { $0.originalTransactionID == shared })

        // Plus is recorded on the device.
        let withPlus = try await captain.registrar.perform {
            try await $0.postReceipt(jws: self.signedTransaction(originalTransactionID: "plus-\(UUID().uuidString)", product: SubscriptionProduct.plusYearly))
        }
        XCTAssertTrue(withPlus.hasPlus)
        let reread = try await captain.registrar.perform { try await $0.entitlements() }
        XCTAssertEqual(reread, withPlus)

        // Attach: the team gets Team, for everyone on it. Another team still doesn't.
        let attached = try await captain.registrar.perform { try await $0.attachTeamSubscription(originalTransactionID: teamID, teamCode: created.code) }
        XCTAssertEqual(attached.teamSubscriptions.first { $0.originalTransactionID == teamID }?.teamCode?.lowercased(), created.code.lowercased())
        let covered = try await captain.registrar.perform { try await $0.team(code: created.code) }
        XCTAssertEqual(covered.teamFeatures, true)
        XCTAssertNotNil(covered.teamFeaturesUntil)
        let notCovered = try await captain.registrar.perform { try await $0.team(code: other.code) }
        XCTAssertEqual(notCovered.teamFeatures, false)
        _ = try await captain.registrar.perform { try await $0.liveTeam(code: created.code) }
        _ = try await captain.registrar.perform { try await $0.teamEvents(code: created.code) }
        do { // Too few matches to say is a 404, not a lock.
            _ = try await captain.registrar.perform { try await $0.formation(code: created.code) }
        } catch APIError.httpStatus(404) {}
        await expectError("live on the team without Team", { if case APIError.teamSubscriptionRequired = $0 { return true } else { return false } }) {
            try await captain.registrar.perform { try await $0.liveTeam(code: other.code) }
        }

        // Refusals: a second subscription on a covered team, a player's, someone else's, and a lapsed one.
        let secondID = "team2-\(UUID().uuidString)"
        _ = try await captain.registrar.perform { try await $0.postReceipt(jws: self.signedTransaction(originalTransactionID: secondID)) }
        await expectError("team already covered", isStatus(409, "team_already_covered")) {
            try await captain.registrar.perform { try await $0.attachTeamSubscription(originalTransactionID: secondID, teamCode: created.code) }
        }
        let player = makeDevice(on: receiptsURL)
        try await player.registrar.ensureRegistered()
        _ = try await player.registrar.perform { try await $0.joinTeam(code: other.code) } // waits for the captain
        await expectError("a player attaching a subscription", isStatus(403, "not_payer")) {
            try await player.registrar.perform { try await $0.attachTeamSubscription(originalTransactionID: secondID, teamCode: other.code) }
        }
        let playersOwn = "player-\(UUID().uuidString)"
        _ = try await player.registrar.perform { try await $0.postReceipt(jws: self.signedTransaction(originalTransactionID: playersOwn)) }
        await expectError("not the captain", isStatus(403, "not_team_captain")) {
            try await player.registrar.perform { try await $0.attachTeamSubscription(originalTransactionID: playersOwn, teamCode: other.code) }
        }
        let lapsedID = "lapsed-\(UUID().uuidString)"
        _ = try await captain.registrar.perform {
            try await $0.postReceipt(jws: self.signedTransaction(originalTransactionID: lapsedID, expires: Date().addingTimeInterval(-86_400)))
        }
        await expectError("inactive", isStatus(409, "entitlement_inactive")) {
            try await captain.registrar.perform { try await $0.attachTeamSubscription(originalTransactionID: lapsedID, teamCode: other.code) }
        }

        // Detach: Team goes, and the lock comes back.
        try await captain.registrar.perform { try await $0.detachTeamSubscription(originalTransactionID: teamID) }
        let detached = try await captain.registrar.perform { try await $0.entitlements() }
        XCTAssertNil(detached.teamSubscriptions.first { $0.originalTransactionID == teamID }?.teamCode)
        let lockedAgain = try await captain.registrar.perform { try await $0.team(code: created.code) }
        XCTAssertEqual(lockedAgain.teamFeatures, false)
    }
}


// MARK: - Contract at backend 16ddba0

extension BackendContractTests {
    /// A request the typed client doesn't expose: the status, the machine-readable reason, and the headers.
    fileprivate func rawRequest(_ device: Device, _ method: String, _ path: String, json: Any? = nil, on url: URL? = nil)
        async throws -> (status: Int, reason: String?, headers: [AnyHashable: Any], json: [String: Any]) {
        var request = URLRequest(url: URL(string: (url ?? baseURL).absoluteString + path)!)
        request.httpMethod = method
        request.setValue(device.deviceID.uuidString, forHTTPHeaderField: "X-Device-ID")
        request.setValue(device.secret, forHTTPHeaderField: "X-Device-Secret")
        if let json {
            request.setValue("application/json", forHTTPHeaderField: "content-type")
            request.httpBody = try JSONSerialization.data(withJSONObject: json)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        let object = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        return (http.statusCode, object["reason"] as? String, http.allHeaderFields, object)
    }

    /// A member of `code`, in on the captain's say-so.
    fileprivate func member(of code: String, captain: Device, on url: URL? = nil) async throws -> Device {
        let player = makeDevice(on: url)
        try await player.registrar.ensureRegistered()
        _ = try await player.registrar.perform { try await $0.joinTeam(code: code) }
        let requests = try await captain.registrar.perform { try await $0.joinRequests(code: code) }
        let request = try XCTUnwrap(requests.last)
        try await captain.registrar.perform { try await $0.decide(joinRequest: request.memberID, teamCode: code, accept: true) }
        return player
    }

    // MARK: Leaving, and teams that aren't there

    func testALeaverReadsNothingAndAMissingTeamLooksTheSameButJoiningStillSays404() async throws {
        let captain = makeDevice()
        let code = try await newTeam(by: captain, name: "Leavers FC")
        let leaver = try await member(of: code, captain: captain)
        _ = try await leaver.registrar.perform { try await $0.teamStats(code: code) }

        try await leaver.registrar.perform { try await $0.leaveTeam(code: code) }
        let notAMember: (Error) -> Bool = { if case APIError.httpStatus(403) = $0 { return true } else { return false } }
        await expectError("stats after leaving", notAMember) { try await leaver.registrar.perform { try await $0.teamStats(code: code) } }
        await expectError("roster after leaving", notAMember) { try await leaver.registrar.perform { try await $0.team(code: code) } }
        await expectError("events after leaving", notAMember) { try await leaver.registrar.perform { try await $0.teamEvents(code: code) } }
        await expectError("live after leaving", notAMember) { try await leaver.registrar.perform { try await $0.liveTeam(code: code) } }
        let refused = try await rawRequest(leaver, "GET", "/teams/\(code)/stats")
        XCTAssertEqual(refused.status, 403)
        XCTAssertEqual(refused.reason, "not_a_member")

        // An upload that still names the team is kept, but not as the team's.
        let tagged = samplePayload(teamCode: code)
        let result = try await leaver.registrar.perform { try await $0.post(matches: [tagged]) }
        XCTAssertEqual(result.untaggedSessions, [tagged.uuid.uuidString.lowercased()])

        // A team that isn't there answers as a team the caller isn't on, so a 404 never says a team was deleted.
        let missing = "NOSUCH42"
        await expectError("stats of a missing team", notAMember) { try await captain.registrar.perform { try await $0.teamStats(code: missing) } }
        await expectError("roster of a missing team", notAMember) { try await captain.registrar.perform { try await $0.team(code: missing) } }
        let missingRefusal = try await rawRequest(captain, "GET", "/teams/\(missing)/stats")
        XCTAssertEqual(missingRefusal.status, 403)
        XCTAssertEqual(missingRefusal.reason, "not_a_member")
        await expectError("join a missing team", { if case APIError.teamNotFound = $0 { return true } else { return false } }) {
            try await captain.registrar.perform { try await $0.joinTeam(code: missing) }
        }
    }

    // MARK: Join codes

    func testAJoinCodeIsTrimmedNeverUpperCasedByTheAppAndTheAnswersCodeIsTheOneToKeep() async throws {
        let captain = makeDevice()
        let code = try await newTeam(by: captain, name: "Codes FC")
        let joiner = makeDevice()
        try await joiner.registrar.ensureRegistered()

        // Typed in lower case with a stray space and line break, the way a keyboard can leave it.
        let typed = "  \(code.lowercased())\n"
        XCTAssertNotEqual(TeamInvite(pasted: typed)?.code, code, "the app doesn't upper-case what it was given")
        XCTAssertEqual(TeamInvite(pasted: typed)?.code, code.lowercased())
        let result = try await joiner.registrar.perform { try await $0.joinTeam(code: typed) }
        XCTAssertEqual(result, JoinResult(outcome: .pending, teamCode: code, joinCode: code), "the server's own code comes back, whatever was typed, with the code it advertises now")
        let rows = try await joiner.registrar.perform { try await $0.deviceTeams() }
        XCTAssertEqual(rows.map(\.teamCode), [code])
    }

    func testATypedCodeIsSentAsTyped() async throws {
        guard let typed = ProcessInfo.processInfo.environment["MT_BACKEND_SECOND_TEAM"] else {
            throw XCTSkip("Set MT_BACKEND_SECOND_TEAM to the code of a team (see this file's header).")
        }
        let url = ProcessInfo.processInfo.environment["MT_BACKEND_SECOND_URL"].flatMap(URL.init) ?? baseURL!
        let store = MemoryCredentialStore()
        store.deviceID = UUID()
        let joiner = Device(store: store, registrar: DeviceRegistrar(baseURL: { url }, attestation: StubAttestation(isSupported: false),
                                                                      store: store, allowsUnattested: true))
        try await joiner.registrar.ensureRegistered()

        let result = try await joiner.registrar.perform { try await $0.joinTeam(code: "  \(typed) ") }
        XCTAssertEqual(result, JoinResult(outcome: .pending, teamCode: typed, joinCode: typed), "kept as typed, not as upper case")
        let rows = try await joiner.registrar.perform { try await $0.deviceTeams() }
        XCTAssertEqual(rows.map(\.status), [.pending])
        // The app sends the code as it was typed, never in another case.
        await expectError("code in another case", { if case APIError.teamNotFound = $0 { return true } else { return false } }) {
            try await joiner.registrar.perform { try await $0.joinTeam(code: typed.lowercased()) }
        }
    }

    // MARK: Uploads

    func testTheAppsOwnSessionEncodingIsAccepted() async throws {
        let captain = makeDevice()
        let code = try await newTeam(by: captain, name: "Encoder FC")
        let start = Date().addingTimeInterval(-7200)
        let goal = MatchEvent(kind: .goalMine, date: start.addingTimeInterval(600), note: "top corner", source: .manual)
        let sub = MatchEvent(kind: .subOut, date: start.addingTimeInterval(1200), source: .automatic)
        let stats = MatchStats(totalDistanceMeters: 5400.5, timeOnPitch: 2700, sprintCount: 7, meanX: 0.42, meanY: 0.31)
        let payload = MatchPayload(uuid: UUID(), recordedAt: start, events: [MatchEvent(kind: .matchStart, date: start), goal, sub, MatchEvent(kind: .matchEnd, date: start.addingTimeInterval(2700))],
                                   fieldUUID: UUID(), teamCode: code, playerName: "Encoder Tester", sportID: "soccer", format: "small_sided", stats: stats)
        let result = try await captain.registrar.perform { try await $0.post(matches: [payload]) }
        XCTAssertEqual(result, SessionUploadResult(), "nothing refused, nothing untagged")
        let stored = try await captain.registrar.perform { try await $0.uploadedSessions() }
        XCTAssertEqual(stored.map { $0.uuid?.lowercased() }, [payload.uuid.uuidString.lowercased()])
        XCTAssertEqual(stored.first?.coordinates.count, 0, "no route is sent")
        let exported = try await exportJSON(captain)
        let match = try XCTUnwrap((exported["matches"] as? [[String: Any]])?.first)
        XCTAssertEqual(match["team_code"] as? String, code)
        let events = try await captain.registrar.perform { try await $0.teamEvents(code: code) }
        XCTAssertTrue(events.contains { $0.id == goal.id }, "the team timeline shows the events")
    }

    func testRefusedSessionsAndEventsComeBackWithAReasonAndTheQueueDoesNotSendThemAgain() async throws {
        let owner = makeDevice()
        let other = makeDevice()
        let shared = MatchEvent(kind: .goalMine, date: Date().addingTimeInterval(-600), note: "mine")
        let original = samplePayload(teamCode: nil, event: shared)
        try await owner.registrar.perform { try await $0.post(matches: [original]) }

        // Somebody else's match uuid, and somebody else's event id.
        var reusedMatch = samplePayload(teamCode: nil)
        reusedMatch.uuid = original.uuid
        let sameMatch = reusedMatch
        let sameEvent = samplePayload(teamCode: nil, event: shared)
        let result = try await other.registrar.perform { try await $0.post(matches: [sameMatch, sameEvent]) }
        XCTAssertEqual(result.rejectedSessions, [RejectedUpload(id: original.uuid.uuidString.lowercased(), reason: "uuid_taken")])
        XCTAssertEqual(result.rejectedEvents, [RejectedUpload(id: shared.id.uuidString.lowercased(), reason: "uuid_taken")])
        let kept = try await other.registrar.perform { try await $0.uploadedSessions() }
        XCTAssertEqual(kept.map { $0.uuid?.lowercased() }, [sameEvent.uuid.uuidString.lowercased()], "the rest was stored")
        let ownerKeeps = try await owner.registrar.perform { try await $0.uploadedSessions() }
        XCTAssertEqual(ownerKeeps.count, 1, "the owner's match is untouched")

        // The queue takes the 200 as done: a refused match is not kept for another try.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = UploadQueue(directory: directory, client: other.registrar)
        try queue.enqueue(match: sameMatch)
        let remaining = await queue.flush()
        XCTAssertEqual(remaining, 0)
    }

    func testTheServerCapsUploadsAt200AndTheClientSendsBatchesAndReadsEveryPage() async throws {
        let device = makeDevice()
        try await device.registrar.ensureRegistered()

        // The cap is real: one request of 201 is refused whole.
        let refused = try await rawRequest(device, "POST", "/devices/\(device.deviceID.uuidString)/sessions/",
                                           json: ["sessions": (0..<201).map { _ in ["uuid": UUID().uuidString.lowercased()] }])
        XCTAssertEqual(refused.status, 400)
        XCTAssertEqual(refused.reason, "too_many_sessions")
        let refusedFields = try await rawRequest(device, "POST", "/devices/\(device.deviceID.uuidString)/fields/",
                                                 json: ["fields": (0..<201).map { _ in ["uuid": UUID().uuidString.lowercased()] }])
        XCTAssertEqual(refusedFields.reason, "too_many_fields")

        // The client splits the same list in two, and every match is stored.
        let payloads = (0..<201).map { _ in samplePayload(teamCode: nil) }
        let result = try await device.registrar.perform { try await $0.post(matches: payloads) }
        XCTAssertEqual(result, SessionUploadResult())
        let storedMatches = try await device.registrar.perform { try await $0.uploadedSessions() }
        XCTAssertEqual(Set(storedMatches.compactMap { $0.uuid?.lowercased() }), Set(payloads.map { $0.uuid.uuidString.lowercased() }),
                       "every one of the 201 is stored, not only accepted")
        let stored = try await device.registrar.perform { try await $0.uploadedSessions(pageSize: 50) }
        XCTAssertEqual(Set(stored.compactMap { $0.uuid?.lowercased() }), Set(payloads.map { $0.uuid.uuidString.lowercased() }),
                       "five pages of at most 50, followed to the end")
        XCTAssertEqual(stored.count, 201)
        // A limit above the cap is clamped, so asking for more never loses a page.
        let big = try await device.registrar.perform { try await $0.uploadedSessions(pageSize: 5000) }
        XCTAssertEqual(big.count, 201)

        // Fields: 201 outlines in two requests. Each is a pitch walked at its own place, so none merges with another.
        let longitude = Double.random(in: -170..<170)
        let fields = (0..<201).map { index -> FieldModel in
            let latitude = -50 + Double(index) * 0.05
            let corners = [(0.0, 0.0), (0.0, 0.0009), (0.0006, 0.0009), (0.0006, 0.0)].map { Coordinate2D(latitude: latitude + $0.0, longitude: longitude + $0.1) }
            let rectangle = OrientedRectangle(center: Coordinate2D(latitude: latitude + 0.0003, longitude: longitude + 0.00045), lengthMeters: 100, widthMeters: 66,
                                              headingDegrees: 90, corners: corners)
            return FieldModel(id: UUID(), name: "Pitch \(index)", createdAt: Date(), outline: corners + [corners[0]], rectangle: rectangle,
                              source: .trained, observationCount: 1)
        }
        let fieldResult = try await device.registrar.perform { try await $0.post(fields: fields) }
        XCTAssertEqual(fieldResult.rejectedFields, [])
        let storedFields = try await device.registrar.perform { try await $0.uploadedFields(pageSize: 70) }
        XCTAssertEqual(Set(storedFields.compactMap { $0.uuid?.lowercased() }), Set(fields.map { $0.id.uuidString.lowercased() }))
    }

    func testFieldsTheServerCannotUseAreRefusedWithAReason() async throws {
        let device = makeDevice()
        try await device.registrar.ensureRegistered()
        let point = Coordinate2D(latitude: 1, longitude: 1)
        let flat = FieldModel(id: UUID(), name: "A line", createdAt: Date(), outline: [point],
                              rectangle: OrientedRectangle(center: point, lengthMeters: 1, widthMeters: 1,
                                                           headingDegrees: 0, corners: [point, point, point, point]),
                              source: .trained, observationCount: 1)
        let result = try await device.registrar.perform { try await $0.post(fields: [flat]) }
        XCTAssertEqual(result.rejectedFields.map(\.id), [flat.id.uuidString.lowercased()])
        XCTAssertEqual(result.rejectedFields.map(\.reason), ["outline_not_fittable"])
    }

    func testAFieldOnlyOneDeviceHasWalkedIsNotListedToOthers() async throws {
        let walker = makeDevice()
        let other = makeDevice()
        try await walker.registrar.ensureRegistered()
        try await other.registrar.ensureRegistered()
        // Somewhere no earlier run has walked, or this run's field would merge with theirs and have two observers.
        let latitude = Double.random(in: -50..<50)
        let longitude = Double.random(in: -170..<170)
        let corners = [(0.0, 0.0), (0.0, 0.0009), (0.0006, 0.0009), (0.0006, 0.0)].map { Coordinate2D(latitude: latitude + $0.0, longitude: longitude + $0.1) }
        let field = FieldModel(id: UUID(), name: "Back garden", createdAt: Date(), outline: corners + [corners[0]],
                               rectangle: OrientedRectangle(center: Coordinate2D(latitude: latitude + 0.0003, longitude: longitude + 0.00045),
                                                            lengthMeters: 100, widthMeters: 66, headingDegrees: 90, corners: corners),
                               source: .trained, observationCount: 1)
        try await walker.registrar.perform { try await $0.post(fields: [field]) }
        let id = field.id.uuidString.lowercased()
        func listed(to device: Device) async throws -> Bool {
            let nearby = try await rawRequest(device, "GET", "/fields/nearby?lat=\(latitude + 0.0003)&lon=\(longitude + 0.00045)&radius_m=2000")
            return (nearby.json["fields"] as? [[String: Any]] ?? []).contains { $0["uuid"] as? String == id }
        }
        let walkerSees = try await listed(to: walker)
        let otherSees = try await listed(to: other)
        XCTAssertTrue(walkerSees, "its own contributor sees it")
        XCTAssertFalse(otherSees, "one observer isn't enough to show a place to anyone else")
    }

    // MARK: Free events, notes, reports, erasure

    func testEventsAreFreeWithNotesLeftOutAndOnlyCoachesAndTheCaptainMayAnnotate() async throws {
        let captain = makeDevice()
        let code = try await newTeam(by: captain, name: "Free Events FC")
        let player = try await member(of: code, captain: captain)
        let goal = MatchEvent(kind: .goalMine, date: Date().addingTimeInterval(-900), note: "a private note")
        let payload = samplePayload(teamCode: code, event: goal)
        try await player.registrar.perform { try await $0.post(matches: [payload]) }

        let info = try await captain.registrar.perform { try await $0.team(code: code) }
        XCTAssertEqual(info.teamFeatures, false)
        for viewer in [captain, player] {
            let events = try await expectFreeEvents(of: code, by: viewer)
            let seen = try XCTUnwrap(events.first { $0.id == goal.id }, "the goal is on the timeline for everyone on the team")
            XCTAssertEqual(seen.kindRawValue, "goalMine")
            XCTAssertNil(seen.note)
            XCTAssertNil(seen.coachLabel)
        }

        let playerRoster = try await player.registrar.perform { try await $0.team(code: code) }
        XCTAssertFalse(playerRoster.canAddNotes, "the control is hidden from a plain member")
        let captainRoster = try await captain.registrar.perform { try await $0.team(code: code) }
        XCTAssertTrue(captainRoster.canAddNotes)
        await expectError("a player adds a note", isStatus(403, "not_allowed")) {
            try await player.registrar.perform { try await $0.annotateEvent(id: goal.id, matchUUID: payload.uuid, label: "nice") }
        }
        // The captain may, and writing a note is the one thing a team without Team still pays for.
        await expectError("the captain adds a note without Team", { if case APIError.teamSubscriptionRequired = $0 { return true } else { return false } }) {
            try await captain.registrar.perform { try await $0.annotateEvent(id: goal.id, matchUUID: payload.uuid, label: "nice") }
        }
    }

    func testTheTwentyFirstReportInADayIsRefusedWithARetryAfter() async throws {
        let captain = makeDevice()
        let code = try await newTeam(by: captain, name: "Reports FC")
        let safety = SafetyCalls(registrar: captain.registrar)
        for index in 0..<20 {
            try await safety.report(.teamName("Reports FC"), teamCode: code, reason: .spam, note: "report \(index)")
        }
        await expectError("the 21st report", isStatus(429, "report_limit_reached")) {
            try await safety.report(.teamName("Reports FC"), teamCode: code, reason: .spam, note: "one too many")
        }
        let raw = try await rawRequest(captain, "POST", "/devices/\(captain.deviceID.uuidString)/reports",
                                       json: ["target_type": "team_name", "team_code": code, "reason": "spam"])
        XCTAssertEqual(raw.status, 429)
        XCTAssertNotNil(Double(raw.headers.first { ($0.key as? String)?.lowercased() == "retry-after" }?.value as? String ?? ""), "the wait is in seconds")
    }

    func testErasureSaysHowManyEventsLeftTheTeamTimeline() async throws {
        let captain = makeDevice()
        let code = try await newTeam(by: captain, name: "Erasure FC")
        let player = try await member(of: code, captain: captain)
        let goal = MatchEvent(kind: .goalMine, date: Date().addingTimeInterval(-900), note: "gone soon")
        let assist = MatchEvent(kind: .assist, date: Date().addingTimeInterval(-800))
        let payload = samplePayload(teamCode: code, event: goal)
        var extended = payload
        extended.events.append(assist)
        let withAssist = extended
        try await player.registrar.perform { try await $0.post(matches: [withAssist]) }
        let before = try await captain.registrar.perform { try await $0.teamEvents(code: code) }
        let onTimeline = before.filter { [goal.id, assist.id].contains($0.id) }
        XCTAssertEqual(onTimeline.count, 2)

        let deletion = try await player.registrar.perform { try await $0.requestDeletion() }
        XCTAssertFalse(deletion.deletionID.isEmpty)
        XCTAssertGreaterThanOrEqual(deletion.deletedTeamEvents, 2, "everything the player recorded on the team's timeline, counted")
        let after = try await captain.registrar.perform { try await $0.teamEvents(code: code) }
        XCTAssertFalse(after.contains { [goal.id, assist.id].contains($0.id) })

        // Somebody who never shared with a team has nothing to report.
        let alone = makeDevice()
        try await alone.registrar.perform { try await $0.post(matches: [self.samplePayload(teamCode: nil)]) }
        let nothing = try await alone.registrar.perform { try await $0.requestDeletion() }
        XCTAssertEqual(nothing.deletedTeamEvents, 0)
    }

    func testUnblockingLiftsTheBlockEverywhere() async throws {
        let captain = makeDevice()
        let code = try await newTeam(by: captain, name: "Blocks FC")
        let other = try await member(of: code, captain: captain)
        let roster = try await captain.registrar.perform { try await $0.team(code: code) }
        let otherID = try XCTUnwrap(roster.members.first { $0.memberID != roster.myMemberID }?.memberID)
        let safety = SafetyCalls(registrar: captain.registrar)
        try await safety.block(memberID: otherID)
        let blocked = try await safety.blocks()
        XCTAssertEqual(blocked.map(\.memberID), [otherID])
        try await safety.unblock(memberID: otherID)
        let unblocked = try await safety.blocks()
        XCTAssertTrue(unblocked.isEmpty, "one unblock, no block left on any team")
        _ = other
    }

    // MARK: Registration

    func testANewKeyIsMadeWhenTheFirstIsRefused() async throws {
        let duplicate = "key-\(UUID().uuidString)"
        let first = makeAttestedDevice(keys: [duplicate])
        try await first.registrar.ensureRegistered()
        XCTAssertEqual(first.store.attestKeyID, duplicate)

        // Its first key is refused, so it makes another.
        let fresh = "key-\(UUID().uuidString)"
        let second = makeAttestedDevice(keys: [duplicate, fresh])
        let secret = try await second.registrar.ensureRegistered()
        XCTAssertFalse(secret.isEmpty)
        XCTAssertEqual(second.store.attestKeyID, fresh)
        XCTAssertNil(second.store.backoff)
        try await second.registrar.perform { try await $0.post(matches: [self.samplePayload(teamCode: nil)]) }
    }

    func testARefusedRegistrationStartsANewDevice() async throws {
        let device = makeAttestedDevice(keys: [])
        try await device.registrar.ensureRegistered()
        let before = device.deviceID
        // The registration is refused.
        BootstrapBudget.spend(4)
        device.store.secret = nil
        let secret = try await device.registrar.ensureRegistered()
        XCTAssertFalse(secret.isEmpty)
        XCTAssertNotEqual(device.deviceID, before)
        try await device.registrar.perform { try await $0.post(matches: [self.samplePayload(teamCode: nil)]) }
    }

    fileprivate func makeAttestedDevice(keys: [String]) -> Device {
        BootstrapBudget.spend(4)
        let store = MemoryCredentialStore()
        store.deviceID = UUID()
        let attestation = ScriptedAttestation(keys: keys)
        return Device(store: store, registrar: DeviceRegistrar(baseURL: { self.baseURL }, attestation: attestation, store: store))
    }
}

/// The server lets one address make 20 bootstrap calls (challenges and registrations) a minute, and a run of this
/// suite registers more devices than that, so a device is only made when the last minute has room.
private enum BootstrapBudget {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var spent: [Date] = []
    private static let perMinute = ProcessInfo.processInfo.environment["MT_BACKEND_BOOTSTRAP_PER_MINUTE"].flatMap(Int.init) ?? 16

    static func spend(_ calls: Int) {
        while true {
            let wait: TimeInterval? = lock.withLock {
                spent.removeAll { $0.timeIntervalSinceNow < -60 }
                guard spent.count + calls > perMinute, let oldest = spent.first else {
                    spent += Array(repeating: Date(), count: calls)
                    return nil
                }
                return max(oldest.timeIntervalSinceNow + 61, 0.5)
            }
            guard let wait else { return }
            Thread.sleep(forTimeInterval: wait)
        }
    }
}

/// App Attest that hands out the keys it is given first, then new ones. The server here takes any attestation.
private final class ScriptedAttestation: DeviceAttestation, @unchecked Sendable {
    let isSupported = true
    private let lock = NSLock()
    private var keys: [String]

    init(keys: [String]) { self.keys = keys }

    func generateKey() async throws -> String {
        lock.withLock { keys.isEmpty ? "key-\(UUID().uuidString)" : keys.removeFirst() }
    }

    func attestKey(_ keyID: String, clientDataHash: Data) async throws -> Data { Data("attestation-for-\(keyID)".utf8) }
}

/// The report and block calls, run as the registered device the way the app runs them.
private struct SafetyCalls {
    let registrar: DeviceRegistrar

    func report(_ target: ReportTarget, teamCode: String?, reason: ReportReason, note: String?) async throws {
        try await registrar.perform { try await $0.report(target, teamCode: teamCode, reason: reason, note: note) }
    }
    func block(memberID: String) async throws { try await registrar.perform { try await $0.block(memberID: memberID) } }
    func unblock(memberID: String) async throws { try await registrar.perform { try await $0.unblock(memberID: memberID) } }
    func blocks() async throws -> [RemoteBlock] { try await registrar.perform { try await $0.blocks() } }
}

// MARK: - Contract at backend 21669a6

/// What the app sees from the backend at 21669a6. Run against a server like the rest of this suite.
extension BackendContractTests {
    private func isRefusal(_ statuses: Set<Int>) -> (Error) -> Bool {
        { error in
            switch error {
            case APIError.httpStatus(let status), APIError.rejected(let status, _): return statuses.contains(status)
            default: return false
            }
        }
    }

    /// A pitch-sized rectangle somewhere no earlier run has been, so fields from other runs don't merge with it.
    private func fieldOutline(latitude: Double = Double.random(in: -50..<50), longitude: Double = Double.random(in: -170..<170)) -> [Coordinate2D] {
        [(0.0, 0.0), (0.0, 0.0009), (0.0006, 0.0009), (0.0006, 0.0)].map { Coordinate2D(latitude: latitude + $0.0, longitude: longitude + $0.1) }
    }

    private func fieldModel(id: UUID = UUID(), corners: [Coordinate2D], source: FieldSource) -> FieldModel {
        FieldModel(id: id, name: "Contract pitch", createdAt: Date(), outline: corners + [corners[0]],
                   rectangle: OrientedRectangle(center: Coordinate2D(latitude: corners[0].latitude + 0.0003, longitude: corners[0].longitude + 0.00045),
                                                lengthMeters: 100, widthMeters: 66, headingDegrees: 90, corners: corners),
                   source: source, observationCount: 1)
    }

    // MARK: Timestamps, uploads

    func testTimestampsInAMatchTheAppReadsBackEndInZ() async throws {
        let device = makeDevice()
        try await device.registrar.ensureRegistered()
        let payload = samplePayload(teamCode: nil)
        try await device.registrar.perform { try await $0.post(matches: [payload]) }
        let list = try await rawRequest(device, "GET", "/devices/\(device.deviceID.uuidString)/matches")
        let rows = try XCTUnwrap(list.json["matches"] as? [[String: Any]])
        XCTAssertTrue(try XCTUnwrap(rows.first?["recorded_at"] as? String).hasSuffix("Z"))
        let detail = try await rawRequest(device, "GET", "/devices/\(device.deviceID.uuidString)/matches/\(payload.uuid.uuidString.lowercased())")
        let match = try XCTUnwrap(detail.json["match"] as? [String: Any], "the answer wraps the match in \"match\"")
        XCTAssertTrue(try XCTUnwrap(match["recorded_at"] as? String).hasSuffix("Z"))
        XCTAssertTrue(try XCTUnwrap(match["created_at"] as? String).hasSuffix("Z"))
    }

    func testAMatchUploadMakesNoFieldAndItsStatsComeBackWithTheFiveKeys() async throws {
        let device = makeDevice()
        try await device.registrar.ensureRegistered()
        let payload = MatchPayload(uuid: UUID(), recordedAt: Date().addingTimeInterval(-3600), events: [], fieldUUID: UUID(), teamCode: nil,
                                   stats: MatchStats(totalDistanceMeters: 4200, timeOnPitch: 1800, sprintCount: 3, meanX: 0.4, meanY: 0.5))
        try await device.registrar.perform { try await $0.post(matches: [payload]) }
        let after = try await rawRequest(device, "GET", "/devices/\(device.deviceID.uuidString)/fields/")
        XCTAssertEqual(after.status, 200, "the list is there once a match has been uploaded")
        XCTAssertEqual((after.json["fields"] as? [Any])?.count, 0, "no field came of the match")
        let detail = try await rawRequest(device, "GET", "/devices/\(device.deviceID.uuidString)/matches/\(payload.uuid.uuidString.lowercased())")
        let match = try XCTUnwrap(detail.json["match"] as? [String: Any], "the answer wraps the match in \"match\"")
        let stats = try XCTUnwrap(match["stats"] as? [String: Any])
        XCTAssertEqual(Set(stats.keys), ["total_distance_m", "time_on_pitch_s", "sprint_count", "mean_x", "mean_y"])
    }

    func testDetectedTrueIsAcceptedAndAnythingElseIsRefusedWithAReason() async throws {
        let device = makeDevice()
        try await device.registrar.ensureRegistered()
        func post(detected: Any?) async throws -> [String: Any] {
            let corners = fieldOutline()
            var field: [String: Any] = ["track": ["coordinates": corners.map { [$0.latitude, $0.longitude] }],
                                        "recorded_at": ISO8601DateFormatter().string(from: Date()), "uuid": UUID().uuidString.lowercased()]
            if let detected { field["detected"] = detected }
            return try await rawRequest(device, "POST", "/devices/\(device.deviceID.uuidString)/fields/", json: ["fields": [field]]).json
        }
        let accepted = try await post(detected: true)
        XCTAssertEqual((accepted["added_fields"] as? [Any])?.count, 1)
        XCTAssertEqual((accepted["rejected_fields"] as? [Any])?.count, 0)
        let walked = try await post(detected: nil)
        XCTAssertEqual((walked["added_fields"] as? [Any])?.count, 1, "a walked field carries no detected")
        for notABoolean: Any in ["yes", 1, ["a": 1]] {
            let refused = try await post(detected: notABoolean)
            XCTAssertEqual((refused["rejected_fields"] as? [[String: Any]])?.first?["reason"] as? String, "invalid_detected", "\(notABoolean)")
        }
    }

    func testAFieldWalkedSomewhereElseIsDifferentAndTheOneRetryUnderANewUUIDIsTaken() async throws {
        let device = makeDevice()
        try await device.registrar.ensureRegistered()
        let found = fieldModel(corners: fieldOutline(), source: .satellite)
        try await device.registrar.perform { try await $0.post(fields: [found]) }
        // The same uuid walked a long way from where it was found.
        let walkedElsewhere = fieldModel(id: found.id, corners: fieldOutline(), source: .trained)
        let refused = try await device.registrar.perform { try await $0.post(fields: [walkedElsewhere]) }
        XCTAssertEqual(refused.rejectedFields.map(\.reason), ["different_field"])
        // Once more, under a new uuid.
        let again = fieldModel(corners: walkedElsewhere.rectangle.corners, source: .trained)
        let retried = try await device.registrar.perform { try await $0.post(fields: [again]) }
        XCTAssertTrue(retried.rejectedFields.isEmpty)
    }

    /// A team with Team (a subscription attached), on a server that skips Apple's signature check.
    /// Skipped when there is none (`MT_BACKEND_RECEIPTS_URL`).
    fileprivate func teamWithTeam(name: String) async throws -> (captain: Device, code: String, url: URL) {
        let url = ProcessInfo.processInfo.environment["MT_BACKEND_RECEIPTS_URL"].flatMap(URL.init) ?? baseURL!
        let captain = makeDevice(on: url)
        try await captain.registrar.ensureRegistered()
        let transaction = "team-\(UUID().uuidString)"
        do {
            _ = try await captain.registrar.perform { try await $0.postReceipt(jws: self.signedTransaction(originalTransactionID: transaction)) }
        } catch APIError.rejected(503, "verifier_unavailable") {
            throw XCTSkip("Needs a server that skips Apple's signature check: set MT_BACKEND_RECEIPTS_URL.")
        }
        let created = try await captain.registrar.perform { try await $0.createTeam(name: name, idempotencyKey: UUID()) }
        _ = try await captain.registrar.perform { try await $0.joinTeam(code: created.code) }
        _ = try await captain.registrar.perform { try await $0.attachTeamSubscription(originalTransactionID: transaction, teamCode: created.code) }
        return (captain, created.code, url)
    }

    func testLivePlayersCarryNoPositionOrSpeed() async throws {
        let (captain, code, url) = try await teamWithTeam(name: "Live FC")
        let update = LiveMatchUpdate(sequence: 1, timestamp: Date(), elapsed: 60, distanceMeters: 120, onPitch: true)
        try await captain.registrar.perform { try await $0.postLive(update, matchUUID: UUID(), teamCode: code) }
        let live = try await rawRequest(captain, "GET", "/teams/\(code)/live", on: url)
        let players = try XCTUnwrap(live.json["players"] as? [[String: Any]])
        XCTAssertFalse(players.isEmpty)
        for player in players {
            for key in ["x", "y", "current_speed"] { XCTAssertNil(player[key], key) }
        }
    }

    // MARK: Team codes

    func testATeamKeepsItsTeamCodeEverywhereWhenItsJoinCodeChanges() async throws {
        let captain = makeDevice()
        let original = try await newTeam(by: captain, name: "Rotating FC")
        let player = try await member(of: original, captain: captain)
        let roster = try await captain.registrar.perform { try await $0.team(code: original) }
        let playerID = try XCTUnwrap(roster.members.first { $0.memberID != roster.myMemberID }?.memberID)
        try await captain.registrar.perform { try await $0.block(memberID: playerID) }

        let rotated = try await rawRequest(captain, "POST", "/teams/\(original)/code")
        XCTAssertEqual(rotated.status, 200)
        let newJoinCode = try XCTUnwrap(rotated.json["join_code"] as? String)
        XCTAssertNotEqual(newJoinCode.lowercased(), original.lowercased())

        let rows = try await captain.registrar.perform { try await $0.deviceTeams() }
        XCTAssertEqual(rows.map { $0.teamCode.lowercased() }, [original.lowercased()], "the team's own code never changes")
        XCTAssertEqual(rows.first?.joinCode?.lowercased(), newJoinCode.lowercased())
        let blocks = try await captain.registrar.perform { try await $0.blocks() }
        XCTAssertEqual(blocks.compactMap { $0.teamCode?.lowercased() }, [original.lowercased()], "a block is under the same code")
        let playerRows = try await player.registrar.perform { try await $0.deviceTeams() }
        XCTAssertEqual(playerRows.map { $0.teamCode.lowercased() }, [original.lowercased()])
    }

    // MARK: Blocks

    func testABlockIsARowWithANameATeamAndADateAndItFollowsSomeoneWhoLeavesAndJoinsAgain() async throws {
        let captain = makeDevice()
        let code = try await newTeam(by: captain, name: "Rejoin FC")
        let player = try await member(of: code, captain: captain)
        let roster = try await captain.registrar.perform { try await $0.team(code: code) }
        let oldID = try XCTUnwrap(roster.members.first { $0.memberID != roster.myMemberID }?.memberID)
        try await captain.registrar.perform { try await $0.block(memberID: oldID) }

        let rows = try await captain.registrar.perform { try await $0.blocks() }
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row.memberID, oldID)
        XCTAssertEqual(row.teamCode?.lowercased(), code.lowercased())
        XCTAssertNotNil(row.createdAt)
        XCTAssertEqual(row.currentMemberID, oldID, "still on the team under the same id")

        // They leave and join again: a new id, and the block names it.
        try await player.registrar.perform { try await $0.leaveTeam(code: code) }
        _ = try await player.registrar.perform { try await $0.joinTeam(code: code) }
        let requests = try await captain.registrar.perform { try await $0.joinRequests(code: code) }
        let request = try XCTUnwrap(requests.last)
        try await captain.registrar.perform { try await $0.decide(joinRequest: request.memberID, teamCode: code, accept: true) }
        let afterRows = try await captain.registrar.perform { try await $0.blocks() }
        let after = try XCTUnwrap(afterRows.first)
        XCTAssertEqual(after.memberID, oldID)
        XCTAssertNotNil(after.currentMemberID)
        XCTAssertNotEqual(after.currentMemberID, oldID, "the id they have now")
        var list = BlockList()
        list.block(name: "Contract Tester", memberID: oldID, teamCode: code)
        list.reconcile(with: [after])
        XCTAssertTrue(list.isBlocked(name: "Contract Tester", memberID: after.currentMemberID, teamCode: code))
    }

    func testABlockCanBeLiftedAfterTheBlockedPersonLeftAndAPendingRequesterCannotBeBlocked() async throws {
        let captain = makeDevice()
        let code = try await newTeam(by: captain, name: "Lift FC")
        let player = try await member(of: code, captain: captain)
        let roster = try await captain.registrar.perform { try await $0.team(code: code) }
        let playerID = try XCTUnwrap(roster.members.first { $0.memberID != roster.myMemberID }?.memberID)
        try await captain.registrar.perform { try await $0.block(memberID: playerID) }
        try await player.registrar.perform { try await $0.leaveTeam(code: code) }
        try await captain.registrar.perform { try await $0.unblock(memberID: playerID) }
        let left = try await captain.registrar.perform { try await $0.blocks() }
        XCTAssertTrue(left.isEmpty)

        // Somebody who has only asked to join isn't a member yet.
        let requester = makeDevice()
        try await requester.registrar.ensureRegistered()
        _ = try await requester.registrar.perform { try await $0.joinTeam(code: code) }
        let requests = try await captain.registrar.perform { try await $0.joinRequests(code: code) }
        let pending = try XCTUnwrap(requests.last)
        do {
            try await captain.registrar.perform { try await $0.block(memberID: pending.memberID) }
            XCTFail("a requester can't be blocked yet")
        } catch let error as APIError {
            XCTAssertTrue(error.refusesMember, "404 member_not_found")
        }
    }

    // MARK: Export, captaincy

    func testAnExportNamesNoTeamForALeaverAndAMemberTheCaptainRemovedKeepsARowWithNone() async throws {
        let captain = makeDevice()
        let code = try await newTeam(by: captain, name: "Export FC")
        let leaver = try await member(of: code, captain: captain)
        let withLeaver = try await captain.registrar.perform { try await $0.team(code: code) }
        let captainID = try XCTUnwrap(withLeaver.myMemberID)
        let removed = try await member(of: code, captain: captain)
        let withBoth = try await captain.registrar.perform { try await $0.team(code: code) }
        let knownIDs = Set(withLeaver.members.map(\.memberID))
        let removedID = try XCTUnwrap(withBoth.members.first { !knownIDs.contains($0.memberID) }?.memberID)
        // The leaver blocks the captain, then leaves.
        try await leaver.registrar.perform { try await $0.block(memberID: captainID) }
        try await leaver.registrar.perform { try await $0.leaveTeam(code: code) }
        let left = try await exportJSON(leaver)
        let leftMemberships = try XCTUnwrap(left["memberships"] as? [[String: Any]])
        let leftBlocks = try XCTUnwrap(left["blocks"] as? [[String: Any]])
        XCTAssertFalse(leftMemberships.contains { ($0["team_code"] as? String)?.lowercased() == code.lowercased() }, "leaving deletes the membership row")
        XCTAssertEqual(leftBlocks.count, 1, "the block is still there, so this can't pass on an empty export")
        XCTAssertTrue(leftBlocks.allSatisfy { $0["team_code"] is NSNull }, "and names no team")

        // A member the captain took off keeps a row, with no team code.
        let taken = try await rawRequest(captain, "DELETE", "/teams/\(code)/members/\(removedID)")
        XCTAssertEqual(taken.status, 204)
        let afterRemoval = try await exportJSON(removed)
        let rows = try XCTUnwrap(afterRemoval["memberships"] as? [[String: Any]])
        XCTAssertFalse(rows.isEmpty)
        XCTAssertTrue(rows.allSatisfy { $0["team_code"] is NSNull })
    }

    func testTheTeamKeepsTeamWhenCaptaincyMovesAndThePreviousCaptainLeaves() async throws {
        let (previousCaptain, code, url) = try await teamWithTeam(name: "Handover FC")
        let next = try await member(of: code, captain: previousCaptain, on: url)
        let roster = try await previousCaptain.registrar.perform { try await $0.team(code: code) }
        let nextID = try XCTUnwrap(roster.members.first { $0.memberID != roster.myMemberID }?.memberID)
        let handed = try await rawRequest(previousCaptain, "POST", "/teams/\(code)/captain", json: ["member_id": nextID], on: url)
        XCTAssertEqual(handed.status, 204)
        try await previousCaptain.registrar.perform { try await $0.leaveTeam(code: code) }

        let info = try await next.registrar.perform { try await $0.team(code: code) }
        XCTAssertEqual(info.teamFeatures, true, "the team still has Team")
        XCTAssertTrue(info.isCaptain)
    }
}
