import AlarmKit
import Foundation
import GRDB
@testable import SleepParalysisCompanion
import XCTest

actor OffPathReminderScheduler: ReminderNotificationScheduling {
    private let authorization: ReminderAuthorizationState
    private let identifiersToKeepAfterRemoval: Set<String>
    private var pending: Set<String>
    private(set) var removedIdentifiers: [String] = []
    private(set) var addInvocationCount = 0
    private(set) var removeInvocationCount = 0
    private(set) var authorizationRequestCount = 0
    private(set) var postRemovalReadCount = 0
    private var awaitingPostRemovalRead = false

    init(
        authorization: ReminderAuthorizationState,
        pending: [String],
        identifiersToKeepAfterRemoval: Set<String> = []
    ) {
        self.authorization = authorization
        self.pending = Set(pending)
        self.identifiersToKeepAfterRemoval = identifiersToKeepAfterRemoval
    }

    func authorizationState() async -> ReminderAuthorizationState {
        authorization
    }

    func requestAuthorization() async throws -> Bool {
        authorizationRequestCount += 1
        return true
    }

    func pendingIdentifiers() async -> [String] {
        if awaitingPostRemovalRead {
            postRemovalReadCount += 1
            awaitingPostRemovalRead = false
        }
        return pending.sorted()
    }

    func observedPendingIdentifiers() -> [String] {
        pending.sorted()
    }

    func remove(identifiers: [String]) async {
        removeInvocationCount += 1
        awaitingPostRemovalRead = true
        removedIdentifiers.append(contentsOf: identifiers)
        pending.subtract(identifiers.filter { !identifiersToKeepAfterRemoval.contains($0) })
    }

    func add(_: SleepReminderPlan) async throws {
        addInvocationCount += 1
    }
}

actor SessionSwitchReminderScheduler: ReminderNotificationScheduling {
    private let gateOnAdd: Bool
    private let fails: Bool
    private let suspended: XCTestExpectation
    private var pending: Set<String>
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?

    init(gateOnAdd: Bool, fails: Bool, pending: Set<String>, suspended: XCTestExpectation) {
        self.gateOnAdd = gateOnAdd
        self.fails = fails
        self.pending = pending
        self.suspended = suspended
    }

    func authorizationState() async -> ReminderAuthorizationState {
        .authorized
    }

    func requestAuthorization() async throws -> Bool {
        throw Phase1ActionError.persistenceFailed
    }

    func pendingIdentifiers() async -> [String] {
        pending.sorted()
    }

    func add(_ plan: SleepReminderPlan) async throws {
        if gateOnAdd {
            await pause()
        }
        if fails {
            throw Phase1ActionError.persistenceFailed
        }
        pending.insert(plan.identifier)
    }

    func remove(identifiers: [String]) async {
        if !gateOnAdd {
            await pause()
        }
        if gateOnAdd || !fails {
            pending.subtract(identifiers)
        }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }

    private func pause() async {
        guard !released else { return }
        await withCheckedContinuation {
            continuation = $0
            suspended.fulfill()
        }
    }
}

@MainActor
final class OffPathWakeAlarmScheduler: WakeAlarmScheduling, @unchecked Sendable {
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
