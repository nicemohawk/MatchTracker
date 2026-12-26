// ConfirmCaptainView.swift
// MatchTracker

import SwiftUI
import MatchTrackerKit

/// "Confirm Your Captain": what a teammate sees on opening a captain's link. Opening it does nothing by itself.
struct ConfirmCaptainView: View {
    let link: CaptainRequestLink

    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.dismiss) private var dismiss
    /// The team as the server's roster has it, read once this phone is known to be on the team.
    @State private var team: TeamInfo?
    /// Which team the request is for. Picked by a teammate who is on several, and kept if they join another meanwhile.
    @State private var pickedCode: String?
    @State private var isReading = true
    @State private var isConfirming = false
    @State private var isAsking = false
    /// What the teammate reads once confirmed.
    @State private var thanks: [String]?
    @State private var problem: String?

    private var teams: [TeamMembership] { CaptainConfirmation.teams(among: settings.teamMemberships) }
    private var membership: TeamMembership? { CaptainConfirmation.team(among: settings.teamMemberships, pickedCode: pickedCode) }

    var body: some View {
        NavigationStack {
            List {
                Group {
                    if membership == nil, !teams.isEmpty {
                        Section("Which team?") {
                            ForEach(teams, id: \.code) { team in
                                Button(team.title) { pickedCode = team.code }.tint(.primary)
                            }
                        }
                    } else if isReading, membership != nil {
                        ProgressView().frame(maxWidth: .infinity)
                    } else {
                        content
                        if teams.count > 1, thanks == nil {
                            Button("Choose Another Team") {
                                pickedCode = nil
                                isReading = true
                            }
                            .disabled(isConfirming)
                        }
                    }
                }
                .listRowBackground(Theme.surface)
            }
            .readableFormWidth()
            .canvasBackground()
            .navigationTitle("Confirm Your Captain")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task(id: membership?.code) { await read() }
        }
    }

    @ViewBuilder private var content: some View {
        switch CaptainConfirmation.standing(in: membership, team: team) {
        case .notOnTeam:
            Text(CaptainConfirmation.notOnTeamText)
        case .captain:
            Text(CaptainConfirmation.captainText)
        case .unknown:
            Text(CaptainConfirmation.unknownText)
            Button("Try Again") { Task { await read() } }
        case .mayConfirm(let knownName):
            let teamName = knownName ?? membership?.title
            if let thanks {
                ForEach(thanks, id: \.self) { Text($0) }
            } else {
                Section {
                    if let teamName { Text(teamName).font(.name(.title3)) }
                    ForEach(CaptainConfirmation.warningLines(teamName: teamName), id: \.self) { Text($0) }
                }
                Section {
                    Button("Confirm This Is Our Captain") { isAsking = true }
                        .disabled(isConfirming)
                        .confirmationDialog("Have you spoken to them yourself?", isPresented: $isAsking, titleVisibility: .visible) {
                            Button("Yes, Confirm") { Task { await confirm() } }
                            Button("Cancel", role: .cancel) {}
                        }
                } footer: {
                    if let problem { Text(problem).foregroundStyle(.red) }
                }
            }
        }
    }

    private func read() async {
        isReading = true
        team = nil
        thanks = nil
        problem = nil
        isAsking = false
        guard let code = membership?.code else { return }
        pickedCode = code
        let roster = try? await TeamService.teamInfo(code: code)
        // Another team was picked meanwhile.
        guard code == membership?.code else { return }
        team = roster
        isReading = false
    }

    private func confirm() async {
        guard let membership else { return }
        isConfirming = true
        problem = nil
        defer { isConfirming = false }
        do {
            let receipt = try await TeamService.confirmCaptain(memberID: link.memberID, teamCode: membership.code)
            guard membership.code == self.membership?.code else { return }
            thanks = CaptainConfirmation.thanksLines(receipt: receipt)
        } catch {
            guard membership.code == self.membership?.code else { return }
            problem = CaptainConfirmation.problem(for: error) ?? TeamService.explain(error)
        }
    }
}
