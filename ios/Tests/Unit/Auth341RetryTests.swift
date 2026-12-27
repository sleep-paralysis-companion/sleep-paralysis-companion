import Foundation
import XCTest

final class Auth341RetryTests: XCTestCase {
    @MainActor
    func testReplacedProvisionalPairReturnsToChooser() async throws {
        try await assertRejectedAttemptCanRetry(revoke: false)
    }

    @MainActor
    func testRevokedProvisionalNamespaceReturnsToChooser() async throws {
        try await assertRejectedAttemptCanRetry(revoke: true)
    }

    @MainActor
    private func assertRejectedAttemptCanRetry(revoke: Bool) async throws {
        let rig = try await Auth34Rig(self)
        let flow = rig.flow
        defer { try? flow.shutdown() }
        let original = try rig.images()
        let receipt = try rig.journal.read()
        let (id, sandbox) = try flow.review(rig.second)
        try flow.inspect(id, evidence: .existing(rig.second))
        if revoke {
            sandbox.revoke()
        } else {
            let replacement = try Auth34SDKFixture.session(subject: rig.second.subject, generation: UUID())
            try sandbox.store(key: Auth34SDKStorage.key, value: JSONEncoder().encode(replacement))
        }
        XCTAssertThrowsError(try flow.consent(id))
        XCTAssertTrue(sandbox.disposed)
        XCTAssertTrue(try rig.journal.read() == receipt)
        try rig.slots.requireEmpty()
        flow.assertUnopened()
        XCTAssertTrue(try rig.images() == original)
        do {
            let (fresh, freshStorage) = try flow.begin(.apple)
            XCTAssertFalse(fresh == id)
            XCTAssertTrue(flow.phase == .provider && !freshStorage.disposed)
            XCTAssertThrowsError(try flow.advance(id))
            flow.exit(.cancel, id: fresh)
            let (retry, _) = try flow.review(rig.first, provider: .apple)
            try flow.inspect(retry, evidence: .existing(rig.first))
            flow.assertUnopened()
            XCTAssertTrue(try rig.images() == original)
            try flow.consent(retry)
            try flow.finish(retry)
            XCTAssertTrue(flow.visible?.binding.principal == rig.first)
            XCTAssertTrue(flow.publications == 1 && flow.admissions == 1 && flow.activations == 1)
            XCTAssertTrue(try rig.images() == original)
        } catch {
            XCTFail("A safely closed attempt should permit a fresh provider choice")
        }
    }

    @MainActor
    func testReservationWriteLossAndLostReplyHaveDifferentRecovery() async throws {
        for lostReply in [false, true] {
            let rig = try await Auth34Rig(self)
            let flow = rig.flow
            defer { try? flow.shutdown() }
            let before = try rig.images()
            let (id, sandbox) = try flow.review(rig.second)
            try flow.inspect(id, evidence: .existing(rig.second))
            rig.journal.dropWrite = !lostReply
            rig.journal.loseReply = lostReply
            XCTAssertThrowsError(try flow.consent(id))
            rig.journal.dropWrite = false
            rig.journal.loseReply = false
            XCTAssertTrue(sandbox.disposed)
            flow.assertUnopened()
            try rig.slots.requireEmpty()
            XCTAssertTrue(try rig.images() == before)
            if lostReply {
                XCTAssertTrue(flow.phase == .blocked)
                XCTAssertThrowsError(try flow.recheckClosed())
                XCTAssertThrowsError(try flow.begin(.apple).1.revoke())
                try flow.abandonReservation(matching: rig.second)
                while flow.phase == .closing {
                    try flow.closeStep()
                }
            }
            XCTAssertTrue(flow.phase == .signedOut)
            let (fresh, freshStorage) = try flow.begin(.apple)
            XCTAssertFalse(fresh == id)
            XCTAssertThrowsError(try flow.returned(id, project: rig.second.project, session: nil))
            flow.exit(.cancel, id: fresh)
            XCTAssertTrue(freshStorage.disposed)
            XCTAssertTrue(try rig.images() == before)
        }
    }

    @MainActor
    func testExplicitRecheckAfterUnlockRejectsUnsafeInstallation() async throws {
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        let before = try rig.images()
        let original = try rig.journal.read()
        rig.slots.locked = true
        try rig.restart()
        XCTAssertTrue(rig.flow.phase == .blocked)
        XCTAssertThrowsError(try rig.flow.recheckClosed())
        rig.slots.locked = false
        rig.slots.legacy = true
        XCTAssertThrowsError(try rig.flow.recheckClosed())
        rig.slots.legacy = false
        rig.slots.cleanupPending = true
        XCTAssertThrowsError(try rig.flow.recheckClosed())
        rig.slots.cleanupPending = false
        rig.journal.durable = nil
        XCTAssertThrowsError(try rig.flow.recheckClosed())
        rig.journal.durable = original
        let stamp = Auth34Stamp(principal: rig.first, provider: .google, generation: UUID())
        let session = try Auth34SDKFixture.session(subject: rig.first.subject, generation: UUID())
        rig.slots.sdk = Auth34Pair(stamp: stamp, session: session)
        XCTAssertThrowsError(try rig.flow.recheckClosed())
        rig.slots.sdk = nil
        try rig.flow.recheckClosed()
        XCTAssertTrue(rig.flow.phase == .signedOut)
        rig.flow.assertUnopened()
        XCTAssertTrue(try rig.images() == before)
    }

    @MainActor
    func testReplacementReceiptDoesNotReopenFailedAttempt() async throws {
        let rig = try await Auth34Rig(self)
        let flow = rig.flow
        defer { try? flow.shutdown() }
        let before = try rig.images()
        let (id, sandbox) = try flow.review(rig.second)
        try flow.inspect(id, evidence: .existing(rig.second))
        rig.journal.durable = .closed(UUID())
        XCTAssertThrowsError(try flow.consent(id))
        XCTAssertTrue(sandbox.disposed && flow.phase == .blocked)
        XCTAssertThrowsError(try flow.recheckClosed())
        XCTAssertThrowsError(try flow.begin(.apple).1.revoke())
        try rig.slots.requireEmpty()
        flow.assertUnopened()
        XCTAssertTrue(try rig.images() == before)
    }

    @MainActor
    func testReplacementReceiptWhileBlockedDoesNotPermitRecheck() async throws {
        let rig = try await Auth34Rig(self)
        let flow = rig.flow
        defer { try? flow.shutdown() }
        let (id, sandbox) = try flow.review(rig.second)
        try flow.inspect(id, evidence: .existing(rig.second))
        rig.slots.locked = true
        XCTAssertThrowsError(try flow.consent(id))
        XCTAssertTrue(sandbox.disposed && flow.phase == .blocked)
        rig.slots.locked = false
        rig.journal.durable = .closed(UUID())
        XCTAssertThrowsError(try flow.recheckClosed())
        XCTAssertThrowsError(try flow.begin(.apple).1.revoke())
        flow.assertUnopened()
    }

    @MainActor
    func testProviderFailureAndLateReturnThenExplicitASelection() async throws {
        let rig = try await Auth34Rig(self)
        let flow = rig.flow
        defer { try? flow.shutdown() }
        let before = try rig.images()
        let (id, sandbox) = try flow.begin(.google)
        XCTAssertThrowsError(try flow.begin(.apple).1.revoke())
        try flow.returned(id, project: rig.second.project, session: nil)
        XCTAssertTrue(sandbox.disposed && flow.phase == .signedOut)
        let late = try Auth34SDKFixture.session(subject: rig.second.subject, generation: UUID())
        XCTAssertThrowsError(try flow.returned(id, project: rig.second.project, session: late))
        XCTAssertThrowsError(try sandbox.store(key: Auth34SDKStorage.key, value: JSONEncoder().encode(late)))
        flow.assertUnopened()
        XCTAssertTrue(try rig.images() == before)
        let (fresh, _) = try flow.review(rig.first, provider: .apple)
        XCTAssertFalse(fresh == id)
        try flow.inspect(fresh, evidence: .existing(rig.first))
        XCTAssertTrue(try rig.images() == before)
        flow.assertUnopened()
        try flow.consent(fresh)
        try flow.finish(fresh)
        XCTAssertTrue(flow.visible?.binding.principal == rig.first)
        XCTAssertTrue(flow.publications == 1 && flow.admissions == 1 && flow.activations == 1)
        XCTAssertTrue(try rig.images() == before)
    }
}
