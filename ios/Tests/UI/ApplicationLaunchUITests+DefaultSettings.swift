import UIKit
import XCTest

extension ApplicationLaunchUITests {
    @MainActor
    func testB52FPhoneKeyboardDonePreservesUnsavedDraft() throws {
        let namespace = "ui-b52f-\(UUID().uuidString)"
        let directory = URL(filePath: "/tmp", directoryHint: .isDirectory).appending(path: namespace)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try "authorized".write(to: directory.appending(path: "authorization"), atomically: true, encoding: .utf8)
        let app = authenticatedApplication(namespace: namespace, premiumActive: true)
        app.launchEnvironment["SPC_DISABLE_AUTH_CONFIGURATION"] = "1"
        app.launchEnvironment["SPC_UI_TEST_ME_REMINDER_DIRECTORY"] = directory.path
        app.launch()
        defer { app.terminate() }
        let wakeHour = (Calendar.current.component(.hour, from: Date()) + 3) % 24
        completeShowcaseOnboarding(in: app, isEntitled: true, fixtureWakeHour: wakeHour)
        app.buttons["Me"].tap()
        let settings = app.buttons["Default Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 12))
        makeHittable(settings, in: app)
        settings.tap()
        let phone = app.textFields["settings.partnerPhoneNumber"]
        XCTAssertTrue(phone.waitForExistence(timeout: 8))
        phone.tap()
        phone.typeText("2025550199")
        app.buttons["settings.phoneKeyboardDone"].tap()
        let save = app.buttons["Save Preferences"]
        if app.buttons["settings.phoneKeyboardDone"].exists {
            app.buttons["settings.phoneKeyboardDone"].tap()
        }
        makeHittable(save, in: app)
        save.tap()
        XCTAssertTrue(app.staticTexts["Preferences saved."].waitForExistence(timeout: 5))
        app.scrollViews.firstMatch.swipeDown()
        makeHittable(phone, in: app)
        phone.tap()
        phone.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 10) + "2025550142")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        capture("b52f-phone-keyboard", app: app)
        let done = app.buttons["settings.phoneKeyboardDone"]
        guard done.waitForExistence(timeout: 5) else {
            XCTFail("Phone keyboard Done action is missing")
            return
        }
        done.tap()
        XCTAssertFalse(app.keyboards.firstMatch.waitForExistence(timeout: 2))
        XCTAssertEqual(phone.value as? String, "2025550142")
        capture("b52f-done-dismissed", app: app)
        app.navigationBars.firstMatch.buttons["Back"].tap()
        let discard = app.alerts.buttons["Discard Changes"]
        XCTAssertTrue(discard.waitForExistence(timeout: 5))
        discard.tap()
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        makeHittable(settings, in: app)
        settings.tap()
        XCTAssertTrue(phone.waitForExistence(timeout: 5))
        XCTAssertEqual(phone.value as? String, "2025550199")
    }

    @MainActor
    func testB52DDefaultSettingsSaveFeedback() throws {
        let namespace = "ui-b52d-\(UUID().uuidString)"
        let directory = URL(filePath: "/tmp", directoryHint: .isDirectory).appending(path: namespace)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try "authorized".write(to: directory.appending(path: "authorization"), atomically: true, encoding: .utf8)
        let app = authenticatedApplication(namespace: namespace, premiumActive: true)
        app.launchEnvironment["SPC_DISABLE_AUTH_CONFIGURATION"] = "1"
        app.launchEnvironment["SPC_UI_TEST_ME_REMINDER_DIRECTORY"] = directory.path
        app.launch()
        defer { app.terminate() }
        let wakeHour = (Calendar.current.component(.hour, from: Date()) + 3) % 24
        completeShowcaseOnboarding(in: app, isEntitled: true, fixtureWakeHour: wakeHour)
        app.buttons["Me"].tap()
        let settings = app.buttons["Default Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 12))
        makeHittable(settings, in: app)
        settings.tap()
        let phone = app.textFields["settings.partnerPhoneNumber"]
        XCTAssertTrue(phone.waitForExistence(timeout: 8))
        phone.tap()
        phone.typeText("123")
        let save = app.buttons["Save Preferences"]
        if app.buttons["settings.phoneKeyboardDone"].exists {
            app.buttons["settings.phoneKeyboardDone"].tap()
        }
        makeHittable(save, in: app)
        save.tap()
        XCTAssertTrue(app.staticTexts["Enter a valid phone number with 7 to 15 digits."].waitForExistence(timeout: 5))
        XCTAssertEqual(app.descendants(matching: .any)["feedback.banner"].label, "Important")
        capture("b52d-invalid-phone", app: app)
        app.scrollViews.firstMatch.swipeDown()
        makeHittable(phone, in: app)
        phone.tap()
        phone.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 3) + "2025550199")
        if app.buttons["settings.phoneKeyboardDone"].exists {
            app.buttons["settings.phoneKeyboardDone"].tap()
        }
        makeHittable(save, in: app)
        save.tap()
        XCTAssertTrue(app.staticTexts["Preferences saved."].waitForExistence(timeout: 5))
        XCTAssertEqual(app.descendants(matching: .any)["feedback.banner"].label, "Success")
        capture("b52d-success", app: app)
        app.navigationBars.firstMatch.buttons["Back"].tap()
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Preferences saved."].waitForExistence(timeout: 5))
        XCTAssertEqual(app.descendants(matching: .any)["feedback.banner"].label, "Success")
        capture("b52d1-success-after-back", app: app)
        app.buttons["Dismiss message"].tap()
        XCTAssertFalse(app.staticTexts["Preferences saved."].exists)
        makeHittable(settings, in: app)
        settings.tap()
        XCTAssertTrue(phone.waitForExistence(timeout: 5))
        makeHittable(phone, in: app)
        phone.tap()
        phone.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 10) + "123")
        if app.buttons["settings.phoneKeyboardDone"].exists {
            app.buttons["settings.phoneKeyboardDone"].tap()
        }
        makeHittable(save, in: app)
        save.tap()
        XCTAssertTrue(app.staticTexts["Enter a valid phone number with 7 to 15 digits."].waitForExistence(timeout: 5))
        XCTAssertEqual(app.descendants(matching: .any)["feedback.banner"].label, "Important")
        capture("b52d1-later-error", app: app)
    }

    @MainActor
    func testB52CDefaultSettingsRowTap() {
        let app = authenticatedApplication()
        app.launchEnvironment["SPC_UI_TEST_OPEN_ME"] = "1"
        app.launchEnvironment["SPC_DISABLE_AUTH_CONFIGURATION"] = "1"
        app.launch()
        let row = app.buttons["Default Settings"]
        XCTAssertTrue(row.waitForExistence(timeout: 12))
        makeHittable(row, in: app)
        let frame = row.frame
        let titlePoint = CGPoint(x: frame.minX + 100, y: frame.midY)
        let blankPoint = CGPoint(x: frame.minX + frame.width * 0.72, y: frame.midY)
        let evidence = XCTAttachment(string: "Row frame: \(frame); title tap: \(titlePoint); blank tap: \(blankPoint)")
        evidence.name = "row-frame-and-tap-points"
        evidence.lifetime = .keepAlways
        add(evidence)
        capture("b52c-row-before-taps", app: app)
        let destination = app.textFields["settings.partnerPhoneNumber"]
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: titlePoint.x, dy: titlePoint.y)).tap()
        XCTAssertTrue(destination.waitForExistence(timeout: 8), app.debugDescription)
        app.navigationBars.firstMatch.buttons["Back"].tap()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        makeHittable(row, in: app)
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: blankPoint.x, dy: blankPoint.y)).tap()
        XCTAssertTrue(destination.waitForExistence(timeout: 8), app.debugDescription)
        capture("b52c-blank-tap-destination", app: app)
    }

    @MainActor
    func testB52ACalmingAudioCopyFromMe() {
        let app = authenticatedApplication()
        app.launchEnvironment["SPC_UI_TEST_OPEN_ME"] = "1"
        app.launchEnvironment["SPC_DISABLE_AUTH_CONFIGURATION"] = "1"
        app.launch()
        let settings = app.buttons["Default Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 12))
        makeHittable(settings, in: app)
        settings.tap()
        let option = app.buttons.matching(NSPredicate(
            format: "label CONTAINS %@",
            "Play guided calming audio when you start grounding."
        )).firstMatch
        XCTAssertTrue(option.waitForExistence(timeout: 8), app.debugDescription)
        makeHittable(option, in: app)
        XCTAssertTrue(option.isHittable)
        XCTAssertTrue(app.frame.contains(option.frame))
        capture("b52a-calming-audio", app: app)
    }

    @MainActor
    func testB52BDefaultSettingsBackProtectsUnsavedEdits() throws {
        let namespace = "ui-b52b-\(UUID().uuidString)"
        let directory = URL(filePath: "/tmp", directoryHint: .isDirectory).appending(path: namespace)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try "authorized".write(to: directory.appending(path: "authorization"), atomically: true, encoding: .utf8)
        let app = authenticatedApplication(namespace: namespace, premiumActive: true)
        app.launchEnvironment["SPC_DISABLE_AUTH_CONFIGURATION"] = "1"
        app.launchEnvironment["SPC_UI_TEST_ME_REMINDER_DIRECTORY"] = directory.path
        app.launch()
        defer { app.terminate() }
        let wakeHour = (Calendar.current.component(.hour, from: Date()) + 3) % 24
        completeShowcaseOnboarding(in: app, isEntitled: true, fixtureWakeHour: wakeHour)

        let settings = app.buttons["Default Settings"]
        let phone = app.textFields["settings.partnerPhoneNumber"]
        let back = app.navigationBars.firstMatch.buttons["Back"]
        let keepEditing = app.alerts.buttons["Keep Editing"]
        let discard = app.alerts.buttons["Discard Changes"]
        let save = app.buttons["Save Preferences"]
        let haptics = app.switches["settings.hapticsToggle"]
        let savedNumber = "2025550199"
        let unsavedNumber = "2025550142"

        func openSettings() {
            XCTAssertTrue(settings.waitForExistence(timeout: 8))
            makeHittable(settings, in: app)
            settings.tap()
            XCTAssertTrue(phone.waitForExistence(timeout: 5))
        }

        func enterNumber(_ number: String) {
            makeHittable(phone, in: app)
            phone.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
            if let current = phone.value as? String, current.allSatisfy(\.isNumber) {
                phone.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count))
            }
            phone.typeText(number)
            XCTAssertEqual(phone.value as? String, number)
        }

        func tapBack() {
            XCTAssertTrue(back.waitForExistence(timeout: 5))
            back.tap()
        }

        func assertReturnedToMe() {
            XCTAssertTrue(phone.waitForNonExistence(timeout: 5))
            XCTAssertTrue(settings.waitForExistence(timeout: 5))
            XCTAssertFalse(keepEditing.exists)
        }

        func selectSupport(_ title: String) {
            let option = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
            makeHittable(option, in: app)
            option.tap()
        }

        func swipeBack() {
            // Let the interactive pop settle at the far edge before lifting.
            // A quick release can cancel the transition after Me is visible.
            let edge = app.coordinate(withNormalizedOffset: CGVector(dx: 0.005, dy: 0.40))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.40))
            edge.press(forDuration: 0.1, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.25)
        }

        app.buttons["Me"].tap()
        openSettings()
        tapBack()
        assertReturnedToMe()
        capture("01-clean-back", app: app)

        openSettings()
        enterNumber(savedNumber)
        if app.buttons["settings.phoneKeyboardDone"].exists {
            app.buttons["settings.phoneKeyboardDone"].tap()
        }
        makeHittable(save, in: app)
        save.tap()
        XCTAssertTrue(app.staticTexts["Preferences saved."].waitForExistence(timeout: 5))
        tapBack()
        assertReturnedToMe()

        openSettings()
        enterNumber(unsavedNumber)
        tapBack()
        XCTAssertTrue(keepEditing.waitForExistence(timeout: 5))
        capture("02-navigation-bar-back-prompt", app: app)
        keepEditing.tap()
        XCTAssertEqual(phone.value as? String, unsavedNumber)
        capture("03-keep-editing-retains-draft", app: app)
        tapBack()
        discard.tap()
        assertReturnedToMe()

        openSettings()
        XCTAssertEqual(phone.value as? String, savedNumber)
        capture("04-discard-restores-saved-number", app: app)
        if app.buttons["Dismiss message"].exists {
            app.buttons["Dismiss message"].tap()
        }
        selectSupport("Long Sleep Aid")
        swipeBack()
        XCTAssertTrue(keepEditing.waitForExistence(timeout: 5), app.debugDescription)
        capture("05-edge-swipe-support-prompt", app: app)
        keepEditing.tap()
        XCTAssertTrue(keepEditing.waitForNonExistence(timeout: 5))
        selectSupport("Quick Sleep")
        swipeBack()
        assertReturnedToMe()
        capture("06-reverted-support-clean-edge-swipe", app: app)

        openSettings()
        selectSupport("Partner Voice")
        tapBack()
        XCTAssertTrue(discard.waitForExistence(timeout: 5))
        discard.tap()
        assertReturnedToMe()

        openSettings()
        enterNumber("123")
        if app.buttons["settings.phoneKeyboardDone"].exists {
            app.buttons["settings.phoneKeyboardDone"].tap()
        }
        makeHittable(save, in: app)
        save.tap()
        XCTAssertTrue(app.staticTexts["Enter a valid phone number with 7 to 15 digits."].waitForExistence(timeout: 5))
        tapBack()
        XCTAssertTrue(discard.waitForExistence(timeout: 5))
        capture("07-failed-validation-still-prompts", app: app)
        discard.tap()
        assertReturnedToMe()

        openSettings()
        makeHittable(haptics, in: app)
        XCTAssertEqual(haptics.value as? String, "1")
        haptics.tap()
        XCTAssertEqual(haptics.value as? String, "0")
        tapBack()
        assertReturnedToMe()
        capture("08-haptics-only-back", app: app)

        app.terminate()
        app.launch()
        let me = app.buttons["Me"]
        XCTAssertTrue(me.waitForExistence(timeout: 12), app.debugDescription)
        me.tap()
        openSettings()
        XCTAssertEqual(phone.value as? String, savedNumber)
        XCTAssertEqual(haptics.value as? String, "0")
        capture("09-explicit-save-and-haptics-after-relaunch", app: app)
    }
}
