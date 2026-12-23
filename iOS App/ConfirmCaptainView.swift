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
    @State private var isReading = true
    @State private var isConfirming = false
    @State private var isAsking = false
    /// What the teammate reads once confirmed.
    @State private var thanks: [String]?
    @State private var problem: String?

    private var membership: TeamMembership? { TeamMembership.matching(link.teamCode, in: settings.teamMemberships) }

    var body: some View {
        NavigationStack {
            List {
                Group {
                    if isReading {
                        ProgressView().frame(maxWidth: .infinity)
                    } else {
                        content
                    }
                }
                .listRowBackground(Theme.surface)
            }
            .readableFormWidth()
            .canvasBackground()
            .navigationTitle("Confirm Your Captain")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task { await read() }
        }
    }

    @ViewBuilder private var content: some View {
        switch CaptainConfirmation.standing(for: link, among: settings.teamMemberships, team: team) {
        case .notOnTeam:
            Text(CaptainConfirmation.notOnTeamText)
        case .captain:
            Text(CaptainConfirmation.captainText)
        case .unknown:
            Text(CaptainConfirmation.unknownText)
            Button("Try Again") { Task { await read() } }
        case .mayConfirm(let teamName):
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
        defer { isReading = false }
        guard let membership, !membership.isPending else { return }
        team = try? await TeamService.teamInfo(code: membership.code)
    }

    private func confirm() async {
        guard let membership else { return }
        isConfirming = true
        problem = nil
        defer { isConfirming = false }
        do {
            let receipt = try await TeamService.confirmCaptain(memberID: link.memberID, teamCode: membership.code)
            thanks = CaptainConfirmation.thanksLines(receipt: receipt)
        } catch {
            problem = CaptainConfirmation.problem(for: error) ?? TeamService.explain(error)
        }
    }
}
