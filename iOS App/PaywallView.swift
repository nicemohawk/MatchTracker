//
//  PaywallView.swift
//  MatchTracker
//

import SwiftUI
import StoreKit
import MatchTrackerKit

/// The subscription for one tier. StoreKit draws the price, terms and purchase; if the App Store can't be
/// reached, this says so and offers another go.
struct PaywallView: View {
    let entitlements: EntitlementStore
    var tier: EntitlementTier = .plus
    /// The team the paywall is for, so what is known of its roster can be counted.
    var teamCode: String?
    @Environment(\.dismiss) private var dismiss
    @State private var isLoading = false
    @State private var isRestoring = false
    @State private var restoreMessage: String?
    /// Whether this player captains a team. Team goes on a team, so without one there is nothing to sell.
    @State private var captainsATeam: Bool?
    @State private var hasAskedAboutCaptain = false
    @State private var isStartingTeam = false

    /// The roster as last loaded for the team, 0 and 0 when it hasn't been. Every upload comes from a watch,
    /// so anyone with a match recorded has used one.
    private var teamPaywallEvent: AnalyticsEvent {
        let players = teamCode.flatMap { TeamCache.load($0) }?.season.players ?? []
        return .teamPaywallViewed(rosterSize: players.count,
                                  membersWithWatchMatches: players.filter { $0.matchesPlayed > 0 }.count)
    }

    private var products: [Product] { tier == .team ? entitlements.teamProducts : entitlements.plusProducts }

    var body: some View {
        NavigationStack {
            content
                .background(Theme.background.ignoresSafeArea())
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close", systemImage: "xmark") { dismiss() }
                            .tint(.primary)
                    }
                }
        }
        .tint(Theme.turf)
        .task {
            AnalyticsCenter.shared.record(tier == .team ? teamPaywallEvent : .paywallViewed)
            if tier == .team { captainsATeam = await entitlements.captainsATeam() }
            hasAskedAboutCaptain = true
            if products.isEmpty { await load() }
        }
        .sheet(isPresented: $isStartingTeam) { TeamCreateSheet() }
        .onChange(of: entitlements.tier) { _, held in
            if held >= tier { dismiss() }
        }
        .alert("Restore Purchases", isPresented: .init(get: { restoreMessage != nil },
                                                       set: { if !$0 { restoreMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(restoreMessage ?? "")
        }
    }

    @ViewBuilder
    private var content: some View {
        if tier == .team, !hasAskedAboutCaptain {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if tier == .team, captainsATeam == false {
            startATeam
        } else if !products.isEmpty {
            store(products)
        } else if isLoading {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            unavailable
        }
    }

    // MARK: Store

    private func store(_ products: [Product]) -> some View {
        // The yearly plan comes first, and is the one that's chosen to begin with.
        SubscriptionStoreView(subscriptions: products) {
            Pitch(tier: tier)
        }
        .subscriptionStoreControlStyle(.prominentPicker)
        .subscriptionStoreButtonLabel(.multiline)
        .inAppPurchaseOptions { _ in entitlements.purchaseOptions() }
        .storeButton(.visible, for: .restorePurchases)
        .storeButton(.hidden, for: .cancellation)
        .modifier(LegalPolicies())
        .onInAppPurchaseCompletion { _, result in
            if case .success(.success(let verification)) = result, case .verified(let transaction) = verification {
                await transaction.finish()
                entitlements.record(transaction)
            }
            await entitlements.refreshEntitlements()
        }
        .tint(Theme.turf)
    }

    // MARK: No team to put Team on

    private var startATeam: some View {
        ScrollView {
            VStack(spacing: 28) {
                Pitch(tier: tier)
                Text("Team goes on a team you captain. Start a team, or ask your captain.")
                    .font(.headline)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 24)
            .readableWidth(560)
        }
        .bottomActionBar {
            Button("Start a Team") { isStartingTeam = true }
                .buttonStyle(.primaryAction)
        }
    }

    // MARK: Unavailable

    private var unavailable: some View {
        ScrollView {
            VStack(spacing: 28) {
                Pitch(tier: tier)
                VStack(spacing: 8) {
                    Text("Not available right now").font(.headline)
                    Text("Match Tracks couldn’t load the subscription from the App Store. Try again in a moment.")
                        .font(.subheadline)
                        .foregroundStyle(Theme.secondaryLabel)
                }
                .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 24)
            .readableWidth(560)
        }
        .bottomActionBar {
            VStack(spacing: 8) {
                Button("Try Again") { Task { await load() } }
                    .buttonStyle(.primaryAction)
                Button("Restore Purchases") { Task { await restore() } }
                    .frame(minHeight: 44)
                    .disabled(isRestoring)
            }
        }
    }

    private func load() async {
        isLoading = true
        await entitlements.loadProducts()
        isLoading = false
    }

    private func restore() async {
        isRestoring = true
        await entitlements.restorePurchases()
        isRestoring = false
        if entitlements.tier < tier { restoreMessage = String(localized: "There’s no subscription on this Apple Account.") }
    }
}

/// What the money buys, and what it doesn't.
private struct Pitch: View {
    let tier: EntitlementTier

    private var title: String { tier == .team ? String(localized: "Match Tracks Team") : String(localized: "Match Tracks Plus") }

    private var subtitle: String {
        tier == .team
            ? String(localized: "One subscription covers one team, for everyone on it.")
            : String(localized: "Start with 7 days free. Cancel any time.")
    }

    private var features: [(symbol: String, title: String, detail: String)] {
        tier == .team ? [
            ("dot.radiowaves.left.and.right", String(localized: "Live match view"), String(localized: "Follow who’s on and what’s happening, as it happens.")),
            ("person.2.crop.square.stack", String(localized: "Coach dashboard"), String(localized: "Playing time and load for every player.")),
            ("rectangle.3.group", String(localized: "Formation"), String(localized: "Set the shape and who plays where.")),
            ("square.and.pencil", String(localized: "Notes on moments"), String(localized: "Say what you saw on a goal or a flag. Your whole team can read it.")),
            ("checkmark.circle", String(localized: "Everything in Plus"), String(localized: "Trends, training load, key runs, clips and exports for you."))
        ] : [
            ("chart.line.uptrend.xyaxis", String(localized: "Season trends and personal bests"), String(localized: "See how you’re moving across the season.")),
            ("heart.text.square", String(localized: "Training load"), String(localized: "How hard each match was on you.")),
            ("figure.run", String(localized: "Run breakdown and key runs"), String(localized: "Every run, and the ones that mattered.")),
            ("video", String(localized: "Video clips"), String(localized: "Keep the moments from the sideline.")),
            ("square.and.arrow.up", String(localized: "Exports and replays"), String(localized: "GPX, CSV and TCX files, and a replay video to share."))
        ]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 8) {
                Text(title).font(.largeTitle.bold())
                Text(subtitle).font(.title3).foregroundStyle(Theme.secondaryLabel)
            }
            VStack(alignment: .leading, spacing: 18) {
                ForEach(features, id: \.title) { feature in
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(feature.title).font(.headline)
                            Text(feature.detail).font(.subheadline).foregroundStyle(Theme.secondaryLabel)
                        }
                    } icon: {
                        Image(systemName: feature.symbol).foregroundStyle(Theme.turf)
                    }
                    .labelStyle(AlignedLabelStyle())
                }
            }
            Text("Always free: recording, heat maps, scores and events, your match history, sharing, importing from Health, and joining or starting a team with its roster and leaderboard.")
                .font(.subheadline)
                .foregroundStyle(Theme.secondaryLabel)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 12)
    }
}

// MARK: - Gating

/// Shows `feature` as it is when it's unlocked. When it's locked, shows it as a preview of real content, hidden
/// behind a blur (a solid redaction when Reduce Transparency is on), with one button that opens the paywall.
/// Nothing is locked before the player's first match recorded with Match Tracks, or the team's first shared match for
/// a team's features.
private struct GatedPreview: ViewModifier {
    let feature: GatedFeature
    let teamCode: String?
    let lockedNote: LocalizedStringKey?
    @Environment(EntitlementStore.self) private var entitlements
    @EnvironmentObject private var matches: MatchStore
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.teamPaywall) private var teamPaywall
    @State private var showingPaywall = false

    private var isLocked: Bool {
        entitlements.isLocked(feature, teamCode: teamCode, matches: matches)
    }

    func body(content: Content) -> some View {
        if isLocked {
            content
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .modifier(Obscured(isSolid: reduceTransparency))
                .overlay {
                    VStack(spacing: 12) {
                        unlockButton
                        if let lockedNote {
                            Text(lockedNote)
                                .font(.subheadline)
                                .multilineTextAlignment(.center)
                                .padding(12)
                                .background(Theme.surface, in: .rect(cornerRadius: 12))
                        }
                    }
                    .padding()
                }
                .paywall(isPresented: $showingPaywall, tier: feature.requiredTier, teamCode: teamCode)
        } else {
            content
        }
    }

    private var unlockButton: some View {
        Button {
            if feature.requiredTier == .team, let teamPaywall { teamPaywall.wrappedValue = true } else { showingPaywall = true }
        } label: {
            Label(feature.requiredTier == .team ? "Unlock with Team" : "Unlock with Plus", systemImage: "lock.fill")
                .font(.headline)
        }
        .buttonStyle(.prominentAction)
    }
}

private struct Obscured: ViewModifier {
    let isSolid: Bool

    func body(content: Content) -> some View {
        if isSolid {
            content.redacted(reason: .placeholder)
        } else {
            content.blur(radius: 9)
        }
    }
}

extension View {
    /// Locks `feature` behind a preview and one unlock button, unless the person has what it needs.
    /// `lockedNote` says what happens to work of theirs that's behind the lock.
    func gated(_ feature: GatedFeature, teamCode: String? = nil, lockedNote: LocalizedStringKey? = nil) -> some View {
        modifier(GatedPreview(feature: feature, teamCode: teamCode, lockedNote: lockedNote))
    }

    /// Opens the paywall for `tier`.
    func paywall(isPresented: Binding<Bool>, tier: EntitlementTier, teamCode: String? = nil) -> some View {
        modifier(PaywallSheet(isPresented: isPresented, tier: tier, teamCode: teamCode))
    }

    /// Shows Team's paywall for every screen inside, which open it with `teamPaywall`. Those screens can go while
    /// somebody is buying: a match ends, or the phone is turned.
    func showsTeamPaywall(teamCode: String) -> some View { modifier(TeamPaywallHost(teamCode: teamCode)) }
}

extension EnvironmentValues {
    /// Opens Team's paywall, where a screen further out shows it.
    @Entry var teamPaywall: Binding<Bool>?
}

private struct TeamPaywallHost: ViewModifier {
    let teamCode: String
    @Environment(EntitlementStore.self) private var entitlements
    @State private var isPresented = false

    func body(content: Content) -> some View {
        content
            .environment(\.teamPaywall, $isPresented)
            .paywall(isPresented: $isPresented, tier: .team, teamCode: teamCode)
            // Somebody else may have paid meanwhile: ask when the paywall opens, and close it if there is nothing left to buy.
            .onChange(of: isPresented) { if isPresented { Task { await entitlements.refreshTeamCoverage(teamCode: teamCode) } } }
            .onChange(of: entitlements.hasTeamFeatures(for: teamCode)) { _, hasTeam in if hasTeam { isPresented = false } }
    }
}

private struct PaywallSheet: ViewModifier {
    @Binding var isPresented: Bool
    let tier: EntitlementTier
    let teamCode: String?
    @Environment(EntitlementStore.self) private var entitlements

    func body(content: Content) -> some View {
        content.sheet(isPresented: $isPresented) { PaywallView(entitlements: entitlements, tier: tier, teamCode: teamCode) }
    }
}

extension EntitlementStore {
    /// Whether a plain control (an export button, say) should open the paywall in place of its action.
    func isLocked(_ feature: GatedFeature, teamCode: String? = nil, matches: MatchStore) -> Bool {
        state(of: feature, teamCode: teamCode, hasRecordedMatch: matches.hasRecordedMatch) == .locked
    }
}

/// Icons in one column, text beside the first line. Stacks at accessibility sizes.
struct AlignedLabelStyle: LabelStyle {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .title3) private var iconWidth: CGFloat = 34

    func makeBody(configuration: Configuration) -> some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 6) {
                configuration.icon.font(.title3)
                configuration.title
            }
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 14) {
                configuration.icon.font(.title3).frame(width: iconWidth, alignment: .center)
                configuration.title
            }
        }
    }
}

private struct LegalPolicies: ViewModifier {
    func body(content: Content) -> some View {
        content
            .subscriptionStorePolicyDestination(url: LegalLinks.termsOfUse, for: .termsOfService)
            .subscriptionStorePolicyDestination(url: LegalLinks.privacyPolicy, for: .privacyPolicy)
            .storeButton(.visible, for: .policies)
    }
}
