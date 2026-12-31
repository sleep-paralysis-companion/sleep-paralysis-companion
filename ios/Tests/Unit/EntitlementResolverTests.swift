@testable import SleepParalysisCompanion
import XCTest

final class EntitlementResolverTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var past: Date {
        now.addingTimeInterval(-60)
    }

    private var future: Date {
        now.addingTimeInterval(3600)
    }

    func testSubscribedKeepsVerifiedRenewalSeparateFromPaidExpiration() {
        let renewal = future.addingTimeInterval(60)
        let status = resolve(source(.annual, .subscribed(willRenew: true, renewalDate: renewal), paidUntil: future))

        XCTAssertEqual(status.premiumAccess, .active)
        XCTAssertEqual(status.recurring?.period, .subscribed)
        XCTAssertEqual(status.recurring?.paidPeriodExpiration, future)
        XCTAssertEqual(status.recurring?.nextRenewalDate, renewal)
    }

    func testGraceKeepsAccessPastPaidExpirationWithKnownGraceDeadline() throws {
        let status = resolve(source(.annual, .grace(willRenew: true, expiration: future), paidUntil: past))
        let recurring = try XCTUnwrap(status.recurring)

        XCTAssertEqual(status.premiumAccess, .active)
        XCTAssertEqual(recurring.period, .grace)
        XCTAssertEqual(recurring.paidPeriodExpiration, past)
        XCTAssertEqual(recurring.gracePeriodExpiration, future)
        XCTAssertEqual(recurring.accessExpiration, future)
        XCTAssertNil(recurring.nextRenewalDate)
        let disclosure = SubscriptionBillingPresentation.disclosure(for: recurring, now: now)
        XCTAssertTrue(disclosure.contains("Apple is retrying payment"))
        XCTAssertTrue(disclosure.contains(future.formatted(date: .abbreviated, time: .omitted)))
        XCTAssertFalse(disclosure.contains("Next renewal date"))
    }

    func testGraceWithoutOptionalDeadlineKeepsAccessWithoutInventingADate() throws {
        let status = resolve(source(.monthly, .grace(willRenew: false, expiration: nil), paidUntil: past))
        let recurring = try XCTUnwrap(status.recurring)

        XCTAssertEqual(status.premiumAccess, .active)
        XCTAssertNil(recurring.accessExpiration)
        XCTAssertFalse(status.isAutoRenewOn)
        let disclosure = SubscriptionBillingPresentation.disclosure(for: recurring, now: now)
        XCTAssertTrue(disclosure.contains("access continues during the grace period"))
        XCTAssertTrue(disclosure.contains("Auto-renewal is off"))
    }

    func testRetryAndExpirationDoNotGrantAccessEvenWithFuturePaidExpiration() {
        XCTAssertEqual(resolve(source(.annual, .billingRetry, paidUntil: future)), .inactive)
        XCTAssertEqual(resolve(source(.annual, .expired, paidUntil: future)), .inactive)
    }

    func testGraceRecoveryAndExpiryResolveFromNewEvidence() {
        let grace = source(.monthly, .grace(willRenew: true, expiration: future), paidUntil: past)
        XCTAssertEqual(resolve(grace).recurring?.period, .grace)
        let recovered = source(.monthly, .subscribed(willRenew: true, renewalDate: future), paidUntil: future)
        XCTAssertEqual(resolve(recovered).recurring?.period, .subscribed)
        XCTAssertEqual(resolve(recovered).recurring?.nextRenewalDate, future)
        XCTAssertEqual(EntitlementResolver.resolve([grace], now: future), .inactive)
        XCTAssertEqual(resolve(source(.monthly, .billingRetry)), .inactive)
        XCTAssertEqual(resolve(), .inactive)
    }

    func testRevocationInTransactionOrRenewalStateDeniesThatSource() {
        XCTAssertEqual(resolve(source(.annual, .revoked)), .revoked)
        XCTAssertEqual(resolve(source(.annual, .grace(willRenew: true, expiration: future), revoked: true)), .revoked)
        XCTAssertEqual(resolve(source(.lifetime, .unavailable, revoked: true)), .revoked)
    }

    func testCurrentEntitlementSurvivesUnavailableRenewalMetadata() throws {
        for date in [past, future, nil] {
            let status = resolve(source(.annual, .unavailable, paidUntil: date))
            XCTAssertEqual(status.premiumAccess, .active)
            XCTAssertFalse(status.isAutoRenewStatusKnown)
            XCTAssertNil(status.recurring?.nextRenewalDate)
            let recurring = try XCTUnwrap(status.recurring)
            let disclosure = SubscriptionBillingPresentation.disclosure(for: recurring, now: now)
            XCTAssertFalse(disclosure.contains("Next renewal date"))
            XCTAssertFalse(disclosure.contains("Auto-renewal is off"))
        }
    }

    func testStaleRenewalDateIsOmittedEvenWhenAutoRenewalIsEnabled() throws {
        let status = resolve(source(.annual, .subscribed(willRenew: true, renewalDate: past), paidUntil: future))
        let recurring = try XCTUnwrap(status.recurring)
        XCTAssertTrue(status.isAutoRenewOn)
        XCTAssertNil(recurring.nextRenewalDate)
        XCTAssertFalse(SubscriptionBillingPresentation.disclosure(for: recurring, now: now)
            .contains("Next renewal date:"))
    }

    func testMultipleStatusesKeepValidSourcesRegardlessOfOrder() {
        let invalidAnnual = source(.annual, .expired, id: 2)
        let revokedMonthly = source(.monthly, .revoked, id: 3)
        let subscribed = source(.monthly, .subscribed(willRenew: true, renewalDate: future), paidUntil: future)
        let grace = source(.annual, .grace(willRenew: true, expiration: future), id: 4)
        XCTAssertEqual(resolve(invalidAnnual, subscribed, revokedMonthly).activeTier, .monthly)
        XCTAssertEqual(
            resolve(revokedMonthly, subscribed, invalidAnnual),
            resolve(invalidAnnual, subscribed, revokedMonthly)
        )
        XCTAssertEqual(resolve(subscribed, grace, invalidAnnual).activeTier, .annual)
    }

    func testLifetimePreservesAnnualMonthlyTrialCanceledUnknownAndGrace() {
        let lifetime = source(.lifetime, .unavailable, id: 99)
        let renewing = EntitlementResolver.Renewal.subscribed(willRenew: true, renewalDate: future)
        let cases: [EntitlementResolver.Source] = [
            source(.annual, renewing, paidUntil: future),
            source(.monthly, renewing, paidUntil: future),
            source(.annual, renewing, paidUntil: future, trial: true),
            source(.annual, .subscribed(willRenew: false, renewalDate: future), paidUntil: future),
            source(.monthly, .unavailable, paidUntil: future),
            source(.annual, .grace(willRenew: true, expiration: future), paidUntil: past),
        ]
        for recurring in cases {
            let status = resolve(recurring, lifetime)
            XCTAssertEqual(status.recurring, resolve(recurring).recurring)
            XCTAssertEqual(status.premiumAccess, .active)
            XCTAssertEqual(status.activeTier, .lifetime)
            XCTAssertEqual(status.latestTransactionID, 99)
            XCTAssertEqual(status.recurring?.tier, recurring.tier)
            XCTAssertTrue(status.hasLifetimeAccess)
            XCTAssertTrue(status.isSubscriptionActive)
        }
    }

    func testLossOfEitherSourcePreservesTheOther() {
        let lifetime = source(.lifetime, .unavailable, id: 99)
        let annual = source(.annual, .subscribed(willRenew: true, renewalDate: future), paidUntil: future)
        for state in [EntitlementResolver.Renewal.expired, .revoked, .billingRetry] {
            XCTAssertEqual(
                resolve(lifetime, source(.annual, state)).lifetimeOwnership,
                resolve(lifetime).lifetimeOwnership
            )
            XCTAssertFalse(resolve(lifetime, source(.annual, state)).isSubscriptionActive)
        }
        let survivingAnnual = resolve(source(.lifetime, .unavailable, id: 99, revoked: true), annual)
        XCTAssertEqual(survivingAnnual.activeTier, .annual)
        XCTAssertEqual(survivingAnnual.premiumAccess, .active)
        XCTAssertFalse(survivingAnnual.isRevoked)
    }

    private func resolve(_ sources: EntitlementResolver.Source...) -> SubscriptionEntitlementStatus {
        EntitlementResolver.resolve(sources, now: now)
    }

    private func source(
        _ tier: SubscriptionProductTier,
        _ renewal: EntitlementResolver.Renewal,
        id: UInt64 = 1,
        paidUntil: Date? = nil,
        trial: Bool = false,
        revoked: Bool = false
    ) -> EntitlementResolver.Source {
        EntitlementResolver.Source(
            tier: tier,
            transactionID: id,
            purchaseDate: past,
            originalPurchaseDate: past,
            paidPeriodExpiration: paidUntil,
            isIntroductoryTrial: trial,
            isRevoked: revoked,
            renewal: renewal
        )
    }
}
