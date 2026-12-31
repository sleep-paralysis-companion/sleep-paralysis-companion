import Foundation
@testable import SleepParalysisCompanion
import StoreKitTest
import XCTest

@MainActor
final class Auth44SubscriptionsTests: XCTestCase {
    private func select(
        _ principal: Auth32Principal,
        _ source: Auth41Installation,
        _ shell: InstallationSession
    ) async throws -> AppModel {
        try XCTUnwrap(shell.current).signIn(provider: .google)
        let attempt = try XCTUnwrap(shell.pending)
        try await source.returned(attempt, owner: principal)
        shell.resolve(attempt, accepting: true)
        let model = try XCTUnwrap(shell.current)
        XCTAssertTrue(model.permitsPresentation && model.userID == principal.subject)
        return model
    }

    private func launch(
        _ source: Auth41Installation,
        subscriptionService: any SubscriptionServiceProtocol
    ) -> InstallationSession {
        let shell = InstallationSession.isolated(authority: source) {
            makeTestAppModel(isolatedPresentation: true, subscriptionService: subscriptionService)
        }
        shell.launch()
        return shell
    }

    func testLaunchBeforeIdentityResolvesBlocksPaywallPurchaseRestoreAndUpdates() async throws {
        let service = MockSubscriptionService(initialStatus: .inactive)
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        let source = Auth41Installation(rig)
        let shell = launch(source, subscriptionService: service)

        let chooser = try XCTUnwrap(shell.current)
        XCTAssertEqual(chooser.launchDestination, .authentication)
        XCTAssertFalse(chooser.permitsPresentation)

        chooser.presentPaywall(source: "pre_auth")
        XCTAssertFalse(chooser.isPaywallPresented)

        await service.setEntitlement(.active(
            tier: .annual,
            expirationDate: Date().addingTimeInterval(86400 * 30),
            isInTrial: false,
            isAutoRenewOn: true
        ))
        await chooser.refreshSubscriptionStatus()
        await chooser.purchase(tier: .annual)
        await chooser.restorePurchases()
        XCTAssertFalse(chooser.subscriptionEntitlement.isActive)
        XCTAssertFalse(chooser.isPaywallPresented)
        XCTAssertNil(chooser.purchaseErrorMessage)
        XCTAssertNil(chooser.purchasePendingMessage)
        XCTAssertNil(chooser.feedbackMessage)
    }

    func testPendingPurchaseAndDelayedRestoreAfterSwitchNeverMutateSuccessor() async throws {
        let service = MockSubscriptionService(initialStatus: .inactive)
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        let source = Auth41Installation(rig)
        let shell = launch(source, subscriptionService: service)

        let modelA = try await select(rig.first, source, shell)
        modelA.presentPaywall(source: "gate_curated_audio")
        XCTAssertTrue(modelA.isPaywallPresented)

        await service.setSimulatedOutcome(.pending)
        await modelA.purchase(tier: .annual)
        XCTAssertNotNil(modelA.purchasePendingMessage)
        XCTAssertTrue(modelA.isPaywallPresented)

        // Start a restore under A that suspends across A -> B.
        await service.pauseNextRestoreForTesting()
        let restoreTaskA = Task { await modelA.restorePurchases() }
        await service.waitUntilRestoreStartsForTesting()
        XCTAssertTrue(modelA.isRestoring)

        modelA.signOut()
        XCTAssertFalse(modelA.isPaywallPresented)
        XCTAssertFalse(modelA.isRestoring)
        XCTAssertNil(modelA.purchasePendingMessage)
        XCTAssertNil(modelA.purchaseErrorMessage)
        XCTAssertNil(modelA.paywallSessionID)
        XCTAssertFalse(modelA.subscriptionEntitlement.isActive)
        try shell.resume(XCTUnwrap(shell.closing))

        let modelB = try await select(rig.second, source, shell)
        XCTAssertFalse(modelB.isPaywallPresented)
        XCTAssertFalse(modelB.isPurchasing)
        XCTAssertFalse(modelB.isRestoring)
        XCTAssertNil(modelB.purchasePendingMessage)
        XCTAssertNil(modelB.purchaseErrorMessage)
        XCTAssertNil(modelB.feedbackMessage)
        XCTAssertFalse(modelB.subscriptionEntitlement.isActive)

        // A's delayed restore resolves as active after B is published.
        let activeA = SubscriptionEntitlementStatus.active(
            tier: .annual,
            expirationDate: Date().addingTimeInterval(86400 * 30),
            isInTrial: false,
            isAutoRenewOn: true
        )
        await service.completePausedRestoreForTesting(with: activeA)
        await restoreTaskA.value

        XCTAssertFalse(modelA.subscriptionEntitlement.isActive)
        XCTAssertNil(modelA.feedbackMessage)
        XCTAssertFalse(modelB.subscriptionEntitlement.isActive)
        XCTAssertNil(modelB.feedbackMessage)
        XCTAssertFalse(modelB.isPaywallPresented)
    }

    func testDelayedEntitlementListenerAndGroupIDStopOnRetirement() async throws {
        let service = MockSubscriptionService(initialStatus: .inactive)
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        let source = Auth41Installation(rig)
        let shell = launch(source, subscriptionService: service)

        let modelA = try await select(rig.first, source, shell)
        let activeAnnual = SubscriptionEntitlementStatus.active(
            tier: .annual,
            expirationDate: Date().addingTimeInterval(86400 * 30),
            isInTrial: false,
            isAutoRenewOn: true
        )
        await service.setEntitlement(activeAnnual)
        await waitForAppModel { modelA.subscriptionEntitlement.isActive }
        XCTAssertEqual(modelA.subscriptionEntitlement.activeTier, .annual)

        // Retire A and verify A's listener no longer receives updates or revocations.
        modelA.signOut()
        XCTAssertFalse(modelA.subscriptionEntitlement.isActive)
        try shell.resume(XCTUnwrap(shell.closing))

        await service.setEntitlement(.revoked)
        await modelA.refreshSubscriptionStatus()
        let groupID = await modelA.resolveSubscriptionGroupID()
        XCTAssertNil(groupID)
        XCTAssertFalse(modelA.subscriptionEntitlement.isRevoked)
        XCTAssertFalse(modelA.subscriptionEntitlement.isActive)
    }

    func testSameAppleIDTwoIdentitiesCannotRestoreEachOthersPurchases() async throws {
        let config = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "Products", withExtension: "storekit"))
        let session = try SKTestSession(contentsOf: config)
        session.resetToDefaultState()
        session.clearTransactions()
        session.disableDialogs = true
        defer { session.clearTransactions() }
        let service = StoreKitSubscriptionService.live()
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        let source = Auth41Installation(rig)
        let shell = launch(source, subscriptionService: service)

        let modelA = try await select(rig.first, source, shell)
        modelA.presentPaywall(source: "gate_personal_audio")
        XCTAssertTrue(modelA.isPaywallPresented)
        XCTAssertNotNil(modelA.paywallSessionID)

        let first = try XCTUnwrap(modelA.subscriptionService as? StoreKitSubscriptionService)
        XCTAssertEqual(first.userID, rig.first.subject)
        let purchase = try await first.purchase(tier: .lifetime)
        XCTAssertTrue(purchase.isSuccess)
        await modelA.refreshSubscriptionStatus()
        XCTAssertTrue(modelA.subscriptionEntitlement.hasLifetimeAccess)
        modelA.signOut()
        try shell.resume(XCTUnwrap(shell.closing))

        let modelB = try await select(rig.second, source, shell)
        XCTAssertFalse(modelB.isPaywallPresented)
        XCTAssertNil(modelB.paywallSessionID)
        XCTAssertNil(modelB.purchasePendingMessage)
        XCTAssertNil(modelB.purchaseErrorMessage)

        let second = try XCTUnwrap(modelB.subscriptionService as? StoreKitSubscriptionService)
        XCTAssertEqual(second.userID, rig.second.subject)
        XCTAssertFalse(first === second)
        await modelB.refreshSubscriptionStatus()
        XCTAssertFalse(modelB.subscriptionEntitlement.isActive)
        await modelB.restorePurchases()
        XCTAssertFalse(modelB.subscriptionEntitlement.isActive)
        XCTAssertEqual(modelB.feedbackMessage, SubscriptionError.accountOwnershipConflict.localizedDescription)
        XCTAssertFalse(modelA.subscriptionEntitlement.isActive)
        XCTAssertNil(modelA.feedbackMessage)
    }

    func testGracePeriodRevokedAndExpiredAccessWithPreparedCatalog() async throws {
        // Verify EntitlementResolver rules for grace, revoked, and expired unchanged.
        let now = Phase1BFixture.now
        let grace = EntitlementResolver.resolve([
            EntitlementResolver.Source(
                tier: .monthly,
                transactionID: 1,
                purchaseDate: now.addingTimeInterval(-30 * 86400),
                originalPurchaseDate: now.addingTimeInterval(-30 * 86400),
                paidPeriodExpiration: now.addingTimeInterval(-60),
                isIntroductoryTrial: false,
                isRevoked: false,
                renewal: .grace(willRenew: true, expiration: now.addingTimeInterval(7 * 86400))
            ),
        ], now: now)
        XCTAssertEqual(grace.premiumAccess, .active)
        XCTAssertEqual(grace.recurring?.period, .grace)

        let revoked = EntitlementResolver.resolve([
            EntitlementResolver.Source(
                tier: .annual,
                transactionID: 2,
                purchaseDate: now.addingTimeInterval(-86400),
                originalPurchaseDate: now.addingTimeInterval(-86400),
                paidPeriodExpiration: now.addingTimeInterval(360 * 86400),
                isIntroductoryTrial: false,
                isRevoked: true,
                renewal: .revoked
            ),
        ], now: now)
        XCTAssertEqual(revoked.premiumAccess, .unavailable)
        XCTAssertTrue(revoked.isRevoked)

        let expired = EntitlementResolver.resolve([
            EntitlementResolver.Source(
                tier: .annual,
                transactionID: 3,
                purchaseDate: now.addingTimeInterval(-400 * 86400),
                originalPurchaseDate: now.addingTimeInterval(-400 * 86400),
                paidPeriodExpiration: now.addingTimeInterval(-86400),
                isIntroductoryTrial: false,
                isRevoked: false,
                renewal: .expired
            ),
        ], now: now)
        XCTAssertEqual(expired.premiumAccess, .unavailable)
        XCTAssertFalse(expired.isActive)

        // Confirm prepared StoreKitTest catalog loads cleanly without real purchases.
        let config = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "Products", withExtension: "storekit"))
        let skSession = try SKTestSession(contentsOf: config)
        defer {
            skSession.resetToDefaultState()
            skSession.clearTransactions()
        }
        skSession.disableDialogs = true
        let storeKitService = StoreKitSubscriptionService(autoStartListener: false)
        let products = try await storeKitService.loadProducts()
        XCTAssertEqual(Set(products.map(\.id)), Set(SubscriptionProductTier.allProductIDs))
    }
}
