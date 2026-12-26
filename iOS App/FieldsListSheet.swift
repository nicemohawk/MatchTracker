// FieldsListSheet.swift
// MatchTracker

import SwiftUI
import MatchTrackerKit

/// Your fields, most played first, with anything just detected above them.
struct FieldsList: View {
    @Bindable var model: FieldsMapModel
    let detected: [DetectedField]
    let onSelect: (FieldModel) -> Void
    let onReview: (DetectedField) -> Void
    let onDetect: () -> Void

    @EnvironmentObject private var fields: FieldsModel
    @EnvironmentObject private var matches: MatchStore
    @EnvironmentObject private var settings: SettingsStore

    private var isWaitingForWatch: Bool { AppEnvironment.current?.connectivity.isWaitingForFields == true }

    var body: some View {
        List {
            if fields.hasUnseenLoss {
                Section {
                    if isWaitingForWatch {
                        Text("Some of your saved fields couldn’t be read. Open Match Tracks on your Apple Watch to bring back the ones it still has.")
                    } else {
                        Text("Some of your saved fields couldn’t be read. You can add them again here.")
                    }
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
            if fields.fields.isEmpty, detected.isEmpty {
                // A row rather than an overlay, so it scrolls at large text sizes.
                emptyState.listRowBackground(Color.clear)
            }
            if !detected.isEmpty {
                Section("Found in this view") {
                    ForEach(detected) { candidate in
                        Button { onReview(candidate) } label: {
                            FieldRow(title: String(localized: "Possible field"), rectangle: candidate.rectangle, isGuess: true)
                        }
                        .foregroundStyle(.primary)
                        .swipeActions {
                            Button("Dismiss", role: .destructive) { model.dismissed.insert(candidate.id) }
                        }
                    }
                }
            }
            if !fields.fields.isEmpty {
                Section {
                    ForEach(sortedFields, id: \.field.id) { entry in
                        Button { onSelect(entry.field) } label: {
                            FieldRow(title: entry.field.name.isEmpty ? String(localized: "Unnamed field") : entry.field.name,
                                     rectangle: entry.field.rectangle,
                                     matchCount: entry.matchCount,
                                     isGuess: entry.field.needsOutlineCheck,
                                     needsCheck: entry.field.needsOutlineCheck)
                        }
                        .foregroundStyle(.primary)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .contentMargins(.top, 8, for: .scrollContent)
        .onDisappear { fields.lossNoticeWasSeen() }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("No Fields Yet", systemImage: "sportscourt")
        } description: {
            Text("Play a match with GPS and its field appears here. You can also add one now.")
        } actions: {
            Button("Draw Corners") { model.isDrawing = true }
                .buttonStyle(.borderless)
                .frame(minHeight: 44)
            Button("Detect in This View", action: onDetect)
                .buttonStyle(.borderless)
                .frame(minHeight: 44)
                .disabled(model.isDetecting)
        }
    }

    private var sortedFields: [(field: FieldModel, matchCount: Int)] {
        fields.fields
            .map { ($0, matches.matchCount(at: $0)) }
            .sorted { ($0.1, $1.0.name) > ($1.1, $0.0.name) }
    }
}

/// One field: what it looks like, its name, how big it is and how often you've played there.
private struct FieldRow: View {
    let title: String
    let rectangle: OrientedRectangle
    var matchCount = 0
    var isGuess = false
    var needsCheck = false

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(spacing: 14))
        layout {
            FieldSatelliteImage(rectangle: rectangle, isGuess: isGuess)
                .frame(width: 84, height: 60)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                if dynamicTypeSize.isAccessibilitySize {
                    Text(size).font(.subheadline).foregroundStyle(Theme.secondaryLabel)
                    if matchCount > 0 {
                        Text(Self.matches(matchCount)).font(.subheadline).foregroundStyle(Theme.secondaryLabel)
                    }
                } else {
                    Text(matchCount > 0 ? "\(size) · \(Self.matches(matchCount))" : size)
                        .font(.subheadline)
                        .foregroundStyle(Theme.secondaryLabel)
                }
                if needsCheck {
                    Label("Check outline", systemImage: "exclamationmark.circle")
                        .font(.subheadline)
                        .foregroundStyle(Theme.secondaryLabel)
                        .labelStyle(.titleAndIcon)
                }
            }
            if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 0) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
    }

    private var size: String { MatchFormat.fieldSize(rectangle) }

    private var spoken: String {
        [title, MatchFormat.spokenFieldSize(rectangle),
         matchCount > 0 ? Self.matches(matchCount) : nil,
         needsCheck ? String(localized: "Check outline") : nil]
            .compactMap { $0 }.joined(separator: ", ")
    }

    private static func matches(_ count: Int) -> String {
        String(localized: "\(count) matches")
    }
}

extension MatchStore {
    /// How many matches were played on a field.
    func matchCount(at field: FieldModel) -> Int {
        playedDigests.filter { $0.fieldID == field.id }.count
    }
}
