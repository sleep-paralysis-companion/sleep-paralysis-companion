import Foundation
import Supabase
import XCTest

final class Auth34FlowTests: XCTestCase {
    @MainActor
    func testMistakenGoogleReturnAndTwoSceneExclusion() async throws {
        let rig = try await Auth34Rig(self)
        let flow = rig.flow
        defer { try? flow.shutdown() }
        let original = try rig.images()
        for reason in Auth34Exit.allCases {
            let (id, sandbox) = try flow.begin(.google)
            XCTAssertThrowsError(try flow.begin(.apple).1.revoke())
            flow.exit(.background, id: id)
            XCTAssertTrue(flow.phase == .provider && !sandbox.disposed)
            let value = try Auth34SDKFixture.session(subject: rig.second.subject, generation: UUID())
            try sandbox.store(key: Auth34SDKStorage.key, value: JSONEncoder().encode(value))
            try flow.returned(id, project: rig.second.project, session: value)
            XCTAssertThrowsError(try flow.returned(id, project: rig.second.project, session: nil))
            XCTAssertThrowsError(try flow.consent(id))
            if reason == .chooseAgain {
                try flow.inspect(id, evidence: .existing(rig.second))
            }
            flow.exit(reason, id: id)
            XCTAssertTrue(sandbox.disposed && flow.phase == .signedOut)
            XCTAssertThrowsError(try flow.returned(id, project: rig.second.project, session: value))
            flow.assertUnopened()
            try rig.slots.requireEmpty()
            XCTAssertTrue(try rig.images() == original)
        }
        try rig.reach(.published)
        XCTAssertTrue(flow.visible?.binding.principal == rig.first)
        XCTAssertTrue(flow.publications == 1 && flow.admissions == 1 && flow.activations == 1)
        XCTAssertTrue(try rig.images() == original)
    }

    @MainActor
    func testEvidenceCannotClaimOrDiscoverByEmailOrSubjectAlone() async throws {
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        let original = try rig.images()
        let otherProject = Auth32Principal(project: UUID(), subject: rig.first.subject)
        let absent = Auth32Principal(project: rig.first.project, subject: UUID())
        let cases: [Auth34Evidence] = [
            .unknown, .partial, .offline, .empty, .timeout, .conflict, .deleted, .denied, .unsupported, .guest,
            .formerOwner, .converting, .stale, .confirmedNew, .existing(rig.second), .existing(otherProject),
            .existing(absent),
        ]
        for evidence in cases {
            let (id, sandbox) = try rig.flow.review(evidence == .existing(absent) ? absent : rig.first)
            XCTAssertThrowsError(try rig.flow.inspect(id, evidence: evidence))
            XCTAssertTrue(sandbox.disposed && rig.flow.phase == .signedOut)
            rig.flow.assertUnopened()
            try rig.slots.requireEmpty()
            XCTAssertTrue(try rig.images() == original)
            XCTAssertTrue(rig.journal.completed.isEmpty)
        }
        let (foreign, _) = try rig.flow.review(otherProject)
        XCTAssertThrowsError(try rig.flow.inspect(foreign, evidence: .existing(rig.first)))
        rig.flow.assertUnopened()
        let (id, _) = try rig.flow.review(rig.first, provider: .apple)
        try rig.flow.inspect(id, evidence: .existing(rig.first))
        try rig.flow.consent(id)
        try rig.flow.finish(id)
        XCTAssertTrue(rig.slots.identity?.stamp.provider == .apple)
        XCTAssertTrue(rig.flow.visible?.binding.principal == rig.first)
    }

    @MainActor
    func testBothDirectionsBeforeAndAfterInterruptedForward() async throws {
        for forward in [false, true] {
            let rig = try await Auth34Rig(self, forward: forward)
            defer { try? rig.flow.shutdown() }
            let original = try rig.images()
            XCTAssertFalse(original[0] == original[1])
            var previous: [Auth32Principal: Auth34Ticket] = [:]
            var oldAttempts: [UUID] = []
            for owner in [rig.first, rig.second, rig.first, rig.second] {
                let (id, storage) = try rig.flow.review(owner)
                try rig.flow.inspect(id, evidence: .existing(owner))
                try rig.flow.consent(id)
                XCTAssertTrue(storage.disposed)
                try rig.flow.finish(id)
                let ticket = try XCTUnwrap(rig.flow.worker)
                let visible = try XCTUnwrap(rig.flow.visible)
                XCTAssertTrue(visible.binding.principal == owner && ticket.principal == owner)
                XCTAssertTrue(visible.binding.generation == (forward && owner == rig.first ? 2 : 1))
                XCTAssertTrue(visible.completedSetup == (owner == rig.second))
                XCTAssertTrue(visible.checkIns[rig.fixture.checkIn]?.note == nil)
                XCTAssertTrue(visible.checkIns[rig.fixture.checkIn] != nil)
                XCTAssertThrowsError(try rig.flow.advance(id))
                for stale in oldAttempts {
                    XCTAssertThrowsError(try rig.flow.returned(stale, project: owner.project, session: ticket.session))
                    XCTAssertThrowsError(try rig.flow.advance(stale))
                    rig.flow.exit(.cancel, id: stale)
                }
                if let old = previous[owner] {
                    XCTAssertTrue(old.session.expiresAt == ticket.session.expiresAt)
                    XCTAssertFalse(old.generation == ticket.generation || rig.flow.isCurrent(old))
                    XCTAssertThrowsError(try old.coordinator.perform(.inspect, lease: old.lease))
                }
                XCTAssertTrue(rig.flow.isCurrent(ticket))
                previous[owner] = ticket
                oldAttempts.append(id)
                try rig.flow.close()
                try rig.slots.requireEmpty()
                XCTAssertTrue(try rig.images() == original)
                XCTAssertTrue(rig.flow.phase == .signedOut)
            }
            XCTAssertTrue(rig.flow.admissions == 4 && rig.flow.publications == 4)
            XCTAssertTrue(rig.journal.completed.count == 4)
        }
    }
}

extension Auth34FlowTests {
    @MainActor
    func testRealExchangeAcrossChooserAndSealedPublication() async throws {
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        let original = try rig.images()
        for owner in [rig.second, rig.first] {
            let (id, sandbox) = try rig.flow.begin(.google)
            let pair = try Auth34SDKFixture.session(subject: owner.subject, generation: UUID())
            let script = Auth34SDKScript([.exchange(pair)])
            let client = try Auth34SDKFixture.client(storage: sandbox, script: script)
            let session = try await Auth34SDKFixture.exchange(client)
            try rig.flow.returned(id, project: owner.project, session: session)
            let complete = await script.complete
            XCTAssertTrue(complete)
            rig.flow.assertUnopened()
            try rig.slots.requireEmpty()
            if owner == rig.second {
                rig.flow.exit(.chooseAgain, id: id)
            } else {
                try rig.flow.inspect(id, evidence: .existing(owner))
                try rig.flow.consent(id)
                try rig.flow.finish(id)
                XCTAssertTrue(rig.flow.worker?.session == pair && rig.flow.visible?.binding.principal == owner)
            }
            XCTAssertTrue(sandbox.disposed)
            XCTAssertTrue(try rig.images() == original)
        }
    }

    @MainActor
    func testReplacedPairAtFinalPublicationIsNotAdmitted() async throws {
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        try rig.reach(.committed)
        let id = try XCTUnwrap(rig.flow.attempt)
        let stamp = try XCTUnwrap(rig.slots.identity?.stamp)
        let displaced = try Auth34SDKFixture.session(subject: rig.first.subject, generation: UUID())
        rig.slots.sdk = Auth34Pair(stamp: stamp, session: displaced)
        rig.slots.identity = try Auth34Identity(stamp, session: displaced)
        XCTAssertThrowsError(try rig.flow.advance(id))
        rig.flow.assertSealed()
        XCTAssertTrue(rig.flow.publications == 0 && rig.flow.admissions == 0)
    }
}
