// RegistrationTryAgain.swift
// MatchTracker

import SwiftUI
import MatchTrackerKit

/// Shown where a registration problem is, when registration was stopped by an answer the app can't
/// act on. One tap makes one attempt; uploads stay queued meanwhile.
struct RegistrationTryAgainButton: View {
    @State private var isStopped = false
    @State private var isTrying = false
    var afterAttempt: () -> Void = {}

    var body: some View {
        Group {
            if isStopped {
                Button("Try Again", action: tryAgain).disabled(isTrying)
            }
        }
        // Follows the registration while the screen is open: a stop that happens now shows now.
        .task { isStopped = await DeviceRegistration.registrar.isStopped }
        .onReceive(NotificationCenter.default.publisher(for: .registrationStopChanged).receive(on: DispatchQueue.main)) { _ in
            Task { isStopped = await DeviceRegistration.registrar.isStopped }
        }
    }

    private func tryAgain() {
        isTrying = true
        Task {
            defer { isTrying = false }
            _ = try? await DeviceRegistration.registrar.tryAgain()
            isStopped = await DeviceRegistration.registrar.isStopped
            await TeamService.tellServerAboutTeams()
            afterAttempt()
        }
    }
}
