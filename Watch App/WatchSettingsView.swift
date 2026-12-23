//
//  WatchSettingsView.swift
//  MatchTracker
//

import SwiftUI
import MatchTrackerKit

/// Watch-side preferences: referee mode, and the double-tap gesture mapping.
struct WatchSettingsView: View {
    @Environment(ConnectivityManager.self) private var connectivity

    @State private var refereeMode = WatchSettings.refereeMode
    @State private var doubleTapAction = WatchSettings.doubleTapAction

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $refereeMode) {
                    settingLabel(String(localized: "Referee mode"), systemImage: "flag.checkered", tint: WatchTheme.signal)
                }
                .onChange(of: refereeMode) { _, newValue in
                    WatchSettings.refereeMode = newValue
                }
            } footer: {
                Text("Cards and fouls instead of player stats.")
            }

            Section {
                Picker(selection: $doubleTapAction) {
                    ForEach(DoubleTapAction.allCases) { action in
                        Text(action.title).tag(action)
                    }
                } label: {
                    settingLabel(String(localized: "Double tap logs"), systemImage: "hand.tap.fill", tint: WatchTheme.pace)
                }
                .onChange(of: doubleTapAction) { _, newValue in
                    WatchSettings.doubleTapAction = newValue
                }
            } footer: {
                Text("On the score and controls pages. Not available while the screen is locked.")
            }

            // Testers only, and not while recording is off for this player.
            if BetaFeatures.isEnabled, connectivity.recordingPermission == .allowed {
                Section {
                    NavigationLink {
                        CalibrationWalkView()
                    } label: {
                        settingLabel(String(localized: "Calibration walk"), systemImage: "ruler", tint: WatchTheme.pace)
                    }
                } footer: {
                    Text("Testers only. Nothing is uploaded.")
                }
            }

            // The team comes from the player's own matches: under 13 nothing of it is shown.
            if !connectivity.recordingPermission.endsRecording, let teamCode = connectivity.teamCode, !teamCode.isEmpty {
                Section {
                    settingLabel(teamCode, systemImage: "person.3.fill", tint: WatchTheme.bench)
                } footer: {
                    Text("Team")
                }
            }
        }
        .navigationTitle("Settings")
    }

    /// A row label whose glyph carries the section's tint while the text stays neutral.
    private func settingLabel(_ title: String, systemImage: String, tint: Color) -> some View {
        Label {
            Text(title)
        } icon: {
            Image(systemName: systemImage)
                .foregroundStyle(tint)
        }
    }
}
