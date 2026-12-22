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
        let result = UploadTrackClipping.coordinates(of: [onPitch, farEnd, aroundCorner, farSide], within: pitch)
        XCTAssertEqual(result, [
            [onPitch.coordinate.latitude, onPitch.coordinate.longitude],
            [aroundCorner.coordinate.latitude, aroundCorner.coordinate.longitude]
        ])
    }

    func testPointsBeforeAndAfterTheMatchThatAreAwayFromThePitchAreDropped() {
        let walkFromTheCarPark = [point(along: 400, across: 150, at: -600), point(along: 120, across: 60, at: -60)]
        let played = [point(along: -30, across: 0, at: 0), point(along: 30, across: 10, at: 60)]
        let walkHome = [point(along: 90, across: -90, at: 4_000), point(along: 600, across: 0, at: 4_300)]
        let result = UploadTrackClipping.coordinates(of: walkFromTheCarPark + played + walkHome, within: pitch)
        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result.first, [played[0].coordinate.latitude, played[0].coordinate.longitude])
    }

    func testMarginEdge() {
        let justInside = point(along: 50 + UploadTrackClipping.marginMeters - 0.5, across: 0)
        let justOutside = point(along: 50 + UploadTrackClipping.marginMeters + 0.5, across: 0)
        XCTAssertEqual(UploadTrackClipping.coordinates(of: [justInside], within: pitch).count, 1)
        XCTAssertTrue(UploadTrackClipping.coordinates(of: [justOutside], within: pitch).isEmpty)
        // A wider margin lets the same point through.
        XCTAssertEqual(UploadTrackClipping.coordinates(of: [justOutside], within: pitch, marginMeters: 30).count, 1)
    }

    func testNoPitchUploadsNoTrack() {
        let track = [point(along: 0, across: 0), point(along: 10, across: 5)]
        XCTAssertTrue(UploadTrackClipping.coordinates(of: track, within: nil).isEmpty)
    }

    func testAPlaceholderPitchWithoutCornersCountsAsNoPitch() {
        let placeholder = OrientedRectangle(center: center, lengthMeters: 40, widthMeters: 20, headingDegrees: 0, corners: [])
        XCTAssertTrue(UploadTrackClipping.coordinates(of: [point(along: 0, across: 0)], within: placeholder).isEmpty)
    }

    func testEmptyTrackGivesEmptyCoordinates() {
        XCTAssertTrue(UploadTrackClipping.coordinates(of: [], within: pitch).isEmpty)
    }
}
