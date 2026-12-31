import Foundation
@testable import SleepParalysisCompanion
import XCTest

/// The adapter only accepts the original receipt and enters the existing flow once.
@MainActor
final class Auth35RemoteLocalBridge: LocalAccountDataRemoving {
    let gateway: Auth35RemoteGateway
    let scope: Auth35RemoteScope
    let rig: Auth34Rig
    let intent: Auth34Intent
    let ticket: Auth34Ticket

    init(
        gateway: Auth35RemoteGateway,
        scope: Auth35RemoteScope,
        rig: Auth34Rig,
        intent: Auth34Intent,
        ticket: Auth34Ticket
    ) {
        self.gateway = gateway
        self.scope = scope
        self.rig = rig
        self.intent = intent
        self.ticket = ticket
    }

    nonisolated func deleteAllLocalData() async throws {
        try await applyReceipt()
    }

    @MainActor private func applyReceipt() async throws {
        guard await gateway.hasReceipt(scope), scope.user == intent.stamp.principal.subject,
              scope.generation == intent.stamp.generation,
              (scope.provider == .google && intent.stamp.provider == .google) ||
              (scope.provider == .apple && intent.stamp.provider == .apple)
        else { throw DeletionError.wrongAccount }
        try Task.checkCancellation()
        if rig.flow.phase == .published {
            guard rig.flow.isCurrent(ticket) else { throw DeletionError.wrongAccount }
            rig.journal.remoteReceipt = Auth35Receipt(request: scope.request, intent: intent)
            try rig.flow.startRemoval(ticket, request: scope.request, remote: true)
        }
        if rig.flow.phase == .closing {
            guard rig.journal.plan?.intent == intent, rig.journal.plan?.scope == .remote(scope.request) else {
                throw DeletionError.wrongAccount
            }
        }
        for _ in 0 ..< 40 where rig.flow.phase == .closing {
            do {
                try rig.flow.closeStep(matching: intent.operation)
            } catch Auth34Failure.interrupted {
                continue
            }
        }
        guard rig.flow.phase == .signedOut, try rig.journal.read() == .closed(intent.operation) else {
            throw DeletionError.localCleanupFailed
        }
    }
}

final class Auth35RemoteIntegrationTests: XCTestCase {
    @MainActor
    func testVerifiedRemoteReceiptEntersExactOwnerRemovalAndPreservesSibling() async throws {
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        let retained = try rig.fixture.base.observe(.beta)
        let journalDirectory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: journalDirectory, withIntermediateDirectories: false)
        try Auth32Files.protect(journalDirectory, as: .complete)
        let directoryIdentity = try Auth32Identity(journalDirectory, directory: true)
        addTeardownBlock {
            guard try Auth32Identity(journalDirectory, directory: true) == directoryIdentity else {
                throw Auth32Error.unsafe
            }
            try FileManager.default.removeItem(at: journalDirectory)
        }
        rig.journal.removal = try Auth35LocalRemoval(
            parent: rig.fixture.base.parent,
            journalDirectory: journalDirectory
        )
        try rig.reach(.published)
        let ticket = try XCTUnwrap(rig.flow.worker)
        guard case let .presented(intent) = try rig.journal.read() else { throw Auth34Failure.missing }
        let request = UUID()
        let scope = Auth35RemoteScope(
            request: request,
            user: ticket.principal.subject,
            provider: .google,
            generation: ticket.generation
        )
        let session = AuthenticationSessionMaterial(
            userID: scope.user,
            provider: scope.provider,
            accessToken: ticket.session.accessToken,
            refreshToken: ticket.session.refreshToken,
            expiresAt: Date(timeIntervalSince1970: ticket.session.expiresAt)
        )
        let proof = RecentReauthentication(
            userID: scope.user,
            provider: scope.provider,
            authenticatedAt: Phase1BFixture.now
        )
        let gateway = Auth35RemoteGateway(scope: scope, credential: session.accessToken)
        let local = Auth35RemoteLocalBridge(gateway: gateway, scope: scope, rig: rig, intent: intent, ticket: ticket)
        let coordinator = AccountDeletionCoordinator(
            remote: gateway,
            localDeletion: local,
            sessionSignOut: Auth35RemoteSession(gateway: gateway),
            identifier: FixedIdentifierGenerator(value: request),
            clock: FixedClock(value: Phase1BFixture.now)
        )
        await XCTAssertThrowsErrorAsync { try await local.deleteAllLocalData() }
        XCTAssertEqual(rig.flow.phase, .published)
        rig.journal.failed = .exports
        await XCTAssertThrowsErrorAsync {
            try await coordinator.deleteAccount(session: session, reauthentication: proof, removeLocalData: true)
        }
        XCTAssertTrue(rig.flow.phase == .closing)
        XCTAssertTrue(FileManager.default.fileExists(atPath: rig.fixture.base.site(.alpha).url.path))
        rig.journal.failed = nil
        try rig.restart()
        XCTAssertThrowsError(try rig.flow.recover())
        try rig.flow.resumeClosing()
        let resumed = AccountDeletionCoordinator(
            remote: gateway,
            localDeletion: local,
            sessionSignOut: Auth35RemoteSession(gateway: gateway),
            identifier: FixedIdentifierGenerator(value: request),
            clock: FixedClock(value: Phase1BFixture.now)
        )
        try await resumed.deleteAccount(session: session, reauthentication: proof, removeLocalData: true)
        let sessions = await gateway.sessionRetirements
        XCTAssertEqual(sessions, 1)
        XCTAssertEqual(rig.flow.phase, .signedOut)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rig.fixture.base.site(.alpha).root.path))
        XCTAssertTrue(try rig.fixture.base.observe(.beta) == retained)
        let count = await gateway.remoteExecutions
        XCTAssertEqual(count, 1)
        try rig.restart()
        try rig.reach(.published, owner: rig.second)
        XCTAssertTrue(try rig.fixture.base.observe(.beta) == retained)
        let receipt = rig.journal.remoteReceipt
        await XCTAssertThrowsErrorAsync { try await local.deleteAllLocalData() }
        XCTAssertTrue(rig.journal.remoteReceipt == receipt && rig.flow.worker?.principal == rig.second)
    }
}
