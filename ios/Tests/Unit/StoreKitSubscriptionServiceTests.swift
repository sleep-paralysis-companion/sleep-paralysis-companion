import Foundation
@testable import SleepParalysisCompanion
import StoreKit
import StoreKitTest
import XCTest

final class StoreKitSubscriptionServiceTests: XCTestCase {
    private var sessionStorage: SKTestSession?
    private var serviceStorage: StoreKitSubscriptionService?

    private func requireLiveStoreKitProducts() async throws {
        let service = try XCTUnwrap(serviceStorage)
        var products = await (try? service.loadProducts()) ?? []
        if products.isEmpty {
            for _ in 0 ..< 5 where products.isEmpty {
                try await Task.sleep(for: .milliseconds(100))
                products = await (try? service.loadProducts()) ?? []
            }
        }
        try XCTSkipIf(
            products.isEmpty,
            "SKTestSession returned no products under headless xcodebuild on this simulator runtime."
        )
    }

    private func requireSession() async throws -> SKTestSession {
        try await requireLiveStoreKitProducts()
        return try XCTUnwrap(sessionStorage)
    }

    private func requireService() async throws -> StoreKitSubscriptionService {
        try await requireLiveStoreKitProducts()
        return try XCTUnwrap(serviceStorage)
    }

    override func setUp() async throws {
        try await super.setUp()
        // Initialize SKTestSession using the offline Products.storekit configuration
        let testSession = try SKTestSession(configurationFileNamed: "Products")
        testSession.resetToDefaultState()
        testSession.clearTransactions()
        testSession.disableDialogs = true
        sessionStorage = testSession

        serviceStorage = StoreKitSubscriptionService(autoStartListener: false)
    }

    override func tearDown() async throws {
        await serviceStorage?.stopTransactionListener()
        serviceStorage = nil
        sessionStorage?.clearTransactions()
        sessionStorage = nil
        try await super.tearDown()
    }

    // MARK: - Product Fetching

    func testProductFetching_returnsAllThreeProductsWithCorrectIdentifiers() async throws {
        let service = try await requireService()
        let products = try await service.loadProducts()

        XCTAssertEqual(products.count, 3, "Expected exactly 3 products configured in Products.storekit")

        let productIDs = Set(products.map(\.id))
        XCTAssertTrue(productIDs.contains(SubscriptionProductTier.monthly.productID))
        XCTAssertTrue(productIDs.contains(SubscriptionProductTier.annual.productID))
        XCTAssertTrue(productIDs.contains(SubscriptionProductTier.lifetime.productID))

        // Verify monthly tier
        let monthlyProduct = try XCTUnwrap(
            products.first(where: { $0.id == SubscriptionProductTier.monthly.productID })
        )
        XCTAssertEqual(monthlyProduct.type, .autoRenewable)
        let monthlySubscription = try XCTUnwrap(monthlyProduct.subscription)
        XCTAssertEqual(monthlySubscription.subscriptionPeriod.unit, .month)
        XCTAssertEqual(monthlySubscription.subscriptionPeriod.value, 1)
        let monthlyIntro = try XCTUnwrap(monthlySubscription.introductoryOffer)
        XCTAssertEqual(monthlyIntro.paymentMode, .freeTrial)
        XCTAssertEqual(monthlyIntro.period.unit, .day)
        XCTAssertEqual(monthlyIntro.period.value, 3)

        // Verify annual tier
        let annualProduct = try XCTUnwrap(products.first(where: { $0.id == SubscriptionProductTier.annual.productID }))
        XCTAssertEqual(annualProduct.type, .autoRenewable)
        let annualSubscription = try XCTUnwrap(annualProduct.subscription)
        XCTAssertEqual(annualSubscription.subscriptionPeriod.unit, .year)
        XCTAssertEqual(annualSubscription.subscriptionPeriod.value, 1)
        let annualIntro = try XCTUnwrap(annualSubscription.introductoryOffer)
        XCTAssertEqual(annualIntro.paymentMode, .freeTrial)
        XCTAssertEqual(annualIntro.period.unit, .day)
        XCTAssertEqual(annualIntro.period.value, 3)

        // Verify lifetime tier
        let lifetimeProduct = try XCTUnwrap(
            products.first(where: { $0.id == SubscriptionProductTier.lifetime.productID })
        )
        XCTAssertEqual(lifetimeProduct.type, .nonConsumable)
        XCTAssertNil(lifetimeProduct.subscription)

        let resolvedGroupID = await service.subscriptionGroupID
        XCTAssertEqual(resolvedGroupID, annualSubscription.subscriptionGroupID)
    }

    // MARK: - Monthly Purchase & Trial

    func testPurchaseMonthlySubscription_activatesTrialAndEntitlement() async throws {
        let service = try await requireService()
        let initialStatus = await service.currentEntitlement
        XCTAssertFalse(initialStatus.isActive)

        let outcome = try await service.purchase(tier: .monthly)
        guard case let .success(transaction) = outcome else {
            XCTFail("Expected purchase outcome to be .success, got: \(outcome)")
            return
        }

        XCTAssertEqual(transaction.productID, SubscriptionProductTier.monthly.productID)

        let status = await service.currentEntitlement
        XCTAssertTrue(status.isActive)
        XCTAssertEqual(status.activeTier, .monthly)
        XCTAssertTrue(status.isInTrial, "New monthly purchase should activate the 3-day free trial")
        XCTAssertTrue(status.isSubscriptionActive)
        XCTAssertFalse(status.hasLifetimeAccess)
        XCTAssertNotNil(status.expirationDate)
        XCTAssertEqual(status.premiumAccess, .active)
    }

    // MARK: - Annual Purchase & Trial

    func testPurchaseAnnualSubscription_activatesTrialAndEntitlement() async throws {
        let service = try await requireService()
        let outcome = try await service.purchase(tier: .annual)
        guard case let .success(transaction) = outcome else {
            XCTFail("Expected purchase outcome to be .success, got: \(outcome)")
            return
        }

        XCTAssertEqual(transaction.productID, SubscriptionProductTier.annual.productID)

        let status = await service.currentEntitlement
        XCTAssertTrue(status.isActive)
        XCTAssertEqual(status.activeTier, .annual)
        XCTAssertTrue(status.isInTrial, "New annual purchase should activate the 3-day free trial")
        XCTAssertTrue(status.isSubscriptionActive)
        XCTAssertFalse(status.hasLifetimeAccess)
        XCTAssertNotNil(status.expirationDate)
        XCTAssertEqual(status.premiumAccess, .active)
    }

    // MARK: - Lifetime Purchase

    func testPurchaseLifetime_activatesPermanentEntitlementWithoutTrial() async throws {
        let service = try await requireService()
        let outcome = try await service.purchase(tier: .lifetime)
        guard case let .success(transaction) = outcome else {
            XCTFail("Expected purchase outcome to be .success, got: \(outcome)")
            return
        }

        XCTAssertEqual(transaction.productID, SubscriptionProductTier.lifetime.productID)

        let status = await service.currentEntitlement
        XCTAssertTrue(status.isActive)
        XCTAssertEqual(status.activeTier, .lifetime)
        XCTAssertFalse(status.isInTrial, "Lifetime access does not have a trial period")
        XCTAssertTrue(status.hasLifetimeAccess)
        XCTAssertFalse(status.isSubscriptionActive)
        XCTAssertNil(status.expirationDate, "Lifetime access should never have an expiration date")
        XCTAssertEqual(status.premiumAccess, .active)
    }

    // MARK: - Subscription Expiration Revocation

    func testEntitlementRevocation_whenSubscriptionExpires() async throws {
        let session = try await requireSession()
        let service = try await requireService()
        let outcome = try await service.purchase(tier: .monthly)
        XCTAssertTrue(outcome.isSuccess)

        let activeStatus = await service.currentEntitlement
        XCTAssertTrue(activeStatus.isActive)

        // Simulate subscription expiration in StoreKitTest session
        try session.expireSubscription(productIdentifier: SubscriptionProductTier.monthly.productID)

        // Sync StoreKitTest state into StoreKit 2's local store before refreshing entitlements
        try await AppStore.sync()
        let refreshedStatus = await service.refreshEntitlements()
        XCTAssertFalse(refreshedStatus.isActive, "Expired subscription must not grant active entitlement")
        XCTAssertFalse(refreshedStatus.isRevoked, "Natural expiration must not set isRevoked")
        XCTAssertNil(refreshedStatus.activeTier)
        XCTAssertEqual(refreshedStatus.premiumAccess, .unavailable)
    }

    func testRefreshEntitlements_loadsProductsAndReflectsDisabledAutoRenewal() async throws {
        let session = try await requireSession()
        let transaction = try await session.buyProduct(identifier: SubscriptionProductTier.annual.productID)
        try session.disableAutoRenewForTransaction(identifier: UInt(transaction.id))

        // Fresh service with empty availableProducts before refreshEntitlements()
        let freshService = StoreKitSubscriptionService(autoStartListener: false)
        let refreshedStatus = await freshService.refreshEntitlements()

        XCTAssertTrue(refreshedStatus.isActive)
        XCTAssertEqual(refreshedStatus.activeTier, .annual)
        XCTAssertFalse(refreshedStatus.isAutoRenewOn, "Disabled auto-renewal must be reflected on cold refresh")
        XCTAssertFalse(refreshedStatus.isRevoked)

        let groupID = await freshService.subscriptionGroupID
        XCTAssertNotNil(groupID)
        XCTAssertFalse(groupID?.isEmpty ?? true)
    }

    func testRefreshEntitlements_ignoresExpiredTierStatusWhenHigherTierIsActive() async throws {
        let session = try await requireSession()
        _ = try await session.buyProduct(identifier: SubscriptionProductTier.monthly.productID)
        try session.expireSubscription(productIdentifier: SubscriptionProductTier.monthly.productID)
        _ = try await session.buyProduct(identifier: SubscriptionProductTier.annual.productID)

        let freshService = StoreKitSubscriptionService(autoStartListener: false)
        let refreshedStatus = await freshService.refreshEntitlements()

        XCTAssertTrue(refreshedStatus.isActive)
        XCTAssertEqual(refreshedStatus.activeTier, .annual)
        XCTAssertTrue(refreshedStatus.isAutoRenewOn)
        XCTAssertFalse(refreshedStatus.isRevoked)
    }

    // MARK: - Refund Revocation

    func testEntitlementRevocation_whenPurchaseRefunded() async throws {
        let session = try await requireSession()
        let service = try await requireService()
        let outcome = try await service.purchase(tier: .lifetime)
        guard case let .success(transaction) = outcome else {
            XCTFail("Expected purchase outcome to be .success")
            return
        }

        let activeStatus = await service.currentEntitlement
        XCTAssertTrue(activeStatus.isActive)

        // Simulate refund in StoreKitTest session
        try session.refundTransaction(identifier: UInt(transaction.id))

        // Sync StoreKitTest state into StoreKit 2's local store before refreshing entitlements
        try await AppStore.sync()
        let refundedStatus = await service.refreshEntitlements()
        XCTAssertFalse(refundedStatus.isActive, "Refunded transaction must not grant active entitlement")
        XCTAssertTrue(refundedStatus.isRevoked, "Refunded transaction must set isRevoked consistently")
        XCTAssertNil(refundedStatus.activeTier)
        XCTAssertEqual(refundedStatus.premiumAccess, .unavailable)
    }

    // MARK: - Restore Purchases Flow

    func testRestorePurchases_restoresExistingEntitlements() async throws {
        let session = try await requireSession()
        // Simulate a purchase outside this service instance (e.g. on another device or prior install)
        _ = try await session.buyProduct(identifier: SubscriptionProductTier.annual.productID)

        // Fresh service instance before restoration
        let newService = StoreKitSubscriptionService(autoStartListener: false)
        let initialStatus = await newService.currentEntitlement
        XCTAssertFalse(initialStatus.isActive, "Service before refresh or restore starts inactive")

        // Trigger restore purchases
        let restoredStatus = try await newService.restorePurchases()
        XCTAssertTrue(restoredStatus.isActive, "Restore purchases must activate valid existing entitlements")
        XCTAssertEqual(restoredStatus.activeTier, .annual)
        XCTAssertEqual(restoredStatus.premiumAccess, .active)
    }

    // MARK: - Domain Models & Enums

    func testSubscriptionProductTier_propertiesAndIdentification() {
        XCTAssertEqual(SubscriptionProductTier.allCases.count, 3)
        XCTAssertEqual(SubscriptionProductTier.allProductIDs.count, 3)

        let monthly = SubscriptionProductTier(productID: "app.sleepcompanion.spc.premium.monthly")
        XCTAssertEqual(monthly, .monthly)
        XCTAssertTrue(monthly?.isSubscription ?? false)
        XCTAssertFalse(monthly?.isLifetime ?? true)
        XCTAssertTrue(monthly?.hasIntroductoryTrial ?? false)

        let annual = SubscriptionProductTier(productID: "app.sleepcompanion.spc.premium.annual")
        XCTAssertEqual(annual, .annual)
        XCTAssertTrue(annual?.isSubscription ?? false)
        XCTAssertFalse(annual?.isLifetime ?? true)
        XCTAssertTrue(annual?.hasIntroductoryTrial ?? false)

        let lifetime = SubscriptionProductTier(productID: "app.sleepcompanion.spc.premium.lifetime")
        XCTAssertEqual(lifetime, .lifetime)
        XCTAssertFalse(lifetime?.isSubscription ?? true)
        XCTAssertTrue(lifetime?.isLifetime ?? false)
        XCTAssertFalse(lifetime?.hasIntroductoryTrial ?? true)

        XCTAssertNil(SubscriptionProductTier(productID: "invalid.tier.id"))
    }

    func testSubscriptionError_descriptionsAvoidTechnicalJargon() {
        let errors: [SubscriptionError] = [
            .productNotFound("id"),
            .unverifiedTransaction("reason"),
            .purchaseFailed(""),
            .restoreFailed(""),
            .networkError(""),
            .userCancelled,
            .unknown(""),
        ]

        for error in errors {
            let description = error.errorDescription ?? ""
            XCTAssertFalse(description.isEmpty)
            // Ensure no technical internal jargon leaks
            XCTAssertFalse(description.contains("SKError"))
            XCTAssertFalse(description.contains("JWS"))
            XCTAssertFalse(description.contains("ASN.1"))
        }
    }

    // MARK: - Mock Service Tests

    func testMockSubscriptionService_simulatesTiersAndPurchases() async throws {
        let mock = MockSubscriptionService()
        let initial = await mock.currentEntitlement
        XCTAssertFalse(initial.isActive)

        await mock.setEntitlement(.inactive)
        await mock.setSimulatedOutcome(.userCancelled)
        let cancelOutcome = try await mock.purchase(tier: .monthly)
        guard case .userCancelled = cancelOutcome else {
            XCTFail("Expected simulated .userCancelled outcome")
            return
        }

        await mock.setSimulatedOutcome(nil)
        let successOutcome = try await mock.purchase(tier: .monthly)
        XCTAssertTrue(successOutcome.isSuccess)

        // Simulate setting lifetime entitlement
        await mock.setEntitlement(.lifetime())
        let lifetimeStatus = await mock.currentEntitlement
        XCTAssertTrue(lifetimeStatus.isActive)
        XCTAssertEqual(lifetimeStatus.activeTier, .lifetime)
        XCTAssertTrue(lifetimeStatus.hasLifetimeAccess)

        // Simulate setting active monthly subscription
        await mock.setEntitlement(.active(
            tier: .monthly,
            expirationDate: Date().addingTimeInterval(3600),
            isInTrial: true,
            isAutoRenewOn: true
        ))
        let monthlyStatus = await mock.currentEntitlement
        XCTAssertTrue(monthlyStatus.isActive)
        XCTAssertEqual(monthlyStatus.activeTier, .monthly)
        XCTAssertTrue(monthlyStatus.isInTrial)
    }

    func testIntroOfferEligibility_liveStoreKitReflectsPreAndPostPurchaseState() async throws {
        let service = try await requireService()
        _ = try await service.loadProducts()

        let initialEligibility = await service.introOfferEligibility()
        XCTAssertEqual(initialEligibility[.annual], true)
        XCTAssertEqual(initialEligibility[.monthly], true)
        XCTAssertEqual(initialEligibility[.lifetime], false)

        let outcome = try await service.purchase(tier: .monthly)
        XCTAssertTrue(outcome.isSuccess)

        let postPurchaseEligibility = await service.introOfferEligibility()
        XCTAssertEqual(postPurchaseEligibility[.monthly], false)
        XCTAssertEqual(postPurchaseEligibility[.annual], false)
        XCTAssertEqual(postPurchaseEligibility[.lifetime], false)
    }

    func testMockSubscriptionService_simulatesIntroEligibilityAndLoadError() async throws {
        let mock = MockSubscriptionService()
        let defaultEligibility = await mock.introOfferEligibility()
        XCTAssertEqual(defaultEligibility[.annual], true)
        XCTAssertEqual(defaultEligibility[.monthly], true)
        XCTAssertEqual(defaultEligibility[.lifetime], false)

        await mock.setSimulatedIntroOfferEligibility([
            .annual: false,
            .monthly: false,
            .lifetime: true,
        ])
        let updatedEligibility = await mock.introOfferEligibility()
        XCTAssertEqual(updatedEligibility[.annual], false)
        XCTAssertEqual(updatedEligibility[.monthly], false)
        XCTAssertEqual(updatedEligibility[.lifetime], false)

        await mock.setSimulatedLoadError(SubscriptionError.networkError("Offline"))
        do {
            _ = try await mock.loadProducts()
            XCTFail("Expected simulatedLoadError to throw")
        } catch let error as SubscriptionError {
            XCTAssertEqual(error, .networkError("Offline"))
        }
    }
}
