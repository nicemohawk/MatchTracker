import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import MatchTrackerKit

/// The client side of captain-approved joins and per-team subscriptions, against a stubbed server.
final class TeamJoinsAndSubscriptionsTests: XCTestCase {
    private let deviceID = UUID()

    private func makeClient() -> APIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RoutedURLProtocol.self]
        return APIClient(baseURL: URL(string: "https://example.test")!, deviceID: deviceID, deviceSecret: "secret",
                         session: URLSession(configuration: config))
    }

    private func reply(_ status: Int, _ body: String = "{}") {
        RoutedURLProtocol.reset { _, _ in .init(status: status, body: body) }
    }

    private func expectError<T>(_ matches: (Error) -> Bool, file: StaticString = #filePath, line: UInt = #line,
                                _ operation: () async throws -> T) async {
        do {
            _ = try await operation()
            XCTFail("expected an error", file: file, line: line)
        } catch {
            XCTAssertTrue(matches(error), "unexpected error \(error)", file: file, line: line)
        }
    }

    // MARK: Joining

    func testJoinAnswers201AsJoinedAnd202AsPending() async throws {
        reply(201, #"{"joined": true, "team_code": "K7QM2P"}"#)
        var outcome = try await makeClient().joinTeam(code: "K7QM2P")
        XCTAssertEqual(outcome, .joined)
        reply(200, #"{"joined": false, "team_code": "K7QM2P"}"#)
        outcome = try await makeClient().joinTeam(code: "K7QM2P")
        XCTAssertEqual(outcome, .joined)
        reply(202, #"{"pending": true, "team_code": "K7QM2P"}"#)
        outcome = try await makeClient().joinTeam(code: "K7QM2P")
        XCTAssertEqual(outcome, .pending)
        let request = try XCTUnwrap(RoutedURLProtocol.requests.last?.request)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.path, "/devices/\(deviceID.uuidString)/teams")
    }

    func testDeclinedRecentlyCarriesTheWait() async {
        reply(429, #"{"reason": "join_declined_recently", "retry_after": 604800}"#)
        await expectError({ if case APIError.joinDeclinedRecently(let wait) = $0 { return wait == 604_800 } else { return false } }) {
            try await makeClient().joinTeam(code: "K7QM2P")
        }
    }

    func testTheRateLimitIsNotADecline() async {
        reply(429, #"{"reason": "rate_limited"}"#)
        await expectError({ if case APIError.httpStatus(429) = $0 { return true } else { return false } }) {
            try await makeClient().joinTeam(code: "K7QM2P")
        }
    }

    func testUnknownTeamStillMapsToTeamNotFound() async {
        reply(404, #"{"reason": "team_not_found"}"#)
        await expectError({ if case APIError.teamNotFound = $0 { return true } else { return false } }) {
            try await makeClient().joinTeam(code: "NOSUCH")
        }
    }

    func testDeviceTeamsReadsPendingRows() async throws {
        reply(200, """
        {"teams": [
          {"team_code": "K7QM2P", "team_name": "Red Dragons", "archived": false, "joined_at": "2026-12-01T10:00:00Z", "status": "active"},
          {"team_code": "R0VERS", "status": "pending", "requested_at": "2026-12-20T09:30:00Z"}
        ]}
        """)
        let teams = try await makeClient().deviceTeams()
        XCTAssertEqual(teams.map(\.status), [.active, .pending])
        XCTAssertEqual(teams[0].teamName, "Red Dragons")
        XCTAssertNil(teams[1].teamName, "a waiting device is told nothing about the team")
        XCTAssertNotNil(teams[1].requestedAt)
    }

    func testRowsFromAServerThatPredatesApprovalsAreActive() throws {
        let row = try JSONDecoder().decode(DeviceTeam.self, from: Data(#"{"team_code": "K7QM2P", "team_name": "Red Dragons"}"#.utf8))
        XCTAssertEqual(row.status, .active)
        let strange = try JSONDecoder().decode(DeviceTeam.self, from: Data(#"{"team_code": "K7QM2P", "status": "something-new"}"#.utf8))
        XCTAssertEqual(strange.status, .pending, "an unknown status is treated as not let in")
    }

    func testCaptainReadsRequestsAndDecides() async throws {
        reply(200, #"{"requests": [{"member_id": "m-1", "player_name": "Sam", "requested_at": "2026-12-20T09:30:00Z"}, {"member_id": "m-2", "player_name": null}]}"#)
        let requests = try await makeClient().joinRequests(code: "K7QM2P")
        XCTAssertEqual(requests.map(\.memberID), ["m-1", "m-2"])
        XCTAssertEqual(requests[1].playerName, "No name")

        reply(204, "")
        try await makeClient().decide(joinRequest: "m-1", teamCode: "K7QM2P", accept: true)
        try await makeClient().decide(joinRequest: "m-2", teamCode: "K7QM2P", accept: false)
        let sent = RoutedURLProtocol.requests
        XCTAssertEqual(sent.map { $0.request.url?.path }, ["/teams/K7QM2P/requests/m-1", "/teams/K7QM2P/requests/m-2"])
        XCTAssertEqual(sent.map { String(decoding: $0.body ?? Data(), as: UTF8.self) }, [#"{"accept":true}"#, #"{"accept":false}"#])
    }

    func testOnlyTheCaptainMayDecide() async {
        reply(403, #"{"reason": "not_captain"}"#)
        await expectError({ if case APIError.rejected(403, "not_captain") = $0 { return true } else { return false } }) {
            try await makeClient().decide(joinRequest: "m-1", teamCode: "K7QM2P", accept: true)
        }
    }

    func testJoinPolicyIsSentAsTheWireWord() async throws {
        reply(200, #"{"code": "K7QM2P", "join_policy": "open"}"#)
        try await makeClient().setJoinPolicy(.open, teamCode: "K7QM2P")
        let sent = try XCTUnwrap(RoutedURLProtocol.requests.last)
        XCTAssertEqual(sent.request.httpMethod, "PUT")
        XCTAssertEqual(sent.request.url?.path, "/teams/K7QM2P/join-policy")
        XCTAssertEqual(String(decoding: sent.body ?? Data(), as: UTF8.self), #"{"join_policy":"open"}"#)
    }

    func testMembershipStatusDefaultsToActiveForSavedTeams() throws {
        let saved = try JSONDecoder().decode(TeamMembership.self, from: Data(#"{"code": "K7QM2P"}"#.utf8))
        XCTAssertEqual(saved.status, .active)
        let waiting = TeamMembership(code: "K7QM2P", status: .pending)
        let again = try JSONDecoder().decode(TeamMembership.self, from: JSONEncoder().encode(waiting))
        XCTAssertTrue(again.isPending)
    }

    // MARK: Team info

    func testTeamInfoSaysWhoCaptainsAndWhetherTheTeamHasTeam() async throws {
        reply(200, """
        {"code": "K7QM2P", "name": "Red Dragons", "join_policy": "approval", "created_at": "2026-12-01T10:00:00Z",
         "my_member_id": "m-me", "team_features": true, "team_features_until": "2027-01-01T00:00:00Z",
         "members": [{"member_id": "m-me", "player_name": "Ben", "role": "captain", "joined_at": "2026-12-01T10:00:00Z", "matches_shared": 0},
                     {"member_id": "m-2", "player_name": "Sam", "role": "player"}]}
        """)
        let info = try await makeClient().team(code: "K7QM2P")
        XCTAssertTrue(info.isCaptain)
        XCTAssertEqual(info.joinPolicy, .approval)
        XCTAssertEqual(info.teamFeatures, true)
        XCTAssertNotNil(info.teamFeaturesUntil)
    }

    func testAPlayerIsNotTheCaptainAndAnOldServerSaysNothingOfTeam() throws {
        let info = try JSONDecoder().decode(TeamInfo.self, from: Data("""
        {"name": "Red Dragons", "my_member_id": "m-2", "members": [{"member_id": "m-1", "role": "captain"}, {"member_id": "m-2", "role": "player"}]}
        """.utf8))
        XCTAssertFalse(info.isCaptain)
        XCTAssertNil(info.teamFeatures)
        XCTAssertNil(info.joinPolicy)
    }

    func testServerCoverageReadsTeamFeaturesAndNeverLocksOutAnOldServer() async throws {
        reply(200, #"{"name": "Red Dragons", "team_features": false, "members": []}"#)
        var features = try await ServerTeamCoverage(performer: makeClient()).teamFeatures(teamCode: "K7QM2P")
        XCTAssertFalse(features.isActive)
        reply(200, #"{"name": "Red Dragons", "team_features": true, "team_features_until": "2027-01-01T00:00:00Z", "members": []}"#)
        features = try await ServerTeamCoverage(performer: makeClient()).teamFeatures(teamCode: "K7QM2P")
        XCTAssertTrue(features.isActive)
        XCTAssertNotNil(features.until)
        reply(200, #"{"name": "Red Dragons", "members": []}"#)
        features = try await ServerTeamCoverage(performer: makeClient()).teamFeatures(teamCode: "K7QM2P")
        XCTAssertTrue(features.isActive, "a server that doesn't gate yet says nothing, and nobody is locked out")
        reply(403, #"{"reason": "not_a_member"}"#)
        await expectError({ if case APIError.httpStatus(403) = $0 { return true } else { return false } }) {
            try await ServerTeamCoverage(performer: makeClient()).teamFeatures(teamCode: "K7QM2P")
        }
    }

    // MARK: Gated routes

    func testA402OnAGatedRouteIsATypedLock() async {
        reply(402, #"{"reason": "team_subscription_required", "paywall": "team"}"#)
        await expectError({ if case APIError.teamSubscriptionRequired = $0 { return true } else { return false } }) {
            try await makeClient().liveTeam(code: "K7QM2P")
        }
        await expectError({ if case APIError.teamSubscriptionRequired = $0 { return true } else { return false } }) {
            try await makeClient().teamEvents(code: "K7QM2P")
        }
        await expectError({ if case APIError.teamSubscriptionRequired = $0 { return true } else { return false } }) {
            try await makeClient().formation(code: "K7QM2P")
        }
        await expectError({ if case APIError.teamSubscriptionRequired = $0 { return true } else { return false } }) {
            try await makeClient().annotateEvent(id: UUID(), matchUUID: UUID(), label: "nice")
        }
    }

    // MARK: Subscriptions

    private let entitlementsBody = """
    {"plus": {"product_id": "com.nicemohawk.MatchTracker.plus.yearly", "status": "grace", "expires_at": "2027-01-01T00:00:00Z"},
     "team_subscriptions": [
       {"original_transaction_id": "2000001", "product_id": "com.nicemohawk.MatchTracker.team.yearly", "status": "active", "expires_at": "2027-06-01T00:00:00Z", "team_code": null},
       {"original_transaction_id": "2000002", "product_id": "com.nicemohawk.MatchTracker.team.yearly", "status": "expired", "expires_at": "2026-01-01T00:00:00Z", "team_code": "K7QM2P"}],
     "team": {"active": true, "expires_at": "2027-06-01T00:00:00Z"}}
    """

    func testReceiptAnswersWithEntitlements() async throws {
        reply(200, entitlementsBody)
        let held = try await makeClient().postReceipt(jws: "a.b.c")
        XCTAssertTrue(held.hasPlus, "a grace period still counts")
        XCTAssertEqual(held.tier, .team)
        XCTAssertEqual(held.activeTeamSubscriptions.map(\.originalTransactionID), ["2000001"])
        XCTAssertEqual(held.unattachedTeamSubscriptions.map(\.originalTransactionID), ["2000001"])
        let sent = try XCTUnwrap(RoutedURLProtocol.requests.last)
        XCTAssertEqual(sent.request.url?.path, "/devices/\(deviceID.uuidString)/receipt")
        XCTAssertEqual(String(decoding: sent.body ?? Data(), as: UTF8.self), #"{"jws":"a.b.c"}"#)
    }

    func testEntitlementsOfSomeoneWhoPaysForNothing() async throws {
        reply(200, #"{"plus": null, "team_subscriptions": [], "team": {"active": false, "expires_at": null}}"#)
        let held = try await makeClient().entitlements()
        XCTAssertEqual(held.tier, .free)
        XCTAssertFalse(held.hasPlus)
    }

    func testAnOlderServerSendsOnlyTheTeamSummary() throws {
        let held = try JSONDecoder().decode(ServerEntitlements.self, from: Data(#"{"plus": null, "team": {"active": true, "expires_at": null}}"#.utf8))
        XCTAssertEqual(held.teamSubscriptions, [])
        XCTAssertEqual(held.tier, .free)
    }

    func testEveryStatusTheServerSendsIsKnownAndAStrangeOneBuysNothing() throws {
        for (raw, grants) in [("active", true), ("grace", true), ("billing_retry", false), ("expired", false), ("refunded", false), ("revoked", false), ("paused", false)] {
            let status = try JSONDecoder().decode(SubscriptionStatus.self, from: Data("\"\(raw)\"".utf8))
            XCTAssertEqual(status.grantsAccess, grants, raw)
        }
    }

    func testAttachAndDetach() async throws {
        reply(200, entitlementsBody)
        _ = try await makeClient().attachTeamSubscription(originalTransactionID: "2000001", teamCode: "K7QM2P")
        var sent = try XCTUnwrap(RoutedURLProtocol.requests.last)
        XCTAssertEqual(sent.request.httpMethod, "PUT")
        XCTAssertEqual(sent.request.url?.path, "/devices/\(deviceID.uuidString)/entitlements/2000001/team")
        XCTAssertEqual(String(decoding: sent.body ?? Data(), as: UTF8.self), #"{"team_code":"K7QM2P"}"#)

        reply(204, "")
        try await makeClient().detachTeamSubscription(originalTransactionID: "2000001")
        sent = try XCTUnwrap(RoutedURLProtocol.requests.last)
        XCTAssertEqual(sent.request.httpMethod, "DELETE")
        XCTAssertEqual(sent.request.url?.path, "/devices/\(deviceID.uuidString)/entitlements/2000001/team")
    }

    func testTheFourAttachRefusalsAreNamed() async {
        for (status, reason, expected) in [(403, "not_payer", TeamAttachProblem.notPayer), (403, "not_team_captain", .notTeamCaptain),
                                           (409, "entitlement_inactive", .entitlementInactive), (409, "team_already_covered", .teamAlreadyCovered)] {
            reply(status, #"{"reason": "\#(reason)"}"#)
            do {
                _ = try await makeClient().attachTeamSubscription(originalTransactionID: "2000001", teamCode: "K7QM2P")
                XCTFail("expected a refusal for \(reason)")
            } catch {
                XCTAssertEqual(TeamAttachProblem(error), expected, reason)
            }
        }
        XCTAssertNil(TeamAttachProblem(APIError.httpStatus(500)))
    }

    func testARevokedSecretStillReachesTheRegistrarOnTheNewCalls() async {
        reply(403, #"{"reason": "device_secret_revoked"}"#)
        await expectError({ if case APIError.deviceSecret(.revoked) = $0 { return true } else { return false } }) {
            try await makeClient().attachTeamSubscription(originalTransactionID: "2000001", teamCode: "K7QM2P")
        }
    }
}
