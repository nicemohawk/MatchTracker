import Foundation

/// The 13-and-over check. It sees a birth month and year for one moment and returns a yes or no;
/// neither is ever stored.
public enum AgeGate {
    /// The years the picker offers, newest first.
    public static func birthYears(currentYear: Int) -> [Int] {
        Array((currentYear - 100)...currentYear).reversed()
    }

    /// Someone is 13 once their birth month this year has come: born in the same month 13 years ago
    /// counts, because without a day, the benefit of the month goes to the player.
    public static func isThirteenOrOver(birthMonth: Int, birthYear: Int, currentMonth: Int, currentYear: Int) -> Bool {
        let years = currentYear - birthYear
        return years > 13 || (years == 13 && birthMonth <= currentMonth)
    }
}
