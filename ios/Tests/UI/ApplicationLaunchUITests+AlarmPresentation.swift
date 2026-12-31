import UIKit
import XCTest

extension ApplicationLaunchUITests {
    @MainActor
    func testB3_2_AudioPlayerWarningSingleBannerPreservesBackAndLibrary() {
        let namespace = "ui-b3-2-\(UUID().uuidString)"
        let userID = UUID().uuidString
        let onboardingApp = authenticatedApplication(
            namespace: namespace,
            userID: userID,
            premiumActive: true
        )
        onboardingApp.launch()
        completeShowcaseOnboarding(in: onboardingApp, isEntitled: true)
        onboardingApp.terminate()

        let app = authenticatedApplication(
            namespace: namespace,
            userID: userID,
            showcaseRoute: "audio-player",
            catalogScenario: "offline",
            premiumActive: true
        )
        app.launch()

        XCTAssertTrue(app.otherElements["audioPlayer.screen"].waitForExistence(timeout: 8), app.debugDescription)
        let slowUnwindDownload = app.buttons.matching(
            NSPredicate(format: "label CONTAINS[c] %@", "Slow Unwind")
        ).firstMatch
        XCTAssertTrue(slowUnwindDownload.waitForExistence(timeout: 5), app.debugDescription)
        slowUnwindDownload.tap()

        let statusBanner = app.otherElements["audioPlayer.statusBanner"]
        XCTAssertTrue(
            statusBanner.waitForExistence(timeout: 5),
            "Offline warning banner must appear on AudioPlayerView"
        )
        XCTAssertFalse(
            app.otherElements["feedback.banner"].exists,
            "Duplicate floating AppFeedbackBanner must not render over AudioPlayerView"
        )

        let backButton = app.buttons["audioPlayer.back"]
        let libraryButton = app.buttons["audioPlayer.openLibrary"]
        XCTAssertTrue(
            backButton.exists && backButton.isHittable,
            "Back button must remain unobstructed while warning is visible"
        )
        XCTAssertTrue(
            libraryButton.exists && libraryButton.isHittable,
            "Library button must remain unobstructed while warning is visible"
        )

        // Tap Library immediately while warning is still visible (do not dismiss warning first)
        libraryButton.tap()
        let curatedItem = app.buttons["audioPlayer.menu.curatedLibrary"]
        XCTAssertTrue(
            curatedItem.waitForExistence(timeout: 4),
            "Library menu must open immediately while warning is visible"
        )
        curatedItem.tap()
        XCTAssertTrue(app.staticTexts["Curated audio"].waitForExistence(timeout: 6), app.debugDescription)
        app.terminate()

        // Relaunch AudioPlayerView with offline warning and tap Back immediately without dismissing
        let backTestApp = authenticatedApplication(
            namespace: namespace,
            userID: userID,
            showcaseRoute: "audio-player",
            catalogScenario: "offline",
            premiumActive: true
        )
        backTestApp.launch()
        XCTAssertTrue(
            backTestApp.otherElements["audioPlayer.screen"].waitForExistence(timeout: 8),
            backTestApp.debugDescription
        )
        let slowUnwind2 = backTestApp.buttons.matching(
            NSPredicate(format: "label CONTAINS[c] %@", "Slow Unwind")
        ).firstMatch
        XCTAssertTrue(slowUnwind2.waitForExistence(timeout: 5))
        slowUnwind2.tap()
        XCTAssertTrue(backTestApp.otherElements["audioPlayer.statusBanner"].waitForExistence(timeout: 5))
        XCTAssertFalse(backTestApp.otherElements["feedback.banner"].exists)
        let backBtn2 = backTestApp.buttons["audioPlayer.back"]
        XCTAssertTrue(backBtn2.exists && backBtn2.isHittable)
        backBtn2.tap()
        XCTAssertTrue(
            backTestApp.buttons["Sleep"].waitForExistence(timeout: 5),
            "Tapping Back while warning is visible must pop AudioPlayerView"
        )
        backTestApp.terminate()
    }

    @MainActor
    func testB3_4_FreeAlarmRingingIdentifiersAndStop() throws {
        let namespace = "ui-b3-4-free-\(UUID().uuidString)"
        let userID = UUID().uuidString

        // 1. Free user on ordinary Home: distinct identifiers, no Check-in promise, no Paywall on Stop, Snooze works
        let freeApp = authenticatedApplication(
            namespace: namespace,
            userID: userID,
            premiumActive: false
        )
        freeApp.launch()
        completeShowcaseOnboarding(in: freeApp, isEntitled: false)
        let homeTab = freeApp.buttons["Home"]
        if homeTab.waitForExistence(timeout: 3) {
            homeTab.tap()
        }
        XCTAssertTrue(freeApp.buttons["home.manualEpisode"].waitForExistence(timeout: 8), freeApp.debugDescription)

        try freeApp.open(XCTUnwrap(URL(string: "spc://alarm-ringing")))
        let ringingScreen = freeApp.descendants(matching: .any)["alarm.ringing.screen"]
        XCTAssertTrue(ringingScreen.waitForExistence(timeout: 6), freeApp.debugDescription)

        let stopButton = freeApp.buttons["alarm.stop"]
        let snoozeButton = freeApp.buttons["alarm.snooze"]
        XCTAssertTrue(
            stopButton.waitForExistence(timeout: 4),
            "alarm.stop must not be replaced by alarm.ringing.screen"
        )
        XCTAssertTrue(
            snoozeButton.waitForExistence(timeout: 4),
            "alarm.snooze must not be replaced by alarm.ringing.screen"
        )
        XCTAssertTrue(stopButton.isHittable)
        XCTAssertTrue(snoozeButton.isHittable)
        XCTAssertFalse(
            stopButton.label.localizedCaseInsensitiveContains("Check-in"),
            "Free user Stop button must not promise Check-in"
        )
        XCTAssertFalse(freeApp.staticTexts["Check-in"].exists, "Free user Stop button must not show Check-in subtitle")

        stopButton.tap()
        XCTAssertTrue(
            freeApp.otherElements["app.tab.shell"].waitForExistence(timeout: 6),
            "Free Stop from Home must return cleanly to tab shell without Paywall or Check-in: "
                + freeApp.debugDescription
        )
        XCTAssertFalse(
            freeApp.buttons["paywall.restore"].exists,
            "Free Stop from ordinary Home must NOT present Paywall"
        )
        XCTAssertFalse(freeApp.buttons["Yes, I had an episode"].exists)

        // Snooze check
        try freeApp.open(XCTUnwrap(URL(string: "spc://alarm-ringing")))
        XCTAssertTrue(snoozeButton.waitForExistence(timeout: 6), freeApp.debugDescription)
        snoozeButton.tap()
        XCTAssertTrue(
            freeApp.otherElements["app.tab.shell"].waitForExistence(timeout: 6),
            "Snooze must dismiss ringing cleanly"
        )

        // 2. Free user over an existing Paywall (foreground alarm trigger while PaywallView is open)
        let sleepTab = freeApp.buttons["Sleep"]
        XCTAssertTrue(sleepTab.waitForExistence(timeout: 5))
        sleepTab.tap()
        XCTAssertTrue(freeApp.buttons["sleep.segment.wakeOnly"].waitForExistence(timeout: 5))
        freeApp.buttons["sleep.segment.wakeOnly"].tap()
        sleep(1)

        let target = Date().addingTimeInterval(90)
        let targetHour = Calendar.current.component(.hour, from: target)
        let targetMinute = Calendar.current.component(.minute, from: target)
        let wheels = freeApp.pickerWheels.allElementsBoundByIndex.filter(\.isHittable)
        XCTAssertEqual(wheels.count, 3)
        wheels[0].adjust(toPickerWheelValue: String(format: "%02d", (targetHour + 11) % 12 + 1))
        wheels[1].adjust(toPickerWheelValue: String(format: "%02d", targetMinute))
        wheels[2].adjust(toPickerWheelValue: targetHour < 12 ? "AM" : "PM")
        freeApp.buttons["sleep.saveAlarmButton"].tap()
        acceptNotificationPermissionIfNeeded()

        let playerBackAfterSave = freeApp.buttons["audioPlayer.back"]
        if playerBackAfterSave.waitForExistence(timeout: 4) {
            playerBackAfterSave.tap()
        }

        let homeTab2 = freeApp.buttons["Home"]
        XCTAssertTrue(homeTab2.waitForExistence(timeout: 5))
        homeTab2.tap()
        let checkInGate = freeApp.buttons["home.morningCheckIn"]
        XCTAssertTrue(waitForExistenceByScrolling(checkInGate, in: freeApp))
        makeHittable(checkInGate, in: freeApp)
        checkInGate.tap()
        XCTAssertTrue(
            freeApp.buttons["paywall.restore"].waitForExistence(timeout: 6),
            "Paywall should be presented before alarm fires"
        )

        XCTAssertTrue(stopButton.waitForExistence(timeout: 110), "AlarmRingingView must present over existing Paywall")
        XCTAssertTrue(stopButton.isHittable)
        stopButton.tap()
        XCTAssertFalse(ringingScreen.waitForExistence(timeout: 3), "Stop must dismiss AlarmRingingView")
        XCTAssertTrue(
            freeApp.buttons["paywall.restore"].waitForExistence(timeout: 4),
            "Existing Paywall remains underneath after Stop"
        )
        freeApp.terminate()
    }

    @MainActor
    func testB3_4_EntitledAlarmRingingStopOpensCheckIn() throws {
        let namespace = "ui-b3-4-entitled-\(UUID().uuidString)"
        let userID = UUID().uuidString
        let entitledApp = authenticatedApplication(
            namespace: namespace,
            userID: userID,
            premiumActive: true
        )
        entitledApp.launch()
        completeShowcaseOnboarding(in: entitledApp, isEntitled: true)
        let entitledHomeTab = entitledApp.buttons["Home"]
        if entitledHomeTab.waitForExistence(timeout: 3) {
            entitledHomeTab.tap()
        }
        XCTAssertTrue(
            entitledApp.buttons["home.manualEpisode"].waitForExistence(timeout: 8),
            entitledApp.debugDescription
        )
        try entitledApp.open(XCTUnwrap(URL(string: "spc://alarm-ringing")))
        let entitledStop = entitledApp.buttons["alarm.stop"]
        XCTAssertTrue(entitledStop.waitForExistence(timeout: 6), entitledApp.debugDescription)
        XCTAssertTrue(entitledApp.buttons["alarm.snooze"].exists)
        entitledStop.tap()
        XCTAssertTrue(
            entitledApp.buttons["Yes, I had an episode"].waitForExistence(timeout: 8),
            "Entitled Stop must open Morning Check-in"
        )
        entitledApp.terminate()
    }

    @MainActor
    func testB3_3_AlarmToggleSummaryParityAndManageReturn() {
        let namespace = "ui-b3-3-parity-\(UUID().uuidString)"
        let userID = UUID().uuidString
        var app = authenticatedApplication(
            namespace: namespace,
            userID: userID,
            premiumActive: true
        )
        app.launch()
        _ = app.buttons["Weekly"].waitForExistence(timeout: 15)
        completeShowcaseOnboarding(in: app, isEntitled: true)

        // 1. Verify Home master toggle (>=44pt, On/Off value & label) and summary details
        let homeTab = app.buttons["Home"]
        if homeTab.exists {
            homeTab.tap()
        }
        let homeToggle = app.buttons["home.alarmToggle"]
        XCTAssertTrue(homeToggle.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertGreaterThanOrEqual(homeToggle.frame.height, 44)
        XCTAssertGreaterThanOrEqual(homeToggle.frame.width, 44)
        XCTAssertEqual(homeToggle.value as? String, "On")
        XCTAssertEqual(homeToggle.label, "Tonight's alarm")
        XCTAssertTrue(app.staticTexts["home.scheduleDetails"].exists, "Home summary must show schedule details")

        // Toggle Off on Home -> verify Sleep tab matches Off
        homeToggle.tap()
        XCTAssertEqual(homeToggle.value as? String, "Off")
        app.buttons["Sleep"].tap()
        let sleepToggle = app.buttons["sleep.alarmToggle"]
        XCTAssertTrue(sleepToggle.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(sleepToggle.frame.height, 44)
        XCTAssertGreaterThanOrEqual(sleepToggle.frame.width, 44)
        XCTAssertEqual(sleepToggle.value as? String, "Off")
        XCTAssertEqual(sleepToggle.label, "Tonight's alarm")

        // Toggle back On in Sleep -> verify Home matches On
        sleepToggle.tap()
        XCTAssertEqual(sleepToggle.value as? String, "On")
        app.buttons["Home"].tap()
        XCTAssertTrue(homeToggle.waitForExistence(timeout: 5))
        XCTAssertEqual(homeToggle.value as? String, "On")

        // 2. Manage schedules -> + -> Save must return directly to AlarmHistoryView WITHOUT Sleep Player
        let manage = app.buttons["home.editSchedule"].firstMatch
        XCTAssertTrue(waitForExistenceByScrolling(manage, in: app, timeout: 8))
        makeHittable(manage, in: app)
        manage.tap()
        XCTAssertTrue(app.otherElements["schedule.alarmHistory"].waitForExistence(timeout: 8))

        let addButton = app.buttons["schedule.history.add"]
        XCTAssertTrue(addButton.waitForExistence(timeout: 5))
        addButton.tap()
        XCTAssertTrue(app.otherElements["schedule.editor"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["schedule.editor.segment.full"].exists)
        XCTAssertTrue(app.buttons["schedule.editor.segment.wakeOnly"].exists)
        XCTAssertEqual(app.buttons["schedule.editor.enabled"].value as? String, "Off")
        capture("manage-new-full-alarm", app: app)
        let finalWake = app.switches["schedule.editor.finalWakeAlarm"].firstMatch
        XCTAssertTrue(finalWake.waitForExistence(timeout: 5))
        guard revealFinalWakeSwitch(finalWake, in: app) else {
            return XCTFail("Final wake switch is outside the editor viewport. \(app.debugDescription)")
        }
        XCTAssertEqual(finalWake.value as? String, "1")
        finalWake.tap()
        XCTAssertEqual(finalWake.value as? String, "0")
        let window = app.buttons["schedule.editor.wakeUpWindow"]
        makeHittable(window, in: app)
        window.tap()
        app.buttons["Off"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Both wake sounds are off."].waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons["schedule.editor.quickStep.plus15"].exists)
        capture("manage-wake-sounds-off", app: app)

        let nameField = app.textFields["schedule.editor.name"]
        XCTAssertTrue(nameField.waitForExistence(timeout: 5))
        makeHittable(nameField, in: app)
        nameField.tap()
        nameField.typeText("Morning Calm")
        nameField.typeText("\n")

        let wheels = app.pickerWheels
        XCTAssertEqual(wheels.count, 6)
        wheels.element(boundBy: 3).adjust(toPickerWheelValue: "08")
        wheels.element(boundBy: 4).adjust(toPickerWheelValue: "15")
        wheels.element(boundBy: 5).adjust(toPickerWheelValue: "AM")
        app.buttons["schedule.editor.headerSave"].tap()
        acceptNotificationPermissionIfNeeded()

        XCTAssertTrue(
            app.otherElements["schedule.alarmHistory"].waitForExistence(timeout: 8),
            "Saving from Manage schedules must return directly to AlarmHistoryView"
        )
        XCTAssertFalse(
            app.otherElements["audioPlayer.screen"].exists,
            "Saving from Manage schedules must NOT open Sleep Player"
        )
        XCTAssertFalse(
            app.otherElements["sleepSession.active"].exists,
            "Saving from Manage schedules must NOT start Sleep Session"
        )
        XCTAssertTrue(waitForExistenceByScrolling(app.staticTexts["Morning Calm"], in: app))
        capture("b3-3-manage-return-list", app: app)

        // Terminate & relaunch -> verify Morning Calm persists
        app.terminate()
        app = authenticatedApplication(namespace: namespace, userID: userID, premiumActive: true)
        app.launch()
        if app.otherElements["sleepSession.active"].waitForExistence(timeout: 3) {
            app.buttons["sleepSession.minimize"].tap()
        }
        let manageAfter = app.buttons["home.editSchedule"].firstMatch
        XCTAssertTrue(waitForExistenceByScrolling(manageAfter, in: app, timeout: 10))
        makeHittable(manageAfter, in: app)
        manageAfter.tap()
        XCTAssertTrue(app.otherElements["schedule.alarmHistory"].waitForExistence(timeout: 8))
        XCTAssertTrue(waitForExistenceByScrolling(app.staticTexts["Morning Calm"], in: app))
        let savedName = app.staticTexts["Morning Calm"]
        makeHittable(savedName, in: app)
        savedName.tap()
        let restored = app.switches["schedule.editor.finalWakeAlarm"].firstMatch
        XCTAssertTrue(restored.waitForExistence(timeout: 5))
        XCTAssertEqual(restored.value as? String, "0")
        XCTAssertEqual(app.buttons["schedule.editor.wakeUpWindow"].value as? String, "Off")
        app.buttons["schedule.editor.segment.wakeOnly"].tap()
        XCTAssertTrue(app.staticTexts["schedule.editor.wakeOnlyExplanation"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.pickerWheels.count, 3)
        XCTAssertEqual(restored.value as? String, "0")
        capture("manage-edit-wake-only", app: app)
        app.buttons["schedule.editor.back"].tap()
        XCTAssertTrue(app.otherElements["schedule.alarmHistory"].waitForExistence(timeout: 5))
        app.terminate()
    }

    @MainActor
    func testB3_3_CompactXXXLScheduleAndSleepLayout() {
        let namespace = "ui-b3-3-xxxl-\(UUID().uuidString)"
        let userID = UUID().uuidString
        let app = authenticatedApplication(
            namespace: namespace,
            userID: userID,
            premiumActive: true
        )
        app.launchArguments += [
            "-UIPreferredContentSizeCategoryName",
            "UICTContentSizeCategoryAccessibilityExtraExtraExtraLarge",
            "-AppleInterfaceStyle",
            "Dark",
        ]
        app.launch()
        _ = app.buttons["Weekly"].waitForExistence(timeout: 15)
        completeShowcaseOnboarding(in: app, isEntitled: true)

        // 1. SleepTabView under XXXL: toggle visible & >=44pt, Quick adjust above saveAlarmFloatingBar
        app.buttons["Sleep"].tap()
        let sleepToggle = app.buttons["sleep.alarmToggle"]
        XCTAssertTrue(sleepToggle.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(sleepToggle.isHittable)
        XCTAssertGreaterThanOrEqual(sleepToggle.frame.height, 44)

        let saveBarButton = app.buttons["sleep.saveAlarmButton"]
        XCTAssertTrue(saveBarButton.waitForExistence(timeout: 5))
        let quickMinus = app.buttons["sleep.quickStep.minus15"]
        XCTAssertTrue(waitForExistenceByScrolling(quickMinus, in: app, timeout: 8))
        // Full swipes can jump over the entire Quick adjust row on the compact XXXL page.
        let page = app.scrollViews["sleep.fullAlarmPage"]
        for _ in 0 ..< 8 {
            if page.frame.contains(quickMinus.frame), quickMinus.isHittable {
                break
            }
            let upwards = quickMinus.frame.midY > page.frame.midY
            let start = page.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: upwards ? 0.75 : 0.25))
            let end = page.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: upwards ? 0.25 : 0.75))
            start.press(forDuration: 0.1, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.3)
        }
        XCTAssertTrue(page.frame.contains(quickMinus.frame))
        XCTAssertTrue(quickMinus.isHittable)
        XCTAssertLessThanOrEqual(
            quickMinus.frame.maxY,
            saveBarButton.frame.minY,
            "Quick adjust must not overlap Save Alarm floating bar under XXXL"
        )
        capture("b3-3-xxxl-sleep-tab", app: app)

        // 2. AlarmHistoryView under XXXL: hero card controls remain hittable
        let manageLink = app.buttons["home.editSchedule"].firstMatch
        XCTAssertTrue(waitForExistenceByScrolling(manageLink, in: app, timeout: 8))
        makeHittable(manageLink, in: app)
        manageLink.tap()
        XCTAssertTrue(app.otherElements["schedule.alarmHistory"].waitForExistence(timeout: 8))
        let back = app.buttons["schedule.history.back"]
        let add = app.buttons["schedule.history.add"]
        XCTAssertTrue(back.isHittable && add.isHittable)
        let backTop = back.frame.minY
        let addTop = add.frame.minY
        let history = app.scrollViews.containing(.staticText, identifier: "Alarm History").firstMatch
        XCTAssertTrue(history.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(history.frame.minY, max(back.frame.maxY, add.frame.maxY))
        capture("b3-3-xxxl-alarm-history", app: app)
        history.swipeUp()
        XCTAssertEqual(back.frame.minY, backTop, accuracy: 1)
        XCTAssertEqual(add.frame.minY, addTop, accuracy: 1)
        XCTAssertTrue(back.isHittable && add.isHittable)
        let statusBar = app.statusBars.firstMatch
        if statusBar.exists {
            XCTAssertGreaterThanOrEqual(min(back.frame.minY, add.frame.minY), statusBar.frame.maxY)
        }
        capture("b3-3-xxxl-alarm-history-scrolled", app: app)
        app.terminate()
    }
}
