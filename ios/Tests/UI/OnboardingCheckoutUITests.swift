import StoreKit
import StoreKitTest
import XCTest

final class OnboardingCheckoutUITests: XCTestCase, SPCUITestHelper {
    private let monthlyID = "app.sleepcompanion.spc.premium.monthly"

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testEligibleReviewsPlanChangeAndLifetimeSkip() throws {
        let session = try storeKitSession()
        defer { session.clearTransactions() }
        let app = launchPlan()
        capture("unified-paywall-17-onboarding-regression", app: app)

        openTrial(in: app)
        capture("onboarding-checkout-trial", app: app)
        tap("onboarding.trial.continue", in: app)
        assertReview("Annual Premium", due: "$0.00", recurring: "$59.99 every year", in: app)
        XCTAssertEqual(app.buttons["onboarding.review.confirm"].label, "Start 3-Day Free Trial")
        capture("onboarding-checkout-review-annual", app: app)
        capture("correction-12-free-annual-trial-review", app: app)

        tap("onboarding.checkout.back", in: app)
        XCTAssertTrue(app.staticTexts["onboarding.trial.title"].waitForExistence(timeout: 5))
        tap("onboarding.checkout.back", in: app)
        XCTAssertEqual(app.buttons["paywall.tier.annual"].value as? String, "Selected")
        tap("paywall.tier.monthly", in: app)
        openTrial(in: app)
        tap("onboarding.trial.continue", in: app)
        assertReview("Monthly Premium", due: "$0.00", recurring: "$8.99 every month", in: app)
        capture("onboarding-checkout-review-monthly", app: app)

        tap("onboarding.checkout.back", in: app)
        tap("onboarding.checkout.back", in: app)
        XCTAssertEqual(app.buttons["paywall.tier.monthly"].value as? String, "Selected")
        tap("paywall.tier.lifetime", in: app)
        XCTAssertEqual(app.buttons["onboarding.plan.continue"].label, "Review payment")
        tap("onboarding.plan.continue", in: app)
        assertReview("Lifetime Access", due: "$149.99", in: app)
        XCTAssertEqual(app.buttons["onboarding.review.confirm"].label, "Unlock Lifetime Access")
        capture("onboarding-checkout-review-lifetime", app: app)
        capture("correction-13-free-lifetime-review", app: app)
        tap("onboarding.checkout.back", in: app)
        XCTAssertTrue(app.staticTexts["onboarding.plan.title"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["paywall.tier.lifetime"].value as? String, "Selected")
        tap("onboarding.plan.continue", in: app)
        tap("onboarding.checkout.skip", in: app)
        XCTAssertTrue(app.buttons["home.manualEpisode"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["home.editSchedule"].exists)
        XCTAssertTrue(session.allTransactions().isEmpty)
    }

    @MainActor
    func testIneligibleSubscriptionShowsFullPriceAndBuysSelectedProductOnce() async throws {
        let session = try storeKitSession()
        defer { session.clearTransactions() }
        try await consumeTrialWithExpiredSubscription(in: session)
        let recordedTransactions = session.allTransactions().count
        let app = launchPlan()

        tap("paywall.tier.monthly", in: app)
        XCTAssertEqual(app.buttons["onboarding.plan.continue"].label, "Review payment")
        tap("onboarding.plan.continue", in: app)
        assertReview("Monthly Premium", due: "$8.99", recurring: "$8.99 every month", in: app)
        XCTAssertEqual(app.buttons["onboarding.review.confirm"].label, "Subscribe Now")
        XCTAssertEqual(session.allTransactions().count, recordedTransactions)
        tap("onboarding.review.confirm", in: app)
        XCTAssertTrue(app.buttons["home.manualEpisode"].waitForExistence(timeout: 12))
        let transactions = session.allTransactions()
        XCTAssertEqual(transactions.count, recordedTransactions + 1)
        XCTAssertTrue(transactions.allSatisfy { $0.productIdentifier == monthlyID })
    }

    @MainActor
    func testReviewRequiresAnotherConfirmationWhenEligibilityChanges() async throws {
        let session = try storeKitSession()
        defer { session.clearTransactions() }
        let app = launchPlan()
        openTrial(in: app)
        tap("onboarding.trial.continue", in: app)
        assertReview("Annual Premium", due: "$0.00", recurring: "$59.99 every year", in: app)

        try await consumeTrialWithExpiredSubscription(in: session)
        let recordedTransactions = session.allTransactions().count
        tap("onboarding.review.confirm", in: app)
        let notice = app.staticTexts["Your billing context changed. Review the updated plan details before continuing."]
        XCTAssertTrue(notice.waitForExistence(timeout: 8), app.debugDescription)
        assertReview("Annual Premium", due: "$59.99", recurring: "$59.99 every year", in: app)
        XCTAssertEqual(app.buttons["onboarding.review.confirm"].label, "Subscribe Now")
        XCTAssertEqual(session.allTransactions().count, recordedTransactions)
    }

    @MainActor
    func testReviewLoadFailureKeepsNavigationAndRetry() async throws {
        let session = try storeKitSession()
        defer { session.resetToDefaultState() }
        let app = launchPlan()
        openTrial(in: app)
        tap("onboarding.trial.continue", in: app)
        try await session.setSimulatedError(.generic(.unknown), forAPI: .loadProducts)

        tap("onboarding.review.confirm", in: app)
        XCTAssertTrue(app.buttons["paywall.retryLoad"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["onboarding.review.confirm"].exists)
        XCTAssertTrue(app.buttons["onboarding.checkout.back"].isHittable)
        XCTAssertTrue(app.buttons["onboarding.checkout.skip"].isHittable)
        XCTAssertTrue(session.allTransactions().isEmpty)

        try await session.setSimulatedError(nil, forAPI: .loadProducts)
        tap("paywall.retryLoad", in: app)
        assertReview("Annual Premium", due: "$0.00", recurring: "$59.99 every year", in: app)
        XCTAssertTrue(session.allTransactions().isEmpty)
    }

    @MainActor
    func testReviewKeepsPendingAndFailureFeedback() async throws {
        let session = try storeKitSession()
        defer {
            session.resetToDefaultState()
            session.clearTransactions()
        }
        let app = launchPlan()
        openTrial(in: app)
        tap("onboarding.trial.continue", in: app)
        try await session.setSimulatedError(.generic(.unknown), forAPI: .purchase)
        tap("onboarding.review.confirm", in: app)
        let error = app.staticTexts["The purchase could not be completed. Please try again."]
        XCTAssertTrue(error.waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["onboarding.review.title"].exists)
        XCTAssertTrue(session.allTransactions().isEmpty)

        try await session.setSimulatedError(nil, forAPI: .purchase)
        session.askToBuyEnabled = true
        tap("onboarding.review.confirm", in: app)
        let message = "Your purchase is pending approval. Premium access will unlock automatically once approved."
        XCTAssertTrue(app.staticTexts[message].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["onboarding.review.title"].exists)
    }

    @MainActor
    func testAccessibilityReviewScrollOrder() throws {
        let session = try storeKitSession()
        defer { session.clearTransactions() }
        let app = launchPlan(arguments: [
            "-UIPreferredContentSizeCategoryName",
            "UICTContentSizeCategoryAccessibilityXXXL",
        ])
        openTrial(in: app)
        tap("onboarding.trial.continue", in: app)
        let back = app.buttons["onboarding.checkout.back"]
        XCTAssertTrue(back.waitForExistence(timeout: 8))
        XCTAssertEqual(back.label, "Back")
        capture("onboarding-checkout-review-xxxl-top", app: app)

        let plan = app.staticTexts["onboarding.review.plan"]
        let recurring = app.staticTexts["onboarding.review.recurring"]
        let due = app.descendants(matching: .any)["onboarding.review.due"]
        let confirm = app.buttons["onboarding.review.confirm"]
        XCTAssertEqual(plan.label, "Annual Premium")
        XCTAssertEqual(recurring.label, "After the trial: $59.99 every year")
        XCTAssertEqual(due.label, "Due today, $0.00")
        XCTAssertEqual(confirm.label, "Start 3-Day Free Trial")
        XCTAssertLessThan(plan.frame.minY, recurring.frame.minY)
        XCTAssertLessThan(recurring.frame.minY, due.frame.minY)
        XCTAssertLessThan(due.frame.minY, confirm.frame.minY)
        makeHittable(due, in: app)
        capture("onboarding-checkout-review-xxxl-amount", app: app)
        makeHittable(confirm, in: app)
        capture("onboarding-checkout-review-xxxl-action", app: app)
        XCTAssertTrue(session.allTransactions().isEmpty)
    }

    @MainActor
    private func consumeTrialWithExpiredSubscription(in session: SKTestSession) async throws {
        try await session.buyProduct(
            identifier: monthlyID,
            options: [.purchaseDate(Date(timeIntervalSinceNow: -60 * 86400), renewalBehavior: .cancelImmediately)]
        )
    }

    private func storeKitSession() throws -> SKTestSession {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "Products", withExtension: "storekit"))
        let session = try SKTestSession(contentsOf: url)
        session.resetToDefaultState()
        session.clearTransactions()
        session.disableDialogs = true
        return session
    }

    @MainActor
    private func launchPlan(arguments: [String] = []) -> XCUIApplication {
        let app = authenticatedApplication()
        app.launchArguments += arguments
        app.launch()
        reachOnboardingPlan(in: app)
        return app
    }

    @MainActor
    private func openTrial(in app: XCUIApplication) {
        let next = app.buttons["onboarding.plan.continue"]
        XCTAssertTrue(next.waitForExistence(timeout: 8))
        XCTAssertEqual(next.label, "See trial details")
        tap("onboarding.plan.continue", in: app)
        XCTAssertTrue(app.staticTexts["onboarding.trial.title"].waitForExistence(timeout: 5))
    }

    @MainActor
    private func assertReview(_ plan: String, due: String, recurring: String? = nil, in app: XCUIApplication) {
        XCTAssertTrue(app.staticTexts["onboarding.review.title"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["onboarding.review.plan"].label, plan)
        XCTAssertEqual(app.descendants(matching: .any)["onboarding.review.due"].label, "Due today, \(due)")
        let recurringText = app.staticTexts["onboarding.review.recurring"]
        if let recurring {
            XCTAssertTrue(recurringText.label.contains(recurring))
        } else {
            XCTAssertFalse(recurringText.exists)
        }
    }

    @MainActor
    private func tap(_ identifier: String, in app: XCUIApplication) {
        let button = app.buttons[identifier]
        XCTAssertTrue(button.waitForExistence(timeout: 8), app.debugDescription)
        if !button.isHittable {
            makeHittable(button, in: app)
        }
        button.tap()
    }
}
