import Foundation

/// Things only testers see: the calibration walk and the beta-only onboarding question.
///
/// On at a developer's desk (DEBUG) and in a build made with `MT_BETA_FEATURES=YES`, which the
/// Info.plist carries as `MTBetaFeatures`. Reading a TestFlight receipt can't tell a tester from
/// App Review, because both install the same sandbox build, so the build itself says. Unset, the
/// plist value is empty and this is off.
public enum BetaFeatures {
    public static var isEnabled: Bool {
        #if DEBUG
        return true
        #else
        return isEnabled(infoValue: Bundle.main.object(forInfoDictionaryKey: "MTBetaFeatures"))
        #endif
    }

    static func isEnabled(infoValue: Any?) -> Bool {
        (infoValue as? String)?.uppercased() == "YES"
    }
}
