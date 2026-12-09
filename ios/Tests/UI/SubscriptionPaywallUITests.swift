import XCTest

final class SubscriptionPaywallUITests: XCTestCase, SPCUITestHelper {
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
        let paywallPurchase = app.buttons["paywall.purchase"]
        XCTAssertTrue(paywallAnnual.waitForExistence(timeout: 8) || paywallPurchase.waitForExistence(timeout: 2))

        if paywallAnnual.exists {
            capture("paywall-annual-default", app: app)

            // Select Monthly tier -> verifies CTA says "Start 3-Day Free Trial"
            let monthlyTier = app.buttons["paywall.tier.monthly"]
            XCTAssertTrue(monthlyTier.waitForExistence(timeout: 4))
            makeHittable(monthlyTier, in: app)
            monthlyTier.tap()
            capture("paywall-monthly-selected", app: app)
            XCTAssertTrue(paywallPurchase.waitForExistence(timeout: 4))
            XCTAssertTrue(
                paywallPurchase.staticTexts["Start 3-Day Free Trial"].exists
                    || paywallPurchase.label.contains("Start 3-Day Free Trial")
                    || app.staticTexts["Start 3-Day Free Trial"].exists
            )

            // Select Lifetime tier -> verifies CTA says "Unlock Lifetime Access"
            let lifetimeTier = app.buttons["paywall.tier.lifetime"]
            XCTAssertTrue(lifetimeTier.waitForExistence(timeout: 4))
            lifetimeTier.tap()
            capture("paywall-lifetime-selected", app: app)
            XCTAssertTrue(
                paywallPurchase.staticTexts["Unlock Lifetime Access"].exists
                    || paywallPurchase.label.contains("Unlock Lifetime Access")
                    || app.staticTexts["Unlock Lifetime Access"].exists
            )

            // Select Annual tier -> verifies CTA says "Start 3-Day Free Trial"
            paywallAnnual.tap()
            XCTAssertTrue(
                paywallPurchase.staticTexts["Start 3-Day Free Trial"].exists
                    || paywallPurchase.label.contains("Start 3-Day Free Trial")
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
    func testSleepSessionEpisodeButtonStartsAndTogglesSecondSleepAudio() {
        let app = authenticatedApplication()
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
        acceptNotificationPermissionIfNeeded()
        dismissPaywallIfPresent(in: app)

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
        acceptNotificationPermissionIfNeeded()
        dismissPaywallIfPresent(in: app)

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
    func testOnboardingCompletionPresentsPaywallOnceAndGatesMorningCheckIn() {
        let app = authenticatedApplication()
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
        acceptNotificationPermissionIfNeeded()

        let paywallDismiss = app.buttons["paywall.dismiss"]
        XCTAssertTrue(paywallDismiss.waitForExistence(timeout: 8))
        capture("onboarding-paywall", app: app)
        paywallDismiss.tap()

        XCTAssertTrue(app.buttons["sleepSession.start"].waitForExistence(timeout: 8))

        swipeUp(in: app)
        let checkInAction = app.buttons["home.morningCheckIn"]
        makeHittable(checkInAction, in: app)
        capture("home-gated-lock-badges", app: app)
        checkInAction.tap()
        XCTAssertTrue(paywallDismiss.waitForExistence(timeout: 8))
        paywallDismiss.tap()
        XCTAssertTrue(app.buttons["home.morningCheckIn"].waitForExistence(timeout: 8))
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
        XCTAssertTrue(privacyButton.waitForExistence(timeout: 6))
        privacyButton.tap()
        XCTAssertTrue(app.navigationBars["Data and privacy"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["Delete all local app data"].waitForExistence(timeout: 4))
        capture("data-privacy-dark", app: app)
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // Verify Help and Legal billing & refund links
        let helpButton = app.buttons["me.row.helpLegal"]
        XCTAssertTrue(helpButton.waitForExistence(timeout: 6))
        helpButton.tap()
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
