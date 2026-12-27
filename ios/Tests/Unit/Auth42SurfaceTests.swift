import Foundation
@testable import SleepParalysisCompanion
import XCTest

@MainActor
final class Auth42SurfaceTests: XCTestCase {
    private func owner(root: UUID = UUID(), store: UInt64 = 1) -> Auth42Owner {
        Auth42Owner(root: root, store: store, generation: UUID(), operation: UUID())
    }

    func testDelayedWidgetCannotCrossOwnerOrReturningGeneration() throws {
        let surfaces = Auth42Surfaces()
        let root = UUID()
        let ownerA = owner(root: root)
        let ownerB = owner()
        let returned = owner(root: root)
        let now = Date(timeIntervalSince1970: 100)
        surfaces.activate(ownerA)
        XCTAssertNotNil(surfaces.apply(.start(now, false), owner: ownerA))
        let queued = try XCTUnwrap(surfaces.capture(
            owner: ownerA,
            kind: .widget,
            action: .startOrResume,
            expiresAt: now.addingTimeInterval(60)
        ))
        let delayed = try XCTUnwrap(surfaces.capture(
            owner: ownerA,
            kind: .widget,
            action: .pause,
            expiresAt: now.addingTimeInterval(60)
        ))
        XCTAssertTrue(surfaces.enqueue(queued))
        surfaces.seal(ownerA)
        try surfaces.retire(ownerA)
        surfaces.activate(ownerB)
        XCTAssertNotNil(surfaces.apply(.start(now, false), owner: ownerB))
        XCTAssertFalse(surfaces.enqueue(delayed))
        XCTAssertNil(surfaces.deliver(queued, now: now))
        surfaces.seal(ownerB)
        try surfaces.retire(ownerB)
        surfaces.activate(returned)
        XCTAssertNotNil(surfaces.apply(.start(now, false), owner: returned))
        XCTAssertNil(surfaces.deliver(queued, now: now))
        XCTAssertEqual(surfaces.counts.delivered, 0)
        XCTAssertEqual(surfaces.counts.withdrawals, 1)
        XCTAssertEqual(surfaces.counts.endCompletions, 2)
    }

    func testExpiryReplayAndSessionReplacementAreRejected() throws {
        let surfaces = Auth42Surfaces()
        let ownerA = owner()
        let now = Date(timeIntervalSince1970: 100)
        surfaces.activate(ownerA)
        XCTAssertNotNil(surfaces.apply(.start(now, false), owner: ownerA))
        let expired = try XCTUnwrap(surfaces.capture(
            owner: ownerA,
            kind: .deepLink,
            action: .startOrResume,
            expiresAt: now
        ))
        XCTAssertTrue(surfaces.enqueue(expired))
        XCTAssertNil(surfaces.deliver(expired, now: now))
        let late = try XCTUnwrap(surfaces.capture(
            owner: ownerA,
            kind: .activity,
            action: .pause,
            expiresAt: now.addingTimeInterval(60)
        ))
        XCTAssertNotNil(surfaces.apply(.end, owner: ownerA))
        XCTAssertNotNil(surfaces.apply(.start(now, false), owner: ownerA))
        XCTAssertFalse(surfaces.enqueue(late))
        let fresh = try XCTUnwrap(surfaces.capture(
            owner: ownerA,
            kind: .manualIntent,
            action: .startOrResume,
            expiresAt: now.addingTimeInterval(60)
        ))
        XCTAssertTrue(surfaces.enqueue(fresh))
        XCTAssertNotNil(surfaces.deliver(fresh, now: now))
        XCTAssertFalse(surfaces.enqueue(fresh))
        XCTAssertNil(surfaces.deliver(fresh, now: now))
        XCTAssertEqual(surfaces.counts.delivered, 1)
    }

    func testSessionSemanticsAndResidualEndRetry() throws {
        let surfaces = Auth42Surfaces()
        let ownerA = owner()
        let now = Date(timeIntervalSince1970: 100)
        surfaces.activate(ownerA)
        let unrelated = owner()
        surfaces.seedForeignActivity(unrelated, date: now)
        let preserved = surfaces.activities[unrelated]
        let started = try XCTUnwrap(surfaces.apply(.start(now, true), owner: ownerA))
        XCTAssertEqual(started.startedAt, now)
        XCTAssertEqual(started.status, .playing)
        XCTAssertTrue(surfaces.idleTimerDisabled)
        let minimized = try XCTUnwrap(surfaces.apply(.minimize, owner: ownerA))
        XCTAssertFalse(minimized.presented)
        XCTAssertEqual(minimized.status, .playing)
        XCTAssertFalse(surfaces.idleTimerDisabled)
        XCTAssertTrue(try XCTUnwrap(surfaces.apply(.present, owner: ownerA)).presented)
        surfaces.seal(ownerA)
        surfaces.failNextEnd = true
        XCTAssertThrowsError(try surfaces.retire(ownerA))
        XCTAssertTrue(surfaces.activityActive)
        XCTAssertNil(surfaces.apply(.audio(.pause, false), owner: ownerA))
        try surfaces.retire(ownerA)
        try surfaces.retire(ownerA)
        XCTAssertTrue(surfaces.activities[unrelated] == preserved && preserved != nil)
        XCTAssertTrue(surfaces.timestamps[unrelated] == now && surfaces.timestamps[ownerA] == nil)
        XCTAssertFalse(surfaces.activityActive)
        XCTAssertFalse(surfaces.idleTimerDisabled)
        XCTAssertEqual(surfaces.counts.endAttempts, 2)
        XCTAssertEqual(surfaces.counts.endCompletions, 1)
    }

    func testOperationMustMatchEvenWhenOtherOwnerFieldsCollide() {
        let surfaces = Auth42Surfaces()
        let ownerA = owner()
        let wrongOperation = Auth42Owner(
            root: ownerA.root,
            store: ownerA.store,
            generation: ownerA.generation,
            operation: UUID()
        )
        surfaces.activate(ownerA)
        XCTAssertNil(surfaces.apply(.start(Date(), false), owner: wrongOperation))
        XCTAssertNotNil(surfaces.apply(.start(Date(), false), owner: ownerA))
        XCTAssertEqual(surfaces.counts.rejected, 1)
    }
}
