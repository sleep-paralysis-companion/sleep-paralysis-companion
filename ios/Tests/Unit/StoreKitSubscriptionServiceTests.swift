import Foundation
@testable import SleepParalysisCompanion
import StoreKit
import StoreKitTest
import XCTest

final class StoreKitSubscriptionServiceTests: XCTestCase {
    private let owner = UUID()
    private var sessionStorage: SKTestSession?
    private var serviceStorage: StoreKitSubscriptionService?

    @discardableResult
    private func buy(_ tier: SubscriptionProductTier, in session: SKTestSession) async throws -> Transaction {
        try await session.buyProduct(identifier: tier.productID, options: [.appAccountToken(owner)])
    }

    private func requireLiveStoreKitProducts() async throws {
        let service = try XCTUnwrap(serviceStorage)
        var products = await (try? service.loadProducts()) ?? []
        if products.isEmpty {
            for _ in 0 ..< 5 where products.isEmpty {
                try await Task.sleep(for: .milliseconds(100))
                products = await (try? service.loadProducts()) ?? []
            }
        }
        XCTAssertFalse(products.isEmpty, "The StoreKit test catalog did not load.")
    }

    private func requireSession() async throws -> SKTestSession {
        try await requireLiveStoreKitProducts()
        return try XCTUnwrap(sessionStorage)
    }

    private func requireService() async throws -> StoreKitSubscriptionService {
        try await requireLiveStoreKitProducts()
        return try XCTUnwrap(serviceStorage)
    }

    @MainActor
    func testInAppCheckoutUsesReviewedProductOnceAndRejectsInvalidatedSession() async throws {
        let storeKit = try await requireService()
        let products = try await storeKit.loadProducts()
        let annual = try XCTUnwrap(products.first { $0.id == SubscriptionProductTier.annual.productID })
        let reviewed = try XCTUnwrap(ReviewedSubscriptionProduct(tier: .annual, product: annual))
        let mock = MockSubscriptionService()
        await mock.setAvailableProducts(products)
        let analytics = SpyUsageAnalyticsRecorder()
        let model = makeTestAppModel(subscriptionService: mock, analytics: analytics)
        model.selectedTab = .me
        model.path = [.defaultSettings]

        model.presentPaywall(source: "me_profile")
        let staleSessionID = try XCTUnwrap(model.paywallSessionID)
        model.dismissPaywall()
        model.presentPaywall(source: "gate_curated_audio")
        let activeSessionID = try XCTUnwrap(model.paywallSessionID)

        await model.purchaseCheckout(tier: .annual, reviewedProduct: reviewed, sessionID: staleSessionID)
        var submissionCount = await mock.reviewedPurchaseSubmissionCount
        XCTAssertEqual(submissionCount, 0)
        XCTAssertEqual(analytics.events.filter { $0.event == .purchaseStarted }.count, 0)

        async let first: Void = model.purchaseCheckout(
            tier: .annual,
            reviewedProduct: reviewed,
            sessionID: activeSessionID
        )
        async let duplicate: Void = model.purchaseCheckout(
            tier: .annual,
            reviewedProduct: reviewed,
            sessionID: activeSessionID
        )
        _ = await (first, duplicate)

        submissionCount = await mock.reviewedPurchaseSubmissionCount
        let submittedProductID = await mock.lastReviewedPurchaseProductID
        XCTAssertEqual(submissionCount, 1)
        XCTAssertEqual(submittedProductID, annual.id)
        let started = analytics.events.filter { $0.event == .purchaseStarted }
        XCTAssertEqual(started.count, 1)
        XCTAssertEqual(started.first?.parameters["source"], "gate_curated_audio")
        XCTAssertEqual(started.first?.parameters["tier"], SubscriptionProductTier.annual.rawValue)
        XCTAssertEqual(model.selectedTab, .me)
        XCTAssertEqual(model.path, [.defaultSettings])
    }

    @MainActor
    func testInAppRestoreReturnsToOriginatingTabAndRoute() async {
        let mock = MockSubscriptionService()
        await mock.setEntitlement(.lifetime())
        let analytics = SpyUsageAnalyticsRecorder()
        let model = makeTestAppModel(subscriptionService: mock, analytics: analytics)
        model.selectedTab = .me
        model.path = [.defaultSettings]
        model.presentPaywall(source: "me_profile")

        await model.restorePurchases()

        XCTAssertFalse(model.isPaywallPresented)
        XCTAssertEqual(model.selectedTab, .me)
        XCTAssertEqual(model.path, [.defaultSettings])
        XCTAssertTrue(analytics.events.contains { $0.event == .restoreTapped && $0.parameters["source"] == "paywall" })
    }

    @MainActor
    func testInAppCheckoutCannotRepurchaseCurrentOrLifetimeEntitlement() async throws {
        let storeKit = try await requireService()
        let products = try await storeKit.loadProducts()
        let mock = MockSubscriptionService()
        await mock.setAvailableProducts(products)
        let model = makeTestAppModel(subscriptionService: mock)
        let monthly = try XCTUnwrap(products.first { $0.id == SubscriptionProductTier.monthly.productID })
        let monthlyReview = try XCTUnwrap(ReviewedSubscriptionProduct(tier: .monthly, product: monthly))

        model.subscriptionEntitlement = .active(
            tier: .monthly,
            expirationDate: Date().addingTimeInterval(86400),
            isInTrial: false,
            isAutoRenewOn: true
        )
        model.presentPaywall(source: "me_profile")
        let sessionID = try XCTUnwrap(model.paywallSessionID)
        await model.purchaseCheckout(tier: .monthly, reviewedProduct: monthlyReview, sessionID: sessionID)
        var submissionCount = await mock.reviewedPurchaseSubmissionCount
        XCTAssertEqual(submissionCount, 0)

        model.dismissPaywall()
        model.subscriptionEntitlement = .lifetime()
        model.presentPaywall(source: "me_profile")
        let lifetimeSessionID = try XCTUnwrap(model.paywallSessionID)
        let lifetime = try XCTUnwrap(products.first { $0.id == SubscriptionProductTier.lifetime.productID })
        let lifetimeReview = try XCTUnwrap(ReviewedSubscriptionProduct(tier: .lifetime, product: lifetime))
        await model.purchaseCheckout(tier: .lifetime, reviewedProduct: lifetimeReview, sessionID: lifetimeSessionID)
        submissionCount = await mock.reviewedPurchaseSubmissionCount
        XCTAssertEqual(submissionCount, 0)
    }

    @MainActor
    func testOnboardingConfirmationWithLifetimeOwnershipChangeDoesNotSubmitOrTrackStart() async throws {
        let storeKit = try await requireService()
        let products = try await storeKit.loadProducts()
        let annual = try XCTUnwrap(products.first { $0.id == SubscriptionProductTier.annual.productID })
        let terms = try XCTUnwrap(OnboardingPurchaseTerms(
            tier: .annual,
            product: annual,
            isIntroEligible: true,
            entitlement: .inactive
        ))
        XCTAssertEqual(terms.customerContext, .newEligibleSubscription)
        let reviewedProduct = try XCTUnwrap(ReviewedSubscriptionProduct(tier: terms.tier, product: annual))
        let mock = MockSubscriptionService()
        await mock.setAvailableProducts(products)
        let analytics = SpyUsageAnalyticsRecorder()
        let model = makeTestAppModel(subscriptionService: mock, analytics: analytics)
        model.setLaunchDestinationForTesting(.chooseYourPlan)

        // Lifetime ownership arrives after checkout rendered its annual terms but before submission.
        let confirmation = OnboardingConfirmationRunner<OnboardingPurchaseTerms>()
        let confirmationResult = await confirmation.confirm(
            displayedTerms: terms,
            canSubmit: { !model.subscriptionEntitlement.isActive },
            refresh: {
                model.subscriptionEntitlement = .lifetime()
                return OnboardingPurchaseTerms(
                    tier: .annual,
                    product: annual,
                    isIntroEligible: true,
                    entitlement: model.subscriptionEntitlement
                )
            },
            termsChanged: {},
            submit: {
                await model.purchaseOnboarding(tier: terms.tier, reviewedProduct: reviewedProduct)
            }
        )
        XCTAssertEqual(confirmationResult, .termsChanged)

        // Also exercise the model boundary in case an invalidated caller submits the stale review.
        await model.purchaseOnboarding(tier: terms.tier, reviewedProduct: reviewedProduct)

        let submissions = await mock.reviewedPurchaseSubmissionCount
        XCTAssertEqual(submissions, 0)
        XCTAssertEqual(analytics.events.filter { $0.event == .purchaseStarted }.count, 0)
        XCTAssertTrue(model.subscriptionEntitlement.hasLifetimeAccess)
    }

    override func setUp() async throws {
        try await super.setUp()
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "Products", withExtension: "storekit"))
        let testSession = try SKTestSession(contentsOf: fixture)
        testSession.resetToDefaultState()
        testSession.clearTransactions()
        testSession.disableDialogs = true
        sessionStorage = testSession

        serviceStorage = StoreKitSubscriptionService(userID: owner, autoStartListener: false)
    }

    override func tearDown() async throws {
        await serviceStorage?.stopTransactionListener()
        serviceStorage = nil
        sessionStorage?.clearTransactions()
        sessionStorage = nil
        try await super.tearDown()
    }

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
        let eligibleMonthlyTerms = try XCTUnwrap(OnboardingPurchaseTerms(
            tier: .monthly,
            product: monthlyProduct,
            isIntroEligible: true
        ))
        XCTAssertTrue(eligibleMonthlyTerms.includesTrial)
        XCTAssertEqual(eligibleMonthlyTerms.dueToday, Decimal.zero.formatted(monthlyProduct.priceFormatStyle))
        XCTAssertNil(OnboardingPurchaseTerms(tier: .annual, product: monthlyProduct, isIntroEligible: true))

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
        let eligibleAnnualTerms = try XCTUnwrap(OnboardingPurchaseTerms(
            tier: .annual,
            product: annualProduct,
            isIntroEligible: true
        ))
        XCTAssertTrue(eligibleAnnualTerms.includesTrial)
        XCTAssertEqual(eligibleAnnualTerms.dueToday, Decimal.zero.formatted(annualProduct.priceFormatStyle))
        XCTAssertNil(OnboardingPurchaseTerms(tier: .monthly, product: annualProduct, isIntroEligible: true))

        let ownedAnnual = SubscriptionEntitlementStatus.active(
            tier: .annual,
            expirationDate: Date(timeIntervalSince1970: 1_800_000_000),
            isInTrial: false,
            isAutoRenewOn: true
        )
        let ownedAnnualTerms = try XCTUnwrap(OnboardingPurchaseTerms(
            tier: .annual,
            product: annualProduct,
            isIntroEligible: true,
            entitlement: ownedAnnual
        ))
        XCTAssertNil(ownedAnnualTerms.dueToday)
        XCTAssertTrue(ownedAnnualTerms.ownershipDisclosure?.contains("Next renewal date") == true)
        XCTAssertFalse(ownedAnnualTerms.ownershipDisclosure?.contains(annualProduct.displayPrice) == true)

        let ownedMonthly = SubscriptionEntitlementStatus.active(
            tier: .monthly,
            expirationDate: Date(timeIntervalSince1970: 1_800_000_000),
            isInTrial: false,
            isAutoRenewOn: true
        )
        let ownedMonthlyTerms = try XCTUnwrap(OnboardingPurchaseTerms(
            tier: .monthly,
            product: monthlyProduct,
            isIntroEligible: true,
            entitlement: ownedMonthly
        ))
        XCTAssertNil(ownedMonthlyTerms.dueToday)
        XCTAssertEqual(ownedMonthlyTerms.reviewTitle, "Your current plan")
        let annualToMonthly = try XCTUnwrap(OnboardingPurchaseTerms(
            tier: .monthly,
            product: monthlyProduct,
            isIntroEligible: true,
            entitlement: ownedAnnual
        ))
        XCTAssertTrue(annualToMonthly.planChangeDisclosure?.contains("Current plan: Annual Premium") == true)
        XCTAssertTrue(annualToMonthly.planChangeDisclosure?.contains("Selected plan: Monthly Premium ·") == true)
        XCTAssertTrue(annualToMonthly.planChangeDisclosure?.contains(monthlyProduct.displayPrice) == true)

        let nonRenewingTerms = try XCTUnwrap(OnboardingPurchaseTerms(
            tier: .monthly,
            product: monthlyProduct,
            isIntroEligible: false,
            entitlement: .active(
                tier: .monthly,
                expirationDate: Date(timeIntervalSince1970: 1_800_000_000),
                isInTrial: false,
                isAutoRenewOn: false
            )
        ))
        XCTAssertTrue(nonRenewingTerms.ownershipDisclosure?.contains("Auto-renewal is off") == true)
        XCTAssertTrue(nonRenewingTerms.ownershipDisclosure?.contains("Access expires") == true)
        XCTAssertEqual(nonRenewingTerms.ownershipDisclosure?.components(separatedBy: "Auto-renewal is off").count, 2)

        let unknownRenewalTerms = try XCTUnwrap(OnboardingPurchaseTerms(
            tier: .monthly,
            product: monthlyProduct,
            isIntroEligible: false,
            entitlement: .active(
                tier: .monthly,
                expirationDate: Date(timeIntervalSince1970: 1_800_000_000),
                isInTrial: false,
                isAutoRenewOn: false,
                isAutoRenewStatusKnown: false
            )
        ))
        XCTAssertTrue(unknownRenewalTerms.ownershipDisclosure?.contains("Renewal status is unavailable") == true)
        XCTAssertFalse(unknownRenewalTerms.ownershipDisclosure?.contains("Auto-renewal is off") == true)
        XCTAssertFalse(unknownRenewalTerms.ownershipDisclosure?.contains("Next renewal date") == true)
        let unknownRenewalFallbackTrueStatus = SubscriptionEntitlementStatus.active(
            tier: .monthly,
            expirationDate: Date(timeIntervalSince1970: 1_800_000_000),
            isInTrial: false,
            isAutoRenewOn: true,
            isAutoRenewStatusKnown: false
        )
        let unknownRenewalFallbackTrue = try XCTUnwrap(OnboardingPurchaseTerms(
            tier: .monthly,
            product: monthlyProduct,
            isIntroEligible: false,
            entitlement: unknownRenewalFallbackTrueStatus
        ))
        XCTAssertTrue(unknownRenewalFallbackTrue.ownershipDisclosure?.contains("Access through") == true)
        XCTAssertFalse(unknownRenewalFallbackTrue.ownershipDisclosure?.contains("Next renewal date") == true)
        XCTAssertFalse(unknownRenewalFallbackTrue.ownershipDisclosure?.contains("renews automatically") == true)
        XCTAssertEqual(
            unknownRenewalFallbackTrue.ownershipDisclosure,
            SubscriptionBillingPresentation.disclosure(for: unknownRenewalFallbackTrueStatus)
        )
        let noExpiryUnknown = SubscriptionEntitlementStatus.active(
            tier: .monthly,
            expirationDate: nil,
            isInTrial: false,
            isAutoRenewOn: true,
            isAutoRenewStatusKnown: false
        )
        let noExpiryTerms = try XCTUnwrap(OnboardingPurchaseTerms(
            tier: .monthly,
            product: monthlyProduct,
            isIntroEligible: false,
            entitlement: noExpiryUnknown
        ))
        XCTAssertEqual(noExpiryTerms.ownershipDisclosure, "Renewal status and access end date are unavailable.")

        let verifiedTrialStatus = SubscriptionEntitlementStatus.active(
            tier: .annual,
            expirationDate: Date(timeIntervalSince1970: 1_800_000_000),
            isInTrial: true,
            isAutoRenewOn: true
        )
        let activeTrialTerms = try XCTUnwrap(OnboardingPurchaseTerms(
            tier: .annual,
            product: annualProduct,
            isIntroEligible: true,
            entitlement: verifiedTrialStatus
        ))
        XCTAssertFalse(activeTrialTerms.includesTrial)
        XCTAssertNil(activeTrialTerms.dueToday)
        XCTAssertTrue(activeTrialTerms.ownershipDisclosure?.contains("Free trial active until") == true)
        XCTAssertTrue(SubscriptionBillingPresentation.disclosure(for: verifiedTrialStatus)
            .contains("Renews automatically"))
        let trialCancelled = SubscriptionEntitlementStatus.active(
            tier: .annual,
            expirationDate: Date(timeIntervalSince1970: 1_800_000_000),
            isInTrial: true,
            isAutoRenewOn: false
        )
        let cancelledTrialDisclosure = SubscriptionBillingPresentation.disclosure(for: trialCancelled)
        XCTAssertTrue(cancelledTrialDisclosure.contains("Free trial active until"))
        XCTAssertTrue(cancelledTrialDisclosure.contains("Auto-renewal is off"))
        let trialUnknown = SubscriptionEntitlementStatus.active(
            tier: .annual,
            expirationDate: Date(timeIntervalSince1970: 1_800_000_000),
            isInTrial: true,
            isAutoRenewOn: true,
            isAutoRenewStatusKnown: false
        )
        XCTAssertTrue(SubscriptionBillingPresentation.disclosure(for: trialUnknown)
            .contains("Renewal information is unavailable"))
        XCTAssertFalse(SubscriptionBillingPresentation.disclosure(for: trialUnknown).contains("Renews automatically"))

        // Verify lifetime tier
        let lifetimeProduct = try XCTUnwrap(
            products.first(where: { $0.id == SubscriptionProductTier.lifetime.productID })
        )
        XCTAssertEqual(lifetimeProduct.type, .nonConsumable)
        XCTAssertNil(lifetimeProduct.subscription)
        let lifetimeTerms = try XCTUnwrap(OnboardingPurchaseTerms(
            tier: .lifetime,
            product: lifetimeProduct,
            isIntroEligible: false
        ))
        XCTAssertEqual(lifetimeTerms.dueToday, lifetimeProduct.displayPrice)
        let ownedLifetimeTerms = try XCTUnwrap(OnboardingPurchaseTerms(
            tier: .lifetime,
            product: lifetimeProduct,
            isIntroEligible: false,
            entitlement: .lifetime(purchaseDate: Date(timeIntervalSince1970: 1_700_000_000))
        ))
        XCTAssertNil(ownedLifetimeTerms.dueToday)
        XCTAssertTrue(ownedLifetimeTerms.ownershipDisclosure?.contains("You already own Lifetime Access") == true)
        XCTAssertTrue(ownedLifetimeTerms.ownershipDisclosure?.contains("no recurring charge") == true)

        let resolvedGroupID = await service.subscriptionGroupID
        XCTAssertEqual(resolvedGroupID, annualSubscription.subscriptionGroupID)
    }

    @MainActor
    func testReviewedProductRejectsRepeatedAndMismatchedConfirmation() async throws {
        let service = try await requireService()
        let session = try XCTUnwrap(sessionStorage)
        let product = try await service.product(for: .lifetime)
        let reviewedProduct = try XCTUnwrap(ReviewedSubscriptionProduct(tier: .lifetime, product: product))
        let model = makeTestAppModel(subscriptionService: service)
        model.setLaunchDestinationForTesting(.chooseYourPlan)

        await model.purchaseOnboarding(tier: .monthly, reviewedProduct: reviewedProduct)
        XCTAssertTrue(session.allTransactions().isEmpty)

        async let first: Void = model.purchaseOnboarding(tier: .lifetime, reviewedProduct: reviewedProduct)
        async let repeated: Void = model.purchaseOnboarding(tier: .lifetime, reviewedProduct: reviewedProduct)
        _ = await (first, repeated)

        XCTAssertEqual(session.allTransactions().map(\.productIdentifier), [product.id])
        XCTAssertEqual(model.launchDestination, .home)
    }

    @MainActor
    func testReviewedProductCancellationAndRestoreOnboardingWithMock() async throws {
        let service = try await requireService()
        let product = try await service.product(for: .annual)
        let mock = MockSubscriptionService()
        try await mock.setAvailableProducts(service.loadProducts())
        await mock.setSimulatedOutcome(.userCancelled)
        let model = makeTestAppModel(subscriptionService: mock)
        model.setLaunchDestinationForTesting(.chooseYourPlan)

        let reviewedProduct = try XCTUnwrap(ReviewedSubscriptionProduct(tier: .annual, product: product))
        await model.purchaseOnboarding(tier: .annual, reviewedProduct: reviewedProduct)
        XCTAssertEqual(model.launchDestination, .chooseYourPlan)
        XCTAssertNil(model.purchaseErrorMessage)
        XCTAssertNil(model.purchasePendingMessage)
        XCTAssertFalse(model.isPurchasing)

        await mock.setEntitlement(.lifetime())
        await model.restorePurchases()
        XCTAssertEqual(model.launchDestination, .home)
        XCTAssertTrue(model.subscriptionEntitlement.isActive)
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
        let service = try XCTUnwrap(serviceStorage)
        let annual = try await service.product(for: .annual)
        let subscription = try XCTUnwrap(annual.subscription)
        let transaction = try await buy(.annual, in: session)
        try session.disableAutoRenewForTransaction(identifier: UInt(transaction.id))
        try await AppStore.sync()

        // StoreKitTest can acknowledge the mutation before StoreKit publishes the new signed status.
        var observedCancellation = false
        for _ in 0 ..< 40 {
            let statuses = try await subscription.status
            observedCancellation = statuses.contains { status in
                guard case let .verified(info) = status.renewalInfo else { return false }
                return info.originalTransactionID == transaction.originalID && !info.willAutoRenew
            }
            if observedCancellation {
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertTrue(observedCancellation, "StoreKitTest must publish disabled auto-renewal for this purchase")

        // Fresh service with empty availableProducts before refreshEntitlements()
        let freshService = StoreKitSubscriptionService(userID: owner, autoStartListener: false)
        let refreshedStatus = await freshService.refreshEntitlements()

        XCTAssertTrue(refreshedStatus.isActive)
        XCTAssertEqual(refreshedStatus.activeTier, .annual)
        XCTAssertFalse(refreshedStatus.isAutoRenewOn, "Disabled auto-renewal must be reflected on cold refresh")
        XCTAssertTrue(refreshedStatus.isAutoRenewStatusKnown)
        XCTAssertFalse(refreshedStatus.isRevoked)

        let groupID = await freshService.subscriptionGroupID
        XCTAssertNotNil(groupID)
        XCTAssertFalse(groupID?.isEmpty ?? true)
    }

    func testRefreshEntitlements_ignoresExpiredTierStatusWhenHigherTierIsActive() async throws {
        let session = try await requireSession()
        try await buy(.monthly, in: session)
        try session.expireSubscription(productIdentifier: SubscriptionProductTier.monthly.productID)
        try await buy(.annual, in: session)

        try await AppStore.sync()

        // StoreKitTest can acknowledge purchases before StoreKit publishes the new
        // signed statuses on hosted runners; poll until the annual tier is visible.
        let freshService = StoreKitSubscriptionService(userID: owner, autoStartListener: false)
        var refreshedStatus = await freshService.refreshEntitlements()
        for _ in 0 ..< 80 where refreshedStatus.activeTier != .annual {
            try await Task.sleep(for: .milliseconds(150))
            refreshedStatus = await freshService.refreshEntitlements()
        }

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
        try await buy(.annual, in: session)

        // Fresh service instance before restoration
        let newService = StoreKitSubscriptionService(userID: owner, autoStartListener: false)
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
