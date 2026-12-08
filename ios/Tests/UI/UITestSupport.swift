import XCTest

protocol SPCUITestHelper {}

extension SPCUITestHelper where Self: XCTestCase {
    @MainActor
    func freshApplication(arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["SPC_LOCAL_STORE_NAMESPACE"] = UUID().uuidString
        app.launchEnvironment["SPC_DISABLE_AUTH_CONFIGURATION"] = "1"
        app.launchArguments += arguments
        return app
    }

    @MainActor
    func authenticatedApplication(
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
    func dismissPaywallIfPresent(in app: XCUIApplication) {
        let dismissButton = app.buttons["paywall.dismiss"]
        if dismissButton.waitForExistence(timeout: 3) {
            dismissButton.tap()
        }
    }

    @MainActor
    func captureRoute(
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
    func captureCatalogRoute(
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
    func makeHittable(_ element: XCUIElement, in app: XCUIApplication) {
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
    func waitForExistenceByScrolling(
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
    func swipeUp(in app: XCUIApplication) {
        let scrollView = app.scrollViews.firstMatch
        if scrollView.exists {
            scrollView.swipeUp()
        } else {
            app.swipeUp()
        }
    }

    @MainActor
    func acceptNotificationPermissionIfNeeded() {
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
    func ensureEndSessionButtonVisible(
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
    func capture(_ name: String, app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
