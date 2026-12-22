// HeldMatchesNote.swift
// MatchTracker

import SwiftUI
import MatchTrackerKit

extension HeldMatchesMessage {
    /// Counts are plural in the String Catalog (one, other).
    var text: String {
        switch self {
        case .afterApproval(let count): String(localized: "\(count) matches will be sent when your captain approves you.")
        case .backIn(let count): String(localized: "\(count) matches are waiting for your team to let you back in.")
        case .afterCheck(let count): String(localized: "\(count) matches will be sent when Match Tracks has checked your team.")
        case .storedWithoutTeam(let count): String(localized: "\(count) matches were sent without your team, so your teammates can't see them.")
        case .noLongerOnTeam(let count): String(localized: "\(count) matches are waiting for a team you're no longer on.")
        }
    }
}

/// Matches waiting for a team to take this device: said on that team's screen, and under the uploads in Settings.
struct HeldMatchesNote: View {
    @EnvironmentObject private var uploads: UploadService
    let message: HeldMatchesMessage
    /// The team the matches are for; with it, matches for a team the player is no longer on can be let go. Only that team's.
    var teamCode: String?
    @State private var isConfirmingDiscard = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(message.text)
                .font(.footnote)
                .foregroundStyle(Theme.secondaryLabel)
                .accessibilityElement(children: .combine)
            if case .noLongerOnTeam = message, let teamCode {
                HStack {
                    Button("Don't Send", role: .destructive) { isConfirmingDiscard = true }
                }
                .buttonStyle(.bordered)
                .font(.footnote)
                .confirmationDialog("Don't send these matches?", isPresented: $isConfirmingDiscard, titleVisibility: .visible) {
                    Button("Don't Send", role: .destructive) { uploads.discardUploads(teamCodes: uploads.codes(ofTeam: teamCode)) }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("They stay in your match history on this iPhone.")
                }
            }
        }
    }
}

/// On a team's screen: nothing when nothing waits.
struct TeamHeldMatchesSection: View {
    @EnvironmentObject private var uploads: UploadService
    let teamCode: String
    @EnvironmentObject private var settings: SettingsStore

    var body: some View {
        let held = settings.team(teamCode).flatMap { uploads.heldMessage(for: $0) } ?? uploads.heldMatchesMessages[teamCode]
        if let message = held {
            Section { HeldMatchesNote(message: message, teamCode: teamCode) }
        }
    }
}
