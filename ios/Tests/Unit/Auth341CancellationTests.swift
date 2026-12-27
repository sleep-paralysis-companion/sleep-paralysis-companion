import Foundation
import XCTest

final class Auth341CancellationTests: XCTestCase {
    @MainActor
    func testDroppedCancellationCannotRestore() async throws {
        try await exerciseExit(dropped: true)
    }

    @MainActor
    func testLostCancellationReplyCannotRestore() async throws {
        try await exerciseExit(dropped: false)
    }

    @MainActor
    private func exerciseExit(dropped: Bool) async throws {
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        let original = try rig.images()
        try rig.reach(.committed)
        let old = try XCTUnwrap(rig.flow.attempt)
        guard case let .active(intent) = try rig.journal.read()
        else { return XCTFail("Expected a pre-presentation record") }
        rig.journal.dropWrite = dropped
        rig.journal.loseReply = !dropped
        rig.flow.exit(.cancel, id: old)
        rig.journal.dropWrite = false
        rig.journal.loseReply = false
        XCTAssertTrue(try rig.journal.read() == (dropped ? .active(intent) : .suspended(intent)))
        XCTAssertTrue(rig.flow.phase == .blocked && rig.slots.sdk != nil && rig.slots.identity != nil)
        XCTAssertTrue(rig.flow.publications == 0 && rig.flow.admissions == 0)
        try rig.restart()
        if let accidental = try? rig.flow.recover() {
            try rig.flow.finish(accidental)
            XCTAssertTrue(rig.flow.publications == 0)
            XCTAssertTrue(rig.flow.admissions == 0)
            return
        }
        rig.flow.assertUnopened()
        XCTAssertThrowsError(try rig.flow.recover(matching: rig.second) as UUID)
        let fresh = try rig.flow.recover(matching: rig.first)
        XCTAssertThrowsError(try rig.flow.advance(old))
        rig.flow.exit(.cancel, id: old)
        try rig.flow.finish(fresh)
        XCTAssertTrue(rig.flow.visible?.receipt == 1 && rig.flow.admissions == 1)
        XCTAssertTrue(try rig.images() == original)
    }

    @MainActor
    func testCancelledAdvanceCannotRestore() async throws {
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        try rig.reach(.committed)
        let old = try XCTUnwrap(rig.flow.attempt)
        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            XCTAssertThrowsError(try rig.flow.advance(old)) { XCTAssertTrue($0 is CancellationError) }
        }
        try await task.value
        rig.flow.assertSealed()
        try rig.restart()
        XCTAssertThrowsError(try rig.flow.recover() as UUID)
        rig.flow.assertUnopened()
    }
}

extension Auth341CancellationTests {
    @MainActor
    func testBackgroundAndUnavailableStorageBeforePresentation() async throws {
        for boundary in 0 ..< 3 {
            let rig = try await Auth34Rig(self)
            defer { try? rig.flow.shutdown() }
            try rig.reach(.committed)
            let id = try XCTUnwrap(rig.flow.attempt)
            rig.slots.locked = boundary == 1
            rig.slots.cleanupPending = boundary == 2
            rig.flow.exit(.background, id: id)
            rig.flow.assertSealed()
            rig.slots.locked = false
            rig.slots.cleanupPending = false
            try rig.restart()
            XCTAssertThrowsError(try rig.flow.recover() as UUID)
            rig.flow.assertUnopened()
        }
    }

    @MainActor
    func testAlreadyPublishedRequiresCurrentAuthorityAndRetainsEdits() async throws {
        for locked in [false, true] {
            let rig = try await Auth34Rig(self)
            defer { try? rig.flow.shutdown() }
            try rig.reach(.published)
            let ticket = try XCTUnwrap(rig.flow.worker)
            _ = try ticket.coordinator.perform(.edit(rig.fixture.checkIn, "later"), lease: ticket.lease)
            let saved = try rig.images()
            let old = try XCTUnwrap(rig.flow.attempt)
            rig.flow.exit(.cancel, id: old)
            XCTAssertTrue(rig.flow.isCurrent(ticket))
            rig.slots.locked = locked
            rig.slots.cleanupPending = !locked
            XCTAssertFalse(rig.flow.isCurrent(ticket))
            rig.flow.assertSealed()
            XCTAssertThrowsError(try ticket.coordinator.perform(.inspect, lease: ticket.lease))
            try rig.restart()
            XCTAssertThrowsError(try rig.flow.recover() as UUID)
            rig.slots.locked = false
            rig.slots.cleanupPending = false
            try rig.flow.finish(rig.flow.recover())
            XCTAssertTrue(rig.flow.visible?.receipt == 1 && rig.flow.publications == 1)
            XCTAssertTrue(try rig.images() == saved)
        }
    }
}

extension Auth341CancellationTests {
    @MainActor
    func testPublicationReceiptDropAndLostAcknowledgment() async throws {
        for dropped in [false, true] {
            let rig = try await Auth34Rig(self)
            defer { try? rig.flow.shutdown() }
            try rig.reach(.committed)
            let id = try XCTUnwrap(rig.flow.attempt)
            guard case let .active(intent) = try rig.journal.read()
            else { return XCTFail("Expected a pre-presentation record") }
            rig.journal.dropWrite = dropped
            rig.journal.loseReply = !dropped
            XCTAssertThrowsError(try rig.flow.advance(id))
            rig.flow.assertSealed()
            XCTAssertTrue(rig.flow.publications == 1 && rig.flow.admissions == 1)
            XCTAssertTrue(try rig.journal.read() == (dropped ? .active(intent) : .presented(intent)))
            rig.journal.dropWrite = false
            rig.journal.loseReply = false
            try rig.restart()
            if dropped {
                XCTAssertThrowsError(try rig.flow.recover() as UUID)
                rig.flow.assertUnopened()
            }
            try rig.flow.finish(rig.flow.recover(matching: dropped ? rig.first : nil))
            XCTAssertTrue(rig.flow.visible?.receipt == 1 && rig.flow.admissions == 1)
        }
    }

    @MainActor
    func testColdAttemptConsumesProofBeforeInterruptedExit() async throws {
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        try rig.reach(.published)
        let ticket = try XCTUnwrap(rig.flow.worker)
        _ = try ticket.coordinator.perform(.edit(rig.fixture.checkIn, "newer"), lease: ticket.lease)
        let saved = try rig.images()
        try rig.restart()
        let id = try rig.flow.recover()
        for _ in 0 ..< 3 {
            try rig.flow.advance(id)
        }
        XCTAssertTrue(rig.flow.phase == .committed)
        rig.journal.dropWrite = true
        rig.flow.exit(.cancel, id: id)
        rig.journal.dropWrite = false
        XCTAssertTrue(rig.flow.admissions == 0 && rig.flow.publications == 0)
        try rig.restart()
        XCTAssertThrowsError(try rig.flow.recover() as UUID)
        rig.flow.assertUnopened()
        try rig.flow.finish(rig.flow.recover(matching: rig.first))
        XCTAssertTrue(rig.flow.visible?.receipt == 1 && rig.flow.visible?.checkIns[rig.fixture.checkIn]?
            .note == "newer")
        XCTAssertTrue(try rig.images() == saved)
    }
}
