import StoreKitTest
import UIKit
import XCTest

/// AUTH-2.1 retry hardening for the login entry: an extension on the
/// original suite, so the tests keep their class and selectors while both
/// files stay within the file length budget.
extension ApplicationLaunchUITests {
    /// Keep the same install and StoreKit history across Google A → B → C → A.
    /// Only A checks out. B must remain free even after requesting a restore.
    @MainActor
    func testThreeFreeAccountsShowPaywallOnSameInstallation() throws {
        let catalog = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "Products", withExtension: "storekit"))
        let session = try SKTestSession(contentsOf: catalog)
        session.resetToDefaultState()
        session.clearTransactions()
        session.disableDialogs = true
        defer { session.clearTransactions() }

        let directory = URL(filePath: "/tmp", directoryHint: .isDirectory).appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try "authorized".write(to: directory.appending(path: "authorization"), atomically: true, encoding: .utf8)

        let app = freshApplication()
        app.launchEnvironment["SPC_UI_TEST_AUTHENTICATED_USER_ID"] = UUID().uuidString
        app.launchEnvironment["SPC_UI_TEST_AUTH_SCENARIO"] = "configured_sequence"
        app.launchEnvironment["SPC_UI_TEST_AUTH_SEQUENCE"] = "user_a,user_b,user_c,user_a"
        app.launchEnvironment["SPC_UI_TEST_ME_REMINDER_DIRECTORY"] = directory.path
        app.launch()
        defer { app.terminate() }

        func tap(_ button: XCUIElement) {
            XCTAssertTrue(button.waitForExistence(timeout: 12), app.debugDescription)
            makeHittable(button, in: app)
            button.tap()
        }

        func showMe(expectLifetime: Bool) {
            XCTAssertTrue(app.otherElements["app.tab.shell"].waitForExistence(timeout: 15), app.debugDescription)
            XCTAssertFalse(app.staticTexts["onboarding.plan.title"].exists)
            tap(app.buttons["Me"])
            let status = expectLifetime ? "Lifetime Access" : "Free Plan"
            XCTAssertTrue(app.staticTexts[status].waitForExistence(timeout: 12), app.debugDescription)
            XCTAssertEqual(app.buttons["me.upgrade"].exists, !expectLifetime)
        }

        func logOut() {
            let logout = app.buttons["me.logOut"]
            XCTAssertTrue(waitForExistenceByScrolling(logout, in: app))
            tap(logout)
            tap(app.buttons.matching(NSPredicate(format: "label == 'Log Out' AND identifier != 'me.logOut'"))
                .firstMatch)
            XCTAssertTrue(app.staticTexts["Welcome back"].waitForExistence(timeout: 12))
        }

        tap(app.buttons["splash.continue"])
        for _ in 0 ..< 3 {
            tap(app.buttons["Build my sleep profile"])
        }
        for account in ["A", "B", "C"] {
            tap(app.buttons["authentication.google"])
            reachOnboardingPlan(in: app)
            let skip = app.buttons["onboardingPlan.skip"]
            XCTAssertTrue(skip.wait(for: \.isHittable, toEqual: true, timeout: 8))
            XCTAssertTrue(app.buttons["paywall.tier.annual"].waitForExistence(timeout: 8))
            XCTAssertFalse(app.otherElements["app.tab.shell"].exists)
            capture("new-free-account-\(account)-plan", app: app)

            if account == "A" {
                tap(app.buttons["paywall.tier.lifetime"])
                tap(app.buttons["onboarding.plan.continue"])
                XCTAssertTrue(app.staticTexts["onboarding.review.title"].waitForExistence(timeout: 8))
                XCTAssertTrue(session.allTransactions().isEmpty)
                tap(app.buttons["onboarding.review.confirm"])
            } else {
                if account == "B" {
                    tap(app.buttons["paywall.restore"])
                    XCTAssertTrue(
                        app.descendants(matching: .any)["paywall.errorMessage"].firstMatch
                            .waitForExistence(timeout: 12),
                        app.debugDescription
                    )
                    XCTAssertTrue(app.staticTexts["onboarding.plan.title"].exists)
                }
                tap(skip)
            }
            showMe(expectLifetime: account == "A")
            XCTAssertEqual(session.allTransactions().map(\.productIdentifier), [
                "app.sleepcompanion.spc.premium.lifetime",
            ])
            logOut()
        }

        tap(app.buttons["authentication.google"])
        showMe(expectLifetime: true)
        XCTAssertFalse(app.buttons["Weekly"].exists)
    }

    @MainActor
    func testAppleGoogleAppleThroughAppRoot() {
        let app = freshApplication()
        let logURL = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        app.launchEnvironment["SPC_UI_TEST_AUTHENTICATED_USER_ID"] = UUID().uuidString
        app.launchEnvironment["SPC_UI_TEST_AUTH_SCENARIO"] = "configured_sequence"
        app.launchEnvironment["SPC_UI_TEST_AUTH_SEQUENCE"] = "user_a,user_b,user_a"
        app.launchEnvironment["SPC_UI_TEST_AUTH_EXCHANGE_LOG"] = logURL.path
        app.launchEnvironment["SPC_UI_TEST_PREMIUM_ACTIVE"] = "1"
        app.launch()
        defer {
            app.terminate()
            try? FileManager.default.removeItem(at: logURL)
        }

        func tap(_ button: XCUIElement) {
            XCTAssertTrue(button.waitForExistence(timeout: 12))
            makeHittable(button, in: app)
            button.tap()
        }

        func showMe() {
            let dismiss = app.buttons["Dismiss message"].firstMatch
            if dismiss.exists, dismiss.isHittable {
                dismiss.tap()
            }
            tap(app.buttons["Me"])
        }

        func setMarkerAndLogOut(_ marker: String) {
            showMe()
            let edit = app.buttons["Edit Profile"]
            XCTAssertTrue(waitForExistenceByScrolling(edit, in: app))
            tap(edit)
            let name = app.textFields["profile.displayName"]
            tap(name)
            name.typeText(marker)
            tap(app.buttons["Save"])
            XCTAssertTrue(app.staticTexts["Hi, \(marker)"].firstMatch.waitForExistence(timeout: 8))
            let logout = app.buttons["me.logOut"]
            XCTAssertTrue(waitForExistenceByScrolling(logout, in: app))
            tap(logout)
            tap(app.buttons.matching(NSPredicate(format: "label == 'Log Out' AND identifier != 'me.logOut'"))
                .firstMatch)
            XCTAssertTrue(app.staticTexts["Welcome back"].waitForExistence(timeout: 12))
            XCTAssertFalse(app.staticTexts["Hi, \(marker)"].exists)
        }

        tap(app.buttons["splash.continue"])
        for _ in 0 ..< 3 {
            tap(app.buttons["Build my sleep profile"])
        }
        tap(app.buttons["authentication.apple"])
        completeShowcaseOnboarding(in: app, isEntitled: true)
        setMarkerAndLogOut("Switch Apple")
        tap(app.buttons["authentication.google"])
        XCTAssertTrue(app.buttons["Weekly"].waitForExistence(timeout: 12))
        XCTAssertFalse(app.staticTexts["Hi, Switch Apple"].exists)
        completeShowcaseOnboarding(in: app, isEntitled: true)
        setMarkerAndLogOut("Switch Google")
        tap(app.buttons["authentication.apple"])
        XCTAssertTrue(app.otherElements["app.tab.shell"].waitForExistence(timeout: 12))
        XCTAssertFalse(app.buttons["Weekly"].exists)
        showMe()
        XCTAssertTrue(app.staticTexts["Hi, Switch Apple"].firstMatch.waitForExistence(timeout: 8))
        XCTAssertFalse(app.staticTexts["Hi, Switch Google"].exists)
        waitForExchangeLog(["apple", "google", "apple"], at: logURL)
    }

    @MainActor
    func testNewStoreWithSurvivingIdentityRequiresSignIn() {
        checkNewStoreLaunch(survivingIdentity: true)
    }

    @MainActor
    func testNewStoreWithoutIdentityRequiresSignIn() {
        checkNewStoreLaunch(survivingIdentity: false)
    }

    @MainActor
    func testNewStoreWithSurvivingIdentityRequiresSignInAtAX3XL() {
        checkNewStoreLaunch(survivingIdentity: true, largeText: true)
    }

    @MainActor
    func testNewStoreWithoutIdentityRequiresSignInAtAX3XL() {
        checkNewStoreLaunch(survivingIdentity: false, largeText: true)
    }

    @MainActor
    private func checkNewStoreLaunch(survivingIdentity: Bool, largeText: Bool = false) {
        let arguments = largeText ? [
            "-UIPreferredContentSizeCategoryName", UIContentSizeCategory.accessibilityExtraExtraExtraLarge.rawValue,
        ] : []
        let size = largeText ? "ax3xl" : "default"
        let logURL = FileManager.default.temporaryDirectory
            .appending(path: "new-store-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: logURL) }
        let app = freshApplication(arguments: arguments)
        let chosenID = UUID().uuidString
        // Both scenarios use isolated storage. configured_sequence discards the initial
        // identity, while sequence retains a previous Google user without seeding a profile.
        app.launchEnvironment["SPC_UI_TEST_AUTHENTICATED_USER_ID"] = UUID().uuidString
        app.launchEnvironment["SPC_UI_TEST_AUTH_SCENARIO"] = survivingIdentity ? "sequence" : "configured_sequence"
        app.launchEnvironment["SPC_UI_TEST_AUTH_INITIAL_PROVIDER"] = "google"
        app.launchEnvironment["SPC_UI_TEST_AUTH_USER_B"] = chosenID
        app.launchEnvironment["SPC_UI_TEST_AUTH_SEQUENCE"] = "cancel,user_b"
        app.launchEnvironment["SPC_UI_TEST_AUTH_EXCHANGE_LOG"] = logURL.path
        app.launchEnvironment["SPC_UI_TEST_PREMIUM_ACTIVE"] = "0"
        app.launch()
        defer { app.terminate() }

        let splash = app.buttons["splash.continue"]
        XCTAssertTrue(splash.waitForExistence(timeout: 15))
        makeHittable(splash, in: app)
        splash.tap()
        for title in ["Wake up gently!", "Support when you\nneed it most.", "A familiar voice\nguiding to calmness"] {
            XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 8))
            let next = app.buttons["Build my sleep profile"]
            makeHittable(next, in: app)
            next.tap()
        }
        XCTAssertTrue(app.staticTexts["Welcome"].waitForExistence(timeout: 8))
        let google = app.buttons["authentication.google"]
        let apple = app.buttons["authentication.apple"]
        let weekly = app.buttons["Weekly"]
        XCTAssertTrue(apple.exists)
        XCTAssertFalse(weekly.exists)
        waitForExchangeLog([], at: logURL)
        makeHittable(google, in: app)
        google.tap()
        let cancelled = app.staticTexts["Sign-in was cancelled. Try again when you're ready."]
        XCTAssertTrue(cancelled.waitForExistence(timeout: 8))
        XCTAssertTrue(google.isEnabled && apple.isEnabled)
        capture("new-store-cancel-\(size)", app: app)
        XCTAssertFalse(weekly.exists)
        waitForExchangeLog(["google"], at: logURL)
        makeHittable(apple, in: app)
        apple.tap()
        XCTAssertTrue(weekly.waitForExistence(timeout: 12))
        waitForExchangeLog(["google", "apple"], at: logURL)
        makeHittable(weekly, in: app)
        capture("new-store-question-\(size)", app: app)
        weekly.tap()
        let secondQuestion = app.buttons["I lie awake scared for a while"]
        XCTAssertTrue(secondQuestion.waitForExistence(timeout: 8))
        app.terminate()

        // Ordinary relaunch uses the accepted Apple identity and the same local draft.
        // Leave profile seeding off so a missing or incorrectly bound profile fails.
        app.launchEnvironment["SPC_UI_TEST_AUTH_SCENARIO"] = "sequence"
        app.launchEnvironment["SPC_UI_TEST_AUTHENTICATED_USER_ID"] = chosenID
        app.launchEnvironment["SPC_UI_TEST_AUTH_INITIAL_PROVIDER"] = "apple"
        app.launch()
        XCTAssertTrue(secondQuestion.waitForExistence(timeout: 15))
        XCTAssertFalse(splash.exists)
        waitForExchangeLog(["google", "apple"], at: logURL)
    }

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
        // Establish the fixed layout on the first launch after the unit-test host exits.
        // Use a separate process and store for the accessibility launch.
        let title = "Wake up gently!"
        let compact = launchIntroduction(size: .large)
        XCTAssertTrue(compact.staticTexts[title].waitForExistence(timeout: 5))
        XCTAssertFalse(compact.scrollViews.containing(.staticText, identifier: title).firstMatch.exists)
        let compactHeight = compact.staticTexts[title].frame.height
        XCTAssertGreaterThan(compactHeight, 0)
        capture("introduction-default", app: compact)
        compact.terminate()
        XCTAssertTrue(compact.wait(for: .notRunning, timeout: 5))

        let app = launchIntroduction(size: .accessibilityExtraExtraExtraLarge)
        defer { app.terminate() }
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 5))
        let scroller = app.scrollViews.containing(.staticText, identifier: title).firstMatch
        XCTAssertTrue(scroller.waitForExistence(timeout: 5))
        XCTAssertGreaterThan(app.staticTexts[title].frame.height, compactHeight)
        capture("introduction-ax3xl", app: app)
        let buildProfileAction = app.buttons["Build my sleep profile"]
        XCTAssertTrue(buildProfileAction.waitForExistence(timeout: 5))
        makeHittable(buildProfileAction, in: app)
        capture("introduction-action-ax3xl", app: app)
    }

    @MainActor
    private func launchIntroduction(size: UIContentSizeCategory) -> XCUIApplication {
        let app = freshApplication(
            arguments: [
                "-UIPreferredContentSizeCategoryName",
                size.rawValue,
                "-AppleInterfaceStyle",
                "Dark",
                "-UIAccessibilityReduceMotionEnabled",
                "YES",
            ]
        )
        if size == .accessibilityExtraExtraExtraLarge {
            app.launchEnvironment["SPC_UI_TEST_REQUIRE_AX3XL_LAYOUT"] = "1"
        }
        app.launch()

        let splashAction = app.buttons["splash.continue"]
        XCTAssertTrue(splashAction.waitForExistence(timeout: 8))
        makeHittable(splashAction, in: app)
        splashAction.tap()
        return app
    }

    @MainActor
    func launchFreshRetryScenario(sequence: String, logURL: URL) -> XCUIApplication {
        let app = freshApplication()
        app.launchEnvironment["SPC_DISABLE_AUTH_CONFIGURATION"] = "0"
        // Select isolated preferences. configured_sequence discards this identity at launch.
        app.launchEnvironment["SPC_UI_TEST_AUTHENTICATED_USER_ID"] = UUID().uuidString
        app.launchEnvironment["SPC_UI_TEST_AUTH_SCENARIO"] = "configured_sequence"
        app.launchEnvironment["SPC_UI_TEST_AUTH_SEQUENCE"] = sequence
        app.launchEnvironment["SPC_UI_TEST_AUTH_EXCHANGE_LOG"] = logURL.path
        XCTAssertNil(app.launchEnvironment["SPC_UI_TEST_SEED_LINKED_PROFILE"])
        app.launch()

        XCTAssertTrue(app.buttons["splash.continue"].waitForExistence(timeout: 8))
        app.buttons["splash.continue"].tap()
        let buildProfileButton = app.buttons["Build my sleep profile"]
        for title in ["Wake up gently!", "Support when you\nneed it most.", "A familiar voice\nguiding to calmness"] {
            XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 5))
            XCTAssertTrue(buildProfileButton.waitForExistence(timeout: 5))
            buildProfileButton.tap()
        }
        XCTAssertTrue(app.staticTexts["Welcome"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["Weekly"].exists)
        waitForExchangeLog([], at: logURL)
        return app
    }

    @MainActor
    func testAuth2FreshProcessingAndRapidTapSingleExchange() {
        let logURL = FileManager.default.temporaryDirectory
            .appending(path: "auth2-rapid-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: logURL) }

        let app = launchFreshRetryScenario(sequence: "delay:8000:offline,offline,user_a", logURL: logURL)
        defer { app.terminate() }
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
        capture("rapid-offline-retry", app: app)
        google.tap()
        XCTAssertTrue(app.buttons["Weekly"].waitForExistence(timeout: 12), app.debugDescription)
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == 'Weekly'")).count, 1)
        XCTAssertFalse(app.buttons["Start trial"].exists)
        XCTAssertFalse(app.staticTexts["Paywall"].exists)
        waitForExchangeLog(["google", "google", "google"], at: logURL)
        capture("rapid-question-one", app: app)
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
