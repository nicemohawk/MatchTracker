// TeamSetup.swift
// MatchTracker

import SwiftUI
import MatchTrackerKit

// MARK: - Join

/// Joining by pasted invite, typed code, or a link that has already been opened.
struct TeamJoinSheet: View {
    var invite: TeamInvite?

    @EnvironmentObject private var settings: SettingsStore
    /// Followed so that this screen changes when a waiting deletion ends.
    @EnvironmentObject private var uploads: UploadService
    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.dismiss) private var dismiss

    @State private var pasted = ""
    @State private var playerName = ""
    @State private var wearsTeamColor = true
    @State private var isJoining = false
    @State private var problem: String?
    /// A captain's message pasted where invites go.
    @State private var confirming: CaptainRequestLink?

    private var joining: TeamInvite? { invite ?? TeamInvite(pasted: pasted) }
    private var trimmedPlayerName: String { playerName.trimmingCharacters(in: .whitespaces) }

    var body: some View {
        if TeamService.isAvailable {
            joinForm
        } else {
            TeamsUnavailableView()
        }
    }

    private var joinForm: some View {
        NavigationStack {
            Form {
                Section {
                    if let invite {
                        Text(invite.name ?? String(localized: "Team \(invite.code)")).font(.name(.title3))
                        LabeledContent("Invite code", value: invite.code)
                        if let captain = invite.captain { LabeledContent("Captain", value: captain) }
                    } else {
                        TextField("Invite code or invite message", text: $pasted, axis: .vertical)
                            .lineLimit(1...4)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        PasteButton(payloadType: String.self) { strings in
                            Task { @MainActor in pasted = strings.first ?? pasted }
                        }
                    }
                } footer: {
                    if let name = joining?.name, invite == nil {
                        Text("You're joining \(name).")
                    } else if !pasted.isEmpty && joining == nil {
                        Text("That doesn't look like a team code. Codes are letters and numbers, with no spaces.")
                    } else if invite != nil {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Opened from a link. Check the code with your captain.")
                            Text("Names are as the invite has them. Join only if the code is one a teammate gave you.")
                        }
                    } else {
                        Text("Ask a teammate to send you an invite from their Team tab.")
                    }
                }
                if let kit = joining?.kit, kit != settings.kitID {
                    Section {
                        Toggle("Wear the Team’s Color", isOn: $wearsTeamColor)
                        LabeledContent("Color") {
                            RoundedRectangle(cornerRadius: 6)
                                .fill(Color(cgColor: (KitColors(id: kit) ?? .current).cloth.cgColor))
                                .frame(width: 44, height: 28)
                                .accessibilityLabel(KitColors.title(of: kit))
                        }
                    } footer: {
                        Text("You can change it any time in Settings.")
                    }
                }
                if let problem {
                    Section {
                        Text(problem).foregroundStyle(.red)
                        RegistrationTryAgainButton()
                    }
                }
                TeamPlayerNameSection(name: $playerName)
                TeamSharingSection()
            }
            .navigationTitle("Join a Team")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if isJoining {
                        ProgressView().accessibilityLabel("Joining")
                    } else {
                        Button("Join", action: join).disabled(joining == nil || trimmedPlayerName.isEmpty)
                    }
                }
            }
            .onAppear { playerName = settings.playerName }
            .onChange(of: pasted) { _, text in confirming = CaptainRequestLink(pasted: text) }
            .sheet(item: $confirming, onDismiss: { pasted = "" }) { ConfirmCaptainView(link: $0) }
        }
    }

    private func join() {
        guard let joining else { return }
        problem = nil
        isJoining = true
        Task {
            defer { isJoining = false }
            var status = MembershipStatus.active
            var joining = joining
            var teamKey: String?
            do {
                // A code, or link, for a team already here opens it.
                if let existing = TeamMembership.matching(joining.code, in: settings.teamMemberships) {
                    settings.viewedTeam = existing.code
                    dismiss()
                    return
                }
                let result = try await TeamService.join(code: joining.code)
                // Kept under the server's key for the team, whatever was typed; the invite keeps the join code.
                teamKey = result.teamCode
                joining = TeamInvite(code: result.joinCode ?? joining.code, name: joining.name, captain: joining.captain, kit: joining.kit)
                switch result.outcome {
                case .joined: AnalyticsCenter.shared.record(.memberJoined)
                // Counted when the captain says yes.
                case .pending: status = .pending
                }
            } catch APIError.teamNotFound {
                problem = TeamService.explain(APIError.teamNotFound)
                return
            } catch APIError.joinDeclinedRecently {
                problem = TeamService.explain(APIError.joinDeclinedRecently(retryAfter: nil))
                return
            } catch where TeamJoinPlan.joinGotNoAnswer(error) {
                // No answer (offline, or the server didn't say): the team waits as pending, never as joined,
                // and the server hears later.
                status = .pending
            } catch {
                // An answer that isn't a join: no team is added here.
                problem = TeamService.explain(error)
                return
            }
            finishJoining(joining, teamCode: teamKey, status: status)
        }
    }

    private func finishJoining(_ joining: TeamInvite, teamCode: String?, status: MembershipStatus) {
        environment.joinTeam(joining, teamCode: teamCode, as: trimmedPlayerName, status: status)
        if wearsTeamColor, let kit = joining.kit.flatMap(KitColors.init), kit.id != settings.kitID { settings.wear(kit) }
        dismiss()
        settings.dressEverything()
    }
}

// MARK: - Create

/// Starting a team: a name, then the invite to send.
struct TeamCreateSheet: View {
    @EnvironmentObject private var settings: SettingsStore
    /// Followed so that this screen changes when a waiting deletion ends.
    @EnvironmentObject private var uploads: UploadService
    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.dismiss) private var dismiss

    @State private var teamName = ""
    @State private var playerName = ""
    @State private var created: TeamInvite?
    @State private var isCreating = false
    @State private var problem: String?
    /// One per attempt: sent again on every retry, so a lost answer never makes two teams.
    @State private var attemptKey = UUID()

    private var trimmedName: String { teamName.trimmingCharacters(in: .whitespaces) }
    private var trimmedPlayerName: String { playerName.trimmingCharacters(in: .whitespaces) }

    var body: some View {
        NavigationStack {
            if let created {
                TeamReadyView(invite: created, sendsAtOnce: true) { dismiss() }
            } else if TeamService.isAvailable {
                form
            } else {
                TeamsUnavailableContent { dismiss() }
            }
        }
        .onDisappear { settings.dressEverything() }
    }

    private var form: some View {
        Form {
            Section {
                TextField("Team name", text: $teamName)
                    .textInputAutocapitalization(.words)
                    .submitLabel(.go)
                    .onSubmit { if canStart { create() } }
            } footer: {
                Text("You're the captain. The invite is ready to send as soon as the team is.")
            }
            Section {
                NavigationLink { KitPickerView() } label: {
                    LabeledContent("Team Color", value: KitColors.title(of: settings.kitID))
                }
            } footer: {
                Text("The invite offers it to teammates too.")
            }
            if let problem {
                Section {
                    Text(problem).foregroundStyle(.red)
                    Button("Try Again", action: create)
                    RegistrationTryAgainButton()
                }
            }
            // Someone who has told the app their name is asked nothing more.
            if settings.playerName.trimmingCharacters(in: .whitespaces).isEmpty {
                TeamPlayerNameSection(name: $playerName)
            }
            TeamSharingSection()
        }
        .onChange(of: teamName) { attemptKey = UUID() }
        .navigationTitle("Start a Team")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                if isCreating {
                    ProgressView().accessibilityLabel("Starting your team")
                } else {
                    Button("Start", action: create).disabled(!canStart)
                }
            }
        }
        .onAppear {
            playerName = settings.playerName
            if teamName.isEmpty, !trimmedPlayerName.isEmpty { teamName = String(localized: "\(trimmedPlayerName)’s Team") }
        }
    }

    private var canStart: Bool { !trimmedName.isEmpty && !trimmedPlayerName.isEmpty }

    /// The server makes the team and picks its code; nothing exists here until it has.
    private func create() {
        guard !isCreating else { return }
        problem = nil
        isCreating = true
        let (name, playerName, key) = (trimmedName, trimmedPlayerName, attemptKey)
        Task {
            defer { isCreating = false }
            do {
                let made = try await TeamService.create(name: name, idempotencyKey: key)
                let invite = TeamInvite(code: made.joinCode, name: made.name ?? name, captain: playerName,
                                        kit: KitColors.isChosen ? KitColors.current.id : nil)
                environment.joinTeam(invite, teamCode: made.teamCode, as: playerName, startedHere: true)
                AnalyticsCenter.shared.record(.teamCreated)
                withAnimation { created = invite }
            } catch APIError.httpStatus(409) {
                // The team made by an earlier try is gone: this is a new attempt.
                attemptKey = UUID()
                problem = String(localized: "That team couldn't be started. Try again.")
            } catch {
                problem = TeamService.explain(error)
            }
        }
    }
}

/// The invite, the moment there's a team to invite people to.
struct TeamReadyView: View {
    let invite: TeamInvite
    /// Opens the share sheet as soon as the invite is on screen, for the captain who just made the team.
    var sendsAtOnce = false
    let onDone: () -> Void


    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                VStack(spacing: 8) {
                    Text("\(invite.name ?? String(localized: "Your team")) is ready").font(.name(.title))
                    Text("Send the invite to your team's group chat. Teammates tap the link, or paste the message in their Team tab.")
                        .foregroundStyle(.secondary)
                }
                VStack(spacing: 8) {
                    // Read out loud and typed in, so whole letters and no cut.
                    Text(invite.code)
                        .font(.system(.largeTitle, weight: .heavy).width(.expanded))
                        .monospaced()
                        .foregroundStyle(Theme.ivory)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 24)
                        .padding(.bottom, 34)
                        .background { Cloth() }
                        .textSelection(.enabled)
                        .accessibilityLabel("Invite code \(invite.code.map(String.init).joined(separator: " "))")
                    Text("Or read them the code").font(.subheadline).foregroundStyle(.secondary)
                }
                Text("Anyone with the code can join and see the team, so send it to people you play with.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            .padding(.horizontal, 20)
            .padding(.top, 32)
            .readableWidth(560)
        }
        .canvasBackground()
        .bottomActionBar {
            Button("Send Invite", action: sendInvite)
                .buttonStyle(.primaryAction)
        }
        .task { if sendsAtOnce { sendInvite() } }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("Done", action: onDone) }
        }
    }

    private func sendInvite() {
        InviteShareSheet.present(invite.message) { AnalyticsCenter.shared.record(.inviteSent) }
    }
}

/// The system share sheet, presented by UIKit so it looks and sizes as it does everywhere else,
/// with a way to hear that the invite really went: a cancelled sheet isn't `.inviteSent`.
@MainActor
private enum InviteShareSheet {
    static func present(_ message: String, onSent: @escaping () -> Void) {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        guard var top = scene?.keyWindow?.rootViewController else { return }
        while let presented = top.presentedViewController { top = presented }
        let controller = UIActivityViewController(activityItems: [message], applicationActivities: nil)
        controller.completionWithItemsHandler = { _, completed, _, _ in
            if completed { onSent() }
        }
        // iPad shows it as a popover, anchored near the Send Invite bar.
        controller.popoverPresentationController?.sourceView = top.view
        controller.popoverPresentationController?.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.maxY - 60, width: 0, height: 0)
        top.present(controller, animated: true)
    }
}

// MARK: - Unavailable

/// Teams need App Attest, which the Simulator and Macs don't have. Everything else works there.
struct TeamsUnavailableView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack { TeamsUnavailableContent { dismiss() } }
    }
}

struct TeamsUnavailableContent: View {
    /// Followed so that this screen changes when a waiting deletion ends.
    @EnvironmentObject private var uploads: UploadService
    let onCancel: () -> Void

    var body: some View {
        ContentUnavailableView {
            if TeamService.isWaitingForServerDeletion {
                Label("Teams are paused", systemImage: "person.3")
            } else {
                Label("Teams aren't available on this device", systemImage: "person.3")
            }
        } description: {
            if TeamService.isWaitingForServerDeletion {
                ServerDeletionHoldNotice()
            } else {
                Text("Teams need to check that this is a real iPhone running Match Tracks, and this device can't. Your matches and everything else still work.")
            }
        }
        .onAppear { uploads.refreshDeletionState() }
        .canvasBackground()
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: onCancel) }
        }
    }
}

// MARK: - Shared pieces

/// Where a new member's matches will go, and who sees what.
private struct TeamSharingSection: View {
    @EnvironmentObject private var settings: SettingsStore

    var body: some View {
        Section {
            NavigationLink("Who Sees What") { TeamPrivacyView() }
        } footer: {
            if let current = settings.team(settings.teamCode) {
                Text("New matches keep going to \(current.name ?? current.code). You can change that in Manage Team.")
            } else {
                Text("Matches you record from now on are shared with this team. Ones you've already played stay yours.")
            }
        }
    }
}

struct TeamPrivacyView: View {
    var body: some View {
        List {
            Group {
                Section("Your team sees") {
                    Text("Your name, exactly as you typed it")
                    Text("Minutes, distance, sprints, goals and assists")
                    Text("Your average position on the pitch in each match, for the team's formation. It's a spot on the pitch, not a place on a map")
                    Text("The date and start time of each match, and every event in it: the goals, cards, flags and notes you log, and the substitutions, half time, start and end the app detects")
                    Text("While you're playing: the clock, the score, your distance, and whether you're on the pitch")
                }
                Section {
                    Text("Heart rate or effort")
                    Text("Your route and heat map")
                    Text("Matches from before you joined, or after you leave")
                } header: {
                    Text("Your team doesn't see")
                } footer: {
                    Text("Your route is never sent to our server. Heart rate and effort are never sent.")
                }
                Section {
                    Text("On teams that require approval, the captain decides who joins. Open teams let in anyone with the invite code. Everyone on the team sees all of this. For a child, initials or a nickname are enough.")
                    Text("Leaving stops sharing, and what you've already shared stops showing in the team's season. Delete My Server Data in Settings removes it from our server.")
                }
            }
            .listRowBackground(Theme.surface)
        }
        .readableFormWidth()
        .canvasBackground()
        .navigationTitle("Who Sees What")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct TeamPlayerNameSection: View {
    @Binding var name: String

    var body: some View {
        Section {
            LabeledContent("Your name") {
                TextField("Name or initials", text: $name)
                    .textContentType(.name)
                    .multilineTextAlignment(.trailing)
            }
        } footer: {
            Text("Teammates see exactly this next to your matches.")
        }
    }
}

// MARK: - Manage

struct TeamManageSheet: View {
    let sharedName: String?
    /// Called with the team's code and the new captain's member id, before anything is read again.
    var handedOver: (String, String) -> Void = { _, _ in }
    /// Called with the member id of the request the captain has objected to, before anything is read again.
    var objectedToCaptainRecovery: (String) -> Void = { _ in }
    /// Reads the team again, wherever it is shown.
    var refreshTeam: () async -> Void = {}

    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var environment: AppEnvironment
    @EnvironmentObject private var uploads: UploadService
    @Environment(JoinApprovals.self) private var approvals
    @Environment(\.dismiss) private var dismiss

    /// The team this sheet is about; fields are saved to it even once another is on screen.
    @State private var code = ""
    @State private var teamName = ""
    @State private var playerName = ""
    @State private var captainName = ""
    /// As they were when the fields were filled. Joining from here can change them underneath.
    @State private var filledPlayerName = ""
    @State private var filledCaptainName = ""
    @State private var leaving: TeamMembership?
    @State private var page: Page?
    /// What the server says about this team, for the captain's settings. Nil until it has said.
    @State private var info: TeamInfo?
    @State private var joinPolicyProblem: String?

    private enum Page: String, Identifiable {
        case join, create
        var id: String { rawValue }
    }

    var body: some View {
        NavigationStack {
            Form {
                CaptainRecoveryNoticeSection(notice: CaptainRecoveryNotice(team: info, teamName: settings.teamName(code, sharedName: sharedName)),
                                             teamCode: code, onObjected: objected(to:), onRefresh: refreshInfo)
                    .id(code)
                teamSection
                TeamPlayerNameSection(name: $playerName)
                rolesSection
                if info?.isCaptain == true {
                    joinPolicySection
                    handOverSection
                }
                TeamSubscriptionSection(teamCode: code)
                sharingSection
                teamsSection
                Section {
                    NavigationLink("Who Sees What") { TeamPrivacyView() }
                    Button("Leave \(settings.teamName(code, sharedName: sharedName) ?? "Team")", role: .destructive) {
                        leaving = settings.team(code)
                    }
                }
            }
            .navigationTitle("Manage Team")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear(perform: fill)
            .task(id: code) {
                info = nil
                if !code.isEmpty {
                    let readCode = code
                    if let fresh = try? await TeamService.teamInfo(code: readCode), readCode == code {
                        info = fresh
                        approvals.noteRoster(fresh, code: readCode)
                    }
                }
            }
            .onChange(of: settings.viewedTeam) {
                save()
                fill()
            }
            .onDisappear(perform: save)
            .alert(
                "Leave \(leaving.map(title) ?? "this team")?",
                isPresented: Binding(get: { leaving != nil }, set: { if !$0 { leaving = nil } }),
                presenting: leaving
            ) { membership in
                Button("Leave Team", role: .destructive) { leave(membership) }
                Button("Cancel", role: .cancel) {}
            } message: { membership in
                Text(leavingMessage(membership))
            }
            .sheet(item: $page) { page in
                switch page {
                case .join: TeamJoinSheet()
                case .create: TeamCreateSheet()
                }
            }
        }
    }

    // MARK: Sections

    private var teamSection: some View {
        Section {
            LabeledContent("Team name") {
                TextField("Team name", text: $teamName)
                    .textInputAutocapitalization(.words)
                    .multilineTextAlignment(.trailing)
            }
            LabeledContent("Invite code") {
                Text(settings.inviteCode(code)).textSelection(.enabled)
            }
            ShareLink(item: settings.invite(code, sharedName: sharedName).message) {
                Text("Invite Teammates")
            }
        } footer: {
            Text("A new name shows on this device and on invites you send. Teammates who've already joined keep theirs.")
        }
    }

    private var rolesSection: some View {
        Section {
            LabeledContent("Captain") {
                TextField("Nobody", text: $captainName)
                    .textInputAutocapitalization(.words)
                    .multilineTextAlignment(.trailing)
            }
            Toggle("I coach this team", isOn: Binding(
                get: { settings.team(code)?.isCoach ?? false },
                set: { isCoach in settings.updateTeam(code) { $0.isCoach = isCoach } }))
        } footer: {
            Text("This name goes on invites you send. It doesn't change who the captain is. A team doesn't need a coach. Coaching puts playing time first on your own screen, and changes nothing for anyone else.")
        }
    }

    /// Only the captain sees this; the server refuses anybody else.
    private var joinPolicySection: some View {
        Section {
            Picker("New players", selection: Binding(
                get: { info?.joinPolicy ?? .open },
                set: setJoinPolicy)) {
                Text("Ask me first").tag(JoinPolicy.approval)
                Text("Anyone with the code").tag(JoinPolicy.open)
            }
        } footer: {
            if let joinPolicyProblem {
                Text(joinPolicyProblem).foregroundStyle(.red)
            } else {
                Text("Ask me first: each new player waits on your Team tab until you let them in. Anyone with the code: they join as soon as they use it.")
            }
        }
    }

    /// Only the captain sees this; the server refuses anybody else.
    private var handOverSection: some View {
        Section {
            NavigationLink("Make Someone Else Captain") {
                MakeCaptainView(teamCode: code, info: info, onHandedOver: handOver(_:to:), onRefresh: refreshInfo)
            }
        }
    }

    /// What the server has just done is shown at once; reading the team again only confirms it.
    private func handOver(_ teamCode: String, to newCaptain: MakeCaptain.Candidate) {
        settings.updateTeam(teamCode) { $0.captainName = newCaptain.name }
        if teamCode == code {
            info = info.map { MakeCaptain.afterHandingOver($0, to: newCaptain.memberID) }
            captainName = newCaptain.name ?? ""
            filledCaptainName = captainName
        }
        handedOver(teamCode, newCaptain.memberID)
    }

    private func objected(to memberID: String) {
        info = info.map { CaptainRecoveryObjection.applied(to: $0, memberID: memberID) }
        objectedToCaptainRecovery(memberID)
    }

    private func refreshInfo() async {
        let readCode = code
        if let fresh = try? await TeamService.teamInfo(code: readCode), readCode == code {
            info = fresh
            approvals.noteRoster(fresh, code: readCode)
        }
        await refreshTeam()
    }

    private func setJoinPolicy(_ policy: JoinPolicy) {
        let teamCode = code
        joinPolicyProblem = nil
        Task {
            do {
                try await TeamService.setJoinPolicy(policy, teamCode: teamCode)
                if teamCode == code { info?.joinPolicy = policy }
            } catch {
                joinPolicyProblem = TeamService.explain(error)
            }
        }
    }

    private var sharingSection: some View {
        Section {
            Picker("Share new matches with", selection: Binding(
                get: { settings.teamCode },
                set: {
                    settings.chooseTeam($0)
                    environment.settingsChanged()
                })) {
                ForEach(settings.teamMemberships.filter { !$0.isPending }) { Text(title($0)).tag($0.code) }
                Text("Nobody").tag("")
            }
        } footer: {
            Text("You can see your teams either way. If you choose Nobody during a match, the finished match isn't sent to your team and can't be shared later.")
        }
    }

    private var teamsSection: some View {
        Section("Your teams") {
            ForEach(settings.teamMemberships) { membership in
                teamRow(membership)
            }
            Button("Join Another Team") { page = .join }
            Button("Start a Team") { page = .create }
        }
    }

    private func teamRow(_ membership: TeamMembership) -> some View {
        let isCurrent = membership.code == code
        return Button {
            settings.viewedTeam = membership.code
        } label: {
            HStack {
                VStack(alignment: .leading) {
                    Text(title(membership))
                    if settings.needsRejoining(membership.code) {
                        Text(TeamRejoinNote.note(for: membership, playerName: settings.playerName).text)
                            .font(.footnote).foregroundStyle(.secondary)
                    } else if membership.isPending {
                        Text("Waiting for the captain").font(.footnote).foregroundStyle(.secondary)
                    } else if membership.name == nil {
                        Text("Invite code \(membership.codeToShare)").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if isCurrent {
                    Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(Theme.turf)
                }
            }
            .contentShape(Rectangle())
        }
        .tint(.primary)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
        .swipeActions {
            Button("Leave", role: .destructive) { leaving = membership }
        }
    }

    private func title(_ membership: TeamMembership) -> String {
        if let name = membership.name, !name.isEmpty { return name }
        return (membership.code == code ? sharedName : nil) ?? String(localized: "Team \(membership.codeToShare)")
    }

    private func leavingMessage(_ membership: TeamMembership) -> String {
        let next = membership.code == settings.teamCode ? settings.teamMemberships.first { $0.code != membership.code } : nil
        let sharing = next.map { String(localized: "Your new matches will go to \(title($0)) instead.") } ?? String(localized: "Your new matches won't be shared with them.")
        let base = String(localized: "\(sharing) Matches you've already shared stop showing in the team's season. The team carries on without you. You can rejoin with the code.")
        let waiting = uploads.waitingMatchCount(for: membership)
        guard waiting > 0 else { return base }
        return base + " " + String(localized: "\(waiting) matches waiting to be sent won't be sent. They stay in your match history.")
    }

    // MARK: Actions

    private func fill() {
        code = settings.viewedTeam
        teamName = settings.teamName(code, sharedName: sharedName) ?? ""
        playerName = settings.playerName
        captainName = settings.team(code)?.captainName ?? ""
        filledPlayerName = playerName.trimmingCharacters(in: .whitespaces)
        filledCaptainName = captainName.trimmingCharacters(in: .whitespaces)
    }

    /// Saved once, on the way out, so half-typed names never reach the watch.
    private func save() {
        guard settings.team(code) != nil else { return }
        let newTeamName = teamName.trimmingCharacters(in: .whitespaces)
        let newPlayerName = playerName.trimmingCharacters(in: .whitespaces)
        let newCaptain = captainName.trimmingCharacters(in: .whitespaces)
        if newCaptain != filledCaptainName, newCaptain != settings.team(code)?.captainName ?? "" {
            settings.updateTeam(code) { $0.captainName = newCaptain.isEmpty ? nil : newCaptain }
        }
        if !newTeamName.isEmpty && newTeamName != settings.teamName(code, sharedName: sharedName) {
            settings.updateTeam(code) { $0.name = newTeamName }
        }
        // A team knows a player by their name, so there's always one.
        if !newPlayerName.isEmpty, newPlayerName != filledPlayerName, newPlayerName != settings.playerName {
            settings.rename(player: newPlayerName)
            environment.settingsChanged()
        }
    }

    private func leave(_ membership: TeamMembership) {
        let isCurrent = membership.code == code
        environment.leaveTeam(membership.code)
        if isCurrent { dismiss() }
    }
}
