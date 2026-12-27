import Foundation
@testable import SleepParalysisCompanion
import XCTest

final class Auth341ExpiryTests: XCTestCase {
    @MainActor
    func testExpiredClosingRetiresExactPairAfterRestart() async throws {
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        let original = try rig.images()
        try rig.reach(.published)
        let old = try XCTUnwrap(rig.flow.worker)
        let expiry = old.session.expiresAt
        try rig.flow.startClosing()
        for _ in Auth34Effect.allCases {
            try rig.flow.closeStep()
        }
        XCTAssertTrue(rig.journal.completed.values.first?.count == 5)
        XCTAssertThrowsError(try old.coordinator.perform(.inspect, lease: old.lease))
        rig.slots.now = expiry + 1
        let record = try rig.journal.read()
        do {
            try rig.flow.closeStep()
        } catch Auth34Failure.expired {
            XCTAssertTrue(rig.slots.sdk != nil && rig.slots.identity != nil)
            XCTAssertTrue(try rig.journal.read() == record)
            rig.flow.assertSealed()
            try rig.restart()
            try rig.flow.resumeClosing()
            do {
                try rig.flow.closeStep()
            } catch Auth34Failure.expired {
                XCTAssertTrue(rig.slots.sdk != nil && rig.slots.identity != nil)
                XCTAssertTrue(try rig.journal.read() == record)
                rig.flow.assertUnopened()
                return XCTFail("Expiry blocked retirement twice")
            }
            XCTFail("Expiry blocked initial retirement")
        }
        XCTAssertTrue(rig.slots.sdk == nil && rig.slots.identity != nil)
        try rig.restart()
        try rig.flow.resumeClosing()
        while rig.flow.phase == .closing {
            try rig.flow.closeStep()
        }
        try rig.slots.requireEmpty()
        XCTAssertTrue(rig.flow.phase == .signedOut)
        XCTAssertTrue(try rig.images() == original)
    }
}

extension Auth341ExpiryTests {
    @MainActor
    func testExpiredReplacementAndProtectionNeverEraseCredentials() async throws {
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        let before = try rig.images()
        try rig.reach(.published)
        let original = try XCTUnwrap(rig.slots.sdk)
        let accepted = try XCTUnwrap(rig.slots.identity)
        try rig.flow.startClosing()
        for _ in Auth34Effect.allCases {
            try rig.flow.closeStep()
        }
        rig.slots.now = original.session.expiresAt + 1
        let replacement = try Auth34SDKFixture.session(subject: rig.first.subject, generation: UUID())
        rig.slots.sdk = Auth34Pair(stamp: original.stamp, session: replacement)
        rig.slots.identity = try Auth34Identity(original.stamp, session: replacement)
        XCTAssertThrowsError(try rig.flow.closeStep())
        XCTAssertTrue(rig.slots.sdk?.session == replacement)
        rig.slots.sdk = original
        rig.slots.identity = accepted
        for fault in [0, 1, 2] {
            rig.slots.locked = fault == 0
            rig.slots.cleanupPending = fault == 1
            rig.slots.fault = fault == 2 ? .deleteSDK : nil
            XCTAssertThrowsError(try rig.flow.closeStep())
            XCTAssertTrue(rig.slots.sdk == original && rig.slots.identity == accepted)
        }
        rig.slots.locked = false
        rig.slots.cleanupPending = false
        rig.slots.fault = nil
        try rig.flow.closeStep()
        rig.slots.now += 1
        rig.slots.fault = .deleteIdentity
        XCTAssertThrowsError(try rig.flow.closeStep())
        XCTAssertTrue(rig.slots.sdk == nil && rig.slots.identity == accepted)
        rig.slots.fault = nil
        try rig.restart()
        try rig.flow.resumeClosing()
        while rig.flow.phase == .closing {
            try rig.flow.closeStep()
        }
        XCTAssertTrue(rig.journal.completed.values.first?.count == 5)
        XCTAssertTrue(try rig.images() == before)
        try rig.slots.requireEmpty()
    }

    @MainActor
    func testExpiredActiveAndColdSignOutWithdrawAuthority() async throws {
        for cold in [false, true] {
            let rig = try await Auth34Rig(self)
            defer { try? rig.flow.shutdown() }
            let before = try rig.images()
            let wire = try Auth34WorkerWire(reject: false)
            defer { wire.dispose() }
            try rig.flow.publish(rig.first, session: XCTUnwrap(wire.client.auth.currentSession))
            let ticket = try XCTUnwrap(rig.flow.worker)
            rig.slots.now = ticket.session.expiresAt + 1
            if cold {
                try rig.restart()
            } else {
                XCTAssertFalse(rig.flow.isCurrent(ticket))
            }
            XCTAssertThrowsError(try ticket.coordinator.perform(.inspect, lease: ticket.lease))
            XCTAssertThrowsError(try ticket.coordinator.perform(
                .edit(rig.fixture.checkIn, "late"),
                lease: ticket.lease
            ))
            let effects = Auth32Effects()
            XCTAssertThrowsError(try ticket.coordinator.dispatch(lease: ticket.lease, effects: effects))
            XCTAssertFalse(effects.dispatched)
            let transport = Auth34WorkerTransport(client: wire.client, send: { request in
                try await wire.respond(request)
            })
            let result = await rig.flow.replay(Auth3Owner.scheduleID, ticket: ticket, transport: transport)
            XCTAssertTrue(result == nil && wire.fetch.requestCount == 0)
            XCTAssertThrowsError(try rig.flow.recover(matching: rig.first) as UUID)
            XCTAssertThrowsError(try rig.flow.signOutExpired(matching: rig.second))
            try rig.flow.signOutExpired(matching: rig.first)
            while rig.flow.phase == .closing {
                try rig.flow.closeStep()
            }
            try rig.slots.requireEmpty()
            XCTAssertTrue(try rig.images() == before)
            let fresh = try Auth01Markers.sdkSession(
                userID: rig.first.subject,
                provider: .google,
                accessMarker: "fresh-access",
                refreshMarker: "fresh-refresh",
                expiresAt: Date(timeIntervalSince1970: ticket.session.expiresAt + 100)
            )
            let (id, _) = try rig.flow.review(rig.first, session: fresh)
            try rig.flow.inspect(id, evidence: .existing(rig.first))
            try rig.flow.consent(id)
            try rig.flow.finish(id)
            XCTAssertFalse(rig.flow.worker?.generation == ticket.generation)
        }
    }

    @MainActor
    func testExpiredUnfinishedAcceptanceRequiresExplicitSignOut() async throws {
        for stop in [Auth34Phase.identityStored, .accepted, .committed] {
            let rig = try await Auth34Rig(self)
            defer { try? rig.flow.shutdown() }
            let before = try rig.images()
            try rig.reach(stop)
            let pair = try XCTUnwrap(rig.slots.sdk)
            rig.slots.now = pair.session.expiresAt + 1
            try rig.restart()
            XCTAssertThrowsError(try rig.flow.recover(matching: rig.first) as UUID)
            if stop == .identityStored {
                try rig.flow.abandonReservation(matching: rig.first)
            } else {
                try rig.flow.signOutExpired(matching: rig.first)
            }
            while rig.flow.phase == .closing {
                try rig.flow.closeStep()
            }
            try rig.slots.requireEmpty()
            XCTAssertTrue(try rig.images() == before)
            rig.flow.assertUnopened()
        }
    }
}

extension Auth341ExpiryTests {
    @MainActor
    func testLostRemovalRepliesAndReservationReplacement() async throws {
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        try rig.reach(.sdkStored)
        let original = try XCTUnwrap(rig.slots.sdk)
        let replacement = try Auth34SDKFixture.session(subject: rig.first.subject, generation: UUID())
        rig.slots.sdk = Auth34Pair(stamp: original.stamp, session: replacement)
        try rig.restart()
        try rig.flow.abandonReservation(matching: rig.first)
        for _ in Auth34Effect.allCases {
            try rig.flow.closeStep()
        }
        XCTAssertThrowsError(try rig.flow.closeStep())
        XCTAssertTrue(rig.slots.sdk?.session == replacement)
        rig.slots.sdk = original
        rig.slots.now = original.session.expiresAt + 1
        rig.slots.fault = .loseDeleteSDK
        XCTAssertThrowsError(try rig.flow.closeStep())
        XCTAssertTrue(rig.slots.sdk == nil)
        rig.slots.fault = nil
        try rig.restart()
        try rig.flow.resumeClosing()
        while rig.flow.phase == .closing {
            try rig.flow.closeStep()
        }
        try rig.slots.requireEmpty()
        XCTAssertTrue(rig.journal.completed.values.first?.count == 5)
    }

    @MainActor
    func testLostIdentityRemovalReplyCompletesAfterRestart() async throws {
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        try rig.reach(.published)
        let pair = try XCTUnwrap(rig.slots.sdk)
        try rig.flow.startClosing()
        for _ in Auth34Effect.allCases {
            try rig.flow.closeStep()
        }
        try rig.flow.closeStep()
        rig.slots.now = pair.session.expiresAt + 1
        rig.slots.fault = .loseDeleteIdentity
        XCTAssertThrowsError(try rig.flow.closeStep())
        XCTAssertTrue(rig.slots.sdk == nil && rig.slots.identity == nil)
        rig.slots.fault = nil
        try rig.restart()
        try rig.flow.resumeClosing()
        while rig.flow.phase == .closing {
            try rig.flow.closeStep()
        }
        try rig.slots.requireEmpty()
        XCTAssertTrue(rig.journal.completed.values.first?.count == 5)
    }
}

extension Auth341ExpiryTests {
    @MainActor
    func testExpiryAtFinalHandoffRequiresLocalRetirement() async throws {
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        let before = try rig.images()
        try rig.reach(.committed)
        let id = try XCTUnwrap(rig.flow.attempt)
        rig.slots.now = try XCTUnwrap(rig.slots.sdk?.session.expiresAt)
        XCTAssertThrowsError(try rig.flow.advance(id)) {
            XCTAssertTrue($0 as? Auth34Failure == .expired)
        }
        rig.flow.assertSealed()
        XCTAssertTrue(rig.flow.publications == 0 && rig.flow.admissions == 0)
        try rig.flow.signOutExpired(matching: rig.first)
        for _ in 0 ..< 8 where rig.flow.phase == .closing {
            try rig.flow.closeStep()
        }
        XCTAssertTrue(rig.flow.phase == .signedOut && rig.journal.completed.values.first?.count == 5)
        try rig.slots.requireEmpty()
        XCTAssertTrue(try rig.images() == before)
    }
}
