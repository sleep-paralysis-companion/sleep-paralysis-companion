import Foundation
@testable import SleepParalysisCompanion
import Supabase
import XCTest

@MainActor
final class Auth35IntegrationTests: XCTestCase {
    func testRoundTripsAfterLostRepliesInBothRegistryFormats() async throws {
        for forward in [false, true] {
            for reverse in [false, true] {
                let rig = try await Auth34Rig(self, forward: forward)
                defer { try? rig.flow.shutdown() }
                let first = reverse ? rig.second : rig.first
                let other = reverse ? rig.first : rig.second
                try rig.reach(.published, owner: first)
                let ticket = try XCTUnwrap(rig.flow.worker)
                let snapshot = try XCTUnwrap(rig.flow.visible)
                let before = try rig.images()
                XCTAssertTrue(snapshot.completedSetup == reverse)
                XCTAssertTrue(snapshot.checkIns[rig.fixture.checkIn]?.note == nil)
                try rig.flow.startClosing()
                XCTAssertThrowsError(try rig.flow.startClosing())
                XCTAssertThrowsError(try Auth34Flow(parent: rig.fixture.base.parent, vault: Auth34Vault()))
                let plan = try XCTUnwrap(rig.journal.plan)
                for effect in Auth34Effect.allCases {
                    rig.journal.failed = effect
                    XCTAssertThrowsError(try rig.flow.closeStep())
                    rig.journal.failed = nil
                    rig.journal.lost = effect
                    XCTAssertThrowsError(try rig.flow.closeStep())
                    rig.journal.lost = nil
                    try rig.restart()
                    try rig.flow.resumeClosing()
                    try rig.flow.closeStep()
                    XCTAssertTrue(rig.journal.calls[plan.intent.operation]?[effect] == 2)
                    XCTAssertTrue(rig.journal.completions[plan.intent.operation]?[effect] == 1)
                }
                while rig.flow.phase == .closing {
                    try rig.flow.closeStep()
                }
                let (attempt, _) = try rig.flow.review(other)
                try rig.flow.inspect(attempt, evidence: .existing(other))
                rig.flow.exit(.cancel, id: attempt)
                XCTAssertTrue(try rig.images() == before)
                try rig.reach(.published, owner: other)
                let otherView = try XCTUnwrap(rig.flow.visible)
                XCTAssertTrue(otherView.binding.profile == snapshot.binding.profile)
                XCTAssertTrue(otherView.binding.root != snapshot.binding.root)
                XCTAssertTrue(otherView.completedSetup != snapshot.completedSetup)
                XCTAssertFalse(rig.flow.isCurrent(ticket))
                try rig.flow.close()
                try rig.restart()
                try rig.reach(.published, owner: first)
                XCTAssertTrue(rig.flow.visible?.checkIns == snapshot.checkIns)
                XCTAssertTrue(rig.flow.visible?.completedSetup == snapshot.completedSetup)
                XCTAssertTrue(rig.flow.worker?.generation != ticket.generation)
                XCTAssertTrue(try rig.images() == before)
            }
        }
    }

    func testLateSendAfterReturnPreservesFrozenRequestAndNewerEdit() async throws {
        for outcome in 0 ..< 3 {
            let rig = try await Auth34Rig(self)
            let wire = try Auth34WorkerWire(reject: false)
            let gate = Auth34SDKGate()
            defer {
                gate.release()
                wire.dispose()
                try? rig.flow.shutdown()
            }
            let session = try XCTUnwrap(wire.client.auth.currentSession)
            try rig.flow.publish(rig.first, session: session)
            let ticket = try XCTUnwrap(rig.flow.worker)
            let images = try rig.images()
            let transport = Auth34WorkerTransport(client: wire.client) { request in
                let dto = try wire.receipts.validate(request)
                let response = try await wire.receipts.settle(dto, response: wire.respond(request))
                try await gate.park()
                if outcome == 1 {
                    throw Auth34Failure.interrupted
                }
                return response
            }
            let pending = Task {
                await rig.flow.replay(Auth3Owner.scheduleID, ticket: ticket, transport: transport)
            }
            do {
                try await gate.waitForEntry()
                try rig.flow.close()
                try wire.install(.beta)
                try rig.flow.publish(rig.second, session: XCTUnwrap(wire.client.auth.currentSession))
                XCTAssertFalse(rig.flow.isCurrent(ticket))
                try rig.flow.close()
                try wire.install(.alpha)
                try rig.flow.publish(rig.first, session: session)
                if outcome == 2 {
                    pending.cancel()
                }
            } catch {
                gate.release()
                _ = await pending.value
                throw error
            }
            gate.release()
            let result = await pending.value
            XCTAssertNil(result)
            XCTAssertTrue(wire.receipts.sends == 1 && wire.receipts.applied)
            XCTAssertTrue(try rig.images() == images)
            XCTAssertTrue(rig.flow.worker?.generation != ticket.generation)
            XCTAssertTrue(rig.flow.worker?.principal == rig.first)
        }
    }
}

extension Auth35IntegrationTests {
    func testScopedIdentifiersAndOldCallbackCannotAdvanceReplacement() async throws {
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        try rig.reach(.published)
        let binding = try XCTUnwrap(rig.flow.visible?.binding)
        let other = try XCTUnwrap(UUID(uuidString: rig.fixture.base.site(.beta).root.lastPathComponent))
        typealias External = Auth34JournalFixture.ExternalID
        let local = Auth3Owner.scheduleID
        for kind in [Auth34JournalFixture.ExternalKind.alarm, .reminder, .playback, .activity] {
            for root in [binding.root, other] {
                rig.journal.external.insert(External(root: root, generation: 1, localID: local, kind: kind))
            }
        }
        try rig.flow.startClosing()
        let operation = try XCTUnwrap(rig.journal.plan?.intent.operation)
        while rig.flow.phase == .closing {
            try rig.flow.closeStep(matching: operation)
        }
        XCTAssertTrue(rig.journal.external.count == 4 && rig.journal.external.allSatisfy { $0.root == other })
        try rig.reach(.published, owner: rig.second)
        try rig.flow.startClosing()
        let record = try rig.journal.read()
        XCTAssertThrowsError(try rig.flow.closeStep(matching: operation))
        XCTAssertTrue(try rig.journal.read() == record)
        XCTAssertTrue(rig.journal.external.count == 4)
    }

    func testUnprovenCleanupAndChangedCredentialBlockAllEffects() async throws {
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        let prior = try rig.journal.read()
        try rig.reach(.published)
        let old = try XCTUnwrap(rig.flow.worker)
        XCTAssertThrowsError(try rig.flow.startRemoval(old, request: UUID(), remote: true))
        try rig.flow.startClosing()
        let closing = try rig.journal.read()
        let sdk = try XCTUnwrap(rig.slots.sdk)
        let different = try Auth34SDKFixture.session(subject: old.principal.subject, generation: UUID())
        rig.slots.sdk = Auth34Pair(stamp: sdk.stamp, session: different)
        XCTAssertThrowsError(try rig.flow.closeStep())
        rig.slots.sdk = sdk
        for fault in 0 ..< 4 {
            rig.slots.legacy = fault == 0
            rig.slots.locked = fault == 1
            rig.slots.corrupt = fault == 2
            rig.slots.cleanupPending = fault == 3
            XCTAssertThrowsError(try rig.flow.closeStep())
        }
        rig.slots.cleanupPending = false
        rig.journal.durable = nil
        XCTAssertThrowsError(try rig.flow.closeStep())
        rig.journal.durable = prior
        try rig.restart()
        XCTAssertThrowsError(try rig.flow.recheckClosed())
        XCTAssertThrowsError(try rig.flow.resumeClosing())
        XCTAssertTrue(rig.journal.calls.isEmpty)
        rig.journal.durable = closing
        try rig.flow.resumeClosing()
        rig.slots.now = sdk.session.expiresAt
        while rig.flow.phase == .closing {
            try rig.flow.closeStep()
        }
        try rig.slots.requireEmpty()
    }
}
