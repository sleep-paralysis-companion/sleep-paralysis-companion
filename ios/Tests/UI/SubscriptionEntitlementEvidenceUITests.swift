import StoreKitTest
import XCTest

final class SubscriptionEntitlementEvidenceUITests: XCTestCase, SPCUITestHelper {
    private let ownerID = UUID()
    private let lifetimeID = "app.sleepcompanion.spc.premium.lifetime"

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testGraceAndBillingRetryEvidence() {
        let grace = launchMe(fixture: "billing-grace")
        XCTAssertTrue(grace.staticTexts["Grace Period"].exists)
        XCTAssertTrue(grace.buttons["me.manageSubscription"].exists)
        capture("01-recurring-billing-grace", app: grace)
        openOwnership(in: grace)
        let disclosure = grace.staticTexts["onboarding.review.ownership"]
        XCTAssertTrue(disclosure.label.contains("Apple is retrying payment"))
        XCTAssertTrue(disclosure.label.contains("Premium access continues through"))
        XCTAssertFalse(disclosure.label.contains("Next renewal date"))
        capture("02-grace-ownership-details", app: grace)
        grace.terminate()

        let retry = launchMe(fixture: "billing-retry")
        XCTAssertTrue(retry.staticTexts["Free Plan"].exists)
        XCTAssertFalse(retry.buttons["me.manageSubscription"].exists)
        capture("03-billing-retry-free", app: retry)
    }

    @MainActor
    func testLifetimeAndRecurringOwnershipEvidence() {
        let annual = launchMe(fixture: "lifetime-annual")
        assertDualOwnership(in: annual, wording: ["Annual subscription", "Next renewal date"])
        capture("04-lifetime-annual-me", app: annual)
        openOwnership(in: annual)
        XCTAssertTrue(annual.staticTexts["onboarding.review.separateSubscription"].label
            .contains("Annual subscription"))
        XCTAssertTrue(annual.buttons["onboarding.manageSubscription"].isHittable)
        XCTAssertFalse(annual.descendants(matching: .any)["onboarding.review.due"].exists)
        XCTAssertEqual(annual.buttons["onboarding.review.confirm"].label, "Done")
        capture("05-lifetime-annual-ownership", app: annual)
        annual.terminate()

        captureDual(
            "lifetime-monthly",
            name: "06-lifetime-monthly",
            wording: ["Monthly subscription", "Next renewal date"]
        )
        captureDual("lifetime-canceled", name: "07-lifetime-canceled-renewal", wording: ["Auto-renewal is off"])
        captureDual("lifetime-unknown", name: "08-lifetime-unknown-renewal", wording: ["Renewal status is unavailable"])

        let lifetime = launchMe(fixture: "lifetime")
        XCTAssertFalse(lifetime.staticTexts["me.separateSubscription"].exists)
        XCTAssertFalse(lifetime.buttons["me.manageSubscription"].exists)
        openOwnership(in: lifetime)
        XCTAssertTrue(lifetime.staticTexts["onboarding.review.ownership"].label.contains("Lifetime purchase"))
        XCTAssertFalse(lifetime.staticTexts["onboarding.review.separateSubscription"].exists)
        XCTAssertFalse(lifetime.buttons["onboarding.manageSubscription"].exists)
        capture("09-lifetime-only", app: lifetime)
    }

    @MainActor
    func testLifetimeActivationDuringTrialEvidence() async throws {
        let session = try storeKitSession()
        defer { session.clearTransactions() }
        let app = launchMe()
        openFreeCheckout(in: app)
        app.buttons["onboarding.plan.continue"].tap()
        XCTAssertTrue(app.staticTexts["paywall.trial.title"].waitForExistence(timeout: 8))
        capture("10-trial-before-lifetime", app: app)
        try await session.buyProduct(identifier: lifetimeID, options: [.appAccountToken(ownerID)])
        assertOwnershipDestination(in: app)
        XCTAssertEqual(session.allTransactions().map(\.productIdentifier), [lifetimeID])
        capture("11-lifetime-after-trial", app: app)
    }

    @MainActor
    func testLifetimeActivationOnPlanSelection() async throws {
        let session = try storeKitSession()
        defer { session.clearTransactions() }
        let app = launchMe()
        openFreeCheckout(in: app)
        app.buttons["paywall.tier.monthly"].tap()
        XCTAssertEqual(app.buttons["paywall.tier.monthly"].value as? String, "Selected")
        try await session.buyProduct(identifier: lifetimeID, options: [.appAccountToken(ownerID)])
        assertOwnershipDestination(in: app)
    }

    @MainActor
    func testLifetimeActivationOnPaymentReview() async throws {
        let session = try storeKitSession()
        defer { session.clearTransactions() }
        let app = launchMe()
        openFreeCheckout(in: app)
        app.buttons["onboarding.plan.continue"].tap()
        let continueToPayment = app.buttons["onboarding.trial.continue"]
        XCTAssertTrue(continueToPayment.waitForExistence(timeout: 8))
        continueToPayment.tap()
        XCTAssertTrue(app.buttons["onboarding.review.confirm"].waitForExistence(timeout: 8))
        try await session.buyProduct(identifier: lifetimeID, options: [.appAccountToken(ownerID)])
        assertOwnershipDestination(in: app)
    }

    @MainActor
    func testDelayedLifetimeApprovalClearsReviewedPurchase() throws {
        let session = try storeKitSession()
        defer {
            session.resetToDefaultState()
            session.clearTransactions()
        }
        let app = launchMe()
        openFreeCheckout(in: app)
        session.askToBuyEnabled = true
        openLifetimePayment(in: app).tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "Your purchase is pending"))
            .firstMatch.waitForExistence(timeout: 10))
        let transaction = try XCTUnwrap(session.allTransactions().first { $0.productIdentifier == lifetimeID })
        try session.approveAskToBuyTransaction(identifier: transaction.identifier)
        assertOwnershipDestination(in: app)
        XCTAssertEqual(session.allTransactions().map(\.productIdentifier), [lifetimeID])
    }

    @MainActor
    func testAccessibilityXXXL() {
        let app = launchMe(fixture: "lifetime-annual", arguments: [
            "-UIPreferredContentSizeCategoryName",
            "UICTContentSizeCategoryAccessibilityXXXL",
        ])
        let heading = app.staticTexts["Lifetime Access"]
        XCTAssertTrue(heading.waitForExistence(timeout: 12), app.debugDescription)
        capture("12-accessibility-xxxl-dual", app: app)
        let subscription = app.staticTexts["me.separateSubscription"]
        XCTAssertTrue(waitForExistenceByScrolling(subscription, in: app))
        XCTAssertTrue(subscription.label.contains("Annual subscription"))
        revealSubscriptionEvidence(subscription, in: app)
        capture("12a-accessibility-xxxl-subscription", app: app)
        let manage = app.buttons["me.manageSubscription"]
        XCTAssertTrue(waitForExistenceByScrolling(manage, in: app))
        revealSubscriptionEvidence(manage, in: app)
        capture("12b-accessibility-xxxl-management", app: app)
    }

    @MainActor
    private func revealSubscriptionEvidence(_ element: XCUIElement, in app: XCUIApplication) {
        let page = app.scrollViews.containing(element.elementType, identifier: element.identifier).firstMatch
        let tab = app.buttons["Me"]
        XCTAssertTrue(page.exists && tab.isHittable, app.debugDescription)
        // A full swipe can move the entire control from behind the tabs to above the screen.
        // Drag in the gutter and stop before releasing so the page doesn't coast past it.
        for _ in 0 ..< 8 {
            let bounds = page.frame.intersection(app.frame)
            let top = bounds.minY + bounds.height * 0.1
            let bottom = min(bounds.maxY, tab.frame.minY) - 12
            let frame = element.frame
            if !frame.isEmpty, bounds.contains(frame), frame.minY >= top, frame.maxY <= bottom, element.isHittable {
                return
            }
            let limit = bounds.height * 0.35
            let distance = min(limit, max(-limit, frame.midY - (top + bottom) / 2))
            let start = page.coordinate(withNormalizedOffset: CGVector(dx: 0.04, dy: distance > 0 ? 0.7 : 0.3))
            start.press(
                forDuration: 0.1,
                thenDragTo: start.withOffset(CGVector(dx: 0, dy: -distance)),
                withVelocity: .slow,
                thenHoldForDuration: 0.2
            )
        }
        XCTFail("Could not bring \(element) fully into the visible Me viewport. \(app.debugDescription)")
    }

    @MainActor
    func testCompactDeviceDualOwnership() {
        let app = launchMe(fixture: "lifetime-annual")
        assertDualOwnership(in: app, wording: ["Annual subscription", "Next renewal date"])
        capture("13-compact-device-dual", app: app)
    }

    @MainActor
    func testFreeAnnualTrialAndLifetimePurchaseEvidence() throws {
        let session = try storeKitSession()
        defer { session.clearTransactions() }
        let app = launchMe()
        openFreeCheckout(in: app)
        app.buttons["onboarding.plan.continue"].tap()
        XCTAssertTrue(app.staticTexts["paywall.trial.title"].waitForExistence(timeout: 8))
        app.buttons["onboarding.trial.continue"].tap()
        let confirm = app.buttons["onboarding.review.confirm"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 8))
        XCTAssertEqual(confirm.label, "Start 3-Day Free Trial")
        capture("14-free-annual-trial-review", app: app)
        app.buttons["onboarding.checkout.back"].tap()
        app.buttons["onboarding.checkout.back"].tap()
        let lifetime = openLifetimePayment(in: app)
        XCTAssertTrue(session.allTransactions().isEmpty)
        capture("15-free-lifetime-purchase-review", app: app)
        lifetime.tap()
        XCTAssertTrue(app.buttons["View all plans"].waitForExistence(timeout: 12))
        XCTAssertEqual(session.allTransactions().map(\.productIdentifier), [lifetimeID])
        capture("15a-free-lifetime-purchase-complete", app: app)
    }

    @MainActor
    private func launchMe(fixture: String? = nil, arguments: [String] = []) -> XCUIApplication {
        let app = authenticatedApplication(userID: ownerID.uuidString, subscriptionFixture: fixture)
        app.launchEnvironment["SPC_UI_TEST_OPEN_ME"] = "1"
        app.launchArguments += arguments
        app.launch()
        return app
    }

    @MainActor
    private func assertDualOwnership(in app: XCUIApplication, wording: [String]) {
        let info = app.staticTexts["me.separateSubscription"]
        XCTAssertTrue(info.waitForExistence(timeout: 12), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Lifetime Access"].exists)
        XCTAssertTrue(app.buttons["me.manageSubscription"].isHittable)
        for text in wording {
            XCTAssertTrue(info.label.contains(text), info.label)
        }
    }

    @MainActor
    private func captureDual(_ fixture: String, name: String, wording: [String]) {
        let app = launchMe(fixture: fixture)
        assertDualOwnership(in: app, wording: wording)
        capture(name, app: app)
        app.terminate()
    }

    @MainActor
    private func openOwnership(in app: XCUIApplication) {
        let plans = app.buttons["View all plans"]
        XCTAssertTrue(plans.waitForExistence(timeout: 12), app.debugDescription)
        plans.tap()
        let details = app.buttons["onboarding.plan.continue"]
        XCTAssertTrue(details.waitForExistence(timeout: 8))
        details.tap()
        XCTAssertTrue(app.staticTexts["onboarding.review.ownership"].waitForExistence(timeout: 8))
    }

    @MainActor
    private func openFreeCheckout(in app: XCUIApplication) {
        let upgrade = app.buttons["me.upgrade"]
        XCTAssertTrue(upgrade.waitForExistence(timeout: 12), app.debugDescription)
        upgrade.tap()
        let next = app.buttons["onboarding.plan.continue"]
        XCTAssertTrue(next.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertEqual(next.label, "See trial details")
    }

    @MainActor
    private func openLifetimePayment(in app: XCUIApplication) -> XCUIElement {
        app.buttons["paywall.tier.lifetime"].tap()
        app.buttons["onboarding.plan.continue"].tap()
        let confirm = app.buttons["onboarding.review.confirm"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 8))
        XCTAssertEqual(confirm.label, "Unlock Lifetime Access")
        return confirm
    }

    @MainActor
    private func assertOwnershipDestination(in app: XCUIApplication) {
        XCTAssertTrue(app.staticTexts["paywall.lifetime.active"].waitForExistence(timeout: 12), app.debugDescription)
        XCTAssertEqual(app.buttons["paywall.tier.lifetime"].value as? String, "Selected")
        XCTAssertFalse(app.buttons["paywall.tier.annual"].isEnabled)
        XCTAssertFalse(app.buttons["paywall.tier.monthly"].isEnabled)
        XCTAssertFalse(app.buttons["onboarding.review.confirm"].exists)
        XCTAssertFalse(app.buttons["onboarding.trial.continue"].exists)
        XCTAssertEqual(app.buttons["onboarding.plan.continue"].label, "View access details")
    }

    private func storeKitSession() throws -> SKTestSession {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "Products", withExtension: "storekit"))
        let session = try SKTestSession(contentsOf: url)
        session.resetToDefaultState()
        session.clearTransactions()
        session.disableDialogs = true
        return session
    }
}
