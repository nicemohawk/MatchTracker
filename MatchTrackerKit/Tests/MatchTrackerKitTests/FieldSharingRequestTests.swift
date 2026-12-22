import XCTest
@testable import MatchTrackerKit

/// What leaves the phone, request by request, with field sharing off and on.
final class FieldSharingRequestTests: XCTestCase {
    private let center = Coordinate2D(latitude: 40.123456, longitude: -83.654321)
    private lazy var rectangle = makeOrientedRectangle(center: center, lengthMeters: 100, widthMeters: 60, headingDegrees: 30)
    private lazy var walkedField = FieldModel(id: UUID(), name: "Home pitch", createdAt: Date(timeIntervalSince1970: 0),
                                              outline: rectangle.corners + [rectangle.corners[0]], rectangle: rectangle,
                                              source: .trained, observationCount: 1, sportID: "soccer")

    private func point(along: Double, across: Double) -> Coordinate2D {
        let radians = 30.0 * .pi / 180
        return ENUFrame(reference: center).unproject(CGPoint(
            x: along * sin(radians) + across * cos(radians), y: along * cos(radians) - across * sin(radians)))
    }

    private func trackPoint(_ coordinate: Coordinate2D, second: Double) -> TrackPoint {
        TrackPoint(coordinate: coordinate, timestamp: Date(timeIntervalSince1970: second), speedMetersPerSecond: 3,
                   courseDegrees: 0, horizontalAccuracy: 5)
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Bool
        init(_ value: Bool) { stored = value }
        var value: Bool { lock.withLock { stored } }
    }

    /// Every pair of numbers `[a, b]` anywhere in a JSON body.
    private func pairs(in value: Any) -> [[Double]] {
        if let numbers = value as? [Double], numbers.count == 2 { return [numbers] }
        if let array = value as? [Any] { return array.flatMap { pairs(in: $0) } }
        if let object = value as? [String: Any] { return object.values.flatMap { pairs(in: $0) } }
        return []
    }

    private func contains(_ pair: [Double], in all: [[Double]]) -> Bool {
        all.contains { abs($0[0] - pair[0]) < 1e-7 && abs($0[1] - pair[1]) < 1e-7 }
    }

    /// Registers a device, queues a match and a field, flushes, and sends a live update, all with sharing on or off.
    private func everythingTheAppSends(sharing: Bool) async throws -> [(path: String, body: [String: Any])] {
        let store = MemoryCredentialStore()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RoutedURLProtocol.self]
        RoutedURLProtocol.reset { request, _ in
            switch (request.httpMethod ?? "", request.url?.path ?? "") {
            case ("GET", "/devices/challenge"): return .init(status: 200, body: #"{"challenge":"Chal-lenge_1","expires_at":"x"}"#)
            case ("POST", let path) where path.hasSuffix("/secret"): return .init(status: 201, body: #"{"secret":"s3cret"}"#)
            case ("POST", let path) where path.hasSuffix("/fields/"): return .init(status: 200, body: #"{"added_fields": [], "rejected_fields": []}"#)
            case ("POST", let path) where path.hasSuffix("/sessions/"):
                return .init(status: 200, body: #"{"added_sessions": [], "untagged_sessions": [], "rejected_sessions": [], "rejected_events": []}"#)
            default: return .init(status: 204, body: "")
            }
        }
        let registrar = DeviceRegistrar(baseURL: { URL(string: "https://example.test")! }, attestation: StubAttestation(), store: store,
                                        allowsUnattested: false, isPermitted: { _ in true }, deviceIDChanged: {},
                                        session: URLSession(configuration: config), now: { Date(timeIntervalSince1970: 1_000_000) }, jitter: { 1 })
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sharing-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let flag = Flag(sharing)
        let queue = UploadQueue(directory: directory, client: registrar, isAllowed: { kind in kind != .fields || flag.value })

        // A match played on the pitch, with a walk from far away before it.
        let onPitch = [point(along: 0, across: 0), point(along: 20, across: 10), point(along: -20, across: -10)]
        let farAway = [point(along: 3_000, across: 2_000), point(along: 2_000, across: 1_500)]
        let track = (farAway + onPitch).enumerated().map { trackPoint($1, second: Double($0)) }
        try queue.enqueue(match: MatchPayload(uuid: UUID(), recordedAt: Date(timeIntervalSince1970: 0), events: [],
                                              fieldUUID: walkedField.id, teamCode: "ABC123", stats: MatchStats(totalDistanceMeters: 1)))
        try queue.enqueue(fields: [walkedField])
        await queue.flush()

        let update = LiveMatchUpdate(sequence: 1, timestamp: Date(timeIntervalSince1970: 0), elapsed: 10, heartRate: 150,
                                     distanceMeters: 5, currentSpeed: 3, onPitch: true,
                                     latestPoints: (farAway + onPitch).map { trackPoint($0, second: 0) })
        try await registrar.perform { try await $0.postLive(update, matchUUID: UUID(), teamCode: "ABC123") }

        return RoutedURLProtocol.requests.map { ($0.request.url?.absoluteString ?? "", ($0.body.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]) }
    }

    func testWithSharingOffNoRequestCarriesAFieldOutlineOrAnOffPitchPoint() async throws {
        let sent = try await everythingTheAppSends(sharing: false)
        XCTAssertTrue(sent.contains { $0.path.hasSuffix("/devices/challenge") }, "registration happened")
        XCTAssertTrue(sent.contains { $0.path.hasSuffix("/sessions/") }, "the match went")
        XCTAssertTrue(sent.contains { $0.path.hasSuffix("/live") }, "the live update went")
        XCTAssertFalse(sent.contains { $0.path.hasSuffix("/fields/") }, "no request to the fields route")

        let outline = walkedField.outline.map { [$0.latitude, $0.longitude] }
        let farAway = [point(along: 3_000, across: 2_000), point(along: 2_000, across: 1_500)].map { [$0.latitude, $0.longitude] }
        for request in sent {
            let found = pairs(in: request.body)
            XCTAssertFalse(found.contains { contains($0, in: outline) }, "\(request.path) carries a field corner")
            XCTAssertFalse(found.contains { contains($0, in: farAway) }, "\(request.path) carries a point away from the pitch")
        }
    }

    func testWithSharingOnOnlyTheFieldsRequestCarriesTheOutline() async throws {
        let sent = try await everythingTheAppSends(sharing: true)
        let outline = rectangle.corners.map { [$0.latitude, $0.longitude] }
        let farAway = [point(along: 3_000, across: 2_000), point(along: 2_000, across: 1_500)].map { [$0.latitude, $0.longitude] }
        let withOutline = sent.filter { request in pairs(in: request.body).contains { contains($0, in: outline) } }
        XCTAssertEqual(withOutline.map(\.path).count, 1)
        XCTAssertTrue(withOutline[0].path.hasSuffix("/fields/"), "only the fields request: \(withOutline.map(\.path))")
        XCTAssertEqual(sent.filter { $0.path.hasSuffix("/fields/") }.count, 1)
        for request in sent {
            XCTAssertFalse(pairs(in: request.body).contains { contains($0, in: farAway) }, "\(request.path) carries a point away from the pitch")
        }
    }

    // MARK: The fields request itself

    private func sentField(_ field: FieldModel) async throws -> [String: Any]? {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RoutedURLProtocol.self]
        RoutedURLProtocol.reset { _, _ in .init(status: 200, body: #"{"added_fields": [], "rejected_fields": []}"#) }
        let client = APIClient(baseURL: URL(string: "https://example.test")!, deviceID: UUID(), deviceSecret: "secret",
                               session: URLSession(configuration: config))
        try await client.post(fields: [field])
        let body = RoutedURLProtocol.requests.first?.body.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        return (body?["fields"] as? [[String: Any]])?.first
    }

    func testAWalkedFieldGoesAsFourCornersWithNoDetectedKey() async throws {
        let first = try await sentField(walkedField)
        let sent = try XCTUnwrap(first)
        XCTAssertEqual(Set(sent.keys), ["track", "recorded_at", "uuid", "sport_id"])
        XCTAssertEqual((sent["track"] as? [String: Any])?["coordinates"] as? [[Double]],
                       walkedField.rectangle.corners.map { [$0.latitude, $0.longitude] })
        XCTAssertEqual(sent["sport_id"] as? String, "soccer")
    }

    func testAFieldTheAppFoundIsSentAsDetectedTrue() async throws {
        for source in [FieldSource.inferred, .satellite] {
            var field = walkedField
            field.source = source
            let first = try await sentField(field)
            let sent = try XCTUnwrap(first)
            XCTAssertEqual(sent["detected"] as? Bool, true, "\(source)")
            XCTAssertEqual(Set(sent.keys), ["track", "recorded_at", "uuid", "sport_id", "detected"], "\(source)")
        }
    }

    func testNoDetectedKeyIsEverFalseOrNull() async throws {
        for source in [FieldSource.trained, .inferred, .satellite] {
            var field = walkedField
            field.source = source
            let first = try await sentField(field)
            let sent = try XCTUnwrap(first)
            if let detected = sent["detected"] { XCTAssertEqual(detected as? Bool, true) }
            XCTAssertFalse(sent.values.contains { $0 is NSNull }, "no nulls")
        }
    }

    func testAFieldFromTheCommunityOrWithoutFourCornersIsNotSent() async throws {
        var community = walkedField
        community.source = .community
        var cornerless = walkedField
        cornerless.rectangle = OrientedRectangle(center: center, lengthMeters: 1, widthMeters: 1, headingDegrees: 0, corners: [])
        let none = try await sentField(community)
        XCTAssertNil(none)
        let alsoNone = try await sentField(cornerless)
        XCTAssertNil(alsoNone)
        XCTAssertTrue(RoutedURLProtocol.requests.isEmpty, "nothing to send, so no request")
    }
}
