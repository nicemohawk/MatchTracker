import XCTest
@testable import MatchTrackerKit

/// Every request the client can make says who it is with the device's id and secret, and none carries
/// an `Authorization` header. The two registration calls are made before there is a secret.
final class EveryRequestCarriesTheDeviceCredentialsTests: XCTestCase {
    private let deviceID = UUID()
    private let secret = "device-secret-value"

    private func makeClient(secret: String?) -> APIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RoutedURLProtocol.self]
        return APIClient(baseURL: URL(string: "https://example.test")!, deviceID: deviceID, deviceSecret: secret,
                         session: URLSession(configuration: config))
    }

    private var match: MatchPayload {
        MatchPayload(uuid: UUID(), recordedAt: Date(timeIntervalSince1970: 1_700_000_000), events: [], fieldUUID: nil, teamCode: nil, stats: MatchStats())
    }

    private var field: FieldModel {
        let rectangle = makeOrientedRectangle(center: Coordinate2D(latitude: 40, longitude: -83), lengthMeters: 100, widthMeters: 60, headingDegrees: 10)
        return FieldModel(id: UUID(), name: "Pitch", createdAt: Date(timeIntervalSince1970: 0),
                          outline: [Coordinate2D(latitude: 40, longitude: -83)], rectangle: rectangle, source: .trained, observationCount: 1)
    }

    /// Each public request method of `APIClient`, by name, with a call that makes it.
    private func calls(_ client: APIClient) -> [(name: String, isRegistration: Bool, call: () async throws -> Void)] {
        let matchID = UUID()
        let proof = DeviceAttestationProof(keyID: "k", attestation: Data([1]), challenge: "c")
        let update = LiveMatchUpdate(sequence: 1, timestamp: Date(timeIntervalSince1970: 0), elapsed: 1, distanceMeters: 1, onPitch: true)
        return [
            ("post", false, { _ = try await client.post(matches: [self.match]); _ = try await client.post(fields: [self.field]) }),
            ("uploadedSessions", false, { _ = try await client.uploadedSessions() }),
            ("uploadedFields", false, { _ = try await client.uploadedFields() }),
            ("teamStats", false, { _ = try await client.teamStats(code: "ABC123") }),
            ("joinTeam", false, { _ = try await client.joinTeam(code: "ABC123") }),
            ("deviceTeams", false, { _ = try await client.deviceTeams() }),
            ("team", false, { _ = try await client.team(code: "ABC123") }),
            ("joinRequests", false, { _ = try await client.joinRequests(code: "ABC123") }),
            ("decide", false, { try await client.decide(joinRequest: "m1", teamCode: "ABC123", accept: true) }),
            ("setJoinPolicy", false, { try await client.setJoinPolicy(.approval, teamCode: "ABC123") }),
            ("makeCaptain", false, { try await client.makeCaptain(memberID: "m1", teamCode: "ABC123") }),
            ("objectToCaptainRecovery", false, { try await client.objectToCaptainRecovery(memberID: "m1", teamCode: "ABC123") }),
            ("createTeam", false, { _ = try await client.createTeam(name: "FC", idempotencyKey: UUID()) }),
            ("deviceChallenge", true, { _ = try await client.deviceChallenge() }),
            ("issueDeviceSecret", true, { _ = try await client.issueDeviceSecret(proof: proof) }),
            ("leaveTeam", false, { try await client.leaveTeam(code: "ABC123") }),
            ("postReceipt", false, { _ = try await client.postReceipt(jws: "a.b.c") }),
            ("entitlements", false, { _ = try await client.entitlements() }),
            ("attachTeamSubscription", false, { _ = try await client.attachTeamSubscription(originalTransactionID: "1", teamCode: "ABC123") }),
            ("detachTeamSubscription", false, { try await client.detachTeamSubscription(originalTransactionID: "1") }),
            ("comments", false, { _ = try await client.comments(match: matchID) }),
            ("postComment", false, { try await client.postComment(MatchComment(matchUUID: matchID, author: "a", body: "b"), match: matchID) }),
            ("formation", false, { _ = try await client.formation(code: "ABC123") }),
            ("benchmark", false, { _ = try await client.benchmark(cohort: .everyone) }),
            ("liveTeam", false, { _ = try await client.liveTeam(code: "ABC123") }),
            ("teamEvents", false, { _ = try await client.teamEvents(code: "ABC123") }),
            ("annotateEvent", false, { try await client.annotateEvent(id: UUID(), matchUUID: matchID, label: "x") }),
            ("postLive", false, { try await client.postLive(update, matchUUID: matchID, teamCode: "ABC123") }),
            ("postConsent", false, { try await client.postConsent(guardianName: "g") }),
            ("exportData", false, { _ = try await client.exportData() }),
            ("requestDeletion", false, { _ = try await client.requestDeletion() }),
            ("report", false, { try await client.report(.teamName("FC"), teamCode: "ABC123", reason: .spam, note: nil) }),
            ("confirmCaptain", false, { _ = try await client.confirmCaptain(memberID: "m1", teamCode: "ABC123") }),
            ("block", false, { try await client.block(memberID: "m1") }),
            ("unblock", false, { try await client.unblock(memberID: "m1") }),
            ("blocks", false, { _ = try await client.blocks() }),
        ]
    }

    func testEveryRequestCarriesTheDeviceCredentialsAndNoAuthorizationHeader() async {
        for isRegistration in [false, true] {
            // The registrar makes the registration calls with no secret yet.
            let client = makeClient(secret: isRegistration ? nil : secret)
            for entry in calls(client) where entry.isRegistration == isRegistration {
                RoutedURLProtocol.reset { _, _ in .init(status: 200, body: "{}") }
                // What the stub answers doesn't matter here; only what was sent.
                _ = try? await entry.call()
                let sent = RoutedURLProtocol.requests.map(\.request)
                XCTAssertFalse(sent.isEmpty, "\(entry.name) made no request")
                for request in sent {
                    let label = "\(entry.name) \(request.httpMethod ?? "") \(request.url?.path ?? "")"
                    XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"), label)
                    XCTAssertEqual(request.value(forHTTPHeaderField: "X-Device-ID"), deviceID.uuidString, label)
                    if isRegistration {
                        XCTAssertNil(request.value(forHTTPHeaderField: "X-Device-Secret"), label)
                    } else {
                        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Device-Secret"), secret, label)
                    }
                }
            }
        }
    }

    /// A request method added to `APIClient`, in any Kit file, without being listed above fails here.
    func testEveryPublicRequestMethodIsListed() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/MatchTrackerKit")
        var declared = Set<String>()
        var filesThatBuildRequests = Set<String>()
        for file in try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil) where file.pathExtension == "swift" {
            let source = try String(contentsOf: file, encoding: .utf8)
            if source.contains("URLRequest(") { filesThatBuildRequests.insert(file.lastPathComponent) }
            // The struct itself, and every extension of it that declares methods.
            var searchStart = source.startIndex
            while let start = source.range(of: "\n(public struct APIClient|extension APIClient)[^\n]*\\{\n", options: .regularExpression, range: searchStart..<source.endIndex) {
                let end = source.range(of: "\n}\n", range: start.upperBound..<source.endIndex)?.lowerBound ?? source.endIndex
                for line in source[start.upperBound..<end].split(separator: "\n") where line.hasPrefix("    public func ") {
                    if let name = line.dropFirst("    public func ".count).split(separator: "(").first { declared.insert(String(name)) }
                }
                searchStart = end
            }
        }
        // `perform` only hands the client to the registrar's closure; it makes no request itself.
        declared.remove("perform<T>")
        XCTAssertFalse(declared.isEmpty)
        // Every file that builds a request is one this check reads: a new one has to be added here.
        XCTAssertEqual(filesThatBuildRequests, ["Backend.swift", "TeamSafety.swift"], "read any new file that builds requests")
        let listed = Set(calls(makeClient(secret: secret)).map(\.name))
        XCTAssertEqual(declared, listed, "list every public request method of APIClient in `calls`: missing \(declared.subtracting(listed)), unknown \(listed.subtracting(declared))")
    }
}
