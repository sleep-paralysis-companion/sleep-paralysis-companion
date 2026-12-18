import AlarmKit
import Foundation
@testable import SleepParalysisCompanion
import XCTest

final class BedtimeReminderToggleOnTests: XCTestCase {
    @MainActor
    func testEnablingBedtimeRemindersSchedulesOnlyActiveProfile() async throws {
        let sentinelIDs = [AppModel.snoozeBackupNotificationIdentifier, "unrelated.notification"]
        let reminderScheduler = OnPathReminderScheduler(authorization: .authorized, pending: sentinelIDs)
        let wakeScheduler = OnPathWakeAlarmScheduler()
        let fixture = try await makeModel(
            reminderScheduler: reminderScheduler,
            wakeScheduler: wakeScheduler
        )
        let model = fixture.model
        let database = fixture.database
        let profileID = fixture.profileID
        let activeSchedule = AlarmSchedule(
            id: UUID(),
            profileID: profileID,
            name: "Active profile bedtime",
            bedtimeHour: 22,
            bedtimeMinute: 30,
            wakeHour: 6,
            wakeMinute: 45,
            weekdaysMask: 1 << 1,
            bedtimeReminderLeadMinutes: 15,
            isEnabled: true
        )
        let foreignSchedule = AlarmSchedule(
            id: UUID(),
            profileID: UUID(),
            name: "Foreign profile bedtime",
            bedtimeHour: 23,
            bedtimeMinute: 5,
            wakeHour: 7,
            wakeMinute: 15,
            weekdaysMask: 1 << 5,
            bedtimeReminderLeadMinutes: 30,
            isEnabled: true
        )
        let schedules = [activeSchedule, foreignSchedule]
        try AlarmScheduleValidator.validate(schedules)
        let activePlans = SleepReminderPlanner.plans(for: activeSchedule)
        let foreignPlans = SleepReminderPlanner.plans(for: foreignSchedule)
        let activeIDs = Set(activePlans.map(\.identifier))
        let foreignIDs = Set(foreignPlans.map(\.identifier))
        XCTAssertFalse(activePlans.isEmpty)
        XCTAssertFalse(foreignPlans.isEmpty)
        XCTAssertTrue(activeIDs.isDisjoint(with: foreignIDs))
        model.setAlarmSchedulesForTesting(schedules)

        model.setBedtimeRemindersEnabled(true)
        try await waitForPreferenceOn(in: model)

        let addedPlans = await reminderScheduler.addedPlans
        let pendingIDs = await reminderScheduler.pendingIdentifiers()
        let authorizationRequestCount = await reminderScheduler.authorizationRequestCount
        let persistedSettings = try await database.settings(profileID: profileID)
        XCTAssertEqual(addedPlans, activePlans, "Only active-profile bedtime plans should be added")
        XCTAssertEqual(Set(pendingIDs), activeIDs.union(sentinelIDs))
        XCTAssertTrue(try XCTUnwrap(persistedSettings).bedtimeRemindersEnabled)
        XCTAssertTrue(try XCTUnwrap(model.settings).bedtimeRemindersEnabled)
        XCTAssertEqual(model.alarmSchedules, schedules)
        XCTAssertEqual(authorizationRequestCount, 0)
        XCTAssertEqual(wakeScheduler.invocationCount, 0)
    }

    @MainActor
    func testReminderAddFailureKeepsOnAndRecoversOnForeground() async throws {
        let expectedFeedback = "Bedtime reminders are on, but could not be scheduled. Try again later."
        for failedAttempt in [1, 2] {
            let snoozeID = AppModel.snoozeBackupNotificationIdentifier
            let unrelatedID = "unrelated.notification"
            let scheduler = OnPathReminderScheduler(
                authorization: .authorized,
                pending: [snoozeID, unrelatedID],
                failOnAttempt: failedAttempt
            )
            let wake = OnPathWakeAlarmScheduler()
            let fixture = try await makeModel(reminderScheduler: scheduler, wakeScheduler: wake)
            let model = fixture.model
            let database = fixture.database
            let profileID = fixture.profileID
            let schedule = AlarmSchedule(
                profileID: profileID,
                name: "Two weekday bedtime",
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
            let plans = SleepReminderPlanner.plans(for: schedule)
            XCTAssertEqual(plans.count, 2)

            model.setBedtimeRemindersEnabled(true)
            try await waitForFeedback(expectedFeedback, in: model)
            XCTAssertTrue(try XCTUnwrap(model.settings).bedtimeRemindersEnabled)
            let persistedBeforeRetry = try await database.settings(profileID: profileID)
            XCTAssertTrue(try XCTUnwrap(persistedBeforeRetry).bedtimeRemindersEnabled)
            XCTAssertEqual(model.alarmSchedules, [schedule])
            let initialAdds = await scheduler.successfulPlans
            XCTAssertEqual(initialAdds, Array(plans.prefix(failedAttempt - 1)))
            let pendingBeforeRetry = await scheduler.pendingIdentifiers()
            XCTAssertEqual(Set(pendingBeforeRetry), Set(initialAdds.map(\.identifier)).union([snoozeID, unrelatedID]))
            XCTAssertFalse(pendingBeforeRetry.contains(plans[failedAttempt - 1].identifier))
            XCTAssertEqual(wake.invocationCount, 0)

            let initialEvents = await scheduler.events
            if failedAttempt == 1 {
                XCTAssertEqual(initialEvents, [])
            } else {
                XCTAssertEqual(initialEvents, [.add(plans[0].identifier)])
            }

            model.handleScenePhase(.active)
            try await waitForRetry(plans, scheduler: scheduler)
            let allEventsAfterRetry = await scheduler.events
            XCTAssertEqual(Array(allEventsAfterRetry.prefix(initialEvents.count)), initialEvents)
            let retryEvents = Array(allEventsAfterRetry.dropFirst(initialEvents.count))
            if failedAttempt == 1 {
                XCTAssertEqual(retryEvents, [
                    .add(plans[0].identifier),
                    .add(plans[1].identifier),
                ])
            } else {
                XCTAssertEqual(retryEvents, [
                    .remove(plans[0].identifier),
                    .add(plans[0].identifier),
                    .add(plans[1].identifier),
                ])
            }
            let pendingAfterRetry = await scheduler.pendingIdentifiers()
            XCTAssertEqual(Set(pendingAfterRetry), Set(plans.map(\.identifier)).union([snoozeID, unrelatedID]))
            let retryAdds = await scheduler.retrySuccessfulPlans
            XCTAssertEqual(retryAdds, plans)
            XCTAssertEqual(Set(retryAdds.map(\.identifier)).count, 2)
            let authorizationRequestCount = await scheduler.authorizationRequestCount
            XCTAssertEqual(authorizationRequestCount, 0)
            XCTAssertTrue(try XCTUnwrap(model.settings).bedtimeRemindersEnabled)
            let persistedAfterRetry = try await database.settings(profileID: profileID)
            XCTAssertTrue(try XCTUnwrap(persistedAfterRetry).bedtimeRemindersEnabled)
            XCTAssertEqual(wake.invocationCount, 0)
        }
    }

    @MainActor
    func testAuthorizedAndProvisionalOnPersistsAndSchedulesOnlyEnabledSleepPlans() async throws {
        for authorization in [ReminderAuthorizationState.authorized, .provisional] {
            let snoozeBackupID = AppModel.snoozeBackupNotificationIdentifier
            let unrelatedID = "unrelated.notification"
            let reminderScheduler = OnPathReminderScheduler(
                authorization: authorization,
                pending: [snoozeBackupID, unrelatedID]
            )
            let wakeScheduler = OnPathWakeAlarmScheduler()
            let fixture = try await makeModel(
                reminderScheduler: reminderScheduler,
                wakeScheduler: wakeScheduler
            )
            let model = fixture.model
            let database = fixture.database
            let profileID = fixture.profileID

            let eligibleMondayWednesday = AlarmSchedule(
                profileID: profileID,
                name: "Weekday bedtime",
                bedtimeHour: 22,
                bedtimeMinute: 30,
                wakeHour: 6,
                wakeMinute: 45,
                weekdaysMask: (1 << 1) | (1 << 3),
                bedtimeReminderLeadMinutes: 15,
                isEnabled: true
            )
            let eligibleFriday = AlarmSchedule(
                profileID: profileID,
                name: "Friday bedtime",
                bedtimeHour: 23,
                bedtimeMinute: 5,
                wakeHour: 7,
                wakeMinute: 15,
                weekdaysMask: 1 << 5,
                bedtimeReminderLeadMinutes: 30,
                isEnabled: true
            )
            let disabledSleep = AlarmSchedule(
                profileID: profileID,
                name: "Disabled bedtime",
                weekdaysMask: 1 << 2,
                isEnabled: false
            )
            let wakeOnly = AlarmSchedule(
                profileID: profileID,
                name: "Wake only",
                kind: .wakeOnlyRecurring,
                bedtimeHour: nil,
                bedtimeMinute: nil,
                wakeHour: 8,
                wakeMinute: 0,
                weekdaysMask: 1 << 4,
                bedtimeReminderLeadMinutes: nil
            )
            let schedules = [eligibleMondayWednesday, eligibleFriday, disabledSleep, wakeOnly]
            try AlarmScheduleValidator.validate(schedules)
            model.setAlarmSchedulesForTesting(schedules)

            model.setBedtimeRemindersEnabled(true)
            try await waitForPreferenceOn(in: model)

            XCTAssertTrue(try XCTUnwrap(model.settings).bedtimeRemindersEnabled)
            let persistedSettings = try await database.settings(profileID: profileID)
            XCTAssertTrue(try XCTUnwrap(persistedSettings).bedtimeRemindersEnabled)

            let expectedPlans = SleepReminderPlanner.plans(for: eligibleMondayWednesday)
                + SleepReminderPlanner.plans(for: eligibleFriday)
            let addedPlans = await reminderScheduler.addedPlans
            XCTAssertEqual(addedPlans, expectedPlans, "Authorization: \(authorization)")
            XCTAssertTrue(SleepReminderPlanner.plans(for: disabledSleep).isEmpty)
            XCTAssertTrue(SleepReminderPlanner.plans(for: wakeOnly).isEmpty)
            XCTAssertEqual(model.alarmSchedules, schedules)

            let removedIDs = await reminderScheduler.removedIdentifiers
            XCTAssertTrue(removedIDs.allSatisfy(SleepReminderPlanner.owns(identifier:)))
            let pendingIDs = await reminderScheduler.pendingIdentifiers()
            XCTAssertTrue(pendingIDs.contains(snoozeBackupID))
            XCTAssertTrue(pendingIDs.contains(unrelatedID))
            XCTAssertEqual(wakeScheduler.invocationCount, 0)
        }
    }

    @MainActor
    private func makeModel(
        reminderScheduler: OnPathReminderScheduler,
        wakeScheduler: OnPathWakeAlarmScheduler
    ) async throws -> BedtimeReminderFixture {
        let location = LocalStoreLocation(namespace: "b51c-\(UUID().uuidString)")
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
            bedtimeRemindersEnabled: false,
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
            store: store,
            reminders: SleepReminderService(scheduler: reminderScheduler),
            wakeAlarms: WakeAlarmService(scheduler: wakeScheduler)
        )
        model.setSessionForTesting(profileID: profileID, userID: UUID(), settings: settings)
        return BedtimeReminderFixture(model: model, database: database, profileID: profileID)
    }

    @MainActor
    private func waitForPreferenceOn(in model: AppModel) async throws {
        for _ in 0 ..< 200 {
            if model.settings?.bedtimeRemindersEnabled == true,
               model.feedbackMessage == "Bedtime reminders are on."
            {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for bedtime reminder preference update")
    }

    @MainActor
    private func waitForFeedback(_ text: String, in model: AppModel) async throws {
        for _ in 0 ..< 200 {
            if model.feedbackMessage == text {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for reminder failure feedback")
    }

    @MainActor
    private func waitForRetry(_ plans: [SleepReminderPlan], scheduler: OnPathReminderScheduler) async throws {
        for _ in 0 ..< 200 {
            if await scheduler.retrySuccessfulPlans.count == plans.count {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for foreground reminder retry")
    }
}

private actor OnPathReminderScheduler: ReminderNotificationScheduling {
    private let authorization: ReminderAuthorizationState
    private var pending: Set<String>
    private(set) var removedIdentifiers: [String] = []
    private(set) var addedPlans: [SleepReminderPlan] = []
    private(set) var successfulPlans: [SleepReminderPlan] = []
    private(set) var retrySuccessfulPlans: [SleepReminderPlan] = []
    private(set) var authorizationRequestCount = 0
    private(set) var events: [ReminderSchedulerEvent] = []
    private var attempts = 0
    private let failOnAttempt: Int?

    init(authorization: ReminderAuthorizationState, pending: [String], failOnAttempt: Int? = nil) {
        self.authorization = authorization
        self.pending = Set(pending)
        self.failOnAttempt = failOnAttempt
    }

    func authorizationState() async -> ReminderAuthorizationState {
        authorization
    }

    func requestAuthorization() async throws -> Bool {
        authorizationRequestCount += 1; return true
    }

    func pendingIdentifiers() async -> [String] {
        pending.sorted()
    }

    func remove(identifiers: [String]) async {
        removedIdentifiers.append(contentsOf: identifiers)
        events.append(contentsOf: identifiers.map(ReminderSchedulerEvent.remove))
        pending.subtract(identifiers)
    }

    func add(_ plan: SleepReminderPlan) async throws {
        attempts += 1
        if attempts == failOnAttempt {
            throw Phase1ActionError.persistenceFailed
        }
        addedPlans.append(plan)
        successfulPlans.append(plan)
        if attempts > (failOnAttempt ?? 0) {
            retrySuccessfulPlans.append(plan)
        }
        pending.insert(plan.identifier)
        events.append(.add(plan.identifier))
    }
}

private enum ReminderSchedulerEvent: Equatable {
    case add(String)
    case remove(String)
}

@MainActor
private final class OnPathWakeAlarmScheduler: WakeAlarmScheduling, @unchecked Sendable {
    private(set) var invocationCount = 0

    func authorizationState() -> AlarmManager.AuthorizationState {
        invocationCount += 1
        return .authorized
    }

    func requestAuthorization() async throws -> AlarmManager.AuthorizationState {
        invocationCount += 1
        return .authorized
    }

    func alarmIDs() throws -> [UUID] {
        invocationCount += 1
        return []
    }

    func schedule(
        id: UUID,
        configuration _: AlarmManager.AlarmConfiguration<WakeAlarmMetadata>
    ) async throws -> UUID {
        invocationCount += 1
        return id
    }

    func cancel(id _: UUID) throws {
        invocationCount += 1
    }
}
