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
        let service = StoreKitSubscriptionService(autoStartListener: false)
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
        let service = StoreKitSubscriptionService(autoStartListener: false)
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
