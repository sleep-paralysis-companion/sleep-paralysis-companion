import AlarmKit
import Foundation
@testable import SleepParalysisCompanion
import XCTest

extension SleepTabTonightScheduleTests {
    @MainActor
    func testB31_DeleteScheduleUI_RetryRelaunchProfileSwitchAndStaleSave() async throws {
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

        let saveGate = Gate()
        final class HookControl: @unchecked Sendable {
            var suspendSaveForID: UUID?
        }
        let control = HookControl()

        let namespace = "b31-del-full-\(UUID().uuidString)"
        let location = LocalStoreLocation(namespace: namespace)
        defer {
            if let dbURL = try? location.databaseURL() {
                try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent())
            }
        }
        let store = IntegratedPhase1Store(
            location: location,
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain()),
            alarmSaveHook: { phase, schedule in
                if case .beforeSQLiteWrite = phase, control.suspendSaveForID == schedule.id {
                    control.suspendSaveForID = nil
                    await saveGate.wait()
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

        let scheduleA = ScheduleUIModel(
            name: "Schedule A",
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
        let scheduleB = ScheduleUIModel(
            name: "Schedule B",
            kind: .sleep,
            bedtimeHour: 23,
            bedtimeMinute: 0,
            wakeHour: 7,
            wakeMinute: 30,
            repeatWeekdaysMask: 0b0111_1111,
            bedtimeReminderLeadMinutes: 15,
            preWakeReminderLeadMinutes: 15,
            wakeAudio: .bundled(id: SystemAudioAssets.defaultAlarmAssetID, title: "Gentle rise"),
            isEnabled: true
        )

        XCTAssertTrue(model.saveScheduleUI(scheduleA))
        XCTAssertTrue(model.saveScheduleUI(scheduleB))

        let gentleA = WakeAlarmService.deterministicAlarmID(scheduleID: scheduleA.id, role: .gentleAudio)
        let finalA = WakeAlarmService.deterministicAlarmID(scheduleID: scheduleA.id, role: .finalWake)
        let gentleB = WakeAlarmService.deterministicAlarmID(scheduleID: scheduleB.id, role: .gentleAudio)
        let finalB = WakeAlarmService.deterministicAlarmID(scheduleID: scheduleB.id, role: .finalWake)
        try await waitUntil {
            wakeScheduler.activeAlarmIDs.contains(gentleA)
                && wakeScheduler.activeAlarmIDs.contains(finalA)
                && wakeScheduler.activeAlarmIDs.contains(gentleB)
                && wakeScheduler.activeAlarmIDs.contains(finalB)
        }

        // Partial cancellation failure on A
        wakeScheduler.failCancelIDs = [finalA]
        model.deleteScheduleUI(scheduleA)
        try await waitUntil {
            model.wakeReconciliationWarnings[scheduleA.id]?.service == .wakeAlarmCancellation
        }
        // A is retained as disabled so saving B or relaunching will NOT rearm gentleA
        XCTAssertEqual(model.alarmSchedules.first(where: { $0.id == scheduleA.id })?.isEnabled, false)
        XCTAssertFalse(wakeScheduler.activeAlarmIDs.contains(gentleA))
        XCTAssertTrue(wakeScheduler.activeAlarmIDs.contains(finalA))
        XCTAssertTrue(wakeScheduler.activeAlarmIDs.contains(gentleB))
        XCTAssertTrue(wakeScheduler.activeAlarmIDs.contains(finalB))

        // Saving unrelated B must NOT rearm gentleA
        var editedB = scheduleB
        editedB.wakeMinute = 45
        XCTAssertTrue(model.saveScheduleUI(editedB))
        try await waitUntil {
            model.alarmSchedules.first(where: { $0.id == scheduleB.id })?.wakeMinute == 45
        }
        XCTAssertFalse(wakeScheduler.activeAlarmIDs.contains(gentleA))

        // Relaunch with same DB & scheduler: A must stay disabled and not rearm gentleA
        let session = AuthenticationSessionMaterial(
            userID: userID,
            provider: .apple,
            accessToken: "access-token",
            refreshToken: "refresh-token",
            expiresAt: Date().addingTimeInterval(3600)
        )
        let auth = ScriptedOAuthSessionService(
            result: .success(session),
            restoreResult: .fresh(session)
        )
        let relaunched = makeTestAppModel(
            authService: auth,
            store: store,
            wakeAlarms: WakeAlarmService(scheduler: wakeScheduler)
        )
        relaunched.activate()
        try await waitUntil {
            relaunched.profileID != nil && relaunched.alarmSchedules.count == 2
        }
        XCTAssertEqual(relaunched.alarmSchedules.first(where: { $0.id == scheduleA.id })?.isEnabled, false)
        XCTAssertFalse(wakeScheduler.activeAlarmIDs.contains(gentleA))

        // Retry delete on relaunched model after clearing failure
        wakeScheduler.failCancelIDs = []
        guard let retainedAUI = relaunched.alarmSchedules.first(where: { $0.id == scheduleA.id })
            .map(ScheduleUIModel.init)
        else {
            XCTFail("Expected schedule A to be retained after relaunch")
            return
        }
        relaunched.deleteScheduleUI(retainedAUI)
        try await waitUntil {
            !relaunched.alarmSchedules.contains(where: { $0.id == scheduleA.id })
        }
        XCTAssertFalse(wakeScheduler.activeAlarmIDs.contains(finalA))
        XCTAssertNil(relaunched.alarmSchedulingStates[scheduleA.id])
        XCTAssertNil(relaunched.wakeReconciliationWarnings[scheduleA.id])
        let persistedAfterRetry = try await db.alarmSchedules(profileID: profile.id)
        XCTAssertFalse(persistedAfterRetry.contains(where: { $0.id == scheduleA.id }))

        // Stale save for B must NOT resurrect B if B is deleted while save is suspended
        control.suspendSaveForID = scheduleB.id
        var staleB = editedB
        staleB.name = "Resurrected B"
        XCTAssertTrue(relaunched.saveScheduleUI(staleB))
        try await Task.sleep(nanoseconds: 40_000_000)

        relaunched.deleteScheduleUI(editedB)
        await saveGate.resume()
        try await waitUntil {
            !relaunched.alarmSchedules.contains(where: { $0.id == scheduleB.id })
        }
        let persistedAfterDeleteB = try await db.alarmSchedules(profileID: profile.id)
        XCTAssertFalse(persistedAfterDeleteB.contains(where: { $0.id == scheduleB.id }))
    }

    @MainActor
    func testB31_AudioAssetUnavailableCancelsOwnedAlarmsAndSeparatesFromFallbackScheduled() async throws {
        final class HookControl: @unchecked Sendable {
            var failQueue = true
        }
        let control = HookControl()
        let namespace = "b31-unavail-\(UUID().uuidString)"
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
                if case .afterSQLiteCommitBeforeQueue = phase, control.failQueue {
                    throw NSError(domain: "TestQueue", code: 12)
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
        let unavailableService = WakeAlarmService(
            scheduler: wakeScheduler,
            soundResolver: { _ in nil }
        )
        let model = makeTestAppModel(store: store, wakeAlarms: unavailableService)
        model.setLaunchDestinationForTesting(.home)
        model.setSessionForTesting(profileID: profile.id, userID: userID)

        // Seed an active alarm in scheduler to verify owned alarms get cancelled when no sound resolves
        var draft = model.tonightScheduleUIModel
        draft.name = "Missing Sound Alarm"
        draft.isEnabled = true
        let gentleID = WakeAlarmService.deterministicAlarmID(scheduleID: draft.id, role: .gentleAudio)
        let finalID = WakeAlarmService.deterministicAlarmID(scheduleID: draft.id, role: .finalWake)
        wakeScheduler.activeAlarmIDs = [gentleID, finalID]

        XCTAssertTrue(model.saveTonightScheduleDraft(draft, immediate: true))
        try await waitUntil {
            model.wakeReconciliationWarnings[draft.id]?.service == .wakeAlarmAudioUnavailable
        }

        // Owned alarms must be cancelled when no sound resolves
        XCTAssertFalse(wakeScheduler.activeAlarmIDs.contains(gentleID))
        XCTAssertFalse(wakeScheduler.activeAlarmIDs.contains(finalID))

        // Must NOT claim default will play; must provide recovery action
        let wakeWarning = model.wakeReconciliationWarnings[draft.id]
        XCTAssertEqual(wakeWarning?.service, .wakeAlarmAudioUnavailable)
        XCTAssertFalse(wakeWarning?.message.localizedCaseInsensitiveContains("scheduled with the default") == true)
        XCTAssertTrue(wakeWarning?.message.localizedCaseInsensitiveContains("choose an available wake sound") == true)

        // Simultaneous syncQueue warning must ALSO be preserved independently
        XCTAssertEqual(model.syncQueueReconciliationWarnings[draft.id]?.service, .syncQueue)

        // Retry saving when syncQueue succeeds -> must clear syncQueue warning WITHOUT erasing wake warning!
        control.failQueue = false
        XCTAssertTrue(model.saveTonightScheduleDraft(draft, immediate: true))
        try await waitUntil {
            model.syncQueueReconciliationWarnings[draft.id] == nil
        }
        XCTAssertEqual(model.wakeReconciliationWarnings[draft.id]?.service, .wakeAlarmAudioUnavailable)
    }

    @MainActor
    func testB31_SaveTonightScheduleDraft_DelayedSuccessDoubleTapRapidEditAndProfileSwitch() async throws {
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

        let writeGate = Gate()
        final class Control: @unchecked Sendable {
            var suspendWrites = true
        }
        let control = Control()

        let namespace = "b31-tonight-nav-\(UUID().uuidString)"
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
                if case .beforeSQLiteWrite = phase, control.suspendWrites {
                    await writeGate.wait()
                }
            }
        )
        let db = try LocalDatabase(path: location.databaseURL().path)
        let user1 = UUID()
        let profile1 = try await db.activateAuthenticatedProfile(
            userID: user1,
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
        model.setSessionForTesting(profileID: profile1.id, userID: user1)

        var draft1 = model.tonightScheduleUIModel
        draft1.wakeMinute = 10
        XCTAssertTrue(model.saveTonightScheduleDraft(draft1, immediate: true, autoStartUnwind: true))
        try await Task.sleep(nanoseconds: 30_000_000)

        // Suspended before SQLite commit -> must NOT have navigated to audioPlayer!
        XCTAssertTrue(model.path.isEmpty)

        // Rapid edit / double tap before first write commits
        var draft2 = draft1
        draft2.wakeMinute = 25
        control.suspendWrites = false
        XCTAssertTrue(model.saveTonightScheduleDraft(draft2, immediate: true, autoStartUnwind: true))
        await writeGate.resume()

        try await waitUntil {
            model.path == [.audioPlayer]
        }
        XCTAssertEqual(model.tonightScheduleUIModel.wakeMinute, 25)

        // Profile switch while suspended save is in flight must not navigate or mutate new profile
        model.setPath([])
        control.suspendWrites = true
        var draft3 = draft2
        draft3.wakeMinute = 40
        XCTAssertTrue(model.saveTonightScheduleDraft(draft3, immediate: true, autoStartUnwind: true))
        try await Task.sleep(nanoseconds: 30_000_000)

        model.signOut()
        let user2 = UUID()
        let profile2ID = UUID()
        model.setSessionForTesting(profileID: profile2ID, userID: user2)
        control.suspendWrites = false
        await writeGate.resume()
        try await Task.sleep(nanoseconds: 60_000_000)

        XCTAssertTrue(model.path.isEmpty)
        XCTAssertTrue(model.alarmSchedules.isEmpty)
    }

    @MainActor
    func testB33_ManageSchedulesSaveReturnsToAlarmHistoryWithoutStartingUnwindOrSleepSession() async throws {
        let namespace = "b33-manage-save-\(UUID().uuidString)"
        let location = LocalStoreLocation(namespace: namespace)
        defer {
            if let dbURL = try? location.databaseURL() {
                try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent())
            }
        }
        let store = makeTestPhase1Store(namespace: namespace)
        let db = try LocalDatabase(path: location.databaseURL().path)
        let userID = UUID()
        let profile = try await db.activateAuthenticatedProfile(
            userID: userID,
            provider: .apple,
            sessionExpiresAt: Date().addingTimeInterval(3600),
            now: Date()
        )
        let model = makeTestAppModel(store: store)
        model.setLaunchDestinationForTesting(.home)
        model.setSessionForTesting(profileID: profile.id, userID: userID)
        model.selectedTab = .home
        model.setPath([.alarmHistory, .alarmScheduleEditor])

        let schedule = ScheduleUIModel(
            name: "Alpha",
            kind: .sleep,
            bedtimeHour: 22,
            bedtimeMinute: 30,
            wakeHour: 6,
            wakeMinute: 30,
            repeatWeekdaysMask: 0b0111_1111,
            bedtimeReminderLeadMinutes: 15,
            preWakeReminderLeadMinutes: 15,
            wakeAudio: .bundled(id: SystemAudioAssets.defaultAlarmAssetID, title: "Gentle rise"),
            isEnabled: false
        )

        XCTAssertTrue(model.saveScheduleUI(schedule, autoStartUnwind: false))
        try await waitUntil {
            model.path == [.alarmHistory]
        }
        XCTAssertEqual(model.selectedTab, .home)
        XCTAssertNil(model.sleepSessionStartedAt)
        XCTAssertFalse(model.isSleepSessionPresented)
        XCTAssertEqual(model.playbackState, .idle)
        XCTAssertEqual(model.alarmSchedules.first(where: { $0.id == schedule.id })?.isEnabled, false)
    }

    @MainActor
    func testB33_SleepSessionStartedAtIsScopedPerProfile() {
        let profile1 = UUID()
        let profile2 = UUID()
        let user1 = UUID()
        let user2 = UUID()
        defer {
            UserDefaults.standard.removeObject(forKey: AppModel.sleepSessionStartedAtKey(for: profile1))
            UserDefaults.standard.removeObject(forKey: AppModel.sleepSessionStartedAtKey(for: profile2))
        }

        let model = makeTestAppModel()
        model.setLaunchDestinationForTesting(.home)
        model.setSessionForTesting(profileID: profile1, userID: user1)
        model.startSleepSession(startAudio: false)
        XCTAssertNotNil(model.sleepSessionStartedAt)
        XCTAssertNotNil(UserDefaults.standard.object(forKey: AppModel.sleepSessionStartedAtKey(for: profile1)))

        model.setSessionForTesting(profileID: profile2, userID: user2)
        XCTAssertNil(model.sleepSessionStartedAt)
        XCTAssertFalse(model.isSleepSessionPresented)
        XCTAssertNil(UserDefaults.standard.object(forKey: AppModel.sleepSessionStartedAtKey(for: profile2)))
    }

    @MainActor
    func testB33_OneTimeWakeOnlyDateStaysAccurateAcrossMidnightOnToggle() async throws {
        let namespace = "b33-midnight-\(UUID().uuidString)"
        let location = LocalStoreLocation(namespace: namespace)
        defer {
            if let dbURL = try? location.databaseURL() {
                try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent())
            }
        }
        let store = makeTestPhase1Store(namespace: namespace)
        let db = try LocalDatabase(path: location.databaseURL().path)
        let userID = UUID()
        let profile = try await db.activateAuthenticatedProfile(
            userID: userID,
            provider: .apple,
            sessionExpiresAt: Date().addingTimeInterval(3600),
            now: Date()
        )
        let model = makeTestAppModel(store: store)
        model.setLaunchDestinationForTesting(.home)
        model.setSessionForTesting(profileID: profile.id, userID: userID)

        let yesterday = Calendar.current.startOfDay(
            for: Calendar.current.date(byAdding: .day, value: -1, to: Date()) ?? Date()
        )
        let staleWakeOnly = ScheduleUIModel(
            name: "One-time",
            kind: .wakeOnly,
            bedtimeHour: 0,
            bedtimeMinute: 0,
            wakeHour: 6,
            wakeMinute: 30,
            repeatWeekdaysMask: 0,
            bedtimeReminderLeadMinutes: nil,
            preWakeReminderLeadMinutes: nil,
            wakeAudio: .bundled(id: SystemAudioAssets.defaultAlarmAssetID, title: "Gentle rise"),
            isEnabled: false,
            oneTimeDate: yesterday
        )

        XCTAssertTrue(model.saveScheduleUI(staleWakeOnly, autoStartUnwind: false))
        try await waitUntil { model.alarmSchedules.count == 1 }

        model.toggleScheduleUI(staleWakeOnly, enabled: true)
        let expected = ScheduleUIModel.nextWakeOnlyDate(wakeHour: 6, wakeMinute: 30)
        try await waitUntil {
            model.alarmSchedules.first?.isEnabled == true
        }
        XCTAssertEqual(model.alarmSchedules.first?.oneTimeDate, AlarmLocalDate(date: expected))
    }
}
