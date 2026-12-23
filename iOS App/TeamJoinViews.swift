// TeamJoinViews.swift
// MatchTracker

import SwiftUI
import Observation
import MatchTrackerKit

// MARK: - Model

/// Who is waiting to join the teams this device captains. One of them for the whole app, so the Team tab
/// can show how many people are waiting while another tab is open.
@Observable
@MainActor
final class JoinApprovals {
    private(set) var requestsByTeam: [String: [JoinRequest]] = [:]
    private(set) var problem: String?
    /// The teams with a new phone asking to take over as captain, which nobody has objected to.
    private(set) var captainRecoveries = CaptainRecoveryAlerts()
    /// The teams the server's rosters make this device captain of.
    @ObservationIgnored private var captainedTeams: Set<String> = []
    /// Told what `GET /teams/{code}` said, which also says whether a team has Team.
    @ObservationIgnored var onTeamInfo: ((TeamInfo, String) -> Void)?

    /// What the Team tab's badge counts: each person waiting to join, and each team with a new phone asking to take over.
    var waitingCount: Int { requestsByTeam.values.reduce(0) { $0 + $1.count } + captainRecoveries.count }

    func requests(for teamCode: String) -> [JoinRequest] { requestsByTeam[teamCode] ?? [] }

    /// This device has made somebody else captain: nothing is waiting on it, and it isn't asked again.
    func stoppedCaptaining(_ teamCode: String) {
        captainedTeams.remove(teamCode)
        requestsByTeam[teamCode] = nil
        captainRecoveries.clear(teamCode)
    }

    /// The captain has objected, or left the team: there is nothing left to tell them about.
    func clearCaptainRecovery(_ teamCode: String) { captainRecoveries.clear(teamCode) }

    /// Takes in what a team's answer says about a new phone asking to take over, wherever the answer was read, so the
    /// notice on screen and the badge agree. Not for a team this phone has left meanwhile.
    func noteRoster(_ info: TeamInfo, code: String) {
        guard SettingsStore.shared.teamMemberships.contains(where: { $0.code == code && !$0.isPending }) else { return captainRecoveries.clear(code) }
        captainRecoveries.learn(from: info, code: code)
    }

    /// Asks who is waiting. `learningCaptaincy` first asks each team who its captain is, which a handover
    /// can change: on coming back to the app, not on every poll.
    func refresh(learningCaptaincy: Bool) async {
        #if DEBUG
        if TeamService.usesNoNetwork {
            // `-CaptainRecovery open` with `-TwoTeams YES` shows the line for the Tuesday Rovers' request.
            if TeamStub.current != nil, UserDefaults.standard.string(forKey: "CaptainRecovery") == "open", UserDefaults.standard.bool(forKey: "TwoTeams") {
                captainRecoveries.learn(from: TeamInfo(captainRecovery: CaptainRecovery(memberID: "member-new")), code: "R0VERS")
            }
            // `-Requests YES` (with `-TeamScreen`) shows two people waiting on the Red Dragons.
            if UserDefaults.standard.bool(forKey: "Requests") {
                requestsByTeam = ["K7QM2P": [JoinRequest(memberID: "a", playerName: "Sam Whitfield", requestedAt: Date().addingTimeInterval(-3_600)),
                                             JoinRequest(memberID: "b", playerName: "Priya Raman", requestedAt: Date().addingTimeInterval(-86_400))]]
            }
            return
        }
        #endif
        let settings = SettingsStore.shared
        let codes = settings.teamMemberships.filter { !$0.isPending }.map(\.code)
        guard !codes.isEmpty, DeviceRegistration.registrar.canRegister else {
            requestsByTeam = [:]
            if codes.isEmpty { captainRecoveries = CaptainRecoveryAlerts() }
            return
        }
        if learningCaptaincy {
            for code in codes {
                guard let info = try? await TeamService.teamInfo(code: code) else { continue }
                if info.isCaptain { captainedTeams.insert(code) } else { captainedTeams.remove(code) }
                noteRoster(info, code: code)
                onTeamInfo?(info, code)
            }
        }
        // The teams as they are now: one may have been left while the answers came in.
        captainRecoveries.keep(only: settings.teamMemberships.filter { !$0.isPending }.map(\.code))
        var updated: [String: [JoinRequest]] = [:]
        for code in captainedTeams where codes.contains(code) {
            // A failed ask keeps what was there: a lost signal doesn't make the list vanish.
            let waiting = try? await TeamService.joinRequests(code: code)
            updated[code] = waiting ?? requestsByTeam[code]
        }
        requestsByTeam = updated.filter { !$0.value.isEmpty }
    }

    /// Lets someone in, or turns them away. They leave the list at once and come back if the server won't have it.
    func decide(_ request: JoinRequest, teamCode: String, accept: Bool) async {
        problem = nil
        let before = requestsByTeam[teamCode] ?? []
        requestsByTeam[teamCode] = before.filter { $0.id != request.id }
        do {
            try await TeamService.decide(request, teamCode: teamCode, accept: accept)
        } catch APIError.rejected(404, _) {
            // `unknown_request`: somebody cancelled, or it expired. It's gone either way.
        } catch {
            requestsByTeam[teamCode] = before
            problem = TeamService.explain(error)
        }
    }
}

// MARK: - Captain: waiting to join

/// The captain's list of people who have asked to join, at the top of the Team tab.
struct JoinRequestsSection: View {
    let teamCode: String
    /// Called after someone is let in, so the squad shows them.
    var onAccepted: () -> Void = {}
    /// Called after someone is turned away, which ends that phone's request: a captain's notice may go with it.
    var onDeclined: () -> Void = {}

    @Environment(JoinApprovals.self) private var approvals

    var body: some View {
        let requests = approvals.requests(for: teamCode)
        if !requests.isEmpty || approvals.problem != nil {
            Section {
                ForEach(requests) { request in
                    JoinRequestRow(request: request, teamCode: teamCode) { accept in
                        Task {
                            await approvals.decide(request, teamCode: teamCode, accept: accept)
                            if accept { onAccepted() } else { onDeclined() }
                        }
                    }
                }
            } header: {
                Text("Waiting to join")
            } footer: {
                if let problem = approvals.problem {
                    Text(problem).foregroundStyle(.red)
                } else {
                    Text("They can't see your team until you let them in.")
                }
            }
        }
    }
}

private struct JoinRequestRow: View {
    let request: JoinRequest
    let teamCode: String
    let decide: (Bool) -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                who
                Spacer(minLength: 8)
                buttons
            }
            VStack(alignment: .leading, spacing: 10) {
                who
                buttons
            }
        }
        .swipeActions(edge: .leading) {
            Button("Approve") { decide(true) }.tint(Theme.turf)
        }
        .swipeActions(edge: .trailing) {
            Button("Decline", role: .destructive) { decide(false) }
        }
        .teamSafety(teamCode: teamCode, name: request.playerName, memberID: request.memberID, allowsSwipe: false)
    }

    private var who: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(request.playerName)
            // A captain sees who they have blocked here, instead of the person being hidden.
            if BlockedPresentation.of(request, in: TeamSafetyStore.shared.blockList, teamCode: teamCode) == .markedBlocked {
                // Primary text colour, not red: small red text on the grouped background is under 4.5:1.
                Label("Blocked by you", systemImage: "hand.raised.fill")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.primary)
            }
            if let requestedAt = request.requestedAt {
                Text("Asked \(requestedAt.formatted(.relative(presentation: .named)))")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var buttons: some View {
        HStack(spacing: 8) {
            Button("Decline") { decide(false) }
                .buttonStyle(.bordered)
                .accessibilityLabel("Decline \(request.playerName)")
            Button("Approve") { decide(true) }
                .buttonStyle(.borderedProminent)
                .accessibilityLabel("Approve \(request.playerName)")
        }
        .controlSize(.small)
        .fixedSize()
    }
}

// MARK: - Joiner: waiting for the captain

/// What the Team tab shows for a team the captain hasn't let this player into yet. Nothing of the team shows.
struct PendingTeamView: View {
    let membership: TeamMembership

    @EnvironmentObject private var environment: AppEnvironment
    @EnvironmentObject private var uploads: UploadService
    @EnvironmentObject private var settings: SettingsStore
    @State private var isChecking = false
    @State private var isAskingAsCaptain = false

    private var hasCaptainRequestButton: Bool { CaptainRequest.isAvailable(for: membership) }
    private var title: String { membership.name ?? String(localized: "Team \(membership.codeToShare)") }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                RemovedPlayerChoiceSection(isInList: false)
                ContentUnavailableView {
                    Label { Text("Waiting for your captain") } icon: { ClothSwatch() }
                } description: {
                    VStack(spacing: 8) {
                        if settings.needsRejoining(membership.code) {
                            TeamRejoinNoteView(membership: membership, alignment: .center, hasCaptainRequestButton: hasCaptainRequestButton)
                        } else {
                            Text("\(membership.captainName ?? String(localized: "The captain")) needs to let you in. They'll see your request next time they open Match Tracks.")
                        }
                        Text("Invite code \(membership.codeToShare)").monospaced()
                        if let held = uploads.heldMessage(for: membership) { HeldMatchesNote(message: held) }
                        // A captain of another team has a badge on the Team tab, and this screen is where they land.
                        CaptainRecoveryElsewhereSection(viewedTeam: membership.code, isInList: false)
                    }
                } actions: {
                    VStack(spacing: 12) {
                        Button { check() } label: {
                            if isChecking {
                                ProgressView().frame(minWidth: 200)
                            } else {
                                Text("Check Again").frame(minWidth: 200)
                            }
                        }
                        .buttonStyle(.prominentAction)
                        .disabled(isChecking)
                        if hasCaptainRequestButton {
                            Button("I Was This Team's Captain") { isAskingAsCaptain = true }
                                .buttonStyle(.bordered)
                        }
                        Button("Cancel Request", role: .destructive) { environment.leaveTeam(membership.code) }
                            .buttonStyle(.bordered)
                    }
                    .controlSize(.large)
                }
            }
            .canvasBackground()
            .scrollsWhenTall()
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $isAskingAsCaptain) { CaptainRequestView(teamCode: membership.code) }
        }
    }

    private func check() {
        isChecking = true
        Task {
            await TeamService.refreshWaitingTeams()
            isChecking = false
        }
    }
}
