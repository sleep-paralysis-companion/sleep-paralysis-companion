import AlarmKit
import Foundation
import GRDB
@testable import SleepParalysisCompanion
import XCTest

extension BedtimeReminderToggleOffTests {
    @MainActor
    func testSignOutClearsOwnedBedtimeRemindersIncludingInFlightAdd() async throws {
        let current = "sleepcompanion.sleep.reminder.original"
        let legacy = "paralux.sleep.reminder.original"
        let unrelated = "other.application.notification"

        for scenario in ["normal", "in-flight", "removal-failure", "auth-failure"] {
            let addStarted = scenario == "in-flight" ? expectation(description: "add started") : nil
            let authStarted = expectation(description: "\(scenario) sign-out started")
            let scheduler = SignOutReminderScheduler(
                pending: [current, legacy, unrelated],
                gateAdd: scenario == "in-flight",
                keepOwned: scenario == "removal-failure",
                addStarted: addStarted
            )
            let auth = SignOutTestAuthentication(started: authStarted, fails: scenario == "auth-failure")
            let wake = OffPathWakeAlarmScheduler()
            let fixture = try await makeModel(
                reminderScheduler: scheduler,
                wakeScheduler: wake,
                bedtimeRemindersEnabled: scenario != "in-flight",
                authService: auth
            )
            let model = fixture.model
            let database = fixture.database
            let profileID = fixture.profileID
            let userID = try XCTUnwrap(model.userID)
            model.setLaunchDestinationForTesting(.home)
            var operation: Task<Void, Never>?
            let completed = scenario == "in-flight" ? expectation(description: "toggle finished") : nil
            if scenario == "in-flight" {
                let schedule = AlarmSchedule(
                    profileID: profileID,
                    name: "Bedtime",
                    bedtimeHour: 22,
                    bedtimeMinute: 0,
                    wakeHour: 6,
                    wakeMinute: 0,
                    weekdaysMask: 1 << 1,
                    bedtimeReminderLeadMinutes: 15,
                    isEnabled: true
                )
                model.setAlarmSchedulesForTesting([schedule])
                operation = Task {
                    await model.applyBedtimeReminderPreference(true, profileID: profileID, activeUserID: userID)
                    completed?.fulfill()
                }
                guard try await XCTWaiter.fulfillment(of: [XCTUnwrap(addStarted)], timeout: 5) == .completed else {
                    await scheduler.release()
                    operation?.cancel()
                    XCTFail("add did not reach gate")
                    return
                }
                do {
                    let saved = try await database.settings(profileID: profileID)
                    XCTAssertEqual(saved?.bedtimeRemindersEnabled, true)
                } catch {
                    await scheduler.release()
                    operation?.cancel()
                    throw error
                }
            }
            model.signOut()
            guard await XCTWaiter.fulfillment(of: [authStarted], timeout: 5) == .completed else {
                await scheduler.release()
                operation?.cancel()
                XCTFail("sign-out did not begin")
                return
            }
            await scheduler.release()
            if scenario == "in-flight" {
                guard try await XCTWaiter.fulfillment(of: [XCTUnwrap(completed)], timeout: 5) == .completed else {
                    operation?.cancel()
                    XCTFail("toggle did not finish")
                    return
                }
                await operation?.value
            }
            let (finished, observer) = observeSignOut(model: model, scenario: scenario)
            let result = await XCTWaiter.fulfillment(of: [finished], timeout: 5)
            observer.cancel()
            guard result == .completed else { XCTFail("\(scenario) sign-out did not finish"); continue }
            let saved = try await database.settings(profileID: profileID)
            XCTAssertEqual(saved?.bedtimeRemindersEnabled, true, scenario)
            XCTAssertEqual(wake.invocationCount, 0, scenario)
            if scenario == "auth-failure" {
                XCTAssertEqual(model.userID, userID)
                XCTAssertEqual(model.profileID, profileID)
                XCTAssertEqual(model.feedbackMessage, "The remote session may still be active. Try signing out again.")
            } else {
                XCTAssertNil(model.userID, scenario)
                XCTAssertNil(model.profileID, scenario)
                XCTAssertEqual(model.accountAccessState, .signedOut, scenario)
                let pending = await scheduler.pendingIdentifiers()
                if scenario == "removal-failure" {
                    XCTAssertTrue(pending.contains(current))
                    XCTAssertEqual(
                        model.feedbackMessage,
                        "Signed out, but some bedtime reminders could not be removed. Try again later."
                    )
                } else {
                    XCTAssertEqual(Set(pending), [unrelated], "\(scenario) pending ID mismatch")
                }
            }
            let events = await scheduler.events
            print("B5.1N \(scenario) events: \(events)")
        }
    }

    @MainActor
    private func observeSignOut(model: AppModel, scenario: String) -> (XCTestExpectation, Task<Void, Never>) {
        let finished = expectation(description: "\(scenario) sign-out finished")
        let observer = Task { @MainActor in
            while !Task.isCancelled {
                if scenario == "auth-failure" ? model.feedbackMessage != nil : model
                    .launchDestination == .authentication
                {
                    finished.fulfill()
                    return
                }
                await Task.yield()
            }
        }
        return (finished, observer)
    }
}

private actor SignOutTestAuthentication: OAuthSessionServicing {
    nonisolated let isConfigured = true
    let started: XCTestExpectation
    let fails: Bool
    init(started: XCTestExpectation, fails: Bool) {
        self.started = started; self.fails = fails
    }

    func restore() async throws -> SessionRestoreResult? {
        nil
    }

    func signIn(provider _: AuthenticationProvider) async throws
        -> AuthenticationSessionMaterial
    {
        throw AuthenticationError.cancelled
    }

    func acceptSignIn(_: AuthenticationSessionMaterial) async throws {}

    func withdrawAcceptedSignInIfCurrentMatches(_: AuthenticationSessionMaterial) async throws {}

    nonisolated var currentSDKOwnerID: UUID? {
        nil
    }

    nonisolated func recordSignInSucceeded() {}

    func signOut() async throws {
        started.fulfill(); if fails {
            throw AuthenticationError.cancelled
        }
    }

    func reauthenticateForDeletion() async throws -> ReauthenticatedSession {
        throw AuthenticationError.cancelled
    }
}

private actor SignOutReminderScheduler: ReminderNotificationScheduling {
    private var pending: Set<String>
    private let gateAdd: Bool
    private let keepOwned: Bool
    private let addStarted: XCTestExpectation?
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    private(set) var events: [String] = []
    init(pending: Set<String>, gateAdd: Bool, keepOwned: Bool, addStarted: XCTestExpectation?) {
        self.pending = pending; self.gateAdd = gateAdd; self.keepOwned = keepOwned; self.addStarted = addStarted
    }

    func authorizationState() async -> ReminderAuthorizationState {
        .authorized
    }

    func requestAuthorization() async throws -> Bool {
        true
    }

    func pendingIdentifiers() async -> [String] {
        pending.sorted()
    }

    func remove(identifiers: [String]) async {
        events.append("remove: \(identifiers.sorted())")
        if !keepOwned {
            pending.subtract(identifiers)
        }
    }

    func add(_ plan: SleepReminderPlan) async throws {
        events.append("add started")
        if gateAdd, !released {
            await withCheckedContinuation { continuation = $0; addStarted?.fulfill() }
        }
        pending.insert(plan.identifier)
        events.append("add completed: \(plan.identifier)")
    }

    func release() {
        events.append("gate released"); released = true; continuation?.resume(); continuation = nil
    }
}
