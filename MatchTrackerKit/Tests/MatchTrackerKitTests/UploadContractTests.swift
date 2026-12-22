import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import MatchTrackerKit

/// How the client sends uploads and reads what the server says back, against a stubbed server.
final class UploadContractTests: XCTestCase {
    private let deviceID = UUID()

    private func makeClient() -> APIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RoutedURLProtocol.self]
        return APIClient(baseURL: URL(string: "https://example.test")!, deviceID: deviceID, deviceSecret: "secret",
                         session: URLSession(configuration: config))
    }

    private func match() -> MatchPayload {
        MatchPayload(uuid: UUID(), recordedAt: Date(timeIntervalSince1970: 1_700_000_000), events: [],
                     fieldUUID: nil, teamCode: nil, stats: MatchStats())
    }

    private func field() -> FieldModel {
        let rectangle = makeOrientedRectangle(center: Coordinate2D(latitude: 40, longitude: -83), lengthMeters: 100, widthMeters: 60,
                                              headingDegrees: 10)
        return FieldModel(id: UUID(), name: "Pitch", createdAt: Date(timeIntervalSince1970: 0),
                          outline: [Coordinate2D(latitude: 40, longitude: -83)], rectangle: rectangle, source: .trained, observationCount: 1)
    }

    private func count(in body: Data?, of key: String) -> Int {
        ((body.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any])?[key] as? [Any])?.count ?? 0
    }

    // MARK: Batches

    func testSessionsGoInRequestsOfAtMost200() async throws {
        RoutedURLProtocol.reset { _, _ in .init(status: 200, body: #"{"added_sessions": [], "untagged_sessions": [], "rejected_sessions": [], "rejected_events": []}"#) }
        try await makeClient().post(matches: (0..<450).map { _ in match() })
        let sent = RoutedURLProtocol.requests
        XCTAssertEqual(sent.map { count(in: $0.body, of: "sessions") }, [200, 200, 50])
        XCTAssertEqual(Set(sent.map { $0.request.url?.absoluteString }), ["https://example.test/devices/\(deviceID.uuidString)/sessions/"],
                       "the route as the server spells it, with its trailing slash")
    }

    func testFieldsGoInRequestsOfAtMost200() async throws {
        RoutedURLProtocol.reset { _, _ in .init(status: 200, body: #"{"added_fields": [], "rejected_fields": []}"#) }
        try await makeClient().post(fields: (0..<201).map { _ in field() })
        XCTAssertEqual(RoutedURLProtocol.requests.map { count(in: $0.body, of: "fields") }, [200, 1])
    }

    func testNothingToSendSendsNothing() async throws {
        RoutedURLProtocol.reset { _, _ in .init(status: 200, body: "{}") }
        try await makeClient().post(matches: [])
        try await makeClient().post(fields: [])
        XCTAssertTrue(RoutedURLProtocol.requests.isEmpty)
    }

    func testRefusedItemsAreCollectedAcrossBatchesAndNeverSentAgain() async throws {
        let first = UUID().uuidString.lowercased()
        let second = UUID().uuidString.lowercased()
        let calls = Counter()
        RoutedURLProtocol.reset { _, _ in
            let call = calls.next()
            return .init(status: 200, body: """
            {"added_sessions": [], "untagged_sessions": ["\(call == 1 ? "a" : "b")"],
             "rejected_sessions": [{"uuid": "\(call == 1 ? first : second)", "reason": "\(call == 1 ? "uuid_taken" : "device_match_limit")"}],
             "rejected_events": [{"id": "e\(call)", "reason": "uuid_taken"}]}
            """)
        }
        let result = try await makeClient().post(matches: (0..<201).map { _ in match() })
        XCTAssertEqual(result.rejectedSessions, [RejectedUpload(id: first, reason: "uuid_taken"), RejectedUpload(id: second, reason: "device_match_limit")])
        XCTAssertEqual(result.rejectedEvents.map(\.id), ["e1", "e2"])
        XCTAssertEqual(result.untaggedSessions, ["a", "b"])
        XCTAssertEqual(RoutedURLProtocol.requests.count, 2, "a refusal is an answer: nothing is retried")
    }

    func testRejectedFieldsAreReported() async throws {
        RoutedURLProtocol.reset { _, _ in
            .init(status: 200, body: #"{"added_fields": [], "rejected_fields": [{"uuid": "x", "reason": "outline_not_fittable"}, {"uuid": "y", "reason": "invalid_uuid"}]}"#)
        }
        let result = try await makeClient().post(fields: [field()])
        XCTAssertEqual(result.rejectedFields.map(\.reason), ["outline_not_fittable", "invalid_uuid"])
    }

    func testAnEmptyAnswerIsStored() async throws {
        for body in ["", "{}"] {
            RoutedURLProtocol.reset { _, _ in .init(status: body.isEmpty ? 204 : 200, body: body) }
            let result = try await makeClient().post(matches: [match()])
            XCTAssertEqual(result, SessionUploadResult())
            let fields = try await makeClient().post(fields: [field()])
            XCTAssertEqual(fields, FieldUploadResult())
        }
    }

    func testAnAnswerThatIsNotAJSONObjectIsNotTakenForStored() async throws {
        for body in ["<html>proxy</html>", "[]", "null", "\"ok\""] {
            RoutedURLProtocol.reset { _, _ in .init(status: 200, body: body) }
            do { _ = try await makeClient().post(matches: [match()]); XCTFail("sessions \(body)") } catch APIError.unreadableAnswer {}
            do { _ = try await makeClient().post(fields: [field()]); XCTFail("fields \(body)") } catch APIError.unreadableAnswer {}
            do { _ = try await makeClient().joinTeam(code: "ABC123"); XCTFail("join \(body)") } catch APIError.unreadableAnswer {}
        }
    }

    func testAnUnreadableAnswerLeavesTheItemQueued() async throws {
        RoutedURLProtocol.reset { _, _ in .init(status: 200, body: "<html>proxy</html>") }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("unreadable-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let queue = UploadQueue(directory: directory, client: makeClient())
        try queue.enqueue(match: match())
        _ = await queue.flush()
        XCTAssertEqual(queue.pending.count, 1, "kept for another try")
    }

    func testAnAnswerWithoutTheNewKeysStillCounts() async throws {
        RoutedURLProtocol.reset { _, _ in .init(status: 200, body: #"{"added_sessions": []}"#) }
        let result = try await makeClient().post(matches: [match()])
        XCTAssertEqual(result, SessionUploadResult())
    }

    // MARK: Too large

    func testARequestOverTheSizeCapIsHalvedUntilItFits() async throws {
        RoutedURLProtocol.reset { _, body in
            self.count(in: body, of: "sessions") > 60 ? .init(status: 413, body: "") : .init(status: 200, body: "{}")
        }
        try await makeClient().post(matches: (0..<200).map { _ in match() })
        let sizes = RoutedURLProtocol.requests.map { count(in: $0.body, of: "sessions") }
        XCTAssertEqual(sizes, [200, 100, 50, 50, 100, 50, 50], "each half is sent in order, and none is sent twice")
        XCTAssertEqual(sizes.filter { $0 <= 60 }.reduce(0, +), 200)
    }

    func testOneSessionOverTheSizeCapIsNeverRetriedByTheClient() async {
        RoutedURLProtocol.reset { _, _ in .init(status: 413, body: "") }
        do {
            try await makeClient().post(matches: [match()])
            XCTFail("expected a refusal")
        } catch {
            guard case APIError.payloadTooLarge = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(RoutedURLProtocol.requests.count, 1)
    }

    // MARK: Live

    func testALivePostMayAnswer200WithEventsItLeftOut() async throws {
        RoutedURLProtocol.reset { _, _ in .init(status: 200, body: #"{"rejected_events": [{"id": "e1", "reason": "uuid_taken"}]}"#) }
        let update = LiveMatchUpdate(sequence: 1, timestamp: Date(), elapsed: 60, distanceMeters: 100, onPitch: true)
        try await makeClient().postLive(update, matchUUID: UUID(), teamCode: "K7QM2P")
        RoutedURLProtocol.reset { _, _ in .init(status: 204, body: "") }
        try await makeClient().postLive(update, matchUUID: UUID(), teamCode: "K7QM2P")
    }

    // MARK: Lists

    func testListsAreReadAPageAtATimeUntilThereIsNoCursor() async throws {
        RoutedURLProtocol.reset { request, _ in
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let cursor = query.first { $0.name == "cursor" }?.value
            XCTAssertEqual(query.first { $0.name == "limit" }?.value, "2")
            switch cursor {
            case nil: return .init(status: 200, body: #"{"sessions": [{"uuid": "a", "recorded_at": "2026-12-01T10:00:00.123456", "track": {"coordinates": [[1, 2]]}}, {"uuid": "b"}], "next_cursor": "c+1="}"#)
            case "c+1=": return .init(status: 200, body: #"{"sessions": [{"uuid": "c"}, {"uuid": "d"}], "next_cursor": "c2"}"#)
            default: return .init(status: 200, body: #"{"sessions": [{"uuid": "e"}], "next_cursor": null}"#)
            }
        }
        let sessions = try await makeClient().uploadedSessions(pageSize: 2)
        XCTAssertEqual(sessions.map(\.uuid), ["a", "b", "c", "d", "e"])
        XCTAssertEqual(sessions[0].coordinates, [[1, 2]])
        XCTAssertEqual(sessions[0].recordedAt?.timeIntervalSince1970 ?? 0, 1_796_119_200.123, accuracy: 0.01,
                       "the legacy lists leave off the Z: still UTC")
        XCTAssertEqual(RoutedURLProtocol.requests.count, 3)
        XCTAssertTrue(RoutedURLProtocol.requests[1].request.url?.absoluteString.contains("cursor=c%2B1%3D") == true, "the cursor is sent back exactly")
    }

    func testAListWithNoCursorKeyIsOnePage() async throws {
        RoutedURLProtocol.reset { _, _ in .init(status: 200, body: #"{"fields": [{"uuid": "a"}]}"#) }
        let fields = try await makeClient().uploadedFields()
        XCTAssertEqual(fields.map(\.uuid), ["a"])
        XCTAssertEqual(RoutedURLProtocol.requests.count, 1)
        XCTAssertTrue(RoutedURLProtocol.requests[0].request.url?.absoluteString.contains("limit=200") == true)
    }

    func testAServerThatRepeatsACursorEndsTheList() async throws {
        RoutedURLProtocol.reset { _, _ in .init(status: 200, body: #"{"sessions": [{"uuid": "a"}], "next_cursor": "same"}"#) }
        let sessions = try await makeClient().uploadedSessions()
        XCTAssertEqual(sessions.count, 2, "the first page, and the one the cursor named; then it stops")
        XCTAssertEqual(RoutedURLProtocol.requests.count, 2)
    }

    // MARK: Erasure and limits

    func testErasureSaysHowManyTeamEventsWentWithIt() async throws {
        RoutedURLProtocol.reset { _, _ in .init(status: 202, body: #"{"deletion_id": "d-1", "deleted_team_events": 7}"#) }
        let deletion = try await makeClient().requestDeletion()
        XCTAssertEqual(deletion, DeviceDeletion(deletionID: "d-1", deletedTeamEvents: 7))
        XCTAssertEqual(RoutedURLProtocol.requests.last?.request.httpMethod, "DELETE")

        RoutedURLProtocol.reset { _, _ in .init(status: 202, body: "") }
        let older = try await makeClient().requestDeletion()
        XCTAssertEqual(older.deletedTeamEvents, 0, "a server that says nothing deleted nothing that anyone can be told of")
    }

    func testARateLimitCarriesTheWaitTheServerAsked() async {
        RoutedURLProtocol.reset { _, _ in .init(status: 429, body: #"{"message": "rate limit exceeded"}"#, headers: ["Retry-After": "90"]) }
        do {
            _ = try await makeClient().entitlements()
            XCTFail("expected a refusal")
        } catch {
            guard case APIError.rateLimited(retryAfter: 90) = error else { return XCTFail("\(error)") }
        }
    }

    func testTheReportLimitKeepsItsReasonAndOtherRateLimitsDoNot() async {
        RoutedURLProtocol.reset { _, _ in .init(status: 429, body: #"{"message": "rate limit exceeded", "reason": "report_limit_reached"}"#, headers: ["Retry-After": "600"]) }
        do {
            try await makeClient().report(.teamName("Red Dragons"), teamCode: "K7QM2P", reason: .spam, note: nil)
            XCTFail("expected a refusal")
        } catch {
            guard case APIError.rejected(429, "report_limit_reached") = error else { return XCTFail("\(error)") }
        }
        RoutedURLProtocol.reset { _, _ in .init(status: 429, body: #"{"message": "rate limit exceeded"}"#) }
        do {
            try await makeClient().block(memberID: "m-1")
            XCTFail("expected a refusal")
        } catch {
            guard case APIError.rateLimited = error else { return XCTFail("\(error)") }
        }
    }
}
