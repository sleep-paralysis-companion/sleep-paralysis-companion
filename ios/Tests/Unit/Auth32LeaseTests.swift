import Foundation
import XCTest

final class Auth32LeaseTests: XCTestCase {
    func testAmbiguousExpiredAndReplayedGrantsFailClosed() async throws {
        let fixture = try Auth32Fixture(self)
        try await fixture.seed()
        let first = fixture.principal(.alpha)
        let grant = fixture.grant(.alpha)
        let coordinator = try Auth32LeaseCoordinator(parent: fixture.parent)
        let old = try coordinator.activate(grant)
        for rejected in [
            grant, Auth32Grant(verified: []), Auth32Grant(verified: [first, fixture.principal(.beta)]),
            Auth32Grant(verified: [first], authority: Auth32Authority(available: false)),
            Auth32Grant(verified: [Auth32Principal(project: UUID(), subject: first.subject)]),
        ] {
            XCTAssertThrowsError(try coordinator.activate(rejected))
            XCTAssertThrowsError(try coordinator.perform(.read(Phase1BFixture.entityID), lease: old))
        }
        try coordinator.close()
        let fresh = try Auth32LeaseCoordinator(parent: fixture.parent)
        XCTAssertThrowsError(try fresh.activate(grant))
        _ = try fresh.activate(fixture.grant(.alpha))
        try fresh.close()
    }

    func testRoundTripsRevokeEveryPreviousLease() async throws {
        try await roundTrip(.alpha, visiting: .beta)
        try await roundTrip(.beta, visiting: .alpha)
    }

    func testReacceptanceAndRepeatedCloseNeverReviveLease() async throws {
        let fixture = try Auth32Fixture(self)
        try await fixture.seed()
        let coordinator = try Auth32LeaseCoordinator(parent: fixture.parent)
        let first = try coordinator.activate(fixture.grant(.alpha))
        let second = try coordinator.activate(fixture.grant(.alpha))
        XCTAssertThrowsError(try coordinator.perform(.read(Phase1BFixture.entityID), lease: first))
        _ = try coordinator.perform(.read(Phase1BFixture.entityID), lease: second)
        try coordinator.close()
        try coordinator.close()
        XCTAssertThrowsError(try coordinator.perform(.read(Phase1BFixture.entityID), lease: second))
        let reopened = try Auth32LeaseCoordinator(parent: fixture.parent)
        let third = try reopened.activate(fixture.grant(.alpha))
        XCTAssertThrowsError(try reopened.perform(.read(Phase1BFixture.entityID), lease: first))
        XCTAssertThrowsError(try reopened.perform(.read(Phase1BFixture.entityID), lease: second))
        _ = try reopened.perform(.read(Phase1BFixture.entityID), lease: third)
        try reopened.close()
    }

    func testDelayedSuccessFailureAndCancellationCannotPublishAfterRetirement() async throws {
        for outcome in 0 ..< 3 {
            let fixture = try Auth32Fixture(self)
            try await fixture.seed()
            let coordinator = try Auth32LeaseCoordinator(parent: fixture.parent)
            let effects = Auth32Effects()
            defer { XCTAssertNil(effects.delivered) }
            let lease = try coordinator.activate(fixture.grant(.alpha))
            let arrived = expectation(description: "Callback started")
            let gate = Auth32CallbackGate(arrived: arrived)
            let task = Task {
                try await coordinator.callback(
                    lease: lease,
                    operation: {
                        await gate.wait()
                        if outcome == 1 {
                            throw Auth32Error.transaction
                        }
                        return "obsolete"
                    },
                    deliver: effects
                )
            }
            await fulfillment(of: [arrived], timeout: 5)
            do {
                _ = try coordinator.activate(fixture.grant(.beta))
            } catch {
                await gate.release()
                _ = try? await task.value
                throw error
            }
            if outcome == 2 {
                task.cancel()
            }
            await gate.release()
            do {
                try await task.value
                XCTFail("Retired callback succeeded")
            } catch Auth32Error.stale {}
            try coordinator.close()
        }
    }

    func testCurrentCallbackPropagatesFailure() async throws {
        let fixture = try Auth32Fixture(self)
        try await fixture.seed()
        let coordinator = try Auth32LeaseCoordinator(parent: fixture.parent)
        let effects = Auth32Effects()
        defer { XCTAssertNil(effects.delivered) }
        let lease = try coordinator.activate(fixture.grant(.alpha))
        do {
            try await coordinator.callback(
                lease: lease,
                operation: { () async throws -> String in throw Auth32Error.transaction },
                deliver: effects
            )
            XCTFail("Failure lost")
        } catch Auth32Error.transaction {}
        try coordinator.close()
    }

    func testCancelledCurrentCallbackDoesNotDeliver() async throws {
        let fixture = try Auth32Fixture(self)
        try await fixture.seed()
        let coordinator = try Auth32LeaseCoordinator(parent: fixture.parent)
        let effects = Auth32Effects()
        defer { XCTAssertNil(effects.delivered) }
        let lease = try coordinator.activate(fixture.grant(.alpha))
        let arrived = expectation(description: "Callback started")
        let gate = Auth32CallbackGate(arrived: arrived)
        let task = Task {
            try await coordinator.callback(
                lease: lease,
                operation: {
                    await gate.wait()
                    return "cancelled"
                },
                deliver: effects
            )
        }
        await fulfillment(of: [arrived], timeout: 5)
        task.cancel()
        await gate.release()
        do {
            try await task.value
            XCTFail("Cancellation lost")
        } catch is CancellationError {}
        try coordinator.close()
    }

    func testDrainFailureStaysUnavailableUntilSuccessfulClose() async throws {
        let fixture = try Auth32Fixture(self)
        try await fixture.seed()
        let failure = Auth32FailureSwitch()
        let coordinator = try Auth32LeaseCoordinator(parent: fixture.parent, drain: {
            if failure.enabled {
                throw Auth32Error.locked
            }
        })
        let lease = try coordinator.activate(fixture.grant(.alpha))
        failure.set(true)
        XCTAssertThrowsError(try coordinator.activate(fixture.grant(.beta))) { error in
            XCTAssertTrue(error as? Auth32Error == .locked)
        }
        XCTAssertThrowsError(try coordinator.perform(.read(Phase1BFixture.entityID), lease: lease))
        XCTAssertThrowsError(try coordinator.activate(fixture.grant(.alpha)))
        XCTAssertThrowsError(try coordinator.close()) { error in
            XCTAssertTrue(error as? Auth32Error == .locked)
        }
        failure.set(false)
        try coordinator.close()
        let reopened = try Auth32LeaseCoordinator(parent: fixture.parent)
        _ = try reopened.activate(fixture.grant(.alpha))
        try reopened.close()
    }

    func testPendingCleanupRefusesActivation() async throws {
        let fixture = try Auth32Fixture(self)
        try await fixture.seed()
        let coordinator = try Auth32LeaseCoordinator(parent: fixture.parent, cleanup: Auth32Authority(available: false))
        XCTAssertThrowsError(try coordinator.activate(fixture.grant(.alpha)))
        try coordinator.close()
    }

    func testCancelledOperationIsRejectedBeforeAdmission() async throws {
        let fixture = try Auth32Fixture(self)
        try await fixture.seed()
        let coordinator = try Auth32LeaseCoordinator(parent: fixture.parent)
        let lease = try coordinator.activate(fixture.grant(.alpha))
        let original = try fixture.observe(.alpha)
        let arrived = expectation(description: "Operation ready")
        let gate = Auth32CallbackGate(arrived: arrived)
        let task = Task {
            await gate.wait()
            return try coordinator.perform(.edit(Phase1BFixture.entityID, "cancelled"), lease: lease)
        }
        await fulfillment(of: [arrived], timeout: 5)
        task.cancel()
        await gate.release()
        do {
            _ = try await task.value
            XCTFail("Cancelled operation succeeded")
        } catch is CancellationError {}
        XCTAssertTrue(try fixture.observe(.alpha) == original)
        try coordinator.close()
    }

    func testMarkerAccessAndStaleReplacement() async throws {
        let fixture = try Auth32Fixture(self)
        try await fixture.seed()
        let coordinator = try Auth32LeaseCoordinator(parent: fixture.parent)
        let first = try coordinator.activate(fixture.grant(.alpha))
        XCTAssertTrue(try coordinator.marker(lease: first) == Auth3Owner.alpha.marker)
        let replacement = Data([9])
        _ = try coordinator.marker(lease: first, replacing: replacement)
        XCTAssertTrue(try coordinator.marker(lease: first) == replacement)
        let other = try fixture.observe(.beta)
        _ = try coordinator.activate(fixture.grant(.beta))
        XCTAssertThrowsError(try coordinator.marker(lease: first))
        XCTAssertThrowsError(try coordinator.marker(lease: first, replacing: Data([8])))
        XCTAssertTrue(try fixture.observe(.beta) == other)
        try coordinator.close()
    }

    func testQueuedReadCommitAndFileReplacementAreRevoked() async throws {
        try await gatedRetirement(.beforeOperation, action: .read(Phase1BFixture.entityID), marker: false)
        try await gatedRetirement(.beforeCommit, action: .edit(Phase1BFixture.entityID, "late"), marker: false)
        try await gatedRetirement(.beforeCommit, action: .read(Phase1BFixture.entityID), marker: true)
        try await gatedRetirement(.afterOperation, action: .read(Phase1BFixture.entityID), marker: false)
        try await gatedRetirement(
            .afterCommitAdmission,
            action: .edit(Phase1BFixture.entityID, "late"),
            marker: false,
            commits: true
        )
    }

    private func gatedRetirement(
        _ phase: Auth32LeaseCoordinator.Phase,
        action: Auth32Action,
        marker: Bool,
        commits: Bool = false
    ) async throws {
        let fixture = try Auth32Fixture(self)
        try await fixture.seed()
        let gate = Auth32ThreadGate(phase: phase)
        let coordinator = try Auth32LeaseCoordinator(parent: fixture.parent, hook: { gate.observe($0) })
        let lease = try coordinator.activate(fixture.grant(.alpha))
        let beta = fixture.grant(.beta)
        let before = try fixture.observe(.alpha)
        let other = try fixture.observe(.beta)
        gate.arm()
        defer { gate.release.signal() }
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            defer { group.leave() }
            do {
                if marker {
                    _ = try coordinator.marker(lease: lease, replacing: Data([9]))
                } else {
                    _ = try coordinator.perform(action, lease: lease)
                }
                gate.setUnexpectedSuccess()
            } catch Auth32Error.stale {} catch {
                gate.setUnexpectedSuccess()
            }
        }
        XCTAssertEqual(gate.arrival.wait(timeout: .now() + 5), .success)
        group.enter()
        DispatchQueue.global().async {
            defer { group.leave() }
            do {
                _ = try coordinator.perform(.edit(Phase1BFixture.entityID, "queued"), lease: lease)
                gate.setUnexpectedSuccess()
            } catch Auth32Error.stale {} catch {
                gate.setUnexpectedSuccess()
            }
        }
        group.enter()
        DispatchQueue.global().async {
            defer { group.leave() }
            do { _ = try coordinator.activate(beta) } catch { gate.setUnexpectedSuccess() }
        }
        XCTAssertEqual(gate.retired.wait(timeout: .now() + 5), .success)
        gate.release.signal()
        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
        XCTAssertFalse(gate.unexpectedSuccess)
        let effects = Auth32Effects()
        XCTAssertThrowsError(try coordinator.dispatch(lease: lease, effects: effects))
        XCTAssertFalse(effects.dispatched)
        if commits {
            XCTAssertTrue(try fixture.observe(.alpha) != before)
        } else {
            XCTAssertTrue(try fixture.observe(.alpha) == before)
        }
        XCTAssertTrue(try fixture.observe(.beta) == other)
        try coordinator.close()
    }

    private func roundTrip(_ first: Auth3Owner, visiting second: Auth3Owner) async throws {
        let fixture = try Auth32Fixture(self)
        try await fixture.seed()
        let coordinator = try Auth32LeaseCoordinator(parent: fixture.parent)
        let initialFirst = try fixture.observe(first)
        let initialSecond = try fixture.observe(second)
        let oldFirst = try coordinator.activate(fixture.grant(first))
        _ = try coordinator.perform(.edit(Phase1BFixture.entityID, "changed"), lease: oldFirst)
        let editedFirst = try fixture.observe(first)
        XCTAssertTrue(editedFirst != initialFirst)
        XCTAssertTrue(try fixture.observe(second) == initialSecond)
        let oldSecond = try coordinator.activate(fixture.grant(second))
        XCTAssertThrowsError(try coordinator.perform(.delete(Phase1BFixture.entityID), lease: oldFirst))
        _ = try coordinator.perform(.delete(Phase1BFixture.entityID), lease: oldSecond)
        let editedSecond = try fixture.observe(second)
        XCTAssertTrue(editedSecond.tables["deletion_tombstones"]?.count == 1)
        XCTAssertTrue(editedSecond.tables["settings_outbound_requests"] == initialSecond
            .tables["settings_outbound_requests"])
        XCTAssertTrue(editedSecond.tables["account_bindings"] == initialSecond.tables["account_bindings"])
        XCTAssertTrue(editedFirst.tables["settings_outbound_requests"] == initialFirst
            .tables["settings_outbound_requests"])
        XCTAssertTrue(editedFirst.tables["deletion_tombstones"]?.isEmpty == true)
        XCTAssertTrue(try fixture.observe(first) == editedFirst)
        let newFirst = try coordinator.activate(fixture.grant(first))
        XCTAssertThrowsError(try coordinator.perform(.read(Phase1BFixture.entityID), lease: oldFirst))
        XCTAssertThrowsError(try coordinator.perform(.read(Phase1BFixture.entityID), lease: oldSecond))
        _ = try coordinator.perform(.read(Phase1BFixture.entityID), lease: newFirst)
        try coordinator.close()
        for _ in 0 ..< 2 {
            XCTAssertTrue(try fixture.observe(first) == editedFirst)
            XCTAssertTrue(try fixture.observe(second) == editedSecond)
        }
    }
}

private actor Auth32CallbackGate {
    private let arrived: XCTestExpectation
    private var completion: CheckedContinuation<Void, Never>?
    private var released = false

    init(arrived: XCTestExpectation) {
        self.arrived = arrived
    }

    func wait() async {
        arrived.fulfill()
        guard !released else { return }
        await withCheckedContinuation { completion = $0 }
    }

    func release() {
        released = true
        completion?.resume()
        completion = nil
    }
}

private final class Auth32ThreadGate: @unchecked Sendable {
    let arrival = DispatchSemaphore(value: 0)
    let retired = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private let phase: Auth32LeaseCoordinator.Phase
    private var armed = false
    private var failed = false

    init(phase: Auth32LeaseCoordinator.Phase) {
        self.phase = phase
    }

    func arm() {
        lock.withLock { armed = true }
    }

    var unexpectedSuccess: Bool {
        lock.withLock { failed }
    }

    func setUnexpectedSuccess() {
        lock.withLock { failed = true }
    }

    func observe(_ current: Auth32LeaseCoordinator.Phase) {
        let enabled = lock.withLock { armed }
        guard enabled else { return }
        if current == .retired {
            retired.signal()
        } else if current == phase {
            arrival.signal()
            if release.wait(timeout: .now() + 5) != .success {
                setUnexpectedSuccess()
            }
        }
    }
}

private final class Auth32FailureSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var enabled: Bool {
        lock.withLock { value }
    }

    func set(_ newValue: Bool) {
        lock.withLock { value = newValue }
    }
}

extension Auth32LeaseTests {
    func testRetiredCapabilitiesCannotPerformAnyEffect() async throws {
        let fixture = try Auth32Fixture(self)
        try await fixture.seed()
        let coordinator = try Auth32LeaseCoordinator(parent: fixture.parent)
        let beforeFirst = try fixture.observe(.alpha)
        let beforeSecond = try fixture.observe(.beta)
        var retired: [Auth32Lease] = []
        for owner in [Auth3Owner.alpha, .beta, .alpha, .alpha, .beta] {
            let lease = try coordinator.activate(fixture.grant(owner))
            let effects = Auth32Effects()
            try coordinator.dispatch(lease: lease, effects: effects)
            XCTAssertTrue(effects.dispatched)
            try await coordinator.callback(lease: lease, operation: { "current" }, deliver: effects)
            XCTAssertTrue(effects.delivered == "current")
            for old in retired {
                try await rejectAll(old, coordinator)
            }
            retired.append(lease)
        }
        try coordinator.close()
        for lease in retired {
            try await rejectAll(lease, coordinator)
        }
        XCTAssertTrue(try fixture.observe(.alpha) == beforeFirst)
        XCTAssertTrue(try fixture.observe(.beta) == beforeSecond)
    }

    private func rejectAll(_ lease: Auth32Lease, _ coordinator: Auth32LeaseCoordinator) async throws {
        for action in [
            Auth32Action.read(Phase1BFixture.entityID),
            .edit(Phase1BFixture.entityID, "obsolete"),
            .delete(Phase1BFixture.entityID),
        ] {
            XCTAssertThrowsError(try coordinator.perform(action, lease: lease))
        }
        XCTAssertThrowsError(try coordinator.marker(lease: lease))
        XCTAssertThrowsError(try coordinator.marker(lease: lease, replacing: Data([9])))
        let effects = Auth32Effects()
        XCTAssertThrowsError(try coordinator.dispatch(lease: lease, effects: effects))
        XCTAssertFalse(effects.dispatched)
        do {
            try await coordinator.callback(
                lease: lease,
                operation: { XCTFail("Stale request"); return "obsolete" },
                deliver: effects
            )
            XCTFail("Stale callback accepted")
        } catch Auth32Error.stale {}
        XCTAssertNil(effects.delivered)
    }
}

extension Auth32LeaseTests {
    func testCurrentGrantAllowsDeliveryAndDispatch() async throws {
        try await exerciseFreshness(revoke: false, failure: false)
    }

    func testRevokedGrantRejectsSuccessAndSubsequentWork() async throws {
        try await exerciseFreshness(revoke: true, failure: false)
    }

    func testRevokedGrantSuppressesErrorAndSubsequentWork() async throws {
        try await exerciseFreshness(revoke: true, failure: true)
    }

    private func exerciseFreshness(revoke: Bool, failure: Bool) async throws {
        let fixture = try Auth32Fixture(self)
        try await fixture.seed()
        let first = try fixture.observe(.alpha)
        let second = try fixture.observe(.beta)
        let authority = Auth32Authority()
        let enteredStorage = Auth32FailureSwitch()
        let coordinator = try Auth32LeaseCoordinator(parent: fixture.parent, hook: {
            if $0 == .beforeOperation {
                enteredStorage.set(true)
            }
        })
        let grant = Auth32Grant(verified: [fixture.principal(.alpha)], authority: authority)
        let lease = try coordinator.activate(grant)
        let arrived = expectation(description: "Awaiting response")
        let gate = Auth32CallbackGate(arrived: arrived)
        let delivered = Auth32Effects()
        let task = Task {
            try await coordinator.callback(
                lease: lease,
                operation: {
                    await gate.wait()
                    if failure {
                        throw Auth32Error.transaction
                    }
                    return "current"
                },
                deliver: delivered
            )
        }
        await fulfillment(of: [arrived], timeout: 5)
        if revoke {
            authority.invalidate()
        }
        await gate.release()
        do {
            try await task.value
            XCTAssertFalse(revoke)
        } catch {
            XCTAssertTrue(revoke && error as? Auth32Error == .stale)
        }
        XCTAssertTrue(delivered.delivered == (revoke ? nil : "current"))
        if revoke {
            try await rejectAll(lease, coordinator)
            XCTAssertFalse(enteredStorage.enabled)
        } else {
            let effects = Auth32Effects()
            try coordinator.dispatch(lease: lease, effects: effects)
            XCTAssertTrue(effects.dispatched)
        }
        try coordinator.close()
        XCTAssertTrue(try fixture.observe(.alpha) == first)
        XCTAssertTrue(try fixture.observe(.beta) == second)
    }
}

extension Auth32LeaseTests {
    func testWithdrawalAtReadDeliveryAndCommitBoundaries() async throws {
        try await withdraw(at: .afterOperation, action: .read(Phase1BFixture.entityID))
        try await withdraw(at: .beforeCommit, action: .edit(Phase1BFixture.entityID, "withdrawn"))
        try await withdraw(at: .beforeCommit, action: nil)
        try await withdraw(at: .afterCommitAdmission, action: .edit(Phase1BFixture.entityID, "admitted"))
        try await withdraw(at: .afterCommitAdmission, action: nil)
    }

    private func withdraw(at phase: Auth32LeaseCoordinator.Phase, action: Auth32Action?) async throws {
        let fixture = try Auth32Fixture(self)
        try await fixture.seed()
        let first = try fixture.observe(.alpha)
        let second = try fixture.observe(.beta)
        let authority = Auth32Authority()
        let coordinator = try Auth32LeaseCoordinator(parent: fixture.parent, hook: {
            if $0 == phase {
                authority.invalidate()
            }
        })
        let grant = Auth32Grant(verified: [fixture.principal(.alpha)], authority: authority)
        let lease = try coordinator.activate(grant)
        if let action {
            XCTAssertThrowsError(try coordinator.perform(action, lease: lease)) {
                XCTAssertTrue($0 as? Auth32Error == .stale)
            }
        } else {
            XCTAssertThrowsError(try coordinator.marker(lease: lease, replacing: Data([9]))) {
                XCTAssertTrue($0 as? Auth32Error == .stale)
            }
        }
        authority.renew()
        try await rejectAll(lease, coordinator)
        let fresh = try coordinator.activate(fixture.grant(.alpha))
        if phase == .afterCommitAdmission {
            if action == nil {
                XCTAssertTrue(try coordinator.marker(lease: fresh) == Data([9]))
                XCTAssertTrue(try fixture.observe(.alpha).tables == first.tables)
            } else {
                XCTAssertTrue(try coordinator.perform(.read(Phase1BFixture.entityID), lease: fresh) == "admitted")
                XCTAssertTrue(try fixture.observe(.alpha).marker == first.marker)
            }
        } else {
            XCTAssertTrue(try fixture.observe(.alpha) == first)
        }
        XCTAssertTrue(try fixture.observe(.beta) == second)
        try coordinator.close()
    }

    func testTransientCleanupAndWithdrawalCannotReviveLeases() async throws {
        let fixture = try Auth32Fixture(self)
        try await fixture.seed()
        let cleanup = Auth32Authority()
        let authority = Auth32Authority()
        let coordinator = try Auth32LeaseCoordinator(parent: fixture.parent, cleanup: cleanup)
        let grant = Auth32Grant(verified: [fixture.principal(.alpha)], authority: authority)
        let old = try coordinator.activate(grant)
        authority.invalidate()
        authority.renew()
        try await rejectAll(old, coordinator)
        let fresh = try coordinator.activate(Auth32Grant(verified: [fixture.principal(.alpha)], authority: authority))
        cleanup.invalidate()
        cleanup.renew()
        try await rejectAll(fresh, coordinator)
        let next = try coordinator.activate(fixture.grant(.alpha))
        cleanup.invalidate()
        try await rejectAll(next, coordinator)
        cleanup.renew()
        for owner in [Auth3Owner.beta, .alpha] {
            _ = try coordinator.activate(fixture.grant(owner))
            for lease in [old, fresh, next] {
                try await rejectAll(lease, coordinator)
            }
        }
        try coordinator.close()
        try coordinator.close()
        let reopened = try Auth32LeaseCoordinator(parent: fixture.parent)
        XCTAssertThrowsError(try reopened.activate(grant))
        _ = try reopened.activate(fixture.grant(.alpha))
        for lease in [old, fresh, next] {
            try await rejectAll(lease, reopened)
        }
        try reopened.close()
    }
}

extension Auth32LeaseTests {
    func testQueuedDispatchAndResponseRecheckCancellationAndWithdrawal() async throws {
        for phase in [Auth32LeaseCoordinator.Phase.dispatchRequested, .responseReady] {
            for cancel in [true, false] {
                try await queuedHandoff(phase, cancel: cancel, failure: false)
                if phase == .responseReady {
                    try await queuedHandoff(phase, cancel: cancel, failure: true)
                }
            }
        }
    }

    private func queuedHandoff(
        _ phase: Auth32LeaseCoordinator.Phase,
        cancel: Bool,
        failure: Bool
    ) async throws {
        let fixture = try Auth32Fixture(self)
        try await fixture.seed()
        let authority = Auth32Authority()
        let gate = Auth32ThreadGate(phase: .beforeOperation)
        let requested = expectation(description: "Handoff requested behind reader")
        let coordinator = try Auth32LeaseCoordinator(parent: fixture.parent, hook: {
            gate.observe($0)
            if $0 == phase {
                requested.fulfill()
            }
        })
        let lease = try coordinator.activate(Auth32Grant(verified: [fixture.principal(.alpha)], authority: authority))
        let effects = Auth32Effects()
        let reader = DispatchGroup()
        let occupy: @Sendable () -> Void = {
            gate.arm()
            reader.enter()
            DispatchQueue.global().async {
                defer { reader.leave() }
                do {
                    _ = try coordinator.perform(.read(Phase1BFixture.entityID), lease: lease)
                    if !cancel {
                        gate.setUnexpectedSuccess()
                    }
                } catch Auth32Error.stale where !cancel {
                } catch { gate.setUnexpectedSuccess() }
            }
            if gate.arrival.wait(timeout: .now() + 5) != .success {
                gate.setUnexpectedSuccess()
            }
        }
        defer { gate.release.signal() }
        let task = Task.detached {
            if phase == .dispatchRequested {
                occupy()
                try coordinator.dispatch(lease: lease, effects: effects)
            } else {
                try await coordinator.callback(
                    lease: lease,
                    operation: {
                        occupy()
                        if failure {
                            throw Auth32Error.transaction
                        }
                        return "response"
                    },
                    deliver: effects
                )
            }
        }
        await fulfillment(of: [requested], timeout: 5)
        if cancel {
            task.cancel()
        } else {
            authority.invalidate()
        }
        gate.release.signal()
        do {
            try await task.value
            XCTFail("Obsolete handoff succeeded")
        } catch {
            XCTAssertTrue(cancel ? error is CancellationError : error as? Auth32Error == .stale)
        }
        XCTAssertEqual(reader.wait(timeout: .now() + 5), .success)
        XCTAssertFalse(gate.unexpectedSuccess)
        XCTAssertFalse(effects.dispatched)
        XCTAssertNil(effects.delivered)
        if cancel {
            XCTAssertNoThrow(try coordinator.marker(lease: lease))
        }
        try coordinator.close()
    }
}

extension Auth32LeaseTests {
    func testResponseCanReenterAndTransientCleanupStillSuppressesBothOutcomes() async throws {
        let fixture = try Auth32Fixture(self)
        try await fixture.seed()
        let cleanup = Auth32Authority()
        let coordinator = try Auth32LeaseCoordinator(parent: fixture.parent, cleanup: cleanup)
        for failure in [false, true] {
            let lease = try coordinator.activate(fixture.grant(.alpha))
            let effects = Auth32Effects()
            do {
                try await coordinator.callback(
                    lease: lease,
                    operation: {
                        try coordinator.dispatch(lease: lease, effects: effects)
                        cleanup.invalidate()
                        cleanup.renew()
                        if failure {
                            throw Auth32Error.transaction
                        }
                        return "obsolete"
                    },
                    deliver: effects
                )
                XCTFail("Cleanup lost during suspension")
            } catch Auth32Error.stale {}
            XCTAssertTrue(effects.dispatched)
            XCTAssertNil(effects.delivered)
            try await rejectAll(lease, coordinator)
        }
        try coordinator.close()
    }
}
