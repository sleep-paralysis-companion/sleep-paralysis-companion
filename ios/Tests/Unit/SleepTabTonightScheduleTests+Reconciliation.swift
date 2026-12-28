import AlarmKit
import Foundation
@testable import SleepParalysisCompanion
import XCTest

extension SleepTabTonightScheduleTests {
    @MainActor
    func testDisablingScheduleAStillCancelsWakeAlarmsWhenScheduleBReminderFails() async throws {
        @MainActor
        final class RecordingWakeAlarmScheduler: WakeAlarmScheduling, @unchecked Sendable {
            var activeAlarmIDs: Set<UUID> = []
            var scheduledIDs: [UUID] = []
            var cancelledIDs: [UUID] = []
            var failCancelIDs: Set<UUID> = []

            func authorizationState() -> AlarmManager.AuthorizationState {
                .authorized
            }

            func requestAuthorization() async throws -> AlarmManager.AuthorizationState {
                .authorized
            }

            func alarmIDs() throws -> [UUID] {
                Array(activeAlarmIDs)
            }

            func schedule(
                id: UUID,
                configuration _: AlarmManager.AlarmConfiguration<WakeAlarmMetadata>
            ) async throws -> UUID {
                activeAlarmIDs.insert(id)
                scheduledIDs.append(id)
                return id
            }

            func cancel(id: UUID) throws {
                cancelledIDs.append(id)
                if failCancelIDs.contains(id) {
                    throw NSError(domain: "TestWakeAlarm", code: 99)
                }
                activeAlarmIDs.remove(id)
            }
        }

        actor FailingBReminderScheduler: ReminderNotificationScheduling {
            var shouldFailForScheduleB = false
            var scheduleBID: UUID
            init(scheduleBID: UUID) {
                self.scheduleBID = scheduleBID
            }

            func setShouldFail(_ value: Bool) {
                shouldFailForScheduleB = value
            }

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
            func add(_ plan: SleepReminderPlan) async throws {
                if shouldFailForScheduleB, plan.identifier.contains(scheduleBID.uuidString.lowercased()) {
                    throw NSError(domain: "TestReminder", code: 77)
                }
            }
        }

        for viaEditor in [false, true] {
            let namespace = "b2a-remfail-\(viaEditor)-\(UUID().uuidString)"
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
                bedtimeMinute: 30,
                wakeHour: 8,
                wakeMinute: 30,
                repeatWeekdaysMask: 0b0111_1111,
                bedtimeReminderLeadMinutes: 15,
                preWakeReminderLeadMinutes: 15,
                wakeAudio: .bundled(id: SystemAudioAssets.defaultAlarmAssetID, title: "Gentle rise"),
                isEnabled: true
            )

            let wakeScheduler = RecordingWakeAlarmScheduler()
            let reminderScheduler = FailingBReminderScheduler(scheduleBID: scheduleB.id)
            let model = makeTestAppModel(
                store: store,
                reminders: SleepReminderService(scheduler: reminderScheduler),
                wakeAlarms: WakeAlarmService(scheduler: wakeScheduler)
            )
            model.setLaunchDestinationForTesting(.home)
            model.setSessionForTesting(profileID: seededProfile.id, userID: userID)

            XCTAssertTrue(model.saveScheduleUI(scheduleA))
            XCTAssertTrue(model.saveScheduleUI(scheduleB))

            let aGentleID = WakeAlarmService.deterministicAlarmID(scheduleID: scheduleA.id, role: .gentleAudio)
            let aFinalID = WakeAlarmService.deterministicAlarmID(scheduleID: scheduleA.id, role: .finalWake)
            let bGentleID = WakeAlarmService.deterministicAlarmID(scheduleID: scheduleB.id, role: .gentleAudio)
            let bFinalID = WakeAlarmService.deterministicAlarmID(scheduleID: scheduleB.id, role: .finalWake)

            try await waitUntil {
                wakeScheduler.activeAlarmIDs.contains(aGentleID)
                    && wakeScheduler.activeAlarmIDs.contains(aFinalID)
                    && wakeScheduler.activeAlarmIDs.contains(bGentleID)
                    && wakeScheduler.activeAlarmIDs.contains(bFinalID)
            }

            wakeScheduler.cancelledIDs.removeAll()
            await reminderScheduler.setShouldFail(true)

            var disabledA = scheduleA
            disabledA.isEnabled = false
            if viaEditor {
                XCTAssertTrue(model.saveScheduleUI(disabledA))
            } else {
                model.setTonightSchedule(scheduleA)
                XCTAssertTrue(model.saveTonightScheduleDraft(disabledA, immediate: true))
            }

            try await waitUntil {
                wakeScheduler.cancelledIDs.contains(aGentleID)
                    && wakeScheduler.cancelledIDs.contains(aFinalID)
                    && model.alarmSchedulingStates[scheduleA.id]?.systemState == .notScheduled
                    && model.reminderReconciliationWarning != nil
            }

            XCTAssertFalse(wakeScheduler.activeAlarmIDs.contains(aGentleID))
            XCTAssertFalse(wakeScheduler.activeAlarmIDs.contains(aFinalID))
            XCTAssertTrue(wakeScheduler.activeAlarmIDs.contains(bGentleID))
            XCTAssertTrue(wakeScheduler.activeAlarmIDs.contains(bFinalID))
            XCTAssertEqual(wakeScheduler.activeAlarmIDs, [bGentleID, bFinalID])
            XCTAssertEqual(model.alarmSchedulingStates[scheduleB.id]?.gentleAlarmID, bGentleID.uuidString)
            XCTAssertEqual(model.alarmSchedulingStates[scheduleB.id]?.finalAlarmID, bFinalID.uuidString)
            XCTAssertEqual(model.alarmSchedulingStates[scheduleA.id]?.systemState, .notScheduled)
            XCTAssertNotNil(model.reminderReconciliationWarning)
            XCTAssertNil(model.scheduleReconciliationWarnings[scheduleA.id])
            XCTAssertTrue(model.feedbackMessage?.contains("Bedtime reminders are unavailable on this device.") == true)
        }
    }

    @MainActor
    func testWakeCancellationFailureOnOffSaveSurfacesRecoverableWarningAndRetryClearsIt() async throws {
        let namespace = "b2a-cancelfail-\(UUID().uuidString)"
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

        let scheduleA = ScheduleUIModel(
            name: "Alpha Alarm",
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
            name: "Beta Alarm",
            kind: .sleep,
            bedtimeHour: 23,
            bedtimeMinute: 30,
            wakeHour: 8,
            wakeMinute: 30,
            repeatWeekdaysMask: 0b0111_1111,
            bedtimeReminderLeadMinutes: 15,
            preWakeReminderLeadMinutes: 15,
            wakeAudio: .bundled(id: SystemAudioAssets.defaultAlarmAssetID, title: "Gentle rise"),
            isEnabled: true
        )

        let aGentleID = WakeAlarmService.deterministicAlarmID(scheduleID: scheduleA.id, role: .gentleAudio)
        let aFinalID = WakeAlarmService.deterministicAlarmID(scheduleID: scheduleA.id, role: .finalWake)
        let bGentleID = WakeAlarmService.deterministicAlarmID(scheduleID: scheduleB.id, role: .gentleAudio)
        let bFinalID = WakeAlarmService.deterministicAlarmID(scheduleID: scheduleB.id, role: .finalWake)
        let alphaIDs: Set<UUID> = [aGentleID, aFinalID]
        let betaIDs: Set<UUID> = [bGentleID, bFinalID]

        // Every save reconciles the whole list. Require a new scheduling result for
        // every affected row before another save can publish a competing warning.
        enum SaveFailure: Error {
            case saveRejected, missingPendingState, saveFailed, commitMismatch
        }
        @MainActor
        func saveAndReconcile(_ draft: ScheduleUIModel, tonight: Bool = false) async throws {
            let ids = Set(model.alarmSchedules.map(\.id)).union([draft.id])
            let previous = model.alarmSchedulingStates
            let accepted = tonight
                ? model.saveTonightScheduleDraft(draft, immediate: true)
                : model.saveScheduleUI(draft)
            guard accepted else { throw SaveFailure.saveRejected }
            @MainActor
            func outcome() -> ScheduleSaveOutcome {
                tonight ? model.tonightScheduleSaveState : model.scheduleEditorSaveState
            }
            guard outcome() == .pending(scheduleID: draft.id) else { throw SaveFailure.missingPendingState }
            let expected = ScheduleSaveOutcome.savedLocally(scheduleID: draft.id, isEnabled: draft.isEnabled)
            var reconciled = false
            try await waitUntil {
                if case .failedLocally = outcome() {
                    return true
                }
                reconciled = outcome() == expected && ids.allSatisfy { id in
                    guard let state = model.alarmSchedulingStates[id] else { return false }
                    return state.revision > (previous[id]?.revision ?? 0)
                }
                return reconciled
            }
            guard reconciled, outcome() == expected else { throw SaveFailure.saveFailed }
            let rows = try await db.alarmSchedules(profileID: seededProfile.id)
            let row = try XCTUnwrap(rows.first { $0.id == draft.id })
            guard Set(rows.map(\.id)) == ids, row.isEnabled == draft.isEnabled,
                  row.wakeMinute == draft.wakeMinute
            else { throw SaveFailure.commitMismatch }
        }

        try await saveAndReconcile(scheduleA)
        try await saveAndReconcile(scheduleB)
        guard wakeScheduler.activeAlarmIDs == alphaIDs.union(betaIDs),
              model.alarmSchedulingStates[scheduleA.id]?.systemState == .scheduled,
              model.alarmSchedulingStates[scheduleB.id]?.systemState == .scheduled,
              model.scheduleReconciliationWarnings.isEmpty
        else { return XCTFail("Expected both persisted schedules and all four roles before cancellation") }

        // Inject cancellation failure for Alpha Alarm's wake alarms
        wakeScheduler.failCancelIDs = alphaIDs

        var disabledA = scheduleA
        disabledA.isEnabled = false
        model.setTonightSchedule(scheduleA)
        try await saveAndReconcile(disabledA, tonight: true)
        guard model.scheduleReconciliationWarnings[scheduleA.id]?.service == .wakeAlarmCancellation,
              model.feedbackMessage?.contains("Alpha Alarm") == true,
              model.feedbackMessage?.contains("could not be cancelled") == true,
              wakeScheduler.activeAlarmIDs == alphaIDs.union(betaIDs)
        else { return XCTFail("Missing Alpha cancellation warning or retained roles after Off commit") }

        // Local Off choice is preserved, retry state is retained, warning is explicit & attributed
        XCTAssertFalse(model.alarmSchedules.first(where: { $0.id == scheduleA.id })?.isEnabled ?? true)
        let persistedAfterFail = try await db.alarmSchedules(profileID: seededProfile.id)
        XCTAssertFalse(try XCTUnwrap(persistedAfterFail.first(where: { $0.id == scheduleA.id })).isEnabled)
        XCTAssertEqual(model.alarmSchedulingStates[scheduleA.id]?.systemState, .failed)
        XCTAssertEqual(model.alarmSchedulingStates[scheduleA.id]?.gentleAlarmID, aGentleID.uuidString)
        XCTAssertEqual(model.alarmSchedulingStates[scheduleA.id]?.finalAlarmID, aFinalID.uuidString)
        XCTAssertTrue(model.feedbackMessage?.contains("Alpha Alarm") == true)
        XCTAssertTrue(model.feedbackMessage?.contains("could not be cancelled") == true)
        XCTAssertFalse(model.feedbackMessage?.contains("Tonight's alarm saved (off)") == true)

        // Saving an unrelated schedule B must NOT replace Alpha Alarm's outstanding warning with a success banner
        var editedB = scheduleB
        editedB.wakeMinute = 35
        try await saveAndReconcile(editedB)
        guard model.alarmSchedules.first(where: { $0.id == scheduleB.id })?.wakeMinute == 35,
              model.scheduleReconciliationWarnings[scheduleA.id]?.service == .wakeAlarmCancellation,
              model.feedbackMessage?.contains("Alpha Alarm") == true,
              model.feedbackMessage?.contains("could not be cancelled") == true,
              model.feedbackMessage?.contains("Tonight's alarm saved (off)") == false
        else { return XCTFail("Beta refresh must retain Alpha's cancellation feedback") }

        // Clear fault and retry saving Alpha Alarm Off -> clears warning and cancels both roles
        wakeScheduler.failCancelIDs.removeAll()
        try await saveAndReconcile(disabledA)
        XCTAssertNil(model.scheduleReconciliationWarnings[scheduleA.id])
        XCTAssertEqual(wakeScheduler.activeAlarmIDs, betaIDs)
        let cleared = try XCTUnwrap(model.alarmSchedulingStates[scheduleA.id])
        XCTAssertTrue(cleared.systemAlarmIDs.isEmpty)
        let finalRows = try await db.alarmSchedules(profileID: seededProfile.id)
        let beta = try XCTUnwrap(finalRows.first { $0.id == scheduleB.id })
        XCTAssertTrue(beta.isEnabled)
        XCTAssertEqual(beta.wakeMinute, 35)
        XCTAssertEqual(model.alarmSchedulingStates[scheduleA.id]?.systemState, .notScheduled)
        XCTAssertNil(model.feedbackMessage)
    }

    @MainActor
    func testRejectedLocalWriteEmitsNoConfirmationSuccessHapticOrAnalyticsAndKeepsDraftForRetry() async throws {
        final class RecordingAnalytics: UsageAnalyticsRecording, @unchecked Sendable {
            var events: [UsageAnalyticsEvent] = []
            func identify(userID _: UUID?) {}
            func track(_ event: UsageAnalyticsEvent, parameters _: [String: String]) {
                events.append(event)
            }
        }

        final class FaultState: @unchecked Sendable {
            var shouldFailBeforeWrite = true
        }

        let fault = FaultState()
        let namespace = "b2a-write-reject-\(UUID().uuidString)"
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
                if case .beforeSQLiteWrite = phase, fault.shouldFailBeforeWrite {
                    throw NSError(domain: "TestSQLiteWrite", code: 1)
                }
            }
        )
        let db = try LocalDatabase(path: location.databaseURL().path)
        let userID = UUID()
        let seededProfile = try await db.activateAuthenticatedProfile(
            userID: userID,
            provider: .apple,
            sessionExpiresAt: Date().addingTimeInterval(3600),
            now: Date()
        )
        let analytics = RecordingAnalytics()
        let wakeScheduler = AuthorizedTestWakeAlarmScheduler()
        let model = makeTestAppModel(
            store: store,
            wakeAlarms: WakeAlarmService(scheduler: wakeScheduler),
            analytics: analytics
        )
        model.setLaunchDestinationForTesting(.home)
        model.setSessionForTesting(profileID: seededProfile.id, userID: userID)

        var draft = model.tonightScheduleUIModel
        draft.wakeHour = 7
        draft.wakeMinute = 48
        draft.isEnabled = false

        let view = SleepTabView(model: model, initialDraft: draft)
        view.saveAlarm()

        // Pending immediately: no saved confirmation, no .alarmSaved analytics yet
        XCTAssertEqual(model.tonightScheduleSaveState, .pending(scheduleID: draft.id))
        XCTAssertFalse(analytics.events.contains(.alarmSaved))
        XCTAssertNil(model.feedbackMessage)

        try await waitUntil {
            if case .failedLocally = model.tonightScheduleSaveState {
                return true
            }
            return false
        }

        // Rejected local write: no saved confirmation, no .alarmSaved analytics, draft preserved for retry
        XCTAssertFalse(analytics.events.contains(.alarmSaved))
        XCTAssertEqual(model.feedbackMessage, "The schedule could not be saved. Nothing was replaced.")
        XCTAssertEqual(view.currentDraft.wakeHour, 7)
        XCTAssertEqual(view.currentDraft.wakeMinute, 48)
        XCTAssertFalse(view.currentDraft.isEnabled)
        let persistedBeforeRetry = try await db.alarmSchedules(profileID: seededProfile.id)
        XCTAssertTrue(persistedBeforeRetry.isEmpty)

        // Retry after clearing fault -> succeeds durably
        fault.shouldFailBeforeWrite = false
        view.saveAlarm()
        try await waitUntil {
            if case .savedLocally = model.tonightScheduleSaveState {
                return true
            }
            return false
        }
        XCTAssertTrue(analytics.events.contains(.alarmSaved))
        let persistedAfterRetry = try await db.alarmSchedules(profileID: seededProfile.id)
        XCTAssertEqual(persistedAfterRetry.count, 1)
        XCTAssertEqual(persistedAfterRetry.first?.wakeMinute, 48)
        XCTAssertFalse(try XCTUnwrap(persistedAfterRetry.first).isEnabled)
    }

    @MainActor
    func testSQLiteCommitFollowedByQueueFailurePreservesCommittedRecordInUIAndSQLite() async throws {
        let namespace = "b2a-queuefail-\(UUID().uuidString)"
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
                if case .afterSQLiteCommitBeforeQueue = phase {
                    throw NSError(domain: "TestSyncQueue", code: 503)
                }
            }
        )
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

        var draft = model.tonightScheduleUIModel
        draft.name = "Committed Schedule"
        draft.wakeHour = 6
        draft.wakeMinute = 55
        draft.isEnabled = true

        XCTAssertTrue(model.saveTonightScheduleDraft(draft, immediate: true))
        try await waitUntil {
            model.scheduleReconciliationWarnings[draft.id]?.service == .syncQueue
        }

        // UI must NOT roll back when SQLite already committed the record
        XCTAssertEqual(model.alarmSchedules.count, 1)
        XCTAssertEqual(model.alarmSchedules.first?.wakeMinute, 55)
        let persisted = try await db.alarmSchedules(profileID: seededProfile.id)
        XCTAssertEqual(persisted.count, 1)
        XCTAssertEqual(persisted.first?.wakeMinute, 55)
        XCTAssertTrue(model.feedbackMessage?.contains("sync queuing failed") == true)
    }

    @MainActor
    func testInterleavedRapidOnOffSaveDoesNotClearNewerTaskHandleOrReenableStaleEvents() async throws {
        actor Gate {
            private var suspended = false
            private var continuation: CheckedContinuation<Void, Never>?
            func suspendOnce() async {
                guard !suspended else { return }
                suspended = true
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
        let namespace = "b2a-interleave-onoff-\(UUID().uuidString)"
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
                if case .beforeSQLiteWrite = phase, schedule.isEnabled {
                    await gate.suspendOnce()
                }
            }
        )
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

        var onDraft = model.tonightScheduleUIModel
        onDraft.wakeHour = 7
        onDraft.wakeMinute = 10
        onDraft.isEnabled = true

        // Start Task 1 (On) and let it suspend inside store.saveAlarmSchedule
        XCTAssertTrue(model.saveTonightScheduleDraft(onDraft, immediate: true))
        try await Task.sleep(nanoseconds: 50_000_000)

        // While Task 1 is suspended, user toggles Off -> Save (Task 2)
        var offDraft = onDraft
        offDraft.isEnabled = false
        XCTAssertTrue(model.saveTonightScheduleDraft(offDraft, immediate: true))

        // Wait for Task 2 (Off) to commit
        try await waitUntil {
            guard let row = try? await db.alarmSchedules(profileID: seededProfile.id).first else { return false }
            return !row.isEnabled
        }

        // Now resume Task 1 (cancelled On task) — it must NOT overwrite Off or re-enable wake alarms
        await gate.resume()
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertFalse(model.tonightScheduleUIModel.isEnabled)
        XCTAssertTrue(wakeScheduler.activeAlarmIDs.isEmpty)
        let freshDB = try LocalDatabase(path: location.databaseURL().path)
        let persisted = try await freshDB.alarmSchedules(profileID: seededProfile.id)
        XCTAssertEqual(persisted.count, 1)
        XCTAssertFalse(try XCTUnwrap(persisted.first).isEnabled)
    }

    @MainActor
    func testInterleavedDelayedFailureOnAWhileBSavesDoesNotRollBackB() async throws {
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
            bedtimeMinute: 30,
            wakeHour: 8,
            wakeMinute: 30,
            repeatWeekdaysMask: 0b0111_1111,
            bedtimeReminderLeadMinutes: 15,
            preWakeReminderLeadMinutes: 15,
            wakeAudio: .bundled(id: SystemAudioAssets.defaultAlarmAssetID, title: "Gentle rise"),
            isEnabled: true
        )

        final class GateToggle: @unchecked Sendable {
            var blockAndFailA = false
        }
        let toggle = GateToggle()

        let namespace = "b2a-interleave-ab-\(UUID().uuidString)"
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
                if case .beforeSQLiteWrite = phase, schedule.id == scheduleA.id, toggle.blockAndFailA {
                    await gate.wait()
                    throw NSError(domain: "TestDelayedFailureA", code: 1)
                }
            }
        )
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

        XCTAssertTrue(model.saveScheduleUI(scheduleA))
        XCTAssertTrue(model.saveScheduleUI(scheduleB))
        try await waitUntil {
            await (try? db.alarmSchedules(profileID: seededProfile.id).count) == 2
        }

        // Now edit A (suspended + will fail), then edit B (succeeds immediately)
        toggle.blockAndFailA = true
        var editedA = scheduleA
        editedA.wakeMinute = 15
        XCTAssertTrue(model.saveScheduleUI(editedA))
        try await Task.sleep(nanoseconds: 40_000_000)

        var editedB = scheduleB
        editedB.wakeMinute = 45
        XCTAssertTrue(model.saveScheduleUI(editedB))
        try await waitUntil {
            guard let rows = try? await db.alarmSchedules(profileID: seededProfile.id) else { return false }
            return rows.first(where: { $0.id == scheduleB.id })?.wakeMinute == 45
        }

        // Resume A so it fails -> must roll back ONLY A (to 0), NEVER B (must stay 45)
        await gate.resume()
        try await waitUntil {
            model.feedbackMessage == "The schedule could not be saved. Nothing was replaced."
        }

        XCTAssertEqual(model.alarmSchedules.first(where: { $0.id == scheduleA.id })?.wakeMinute, 0)
        XCTAssertEqual(model.alarmSchedules.first(where: { $0.id == scheduleB.id })?.wakeMinute, 45)
        let persisted = try await db.alarmSchedules(profileID: seededProfile.id)
        XCTAssertEqual(persisted.first(where: { $0.id == scheduleA.id })?.wakeMinute, 0)
        XCTAssertEqual(persisted.first(where: { $0.id == scheduleB.id })?.wakeMinute, 45)
    }

    @MainActor
    func testProfileSwitchDuringSuspendedSaveDoesNotLeakIntoNewProfile() async throws {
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
        final class GateToggle: @unchecked Sendable {
            var shouldSuspend = true
        }
        let toggle = GateToggle()

        let namespace = "b2a-profswitch-\(UUID().uuidString)"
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
                if case .beforeSQLiteWrite = phase, toggle.shouldSuspend {
                    toggle.shouldSuspend = false
                    await gate.wait()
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
        draft1.name = "Profile 1 Alarm"
        draft1.wakeHour = 6
        draft1.wakeMinute = 15
        draft1.isEnabled = true

        XCTAssertTrue(model.saveTonightScheduleDraft(draft1, immediate: true))
        try await Task.sleep(nanoseconds: 50_000_000)

        // Switch to Profile 2 while Profile 1's save is suspended
        model.signOut()
        let user2 = UUID()
        let profile2ID = UUID()
        model.setSessionForTesting(profileID: profile2ID, userID: user2)
        model.feedbackMessage = nil

        // Resume Profile 1's save -> must NOT leak into Profile 2's in-memory state
        await gate.resume()
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertTrue(model.alarmSchedules.isEmpty)
        XCTAssertNil(model.feedbackMessage)
        XCTAssertEqual(model.tonightScheduleSaveState, .idle)
        XCTAssertTrue(model.scheduleReconciliationWarnings.isEmpty)
        let p2Rows = try await db.alarmSchedules(profileID: profile2ID)
        XCTAssertTrue(p2Rows.isEmpty)
    }
}
