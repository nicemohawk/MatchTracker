// TeamNotFoundSection.swift
// MatchTracker

import SwiftUI
import MatchTrackerKit

/// Said once when the server has no team with a team's invite code. The team, its matches and its
/// queued uploads stay as they are. Only a team started on this phone, and never confirmed by the
/// server, can be started again, and only after the player confirms.
struct TeamNotFoundSection: View {
    @EnvironmentObject private var settings: SettingsStore
    let teamCode: String

    @State private var isConfirming = false
    @State private var isStarting = false

    var body: some View {
        if let notice = settings.teamNotFoundNotices[teamCode] {
            Section {
                Text(message(for: notice))
                if notice == .askCaptainOrContactSupport || notice == .mayStartAgain {
                    Link("Help and Support", destination: LegalLinks.support)
                }
                if notice.offersStartingAgain {
                    Button("Start Again") { isConfirming = true }
                        .disabled(isStarting)
                }
                Button("OK") { settings.teamNotFoundNotices[teamCode] = nil }
            }
            .confirmationDialog("Start this team again?", isPresented: $isConfirming, titleVisibility: .visible) {
                Button("Start Again") {
                    isStarting = true
                    Task {
                        await TeamService.startAgain(teamCode)
                        isStarting = false
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This makes a new team with a new invite code. Your teammates will need the new code.")
            }
        }
    }

    private func message(for notice: TeamNotFoundNotice) -> String {
        switch notice {
        case .mayStartAgain:
            String(localized: "We couldn't find this team with that invite code. If nobody has joined it yet, you can start it again. Otherwise, contact support.")
        case .askCaptainOrContactSupport:
            String(localized: "We couldn't find this team with that invite code. Ask your captain for the current invite code, or contact support.")
        case .askForNewInvite:
            String(localized: "We couldn't find this team. Ask for a new invite.")
        case .askCaptainForCurrentCode:
            String(localized: "We couldn't find this team with that invite code. Ask your captain for the current invite code.")
        }
    }
}
