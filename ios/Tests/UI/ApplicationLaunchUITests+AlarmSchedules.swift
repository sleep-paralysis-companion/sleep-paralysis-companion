import UIKit
import XCTest

extension ApplicationLaunchUITests {
    @MainActor
    func testB2_2_SameProcessMultipleSchedulesAlphaBetaGammaAndEditBeta() {
        let namespace = "ui-b2-2-\(UUID().uuidString)"
        let userID = UUID().uuidString
        let app = authenticatedApplication(
            namespace: namespace,
            userID: userID,
            premiumActive: true
        )
        app.launch()
        _ = app.buttons["Weekly"].waitForExistence(timeout: 15)
        completeShowcaseOnboarding(in: app, isEntitled: true)

        func openManageSchedules() {
            if app.otherElements["schedule.alarmHistory"].waitForExistence(timeout: 2) {
                return
            }
            for _ in 0 ..< 2
                where app.buttons["Dismiss message"].firstMatch.exists && app.buttons["Dismiss message"].firstMatch
                .isHittable
            {
                app.buttons["Dismiss message"].firstMatch.tap()
                sleep(1)
            }
            let back = app.buttons["audioPlayer.back"]
            if back.exists, back.isHittable {
                back.tap()
            }
            if !app.buttons["home.manualEpisode"].waitForExistence(timeout: 3) {
                let homeTab = app.buttons["Home"]
                if homeTab.exists {
                    homeTab.tap()
                }
            }
            let manage = app.buttons["home.editSchedule"].firstMatch
            XCTAssertTrue(waitForExistenceByScrolling(manage, in: app, timeout: 8))
            makeHittable(manage, in: app)
            showHomeControl(manage, in: app)
            manage.tap()
            XCTAssertTrue(app.otherElements["schedule.alarmHistory"].waitForExistence(timeout: 8))
        }

        func showWakeWheels() {
            let wheel = app.otherElements["schedule.editor.wakeWheel"]
            XCTAssertTrue(wheel.waitForExistence(timeout: 5))
            // Drag the gutter so a shorter viewport doesn't turn the bedtime picker.
            let scroll = app.scrollViews.containing(.other, identifier: "schedule.editor.wakeWheel").firstMatch
            if wheel.frame.maxY > scroll.frame.maxY {
                let start = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.03, dy: 0.8))
                let end = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.03, dy: 0.48))
                start.press(forDuration: 0.1, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
            }
            XCTAssertTrue(scroll.frame.contains(wheel.frame))
        }

        func addSchedule(name: String, wakeHour12: String, wakeMinute: String, period: String) {
            openManageSchedules()
            let addButton = app.buttons["schedule.history.add"]
            XCTAssertTrue(addButton.waitForExistence(timeout: 5))
            addButton.tap()
            XCTAssertTrue(app.otherElements["schedule.editor"].waitForExistence(timeout: 5))

            XCTAssertTrue(app.pickerWheels.firstMatch.waitForExistence(timeout: 5))
            XCTAssertEqual(app.pickerWheels.count, 6, "Expected 6 picker wheels in schedule editor for \(name)")
            let wakeHourWheel = app.pickerWheels.element(boundBy: 3)
            let wakeMinuteWheel = app.pickerWheels.element(boundBy: 4)
            let wakePeriodWheel = app.pickerWheels.element(boundBy: 5)
            showWakeWheels()
            wakeHourWheel.adjust(toPickerWheelValue: wakeHour12)
            wakeMinuteWheel.adjust(toPickerWheelValue: wakeMinute)
            wakePeriodWheel.adjust(toPickerWheelValue: period)
            let nameField = app.textFields["schedule.editor.name"]
            XCTAssertTrue(nameField.waitForExistence(timeout: 5))
            nameField.tap()
            nameField.typeText(name)
            nameField.typeText("\n")
            app.buttons["schedule.editor.headerSave"].tap()
            acceptNotificationPermissionIfNeeded()

            // Save currently opens Sleep Player; dismiss it if shown
            let playerBack = app.buttons["audioPlayer.back"]
            if playerBack.waitForExistence(timeout: 4) {
                for _ in 0 ..< 2
                    where app.buttons["Dismiss message"].firstMatch.exists && app.buttons["Dismiss message"].firstMatch
                    .isHittable
                {
                    app.buttons["Dismiss message"].firstMatch.tap()
                    sleep(1)
                }
                playerBack.tap()
            }
        }

        addSchedule(name: "Alpha", wakeHour12: "05", wakeMinute: "10", period: "AM")
        addSchedule(name: "Beta", wakeHour12: "06", wakeMinute: "20", period: "AM")
        addSchedule(name: "Gamma", wakeHour12: "07", wakeMinute: "30", period: "AM")

        openManageSchedules()
        XCTAssertTrue(waitForExistenceByScrolling(app.staticTexts["Alpha"], in: app))
        XCTAssertTrue(waitForExistenceByScrolling(app.staticTexts["Beta"], in: app))
        XCTAssertTrue(waitForExistenceByScrolling(app.staticTexts["Gamma"], in: app))
        capture("b2-2-three-schedules", app: app)

        // Edit only Beta
        let betaText = app.staticTexts["Beta"]
        makeHittable(betaText, in: app)
        betaText.tap()
        XCTAssertTrue(app.otherElements["schedule.editor"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.pickerWheels.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(app.pickerWheels.count, 6, "Expected 6 picker wheels when editing Beta")
        let betaWakeMinuteWheel = app.pickerWheels.element(boundBy: 4)
        showWakeWheels()
        betaWakeMinuteWheel.adjust(toPickerWheelValue: "25")
        app.buttons["schedule.editor.headerSave"].tap()
        let playerBack = app.buttons["audioPlayer.back"]
        if playerBack.waitForExistence(timeout: 4) {
            for _ in 0 ..< 2
                where app.buttons["Dismiss message"].firstMatch.exists && app.buttons["Dismiss message"].firstMatch
                .isHittable
            {
                app.buttons["Dismiss message"].firstMatch.tap()
                sleep(1)
            }
            playerBack.tap()
        }
        app.terminate()

        let relaunched = authenticatedApplication(
            namespace: namespace,
            userID: userID,
            premiumActive: true
        )
        relaunched.launch()
        if relaunched.otherElements["sleepSession.active"].waitForExistence(timeout: 3) {
            relaunched.buttons["sleepSession.minimize"].tap()
        }
        if !relaunched.otherElements["schedule.alarmHistory"].waitForExistence(timeout: 6) {
            relaunched.buttons["Home"].tap()
            let manage = relaunched.buttons["home.editSchedule"].firstMatch
            XCTAssertTrue(waitForExistenceByScrolling(manage, in: relaunched, timeout: 12))
            showHomeControl(manage, in: relaunched)
            manage.tap()
        }
        XCTAssertTrue(relaunched.otherElements["schedule.alarmHistory"].waitForExistence(timeout: 8))
        XCTAssertTrue(waitForExistenceByScrolling(relaunched.staticTexts["Alpha"], in: relaunched))
        XCTAssertTrue(waitForExistenceByScrolling(relaunched.staticTexts["Beta"], in: relaunched))
        XCTAssertTrue(waitForExistenceByScrolling(relaunched.staticTexts["Gamma"], in: relaunched))
        XCTAssertTrue(
            waitForExistenceByScrolling(
                relaunched.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "5:10")).firstMatch,
                in: relaunched
            ),
            "Alpha wake time 5:10 must remain unchanged after relaunch"
        )
        XCTAssertTrue(
            waitForExistenceByScrolling(
                relaunched.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "6:25")).firstMatch,
                in: relaunched
            ),
            "Beta edited wake time 6:25 must persist after relaunch"
        )
        XCTAssertTrue(
            waitForExistenceByScrolling(
                relaunched.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "7:30")).firstMatch,
                in: relaunched
            ),
            "Gamma wake time 7:30 must remain unchanged after relaunch"
        )
        capture("b2-2-relaunched-all-three", app: relaunched)
        relaunched.terminate()
    }

    @MainActor
    func testB2_3_ExplicitAlarmOffStaysOffAndDoesNotRingThroughDueMinute() {
        // 1. Enabled control: verify near-future Wake Only rings and Stop is tappable
        let enabledNamespace = "ui-b2-3-on-\(UUID().uuidString)"
        let enabledUser = UUID().uuidString
        let enabledApp = authenticatedApplication(
            namespace: enabledNamespace,
            userID: enabledUser,
            premiumActive: true
        )
        enabledApp.launch()
        completeShowcaseOnboarding(in: enabledApp, isEntitled: true)

        enabledApp.buttons["Sleep"].tap()
        let enabledToggle = enabledApp.buttons["sleep.alarmToggle"]
        XCTAssertTrue(enabledToggle.waitForExistence(timeout: 5))
        enabledApp.buttons["sleep.segment.wakeOnly"].tap()
        sleep(1)

        let enabledTarget = Date().addingTimeInterval(90)
        let enabledHour = Calendar.current.component(.hour, from: enabledTarget)
        let enabledMinute = Calendar.current.component(.minute, from: enabledTarget)
        let enabledWheels = enabledApp.pickerWheels.allElementsBoundByIndex.filter(\.isHittable)
        XCTAssertEqual(enabledWheels.count, 3)
        enabledWheels[0].adjust(toPickerWheelValue: String(format: "%02d", (enabledHour + 11) % 12 + 1))
        enabledWheels[1].adjust(toPickerWheelValue: String(format: "%02d", enabledMinute))
        enabledWheels[2].adjust(toPickerWheelValue: enabledHour < 12 ? "AM" : "PM")
        enabledApp.buttons["sleep.saveAlarmButton"].tap()
        acceptNotificationPermissionIfNeeded()

        let stopButton = enabledApp.buttons["Stop alarm"]
        XCTAssertTrue(stopButton.waitForExistence(timeout: 110), "Enabled control alarm must ring at due minute")
        XCTAssertTrue(stopButton.isHittable)
        capture("b2-3-enabled-ringing", app: enabledApp)
        stopButton.tap()
        XCTAssertFalse(stopButton.waitForExistence(timeout: 3))
        enabledApp.terminate()

        // 2. Explicit Off -> Save -> Relaunch -> wait through due minute -> must NOT ring
        let offNamespace = "ui-b2-3-off-\(UUID().uuidString)"
        let offUser = UUID().uuidString
        let offApp = authenticatedApplication(
            namespace: offNamespace,
            userID: offUser,
            premiumActive: true
        )
        offApp.launch()
        completeShowcaseOnboarding(in: offApp, isEntitled: true)

        offApp.buttons["Sleep"].tap()
        let offToggle = offApp.buttons["sleep.alarmToggle"]
        XCTAssertTrue(offToggle.waitForExistence(timeout: 5))
        offApp.buttons["sleep.segment.wakeOnly"].tap()
        sleep(1)

        let offTarget = Date().addingTimeInterval(90)
        let offHour = Calendar.current.component(.hour, from: offTarget)
        let offMinute = Calendar.current.component(.minute, from: offTarget)
        let offHour12 = String(format: "%02d", (offHour + 11) % 12 + 1)
        let offMinuteStr = String(format: "%02d", offMinute)
        let offPeriod = offHour < 12 ? "AM" : "PM"
        let offWheels = offApp.pickerWheels.allElementsBoundByIndex.filter(\.isHittable)
        XCTAssertEqual(offWheels.count, 3)
        offWheels[0].adjust(toPickerWheelValue: offHour12)
        offWheels[1].adjust(toPickerWheelValue: offMinuteStr)
        offWheels[2].adjust(toPickerWheelValue: offPeriod)

        offToggle.tap()
        XCTAssertEqual(offToggle.value as? String, "Off")
        capture("b2-3-explicit-off-before-save", app: offApp)

        offApp.buttons["sleep.saveAlarmButton"].tap()
        acceptNotificationPermissionIfNeeded()
        let playerBack = offApp.buttons["audioPlayer.back"]
        if playerBack.waitForExistence(timeout: 5) {
            playerBack.tap()
        }
        offApp.terminate()

        // Relaunch and verify saved date/time + Off state, then monitor entire due minute in foreground
        let relaunchedOff = authenticatedApplication(
            namespace: offNamespace,
            userID: offUser,
            premiumActive: true
        )
        relaunchedOff.launch()
        // Saving from Sleep starts Unwind even with the alarm off. A restored
        // session covers the tabs, which still exist in the accessibility tree.
        let session = relaunchedOff.otherElements["sleepSession.active"]
        let restoredSession = session.waitForExistence(timeout: 8)
        if restoredSession {
            relaunchedOff.buttons["sleepSession.minimize"].tap()
            XCTAssertTrue(session.waitForNonExistence(timeout: 5))
        }
        XCTAssertTrue(relaunchedOff.buttons["Sleep"].wait(for: \.isHittable, toEqual: true, timeout: 5))
        relaunchedOff.buttons["Sleep"].tap()
        let relaunchedToggle = relaunchedOff.buttons["sleep.alarmToggle"]
        XCTAssertTrue(relaunchedToggle.waitForExistence(timeout: 8))
        XCTAssertEqual(relaunchedToggle.value as? String, "Off")
        XCTAssertTrue(relaunchedOff.pickerWheels.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(relaunchedOff.pickerWheels.count, 3)
        XCTAssertEqual(relaunchedOff.pickerWheels.element(boundBy: 0).value as? String, offHour12)
        XCTAssertEqual(relaunchedOff.pickerWheels.element(boundBy: 1).value as? String, offMinuteStr)
        XCTAssertEqual(relaunchedOff.pickerWheels.element(boundBy: 2).value as? String, offPeriod)
        capture("b2-3-relaunched-still-off", app: relaunchedOff)

        // Also verify saved date in Manage schedules -> Alarm History, then return to Sleep
        relaunchedOff.buttons["Home"].tap()
        let manage = relaunchedOff.buttons["home.editSchedule"].firstMatch
        XCTAssertTrue(waitForExistenceByScrolling(manage, in: relaunchedOff, timeout: 8))
        makeHittable(manage, in: relaunchedOff)
        manage.tap()
        XCTAssertTrue(relaunchedOff.otherElements["schedule.alarmHistory"].waitForExistence(timeout: 8))
        let expectedDateText = offTarget.formatted(date: .abbreviated, time: .omitted)
        XCTAssertTrue(
            waitForExistenceByScrolling(
                relaunchedOff.staticTexts[expectedDateText],
                in: relaunchedOff
            ),
            "Saved Wake Only date '\(expectedDateText)' must persist after relaunch"
        )
        capture("b2-3-relaunched-history-date", app: relaunchedOff)
        relaunchedOff.buttons["schedule.history.back"].tap()
        XCTAssertTrue(relaunchedOff.buttons["Sleep"].waitForExistence(timeout: 5))
        relaunchedOff.buttons["Sleep"].tap()

        let dueMinuteEnd = Calendar.current.date(bySetting: .second, value: 59, of: offTarget)
            ?? offTarget.addingTimeInterval(60)
        let waitRemaining = max(65, dueMinuteEnd.timeIntervalSinceNow + 15)
        let didRing = relaunchedOff.buttons["Stop alarm"].waitForExistence(timeout: waitRemaining)
        XCTAssertFalse(didRing, "Explicitly Off alarm must NOT ring through its due minute")
        capture("b2-3-non-firing-confirmed", app: relaunchedOff)

        // Keep monitoring through the full due minute before ending this test's
        // session. Its Live Activity can otherwise outlive the app process.
        if restoredSession {
            relaunchedOff.buttons["Home"].tap()
            let resume = relaunchedOff.buttons["sleepSession.start"]
            XCTAssertTrue(resume.wait(for: \.isHittable, toEqual: true, timeout: 8))
            resume.tap()
            XCTAssertTrue(session.waitForExistence(timeout: 8))
            ensureEndSessionButtonVisible(in: relaunchedOff, sleepSession: session)
            relaunchedOff.buttons["sleepSession.end"].tap()
            XCTAssertTrue(session.waitForNonExistence(timeout: 5))
        }
        relaunchedOff.terminate()
    }
}
