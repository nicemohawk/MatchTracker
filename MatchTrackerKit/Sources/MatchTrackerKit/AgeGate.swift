import Foundation

/// What the phone knows about the player's age, as it tells the watch. Only this ever crosses: never
/// a month, a year or an age.
public enum AgeStatus: String, Sendable {
    /// The phone hasn't asked yet.
    case unanswered
    case thirteenOrOver = "over"
    case underThirteen = "under"

    public init(isThirteenOrOver: Bool?) {
        switch isThirteenOrOver {
        case true?: self = .thirteenOrOver
        case false?: self = .underThirteen
        case nil: self = .unanswered
        }
    }

    /// Whether a map, or a map image, may be loaded: only for a player who has said 13 or over, like everything else
    /// that goes to a server. Under 13 the whole app is the blocked screen, so this changes nothing a player sees.
    public static func mayLoadMaps(isThirteenOrOver: Bool?) -> Bool { isThirteenOrOver == true }

    /// Whether the watch may record, and if not, which of two things it says.
    ///
    /// Recording needs the phone to have said "over". The one exception is a watch that has recorded
    /// before, while the question is still open: that's someone who updated mid-season, and they
    /// shouldn't miss a match because the phone is in the car. Until the answer, the phone sends
    /// nothing anywhere, so the match stays on their own devices. "Under" always stops recording.
    public enum WatchRecording: Equatable, Sendable {
        case allowed
        /// Said while the phone hasn't told the watch anything usable.
        case needsPhoneSetup
        /// Said for an answer that doesn't allow it. Neutral: it states no age.
        case notAvailable
    }

    public static func watchRecording(received: AgeStatus?, hasRecordedBefore: Bool) -> WatchRecording {
        switch received {
        case .thirteenOrOver?: return .allowed
        case .underThirteen?: return .notAvailable
        case .unanswered?, nil: return hasRecordedBefore ? .allowed : .needsPhoneSetup
        }
    }
}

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
