// TeamSubscriptionViews.swift
// MatchTracker

import SwiftUI
import MatchTrackerKit

/// After buying Team: which of the teams you captain should it cover?
struct TeamChoiceSheet: View {
    let choice: EntitlementStore.TeamChoice

    @Environment(EntitlementStore.self) private var entitlements
    @Environment(\.dismiss) private var dismiss
    @State private var attachingTo: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(choice.teams) { team in
                        Button {
                            attachingTo = team.code
                            Task {
                                await entitlements.attach(choice.originalTransactionID, to: team.code)
                                dismiss()
                            }
                        } label: {
                            HStack {
                                Text(team.name)
                                Spacer()
                                if attachingTo == team.code { ProgressView() }
                            }
                            .contentShape(Rectangle())
                        }
                        .tint(.primary)
                        .disabled(attachingTo != nil)
                    }
                } header: {
                    Text("Team covers one team")
                } footer: {
                    Text("Everyone on the team gets Team's features. You can move it to another team later in Manage Team.")
                }
                .listRowBackground(Theme.surface)
            }
            .canvasBackground()
            .navigationTitle("Which team?")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Not Now") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

/// In Manage Team, for someone who pays for Team: put it on this team, or take it off.
struct TeamSubscriptionSection: View {
    let teamCode: String

    @Environment(EntitlementStore.self) private var entitlements
    @State private var isWorking = false

    var body: some View {
        let subscriptions = entitlements.serverEntitlements?.activeTeamSubscriptions ?? []
        if !subscriptions.isEmpty {
            Section {
                ForEach(subscriptions) { subscription in
                    let coversThisTeam = subscription.teamCode?.caseInsensitiveCompare(teamCode) == .orderedSame
                    if coversThisTeam {
                        Button("Take Team Off This Team", role: .destructive) { run { await entitlements.detach(subscription.originalTransactionID) } }
                    } else {
                        Button(subscription.teamCode == nil ? "Put Team on This Team" : "Move Team to This Team") {
                            run { await entitlements.attach(subscription.originalTransactionID, to: teamCode) }
                        }
                    }
                }
            } header: {
                Text("Your Team subscription")
            } footer: {
                Text("Team covers one team at a time, and everyone on it gets Team's features. Only a team's captain can put it there.")
            }
            .disabled(isWorking)
        }
    }

    private func run(_ work: @escaping () async -> Void) {
        isWorking = true
        Task {
            await work()
            isWorking = false
        }
    }
}
