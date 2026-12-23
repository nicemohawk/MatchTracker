// CaptainRecoveryNoticeSection.swift
// MatchTracker

import SwiftUI
import MatchTrackerKit

/// What the team's captain is told about a new phone asking to take over, and the button to object. Shown above
/// the people waiting to join, on the team's screen and in Manage Team.
struct CaptainRecoveryNoticeSection: View {
    let notice: CaptainRecoveryNotice?
    let teamCode: String
    /// Called with the request's member id as soon as the server has the objection, before anything is read again.
    let onObjected: (String) -> Void
    /// Reads the team again.
    let onRefresh: () async -> Void

    @Environment(JoinApprovals.self) private var approvals
    @State private var isAsking = false
    @State private var isWorking = false
    @State private var problem: String?

    var body: some View {
        if notice != nil || problem != nil {
            Section {
                if let notice {
                    ForEach(notice.lines(), id: \.self) { Text($0) }
                    if !notice.isObjected {
                        Button("Object", role: .destructive) { isAsking = true }
                            .disabled(isWorking)
                            .confirmationDialog("Object to this request?", isPresented: $isAsking, titleVisibility: .visible) {
                                Button("Object", role: .destructive) { Task { await object(notice) } }
                                Button("Cancel", role: .cancel) {}
                            } message: {
                                Text("We won't make that phone captain.")
                            }
                    }
                }
            } footer: {
                if let problem { Text(problem).foregroundStyle(.red) }
            }
            // Another request starts without the last one's error. (Another team does too: see the `.id` where this is used.)
            .onChange(of: notice) { _, notice in if notice != nil { problem = nil } }
        }
    }

    private func object(_ notice: CaptainRecoveryNotice) async {
        isWorking = true
        problem = nil
        defer { isWorking = false }
        do {
            try await TeamService.objectToCaptainRecovery(memberID: notice.memberID, teamCode: teamCode)
        } catch {
            // The answer may have been lost: the team says whether it went through.
            let team = try? await TeamService.teamInfo(code: teamCode)
            if case .failed(let message) = CaptainRecoveryObjection.outcome(of: error, team: team, memberID: notice.memberID) {
                problem = message ?? TeamService.explain(error)
                if CaptainRecoveryObjection.Refusal(error).refreshesTeam { await onRefresh() }
                return
            }
        }
        CaptainRecoveryObjection.remember(notice.request)
        approvals.clearCaptainRecovery(teamCode)
        onObjected(notice.memberID)
        await onRefresh()
    }
}

/// One line for each of the other teams this phone captains that has a new phone asking to take over: tap to go there.
struct CaptainRecoveryElsewhereSection: View {
    let viewedTeam: String
    /// In a list it is a section; on the screen of a team still waiting to be let in, plain lines.
    var isInList = true

    @Environment(JoinApprovals.self) private var approvals
    @EnvironmentObject private var settings: SettingsStore

    var body: some View {
        let codes = approvals.captainRecoveries.codes(besides: viewedTeam).filter { settings.team($0) != nil }
        if !codes.isEmpty {
            if isInList {
                Section { lines(codes) }
            } else {
                VStack(spacing: 8) { lines(codes) }
            }
        }
    }

    private func lines(_ codes: [String]) -> some View {
        ForEach(codes, id: \.self) { code in
            Button { settings.viewedTeam = code } label: {
                Text(CaptainRecoveryAlerts.line(teamName: settings.teamName(code, sharedName: nil)))
                    .frame(maxWidth: isInList ? .infinity : nil, alignment: isInList ? .leading : .center)
                    .multilineTextAlignment(isInList ? .leading : .center)
            }
            .tint(.primary)
        }
    }
}
