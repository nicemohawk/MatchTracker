// CaptainRequestView.swift
// MatchTracker

import SwiftUI
import MatchTrackerKit

/// "I Was This Team's Captain" on the waiting screen: how a captain who changed phones can be made captain again.
struct CaptainRequestView: View {
    let teamCode: String

    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.dismiss) private var dismiss

    private var membership: TeamMembership? { settings.team(teamCode) }
    private var isWaiting: Bool { membership?.isPending == true }

    var body: some View {
        NavigationStack {
            List {
                Group {
                    if let membership {
                        let status = CaptainRequestStatus(membership: membership)
                        Section {
                            Text("This is for captains who have changed phones. A teammate has to confirm it's you, and the team's current captain can object.")
                        }
                        Section {
                            Text(status.text(now: Date(), locale: .current, timeZone: .current))
                        }
                        if status == .objected {
                            Section { email(for: membership, title: "Contact Us") }
                        } else {
                            Section("If you still have your old phone") {
                                Text("Approve this phone there, then open Manage Team and tap Make Someone Else Captain.")
                            }
                            Section("If you don't") {
                                Text("Ask a teammate to confirm it's you. They need Match Tracks, and must have been on the team before you asked to join.")
                                if let message = CaptainRequest.shareText(for: membership, among: settings.teamsForEmail) {
                                    ShareLink("Ask a Teammate to Confirm", item: message).labelStyle(.titleOnly)
                                }
                                Text("Then write to us straight away. We wait at least three days after a teammate confirms, so that the team's current captain has time to object.")
                                email(for: membership, title: "Write to Us")
                            }
                        }
                    }
                }
                .listRowBackground(Theme.surface)
            }
            .readableFormWidth()
            .canvasBackground()
            .refreshable { await TeamService.refreshWaitingTeams() }
            .task { await TeamService.refreshWaitingTeams() }
            // Let in, or gone: nothing is left to ask.
            .onChange(of: isWaiting) { _, waiting in if !waiting { dismiss() } }
            .navigationTitle("I Was This Team's Captain")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }

    private func email(for membership: TeamMembership, title: LocalizedStringKey) -> some View {
        Link(title, destination: TeamRejoinHelpEmail.url(for: membership, among: settings.teamsForEmail, asCaptain: true))
    }
}
