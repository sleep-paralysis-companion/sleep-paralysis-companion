import Foundation
import Supabase
import XCTest

final class Auth34RecoveryTests: XCTestCase {
    @MainActor
    func testReconstructEveryAdmissionBoundaryAndRetainLaterEdit() async throws {
        let phases: [Auth34Phase] = [
            .review, .eligible, .reserved, .sdkStored, .identityStored, .accepted, .leased,
            .activated, .committed, .published,
        ]
        for stop in phases {
            let rig = try await Auth34Rig(self, forward: stop == .activated || stop == .published)
            defer { try? rig.flow.shutdown() }
            let before = try rig.images()
            try rig.reach(stop)
            let old = try XCTUnwrap(rig.flow.attempt)
            if stop != .published {
                rig.flow.assertSealed()
            }
            try rig.restart()
            XCTAssertThrowsError(try rig.flow.advance(old))
            XCTAssertTrue(try rig.images() == before)
            if stop == .review || stop == .eligible {
                XCTAssertTrue(rig.flow.phase == .signedOut)
                try rig.slots.requireEmpty()
                XCTAssertThrowsError(try rig.flow.recover() as UUID)
                continue
            }
            XCTAssertThrowsError(try rig.flow.recover(matching: rig.second) as UUID)
            if stop != .published {
                XCTAssertThrowsError(try rig.flow.recover() as UUID)
            }
            if stop == .reserved || stop == .sdkStored {
                XCTAssertThrowsError(try rig.flow.recover(matching: rig.first) as UUID)
                XCTAssertThrowsError(try rig.flow.abandonReservation(matching: rig.second))
                try rig.flow.abandonReservation(matching: rig.first)
                for _ in 0 ..< 8 where rig.flow.phase == .closing {
                    try rig.flow.closeStep()
                }
                try rig.slots.requireEmpty()
                XCTAssertTrue(rig.flow.phase == .signedOut)
                continue
            }
            let id = try rig.flow.recover(matching: stop == .published ? nil : rig.first)
            try rig.flow.finish(id)
            let ticket = try XCTUnwrap(rig.flow.worker)
            XCTAssertTrue(rig.flow.visible?.receipt == 1 && rig.flow.publications == 1)
            XCTAssertTrue(try rig.images() == before)
            _ = try ticket.coordinator.perform(.edit(rig.fixture.checkIn, "later"), lease: ticket.lease)
            let edited = try rig.images()
            XCTAssertTrue(edited[1] == before[1] && edited[0] != before[0])
            for _ in 0 ..< 2 {
                try rig.restart()
                XCTAssertThrowsError(try ticket.coordinator.perform(.inspect, lease: ticket.lease))
                try rig.flow.finish(rig.flow.recover())
                XCTAssertTrue(rig.flow.worker?.generation == ticket.generation)
                XCTAssertTrue(rig.flow.visible?.receipt == 1)
                XCTAssertTrue(rig.flow.visible?.checkIns[rig.fixture.checkIn]?.note == "later")
                XCTAssertTrue(try rig.images() == edited)
            }
        }
    }

    @MainActor
    func testColdEvidenceCannotOpenFromOneSlotLegacyOrStaleGeneration() async throws {
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        try rig.reach(.published)
        let original = try rig.images()
        let sdk = try XCTUnwrap(rig.slots.sdk)
        let identity = try XCTUnwrap(rig.slots.identity)
        let record = try rig.journal.read()
        try rig.flow.close()
        try rig.reach(.published)
        let current = try rig.journal.read()
        let replacement = rig.slots.sdk
        let accepted = rig.slots.identity
        for defect in 0 ..< 9 {
            switch defect {
            case 0: rig.slots.sdk = nil
            case 1: rig.slots.identity = nil
            case 2: rig.slots.legacy = true
            case 3: rig.slots.locked = true
            case 4: rig.journal.durable = nil
            case 5: rig.slots.sdk = sdk
            case 6: rig.slots.identity = identity
            case 7: rig.journal.durable = record
            default:
                rig.journal.durable = record
                rig.slots.sdk = sdk
                rig.slots.identity = identity
            }
            try rig.restart()
            XCTAssertThrowsError(try {
                let id = try rig.flow.recover()
                try rig.flow.advance(id)
            }())
            rig.flow.assertUnopened()
            rig.journal.durable = current
            rig.slots.locked = false
            rig.slots.legacy = false
            rig.slots.sdk = replacement
            rig.slots.identity = accepted
            XCTAssertTrue(try rig.images() == original)
        }
        try rig.restart()
        try rig.flow.finish(rig.flow.recover())
        XCTAssertTrue(rig.flow.visible?.receipt == 2)
    }

    @MainActor
    func testDrainAndIndependentRetirementAcrossRestarts() async throws {
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        try rig.reach(.published)
        let original = try rig.images()
        let old = try XCTUnwrap(rig.flow.worker)
        try rig.flow.startClosing()
        XCTAssertThrowsError(try old.coordinator.perform(.inspect, lease: old.lease))
        for effect in Auth34Effect.allCases {
            rig.journal.failed = effect
            XCTAssertThrowsError(try rig.flow.closeStep())
            rig.journal.failed = nil
            rig.journal.lost = effect
            XCTAssertThrowsError(try rig.flow.closeStep())
            rig.journal.lost = nil
            try rig.restart()
            XCTAssertThrowsError(try rig.flow.begin(.google).1.revoke())
            XCTAssertThrowsError(try rig.flow.recover() as UUID)
            try rig.flow.resumeClosing()
            try rig.flow.closeStep()
            XCTAssertTrue(rig.slots.sdk != nil && rig.slots.identity != nil)
        }
        XCTAssertTrue(rig.journal.completed.values.first?.count == 5)
        for fault in [Auth34SlotFixture.Fault.deleteSDK, .deleteIdentity] {
            rig.slots.fault = fault
            XCTAssertThrowsError(try rig.flow.closeStep())
            rig.slots.fault = nil
            try rig.flow.closeStep()
            try rig.restart()
            XCTAssertThrowsError(try rig.flow.begin(.apple).1.revoke())
            try rig.flow.resumeClosing()
        }
        rig.slots.cleanupPending = true
        XCTAssertThrowsError(try rig.flow.closeStep())
        rig.slots.cleanupPending = false
        try rig.flow.closeStep()
        try rig.reach(.published, owner: rig.second)
        XCTAssertTrue(rig.flow.worker?.principal == rig.second)
        XCTAssertTrue(try rig.images() == original)
    }

    @MainActor
    func testLossCancellationAndCleanupFenceEachStep() async throws {
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        let phases: [Auth34Phase] = [.reserved, .sdkStored, .identityStored, .accepted, .leased, .activated, .committed]
        for stop in phases {
            for loss in 0 ..< 3 {
                try rig.reach(stop)
                let id = try XCTUnwrap(rig.flow.attempt)
                switch loss {
                case 0: rig.slots.locked = true
                case 1: rig.slots.cleanupPending = true
                default: rig.flow.exit(.cancel, id: id)
                }
                XCTAssertThrowsError(try rig.flow.advance(id))
                rig.flow.assertSealed()
                rig.slots.locked = false
                rig.slots.cleanupPending = false
                try rig.restart()
                if loss == 2, stop == .committed {
                    XCTAssertThrowsError(try rig.flow.recover() as UUID)
                }
                if stop == .reserved || stop == .sdkStored {
                    try rig.flow.abandonReservation(matching: rig.first)
                    for _ in 0 ..< 8 where rig.flow.phase == .closing {
                        try rig.flow.closeStep()
                    }
                } else {
                    try rig.flow.finish(rig.flow.recover(matching: rig.first))
                    try rig.flow.close()
                }
                XCTAssertTrue(rig.flow.phase == .signedOut)
            }
        }
    }

    @MainActor
    func testJournalReadbackAndLostReplies() async throws {
        for stop in [Auth34Phase.eligible, .identityStored, .activated] {
            for lost in [false, true] {
                let rig = try await Auth34Rig(self)
                defer { try? rig.flow.shutdown() }
                try rig.reach(stop)
                let id = try XCTUnwrap(rig.flow.attempt)
                rig.journal.loseReply = lost
                rig.journal.dropWrite = !lost
                if stop == .eligible {
                    XCTAssertThrowsError(try rig.flow.consent(id))
                } else {
                    XCTAssertThrowsError(try rig.flow.advance(id))
                }
                rig.flow.assertSealed()
                rig.journal.loseReply = false
                rig.journal.dropWrite = false
                try rig.restart()
                if stop == .eligible {
                    XCTAssertTrue(rig.flow.phase == (lost ? .blocked : .signedOut))
                    XCTAssertThrowsError(try rig.flow.recover(matching: rig.first) as UUID)
                } else {
                    try rig.flow.finish(rig.flow.recover(matching: rig.first))
                    XCTAssertTrue(rig.flow.visible?.receipt == 1 && rig.flow.admissions == 1)
                }
            }
        }
    }
}
