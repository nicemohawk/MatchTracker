// OnboardingView.swift
// MatchTracker
//
// First run: a birth month and year question (skipped once answered), what you get, the one
// permission it needs, your first match, and one or two optional questions. Shown once, gated by
// `@AppStorage("hasOnboarded")`.

import SwiftUI
import StoreKit
import MatchTrackerKit

struct OnboardingView: View {
    @AppStorage("hasOnboarded") private var hasOnboarded = false

    @EnvironmentObject private var environment: AppEnvironment
    @EnvironmentObject private var settings: SettingsStore
    @Environment(BacklogImporter.self) private var importer
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum Step: Int { case age, payoff, health, firstMatch, watchQuestion, acquisition }
    @State private var step = SettingsStore.shared.isThirteenOrOver == nil ? Step.age : Step.payoff
    /// Held only while the question is on screen. Never saved: only the answer to "13 or over?" is.
    @State private var birthMonth: Int?
    @State private var birthYear: Int?
    @State private var isBetaBuild = false
    @State private var isRequestingHealth = false
    @State private var isImporting = false
    @State private var importFailed = false
    private static let top = "top"

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                Group {
                    switch step {
                    case .age: AgeQuestionPage(birthMonth: $birthMonth, birthYear: $birthYear)
                    case .payoff: PayoffPage()
                    case .health: HealthPage()
                    case .firstMatch: FirstMatchPage(isImporting: isImporting)
                    case .watchQuestion: WatchAllowedQuestionPage(answer: answerWatchAllowed)
                    case .acquisition: AcquisitionQuestionPage(answer: answerAcquisition)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.top, 24)
                .padding(.bottom, 16)
                .readableWidth(560)
                .id(Self.top)
            }
            // Progress shows at the top, which may be a long way up at large text sizes.
            .onChange(of: isImporting) { scroll.scrollTo(Self.top, anchor: .top) }
        }
        .id(step)
        .transition(.opacity)
        .scrollBounceBehavior(.basedOnSize)
        // Keeps text from scrolling under the clock.
        .safeAreaInset(edge: .top, spacing: 0) {
            Theme.background.frame(height: 1).background(Theme.background.ignoresSafeArea(edges: .top))
        }
        .bottomActionBar { actions }
        .overlay {
            if settings.isUnderThirteen {
                AgeBlockedView().background(Theme.background.ignoresSafeArea())
            }
        }
        .background(Theme.background.ignoresSafeArea())
        .tint(Theme.turf)
        .sensoryFeedback(.selection, trigger: step)
        .task { isBetaBuild = await BetaBuild.isTestFlight() }
        .sensoryFeedback(.success, trigger: importer.summary) { _, summary in summary?.cancelled == false }
        .alert("Couldn’t Import", isPresented: $importFailed) {
            Button("Try Again", action: importHistory)
            Button("Not Now", role: .cancel) {}
        } message: {
            Text("MatchTracker couldn’t read your workouts from Health. You can import them later from Settings.")
        }
    }

    // MARK: Actions

    private var actions: some View {
        VStack(spacing: 4) {
            switch step {
            case .age:
                Button("Continue", action: answerAge)
                    .buttonStyle(.primaryAction)
                    .disabled(birthMonth == nil || birthYear == nil)
            case .payoff:
                Button("Continue") { advance(to: .health) }
                    .buttonStyle(.primaryAction)
            case .health:
                Button("Continue", action: connectHealth)
                    .buttonStyle(.primaryAction)
                    .disabled(isRequestingHealth)
            case .firstMatch:
                firstMatchActions
            case .watchQuestion:
                Button("Skip") { advance(to: .acquisition) }
                    .frame(maxWidth: .infinity, minHeight: 44)
            case .acquisition:
                Button("Skip", action: finish)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
        }
    }

    @ViewBuilder
    private var firstMatchActions: some View {
        if importer.summary != nil || importer.pendingCount == 0 {
            Button("Done", action: finishMatchPage).buttonStyle(.primaryAction)
        } else if isImporting {
            Button("Continue While Importing", action: finishMatchPage).buttonStyle(.primaryAction)
        } else {
            Button(importer.pendingCount == 1 ? "Import 1 Match" : "Import \(importer.pendingCount) Matches",
                   action: importHistory)
                .buttonStyle(.primaryAction)
            Button("Not Now", action: finishMatchPage)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
    }

    private func answerAge() {
        guard let birthMonth, let birthYear else { return }
        settings.answerAge(birthMonth: birthMonth, birthYear: birthYear)
        self.birthMonth = nil
        self.birthYear = nil
        if settings.isThirteenOrOver == true { advance(to: .payoff) }
    }

    private func advance(to next: Step) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) { step = next }
    }

    private func connectHealth() {
        isRequestingHealth = true
        Task {
            // Onward either way: iOS doesn't say whether reading was allowed, and the app works
            // from the watch regardless.
            try? await environment.matches.healthKit.requestAuthorization(userInitiated: true)
            await importer.scan()
            isRequestingHealth = false
            advance(to: .firstMatch)
        }
    }

    private func importHistory() {
        isImporting = true
        Task {
            await importer.importAll(includeDisguisedRuns: false)
            isImporting = false
            importFailed = importer.summary == nil
        }
    }

    /// The two questions come after the match page; the first is for beta builds only.
    private func finishMatchPage() {
        advance(to: isBetaBuild ? .watchQuestion : .acquisition)
    }

    // Only for people 13 and over, who are the only ones analytics runs for.
    private func answerWatchAllowed(_ answer: WatchAllowedAnswer) {
        if settings.isThirteenOrOver == true {
            AnalyticsCenter.shared.record(.watchAllowedAnswered(answer: answer.rawValue))
        }
        advance(to: .acquisition)
    }

    private func answerAcquisition(_ source: AcquisitionSource) {
        if settings.isThirteenOrOver == true {
            AnalyticsCenter.shared.record(.acquisitionAnswered(source: source.rawValue))
        }
        finish()
    }

    private func finish() {
        hasOnboarded = true
        AnalyticsCenter.shared.record(.onboardingCompleted)
        settings.dressEverything()
        Task { await environment.matches.refresh() }
    }
}

// MARK: - 0. Age

/// Asks for a birth month and year, once, and says nothing about why beyond setting things up. The
/// answer is used for the over-or-under check and then dropped.
struct AgeQuestionPage: View {
    @Binding var birthMonth: Int?
    @Binding var birthYear: Int?

    private let years = AgeGate.birthYears(currentYear: Calendar.current.component(.year, from: Date()))

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            Image(systemName: "calendar")
                .font(.system(size: 64))
                .foregroundStyle(Theme.turf)
                .accessibilityHidden(true)
            OnboardingHeading(title: String(localized: "When were you born?"),
                              detail: String(localized: "Used to set up Match Tracks for you."))
            HStack(spacing: 0) {
                Picker("Month", selection: $birthMonth) {
                    Text("Month").tag(Int?.none)
                    ForEach(Array(Calendar.current.monthSymbols.enumerated()), id: \.offset) { index, name in
                        Text(name).tag(Int?.some(index + 1))
                    }
                }
                Picker("Year", selection: $birthYear) {
                    Text("Year").tag(Int?.none)
                    ForEach(years, id: \.self) { year in
                        Text(String(year)).tag(Int?.some(year))
                    }
                }
            }
            .pickerStyle(.wheel)
            .frame(maxWidth: .infinity)
        }
    }
}

/// For existing players, who haven't been asked yet. Can't be swiped away.
struct AgeQuestionSheet: View {
    @EnvironmentObject private var settings: SettingsStore
    @State private var birthMonth: Int?
    @State private var birthYear: Int?

    var body: some View {
        ScrollView {
            AgeQuestionPage(birthMonth: $birthMonth, birthYear: $birthYear)
                .padding(24)
                .readableWidth(560)
        }
        .scrollBounceBehavior(.basedOnSize)
        .bottomActionBar {
            Button("Continue") {
                if let birthMonth, let birthYear { settings.answerAge(birthMonth: birthMonth, birthYear: birthYear) }
            }
            .buttonStyle(.primaryAction)
            .disabled(birthMonth == nil || birthYear == nil)
        }
        .background(Theme.background.ignoresSafeArea())
        .tint(Theme.turf)
        .interactiveDismissDisabled()
    }
}

/// Shown instead of the app to anyone under 13. Plain and final; nothing is collected or sent.
struct AgeBlockedView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            Spacer()
            Image(systemName: "heart")
                .font(.system(size: 64))
                .foregroundStyle(Theme.turf)
                .accessibilityHidden(true)
            OnboardingHeading(title: String(localized: "Match Tracks isn’t available for your age yet."),
                              detail: "")
            Spacer()
            Spacer()
        }
        .padding(.horizontal, 24)
        .readableWidth(560)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - 1. What you get

private struct PayoffPage: View {
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    /// As big as it can be with the words still on screen.
    private var pictureHeight: CGFloat {
        if dynamicTypeSize.isAccessibilitySize || verticalSizeClass == .compact { return 240 }
        return horizontalSizeClass == .regular ? 560 : 360
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            HeatPitch(heat: ExampleMatch.heat)
                .id(settings.kitID)
                .aspectRatio(HeatPitch.aspectRatio(for: .standard), contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                .frame(height: pictureHeight)
                .accessibilityLabel("Example heat map. A right winger, mostly along the right side in the attacking half.")
                .frame(maxWidth: .infinity)
            OnboardingHeading(title: String(localized: "See where you played"),
                              detail: String(localized: "Records your match, score and events, with your heat map."))
            KitRow()
            Text(Self.agreement)
                .font(.footnote)
                .foregroundStyle(Theme.secondaryLabel)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private static let agreement: AttributedString = {
        var text = AttributedString(localized: "By continuing you agree to the Terms of Use and Privacy Policy.",
                                    comment: "The phrases that become links must match the next two strings exactly")
        text.link(of: String(localized: "Terms of Use"), to: LegalLinks.termsOfUse, in: &text)
        text.link(of: String(localized: "Privacy Policy"), to: LegalLinks.privacyPolicy, in: &text)
        return text
    }()
}

private extension AttributedString {
    func link(of phrase: String, to url: URL, in text: inout AttributedString) {
        if let range = text.range(of: phrase) { text[range].link = url }
    }
}

/// The kits in one line. Choosing one is optional, and changes everything above it at once.
private struct KitRow: View {
    @EnvironmentObject private var settings: SettingsStore

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Your team’s color").font(.headline)
            ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    ForEach(KitColors.presets) { preset in
                        if let kit = KitColors(id: preset.id) {
                            let isWorn = settings.kitID == preset.id
                            Button { settings.wear(kit) } label: {
                                Circle()
                                    .fill(Color(cgColor: kit.cloth.cgColor))
                                    .overlay { Circle().strokeBorder(Theme.ivory.opacity(0.5), lineWidth: 1) }
                                    .frame(width: 36, height: 36)
                                    .frame(width: 48, height: 48)
                                    .overlay { if isWorn { Circle().strokeBorder(.primary, lineWidth: 3) } }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(preset.title)
                            .accessibilityAddTraits(isWorn ? .isSelected : [])
                        }
                    }
                }
            }
            .scrollIndicators(.hidden)
            .scrollClipDisabled()
            .sensoryFeedback(.selection, trigger: settings.kitID)
        }
    }
}

/// Title and one paragraph, the same on every page.
private struct OnboardingHeading: View {
    let title: String
    let detail: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.name(.title)).accessibilityAddTraits(.isHeader)
            if !detail.isEmpty { Text(detail).font(.title3).foregroundStyle(Theme.secondaryLabel) }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A right winger's match, for the first screen to show what a match looks like.
enum ExampleMatch {
    static let heat: PitchHeat = {
        let columns = PitchHeat.defaultColumns, rows = PitchHeat.defaultRows
        // x across (0 left), y up the field (0 own goal), spread and weight, in field fractions.
        let spots: [(x: Double, y: Double, spread: Double, weight: Double)] = [
            (0.82, 0.70, 0.08, 1.0), (0.75, 0.57, 0.09, 0.8), (0.86, 0.47, 0.07, 0.65), (0.66, 0.82, 0.08, 0.7),
            (0.54, 0.88, 0.06, 0.5), (0.58, 0.64, 0.10, 0.45), (0.72, 0.30, 0.09, 0.4), (0.44, 0.50, 0.10, 0.25),
            (0.80, 0.18, 0.06, 0.3)
        ]
        let values = (0..<(columns * rows)).map { index -> Float in
            let x = (Double(index % columns) + 0.5) / Double(columns)
            let y = 1 - (Double(index / columns) + 0.5) / Double(rows)
            var total = 0.0
            for spot in spots {
                let dx = x - spot.x
                let dy = (y - spot.y) * 105 / 68
                let distance = dx * dx + dy * dy
                total += spot.weight * exp(-distance / (2 * spot.spread * spot.spread))
            }
            return Float(total)
        }
        return PitchHeat(columns: columns, rows: rows, values: values)
    }()
}

// MARK: - 2. Health

private struct HealthPage: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 28) {
            Image(systemName: "heart.fill")
                .font(.system(size: 64))
                .foregroundStyle(Theme.heart)
                .accessibilityHidden(true)
            OnboardingHeading(title: String(localized: "Connect Health"),
                              detail: String(localized: "Your matches are workouts in Apple Health. Match Tracks needs to see them to show them."))
            VStack(alignment: .leading, spacing: 20) {
                OnboardingRow(symbol: "eye", title: String(localized: "Reads your soccer"),
                              detail: String(localized: "Workouts, routes, distance, energy and heart rate."))
                OnboardingRow(symbol: "square.and.arrow.down", title: String(localized: "Saves your matches"),
                              detail: String(localized: "So the ones you record count in Health and Fitness."))
                OnboardingRow(symbol: "switch.2", title: String(localized: "Tap Turn On All"),
                              detail: String(localized: "On the next screen. Anything left off goes missing from your matches."))
            }
            Text("Your matches stay on your devices unless you join a team, which then sees the ones you record.")
                .font(.footnote)
                .foregroundStyle(Theme.secondaryLabel)
        }
    }
}

private struct OnboardingRow: View {
    let symbol: String
    let title: String
    let detail: String

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail).font(.body).foregroundStyle(Theme.secondaryLabel)
            }
            .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbol).foregroundStyle(Theme.turf)
        }
        .labelStyle(AlignedLabelStyle())
        .accessibilityElement(children: .combine)
    }
}

// MARK: - 3. First match

private struct FirstMatchPage: View {
    let isImporting: Bool
    @Environment(BacklogImporter.self) private var importer

    var body: some View {
        VStack(alignment: .leading, spacing: 32) {
            history
            VStack(alignment: .leading, spacing: 20) {
                Text("For your next match").font(.name(.title3)).accessibilityAddTraits(.isHeader)
                OnboardingRow(symbol: "applewatch", title: String(localized: "Wear it snug"),
                              detail: String(localized: "Above the wrist bone, so it can read your heart rate."))
                OnboardingRow(symbol: "shield", title: String(localized: "Check the rules"),
                              detail: String(localized: "Watch rules vary by league. Check with your league or referee. A covering wristband is often accepted."))
                OnboardingRow(symbol: "play", title: String(localized: "Start at kickoff"),
                              detail: String(localized: "Open Match Tracks on your watch and tap the match you’re playing. Your iPhone can stay in your bag."))
                OnboardingRow(symbol: "soccerball", title: String(localized: "Log goals when play stops"),
                              detail: String(localized: "End the match at the whistle and it shows up here."))
            }
        }
    }

    @ViewBuilder
    private var history: some View {
        if let summary = importer.summary {
            VStack(alignment: .leading, spacing: 4) {
                Text(summary.totalMatches.formatted()).heroNumeral().foregroundStyle(Theme.turf)
                Text(summary.totalMatches == 1 ? "match imported" : "matches imported").font(.name(.title3))
                if summary.fieldsCreated > 0 {
                    Text(summary.fieldsCreated == 1 ? "On 1 field" : "On \(summary.fieldsCreated) fields")
                        .font(.title3).foregroundStyle(Theme.secondaryLabel)
                }
            }
            .accessibilityElement(children: .combine)
        } else if importer.pendingCount > 0 {
            VStack(alignment: .leading, spacing: 4) {
                Text(importer.pendingCount.formatted()).heroNumeral().foregroundStyle(Theme.turf)
                Text(importer.pendingCount == 1 ? "match already in Health" : "matches already in Health")
                    .font(.name(.title3))
                if let earliest = importer.earliestDate {
                    Text("Going back to \(earliest.formatted(.dateTime.month(.wide).year())). Start with a history.")
                        .font(.title3).foregroundStyle(Theme.secondaryLabel)
                }
                if isImporting {
                    ProgressView(value: Double(importer.completed), total: Double(max(importer.total, 1)))
                        .tint(Theme.turf)
                        .padding(.top, 12)
                    Text("\(importer.completed) of \(importer.total)")
                        .font(.subheadline).monospacedDigit().foregroundStyle(Theme.secondaryLabel)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
        } else {
            OnboardingHeading(title: String(localized: "You’re ready"),
                              detail: String(localized: "No past matches turned up in Health, so your first one starts here. If you expected some, check Health in Settings."))
        }
    }
}

// MARK: - 4. Two quick questions

enum WatchAllowedAnswer: String, CaseIterable {
    case yes, no, notSure

    var title: String {
        switch self {
        case .yes: String(localized: "Yes")
        case .no: String(localized: "No")
        case .notSure: String(localized: "Not sure")
        }
    }
}

extension AcquisitionSource {
    var title: String {
        switch self {
        case .teammateInvite: String(localized: "Teammate invite")
        case .sharedPicture: String(localized: "Shared picture")
        case .appStoreSearch: String(localized: "App Store search")
        case .other: String(localized: "Other")
        }
    }
}

/// Beta builds only. Skippable.
private struct WatchAllowedQuestionPage: View {
    let answer: (WatchAllowedAnswer) -> Void

    var body: some View {
        OnboardingQuestion(title: String(localized: "Can you wear a watch in your matches?"),
                           options: WatchAllowedAnswer.allCases, optionTitle: \.title, answer: answer)
    }
}

private struct AcquisitionQuestionPage: View {
    let answer: (AcquisitionSource) -> Void

    var body: some View {
        OnboardingQuestion(title: String(localized: "How did you hear about Match Tracks?"),
                           options: AcquisitionSource.allCases, optionTitle: \.title, answer: answer)
    }
}

/// A question with big answers, one tap each.
private struct OnboardingQuestion<Option: Hashable>: View {
    let title: String
    let options: [Option]
    let optionTitle: (Option) -> String
    let answer: (Option) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            OnboardingHeading(title: title, detail: "")
            VStack(spacing: 12) {
                ForEach(options, id: \.self) { option in
                    Button { answer(option) } label: {
                        Text(optionTitle(option))
                            .font(.headline)
                            .frame(maxWidth: .infinity, minHeight: 56)
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.roundedRectangle(radius: 14))
                }
            }
        }
    }
}

/// Whether this is a TestFlight (or debug) build, where the beta-only question shows.
private enum BetaBuild {
    static func isTestFlight() async -> Bool {
        #if DEBUG
        return true
        #else
        // TestFlight builds report the sandbox environment.
        guard let transaction = try? await AppTransaction.shared else { return false }
        if case .verified(let appTransaction) = transaction { return appTransaction.environment == .sandbox }
        return false
        #endif
    }
}
