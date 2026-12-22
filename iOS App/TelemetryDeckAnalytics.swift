// TelemetryDeckAnalytics.swift
// MatchTracker
//
// Sends the app's anonymous events to TelemetryDeck. Only the event name and the small fixed
// details on `AnalyticsEvent.parameters` go out: no names, team codes, places or free text. Events
// are grouped under a random id made on this install (`AnalyticsInstallIdentifier`), which replaces
// the SDK's own default (derived from the vendor identifier, which other apps of ours share).
// Without a real app ID in Info.plist, nothing is sent. Only called once the player is 13 or over.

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
        let installIdentifier = AnalyticsInstallIdentifier.standard.current(isPermitted: true)
        Task {
            try? await TelemetryDeck.initialize(appID: appID, namespace: namespace, defaultUser: installIdentifier)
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
