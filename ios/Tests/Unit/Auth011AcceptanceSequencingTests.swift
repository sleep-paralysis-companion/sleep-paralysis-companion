import Foundation
@testable import SleepParalysisCompanion
import Supabase
import XCTest

/// AUTH-1B.1 review corrections: keep unaccepted sessions out of synchronization.
///
/// Synthetic identities only. Isolated SDK storage, temporary databases,
/// fake gateways, isolated simulator, blocked network transport.
/// No tokens, headers, bodies, IDs, or user data are logged.
final class Auth011AcceptanceSequencingTests: XCTestCase {
    private let fixedNow = Date(timeIntervalSince1970: 1_753_660_800)
    private let userA = UUID(
        uuid: (0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0x4A, 0xAA, 0x8A, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA)
    )
    private let userB = UUID(
        uuid: (0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0x4B, 0xBB, 0x8B, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB)
    )

    private func sdkSession(userID: UUID, provider: AuthenticationProvider, expiresAt: Date) throws -> Session {
        try Auth01Markers.sdkSession(
            userID: userID,
            provider: provider,
            accessMarker: userID == userA ? Auth01Markers.accessA : Auth01Markers.accessB,
            refreshMarker: userID == userA ? Auth01Markers.refreshA : Auth01Markers.refreshB,
            expiresAt: expiresAt
        )
    }

    /// Fails the first identity write, then behaves like the wrapped store.
    /// Models a transiently locked Keychain on first install.
    private final class FailOnceWritingStore: SessionSecretStore, @unchecked Sendable {
        private let base: KeychainSessionStore
        private let lock = NSLock()
        private var writes = 0
        private var shouldFailFirstWrite = true

        init(keychain: LockedKeychain) {
            base = KeychainSessionStore(keychain: keychain)
        }

        var writeCount: Int {
            lock.withLock { writes }
        }

        func readIdentity() throws -> AuthenticationIdentityRecord? {
            try base.readIdentity()
        }

        func writeIdentity(_ identity: AuthenticationIdentityRecord) throws {
            let shouldFail = lock.withLock { () -> Bool in
                writes += 1
                if shouldFailFirstWrite {
                    shouldFailFirstWrite = false
                    return true
                }
                return false
            }
            if shouldFail {
                throw AuthenticationError.keychainFailure
            }
            try base.writeIdentity(identity)
        }

        func readLegacyMaterial() throws -> AuthenticationSessionMaterial? {
            try base.readLegacyMaterial()
        }

        func deleteLegacyMaterial() throws {
            try base.deleteLegacyMaterial()
        }

        func deleteIdentity() throws {
            try base.deleteIdentity()
        }

        func delete() throws {
            try base.delete()
        }
    }

    /// Fresh install: failed Keychain acceptance must leave no local binding,
    /// no remote work, no success event, and no Home. A retry with another
    /// eligible owner must succeed without reinstalling.
    @MainActor
    func testFreshInstallAcceptanceFailureLeavesNoBindingAndRetrySucceeds() async throws {
        let gateway = Auth01RecordingGateway()
        let analytics = Auth01RecordingAnalytics()
        let logger = SpyPrivacySafeLogger()
        let dummy = ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled))
        let harness = makeAuth01Harness(authenticator: dummy, now: fixedNow)
        let failOnce = FailOnceWritingStore(keychain: harness.keychain)
        let firstCandidate = try sdkSession(
            userID: userB,
            provider: .google,
            expiresAt: fixedNow.addingTimeInterval(3600)
        )
        let mirroring = Auth01PersistenceMirroringAuthenticator(
            storage: harness.sdkStorage,
            storageKey: harness.sdkStorageKey,
            behavior: .success(firstCandidate)
        )
        let service = SupabaseOAuthSessionService(
            client: harness.client,
            sessionStore: failOnce,
            oauthAuthenticator: mirroring,
            logger: logger,
            clock: FixedClock(value: fixedNow)
        )
        let store = IntegratedPhase1Store(
            location: LocalStoreLocation(namespace: harness.namespace),
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain()),
            remote: gateway
        )
        let model = makeTestAppModel(authService: service, store: store, analytics: analytics)
        let gatewayBefore = await gateway.callCount
        let successesBefore = logger.events.filter { $0 == .signInSucceeded }.count

        model.signIn(provider: .google)
        await waitForAppModel { model.authenticationState == .failed }
        XCTAssertNotEqual(model.launchDestination, .home)
        XCTAssertNil(model.profileID)
        XCTAssertNil(model.userID)
        XCTAssertNil(try failOnce.readIdentity())
        XCTAssertEqual(logger.events.filter { $0 == .signInSucceeded }.count, successesBefore)
        XCTAssertFalse(analytics.identifiedUserIDs.contains(userB))
        // Drain: a zero count sampled immediately after failure is insufficient.
        // Await a bounded quiet window and prove no late worker/RPC arrives.
        await auth01AssertNoGatewayTraffic(gateway)
        let gatewayAfterFailure = await gateway.callCount
        XCTAssertEqual(gatewayAfterFailure, gatewayBefore)
        // No phantom binding: fresh database holds no profile.
        let probe = try LocalDatabase(path: auth01DatabasePath(namespace: harness.namespace))
        let freshOwner = try await probe.firstProfileAccountUserID()
        XCTAssertNil(freshOwner)

        // Retry with another eligible owner must work without reinstalling.
        let retryCandidate = try sdkSession(
            userID: userA,
            provider: .google,
            expiresAt: fixedNow.addingTimeInterval(3600)
        )
        mirroring.setBehavior(.success(retryCandidate))
        model.signIn(provider: .google)
        await waitForAppModel { model.launchDestination == .question(.episodeFrequency) }
        XCTAssertEqual(model.userID, userA)
        XCTAssertNotNil(model.profileID)
        XCTAssertEqual(try failOnce.readIdentity()?.userID, userA)
    }

    /// Returning A with a pending synthetic check-in: forced acceptance
    /// failure must cause no new remote work, no queue recovery/mutation
    /// before durable acceptance, no success event, no analytics
    /// identification, no device refresh/Home. Pending work stays intact.
    @MainActor
    func testReturningAWithPendingCheckInAcceptanceFailureMakesNoRemoteWork() async throws {
        let gateway = Auth01RecordingGateway()
        let analytics = Auth01RecordingAnalytics()
        let logger = SpyPrivacySafeLogger()
        // Seed without a remote so enqueue happens but no worker runs.
        let seedHarness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
        let seedStore = IntegratedPhase1Store(
            location: LocalStoreLocation(namespace: seedHarness.namespace),
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain()),
            remote: nil
        )
        let sessionA = AuthenticationSessionMaterial(
            userID: userA,
            provider: .google,
            accessToken: Auth01Markers.accessA,
            refreshToken: Auth01Markers.refreshA,
            expiresAt: fixedNow.addingTimeInterval(3600)
        )
        let snapshot = try await seedStore.resume(session: sessionA)
        try await auth01CompleteOnboarding(
            harness: Auth01Harness(
                namespace: seedHarness.namespace,
                keychain: seedHarness.keychain,
                sessionStore: seedHarness.sessionStore,
                service: seedHarness.service,
                store: seedStore,
                client: seedHarness.client,
                sdkStorage: seedHarness.sdkStorage,
                sdkStorageKey: seedHarness.sdkStorageKey,
                sdkHost: seedHarness.sdkHost
            ),
            profileID: snapshot.profile.id,
            userID: userA
        )
        try await seedStore.saveCheckIn(auth01Sentinel(profileID: snapshot.profile.id), userID: userA)
        let inspector = try LocalDatabase(path: auth01DatabasePath(namespace: seedHarness.namespace))
        let pendingBefore = try await inspector.operations(profileID: snapshot.profile.id)
        XCTAssertFalse(pendingBefore.isEmpty)

        // Model shares the same namespace/database but attaches the recording gateway.
        final class AlwaysFailingWriteStore: SessionSecretStore, @unchecked Sendable {
            private let base: KeychainSessionStore
            init(keychain: LockedKeychain) {
                base = KeychainSessionStore(keychain: keychain)
            }

            func readIdentity() throws -> AuthenticationIdentityRecord? {
                try base.readIdentity()
            }

            func writeIdentity(_ identity: AuthenticationIdentityRecord) throws {
                _ = identity
                throw AuthenticationError.keychainFailure
            }

            func readLegacyMaterial() throws -> AuthenticationSessionMaterial? {
                try base.readLegacyMaterial()
            }

            func deleteLegacyMaterial() throws {
                try base.deleteLegacyMaterial()
            }

            func deleteIdentity() throws {
                try base.deleteIdentity()
            }

            func delete() throws {
                try base.delete()
            }
        }
        let failing = AlwaysFailingWriteStore(keychain: seedHarness.keychain)
        let pendingCandidate = try sdkSession(
            userID: userA,
            provider: .google,
            expiresAt: fixedNow.addingTimeInterval(3600)
        )
        let mirroring = Auth01PersistenceMirroringAuthenticator(
            storage: seedHarness.sdkStorage,
            storageKey: seedHarness.sdkStorageKey,
            behavior: .success(pendingCandidate)
        )
        let service = SupabaseOAuthSessionService(
            client: seedHarness.client,
            sessionStore: failing,
            oauthAuthenticator: mirroring,
            logger: logger,
            clock: FixedClock(value: fixedNow)
        )
        let store = IntegratedPhase1Store(
            location: LocalStoreLocation(namespace: seedHarness.namespace),
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain()),
            remote: gateway
        )
        let model = makeTestAppModel(authService: service, store: store, analytics: analytics)
        model.signIn(provider: .google)
        await waitForAppModel { model.authenticationState == .failed }
        XCTAssertNotEqual(model.launchDestination, .home)
        XCTAssertNil(model.profileID)
        XCTAssertNil(model.userID)
        XCTAssertTrue(model.checkIns.isEmpty)
        XCTAssertEqual(logger.events.filter { $0 == .signInSucceeded }.count, 0)
        XCTAssertTrue((analytics.identifiedUserIDs as [UUID?]).isEmpty)
        await auth01AssertNoGatewayTraffic(gateway)
        let rejectedCalls = await gateway.callCount
        XCTAssertEqual(rejectedCalls, 0)
        // Pending work intact: same IDs, revisions, attempts; pre-existing profile preserved.
        let pendingAfter = try await inspector.operations(profileID: snapshot.profile.id)
        XCTAssertEqual(pendingAfter.map(\.id), pendingBefore.map(\.id))
        XCTAssertEqual(pendingAfter.map(\.localRevision), pendingBefore.map(\.localRevision))
        XCTAssertEqual(pendingAfter.map(\.attemptCount), pendingBefore.map(\.attemptCount))
        XCTAssertTrue(pendingAfter.allSatisfy { $0.state == .pending })
        let preserved = try await inspector.profile(id: snapshot.profile.id)
        XCTAssertEqual(preserved?.accountUserID, userA)
    }

    /// Fresh install with no profile: accepting A over a conflicting SDK B
    /// must fail without durable acceptance or local binding.
    @MainActor
    func testFreshInstallDoesNotAcceptAOverConflictingSDKB() async throws {
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
        try seedAuth01SDKSession(Auth01SDKSessionSeed(
            storage: harness.sdkStorage,
            storageKey: harness.sdkStorageKey,
            userID: userB,
            provider: .google,
            accessMarker: Auth01Markers.accessB,
            refreshMarker: Auth01Markers.refreshB,
            expiresAt: fixedNow.addingTimeInterval(3600)
        ))
        XCTAssertEqual(harness.client.auth.currentSession?.user.id, userB)
        // Scripted (non-mirroring) provider returns A while SDK stays B:
        // replacement between validation and acceptance.
        let scripted = ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled))
        let conflictingCandidate = try sdkSession(
            userID: userA,
            provider: .google,
            expiresAt: fixedNow.addingTimeInterval(3600)
        )
        scripted.setBehavior(.success(conflictingCandidate))
        let service = SupabaseOAuthSessionService(
            client: harness.client,
            sessionStore: harness.sessionStore,
            oauthAuthenticator: scripted,
            logger: NoOpPrivacySafeLogger(),
            clock: FixedClock(value: fixedNow)
        )
        let store = IntegratedPhase1Store(
            location: LocalStoreLocation(namespace: harness.namespace),
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain()),
            remote: nil
        )
        let model = makeTestAppModel(authService: service, store: store)
        model.signIn(provider: .google)
        await waitForAppModel { model.authenticationState == .failed }
        XCTAssertEqual(model.accountAccessState, .wrongAccount)
        XCTAssertNil(try harness.sessionStore.readIdentity())
        XCTAssertNil(model.profileID)
        XCTAssertNotEqual(model.launchDestination, .home)
        let probe = try LocalDatabase(path: auth01DatabasePath(namespace: harness.namespace))
        let conflictingOwner = try await probe.firstProfileAccountUserID()
        XCTAssertNil(conflictingOwner)
        XCTAssertEqual(harness.client.auth.currentSession?.user.id, userB)
    }
}
