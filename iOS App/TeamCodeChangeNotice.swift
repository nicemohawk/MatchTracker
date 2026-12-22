// TeamCodeChangeNotice.swift
// MatchTracker

import SwiftUI
import MatchTrackerKit

/// Told once when the server gave a team of this player's a new code, with the invite to send again.
private struct TeamCodeChangeNotice: ViewModifier {
    @EnvironmentObject private var settings: SettingsStore

    func body(content: Content) -> some View {
        content.sheet(item: Binding(
            get: { settings.pendingTeamCodeChange },
            set: { if $0 == nil { settings.pendingTeamCodeChange = nil } }
        )) { change in
            NavigationStack { TeamCodeChangedView(change: change, captain: settings.playerName) }
        }
    }
}

extension View {
    func teamCodeChangeNotice() -> some View { modifier(TeamCodeChangeNotice()) }
}

struct TeamCodeChangedView: View {
    let change: TeamCodeChange
    let captain: String

    @Environment(\.dismiss) private var dismiss

    private var invite: TeamInvite { TeamInvite(code: change.newCode, name: change.teamName, captain: captain.isEmpty ? nil : captain) }

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                VStack(spacing: 8) {
                    Text("Your team's invite code changed").font(.name(.title))
                    Text("Your team's invite code changed to \(change.newCode). Send the new invite to your teammates.")
                        .foregroundStyle(.secondary)
                }
                Text(change.newCode)
                    .font(.system(.largeTitle, weight: .heavy).width(.expanded))
                    .monospaced()
                    .textSelection(.enabled)
                    .accessibilityLabel("Invite code \(change.newCode.map(String.init).joined(separator: " "))")
                Text("Teammates who joined with the old code need the new one.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            .padding(.horizontal, 20)
            .padding(.top, 32)
            .readableWidth(560)
        }
        .canvasBackground()
        .bottomActionBar {
            ShareLink(item: invite.message) { Text("Send Invite") }
                .buttonStyle(.primaryAction)
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
        }
    }
}
