import Foundation

/// What the player answered when location was asked for on the phone.
public enum LocationAnswer: Equatable, Sendable {
    case notAsked
    case allowed
    case turnedDown
}

public enum LocationHelp {
    /// Whether Settings on the phone says the watch can't record routes: location is turned down for the phone app
    /// and the watch app is there. Nothing is said when it was never asked, when it is allowed, or when it isn't
    /// known whether the watch app is installed.
    public static func saysWatchCannotRecordRoutes(phoneAnswer: LocationAnswer, isWatchAppInstalled: Bool?) -> Bool {
        phoneAnswer == .turnedDown && isWatchAppInstalled == true
    }
}
