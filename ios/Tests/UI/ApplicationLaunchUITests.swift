import XCTest

final class ApplicationLaunchUITests: XCTestCase, SPCUITestHelper {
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
        XCTContext.runActivity(named: "Free database namespace: \(namespace)") { _ in }
        let freshApp = freshApplication()
        freshApp.launch()

        let splashAction = freshApp.buttons["splash.continue"]
        XCTAssertTrue(splashAction.waitForExistence(timeout: 8))
        capture("01-splash", app: freshApp)
        splashAction.tap()

        XCTAssertTrue(freshApp.staticTexts["Wake up gently!"].waitForExistence(timeout: 5))
        capture("02-introduction-schedule", app: freshApp)
        freshApp.buttons["Build my sleep profile"].tap()

        XCTAssertTrue(freshApp.staticTexts["Support when you\nneed it most."].waitForExistence(timeout: 5))
        capture("03-introduction-grounding", app: freshApp)
        freshApp.buttons["Build my sleep profile"].tap()

        XCTAssertTrue(freshApp.staticTexts["A familiar voice\nguiding to calmness"].waitForExistence(timeout: 5))
        capture("04-introduction-audio", app: freshApp)
        freshApp.buttons["Build my sleep profile"].tap()

        XCTAssertTrue(freshApp.staticTexts["Create your account"].waitForExistence(timeout: 5))
        capture("05-authentication-configuration-boundary", app: freshApp)
        freshApp.terminate()

        let app = authenticatedApplication(namespace: namespace, userID: userID, premiumActive: false)
        app.launch()
        completeShowcaseOnboarding(in: app, isEntitled: false)
        capture("12-home", app: app)
        app.buttons["home.editSchedule"].tap()
        XCTAssertTrue(app.otherElements["schedule.alarmHistory"].waitForExistence(timeout: 8))
        capture("12a-alarm-history", app: app)
        app.buttons["schedule.history.back"].tap()
        XCTAssertTrue(app.buttons["home.manualEpisode"].waitForExistence(timeout: 8))
        app.buttons["home.manualEpisode"].tap()
        let checkInAction = app.buttons["home.morningCheckIn"]
        makeHittable(checkInAction, in: app)
        capture("12b-home-gated-cards", app: app)
        checkInAction.tap()
        let gatedDismiss = app.buttons["paywall.dismiss"]
        XCTAssertTrue(gatedDismiss.waitForExistence(timeout: 8))
        capture("13a-free-check-in-gate", app: app)
        gatedDismiss.tap()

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
        let upgradeButton = app.buttons["me.upgrade"]
        let fallbackUpgrade = app.buttons["Upgrade to Premium"]
        XCTAssertTrue(upgradeButton.waitForExistence(timeout: 8) || fallbackUpgrade.waitForExistence(timeout: 1))
        capture("19-me-settings", app: app)

        if upgradeButton.exists {
            upgradeButton.tap()
        } else {
            fallbackUpgrade.tap()
        }

        let planTitle = app.staticTexts["paywall.plan.title"]
        XCTAssertTrue(planTitle.waitForExistence(timeout: 8), app.debugDescription)
        let paywallAnnual = app.buttons["paywall.tier.annual"]
        XCTAssertTrue(paywallAnnual.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.buttons["paywall.tier.monthly"].exists)
        XCTAssertTrue(app.buttons["paywall.tier.lifetime"].exists)

        let dismissButton = app.buttons["paywall.dismiss"]
        XCTAssertTrue(dismissButton.waitForExistence(timeout: 4))
        capture("19b-me-free-plan-selection", app: app)
        dismissButton.tap()

        let paywallDismissed = NSPredicate(format: "exists == false")
        let dismissExpectation = XCTNSPredicateExpectation(predicate: paywallDismissed, object: dismissButton)
        _ = XCTWaiter.wait(for: [dismissExpectation], timeout: 5)
        XCTAssertFalse(app.buttons["paywall.dismiss"].exists)
        app.terminate()

        let entitledNamespace = UUID().uuidString
        let entitledUserID = UUID().uuidString
        XCTContext.runActivity(named: "Premium database namespace: \(entitledNamespace)") { _ in }
        let entitledApp = authenticatedApplication(
            namespace: entitledNamespace,
            userID: entitledUserID,
            premiumActive: true
        )
        entitledApp.launch()
        completeShowcaseOnboarding(in: entitledApp, isEntitled: true)
        capture("13b-premium-schedule-to-home", app: entitledApp)
        XCTAssertFalse(entitledApp.descendants(matching: .any)["alarm.ringing.screen"].exists)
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
        capture("14a-morning-check-in-complete", app: entitledApp)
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

        captureVisualShowcaseRoutes(namespace: entitledNamespace, userID: entitledUserID)
    }

    @MainActor
    private func completeShowcaseOnboarding(in app: XCUIApplication, isEntitled: Bool) {
        XCTAssertTrue(app.staticTexts["How often do you experience Sleep Paralysis?"].waitForExistence(timeout: 8))
        if !isEntitled {
            capture("06-questionnaire-frequency", app: app)
        }
        app.buttons["Weekly"].tap()

        XCTAssertTrue(app.staticTexts["How do you feel after the episode?"].waitForExistence(timeout: 8))
        if !isEntitled {
            capture("07-questionnaire-feeling", app: app)
        }
        app.buttons["I lie awake scared for a while"].tap()

        XCTAssertTrue(app.staticTexts["Do you have someone whose voice calms you down?"].waitForExistence(timeout: 8))
        if !isEntitled {
            capture("08-questionnaire-comfort-context", app: app)
        }
        let partnerNotAlwaysPresentChoice = app.buttons.matching(
            NSPredicate(format: "label CONTAINS %@", "not always with me")
        ).firstMatch
        XCTAssertTrue(partnerNotAlwaysPresentChoice.exists)
        partnerNotAlwaysPresentChoice.tap()

        XCTAssertTrue(app.buttons["comfortVoice.record"].waitForExistence(timeout: 8))
        if !isEntitled {
            capture("09-comfort-audio", app: app)
        }
        let skipAction = app.buttons["comfortVoice.skip"]
        makeHittable(skipAction, in: app)
        skipAction.tap()

        let recommendedSetupAction = app.buttons["Continue to comfort audio"]
        XCTAssertTrue(recommendedSetupAction.waitForExistence(timeout: 8))
        if !isEntitled {
            capture("10-recommended-setup", app: app)
        }
        recommendedSetupAction.tap()

        XCTAssertTrue(app.staticTexts["What time do you want to sleep?"].waitForExistence(timeout: 8))
        // Keep the saved schedule enabled while avoiding a wake alarm during the journey.
        let wakeHour = (Calendar.current.component(.hour, from: Date()) + 3) % 24
        let wakeHourWheel = app.pickerWheels.element(boundBy: 3)
        let wakePeriodWheel = app.pickerWheels.element(boundBy: 5)
        makeHittable(wakeHourWheel, in: app)
        wakeHourWheel.adjust(toPickerWheelValue: String(format: "%02d", (wakeHour + 11) % 12 + 1))
        wakePeriodWheel.adjust(toPickerWheelValue: wakeHour < 12 ? "AM" : "PM")
        if !isEntitled {
            capture("11-sleep-schedule", app: app)
        }
        let saveSchedule = app.buttons["schedule.save"]
        makeHittable(saveSchedule, in: app)
        saveSchedule.tap()
        acceptNotificationPermissionIfNeeded()
        let onboardingPlanTitle = app.staticTexts["onboarding.plan.title"]
        if !isEntitled {
            XCTAssertTrue(onboardingPlanTitle.waitForExistence(timeout: 8), app.debugDescription)
            let skipPlan = app.buttons["onboardingPlan.skip"]
            XCTAssertTrue(skipPlan.isHittable)
            XCTAssertTrue(app.buttons["paywall.tier.annual"].waitForExistence(timeout: 8), app.debugDescription)
            capture("11a-onboarding-plan", app: app)
            skipPlan.tap()
        }

        XCTAssertTrue(app.buttons["home.manualEpisode"].waitForExistence(timeout: 12))
        XCTAssertFalse(onboardingPlanTitle.exists)
    }

    @MainActor
    private func captureVisualShowcaseRoutes(namespace: String, userID: String) {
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
}
