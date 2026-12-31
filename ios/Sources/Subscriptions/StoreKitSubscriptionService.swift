import Foundation
import StoreKit
import Synchronization

/// Protocol defining the interface for StoreKit 2 subscription and purchase operations.
///
/// Enables complete mocking in test suites and SwiftUI previews without requiring
/// a live StoreKit environment or `.storekit` test configuration.
nonisolated protocol SubscriptionServiceProtocol: Sendable {
    var currentEntitlement: SubscriptionEntitlementStatus { get async }
    var availableProducts: [Product] { get async }
    var availableTiers: [SubscriptionProductTier] { get async }
    var subscriptionGroupID: String? { get async }
    var entitlementUpdates: AsyncStream<SubscriptionEntitlementStatus> { get async }

    func loadProducts() async throws -> [Product]
    func product(for tier: SubscriptionProductTier) async throws -> Product
    func introOfferEligibility() async -> [SubscriptionProductTier: Bool]
    func purchase(_ product: Product) async throws -> PurchaseOutcome
    func purchase(_ reviewedProduct: ReviewedSubscriptionProduct) async throws -> PurchaseOutcome
    func purchase(tier: SubscriptionProductTier) async throws -> PurchaseOutcome
    func refreshEntitlements() async -> SubscriptionEntitlementStatus
    func restorePurchases() async throws -> SubscriptionEntitlementStatus
    func startTransactionListener() async
    func stopTransactionListener() async
}

/// Native StoreKit 2 implementation of `SubscriptionServiceProtocol`.
///
/// Responsibilities:
/// - Fetches and caches dynamic products for all supported tiers.
/// - Cryptographically verifies transactions via `checkVerified(_:)`.
/// - Listens for external/background transaction updates via `Transaction.updates`.
/// - Inspects active entitlements via `Transaction.currentEntitlements`.
/// - Executes purchases and handles success, pending, cancellation, and failures.
/// - Synchronizes prior transactions via `AppStore.sync()`.
///
/// Concurrency & Safety:
/// - Isolated as an `actor` conforming to `Sendable` under Swift 6 strict concurrency.
/// - Strictly requires `VerificationResult.verified` before granting any entitlement.
/// - Zero third-party dependencies (pure native StoreKit 2).
actor StoreKitSubscriptionService: SubscriptionServiceProtocol {
    static func live() -> StoreKitSubscriptionService {
        StoreKitSubscriptionService()
    }

    static func live(for userID: UUID) -> StoreKitSubscriptionService {
        StoreKitSubscriptionService(userID: userID)
    }

    /// One service per accepted app session. Neither sign-out nor a new login may rebind an old transaction.
    nonisolated let userID: UUID?
    private let retired = Mutex(false)

    private nonisolated var isRetired: Bool {
        retired.withLock { $0 }
    }

    /// Invalidate a pending preflight immediately, even when listener shutdown is still queued.
    nonisolated func retire() {
        retired.withLock { $0 = true }
    }

    private(set) var currentEntitlement: SubscriptionEntitlementStatus = .inactive
    private(set) var availableProducts: [Product] = []

    var availableTiers: [SubscriptionProductTier] {
        availableProducts.compactMap { SubscriptionProductTier(productID: $0.id) }
    }

    var subscriptionGroupID: String? {
        availableProducts.compactMap(\.subscription?.subscriptionGroupID).first
    }

    private var updatesTask: Task<Void, Never>?
    private var renewalUpdatesTask: Task<Void, Never>?
    private var expirationTask: Task<Void, Never>?
    private var refreshTask: Task<AccountResult, Never>?
    private var entitlementContinuations: [UUID: AsyncStream<SubscriptionEntitlementStatus>.Continuation] = [:]

    init(userID: UUID? = nil, autoStartListener: Bool = true) {
        self.userID = userID
        if autoStartListener, userID != nil {
            Task { [weak self] in
                await self?.startTransactionListener()
            }
        }
    }

    deinit {
        updatesTask?.cancel()
        renewalUpdatesTask?.cancel()
        expirationTask?.cancel()
    }

    // MARK: - Entitlement Stream

    var entitlementUpdates: AsyncStream<SubscriptionEntitlementStatus> {
        AsyncStream { continuation in
            let id = UUID()
            self.addContinuation(continuation, id: id)
            continuation.onTermination = { [weak self] _ in
                Task { [weak self] in
                    await self?.removeContinuation(id: id)
                }
            }
            continuation.yield(self.currentEntitlement)
        }
    }

    private func addContinuation(
        _ continuation: AsyncStream<SubscriptionEntitlementStatus>.Continuation,
        id: UUID
    ) {
        entitlementContinuations[id] = continuation
    }

    private func removeContinuation(id: UUID) {
        entitlementContinuations.removeValue(forKey: id)
    }

    private func notifyEntitlementChanged(_ status: SubscriptionEntitlementStatus) {
        self.currentEntitlement = status
        for continuation in entitlementContinuations.values {
            continuation.yield(status)
        }
    }

    // MARK: - Product Fetching

    func loadProducts() async throws -> [Product] {
        let productIDs = SubscriptionProductTier.allProductIDs
        do {
            let fetched = try await Product.products(for: productIDs)
            let sorted = fetched.sorted { product1, product2 in
                let tier1 = SubscriptionProductTier(productID: product1.id)
                let tier2 = SubscriptionProductTier(productID: product2.id)
                return (tier1?.sortOrder ?? 0) < (tier2?.sortOrder ?? 0)
            }
            self.availableProducts = sorted
            return sorted
        } catch {
            throw SubscriptionError.networkError(
                "Failed to fetch products from App Store: \(error.localizedDescription)"
            )
        }
    }

    func product(for tier: SubscriptionProductTier) async throws -> Product {
        if let cached = availableProducts.first(where: { $0.id == tier.productID }) {
            return cached
        }
        let fetched = try await loadProducts()
        if let match = fetched.first(where: { $0.id == tier.productID }) {
            return match
        }
        throw SubscriptionError.productNotFound(tier.productID)
    }

    func introOfferEligibility() async -> [SubscriptionProductTier: Bool] {
        if availableProducts.isEmpty {
            _ = try? await loadProducts()
        }
        var eligibility: [SubscriptionProductTier: Bool] = [:]
        for product in availableProducts {
            guard let tier = SubscriptionProductTier(productID: product.id) else {
                continue
            }
            guard let subscription = product.subscription,
                  subscription.introductoryOffer != nil
            else {
                eligibility[tier] = false
                continue
            }
            eligibility[tier] = await subscription.isEligibleForIntroOffer
        }
        return eligibility
    }

    // MARK: - Transaction Listener

    func startTransactionListener() async {
        guard !isRetired, userID != nil, updatesTask == nil else { return }
        updatesTask = Task { [weak self] in
            for await update in Transaction.updates {
                guard !Task.isCancelled, let self else { break }
                await self.acceptUpdate(update)
            }
        }
        renewalUpdatesTask = Task { [weak self] in
            for await status in Product.SubscriptionInfo.Status.updates {
                guard !Task.isCancelled, let self else { break }
                guard case let .verified(transaction) = status.transaction,
                      transaction.appAccountToken == self.userID else { continue }
                _ = await self.refreshEntitlements()
            }
        }
    }

    func stopTransactionListener() async {
        updatesTask?.cancel()
        updatesTask = nil
        renewalUpdatesTask?.cancel()
        renewalUpdatesTask = nil
        expirationTask?.cancel()
        expirationTask = nil
    }

    private func acceptUpdate(_ update: VerificationResult<Transaction>) async {
        guard case let .verified(transaction) = update,
              let userID, transaction.appAccountToken == userID,
              SubscriptionProductTier(productID: transaction.productID) != nil
        else { return }
        _ = await refreshEntitlements()
        await transaction.finish()
    }

    // MARK: - Entitlements Refresh

    private struct TransactionKey: Hashable {
        let productID: String
        let transactionID: UInt64
    }

    private struct AccountSource {
        let token: UUID?
        let evidence: EntitlementResolver.Source
    }

    private struct AccountResult: Sendable {
        let status: SubscriptionEntitlementStatus
        let conflict: SubscriptionError?
    }

    func refreshEntitlements() async -> SubscriptionEntitlementStatus {
        await refreshAccount().status
    }

    private func refreshAccount() async -> AccountResult {
        guard !isRetired, let userID else { return AccountResult(status: .inactive, conflict: .signInRequired) }
        let previous = refreshTask
        let task = Task {
            _ = await previous?.value
            return await readEntitlements(for: userID)
        }
        refreshTask = task
        return await task.value
    }

    private func readEntitlements(for owner: UUID) async -> AccountResult {
        if availableProducts.isEmpty {
            _ = try? await loadProducts()
        }
        var current: [Transaction] = []
        for await result in Transaction.currentEntitlements {
            if case let .verified(transaction) = result {
                current.append(transaction)
            }
        }

        let groupIDs = Set(availableProducts.compactMap(\.subscription?.subscriptionGroupID)
            + current.compactMap(\.subscriptionGroupID))
        let statusesByTransaction = await verifiedSources(for: groupIDs)
        var sources = Array(statusesByTransaction.values)
        for transaction in current {
            let key = TransactionKey(productID: transaction.productID, transactionID: transaction.id)
            guard statusesByTransaction[key] == nil else { continue }
            if let source = await verifiedSource(for: transaction.subscriptionStatus),
               source.evidence.transactionID == transaction.id, source.evidence.tier.productID == transaction.productID,
               source.token == transaction.appAccountToken
            {
                sources.append(source)
            } else if let source = entitlementSource(for: transaction, renewal: .unavailable) {
                sources.append(source)
            }
        }

        // Resolve only this user's signed transactions. Other active transactions can prevent a
        // duplicate payment, but can never influence this user's plan, dates, access or revocation.
        let now = Date()
        let owned = sources.filter { $0.token == owner }.map(\.evidence)
        let status = EntitlementResolver.resolve(owned, now: now)
        let conflict = sources.first { source in
            source.token != owner && EntitlementResolver.resolve([source.evidence], now: now).isActive
        }.map { source -> SubscriptionError in
            source.token == nil ? .unlinkedPurchase : .accountOwnershipConflict
        }
        let result = if !status.isActive, !status.isRevoked, await hasRevokedLatestTransaction() {
            SubscriptionEntitlementStatus.revoked
        } else {
            status
        }
        guard !isRetired else { return AccountResult(status: .inactive, conflict: .signInRequired) }
        if result != currentEntitlement {
            notifyEntitlementChanged(result)
        }
        scheduleExpirationRefresh(for: result)
        return AccountResult(status: result, conflict: conflict)
    }

    private func verifiedSources(for groupIDs: Set<String>) async -> [TransactionKey: AccountSource] {
        var sources: [TransactionKey: AccountSource] = [:]
        for groupID in groupIDs {
            let statuses = await (try? Product.SubscriptionInfo.status(for: groupID)) ?? []
            for status in statuses {
                if let source = verifiedSource(for: status) {
                    let key = TransactionKey(
                        productID: source.evidence.tier.productID,
                        transactionID: source.evidence.transactionID
                    )
                    sources[key] = source
                }
            }
        }
        return sources
    }

    private func verifiedSource(
        for status: Product.SubscriptionInfo.Status?
    ) -> AccountSource? {
        guard let status, case let .verified(transaction) = status.transaction,
              case let .verified(info) = status.renewalInfo,
              info.originalTransactionID == transaction.originalID,
              info.appAccountToken == nil || info.appAccountToken == transaction.appAccountToken,
              info.currentProductID == transaction.productID
        else { return nil }

        let renewal: EntitlementResolver.Renewal
        switch status.state {
        case .subscribed: renewal = .subscribed(willRenew: info.willAutoRenew, renewalDate: info.renewalDate)
        case .inGracePeriod: renewal = .grace(willRenew: info.willAutoRenew, expiration: info.gracePeriodExpirationDate)
        case .inBillingRetryPeriod: renewal = .billingRetry
        case .expired: renewal = .expired
        case .revoked: renewal = .revoked
        default: return nil
        }
        return entitlementSource(for: transaction, renewal: renewal)
    }

    private func entitlementSource(
        for transaction: Transaction,
        renewal: EntitlementResolver.Renewal
    ) -> AccountSource? {
        guard let tier = SubscriptionProductTier(productID: transaction.productID),
              transaction.productType == (tier.isLifetime ? .nonConsumable : .autoRenewable),
              !transaction.isUpgraded
        else { return nil }

        let evidence = EntitlementResolver.Source(
            tier: tier,
            transactionID: transaction.id,
            purchaseDate: transaction.purchaseDate,
            originalPurchaseDate: transaction.originalPurchaseDate,
            paidPeriodExpiration: transaction.expirationDate,
            isIntroductoryTrial: transaction.offer?.type == .introductory
                && transaction.offer?.paymentMode == .freeTrial,
            isRevoked: transaction.revocationDate != nil,
            renewal: renewal
        )
        return AccountSource(token: transaction.appAccountToken, evidence: evidence)
    }

    private func scheduleExpirationRefresh(for status: SubscriptionEntitlementStatus) {
        expirationTask?.cancel()
        guard let recurring = status.recurring,
              let date = recurring.accessExpiration ?? recurring.paidPeriodExpiration,
              date.timeIntervalSinceNow > 0
        else { return }

        expirationTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, date.timeIntervalSinceNow)))
            guard !Task.isCancelled else { return }
            _ = await self?.refreshEntitlements()
        }
    }

    private func hasRevokedLatestTransaction() async -> Bool {
        var latestTransaction: Transaction?
        for productID in SubscriptionProductTier.allProductIDs {
            guard let latest = await Transaction.latest(for: productID),
                  let transaction = try? checkVerified(latest),
                  let userID, transaction.appAccountToken == userID
            else {
                continue
            }
            if let existing = latestTransaction {
                if (transaction.purchaseDate, transaction.id) > (existing.purchaseDate, existing.id) {
                    latestTransaction = transaction
                }
            } else {
                latestTransaction = transaction
            }
        }
        return latestTransaction?.revocationDate != nil
    }

    // MARK: - Purchases

    private func validatedPurchase(
        _ verification: VerificationResult<Transaction>,
        for product: Product,
        owner: UUID
    ) throws -> Transaction {
        let transaction = try checkVerified(verification)
        guard let token = transaction.appAccountToken else { throw SubscriptionError.unlinkedPurchase }
        guard token == owner else { throw SubscriptionError.accountOwnershipConflict }
        guard transaction.productID == product.id, transaction.revocationDate == nil else {
            throw SubscriptionError.unverifiedTransaction("")
        }
        return transaction
    }

    func purchase(_ product: Product) async throws -> PurchaseOutcome {
        do {
            guard let userID else { return .failed(.signInRequired) }
            guard SubscriptionProductTier(productID: product.id) != nil else {
                return .failed(.productNotFound(product.id))
            }
            if let conflict = await refreshAccount().conflict {
                return .failed(conflict)
            }
            try Task.checkCancellation()
            guard !isRetired else { return .failed(.signInRequired) }
            let result = try await product.purchase(options: [.appAccountToken(userID)])
            switch result {
            case let .success(verification):
                let transaction = try validatedPurchase(verification, for: product, owner: userID)
                await transaction.finish()
                _ = await refreshEntitlements()
                return .success(transaction)
            case .pending:
                return .pending
            case .userCancelled:
                return .userCancelled
            @unknown default:
                return .failed(.unknown("Unknown purchase result encountered."))
            }
        } catch let error as SubscriptionError {
            return .failed(error)
        } catch {
            return .failed(.purchaseFailed(error.localizedDescription))
        }
    }

    func purchase(tier: SubscriptionProductTier) async throws -> PurchaseOutcome {
        guard !isRetired, userID != nil else { return .failed(.signInRequired) }
        let targetProduct = try await product(for: tier)
        return try await purchase(targetProduct)
    }

    func purchase(_ reviewedProduct: ReviewedSubscriptionProduct) async throws -> PurchaseOutcome {
        guard reviewedProduct.productID == reviewedProduct.tier.productID else {
            throw SubscriptionError.productNotFound(reviewedProduct.productID)
        }
        return try await purchase(reviewedProduct.product)
    }

    // MARK: - Restore Purchases

    func restorePurchases() async throws -> SubscriptionEntitlementStatus {
        guard !isRetired, userID != nil else { throw SubscriptionError.signInRequired }
        do {
            try await AppStore.sync()
        } catch {
            throw SubscriptionError.restoreFailed("")
        }
        let account = await refreshAccount()
        if !account.status.isActive, let conflict = account.conflict {
            throw conflict
        }
        return account.status
    }

    // MARK: - Verification

    nonisolated func checkVerified<T>(_ result: VerificationResult<T>) throws -> T {
        switch result {
        case let .unverified(_, verificationError):
            throw SubscriptionError.unverifiedTransaction(
                "Cryptographic signature check failed: \(verificationError.localizedDescription)"
            )
        case let .verified(safe):
            return safe
        }
    }
}

/// Test and preview mock conforming to `SubscriptionServiceProtocol`.
actor MockSubscriptionService: SubscriptionServiceProtocol {
    private(set) var currentEntitlement: SubscriptionEntitlementStatus = .inactive
    private(set) var availableProducts: [Product] = []
    private(set) var reviewedPurchaseSubmissionCount = 0
    private(set) var lastReviewedPurchaseProductID: String?

    var availableTiers: [SubscriptionProductTier] {
        if !availableProducts.isEmpty {
            return availableProducts.compactMap { SubscriptionProductTier(productID: $0.id) }
        }
        return SubscriptionProductTier.allCases
    }

    var simulatedSubscriptionGroupID: String?

    var subscriptionGroupID: String? {
        if let simulatedSubscriptionGroupID {
            return simulatedSubscriptionGroupID
        }
        return availableProducts.compactMap(\.subscription?.subscriptionGroupID).first
    }

    var simulatedOutcome: PurchaseOutcome?
    var simulatedLoadError: Error?
    var simulatedPurchaseError: Error?
    var simulatedRestoreError: Error?
    private var shouldPauseNextRestore = false
    private var restoreDidStart = false
    private var restoreContinuation: CheckedContinuation<SubscriptionEntitlementStatus, Error>?
    private var restoreStartContinuation: CheckedContinuation<Void, Never>?
    var simulatedIntroOfferEligibility: [SubscriptionProductTier: Bool] = [
        .monthly: true,
        .annual: true,
        .lifetime: false,
    ]

    private var entitlementContinuations: [UUID: AsyncStream<SubscriptionEntitlementStatus>.Continuation] = [:]

    init(initialStatus: SubscriptionEntitlementStatus = .inactive) {
        self.currentEntitlement = initialStatus
    }

    init(initialEntitlement: SubscriptionEntitlementStatus) {
        self.currentEntitlement = initialEntitlement
    }

    var entitlementUpdates: AsyncStream<SubscriptionEntitlementStatus> {
        AsyncStream { continuation in
            let id = UUID()
            self.entitlementContinuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { [weak self] in
                    await self?.removeContinuation(id: id)
                }
            }
            continuation.yield(self.currentEntitlement)
        }
    }

    private func removeContinuation(id: UUID) {
        entitlementContinuations.removeValue(forKey: id)
    }

    func setEntitlement(_ status: SubscriptionEntitlementStatus) {
        self.currentEntitlement = status
        for continuation in entitlementContinuations.values {
            continuation.yield(status)
        }
    }

    func setAvailableProducts(_ products: [Product]) {
        self.availableProducts = products
    }

    func setSimulatedIntroOfferEligibility(_ eligibility: [SubscriptionProductTier: Bool]) {
        self.simulatedIntroOfferEligibility = eligibility
    }

    func setSimulatedLoadError(_ error: Error?) {
        self.simulatedLoadError = error
    }

    func pauseNextRestoreForTesting() {
        shouldPauseNextRestore = true
        restoreDidStart = false
    }

    func waitUntilRestoreStartsForTesting() async {
        guard !restoreDidStart else { return }
        await withCheckedContinuation { restoreStartContinuation = $0 }
    }

    func completePausedRestoreForTesting(with status: SubscriptionEntitlementStatus) {
        restoreContinuation?.resume(returning: status)
        restoreContinuation = nil
    }

    func introOfferEligibility() async -> [SubscriptionProductTier: Bool] {
        var result: [SubscriptionProductTier: Bool] = [:]
        for tier in SubscriptionProductTier.allCases {
            result[tier] = tier.hasIntroductoryTrial && (simulatedIntroOfferEligibility[tier] ?? false)
        }
        return result
    }

    func loadProducts() async throws -> [Product] {
        if let error = simulatedLoadError {
            throw error
        }
        #if DEBUG
            let environment = ProcessInfo.processInfo.environment
            if availableProducts.isEmpty,
               environment["SPC_UI_TEST_AUTHENTICATED_USER_ID"] != nil,
               environment["SPC_UI_TEST_SUBSCRIPTION_FIXTURE"] != nil
               || environment["SPC_UI_TEST_PREMIUM_ACTIVE"] == "0"
            {
                availableProducts = try await Product.products(for: SubscriptionProductTier.allCases.map(\.productID))
            }
        #endif
        return availableProducts
    }

    func product(for tier: SubscriptionProductTier) async throws -> Product {
        if let match = availableProducts.first(where: { $0.id == tier.productID }) {
            return match
        }
        throw SubscriptionError.productNotFound(tier.productID)
    }

    func purchase(_ product: Product) async throws -> PurchaseOutcome {
        reviewedPurchaseSubmissionCount += 1
        lastReviewedPurchaseProductID = product.id
        if let error = simulatedPurchaseError {
            throw error
        }
        if let outcome = simulatedOutcome {
            if outcome.isSuccess {
                if let tier = SubscriptionProductTier(productID: product.id) {
                    if tier == .lifetime {
                        setEntitlement(.lifetime())
                    } else {
                        setEntitlement(.active(
                            tier: tier,
                            expirationDate: Date().addingTimeInterval(86400 * 30),
                            isInTrial: true,
                            isAutoRenewOn: true
                        ))
                    }
                }
            }
            return outcome
        }
        if let tier = SubscriptionProductTier(productID: product.id) {
            if tier == .lifetime {
                setEntitlement(.lifetime())
            } else {
                setEntitlement(.active(
                    tier: tier,
                    expirationDate: Date().addingTimeInterval(86400 * 30),
                    isInTrial: true,
                    isAutoRenewOn: true
                ))
            }
            return .mockSuccess(tier)
        }
        return .userCancelled
    }

    func purchase(tier: SubscriptionProductTier) async throws -> PurchaseOutcome {
        if let error = simulatedPurchaseError {
            throw error
        }
        if let outcome = simulatedOutcome {
            if outcome.isSuccess {
                if tier == .lifetime {
                    setEntitlement(.lifetime())
                } else {
                    setEntitlement(.active(
                        tier: tier,
                        expirationDate: Date().addingTimeInterval(86400 * 30),
                        isInTrial: true,
                        isAutoRenewOn: true
                    ))
                }
            }
            return outcome
        }
        if tier == .lifetime {
            setEntitlement(.lifetime())
        } else {
            setEntitlement(.active(
                tier: tier,
                expirationDate: Date().addingTimeInterval(86400 * 30),
                isInTrial: true,
                isAutoRenewOn: true
            ))
        }
        return .mockSuccess(tier)
    }

    func purchase(_ reviewedProduct: ReviewedSubscriptionProduct) async throws -> PurchaseOutcome {
        guard reviewedProduct.productID == reviewedProduct.tier.productID else {
            throw SubscriptionError.productNotFound(reviewedProduct.productID)
        }
        return try await purchase(reviewedProduct.product)
    }

    func refreshEntitlements() async -> SubscriptionEntitlementStatus {
        currentEntitlement
    }

    func restorePurchases() async throws -> SubscriptionEntitlementStatus {
        if shouldPauseNextRestore {
            shouldPauseNextRestore = false
            restoreDidStart = true
            restoreStartContinuation?.resume()
            restoreStartContinuation = nil
            return try await withCheckedThrowingContinuation { restoreContinuation = $0 }
        }
        if let error = simulatedRestoreError {
            throw error
        }
        return currentEntitlement
    }

    func startTransactionListener() async {}
    func stopTransactionListener() async {}
}
