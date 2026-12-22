import XCTest
@testable import MatchTrackerKit

final class TeamSafetyTests: XCTestCase {
    private let deviceID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
    private var client: APIClient {
        APIClient(baseURL: URL(string: "https://example.test")!, deviceID: deviceID, deviceSecret: "s3cret", session: stubbedSession())
    }

    private func stubbedSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RoutedURLProtocol.self]
        return URLSession(configuration: config)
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

    func testRefusalsKeepTheirReasonAndOnlyTheMemberOnesDowngrade() async {
        RoutedURLProtocol.reset { _, _ in .init(status: 404, body: #"{"reason":"member_not_found"}"#) }
        do { try await client.block(memberID: "m-1"); XCTFail() } catch let error as APIError {
            XCTAssertTrue(error.refusesMember)
        } catch { XCTFail("\(error)") }
        // A 404 with no reason (a server without the route) says nothing about the member.
        RoutedURLProtocol.reset { _, _ in .init(status: 404, body: "<html>Not found</html>") }
        do { try await client.block(memberID: "m-1"); XCTFail() } catch let error as APIError {
            XCTAssertFalse(error.refusesMember)
        } catch { XCTFail("\(error)") }
        RoutedURLProtocol.reset { _, _ in .init(status: 400, body: #"{"reason":"cannot_block_self"}"#) }
        do { try await client.block(memberID: "m-1"); XCTFail() } catch let error as APIError {
            XCTAssertTrue(error.refusesMember)
        } catch { XCTFail("\(error)") }
    }

    func testUnblockOnlyTreatsAnExplicitNoSuchBlockAsDone() async throws {
        RoutedURLProtocol.reset { _, _ in .init(status: 404, body: #"{"reason":"block_not_found"}"#) }
        try await client.unblock(memberID: "m-1")
        RoutedURLProtocol.reset { _, _ in .init(status: 404, body: "<html></html>") }
        do { try await client.unblock(memberID: "m-1"); XCTFail("an unreasoned 404 isn't proof the block is gone") } catch {}
    }

    func testARefusedSecretIsReplacedLikeAnyOtherCall() async throws {
        RoutedURLProtocol.reset { request, _ in
            let path = request.url?.path ?? ""
            if path == "/devices/challenge" { return .init(status: 200, body: #"{"challenge":"c","expires_at":"x"}"#) }
            if path.hasSuffix("/secret") { return .init(status: 201, body: #"{"secret":"new"}"#) }
            return request.value(forHTTPHeaderField: "X-Device-Secret") == "new"
                ? .init(status: 201, body: "{}") : .init(status: 403, body: #"{"reason":"device_secret_invalid"}"#)
        }
        let store = MemoryCredentialStore()
        store.secret = "stale"
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RoutedURLProtocol.self]
        let registrar = DeviceRegistrar(baseURL: { URL(string: "https://example.test")! }, attestation: StubAttestation(), store: store,
                                        session: URLSession(configuration: config), now: { Date() }, jitter: { 1 })
        try await registrar.perform { try await $0.block(memberID: "m-1") }
        XCTAssertEqual(store.secret, "new")
    }

    func testMemberIDsAreEncodedAsOnePathSegment() throws {
        for unusable in ["", ".", ".."] {
            XCTAssertThrowsError(try client.unblockRequest(memberID: unusable), unusable)
        }
        let base = "https://example.test/devices/\(deviceID.uuidString)/blocks/"
        XCTAssertEqual(try client.unblockRequest(memberID: "../x").url?.absoluteString, base + "..%2Fx")
        XCTAssertEqual(try client.unblockRequest(memberID: "a/b?c=1#d;e").url?.absoluteString, base + "a%2Fb%3Fc%3D1%23d%3Be")
        XCTAssertEqual(try client.unblockRequest(memberID: "0d9b-4c_e.~").url?.absoluteString, base + "0d9b-4c_e.~")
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

    func testReconcileNeverDropsABlockTheServerLacks() {
        var list = BlockList()
        list.block(name: "Name only", memberID: nil, teamCode: "K7QM2P")
        list.block(name: "Waiting", memberID: "m-new", teamCode: "K7QM2P")
        list.block(name: "Forgotten", memberID: "m-gone", teamCode: "K7QM2P")
        list.didBlockOnServer(memberID: "m-gone")

        let toSend = list.reconcile(with: [RemoteBlock(memberID: "m-other", teamCode: "R0VERS")])

        XCTAssertEqual(Set(toSend), ["m-new", "m-gone"], "what the server lacks is sent again")
        XCTAssertTrue(list.isBlocked(name: "Name only", memberID: nil, teamCode: "K7QM2P"))
        XCTAssertTrue(list.isBlocked(name: "x", memberID: "m-other", teamCode: "R0VERS"))
        XCTAssertTrue(list.isBlocked(name: "Forgotten", memberID: "m-gone", teamCode: "K7QM2P"), "still hidden")
        XCTAssertTrue(list.isBlocked(name: "Waiting", memberID: "m-new", teamCode: "K7QM2P"))
    }

    func testAStaleListDoesNotMarkAFreshBlockAsMissing() {
        var list = BlockList()
        list.block(name: "Sam", memberID: "m-1", teamCode: "K7QM2P")
        list.didBlockOnServer(memberID: "m-1")
        XCTAssertEqual(list.reconcile(with: [], remoteIsCurrent: false), [])
        XCTAssertTrue(list.entries[0].isOnServer)
        XCTAssertEqual(list.reconcile(with: []), ["m-1"])
    }

    func testATeamCodeIsPercentEncodedInEveryPathThatHoldsOne() async throws {
        RoutedURLProtocol.reset { _, _ in .init(status: 404, body: "{}") }
        let code = "AB/C?D"
        let encoded = "AB%2FC%3FD"
        let api = client
        _ = try? await api.teamStats(code: code)
        _ = try? await api.team(code: code)
        _ = try? await api.joinRequests(code: code)
        try? await api.decide(joinRequest: "m-1", teamCode: code, accept: true)
        try? await api.setJoinPolicy(.approval, teamCode: code)
        try? await api.leaveTeam(code: code)
        _ = try? await api.formation(code: code)
        _ = try? await api.liveTeam(code: code)
        _ = try? await api.teamEvents(code: code)
        let urls = RoutedURLProtocol.requests.compactMap { $0.request.url }
        XCTAssertEqual(urls.count, 9, "every call went out")
        for url in urls {
            XCTAssertTrue(url.absoluteString.contains("/teams/\(encoded)"), "\(url)")
            XCTAssertFalse(url.absoluteString.contains("AB/C"), "\(url)")
            XCTAssertNotEqual(url.query?.hasPrefix("D"), true, "\(url)")
        }
    }

    func testANewDeviceIDDropsUnblocksStillWaitingBecauseTheBlocksOnTheServerBelongedToTheOldIDAndSendsNothingUntilEachPersonIsSeenOnATeam() {
        var list = BlockList()
        let first = UUID()
        XCTAssertFalse(list.bindToServer(deviceID: first), "the first id is not a change")
        list.block(name: "Sam", memberID: "m-1", teamCode: "K7QM2P")
        list.block(name: "Priya", memberID: "m-2", teamCode: "K7QM2P")
        list.didBlockOnServer(memberID: "m-1")
        list.didBlockOnServer(memberID: "m-2")
        list.unblock(list.entries[1])
        XCTAssertFalse(list.bindToServer(deviceID: first))
        XCTAssertTrue(list.entries[0].isOnServer)

        XCTAssertTrue(list.bindToServer(deviceID: UUID()))
        XCTAssertFalse(list.entries[0].isOnServer)
        XCTAssertTrue(list.isBlocked(name: "Sam", memberID: "m-1", teamCode: "K7QM2P"), "still hides them")
        XCTAssertEqual(list.memberIDsToUnblock, [], "nothing for the old id")
        XCTAssertEqual(list.reconcile(with: []), [], "nothing goes out between the new id and the sighting")
        XCTAssertEqual(list.membersToTryAgain(seen: ["m-9"]), [])
        XCTAssertEqual(list.membersToTryAgain(seen: ["m-1", "m-9"]), ["m-1"], "once their id is among a team's members")
        XCTAssertEqual(list.membersToTryAgain(seen: ["m-1"]), [], "once only")
    }

    func testPeopleWithIDsAreNotBlockedTogetherForSharingAName() {
        var list = BlockList()
        list.block(name: "Sam", memberID: "m-1", teamCode: "K7QM2P")
        XCTAssertTrue(list.isBlocked(name: "Sam", memberID: "m-1", teamCode: "K7QM2P"))
        XCTAssertFalse(list.isBlocked(name: "Sam", memberID: "m-2", teamCode: "K7QM2P"))
        // A second Sam gets a block of their own.
        list.block(name: "Sam", memberID: "m-2", teamCode: "K7QM2P")
        XCTAssertEqual(list.entries.count, 2)
    }

    func testNoNameIsNeverBlockedByName() {
        var list = BlockList()
        list.block(name: "No name", memberID: nil, teamCode: "K7QM2P")
        XCTAssertFalse(list.isBlocked(name: "No name", memberID: nil, teamCode: "K7QM2P"))
        list.block(name: "No name", memberID: "m-1", teamCode: "K7QM2P")
        XCTAssertTrue(list.isBlocked(name: "No name", memberID: "m-1", teamCode: "K7QM2P"))
        XCTAssertFalse(list.isBlocked(name: "No name", memberID: "m-2", teamCode: "K7QM2P"))
        XCTAssertFalse(list.isBlocked(name: "No name", memberID: nil, teamCode: "K7QM2P"))
    }

    func testAListSavedBeforeAFieldWasAddedStillDecodes() throws {
        // Only what an earlier build wrote: no serverDeviceID, no memberIDsToUnblock, no isOnServer.
        let saved = Data(#"{"entries":[{"memberID":"m-1","teamCode":"K7QM2P","name":"Sam"},{"teamCode":"K7QM2P","name":"Maya","isOnServer":true}]}"#.utf8)
        let list = try JSONDecoder().decode(BlockList.self, from: saved)
        XCTAssertEqual(list.entries.count, 2)
        XCTAssertFalse(list.entries[0].isOnServer)
        XCTAssertTrue(list.isBlocked(name: "Maya", memberID: nil, teamCode: "K7QM2P"))
        XCTAssertTrue(list.memberIDsToUnblock.isEmpty)
        // And fields it doesn't know are ignored.
        let newer = Data(#"{"entries":[{"memberID":"m-1","teamCode":"K7QM2P","somethingNew":3}],"somethingNew":[1]}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(BlockList.self, from: newer).entries.count, 1)
        XCTAssertEqual(try JSONDecoder().decode(BlockList.self, from: Data("{}".utf8)).entries.count, 0)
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
