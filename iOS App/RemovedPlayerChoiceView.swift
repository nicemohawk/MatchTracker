// RemovedPlayerChoiceView.swift
// MatchTracker

import SwiftUI
import MatchTrackerKit

/// At the top of a team's screen while the server has taken the player off the team their new matches went to:
/// one tap answers where new matches go from now on.
struct RemovedPlayerChoiceSection: View {
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var environment: AppEnvironment

    var body: some View {
        if let open = settings.openTeamChoice {
            Section {
                Text(message(for: open))
                // Nothing is ticked yet: a tap on the ticked row would do nothing, and Nobody is an answer too.
                Picker("Share new matches with", selection: Binding<String?>(
                    get: { nil },
                    set: {
                        settings.chooseTeam($0 ?? "")
                        environment.settingsChanged()
                    })) {
                    // Teams still waiting for a captain are not offered.
                    ForEach(settings.teamMemberships.filter { !$0.isPending }) { Text(title($0)).tag(String?.some($0.code)) }
                    Text("Nobody").tag(String?.some(""))
                }
                .pickerStyle(.inline)
            }
        }
    }

    private func message(for open: OpenTeamChoice) -> String {
        if let name = open.teamName {
            return String(localized: "You're no longer on \(name). Choose a team for your next matches.")
        }
        return String(localized: "You're no longer on that team. Choose a team for your next matches.")
    }

    private func title(_ membership: TeamMembership) -> String {
        if let name = membership.name, !name.isEmpty { return name }
        return String(localized: "Team \(membership.codeToShare)")
    }
}
