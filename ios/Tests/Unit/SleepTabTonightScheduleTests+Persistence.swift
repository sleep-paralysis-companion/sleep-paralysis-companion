import AlarmKit
import Foundation
@testable import SleepParalysisCompanion
import XCTest

extension SleepTabTonightScheduleTests {
    @MainActor
    func testExplicitOffSavePreservesTimeEditsSchedulesNoAlarmsAndSurvivesRelaunch() async throws {
        let namespace = "b2-3-off-\(UUID().uuidString)"
        let location = LocalStoreLocation(namespace: namespace)
        defer {
            if let dbURL = try? location.databaseURL() {
                try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent())
            }
        }

        let userID = UUID()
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
        let store = makeTestPhase1Store(namespace: namespace)
        _ = try await store.resume(session: session)
        let model = makeTestAppModel(authService: auth, store: store)
        model.activate()
        try await waitUntil { model.profileID != nil && model.launchDestination != .loading }
        model.setLaunchDestinationForTesting(.home)
        let profileID = try XCTUnwrap(model.profileID)

        // Unrelated enabled schedule must remain active
        var unrelated = ScheduleUIModel.newSleep
        unrelated.name = "Unrelated Active"
        unrelated.bedtimeHour = 21
        unrelated.bedtimeMinute = 0
        unrelated.wakeHour = 5
        unrelated.wakeMinute = 0
        unrelated.isEnabled = true
        XCTAssertTrue(model.saveScheduleUI(unrelated))

        // Full Alarm edited while Off -> Save stays Off
        var fullOff = ScheduleUIModel.newSleep
        fullOff.name = "Off Full"
        fullOff.wakeHour = 8
        fullOff.wakeMinute = 15
        fullOff.gentleWakeLeadMinutes = 10
        fullOff.isEnabled = false
        let fullView = SleepTabView(model: model, initialDraft: fullOff)
        fullView.saveAlarm()

        let db = try LocalDatabase(path: location.databaseURL().path)
        try await waitUntil {
            await (try? db.alarmSchedules(profileID: profileID).count) == 2
        }

        let persistedFull = try XCTUnwrap(model.alarmSchedules.first { $0.id == fullOff.id })
        XCTAssertFalse(persistedFull.isEnabled)
        XCTAssertEqual(persistedFull.wakeHour, 8)
        XCTAssertEqual(persistedFull.wakeMinute, 15)
        XCTAssertEqual(persistedFull.wakeReminderLeadMinutes, 10)
        XCTAssertTrue(WakeAlarmPlanner.plans(for: persistedFull).isEmpty)
        XCTAssertTrue(SleepReminderPlanner.plans(for: persistedFull).isEmpty)

        // Wake Only edited while Off -> Save stays Off
        var wakeOff = ScheduleUIModel.newWakeOnly
        wakeOff.name = "Off WakeOnly"
        wakeOff.wakeHour = 9
        wakeOff.wakeMinute = 30
        wakeOff.isEnabled = false
        let wakeView = SleepTabView(model: model, initialDraft: wakeOff)
        wakeView.saveAlarm()

        try await waitUntil {
            await (try? db.alarmSchedules(profileID: profileID).count) == 3
        }
        let persistedWake = try XCTUnwrap(model.alarmSchedules.first { $0.id == wakeOff.id })
        XCTAssertFalse(persistedWake.isEnabled)
        XCTAssertEqual(persistedWake.wakeHour, 9)
        XCTAssertEqual(persistedWake.wakeMinute, 30)
        XCTAssertTrue(WakeAlarmPlanner.plans(for: persistedWake).isEmpty)

        // Unrelated schedule still active
        let persistedUnrelated = try XCTUnwrap(model.alarmSchedules.first { $0.id == unrelated.id })
        XCTAssertTrue(persistedUnrelated.isEnabled)
        XCTAssertFalse(WakeAlarmPlanner.plans(for: persistedUnrelated).isEmpty)

        // Relaunch preserves Off state
        let relaunched = makeTestAppModel(authService: auth, store: makeTestPhase1Store(namespace: namespace))
        relaunched.activate()
        try await waitUntil { relaunched.profileID != nil && relaunched.alarmSchedules.count == 3 }
        XCTAssertFalse(try XCTUnwrap(relaunched.alarmSchedules.first { $0.id == fullOff.id }).isEnabled)
        XCTAssertFalse(try XCTUnwrap(relaunched.alarmSchedules.first { $0.id == wakeOff.id }).isEnabled)
        XCTAssertTrue(try XCTUnwrap(relaunched.alarmSchedules.first { $0.id == unrelated.id }).isEnabled)
    }

    @MainActor
    func testTonightScheduleSystemSchedulingFailurePreservesSavedLocalRecord() async throws {
        actor FailingReminderScheduler: ReminderNotificationScheduling {
            func authorizationState() async -> ReminderAuthorizationState {
                .authorized
            }

            func requestAuthorization() async throws -> Bool {
                true
            }

            func pendingIdentifiers() async -> [String] {
                []
            }

            func remove(identifiers _: [String]) async {}
            func add(_: SleepReminderPlan) async throws {
                throw NSError(domain: "TestReminder", code: 1)
            }
        }

        let namespace = "b2-3-alarmfail-\(UUID().uuidString)"
        let location = LocalStoreLocation(namespace: namespace)
        defer {
            if let dbURL = try? location.databaseURL() {
                try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent())
            }
        }
        let store = makeTestPhase1Store(namespace: namespace)
        let model = makeTestAppModel(
            store: store,
            reminders: SleepReminderService(scheduler: FailingReminderScheduler())
        )
        model.setLaunchDestinationForTesting(.home)
        let userID = UUID()

        // Seed profile in DB so saveAlarmSchedule succeeds
        let db = try LocalDatabase(path: location.databaseURL().path)
        let seededProfile = try await db.activateAuthenticatedProfile(
            userID: userID,
            provider: .apple,
            sessionExpiresAt: Date().addingTimeInterval(3600),
            now: Date()
        )
        model.setSessionForTesting(profileID: seededProfile.id, userID: userID)

        var draft = model.tonightScheduleUIModel
        draft.wakeHour = 7
        draft.wakeMinute = 42
        draft.isEnabled = true

        XCTAssertTrue(model.saveTonightScheduleDraft(draft, immediate: true))
        try await waitUntil { model.reminderReconciliationWarning != nil }

        XCTAssertTrue(model.feedbackMessage?.contains("Bedtime reminders are unavailable on this device.") == true)
        let persisted = try await db.alarmSchedules(profileID: seededProfile.id)
        XCTAssertEqual(persisted.first?.wakeHour, 7)
        XCTAssertEqual(persisted.first?.wakeMinute, 42)
    }

    @MainActor
    func testRapidToggleAndSavePreservesFinalOffStateInMemoryAndSQLite() async throws {
        let namespace = "b2-3-rapid-\(UUID().uuidString)"
        let location = LocalStoreLocation(namespace: namespace)
        defer {
            if let dbURL = try? location.databaseURL() {
                try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent())
            }
        }
        let store = makeTestPhase1Store(namespace: namespace)
        let model = makeTestAppModel(store: store)
        model.setLaunchDestinationForTesting(.home)
        let userID = UUID()
        let db = try LocalDatabase(path: location.databaseURL().path)
        let seededProfile = try await db.activateAuthenticatedProfile(
            userID: userID,
            provider: .apple,
            sessionExpiresAt: Date().addingTimeInterval(3600),
            now: Date()
        )
        model.setSessionForTesting(profileID: seededProfile.id, userID: userID)

        // Rapidly toggle On -> Off -> On -> Off, then save while Off
        model.toggleTonightSchedule(enabled: true)
        model.toggleTonightSchedule(enabled: false)
        model.toggleTonightSchedule(enabled: true)
        model.toggleTonightSchedule(enabled: false)

        var draft = model.tonightScheduleUIModel
        draft.wakeHour = 8
        draft.wakeMinute = 20
        draft.isEnabled = false
        let view = SleepTabView(model: model, initialDraft: draft)
        view.saveAlarm()

        try await waitUntil {
            guard let row = try? await db.alarmSchedules(profileID: seededProfile.id).first else { return false }
            return row.wakeHour == 8 && row.wakeMinute == 20 && row.isEnabled == false
        }
        XCTAssertFalse(model.tonightScheduleUIModel.isEnabled)
        let persisted = try await db.alarmSchedules(profileID: seededProfile.id)
        XCTAssertEqual(persisted.count, 1)
        XCTAssertFalse(try XCTUnwrap(persisted.first).isEnabled)
    }

    @MainActor
    func testTonightScheduleWriteFailurePreservesPreviousValidRecord() async throws {
        let badNamespace = "b2-3-writefail-\(UUID().uuidString)"
        let badLocation = LocalStoreLocation(namespace: badNamespace)
        let badDBURL = try badLocation.databaseURL()
        let badDir = badDBURL.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: badDir) }
        try FileManager.default.createDirectory(at: badDir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: badDBURL.path, contents: Data("not-sqlite".utf8))

        let model = makeTestAppModel(store: makeTestPhase1Store(namespace: badNamespace))
        model.setLaunchDestinationForTesting(.home)
        let profileID = UUID()
        let userID = UUID()
        model.setSessionForTesting(profileID: profileID, userID: userID)

        var edited = ScheduleUIModel.newSleep
        edited.name = "Should Not Persist"
        edited.wakeHour = 7
        edited.wakeMinute = 55
        edited.isEnabled = false

        XCTAssertTrue(model.saveTonightScheduleDraft(edited, immediate: true))
        try await waitUntil {
            model.feedbackMessage == "The schedule could not be saved. Nothing was replaced."
        }
        XCTAssertTrue(model.alarmSchedules.isEmpty)
        XCTAssertNil(model.tonightScheduleID)
    }

    @MainActor
    func testSaveScheduleUISystemSchedulingFailurePreservesSavedLocalRecord() async throws {
        actor FailingReminderScheduler: ReminderNotificationScheduling {
            func authorizationState() async -> ReminderAuthorizationState {
                .authorized
            }

            func requestAuthorization() async throws -> Bool {
                true
            }

            func pendingIdentifiers() async -> [String] {
                []
            }

            func remove(identifiers _: [String]) async {}
            func add(_: SleepReminderPlan) async throws {
                throw NSError(domain: "TestReminder", code: 2)
            }
        }

        let namespace = "b2-3-uifail-\(UUID().uuidString)"
        let location = LocalStoreLocation(namespace: namespace)
        defer {
            if let dbURL = try? location.databaseURL() {
                try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent())
            }
        }
        let store = makeTestPhase1Store(namespace: namespace)
        let model = makeTestAppModel(
            store: store,
            reminders: SleepReminderService(scheduler: FailingReminderScheduler())
        )
        model.setLaunchDestinationForTesting(.home)
        let userID = UUID()
        let db = try LocalDatabase(path: location.databaseURL().path)
        let seededProfile = try await db.activateAuthenticatedProfile(
            userID: userID,
            provider: .apple,
            sessionExpiresAt: Date().addingTimeInterval(3600),
            now: Date()
        )
        model.setSessionForTesting(profileID: seededProfile.id, userID: userID)

        var draft = ScheduleUIModel.newSleep
        draft.name = "Editor Save"
        draft.wakeHour = 7
        draft.wakeMinute = 33
        draft.isEnabled = true

        XCTAssertTrue(model.saveScheduleUI(draft))
        try await waitUntil { model.reminderReconciliationWarning != nil }

        XCTAssertTrue(model.feedbackMessage?.contains("Bedtime reminders are unavailable on this device.") == true)
        XCTAssertEqual(model.alarmSchedules.first?.id, draft.id)
        let persisted = try await db.alarmSchedules(profileID: seededProfile.id)
        XCTAssertEqual(persisted.first?.id, draft.id)
        XCTAssertEqual(persisted.first?.wakeMinute, 33)
    }

    @MainActor
    func testSaveTonightScheduleDraftWithAutoStartSleepSessionPresentsSleepSessionAndStartsAudio() async throws {
        let namespace = "st-session-\(UUID().uuidString)"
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

        let draft = ScheduleUIModel(
            name: "Tonight Bedtime",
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

        let saved = model.saveTonightScheduleDraft(draft, immediate: true, autoStartSleepSession: true)
        XCTAssertTrue(saved)
        try await waitUntil { model.isSleepSessionPresented }
        XCTAssertTrue(model.isSleepSessionPresented)
        XCTAssertNotNil(model.sleepSessionStartedAt)
        XCTAssertEqual(model.activeTrackTitle, "Quick Unwind")
        XCTAssertTrue(model.path.isEmpty)
    }

    @MainActor
    func testSaveTonightScheduleDraftCollisionPreventsAutoStartSleepSession() {
        let model = makeTestAppModel()
        model.setLaunchDestinationForTesting(.home)
        let profileID = UUID()
        let userID = UUID()
        model.setSessionForTesting(profileID: profileID, userID: userID)

        let initial = ScheduleUIModel(
            name: "Existing Alarm",
            kind: .sleep,
            bedtimeHour: 22,
            bedtimeMinute: 0,
            wakeHour: 6,
            wakeMinute: 30,
            repeatWeekdaysMask: 0b0111_1111,
            bedtimeReminderLeadMinutes: 15,
            preWakeReminderLeadMinutes: 15,
            wakeAudio: .bundled(id: SystemAudioAssets.defaultAlarmAssetID, title: "Gentle rise"),
            isEnabled: true
        )
        XCTAssertTrue(model.saveScheduleUI(initial, autoStartUnwind: false))

        let conflicting = ScheduleUIModel(
            name: "Conflicting Alarm",
            kind: .sleep,
            bedtimeHour: 23,
            bedtimeMinute: 0,
            wakeHour: 6,
            wakeMinute: 30,
            repeatWeekdaysMask: 0b0111_1111,
            bedtimeReminderLeadMinutes: 15,
            preWakeReminderLeadMinutes: 15,
            wakeAudio: .bundled(id: SystemAudioAssets.defaultAlarmAssetID, title: "Gentle rise"),
            isEnabled: true
        )

        let saved = model.saveTonightScheduleDraft(conflicting, immediate: true, autoStartSleepSession: true)
        XCTAssertFalse(saved)
        XCTAssertFalse(model.isSleepSessionPresented)
        XCTAssertNil(model.sleepSessionStartedAt)
        XCTAssertTrue(model.path.isEmpty)
        XCTAssertTrue(model.feedbackMessage?.contains("collides") == true)
        XCTAssertNotEqual(model.path.last, .audioPlayer)
    }

    @MainActor
    func testSleepTabViewSaveAlarmTriggersAutoStartUnwindAndAudioPlayer() async throws {
        let namespace = "b2a-unwind-\(UUID().uuidString)"
        let location = LocalStoreLocation(namespace: namespace)
        defer {
            if let dbURL = try? location.databaseURL() {
                try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent())
            }
        }
        let store = makeTestPhase1Store(namespace: namespace)
        let db = try LocalDatabase(path: location.databaseURL().path)
        let userID = UUID()
        let seededProfile = try await db.activateAuthenticatedProfile(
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
        model.setSessionForTesting(profileID: seededProfile.id, userID: userID)

        let view = SleepTabView(model: model)
        view.saveAlarm()

        try await waitUntil { model.path == [.audioPlayer] }
        XCTAssertEqual(model.path.last, .audioPlayer)
        XCTAssertEqual(model.path, [.audioPlayer])
        XCTAssertEqual(model.activeTrackTitle, "Quick Unwind")
        XCTAssertFalse(model.isSleepSessionPresented)
        try await waitUntil { model.feedbackMessage == "Tonight's alarm saved" }
        model.endSleepSession()
    }
}
