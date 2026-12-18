import AlarmKit
import Foundation
import GRDB
@testable import SleepParalysisCompanion
import XCTest

final class BedtimeReminderToggleOffTests: XCTestCase {
    @MainActor
    func testAuthorizedOffPersistsAndRemovesOnlyAppOwnedBedtimeReminderIDs() async throws {
        let ownedCurrentID = "sleepcompanion.sleep.reminder.legacy.1"
        let ownedLegacyID = "paralux.sleep.reminder.legacy.2"
        let unrelatedID = "other.application.notification"
        let snoozeBackupID = AppModel.snoozeBackupNotificationIdentifier
        let wakeAlarmID = "alarmkit.wake.schedule"
        let scheduler = OffPathReminderScheduler(
            authorization: .authorized,
            pending: [ownedCurrentID, ownedLegacyID, unrelatedID, snoozeBackupID, wakeAlarmID]
        )
        let wakeScheduler = OffPathWakeAlarmScheduler()
        let fixture = try await makeModel(
            reminderScheduler: scheduler,
            wakeScheduler: wakeScheduler
        )
        let model = fixture.model
        let database = fixture.database
        let profileID = fixture.profileID

        model.setBedtimeRemindersEnabled(false)
        try await waitForPreference(false, in: model)

        XCTAssertFalse(try XCTUnwrap(model.settings).bedtimeRemindersEnabled)
        let persistedSettings = try await database.settings(profileID: profileID)
        XCTAssertFalse(try XCTUnwrap(persistedSettings).bedtimeRemindersEnabled)
        let removed = await scheduler.removedIdentifiers
        XCTAssertEqual(Set(removed), Set([ownedCurrentID, ownedLegacyID]))
        let pending = await scheduler.pendingIdentifiers()
        XCTAssertEqual(Set(pending), Set([unrelatedID, snoozeBackupID, wakeAlarmID]))
        XCTAssertFalse(pending.contains(ownedCurrentID))
        XCTAssertFalse(pending.contains(ownedLegacyID))
        XCTAssertEqual(model.feedbackMessage, "Bedtime reminders are off.")
        XCTAssertEqual(wakeScheduler.invocationCount, 0)
    }

    @MainActor
    func testOffKeepsPreferenceDisabledAndReportsFailureWhenOwnedIDRemainsPending() async throws {
        let ownedID = "sleepcompanion.sleep.reminder.schedule.1"
        let scheduler = OffPathReminderScheduler(
            authorization: .authorized,
            pending: [ownedID],
            identifiersToKeepAfterRemoval: [ownedID]
        )
        let wakeScheduler = OffPathWakeAlarmScheduler()
        let fixture = try await makeModel(
            reminderScheduler: scheduler,
            wakeScheduler: wakeScheduler
        )
        let model = fixture.model
        let database = fixture.database
        let profileID = fixture.profileID

        model.setBedtimeRemindersEnabled(false)
        try await waitForPreference(false, in: model)
        try await waitForFeedback(on: model)

        XCTAssertFalse(try XCTUnwrap(model.settings).bedtimeRemindersEnabled)
        let persistedSettings = try await database.settings(profileID: profileID)
        XCTAssertFalse(try XCTUnwrap(persistedSettings).bedtimeRemindersEnabled)
        let pending = await scheduler.pendingIdentifiers()
        XCTAssertEqual(pending, [ownedID])
        XCTAssertEqual(
            model.feedbackMessage,
            "Bedtime reminders are off, but some notifications could not be removed. Try again later."
        )
        XCTAssertNotEqual(model.feedbackMessage, "Bedtime reminders are off.")
        XCTAssertEqual(wakeScheduler.invocationCount, 0)
    }

    @MainActor
    func testBedtimeTogglePreservesPendingSettingsPayload() async throws {
        let namespace = "b51g-\(UUID().uuidString)"
        let location = LocalStoreLocation(namespace: namespace)
        let database = try LocalDatabase(path: location.databaseURL().path)
        let profileID = UUID()
        let userID = UUID()
        let seededAt = Date(timeIntervalSince1970: 1_753_660_800)

        let seededSettings = AppSettings(
            profileID: profileID,
            preferredGroundingAssetID: "calm-grounding-v2",
            preferredModality: .audio,
            hapticsEnabled: true,
            lastSelectedHistoryPeriod: .thirtyDays,
            diagnosticsEnabled: false,
            bedtimeRemindersEnabled: true,
            defaultSleepSupport: .quickSleep,
            defaultPostEpisodeSupport: .callPartner,
            updatedAt: seededAt,
            revision: 1
        )
        let seededProfile = LocalProfile(
            id: profileID,
            createdAt: seededAt,
            onboardingCompletedAt: seededAt,
            productNoticeVersion: "test-v1",
            productNoticeSeenAt: seededAt,
            ownership: .accountLinked,
            accountUserID: userID,
            accountLinkState: .linked,
            displayName: "B5.1G Tester",
            revision: 1
        )
        try await database.createProfile(seededProfile, settings: seededSettings)

        let pendingOperation = SynchronizationOperation(
            id: UUID(),
            profileID: profileID,
            entityType: .settings,
            entityID: profileID,
            operation: .upsert,
            idempotencyKey: UUID(),
            baseRevision: 0,
            localRevision: 1,
            state: .pending,
            attemptCount: 0,
            nextAttemptAt: nil,
            lastErrorCategory: nil,
            createdAt: seededAt,
            updatedAt: seededAt
        )
        try await database.enqueueLatestUpsert(pendingOperation)

        let initialOperations = try await database.operations(profileID: profileID)
        XCTAssertEqual(initialOperations, [pendingOperation])
        let originalOperation = try XCTUnwrap(initialOperations.first)

        let provider = LocalDatabaseOutboundPayloadProvider(database: database)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]

        let initialPayload = try await provider.payload(
            for: originalOperation,
            authenticatedUserID: userID
        )
        let initialBytes = try encoder.encode(initialPayload)
        let expectedJSONKeys = Set([
            RemoteSettingsDTO.CodingKeys.id.rawValue,
            RemoteSettingsDTO.CodingKeys.ownerUserID.rawValue,
            RemoteSettingsDTO.CodingKeys.preferredGroundingAssetID.rawValue,
            RemoteSettingsDTO.CodingKeys.preferredModality.rawValue,
            RemoteSettingsDTO.CodingKeys.hapticsEnabled.rawValue,
            RemoteSettingsDTO.CodingKeys.defaultSleepSupport.rawValue,
            RemoteSettingsDTO.CodingKeys.defaultPostEpisodeSupport.rawValue,
            RemoteSettingsDTO.CodingKeys.revision.rawValue,
        ])
        XCTAssertEqual(expectedJSONKeys.count, 8)
        let initialJSONObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: initialBytes) as? [String: Any]
        )
        XCTAssertEqual(Set(initialJSONObject.keys), expectedJSONKeys)
        XCTAssertNil(initialJSONObject["bedtime_reminders_enabled"])
        XCTAssertNil(initialJSONObject["bedtimeRemindersEnabled"])

        let scheduler = OffPathReminderScheduler(authorization: .authorized, pending: [])
        let wakeScheduler = OffPathWakeAlarmScheduler()
        let store = IntegratedPhase1Store(
            location: location,
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain()),
            remote: nil
        )
        let model = makeTestAppModel(
            store: store,
            reminders: SleepReminderService(scheduler: scheduler),
            wakeAlarms: WakeAlarmService(scheduler: wakeScheduler)
        )
        model.setSessionForTesting(profileID: profileID, userID: userID, settings: seededSettings)

        model.setBedtimeRemindersEnabled(false)
        try await waitForPreference(false, expectedFeedback: "Bedtime reminders are off.", in: model)

        var expectedOff = seededSettings
        expectedOff.bedtimeRemindersEnabled = false
        XCTAssertEqual(model.settings, expectedOff)
        let persistedOff = try await database.settings(profileID: profileID)
        XCTAssertEqual(persistedOff, expectedOff)
        let operationsAfterOff = try await database.operations(profileID: profileID)
        XCTAssertEqual(operationsAfterOff, initialOperations)

        let payloadAfterOff = try await provider.payload(
            for: originalOperation,
            authenticatedUserID: userID
        )
        let bytesAfterOff = try encoder.encode(payloadAfterOff)
        XCTAssertEqual(bytesAfterOff, initialBytes)
        let jsonAfterOff = try XCTUnwrap(
            JSONSerialization.jsonObject(with: bytesAfterOff) as? [String: Any]
        )
        XCTAssertEqual(Set(jsonAfterOff.keys), expectedJSONKeys)

        model.setBedtimeRemindersEnabled(true)
        try await waitForPreference(true, expectedFeedback: "Bedtime reminders are on.", in: model)

        XCTAssertEqual(model.settings, seededSettings)
        let persistedOn = try await database.settings(profileID: profileID)
        XCTAssertEqual(persistedOn, seededSettings)
        let operationsAfterOn = try await database.operations(profileID: profileID)
        XCTAssertEqual(operationsAfterOn, initialOperations)

        let payloadAfterOn = try await provider.payload(
            for: originalOperation,
            authenticatedUserID: userID
        )
        let bytesAfterOn = try encoder.encode(payloadAfterOn)
        XCTAssertEqual(bytesAfterOn, initialBytes)
        let jsonAfterOn = try XCTUnwrap(
            JSONSerialization.jsonObject(with: bytesAfterOn) as? [String: Any]
        )
        XCTAssertEqual(Set(jsonAfterOn.keys), expectedJSONKeys)
    }

    @MainActor
    func testBedtimeReminderSaveFailurePreservesPreviousState() async throws {
        let directions: [(initial: Bool, target: Bool)] = [
            (initial: true, target: false),
            (initial: false, target: true),
        ]

        for direction in directions {
            let namespace = "b51h-\(UUID().uuidString)"
            let location = LocalStoreLocation(namespace: namespace)
            let database = try LocalDatabase(path: location.databaseURL().path)
            let profileID = UUID()
            let userID = UUID()
            let seededAt = Date(timeIntervalSince1970: 1_753_660_800)

            let initialSettings = AppSettings(
                profileID: profileID,
                preferredGroundingAssetID: "calm-grounding-v2",
                preferredModality: .audio,
                hapticsEnabled: true,
                lastSelectedHistoryPeriod: .thirtyDays,
                diagnosticsEnabled: false,
                bedtimeRemindersEnabled: direction.initial,
                defaultSleepSupport: .quickSleep,
                defaultPostEpisodeSupport: .callPartner,
                updatedAt: seededAt,
                revision: 1
            )
            let seededProfile = LocalProfile(
                id: profileID,
                createdAt: seededAt,
                onboardingCompletedAt: seededAt,
                productNoticeVersion: "test-v1",
                productNoticeSeenAt: seededAt,
                ownership: .accountLinked,
                accountUserID: userID,
                accountLinkState: .linked,
                displayName: "B5.1H Tester",
                revision: 1
            )
            try await database.createProfile(seededProfile, settings: initialSettings)

            let pendingOperation = SynchronizationOperation(
                id: UUID(),
                profileID: profileID,
                entityType: .settings,
                entityID: profileID,
                operation: .upsert,
                idempotencyKey: UUID(),
                baseRevision: 0,
                localRevision: 1,
                state: .pending,
                attemptCount: 0,
                nextAttemptAt: nil,
                lastErrorCategory: nil,
                createdAt: seededAt,
                updatedAt: seededAt
            )
            try await database.enqueueLatestUpsert(pendingOperation)
            let initialOperations = try await database.operations(profileID: profileID)

            let ownedID = "sleepcompanion.sleep.reminder.schedule.1"
            let unrelatedID = "other.application.notification"
            let scheduler = OffPathReminderScheduler(
                authorization: .authorized,
                pending: [ownedID, unrelatedID]
            )
            let wakeScheduler = OffPathWakeAlarmScheduler()
            let store = IntegratedPhase1Store(
                location: location,
                preferences: AccountBoundPreferencesStore(keychain: LockedKeychain()),
                remote: nil
            )
            let model = makeTestAppModel(
                store: store,
                reminders: SleepReminderService(scheduler: scheduler),
                wakeAlarms: WakeAlarmService(scheduler: wakeScheduler)
            )
            model.setSessionForTesting(profileID: profileID, userID: userID, settings: initialSettings)

            let schedule = AlarmSchedule(
                profileID: profileID,
                name: "Weeknight bedtime",
                bedtimeHour: 22,
                bedtimeMinute: 30,
                wakeHour: 6,
                wakeMinute: 45,
                weekdaysMask: (1 << 1) | (1 << 3),
                bedtimeReminderLeadMinutes: 15,
                isEnabled: true
            )
            try AlarmScheduleValidator.validate([schedule])
            model.setAlarmSchedulesForTesting([schedule])

            let triggerQueue = try DatabaseQueue(path: location.databaseURL().path)
            try await triggerQueue.write { db in
                try db.execute(sql: """
                CREATE TRIGGER fail_bedtime_reminder_update
                BEFORE UPDATE OF bedtimeRemindersEnabled ON app_settings
                BEGIN
                    SELECT RAISE(ABORT, 'test write failure');
                END;
                """)
            }

            model.setBedtimeRemindersEnabled(direction.target)
            try await waitForAnyFeedback(in: model)

            XCTAssertEqual(model.settings, initialSettings)
            let persistedSettings = try await database.settings(profileID: profileID)
            XCTAssertEqual(persistedSettings, initialSettings)
            let operations = try await database.operations(profileID: profileID)
            XCTAssertEqual(operations, initialOperations)

            let pending = await scheduler.pendingIdentifiers()
            XCTAssertEqual(pending, [ownedID, unrelatedID].sorted())
            let addCount = await scheduler.addInvocationCount
            let removeCount = await scheduler.removeInvocationCount
            let removed = await scheduler.removedIdentifiers
            XCTAssertEqual(addCount, 0)
            XCTAssertEqual(removeCount, 0)
            XCTAssertTrue(removed.isEmpty)
            XCTAssertEqual(wakeScheduler.invocationCount, 0)
            XCTAssertEqual(
                model.feedbackMessage,
                "Couldn’t save your bedtime reminder preference. Your setting is unchanged. Please try again."
            )
        }
    }

    @MainActor
    func testScheduleChangesDoNotRecreateBedtimeRemindersWhileOff() async throws {
        let namespace = "b51k-\(UUID().uuidString)"
        let location = LocalStoreLocation(namespace: namespace)
        defer {
            if let url = try? location.databaseURL() {
                try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
            }
        }
        let database = try LocalDatabase(path: location.databaseURL().path)
        let userID = UUID()
        let profile = try await database.activateAuthenticatedProfile(
            userID: userID,
            provider: .apple,
            sessionExpiresAt: Date().addingTimeInterval(3600),
            now: Date()
        )
        let storedSettings = try await database.settings(profileID: profile.id)
        let settings = try XCTUnwrap(storedSettings)
        let owned = "sleepcompanion.sleep.reminder.legacy.1"
        let unrelated = "other.application.notification"
        let snooze = AppModel.snoozeBackupNotificationIdentifier
        let scheduler = OffPathReminderScheduler(authorization: .authorized, pending: [owned, unrelated, snooze])
        let model = makeTestAppModel(
            store: makeTestPhase1Store(namespace: namespace),
            reminders: SleepReminderService(scheduler: scheduler),
            wakeAlarms: WakeAlarmService(scheduler: OffPathWakeAlarmScheduler())
        )
        model.setLaunchDestinationForTesting(.home)
        model.setSessionForTesting(profileID: profile.id, userID: userID, settings: settings)

        /// Compare dates in the same representation used by persisted rows.
        func stored(_ schedule: AlarmSchedule) -> AlarmSchedule {
            AlarmSchedule(
                id: schedule.id,
                profileID: schedule.profileID,
                name: schedule.name,
                kind: schedule.kind,
                bedtimeHour: schedule.bedtimeHour,
                bedtimeMinute: schedule.bedtimeMinute,
                wakeHour: schedule.wakeHour,
                wakeMinute: schedule.wakeMinute,
                weekdaysMask: schedule.weekdaysMask,
                oneTimeDate: schedule.oneTimeDate,
                bedtimeReminderLeadMinutes: schedule.bedtimeReminderLeadMinutes,
                wakeReminderLeadMinutes: schedule.wakeReminderLeadMinutes,
                finalWakeAlarmEnabled: schedule.finalWakeAlarmEnabled,
                wakeAudio: schedule.wakeAudio,
                snoozeMinutes: schedule.snoozeMinutes,
                isEnabled: schedule.isEnabled,
                sortOrder: schedule.sortOrder,
                createdAt: Date(timeIntervalSince1970: schedule.createdAt.timeIntervalSince1970),
                updatedAt: Date(timeIntervalSince1970: schedule.updatedAt.timeIntervalSince1970),
                revision: schedule.revision
            )
        }
        func checkpoint(
            _ step: String,
            after previous: Int,
            matching expected: ([AlarmSchedule]) -> Bool
        ) async throws {
            for _ in 0 ..< 500 {
                let persisted = try await database.alarmSchedules(profileID: profile.id)
                let reads = await scheduler.postRemovalReadCount
                if reads > previous, expected(persisted), model.alarmSchedules.map(stored) == persisted {
                    XCTAssertFalse(try XCTUnwrap(model.settings).bedtimeRemindersEnabled)
                    let savedSettings = try await database.settings(profileID: profile.id)
                    XCTAssertFalse(try XCTUnwrap(savedSettings).bedtimeRemindersEnabled)
                    let pending = await scheduler.observedPendingIdentifiers()
                    XCTAssertEqual(Set(pending), Set([unrelated, snooze]))
                    let removed = await scheduler.removedIdentifiers
                    XCTAssertEqual(Set(removed), Set([owned]))
                    let adds = await scheduler.addInvocationCount
                    let prompts = await scheduler.authorizationRequestCount
                    XCTAssertEqual(adds, 0)
                    XCTAssertEqual(prompts, 0)
                    return
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            let persisted = try await database.alarmSchedules(profileID: profile.id)
            let normalized = model.alarmSchedules.map(stored)
            let differences = zip(normalized, persisted).enumerated().flatMap { index, pair in
                let lhs = Array(Mirror(reflecting: pair.0).children)
                let rhs = Array(Mirror(reflecting: pair.1).children)
                return zip(lhs, rhs).compactMap { left, right -> String? in
                    guard String(reflecting: left.value) != String(reflecting: right.value) else { return nil }
                    return "\(index).\(left.label ?? "?")"
                }
            }
            let reads = await scheduler.postRemovalReadCount
            let details = "\(step): post-removal reads previous=\(previous) current=\(reads); "
                + "expected-state predicate=\(expected(persisted)); model/database equal=\(normalized == persisted); "
                + "counts=\(normalized.count)/\(persisted.count); differing fields=\(differences)"
            throw NSError(domain: "ScheduleCheckpoint", code: 1, userInfo: [NSLocalizedDescriptionKey: details])
        }

        let initialReads = await scheduler.postRemovalReadCount
        model.setBedtimeRemindersEnabled(false)
        try await checkpoint("Off", after: initialReads) { $0.isEmpty }

        let audio = ScheduleUIAudioSelection.bundled(id: SystemAudioAssets.defaultAlarmAssetID, title: "Gentle rise")
        let scheduleA = ScheduleUIModel(
            name: "Schedule A",
            kind: .sleep,
            bedtimeHour: 22,
            bedtimeMinute: 0,
            wakeHour: 6,
            wakeMinute: 0,
            repeatWeekdaysMask: 1 << 1,
            bedtimeReminderLeadMinutes: 15,
            wakeAudio: audio,
            isEnabled: true
        )
        let scheduleB = ScheduleUIModel(
            name: "Schedule B",
            kind: .sleep,
            bedtimeHour: 23,
            bedtimeMinute: 0,
            wakeHour: 7,
            wakeMinute: 0,
            repeatWeekdaysMask: 1 << 3,
            bedtimeReminderLeadMinutes: 30,
            wakeAudio: audio,
            isEnabled: true
        )
        var reads = await scheduler.postRemovalReadCount
        XCTAssertTrue(model.saveScheduleUI(scheduleA))
        try await checkpoint("create A", after: reads) { $0.count == 1 && $0[0].id == scheduleA.id }
        let savedA = try XCTUnwrap(model.alarmSchedules.first { $0.id == scheduleA.id })
        XCTAssertFalse(SleepReminderPlanner.plans(for: savedA).isEmpty)

        reads = await scheduler.postRemovalReadCount
        XCTAssertTrue(model.saveScheduleUI(scheduleB))
        try await checkpoint("create B", after: reads) { $0.count == 2 && $0.contains { $0.id == scheduleB.id } }
        let savedB = try XCTUnwrap(model.alarmSchedules.first { $0.id == scheduleB.id })
        XCTAssertFalse(SleepReminderPlanner.plans(for: savedB).isEmpty)
        XCTAssertEqual(model.alarmSchedules.first { $0.id == scheduleA.id }, savedA)

        var edited = ScheduleUIModel(savedA)
        edited.bedtimeHour = 21
        edited.bedtimeMinute = 30
        edited.bedtimeReminderLeadMinutes = 30
        reads = await scheduler.postRemovalReadCount
        XCTAssertTrue(model.saveScheduleUI(edited))
        try await checkpoint("edit A", after: reads) { schedules in
            schedules.first { $0.id == scheduleA.id }.map {
                $0.bedtimeHour == 21 && $0.bedtimeMinute == 30 && $0.bedtimeReminderLeadMinutes == 30 && $0.isEnabled
            } == true && schedules.first { $0.id == scheduleB.id } == stored(savedB)
        }
        let editedA = try XCTUnwrap(model.alarmSchedules.first { $0.id == scheduleA.id })
        XCTAssertFalse(SleepReminderPlanner.plans(for: editedA).isEmpty)

        reads = await scheduler.postRemovalReadCount
        model.toggleScheduleUI(ScheduleUIModel(editedA), enabled: false)
        try await checkpoint("disable A", after: reads) { schedules in
            schedules.first { $0.id == scheduleA.id }.map {
                !$0.isEnabled && $0.bedtimeHour == 21 && $0.bedtimeMinute == 30 && $0.bedtimeReminderLeadMinutes == 30
            } == true && schedules.first { $0.id == scheduleB.id } == stored(savedB)
        }
        let disabledA = try XCTUnwrap(model.alarmSchedules.first { $0.id == scheduleA.id })
        reads = await scheduler.postRemovalReadCount
        model.deleteScheduleUI(ScheduleUIModel(disabledA))
        try await checkpoint("delete A", after: reads) { $0 == [stored(savedB)] }
    }

    @MainActor
    func testSuspendedReminderToggleDoesNotPublishIntoAnotherSession() async throws {
        let cases: [(enabled: Bool, fails: Bool)] = [(true, false), (true, true), (false, false), (false, true)]
        let unrelatedID = "other.application.notification"
        let ownedID = "sleepcompanion.sleep.reminder.original"

        for scenario in cases {
            let label = "Turn \(scenario.enabled ? "On" : "Off"), \(scenario.fails ? "failure" : "success")"
            let suspended = expectation(description: "\(label) reached the scheduler gate")
            let completed = expectation(description: "\(label) finished")
            let scheduler = SessionSwitchReminderScheduler(
                gateOnAdd: scenario.enabled,
                fails: scenario.fails,
                pending: scenario.enabled ? [unrelatedID] : [unrelatedID, ownedID],
                suspended: suspended
            )
            let wakeScheduler = OffPathWakeAlarmScheduler()
            let fixture = try await makeModel(
                reminderScheduler: scheduler,
                wakeScheduler: wakeScheduler,
                bedtimeRemindersEnabled: !scenario.enabled
            )
            let model = fixture.model
            let database = fixture.database
            let profileID = fixture.profileID
            let userID = try XCTUnwrap(model.userID)
            var committedSettings = try XCTUnwrap(model.settings)
            committedSettings.bedtimeRemindersEnabled = scenario.enabled

            let originalSchedule = AlarmSchedule(
                profileID: profileID,
                name: "Original bedtime",
                bedtimeHour: 22,
                bedtimeMinute: 0,
                wakeHour: 6,
                wakeMinute: 0,
                weekdaysMask: 1 << 1,
                bedtimeReminderLeadMinutes: 15,
                isEnabled: true
            )
            let plan = try XCTUnwrap(SleepReminderPlanner.plans(for: originalSchedule).first)
            model.setAlarmSchedulesForTesting([originalSchedule])

            let operation = Task {
                await model.applyBedtimeReminderPreference(scenario.enabled, profileID: profileID, activeUserID: userID)
                completed.fulfill()
            }
            guard await XCTWaiter.fulfillment(of: [suspended], timeout: 5) == .completed else {
                await scheduler.release()
                operation.cancel()
                XCTFail("\(label) did not reach the scheduler gate")
                return
            }

            do {
                let storedSettings = try await database.settings(profileID: profileID)
                XCTAssertEqual(storedSettings, committedSettings, label)
                XCTAssertEqual(model.settings, committedSettings, label)
            } catch {
                XCTFail("\(label) could not read the original commit: \(error)")
            }

            // Keep the profile for Off/failure to exercise the user check independently.
            let replacementProfileID = !scenario.enabled && scenario.fails ? profileID : UUID()
            let replacementUserID = UUID()
            model.setSessionForTesting(profileID: replacementProfileID, userID: replacementUserID)
            model.settings?.bedtimeRemindersEnabled = !scenario.enabled
            let replacementSettings = model.settings
            let replacementSchedule = AlarmSchedule(
                profileID: replacementProfileID,
                name: "Replacement bedtime",
                bedtimeHour: 23,
                bedtimeMinute: 0,
                wakeHour: 7,
                wakeMinute: 0,
                weekdaysMask: 1 << 2,
                bedtimeReminderLeadMinutes: 30,
                isEnabled: true
            )
            model.setAlarmSchedulesForTesting([replacementSchedule])
            model.reminderAuthorization = .denied
            let replacementFeedback = "Replacement session feedback (\(label))"
            model.feedbackMessage = replacementFeedback

            await scheduler.release()
            guard await XCTWaiter.fulfillment(of: [completed], timeout: 5) == .completed else {
                operation.cancel()
                XCTFail("\(label) did not finish after releasing the scheduler gate")
                return
            }
            await operation.value

            XCTAssertEqual(model.profileID, replacementProfileID, label)
            XCTAssertEqual(model.userID, replacementUserID, label)
            XCTAssertEqual(model.settings, replacementSettings, label)
            XCTAssertEqual(model.alarmSchedules, [replacementSchedule], label)
            XCTAssertEqual(model.reminderAuthorization, .denied, label)
            XCTAssertEqual(model.feedbackMessage, replacementFeedback, label)
            let storedSettings = try await database.settings(profileID: profileID)
            XCTAssertEqual(storedSettings, committedSettings, label)
            var expectedPending: Set<String> = [unrelatedID]
            if scenario.enabled, !scenario.fails {
                expectedPending.insert(plan.identifier)
            }
            if !scenario.enabled, scenario.fails {
                expectedPending.insert(ownedID)
            }
            let pending = await scheduler.pendingIdentifiers()
            XCTAssertEqual(Set(pending), expectedPending, label)
            XCTAssertEqual(wakeScheduler.invocationCount, 0, label)
        }
    }

    @MainActor
    func makeModel(
        reminderScheduler: any ReminderNotificationScheduling,
        wakeScheduler: OffPathWakeAlarmScheduler,
        bedtimeRemindersEnabled: Bool = true,
        authService: any OAuthSessionServicing = UnavailableOAuthSessionService()
    ) async throws -> BedtimeReminderFixture {
        let namespace = "b51b-\(UUID().uuidString)"
        let location = LocalStoreLocation(namespace: namespace)
        let database = try LocalDatabase(path: location.databaseURL().path)
        let profileID = UUID()
        let fixture = Phase1BFixture.settings()
        let settings = AppSettings(
            profileID: profileID,
            preferredGroundingAssetID: fixture.preferredGroundingAssetID,
            preferredModality: fixture.preferredModality,
            hapticsEnabled: fixture.hapticsEnabled,
            lastSelectedHistoryPeriod: fixture.lastSelectedHistoryPeriod,
            diagnosticsEnabled: fixture.diagnosticsEnabled,
            bedtimeRemindersEnabled: bedtimeRemindersEnabled,
            updatedAt: fixture.updatedAt,
            revision: fixture.revision
        )
        try await database.createProfile(
            LocalProfile(
                id: profileID,
                createdAt: fixture.updatedAt,
                onboardingCompletedAt: fixture.updatedAt,
                productNoticeVersion: "test-v1",
                productNoticeSeenAt: fixture.updatedAt,
                ownership: .guestLocal,
                accountUserID: nil,
                accountLinkState: .localOnly
            ),
            settings: settings
        )
        let store = IntegratedPhase1Store(
            location: location,
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain())
        )
        let model = makeTestAppModel(
            authService: authService,
            store: store,
            reminders: SleepReminderService(scheduler: reminderScheduler),
            wakeAlarms: WakeAlarmService(scheduler: wakeScheduler)
        )
        model.setSessionForTesting(profileID: profileID, userID: UUID(), settings: settings)
        return BedtimeReminderFixture(model: model, database: database, profileID: profileID)
    }

    @MainActor
    private func waitForPreference(_ enabled: Bool, in model: AppModel) async throws {
        for _ in 0 ..< 200 {
            if model.settings?.bedtimeRemindersEnabled == enabled,
               model.feedbackMessage != nil
            {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for bedtime reminder preference update")
    }

    @MainActor
    private func waitForPreference(
        _ enabled: Bool,
        expectedFeedback: String,
        in model: AppModel
    ) async throws {
        for _ in 0 ..< 200 {
            if model.settings?.bedtimeRemindersEnabled == enabled,
               model.feedbackMessage == expectedFeedback
            {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for bedtime reminder preference update")
    }

    @MainActor
    private func waitForFeedback(on model: AppModel) async throws {
        let expected = "Bedtime reminders are off, but some notifications could not be removed. Try again later."
        for _ in 0 ..< 200 {
            if model.feedbackMessage == expected {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for failed removal feedback")
    }

    @MainActor
    private func waitForAnyFeedback(in model: AppModel) async throws {
        for _ in 0 ..< 200 {
            if model.feedbackMessage != nil {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for bedtime reminder feedback")
    }
}
