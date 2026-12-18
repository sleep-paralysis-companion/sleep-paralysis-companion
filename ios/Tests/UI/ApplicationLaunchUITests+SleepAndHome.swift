import UIKit
import XCTest

extension ApplicationLaunchUITests {
    @MainActor
    func testB3_3B_UnifiedTonightAlarmEntryPoint() {
        let namespace = "ui-b3-3b-unified-\(UUID().uuidString)"
        let userID = UUID().uuidString
        let app = authenticatedApplication(
            namespace: namespace,
            userID: userID,
            premiumActive: true
        )
        app.launch()
        _ = app.buttons["Weekly"].waitForExistence(timeout: 15)
        completeShowcaseOnboarding(in: app, isEntitled: true)

        let homeTab = app.buttons["Home"]
        if homeTab.exists {
            homeTab.tap()
        }

        let homeToggle = app.buttons["home.alarmToggle"]
        XCTAssertTrue(homeToggle.waitForExistence(timeout: 8), app.debugDescription)
        let initialToggleValue = homeToggle.value as? String ?? ""
        XCTAssertEqual(initialToggleValue, "On")

        let summaryButton = app.buttons["home.scheduleSummary"]
        XCTAssertTrue(summaryButton.waitForExistence(timeout: 5))
        let detailsText = app.staticTexts["home.scheduleDetails"]
        XCTAssertTrue(detailsText.waitForExistence(timeout: 5))
        let detailsLabel = detailsText.label
        XCTAssertFalse(detailsLabel.isEmpty)

        // 1. Screenshot: Home before tapping the summary
        capture("b33b-01-home-before-summary", app: app)

        // 2. Tap Home summary -> must open SleepTabView (not AlarmScheduleEditorView)
        showHomeControl(summaryButton, in: app)
        summaryButton.tap()
        let sleepToggle = app.buttons["sleep.alarmToggle"]
        XCTAssertTrue(
            sleepToggle.waitForExistence(timeout: 5),
            "Tapping Tonight's Alarm summary on Home must open SleepTabView"
        )
        XCTAssertFalse(
            app.otherElements["schedule.editor"].exists,
            "Tapping Tonight's Alarm summary on Home must NOT open AlarmScheduleEditorView"
        )
        XCTAssertEqual(sleepToggle.value as? String, initialToggleValue)
        XCTAssertTrue(app.buttons["sleep.segment.full"].exists)
        XCTAssertTrue(app.buttons["sleep.soundSelector"].exists)
        XCTAssertTrue(app.buttons["sleep.saveAlarmButton"].exists)
        capture("b33b-02-sleep-from-home", app: app)

        // 3. Return to Home via Home tab, then tap home.scheduleDetails -> must also open SleepTabView
        homeTab.tap()
        XCTAssertTrue(homeToggle.waitForExistence(timeout: 5))
        XCTAssertTrue(detailsText.waitForExistence(timeout: 5))
        showHomeControl(detailsText, in: app)
        detailsText.tap()
        XCTAssertTrue(
            sleepToggle.waitForExistence(timeout: 5),
            "Tapping home.scheduleDetails on Home must open SleepTabView"
        )
        XCTAssertFalse(app.otherElements["schedule.editor"].exists)
        XCTAssertEqual(sleepToggle.value as? String, initialToggleValue)

        // 4. Return to Home and open Sleep directly from the tab bar -> must match
        homeTab.tap()
        XCTAssertTrue(homeToggle.waitForExistence(timeout: 5))
        app.buttons["Sleep"].tap()
        XCTAssertTrue(sleepToggle.waitForExistence(timeout: 5))
        XCTAssertEqual(sleepToggle.value as? String, initialToggleValue)
        XCTAssertTrue(app.buttons["sleep.segment.full"].exists)
        XCTAssertTrue(app.buttons["sleep.soundSelector"].exists)
        XCTAssertTrue(app.buttons["sleep.saveAlarmButton"].exists)
        capture("b33b-03-sleep-from-tab-bar", app: app)

        // 5. Return to Home and tap Home toggle -> must toggle Off WITHOUT opening Sleep
        homeTab.tap()
        XCTAssertTrue(homeToggle.waitForExistence(timeout: 5))
        homeToggle.tap()
        XCTAssertEqual(homeToggle.value as? String, "Off")
        XCTAssertFalse(
            sleepToggle.exists,
            "Toggling Home alarm On/Off must NOT open Sleep"
        )

        // 6. Manage schedules must still open Alarm History
        let manage = app.buttons["home.editSchedule"].firstMatch
        XCTAssertTrue(waitForExistenceByScrolling(manage, in: app, timeout: 8))
        makeHittable(manage, in: app)
        manage.tap()
        XCTAssertTrue(
            app.otherElements["schedule.alarmHistory"].waitForExistence(timeout: 8),
            "Manage schedules must still open AlarmHistoryView"
        )

        app.terminate()
    }

    @MainActor
    func testB3_3C_AlarmWarningBannerLayoutAndControls() {
        let namespace = "ui-b3-3c-banner-\(UUID().uuidString)"
        let userID = UUID().uuidString
        let app = authenticatedApplication(
            namespace: namespace,
            userID: userID,
            premiumActive: true
        )
        app.launch()
        _ = app.buttons["Weekly"].waitForExistence(timeout: 15)
        completeShowcaseOnboarding(in: app, isEntitled: true)

        let homeTab = app.buttons["Home"]
        if homeTab.exists {
            homeTab.tap()
        }

        let banner = app.descendants(matching: .any)["feedback.banner"].firstMatch
        XCTAssertTrue(banner.waitForExistence(timeout: 6), "Alarm permission warning banner must be visible")

        let dismissButton = app.buttons["Dismiss message"]
        XCTAssertTrue(dismissButton.exists && dismissButton.isHittable)
        XCTAssertGreaterThanOrEqual(dismissButton.frame.width, 43.5)
        XCTAssertGreaterThanOrEqual(dismissButton.frame.height, 43.5)

        let greetingText = app.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH %@", "Good ")
        ).firstMatch
        XCTAssertTrue(greetingText.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(
            greetingText.frame.minY,
            banner.frame.maxY,
            "Home greeting must sit below the warning banner without overlap"
        )
        capture("b33c-01-home-warning-visible", app: app)

        // Open Sleep through the Home summary without dismissing the warning
        let summaryButton = app.buttons["home.scheduleSummary"]
        XCTAssertTrue(summaryButton.waitForExistence(timeout: 5))
        showHomeControl(summaryButton, in: app)
        summaryButton.tap()

        XCTAssertTrue(banner.exists, "Warning banner must remain visible on Sleep")

        let sleepHeading = app.staticTexts["Sleep Setup"]
        XCTAssertTrue(sleepHeading.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(
            sleepHeading.frame.minY,
            banner.frame.maxY,
            "Sleep heading must sit below the warning banner"
        )

        let sleepToggle = app.buttons["sleep.alarmToggle"]
        XCTAssertTrue(
            sleepToggle.exists && sleepToggle.isHittable,
            "Alarm toggle must be hittable while warning is visible"
        )
        XCTAssertGreaterThanOrEqual(sleepToggle.frame.minY, banner.frame.maxY)

        let fullAlarm = app.buttons["sleep.segment.full"]
        let wakeOnly = app.buttons["sleep.segment.wakeOnly"]
        XCTAssertTrue(fullAlarm.exists && fullAlarm.isHittable)
        XCTAssertTrue(wakeOnly.exists && wakeOnly.isHittable)
        XCTAssertGreaterThanOrEqual(fullAlarm.frame.minY, banner.frame.maxY)
        XCTAssertGreaterThanOrEqual(wakeOnly.frame.minY, banner.frame.maxY)

        capture("b33c-02-sleep-warning-visible", app: app)

        // Toggle Alarm On/Off and restore original value while warning is still active
        let initialValue = sleepToggle.value as? String ?? ""
        XCTAssertFalse(initialValue.isEmpty)
        sleepToggle.tap()
        let toggledValue = sleepToggle.value as? String ?? ""
        XCTAssertNotEqual(toggledValue, initialValue)
        sleepToggle.tap()
        XCTAssertEqual(sleepToggle.value as? String ?? "", initialValue)

        // Switch to Wake Only and back to Full Alarm while warning is still active
        wakeOnly.tap()
        XCTAssertTrue(app.descendants(matching: .any)["sleep.wakeOnlyPage"].firstMatch.waitForExistence(timeout: 4))
        fullAlarm.tap()
        XCTAssertTrue(app.descendants(matching: .any)["sleep.fullAlarmPage"].firstMatch.waitForExistence(timeout: 4))

        // Dismiss the warning and verify layout recovers without a blank gap
        let headingMinYWithBanner = sleepHeading.frame.minY
        dismissButton.tap()
        XCTAssertFalse(banner.waitForExistence(timeout: 2), "Warning banner must disappear after dismissal")
        XCTAssertLessThan(
            sleepHeading.frame.minY,
            headingMinYWithBanner,
            "Sleep heading must move up to reclaim vertical space after banner dismissal"
        )
        XCTAssertLessThan(sleepHeading.frame.minY, 130, "Layout must recover without a blank gap")

        capture("b33c-03-sleep-after-dismissal", app: app)
        app.terminate()
    }

    @MainActor
    func testB3_3D_HomeBottomNavigationOverlapAndScrolling() {
        let namespace = "ui-b3-3d-home-\(UUID().uuidString)"
        let userID = UUID().uuidString
        let app = authenticatedApplication(
            namespace: namespace,
            userID: userID,
            premiumActive: true
        )
        app.launch()
        _ = app.buttons["Weekly"].waitForExistence(timeout: 15)
        completeShowcaseOnboarding(in: app, isEntitled: true)

        let homeTab = app.buttons["Home"]
        if homeTab.exists {
            homeTab.tap()
        }

        let banner = app.descendants(matching: .any)["feedback.banner"].firstMatch
        XCTAssertTrue(banner.waitForExistence(timeout: 6), "Alarm permission warning banner must be visible")

        let greetingText = app.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH %@", "Good ")
        ).firstMatch
        XCTAssertTrue(greetingText.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(
            greetingText.frame.minY,
            banner.frame.maxY,
            "Home greeting must sit below the warning banner"
        )

        capture("b33d-01-home-warning-visible", app: app)

        // Dismiss the warning banner and verify layout recovers
        let dismissButton = app.buttons["Dismiss message"]
        XCTAssertTrue(dismissButton.exists && dismissButton.isHittable)
        let greetingMinYWithBanner = greetingText.frame.minY
        dismissButton.tap()
        XCTAssertFalse(banner.waitForExistence(timeout: 2), "Warning banner must disappear after dismissal")
        XCTAssertLessThan(
            greetingText.frame.minY,
            greetingMinYWithBanner,
            "Home greeting must move up after banner dismissal"
        )

        let tabBarCapsuleTopY = homeTab.frame.minY - 5
        let scheduleSummary = app.buttons["home.scheduleSummary"]
        let alarmToggle = app.buttons["home.alarmToggle"]
        let scheduleDetails = app.staticTexts["home.scheduleDetails"]
        XCTAssertTrue(scheduleSummary.waitForExistence(timeout: 5))
        XCTAssertTrue(alarmToggle.exists && alarmToggle.isHittable)
        XCTAssertTrue(scheduleDetails.exists)
        XCTAssertLessThanOrEqual(
            scheduleDetails.frame.maxY,
            tabBarCapsuleTopY,
            "Tonight's Alarm card must be completely above the bottom navigation bar without warning"
        )

        capture("b33d-02-home-without-warning", app: app)

        // Scroll slightly to bring Tonight's Alarm + Manage schedules comfortably into view
        let scrollView = app.scrollViews.firstMatch
        XCTAssertTrue(scrollView.exists)
        scrollView.swipeUp(velocity: .slow)

        XCTAssertTrue(alarmToggle.isHittable)
        XCTAssertLessThanOrEqual(alarmToggle.frame.maxY, tabBarCapsuleTopY)
        XCTAssertLessThanOrEqual(scheduleDetails.frame.maxY, tabBarCapsuleTopY)

        capture("b33d-03-home-scrolled-alarm-card", app: app)

        // Verify Home alarm toggle is independently tappable
        let initialToggleValue = alarmToggle.value as? String ?? ""
        XCTAssertFalse(initialToggleValue.isEmpty)
        alarmToggle.tap()
        let toggledValue = alarmToggle.value as? String ?? ""
        XCTAssertNotEqual(toggledValue, initialToggleValue, "Alarm toggle must update independently")
        alarmToggle.tap()
        XCTAssertEqual(
            alarmToggle.value as? String ?? "",
            initialToggleValue,
            "Alarm toggle must restore original state"
        )

        // Verify Tonight's Alarm summary opens Sleep tab and Home tab returns
        showHomeControl(scheduleSummary, in: app)
        scheduleSummary.tap()
        XCTAssertTrue(app.staticTexts["Sleep Setup"].waitForExistence(timeout: 5), "Summary must open Sleep tab")
        homeTab.tap()
        XCTAssertTrue(app.descendants(matching: .any)["home.screen"].firstMatch.waitForExistence(timeout: 5))

        // Verify Manage schedules is tappable without hitting bottom navigation bar
        let manageSchedules = app.buttons["home.editSchedule"]
        makeHittable(manageSchedules, in: app)
        showHomeControl(manageSchedules, in: app)
        XCTAssertTrue(manageSchedules.isHittable)
        XCTAssertLessThanOrEqual(manageSchedules.frame.maxY, tabBarCapsuleTopY)
        manageSchedules.tap()
        XCTAssertTrue(
            app.descendants(matching: .any)["schedule.alarmHistory"].firstMatch.waitForExistence(timeout: 5),
            "Manage schedules must open schedules screen rather than selecting a bottom tab"
        )
        let historyBackButton = app.buttons["schedule.history.back"]
        XCTAssertTrue(historyBackButton.waitForExistence(timeout: 4))
        historyBackButton.tap()
        XCTAssertTrue(app.descendants(matching: .any)["home.screen"].firstMatch.waitForExistence(timeout: 5))

        // Scroll to the final Home actions
        let checkInHistory = app.buttons["home.checkInHistory"]
        makeHittable(checkInHistory, in: app)
        scrollView.swipeUp(velocity: .slow)

        XCTAssertTrue(app.buttons["home.calmYourMind"].exists)
        XCTAssertTrue(app.buttons["home.morningCheckIn"].exists)
        XCTAssertTrue(checkInHistory.exists && checkInHistory.isHittable)
        XCTAssertLessThanOrEqual(
            checkInHistory.frame.maxY,
            tabBarCapsuleTopY,
            "Final Home action must scroll fully above the bottom navigation bar"
        )
        let trailingGap = tabBarCapsuleTopY - checkInHistory.frame.maxY
        XCTAssertLessThan(
            trailingGap,
            100,
            "Home must not have excessive trailing blank space below Check-in history (gap=\(trailingGap))"
        )

        capture("b33d-04-home-scrolled-final-actions", app: app)
        app.terminate()
    }

    @MainActor
    func testB3_3E_AlarmToggleDesignAndSync() {
        let namespace = "ui-b3-3e-toggle-\(UUID().uuidString)"
        let userID = UUID().uuidString
        let app = authenticatedApplication(
            namespace: namespace,
            userID: userID,
            premiumActive: true
        )
        app.launch()
        _ = app.buttons["Weekly"].waitForExistence(timeout: 15)
        completeShowcaseOnboarding(in: app, isEntitled: true)

        let homeTab = app.buttons["Home"]
        if homeTab.exists {
            homeTab.tap()
        }

        let dismissBannerIfPresent: () -> Void = {
            let dismissButton = app.buttons["Dismiss message"]
            if dismissButton.waitForExistence(timeout: 2), dismissButton.isHittable {
                dismissButton.tap()
                _ = app.descendants(matching: .any)["feedback.banner"].firstMatch.waitForExistence(timeout: 1)
            }
        }
        dismissBannerIfPresent()

        // 1. Home alarm On
        let homeToggle = app.buttons["home.alarmToggle"]
        XCTAssertTrue(homeToggle.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(homeToggle.isHittable)
        XCTAssertGreaterThanOrEqual(homeToggle.frame.height, 48)
        XCTAssertGreaterThanOrEqual(homeToggle.frame.width, 44)
        XCTAssertEqual(homeToggle.label, "Tonight's alarm")
        XCTAssertEqual(homeToggle.value as? String, "On")
        capture("b33e-01-home-alarm-on", app: app)

        // 2. Tap Home alarm Off (must not open editor or start playback)
        homeToggle.tap()
        dismissBannerIfPresent()
        XCTAssertEqual(homeToggle.value as? String, "Off")
        XCTAssertGreaterThanOrEqual(homeToggle.frame.height, 48)
        XCTAssertGreaterThanOrEqual(homeToggle.frame.width, 44)
        XCTAssertTrue(homeToggle.isHittable)
        XCTAssertTrue(app.descendants(matching: .any)["home.screen"].firstMatch.exists)
        XCTAssertFalse(app.otherElements["schedule.editor"].exists)
        XCTAssertFalse(app.otherElements["audioPlayer.screen"].exists)
        capture("b33e-02-home-alarm-off", app: app)

        // 3. Verify Sleep reflects Off
        app.buttons["Sleep"].tap()
        dismissBannerIfPresent()
        let sleepToggle = app.buttons["sleep.alarmToggle"]
        XCTAssertTrue(sleepToggle.waitForExistence(timeout: 5))
        XCTAssertTrue(sleepToggle.isHittable)
        XCTAssertGreaterThanOrEqual(sleepToggle.frame.height, 48)
        XCTAssertGreaterThanOrEqual(sleepToggle.frame.width, 44)
        XCTAssertEqual(sleepToggle.label, "Tonight's alarm")
        XCTAssertEqual(sleepToggle.value as? String, "Off")
        capture("b33e-04-sleep-alarm-off", app: app)

        // 4. Tap Sleep alarm On (must not open editor or start playback)
        sleepToggle.tap()
        dismissBannerIfPresent()
        XCTAssertEqual(sleepToggle.value as? String, "On")
        XCTAssertGreaterThanOrEqual(sleepToggle.frame.height, 48)
        XCTAssertGreaterThanOrEqual(sleepToggle.frame.width, 44)
        XCTAssertTrue(sleepToggle.isHittable)
        XCTAssertFalse(app.otherElements["schedule.editor"].exists)
        XCTAssertFalse(app.otherElements["audioPlayer.screen"].exists)
        capture("b33e-03-sleep-alarm-on", app: app)

        // 5. Verify Home reflects On
        homeTab.tap()
        XCTAssertTrue(homeToggle.waitForExistence(timeout: 5))
        XCTAssertEqual(homeToggle.value as? String, "On")
        XCTAssertTrue(homeToggle.isHittable)

        app.terminate()
    }
}
