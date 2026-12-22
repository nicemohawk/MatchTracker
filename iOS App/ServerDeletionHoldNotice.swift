// ServerDeletionHoldNotice.swift
// MatchTracker
//
// What the player is told, and can do, while a request to delete their server data waits.

import SwiftUI
import MatchTrackerKit

/// Shown in Settings and on the paused Team tab. While an ordinary retry can still succeed it only
/// says so. A hold that can never be answered says how to reach us, and (unless the device is
/// revoked) offers Stop Waiting.
struct ServerDeletionHoldNotice: View {
    @EnvironmentObject private var uploads: UploadService
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.openURL) private var openURL
    @State private var isConfirmingStop = false

    var body: some View {
        switch uploads.deletionHold {
        case .none, .retrying:
            Text("Match Tracks is waiting for our server to confirm that your data is deleted. Teams will be available again after that.")
        case .cannotBeAnswered, .revoked:
            VStack(alignment: .leading, spacing: 12) {
                Text("We couldn’t confirm that your data is deleted. Write to us and we’ll delete it.")
                Button("Contact Us") { openURL(DeletionHelpEmail.url(teams: settings.teamMemberships)) }
                if uploads.deletionHold.canStopWaiting {
                    Button("Stop Waiting") { isConfirmingStop = true }
                }
            }
            .confirmationDialog("Stop waiting?", isPresented: $isConfirmingStop, titleVisibility: .visible) {
                Button("Stop Waiting", role: .destructive) { Task { await uploads.stopWaitingForServerDeletion() } }
            } message: {
                Text("Your data may still be on our server until we’ve heard from you. Match Tracks can use teams again.")
            }
        }
    }
}
