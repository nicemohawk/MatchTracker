import XCTest
@testable import MatchTrackerKit

final class UploadTrackClippingTests: XCTestCase {
    private let center = Coordinate2D(latitude: 40.0, longitude: -83.0)
    /// 100 m long, 60 m wide, long axis pointing 30° east of north.
    private lazy var pitch = makeOrientedRectangle(center: center, lengthMeters: 100, widthMeters: 60, headingDegrees: 30)

    /// A point `along` meters down the pitch's long axis and `across` meters across it, from the center.
    private func point(along: Double, across: Double, at second: Double = 0) -> TrackPoint {
        let radians = 30.0 * .pi / 180
        let east = along * sin(radians) + across * cos(radians)
        let north = along * cos(radians) - across * sin(radians)
        let coordinate = ENUFrame(reference: center).unproject(CGPoint(x: east, y: north))
        return TrackPoint(coordinate: coordinate, timestamp: Date(timeIntervalSince1970: second),
                          speedMetersPerSecond: 2, courseDegrees: 0, horizontalAccuracy: 5)
    }

    func testKeepsPointsOnTheRotatedPitchAndDropsThoseBeyondTheMargin() {
        let onPitch = point(along: 40, across: -20)
        let aroundCorner = point(along: 60, across: 40)      // inside the margin on both axes
        let farEnd = point(along: 80, across: 0)             // 30 m past the end line
        let farSide = point(along: 0, across: 60)            // 30 m past the touchline
        let result = UploadTrackClipping.coordinates(of: [onPitch, farEnd, aroundCorner, farSide], within: pitch, fieldSource: .trained)
        XCTAssertEqual(result, [
            [onPitch.coordinate.latitude, onPitch.coordinate.longitude],
            [aroundCorner.coordinate.latitude, aroundCorner.coordinate.longitude]
        ])
    }

    func testPointsBeforeAndAfterTheMatchThatAreAwayFromThePitchAreDropped() {
        let walkFromTheCarPark = [point(along: 400, across: 150, at: -600), point(along: 120, across: 60, at: -60)]
        let played = [point(along: -30, across: 0, at: 0), point(along: 30, across: 10, at: 60)]
        let walkHome = [point(along: 90, across: -90, at: 4_000), point(along: 600, across: 0, at: 4_300)]
        let result = UploadTrackClipping.coordinates(of: walkFromTheCarPark + played + walkHome, within: pitch, fieldSource: .trained)
        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result.first, [played[0].coordinate.latitude, played[0].coordinate.longitude])
    }

    func testMarginEdge() {
        let justInside = point(along: 50 + UploadTrackClipping.marginMeters - 0.5, across: 0)
        let justOutside = point(along: 50 + UploadTrackClipping.marginMeters + 0.5, across: 0)
        XCTAssertEqual(UploadTrackClipping.coordinates(of: [justInside], within: pitch, fieldSource: .trained).count, 1)
        XCTAssertTrue(UploadTrackClipping.coordinates(of: [justOutside], within: pitch, fieldSource: .trained).isEmpty)
        // A wider margin lets the same point through.
        XCTAssertEqual(UploadTrackClipping.coordinates(of: [justOutside], within: pitch, fieldSource: .trained, marginMeters: 30).count, 1)
    }

    func testNoPitchUploadsNoTrack() {
        let track = [point(along: 0, across: 0), point(along: 10, across: 5)]
        XCTAssertTrue(UploadTrackClipping.coordinates(of: track, within: nil, fieldSource: .trained).isEmpty)
    }

    func testAPlaceholderPitchWithoutCornersCountsAsNoPitch() {
        let placeholder = OrientedRectangle(center: center, lengthMeters: 40, widthMeters: 20, headingDegrees: 0, corners: [])
        XCTAssertTrue(UploadTrackClipping.coordinates(of: [point(along: 0, across: 0)], within: placeholder, fieldSource: .trained).isEmpty)
    }

    func testEmptyTrackGivesEmptyCoordinates() {
        XCTAssertTrue(UploadTrackClipping.coordinates(of: [], within: pitch, fieldSource: .trained).isEmpty)
    }

    // MARK: Only a known pitch

    func testAPitchTheAppFittedToWhereTheWearerRanIsNotAKnownField() throws {
        // Laps round a block (a 150 m square), recorded as a match, with no saved field.
        let start = Date(timeIntervalSince1970: 1_790_000_000)
        let frame = ENUFrame(reference: center)
        let corners = [CGPoint(x: 0, y: 0), CGPoint(x: 150, y: 0), CGPoint(x: 150, y: 150), CGPoint(x: 0, y: 150)]
        let run = (0..<1200).map { second -> TrackPoint in
            let around = (Double(second) * 3).truncatingRemainder(dividingBy: 600)
            let side = Int(around / 150), along = around.truncatingRemainder(dividingBy: 150)
            let from = corners[side], to = corners[(side + 1) % 4]
            let fraction = CGFloat(along / 150)
            return TrackPoint(coordinate: frame.unproject(CGPoint(x: from.x + (to.x - from.x) * fraction, y: from.y + (to.y - from.y) * fraction)),
                              timestamp: start.addingTimeInterval(Double(second)),
                              speedMetersPerSecond: 3, courseDegrees: -1, horizontalAccuracy: 5)
        }
        let analytics = try XCTUnwrap(MatchAnalyzer.analyze(MatchAnalysisInput(
            interval: DateInterval(start: start, duration: 1200), format: .match, events: [],
            reportedPositions: nil, flipsAttack: nil, track: run, heartRate: [],
            healthDistanceMeters: nil, savedField: nil)))
        XCTAssertNil(analytics.fieldSource, "this is the rectangle fitted to the movement")
        XCTAssertEqual(analytics.rectangle.corners.count, 4, "it does have corners, so only the source says it isn't a pitch")

        XCTAssertTrue(UploadTrackClipping.coordinates(of: run, within: analytics.rectangle, fieldSource: analytics.fieldSource).isEmpty)
    }

    func testEveryRealSourceOfAFieldCounts() {
        let track = [point(along: 0, across: 0)]
        for source in [FieldSource.trained, .inferred, .satellite, .community] {
            XCTAssertEqual(UploadTrackClipping.coordinates(of: track, within: pitch, fieldSource: source).count, 1, "\(source)")
        }
        XCTAssertTrue(UploadTrackClipping.coordinates(of: track, within: pitch, fieldSource: nil).isEmpty)
    }

    func testAPitchThatIsNotFiniteOrImplausiblyLargeUploadsNoTrack() {
        let track = [point(along: 0, across: 0), point(along: 400, across: 0)]
        func clipped(length: Double = 100, width: Double = 60, heading: Double = 30, sport: SportProfile = .soccer) -> Int {
            let corners = pitch.corners
            let rectangle = OrientedRectangle(center: center, lengthMeters: length, widthMeters: width, headingDegrees: heading, corners: corners)
            return UploadTrackClipping.coordinates(of: track, within: rectangle, fieldSource: .trained, sport: sport).count
        }
        XCTAssertEqual(clipped(), 1, "the ordinary pitch clips")
        XCTAssertEqual(clipped(length: .infinity), 0)
        XCTAssertEqual(clipped(width: .infinity), 0)
        XCTAssertEqual(clipped(length: .nan), 0)
        XCTAssertEqual(clipped(heading: .infinity), 0)
        XCTAssertEqual(clipped(length: 5_000, width: 3_000), 0, "a pitch the size of a town")
        XCTAssertEqual(clipped(length: SportProfile.soccer.typicalLengthRange.upperBound * 1.4), 1, "big but plausible")
        XCTAssertEqual(clipped(length: SportProfile.soccer.typicalLengthRange.upperBound * 1.6), 0)
        XCTAssertEqual(clipped(width: SportProfile.soccer.typicalWidthRange.upperBound * 1.6), 0)
    }

    func testTheClipAgreesWithTheCornersOfThePitchNotJustItsOwnFormulas() {
        // Points just inside and outside each corner, found from the corners themselves.
        let frame = ENUFrame(reference: center)
        let corners = pitch.corners.map { frame.project($0) }
        let centre = CGPoint(x: corners.map(\.x).reduce(0, +) / 4, y: corners.map(\.y).reduce(0, +) / 4)
        func outward(_ corner: CGPoint, by meters: Double) -> TrackPoint {
            let dx = corner.x - centre.x, dy = corner.y - centre.y
            let length = (dx * dx + dy * dy).squareRoot()
            let scaled = CGPoint(x: corner.x + dx / length * meters, y: corner.y + dy / length * meters)
            return TrackPoint(coordinate: frame.unproject(scaled), timestamp: Date(timeIntervalSince1970: 0),
                              speedMetersPerSecond: 2, courseDegrees: 0, horizontalAccuracy: 5)
        }
        for corner in corners {
            XCTAssertEqual(UploadTrackClipping.coordinates(of: [outward(corner, by: 0)], within: pitch, fieldSource: .trained).count, 1)
            XCTAssertEqual(UploadTrackClipping.coordinates(of: [outward(corner, by: 30)], within: pitch, fieldSource: .trained).count, 0)
        }
    }
}
