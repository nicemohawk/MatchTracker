import XCTest
@testable import MatchTrackerKit

/// What goes out in request bodies: the match route is never among it.
final class RouteNotSentTests: XCTestCase {
    private let deviceID = UUID(uuidString: "00000000-0000-0000-0000-0000000000DE")!
    private let routeLatitude = 40.1234
    private let routeLongitude = -83.5678

    private func stubbedClient() -> APIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return APIClient(baseURL: URL(string: "https://example.test")!, deviceID: deviceID, deviceSecret: "secret",
                         session: URLSession(configuration: config))
    }

    private func makeDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("routenotsent-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private var route: [TrackPoint] {
        (0..<20).map { index in
            TrackPoint(coordinate: Coordinate2D(latitude: routeLatitude + Double(index) * 0.0001, longitude: routeLongitude),
                       timestamp: Date(timeIntervalSince1970: Double(index)), speedMetersPerSecond: 3, courseDegrees: 0, horizontalAccuracy: 5)
        }
    }

    /// Every place in `value`, at any depth, that could carry a position: a key that names one with
    /// something in it, or a pair of numbers near the route.
    private func positions(in value: Any, path: String = "") -> [String] {
        switch value {
        case let object as [String: Any]:
            return object.flatMap { key, inner -> [String] in
                var found = positions(in: inner, path: "\(path).\(key)")
                if ["latitude", "longitude", "lat", "lon", "lng"].contains(key.lowercased()) { found.append("\(path).\(key)") }
                if key == "coordinates", let list = inner as? [Any], !list.isEmpty { found.append("\(path).\(key)") }
                return found
            }
        case let list as [Any]:
            let numbers = list.compactMap { ($0 as? NSNumber)?.doubleValue }
            if numbers.count == 2, abs(numbers[0] - routeLatitude) < 0.5, abs(numbers[1] - routeLongitude) < 0.5 { return [path] }
            return list.enumerated().flatMap { positions(in: $1, path: "\(path)[\($0)]") }
        default:
            return []
        }
    }

    private func bodies() throws -> [(path: String, body: Any)] {
        try StubURLProtocol.recorder.requests.compactMap { recorded in
            guard let data = recorded.body else { return nil }
            return (recorded.request.url?.path ?? "", try JSONSerialization.jsonObject(with: data))
        }
    }

    private func stats(withMean: Bool) -> MatchStats {
        MatchStats(totalDistanceMeters: 5000, timeOnPitch: 3000, sprintCount: 3,
                   meanX: withMean ? 0.4 : nil, meanY: withMean ? 0.6 : nil)
    }

    func testNoRequestBodyCarriesAPositionExceptTheFieldOutlineWithSharingOn() async throws {
        StubURLProtocol.reset(statusCode: 204)
        let client = stubbedClient()
        let directory = try makeDirectory()

        // A match, a match queued by an earlier build with a full route, and a live update with route points.
        let id = UUID()
        let routeJSON = route.map { "[\($0.coordinate.latitude),\($0.coordinate.longitude)]" }.joined(separator: ",")
        let old = """
        {"track":{"coordinates":[\(routeJSON)]},"recorded_at":"2026-01-01T10:00:00Z","uuid":"\(id.uuidString)",
         "events":[],"team_code":"ABC123","stats":{"total_distance_m":5,"time_on_pitch_s":6,"sprint_count":1,"mean_x":0.5,"mean_y":0.5}}
        """
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let uploads = directory.appendingPathComponent("uploads", isDirectory: true)
        try FileManager.default.createDirectory(at: uploads, withIntermediateDirectories: true)
        try encoder.encode(PendingUpload(id: id, kind: .match, payloadJSON: Data(old.utf8)))
            .write(to: uploads.appendingPathComponent("\(id.uuidString).json"))

        var sharingFields = false
        let queue = UploadQueue(directory: directory, client: client, isAllowed: { kind in kind != .fields || sharingFields })
        try queue.enqueue(match: MatchPayload(uuid: UUID(), recordedAt: Date(timeIntervalSince1970: 0), events: [], fieldUUID: nil,
                                              teamCode: "ABC123", stats: stats(withMean: true)))
        let corner = Coordinate2D(latitude: routeLatitude, longitude: routeLongitude)
        let field = FieldModel(id: UUID(), name: "Home", createdAt: Date(timeIntervalSince1970: 0), outline: [corner],
                               rectangle: OrientedRectangle(center: corner, lengthMeters: 100, widthMeters: 60, headingDegrees: 0,
                                                  corners: [corner, corner, corner, corner]),
                               source: .trained, observationCount: 1)
        try queue.enqueue(fields: [field])

        // Sharing off: the match goes, the outline doesn't.
        _ = await queue.flush()
        try queue.enqueue(fields: [field])
        try await client.postLive(LiveMatchUpdate(sequence: 1, timestamp: Date(timeIntervalSince1970: 1), elapsed: 60, heartRate: 150,
                                                  distanceMeters: 100, onPitch: true, latestPoints: route),
                                  matchUUID: UUID(), teamCode: "ABC123")
        XCTAssertFalse(try bodies().contains { $0.path.hasSuffix("/fields") }, "sharing off sends no outline")
        for (path, body) in try bodies() { XCTAssertEqual(positions(in: body), [], path) }

        // Sharing on: only the field outline carries a position.
        sharingFields = true
        try queue.enqueue(fields: [field])
        _ = await queue.flush()
        let fieldBodies = try bodies().filter { $0.path.hasSuffix("/fields") }
        XCTAssertEqual(fieldBodies.count, 1)
        XCTAssertFalse(positions(in: try XCTUnwrap(fieldBodies.first).body).isEmpty)
        for (path, body) in try bodies() where !path.hasSuffix("/fields") { XCTAssertEqual(positions(in: body), [], path) }
        XCTAssertGreaterThanOrEqual(try bodies().filter { $0.path.hasSuffix("/sessions") }.count, 2)
    }

    func testTheAveragePositionIsOnlySentForARecognisedPitchAndStaysWithinThePitch() throws {
        let report = WorkrateReport(totalDistanceMeters: 5000, sprintCount: 3, timeOnPitch: 3000)
        let real = PositionEstimate(role: .midfielder, side: .left, confidence: 0.8, meanPoint: CGPoint(x: 0.4, y: 0.6),
                                    periodMeanPoints: [CGPoint(x: 0.4, y: 0.6)])
        let placeholder = PositionEstimate(role: .midfielder, side: .center, confidence: 0, meanPoint: CGPoint(x: 0.5, y: 0.5), periodMeanPoints: [])

        let recognised = MatchStats(report: report, position: real, fieldSource: .inferred)
        XCTAssertEqual(recognised.meanX, 0.4)
        XCTAssertEqual(recognised.meanY, 0.6)
        let meanX = try XCTUnwrap(recognised.meanX), meanY = try XCTUnwrap(recognised.meanY)
        XCTAssertTrue((0...1).contains(meanX) && (0...1).contains(meanY))

        let recognisedPitchWithNoTimeOnIt = MatchStats(report: report, position: placeholder, fieldSource: .trained)
        XCTAssertNil(recognisedPitchWithNoTimeOnIt.meanX)
        XCTAssertNil(recognisedPitchWithNoTimeOnIt.meanY)

        // Someone who covered the whole pitch has a real average, though the role is a guess.
        let everywhere = PositionEstimate(role: .midfielder, side: .center, confidence: 0, meanPoint: CGPoint(x: 0.48, y: 0.51),
                                          periodMeanPoints: [CGPoint(x: 0.48, y: 0.51)])
        XCTAssertEqual(MatchStats(report: report, position: everywhere, fieldSource: .trained).meanX, 0.48)

        let noGPS = MatchStats(report: report, position: placeholder, fieldSource: nil)
        let indoors = MatchStats(report: report, position: nil, fieldSource: nil)
        let fallbackRectangle = MatchStats(report: report, position: real, fieldSource: nil)
        for omitted in [noGPS, indoors, fallbackRectangle] {
            XCTAssertNil(omitted.meanX)
            XCTAssertNil(omitted.meanY)
        }
        let outside = MatchStats(report: report, position: PositionEstimate(role: .midfielder, side: .left, confidence: 1,
                                                                            meanPoint: CGPoint(x: 1.7, y: -0.2),
                                                                            periodMeanPoints: [CGPoint(x: 1.7, y: -0.2)]),
                                 fieldSource: .trained)
        XCTAssertNil(outside.meanX)
    }

    func testAPayloadHasNoWayToCarryARoute() throws {
        let payload = MatchPayload(uuid: UUID(), recordedAt: Date(timeIntervalSince1970: 0), events: [], fieldUUID: nil, teamCode: nil, stats: MatchStats())
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(payload)) as? [String: Any]
        XCTAssertEqual(((json?["track"] as? [String: Any])?["coordinates"] as? [Any])?.count, 0)
    }
}
