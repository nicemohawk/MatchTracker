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

    /// A pitch larger than the sport's biggest by this factor clips nothing worth the name.
    public static let largestPitchFactor = 1.5

    /// The `[lat, lon]` pairs of the points on the pitch or within `marginMeters` of it, in order.
    ///
    /// Empty unless the pitch is a known field: `fieldSource` says where the app got it (a field the
    /// player walked or saved, one inferred and checked, found in imagery or shared by the community),
    /// and is nil for the rectangle fitted to where play happened, which is wherever the player ran.
    /// Empty too for a pitch with no corners, one that isn't finite, or one far larger than any
    /// pitch of the sport: no track is better than a track that can't be limited to somewhere known.
    public static func coordinates(of track: [TrackPoint], within pitch: OrientedRectangle?, fieldSource: FieldSource?,
                                   sport: SportProfile = .soccer, marginMeters: Double = marginMeters) -> [[Double]] {
        guard fieldSource != nil, let pitch, pitch.corners.count == 4,
              pitch.center.latitude.isFinite, pitch.center.longitude.isFinite,
              pitch.lengthMeters.isFinite, pitch.widthMeters.isFinite, pitch.headingDegrees.isFinite,
              pitch.lengthMeters > 0, pitch.widthMeters > 0,
              pitch.lengthMeters <= sport.typicalLengthRange.upperBound * largestPitchFactor,
              pitch.widthMeters <= sport.typicalWidthRange.upperBound * largestPitchFactor else { return [] }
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
