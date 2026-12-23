import Foundation
@testable import SleepParalysisCompanion
import XCTest

final class BedtimeReminderPermissionRequestTests: XCTestCase {
    @MainActor
    func testNotDeterminedGrantRequestsOncePersistsOnAndReconcilesEnabledBedtimeSchedules() async throws {
        let scheduler = PermissionRequestReminderScheduler(requestResult: true)
        let fixture = try await makeModel(scheduler: scheduler)
        let model = fixture.model
        let database = fixture.database
        let profileID = fixture.profileID
        let enabledBedtime = AlarmSchedule(
            profileID: profileID,
            name: "Weeknight bedtime",
            weekdaysMask: (1 << 1) | (1 << 3),
            bedtimeReminderLeadMinutes: 15,
            isEnabled: true
        )
        let disabledBedtime = AlarmSchedule(
            profileID: profileID,
            name: "Disabled bedtime",
            weekdaysMask: 1 << 5,
            bedtimeReminderLeadMinutes: 30,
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
            weekdaysMask: 1 << 2,
            bedtimeReminderLeadMinutes: nil
        )
        let schedules = [enabledBedtime, disabledBedtime, wakeOnly]
        try AlarmScheduleValidator.validate(schedules)
        model.setAlarmSchedulesForTesting(schedules)

        model.setBedtimeRemindersEnabled(true)
        try await waitForFeedback("Bedtime reminders are on.", in: model)
        XCTAssertEqual(model.reminderAuthorization, .authorized)

        let authorizationAfterGrant = await scheduler.authorizationState()
        let grantRequestCount = await scheduler.authorizationRequestCount
        let grantPlans = await scheduler.addedPlans
        let persistedGrantSettings = try await database.settings(profileID: profileID)
        XCTAssertEqual(authorizationAfterGrant, .authorized)
        XCTAssertEqual(grantRequestCount, 1)
        XCTAssertTrue(try XCTUnwrap(model.settings).bedtimeRemindersEnabled)
        XCTAssertTrue(try XCTUnwrap(persistedGrantSettings).bedtimeRemindersEnabled)
        XCTAssertEqual(
            grantPlans,
            SleepReminderPlanner.plans(for: enabledBedtime)
        )
        XCTAssertEqual(model.feedbackMessage, "Bedtime reminders are on.")
    }

    @MainActor
    func testNotDeterminedDeclineKeepsPreferenceOffAndReportsActionableFeedback() async throws {
        let scheduler = PermissionRequestReminderScheduler(requestResult: false)
        let fixture = try await makeModel(scheduler: scheduler)
        let model = fixture.model
        let database = fixture.database
        let profileID = fixture.profileID
        let bedtime = AlarmSchedule(
            profileID: profileID,
            name: "Weeknight bedtime",
            weekdaysMask: 1 << 1,
            bedtimeReminderLeadMinutes: 15,
            isEnabled: true
        )
        model.setAlarmSchedulesForTesting([bedtime])

        model.setBedtimeRemindersEnabled(true)
        try await waitForFeedback(
            "Notification permission was declined. Bedtime reminders remain off.",
            in: model
        )
        XCTAssertEqual(model.reminderAuthorization, .denied)

        let authorizationAfterDecline = await scheduler.authorizationState()
        let declineRequestCount = await scheduler.authorizationRequestCount
        let declinePlans = await scheduler.addedPlans
        let persistedDeclineSettings = try await database.settings(profileID: profileID)
        XCTAssertEqual(authorizationAfterDecline, .denied)
        XCTAssertEqual(declineRequestCount, 1)
        XCTAssertFalse(try XCTUnwrap(model.settings).bedtimeRemindersEnabled)
        XCTAssertFalse(try XCTUnwrap(persistedDeclineSettings).bedtimeRemindersEnabled)
        XCTAssertTrue(declinePlans.isEmpty)
        XCTAssertEqual(
            model.feedbackMessage,
            "Notification permission was declined. Bedtime reminders remain off."
        )
    }

    @MainActor
    func testDeniedDoesNotRequestOrSaveOnAndDirectsPersonToIOSSettings() async throws {
        let scheduler = PermissionRequestReminderScheduler(initialState: .denied, requestResult: true)
        let fixture = try await makeModel(scheduler: scheduler)
        let model = fixture.model
        let database = fixture.database
        let profileID = fixture.profileID
        let bedtime = AlarmSchedule(
            profileID: profileID,
            name: "Weeknight bedtime",
            weekdaysMask: 1 << 1,
            bedtimeReminderLeadMinutes: 15,
            isEnabled: true
        )
        model.setAlarmSchedulesForTesting([bedtime])

        model.setBedtimeRemindersEnabled(true)
        try await waitForFeedback(
            "Bedtime reminders are off. Allow notifications in iOS Settings, then turn them on here.",
            in: model
        )
        XCTAssertEqual(model.reminderAuthorization, .denied)

        let authorizationWhenDenied = await scheduler.authorizationState()
        let deniedRequestCount = await scheduler.authorizationRequestCount
        let deniedPlans = await scheduler.addedPlans
        let persistedDeniedSettings = try await database.settings(profileID: profileID)
        XCTAssertEqual(authorizationWhenDenied, .denied)
        XCTAssertEqual(deniedRequestCount, 0)
        XCTAssertFalse(try XCTUnwrap(model.settings).bedtimeRemindersEnabled)
        XCTAssertFalse(try XCTUnwrap(persistedDeniedSettings).bedtimeRemindersEnabled)
        XCTAssertTrue(deniedPlans.isEmpty)
        XCTAssertEqual(
            model.feedbackMessage,
            "Bedtime reminders are off. Allow notifications in iOS Settings, then turn them on here."
        )
    }

    @MainActor
    private func makeModel(
        scheduler: PermissionRequestReminderScheduler
    ) async throws -> BedtimeReminderFixture {
        let location = LocalStoreLocation(namespace: "b51d-\(UUID().uuidString)")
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
            reminders: SleepReminderService(scheduler: scheduler)
        )
        model.setSessionForTesting(profileID: profileID, userID: UUID(), settings: settings)
        return BedtimeReminderFixture(model: model, database: database, profileID: profileID)
    }

    @MainActor
    private func waitForFeedback(_ expected: String, in model: AppModel) async throws {
        for _ in 0 ..< 200 {
            if model.feedbackMessage == expected {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for feedback: \(expected)")
    }
}

private actor PermissionRequestReminderScheduler: ReminderNotificationScheduling {
    private var authorization: ReminderAuthorizationState
    private let requestResult: Bool
    private(set) var authorizationRequestCount = 0
    private(set) var addedPlans: [SleepReminderPlan] = []

    init(initialState: ReminderAuthorizationState = .notDetermined, requestResult: Bool) {
        authorization = initialState
        self.requestResult = requestResult
    }

    func authorizationState() async -> ReminderAuthorizationState {
        authorization
    }

    func requestAuthorization() async throws -> Bool {
        authorizationRequestCount += 1
        authorization = requestResult ? .authorized : .denied
        return requestResult
    }

    func pendingIdentifiers() async -> [String] {
        []
    }

    func remove(identifiers _: [String]) async {}
    func add(_ plan: SleepReminderPlan) async throws {
        addedPlans.append(plan)
    }
}
