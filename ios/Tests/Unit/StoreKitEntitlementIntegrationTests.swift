@testable import SleepParalysisCompanion
import StoreKit
import StoreKitTest
import XCTest

final class StoreKitEntitlementIntegrationTests: XCTestCase {
    func testPrepareStoreKitCatalog() async throws {
        let session = try storeKitSession()
        defer { session.clearTransactions() }

        let lifetime = SubscriptionProductTier.lifetime.productID
        _ = try await session.buyProduct(identifier: lifetime)
        XCTAssertEqual(session.allTransactions().map(\.productIdentifier), [lifetime])
    }

    func testVerifiedStoreKitGraceRetainsAccess() async throws {
        let session = try storeKitSession()
        defer {
            session.resetToDefaultState()
            session.clearTransactions()
        }
        // A slower renewal rate keeps the simulated grace window open
        // long enough for hosted storekitd to publish the transaction.
        session.timeRate = .oneRenewalEveryMinute
        session.billingGracePeriodIsEnabled = true
        session.shouldEnterBillingRetryOnRenewal = true
        let service = StoreKitSubscriptionService(userID: UUID(), autoStartListener: false)
        let purchase = try await service.purchase(tier: .monthly)
        XCTAssertTrue(purchase.isSuccess)

        let grace = try await waitForEntitlement(from: service) { $0.recurring?.period == .grace }
        XCTAssertEqual(grace.premiumAccess, .active)
        XCTAssertNotNil(grace.recurring?.gracePeriodExpiration)
        XCTAssertNil(grace.recurring?.nextRenewalDate)
    }

    func testVerifiedStoreKitLifetimeAndSubscriptionAreBothRetained() async throws {
        let session = try storeKitSession()
        defer { session.clearTransactions() }
        let service = StoreKitSubscriptionService(userID: UUID(), autoStartListener: false)
        let monthly = try await service.purchase(tier: .monthly)
        XCTAssertTrue(monthly.isSuccess)
        let lifetime = try await service.purchase(tier: .lifetime)
        XCTAssertTrue(lifetime.isSuccess)

        let dual = try await waitForEntitlement(from: service) { $0.hasLifetimeAccess && $0.isSubscriptionActive }
        XCTAssertTrue(dual.hasLifetimeAccess)
        XCTAssertEqual(dual.recurring?.tier, .monthly)
        XCTAssertTrue(dual.isInTrial)
        XCTAssertEqual(dual.premiumAccess, .active)
    }

    func testThreeAccountsOnOneStoreOnlyOriginalPurchaserGetsAccess() async throws {
        let session = try storeKitSession()
        defer { session.clearTransactions() }
        let owner = UUID()
        let first = StoreKitSubscriptionService(userID: owner, autoStartListener: false)
        guard case let .success(transaction) = try await first.purchase(tier: .monthly) else {
            return XCTFail("Expected a verified purchase for the first account")
        }
        XCTAssertEqual(transaction.appAccountToken, owner)
        let original = try await waitForEntitlement(from: first) { $0.isActive }
        XCTAssertEqual(original.activeTier, .monthly)

        let purchaseCount = session.allTransactions().count
        for otherID in [UUID(), UUID()] {
            let other = StoreKitSubscriptionService.live(for: otherID)
            await assertNoAccess(other, expectedError: .accountOwnershipConflict)
            await other.stopTransactionListener()
        }
        await assertNoAccess(StoreKitSubscriptionService.live(), expectedError: .signInRequired)
        XCTAssertEqual(session.allTransactions().count, purchaseCount)

        let returning = StoreKitSubscriptionService(userID: owner, autoStartListener: false)
        let status = try await returning.restorePurchases()
        XCTAssertEqual(status.activeTier, .monthly)
    }

    func testUnlinkedPurchaseCannotBeClaimedByAnArbitraryAccount() async throws {
        let session = try storeKitSession()
        defer { session.clearTransactions() }
        let transaction = try await session.buyProduct(identifier: SubscriptionProductTier.lifetime.productID)
        XCTAssertNil(transaction.appAccountToken)
        try await AppStore.sync()
        let service = StoreKitSubscriptionService(userID: UUID(), autoStartListener: false)
        await assertNoAccess(service, expectedError: .unlinkedPurchase)
        XCTAssertEqual(session.allTransactions().count, 1)
    }

    private func assertNoAccess(
        _ service: StoreKitSubscriptionService,
        expectedError: SubscriptionError
    ) async {
        let initial = await service.refreshEntitlements()
        XCTAssertEqual(initial, .inactive)
        do {
            _ = try await service.restorePurchases()
            XCTFail("Restore should have refused access")
        } catch {
            XCTAssertEqual(error as? SubscriptionError, expectedError)
        }
        do {
            let outcome = try await service.purchase(tier: .lifetime)
            XCTAssertEqual(outcome.error, expectedError)
        } catch {
            XCTFail("Expected a rejected purchase outcome")
        }
        let final = await service.currentEntitlement
        XCTAssertEqual(final, .inactive)
    }

    private func storeKitSession() throws -> SKTestSession {
        let config = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "Products", withExtension: "storekit"))
        let session = try SKTestSession(contentsOf: config)
        session.resetToDefaultState()
        session.clearTransactions()
        session.disableDialogs = true
        return session
    }

    private func waitForEntitlement(
        from service: StoreKitSubscriptionService,
        matching predicate: (SubscriptionEntitlementStatus) -> Bool
    ) async throws -> SubscriptionEntitlementStatus {
        var status = await service.refreshEntitlements()
        for _ in 0 ..< 800 where !predicate(status) {
            try await Task.sleep(for: .milliseconds(150))
            status = await service.refreshEntitlements()
        }
        XCTAssertTrue(predicate(status), "Unexpected StoreKit state: \(status)")
        return status
    }
}
