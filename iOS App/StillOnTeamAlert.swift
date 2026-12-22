// StillOnTeamAlert.swift
// MatchTracker

import SwiftUI
import MatchTrackerKit

/// Asked once per team: this phone recorded leaving it, but the server still has the player on it.
/// Nothing is sent about it until the player answers; if they don't, it is asked again next launch.
struct StillOnTeamAlert: ViewModifier {
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var environment: AppEnvironment

    private var question: StillOnTeamQuestion? { settings.stillOnTeamQuestions.first }

    func body(content: Content) -> some View {
        content.alert(title, isPresented: Binding(get: { question != nil }, set: { _ in })) {
            if let question {
                Button("Stay on the Team") { environment.answer(question, stay: true) }
                Button("Leave", role: .destructive) { environment.answer(question, stay: false) }
            }
        } message: {
            Text(message)
        }
    }

    private var name: String? {
        guard let question else { return nil }
        return settings.team(question.row.teamCode)?.name ?? question.row.teamName
    }

    private var title: String {
        name.map { String(localized: "Still on \($0)?") } ?? String(localized: "Still on this team?")
    }

    private var message: String {
        let base = String(localized: "You left this team on this phone, but you're still on it. The earlier version may have suggested leaving by mistake.")
        guard let question, settings.stillOnTeamCaptains.contains(question.row.teamCode) else { return base }
        return base + " " + String(localized: "You're the captain.")
    }
}

extension View {
    func stillOnTeamAlert() -> some View { modifier(StillOnTeamAlert()) }
}
