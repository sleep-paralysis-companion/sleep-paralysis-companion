import Foundation
import XCTest

@MainActor
final class Auth35LogoutTests: XCTestCase {
    private func terminal(_ rig: Auth34Rig) throws -> Auth34Intent {
        try rig.reach(.published)
        let ticket = try XCTUnwrap(rig.flow.worker)
        let images = try rig.images()
        try rig.flow.startClosing()
        for _ in 0 ..< 16 {
            guard case let .closing(intent, done) = try rig.journal.read() else { throw Auth34Failure.conflict }
            if done == Set(Auth34Effect.allCases), rig.slots.sdk == nil, rig.slots.identity == nil,
               try rig.slots.readPin() == nil
            {
                XCTAssertTrue(rig.journal.completed[intent.operation] == done)
                XCTAssertFalse(rig.flow.isCurrent(ticket))
                XCTAssertThrowsError(try ticket.coordinator.marker(lease: ticket.lease))
                XCTAssertTrue(try rig.images() == images)
                return intent
            }
            try rig.flow.closeStep()
        }
        throw Auth34Failure.busy
    }

    func testLostTerminalReply() async throws {
        let rig = try await Auth34Rig(self)
        let intent = try terminal(rig)
        rig.journal.loseReply = true
        XCTAssertThrowsError(try rig.flow.closeStep())
        rig.journal.loseReply = false
        XCTAssertTrue(try rig.journal.read() == .closed(intent.operation))
        try rig.slots.requireEmpty()
        XCTAssertTrue(rig.flow.phase == .closing)
        XCTAssertThrowsError(try rig.flow.begin(.apple))
        XCTAssertNoThrow(try rig.flow.closeStep())
        if rig.flow.phase != .signedOut {
            XCTAssertNoThrow(try rig.flow.recheckClosed())
        }
        XCTAssertTrue(rig.flow.phase == .signedOut)
        try rig.restart()
        XCTAssertTrue(rig.flow.phase == .signedOut)
    }

    func testCleanTerminalControl() async throws {
        let rig = try await Auth34Rig(self)
        let intent = try terminal(rig)
        try rig.flow.closeStep()
        XCTAssertTrue(try rig.journal.read() == .closed(intent.operation))
        XCTAssertTrue(rig.flow.phase == .signedOut)
    }

    func testDroppedTerminalWrite() async throws {
        let rig = try await Auth34Rig(self)
        let intent = try terminal(rig)
        rig.journal.dropWrite = true
        XCTAssertThrowsError(try rig.flow.closeStep())
        rig.journal.dropWrite = false
        XCTAssertTrue(try rig.journal.read() == .closing(intent, Set(Auth34Effect.allCases)))
        try rig.restart()
        XCTAssertThrowsError(try rig.flow.recover())
        try rig.flow.resumeClosing()
        try rig.flow.closeStep()
        XCTAssertTrue(rig.flow.phase == .signedOut)
    }
}

extension Auth35LogoutTests {
    func testFirstWriteUncertainty() async throws {
        for lost in [false, true] {
            let rig = try await Auth34Rig(self)
            try rig.reach(.published)
            let images = try rig.images()
            let original = try rig.journal.read()
            rig.journal.dropWrite = !lost
            rig.journal.loseReply = lost
            XCTAssertThrowsError(try rig.flow.startClosing())
            rig.flow.assertSealed()
            XCTAssertTrue(rig.journal.completed.isEmpty)
            rig.journal.dropWrite = false
            rig.journal.loseReply = false
            try rig.restart()
            XCTAssertThrowsError(try rig.flow.begin(.google))
            if lost {
                XCTAssertThrowsError(try rig.flow.recover())
                try rig.flow.resumeClosing()
            } else {
                XCTAssertTrue(try rig.journal.read() == original)
                try rig.flow.finish(rig.flow.recover())
                try rig.flow.startClosing()
            }
            while rig.flow.phase == .closing {
                try rig.flow.closeStep()
            }
            XCTAssertTrue(rig.flow.phase == .signedOut)
            XCTAssertTrue(try rig.images() == images)
        }
    }

    func testTerminalRejectsReplacementAndUnavailableProof() async throws {
        let rig = try await Auth34Rig(self)
        let intent = try terminal(rig)
        rig.journal.loseReply = true
        XCTAssertThrowsError(try rig.flow.closeStep())
        rig.journal.loseReply = false
        rig.journal.durable = .closed(UUID())
        XCTAssertThrowsError(try rig.flow.closeStep())
        rig.journal.durable = nil
        XCTAssertThrowsError(try rig.flow.closeStep())
        rig.journal.durable = .closed(intent.operation)
        rig.slots.cleanupPending = true
        XCTAssertThrowsError(try rig.flow.closeStep())
        rig.slots.cleanupPending = false
        let session = try Auth34SDKFixture.session(subject: rig.first.subject, generation: UUID())
        try rig.slots.replaceSDK(Auth34Pair(stamp: intent.stamp, session: session))
        rig.slots.sdk = nil
        XCTAssertThrowsError(try rig.flow.closeStep())
        try rig.slots.clearPin()
        try rig.flow.closeStep()
        try rig.reach(.published, owner: rig.second)
        XCTAssertThrowsError(try rig.flow.closeStep())
        XCTAssertTrue(rig.flow.worker?.principal == rig.second)
    }
}

extension Auth35LogoutTests {
    func testColdLostTerminalReply() async throws {
        let rig = try await Auth34Rig(self)
        let intent = try terminal(rig)
        rig.journal.loseReply = true
        XCTAssertThrowsError(try rig.flow.closeStep())
        rig.journal.loseReply = false
        let exact = Auth34Record.closed(intent.operation)
        XCTAssertTrue(try rig.journal.read() == exact)
        let calls = rig.journal.calls
        try rig.restart()
        XCTAssertTrue(rig.flow.phase == .signedOut && rig.flow.attempt == nil)
        XCTAssertThrowsError(try rig.flow.recheckClosed())
        XCTAssertThrowsError(try rig.flow.closeStep(matching: intent.operation))
        XCTAssertTrue(rig.flow.phase == .signedOut)
        rig.journal.durable = .closed(UUID())
        try assertColdRefusal(rig)
        rig.journal.durable = nil
        try assertColdRefusal(rig)
        rig.journal.durable = exact
        rig.slots.cleanupPending = true
        try assertColdRefusal(rig)
        rig.slots.cleanupPending = false
        let session = try Auth34SDKFixture.session(subject: rig.first.subject, generation: UUID())
        try rig.slots.replaceSDK(Auth34Pair(stamp: intent.stamp, session: session))
        rig.slots.sdk = nil
        try assertColdRefusal(rig)
        XCTAssertTrue(try rig.slots.readPin() != nil)
        XCTAssertTrue(calls == rig.journal.calls && rig.slots.removals == [1, 1, 1])
    }

    private func assertColdRefusal(_ rig: Auth34Rig) throws {
        try rig.restart()
        XCTAssertTrue(rig.flow.phase == .blocked && rig.flow.attempt == nil)
        XCTAssertThrowsError(try rig.flow.recheckClosed())
        XCTAssertThrowsError(try rig.flow.begin(.apple))
        rig.flow.assertUnopened()
    }
}
