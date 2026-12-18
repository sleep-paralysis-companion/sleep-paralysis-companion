import Foundation
@testable import SleepParalysisCompanion
import XCTest

final class BedtimeReminderForegroundRefreshTests: XCTestCase {
    @MainActor
    func testForegroundRefreshDoesNotRecreateRemindersAfterSignOut() async {
        let owned = "sleepcompanion.sleep.reminder.old.1"
        let unrelated = "other.application.notification"
        let gateReached = expectation(description: "second authorization read")
        let scheduler = ControllableReminderScheduler(
            authorization: .authorized, pending: [owned, unrelated], gateSecondRead: gateReached
        )
        let profileID = UUID()
        let base = Phase1BFixture.settings()
        let settings = AppSettings(
            profileID: profileID,
            preferredGroundingAssetID: base.preferredGroundingAssetID,
            preferredModality: base.preferredModality,
            hapticsEnabled: base.hapticsEnabled,
            lastSelectedHistoryPeriod: base.lastSelectedHistoryPeriod,
            diagnosticsEnabled: base.diagnosticsEnabled,
            bedtimeRemindersEnabled: true,
            updatedAt: base.updatedAt,
            revision: base.revision
        )
        let model = makeTestAppModel(
            authService: ScriptedOAuthSessionService(),
            reminders: SleepReminderService(scheduler: scheduler)
        )
        model.setSessionForTesting(profileID: profileID, userID: UUID(), settings: settings)
        model.setLaunchDestinationForTesting(.home)
        let schedule = AlarmSchedule(profileID: profileID, weekdaysMask: 0b0000_0010)
        model.setAlarmSchedulesForTesting([schedule])
        model.handleScenePhase(.active)
        guard let refresh = model.reminderAuthorizationRefreshTask else {
            await scheduler.releaseRead()
            XCTFail("refresh task missing")
            return
        }
        guard await XCTWaiter.fulfillment(of: [gateReached], timeout: 5) == .completed else {
            await scheduler.releaseRead()
            XCTFail("second authorization read did not reach gate")
            return
        }
        model.signOut()
        let signedOut = expectation(description: "sign-out completed")
        let observer = Task { @MainActor in
            while !Task.isCancelled {
                if model.launchDestination == .authentication, model.profileID == nil, model.userID == nil {
                    signedOut.fulfill()
                    return
                }
                await Task.yield()
            }
        }
        let result = await XCTWaiter.fulfillment(of: [signedOut], timeout: 5)
        observer.cancel()
        guard result == .completed else {
            await scheduler.releaseRead()
            XCTFail("sign-out did not finish")
            return
        }
        let afterSignOut = await scheduler.pendingIdentifiers()
        XCTAssertEqual(afterSignOut, [unrelated])
        await scheduler.releaseRead()
        let finished = expectation(description: "original refresh completed")
        let waiter = Task { await refresh.value; finished.fulfill() }
        guard await XCTWaiter.fulfillment(of: [finished], timeout: 5) == .completed else {
            waiter.cancel()
            XCTFail("refresh did not finish")
            return
        }
        let added = await scheduler.addedPlans
        let pending = await scheduler.pendingIdentifiers()
        print("B51O after sign-out: \(afterSignOut); after refresh: \(pending); added: \(added.map(\.identifier))")
        XCTAssertTrue(added.isEmpty)
        XCTAssertEqual(pending, [unrelated])
    }

    @MainActor
    func testActiveSceneRefreshesAuthorizationWithoutPromptOrPreferenceMutation() async throws {
        for authorization in [ReminderAuthorizationState.authorized, .provisional] {
            let scheduler = ControllableReminderScheduler(authorization: .denied)
            let profileID = UUID()
            var settings = Phase1BFixture.settings()
            settings = AppSettings(
                profileID: profileID,
                preferredGroundingAssetID: settings.preferredGroundingAssetID,
                preferredModality: settings.preferredModality,
                hapticsEnabled: settings.hapticsEnabled,
                lastSelectedHistoryPeriod: settings.lastSelectedHistoryPeriod,
                diagnosticsEnabled: settings.diagnosticsEnabled,
                bedtimeRemindersEnabled: false,
                updatedAt: settings.updatedAt,
                revision: settings.revision
            )
            let model = makeTestAppModel(reminders: SleepReminderService(scheduler: scheduler))
            model.setSessionForTesting(profileID: profileID, userID: UUID(), settings: settings)
            model.setAlarmSchedulesForTesting([
                AlarmSchedule(profileID: profileID, weekdaysMask: 0b0000_0010),
            ])
            model.reminderAuthorization = .denied

            await scheduler.setAuthorization(authorization)
            model.handleScenePhase(.active)

            for _ in 0 ..< 100 where model.reminderAuthorization != authorization {
                try await Task.sleep(for: .milliseconds(10))
            }

            XCTAssertEqual(model.reminderAuthorization, authorization)
            XCTAssertFalse(try XCTUnwrap(model.settings).bedtimeRemindersEnabled)
            let requestCount = await scheduler.authorizationRequestCount
            let added = await scheduler.addedPlans
            XCTAssertEqual(requestCount, 0)
            XCTAssertTrue(added.isEmpty)
        }
    }

    @MainActor
    func testForegroundRefreshClearsOnlyObsoleteDenialFeedback() async throws {
        let denial = AppModel.bedtimeReminderDeniedFeedback
        let unrelated = "Another action needs attention."
        struct FeedbackCase {
            let authorization: ReminderAuthorizationState
            let initial: String
            let expected: String?
        }
        let cases: [FeedbackCase] = [
            FeedbackCase(authorization: .authorized, initial: denial, expected: nil),
            FeedbackCase(authorization: .provisional, initial: denial, expected: nil),
            FeedbackCase(authorization: .denied, initial: denial, expected: denial),
            FeedbackCase(authorization: .authorized, initial: unrelated, expected: unrelated),
        ]
        for testCase in cases {
            let authorization = testCase.authorization
            let scheduler = ControllableReminderScheduler(authorization: authorization)
            let profileID = UUID()
            let base = Phase1BFixture.settings()
            let settings = AppSettings(
                profileID: profileID,
                preferredGroundingAssetID: base.preferredGroundingAssetID,
                preferredModality: base.preferredModality,
                hapticsEnabled: base.hapticsEnabled,
                lastSelectedHistoryPeriod: base.lastSelectedHistoryPeriod,
                diagnosticsEnabled: base.diagnosticsEnabled,
                bedtimeRemindersEnabled: false,
                updatedAt: base.updatedAt,
                revision: base.revision
            )
            let model = makeTestAppModel(reminders: SleepReminderService(scheduler: scheduler))
            model.setSessionForTesting(profileID: profileID, userID: UUID(), settings: settings)
            model.setAlarmSchedulesForTesting([AlarmSchedule(profileID: profileID, weekdaysMask: 0b0000_0010)])
            model.reminderAuthorization = .denied
            model.feedbackMessage = testCase.initial

            model.handleScenePhase(.active)
            let refresh = try XCTUnwrap(model.reminderAuthorizationRefreshTask)
            await refresh.value

            XCTAssertEqual(model.reminderAuthorization, authorization)
            XCTAssertEqual(model.feedbackMessage, testCase.expected)
            XCTAssertFalse(try XCTUnwrap(model.settings).bedtimeRemindersEnabled)
            let added = await scheduler.addedPlans
            let requests = await scheduler.authorizationRequestCount
            XCTAssertTrue(added.isEmpty)
            XCTAssertEqual(requests, 0)
        }
    }

    @MainActor
    func testAuthorizedForegroundRefreshReconcilesOnlyCurrentBedtimeReminders() async throws {
        let oldBedtimeID = "sleepcompanion.sleep.reminder.old.1"
        let snoozeBackupID = AppModel.snoozeBackupNotificationIdentifier
        let alarmKitSentinelID = "alarmkit.wake.schedule.current"
        let scheduler = ControllableReminderScheduler(
            authorization: .denied,
            pending: [oldBedtimeID, snoozeBackupID, alarmKitSentinelID]
        )
        let profileID = UUID()
        var settings = Phase1BFixture.settings()
        settings = AppSettings(
            profileID: profileID,
            preferredGroundingAssetID: settings.preferredGroundingAssetID,
            preferredModality: settings.preferredModality,
            hapticsEnabled: settings.hapticsEnabled,
            lastSelectedHistoryPeriod: settings.lastSelectedHistoryPeriod,
            diagnosticsEnabled: settings.diagnosticsEnabled,
            bedtimeRemindersEnabled: true,
            updatedAt: settings.updatedAt,
            revision: settings.revision
        )
        let model = makeTestAppModel(reminders: SleepReminderService(scheduler: scheduler))
        model.setSessionForTesting(profileID: profileID, userID: UUID(), settings: settings)
        let currentSleepSchedule = AlarmSchedule(
            profileID: profileID,
            name: "Current bedtime",
            weekdaysMask: 0b0000_0010
        )
        let disabledSchedule = AlarmSchedule(
            profileID: profileID,
            name: "Disabled bedtime",
            weekdaysMask: 0b0000_0100,
            isEnabled: false
        )
        let otherProfileSchedule = AlarmSchedule(
            profileID: UUID(),
            name: "Other profile bedtime",
            weekdaysMask: 0b0000_1000
        )
        model.setAlarmSchedulesForTesting([currentSleepSchedule, disabledSchedule, otherProfileSchedule])
        let wakeAlarmOutcomeBefore = model.wakeAlarmOutcome

        await scheduler.setAuthorization(.authorized)
        model.handleScenePhase(.active)

        for _ in 0 ..< 100 {
            let currentPlans = await scheduler.addedPlans
            if !currentPlans.isEmpty {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }

        let expectedPlans = SleepReminderPlanner.plans(for: currentSleepSchedule)
        let added = await scheduler.addedPlans
        let removed = await scheduler.removedIdentifiers
        let pending = await scheduler.pendingIdentifiers()
        let requestCount = await scheduler.authorizationRequestCount
        XCTAssertEqual(model.reminderAuthorization, .authorized)
        XCTAssertEqual(added, expectedPlans)
        XCTAssertEqual(removed, [oldBedtimeID])
        XCTAssertTrue(pending.contains(snoozeBackupID))
        XCTAssertTrue(pending.contains(alarmKitSentinelID))
        XCTAssertEqual(requestCount, 0)
        XCTAssertEqual(model.wakeAlarmOutcome, wakeAlarmOutcomeBefore)
        XCTAssertTrue(try XCTUnwrap(model.settings).bedtimeRemindersEnabled)
    }

    @MainActor
    func testNotDeterminedOrUnavailableForegroundStateDoesNotPromptOrReconcile() async throws {
        for authorization in [ReminderAuthorizationState.notDetermined, .unavailable] {
            let scheduler = ControllableReminderScheduler(authorization: authorization)
            let profileID = UUID()
            var settings = Phase1BFixture.settings()
            settings = AppSettings(
                profileID: profileID,
                preferredGroundingAssetID: settings.preferredGroundingAssetID,
                preferredModality: settings.preferredModality,
                hapticsEnabled: settings.hapticsEnabled,
                lastSelectedHistoryPeriod: settings.lastSelectedHistoryPeriod,
                diagnosticsEnabled: settings.diagnosticsEnabled,
                bedtimeRemindersEnabled: true,
                updatedAt: settings.updatedAt,
                revision: settings.revision
            )
            let model = makeTestAppModel(reminders: SleepReminderService(scheduler: scheduler))
            model.setSessionForTesting(profileID: profileID, userID: UUID(), settings: settings)
            model.reminderAuthorization = .denied
            model.setAlarmSchedulesForTesting([
                AlarmSchedule(profileID: profileID, weekdaysMask: 0b0000_0010),
            ])

            model.handleScenePhase(.active)
            for _ in 0 ..< 100 where model.reminderAuthorization != authorization {
                try await Task.sleep(for: .milliseconds(10))
            }
            try await Task.sleep(for: .milliseconds(20))

            XCTAssertEqual(model.reminderAuthorization, authorization)
            let requestCount = await scheduler.authorizationRequestCount
            let added = await scheduler.addedPlans
            XCTAssertEqual(requestCount, 0)
            XCTAssertTrue(added.isEmpty)
        }
    }
}

private actor ControllableReminderScheduler: ReminderNotificationScheduling {
    private var authorization: ReminderAuthorizationState
    private var pending: Set<String>
    private(set) var authorizationRequestCount = 0
    private(set) var removedIdentifiers: [String] = []
    private(set) var addedPlans: [SleepReminderPlan] = []
    private var readCount = 0
    private let gateSecondRead: XCTestExpectation?
    private var readContinuation: CheckedContinuation<Void, Never>?
    private var released = false

    init(authorization: ReminderAuthorizationState, pending: [String] = [], gateSecondRead: XCTestExpectation? = nil) {
        self.authorization = authorization
        self.pending = Set(pending)
        self.gateSecondRead = gateSecondRead
    }

    func setAuthorization(_ value: ReminderAuthorizationState) {
        authorization = value
    }

    func authorizationState() async -> ReminderAuthorizationState {
        readCount += 1
        if readCount == 2, let gateSecondRead {
            gateSecondRead.fulfill()
            if !released {
                await withCheckedContinuation { readContinuation = $0 }
            }
        }
        return authorization
    }

    func releaseRead() {
        released = true
        readContinuation?.resume()
        readContinuation = nil
    }

    func requestAuthorization() async throws -> Bool {
        authorizationRequestCount += 1
        return authorization == .authorized || authorization == .provisional
    }

    func pendingIdentifiers() async -> [String] {
        Array(pending).sorted()
    }

    func remove(identifiers: [String]) async {
        removedIdentifiers.append(contentsOf: identifiers)
        pending.subtract(identifiers)
    }

    func add(_ plan: SleepReminderPlan) async throws {
        addedPlans.append(plan)
        pending.insert(plan.identifier)
    }
}
