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
    private(set) var teamsWithMatches = TeamsWithMatches()

    /// Set after a Team purchase the server couldn't place on one team by itself.
    var teamChoice: TeamChoice?
    /// Something to tell the payer once about putting Team on a team.
    var attachMessage: String?

    @ObservationIgnored var teamCoverage: any TeamCoverage = ServerTeamCoverage(performer: DeviceRegistration.registrar)
    @ObservationIgnored private var transactionListener: Task<Void, Never>?
    /// The signed transactions the server has already seen this launch, by `originalTransactionId`.
    @ObservationIgnored private var sentReceipts: [String: String] = [:]
    /// The subscriptions the server kept out because they are linked to another phone: by id, never the receipt.
    @ObservationIgnored private var linkedSubscriptions: LinkedSubscriptionIDs {
        get {
            UserDefaults.standard.data(forKey: Self.linkedSubscriptionsKey)
                .flatMap { try? JSONDecoder().decode(LinkedSubscriptionIDs.self, from: $0) } ?? LinkedSubscriptionIDs()
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: Self.linkedSubscriptionsKey) }
    }
    /// A Team purchase is waiting for its team to be chosen.
    @ObservationIgnored private var justBoughtTeam = false
    private static let linkedSubscriptionsKey = "linkedSubscriptions"
    private static let serverEntitlementsKey = "serverEntitlements"
    private static let teamFeaturesKey = "teamFeatures"
    private static let teamsWithMatchesKey = "teamsWithMatches"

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
        // Tests of what waits for the age answer read what the store really holds.
        if arguments.contains("-leaveAgeUnanswered") { return nil }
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
        teamsWithMatches = TeamsWithMatches(codes: Set(UserDefaults.standard.stringArray(forKey: Self.teamsWithMatchesKey) ?? []))
        #if DEBUG
        if let tier = Self.debugTier { storeKitTier = tier }
        #endif
        NotificationCenter.default.addObserver(forName: .serverIdentityForgotten, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.forgetServerAnswers() }
        }
        TeamService.onTeamLocked = { [weak self] code in self?.setTeamFeatures(TeamFeatures(isActive: false), for: code) }
        TeamService.knownFeatures = { [weak self] code in self?.teamFeatures[code] }
        TeamService.askForFeatures = { [weak self] code in await self?.refreshTeamCoverage(teamCode: code) ?? false }
        TeamService.noteMatches = { [weak self] change in self?.updateTeamsWithMatches(change) }
        // A team held under a new code keeps what this phone holds for it.
        NotificationCenter.default.addObserver(forName: .teamCodeMigrated, object: nil, queue: .main) { [weak self] note in
            guard let old = note.userInfo?["oldCode"] as? String, let new = note.userInfo?["newCode"] as? String else { return }
            MainActor.assumeIsolated {
                guard let self else { return }
                self.updateTeamsWithMatches { $0.move(from: old, to: new) }
                FormationBoard.move(from: old, to: new)
                TeamPlan.move(from: old, to: new)
                guard let features = self.teamFeatures.removeValue(forKey: old) else { return }
                self.setTeamFeatures(features, for: new)
            }
        }
        transactionListener = Task { [weak self] in
            for await update in Transaction.updates {
                if case .verified(let transaction) = update {
                    await transaction.finish()
                }
                await self?.refreshEntitlements()
            }
        }
        // Nothing is loaded from the App Store until the player has said they're 13 or over: now, if they have, otherwise
        // when they answer (`startLoading()` again). The listener above runs from launch either way.
        Task { await startLoading() }
    }

    /// Products and purchases, once the player has said 13 or over. Safe to call again.
    func startLoading() async {
        await StoreLoading.start(isThirteenOrOver: SettingsStore.shared.isThirteenOrOver,
                                 loadProducts: { await loadProducts() }, refreshPurchases: { await refreshEntitlements() })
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
        return PaywallPolicy.state(of: feature, tier: heldTier, hasRecordedMatch: hasRecordedMatch,
                                   teamHasMatches: teamCode.map(teamsWithMatches.contains))
    }

    /// Whether `teamCode` has Team. Until the server has said, a payer gets the benefit of the doubt, and nobody else does.
    func hasTeamFeatures(for teamCode: String) -> Bool {
        #if DEBUG
        if Self.debugTier == .team { return true }
        #endif
        guard let known = teamFeatures[teamCode] else { return tier == .team }
        return known.isOn(at: Date())
    }

    // MARK: Products

    func loadProducts() async {
        guard AgeStatus.maySetUp(isThirteenOrOver: SettingsStore.shared.isThirteenOrOver) else { return }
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
        // A purchase that arrives before the answer was finished by the listener; it is read here after the answer.
        guard AgeStatus.maySetUp(isThirteenOrOver: SettingsStore.shared.isThirteenOrOver) else { return }
        var held: [String] = []
        var receipts: [(originalTransactionID: String, jws: String)] = []
        for await entitlement in Transaction.currentEntitlements {
            guard case .verified(let transaction) = entitlement, transaction.revocationDate == nil else { continue }
            // A subscription shared by family buys nothing here, but the server is shown it and says so.
            if transaction.ownershipType == .purchased { held.append(transaction.productID) }
            receipts.append((String(transaction.originalID), entitlement.jwsRepresentation))
        }
        storeKitTier = SubscriptionProduct.tier(holding: held)
        await syncWithServer(receipts)
    }

    /// Asks again, and gives up waiting after `seconds`: what is held by then is what there is. The ask carries on meanwhile.
    func refreshEntitlements(waitingAtMost seconds: Double) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let once = ResumeOnce(continuation)
            Task { await refreshEntitlements(); once.resume() }
            Task { try? await Task.sleep(for: .seconds(seconds)); once.resume() }
        }
    }

    /// The server takes Team (and a Plus held elsewhere) only from payers it has seen proof of. Nobody waits for it.
    private func syncWithServer(_ receipts: [(originalTransactionID: String, jws: String)]) async {
        #if DEBUG
        if TeamService.usesNoNetwork { return }
        #endif
        guard DeviceRegistration.registrar.canRegister else { return }
        var latest: ServerEntitlements?
        for receipt in receipts where sentReceipts[receipt.originalTransactionID] != receipt.jws {
            do {
                latest = try await TeamService.sendReceipt(receipt.jws)
                sentReceipts[receipt.originalTransactionID] = receipt.jws
                if linkedSubscriptions.taking(receipt.originalTransactionID) { attachMessage = String(localized: "Your subscription is now linked to this phone.") }
            } catch {
                guard let problem = ReceiptProblem(error) else { continue }
                // The server's answer is final for this receipt: said once a launch (and after Restore
                // Purchases, which sends it again), not at every foreground.
                sentReceipts[receipt.originalTransactionID] = receipt.jws
                if problem.isLinkedToAnotherPhone { linkedSubscriptions.refusing(receipt.originalTransactionID) }
                if let message = TeamService.explainReceipt(error) {
                    attachMessage = message
                } else {
                    MatchLog.info("receipt not taken: \(problem.rawValue)", category: "purchase")
                }
            }
        }
        if latest == nil { latest = try? await TeamService.entitlements() }
        if let latest { setServerEntitlements(latest) }
        if justBoughtTeam, latest != nil {
            justBoughtTeam = false
            await offerTeamChoice()
        }
    }

    /// What the server said about this device no longer applies: it was deleted, or this phone became a new device.
    private func forgetServerAnswers() {
        serverEntitlements = nil
        teamFeatures = [:]
        teamsWithMatches = TeamsWithMatches()
        sentReceipts = [:]
        UserDefaults.standard.removeObject(forKey: Self.serverEntitlementsKey)
        UserDefaults.standard.removeObject(forKey: Self.teamFeaturesKey)
        UserDefaults.standard.removeObject(forKey: Self.teamsWithMatchesKey)
        UserDefaults.standard.removeObject(forKey: Self.linkedSubscriptionsKey)
    }

    private func setServerEntitlements(_ entitlements: ServerEntitlements) {
        serverEntitlements = entitlements
        UserDefaults.standard.set(try? JSONEncoder().encode(entitlements), forKey: Self.serverEntitlementsKey)
    }

    // MARK: Teams with Team

    /// Asks the server whether a team has Team. A failed ask changes nothing: a lost signal never takes it away.
    /// Returns whether the server answered.
    @discardableResult
    func refreshTeamCoverage(teamCode: String) async -> Bool {
        #if DEBUG
        if TeamService.usesNoNetwork { return false }
        #endif
        guard var features = try? await teamCoverage.teamFeatures(teamCode: teamCode) else { return false }
        features.answeredAt = Date()
        setTeamFeatures(features, for: teamCode)
        return true
    }

    /// Asks again when the last answer's time is over: Team may have been renewed since.
    func refreshTeamCoverageIfOver(teamCode: String) async {
        guard teamFeatures[teamCode]?.needsAsking(at: Date()) == true else { return }
        await refreshTeamCoverage(teamCode: teamCode)
    }

    /// What `GET /teams/{code}` already said, for callers that asked it for another reason.
    func record(_ info: TeamInfo, for teamCode: String) {
        setTeamFeatures(TeamFeatures(isActive: info.teamFeatures ?? true, until: info.teamFeaturesUntil, answeredAt: Date()),
                        for: teamCode)
    }

    private func setTeamFeatures(_ features: TeamFeatures, for teamCode: String) {
        guard teamFeatures[teamCode] != features else { return }
        teamFeatures[teamCode] = features
        UserDefaults.standard.set(try? JSONEncoder().encode(teamFeatures), forKey: Self.teamFeaturesKey)
    }

    private func updateTeamsWithMatches(_ change: (inout TeamsWithMatches) -> Void) {
        var changed = teamsWithMatches
        change(&changed)
        guard changed != teamsWithMatches else { return }
        teamsWithMatches = changed
        UserDefaults.standard.set(Array(changed.codes), forKey: Self.teamsWithMatchesKey)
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
            teams.append(.init(code: membership.code, name: settings.teamName(membership.code, sharedName: info.name) ?? membership.title))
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

    /// The `appAccountToken` for this device's purchases: the device id, so the server links a receipt
    /// only to the device that bought it. Every purchase goes through `purchaseOptions`.
    func appAccountToken() -> UUID? { DeviceRegistration.credentials.deviceID }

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
        // A purchase is a reason to talk to the server again after a deletion.
        ServerDataDeletion.endAwaitingTeamUse(in: AppGroup.defaults)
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
        ServerDataDeletion.endAwaitingTeamUse(in: AppGroup.defaults)
        // The server is shown every receipt again, and what it says about one it won't take is said again.
        sentReceipts = [:]
        do {
            try await AppStore.sync()
            await refreshEntitlements()
        } catch {
            lastError = error.localizedDescription
        }
    }
}

extension Notification.Name {
    /// The server's earlier answers about this device are void: its data was deleted, or it is a new device.
    static let serverIdentityForgotten = Notification.Name("serverIdentityForgotten")
}

/// Resumes a continuation the first time it is asked to, whichever of two racers asks first.
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?

    init(_ continuation: CheckedContinuation<Void, Never>) { self.continuation = continuation }

    func resume() {
        let pending = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            defer { continuation = nil }
            return continuation
        }
        pending?.resume()
    }
}
