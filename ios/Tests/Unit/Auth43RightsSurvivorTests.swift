import Foundation
@testable import SleepParalysisCompanion
import XCTest

/// Exercises the existing synthetic rights boundary after reconstructing the flow.
@MainActor
final class Auth43RightsSurvivorTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try Auth33Files.create(url, policy: .complete)
        let identity = try Auth32Identity(url, directory: true)
        addTeardownBlock {
            guard try Auth32Identity(url, directory: true) == identity else { throw Auth32Error.unsafe }
            try FileManager.default.removeItem(at: url)
        }
        return url
    }

    private func finish(_ rig: Auth34Rig) throws {
        for _ in 0 ..< 40 where rig.flow.phase == .closing {
            do {
                try rig.flow.closeStep()
            } catch Auth34Failure.interrupted {
                try rig.restart()
                try rig.flow.resumeClosing()
            }
        }
        XCTAssertEqual(rig.flow.phase, .signedOut)
    }

    private func verifySurvivor(_ rig: Auth34Rig, owner: Auth3Owner, before: Auth3Observation, clip: Data) throws {
        try rig.restart()
        try rig.reach(.published, owner: rig.fixture.base.principal(owner))
        let ticket = try XCTUnwrap(rig.flow.worker)
        let after = try rig.fixture.base.observe(owner)
        XCTAssertTrue(after == before)
        for table in ["app_settings", "alarm_preferences", "submitted_checkins", "personal_audio_clip_metadata"] {
            XCTAssertFalse(try XCTUnwrap(after.tables[table]).isEmpty, "Missing survivor data in \(table)")
        }
        let clipURL = rig.fixture.base.site(owner).root.appendingPathComponent(Auth3Owner.clipID.uuidString)
        XCTAssertTrue(try Data(contentsOf: clipURL) == clip)
        XCTAssertTrue(
            try ticket.coordinator.perform(.read(rig.fixture.checkIn), lease: ticket.lease)?.isEmpty == true
        )
        _ = try ticket.coordinator.perform(.edit(rig.fixture.checkIn, "survivor edit"), lease: ticket.lease)
        XCTAssertTrue(
            try ticket.coordinator.perform(.read(rig.fixture.checkIn), lease: ticket.lease) == "survivor edit"
        )
        let exports = try Auth35Exports(parent: directory(), files: Auth35ExportFixture())
        rig.journal.exportDrain = exports
        try exports.register(ticket: ticket, binding: XCTUnwrap(rig.flow.visible?.binding), flow: rig.flow)
        let request = try exports.start(ticket: ticket, flow: rig.flow)
        let artifact = try exports.write(request, ticket: ticket, flow: rig.flow)
        XCTAssertTrue(try exports.finish(request, ticket: ticket, flow: rig.flow, artifact: artifact) == artifact
            .archiveURL)
        XCTAssertFalse(try Data(contentsOf: artifact.archiveURL).isEmpty)
        try rig.flow.close()
        XCTAssertFalse(FileManager.default.fileExists(atPath: artifact.archiveURL.path))
    }

    func testLocalRemovalReopensEachSurvivorWithDataAndExport() async throws {
        for target in [Auth3Owner.alpha, .beta] {
            let survivor: Auth3Owner = target == .alpha ? .beta : .alpha
            let rig = try await Auth34Rig(self)
            defer { try? rig.flow.shutdown() }
            let before = try rig.fixture.base.observe(survivor)
            let clipURL = rig.fixture.base.site(survivor).root.appendingPathComponent(Auth3Owner.clipID.uuidString)
            let clip = try Data(contentsOf: clipURL)
            rig.journal.removal = try Auth35LocalRemoval(parent: rig.fixture.base.parent, journalDirectory: directory())
            try rig.reach(.published, owner: rig.fixture.base.principal(target))
            let confirmation = try Auth43LocalConfirmation(
                rig: rig,
                ticket: XCTUnwrap(rig.flow.worker),
                request: UUID()
            )
            try confirmation.confirm(in: rig)
            try finish(rig)
            XCTAssertFalse(FileManager.default.fileExists(atPath: rig.fixture.base.site(target).root.path))
            try verifySurvivor(rig, owner: survivor, before: before, clip: clip)
        }
    }

    func testRemoteRemovalReopensEachSurvivorWithDataAndExport() async throws {
        for target in [Auth3Owner.alpha, .beta] {
            let survivor: Auth3Owner = target == .alpha ? .beta : .alpha
            let rig = try await Auth34Rig(self)
            defer { try? rig.flow.shutdown() }
            let before = try rig.fixture.base.observe(survivor)
            let clipURL = rig.fixture.base.site(survivor).root.appendingPathComponent(Auth3Owner.clipID.uuidString)
            let clip = try Data(contentsOf: clipURL)
            rig.journal.removal = try Auth35LocalRemoval(parent: rig.fixture.base.parent, journalDirectory: directory())
            try rig.reach(.published, owner: rig.fixture.base.principal(target))
            let ticket = try XCTUnwrap(rig.flow.worker)
            let request = UUID()
            let confirmation = try Auth43RemoteConfirmation(rig: rig, ticket: ticket, request: request)
            let scope = confirmation.scope
            let session = AuthenticationSessionMaterial(
                userID: scope.user,
                provider: scope.provider,
                accessToken: ticket.session.accessToken,
                refreshToken: ticket.session.refreshToken,
                expiresAt: Date(timeIntervalSince1970: ticket.session
                    .expiresAt)
            )
            let proof = RecentReauthentication(
                userID: scope.user,
                provider: scope.provider,
                authenticatedAt: Phase1BFixture.now
            )
            let gateway = confirmation.gateway
            try await confirmation.confirm(in: rig, session: session, proof: proof)
            let executions = await gateway.remoteExecutions
            XCTAssertEqual(executions, 1)
            XCTAssertFalse(FileManager.default.fileExists(atPath: rig.fixture.base.site(target).root.path))
            try verifySurvivor(rig, owner: survivor, before: before, clip: clip)
        }
    }
}

extension Auth43RightsSurvivorTests {
    func testRemoteLostReplyAndLocalFailureReuseOriginalRequestAcrossReconstruction() async throws {
        let session = Phase1BFixture.session()
        let scope = Auth35RemoteScope(
            request: UUID(),
            user: session.userID,
            provider: session.provider,
            generation: UUID()
        )
        let proof = RecentReauthentication(
            userID: session.userID,
            provider: session.provider,
            authenticatedAt: Phase1BFixture.now
        )
        let gateway = Auth35RemoteGateway(scope: scope, credential: session.accessToken)
        func coordinator() -> AccountDeletionCoordinator {
            AccountDeletionCoordinator(
                remote: gateway,
                localDeletion: Auth35RemoteLocal(gateway: gateway),
                sessionSignOut: Auth35RemoteSession(gateway: gateway),
                identifier: FixedIdentifierGenerator(value: scope.request),
                clock: FixedClock(value: Phase1BFixture.now)
            )
        }
        let first = coordinator()
        await gateway.configure(fault: .lostReply)
        await XCTAssertThrowsErrorAsync {
            try await first.deleteAccount(session: session, reauthentication: proof, removeLocalData: true)
        }
        let beforeLocal = await gateway.localRemovals
        let beforeSession = await gateway.sessionRetirements
        XCTAssertTrue(beforeLocal == 0 && beforeSession == 0)
        await gateway.configure(fault: .none)
        await gateway.configure(failLocal: true)
        await XCTAssertThrowsErrorAsync {
            try await first.deleteAccount(session: session, reauthentication: proof, removeLocalData: true)
        }
        await gateway.configure(failLocal: false)
        try await coordinator().deleteAccount(session: session, reauthentication: proof, removeLocalData: true)
        let executions = await gateway.remoteExecutions
        let sessions = await gateway.sessionRetirements
        let removals = await gateway.localRemovals
        XCTAssertTrue(executions == 1 && sessions == 1 && removals == 1)
    }

    nonisolated func testProviderGrantFailureIsSeparateFromAccountAndSessionOutcomes() async throws {
        let session = Phase1BFixture.session()
        let scope = Auth35RemoteScope(
            request: UUID(),
            user: session.userID,
            provider: session.provider,
            generation: UUID()
        )
        let gateway = Auth35RemoteGateway(scope: scope, credential: session.accessToken)
        let coordinator = AccountDeletionCoordinator(
            remote: gateway,
            localDeletion: Auth35RemoteLocal(gateway: gateway),
            sessionSignOut: Auth35RemoteSession(gateway: gateway),
            identifier: FixedIdentifierGenerator(value: scope.request),
            clock: FixedClock(value: Phase1BFixture.now)
        )
        let proof = RecentReauthentication(
            userID: session.userID,
            provider: session.provider,
            authenticatedAt: Phase1BFixture.now
        )
        try await coordinator.deleteAccount(session: session, reauthentication: proof, removeLocalData: false)
        let executions = await gateway.remoteExecutions
        let sessions = await gateway.sessionRetirements
        let removals = await gateway.localRemovals
        XCTAssertTrue(executions == 1 && sessions == 1 && removals == 0)

        // Provider grant revocation is a distinct authentication operation, not a deletion receipt.
        let keychain = LockedKeychain()
        let store = KeychainSessionStore(keychain: keychain)
        try store.writeIdentity(AuthenticationIdentityRecord(session: session))
        let authGateway = Auth43Provider(session: session)
        let authentication = AuthenticationCoordinator(
            challengeFactory: OAuthChallengeFactory(random: FixedSecureRandom(byte: 2)),
            gateway: authGateway,
            sessionStore: store
        )
        let result = try await authentication
            .signOut(providerRevocationCredential: .appleAuthorizationCode("synthetic"))
        XCTAssertTrue(result == .signedOutProviderGrantNotRevoked)
        XCTAssertNil(try store.readIdentity())
        let revocations = await authGateway.revokeCount
        let signOuts = await authGateway.signOutCount
        XCTAssertTrue(revocations == 1 && signOuts == 1)
    }
}

extension Auth43RightsSurvivorTests {
    func testLocalConfirmationRejectsMigratedRegistryBeforeSeal() async throws {
        let rig = try await Auth34Rig(self, forward: true)
        defer { try? rig.flow.shutdown() }
        rig.journal.removal = try Auth35LocalRemoval(parent: rig.fixture.base.parent, journalDirectory: directory())
        try rig.reach(.published)
        let ticket = try XCTUnwrap(rig.flow.worker)
        let confirmation = try Auth43LocalConfirmation(rig: rig, ticket: ticket, request: UUID())
        XCTAssertThrowsError(try confirmation.confirm(in: rig))
        XCTAssertTrue(rig.flow.isCurrent(ticket) && rig.journal.plan == nil)
        _ = try rig.flow.exportSnapshot(ticket)
    }

    func testRemoteConfirmationRejectsWrongProviderBeforeRemoteEffects() async throws {
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        rig.journal.removal = try Auth35LocalRemoval(parent: rig.fixture.base.parent, journalDirectory: directory())
        try rig.reach(.published)
        let ticket = try XCTUnwrap(rig.flow.worker)
        let confirmation = try Auth43RemoteConfirmation(rig: rig, ticket: ticket, request: UUID())
        let scope = confirmation.scope
        let session = AuthenticationSessionMaterial(
            userID: scope.user,
            provider: scope.provider,
            accessToken: ticket.session.accessToken,
            refreshToken: ticket.session.refreshToken,
            expiresAt: Date(timeIntervalSince1970: ticket.session.expiresAt)
        )
        let wrongProof = RecentReauthentication(
            userID: scope.user,
            provider: .apple,
            authenticatedAt: Phase1BFixture.now
        )
        let gateway = confirmation.gateway
        await XCTAssertThrowsErrorAsync {
            try await confirmation.confirm(in: rig, session: session, proof: wrongProof)
        }
        let calls = await gateway.calls
        XCTAssertTrue(calls == 0 && rig.flow.isCurrent(ticket) && rig.journal.plan == nil)
    }
}

private actor Auth43Provider: AuthenticationGateway {
    let identity: AuthenticationIdentityRecord
    private(set) var revokeCount = 0
    private(set) var signOutCount = 0

    init(session: AuthenticationSessionMaterial) {
        identity = AuthenticationIdentityRecord(session: session)
    }

    func exchange(
        credential _: NativeIdentityCredential, challenge _: OAuthChallenge
    ) async throws -> AuthenticationSessionMaterial {
        throw AuthenticationError.invalidState
    }

    func refresh(_: AuthenticationSessionMaterial) async throws -> AuthenticationSessionMaterial {
        throw AuthenticationError.invalidState
    }

    func revokeProviderGrant(_ request: ProviderGrantRevocationRequest) async throws {
        guard request.userID == identity.userID, request.provider == identity.provider else {
            throw AuthenticationError.wrongAccount
        }
        revokeCount += 1
        throw AuthenticationError.externalProviderUnavailable
    }

    func signOut(_ session: AuthenticationSessionMaterial) async throws {
        // AuthenticationCoordinator reconstructs a redacted session from identity only.
        guard session.userID == identity.userID, session.provider == identity.provider,
              session.expiresAt == identity.expiresAt, session.accessToken.isEmpty, session.refreshToken.isEmpty
        else { throw AuthenticationError.wrongAccount }
        signOutCount += 1
    }
}
