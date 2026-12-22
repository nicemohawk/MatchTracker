import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import MatchTrackerKit

/// Runs the app's real backend client against a real server. Skipped unless `MT_BACKEND_URL` is set:
///
///     MT_BACKEND_URL=http://127.0.0.1:8765 swift test --filter BackendContractTests
///
/// The server must be a dev one that accepts unattested registration (`ATTEST_ALLOW_UNVERIFIED`).
/// Every run uses fresh device ids, so it can be repeated against a long-lived server. Joins are
/// limited to 10 an hour per device and 60 an hour per address, and a run makes about a dozen, so a
/// burst of runs against one server can meet `429 rate_limited`.
///
/// Receipts need a server that skips Apple's signature check (`ENTITLEMENT_ALLOW_UNVERIFIED`). Without
/// one, `testReceiptsAttachAndTeamFeatures` is skipped; point `MT_BACKEND_RECEIPTS_URL` at such a
/// server to run it.
final class BackendContractTests: XCTestCase {
    private var baseURL: URL!

    override func setUpWithError() throws {
        guard let address = ProcessInfo.processInfo.environment["MT_BACKEND_URL"], let url = URL(string: address) else {
            throw XCTSkip("Set MT_BACKEND_URL to run the contract tests against a real backend.")
        }
        baseURL = url
        continueAfterFailure = true
    }

    private struct Device {
        let store: MemoryCredentialStore
        let registrar: DeviceRegistrar
        var deviceID: UUID { store.deviceID }
        var secret: String { store.secret ?? "" }
    }

    private func makeDevice() -> Device {
        let store = MemoryCredentialStore()
        store.deviceID = UUID()
        let registrar = DeviceRegistrar(baseURL: { self.baseURL }, attestation: StubAttestation(isSupported: false),
                                        store: store, allowsUnattested: true)
        return Device(store: store, registrar: registrar)
    }

    private func samplePayload(teamCode: String?, event: MatchEvent? = nil) -> MatchPayload {
        let start = Date().addingTimeInterval(-3600)
        var events = [MatchEvent(kind: .matchStart, date: start), MatchEvent(kind: .matchEnd, date: start.addingTimeInterval(1800))]
        if let event { events.append(event) }
        let stats = MatchStats(totalDistanceMeters: 4200, timeOnPitch: 1800, sprintCount: 3, runCount: 9, workrateScore: 71,
                               averageHeartRate: 150, meanX: 0.4, meanY: 0.5, effortSource: "gps+hr")
        return MatchPayload(uuid: UUID(), recordedAt: start, coordinates: [[51.5, -0.12], [51.5001, -0.1201]], events: events,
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

    /// Events of a team without Team: either the old 402, or (once the backend is free) 200 with no notes or coach labels.
    private func expectFreeEvents(of code: String, by device: Device, file: StaticString = #filePath, line: UInt = #line) async throws {
        do {
            let events = try await device.registrar.perform { try await $0.teamEvents(code: code) }
            XCTAssertTrue(events.allSatisfy { ($0.note ?? "").isEmpty && ($0.coachLabel ?? "").isEmpty },
                          "events of a team without Team carry no notes or coach labels", file: file, line: line)
        } catch APIError.teamSubscriptionRequired {
            // The backend hasn't made events free yet.
        }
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
        XCTAssertEqual(replayed.code, created.code, "same Idempotency-Key must return the same team")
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
        let outcome = try await second.registrar.perform { try await $0.joinTeam(code: code) }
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

        // 7. rotate with the current secret (no body), then old secret is refused
        let oldSecret = first.secret
        let newSecret = try await APIClient(baseURL: baseURL, deviceID: first.deviceID, deviceSecret: oldSecret).rotateDeviceSecret()
        XCTAssertNotEqual(newSecret, oldSecret)
        await expectError("old secret after rotation", { if case APIError.deviceSecret(.invalid) = $0 { return true } else { return false } }) {
            try await APIClient(baseURL: self.baseURL, deviceID: first.deviceID, deviceSecret: oldSecret).exportData()
        }
        first.store.secret = newSecret
        _ = try await first.registrar.perform { try await $0.exportData() }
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
            try await APIClient(baseURL: self.baseURL, deviceID: first.deviceID, deviceSecret: newSecret).exportData()
        }
        await expectError("rotate after deletion", { if case APIError.rejected(404, "no_secret_issued") = $0 { return true } else { return false } }) {
            try await APIClient(baseURL: self.baseURL, deviceID: first.deviceID, deviceSecret: newSecret).rotateDeviceSecret()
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
        XCTAssertEqual(outcome, .joined, "the first to join is the captain, with nobody to ask")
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
            XCTAssertEqual(outcome, .pending)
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
        XCTAssertEqual(again, .joined, "asking again once in is a quiet yes")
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
        let afterDecline = try await declined.registrar.perform { try await $0.deviceTeams() }
        XCTAssertTrue(afterDecline.isEmpty, "a declined request is gone from the list")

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
        XCTAssertEqual(walkedIn, .joined)
        _ = try await walkIn.registrar.perform { try await $0.team(code: code) }
        try await captain.registrar.perform { try await $0.setJoinPolicy(.approval, teamCode: code) }
    }

    /// A pending device that tags an upload with the team's code. The client never does this (it holds uploads
    /// for a team that hasn't let the player in), so this records what the server does when something does.
    func testPendingDeviceUploadsDoNotBypassApproval() async throws {
        let captain = makeDevice()
        let code = try await newTeam(by: captain, name: "Upload FC")
        let pending = makeDevice()
        try await pending.registrar.ensureRegistered()
        _ = try await pending.registrar.perform { try await $0.joinTeam(code: code) }
        do {
            try await pending.registrar.perform { try await $0.post(matches: [self.samplePayload(teamCode: code)]) }
        } catch {
            // Refused is the right answer.
        }
        let rows = try await pending.registrar.perform { try await $0.deviceTeams() }
        // KNOWN SERVER BUG (match_tracks/routes.py `_validate_session_team_memberships`): a device with no
        // membership anywhere is auto-joined to whatever team an upload names, and a pending request isn't a
        // membership. Remove this expectation once the server stops doing that.
        #if canImport(Darwin)
        XCTExpectFailure("The server's legacy auto-join lets a pending device in by uploading") {
            XCTAssertFalse(rows.contains { $0.status == .active }, "pending device became active by uploading: \(rows)")
        }
        #else
        XCTAssertFalse(rows.contains { $0.status == .active }, "pending device became active by uploading: \(rows)")
        #endif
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
                                   expires: Date = Date().addingTimeInterval(86_400 * 30)) -> String {
        func segment(_ object: [String: Any]) -> String {
            let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
            return data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        let claims: [String: Any] = ["productId": product, "originalTransactionId": originalTransactionID, "transactionId": originalTransactionID,
                                     "expiresDate": Int(expires.timeIntervalSince1970 * 1000), "bundleId": "com.nicemohawk.MatchTracker",
                                     "environment": "Sandbox", "signedDate": Int(Date().timeIntervalSince1970 * 1000)]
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
        XCTAssertNil(subscription.teamCode, "two teams to choose from, so nothing was attached")
        XCTAssertTrue(held.unattachedTeamSubscriptions.contains { $0.originalTransactionID == teamID })
        XCTAssertEqual(held.tier, .team)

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
        await expectError("not the payer", isStatus(403, "not_payer")) {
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
