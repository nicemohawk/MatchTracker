// TeamRejoinViews.swift
// MatchTracker

import SwiftUI
import MatchTrackerKit

extension TeamRejoinNote {
    var text: String {
        switch self {
        case .notRejoinedYet:
            String(localized: "This phone is new to your team and hasn't rejoined yet.")
        case .askCaptain:
            String(localized: "This phone is new to your team. Ask your captain to approve you again.")
        case .captainOrContactUs:
            String(localized: "This phone is new to your team. If you're the captain and still have your old phone, approve this one there. If not, contact us.")
        }
    }
}

extension TeamRejoinNote {
    /// The same note on a screen whose "I Was This Team's Captain" button is where to write to us.
    var textWithCaptainRequestButton: String {
        guard self == .captainOrContactUs else { return text }
        return String(localized: "This phone is new to your team. If you're its captain, approve this phone on your old one. If you no longer have the old one, tap I Was This Team's Captain.")
    }
}

/// What a team that has to be joined again says, with a way to write to us for someone who may be its captain.
struct TeamRejoinNoteView: View {
    @EnvironmentObject private var settings: SettingsStore
    let membership: TeamMembership
    var alignment: HorizontalAlignment = .leading
    /// The screen has a button for a captain to ask for the team back, which replaces the link to write to us.
    var hasCaptainRequestButton = false

    var body: some View {
        let note = TeamRejoinNote.note(for: membership, playerName: settings.playerName)
        VStack(alignment: alignment, spacing: 8) {
            Text(hasCaptainRequestButton ? note.textWithCaptainRequestButton : note.text)
            if note.offersContact && !hasCaptainRequestButton {
                Link("Contact Us", destination: TeamRejoinHelpEmail.url(for: membership, among: settings.teamsForEmail))
                    .accessibilityLabel("Contact us about rejoining the team")
            }
        }
    }
}

/// On a team's screen: nothing unless this phone has to join the team again.
struct TeamRejoinSection: View {
    @EnvironmentObject private var settings: SettingsStore
    let teamCode: String

    var body: some View {
        if let membership = settings.team(teamCode), settings.needsRejoining(teamCode) {
            Section { TeamRejoinNoteView(membership: membership) }
        }
    }
}

/// Said once per team, when the server says this phone is active on it again.
struct TeamListedTwiceSection: View {
    @EnvironmentObject private var settings: SettingsStore
    let teamCode: String

    var body: some View {
        if settings.teamRejoin.noteDue.contains(teamCode) {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Your team may show you twice for now: your old phone's entry keeps your season so far. We suggest leaving it until the season ends.")
                    Text("If the old phone still has the app: leaving the team there removes those matches from the team's season.")
                        .font(.footnote)
                        .foregroundStyle(Theme.secondaryLabel)
                }
                Button("Got It") { settings.changeTeamRejoin { $0.noteSeen(teamCode) } }
            }
        }
    }
}
