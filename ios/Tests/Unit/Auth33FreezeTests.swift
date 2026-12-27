import Darwin
import Foundation
import XCTest

final class Auth33FreezeTests: XCTestCase {
    private func root(_ fixture: Auth32Fixture) throws -> UUID {
        try XCTUnwrap(UUID(uuidString: fixture.site(.alpha).root.lastPathComponent))
    }

    private func workerPath(_ fixture: Auth32Fixture) -> URL {
        fixture.site(.alpha).root.appendingPathComponent("store.settings-worker.lock")
    }

    private func ensureWorker(_ fixture: Auth32Fixture) throws {
        let path = workerPath(fixture)
        if !FileManager.default.fileExists(atPath: path.path) {
            try Data().write(to: path, options: .withoutOverwriting)
        }
    }

    func testWithdrawalAndFreshActivation() async throws {
        let fixture = try Auth32Fixture(self)
        try await fixture.seed()
        try ensureWorker(fixture)
        let issuer = Auth32Authority()
        let coordinator = try Auth32LeaseCoordinator(parent: fixture.parent)
        let lease = try coordinator.activate(Auth32Grant(verified: [fixture.principal(.alpha)], authority: issuer))
        let source = try root(fixture)
        XCTAssertThrowsError(try coordinator.maintenance(grant: fixture.grant(.alpha), source: source) { _, _, _ in
            XCTFail("Unwithdrawn grant entered maintenance")
        })
        _ = try coordinator.perform(.inspect, lease: lease)
        issuer.invalidate()
        var entered = false
        try coordinator.maintenance(grant: fixture.grant(.alpha), source: source) { registry, principal, check in
            entered = true
            XCTAssertTrue(principal == fixture.principal(.alpha))
            XCTAssertTrue(try registry.resolve(principal).root == source)
            try check()
            XCTAssertThrowsError(try Auth32Registry(parent: fixture.parent))
            XCTAssertThrowsError(try Auth33Worker(parent: fixture.parent, source: source))
            XCTAssertThrowsError(try coordinator.activate(fixture.grant(.alpha)))
        }
        XCTAssertTrue(entered)
        XCTAssertThrowsError(try coordinator.perform(.inspect, lease: lease))
        let fresh = try coordinator.activate(fixture.grant(.alpha))
        _ = try coordinator.perform(.inspect, lease: fresh)
        try coordinator.close()
    }

    func testMissingContendedAndReplacedWorkerLockFailClosed() async throws {
        let fixture = try Auth32Fixture(self)
        try await fixture.seed()
        let path = workerPath(fixture)
        if FileManager.default.fileExists(atPath: path.path) {
            try FileManager.default.removeItem(at: path)
        }
        let source = try root(fixture)
        let coordinator = try Auth32LeaseCoordinator(parent: fixture.parent)
        XCTAssertThrowsError(try coordinator.maintenance(grant: fixture.grant(.alpha), source: source) { _, _, _ in
            XCTFail("Missing worker lock admitted")
        })
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
        try ensureWorker(fixture)
        let worker = try Auth33Worker(parent: fixture.parent, source: source)
        XCTAssertThrowsError(try coordinator.maintenance(grant: fixture.grant(.alpha), source: source) { _, _, _ in
            XCTFail("Contended worker lock admitted")
        })
        try worker.validate()
        withExtendedLifetime(worker) {}
        try coordinator.close()
    }

    func testReplacementAndPermitWithdrawalInvalidateRevalidation() async throws {
        for replace in [false, true] {
            let fixture = try Auth32Fixture(self)
            try await fixture.seed()
            try ensureWorker(fixture)
            let authority = Auth32Authority()
            let coordinator = try Auth32LeaseCoordinator(parent: fixture.parent)
            let source = try root(fixture)
            XCTAssertThrowsError(try coordinator.maintenance(
                grant: Auth32Grant(verified: [fixture.principal(.alpha)], authority: authority), source: source
            ) { _, _, check in
                try check()
                if replace {
                    try FileManager.default.removeItem(at: workerPath(fixture))
                    try Data().write(to: workerPath(fixture), options: .withoutOverwriting)
                } else {
                    authority.invalidate()
                }
                try check()
            })
            try coordinator.close()
        }
    }

    func testDrainFailureClosesAdmission() async throws {
        let fixture = try Auth32Fixture(self)
        try await fixture.seed()
        try ensureWorker(fixture)
        let coordinator = try Auth32LeaseCoordinator(parent: fixture.parent, drain: { throw Auth32Error.locked })
        XCTAssertThrowsError(try coordinator
            .maintenance(grant: fixture.grant(.alpha), source: root(fixture)) { _, _, _ in
                XCTFail("Failed drain admitted")
            })
        XCTAssertThrowsError(try coordinator.activate(fixture.grant(.alpha)))
        XCTAssertThrowsError(try coordinator.close())
    }
}

private final class Auth33FreezeGate: @unchecked Sendable {
    let arrived = DispatchSemaphore(value: 0)
    let retired = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var armed = false
    private var failures = 0

    func arm() {
        lock.withLock { armed = true }
    }

    func fail() {
        lock.withLock { failures += 1 }
    }

    var failed: Bool {
        lock.withLock { failures != 0 }
    }

    func observe(_ phase: Auth32LeaseCoordinator.Phase) {
        guard lock.withLock({ armed }) else { return }
        if phase == .beforeCommit {
            arrived.signal()
            _ = release.wait(timeout: .now() + 5)
        } else if phase == .retired {
            retired.signal()
        }
    }
}

extension Auth33FreezeTests {
    func testQueuedWorkCannotCommitAfterFreezeClosesAdmission() async throws {
        let fixture = try Auth32Fixture(self)
        try await fixture.seed()
        try ensureWorker(fixture)
        let source = try root(fixture)
        let before = try fixture.observe(.alpha)
        let gate = Auth33FreezeGate()
        let issuer = Auth32Authority()
        let coordinator = try Auth32LeaseCoordinator(parent: fixture.parent, hook: { gate.observe($0) })
        let lease = try coordinator.activate(Auth32Grant(verified: [fixture.principal(.alpha)], authority: issuer))
        gate.arm()
        defer { gate.release.signal() }
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            defer { group.leave() }
            do {
                _ = try coordinator.perform(.edit(Phase1BFixture.entityID, "blocked"), lease: lease)
                gate.fail()
            } catch Auth32Error.stale {} catch { gate.fail() }
        }
        XCTAssertEqual(gate.arrived.wait(timeout: .now() + 5), .success)
        group.enter()
        DispatchQueue.global().async {
            defer { group.leave() }
            do {
                _ = try coordinator.perform(.edit(Phase1BFixture.entityID, "queued"), lease: lease)
                gate.fail()
            } catch Auth32Error.stale {} catch { gate.fail() }
        }
        issuer.invalidate()
        group.enter()
        DispatchQueue.global().async {
            defer { group.leave() }
            do {
                try coordinator.maintenance(grant: fixture.grant(.alpha), source: source) { _, _, check in
                    try check()
                }
            } catch { gate.fail() }
        }
        XCTAssertEqual(gate.retired.wait(timeout: .now() + 5), .success)
        gate.release.signal()
        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
        XCTAssertFalse(gate.failed)
        XCTAssertTrue(try fixture.observe(.alpha) == before)
        try coordinator.close()
    }
}

private final class Auth33DrainGate: @unchecked Sendable {
    let entered = DispatchSemaphore(value: 0)
    let producerStopped = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var error = false

    func fail() {
        lock.withLock { error = true }
    }

    var failed: Bool {
        lock.withLock { error }
    }
}

extension Auth33FreezeTests {
    func testDrainWaitsForProducerAndExcludesCompetingAdmission() async throws {
        let fixture = try Auth32Fixture(self)
        try await fixture.seed()
        try ensureWorker(fixture)
        let source = try root(fixture)
        let gate = Auth33DrainGate()
        let coordinator = try Auth32LeaseCoordinator(parent: fixture.parent, drain: {
            gate.entered.signal()
            guard gate.producerStopped.wait(timeout: .now() + 5) == .success else { throw Auth32Error.locked }
        })
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            defer { group.leave() }
            do {
                try coordinator.maintenance(grant: fixture.grant(.alpha), source: source) { _, _, check in
                    try check()
                    do {
                        _ = try Auth33Worker(parent: fixture.parent, source: source)
                        gate.fail()
                    } catch Auth32Error.busy {} catch { gate.fail() }
                }
            } catch { gate.fail() }
        }
        defer { gate.producerStopped.signal() }
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 5), .success)
        XCTAssertThrowsError(try coordinator.activate(fixture.grant(.alpha)))
        XCTAssertThrowsError(try coordinator.maintenance(grant: fixture.grant(.alpha), source: source) { _, _, _ in })
        XCTAssertThrowsError(try Auth32LeaseCoordinator(parent: fixture.parent))
        gate.producerStopped.signal()
        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
        XCTAssertFalse(gate.failed)
        // Closing also invokes drain; allow that final drain to complete.
        gate.producerStopped.signal()
        try coordinator.close()
    }

    func testCleanupWithdrawalInvalidatesMaintenanceEvenAfterRenewal() async throws {
        let fixture = try Auth32Fixture(self)
        try await fixture.seed()
        try ensureWorker(fixture)
        let cleanup = Auth32Authority()
        let coordinator = try Auth32LeaseCoordinator(parent: fixture.parent, cleanup: cleanup)
        XCTAssertThrowsError(try coordinator
            .maintenance(grant: fixture.grant(.alpha), source: root(fixture)) { _, _, check in
                cleanup.invalidate()
                cleanup.renew()
                try check()
            })
        try coordinator.close()
    }
}

private actor Auth33CallbackGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private let arrived: XCTestExpectation

    init(arrived: XCTestExpectation) {
        self.arrived = arrived
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            arrived.fulfill()
        }
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }
}

extension Auth33FreezeTests {
    func testLateCallbackCannotDeliverAcrossMaintenance() async throws {
        let fixture = try Auth32Fixture(self)
        try await fixture.seed()
        try ensureWorker(fixture)
        let issuer = Auth32Authority()
        let coordinator = try Auth32LeaseCoordinator(parent: fixture.parent)
        let lease = try coordinator.activate(Auth32Grant(verified: [fixture.principal(.alpha)], authority: issuer))
        let arrived = expectation(description: "Response requested")
        let gate = Auth33CallbackGate(arrived: arrived)
        let effects = Auth32Effects()
        let callback = Task {
            try await coordinator.callback(
                lease: lease,
                operation: {
                    await gate.wait()
                    return "late"
                },
                deliver: effects
            )
        }
        await fulfillment(of: [arrived], timeout: 5)
        issuer.invalidate()
        try coordinator.maintenance(grant: fixture.grant(.alpha), source: root(fixture)) { _, _, check in
            try check()
        }
        await gate.release()
        do {
            try await callback.value
            XCTFail("Retired callback delivered")
        } catch Auth32Error.stale {}
        XCTAssertNil(effects.delivered)
        try coordinator.close()
    }
}
