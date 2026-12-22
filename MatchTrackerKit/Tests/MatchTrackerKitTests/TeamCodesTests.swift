import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import MatchTrackerKit

final class TeamCodesTests: XCTestCase {
    private let deviceID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!

    private func client() -> APIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RoutedURLProtocol.self]
        return APIClient(baseURL: URL(string: "https://example.test")!, deviceID: deviceID, deviceSecret: "s", session: URLSession(configuration: config))
    }

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try APIClient.jsonDecoder().decode(type, from: Data(json.utf8))
    }

    // MARK: Decoding

    func testEveryTeamAnswerCarriesTheJoinCode() throws {
        let row = try decode(DeviceTeam.self, #"{"team_code":"KEY111","join_code":"JOIN22","team_name":"Reds","status":"active"}"#)
        XCTAssertEqual(row.joinCode, "JOIN22")
        XCTAssertNil(try decode(DeviceTeam.self, #"{"team_code":"KEY111","status":"declined","retry_after":5}"#).joinCode)
        XCTAssertEqual(try decode(TeamInfo.self, #"{"name":"Reds","join_code":"JOIN22"}"#).joinCode, "JOIN22")
        let created = try decode(TeamCreated.self, #"{"code":"JOIN22","team_code":"KEY111","join_code":"JOIN22","name":"Reds"}"#)
        XCTAssertEqual([created.code, created.teamCode, created.joinCode], ["JOIN22", "KEY111", "JOIN22"])
        let old = try decode(TeamCreated.self, #"{"code":"ONLY11","name":"Reds"}"#)
        XCTAssertEqual([old.teamCode, old.joinCode], ["ONLY11", "ONLY11"], "an older server has one code")
    }

    func testAMembershipKeepsItsJoinCodeAndAnOldSavedOneStillLoads() throws {
        let saved = try JSONEncoder().encode(TeamMembership(code: "KEY111", joinCode: "JOIN22", name: "Reds"))
        XCTAssertEqual(try JSONDecoder().decode(TeamMembership.self, from: saved).joinCode, "JOIN22")
        let old = try JSONDecoder().decode(TeamMembership.self, from: Data(#"{"code":"KEY111","name":"Reds"}"#.utf8))
        XCTAssertNil(old.joinCode)
        XCTAssertEqual(old.codeToShare, "KEY111", "the key alone only when nothing else is known")
    }

    func testJoiningSendsTheJoinCodeAndReadsBothCodesBack() async throws {
        RoutedURLProtocol.reset { _, _ in .init(status: 201, body: #"{"joined":true,"team_code":"KEY111","join_code":"JOIN22"}"#) }
        let result = try await client().joinTeam(code: " join22 ")
        XCTAssertEqual(result, JoinResult(outcome: .joined, teamCode: "KEY111", joinCode: "JOIN22"))
        let sent = try XCTUnwrap(RoutedURLProtocol.requests.last)
        XCTAssertEqual(sent.request.url?.absoluteString, "https://example.test/devices/\(deviceID.uuidString)/teams")
        XCTAssertEqual((try JSONSerialization.jsonObject(with: try XCTUnwrap(sent.body)) as? [String: Any])?["team_code"] as? String, "join22")
    }

    // MARK: Which team a code means

    func testATypedCodeOrLinkOpensTheTeamByItsJoinCodeOrItsKey() {
        let reds = TeamMembership(code: "KEY111", joinCode: "JOIN22")
        let blues = TeamMembership(code: "KEY333")
        XCTAssertEqual(TeamMembership.matching("join22", in: [blues, reds]), reds)
        XCTAssertEqual(TeamMembership.matching(" KEY111 ", in: [blues, reds]), reds)
        XCTAssertEqual(TeamMembership.matching("KEY333", in: [blues, reds]), blues)
        XCTAssertNil(TeamMembership.matching("NOPE99", in: [blues, reds]))
    }

    // MARK: Moving to the server's key

    func testTwoMembershipsOfOneTeamMergeAndEverythingMovesToTheKey() {
        let earlier = Date(timeIntervalSince1970: 1_000)
        let later = Date(timeIntervalSince1970: 9_000)
        let held = TeamMembership(code: "JOIN22", name: "Reds", isCoach: true, joinedAt: later, startedHere: true)
        let alreadyThere = TeamMembership(code: "KEY111", joinCode: "OLD000", name: nil, displayInitialsOnly: true, joinedAt: earlier, isKnownToServer: true)
        let outcome = TeamCodeMigration.apply(TeamCreated(code: "JOIN22", name: nil, teamCode: "KEY111", joinCode: "JOIN22"), replacing: "JOIN22",
                                              memberships: [held, alreadyThere], teamCode: "JOIN22", viewedTeam: "JOIN22")
        XCTAssertEqual(outcome.memberships.count, 1)
        let merged = outcome.memberships[0]
        XCTAssertEqual(merged.code, "KEY111")
        XCTAssertEqual(merged.joinCode, "JOIN22")
        XCTAssertEqual(merged.joinedAt, earlier)
        XCTAssertEqual(merged.startedHere, true)
        XCTAssertEqual(merged.name, "Reds")
        XCTAssertTrue(merged.isCoach)
        XCTAssertTrue(merged.displayInitialsOnly)
        XCTAssertEqual(merged.isKnownToServer, true)
        XCTAssertEqual([outcome.teamCode, outcome.viewedTeam], ["KEY111", "KEY111"])
        XCTAssertEqual(outcome.change.newCode, "JOIN22", "the notice carries the join code")
    }

    func testAMembershipHeldUnderItsJoinCodeIsReKeyedFromTheServersList() {
        let held = [TeamMembership(code: "JOIN22", name: "Reds"), TeamMembership(code: "KEY333", joinCode: "OLD333")]
        let rows = [DeviceTeam(teamCode: "KEY111", joinCode: "JOIN22", status: .active),
                    DeviceTeam(teamCode: "KEY333", joinCode: "NEW333", status: .active)]
        let plan = TeamCodeReconciliation.plan(memberships: held, rows: rows)
        XCTAssertEqual(plan.rekeys, [.init(from: "JOIN22", to: "KEY111", joinCode: "JOIN22")])
        XCTAssertEqual(plan.joinCodes, ["KEY333": "NEW333"], "a changed join code is kept up to date")
        XCTAssertTrue(plan.rejoins.isEmpty)
    }

    func testATeamTheServerDoesNotListIsJoinedAgainWithItsJoinCode() {
        let held = [TeamMembership(code: "KEY111", joinCode: "JOIN22"), TeamMembership(code: "OLD999"), TeamMembership(code: "WAIT11", status: .pending)]
        let plan = TeamCodeReconciliation.plan(memberships: held, rows: [DeviceTeam(teamCode: "ZZZ000", status: .active)])
        XCTAssertEqual(plan.rejoins, [.init(code: "KEY111", joinCode: "JOIN22"), .init(code: "OLD999", joinCode: "OLD999")])
    }

    // MARK: A refused code

    func testAnInviteCodeNobodyHasIsNotSentAgainUntilItChanges() {
        let plan = TeamJoinPlan(defaults: UserDefaults(suiteName: "TeamCodesTests-\(UUID())")!)
        XCTAssertTrue(plan.mayTry("KEY111", joinCode: "JOIN22"))
        XCTAssertEqual(plan.record(APIError.teamNotFound, for: "KEY111", joinCode: "JOIN22"), .notFound)
        XCTAssertFalse(plan.mayTry("KEY111", joinCode: "join22"))
        XCTAssertFalse(plan.mayTry("KEY111"))
        XCTAssertTrue(plan.mayTry("KEY111", joinCode: "NEW333"), "a changed code is asked about")
    }

    // MARK: The captain

    func testTheCaptainIsWhoeverTheServersRosterSays() {
        let info = TeamInfo(myMemberID: "me", members: [.init(memberID: "me", role: "player"), .init(memberID: "sam", role: "captain")])
        XCTAssertTrue(info.isCaptain(memberID: "sam"))
        XCTAssertFalse(info.isCaptain(memberID: "me"))
        XCTAssertFalse(info.isCaptain(memberID: nil))
    }
}
