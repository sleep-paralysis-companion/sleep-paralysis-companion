import UIKit
import XCTest

extension ApplicationLaunchUITests {
    @MainActor
    func testQA_B3_ContinuousFreeJourney() {
        continueAfterFailure = true
        let ns = "qa-b3-free-\(UUID().uuidString)"
        let uid = UUID().uuidString
        var app = authenticatedApplication(namespace: ns, userID: uid, premiumActive: false)
        app.launch()
        _ = app.buttons["Weekly"].waitForExistence(timeout: 15)
        completeShowcaseOnboarding(in: app, isEntitled: false)

        // 1. Home Summary -> Sleep tab & back to Home; Home Alarm Toggle
        let summaryBtn = app.buttons["home.scheduleSummary"]
        makeHittable(summaryBtn, in: app)
        capture("b3-free-01-home-summary", app: app)
        showHomeControl(summaryBtn, in: app)
        summaryBtn.tap()
        let sleepShownFromSummary = app.buttons["sleep.alarmToggle"].waitForExistence(timeout: 5)
        qaLog("b3-free-home-summary-sleep-tab", sleepShownFromSummary, "Home summary opens SleepTabView", app: app)
        app.buttons["Home"].tap()
        sleep(1)

        // 2. Sleep tab top toggle prominence & sync
        app.buttons["Sleep"].tap()
        let sleepToggle = app.buttons["sleep.alarmToggle"]
        let toggleVisible = sleepToggle.waitForExistence(timeout: 5) && sleepToggle.isHittable
        qaLog(
            "b3-free-sleep-toggle",
            toggleVisible,
            "sleep.alarmToggle frame=\(sleepToggle.frame) value=\(sleepToggle.value ?? "nil")",
            app: app
        )
        if toggleVisible {
            let beforeVal = sleepToggle.value as? String ?? ""
            sleepToggle.tap()
            sleep(1)
            let flippedVal = sleepToggle.value as? String ?? ""
            qaLog(
                "b3-free-sleep-toggle-flip",
                flippedVal != beforeVal,
                "Flipped from \(beforeVal) to \(flippedVal)",
                app: app
            )
            sleepToggle.tap()
            sleep(1)
        }

        exerciseFreeSleepSession(in: app)

        exerciseFreeAudioPlayer(in: app)

        // 5. Free Gates on Home: Morning check-in & Check-in history
        let checkInCard = app.buttons["home.morningCheckIn"]
        _ = scrollToElement(checkInCard, in: app)
        if checkInCard.exists, checkInCard.isHittable {
            checkInCard.tap()
        }
        let paywallTitle = app.staticTexts["paywall.plan.title"]
        qaLog(
            "b3-free-gate-checkin",
            paywallTitle.waitForExistence(timeout: 5),
            "Morning check-in gated by Paywall",
            app: app
        )
        if app.buttons["paywall.dismiss"].exists {
            app.buttons["paywall.dismiss"].tap(); sleep(1)
        }

        // 6. Me Tab -> Edit Profile -> Terminate & Relaunch -> Home
        returnToTabShell(in: app)
        app.buttons["Me"].tap()
        let freeBadge = app.staticTexts["me.badge.free"].waitForExistence(timeout: 1)
        qaLog("b3-free-me-badge", freeBadge, "FREE badge visible on Me", app: app)
        let editProfile = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Edit Profile'")).firstMatch
        guard waitForExistenceByScrolling(editProfile, in: app, timeout: 5),
              tapVisibleMeRow(editProfile, in: app, checkpoint: "b3-free-edit-visible")
        else { return XCTFail(app.debugDescription) }
        let nameField = app.textFields["profile.displayName"]
        guard nameField.waitForExistence(timeout: 5) else { return XCTFail(app.debugDescription) }
        nameField.tap()
        nameField.typeText("QA Free")
        app.buttons["Save"].tap()
        qaLog(
            "b3-free-edit-profile",
            app.staticTexts["Hi, QA Free"].waitForExistence(timeout: 1),
            "Greeting updated to Hi, QA Free",
            app: app
        )

        app.terminate()
        app = authenticatedApplication(namespace: ns, userID: uid, premiumActive: false)
        app.launch()
        if app.otherElements["sleepSession.active"].waitForExistence(timeout: 3) {
            if app.buttons["sleepSession.minimize"].exists {
                app.buttons["sleepSession.minimize"].tap()
                sleep(1)
            }
        }
        let restoredShell = app.buttons["Me"].waitForExistence(timeout: 10) && app.buttons["Home"].exists
        qaLog("b3-free-relaunch-shell", restoredShell, "Relaunched into restored tab shell with same account", app: app)
        app.terminate()
    }

    @MainActor
    func testQA_B3_ContinuousEntitledJourney() {
        continueAfterFailure = true
        let ns = "qa-b3-ent-\(UUID().uuidString)"
        let uid = UUID().uuidString
        var app = authenticatedApplication(namespace: ns, userID: uid, premiumActive: true)
        app.launch()
        _ = app.buttons["Weekly"].waitForExistence(timeout: 15)
        completeShowcaseOnboarding(in: app, isEntitled: true)

        // 1. Morning Check-in: Q1 Skip creates NOTHING
        let checkInCard = app.buttons["home.morningCheckIn"]
        makeHittable(checkInCard, in: app)
        checkInCard.tap()
        let flow = app.otherElements["morningCheckIn.flow"]
        qaLog("b3-ent-checkin-open", flow.waitForExistence(timeout: 5), "Entitled Morning check-in unlocked", app: app)
        if app.buttons["morningCheckIn.skip"].exists {
            app.buttons["morningCheckIn.skip"].tap()
            sleep(1)
        }
        let histCard = app.buttons["home.checkInHistory"]
        makeHittable(histCard, in: app)
        histCard.tap()
        sleep(1)
        qaLog(
            "b3-ent-checkin-q1-skip-empty",
            app.staticTexts["No history yet"].exists,
            "Q1 Skip created no history entry",
            app: app
        )
        navigateBack(in: app)

        // 2. Morning Check-in Branch YES + Duplicate NO blocked
        _ = scrollToElement(checkInCard, in: app)
        checkInCard.tap()
        if app.buttons["Yes, I had an episode"].waitForExistence(timeout: 5) {
            app.buttons["Yes, I had an episode"].tap()
            sleep(1)
            let shaken = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Still a bit shaken'")).firstMatch
            if shaken.waitForExistence(timeout: 3) {
                shaken.tap(); sleep(1)
            }
            if app.buttons["morningCheckIn.skip"]
                .waitForExistence(timeout: 3)
            {
                app.buttons["morningCheckIn.skip"].tap(); sleep(1)
            }
            let calming = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Calming Audio'")).firstMatch
            if calming.waitForExistence(timeout: 3) {
                calming.tap(); sleep(1)
            }
            let retHome = app.buttons["Return To Home"]
            qaLog(
                "b3-ent-checkin-yes-submitted",
                retHome.waitForExistence(timeout: 5),
                "Episode YES check-in completed",
                app: app
            )
            if retHome.exists {
                retHome.tap(); sleep(1)
            }
        }

        _ = scrollToElement(checkInCard, in: app)
        checkInCard.tap()
        if app.buttons["No, I did not have an episode"].waitForExistence(timeout: 5) {
            app.buttons["No, I did not have an episode"].tap()
            sleep(1)
            let helped = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Audio helped'")).firstMatch
            if helped.waitForExistence(timeout: 3) {
                helped.tap(); sleep(1)
            }
            let inlineError = app.staticTexts["morningCheckIn.saveError"]
            let editToday = app.buttons["morningCheckIn.editToday"]
            let blocked = inlineError.waitForExistence(timeout: 5) && !app.buttons["Return To Home"].exists && editToday
                .waitForExistence(timeout: 5)
            qaLog(
                "b3-ent-checkin-duplicate-blocked",
                blocked,
                "Duplicate same-day check-in blocked with Edit today offer",
                app: app
            )
            app.buttons["morningCheckIn.close"].tap()
        }

        // 3. Me Entitled + Terminate & Relaunch -> Home
        returnToTabShell(in: app)
        app.buttons["Me"].tap()
        sleep(1)
        qaLog("b3-ent-me-badge", app.staticTexts["me.badge.premium"].exists, "PREMIUM badge visible", app: app)
        app.terminate()
        app = authenticatedApplication(namespace: ns, userID: uid, premiumActive: true)
        app.launch()
        if app.otherElements["sleepSession.active"].waitForExistence(timeout: 3) {
            if app.buttons["sleepSession.minimize"].exists {
                app.buttons["sleepSession.minimize"].tap()
                sleep(1)
            }
        }
        let restoredShell = app.buttons["Me"].waitForExistence(timeout: 10) && app.buttons["Home"].exists
        qaLog("b3-ent-relaunch-shell", restoredShell, "Entitled relaunch -> restored tab shell", app: app)
        app.terminate()
    }

    @MainActor
    private func exerciseFreeSleepSession(in app: XCUIApplication) {
        // 3. Sleep Session: Start -> Episode -> Pause -> Minimize -> Reopen -> End
        app.buttons["Home"].tap()
        sleep(1)
        let startSession = app.buttons["sleepSession.start"]
        makeHittable(startSession, in: app)
        startSession.tap()
        let sessionActive = app.otherElements["sleepSession.active"].waitForExistence(timeout: 5)
        qaLog("b3-free-sleep-session-start", sessionActive, "SleepSessionView presented", app: app)
        if sessionActive {
            let epBtn = app.buttons["sleepSession.episode"]
            if epBtn.waitForExistence(timeout: 3) {
                epBtn.tap()
                sleep(1)
                let pauseShown = app.buttons["Pause grounding audio"].exists
                qaLog(
                    "b3-free-sleep-session-episode-play",
                    pauseShown,
                    "Manual episode switched CTA to Pause grounding audio",
                    app: app
                )
                if pauseShown {
                    app.buttons["Pause grounding audio"].tap()
                    sleep(1)
                    qaLog(
                        "b3-free-sleep-session-pause",
                        app.buttons["Resume grounding audio"].exists,
                        "Paused -> Resume grounding audio",
                        app: app
                    )
                }
            }
            if app.buttons["sleepSession.minimize"].exists {
                app.buttons["sleepSession.minimize"].tap()
                sleep(1)
                qaLog(
                    "b3-free-sleep-session-minimize",
                    app.buttons["home.manualEpisode"].exists,
                    "Minimized back to Home",
                    app: app
                )
            }
            makeHittable(startSession, in: app)
            startSession.tap()
            sleep(1)
            if !app.buttons["sleepSession.end"].exists {
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()
                sleep(1)
            }
            if app.buttons["sleepSession.end"].exists {
                app.buttons["sleepSession.end"].tap()
                sleep(1)
            }
            qaLog(
                "b3-free-sleep-session-end",
                app.buttons["home.manualEpisode"].waitForExistence(timeout: 5),
                "Ended sleep session -> Home",
                app: app
            )
        }
    }

    @MainActor
    private func exerciseFreeAudioPlayer(in app: XCUIApplication) {
        // 4. Audio Player via Calm your mind: immediate Back without dismissing banner (DEF-003 fixed)
        let calmBtn = app.buttons["home.calmYourMind"]
        makeHittable(calmBtn, in: app)
        calmBtn.tap()
        let playerShown = app.otherElements["audioPlayer.screen"].waitForExistence(timeout: 5)
        qaLog("b3-free-player-open", playerShown, "Sleep Player opened from Calm your mind", app: app)
        if playerShown {
            if app.buttons["audioPlayer.track.slow-unwind"].exists {
                app.buttons["audioPlayer.track.slow-unwind"].tap()
                sleep(1)
                if app.buttons["paywall.dismiss"].exists {
                    app.buttons["paywall.dismiss"].tap()
                    sleep(1)
                }
            }
            let backBtn = app.buttons["audioPlayer.back"]
            qaLog(
                "b3-free-player-back-hittable",
                backBtn.exists && backBtn.isHittable,
                "audioPlayer.back hittable",
                app: app
            )
            backBtn.tap()
            sleep(1)
            qaLog(
                "b3-free-player-back",
                !app.otherElements["audioPlayer.screen"].exists,
                "Returned from Sleep Player immediately",
                app: app
            )
        }
    }
}
