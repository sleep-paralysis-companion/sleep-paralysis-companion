import UIKit
import XCTest

/// AUTH-2.2 UI checks for pending local-deletion recovery, in-flight
/// backgrounding, and real AX3XL + increased-contrast mismatch verification.
extension ApplicationLaunchUITests {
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

        XCTAssertTrue(app.staticTexts["Welcome"].waitForExistence(timeout: 8))
        XCTAssertTrue(
            app.staticTexts["Continue with Apple or Google to sign in or create an account."].exists
        )
        XCTAssertTrue(app.buttons["authentication.google"].exists)
        XCTAssertTrue(app.buttons["authentication.apple"].exists)
        XCTAssertTrue(app.links["authentication.terms"].exists || app.buttons["authentication.terms"].exists)
        XCTAssertTrue(app.links["authentication.privacy"].exists || app.buttons["authentication.privacy"].exists)
        XCTAssertFalse(app.buttons["authentication.createAccount"].exists)
        XCTAssertFalse(app.buttons["authentication.goToLogin"].exists)
        XCTAssertFalse(app.buttons["authentication.goToCreateAccount"].exists)
        XCTAssertFalse(app.textFields["authentication.fullName"].exists)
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
    func testPendingDeletionRecoveryIncompleteBusyRelaunchAndSplash() {
        let namespace = "ui-auth22-del-\(UUID().uuidString)"
        let userA = "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA"
        let stateFile = FileManager.default.temporaryDirectory
            .appending(path: "auth22-del-state-\(UUID().uuidString).json")
        let logURL = FileManager.default.temporaryDirectory
            .appending(path: "auth22-del-log-\(UUID().uuidString).txt")
        defer {
            try? FileManager.default.removeItem(at: stateFile)
            try? FileManager.default.removeItem(at: logURL)
        }

        let app = authenticatedApplication(namespace: namespace, userID: userA, premiumActive: true)
        app.launchEnvironment["SPC_UI_TEST_AUTH_SCENARIO"] = "sequence"
        app.launchEnvironment["SPC_UI_TEST_AUTH_INITIAL_PROVIDER"] = "google"
        app.launchEnvironment["SPC_UI_TEST_DELETION_STATE_FILE"] = stateFile.path
        app.launchEnvironment["SPC_UI_TEST_DELETION_CLEAR_SEQUENCE"] = "fail,delay:3500:succeed"
        app.launchEnvironment["SPC_UI_TEST_DELETION_LOG"] = logURL.path
        app.launch()

        XCTAssertTrue(app.buttons["Weekly"].waitForExistence(timeout: 15))
        completeShowcaseOnboarding(in: app, isEntitled: true)
        XCTAssertTrue(app.buttons["home.manualEpisode"].waitForExistence(timeout: 12))

        // Me -> Data and privacy -> Delete all local app data -> confirm
        let meTab = app.buttons["Me"]
        makeHittable(meTab, in: app)
        meTab.tap()
        let dataPrivacy = app.buttons["me.row.privacyData"]
        XCTAssertTrue(waitForExistenceByScrolling(dataPrivacy, in: app))
        makeHittable(dataPrivacy, in: app)
        dataPrivacy.tap()
        let deleteRow = app.buttons["Delete all local app data"]
        XCTAssertTrue(waitForExistenceByScrolling(deleteRow, in: app))
        makeHittable(deleteRow, in: app)
        deleteRow.tap()
        let confirmDelete = app.buttons["Delete local data"]
        XCTAssertTrue(confirmDelete.waitForExistence(timeout: 5), app.debugDescription)
        confirmDelete.tap()

        // Truthful incomplete-deletion state, no generic DB-open copy, no Home.
        let incompleteHeading = app.staticTexts["Local deletion is unfinished"]
        XCTAssertTrue(incompleteHeading.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(app.staticTexts["Local data needs attention"].exists)
        XCTAssertFalse(app.buttons["home.manualEpisode"].exists)
        XCTAssertFalse(app.buttons["Dismiss"].exists)
        XCTAssertFalse(
            app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'AAAAAAAA'")).firstMatch.exists
        )
        let retryButton = app.buttons["recoverableError.retry"]
        XCTAssertTrue(retryButton.exists)
        XCTAssertGreaterThanOrEqual(retryButton.frame.height, 44)
        capture("auth22-deletion-incomplete", app: app)
        app.terminate()

        // Relaunch over the same protected deletion state file: stays fail-closed.
        let relaunched = authenticatedApplication(namespace: namespace, userID: userA, premiumActive: true)
        relaunched.launchEnvironment["SPC_UI_TEST_AUTH_SCENARIO"] = "sequence"
        relaunched.launchEnvironment["SPC_UI_TEST_AUTH_INITIAL_PROVIDER"] = "google"
        relaunched.launchEnvironment["SPC_UI_TEST_DELETION_STATE_FILE"] = stateFile.path
        relaunched.launchEnvironment["SPC_UI_TEST_DELETION_CLEAR_SEQUENCE"] = "delay:3500:succeed"
        relaunched.launchEnvironment["SPC_UI_TEST_DELETION_LOG"] = logURL.path
        relaunched.launch()
        defer { relaunched.terminate() }

        XCTAssertTrue(relaunched.staticTexts["Local deletion is unfinished"].waitForExistence(timeout: 10))
        let relaunchedRetry = relaunched.buttons["recoverableError.retry"]
        XCTAssertTrue(relaunchedRetry.waitForExistence(timeout: 5))
        relaunchedRetry.tap()

        // Busy state while cleanup is held; rapid extra tap must be ignored.
        XCTAssertTrue(relaunched.staticTexts["Finishing local deletion"].waitForExistence(timeout: 5))
        waitForDisabled(relaunched.buttons["recoverableError.retry"])
        XCTAssertTrue(relaunched.activityIndicators["recoverableError.busy"].exists ||
            relaunched.otherElements["recoverableError.busy"].exists ||
            relaunched.staticTexts["Finishing local deletion"].exists)
        capture("auth22-deletion-busy", app: relaunched)
        relaunched.buttons["recoverableError.retry"]
            .coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .tap()

        // Completes cleanly to Splash with zero duplicate retry invocation.
        XCTAssertTrue(relaunched.buttons["splash.continue"].waitForExistence(timeout: 12))
        capture("auth22-deletion-recovered", app: relaunched)
        let log = (try? String(contentsOf: logURL, encoding: .utf8))?
            .split(separator: "\n")
            .map(String.init) ?? []
        XCTAssertEqual(log, ["clear", "clear"])
    }

    @MainActor
    func testAuth2InFlightExchangeSurvivesBackgroundAndForeground() {
        let logURL = FileManager.default.temporaryDirectory
            .appending(path: "auth22-inflight-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: logURL) }

        let app = freshApplication()
        app.launchEnvironment["SPC_DISABLE_AUTH_CONFIGURATION"] = "0"
        app.launchEnvironment["SPC_UI_TEST_AUTH_SCENARIO"] = "configured_sequence"
        app.launchEnvironment["SPC_UI_TEST_AUTH_SEQUENCE"] = "delay:5000:offline,user_a"
        app.launchEnvironment["SPC_UI_TEST_AUTH_EXCHANGE_LOG"] = logURL.path
        app.launch()
        defer { app.terminate() }

        XCTAssertTrue(app.buttons["splash.continue"].waitForExistence(timeout: 8))
        app.buttons["splash.continue"].tap()
        let buildProfileButton = app.buttons["Build my sleep profile"]
        for _ in 0 ..< 3 {
            XCTAssertTrue(buildProfileButton.waitForExistence(timeout: 5))
            buildProfileButton.tap()
        }
        XCTAssertTrue(app.staticTexts["Welcome"].waitForExistence(timeout: 8))

        let google = app.buttons["authentication.google"]
        google.tap()
        XCTAssertTrue(app.buttons["Signing in with Google…"].waitForExistence(timeout: 3))
        waitForDisabled(google)

        // Background WHILE the controlled exchange is genuinely outstanding.
        XCUIDevice.shared.press(.home)
        app.activate()

        let offlineMessage = "Network connection is unavailable. Check your connection and try again."
        XCTAssertTrue(app.staticTexts[offlineMessage].waitForExistence(timeout: 12))
        XCTAssertTrue(google.isEnabled)
        waitForExchangeLog(["google"], at: logURL)

        google.tap()
        XCTAssertTrue(app.buttons["Weekly"].waitForExistence(timeout: 12))
        waitForExchangeLog(["google", "google"], at: logURL)
    }

    @MainActor
    func testAuth2AX3XLIncreasedContrastLongestMismatchAndPolicyLinks() {
        let namespace = "ui-auth22-ax3xl-\(UUID().uuidString)"
        let userA = "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA"
        // Seed saved profile for A cleanly first so the second launch starts
        // directly on the returning-account login screen under AX3XL + contrast.
        let seedApp = authenticatedApplication(namespace: namespace, userID: userA, premiumActive: true)
        seedApp.launchEnvironment["SPC_UI_TEST_AUTH_SCENARIO"] = "sequence"
        seedApp.launchEnvironment["SPC_UI_TEST_AUTH_INITIAL_PROVIDER"] = "google"
        seedApp.launch()
        XCTAssertTrue(seedApp.buttons["Weekly"].waitForExistence(timeout: 15))
        seedApp.terminate()

        let app = authenticatedApplication(namespace: namespace, userID: userA, premiumActive: true)
        app.launchEnvironment["SPC_UI_TEST_AUTH_SCENARIO"] = "expired"
        app.launchEnvironment["SPC_UI_TEST_AUTH_INITIAL_PROVIDER"] = "google"
        app.launchEnvironment["SPC_UI_TEST_AUTH_SEQUENCE"] = "user_b"
        app.launch()
        defer { app.terminate() }

        XCTAssertTrue(app.staticTexts["Welcome back"].waitForExistence(timeout: 10), app.debugDescription)
        let google = app.buttons["authentication.google"]
        makeHittable(google, in: app)
        google.tap()

        let mismatchText = "This iPhone has data saved for another account. " +
            "Sign in with the account you used here before."
        let mismatch = app.staticTexts[mismatchText].firstMatch
        XCTAssertTrue(mismatch.waitForExistence(timeout: 8), app.debugDescription)
        capture("auth22-ax3xl-contrast-mismatch", app: app)

        let terms = app.links["authentication.terms"].exists
            ? app.links["authentication.terms"]
            : app.buttons["authentication.terms"]
        makeHittable(terms, in: app)
        XCTAssertTrue(terms.isHittable)

        let privacy = app.links["authentication.privacy"].exists
            ? app.links["authentication.privacy"]
            : app.buttons["authentication.privacy"]
        makeHittable(privacy, in: app)
        XCTAssertTrue(privacy.isHittable)
        capture("auth22-ax3xl-contrast-policies", app: app)
    }
}
