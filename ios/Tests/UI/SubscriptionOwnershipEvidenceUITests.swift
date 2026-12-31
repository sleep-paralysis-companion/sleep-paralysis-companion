import XCTest

final class SubscriptionOwnershipEvidenceUITests: XCTestCase, SPCUITestHelper {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testFinalSubscriptionOwnershipEvidenceFixtures() {
        captureFixtureOwnership("paid-annual-renewing", name: "01-paid-annual-renewal-enabled", trial: false)
        captureFixtureOwnership("paid-monthly-renewing", name: "02-paid-monthly-renewal-enabled", trial: false)
        captureFixtureOwnership("paid-monthly-cancelled", name: "03-paid-renewal-disabled", trial: false)
        captureFixtureOwnership("paid-monthly-unknown", name: "04-paid-renewal-unknown", trial: false)
        captureFixtureOwnership("trial-enabled", name: "05-trial-renewal-enabled", trial: true)
        captureFixtureOwnership("trial-cancelled", name: "06-trial-renewal-disabled", trial: true)
        captureFixtureOwnership("trial-unknown", name: "07-trial-renewal-unknown", trial: true)
        captureFixtureMe("trial-cancelled", name: "08-me-profile-cancelled-trial", expected: "Auto-renewal is off")
        captureFixtureMe(
            "trial-unknown",
            name: "09-me-profile-unknown-renewal",
            expected: "Renewal information is unavailable"
        )
        captureAnnualInspectingMonthly()
        captureLifetimeFixture()
        captureFreeAnnualCheckout()
    }

    @MainActor
    private func captureFixtureOwnership(_ fixture: String, name: String, trial: Bool) {
        let app = authenticatedApplication(subscriptionFixture: fixture)
        app.launchEnvironment["SPC_UI_TEST_OPEN_ME"] = "1"
        app.launch()
        let viewPlans = app.buttons["View all plans"]
        XCTAssertTrue(viewPlans.waitForExistence(timeout: 12), app.debugDescription)
        viewPlans.tap()
        let continueButton = app.buttons["onboarding.plan.continue"]
        XCTAssertTrue(continueButton.waitForExistence(timeout: 8))
        continueButton.tap()
        XCTAssertTrue(app.staticTexts["Your current plan"].waitForExistence(timeout: 8), app.debugDescription)
        let ownership = app.staticTexts["onboarding.review.ownership"]
        XCTAssertTrue(ownership.exists, app.debugDescription)
        XCTAssertEqual(ownership.label.contains("Free trial active until"), trial, ownership.label)
        switch fixture {
        case "paid-annual-renewing", "paid-monthly-renewing":
            XCTAssertTrue(ownership.label.contains("Next renewal date"), ownership.label)
            XCTAssertFalse(ownership.label.contains("Free trial"), ownership.label)
        case "paid-monthly-unknown":
            XCTAssertTrue(ownership.label.contains("Access through"), ownership.label)
            XCTAssertTrue(ownership.label.contains("Renewal status is unavailable"), ownership.label)
            XCTAssertFalse(ownership.label.contains("Next renewal date"), ownership.label)
            XCTAssertFalse(ownership.label.contains("Auto-renewal is off"), ownership.label)
        case "paid-monthly-cancelled":
            XCTAssertTrue(ownership.label.contains("Access expires"), ownership.label)
            XCTAssertTrue(ownership.label.contains("Auto-renewal is off"), ownership.label)
        case "trial-enabled":
            XCTAssertTrue(ownership.label.contains("Renews automatically after the trial"), ownership.label)
        case "trial-cancelled":
            XCTAssertTrue(ownership.label.contains("Auto-renewal is off"), ownership.label)
        case "trial-unknown":
            XCTAssertTrue(ownership.label.contains("Renewal information is unavailable"), ownership.label)
            XCTAssertFalse(ownership.label.contains("Renews automatically"), ownership.label)
            XCTAssertFalse(ownership.label.contains("Auto-renewal is off"), ownership.label)
        default:
            XCTFail("Unexpected subscription fixture: \(fixture)")
        }
        capture(name, app: app)
        app.terminate()
    }

    @MainActor
    private func captureFixtureMe(_ fixture: String, name: String, expected: String) {
        let app = authenticatedApplication(subscriptionFixture: fixture)
        app.launchEnvironment["SPC_UI_TEST_OPEN_ME"] = "1"
        app.launch()
        let viewPlans = app.buttons["View all plans"]
        XCTAssertTrue(viewPlans.waitForExistence(timeout: 12), app.debugDescription)
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", expected)).firstMatch.exists)
        capture(name, app: app)
        app.terminate()
    }

    @MainActor
    private func captureAnnualInspectingMonthly() {
        let app = authenticatedApplication(subscriptionFixture: "paid-annual-renewing")
        app.launchEnvironment["SPC_UI_TEST_OPEN_ME"] = "1"
        app.launch()
        app.buttons["View all plans"].tap()
        app.buttons["paywall.tier.monthly"].tap()
        app.buttons["onboarding.plan.continue"].tap()
        XCTAssertTrue(app.staticTexts["Review plan change"].waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.staticTexts["onboarding.review.planChange"].label.contains("Current plan: Annual Premium"))
        XCTAssertTrue(app.staticTexts["onboarding.review.planChange"].label.contains("Selected plan: Monthly Premium"))
        XCTAssertFalse(app.staticTexts["onboarding.review.planChange"].label.contains("3-day free trial"))
        capture("10-annual-customer-inspecting-monthly", app: app)
        app.terminate()
    }

    @MainActor
    private func captureLifetimeFixture() {
        let app = authenticatedApplication(subscriptionFixture: "lifetime")
        app.launchEnvironment["SPC_UI_TEST_OPEN_ME"] = "1"
        app.launch()
        app.buttons["View all plans"].tap()
        XCTAssertEqual(app.buttons["paywall.tier.lifetime"].value as? String, "Selected")
        capture("11-lifetime-owner", app: app)
        app.terminate()
    }

    @MainActor
    private func captureFreeAnnualCheckout() {
        let app = authenticatedApplication(subscriptionFixture: "free")
        app.launchEnvironment["SPC_UI_TEST_OPEN_ME"] = "1"
        app.launch()
        app.buttons["Upgrade to Premium"].tap()
        XCTAssertEqual(app.buttons["paywall.tier.annual"].value as? String, "Selected")
        app.buttons["onboarding.plan.continue"].tap()
        XCTAssertTrue(app.staticTexts["How your trial works"].waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.buttons["onboarding.trial.continue"].exists)
        capture("12-free-annual-checkout-regression", app: app)
        app.terminate()
    }
}
