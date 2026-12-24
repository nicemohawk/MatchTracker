// RemovedPlayerChoiceView.swift
// MatchTracker

import SwiftUI
import MatchTrackerKit

extension SettingsStore {
    var teamsToChoose: [TeamMembership] { teamMemberships.filter { !$0.isPending } }

    /// Whether the question is on the Team screen, and counted on its tab: new matches go to nobody until it's answered.
    var isAskingForATeam: Bool { openTeamChoice != nil && !teamsToChoose.isEmpty }
}

/// At the top of a team's screen while the server has taken the player off the team their new matches went to:
/// one tap answers where new matches go from now on.
struct RemovedPlayerChoiceSection: View {
    /// False above a screen that isn't a list, such as the one of a team still waiting for its captain.
    var isInList = true

    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var environment: AppEnvironment

    var body: some View {
        // Kept stored while the only other team is waiting for its captain, and shown once there is a team to choose.
        if settings.isAskingForATeam, let open = settings.openTeamChoice {
            if isInList {
                Section {
                    Text(message(for: open))
                    choices
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text(message(for: open)).fixedSize(horizontal: false, vertical: true)
                    choices
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
                .background(Theme.surface, in: .rect(cornerRadius: 24))
                .padding(.horizontal)
            }
        }
    }

    /// Buttons, not a picker: nothing is chosen yet, and Nobody is an answer too. Teams still waiting for a captain aren't offered.
    @ViewBuilder
    private var choices: some View {
        ForEach(settings.teamsToChoose) { team in
            answer(Text(title(team)), code: team.code)
        }
        answer(Text("Nobody"), code: "")
    }

    /// The whole row takes the tap, and it looks like a button in the sidebar too.
    private func answer(_ title: Text, code: String) -> some View {
        Button { choose(code) } label: {
            title
                .foregroundStyle(.tint)
                .frame(maxWidth: .infinity, minHeight: isInList ? nil : 44, alignment: .leading)
                .contentShape(.rect)
        }
    }

    private func choose(_ code: String) {
        settings.chooseTeam(code)
        environment.settingsChanged()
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
