import Foundation
@testable import SleepParalysisCompanion
import XCTest

final class Auth35RemoteTests: XCTestCase {
    private struct Fixture {
        let gateway: Auth35RemoteGateway
        let actor: AccountDeletionCoordinator
        let session: AuthenticationSessionMaterial
        let proof: RecentReauthentication
        let scope: Auth35RemoteScope
    }

    private func setup() -> Fixture {
        let session = Phase1BFixture.session()
        let scope = Auth35RemoteScope(
            request: UUID(), user: session.userID, provider: session.provider, generation: UUID()
        )
        let gateway = Auth35RemoteGateway(scope: scope, credential: session.accessToken)
        let proof = RecentReauthentication(
            userID: session.userID, provider: session.provider, authenticatedAt: Phase1BFixture.now
        )
        return Fixture(
            gateway: gateway,
            actor: coordinator(gateway, scope: scope),
            session: session,
            proof: proof,
            scope: scope
        )
    }

    private func coordinator(_ gateway: Auth35RemoteGateway, scope: Auth35RemoteScope) -> AccountDeletionCoordinator {
        AccountDeletionCoordinator(
            remote: gateway,
            localDeletion: Auth35RemoteLocal(gateway: gateway),
            sessionSignOut: Auth35RemoteSession(gateway: gateway),
            identifier: FixedIdentifierGenerator(value: scope.request),
            clock: FixedClock(value: Phase1BFixture.now)
        )
    }

    func testNewDeletionRequiresMatchingRecentProof() async {
        let fixture = setup()
        let gateway = fixture.gateway
        let actor = fixture.actor
        let session = fixture.session
        let proofs = [
            RecentReauthentication(userID: UUID(), provider: session.provider, authenticatedAt: Phase1BFixture.now),
            RecentReauthentication(userID: session.userID, provider: .google, authenticatedAt: Phase1BFixture.now),
            RecentReauthentication(
                userID: session.userID,
                provider: session.provider,
                authenticatedAt: Phase1BFixture.now.addingTimeInterval(-301)
            ),
        ]
        for proof in proofs {
            await XCTAssertThrowsErrorAsync {
                try await actor.deleteAccount(session: session, reauthentication: proof, removeLocalData: true)
            }
        }
        let calls = await gateway.calls
        let removals = await gateway.localRemovals
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(removals, 0)
    }

    func testLostReplyAndLocalFailureReuseReceiptAcrossReconstruction() async throws {
        let fixture = setup()
        let gateway = fixture.gateway
        let first = fixture.actor
        let session = fixture.session
        let proof = fixture.proof
        let scope = fixture.scope
        await gateway.configure(fault: .lostReply)
        await XCTAssertThrowsErrorAsync {
            try await first.deleteAccount(session: session, reauthentication: proof, removeLocalData: true)
        }
        var remote = await gateway.remoteExecutions
        var local = await gateway.localRemovals
        XCTAssertEqual(remote, 1)
        XCTAssertEqual(local, 0)
        await gateway.configure(fault: .none)
        await gateway.configure(failLocal: true)
        await XCTAssertThrowsErrorAsync {
            try await first.deleteAccount(session: session, reauthentication: proof, removeLocalData: true)
        }
        let second = coordinator(gateway, scope: scope)
        let expired = RecentReauthentication(
            userID: session.userID,
            provider: session.provider,
            authenticatedAt: Phase1BFixture.now.addingTimeInterval(-301)
        )
        await XCTAssertThrowsErrorAsync {
            try await second.deleteAccount(session: session, reauthentication: expired, removeLocalData: true)
        }
        await gateway.configure(failLocal: false)
        try await second.deleteAccount(session: session, reauthentication: proof, removeLocalData: true)
        remote = await gateway.remoteExecutions
        local = await gateway.localRemovals
        XCTAssertEqual(remote, 1)
        XCTAssertEqual(local, 1)
    }

    func testRejectAndReplacementNeverTriggerLocalEffects() async throws {
        for fault: Auth35RemoteGateway.Fault in [.reject, .mismatchedResponse, .recoverable] {
            let fixture = setup()
            let gateway = fixture.gateway
            let actor = fixture.actor
            let session = fixture.session
            let proof = fixture.proof
            await gateway.configure(fault: fault)
            await XCTAssertThrowsErrorAsync {
                try await actor.deleteAccount(session: session, reauthentication: proof, removeLocalData: true)
            }
            let sessions = await gateway.sessionRetirements
            let local = await gateway.localRemovals
            XCTAssertEqual(sessions, 0)
            XCTAssertEqual(local, 0)
        }
        let fixture = setup()
        let gateway = fixture.gateway
        let actor = fixture.actor
        let session = fixture.session
        let proof = fixture.proof
        let gate = Auth34SDKGate()
        addTeardownBlock { gate.release() }
        await gateway.configure(gate: gate)
        let task = Task {
            try await actor.deleteAccount(session: session, reauthentication: proof, removeLocalData: true)
        }
        try await gate.waitForEntry()
        await gateway.replaceGeneration()
        gate.release()
        guard case .failure = await task.result else { return XCTFail("Stale request must fail.") }
        let remote = await gateway.remoteExecutions
        let local = await gateway.localRemovals
        XCTAssertEqual(remote, 0)
        XCTAssertEqual(local, 0)
    }

    func testConcurrentDeletionCannotExecuteTwice() async throws {
        let fixture = setup()
        let gateway = fixture.gateway
        let actor = fixture.actor
        let session = fixture.session
        let proof = fixture.proof
        let gate = Auth34SDKGate()
        addTeardownBlock { gate.release() }
        await gateway.configure(gate: gate)
        let first = Task {
            try await actor.deleteAccount(session: session, reauthentication: proof, removeLocalData: true)
        }
        try await gate.waitForEntry()
        await XCTAssertThrowsErrorAsync {
            try await actor.deleteAccount(session: session, reauthentication: proof, removeLocalData: true)
        }
        gate.release()
        try await first.value
        let remote = await gateway.remoteExecutions
        let local = await gateway.localRemovals
        XCTAssertEqual(remote, 1)
        XCTAssertEqual(local, 1)
    }

    func testRequestAndRetryCapabilityCannotBeRetargeted() async {
        let fixture = setup()
        let gateway = fixture.gateway
        let session = fixture.session
        let scope = fixture.scope
        await gateway.configure(fault: .recoverable)
        await XCTAssertThrowsErrorAsync {
            _ = try await gateway.deleteAccount(
                requestID: scope.request,
                accessToken: session.accessToken,
                retryToken: nil
            )
        }
        await XCTAssertThrowsErrorAsync {
            _ = try await gateway.deleteAccount(requestID: UUID(), accessToken: session.accessToken, retryToken: nil)
        }
        await XCTAssertThrowsErrorAsync {
            _ = try await gateway.deleteAccount(
                requestID: scope.request,
                accessToken: session.accessToken,
                retryToken: "wrong"
            )
        }
        let remote = await gateway.remoteExecutions
        XCTAssertEqual(remote, 0)
    }
}
