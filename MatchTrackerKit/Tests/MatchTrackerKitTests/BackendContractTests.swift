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
/// Every run uses fresh device ids, so it can be repeated against a long-lived server.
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
        try await second.registrar.perform { try await $0.joinTeam(code: code) }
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
        let teamEvents = try await first.registrar.perform { try await $0.teamEvents(code: code) }
        XCTAssertTrue(teamEvents.contains { $0.id == goal.id && $0.kind == .goalMine && $0.note == "contract goal" },
                      "team events include device 2's goal: \(teamEvents)")
        XCTAssertTrue(teamEvents.allSatisfy { $0.memberID?.isEmpty == false }, "events carry member_id")

        // Device 2's member id: from the events it logged (what the app's Team tab sees).
        let secondMemberID = try XCTUnwrap(teamEvents.first { $0.id == goal.id }?.memberID)
        let secondStatsMemberID = stats.players.first { $0.memberID == secondMemberID }
        XCTAssertNotNil(secondStatsMemberID, "events and stats name device 2 by the same member id")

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
        let hiddenEvents = try await first.registrar.perform { try await $0.teamEvents(code: code) }
        XCTAssertFalse(hiddenEvents.contains { $0.id == goal.id }, "a blocked member's events are hidden")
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
