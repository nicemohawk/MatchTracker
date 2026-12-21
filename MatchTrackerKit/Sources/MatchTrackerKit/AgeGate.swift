import Foundation

/// The 13-and-over check. It sees a birth year for one moment and returns a yes or no; the year
/// itself is never stored.
public enum AgeGate {
    /// The years the picker offers, newest first.
    public static func birthYears(currentYear: Int) -> [Int] {
        Array((currentYear - 100)...currentYear).reversed()
    }

    /// With only a year to go on, someone born 13 calendar years ago counts as 13.
    public static func isThirteenOrOver(birthYear: Int, currentYear: Int) -> Bool {
        currentYear - birthYear >= 13
    }
}
