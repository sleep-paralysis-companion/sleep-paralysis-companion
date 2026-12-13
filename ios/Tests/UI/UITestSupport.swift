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
        premiumActive: Bool? = nil,
        subscriptionFixture: String? = nil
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
        if let premiumActive {
            app.launchEnvironment["SPC_UI_TEST_PREMIUM_ACTIVE"] = premiumActive ? "1" : "0"
        }
        if let subscriptionFixture {
            app.launchEnvironment["SPC_UI_TEST_SUBSCRIPTION_FIXTURE"] = subscriptionFixture
        }
        return app
    }

    @MainActor
    func captureRoute(
        _ route: String,
        name: String,
        namespace: String,
        userID: String,
        premiumActive: Bool? = nil,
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
        let tabs = app.buttons.matching(NSPredicate(format: "identifier == 'app.tab.shell' AND label IN %@", [
            "Sleep", "Home", "Me",
        ]))
        for _ in 0 ..< 8 {
            guard element.exists else {
                swipeUp(in: app)
                continue
            }
            let name = element.identifier.isEmpty ? element.label : element.identifier
            let container = app.scrollViews.containing(element.elementType, identifier: name).firstMatch
            let scrollsWithContent = container.exists
            if !scrollsWithContent, element.isHittable {
                return
            }
            var viewport = scrollsWithContent ? container.frame.intersection(app.frame) : app.frame
            if scrollsWithContent,
               let tabTop = tabs.allElementsBoundByIndex.filter(\.isHittable).map(\.frame.minY).min(),
               tabTop > viewport.minY, tabTop < viewport.maxY
            {
                viewport.size.height = tabTop - viewport.minY
            }

            let frame = element.frame
            let above = !frame.isEmpty && frame.minY < viewport.minY
            let below = !frame.isEmpty && frame.maxY > viewport.maxY
            if element.isHittable, !above, !below {
                return
            }
            let fallback = app.scrollViews.firstMatch
            let swipeTarget = scrollsWithContent ? container : (fallback.exists ? fallback : app)
            if above, !below {
                swipeTarget.swipeDown()
            } else {
                swipeTarget.swipeUp()
            }
        }
        XCTFail("Could not bring \(element) fully into the visible viewport. \(app.debugDescription)")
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
    func reachOnboardingPlan(in app: XCUIApplication) {
        let weekly = app.buttons["Weekly"]
        XCTAssertTrue(weekly.waitForExistence(timeout: 15), app.debugDescription)
        weekly.tap()
        let scared = app.buttons["I lie awake scared for a while"]
        XCTAssertTrue(scared.waitForExistence(timeout: 8))
        scared.tap()
        let alone = app.buttons["No – I go through this alone"]
        XCTAssertTrue(alone.waitForExistence(timeout: 8))
        alone.tap()

        XCTAssertTrue(app.buttons["comfortVoice.skip"].waitForExistence(timeout: 8))
        app.buttons["comfortVoice.skip"].tap()
        let continueButton = app.buttons["Continue to comfort audio"]
        XCTAssertTrue(continueButton.waitForExistence(timeout: 8))
        continueButton.tap()

        let saveSchedule = app.buttons["schedule.save"]
        XCTAssertTrue(saveSchedule.waitForExistence(timeout: 8))
        if !saveSchedule.isHittable {
            makeHittable(saveSchedule, in: app)
        }
        saveSchedule.tap()
        acceptNotificationPermissionIfNeeded()
        XCTAssertTrue(app.staticTexts["onboarding.plan.title"].waitForExistence(timeout: 8))
    }

    @MainActor
    func capture(_ name: String, app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
