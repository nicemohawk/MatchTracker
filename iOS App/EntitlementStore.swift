//
//  EntitlementStore.swift
//  MatchTracker
//

import Foundation
import Observation
import StoreKit
import MatchTrackerKit

/// StoreKit 2 subscription state. Recording, the heat map, scores, history, sharing, Health import and
/// being on a team are free; Plus and Team buy the extras listed in `GatedFeature`. Views ask
/// `state(of:)` and never look at tiers themselves.
///
/// DEBUG launch arguments: `-MatchTrackerEntitleTeam` grants Team, `-MatchTrackerEntitlePlus` grants Plus,
/// `-MatchTrackerEntitleNone` grants nothing. UI tests (which pass `-hasOnboarded`) get Team unless told otherwise.
@Observable
@MainActor
final class EntitlementStore {
    private(set) var plusTier: EntitlementTier = .free
    private(set) var plusProducts: [Product] = []
    private(set) var teamProducts: [Product] = []
    private(set) var purchaseInFlight = false
    private(set) var lastError: String?

    /// The team the payer has attached Team to.
    private(set) var teamPlan: TeamSubscriptionPlan

    /// SEAM: replace with the server's answer to "this team has Team" when the backend can say so.
    @ObservationIgnored var teamCoverage: any TeamCoverage = LocalPayerOnlyTeamCoverage()
    private(set) var coveredTeamCodes: Set<String> = []

    @ObservationIgnored private var transactionListener: Task<Void, Never>?
    private static let teamPlanKey = "teamPlan"

    #if DEBUG
    private static var debugTier: EntitlementTier? {
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-MatchTrackerEntitleNone") { return EntitlementTier.free }
        if arguments.contains("-MatchTrackerEntitleTeam") { return .team }
        if arguments.contains("-MatchTrackerEntitlePlus") { return .plus }
        // Screenshot and UI-test runs keep showing everything.
        if arguments.contains("-hasOnboarded") { return .team }
        return nil
    }
    #endif

    init() {
        teamPlan = UserDefaults.standard.data(forKey: Self.teamPlanKey)
            .flatMap { try? JSONDecoder().decode(TeamSubscriptionPlan.self, from: $0) } ?? TeamSubscriptionPlan()
        #if DEBUG
        if let tier = Self.debugTier { plusTier = tier }
        #endif
        transactionListener = Task { [weak self] in
            for await update in Transaction.updates {
                if case .verified(let transaction) = update {
                    await transaction.finish()
                }
                await self?.refreshEntitlements()
            }
        }
        Task {
            await loadProducts()
            await refreshEntitlements()
        }
    }

    deinit {
        transactionListener?.cancel()
    }

    // MARK: Asking

    /// What this person has paid for on this device.
    var tier: EntitlementTier { plusTier }

    /// What a view should do with `feature` right now. Team features also open for every member of a team
    /// the server says has Team.
    func state(of feature: GatedFeature, teamCode: String? = nil, hasRecordedMatch: Bool) -> GateState {
        var heldTier = tier
        if let teamCode, coveredTeamCodes.contains(teamCode) { heldTier = max(heldTier, .team) }
        return PaywallPolicy.state(of: feature, tier: heldTier, hasRecordedMatch: hasRecordedMatch)
    }

    // MARK: Products

    func loadProducts() async {
        do {
            let products = try await Product.products(for: SubscriptionProduct.plusForSale + SubscriptionProduct.teamForSale)
            plusProducts = SubscriptionProduct.plusForSale.compactMap { id in products.first { $0.id == id } }
            teamProducts = SubscriptionProduct.teamForSale.compactMap { id in products.first { $0.id == id } }
        } catch {
            lastError = error.localizedDescription
        }
    }

    func refreshEntitlements() async {
        #if DEBUG
        if Self.debugTier != nil { return }
        #endif
        var held: [String] = []
        for await entitlement in Transaction.currentEntitlements {
            guard case .verified(let transaction) = entitlement, transaction.revocationDate == nil else { continue }
            held.append(transaction.productID)
            if SubscriptionProduct.tier(forProductID: transaction.productID) == .team {
                // The server takes team extras only from payers it has seen proof of. Nobody waits for it.
                let receipt = entitlement.jwsRepresentation
                Task { await TeamService.sendReceipt(receipt) }
            }
        }
        plusTier = SubscriptionProduct.tier(holding: held)
    }

    /// Asks the server which teams have Team. Until the backend can say, this changes nothing.
    func refreshTeamCoverage(teamCode: String) async {
        if await teamCoverage.teamHasTeamPlan(teamCode: teamCode) {
            coveredTeamCodes.insert(teamCode)
        } else {
            coveredTeamCodes.remove(teamCode)
        }
    }

    func purchase(_ product: Product) async {
        guard !purchaseInFlight else { return }
        purchaseInFlight = true
        defer { purchaseInFlight = false }
        do {
            let result = try await product.purchase()
            if case .success(let verification) = result,
               case .verified(let transaction) = verification {
                await transaction.finish()
                record(transaction)
            }
            await refreshEntitlements()
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Counts a purchase made in `SubscriptionStoreView` or by `purchase(_:)`.
    func record(_ transaction: Transaction) {
        switch SubscriptionProduct.tier(forProductID: transaction.productID) {
        case .team:
            AnalyticsCenter.shared.record(.teamPurchased)
            let teamCode = SettingsStore.shared.teamCode
            attachTeamPlan(to: teamCode.isEmpty ? nil : teamCode)
        case .plus:
            AnalyticsCenter.shared.record(Self.startedAsTrial(transaction) ? .trialStarted : .purchased)
        case .free:
            break
        }
    }

    /// The payer's Team belongs to one team. Today that is the one they're looking at when they buy.
    func attachTeamPlan(to teamCode: String?) {
        teamPlan.attachedTeamCode = teamCode
        UserDefaults.standard.set(try? JSONEncoder().encode(teamPlan), forKey: Self.teamPlanKey)
    }

    private static func startedAsTrial(_ transaction: Transaction) -> Bool {
        if #available(iOS 17.2, *) { return transaction.offer?.type == .introductory }
        return transaction.offerType == .introductory
    }

    func restorePurchases() async {
        do {
            try await AppStore.sync()
            await refreshEntitlements()
        } catch {
            lastError = error.localizedDescription
        }
    }
}
