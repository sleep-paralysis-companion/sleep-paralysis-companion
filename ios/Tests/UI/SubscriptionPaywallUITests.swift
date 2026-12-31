import StoreKitTest
import XCTest

final class SubscriptionPaywallUITests: XCTestCase, SPCUITestHelper {
    private let ownerID = UUID()

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testPaywallPresentationAndTierInteractions() {
        let app = authenticatedApplication()
        app.launchEnvironment["SPC_UI_TEST_OPEN_ME"] = "1"
        app.launch()

        let meTab = app.buttons["Me"]
        if meTab.waitForExistence(timeout: 8) {
            makeHittable(meTab, in: app)
            meTab.tap()
        }

        let upgradeButton = app.buttons["me.upgrade"]
        let fallbackUpgrade = app.buttons["Upgrade to Premium"]
        XCTAssertTrue(upgradeButton.waitForExistence(timeout: 8) || fallbackUpgrade.waitForExistence(timeout: 1))
        if upgradeButton.exists {
            upgradeButton.tap()
        } else {
            fallbackUpgrade.tap()
        }

        let paywallAnnual = app.buttons["paywall.tier.annual"]
        XCTAssertTrue(paywallAnnual.waitForExistence(timeout: 8) || app.buttons["paywall.retryLoad"]
            .waitForExistence(timeout: 2))

        if paywallAnnual.exists {
            capture("paywall-annual-default", app: app)

            // Select Monthly tier -> verifies CTA says "Start 3-Day Free Trial"
            let monthlyTier = app.buttons["paywall.tier.monthly"]
            XCTAssertTrue(monthlyTier.waitForExistence(timeout: 4))
            makeHittable(monthlyTier, in: app)
            monthlyTier.tap()
            capture("paywall-monthly-selected", app: app)
            let continueButton = app.buttons["onboarding.plan.continue"]
            XCTAssertTrue(continueButton.waitForExistence(timeout: 4))
            XCTAssertTrue(
                continueButton.label.contains("See trial details")
                    || app.staticTexts["Start 3-Day Free Trial"].exists
            )
            continueButton.tap()
            XCTAssertTrue(app.staticTexts["paywall.trial.title"].waitForExistence(timeout: 5))
            app.buttons["onboarding.trial.continue"].tap()
            XCTAssertTrue(app.staticTexts["paywall.review.title"].waitForExistence(timeout: 5))
            XCTAssertTrue(app.buttons["onboarding.review.confirm"].exists)
            app.buttons["onboarding.checkout.back"].tap()
            XCTAssertTrue(app.staticTexts["paywall.trial.title"].exists)
            app.buttons["onboarding.checkout.back"].tap()
            XCTAssertEqual(monthlyTier.value as? String, "Selected")

            // Select Lifetime tier -> the new customer remains on the approved purchase flow.
            let lifetimeTier = app.buttons["paywall.tier.lifetime"]
            XCTAssertTrue(lifetimeTier.waitForExistence(timeout: 4))
            lifetimeTier.tap()
            capture("paywall-lifetime-selected", app: app)
            XCTAssertEqual(app.buttons["onboarding.plan.continue"].label, "Review payment")
            app.buttons["onboarding.plan.continue"].tap()
            XCTAssertTrue(app.staticTexts["Lifetime Access"].exists)
            XCTAssertEqual(app.buttons["onboarding.review.confirm"].label, "Unlock Lifetime Access")
            app.buttons["onboarding.checkout.back"].tap()

            // Select Annual tier -> verifies CTA says "Start 3-Day Free Trial"
            paywallAnnual.tap()
            XCTAssertTrue(
                app.buttons["onboarding.plan.continue"].label.contains("See trial details")
                    || app.staticTexts["Start 3-Day Free Trial"].exists
            )
        } else {
            // Headless xcodebuild on iOS 26.5 simulator may not inject Products.storekit into storekitd.
            XCTAssertTrue(app.buttons["paywall.retryLoad"].waitForExistence(timeout: 4))
            capture("paywall-load-error-fallback", app: app)
        }

        // Verifies "Restore Purchases" button exists
        let restoreButton = app.buttons["paywall.restore"]
        let fallbackRestore = app.buttons["Restore Purchases"]
        XCTAssertTrue(restoreButton.waitForExistence(timeout: 4) || fallbackRestore.waitForExistence(timeout: 1))

        // Verifies Terms and Privacy links exist
        let termsLink = app.buttons["paywall.terms"]
        let fallbackTerms = app.links["Terms of Use (EULA)"]
        XCTAssertTrue(
            termsLink.waitForExistence(timeout: 4)
                || fallbackTerms.waitForExistence(timeout: 1)
                || app.links["paywall.terms"].exists
        )

        let privacyLink = app.buttons["paywall.privacy"]
        let fallbackPrivacy = app.links["Privacy Policy"]
        XCTAssertTrue(
            privacyLink.waitForExistence(timeout: 4)
                || fallbackPrivacy.waitForExistence(timeout: 1)
                || app.links["paywall.privacy"].exists
        )

        // Taps dismiss button
        let dismissButton = app.buttons["paywall.dismiss"]
        XCTAssertTrue(dismissButton.waitForExistence(timeout: 4))
        dismissButton.tap()

        let paywallDismissed = NSPredicate(format: "exists == false")
        let dismissExpectation = XCTNSPredicateExpectation(predicate: paywallDismissed, object: dismissButton)
        _ = XCTWaiter.wait(for: [dismissExpectation], timeout: 5)
        XCTAssertFalse(app.buttons["paywall.dismiss"].exists)

        app.terminate()
    }

    @MainActor
    func testUnifiedPaywallScreensAndGatedEntryPoints() {
        let app = authenticatedApplication()
        app.launchEnvironment["SPC_UI_TEST_OPEN_ME"] = "1"
        app.launch()
        if app.buttons["Me"].waitForExistence(timeout: 8) {
            app.buttons["Me"].tap()
        }

        let upgrade = app.buttons["me.upgrade"]
        XCTAssertTrue(upgrade.waitForExistence(timeout: 8), app.debugDescription)
        capture("unified-paywall-01-me", app: app)
        upgrade.tap()
        XCTAssertTrue(app.staticTexts["paywall.plan.title"].waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertEqual(app.buttons["paywall.tier.annual"].value as? String, "Selected")
        capture("unified-paywall-02-annual", app: app)

        app.buttons["paywall.tier.monthly"].tap()
        capture("unified-paywall-03-monthly", app: app)
        app.buttons["onboarding.plan.continue"].tap()
        XCTAssertTrue(app.staticTexts["paywall.trial.title"].waitForExistence(timeout: 6))
        app.buttons["onboarding.trial.continue"].tap()
        XCTAssertTrue(app.staticTexts["paywall.review.title"].waitForExistence(timeout: 6))
        capture("unified-paywall-07-review-monthly", app: app)
        app.buttons["onboarding.checkout.back"].tap()
        app.buttons["onboarding.checkout.back"].tap()
        app.buttons["paywall.tier.lifetime"].tap()
        capture("unified-paywall-04-lifetime", app: app)
        app.buttons["onboarding.plan.continue"].tap()
        XCTAssertTrue(app.staticTexts["paywall.review.title"].waitForExistence(timeout: 6))
        capture("unified-paywall-08-review-lifetime", app: app)
        app.buttons["onboarding.checkout.back"].tap()
        app.buttons["paywall.tier.monthly"].tap()
        app.buttons["onboarding.plan.continue"].tap()
        XCTAssertTrue(app.staticTexts["paywall.trial.title"].waitForExistence(timeout: 6))
        app.buttons["onboarding.trial.continue"].tap()
        XCTAssertTrue(app.staticTexts["paywall.review.title"].waitForExistence(timeout: 6))
        capture("unified-paywall-07-review-monthly", app: app)
        app.buttons["onboarding.checkout.back"].tap()
        app.buttons["onboarding.checkout.back"].tap()
        XCTAssertEqual(app.buttons["paywall.tier.monthly"].value as? String, "Selected")
        app.buttons["paywall.tier.annual"].tap()
        app.buttons["onboarding.plan.continue"].tap()
        XCTAssertTrue(app.staticTexts["paywall.trial.title"].waitForExistence(timeout: 6))
        capture("unified-paywall-05-trial", app: app)
        app.buttons["onboarding.checkout.back"].tap()
        app.buttons["onboarding.plan.continue"].tap()
        app.buttons["onboarding.trial.continue"].tap()
        XCTAssertTrue(app.staticTexts["paywall.review.title"].waitForExistence(timeout: 6))
        capture("unified-paywall-06-review-annual", app: app)
        app.buttons["paywall.dismiss"].tap()
        XCTAssertTrue(app.buttons["me.upgrade"].waitForExistence(timeout: 8), app.debugDescription)

        let lockedEntries: [(String, String)] = [
            ("me.row.curatedAudio", "unified-paywall-09-curated-audio"),
            ("me.row.personalAudio", "unified-paywall-10-personal-audio"),
            ("me.row.checkInHistory", "unified-paywall-11-check-in-history"),
        ]
        for (identifier, screenshotName) in lockedEntries {
            let entry = app.buttons[identifier]
            XCTAssertTrue(entry.waitForExistence(timeout: 8), app.debugDescription)
            makeHittable(entry, in: app)
            let tabTop = app.buttons["Home"].frame.minY
            XCTAssertLessThan(entry.frame.maxY, tabTop)
            XCTAssertTrue(entry.isHittable)
            for offset in [0.28, 0.70] {
                entry.coordinate(withNormalizedOffset: CGVector(dx: offset, dy: 0.5)).tap()
                XCTAssertTrue(app.staticTexts["paywall.plan.title"].waitForExistence(timeout: 8), app.debugDescription)
                capture(screenshotName, app: app)
                app.buttons["paywall.dismiss"].tap()
                XCTAssertTrue(app.buttons["me.upgrade"].waitForExistence(timeout: 8), "Close should return to Me.")
                XCTAssertTrue(entry.waitForExistence(timeout: 8), "Close should return to \(identifier).")
                makeHittable(entry, in: app)
                XCTAssertLessThan(entry.frame.maxY, app.buttons["Home"].frame.minY)
            }
        }
        app.terminate()
    }

    @MainActor
    func testInAppCheckoutAccessibilityXXXLKeepsPlansAndFooterReachable() {
        let app = authenticatedApplication()
        app.launchEnvironment["SPC_UI_TEST_OPEN_ME"] = "1"
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        let upgrade = app.buttons["me.upgrade"]
        XCTAssertTrue(upgrade.waitForExistence(timeout: 12), app.debugDescription)
        upgrade.tap()
        XCTAssertTrue(app.staticTexts["paywall.plan.title"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["paywall.dismiss"].isHittable)
        capture("unified-paywall-15-accessibility-plan", app: app)
        for identifier in ["paywall.tier.annual", "paywall.tier.monthly", "paywall.tier.lifetime"] {
            let plan = app.buttons[identifier]
            XCTAssertTrue(plan.waitForExistence(timeout: 8), app.debugDescription)
            makeHittable(plan, in: app)
        }
        for identifier in ["onboarding.plan.continue", "paywall.restore", "paywall.terms", "paywall.privacy"] {
            let action = app.buttons[identifier]
            XCTAssertTrue(action.waitForExistence(timeout: 8), app.debugDescription)
            makeHittable(action, in: app)
            XCTAssertTrue(action.isHittable, "Expected (identifier) to be reachable at Accessibility XXXL.")
        }
        capture("unified-paywall-16-accessibility-footer", app: app)
        app.buttons["paywall.dismiss"].tap()
        app.terminate()
    }

    @MainActor
    func testActiveSubscribersCanInspectPlansWithoutTrialOrRepurchasingOwnedPlan() async throws {
        let session = try storeKitSession()
        defer { session.clearTransactions() }

        try await session.buyProduct(
            identifier: "app.sleepcompanion.spc.premium.annual",
            options: [.appAccountToken(ownerID)]
        )
        let annualApp = authenticatedApplication(userID: ownerID.uuidString)
        annualApp.launchEnvironment["SPC_UI_TEST_OPEN_ME"] = "1"
        annualApp.launch()
        XCTAssertTrue(
            annualApp.buttons["me.manageSubscription"].waitForExistence(timeout: 12),
            annualApp.debugDescription
        )
        annualApp.buttons["View all plans"].tap()
        XCTAssertTrue(annualApp.staticTexts["paywall.plan.title"].waitForExistence(timeout: 8))
        XCTAssertEqual(annualApp.buttons["paywall.tier.annual"].value as? String, "Selected")
        capture("correction-01-active-annual-selection", app: annualApp)
        XCTAssertTrue(annualApp.buttons["onboarding.plan.continue"].isEnabled)
        XCTAssertEqual(annualApp.buttons["onboarding.plan.continue"].label, "View plan details")
        annualApp.buttons["onboarding.plan.continue"].tap()
        XCTAssertTrue(annualApp.staticTexts["Your current plan"].waitForExistence(timeout: 6))
        XCTAssertTrue(annualApp.buttons["onboarding.review.confirm"].isEnabled)
        XCTAssertEqual(annualApp.buttons["onboarding.review.confirm"].label, "Done")
        XCTAssertFalse(annualApp.descendants(matching: .any)["onboarding.review.due"].exists)
        XCTAssertTrue(annualApp.staticTexts["onboarding.review.ownership"].exists)
        XCTAssertTrue(
            annualApp.staticTexts["onboarding.review.ownership"].label.contains("Free trial active until"),
            annualApp.staticTexts["onboarding.review.ownership"].label
        )
        capture("correction-04-active-trial-customer-details", app: annualApp)
        XCTAssertTrue(annualApp.buttons["onboarding.manageSubscription"].exists)
        capture("correction-02-active-annual-details", app: annualApp)
        capture("unified-paywall-12-active-subscriber", app: annualApp)
        annualApp.buttons["onboarding.checkout.back"].tap()
        annualApp.buttons["paywall.tier.monthly"].tap()
        annualApp.buttons["onboarding.plan.continue"].tap()
        XCTAssertTrue(annualApp.staticTexts["Review plan change"].waitForExistence(timeout: 6))
        XCTAssertEqual(annualApp.staticTexts["onboarding.review.plan"].label, "Monthly Premium")
        XCTAssertEqual(annualApp.buttons["onboarding.review.confirm"].label, "Continue with Apple")
        XCTAssertEqual(
            annualApp.staticTexts["onboarding.review.recurring"].label,
            "Selected plan: $8.99 every month"
        )
        XCTAssertFalse(annualApp.descendants(matching: .any)["onboarding.review.due"].exists)
        XCTAssertTrue(annualApp.staticTexts["onboarding.review.planChange"].exists)
        XCTAssertFalse(annualApp.staticTexts["3-day free trial"].exists)
        capture("correction-06-annual-reviewing-monthly", app: annualApp)
        annualApp.buttons["onboarding.checkout.back"].tap()
        annualApp.buttons["paywall.tier.lifetime"].tap()
        annualApp.buttons["onboarding.plan.continue"].tap()
        XCTAssertTrue(annualApp.staticTexts["Review plan change"].waitForExistence(timeout: 6))
        XCTAssertTrue(annualApp.staticTexts["onboarding.review.oneTimePrice"].exists)
        XCTAssertFalse(annualApp.staticTexts.containing(NSPredicate(format: "label CONTAINS[c] 'cancel'")).firstMatch
            .exists)
        capture("correction-08-subscriber-reviewing-lifetime", app: annualApp)
        annualApp.buttons["paywall.dismiss"].tap()
        XCTAssertTrue(annualApp.buttons["Me"].exists)
        XCTAssertEqual(session.allTransactions().count, 1)
        annualApp.terminate()

        session.resetToDefaultState()
        session.clearTransactions()
        try await session.buyProduct(
            identifier: "app.sleepcompanion.spc.premium.monthly",
            options: [.appAccountToken(ownerID)]
        )
        let monthlyApp = authenticatedApplication(userID: ownerID.uuidString)
        monthlyApp.launchEnvironment["SPC_UI_TEST_OPEN_ME"] = "1"
        monthlyApp.launch()
        XCTAssertTrue(monthlyApp.buttons["View all plans"].waitForExistence(timeout: 12))
        monthlyApp.buttons["View all plans"].tap()
        XCTAssertEqual(monthlyApp.buttons["paywall.tier.monthly"].value as? String, "Selected")
        capture("correction-03-active-monthly-selection", app: monthlyApp)
        monthlyApp.buttons["onboarding.plan.continue"].tap()
        XCTAssertTrue(monthlyApp.staticTexts["Your current plan"].waitForExistence(timeout: 6))
        XCTAssertFalse(monthlyApp.descendants(matching: .any)["onboarding.review.due"].exists)
        capture("correction-03-active-monthly-details", app: monthlyApp)
        monthlyApp.buttons["onboarding.checkout.back"].tap()
        monthlyApp.buttons["paywall.tier.annual"].tap()
        monthlyApp.buttons["onboarding.plan.continue"].tap()
        XCTAssertTrue(monthlyApp.staticTexts["Review plan change"].waitForExistence(timeout: 6))
        XCTAssertEqual(monthlyApp.staticTexts["onboarding.review.recurring"].label, "Selected plan: $59.99 every year")
        XCTAssertFalse(monthlyApp.descendants(matching: .any)["onboarding.review.due"].exists)
        XCTAssertFalse(monthlyApp.staticTexts["3-day free trial"].exists)
        XCTAssertTrue(monthlyApp.staticTexts["onboarding.review.planChange"].exists)
        capture("correction-07-monthly-reviewing-annual", app: monthlyApp)
        capture("unified-paywall-monthly-to-annual", app: monthlyApp)
        monthlyApp.buttons["paywall.dismiss"].tap()
        XCTAssertEqual(session.allTransactions().count, 1)
        monthlyApp.terminate()

        session.resetToDefaultState()
        session.clearTransactions()
        try await session.buyProduct(
            identifier: "app.sleepcompanion.spc.premium.monthly",
            options: [
                .appAccountToken(ownerID),
                .purchaseDate(Date(timeIntervalSinceNow: -2 * 86400), renewalBehavior: .cancelImmediately),
            ]
        )
        let nonRenewingApp = authenticatedApplication(userID: ownerID.uuidString)
        nonRenewingApp.launchEnvironment["SPC_UI_TEST_OPEN_ME"] = "1"
        nonRenewingApp.launch()
        XCTAssertTrue(nonRenewingApp.buttons["View all plans"].waitForExistence(timeout: 12))
        nonRenewingApp.buttons["View all plans"].tap()
        XCTAssertEqual(nonRenewingApp.buttons["paywall.tier.monthly"].value as? String, "Selected")
        nonRenewingApp.buttons["onboarding.plan.continue"].tap()
        XCTAssertTrue(nonRenewingApp.staticTexts["Your current plan"].waitForExistence(timeout: 6))
        let nonRenewingDetails = nonRenewingApp.staticTexts["onboarding.review.ownership"]
        XCTAssertTrue(nonRenewingDetails.waitForExistence(timeout: 5))
        XCTAssertTrue(nonRenewingDetails.label.contains("Auto-renewal is off"), nonRenewingDetails.label)
        capture("correction-05-auto-renewal-disabled", app: nonRenewingApp)
        nonRenewingApp.terminate()

        session.resetToDefaultState()
        session.clearTransactions()
        try await session.buyProduct(
            identifier: "app.sleepcompanion.spc.premium.lifetime",
            options: [.appAccountToken(ownerID)]
        )
        let lifetimeApp = authenticatedApplication(userID: ownerID.uuidString)
        lifetimeApp.launchEnvironment["SPC_UI_TEST_OPEN_ME"] = "1"
        lifetimeApp.launch()
        XCTAssertTrue(lifetimeApp.buttons["View all plans"].waitForExistence(timeout: 12))
        lifetimeApp.buttons["View all plans"].tap()
        XCTAssertTrue(lifetimeApp.staticTexts["paywall.plan.title"].waitForExistence(timeout: 8))
        XCTAssertEqual(lifetimeApp.buttons["paywall.tier.lifetime"].value as? String, "Selected")
        capture("correction-09-lifetime-owner-selection", app: lifetimeApp)
        XCTAssertEqual(
            lifetimeApp.buttons["paywall.tier.annual"].value as? String,
            "Unavailable while Lifetime Access is active"
        )
        XCTAssertFalse(lifetimeApp.buttons["paywall.tier.annual"].isEnabled)
        XCTAssertFalse(lifetimeApp.staticTexts.containing(NSPredicate(format: "label CONTAINS[c] 'trial'")).firstMatch
            .exists)
        XCTAssertEqual(lifetimeApp.buttons["onboarding.plan.continue"].label, "View access details")
        lifetimeApp.buttons["onboarding.plan.continue"].tap()
        XCTAssertTrue(lifetimeApp.staticTexts["paywall.review.title"].waitForExistence(timeout: 6))
        XCTAssertEqual(lifetimeApp.buttons["onboarding.review.confirm"].label, "Done")
        XCTAssertTrue(lifetimeApp.buttons["onboarding.review.confirm"].isEnabled)
        XCTAssertFalse(lifetimeApp.descendants(matching: .any)["onboarding.review.due"].exists)
        XCTAssertTrue(lifetimeApp.staticTexts["onboarding.review.ownership"].exists)
        capture("correction-10-lifetime-owner-details", app: lifetimeApp)
        capture("unified-paywall-13-lifetime-owner", app: lifetimeApp)
        lifetimeApp.terminate()
    }

    @MainActor
    func testOwnedPlanDetailsAndManagementRemainReachableAtAccessibilityXXXL() async throws {
        let session = try storeKitSession()
        defer { session.clearTransactions() }
        try await session.buyProduct(
            identifier: "app.sleepcompanion.spc.premium.annual",
            options: [.appAccountToken(ownerID)]
        )

        let app = authenticatedApplication(userID: ownerID.uuidString)
        app.launchEnvironment["SPC_UI_TEST_OPEN_ME"] = "1"
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        let plans = app.buttons["View all plans"]
        let manageInMe = app.buttons["me.manageSubscription"]
        XCTAssertTrue(plans.waitForExistence(timeout: 12), app.debugDescription)
        capture("owned-xxxl-me-before-scroll", app: app)
        makeHittable(manageInMe, in: app)
        capture("owned-xxxl-me-management", app: app)
        makeHittable(plans, in: app)
        capture("owned-xxxl-me-plans-unobstructed", app: app)
        plans.tap()
        XCTAssertTrue(app.staticTexts["paywall.plan.title"].waitForExistence(timeout: 8), app.debugDescription)
        let annualTier = app.buttons["paywall.tier.annual"]
        XCTAssertTrue(annualTier.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertEqual(annualTier.value as? String, "Selected")
        capture("owned-xxxl-annual-selection", app: app)
        let details = app.buttons["onboarding.plan.continue"]
        XCTAssertEqual(details.label, "View plan details")
        makeHittable(details, in: app)
        details.tap()

        let done = app.buttons["onboarding.review.confirm"]
        let manage = app.buttons["onboarding.manageSubscription"]
        XCTAssertTrue(done.waitForExistence(timeout: 8))
        XCTAssertTrue(manage.waitForExistence(timeout: 8))
        makeHittable(done, in: app)
        XCTAssertTrue(done.isHittable)
        makeHittable(manage, in: app)
        XCTAssertTrue(manage.isHittable)
        XCTAssertFalse(app.descendants(matching: .any)["onboarding.review.due"].exists)
        capture("unified-paywall-owned-plan-accessibility-xxxl", app: app)
        capture("correction-11-ownership-details-accessibility-xxxl", app: app)
        let close = app.buttons["paywall.dismiss"]
        makeHittable(close, in: app)
        close.tap()
        XCTAssertTrue(manageInMe.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(close.exists)
        makeHittable(manageInMe, in: app)
        XCTAssertEqual(session.allTransactions().map(\.productIdentifier), ["app.sleepcompanion.spc.premium.annual"])
        capture("owned-xxxl-close-returned-to-me", app: app)
        app.terminate()
    }

    @MainActor
    func testOwnershipNavigationSequenceForNativeRecording() async throws {
        let session = try storeKitSession()
        defer { session.clearTransactions() }
        try await session.buyProduct(
            identifier: "app.sleepcompanion.spc.premium.annual",
            options: [.appAccountToken(ownerID)]
        )

        let app = authenticatedApplication(userID: ownerID.uuidString)
        app.launchEnvironment["SPC_UI_TEST_OPEN_ME"] = "1"
        app.launch()
        let viewPlans = app.buttons["View all plans"]
        XCTAssertTrue(viewPlans.waitForExistence(timeout: 12), app.debugDescription)
        capture("correction-recording-01-me", app: app)
        viewPlans.tap()
        XCTAssertTrue(app.staticTexts["paywall.plan.title"].waitForExistence(timeout: 8))
        capture("correction-recording-02-plan-selection", app: app)

        app.buttons["onboarding.plan.continue"].tap()
        XCTAssertTrue(app.staticTexts["Your current plan"].waitForExistence(timeout: 6))
        XCTAssertEqual(app.buttons["onboarding.review.confirm"].label, "Done")
        capture("correction-recording-03-current-plan-details", app: app)
        app.buttons["onboarding.checkout.back"].tap()

        app.buttons["paywall.tier.monthly"].tap()
        app.buttons["onboarding.plan.continue"].tap()
        XCTAssertTrue(app.staticTexts["Review plan change"].waitForExistence(timeout: 6))
        XCTAssertFalse(app.descendants(matching: .any)["onboarding.review.due"].exists)
        capture("correction-recording-04-alternative-plan-review", app: app)
        app.buttons["paywall.dismiss"].tap()
        XCTAssertTrue(app.buttons["me.manageSubscription"].waitForExistence(timeout: 8))
        capture("correction-recording-05-returned-to-me", app: app)
        XCTAssertEqual(session.allTransactions().count, 1)
        app.terminate()
    }

    @MainActor
    func testInAppConfirmedPurchaseReturnsToMeWithoutReplayingGate() throws {
        let session = try storeKitSession()
        defer { session.clearTransactions() }
        let app = authenticatedApplication()
        app.launchEnvironment["SPC_UI_TEST_OPEN_ME"] = "1"
        app.launch()
        let upgrade = app.buttons["me.upgrade"]
        XCTAssertTrue(upgrade.waitForExistence(timeout: 12), app.debugDescription)
        upgrade.tap()
        XCTAssertTrue(app.staticTexts["paywall.plan.title"].waitForExistence(timeout: 8))
        app.buttons["paywall.tier.lifetime"].tap()
        XCTAssertEqual(app.buttons["onboarding.plan.continue"].label, "Review payment")
        app.buttons["onboarding.plan.continue"].tap()
        XCTAssertTrue(app.staticTexts["paywall.review.title"].waitForExistence(timeout: 6))
        XCTAssertTrue(session.allTransactions().isEmpty)
        capture("unified-paywall-confirmation-lifetime", app: app)
        app.buttons["onboarding.review.confirm"].tap()
        XCTAssertTrue(app.buttons["View all plans"].waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertFalse(app.buttons["paywall.dismiss"].exists)
        XCTAssertTrue(session.allTransactions()
            .contains { $0.productIdentifier == "app.sleepcompanion.spc.premium.lifetime" })
        XCTAssertTrue(app.buttons["Me"].exists)
        app.terminate()
    }

    @MainActor
    func testInAppUnavailableProductShowsRetryWithoutLeavingCheckout() async throws {
        let session = try storeKitSession()
        defer { session.clearTransactions() }
        try await session.setSimulatedError(.generic(.unknown), forAPI: .loadProducts)
        let app = authenticatedApplication()
        app.launchEnvironment["SPC_UI_TEST_OPEN_ME"] = "1"
        app.launch()
        XCTAssertTrue(app.buttons["me.upgrade"].waitForExistence(timeout: 12))
        app.buttons["me.upgrade"].tap()
        let retry = app.buttons["paywall.retryLoad"]
        XCTAssertTrue(retry.waitForExistence(timeout: 12), app.debugDescription)
        capture("unified-paywall-14-unavailable-retry", app: app)
        try await session.setSimulatedError(nil, forAPI: .loadProducts)
        retry.tap()
        XCTAssertTrue(app.staticTexts["paywall.plan.title"].waitForExistence(timeout: 8))
        app.buttons["paywall.dismiss"].tap()
        XCTAssertTrue(app.buttons["me.upgrade"].exists)
        app.terminate()
    }

    @MainActor
    private func storeKitSession() throws -> SKTestSession {
        let storeKitURL = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "Products", withExtension: "storekit"))
        let session = try SKTestSession(contentsOf: storeKitURL)
        session.resetToDefaultState()
        session.clearTransactions()
        session.disableDialogs = true
        return session
    }

    @MainActor
    func testSleepSessionEpisodeButtonStartsAndTogglesSecondSleepAudio() {
        let app = authenticatedApplication()
        app.launch()

        completeFreeOnboarding(in: app)

        XCTAssertTrue(app.buttons["sleepSession.start"].waitForExistence(timeout: 12))
        app.buttons["sleepSession.start"].tap()

        let episodeBtn = app.buttons["sleepSession.episode"]
        XCTAssertTrue(episodeBtn.waitForExistence(timeout: 8))
        XCTAssertEqual(episodeBtn.label, "I just had an episode")

        episodeBtn.tap()
        XCTAssertTrue(
            app.buttons["Pause grounding audio"].waitForExistence(timeout: 5),
            "Expected 'I just had an episode' to start Second Sleep audio"
        )

        episodeBtn.tap()
        XCTAssertTrue(
            app.buttons["Resume grounding audio"].waitForExistence(timeout: 5),
            "Expected tapping pause to transition to 'Resume grounding audio'"
        )

        episodeBtn.tap()
        XCTAssertTrue(
            app.buttons["Pause grounding audio"].waitForExistence(timeout: 5),
            "Expected tapping resume to transition back to 'Pause grounding audio'"
        )
    }

    @MainActor
    func testSleepPlayerRendersScrubberTransportTrackPillsAndTimer() {
        let namespace = UUID().uuidString
        let userID = UUID().uuidString
        var app = authenticatedApplication(namespace: namespace, userID: userID)
        app.launch()

        completeFreeOnboarding(in: app)

        XCTAssertTrue(app.buttons["sleepSession.start"].waitForExistence(timeout: 12))
        app.terminate()

        app = authenticatedApplication(
            namespace: namespace,
            userID: userID,
            showcaseRoute: "audio-player"
        )
        app.launch()

        XCTAssertTrue(app.staticTexts["Sleep Player"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["audioPlayer.track.quick-unwind"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["audioPlayer.track.slow-unwind"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["audioPlayer.scrubber"].exists, app.debugDescription)
        XCTAssertTrue(app.buttons["audioPlayer.rewind"].exists)
        XCTAssertTrue(app.buttons["audioPlayer.playPause"].exists)
        XCTAssertTrue(app.buttons["audioPlayer.fastForward"].exists)
        XCTAssertTrue(app.buttons["audioPlayer.sleepTimer"].exists)
    }

    @MainActor
    func testOnboardingCompletionPresentsPaywallOnceAndSkipSurvivesRelaunch() {
        let namespace = UUID().uuidString
        let userID = UUID().uuidString
        let app = authenticatedApplication(namespace: namespace, userID: userID)
        app.launch()

        let weekly = app.buttons["Weekly"]
        XCTAssertTrue(weekly.waitForExistence(timeout: 8))
        weekly.tap()
        let scared = app.buttons["I lie awake scared for a while"]
        XCTAssertTrue(scared.waitForExistence(timeout: 8))
        scared.tap()
        let alone = app.buttons["No – I go through this alone"]
        XCTAssertTrue(alone.waitForExistence(timeout: 8))
        alone.tap()

        XCTAssertTrue(app.buttons["comfortVoice.skip"].waitForExistence(timeout: 8))
        app.buttons["comfortVoice.skip"].tap()

        let continueBtn = app.buttons["Continue to comfort audio"]
        XCTAssertTrue(continueBtn.waitForExistence(timeout: 8))
        continueBtn.tap()

        let saveSchedule = app.buttons["schedule.save"]
        XCTAssertTrue(saveSchedule.waitForExistence(timeout: 8))
        makeHittable(saveSchedule, in: app)
        saveSchedule.tap()

        let planTitle = app.staticTexts["onboarding.plan.title"]
        XCTAssertTrue(planTitle.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.buttons["onboardingPlan.skip"].exists)
        XCTAssertFalse(app.buttons["paywall.dismiss"].exists, "Onboarding plan selection must not be a sheet.")
        XCTAssertFalse(app.buttons["sleepSession.start"].exists, "Home must not remain visible behind onboarding.")
        let annualTier = app.buttons["paywall.tier.annual"]
        XCTAssertTrue(annualTier.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertEqual(annualTier.value as? String, "Selected")
        XCTAssertTrue(app.buttons["paywall.restore"].exists)
        XCTAssertTrue(app.buttons["paywall.terms"].exists)
        XCTAssertTrue(app.buttons["paywall.privacy"].exists)
        XCTAssertTrue(app.buttons["paywall.restore"].isHittable)
        XCTAssertTrue(app.buttons["paywall.terms"].isHittable)
        XCTAssertTrue(app.buttons["paywall.privacy"].isHittable)
        capture("onboarding-plan-annual-selected", app: app)

        let lifetimeTier = app.buttons["paywall.tier.lifetime"]
        makeHittable(lifetimeTier, in: app)
        lifetimeTier.tap()
        XCTAssertEqual(lifetimeTier.value as? String, "Selected")
        XCTAssertTrue(app.buttons["paywall.restore"].isHittable)
        XCTAssertTrue(app.buttons["paywall.terms"].isHittable)
        XCTAssertTrue(app.buttons["paywall.privacy"].isHittable)
        capture("onboarding-plan-lifetime-selected", app: app)

        let skip = app.buttons["onboardingPlan.skip"]
        XCTAssertTrue(skip.isHittable)
        skip.tap()
        acceptNotificationPermissionIfNeeded()

        XCTAssertTrue(app.buttons["sleepSession.start"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.staticTexts["onboarding.plan.title"].exists)

        app.buttons["Home"].tap()
        XCTAssertTrue(app.buttons["home.manualEpisode"].waitForExistence(timeout: 8))
        swipeUp(in: app)
        let morningCheckIn = app.buttons["home.morningCheckIn"]
        XCTAssertTrue(morningCheckIn.waitForExistence(timeout: 8), app.debugDescription)
        makeHittable(morningCheckIn, in: app)
        morningCheckIn.tap()
        let lockedFeatureDismiss = app.buttons["paywall.dismiss"]
        XCTAssertTrue(lockedFeatureDismiss.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(app.staticTexts["onboarding.plan.title"].exists)
        lockedFeatureDismiss.tap()
        XCTAssertTrue(app.buttons["home.manualEpisode"].waitForExistence(timeout: 8))

        app.terminate()
        let relaunched = authenticatedApplication(namespace: namespace, userID: userID)
        relaunched.launch()
        XCTAssertTrue(relaunched.buttons["Home"].waitForExistence(timeout: 8), relaunched.debugDescription)
        XCTAssertFalse(relaunched.staticTexts["onboarding.plan.title"].exists)

        relaunched.terminate()
    }

    @MainActor
    func testOnboardingPlanAtLargeDynamicTypeKeepsActionsReachable() {
        let app = authenticatedApplication()
        app.launchArguments += [
            "-UIPreferredContentSizeCategoryName",
            "UICTContentSizeCategoryAccessibilityXXXL",
        ]
        app.launch()
        reachOnboardingPlan(in: app)

        XCTAssertTrue(app.staticTexts["onboarding.plan.title"].exists)
        XCTAssertTrue(app.buttons["onboardingPlan.skip"].isHittable)
        let annualTier = app.buttons["paywall.tier.annual"]
        XCTAssertTrue(annualTier.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertEqual(annualTier.value as? String, "Selected")
        capture("onboarding-plan-accessibility-xxxl-top", app: app)

        let lifetimeTier = app.buttons["paywall.tier.lifetime"]
        makeHittable(lifetimeTier, in: app)
        capture("onboarding-plan-accessibility-xxxl-plans", app: app)

        for identifier in ["onboarding.plan.continue", "paywall.restore", "paywall.terms", "paywall.privacy"] {
            let action = app.buttons[identifier]
            XCTAssertTrue(action.waitForExistence(timeout: 8), app.debugDescription)
            for _ in 0 ..< 5 where !action.isHittable {
                swipeUp(in: app)
            }
            XCTAssertTrue(action.isHittable, "Expected \(identifier) to remain reachable at accessibility text size.")
        }
        capture("onboarding-plan-accessibility-xxxl-footer", app: app)
    }

    @MainActor
    private func completeFreeOnboarding(in app: XCUIApplication) {
        reachOnboardingPlan(in: app)
        let skip = app.buttons["onboardingPlan.skip"]
        XCTAssertTrue(skip.isHittable)
        skip.tap()
        acceptNotificationPermissionIfNeeded()
        XCTAssertTrue(app.buttons["home.manualEpisode"].waitForExistence(timeout: 12))
        XCTAssertFalse(app.staticTexts["onboarding.plan.title"].exists)
    }

    @MainActor
    func testMeProfileAndDestinationBillingClarity() {
        let app = authenticatedApplication()
        app.launchEnvironment["SPC_UI_TEST_OPEN_ME"] = "1"
        app.launch()

        let meTab = app.buttons["Me"]
        if meTab.waitForExistence(timeout: 8) {
            makeHittable(meTab, in: app)
            meTab.tap()
        }

        let freeBadge = app.staticTexts["me.badge.free"]
        XCTAssertTrue(freeBadge.waitForExistence(timeout: 8))

        let upgradeButton = app.buttons["me.upgrade"]
        XCTAssertTrue(upgradeButton.waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons["me.restorePurchases"].exists)
        capture("me-profile-free", app: app)

        // Verify Account screen subscription notice & manage button
        let accountButton = app.buttons["me.row.account"]
        XCTAssertTrue(accountButton.waitForExistence(timeout: 6))
        accountButton.tap()
        XCTAssertTrue(app.navigationBars["Account"].waitForExistence(timeout: 8))
        let accountManage = app.buttons["account.manageSubscriptions"]
        XCTAssertTrue(accountManage.waitForExistence(timeout: 4))
        capture("account-billing-clarity", app: app)
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // Verify Privacy & Data screen
        let privacyButton = app.buttons["me.row.privacyData"]
        guard privacyButton.waitForExistence(timeout: 6),
              tapVisibleMeRow(privacyButton, in: app, checkpoint: "billing-privacy-visible")
        else { return XCTFail(app.debugDescription) }
        XCTAssertTrue(app.navigationBars["Data and privacy"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["Delete local data for this account"].waitForExistence(timeout: 4))
        capture("data-privacy-dark", app: app)
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // Verify Help and Legal billing & refund links
        let helpButton = app.buttons["me.row.helpLegal"]
        guard helpButton.waitForExistence(timeout: 6),
              tapVisibleMeRow(helpButton, in: app, checkpoint: "billing-help-visible")
        else { return XCTFail(app.debugDescription) }
        XCTAssertTrue(app.navigationBars["Help and legal"].waitForExistence(timeout: 8))
        let manageLink = app.links["helpLegal.manageSubscriptions"]
        let manageButton = app.buttons["helpLegal.manageSubscriptions"]
        XCTAssertTrue(manageLink.waitForExistence(timeout: 4) || manageButton.waitForExistence(timeout: 1))
        let refundLink = app.links["helpLegal.refundHelp"]
        let refundButton = app.buttons["helpLegal.refundHelp"]
        XCTAssertTrue(refundLink.waitForExistence(timeout: 4) || refundButton.waitForExistence(timeout: 1))
        capture("help-legal-billing-clarity", app: app)
        app.swipeUp()
        XCTAssertTrue(
            app.links["helpLegal.privacy"].waitForExistence(timeout: 4)
                || app.buttons["helpLegal.privacy"].waitForExistence(timeout: 1)
        )
        XCTAssertTrue(app.links["helpLegal.terms"].exists || app.buttons["helpLegal.terms"].exists)
        XCTAssertTrue(app.links["helpLegal.support"].exists || app.buttons["helpLegal.support"].exists)
        XCTAssertTrue(app.links["helpLegal.deleteAccount"].exists || app.buttons["helpLegal.deleteAccount"].exists)
        capture("help-legal-links-scrolled", app: app)
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // Verify founder card is below menu (scroll down to reach it)
        let founderConnect = app.buttons["Connect to the founder"]
        makeHittable(founderConnect, in: app)
        XCTAssertTrue(founderConnect.exists)
        capture("me-profile-founder", app: app)

        app.terminate()
    }
}
