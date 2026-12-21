import XCTest
@testable import MatchTrackerKit

final class TeamSafetyTests: XCTestCase {
    private let deviceID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
    private var client: TeamSafetyClient {
        TeamSafetyClient(baseURL: URL(string: "https://example.test")!, deviceID: deviceID, secret: "s3cret")
    }

    private func json(_ request: URLRequest) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
    }

    private func assertHeaders(_ request: URLRequest, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Device-ID"), deviceID.uuidString, file: file, line: line)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Device-Secret"), "s3cret", file: file, line: line)
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"), file: file, line: line)
    }

    func testEventReport() throws {
        let eventID = UUID()
        let request = try client.reportRequest(.matchEvent(eventID), teamCode: "K7QM2P", reason: .spam, note: "  buy now \n")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "https://example.test/devices/\(deviceID.uuidString)/reports")
        assertHeaders(request)
        XCTAssertEqual(request.value(forHTTPHeaderField: "content-type"), "application/json")
        let body = try json(request)
        XCTAssertEqual(body["target_type"] as? String, "match_event")
        XCTAssertEqual(body["target_id"] as? String, eventID.uuidString.lowercased())
        XCTAssertEqual(body["team_code"] as? String, "K7QM2P")
        XCTAssertEqual(body["reason"] as? String, "spam")
        XCTAssertEqual(body["note"] as? String, "buy now")
    }

    func testAnnotationMemberAndNamelessReports() throws {
        let eventID = UUID()
        XCTAssertEqual(try json(client.reportRequest(.coachAnnotation(eventID), teamCode: nil, reason: .offensive, note: nil))["target_type"] as? String,
                       "coach_annotation")
        let member = try json(client.reportRequest(.teamMember(memberID: "m-1", name: "Sam"), teamCode: "K7QM2P", reason: .impersonation, note: nil))
        XCTAssertEqual(member["target_type"] as? String, "team_member")
        XCTAssertEqual(member["target_id"] as? String, "m-1")
        XCTAssertNil(member["note"])
        // With no member id there is nothing to point at, so the name goes in the note.
        let unknown = try json(client.reportRequest(.teamMember(memberID: nil, name: "Sam"), teamCode: "K7QM2P", reason: .other, note: "rude"))
        XCTAssertEqual(unknown["target_type"] as? String, "other")
        XCTAssertNil(unknown["target_id"])
        XCTAssertEqual(unknown["note"] as? String, "Player: Sam\nrude")
        let name = try json(client.reportRequest(.teamName("Bad Name"), teamCode: "K7QM2P", reason: .offensive, note: nil))
        XCTAssertEqual(name["target_type"] as? String, "team_name")
        XCTAssertEqual(name["note"] as? String, "Team name: Bad Name")
    }

    func testBlockRequests() throws {
        let block = try client.blockRequest(memberID: "m-1")
        XCTAssertEqual(block.httpMethod, "POST")
        XCTAssertEqual(block.url?.path, "/devices/\(deviceID.uuidString)/blocks")
        assertHeaders(block)
        XCTAssertEqual(try json(block)["member_id"] as? String, "m-1")

        let unblock = try client.unblockRequest(memberID: "m-1")
        XCTAssertEqual(unblock.httpMethod, "DELETE")
        XCTAssertEqual(unblock.url?.path, "/devices/\(deviceID.uuidString)/blocks/m-1")
        assertHeaders(unblock)
        XCTAssertNil(unblock.httpBody)

        let list = try client.blocksRequest()
        XCTAssertEqual(list.httpMethod, "GET")
        XCTAssertEqual(list.url?.path, "/devices/\(deviceID.uuidString)/blocks")
        assertHeaders(list)
    }

    func testNothingIsSentWithoutASecret() async {
        let unsigned = TeamSafetyClient(baseURL: URL(string: "https://example.test")!, deviceID: deviceID, secret: nil)
        do {
            try await unsigned.block(memberID: "m-1")
            XCTFail("Should not have been sent")
        } catch TeamSafetyError.notReady {
        } catch {
            XCTFail("Unexpected \(error)")
        }
    }

    func testMemberIDDecodesAndOldResponsesStillDo() throws {
        let decoder = JSONDecoder()
        let player = try decoder.decode(TeamStats.Player.self, from: Data("""
            {"player_name":"Sam","matches_played":2,"total_distance_m":100,"goals":0,"assists":0,"member_id":"m-1"}
            """.utf8))
        XCTAssertEqual(player.memberID, "m-1")
        let old = try decoder.decode(TeamStats.Player.self, from: Data("""
            {"player_name":"Sam","matches_played":2,"total_distance_m":100,"goals":0,"assists":0}
            """.utf8))
        XCTAssertNil(old.memberID)
        let live = try APIClient.jsonDecoder().decode(LivePlayerStatus.self, from: Data("""
            {"player_name":"Sam","updated_at":"2026-07-14T12:09:58Z","distance_m":10,"on_pitch":true,"stale":false,"member_id":"m-2"}
            """.utf8))
        XCTAssertEqual(live.memberID, "m-2")
        let slot = try decoder.decode(TeamFormation.Slot.self, from: Data(#"{"player_name":"Sam","x":0.1,"y":0.2,"role":"Wing"}"#.utf8))
        XCTAssertNil(slot.memberID)
        let event = try APIClient.jsonDecoder().decode(TeamEvent.self, from: Data("""
            {"id":"\(UUID().uuidString)","match_uuid":"\(UUID().uuidString)","kind":"goal_mine","date":"2026-07-14T12:09:58Z","member_id":"m-3"}
            """.utf8))
        XCTAssertEqual(event.memberID, "m-3")
    }

    func testBlockListHidesByMemberIDOrByTeamAndName() {
        var list = BlockList()
        list.block(name: "  Sam Whitfield ", memberID: nil, teamCode: "K7QM2P")
        XCTAssertTrue(list.isBlocked(name: "sam whitfield", memberID: nil, teamCode: "K7QM2P"))
        XCTAssertFalse(list.isBlocked(name: "Sam Whitfield", memberID: nil, teamCode: "OTHER1"))
        XCTAssertFalse(list.isBlocked(name: "Maya Ortiz", memberID: nil, teamCode: "K7QM2P"))

        list.block(name: "Maya Ortiz", memberID: "m-9", teamCode: "K7QM2P")
        XCTAssertTrue(list.isBlocked(name: "Somebody renamed", memberID: "m-9", teamCode: "K7QM2P"))
        XCTAssertEqual(list.entries(inTeam: "K7QM2P").count, 2)
        // Blocking twice is one block.
        list.block(name: "Maya Ortiz", memberID: "m-9", teamCode: "K7QM2P")
        XCTAssertEqual(list.entries.count, 2)
    }

    func testReconcileMakesTheServerTheTruthForMemberIDs() {
        var list = BlockList()
        list.block(name: "Name only", memberID: nil, teamCode: "K7QM2P")
        list.block(name: "Waiting", memberID: "m-new", teamCode: "K7QM2P")
        list.block(name: "Gone", memberID: "m-gone", teamCode: "K7QM2P")
        list.didBlockOnServer(memberID: "m-gone")

        let toSend = list.reconcile(with: [RemoteBlock(memberID: "m-other", teamCode: "R0VERS")])

        XCTAssertEqual(toSend, ["m-new"])
        XCTAssertTrue(list.isBlocked(name: "Name only", memberID: nil, teamCode: "K7QM2P"))
        XCTAssertTrue(list.isBlocked(name: "x", memberID: "m-other", teamCode: "R0VERS"))
        XCTAssertFalse(list.isBlocked(name: "Gone", memberID: "m-gone", teamCode: "K7QM2P"))
        XCTAssertTrue(list.isBlocked(name: "Waiting", memberID: "m-new", teamCode: "K7QM2P"))
    }

    func testUnblockWaitsForTheServer() {
        var list = BlockList()
        list.block(name: "Sam", memberID: "m-1", teamCode: "K7QM2P")
        list.didBlockOnServer(memberID: "m-1")
        list.unblock(list.entries[0])
        XCTAssertFalse(list.isBlocked(name: "Sam", memberID: "m-1", teamCode: "K7QM2P"))
        XCTAssertEqual(list.memberIDsToUnblock, ["m-1"])
        // The server still lists it until the delete lands; that mustn't bring it back.
        list.reconcile(with: [RemoteBlock(memberID: "m-1", teamCode: "K7QM2P")])
        XCTAssertFalse(list.isBlocked(name: "Sam", memberID: "m-1", teamCode: "K7QM2P"))
        list.didUnblockOnServer("m-1")
        XCTAssertTrue(list.memberIDsToUnblock.isEmpty)
    }

    func testListSurvivesEncoding() throws {
        var list = BlockList()
        list.block(name: "Sam", memberID: "m-1", teamCode: "K7QM2P")
        let decoded = try JSONDecoder().decode(BlockList.self, from: JSONEncoder().encode(list))
        XCTAssertEqual(decoded, list)
    }
}
