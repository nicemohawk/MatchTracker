// TeamSafetyViews.swift
// MatchTracker

import SwiftUI
import MatchTrackerKit

// MARK: - What's being reported

struct ReportDraft: Identifiable {
    let id = UUID()
    let target: ReportTarget
    let teamCode: String
    /// What the sheet says is being reported.
    let subject: String
}

extension ReportReason {
    var title: String {
        switch self {
        case .offensive: return String(localized: "It's offensive or abusive")
        case .spam: return String(localized: "It's spam")
        case .impersonation: return String(localized: "It's pretending to be someone")
        case .other: return String(localized: "Something else")
        }
    }
}

// MARK: - Row actions

/// Report and block, for anything on the team that somebody else wrote: a long press, a swipe where
/// the row has room, and VoiceOver actions. Your own rows can't be reported or blocked, but a note
/// somebody added to your event still can.
private struct TeamSafetyActions: ViewModifier {
    let teamCode: String
    let name: String
    let memberID: String?
    let event: TeamEvent?
    let summary: String?
    let allowsSwipe: Bool

    @EnvironmentObject private var settings: SettingsStore
    @State private var draft: ReportDraft?
    @State private var isConfirmingBlock = false

    private var isMe: Bool { settings.isMe(name) }
    private var note: String? { event?.coachLabel.flatMap { $0.isEmpty ? nil : $0 } }

    func body(content: Content) -> some View {
        let base = content
            .contextMenu { actions }
            .accessibilityActions { actions }
        // A row that has swipe actions of its own gets none here: a second set on the same edge would displace them.
        Group {
            if allowsSwipe {
                base.swipeActions(edge: .trailing, allowsFullSwipe: false) { actions }
            } else {
                base
            }
        }
            .sheet(item: $draft) { ReportSheet(draft: $0) }
            .confirmationDialog(String(localized: "Block \(name)?"), isPresented: $isConfirmingBlock, titleVisibility: .visible) {
                Button("Block", role: .destructive) {
                    TeamSafetyStore.shared.block(name: name, memberID: memberID, teamCode: teamCode)
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(BlockWording.afterBlocking(name))
            }
    }

    @ViewBuilder private var actions: some View {
        if !isMe {
            if let event {
                Button("Report…", systemImage: "flag") {
                    draft = ReportDraft(target: .matchEvent(event.id), teamCode: teamCode, subject: summary ?? name)
                }
            } else {
                Button("Report…", systemImage: "flag") {
                    draft = ReportDraft(target: .teamMember(memberID: memberID, name: name), teamCode: teamCode, subject: name)
                }
            }
        }
        if let event, let note {
            Button("Report Note…", systemImage: "flag") {
                draft = ReportDraft(target: .coachAnnotation(event.id), teamCode: teamCode, subject: note)
            }
        }
        if !isMe {
            if let blocked = TeamSafetyStore.shared.blockList.entry(name: name, memberID: memberID, teamCode: teamCode) {
                Button("Unblock \(name)", systemImage: "hand.raised.slash") { TeamSafetyStore.shared.unblock(blocked) }
            } else {
                Button("Block \(name)", systemImage: "hand.raised") { isConfirmingBlock = true }
                    .tint(.red)
            }
        }
    }
}

extension View {
    /// Report and block for a teammate's row. Pass the event for an event row, so its note can be reported too.
    func teamSafety(teamCode: String, name: String, memberID: String?, event: TeamEvent? = nil, summary: String? = nil,
                    allowsSwipe: Bool = true) -> some View {
        modifier(TeamSafetyActions(teamCode: teamCode, name: name, memberID: memberID, event: event, summary: summary,
                                   allowsSwipe: allowsSwipe))
    }
}

// MARK: - The report sheet

struct ReportSheet: View {
    let draft: ReportDraft

    @Environment(\.dismiss) private var dismiss
    @State private var reason: ReportReason = .offensive
    @State private var note = ""
    @State private var phase: Phase = .writing

    private enum Phase: Equatable {
        case writing, sending, sent
        case failed(String)
    }

    var body: some View {
        NavigationStack {
            Group {
                if phase == .sent {
                    ContentUnavailableView("Thanks. We'll look at it.", systemImage: "checkmark.circle")
                } else {
                    form
                }
            }
            .navigationTitle("Report")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(phase == .sent ? "Done" : "Cancel") { dismiss() }
                }
                if phase != .sent {
                    ToolbarItem(placement: .confirmationAction) {
                        if phase == .sending {
                            ProgressView()
                        } else {
                            Button("Send") { send() }
                        }
                    }
                }
            }
            .sensoryFeedback(.success, trigger: phase == .sent)
        }
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled(phase == .sending)
    }

    private var form: some View {
        Form {
            Section("You're reporting") {
                Text(draft.subject)
            }
            Section("What's wrong?") {
                Picker("What's wrong?", selection: $reason) {
                    ForEach(ReportReason.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
            Section("Anything else? (optional)") {
                TextField("Tell us more", text: $note, axis: .vertical)
                    .lineLimit(3...6)
            }
            if case .failed(let message) = phase {
                Section {
                    Label(message, systemImage: "exclamationmark.triangle")
                    Button("Try Again") { send() }
                }
            }
            Section {
                Link("Contact Support", destination: LegalLinks.support)
            }
        }
        .disabled(phase == .sending)
    }

    private func send() {
        phase = .sending
        Task {
            do {
                try await TeamSafetyStore.shared.report(draft.target, teamCode: draft.teamCode, reason: reason, note: note)
                phase = .sent
            } catch {
                phase = .failed(TeamSafetyStore.explain(error))
            }
        }
    }
}

// MARK: - Blocked people

/// What blocking and unblocking say will happen. Only what is true on the team being looked at, so
/// they hold whether or not the server hides the same person on other teams.
enum BlockWording {
    static func afterBlocking(_ name: String) -> String { String(localized: "You won't see \(name) on this team. They aren't told.") }
    static func afterUnblocking(_ name: String) -> String { String(localized: "You'll see \(name) again.") }
    static var teamFooter: String { String(localized: "You won't see them on this team.") }
}

/// Who this device has blocked on a team, with a way back.
struct TeamBlockedSection: View {
    let teamCode: String

    var body: some View {
        let blocked = TeamSafetyStore.shared.blockList.entries(inTeam: teamCode)
        if !blocked.isEmpty {
            Section {
                ForEach(blocked) { member in
                    let name = member.displayName ?? String(localized: "A teammate")
                    LabeledContent(name) {
                        Button("Unblock") { TeamSafetyStore.shared.unblock(member) }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Unblock \(name)")
                    }
                }
            } header: {
                Text("Blocked")
            } footer: {
                Text(BlockWording.teamFooter)
            }
        }
    }
}

/// Everyone this device has blocked, one row per person, under Settings › Privacy.
struct BlockedPeopleView: View {
    private var store: TeamSafetyStore { .shared }
    /// Kept as it was when asked, so the question still reads if the row goes while it is on screen.
    @State private var unblocking: BlockedPerson?

    var body: some View {
        let people = store.blockList.people()
        List {
            if let notice = store.unreadableNotice {
                Section {
                    switch notice {
                    case .serverBlocksStillHidden:
                        Text("Match Tracks couldn't read the blocks saved on this iPhone. The blocks our server has still work.")
                    case .justUnreadable:
                        Text("Match Tracks couldn't read your saved blocks.")
                    }
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
            if people.isEmpty {
                ContentUnavailableView("No one is blocked", systemImage: "hand.raised")
            }
            ForEach(people) { person in
                let name = person.name ?? String(localized: "Blocked player")
                LabeledContent {
                    Button("Unblock") { unblocking = person }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Unblock \(name)")
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(name)
                        if person.name == nil, let date = person.date {
                            Text(date.formatted(date: .abbreviated, time: .omitted))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle("Blocked People")
        .onDisappear { store.unreadableNoticeWasSeen() }
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(unblocking.map { String(localized: "Unblock \($0.name ?? String(localized: "this player"))?") } ?? "",
                            isPresented: .init(get: { unblocking != nil }, set: { if !$0 { unblocking = nil } }),
                            titleVisibility: .visible, presenting: unblocking) { person in
            Button("Unblock") { store.unblock(person) }
            Button("Cancel", role: .cancel) {}
        } message: { person in
            Text(BlockWording.afterUnblocking(person.name ?? String(localized: "them")))
        }
    }
}
