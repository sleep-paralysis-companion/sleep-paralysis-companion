@testable import SleepParalysisCompanion
import StoreKit
import StoreKitTest
import XCTest

@MainActor
final class OnboardingConfirmationRunnerTests: XCTestCase {
    func testLifetimeDuringConfirmationRefreshProducesNoSubmissionOrPurchaseEvents() async throws {
        let config = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "Products", withExtension: "storekit"))
        let session = try SKTestSession(contentsOf: config)
        session.resetToDefaultState()
        session.clearTransactions()
        let products = try await Product.products(for: SubscriptionProductTier.allProductIDs)
        let annual = try XCTUnwrap(products.first { $0.id == SubscriptionProductTier.annual.productID })
        let reviewed = try XCTUnwrap(ReviewedSubscriptionProduct(tier: .annual, product: annual))
        let terms = try XCTUnwrap(OnboardingPurchaseTerms(tier: .annual, product: annual, isIntroEligible: true))
        let mock = MockSubscriptionService()
        let analytics = SpyUsageAnalyticsRecorder()
        let model = makeTestAppModel(subscriptionService: mock, analytics: analytics)
        model.presentPaywall(source: "me_profile")
        let sessionID = try XCTUnwrap(model.paywallSessionID)

        let runner = OnboardingConfirmationRunner<OnboardingPurchaseTerms>()
        let result = await runner.confirm(
            displayedTerms: terms,
            canSubmit: { model.paywallSessionID == sessionID && !model.subscriptionEntitlement.hasLifetimeAccess },
            refresh: {
                await mock.setEntitlement(.lifetime())
                await model.refreshSubscriptionStatus()
                return terms
            },
            termsChanged: { XCTFail("Invalidated confirmation shouldn't change the old review") },
            submit: {
                await model.purchaseCheckout(tier: .annual, reviewedProduct: reviewed, sessionID: sessionID)
            }
        )

        XCTAssertEqual(result, .invalidated)
        await model.purchaseCheckout(tier: .annual, reviewedProduct: reviewed, sessionID: sessionID)
        for tier in SubscriptionProductTier.allCases {
            await model.purchase(tier: tier)
        }
        let submissions = await mock.reviewedPurchaseSubmissionCount
        XCTAssertEqual(submissions, 0)
        XCTAssertFalse(analytics.events.contains { $0.event == .purchaseStarted || $0.event == .purchaseSucceeded })
        XCTAssertTrue(model.subscriptionEntitlement.hasLifetimeAccess)
        XCTAssertEqual(model.paywallSessionID, sessionID)
    }

    func testPremiumGrantedDuringRefreshInvalidatesWithoutPurchaseOrAnalytics() async {
        let runner = OnboardingConfirmationRunner<String>()
        let pause = AsyncConfirmationPause()
        var premiumActive = false
        var purchaseSubmissions = 0
        var purchaseStartedEvents = 0

        let attempt = Task {
            await runner.confirm(
                displayedTerms: "annual:trial",
                canSubmit: { !premiumActive },
                refresh: {
                    await pause.wait()
                    return "annual:trial"
                },
                termsChanged: {},
                submit: {
                    purchaseStartedEvents += 1
                    purchaseSubmissions += 1
                }
            )
        }
        await pause.waitUntilStarted()
        premiumActive = true
        pause.resume()

        let result = await attempt.value
        XCTAssertEqual(result, .invalidated)
        XCTAssertEqual(purchaseSubmissions, 0)
        XCTAssertEqual(purchaseStartedEvents, 0)
    }

    func testOnboardingEndingDuringRefreshInvalidatesWithoutPurchaseOrAnalytics() async {
        let runner = OnboardingConfirmationRunner<String>()
        let pause = AsyncConfirmationPause()
        var onboardingActive = true
        var purchaseSubmissions = 0
        var purchaseStartedEvents = 0

        let attempt = Task {
            await runner.confirm(
                displayedTerms: "annual:trial",
                canSubmit: { onboardingActive },
                refresh: {
                    await pause.wait()
                    return "annual:trial"
                },
                termsChanged: {},
                submit: {
                    purchaseStartedEvents += 1
                    purchaseSubmissions += 1
                }
            )
        }
        await pause.waitUntilStarted()
        onboardingActive = false
        pause.resume()

        let result = await attempt.value
        XCTAssertEqual(result, .invalidated)
        XCTAssertEqual(purchaseSubmissions, 0)
        XCTAssertEqual(purchaseStartedEvents, 0)
    }

    func testSelectionChangeDuringRefreshInvalidatesWithoutPurchaseOrAnalytics() async {
        let runner = OnboardingConfirmationRunner<String>()
        let pause = AsyncConfirmationPause()
        var selectedTierIsReviewedTier = true
        var purchaseSubmissions = 0
        var purchaseStartedEvents = 0

        let attempt = Task {
            await runner.confirm(
                displayedTerms: "annual:trial",
                canSubmit: { selectedTierIsReviewedTier },
                refresh: {
                    await pause.wait()
                    return "annual:trial"
                },
                termsChanged: {},
                submit: {
                    purchaseStartedEvents += 1
                    purchaseSubmissions += 1
                }
            )
        }
        await pause.waitUntilStarted()
        selectedTierIsReviewedTier = false
        pause.resume()

        let result = await attempt.value
        XCTAssertEqual(result, .invalidated)
        XCTAssertEqual(purchaseSubmissions, 0)
        XCTAssertEqual(purchaseStartedEvents, 0)
    }

    func testRepeatedConfirmationDuringRefreshSubmitsOnlyOnce() async {
        let runner = OnboardingConfirmationRunner<String>()
        let pause = AsyncConfirmationPause()
        var purchaseSubmissions = 0
        var purchaseStartedEvents = 0

        let attempt = Task {
            await runner.confirm(
                displayedTerms: "annual:trial",
                canSubmit: { true },
                refresh: {
                    await pause.wait()
                    return "annual:trial"
                },
                termsChanged: {},
                submit: {
                    purchaseStartedEvents += 1
                    purchaseSubmissions += 1
                }
            )
        }
        await pause.waitUntilStarted()

        let repeated = await runner.confirm(
            displayedTerms: "annual:trial",
            canSubmit: { true },
            refresh: { "annual:trial" },
            termsChanged: {},
            submit: {
                purchaseStartedEvents += 1
                purchaseSubmissions += 1
            }
        )
        pause.resume()

        XCTAssertEqual(repeated, .alreadyRunning)
        let result = await attempt.value
        XCTAssertEqual(result, .submitted)
        XCTAssertEqual(purchaseSubmissions, 1)
        XCTAssertEqual(purchaseStartedEvents, 1)
    }

    func testValidConfirmationSubmitsReviewedProductExactlyOnce() async {
        let runner = OnboardingConfirmationRunner<String>()
        var purchaseSubmissions = 0
        var submittedProductID: String?

        let result = await runner.confirm(
            displayedTerms: SubscriptionProductTier.annual.productID,
            canSubmit: { true },
            refresh: { SubscriptionProductTier.annual.productID },
            termsChanged: {},
            submit: {
                purchaseSubmissions += 1
                submittedProductID = SubscriptionProductTier.annual.productID
            }
        )

        XCTAssertEqual(result, .submitted)
        XCTAssertEqual(purchaseSubmissions, 1)
        XCTAssertEqual(submittedProductID, SubscriptionProductTier.annual.productID)
    }

    func testChangedEligibilityRequiresAnotherExplicitConfirmation() async {
        let runner = OnboardingConfirmationRunner<String>()
        var purchaseSubmissions = 0
        var changedTermsNotices = 0

        let first = await runner.confirm(
            displayedTerms: "annual:trial",
            canSubmit: { true },
            refresh: { "annual:regular" },
            termsChanged: { changedTermsNotices += 1 },
            submit: { purchaseSubmissions += 1 }
        )

        XCTAssertEqual(first, .termsChanged)
        XCTAssertEqual(changedTermsNotices, 1)
        XCTAssertEqual(purchaseSubmissions, 0)

        let second = await runner.confirm(
            displayedTerms: "annual:regular",
            canSubmit: { true },
            refresh: { "annual:regular" },
            termsChanged: { changedTermsNotices += 1 },
            submit: { purchaseSubmissions += 1 }
        )

        XCTAssertEqual(second, .submitted)
        XCTAssertEqual(purchaseSubmissions, 1)
    }

    func testOwnershipChangeInvalidatesReviewedBillingContextWithoutSubmission() async {
        let runner = OnboardingConfirmationRunner<String>()
        var activeEntitlementAppeared = false
        var purchaseSubmissions = 0
        var purchaseStartedEvents = 0
        var termsChangeCount = 0

        let result = await runner.confirm(
            displayedTerms: "new-lifetime-purchase:149.99",
            canSubmit: { !activeEntitlementAppeared },
            refresh: {
                activeEntitlementAppeared = true
                return "subscriber-considering-lifetime:149.99"
            },
            termsChanged: { termsChangeCount += 1 },
            submit: {
                purchaseStartedEvents += 1
                purchaseSubmissions += 1
            }
        )

        XCTAssertEqual(result, .termsChanged)
        XCTAssertEqual(termsChangeCount, 1)
        XCTAssertEqual(purchaseSubmissions, 0)
        XCTAssertEqual(purchaseStartedEvents, 0)
    }
}

@MainActor
private final class AsyncConfirmationPause {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var hasStarted = false

    func wait() async {
        hasStarted = true
        await withCheckedContinuation { continuation = $0 }
    }

    func waitUntilStarted() async {
        while !hasStarted {
            await Task.yield()
        }
    }

    func resume() {
        continuation?.resume()
        continuation = nil
    }
}
