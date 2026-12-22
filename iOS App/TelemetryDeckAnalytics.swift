// TelemetryDeckAnalytics.swift
// MatchTracker
//
// Sends the app's anonymous events to TelemetryDeck. Only the event name and the small fixed
// details on `AnalyticsEvent.parameters` go out: no names, team codes, places or free text. Events
// are grouped under a random id made on this install (`AnalyticsInstallIdentifier`), which replaces
// the SDK's own default (derived from the vendor identifier, which other apps of ours share).
// Without a real app ID in Info.plist, nothing is sent. Only called once the player is 13 or over.
// The SDK's own state (what it remembers between launches and the events it holds) is kept in a
// place of ours, so that Delete My Server Data can stop the SDK and clear all of it (`stop`).

import Foundation
import TelemetryDeck
import MatchTrackerKit

struct TelemetryDeckAnalytics: Analytics {
    private static let appIDKey = "TelemetryDeckAppID"
    private static let namespaceKey = "TelemetryDeckNamespace"
    private static let placeholderPrefix = "REPLACE_WITH_"

    /// TelemetryDeck when the app has a real app ID and namespace, otherwise nothing.
    static func configuredAnalytics(bundle: Bundle = .main) -> any Analytics {
        // After the player asked to delete, nothing starts again (and no new id is made) until the next launch.
        guard !AnalyticsCenter.isStoppedUntilNextLaunch,
              !ServerDataDeletion.isPending(in: AppGroup.defaults),
              let appID = value(for: appIDKey, in: bundle),
              let namespace = value(for: namespaceKey, in: bundle) else { return NoAnalytics() }
        // With no id the SDK would use its own default, so without ours (it can't be read before the
        // phone's first unlock) nothing starts until the next launch.
        guard let installIdentifier = AnalyticsInstallIdentifier.standard.current(isPermitted: SettingsStore.shared.isThirteenOrOver == true)
        else { return NoAnalytics() }
        Task {
            try? await TelemetryDeck.initialize(
                configuration: TelemetryDeck.Config(appID: appID, namespace: namespace),
                processors: TelemetryDeck.defaultProcessors(defaultUser: installIdentifier),
                cache: DefaultEventCache(fileURL: eventCacheFile),
                storage: UserDefaultsProcessorStorage(suiteName: stateSuiteName)
            )
        }
        return TelemetryDeckAnalytics()
    }

    private static let stateSuiteName = "\(Bundle.main.bundleIdentifier ?? "MatchTracker").analytics-state"
    private static var eventCacheFile: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("analytics-events.json")
    }

    /// Analytics stops now, and what it kept is cleared, so the next id can't be linked to this one:
    /// our recorder goes, the SDK is told to drop what it holds and shut down, its remembered state and
    /// event file are removed, and the install id is deleted. Nothing starts again before the next launch.
    /// The SDK shuts down on its own time, so nothing waits for it.
    static func stop() {
        AnalyticsCenter.stopUntilNextLaunch()
        AnalyticsInstallIdentifier.standard.reset()
        clearStoredState()
        Task {
            await TelemetryDeck.setAnalyticsDisabled(true)
            await TelemetryDeck.terminate()
            // Again, for what the SDK wrote while it shut down.
            clearStoredState()
        }
    }

    private static func clearStoredState() {
        UserDefaults.standard.removePersistentDomain(forName: stateSuiteName)
        try? FileManager.default.removeItem(at: eventCacheFile)
        // Where the SDK keeps its events when it isn't given a place.
        try? FileManager.default.removeItem(at: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("telemetrysignalcache.json"))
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
