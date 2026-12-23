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
        // Kept stored while the only other team is waiting for its captain, and shown once there is a team to choose.
        if let open = settings.openTeamChoice, !teamsToChoose.isEmpty {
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
                    ForEach(teamsToChoose) { Text(title($0)).tag(String?.some($0.code)) }
                    Text("Nobody").tag(String?.some(""))
                }
                .pickerStyle(.inline)
            }
        }
    }

    private var teamsToChoose: [TeamMembership] { settings.teamMemberships.filter { !$0.isPending } }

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

/// The same question above a screen that isn't a list, such as the one of a team still waiting for its captain.
struct RemovedPlayerChoiceBanner: View {
    @EnvironmentObject private var settings: SettingsStore

    var body: some View {
        if settings.openTeamChoice != nil, settings.teamMemberships.contains(where: { !$0.isPending }) {
            List { RemovedPlayerChoiceSection() }
                .frame(maxHeight: 340)
        }
    }
}
