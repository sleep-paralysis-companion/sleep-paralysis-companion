import AlarmKit
import Foundation
@testable import SleepParalysisCompanion
import XCTest

extension SleepTabTonightScheduleTests {
    @MainActor
    func testB31_DeleteScheduleUI_RetainsScheduleAndPartialRetryStateWhenWakeCancelFails() async throws {
        let namespace = "b31-del-fail-\(UUID().uuidString)"
        let location = LocalStoreLocation(namespace: namespace)
        defer {
            if let dbURL = try? location.databaseURL() {
                try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent())
            }
        }
        let store = IntegratedPhase1Store(
            location: location,
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain())
        )
        let db = try LocalDatabase(path: location.databaseURL().path)
        let userID = UUID()
        let profile = try await db.activateAuthenticatedProfile(
            userID: userID,
            provider: .apple,
            sessionExpiresAt: Date().addingTimeInterval(3600),
            now: Date()
        )
        let wakeScheduler = AuthorizedTestWakeAlarmScheduler()
        let model = makeTestAppModel(
            store: store,
            wakeAlarms: WakeAlarmService(scheduler: wakeScheduler)
        )
        model.setLaunchDestinationForTesting(.home)
        model.setSessionForTesting(profileID: profile.id, userID: userID)

        let scheduleA = ScheduleUIModel(
            name: "Morning A",
            kind: .sleep,
            bedtimeHour: 22,
            bedtimeMinute: 30,
            wakeHour: 6,
            wakeMinute: 30,
            repeatWeekdaysMask: 0b0111_1111,
            bedtimeReminderLeadMinutes: 15,
            preWakeReminderLeadMinutes: 15,
            wakeAudio: .bundled(id: SystemAudioAssets.defaultAlarmAssetID, title: "Gentle rise"),
            isEnabled: true
        )
        XCTAssertTrue(model.saveScheduleUI(scheduleA))

        let gentleID = WakeAlarmService.deterministicAlarmID(scheduleID: scheduleA.id, role: .gentleAudio)
        let finalID = WakeAlarmService.deterministicAlarmID(scheduleID: scheduleA.id, role: .finalWake)
        try await waitUntil {
            wakeScheduler.activeAlarmIDs.contains(gentleID) && wakeScheduler.activeAlarmIDs.contains(finalID)
        }

        // Inject partial cancellation failure: gentle succeeds, final fails.
        wakeScheduler.failCancelIDs = [finalID]
        model.deleteScheduleUI(scheduleA)

        try await waitUntil {
            model.feedbackMessage != nil || model.alarmSchedules.isEmpty
        }

        // Must NOT delete from memory or SQLite when WakeAlarmService.cancel fails!
        XCTAssertTrue(
            model.alarmSchedules.contains(where: { $0.id == scheduleA.id }),
            "Schedule must be retained when wake alarm cancellation fails"
        )
        let persistedAfterFail = try await db.alarmSchedules(profileID: profile.id)
        XCTAssertTrue(
            persistedAfterFail.contains(where: { $0.id == scheduleA.id }),
            "SQLite record must not be deleted when wake alarm cancellation fails"
        )
        XCTAssertEqual(model.alarmSchedulingStates[scheduleA.id]?.systemState, .failed)
        XCTAssertNil(model.alarmSchedulingStates[scheduleA.id]?.gentleAlarmID)
        XCTAssertEqual(model.alarmSchedulingStates[scheduleA.id]?.finalAlarmID, finalID.uuidString)
        XCTAssertEqual(model.scheduleReconciliationWarnings[scheduleA.id]?.service, .wakeAlarmCancellation)
        XCTAssertTrue(
            model.scheduleReconciliationWarnings[scheduleA.id]?.message
                .localizedCaseInsensitiveContains("final") == true
        )
    }

    @MainActor
    func testB31_SimultaneousSyncQueueAndWakeWarningsArePreservedIndependently() async throws {
        final class QueueFailToggle: @unchecked Sendable {
            var shouldFailQueue = true
        }
        let toggle = QueueFailToggle()
        let namespace = "b31-multi-warn-\(UUID().uuidString)"
        let location = LocalStoreLocation(namespace: namespace)
        defer {
            if let dbURL = try? location.databaseURL() {
                try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent())
            }
        }
        let store = IntegratedPhase1Store(
            location: location,
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain()),
            alarmSaveHook: { phase, _ in
                if case .afterSQLiteCommitBeforeQueue = phase, toggle.shouldFailQueue {
                    throw NSError(domain: "TestSyncQueue", code: 55)
                }
            }
        )
        let db = try LocalDatabase(path: location.databaseURL().path)
        let userID = UUID()
        let profile = try await db.activateAuthenticatedProfile(
            userID: userID,
            provider: .apple,
            sessionExpiresAt: Date().addingTimeInterval(3600),
            now: Date()
        )
        let wakeScheduler = DeniedTestWakeAlarmScheduler()
        let model = makeTestAppModel(
            store: store,
            wakeAlarms: WakeAlarmService(scheduler: wakeScheduler)
        )
        model.setLaunchDestinationForTesting(.home)
        model.setSessionForTesting(profileID: profile.id, userID: userID)

        var draft = model.tonightScheduleUIModel
        draft.name = "Dual Warning Alarm"
        draft.isEnabled = true

        XCTAssertTrue(model.saveTonightScheduleDraft(draft, immediate: true))
        try await waitUntil {
            model.wakeAlarmOutcome == .denied
        }

        // Both syncQueue AND wakeAlarmPermission warnings must be preserved simultaneously!
        let message = model.feedbackMessage ?? ""
        XCTAssertTrue(
            message.localizedCaseInsensitiveContains("sync queuing failed"),
            "Expected sync queue warning to be preserved alongside wake warning, got: \(message)"
        )
        XCTAssertTrue(
            message.localizedCaseInsensitiveContains("alarm authorization"),
            "Expected wake permission warning to be preserved, got: \(message)"
        )
    }

    @MainActor
    func testB31_OnboardingPreservesWakeFailureWithoutObstructingCheckout() async throws {
        let namespace = "b31-onboard-\(UUID().uuidString)"
        let location = LocalStoreLocation(namespace: namespace)
        defer {
            if let dbURL = try? location.databaseURL() {
                try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent())
            }
        }
        let store = IntegratedPhase1Store(
            location: location,
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain())
        )
        let db = try LocalDatabase(path: location.databaseURL().path)
        let userID = UUID()
        let profile = try await db.activateAuthenticatedProfile(
            userID: userID,
            provider: .apple,
            sessionExpiresAt: Date().addingTimeInterval(3600),
            now: Date()
        )
        let wakeScheduler = DeniedTestWakeAlarmScheduler()
        let model = makeTestAppModel(
            store: store,
            wakeAlarms: WakeAlarmService(scheduler: wakeScheduler)
        )
        model.setSessionForTesting(profileID: profile.id, userID: userID)
        model.setLaunchDestinationForTesting(.sleepSchedule)

        model.saveSleepSchedule(SleepSchedule.defaultValue, requestPermission: true)
        try await waitUntil {
            model.launchDestination == .chooseYourPlan && model.wakeAlarmOutcome == .denied
        }

        // Checkout must not be obstructed by AppFeedbackBanner
        XCTAssertNil(model.feedbackMessage)
        // Real denial/failure must still be recorded for the next Home/schedule surface
        XCTAssertFalse(
            model.scheduleReconciliationWarnings.isEmpty,
            "Onboarding must preserve wake alarm warnings rather than discarding them"
        )

        model.skipOnboardingPlan()
        XCTAssertEqual(model.launchDestination, .home)
        XCTAssertNotNil(
            model.feedbackMessage,
            "Preserved wake alarm warning must surface once onboarding checkout completes"
        )
    }

    @MainActor
    func testB31_SaveScheduleUI_DoesNotNavigateBeforeDurableLocalCommit() async throws {
        actor Gate {
            private var continuation: CheckedContinuation<Void, Never>?
            func wait() async {
                await withCheckedContinuation { cont in
                    continuation = cont
                }
            }

            func resume() {
                continuation?.resume()
                continuation = nil
            }
        }
        let gate = Gate()
        final class WriteControl: @unchecked Sendable {
            var shouldSuspend = true
            var shouldFail = true
        }
        let control = WriteControl()
        let namespace = "b31-nav-commit-\(UUID().uuidString)"
        let location = LocalStoreLocation(namespace: namespace)
        defer {
            if let dbURL = try? location.databaseURL() {
                try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent())
            }
        }
        let store = IntegratedPhase1Store(
            location: location,
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain()),
            alarmSaveHook: { phase, _ in
                if case .beforeSQLiteWrite = phase {
                    if control.shouldSuspend {
                        control.shouldSuspend = false
                        await gate.wait()
                    }
                    if control.shouldFail {
                        throw NSError(domain: "TestSQLite", code: 77)
                    }
                }
            }
        )
        let db = try LocalDatabase(path: location.databaseURL().path)
        let userID = UUID()
        let profile = try await db.activateAuthenticatedProfile(
            userID: userID,
            provider: .apple,
            sessionExpiresAt: Date().addingTimeInterval(3600),
            now: Date()
        )
        let wakeScheduler = AuthorizedTestWakeAlarmScheduler()
        let model = makeTestAppModel(
            store: store,
            wakeAlarms: WakeAlarmService(scheduler: wakeScheduler)
        )
        model.setLaunchDestinationForTesting(.home)
        model.setSessionForTesting(profileID: profile.id, userID: userID)
        model.selectedTab = .home
        model.setPath([.alarmHistory, .alarmScheduleEditor])

        let draft = ScheduleUIModel(
            name: "Editor Save",
            kind: .sleep,
            bedtimeHour: 22,
            bedtimeMinute: 0,
            wakeHour: 6,
            wakeMinute: 0,
            repeatWeekdaysMask: 0b0111_1111,
            bedtimeReminderLeadMinutes: 15,
            preWakeReminderLeadMinutes: 15,
            wakeAudio: .bundled(id: SystemAudioAssets.defaultAlarmAssetID, title: "Gentle rise"),
            isEnabled: true
        )

        XCTAssertTrue(model.saveScheduleUI(draft, autoStartUnwind: true))
        try await Task.sleep(nanoseconds: 40_000_000)

        // While suspended BEFORE SQLite commit, navigation must NOT have unwound!
        XCTAssertEqual(model.selectedTab, .home, "Must not switch tab before durable local commit")
        XCTAssertEqual(
            model.path,
            [.alarmHistory, .alarmScheduleEditor],
            "Must not unwind editor route before durable local commit"
        )

        // Reject the write -> editor must remain open!
        await gate.resume()
        try await waitUntil {
            model.feedbackMessage == "The schedule could not be saved. Nothing was replaced."
        }
        XCTAssertEqual(model.selectedTab, .home)
        XCTAssertEqual(model.path, [.alarmHistory, .alarmScheduleEditor])
    }
}
