import Foundation
import CoreGraphics

/// What of a match's GPS track may leave the phone. The backend infers and confirms pitches from
/// tracks, so the part of the track on and just around the pitch is useful there; the walk to the
/// car park, the warm-up lap round the block and the route home are not, and they show where the
/// player lives or parks.
public enum UploadTrackClipping {
    /// How far outside the pitch outline (meters) a point may lie and still be uploaded, so the
    /// touchlines and run-offs are still seen when the fix is a little off.
    public static let marginMeters = 15.0

    /// The `[lat, lon]` pairs of the points on the pitch or within `marginMeters` of it, in order.
    /// Empty when the match has no pitch (nil, or a placeholder without corners): no track is
    /// better than a track that can't be limited to somewhere known.
    public static func coordinates(of track: [TrackPoint], within pitch: OrientedRectangle?, marginMeters: Double = marginMeters) -> [[Double]] {
        guard let pitch, pitch.corners.count == 4, pitch.lengthMeters > 0, pitch.widthMeters > 0 else { return [] }
        let frame = ENUFrame(reference: pitch.center)
        let radians = foldHeading(pitch.headingDegrees) * .pi / 180
        let longAxis = CGPoint(x: sin(radians), y: cos(radians))
        let shortAxis = CGPoint(x: cos(radians), y: -sin(radians))
        let halfLength = pitch.lengthMeters / 2 + marginMeters
        let halfWidth = pitch.widthMeters / 2 + marginMeters

        return track.compactMap { point in
            let local = frame.project(point.coordinate)
            let alongLong = Double(local.x * longAxis.x + local.y * longAxis.y)
            let alongShort = Double(local.x * shortAxis.x + local.y * shortAxis.y)
            guard abs(alongLong) <= halfLength, abs(alongShort) <= halfWidth else { return nil }
            return [point.coordinate.latitude, point.coordinate.longitude]
        }
    }
}
