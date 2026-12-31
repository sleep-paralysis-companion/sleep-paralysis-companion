import UIKit
import XCTest

final class ApplicationLaunchUITests: XCTestCase, SPCUITestHelper {
    @MainActor
    func showHomeControl(_ control: XCUIElement, in app: XCUIApplication) {
        let home = app.buttons["Home"]
        let page = app.scrollViews.firstMatch
        for _ in 0 ..< 8 {
            let midpointY = control.frame.midY
            if midpointY > 240, control.frame.maxY < home.frame.minY - 12, control.isHittable {
                return
            }
            let up = midpointY > 400
            let start = page.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: up ? 0.64 : 0.42))
            let end = page.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: up ? 0.42 : 0.64))
            start.press(forDuration: 0.1, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.3)
        }
        XCTFail(app.debugDescription)
    }

    @MainActor
    func testColdScheduleLinkAfterOrdinaryOnboarding() throws {
        let app = authenticatedApplication(premiumActive: false)
        app.launch()
        XCTAssertTrue(app.buttons["Weekly"].waitForExistence(timeout: 15))
        completeShowcaseOnboarding(in: app, isEntitled: false)
        XCTAssertTrue(app.buttons["home.manualEpisode"].waitForExistence(timeout: 12))
        app.terminate()

        try app.open(XCTUnwrap(URL(string: "spc://schedule")))
        XCTAssertTrue(app.otherElements["schedule.alarmHistory"].waitForExistence(timeout: 12), app.debugDescription)
        capture("cold-schedule", app: app)
    }

    override func setUp() async throws {
        try await super.setUp()
        continueAfterFailure = false
        await MainActor.run {
            XCUIApplication().terminate()
        }
    }

    @MainActor
    func testAuth2LogoutMismatchCancelOfflineAndRecoverToHome() throws {
        let namespace = "ui-auth2-\(UUID().uuidString)"
        let userA = "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA"
        let logURL = FileManager.default.temporaryDirectory
            .appending(path: "auth2-log-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: logURL) }

        let app = authenticatedApplication(namespace: namespace, userID: userA, premiumActive: true)
        app.launchEnvironment["SPC_UI_TEST_AUTH_SCENARIO"] = "sequence"
        app.launchEnvironment["SPC_UI_TEST_AUTH_INITIAL_PROVIDER"] = "google"
        app.launchEnvironment["SPC_UI_TEST_AUTH_SEQUENCE"] = "sdk_conflict,cancel,offline,user_a"
        app.launchEnvironment["SPC_UI_TEST_AUTH_EXCHANGE_LOG"] = logURL.path
        app.launch()
        defer { app.terminate() }

        XCTAssertTrue(app.buttons["Weekly"].waitForExistence(timeout: 15))
        completeShowcaseOnboarding(in: app, isEntitled: true)
        XCTAssertTrue(app.buttons["home.manualEpisode"].waitForExistence(timeout: 12))

        // Seed a unique synthetic A marker in Edit Profile before logging out.
        let markerA = "AUTH22-MARKER-A"
        let meTab = app.buttons["Me"]
        makeHittable(meTab, in: app)
        meTab.tap()
        let editProfile = app.buttons["Edit Profile"]
        XCTAssertTrue(waitForExistenceByScrolling(editProfile, in: app))
        makeHittable(editProfile, in: app)
        editProfile.tap()
        let nameField = app.textFields["profile.displayName"]
        XCTAssertTrue(nameField.waitForExistence(timeout: 8))
        nameField.tap()
        nameField.typeText(markerA)
        app.buttons["Save"].tap()
        XCTAssertTrue(app.buttons["Edit Profile"].waitForExistence(timeout: 8))

        // Me -> Log Out
        let logOutRow = app.buttons["me.logOut"]
        XCTAssertTrue(waitForExistenceByScrolling(logOutRow, in: app))
        makeHittable(logOutRow, in: app)
        logOutRow.tap()
        let confirmLogOut = app.buttons.matching(
            NSPredicate(format: "label == 'Log Out' AND identifier != 'me.logOut'")
        ).firstMatch
        XCTAssertTrue(confirmLogOut.waitForExistence(timeout: 5), app.debugDescription)
        confirmLogOut.tap()

        // Returning entry ("Welcome back"): no private Home while signed
        // out, and the synthetic account never appears on this screen.
        XCTAssertTrue(app.staticTexts["Welcome back"].waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Sign in to reopen your data or use another account."].exists)
        XCTAssertFalse(app.buttons["home.manualEpisode"].exists)
        XCTAssertFalse(app.otherElements["app.tab.shell"].exists)
        XCTAssertFalse(
            app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'AAAAAAAA'")).firstMatch.exists
        )
        XCTAssertFalse(
            app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", markerA)).firstMatch.exists
        )
        XCTAssertGreaterThanOrEqual(app.buttons["authentication.google"].frame.height, 44)
        XCTAssertGreaterThanOrEqual(app.buttons["authentication.apple"].frame.height, 44)
        capture("after-returning", app: app)

        // Google B -> mismatch with "Choose Google account"
        let googleFrameBefore = app.buttons["authentication.google"].frame
        let appleFrameBefore = app.buttons["authentication.apple"].frame
        app.buttons["authentication.google"].tap()
        let mismatchText = "This iPhone has data saved for another account. " +
            "Sign in with the account you used here before."
        XCTAssertTrue(app.staticTexts[mismatchText].waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertEqual(app.buttons["authentication.google"].label, "Choose Google account")
        XCTAssertTrue(app.buttons["authentication.apple"].exists)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS '@'")).firstMatch.exists)
        XCTAssertEqual(app.buttons["authentication.google"].frame.minY, googleFrameBefore.minY, accuracy: 2)
        XCTAssertEqual(app.buttons["authentication.apple"].frame.minY, appleFrameBefore.minY, accuracy: 2)
        XCTAssertFalse(app.buttons["home.manualEpisode"].exists)
        XCTAssertFalse(
            app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", markerA)).firstMatch.exists
        )
        capture("after-mismatch-google", app: app)

        // Cancel -> remains usable with the original provider hint kept:
        // the cancelled copy stays neutral even though the access state
        // still records the mismatch.
        app.buttons["authentication.google"].tap()
        XCTAssertTrue(
            app.staticTexts["Sign-in was cancelled. Try again when you're ready."].waitForExistence(timeout: 8)
        )
        XCTAssertEqual(app.buttons["authentication.google"].label, "Choose Google account")
        XCTAssertTrue(app.buttons["authentication.google"].isEnabled)
        XCTAssertTrue(app.buttons["authentication.apple"].isEnabled)
        XCTAssertFalse(app.buttons["home.manualEpisode"].exists)
        capture("after-cancelled", app: app)

        // Offline -> remains usable with network feedback distinct from
        // the mismatch copy, and still no private Home.
        app.buttons["authentication.google"].tap()
        XCTAssertTrue(
            app.staticTexts["Network connection is unavailable. Check your connection and try again."]
                .waitForExistence(timeout: 8)
        )
        XCTAssertTrue(app.buttons["authentication.google"].isEnabled)
        XCTAssertFalse(app.buttons["home.manualEpisode"].exists)
        capture("after-offline", app: app)

        // Retry Google A -> original Home tab shell, no paywall. Verify the
        // unique synthetic A marker is present again after recovery.
        app.buttons["authentication.google"].tap()
        XCTAssertTrue(app.otherElements["app.tab.shell"].waitForExistence(timeout: 12), app.debugDescription)
        let homeTab = app.buttons["Home"]
        XCTAssertTrue(homeTab.waitForExistence(timeout: 8))
        // Restoring the saved schedule can present a permission warning.
        let dismiss = app.buttons["Dismiss message"].firstMatch
        if dismiss.exists, dismiss.isHittable {
            dismiss.tap()
        }
        XCTAssertTrue(homeTab.wait(for: \.isHittable, toEqual: true, timeout: 5))
        homeTab.tap()
        XCTAssertTrue(app.buttons["home.manualEpisode"].waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(app.buttons["Weekly"].exists)
        XCTAssertFalse(app.buttons["Start trial"].exists)
        XCTAssertFalse(app.staticTexts["Paywall"].exists)
        let recoveredMe = app.buttons["Me"]
        makeHittable(recoveredMe, in: app)
        recoveredMe.tap()
        XCTAssertTrue(
            app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", markerA))
                .firstMatch.waitForExistence(timeout: 8),
            "Synthetic marker A must survive logout, mismatch, cancel, and offline retry."
        )

        let exchanges = try String(contentsOf: logURL, encoding: .utf8)
            .split(separator: "\n")
            .map(String.init)
        XCTAssertEqual(exchanges, ["google", "google", "google", "google"])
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
    func testB52EComfortVoiceCopyInOnboardingAndMe() {
        let app = authenticatedApplication(premiumActive: true)
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.buttons["Weekly"].waitForExistence(timeout: 15))
        app.buttons["Weekly"].tap()
        app.buttons["I lie awake scared for a while"].tap()
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "not always with me")).firstMatch.tap()
        XCTAssertTrue(app.buttons["comfortVoice.record"].waitForExistence(timeout: 8))
        capture("b52e-onboarding", app: app)
        let subtitle = "Choose Partner Voice in Default Settings to use this recording when you start grounding."
        let old = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "will play automatically"))
        XCTAssertTrue(app.staticTexts[subtitle].exists, "Corrected subtitle must appear in onboarding")
        XCTAssertFalse(old.firstMatch.exists)
        XCTAssertTrue(app.buttons["comfortVoice.upload"].exists)
        let skip = app.buttons["comfortVoice.skip"]
        XCTAssertTrue(skip.exists)
        makeHittable(skip, in: app)
        skip.tap()
        let next = app.buttons["Continue to comfort audio"]
        XCTAssertTrue(next.waitForExistence(timeout: 8))
        next.tap()
        XCTAssertTrue(app.buttons["schedule.save"].waitForExistence(timeout: 8))
        let save = app.buttons["schedule.save"]
        if app.buttons["settings.phoneKeyboardDone"].exists {
            app.buttons["settings.phoneKeyboardDone"].tap()
        }
        makeHittable(save, in: app)
        save.tap()
        acceptNotificationPermissionIfNeeded()
        XCTAssertTrue(app.buttons["Me"].waitForExistence(timeout: 12))
        app.buttons["Me"].tap()
        let personalAudio = app.buttons["me.row.personalAudio"]
        makeHittable(personalAudio, in: app)
        personalAudio.tap()
        XCTAssertTrue(app.buttons["comfortVoice.record"].waitForExistence(timeout: 8))
        capture("b52e-me-personal-audio", app: app)
        XCTAssertTrue(app.staticTexts[subtitle].exists, "Corrected subtitle must appear in Me")
        XCTAssertFalse(old.firstMatch.exists)
        XCTAssertTrue(app.buttons["comfortVoice.upload"].exists)
        XCTAssertFalse(app.buttons["comfortVoice.skip"].exists)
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

    // MARK: - B2 Data Integrity Regression Tests

    @MainActor
    func testB2_1_OnboardingEditProfileAndRelaunchPreservesCompletion() {
        let namespace = "ui-b2-1-\(UUID().uuidString)"
        let userID = UUID().uuidString
        let app = authenticatedApplication(
            namespace: namespace,
            userID: userID,
            premiumActive: false
        )
        app.launch()
        _ = app.buttons["Weekly"].waitForExistence(timeout: 15)
        completeShowcaseOnboarding(in: app, isEntitled: false)
        XCTAssertTrue(app.buttons["home.manualEpisode"].waitForExistence(timeout: 12))

        app.buttons["Me"].tap()
        let editProfile = app.buttons["Edit Profile"]
        guard waitForExistenceByScrolling(editProfile, in: app),
              tapVisibleMeRow(editProfile, in: app, checkpoint: "b2-1-edit-visible")
        else { return XCTFail(app.debugDescription) }

        let nameField = app.textFields["profile.displayName"]
        guard nameField.waitForExistence(timeout: 8) else { return XCTFail(app.debugDescription) }
        nameField.tap()
        nameField.typeText("QA Free")
        app.buttons["Save"].tap()

        XCTAssertTrue(app.buttons["Edit Profile"].waitForExistence(timeout: 8))
        capture("b2-1-after-edit-profile", app: app)
        app.terminate()

        let relaunched = authenticatedApplication(
            namespace: namespace,
            userID: userID,
            premiumActive: false
        )
        relaunched.launch()
        if relaunched.otherElements["sleepSession.active"].waitForExistence(timeout: 3) {
            relaunched.buttons["sleepSession.minimize"].tap()
        }
        XCTAssertTrue(
            relaunched.otherElements["app.tab.shell"].waitForExistence(timeout: 12),
            relaunched.debugDescription
        )
        XCTAssertFalse(relaunched.buttons["comfortVoice.skip"].exists)
        XCTAssertFalse(relaunched.staticTexts["onboarding.plan.title"].exists)
        let meLabel = relaunched.staticTexts["Me"].firstMatch
        XCTAssertTrue(meLabel.waitForExistence(timeout: 8))
        meLabel.tap()
        XCTAssertTrue(relaunched.staticTexts["Hi, QA Free"].waitForExistence(timeout: 8))
        capture("b2-1-relaunched-home", app: relaunched)
        relaunched.terminate()
    }

    @MainActor
    func testB2_4_SameDaySecondCheckInStaysOnQuestionWithEditOffer() {
        let namespace = "ui-b2-4-\(UUID().uuidString)"
        let userID = UUID().uuidString
        let app = authenticatedApplication(
            namespace: namespace,
            userID: userID,
            premiumActive: true
        )
        app.launch()
        _ = app.buttons["Weekly"].waitForExistence(timeout: 15)
        completeShowcaseOnboarding(in: app, isEntitled: true)

        // 1. First check-in today: YES branch
        let checkInButton = app.buttons["home.morningCheckIn"]
        XCTAssertTrue(waitForExistenceByScrolling(checkInButton, in: app))
        makeHittable(checkInButton, in: app)
        checkInButton.tap()

        app.buttons["Yes, I had an episode"].tap()
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "I'm fine now")).firstMatch.tap()
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Calmer")).firstMatch.tap()
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Calming Audio")).firstMatch.tap()
        let returnHome = app.buttons["Return To Home"]
        XCTAssertTrue(returnHome.waitForExistence(timeout: 8))
        returnHome.tap()

        // 2. Second check-in same local day: NO branch -> must fail save and stay on question
        XCTAssertTrue(waitForExistenceByScrolling(checkInButton, in: app))
        makeHittable(checkInButton, in: app)
        checkInButton.tap()

        app.buttons["No, I did not have an episode"].tap()
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Audio helped")).firstMatch.tap()

        XCTAssertTrue(app.staticTexts["morningCheckIn.saveError"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Return To Home"].exists, "Failed check-in must never advance to affirmation")
        let editToday = app.buttons["morningCheckIn.editToday"]
        XCTAssertTrue(editToday.exists)
        capture("b2-4-second-checkin-rejected", app: app)

        // 3. Edit today's check-in opens existing detail with first record preserved
        editToday.tap()
        XCTAssertTrue(app.buttons["Edit entry"].waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(
            app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "I'm fine now")).firstMatch.exists
                || app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Yes")).firstMatch.exists
        )
        capture("b2-4-edit-today-detail", app: app)
        app.terminate()
    }
}

// MARK: - Temporary B3 QA Probes

extension ApplicationLaunchUITests {
    @MainActor
    func qaLog(_ caseID: String, _ passed: Bool, _ detail: String, app: XCUIApplication? = nil) {
        let status = passed ? "PASS" : "FAIL"
        let msg = "[B3-QA] \(caseID) | \(status) | \(detail)"
        let att = XCTAttachment(string: msg)
        att.name = "qa-\(caseID)-\(status).txt"
        att.lifetime = .keepAlways
        add(att)
        if !passed, let app {
            capture("fail-\(caseID)", app: app)
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = "fail-\(caseID)-tree.txt"
            tree.lifetime = .keepAlways
            add(tree)
        }
        XCTAssertTrue(passed, msg)
    }

    @MainActor
    func scrollToElement(_ element: XCUIElement, in app: XCUIApplication, maxSwipes: Int = 6) -> Bool {
        let viewportHeight = app.frame.height
        let isWithinViewport: (XCUIElement) -> Bool = { el in
            el.exists && el.isHittable && el.frame.minY >= 60 && el.frame.maxY <= viewportHeight - 60
        }
        if isWithinViewport(element) {
            return true
        }
        for _ in 0 ..< maxSwipes {
            if isWithinViewport(element) {
                return true
            }
            let scroll = app.scrollViews.firstMatch
            if element.exists, element.frame.minY < 80 {
                if scroll.exists {
                    scroll.swipeDown()
                } else {
                    app.swipeDown()
                }
            } else {
                if scroll.exists {
                    scroll.swipeUp()
                } else {
                    app.swipeUp()
                }
            }
            sleep(1)
        }
        return element.exists && element.isHittable
    }

    @MainActor
    func navigateBack(in app: XCUIApplication) {
        for _ in 0 ..< 2
            where app.buttons["Dismiss message"].firstMatch.exists && app.buttons["Dismiss message"].firstMatch
            .isHittable
        {
            app.buttons["Dismiss message"].firstMatch.tap()
            sleep(1)
        }
        let candidates = [
            app.buttons["Back"],
            app.buttons["audioPlayer.back"],
            app.buttons["comfortVoice.back"],
            app.buttons["schedule.editor.back"],
            app.buttons["schedule.history.back"],
            app.navigationBars.buttons.firstMatch,
        ]
        for btn in candidates where btn.exists {
            if !btn.isHittable {
                app.swipeDown()
                sleep(1)
            }
            if btn.isHittable {
                btn.tap()
                sleep(1)
                return
            }
        }
    }

    @MainActor
    func dismissDialogOrPopover(in app: XCUIApplication) {
        if app.buttons["Cancel"].exists, app.buttons["Cancel"].isHittable {
            app.buttons["Cancel"].tap()
            sleep(1)
            return
        }
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.90)).tap()
        sleep(1)
    }

    @MainActor
    func returnToTabShell(in app: XCUIApplication) {
        for _ in 0 ..< 5 {
            if app.buttons["Me"].exists, app.buttons["Me"].isHittable {
                return
            }
            if app.buttons["paywall.dismiss"].exists, app.buttons["paywall.dismiss"].isHittable {
                app.buttons["paywall.dismiss"].tap()
                sleep(1)
                continue
            }
            for _ in 0 ..< 2
                where app.buttons["Dismiss message"].firstMatch.exists && app.buttons["Dismiss message"].firstMatch
                .isHittable
            {
                app.buttons["Dismiss message"].firstMatch.tap()
                sleep(1)
            }
            navigateBack(in: app)
        }
    }

    @MainActor
    func testB5_1Q_OnboardingWakeTimeSurvivesRelaunch() throws {
        let namespace = "ui-b51q-\(UUID().uuidString)"
        let directory = URL(filePath: "/tmp", directoryHint: .isDirectory).appending(path: namespace)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try "authorized".write(to: directory.appending(path: "authorization"), atomically: true, encoding: .utf8)
        let app = authenticatedApplication(namespace: namespace, userID: UUID().uuidString, premiumActive: true)
        app.launchEnvironment["SPC_DISABLE_AUTH_CONFIGURATION"] = "1"
        app.launchEnvironment["SPC_UI_TEST_ME_REMINDER_DIRECTORY"] = directory.path
        let wakeHour = (Calendar.current.component(.hour, from: Date()) + 3) % 24
        let wakeDate = try XCTUnwrap(Calendar.current.date(bySettingHour: wakeHour, minute: 0, second: 0, of: Date()))
        let wakeTime = wakeDate.formatted(date: .omitted, time: .shortened)
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.buttons["Weekly"].waitForExistence(timeout: 15), app.debugDescription)
        completeShowcaseOnboarding(in: app, isEntitled: true, fixtureWakeHour: wakeHour)
        XCTAssertTrue(app.staticTexts[wakeTime].waitForExistence(timeout: 8), app.debugDescription)
        app.terminate()
        app.launch()
        let homeTab = app.buttons["Home"]
        XCTAssertTrue(homeTab.waitForExistence(timeout: 15), app.debugDescription)
        homeTab.tap()
        XCTAssertTrue(app.buttons["home.manualEpisode"].waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(app.staticTexts[wakeTime].waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertEqual(app.buttons["home.alarmToggle"].value as? String, "On")
        capture("b51q-onboarding-relaunched-home", app: app)
    }

    @MainActor
    func testB5_1P_MeBedtimeRemindersAndSettingsHandoff() throws {
        let namespace = "ui-b51p-\(UUID().uuidString)"
        let userID = UUID().uuidString
        let directory = URL(filePath: "/tmp", directoryHint: .isDirectory).appending(path: namespace)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let authorizationFile = directory.appending(path: "authorization")
        let settingsLog = directory.appending(path: "settings-opens")
        try "authorized".write(to: authorizationFile, atomically: true, encoding: .utf8)

        let app = authenticatedApplication(namespace: namespace, userID: userID, premiumActive: true)
        app.launchEnvironment["SPC_DISABLE_AUTH_CONFIGURATION"] = "1"
        app.launchEnvironment["SPC_UI_TEST_ME_REMINDER_DIRECTORY"] = directory.path
        let notificationsHeading = app.staticTexts["me.notifications.heading"]
        let reminderSwitch = app.switches["me.bedtimeReminders.toggle"]
        let permissionMessage = app.staticTexts["me.bedtimeReminders.authorization"]
        let settingsButton = app.buttons["me.bedtimeReminders.openSettings"]
        let denialFeedback = "Bedtime reminders are off. Allow notifications in iOS Settings, then turn them on here."
        let deniedMessage = "Notifications are blocked in iOS Settings."
        let grantedMessage = "iOS notification permission is separate from this preference."
        let wakeHour = (Calendar.current.component(.hour, from: Date()) + 3) % 24
        let wakeDate = try XCTUnwrap(Calendar.current.date(bySettingHour: wakeHour, minute: 0, second: 0, of: Date()))
        let wakeTime = wakeDate.formatted(date: .omitted, time: .shortened)

        func waitFor(_ description: String, _ condition: @escaping () -> Bool) {
            let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 8), .completed, description)
        }

        func expectSwitch(_ isOn: Bool, _ phase: String) {
            let value = isOn ? "1" : "0"
            waitFor("\(phase): switch value \(value)") {
                reminderSwitch.exists && (reminderSwitch.value as? String) == value
            }
        }

        func openMe() {
            let me = app.buttons["Me"]
            waitFor("Me tab is hittable") { me.exists && me.isHittable }
            me.tap()
            XCTAssertTrue(notificationsHeading.waitForExistence(timeout: 8))
            XCTAssertEqual(notificationsHeading.label, "Notifications")
            makeHittable(reminderSwitch, in: app)
            XCTAssertTrue(reminderSwitch.isHittable)
            XCTAssertEqual(reminderSwitch.label, "Bedtime reminders")
            XCTAssertLessThan(notificationsHeading.frame.maxY, reminderSwitch.frame.minY)
        }

        func checkWakeAlarm(_ phase: String) {
            let home = app.buttons["Home"]
            waitFor("\(phase): Home tab is hittable") { home.exists && home.isHittable }
            home.tap()
            let alarm = app.buttons["home.alarmToggle"]
            waitFor("\(phase): wake alarm remains enabled") { alarm.exists && (alarm.value as? String) == "On" }
            XCTAssertTrue(app.staticTexts[wakeTime].waitForExistence(timeout: 8), "\(phase): expected \(wakeTime)")
        }

        func expectPermissionMessage(_ message: String) {
            waitFor(message) { permissionMessage.exists && permissionMessage.label == message }
        }

        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.buttons["Weekly"].waitForExistence(timeout: 15), app.debugDescription)
        completeShowcaseOnboarding(in: app, isEntitled: true, fixtureWakeHour: wakeHour)
        // Persist the fixture through the current named-schedule path before testing Me.
        let wakeToggle = app.buttons["home.alarmToggle"]
        let feedback = app.descendants(matching: .any)["feedback.banner"].firstMatch
        makeHittable(wakeToggle, in: app)
        wakeToggle.tap()
        waitFor("Wake alarm saved Off during fixture setup") {
            feedback.exists && (feedback.value as? String) == "Tonight's alarm saved (off)"
        }
        makeHittable(wakeToggle, in: app)
        wakeToggle.tap()
        waitFor("Wake alarm saved On during fixture setup") {
            feedback.exists && (feedback.value as? String) == "Tonight's alarm saved"
        }
        app.buttons["Dismiss message"].tap()
        checkWakeAlarm("Initial setup")
        openMe()
        expectPermissionMessage(grantedMessage)
        expectSwitch(true, "Initially authorized")
        capture("01-on", app: app)
        reminderSwitch.tap()
        expectSwitch(false, "Tapped Off")

        app.terminate()
        app.launch()
        checkWakeAlarm("Relaunched Off")
        openMe()
        expectSwitch(false, "Relaunched Off")
        capture("02-off-persisted", app: app)
        reminderSwitch.tap()
        expectSwitch(true, "Tapped On")

        app.terminate()
        app.launch()
        checkWakeAlarm("Relaunched On")
        openMe()
        expectSwitch(true, "Relaunched On")
        reminderSwitch.tap()
        expectSwitch(false, "Saved Off before denying permission")

        app.terminate()
        try "denied".write(to: authorizationFile, atomically: true, encoding: .utf8)
        app.launch()
        openMe()
        expectSwitch(false, "Relaunched denied")
        expectPermissionMessage(deniedMessage)
        reminderSwitch.tap()
        waitFor("Denied toggle attempt finished") {
            feedback.exists && (feedback.value as? String) == denialFeedback
        }
        expectSwitch(false, "Denied toggle attempt")
        makeHittable(settingsButton, in: app)
        XCTAssertTrue(settingsButton.isHittable)
        XCTAssertTrue(permissionMessage.isHittable)
        capture("03-denied-settings", app: app)

        XCTAssertFalse(FileManager.default.fileExists(atPath: settingsLog.path))
        settingsButton.tap()
        let expectedURL = try XCTUnwrap(URL(string: UIApplication.openSettingsURLString))
        let expectedLog = expectedURL.absoluteString + "\n"
        waitFor("Settings opener recorded the request") { FileManager.default.fileExists(atPath: settingsLog.path) }
        XCTAssertEqual(try String(contentsOf: settingsLog, encoding: .utf8), expectedLog)

        XCUIDevice.shared.press(.home)
        waitFor("App entered the background") {
            app.state == .runningBackground || app.state == .runningBackgroundSuspended
        }
        try "authorized".write(to: authorizationFile, atomically: true, encoding: .utf8)
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 8))
        expectPermissionMessage(grantedMessage)
        XCTAssertFalse(settingsButton.exists)
        expectSwitch(false, "Refreshed in the foreground")
        makeHittable(reminderSwitch, in: app)
        capture("04-refreshed-off", app: app)
        waitFor("Obsolete denial feedback cleared after authorization") {
            !feedback.exists || (feedback.value as? String) != denialFeedback
        }
        reminderSwitch.tap()
        expectSwitch(true, "Explicitly enabled after permission grant")

        app.terminate()
        app.launch()
        checkWakeAlarm("Final relaunch")
        openMe()
        expectSwitch(true, "Persisted after permission grant")
        expectPermissionMessage(grantedMessage)
        let observedLog = try String(contentsOf: settingsLog, encoding: .utf8)
        XCTAssertEqual(observedLog, expectedLog)
        let settingsRequest = XCTAttachment(string: observedLog)
        settingsRequest.name = "settings-opens"
        settingsRequest.lifetime = .keepAlways
        add(settingsRequest)
    }
}
