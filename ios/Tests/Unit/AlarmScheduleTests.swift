import Foundation
@testable import SleepParalysisCompanion
import XCTest

final class AlarmScheduleTests: XCTestCase {
    private let calendar: Calendar = {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        return value
    }()

    private var sunday: AlarmLocalDate {
        AlarmLocalDate(year: 2026, month: 8, day: 16)
    }

    func testEditorRoundTripPreservesAllWakeRoleCombinations() {
        for original in [ScheduleUIModel.newSleep, ScheduleUIModel.newWakeOnly] {
            for final in [false, true] {
                for gentle in [nil, 10] {
                    var draft = original
                    draft.isEnabled = true
                    draft.finalWakeAlarmEnabled = final
                    draft.gentleWakeLeadMinutes = gentle
                    let saved = draft.domainValue(profileID: UUID(), existing: nil, sortOrder: 0)
                    let reopened = ScheduleUIModel(saved)
                    XCTAssertEqual(reopened.finalWakeAlarmEnabled, final)
                    XCTAssertEqual(reopened.gentleWakeLeadMinutes, gentle)
                    XCTAssertEqual(reopened.bedtimeReminderLeadMinutes, draft.bedtimeReminderLeadMinutes)
                    let roles = WakeAlarmPlanner.plans(for: saved).map(\.role)
                    XCTAssertEqual(roles.contains(.finalWake), final)
                    XCTAssertEqual(roles.contains(.gentleAudio), gentle != nil)
                }
            }
        }
    }

    @MainActor
    func testTurningOffFinalAlarmCancelsOnlyThatRoleEvenWithDeniedPermission() async throws {
        let scheduler = AuthorizedTestWakeAlarmScheduler()
        let service = WakeAlarmService(scheduler: scheduler)
        var schedule = SleepSchedule.defaultValue.alarmSchedule
        let unrelated = UUID()
        scheduler.activeAlarmIDs.insert(unrelated)
        let initial = await service.reconcile(schedule: schedule, state: .init(scheduleID: schedule.id))
        XCTAssertEqual(initial.1, .scheduled)
        let final = try XCTUnwrap(initial.0.finalAlarmID.flatMap(UUID.init(uuidString:)))
        let gentle = try XCTUnwrap(initial.0.gentleAlarmID.flatMap(UUID.init(uuidString:)))

        scheduler.authorization = .denied
        schedule.finalWakeAlarmEnabled = false
        scheduler.failCancelIDs = [final]
        let failed = await service.reconcile(schedule: schedule, state: initial.0)
        XCTAssertEqual(failed.1, .failed)
        XCTAssertEqual(failed.0.finalAlarmID, final.uuidString)
        scheduler.failCancelIDs = []
        let retried = await service.reconcile(schedule: schedule, state: failed.0)
        XCTAssertEqual(retried.1, .denied)
        XCTAssertNil(retried.0.finalAlarmID)
        XCTAssertEqual(scheduler.activeAlarmIDs, [unrelated, gentle])

        schedule.wakeReminderLeadMinutes = nil
        let silent = await service.reconcile(schedule: schedule, state: retried.0)
        XCTAssertEqual(silent.1, .notRequested)
        XCTAssertEqual(scheduler.activeAlarmIDs, [unrelated])
    }

    func testFullScheduleHasIndependentWakePlans() throws {
        let id = try XCTUnwrap(UUID(uuidString: "10000000-0000-4000-8000-000000000001"))
        let schedule = AlarmSchedule(
            id: id,
            name: "Work nights",
            kind: .sleep,
            bedtimeHour: 22,
            bedtimeMinute: 30,
            wakeHour: 6,
            wakeMinute: 30,
            weekdaysMask: 0b0111_1111,
            bedtimeReminderLeadMinutes: 15,
            wakeReminderLeadMinutes: 15,
            finalWakeAlarmEnabled: true
        )

        let plans = WakeAlarmPlanner.plans(for: schedule)

        XCTAssertTrue(schedule.isValid)
        XCTAssertEqual(plans.map(\.role), [.gentleAudio, .finalWake])
        XCTAssertEqual(plans[0].hour, 6)
        XCTAssertEqual(plans[0].minute, 15)
        XCTAssertEqual(plans[1].hour, 6)
        XCTAssertEqual(plans[1].minute, 30)
        XCTAssertNotEqual(plans[0].scheduleSpecificIdentifier, plans[1].scheduleSpecificIdentifier)
    }

    func testSleepBedtimeReminderWrapsToPreviousConcreteDate() {
        let schedule = AlarmSchedule(
            name: "Midnight shift",
            kind: .sleep,
            bedtimeHour: 0,
            bedtimeMinute: 15,
            wakeHour: 7,
            wakeMinute: 0,
            weekdaysMask: 0b0000_0001,
            bedtimeReminderLeadMinutes: 30,
            wakeReminderLeadMinutes: nil,
            finalWakeAlarmEnabled: false
        )

        let occurrences = AlarmScheduleCollisionValidator.project(
            schedule: schedule,
            from: sunday,
            calendar: calendar
        )

        let reminder = occurrences.first { $0.role == .bedtimeReminder }
        XCTAssertEqual(reminder?.date, sunday.addingDays(-1, calendar: calendar))
        XCTAssertEqual(reminder?.minuteOfDay, 23 * 60 + 45)
        XCTAssertEqual(reminder?.weekday, 7)
    }

    func testWakeOnlyOneTimeProducesGentleAndFinalPlans() {
        let date = AlarmLocalDate(year: 2026, month: 8, day: 20)
        let schedule = AlarmSchedule(
            name: "Doctor appointment",
            kind: .wakeOnlyOneTime,
            bedtimeHour: nil,
            bedtimeMinute: nil,
            wakeHour: 6,
            wakeMinute: 30,
            weekdaysMask: 0,
            oneTimeDate: date,
            bedtimeReminderLeadMinutes: nil,
            wakeReminderLeadMinutes: 15,
            finalWakeAlarmEnabled: true
        )

        let plans = WakeAlarmPlanner.plans(for: schedule)

        XCTAssertTrue(schedule.isValid)
        XCTAssertEqual(plans.count, 2)
        XCTAssertEqual(plans[0].role, .gentleAudio)
        XCTAssertEqual(plans[0].date, date)
        XCTAssertEqual(plans[0].minute, 15)
        XCTAssertEqual(plans[1].role, .finalWake)
        XCTAssertEqual(plans[1].date, date)
        XCTAssertEqual(plans[1].minute, 30)
    }

    func testOneTimeGentlePlanWrapsToPreviousDate() {
        let date = AlarmLocalDate(year: 2026, month: 8, day: 20)
        let schedule = AlarmSchedule(
            name: "Early flight",
            kind: .wakeOnlyOneTime,
            bedtimeHour: nil,
            bedtimeMinute: nil,
            wakeHour: 0,
            wakeMinute: 10,
            weekdaysMask: 0,
            oneTimeDate: date,
            bedtimeReminderLeadMinutes: nil,
            wakeReminderLeadMinutes: 15,
            finalWakeAlarmEnabled: true
        )

        let gentle = WakeAlarmPlanner.plans(for: schedule).first { $0.role == .gentleAudio }

        XCTAssertEqual(gentle?.date, date.addingDays(-1, calendar: calendar))
        XCTAssertEqual(gentle?.hour, 23)
        XCTAssertEqual(gentle?.minute, 55)
    }

    func testExactRecurringCollisionIsRejectedButDifferentMinuteIsAllowed() throws {
        let first = recurringWake(name: "Work", hour: 6, minute: 30)
        let second = recurringWake(name: "Backup", hour: 6, minute: 30)

        XCTAssertThrowsError(
            try AlarmScheduleCollisionValidator.validate(
                [first, second],
                from: sunday,
                calendar: calendar
            )
        ) { error in
            guard case let AlarmScheduleValidationError.collision(collision) = error else {
                return XCTFail("Expected an exact generated occurrence collision")
            }
            XCTAssertEqual(collision.first.minuteOfDay, 390)
            XCTAssertEqual(collision.second.minuteOfDay, 390)
        }

        let differentMinute = recurringWake(name: "Backup", hour: 6, minute: 31)
        XCTAssertNoThrow(
            try AlarmScheduleCollisionValidator.validate(
                [first, differentMinute],
                from: sunday,
                calendar: calendar
            )
        )
    }

    func testDisabledSchedulesAreIgnoredForCollisionValidation() {
        let first = recurringWake(name: "Enabled", hour: 6, minute: 30)
        var disabled = recurringWake(name: "Disabled", hour: 6, minute: 30)
        disabled.isEnabled = false

        XCTAssertNoThrow(
            try AlarmScheduleCollisionValidator.validate(
                [first, disabled],
                from: sunday,
                calendar: calendar
            )
        )
        XCTAssertEqual(
            AlarmScheduleCollisionValidator.project(
                schedule: disabled,
                from: sunday,
                calendar: calendar
            ),
            []
        )
    }

    func testOneTimeAndRecurringCollisionUsesConcreteDate() {
        let recurring = recurringWake(name: "Every Thursday", hour: 6, minute: 30)
        let oneTime = AlarmSchedule(
            name: "One time",
            kind: .wakeOnlyOneTime,
            bedtimeHour: nil,
            bedtimeMinute: nil,
            wakeHour: 6,
            wakeMinute: 30,
            weekdaysMask: 0,
            oneTimeDate: AlarmLocalDate(year: 2026, month: 8, day: 20),
            bedtimeReminderLeadMinutes: nil,
            wakeReminderLeadMinutes: nil,
            finalWakeAlarmEnabled: true
        )

        XCTAssertThrowsError(
            try AlarmScheduleCollisionValidator.validate(
                [recurring, oneTime],
                from: sunday,
                calendar: calendar
            )
        )
    }

    func testScheduleLimitAndAudioAvailabilityAreExplicit() {
        XCTAssertEqual(AlarmSchedule.maximumCount, 8)
        var schedules = (0 ..< AlarmSchedule.maximumCount).map {
            recurringWake(name: "Alarm \($0)", hour: 1, minute: $0)
        }
        XCTAssertNoThrow(
            try AlarmScheduleCollisionValidator.validate(
                schedules,
                from: sunday,
                calendar: calendar
            )
        )

        schedules.append(recurringWake(name: "Ninth", hour: 12, minute: 0))
        XCTAssertThrowsError(
            try AlarmScheduleCollisionValidator.validate(
                schedules,
                from: sunday,
                calendar: calendar
            )
        ) { error in
            XCTAssertEqual(
                error as? AlarmScheduleValidationError,
                .maximumSchedulesExceeded(limit: AlarmSchedule.maximumCount)
            )
        }

        let selection = AlarmAudioSelection(
            reference: .personal(clipID: UUID()),
            availability: .unavailableOnThisDevice
        )
        XCTAssertEqual(selection.availability.accessibilityDescription, "Audio unavailable on this device")
    }

    func testReminderIdentifiersAreScheduleSpecific() throws {
        var first = try AlarmSchedule(
            id: XCTUnwrap(UUID(uuidString: "10000000-0000-4000-8000-000000000011")),
            name: "First"
        )
        var second = first
        second = try AlarmSchedule(
            id: XCTUnwrap(UUID(uuidString: "10000000-0000-4000-8000-000000000012")),
            name: "Second"
        )
        first.weekdaysMask = 0b0000_0001
        second.weekdaysMask = 0b0000_0001

        let firstID = SleepReminderPlanner.plans(for: first).single()?.identifier
        let secondID = SleepReminderPlanner.plans(for: second).single()?.identifier

        XCTAssertNotEqual(firstID, secondID)
        XCTAssertTrue(firstID.map { SleepReminderPlanner.owns(identifier: $0, scheduleID: first.id) } == true)
        XCTAssertFalse(firstID.map { SleepReminderPlanner.owns(identifier: $0, scheduleID: second.id) } == true)
    }

    func testDefaultSnoozeMinutesInitializesToTen() {
        let schedule = AlarmSchedule(name: "Default Snooze")
        XCTAssertEqual(schedule.snoozeMinutes, 10)
        XCTAssertTrue(schedule.isValid)
    }

    func testValidSnoozeOptionsPassValidation() {
        for option in AlarmSchedule.validSnoozeOptions {
            var schedule = AlarmSchedule(name: "Valid Snooze")
            schedule.snoozeMinutes = option
            XCTAssertTrue(schedule.isValid, "Expected snoozeMinutes: \(option) to be valid")
        }

        var nilSnoozeSchedule = AlarmSchedule(name: "Nil Snooze")
        nilSnoozeSchedule.snoozeMinutes = nil
        XCTAssertTrue(nilSnoozeSchedule.isValid, "Expected nil snoozeMinutes to be valid")
    }

    func testInvalidSnoozeOptionsFailValidation() {
        let invalidOptions = [-1, 0, 9, 20, 99]
        for option in invalidOptions {
            var schedule = AlarmSchedule(name: "Invalid Snooze")
            schedule.snoozeMinutes = option
            XCTAssertFalse(schedule.isValid, "Expected snoozeMinutes: \(option) to be invalid")
        }
    }

    func testScheduleUIModelBidirectionalConversionPreservesSnoozeMinutes() {
        let domainSchedule = AlarmSchedule(
            id: UUID(),
            name: "Test Schedule",
            kind: .sleep,
            bedtimeHour: 22,
            bedtimeMinute: 0,
            wakeHour: 6,
            wakeMinute: 30,
            weekdaysMask: 0b0111_1111,
            snoozeMinutes: 15
        )

        let uiModel = ScheduleUIModel(domainSchedule)
        XCTAssertEqual(uiModel.snoozeMinutes, 15)

        let convertedBack = uiModel.domainValue(
            profileID: UUID(),
            existing: domainSchedule,
            sortOrder: 0
        )
        XCTAssertEqual(convertedBack.snoozeMinutes, 15)

        var nilSnooze = domainSchedule
        nilSnooze.snoozeMinutes = nil
        let uiModelDefault = ScheduleUIModel(nilSnooze)
        XCTAssertEqual(uiModelDefault.snoozeMinutes, 10)
    }

    @MainActor
    func testMultipleNewSleepDraftsPersistDistinctSQLiteRowsAndSurviveEditDeleteAndLimit() async throws {
        // 1. Each new draft must issue a fresh UUID
        let firstDraft = ScheduleUIModel.newSleep
        let secondDraft = ScheduleUIModel.newSleep
        XCTAssertNotEqual(firstDraft.id, secondDraft.id, "Each new sleep draft must receive a fresh UUID")

        let namespace = "b2-2-\(UUID().uuidString)"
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

        // 2. Add Alpha, Beta, Gamma in one uninterrupted process
        var alpha = ScheduleUIModel.newSleep
        alpha.name = "Alpha"
        alpha.bedtimeHour = 21
        alpha.bedtimeMinute = 30
        alpha.wakeHour = 5
        alpha.wakeMinute = 30
        alpha.isEnabled = true
        XCTAssertTrue(model.saveScheduleUI(alpha))

        var beta = ScheduleUIModel.newSleep
        beta.name = "Beta"
        beta.bedtimeHour = 22
        beta.bedtimeMinute = 30
        beta.wakeHour = 6
        beta.wakeMinute = 30
        beta.isEnabled = true
        XCTAssertTrue(model.saveScheduleUI(beta))

        var gamma = ScheduleUIModel.newSleep
        gamma.name = "Gamma"
        gamma.bedtimeHour = 23
        gamma.bedtimeMinute = 30
        gamma.wakeHour = 7
        gamma.wakeMinute = 30
        gamma.isEnabled = true
        XCTAssertTrue(model.saveScheduleUI(gamma))

        let db = try LocalDatabase(path: location.databaseURL().path)
        try await waitUntil {
            await (try? db.alarmSchedules(profileID: profileID).count) == 3
        }

        let rowsBeforeEdit = try await db.alarmSchedules(profileID: profileID)
        XCTAssertEqual(Set(rowsBeforeEdit.map(\.id)).count, 3)
        XCTAssertEqual(Set(rowsBeforeEdit.map(\.name)), ["Alpha", "Beta", "Gamma"])

        // Verify schedule-specific reconciliation IDs are distinct per schedule
        let alphaRow = try XCTUnwrap(rowsBeforeEdit.first { $0.name == "Alpha" })
        let betaRow = try XCTUnwrap(rowsBeforeEdit.first { $0.name == "Beta" })
        let gammaRow = try XCTUnwrap(rowsBeforeEdit.first { $0.name == "Gamma" })
        let alphaWakeScheduleIDs = Set(WakeAlarmPlanner.plans(for: alphaRow).compactMap(\.scheduleID))
        let betaWakeScheduleIDs = Set(WakeAlarmPlanner.plans(for: betaRow).compactMap(\.scheduleID))
        let gammaWakeScheduleIDs = Set(WakeAlarmPlanner.plans(for: gammaRow).compactMap(\.scheduleID))
        XCTAssertEqual(alphaWakeScheduleIDs, [alphaRow.id])
        XCTAssertEqual(betaWakeScheduleIDs, [betaRow.id])
        XCTAssertEqual(gammaWakeScheduleIDs, [gammaRow.id])
        let alphaReminderIDs = Set(SleepReminderPlanner.plans(for: alphaRow).map(\.identifier))
        let betaReminderIDs = Set(SleepReminderPlanner.plans(for: betaRow).map(\.identifier))
        XCTAssertFalse(alphaReminderIDs.isEmpty)
        XCTAssertTrue(alphaReminderIDs.isDisjoint(with: betaReminderIDs))

        // 3. Edit only Beta; Alpha and Gamma remain intact with original IDs
        let betaDomain = try XCTUnwrap(model.alarmSchedules.first { $0.name == "Beta" })
        var editedBeta = ScheduleUIModel(betaDomain)
        editedBeta.wakeHour = 6
        editedBeta.wakeMinute = 45
        XCTAssertTrue(model.saveScheduleUI(editedBeta))

        try await waitUntil {
            await (try? db.alarmSchedules(profileID: profileID).first { $0.id == editedBeta.id }?.wakeMinute) == 45
        }
        let rowsAfterEdit = try await db.alarmSchedules(profileID: profileID)
        XCTAssertEqual(rowsAfterEdit.count, 3)
        XCTAssertEqual(rowsAfterEdit.first { $0.name == "Alpha" }?.id, alpha.id)
        XCTAssertEqual(rowsAfterEdit.first { $0.name == "Gamma" }?.id, gamma.id)

        // 4. Collision rejection preserves all 3 rows
        var colliding = ScheduleUIModel.newSleep
        colliding.name = "Colliding"
        colliding.bedtimeHour = 21
        colliding.bedtimeMinute = 30
        colliding.wakeHour = 5
        colliding.wakeMinute = 30
        colliding.isEnabled = true
        XCTAssertFalse(model.saveScheduleUI(colliding))
        XCTAssertEqual(model.alarmSchedules.count, 3)

        // 5. Disabled draft at same time is allowed
        var disabledDraft = ScheduleUIModel.newSleep
        disabledDraft.name = "Disabled Same Time"
        disabledDraft.bedtimeHour = 21
        disabledDraft.bedtimeMinute = 30
        disabledDraft.wakeHour = 5
        disabledDraft.wakeMinute = 30
        disabledDraft.isEnabled = false
        let disabledID = disabledDraft.id
        guard model.saveScheduleUI(disabledDraft) else {
            return XCTFail("Disabled schedule save was rejected: \(model.scheduleEditorSaveState)")
        }

        // An accepted editor save is pending until the independent SQLite reader sees it.
        let expectedIDs = Set([alpha.id, beta.id, gamma.id, disabledID])
        try await waitUntil {
            if case let .failedLocally(id, message) = model.scheduleEditorSaveState, id == disabledID {
                throw NSError(domain: "DisabledScheduleSave", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
            }
            let rows = try await db.alarmSchedules(profileID: profileID)
            return rows.count == 4 && rows.contains { $0.id == disabledID && !$0.isEnabled }
        }
        let committed = try await db.alarmSchedules(profileID: profileID)
        let disabled = try XCTUnwrap(committed.first { $0.id == disabledID })
        guard committed.count == 4, Set(committed.map(\.id)) == expectedIDs,
              disabled.name == disabledDraft.name, !disabled.isEnabled,
              disabled.wakeHour == alphaRow.wakeHour, disabled.wakeMinute == alphaRow.wakeMinute
        else {
            return XCTFail("Committed schedules did not preserve the disabled draft and the three original IDs")
        }

        // 6. Relaunch preserves all 4 schedules
        let relaunched = makeTestAppModel(authService: auth, store: makeTestPhase1Store(namespace: namespace))
        relaunched.activate()
        try await waitUntil { relaunched.profileID == profileID && relaunched.alarmSchedules.count == 4 }
        let restored = try XCTUnwrap(relaunched.alarmSchedules.first { $0.id == disabledID })
        guard Set(relaunched.alarmSchedules.map(\.id)) == expectedIDs,
              !restored.isEnabled, restored.name == disabled.name
        else {
            return XCTFail("Relaunch did not restore the four committed IDs and disabled schedule")
        }
        let names = Set(relaunched.alarmSchedules.map(\.name))
        guard names == ["Alpha", "Beta", "Gamma", "Disabled Same Time"] else {
            return XCTFail("Unexpected schedule names after relaunch: \(names)")
        }

        // 7. Delete Beta, fill up to 8-item cap, verify 9th is rejected, delete one and re-add
        relaunched.deleteScheduleUI(editedBeta)
        try await waitUntil { relaunched.alarmSchedules.count == 3 }

        for index in 4 ... 8 {
            var extra = ScheduleUIModel.newSleep
            extra.name = "Extra \(index)"
            extra.kind = .wakeOnly
            extra.repeatWeekdaysMask = 0
            extra.bedtimeReminderLeadMinutes = nil
            extra.gentleWakeLeadMinutes = nil
            extra.oneTimeDate = Calendar.current.startOfDay(for: Date())
            extra.wakeHour = 9 + (index - 4)
            extra.wakeMinute = 0
            extra.isEnabled = false
            XCTAssertTrue(relaunched.saveScheduleUI(extra))
        }
        XCTAssertEqual(relaunched.alarmSchedules.count, AlarmSchedule.maximumCount)

        var ninth = ScheduleUIModel.newSleep
        ninth.name = "Ninth"
        ninth.isEnabled = false
        XCTAssertFalse(relaunched.saveScheduleUI(ninth))
        XCTAssertEqual(relaunched.alarmSchedules.count, AlarmSchedule.maximumCount)

        let toRemoveDomain = try XCTUnwrap(relaunched.alarmSchedules.last)
        let toRemove = ScheduleUIModel(toRemoveDomain)
        relaunched.deleteScheduleUI(toRemove)
        try await waitUntil { relaunched.alarmSchedules.count == AlarmSchedule.maximumCount - 1 }
        XCTAssertTrue(relaunched.saveScheduleUI(ninth))
        XCTAssertEqual(relaunched.alarmSchedules.count, AlarmSchedule.maximumCount)
    }

    @MainActor
    private func waitUntil(
        timeoutNanoseconds: UInt64 = 2_000_000_000,
        line: UInt = #line,
        condition: @escaping @MainActor () async throws -> Bool
    ) async throws {
        let start = DispatchTime.now().uptimeNanoseconds
        while try await !condition() {
            if DispatchTime.now().uptimeNanoseconds - start > timeoutNanoseconds {
                throw NSError(
                    domain: "AlarmScheduleTests",
                    code: Int(line),
                    userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for condition at line \(line)"]
                )
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func recurringWake(name: String, hour: Int, minute: Int) -> AlarmSchedule {
        AlarmSchedule(
            name: name,
            kind: .wakeOnlyRecurring,
            bedtimeHour: nil,
            bedtimeMinute: nil,
            wakeHour: hour,
            wakeMinute: minute,
            weekdaysMask: 0b0001_0000,
            bedtimeReminderLeadMinutes: nil,
            wakeReminderLeadMinutes: nil,
            finalWakeAlarmEnabled: true
        )
    }
}

private extension Collection {
    func single() -> Element? {
        count == 1 ? first : nil
    }
}
