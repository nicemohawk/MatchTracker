// LegalLinks.swift
// MatchTracker

import Foundation
import UIKit
import MatchTrackerKit

/// Links App Review requires beside a subscription (guideline 3.1.2). The pages are in the
/// nicemohawk/nml-website repository, under `matchtracker`. A first version; have a lawyer read them.
enum LegalLinks {
    static let termsOfUse = URL(string: "https://nicemohawk.com/matchtracker/terms/")!
    static let privacyPolicy = URL(string: "https://nicemohawk.com/matchtracker/privacy/")!
    static let support = URL(string: "https://nicemohawk.com/matchtracker/")!

    /// A new email to support, with the app and device details that help answer it. No personal data.
    static func feedbackMail(appVersion: String = AppVersion.current,
                             systemVersion: String = UIDevice.current.systemVersion,
                             deviceModel: String = UIDevice.current.model) -> URL {
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = "info@nicemohawk.com"
        components.queryItems = [
            URLQueryItem(name: "subject", value: "MatchTracker feedback"),
            URLQueryItem(name: "body", value: "\n\n\nMatchTracker \(appVersion)\niOS \(systemVersion)\n\(deviceModel)"),
        ]
        return components.url!
    }
}
