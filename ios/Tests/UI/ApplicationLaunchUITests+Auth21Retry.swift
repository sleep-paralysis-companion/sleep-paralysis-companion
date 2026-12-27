import UIKit
import XCTest

/// AUTH-2.1 retry hardening for the login entry: an extension on the
/// original suite, so the tests keep their class and selectors while both
/// files stay within the file length budget.
extension ApplicationLaunchUITests {
    @MainActor
    func testAuth2AccessibilityAndAppearanceSnapshots() {
        let cases: [(String, [String])] = [
            ("after-ax3xl-fresh", [
                "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityExtraExtraExtraLarge",
                "-UIAccessibilityReduceMotionEnabled", "YES",
            ]),
            ("after-high-contrast", ["-UIAccessibilityDarkerSystemColorsEnabled", "YES"]),
            ("after-rtl", [
                "-AppleLanguages", "(ar)",
                "-AppleLocale", "ar_SA",
                "-AppleTextDirection", "YES",
                "-NSForceRightToLeftWritingDirection", "YES",
            ]),
            ("after-light-mode", ["-AppleInterfaceStyle", "Light"]),
        ]
        for (name, args) in cases {
            let app = freshApplication(arguments: args)
            app.launch()
            // A cold simulator can still be preparing the local store when launch returns.
            let preparation = app.activityIndicators["Preparing your private setup"]
            XCTAssertTrue(preparation.waitForNonExistence(timeout: 15), name)
            XCTAssertTrue(app.buttons["splash.continue"].waitForExistence(timeout: 8))
            makeHittable(app.buttons["splash.continue"], in: app)
            app.buttons["splash.continue"].tap()
            let skip = app.buttons.matching(NSPredicate(format: "label == 'Skip'")).firstMatch
            if skip.waitForExistence(timeout: 5), skip.isHittable {
                skip.tap()
            } else {
                let build = app.buttons["Build my sleep profile"]
                for _ in 0 ..< 3 {
                    XCTAssertTrue(build.waitForExistence(timeout: 5))
                    makeHittable(build, in: app)
                    build.tap()
                }
            }
            let heading = app.staticTexts["Welcome"]
            XCTAssertTrue(heading.waitForExistence(timeout: 8), "\(name): \(app.debugDescription)")
            let google = app.buttons["authentication.google"]
            let apple = app.buttons["authentication.apple"]
            makeHittable(google, in: app)
            XCTAssertGreaterThanOrEqual(google.frame.height, 44, name)
            XCTAssertGreaterThanOrEqual(apple.frame.height, 44, name)
            XCTAssertLessThan(heading.frame.minY, google.frame.minY, name)
            let terms = app.links["authentication.terms"].exists
                ? app.links["authentication.terms"]
                : app.buttons["authentication.terms"]
            makeHittable(terms, in: app)
            XCTAssertTrue(terms.isHittable, name)
            // Retry stays usable: an unconfigured tap explains, then all
            // four controls remain reachable in turn without opening links.
            google.tap()
            XCTAssertTrue(
                app.staticTexts["Provider sign-in will be available once configuration is complete."]
                    .waitForExistence(timeout: 3),
                name
            )
            XCTAssertTrue(google.isEnabled, name)
            XCTAssertTrue(apple.isEnabled, name)
            makeHittable(google, in: app)
            XCTAssertTrue(google.isHittable, name)
            makeHittable(apple, in: app)
            XCTAssertTrue(apple.isHittable, name)
            let privacy = app.links["authentication.privacy"].exists
                ? app.links["authentication.privacy"]
                : app.buttons["authentication.privacy"]
            makeHittable(privacy, in: app)
            XCTAssertTrue(privacy.isHittable, name)
            capture(name, app: app)
            app.terminate()
        }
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
    func testAuth2FreshProcessingAndRapidTapSingleExchange() {
        let logURL = FileManager.default.temporaryDirectory
            .appending(path: "auth2-rapid-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: logURL) }

        let app = freshApplication()
        app.launchEnvironment["SPC_DISABLE_AUTH_CONFIGURATION"] = "0"
        app.launchEnvironment["SPC_UI_TEST_AUTH_SCENARIO"] = "configured_sequence"
        app.launchEnvironment["SPC_UI_TEST_AUTH_SEQUENCE"] = "delay:8000:offline,offline,user_a"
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
        capture("after-fresh", app: app)

        // First tap starts the held exchange; the processing label proves
        // the tap landed before the extra input below.
        let google = app.buttons["authentication.google"]
        let apple = app.buttons["authentication.apple"]
        let offlineMessage = "Network connection is unavailable. Check your connection and try again."
        google.tap()
        XCTAssertTrue(app.buttons["Signing in with Google…"].waitForExistence(timeout: 3))
        // Prove the disable committed before the extra input lands, so a
        // later single exchange cannot be explained by a lost tap race.
        waitForDisabled(app.buttons["authentication.google"])
        waitForDisabled(app.buttons["authentication.apple"])
        capture("after-processing", app: app)

        // Real same- and mixed-provider taps while the first exchange is
        // held: coordinate taps deliver even though both buttons are
        // disabled, and the view must ignore them without starting
        // another exchange.
        let center = CGVector(dx: 0.5, dy: 0.5)
        apple.coordinate(withNormalizedOffset: center).tap()
        google.coordinate(withNormalizedOffset: center).tap()
        waitForDisabled(app.buttons["authentication.google"])
        waitForDisabled(app.buttons["authentication.apple"])
        XCTAssertTrue(app.staticTexts[offlineMessage].waitForExistence(timeout: 8))
        XCTAssertTrue(google.isEnabled)
        XCTAssertTrue(apple.isEnabled)
        waitForExchangeLog(["google"], at: logURL)

        // An immediate identical repeat fails the same way without a hold.
        google.tap()
        waitForExchangeLog(["google", "google"], at: logURL)
        XCTAssertTrue(app.staticTexts[offlineMessage].waitForExistence(timeout: 8))
        XCTAssertTrue(google.isEnabled)
        XCTAssertTrue(apple.isEnabled)

        // Background and foreground during retry keeps the entry usable.
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(app.staticTexts[offlineMessage].waitForExistence(timeout: 8))
        XCTAssertTrue(google.isEnabled)

        // A fresh retry then succeeds with exactly one exchange per tap:
        // no double navigation and no paywall on the way to onboarding.
        google.tap()
        XCTAssertTrue(app.buttons["Weekly"].waitForExistence(timeout: 12), app.debugDescription)
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == 'Weekly'")).count, 1)
        XCTAssertFalse(app.buttons["Start trial"].exists)
        XCTAssertFalse(app.staticTexts["Paywall"].exists)
        waitForExchangeLog(["google", "google", "google"], at: logURL)
    }

    /// Bounded wait for a control to report disabled: the accessibility
    /// snapshot can lag the rendered pixels on slower devices, so an
    /// instant assertion would mistake a stale snapshot for a stuck
    /// control. A genuinely stuck control still fails at the timeout.
    @MainActor
    func waitForDisabled(
        _ element: XCUIElement,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for _ in 0 ..< 30 {
            if !element.isEnabled {
                return
            }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        }
        XCTAssertFalse(element.isEnabled, file: file, line: line)
    }

    /// Bounded completion for the debug-only exchange log: polls briefly
    /// so a late-arriving exchange can still satisfy the assertion without
    /// sleeping a fixed duration on the green path.
    @MainActor
    func waitForExchangeLog(
        _ expected: [String],
        at logURL: URL,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for _ in 0 ..< 100 {
            let current = (try? String(contentsOf: logURL, encoding: .utf8))?
                .split(separator: "\n")
                .map(String.init) ?? []
            if current == expected {
                return
            }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        }
        let current = (try? String(contentsOf: logURL, encoding: .utf8))?
            .split(separator: "\n")
            .map(String.init) ?? []
        XCTAssertEqual(current, expected, file: file, line: line)
    }
}
