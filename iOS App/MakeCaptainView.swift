// MakeCaptainView.swift
// MatchTracker

import SwiftUI
import MatchTrackerKit

/// The team's members, from the server's roster, for the captain to hand the team to. Reached from Manage Team.
/// The member who is chosen is the one tapped, by id: two entries can have the same name.
struct MakeCaptainView: View {
    let teamCode: String
    let info: TeamInfo?
    /// Called with the team's code once the server has made someone captain, before anything is read again.
    let onHandedOver: (String, MakeCaptain.Candidate) -> Void
    /// Reads the team again.
    let onRefresh: () async -> Void

    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.dismiss) private var dismiss
    @State private var asking: MakeCaptain.Candidate?
    @State private var isWorking = false
    @State private var problem: String?
    @State private var refusal: MakeCaptain.Refusal?

    var body: some View {
        let candidates = MakeCaptain.candidates(on: info, playerName: settings.playerName)
        List {
            Group {
                if candidates.isEmpty {
                    // Also empty while this closes after a handover, when it wouldn't be true.
                    if info?.isCaptain == true { Text("Nobody else has joined yet.").foregroundStyle(.secondary) }
                } else {
                    Section {
                        ForEach(candidates) { candidate in
                            Button { asking = candidate } label: { row(candidate) }
                                .tint(.primary)
                                .disabled(isWorking)
                        }
                    } footer: {
                        Text("You'll stay on the team as a player.")
                    }
                }
            }
            .listRowBackground(Theme.surface)
        }
        .readableFormWidth()
        .canvasBackground()
        .navigationTitle("Make Someone Else Captain")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(asking?.question ?? "", isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }),
                            titleVisibility: .visible, presenting: asking) { candidate in
            Button("Make Captain") { Task { await handOver(to: candidate) } }
            Button("Cancel", role: .cancel) {}
        } message: { candidate in
            Text(candidate.consequence())
        }
        .alert("Couldn't make captain", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) {
                // Not before it has been read: a new answer can take this screen away.
                guard let refusal, refusal.refreshesTeam else { return }
                if refusal == .notCaptain { dismiss() }
                Task { await onRefresh() }
            }
        } message: {
            Text(problem ?? "")
        }
    }

    private func row(_ candidate: MakeCaptain.Candidate) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(candidate.name ?? String(localized: "No name"))
            if let joinedAt = candidate.joinedAt {
                Text("Joined \(MakeCaptain.joined(joinedAt))").font(.subheadline).foregroundStyle(.secondary)
            }
            if let matches = candidate.matchesText {
                Text(matches).font(.subheadline).foregroundStyle(.secondary)
            }
            if candidate.hasYourName {
                Text("Same name as you. This may be your new phone.").font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private func handOver(to candidate: MakeCaptain.Candidate) async {
        isWorking = true
        defer { isWorking = false }
        do {
            try await TeamService.makeCaptain(memberID: candidate.memberID, teamCode: teamCode)
        } catch {
            let team = try? await TeamService.teamInfo(code: teamCode)
            if case .failed(let message) = MakeCaptain.outcome(of: error, team: team, memberID: candidate.memberID) {
                refusal = MakeCaptain.Refusal(error)
                problem = message ?? TeamService.explain(error)
                return
            }
        }
        onHandedOver(teamCode, candidate)
        dismiss()
        await onRefresh()
    }
}
