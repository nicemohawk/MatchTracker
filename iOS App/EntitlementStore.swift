//
//  EntitlementStore.swift
//  MatchTracker
//

import Foundation
import Observation
import StoreKit
import MatchTrackerKit

/// StoreKit 2 subscription state, and what the server says about it. Recording, the heat map, scores,
/// history, sharing, Health import and being on a team are free; Plus and Team buy the extras listed in
/// `GatedFeature`. Views ask `state(of:)` and never look at tiers themselves.
///
/// Plus belongs to the person: StoreKit or the server, whichever says so. Team belongs to a team: one
/// subscription covers the team its payer attaches it to, and everyone on that team gets Team features.
///
/// DEBUG launch arguments: `-MatchTrackerEntitleTeam` grants Team, `-MatchTrackerEntitlePlus` grants Plus,
/// `-MatchTrackerEntitleNone` grants nothing. UI tests (which pass `-hasOnboarded`) get Team unless told otherwise.
@Observable
@MainActor
final class EntitlementStore {
    /// What StoreKit says this Apple Account pays for.
    private(set) var storeKitTier: EntitlementTier = .free
    private(set) var plusProducts: [Product] = []
    private(set) var teamProducts: [Product] = []
    private(set) var purchaseInFlight = false
    private(set) var lastError: String?

    /// What the server holds for this device, as of the last time it was asked.
    private(set) var serverEntitlements: ServerEntitlements?
    /// Which teams have Team features, as the server last said.
    private(set) var teamFeatures: [String: TeamFeatures] = [:]

    /// Set after a Team purchase the server couldn't place on one team by itself.
    var teamChoice: TeamChoice?
    /// Something to tell the payer once about putting Team on a team.
    var attachMessage: String?

    @ObservationIgnored var teamCoverage: any TeamCoverage = ServerTeamCoverage(performer: DeviceRegistration.registrar)
    @ObservationIgnored private var transactionListener: Task<Void, Never>?
    /// The signed transactions the server has already seen this launch, by `originalTransactionId`.
    @ObservationIgnored private var sentReceipts: [String: String] = [:]
    /// A Team purchase is waiting for its team to be chosen.
    @ObservationIgnored private var justBoughtTeam = false
    private static let serverEntitlementsKey = "serverEntitlements"
    private static let teamFeaturesKey = "teamFeatures"

    /// A team to put a Team subscription on.
    struct TeamChoice: Identifiable {
        struct Team: Identifiable, Hashable {
            let code: String
            let name: String
            var id: String { code }
        }
        let originalTransactionID: String
        let teams: [Team]
        var id: String { originalTransactionID }
    }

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
        serverEntitlements = UserDefaults.standard.data(forKey: Self.serverEntitlementsKey)
            .flatMap { try? JSONDecoder().decode(ServerEntitlements.self, from: $0) }
        teamFeatures = UserDefaults.standard.data(forKey: Self.teamFeaturesKey)
            .flatMap { try? JSONDecoder().decode([String: TeamFeatures].self, from: $0) } ?? [:]
        #if DEBUG
        if let tier = Self.debugTier { storeKitTier = tier }
        #endif
        TeamService.onTeamLocked = { [weak self] code in self?.setTeamFeatures(TeamFeatures(isActive: false), for: code) }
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

    /// What this person pays for. Team here is the payer's own; whether a team has it is `hasTeamFeatures(for:)`.
    var tier: EntitlementTier { max(storeKitTier, serverEntitlements?.tier ?? .free) }

    /// What a view should do with `feature` right now. Team features open for every member of a team that
    /// has Team, whoever pays, and stay shut on a team that doesn't, even for someone who pays elsewhere.
    func state(of feature: GatedFeature, teamCode: String? = nil, hasRecordedMatch: Bool) -> GateState {
        var heldTier = tier
        if feature.requiredTier == .team, let teamCode {
            heldTier = hasTeamFeatures(for: teamCode) ? .team : min(heldTier, .plus)
        }
        return PaywallPolicy.state(of: feature, tier: heldTier, hasRecordedMatch: hasRecordedMatch)
    }

    /// Whether `teamCode` has Team. Until the server has said, a payer gets the benefit of the doubt, and nobody else does.
    func hasTeamFeatures(for teamCode: String) -> Bool {
        #if DEBUG
        if Self.debugTier == .team { return true }
        #endif
        guard let known = teamFeatures[teamCode] else { return tier == .team }
        if let until = known.until, until < Date() { return false }
        return known.isActive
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

    /// Reads what StoreKit says is held, shows the server what it hasn't seen, and takes its answer.
    func refreshEntitlements() async {
        #if DEBUG
        if Self.debugTier != nil { return }
        #endif
        var held: [String] = []
        var receipts: [(originalTransactionID: String, jws: String)] = []
        for await entitlement in Transaction.currentEntitlements {
            guard case .verified(let transaction) = entitlement, transaction.revocationDate == nil else { continue }
            held.append(transaction.productID)
            receipts.append((String(transaction.originalID), entitlement.jwsRepresentation))
        }
        storeKitTier = SubscriptionProduct.tier(holding: held)
        await syncWithServer(receipts)
    }

    /// The server takes Team (and a Plus held elsewhere) only from payers it has seen proof of. Nobody waits for it.
    private func syncWithServer(_ receipts: [(originalTransactionID: String, jws: String)]) async {
        #if DEBUG
        if TeamService.usesNoNetwork { return }
        #endif
        guard DeviceRegistration.registrar.canRegister else { return }
        var latest: ServerEntitlements?
        for receipt in receipts where sentReceipts[receipt.originalTransactionID] != receipt.jws {
            if let answer = try? await TeamService.sendReceipt(receipt.jws) {
                sentReceipts[receipt.originalTransactionID] = receipt.jws
                latest = answer
            }
        }
        if latest == nil { latest = try? await TeamService.entitlements() }
        if let latest { setServerEntitlements(latest) }
        if justBoughtTeam, latest != nil {
            justBoughtTeam = false
            await offerTeamChoice()
        }
    }

    private func setServerEntitlements(_ entitlements: ServerEntitlements) {
        serverEntitlements = entitlements
        UserDefaults.standard.set(try? JSONEncoder().encode(entitlements), forKey: Self.serverEntitlementsKey)
    }

    // MARK: Teams with Team

    /// Asks the server whether a team has Team. A failed ask changes nothing: a lost signal never takes it away.
    func refreshTeamCoverage(teamCode: String) async {
        #if DEBUG
        if TeamService.usesNoNetwork { return }
        #endif
        if let features = try? await teamCoverage.teamFeatures(teamCode: teamCode) {
            setTeamFeatures(features, for: teamCode)
        }
    }

    /// What `GET /teams/{code}` already said, for callers that asked it for another reason.
    func record(_ info: TeamInfo, for teamCode: String) {
        setTeamFeatures(TeamFeatures(isActive: info.teamFeatures ?? true, until: info.teamFeaturesUntil), for: teamCode)
    }

    private func setTeamFeatures(_ features: TeamFeatures, for teamCode: String) {
        guard teamFeatures[teamCode] != features else { return }
        teamFeatures[teamCode] = features
        UserDefaults.standard.set(try? JSONEncoder().encode(teamFeatures), forKey: Self.teamFeaturesKey)
    }

    // MARK: Putting Team on a team

    /// The Team subscription on `teamCode`, if this device pays for one.
    func teamSubscription(covering teamCode: String) -> ServerEntitlements.TeamSubscription? {
        serverEntitlements?.teamSubscriptions.first { $0.teamCode?.caseInsensitiveCompare(teamCode) == .orderedSame }
    }

    /// After a Team purchase the server puts Team on the one team its payer captains. When that isn't
    /// clear, ask which: one captained team is taken as the answer, and none gets an explanation.
    private func offerTeamChoice() async {
        guard let subscription = serverEntitlements?.unattachedTeamSubscriptions.first else { return }
        let teams = await captainedTeams()
        switch teams.count {
        case 0:
            attachMessage = String(localized: "Team goes on a team you captain, and you aren't captain of one yet. When you are, open Manage Team to put Team on it.")
        case 1:
            await attach(subscription.originalTransactionID, to: teams[0].code)
        default:
            teamChoice = TeamChoice(originalTransactionID: subscription.originalTransactionID, teams: teams)
        }
    }

    /// Whether this player captains a team, by the server's roster. Nil when the server couldn't say.
    func captainsATeam() async -> Bool? {
        var couldNotAsk = false
        for membership in SettingsStore.shared.teamMemberships where !membership.isPending {
            do {
                if try await TeamService.teamInfo(code: membership.code).isCaptain { return true }
            } catch {
                couldNotAsk = true
            }
        }
        return couldNotAsk ? nil : false
    }

    /// Teams this player is captain of, by the server's roster, that don't already have Team.
    private func captainedTeams() async -> [TeamChoice.Team] {
        let settings = SettingsStore.shared
        var teams: [TeamChoice.Team] = []
        for membership in settings.teamMemberships where !membership.isPending {
            guard let info = try? await TeamService.teamInfo(code: membership.code), info.isCaptain else { continue }
            record(info, for: membership.code)
            if info.teamFeatures == true { continue }
            teams.append(.init(code: membership.code, name: settings.teamName(membership.code, sharedName: info.name) ?? membership.code))
        }
        return teams
    }

    /// Puts a Team subscription on a team, or moves it there. Explains a refusal in `attachMessage`.
    func attach(_ originalTransactionID: String, to teamCode: String) async {
        do {
            setServerEntitlements(try await TeamService.attach(originalTransactionID: originalTransactionID, to: teamCode))
            await refreshTeamCoverage(teamCode: teamCode)
        } catch {
            attachMessage = TeamService.explainAttach(error)
        }
    }

    /// Takes Team off the team it covers.
    func detach(_ originalTransactionID: String) async {
        do {
            let covered = serverEntitlements?.teamSubscriptions.first { $0.originalTransactionID == originalTransactionID }?.teamCode
            try await TeamService.detach(originalTransactionID: originalTransactionID)
            setServerEntitlements(try await TeamService.entitlements())
            if let covered { await refreshTeamCoverage(teamCode: covered) }
        } catch {
            attachMessage = TeamService.explainAttach(error)
        }
    }

    // MARK: Buying

    // COMING SOON: the server gives (or derives from the device id) a UUID to put on every purchase, so
    // a renewal it hears about from Apple can be tied to this device. Every purchase goes through
    // `purchaseOptions`; once there is a token, return it here and nothing else changes.
    /// The `appAccountToken` for this device's purchases. Nil until the backend provides one.
    func appAccountToken() -> UUID? { nil }

    /// What to pass to StoreKit with every purchase.
    func purchaseOptions() -> Set<Product.PurchaseOption> {
        appAccountToken().map { [.appAccountToken($0)] } ?? []
    }

    func purchase(_ product: Product) async {
        guard !purchaseInFlight else { return }
        purchaseInFlight = true
        defer { purchaseInFlight = false }
        do {
            let result = try await product.purchase(options: purchaseOptions())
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
            // The refresh that follows shows the server the purchase, then asks which team it is for.
            justBoughtTeam = true
        case .plus:
            AnalyticsCenter.shared.record(Self.startedAsTrial(transaction) ? .trialStarted : .purchased)
        case .free:
            break
        }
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
