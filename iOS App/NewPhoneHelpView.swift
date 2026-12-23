// NewPhoneHelpView.swift
// MatchTracker

import SwiftUI
import MatchTrackerKit

/// "Getting a new phone?" on the Team screen: what to do on the new phone and on this one.
struct NewPhoneHelpView: View {
    @EnvironmentObject private var settings: SettingsStore
    @Environment(EntitlementStore.self) private var entitlements
    @Environment(\.dismiss) private var dismiss
    let teamCode: String
    /// Whether this team's captain can hand it to another member in Manage Team.
    let canMakeCaptain: Bool

    private var membership: TeamMembership? { settings.team(teamCode) }

    private var holdings: PayerHoldings {
        PayerWarning.holdings(of: entitlements.serverEntitlements, memberships: settings.teamMemberships)
    }

    var body: some View {
        NavigationStack {
            List {
                Group {
                    Section("On the new phone") {
                        Text("Join the team with the invite code. If your team approves new players, your captain lets you in.")
                    }
                    if let membership {
                        Section("If you're the captain") {
                            if canMakeCaptain {
                                Text("Do this on the old phone, while you still have it: approve the new phone if it's waiting, then open Manage Team, tap Make Someone Else Captain and choose the new phone's entry.")
                                Text("If you no longer have the old phone, contact us.")
                            } else {
                                Text("Contact us before you switch phones.")
                            }
                            Link("Contact Us", destination: CaptainSwitchHelpEmail.url(for: membership, among: settings.teamsForEmail))
                                .accessibilityLabel("Contact us about switching phones as captain")
                        }
                    }
                    Section("On this phone") {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Keep this phone's entry").font(.headline)
                            Text("Recommended until the season ends. The squad shows you twice, and your season so far stays in the team's totals.")
                        }
                        .accessibilityElement(children: .combine)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Leave the team on this phone").font(.headline)
                            Text("You're listed once. Leaving removes this phone's past matches from the team's season.")
                        }
                        .accessibilityElement(children: .combine)
                    }
                    if !holdings.isEmpty {
                        Section("If you pay for a subscription") {
                            if let membership, PayerWarning.covers(membership, in: holdings.teams) {
                                Text("Your team keeps its plan. To manage the subscription from your new phone, contact us.")
                            } else {
                                Text("To manage your subscription from your new phone, contact us.")
                            }
                            ForEach(PayerWarning.lines(for: holdings), id: \.self) { Text($0) }
                            Link("Contact Us", destination: PayerHelpEmail.url(for: holdings, among: settings.teamsForEmail))
                                .accessibilityLabel("Contact us about moving the subscription")
                        }
                    }
                }
                .listRowBackground(Theme.surface)
            }
            .readableFormWidth()
            .canvasBackground()
            .navigationTitle("Getting a New Phone?")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}
