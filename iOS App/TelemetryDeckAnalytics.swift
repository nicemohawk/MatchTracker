// TelemetryDeckAnalytics.swift
// MatchTracker
//
// Sends the app's anonymous events to TelemetryDeck. Only the event name and the small fixed
// details on `AnalyticsEvent.parameters` go out: no names, team codes, places or free text, and no
// identifier beyond the SDK's own hashed one. Without a real app ID in Info.plist, nothing is sent.

import Foundation
import TelemetryDeck
import MatchTrackerKit

struct TelemetryDeckAnalytics: Analytics {
    private static let appIDKey = "TelemetryDeckAppID"
    private static let namespaceKey = "TelemetryDeckNamespace"
    private static let placeholderPrefix = "REPLACE_WITH_"

    /// TelemetryDeck when the app has a real app ID and namespace, otherwise nothing.
    static func configuredAnalytics(bundle: Bundle = .main) -> any Analytics {
        guard let appID = value(for: appIDKey, in: bundle),
              let namespace = value(for: namespaceKey, in: bundle) else { return NoAnalytics() }
        Task {
            try? await TelemetryDeck.initialize(configuration: TelemetryDeck.Config(appID: appID, namespace: namespace))
        }
        return TelemetryDeckAnalytics()
    }

    private static func value(for key: String, in bundle: Bundle) -> String? {
        let value = (bundle.object(forInfoDictionaryKey: key) as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty || value.hasPrefix(placeholderPrefix) ? nil : value
    }

    func record(_ event: AnalyticsEvent) {
        TelemetryDeck.event(event.name, parameters: EventParameters(event.parameters))
    }
}
