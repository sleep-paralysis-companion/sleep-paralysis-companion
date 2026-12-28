import XCTest

/// AUTH-2.2.1 UI verification for ordinary locked startup and neutral locked
/// cleanup-record read, confirming exact rendered copy, absence of duplicate
/// dismissible banners, 44 pt targets, and working retry recovery.
extension ApplicationLaunchUITests {
    @MainActor
    func testLockedStartupShowsUnlockGuidanceAndRetriesCleanly() {
        let app = authenticatedApplication(premiumActive: false)
        app.launchEnvironment["SPC_UI_TEST_AUTH_SCENARIO"] = "locked_restore"
        app.launch()
        defer { app.terminate() }

        let heading = app.staticTexts["Protected session is locked"]
        XCTAssertTrue(heading.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(
            app.staticTexts[
                "Your protected session is temporarily locked. Unlock your device and tap Try again."
            ].exists
        )
        XCTAssertFalse(app.staticTexts["Local data needs attention"].exists)
        XCTAssertFalse(app.buttons["Dismiss message"].exists)

        let retry = app.buttons["recoverableError.retry"]
        XCTAssertTrue(retry.exists)
        XCTAssertGreaterThanOrEqual(retry.frame.height, 44)
        capture("auth221-locked-startup", app: app)

        retry.tap()
        XCTAssertTrue(app.buttons["Weekly"].waitForExistence(timeout: 10), app.debugDescription)
    }

    @MainActor
    func testLockedCleanupRecordReadShowsNeutralCopyAndRetriesCleanly() {
        let app = freshApplication()
        app.launchEnvironment["SPC_UI_TEST_AUTH_SCENARIO"] = "locked_cleanup_read"
        app.launch()
        defer { app.terminate() }

        let heading = app.staticTexts["Device storage is locked"]
        XCTAssertTrue(heading.waitForExistence(timeout: 10), app.debugDescription)
        let neutralCopy = "Protected storage could not be read, so your account state could not be checked. " +
            "Unlock your device and try again. Nothing was changed."
        let copyElement = app.staticTexts
            .matching(NSPredicate(format: "label == %@", neutralCopy))
            .firstMatch
        XCTAssertTrue(copyElement.exists)
        XCTAssertFalse(app.staticTexts["Local deletion is unfinished"].exists)
        XCTAssertFalse(app.staticTexts["Local data needs attention"].exists)
        XCTAssertFalse(app.buttons["Dismiss message"].exists)

        let retry = app.buttons["recoverableError.retry"]
        XCTAssertTrue(retry.exists)
        XCTAssertGreaterThanOrEqual(retry.frame.height, 44)
        capture("auth221-locked-cleanup-read", app: app)

        retry.tap()
        XCTAssertTrue(app.buttons["splash.continue"].waitForExistence(timeout: 10), app.debugDescription)
    }
}
