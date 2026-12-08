import XCTest

final class ApplicationLaunchUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testCleanInstallReachesExplicitProviderConfigurationBoundary() {
        let app = freshApplication()
        app.launch()

        XCTAssertTrue(app.buttons["splash.continue"].waitForExistence(timeout: 8))
        app.buttons["splash.continue"].tap()

        let buildProfileButton = app.buttons["Build my sleep profile"]
        XCTAssertTrue(buildProfileButton.waitForExistence(timeout: 5))
        buildProfileButton.tap()

        XCTAssertTrue(buildProfileButton.waitForExistence(timeout: 5))
        buildProfileButton.tap()

        XCTAssertTrue(buildProfileButton.waitForExistence(timeout: 5))
        buildProfileButton.tap()

        XCTAssertTrue(app.buttons["authentication.createAccount"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["authentication.apple"].exists)
        XCTAssertTrue(app.buttons["authentication.google"].exists)
        XCTAssertFalse(app.textFields["authentication.fullName"].exists)
        app.buttons["authentication.goToLogin"].tap()
        XCTAssertTrue(app.staticTexts["Welcome Back"].waitForExistence(timeout: 3))
        app.buttons["authentication.goToCreateAccount"].tap()
        XCTAssertTrue(app.staticTexts["Create your account"].waitForExistence(timeout: 3))
        app.buttons["authentication.google"].tap()
        XCTAssertTrue(
            app.staticTexts[
                "Provider sign-in will be available once configuration is complete."
            ].waitForExistence(timeout: 3)
        )
        XCTAssertFalse(app.buttons["Start trial"].exists)
        XCTAssertFalse(app.staticTexts["Paywall"].exists)
    }

    @MainActor
    func testAccessibilitySizeKeepsPrimaryIntroductionControlsReachable() {
        let app = freshApplication(
            arguments: [
                "-UIPreferredContentSizeCategoryName",
                "UICTContentSizeCategoryAccessibilityExtraExtraExtraLarge",
                "-AppleInterfaceStyle",
                "Dark",
                "-UIAccessibilityReduceMotionEnabled",
                "YES",
            ]
        )
        app.launch()

        let splashAction = app.buttons["splash.continue"]
        XCTAssertTrue(splashAction.waitForExistence(timeout: 8))
        makeHittable(splashAction, in: app)
        splashAction.tap()

        let buildProfileAction = app.buttons["Build my sleep profile"]
        XCTAssertTrue(buildProfileAction.waitForExistence(timeout: 5))
        makeHittable(buildProfileAction, in: app)
    }

    @MainActor
    func testInterruptionAndRestorationAcrossAuthenticatedQuestionnaire() {
        let namespace = UUID().uuidString
        let userID = UUID().uuidString
        var app = authenticatedApplication(namespace: namespace, userID: userID)
        app.launch()
        XCTAssertTrue(
            app.staticTexts["How often do you experience Sleep Paralysis?"].waitForExistence(timeout: 8),
            app.debugDescription
        )
        app.buttons["Weekly"].tap()
        XCTAssertTrue(app.staticTexts["How do you feel after the episode?"].waitForExistence(timeout: 8))
        app.terminate()

        app = authenticatedApplication(namespace: namespace, userID: userID)
        app.launch()
        XCTAssertTrue(app.staticTexts["How do you feel after the episode?"].waitForExistence(timeout: 8))
    }

    @MainActor
    func testQuestionnaireStructureAndRecommendedSetupActionRemainReachable() {
        let app = authenticatedApplication()
        app.launch()

        let q1Rows = [
            app.buttons["Almost Nightly"],
            app.buttons["Weekly"],
            app.buttons["Monthly – a few times a month"],
            app.buttons["Rarely – a few times a year"],
        ]
        for row in q1Rows {
            XCTAssertTrue(row.waitForExistence(timeout: 8))
        }
        for (upper, lower) in zip(q1Rows, q1Rows.dropFirst()) {
            XCTAssertLessThan(upper.frame.maxY, lower.frame.minY)
        }

        q1Rows[1].tap()
        app.buttons["I lie awake scared for a while"].tap()
        app.buttons["No – I go through this alone"].tap()

        XCTAssertTrue(app.buttons["comfortVoice.record"].waitForExistence(timeout: 8))
        let skipAction = app.buttons["comfortVoice.skip"]
        makeHittable(skipAction, in: app)
        skipAction.tap()

        let resultHeading = app.staticTexts["Your sleep profile is ready"]
        let resultAction = app.buttons["Continue to comfort audio"]
        XCTAssertTrue(resultHeading.waitForExistence(timeout: 8))
        XCTAssertTrue(resultAction.exists)
        XCTAssertLessThan(resultHeading.frame.minY, resultAction.frame.minY)
        makeHittable(resultAction, in: app)
    }

    @MainActor
    func testAuthenticatedQ1ThroughQ3AudioScheduleHomeGroundingAndCheckInJourney() {
        let app = authenticatedApplication(premiumActive: true)
        app.launch()

        XCTAssertTrue(
            app.staticTexts["How often do you experience Sleep Paralysis?"].waitForExistence(timeout: 8),
            app.debugDescription
        )
        app.buttons["Weekly"].tap()
        XCTAssertTrue(app.staticTexts["How do you feel after the episode?"].waitForExistence(timeout: 8))
        app.buttons["I lie awake scared for a while"].tap()
        XCTAssertTrue(app.staticTexts["Do you have someone whose voice calms you down?"].waitForExistence(timeout: 8))
        let aloneChoice = app.buttons.matching(
            NSPredicate(format: "label CONTAINS %@", "go through this alone")
        ).firstMatch
        XCTAssertTrue(aloneChoice.waitForExistence(timeout: 8))
        aloneChoice.tap()

        let recordAction = app.buttons["comfortVoice.record"]
        let uploadAction = app.buttons["comfortVoice.upload"]
        let skipAction = app.buttons["comfortVoice.skip"]
        XCTAssertTrue(recordAction.waitForExistence(timeout: 8))
        XCTAssertTrue(uploadAction.exists)
        XCTAssertTrue(skipAction.exists)
        skipAction.tap()

        let recommendedSetupAction = app.buttons["Continue to comfort audio"]
        XCTAssertTrue(recommendedSetupAction.waitForExistence(timeout: 8))
        recommendedSetupAction.tap()

        XCTAssertTrue(app.staticTexts["What time do you want to sleep?"].waitForExistence(timeout: 8))
        let saveSchedule = app.buttons["schedule.save"]
        makeHittable(saveSchedule, in: app)
        saveSchedule.tap()
        acceptNotificationPermissionIfNeeded()
        XCTAssertTrue(app.buttons["home.manualEpisode"].waitForExistence(timeout: 12))

        app.buttons["home.manualEpisode"].tap()
        XCTAssertTrue(app.buttons["home.manualEpisode"].waitForExistence(timeout: 4))
        swipeUp(in: app)
        let checkInAction = app.buttons["home.morningCheckIn"]
        makeHittable(checkInAction, in: app)
        checkInAction.tap()
        XCTAssertTrue(
            app.otherElements["morningCheckIn.flow"].waitForExistence(timeout: 8)
        )
    }

    @MainActor
    func testVisualShowcaseJourney() {
        let namespace = UUID().uuidString
        let userID = UUID().uuidString
        let isEntitled = ProcessInfo.processInfo.environment["SPC_UI_TEST_PREMIUM_ACTIVE"] == "1"
        var app = freshApplication()
        app.launch()

        let splashAction = app.buttons["splash.continue"]
        XCTAssertTrue(splashAction.waitForExistence(timeout: 8))
        capture("01-splash", app: app)
        splashAction.tap()

        XCTAssertTrue(app.staticTexts["Wake up gently!"].waitForExistence(timeout: 5))
        capture("02-introduction-schedule", app: app)
        app.buttons["Build my sleep profile"].tap()

        XCTAssertTrue(app.staticTexts["Support when you\nneed it most."].waitForExistence(timeout: 5))
        capture("03-introduction-grounding", app: app)
        app.buttons["Build my sleep profile"].tap()

        XCTAssertTrue(app.staticTexts["A familiar voice\nguiding to calmness"].waitForExistence(timeout: 5))
        capture("04-introduction-audio", app: app)
        app.buttons["Build my sleep profile"].tap()

        XCTAssertTrue(app.staticTexts["Create your account"].waitForExistence(timeout: 5))
        capture("05-authentication-configuration-boundary", app: app)
        app.terminate()

        app = authenticatedApplication(namespace: namespace, userID: userID)
        app.launch()

        XCTAssertTrue(app.staticTexts["How often do you experience Sleep Paralysis?"].waitForExistence(timeout: 8))
        capture("06-questionnaire-frequency", app: app)
        app.buttons["Weekly"].tap()

        XCTAssertTrue(app.staticTexts["How do you feel after the episode?"].waitForExistence(timeout: 8))
        capture("07-questionnaire-feeling", app: app)
        app.buttons["I lie awake scared for a while"].tap()

        XCTAssertTrue(app.staticTexts["Do you have someone whose voice calms you down?"].waitForExistence(timeout: 8))
        capture("08-questionnaire-comfort-context", app: app)
        let partnerNotAlwaysPresentChoice = app.buttons.matching(
            NSPredicate(format: "label CONTAINS %@", "not always with me")
        ).firstMatch
        XCTAssertTrue(partnerNotAlwaysPresentChoice.exists)
        partnerNotAlwaysPresentChoice.tap()

        XCTAssertTrue(app.buttons["comfortVoice.record"].waitForExistence(timeout: 8))
        capture("09-comfort-audio", app: app)
        let skipAction = app.buttons["comfortVoice.skip"]
        makeHittable(skipAction, in: app)
        skipAction.tap()

        let recommendedSetupAction = app.buttons["Continue to comfort audio"]
        XCTAssertTrue(recommendedSetupAction.waitForExistence(timeout: 8))
        capture("10-recommended-setup", app: app)
        recommendedSetupAction.tap()

        XCTAssertTrue(app.staticTexts["What time do you want to sleep?"].waitForExistence(timeout: 8))
        capture("11-sleep-schedule", app: app)
        let saveSchedule = app.buttons["schedule.save"]
        makeHittable(saveSchedule, in: app)
        saveSchedule.tap()
        acceptNotificationPermissionIfNeeded()
        if app.buttons["paywall.dismiss"].waitForExistence(timeout: 6) {
            capture("11a-onboarding-paywall", app: app)
            app.buttons["paywall.dismiss"].tap()
        }

        XCTAssertTrue(app.buttons["home.manualEpisode"].waitForExistence(timeout: 12))
        capture("12-home", app: app)
        app.buttons["home.editSchedule"].tap()
        XCTAssertTrue(app.otherElements["schedule.alarmHistory"].waitForExistence(timeout: 8))
        capture("12a-alarm-history", app: app)
        app.buttons["schedule.history.back"].tap()
        XCTAssertTrue(app.buttons["home.manualEpisode"].waitForExistence(timeout: 8))
        app.buttons["home.manualEpisode"].tap()
        swipeUp(in: app)

        let checkInAction = app.buttons["home.morningCheckIn"]
        makeHittable(checkInAction, in: app)
        capture("12b-home-gated-cards", app: app)
        if isEntitled {
            checkInAction.tap()
            XCTAssertTrue(
                app.otherElements["morningCheckIn.flow"].waitForExistence(timeout: 8)
            )
            capture("14-morning-check-in", app: app)
            app.buttons["No, I did not have an episode"].tap()
            let noSleepHelp = app.buttons.matching(
                NSPredicate(format: "label CONTAINS %@", "Didn't use it")
            ).firstMatch
            XCTAssertTrue(noSleepHelp.waitForExistence(timeout: 8))
            noSleepHelp.tap()
            let returnHome = app.buttons["Return To Home"]
            XCTAssertTrue(returnHome.waitForExistence(timeout: 8))
            returnHome.tap()
        } else {
            checkInAction.tap()
            dismissPaywallIfPresent(in: app)
        }

        XCTAssertTrue(app.buttons["home.manualEpisode"].waitForExistence(timeout: 8))
        let sleepTab = app.buttons["Sleep"]
        XCTAssertTrue(sleepTab.waitForExistence(timeout: 8))
        makeHittable(sleepTab, in: app)
        sleepTab.tap()
        XCTAssertTrue(
            app.staticTexts["Sleep Setup"].waitForExistence(timeout: 8)
                || app.descendants(matching: .any)["sleep.tab"].waitForExistence(timeout: 8)
        )
        let saveAlarmButton = app.buttons["sleep.saveAlarmButton"]
        XCTAssertTrue(saveAlarmButton.waitForExistence(timeout: 8))
        XCTAssertTrue(
            app.scrollViews["sleep.fullAlarmPage"].exists
                || app.otherElements["sleep.fullAlarmPage"].exists
                || app.buttons["home.editSchedule"].exists
        )
        XCTAssertTrue(app.buttons["home.editSchedule"].exists)
        capture("15-sleep-tab", app: app)

        let homeTabForSession = app.buttons["Home"]
        XCTAssertTrue(homeTabForSession.waitForExistence(timeout: 8))
        makeHittable(homeTabForSession, in: app)
        homeTabForSession.tap()

        XCTAssertTrue(app.buttons["sleepSession.start"].waitForExistence(timeout: 8))
        app.buttons["sleepSession.start"].tap()

        let activeSleepSession = app.otherElements["sleepSession.active"]
        XCTAssertTrue(activeSleepSession.waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["sleepSession.episode"].exists)
        XCTAssertTrue(app.buttons["sleepSession.minimize"].exists)
        ensureEndSessionButtonVisible(in: app, sleepSession: activeSleepSession)
        capture("15a-sleep-session", app: app)
        activeSleepSession.swipeDown()
        XCTAssertTrue(app.buttons["sleepSession.start"].waitForExistence(timeout: 8))
        app.buttons["sleepSession.start"].tap()
        XCTAssertTrue(activeSleepSession.waitForExistence(timeout: 8))
        app.buttons["sleepSession.minimize"].tap()
        XCTAssertTrue(app.buttons["sleepSession.start"].waitForExistence(timeout: 8))
        app.buttons["sleepSession.start"].tap()
        XCTAssertTrue(activeSleepSession.waitForExistence(timeout: 8))
        ensureEndSessionButtonVisible(in: app, sleepSession: activeSleepSession)
        app.buttons["sleepSession.end"].tap()
        XCTAssertTrue(app.buttons["sleepSession.start"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["home.manualEpisode"].exists)
        XCTAssertFalse(app.buttons["Activity"].exists)
        XCTAssertFalse(app.buttons["Journal"].exists)
        capture("17-home-tab", app: app)

        let meTab = app.buttons["Me"]
        XCTAssertTrue(meTab.waitForExistence(timeout: 8))
        makeHittable(meTab, in: app)
        meTab.tap()
        if isEntitled {
            let manageButton = app.buttons["me.manageSubscription"]
            let fallbackButton = app.buttons["Manage subscription"]
            XCTAssertTrue(manageButton.waitForExistence(timeout: 8) || fallbackButton.waitForExistence(timeout: 1))
            capture("19-me-settings", app: app)
        } else {
            let upgradeButton = app.buttons["me.upgrade"]
            let fallbackUpgrade = app.buttons["Upgrade to Premium"]
            XCTAssertTrue(upgradeButton.waitForExistence(timeout: 8) || fallbackUpgrade.waitForExistence(timeout: 1))
            capture("19-me-settings", app: app)

            if upgradeButton.exists {
                upgradeButton.tap()
            } else {
                fallbackUpgrade.tap()
            }

            let paywallAnnual = app.buttons["paywall.tier.annual"]
            let paywallPurchase = app.buttons["paywall.purchase"]
            XCTAssertTrue(paywallAnnual.waitForExistence(timeout: 8) || paywallPurchase.waitForExistence(timeout: 1))
            XCTAssertTrue(app.buttons["paywall.tier.monthly"].exists)
            XCTAssertTrue(app.buttons["paywall.tier.lifetime"].exists)

            let dismissButton = app.buttons["paywall.dismiss"]
            XCTAssertTrue(dismissButton.waitForExistence(timeout: 4))
            dismissButton.tap()

            let paywallDismissed = NSPredicate(format: "exists == false")
            let dismissExpectation = XCTNSPredicateExpectation(predicate: paywallDismissed, object: dismissButton)
            _ = XCTWaiter.wait(for: [dismissExpectation], timeout: 5)
            XCTAssertFalse(app.buttons["paywall.dismiss"].exists)
        }
        app.terminate()

        if !isEntitled {
            let entitledApp = authenticatedApplication(
                namespace: namespace,
                userID: userID,
                showcaseRoute: "home",
                premiumActive: true
            )
            entitledApp.launch()
            XCTAssertTrue(entitledApp.buttons["home.manualEpisode"].waitForExistence(timeout: 12))
            swipeUp(in: entitledApp)
            let entitledCheckIn = entitledApp.buttons["home.morningCheckIn"]
            makeHittable(entitledCheckIn, in: entitledApp)
            entitledCheckIn.tap()
            XCTAssertTrue(entitledApp.otherElements["morningCheckIn.flow"].waitForExistence(timeout: 8))
            capture("14-morning-check-in", app: entitledApp)
            entitledApp.buttons["No, I did not have an episode"].tap()
            let noSleepHelp = entitledApp.buttons.matching(
                NSPredicate(format: "label CONTAINS %@", "Didn't use it")
            ).firstMatch
            XCTAssertTrue(noSleepHelp.waitForExistence(timeout: 8))
            noSleepHelp.tap()
            let returnHome = entitledApp.buttons["Return To Home"]
            XCTAssertTrue(returnHome.waitForExistence(timeout: 8))
            returnHome.tap()

            let entitledMeTab = entitledApp.buttons["Me"]
            XCTAssertTrue(entitledMeTab.waitForExistence(timeout: 8))
            makeHittable(entitledMeTab, in: entitledApp)
            entitledMeTab.tap()
            let manageButton = entitledApp.buttons["me.manageSubscription"]
            let fallbackButton = entitledApp.buttons["Manage subscription"]
            XCTAssertTrue(
                manageButton.waitForExistence(timeout: 8)
                    || fallbackButton.waitForExistence(timeout: 1)
            )
            capture("19a-me-settings-entitled", app: entitledApp)
            entitledApp.terminate()
        }

        captureRoute(
            "audio-player",
            name: "13-audio-player",
            namespace: namespace,
            userID: userID,
            expected: { $0.staticTexts["Sleep Player"] }
        )

        captureRoute(
            "edit-questionnaire",
            name: "20-edit-questionnaire",
            namespace: namespace,
            userID: userID,
            expected: { $0.navigationBars["Questionnaire answers"] }
        )
        captureRoute(
            "edit-profile",
            name: "21-edit-profile",
            namespace: namespace,
            userID: userID,
            expected: { $0.staticTexts["Edit Profile"] }
        )
        captureRoute(
            "accessibility",
            name: "22-accessibility",
            namespace: namespace,
            userID: userID,
            expected: { $0.navigationBars["Accessibility"] }
        )
        captureRoute(
            "data-privacy",
            name: "23-data-and-privacy",
            namespace: namespace,
            userID: userID,
            expected: { $0.navigationBars["Data and privacy"] }
        )
        captureRoute(
            "help-legal",
            name: "24-help-and-legal",
            namespace: namespace,
            userID: userID,
            expected: { $0.navigationBars["Help and legal"] }
        )
        captureRoute(
            "account",
            name: "25-account",
            namespace: namespace,
            userID: userID,
            expected: { $0.navigationBars["Account"] }
        )
        captureRoute(
            "default-settings",
            name: "26-default-settings",
            namespace: namespace,
            userID: userID,
            expected: { $0.staticTexts["Default settings"] }
        )
        captureRoute(
            "sleep-schedule",
            name: "27-sleep-schedule-settings",
            namespace: namespace,
            userID: userID,
            expected: { $0.staticTexts["What time do you want to sleep?"] }
        )
        captureRoute(
            "audio-library",
            name: "28-personal-audio-library",
            namespace: namespace,
            userID: userID,
            expected: { $0.staticTexts["Record a loved\none’s voice"] }
        )
        captureRoute(
            "check-in-history",
            name: "29a-check-in-history",
            namespace: namespace,
            userID: userID,
            premiumActive: true,
            expected: { $0.navigationBars["History"] }
        )
        captureRoute(
            "check-in-detail",
            name: "29-check-in-detail",
            namespace: namespace,
            userID: userID,
            premiumActive: true,
            expected: { $0.navigationBars["History detail"] }
        )

        captureCatalogRoute(
            scenario: "streaming-preview",
            name: "30-curated-audio-streaming",
            namespace: namespace,
            userID: userID
        ) { catalog in
            let play = catalog.buttons.matching(NSPredicate(format: "label == 'Play preview'"))
                .firstMatch
            XCTAssertTrue(waitForExistenceByScrolling(play, in: catalog), catalog.debugDescription)
            makeHittable(play, in: catalog)
            play.tap()
            XCTAssertTrue(catalog.staticTexts["Playing preview"].waitForExistence(timeout: 3))
            capture("31-curated-audio-playing", app: catalog)
            let pause = catalog.buttons.matching(NSPredicate(format: "label == 'Pause preview'"))
                .firstMatch
            XCTAssertTrue(pause.waitForExistence(timeout: 3))
            pause.tap()
            XCTAssertTrue(catalog.staticTexts["Preview paused"].waitForExistence(timeout: 3))
            capture("32-curated-audio-paused", app: catalog)
        }

        captureCatalogRoute(
            scenario: "downloaded",
            name: "33-curated-audio-offline",
            namespace: namespace,
            userID: userID
        ) { catalog in
            let alarm = catalog.buttons.matching(NSPredicate(format: "label == 'Set as alarm'"))
                .firstMatch
            XCTAssertTrue(waitForExistenceByScrolling(alarm, in: catalog), catalog.debugDescription)
            makeHittable(alarm, in: catalog)
            alarm.tap()
            XCTAssertTrue(catalog.staticTexts["Morning Alarm"].exists)
            capture("34-curated-audio-alarm-selection", app: catalog)
        }

        captureCatalogRoute(
            scenario: "download-progress",
            name: "35-curated-audio-download",
            namespace: namespace,
            userID: userID
        ) { catalog in
            let download = catalog.buttons.matching(NSPredicate(format: "label == 'Download for offline'"))
                .firstMatch
            XCTAssertTrue(waitForExistenceByScrolling(download, in: catalog), catalog.debugDescription)
            makeHittable(download, in: catalog)
            download.tap()
            let progress = catalog.staticTexts.matching(
                NSPredicate(format: "label CONTAINS 'Downloading'")
            ).firstMatch
            XCTAssertTrue(progress.waitForExistence(timeout: 3))
            capture("36-curated-audio-download-progress", app: catalog)
        }
    }

    @MainActor
    func testDynamicTypeVoiceOverOrderRTLContrastAndReduceMotionRemainOperable() {
        let configurations = [
            [
                "-UIPreferredContentSizeCategoryName",
                "UICTContentSizeCategoryAccessibilityExtraExtraExtraLarge",
                "-UIAccessibilityReduceMotionEnabled",
                "YES",
                "-UIAccessibilityDarkerSystemColorsEnabled",
                "YES",
            ],
            [
                "-AppleLanguages",
                "(ar)",
                "-AppleLocale",
                "ar_SA",
                "-UIPreferredContentSizeCategoryName",
                "UICTContentSizeCategoryAccessibilityExtraLarge",
            ],
        ]

        for arguments in configurations {
            let app = freshApplication(arguments: arguments)
            app.launch()
            let heading = app.staticTexts["Understand your nights. Own your sleep."]
            let action = app.buttons["splash.continue"]
            XCTAssertTrue(action.waitForExistence(timeout: 8))
            XCTAssertTrue(heading.exists)
            XCTAssertLessThan(heading.frame.minY, action.frame.minY)
            makeHittable(action, in: app)
            app.terminate()
        }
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
        XCTAssertTrue(paywallAnnual.waitForExistence(timeout: 8))
        capture("paywall-annual-default", app: app)

        // Select Monthly tier -> verifies CTA says "Start 3-Day Free Trial"
        let monthlyTier = app.buttons["paywall.tier.monthly"]
        XCTAssertTrue(monthlyTier.waitForExistence(timeout: 4))
        makeHittable(monthlyTier, in: app)
        monthlyTier.tap()
        capture("paywall-monthly-selected", app: app)
        let purchaseButton = app.buttons["paywall.purchase"]
        XCTAssertTrue(purchaseButton.waitForExistence(timeout: 4))
        XCTAssertTrue(
            purchaseButton.staticTexts["Start 3-Day Free Trial"].exists
                || purchaseButton.label.contains("Start 3-Day Free Trial")
                || app.staticTexts["Start 3-Day Free Trial"].exists
        )

        // Select Lifetime tier -> verifies CTA says "Unlock Lifetime Access"
        let lifetimeTier = app.buttons["paywall.tier.lifetime"]
        XCTAssertTrue(lifetimeTier.waitForExistence(timeout: 4))
        lifetimeTier.tap()
        capture("paywall-lifetime-selected", app: app)
        XCTAssertTrue(
            purchaseButton.staticTexts["Unlock Lifetime Access"].exists
                || purchaseButton.label.contains("Unlock Lifetime Access")
                || app.staticTexts["Unlock Lifetime Access"].exists
        )

        // Select Annual tier -> verifies CTA says "Start 3-Day Free Trial"
        paywallAnnual.tap()
        XCTAssertTrue(
            purchaseButton.staticTexts["Start 3-Day Free Trial"].exists
                || purchaseButton.label.contains("Start 3-Day Free Trial")
                || app.staticTexts["Start 3-Day Free Trial"].exists
        )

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
    private func ensureEndSessionButtonVisible(
        in app: XCUIApplication,
        sleepSession: XCUIElement
    ) {
        let endButton = app.buttons["sleepSession.end"]
        // Always tap the background first so SleepSessionView resets its 6s auto-hide timer
        // even if the button was about to fade out when checked.
        sleepSession.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.15)).tap()
        if !endButton.waitForExistence(timeout: 3) {
            sleepSession.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.15)).tap()
        }
        XCTAssertTrue(endButton.waitForExistence(timeout: 5))
    }

    @MainActor
    private func freshApplication(arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["SPC_LOCAL_STORE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["SPC_DISABLE_AUTH_CONFIGURATION"] = "1"
        app.launchArguments += arguments
        return app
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

    @MainActor
    private func authenticatedApplication(
        namespace: String = UUID().uuidString,
        userID: String = UUID().uuidString,
        showcaseRoute: String? = nil,
        catalogScenario: String? = nil,
        premiumActive: Bool = false
    ) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["SPC_LOCAL_STORE_NAMESPACE"] = namespace
        app.launchEnvironment["SPC_UI_TEST_AUTHENTICATED_USER_ID"] = userID
        if let showcaseRoute {
            app.launchEnvironment["SPC_UI_TEST_SHOWCASE_ROUTE"] = showcaseRoute
        }
        if let catalogScenario {
            app.launchEnvironment["SPC_UI_TEST_CATALOG_SCENARIO"] = catalogScenario
        }
        if premiumActive {
            app.launchEnvironment["SPC_UI_TEST_PREMIUM_ACTIVE"] = "1"
        }
        return app
    }

    @MainActor
    private func dismissPaywallIfPresent(in app: XCUIApplication) {
        let dismissButton = app.buttons["paywall.dismiss"]
        if dismissButton.waitForExistence(timeout: 3) {
            dismissButton.tap()
        }
    }

    @MainActor
    private func captureRoute(
        _ route: String,
        name: String,
        namespace: String,
        userID: String,
        premiumActive: Bool = false,
        expected: (XCUIApplication) -> XCUIElement
    ) {
        let app = authenticatedApplication(
            namespace: namespace,
            userID: userID,
            showcaseRoute: route,
            premiumActive: premiumActive
        )
        app.launch()
        XCTAssertTrue(expected(app).waitForExistence(timeout: 8), app.debugDescription)
        capture(name, app: app)
        app.terminate()
    }

    @MainActor
    private func captureCatalogRoute(
        scenario: String,
        name: String,
        namespace: String,
        userID: String,
        interaction: (XCUIApplication) -> Void
    ) {
        let app = authenticatedApplication(
            namespace: namespace,
            userID: userID,
            catalogScenario: scenario
        )
        app.launchEnvironment["SPC_UI_TEST_OPEN_AUDIO_LIBRARY"] = "1"
        app.launch()
        XCTAssertTrue(app.staticTexts["Curated audio"].waitForExistence(timeout: 8), app.debugDescription)
        capture(name, app: app)
        interaction(app)
        app.terminate()
    }

    @MainActor
    private func makeHittable(_ element: XCUIElement, in app: XCUIApplication) {
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline, !element.isHittable {
            Thread.sleep(forTimeInterval: 0.2)
        }
        for _ in 0 ..< 8 where !element.isHittable || element.frame.midY > 680 {
            swipeUp(in: app)
            Thread.sleep(forTimeInterval: 0.3)
        }
        XCTAssertTrue(element.isHittable)
    }

    @MainActor
    private func waitForExistenceByScrolling(
        _ element: XCUIElement,
        in app: XCUIApplication,
        timeout: TimeInterval = 8
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if element.waitForExistence(timeout: 1) {
                return true
            }
            swipeUp(in: app)
        }
        return element.exists
    }

    @MainActor
    private func swipeUp(in app: XCUIApplication) {
        let scrollView = app.scrollViews.firstMatch
        if scrollView.exists {
            scrollView.swipeUp()
        } else {
            app.swipeUp()
        }
    }

    @MainActor
    private func acceptNotificationPermissionIfNeeded() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allowButton = springboard.buttons["Allow"]
        if allowButton.waitForExistence(timeout: 3) {
            allowButton.tap()
        }
        if allowButton.waitForExistence(timeout: 2) {
            allowButton.tap()
        }
    }

    @MainActor
    private func capture(_ name: String, app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
