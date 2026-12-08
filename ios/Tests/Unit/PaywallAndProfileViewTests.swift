import Foundation
@testable import SleepParalysisCompanion
import SwiftUI
import XCTest

@MainActor
final class PaywallAndProfileViewTests: XCTestCase {
    // MARK: - Paywall Presentation & Dismissal

    func testPaywallViewCreationAndDismissal() async {
        let mockService = MockSubscriptionService()
        let model = makeTestAppModel(subscriptionService: mockService)

        XCTAssertFalse(model.isPaywallPresented)
        model.presentPaywall()
        XCTAssertTrue(model.isPaywallPresented)

        await mockService.setSimulatedOutcome(.pending)
        await model.purchase(tier: .annual)
        XCTAssertNotNil(model.purchasePendingMessage)

        let view = PaywallView(model: model)
        XCTAssertNotNil(view.body)

        model.dismissPaywall()
        XCTAssertFalse(model.isPaywallPresented)
        XCTAssertNil(model.purchaseErrorMessage)
        XCTAssertNil(model.purchasePendingMessage)
    }

    // MARK: - Paywall Purchase Flow

    func testPaywallPurchaseAnnualSuccessDismissesPaywall() async {
        let mockService = MockSubscriptionService()
        let model = makeTestAppModel(subscriptionService: mockService)

        model.presentPaywall()
        XCTAssertTrue(model.isPaywallPresented)

        await model.purchase(tier: .annual)

        XCTAssertFalse(model.isPaywallPresented)
        XCTAssertNil(model.purchaseErrorMessage)
        XCTAssertTrue(model.subscriptionEntitlement.isActive)
        XCTAssertEqual(model.subscriptionEntitlement.activeTier, .annual)
    }

    func testPaywallPurchaseMonthlySuccessDismissesPaywall() async {
        let mockService = MockSubscriptionService()
        let model = makeTestAppModel(subscriptionService: mockService)

        model.presentPaywall()
        XCTAssertTrue(model.isPaywallPresented)

        await model.purchase(tier: .monthly)

        XCTAssertFalse(model.isPaywallPresented)
        XCTAssertNil(model.purchaseErrorMessage)
        XCTAssertTrue(model.subscriptionEntitlement.isActive)
        XCTAssertEqual(model.subscriptionEntitlement.activeTier, .monthly)
    }

    func testPaywallPurchaseLifetimeSuccessDismissesPaywall() async {
        let mockService = MockSubscriptionService()
        let model = makeTestAppModel(subscriptionService: mockService)

        model.presentPaywall()
        XCTAssertTrue(model.isPaywallPresented)

        await model.purchase(tier: .lifetime)

        XCTAssertFalse(model.isPaywallPresented)
        XCTAssertNil(model.purchaseErrorMessage)
        XCTAssertTrue(model.subscriptionEntitlement.isActive)
        XCTAssertTrue(model.subscriptionEntitlement.hasLifetimeAccess)
    }

    // MARK: - Paywall Restore Flow

    func testPaywallRestoreWhenActiveDismissesPaywall() async {
        let activeStatus = SubscriptionEntitlementStatus.active(
            tier: .annual,
            expirationDate: Date().addingTimeInterval(86400 * 365),
            isInTrial: false,
            isAutoRenewOn: true
        )
        let mockService = MockSubscriptionService(initialStatus: activeStatus)
        let model = makeTestAppModel(subscriptionService: mockService)

        model.presentPaywall()
        XCTAssertTrue(model.isPaywallPresented)

        await model.restorePurchases()

        XCTAssertFalse(model.isPaywallPresented)
        XCTAssertNil(model.purchaseErrorMessage)
        XCTAssertTrue(model.subscriptionEntitlement.isActive)
    }

    func testPaywallRestoreWhenInactiveLeavesPaywallPresentedWithError() async {
        let mockService = MockSubscriptionService(initialStatus: .inactive)
        let model = makeTestAppModel(subscriptionService: mockService)

        model.presentPaywall()
        XCTAssertTrue(model.isPaywallPresented)

        await model.restorePurchases()

        XCTAssertTrue(model.isPaywallPresented)
        XCTAssertEqual(model.purchaseErrorMessage, "No active subscription found to restore.")
    }

    // MARK: - MeProfileView Dynamic Entitlement Rendering

    func testMeProfileViewFreeUserState() {
        let mockService = MockSubscriptionService(initialStatus: .inactive)
        let model = makeTestAppModel(subscriptionService: mockService)

        XCTAssertFalse(model.subscriptionEntitlement.isActive)

        let profileView = MeProfileView(model: model)
        XCTAssertNotNil(profileView.body)

        // Verifying opening paywall from MeProfileView works
        XCTAssertFalse(model.isPaywallPresented)
        model.presentPaywall()
        XCTAssertTrue(model.isPaywallPresented)
    }

    func testMeProfileViewActiveTrialState() async {
        let trialStatus = SubscriptionEntitlementStatus.active(
            tier: .annual,
            expirationDate: Date().addingTimeInterval(86400 * 3),
            isInTrial: true,
            isAutoRenewOn: true
        )
        let mockService = MockSubscriptionService(initialStatus: trialStatus)
        await mockService.setSimulatedSubscriptionGroupID("21443422")
        let model = makeTestAppModel(subscriptionService: mockService)
        model.subscriptionEntitlement = trialStatus
        _ = await model.resolveSubscriptionGroupID()

        XCTAssertTrue(model.subscriptionEntitlement.isActive)
        XCTAssertTrue(model.subscriptionEntitlement.isInTrial)
        XCTAssertEqual(model.subscriptionEntitlement.activeTier, .annual)
        XCTAssertEqual(model.subscriptionGroupID, "21443422")

        let profileView = MeProfileView(model: model)
        XCTAssertNotNil(profileView.body)
    }

    func testMeProfileViewActiveNonRenewingStateWithoutGroupID() {
        let nonRenewingStatus = SubscriptionEntitlementStatus.active(
            tier: .monthly,
            expirationDate: Date().addingTimeInterval(86400 * 30),
            isInTrial: false,
            isAutoRenewOn: false
        )
        let mockService = MockSubscriptionService(initialStatus: nonRenewingStatus)
        let model = makeTestAppModel(subscriptionService: mockService)
        model.subscriptionEntitlement = nonRenewingStatus

        XCTAssertNil(model.subscriptionGroupID)
        XCTAssertFalse(model.subscriptionEntitlement.isAutoRenewOn)

        let profileView = MeProfileView(model: model)
        XCTAssertNotNil(profileView.body)
    }

    func testMeProfileViewActiveMonthlyState() {
        let monthlyStatus = SubscriptionEntitlementStatus.active(
            tier: .monthly,
            expirationDate: Date().addingTimeInterval(86400 * 30),
            isInTrial: false,
            isAutoRenewOn: true
        )
        let mockService = MockSubscriptionService(initialStatus: monthlyStatus)
        let model = makeTestAppModel(subscriptionService: mockService)
        model.subscriptionEntitlement = monthlyStatus

        XCTAssertTrue(model.subscriptionEntitlement.isActive)
        XCTAssertFalse(model.subscriptionEntitlement.isInTrial)
        XCTAssertEqual(model.subscriptionEntitlement.activeTier, .monthly)

        let profileView = MeProfileView(model: model)
        XCTAssertNotNil(profileView.body)
    }

    func testMeProfileViewLifetimeState() {
        let lifetimeStatus = SubscriptionEntitlementStatus.lifetime()
        let mockService = MockSubscriptionService(initialStatus: lifetimeStatus)
        let model = makeTestAppModel(subscriptionService: mockService)
        model.subscriptionEntitlement = lifetimeStatus

        XCTAssertTrue(model.subscriptionEntitlement.isActive)
        XCTAssertTrue(model.subscriptionEntitlement.hasLifetimeAccess)

        let profileView = MeProfileView(model: model)
        XCTAssertNotNil(profileView.body)
    }

    // MARK: - Product Tier Definitions & Metadata

    func testSubscriptionTierMetadata() {
        XCTAssertEqual(SubscriptionProductTier.allCases.count, 3)

        XCTAssertEqual(SubscriptionProductTier.annual.productID, "app.sleepcompanion.spc.premium.annual")
        XCTAssertEqual(SubscriptionProductTier.annual.referencePriceUSD, "$59.99")
        XCTAssertTrue(SubscriptionProductTier.annual.hasIntroductoryTrial)
        XCTAssertTrue(SubscriptionProductTier.annual.isSubscription)
        XCTAssertFalse(SubscriptionProductTier.annual.isLifetime)

        XCTAssertEqual(SubscriptionProductTier.monthly.productID, "app.sleepcompanion.spc.premium.monthly")
        XCTAssertEqual(SubscriptionProductTier.monthly.referencePriceUSD, "$8.99")
        XCTAssertTrue(SubscriptionProductTier.monthly.hasIntroductoryTrial)
        XCTAssertTrue(SubscriptionProductTier.monthly.isSubscription)
        XCTAssertFalse(SubscriptionProductTier.monthly.isLifetime)

        XCTAssertEqual(SubscriptionProductTier.lifetime.productID, "app.sleepcompanion.spc.premium.lifetime")
        XCTAssertEqual(SubscriptionProductTier.lifetime.referencePriceUSD, "$149.99")
        XCTAssertFalse(SubscriptionProductTier.lifetime.hasIntroductoryTrial)
        XCTAssertFalse(SubscriptionProductTier.lifetime.isSubscription)
        XCTAssertTrue(SubscriptionProductTier.lifetime.isLifetime)
    }

    // MARK: - Paywall Pricing, Eligibility & Compliance Helpers

    func testPaywallLocalizedMonthlyEquivalentAndSavingsMath() {
        let usdStyle = Decimal.FormatStyle.Currency(code: "USD", locale: Locale(identifier: "en_US"))
        let monthlyEq = PaywallPresentationHelper.annualMonthlyEquivalent(
            annualPrice: Decimal(string: "59.99") ?? 59.99,
            formatStyle: usdStyle
        )
        XCTAssertEqual(monthlyEq, "$5.00")

        let eurStyle = Decimal.FormatStyle.Currency(code: "EUR", locale: Locale(identifier: "en_IE"))
        let eurMonthlyEq = PaywallPresentationHelper.annualMonthlyEquivalent(
            annualPrice: Decimal(string: "59.99") ?? 59.99,
            formatStyle: eurStyle
        )
        XCTAssertTrue(eurMonthlyEq.contains("5.00"))
        XCTAssertTrue(eurMonthlyEq.contains("€"))

        let savings = PaywallPresentationHelper.annualSavingsPercentage(
            annualPrice: Decimal(string: "59.99") ?? 59.99,
            monthlyPrice: Decimal(string: "8.99") ?? 8.99
        )
        XCTAssertEqual(savings, 44)

        XCTAssertNil(
            PaywallPresentationHelper.annualSavingsPercentage(
                annualPrice: Decimal(120),
                monthlyPrice: Decimal(10)
            )
        )
        XCTAssertNil(
            PaywallPresentationHelper.annualSavingsPercentage(
                annualPrice: Decimal(0),
                monthlyPrice: Decimal(10)
            )
        )
    }

    func testPaywallIntroEligibilityCopy_eligibleVsIneligible() {
        let eligibleAnnualBadges = PaywallPresentationHelper.badges(
            for: .annual,
            isEligibleForIntroOffer: true,
            savingsPercentage: 44,
            isCurrentPlan: false
        )
        XCTAssertTrue(eligibleAnnualBadges.contains { $0.title == "3-Day Free Trial" })
        XCTAssertTrue(eligibleAnnualBadges.contains { $0.title == "Save 44%" })

        let ineligibleAnnualBadges = PaywallPresentationHelper.badges(
            for: .annual,
            isEligibleForIntroOffer: false,
            savingsPercentage: 44,
            isCurrentPlan: false
        )
        XCTAssertFalse(ineligibleAnnualBadges.contains { $0.title == "3-Day Free Trial" })
        XCTAssertTrue(ineligibleAnnualBadges.contains { $0.title == "Save 44%" })

        XCTAssertEqual(
            PaywallPresentationHelper.ctaTitle(
                for: .annual,
                isEligibleForIntroOffer: true,
                entitlement: .inactive
            ),
            "Start 3-Day Free Trial"
        )
        XCTAssertEqual(
            PaywallPresentationHelper.ctaTitle(
                for: .annual,
                isEligibleForIntroOffer: false,
                entitlement: .inactive
            ),
            "Subscribe Now"
        )
        XCTAssertEqual(
            PaywallPresentationHelper.subtitle(
                for: .monthly,
                displayPrice: "$8.99",
                isEligibleForIntroOffer: true,
                isCurrentPlan: false
            ),
            "3 days free, then $8.99/month. Cancel anytime."
        )
        XCTAssertEqual(
            PaywallPresentationHelper.subtitle(
                for: .monthly,
                displayPrice: "$8.99",
                isEligibleForIntroOffer: false,
                isCurrentPlan: false
            ),
            "$8.99/month. Cancel anytime."
        )

        let eligibleDisclosure = PaywallPresentationHelper.billingDisclosure(
            for: .annual,
            displayPrice: "$59.99",
            isEligibleForIntroOffer: true,
            entitlement: .inactive
        )
        XCTAssertTrue(eligibleDisclosure.contains("3-day free trial"))

        let ineligibleDisclosure = PaywallPresentationHelper.billingDisclosure(
            for: .annual,
            displayPrice: "$59.99",
            isEligibleForIntroOffer: false,
            entitlement: .inactive
        )
        XCTAssertFalse(ineligibleDisclosure.lowercased().contains("trial"))
        XCTAssertTrue(ineligibleDisclosure.contains("$59.99/year"))
    }

    func testPaywallLifetimeDisclosureOwnedPlanAndLoadStates() {
        let lifetimeDisclosure = PaywallPresentationHelper.billingDisclosure(
            for: .lifetime,
            displayPrice: "$149.99",
            isEligibleForIntroOffer: false,
            entitlement: .inactive
        )
        XCTAssertEqual(
            lifetimeDisclosure,
            "One-time non-consumable purchase charged to your Apple ID. No recurring charges or auto-renewal."
        )

        let activeAnnual = SubscriptionEntitlementStatus.active(
            tier: .annual,
            expirationDate: Date().addingTimeInterval(86400 * 365),
            isInTrial: false,
            isAutoRenewOn: true
        )
        XCTAssertEqual(
            PaywallPresentationHelper.ctaTitle(
                for: .annual,
                isEligibleForIntroOffer: false,
                entitlement: activeAnnual
            ),
            "Current Plan"
        )
        XCTAssertTrue(
            PaywallPresentationHelper.isPurchaseDisabled(
                selectedTier: .annual,
                entitlement: activeAnnual,
                loadState: .loaded,
                hasSelectedProduct: true,
                isPurchasing: false,
                isRestoring: false
            )
        )
        XCTAssertFalse(
            PaywallPresentationHelper.isPurchaseDisabled(
                selectedTier: .lifetime,
                entitlement: activeAnnual,
                loadState: .loaded,
                hasSelectedProduct: true,
                isPurchasing: false,
                isRestoring: false
            )
        )

        let lifetimeEntitlement = SubscriptionEntitlementStatus.lifetime()
        XCTAssertEqual(
            PaywallPresentationHelper.ctaTitle(
                for: .annual,
                isEligibleForIntroOffer: false,
                entitlement: lifetimeEntitlement
            ),
            "Lifetime Access Active"
        )
        XCTAssertTrue(
            PaywallPresentationHelper.isPurchaseDisabled(
                selectedTier: .annual,
                entitlement: lifetimeEntitlement,
                loadState: .loaded,
                hasSelectedProduct: true,
                isPurchasing: false,
                isRestoring: false
            )
        )

        XCTAssertTrue(
            PaywallPresentationHelper.isPurchaseDisabled(
                selectedTier: .annual,
                entitlement: .inactive,
                loadState: .loading,
                hasSelectedProduct: false,
                isPurchasing: false,
                isRestoring: false
            )
        )
        XCTAssertTrue(
            PaywallPresentationHelper.isPurchaseDisabled(
                selectedTier: .annual,
                entitlement: .inactive,
                loadState: .failed("Offline"),
                hasSelectedProduct: false,
                isPurchasing: false,
                isRestoring: false
            )
        )
    }

    func testPaywallProductLoadFailureAndRetryWithMockService() async throws {
        let mockService = MockSubscriptionService()
        await mockService.setSimulatedLoadError(SubscriptionError.networkError("Offline"))

        do {
            _ = try await mockService.loadProducts()
            XCTFail("Expected loadProducts to fail when simulatedLoadError is set")
        } catch {
            // Expected
        }

        await mockService.setSimulatedLoadError(nil)
        let products = try await mockService.loadProducts()
        XCTAssertTrue(products.isEmpty)
    }

    // MARK: - Phase 4: MeProfile, Destinations & LegalSupport

    func testMeProfileGreetingHandlesEmptyAndWhitespaceNames() {
        XCTAssertEqual(MeProfilePresentationHelper.greetingText(displayName: nil), "Hi there")
        XCTAssertEqual(MeProfilePresentationHelper.greetingText(displayName: ""), "Hi there")
        XCTAssertEqual(MeProfilePresentationHelper.greetingText(displayName: "   \n\t "), "Hi there")
        XCTAssertEqual(MeProfilePresentationHelper.greetingText(displayName: "Satyam"), "Hi, Satyam")
        XCTAssertEqual(MeProfilePresentationHelper.greetingText(displayName: "  Satyam  "), "Hi, Satyam")
    }

    func testMeProfileFormattedDateProducesNonEmptyAbbreviatedString() {
        let referenceDate = Date(timeIntervalSince1970: 1_787_616_000)
        let formatted = MeProfilePresentationHelper.formattedDate(referenceDate)
        XCTAssertFalse(formatted.isEmpty)
        XCTAssertEqual(formatted, referenceDate.formatted(date: .abbreviated, time: .omitted))
    }

    func testLegalSupportBillingAndRefundURLsAndCopy() {
        XCTAssertEqual(
            LegalSupport.manageSubscriptionsURL.absoluteString,
            "https://apps.apple.com/account/subscriptions"
        )
        XCTAssertEqual(LegalSupport.refundHelpURL.absoluteString, "https://reportaproblem.apple.com")
        XCTAssertTrue(HelpLegalCopy.subscriptionOwnershipNotice.contains("Apple ID"))
        XCTAssertTrue(HelpLegalCopy.billingAndRefundSummary.contains("Apple"))
    }

    func testDestinationViewsRenderBodies() {
        let model = makeTestAppModel(subscriptionService: MockSubscriptionService())
        XCTAssertNotNil(EditProfileView(model: model).body)
        XCTAssertNotNil(DefaultSupportSettingsView(model: model).body)
        XCTAssertNotNil(AccountView(model: model).body)
        XCTAssertNotNil(DataPrivacyView(model: model).body)
        XCTAssertNotNil(HelpLegalView().body)
    }
}
