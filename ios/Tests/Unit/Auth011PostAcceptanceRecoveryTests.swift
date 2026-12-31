import Foundation
@testable import SleepParalysisCompanion
import Supabase
import XCTest

/// AUTH-1B.2 post-acceptance activation recovery: what happens when the
/// Keychain write succeeds but transactional activation does not.
///
/// Synthetic identities only. Isolated SDK storage, temporary databases,
/// fake gateways, isolated simulator, blocked network transport.
/// No tokens, headers, bodies, IDs, or user data are logged.
final class Auth011PostAcceptanceRecoveryTests: XCTestCase {
    private let fixedNow = Date(timeIntervalSince1970: 1_753_660_800)
    private let userA = UUID(
        uuid: (0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0x4A, 0xAA, 0x8A, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA)
    )
    private let userB = UUID(
        uuid: (0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0x4B, 0xBB, 0x8B, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB)
    )

    /// Far-future deterministic SDK expiry for transport-observing tests:
    /// the blocked transport cannot satisfy a refresh, so a fixed-past
    /// expiry would force every attempt through a failed refresh plus an
    /// anonymous send. A non-expired session mirrors a live device holding a
    /// valid session.
    private let liveSDKExpiresAt = Date(timeIntervalSince1970: 2_000_000_000)

    private enum Auth112ProbeError: Error {
        case activationFailed
        case snapshotFailed
    }

    /// Locked string log for cross-boundary event order (AUTH-1B.2).
    private final class LockedStrings: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String] = []
        func append(_ value: String) {
            lock.withLock { values.append(value) }
        }

        var all: [String] {
            lock.withLock { values }
        }
    }

    /// Forwards to the real Keychain store while logging durable identity
    /// events, so tests assert the exact order of identity write, activation,
    /// withdrawal, and publication without reading credential material.
    /// Only successful durable effects are logged.
    private final class OrderRecordingSessionStore: SessionSecretStore, @unchecked Sendable {
        private let base: KeychainSessionStore
        private let lock = NSLock()
        private var storedEvents: [String] = []
        var events: [String] {
            lock.withLock { storedEvents }
        }

        private func record(_ event: String) {
            lock.withLock { storedEvents.append(event) }
        }

        init(keychain: LockedKeychain) {
            base = KeychainSessionStore(keychain: keychain)
        }

        func readIdentity() throws -> AuthenticationIdentityRecord? {
            try base.readIdentity()
        }

        func writeIdentity(_ identity: AuthenticationIdentityRecord) throws {
            try base.writeIdentity(identity)
            record("writeIdentity")
        }

        func readLegacyMaterial() throws -> AuthenticationSessionMaterial? {
            try base.readLegacyMaterial()
        }

        func deleteLegacyMaterial() throws {
            try base.deleteLegacyMaterial()
            record("deleteLegacyMaterial")
        }

        func deleteIdentity() throws {
            try base.deleteIdentity()
            record("deleteIdentity")
        }

        func delete() throws {
            try base.delete()
            record("delete")
        }
    }

    /// Models a device failure deleting the just-written identity: writes and
    /// reads behave, deletion always fails.
    private final class FailingDeleteSessionStore: SessionSecretStore, @unchecked Sendable {
        private let base: KeychainSessionStore
        init(keychain: LockedKeychain) {
            base = KeychainSessionStore(keychain: keychain)
        }

        func readIdentity() throws -> AuthenticationIdentityRecord? {
            try base.readIdentity()
        }

        func writeIdentity(_ identity: AuthenticationIdentityRecord) throws {
            try base.writeIdentity(identity)
        }

        func readLegacyMaterial() throws -> AuthenticationSessionMaterial? {
            try base.readLegacyMaterial()
        }

        func deleteLegacyMaterial() throws {
            try base.deleteLegacyMaterial()
        }

        func deleteIdentity() throws {
            throw AuthenticationError.keychainFailure
        }

        func delete() throws {
            try base.delete()
        }
    }

    private func waitForParkGate(
        _ gate: Auth01ParkGate,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        for _ in 0 ..< 500 {
            if gate.entryCount > 0 {
                return
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for the resume gate.", file: file, line: line)
    }

    private func waitForGatewayCalls(
        _ gateway: Auth01RecordingGateway,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        for _ in 0 ..< 500 {
            if await gateway.callCount > 0 {
                return
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for post-activation gateway traffic.", file: file, line: line)
    }

    private struct ActivationFixture {
        let harness: Auth01Harness
        let sessionStore: any SessionSecretStore
        let mirroring: Auth01PersistenceMirroringAuthenticator
        let serviceLogger: SpyPrivacySafeLogger
        let remote: (any RemoteMutationGateway)?
        let analytics: Auth01RecordingAnalytics
        let hook: (@Sendable (Phase1ResumeStage) async throws -> Void)?
    }

    @MainActor
    private func makeActivationFixture(_ fixture: ActivationFixture) async -> (IntegratedPhase1Store, AppModel) {
        let service = SupabaseOAuthSessionService(
            client: fixture.harness.client,
            sessionStore: fixture.sessionStore,
            oauthAuthenticator: fixture.mirroring,
            logger: fixture.serviceLogger,
            clock: FixedClock(value: fixedNow)
        )
        let store = IntegratedPhase1Store(
            location: LocalStoreLocation(namespace: fixture.harness.namespace),
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain()),
            remote: fixture.remote
        )
        await store.setResumeInterception(fixture.hook)
        let model = makeTestAppModel(authService: service, store: store, analytics: fixture.analytics)
        return (store, model)
    }

    private func liveSDKSession(userID: UUID) throws -> Session {
        try Auth01Markers.sdkSession(
            userID: userID,
            provider: .google,
            accessMarker: userID == userA ? Auth01Markers.accessA : Auth01Markers.accessB,
            refreshMarker: userID == userA ? Auth01Markers.refreshA : Auth01Markers.refreshB,
            expiresAt: liveSDKExpiresAt
        )
    }

    /// Fresh install, activation fault after the identity write: the accepted
    /// identity is kept as recoverable state with no profile, no success
    /// event, no analytics, no Home, and no remote work. Recreating the
    /// services over the same stores and retrying as another eligible owner
    /// succeeds without reinstalling.
    @MainActor
    func testFreshInstallActivationFailureKeepsAcceptedIdentityWithoutPublication() async throws {
        let gateway = Auth01RecordingGateway()
        let analytics = Auth01RecordingAnalytics()
        let logger = SpyPrivacySafeLogger()
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
        let orderStore = OrderRecordingSessionStore(keychain: harness.keychain)
        let stages = LockedStrings()
        let mirroring = try Auth01PersistenceMirroringAuthenticator(
            storage: harness.sdkStorage,
            storageKey: harness.sdkStorageKey,
            behavior: .success(liveSDKSession(userID: userB))
        )
        let (_, model) = await makeActivationFixture(ActivationFixture(
            harness: harness,
            sessionStore: orderStore,
            mirroring: mirroring,
            serviceLogger: logger,
            remote: gateway,
            analytics: analytics,
            hook: { stage in
                stages.append(stage.rawValue)
                if stage == .willActivate {
                    throw Auth112ProbeError.activationFailed
                }
            }
        ))
        model.signIn(provider: .google)
        await waitForAppModel { model.authenticationState == .failed }
        XCTAssertEqual(try orderStore.readIdentity()?.userID, userB)
        XCTAssertEqual(orderStore.events.first, "writeIdentity")
        XCTAssertFalse(orderStore.events.contains("deleteIdentity"))
        XCTAssertEqual(stages.all, ["willActivate"])
        XCTAssertEqual(logger.events.filter { $0 == .signInSucceeded }.count, 0)
        XCTAssertNil(model.userID)
        XCTAssertNil(model.profileID)
        XCTAssertNotEqual(model.launchDestination, .home)
        XCTAssertTrue((analytics.identifiedUserIDs as [UUID?]).isEmpty)
        await auth01AssertNoGatewayTraffic(gateway)
        let probe = try LocalDatabase(path: auth01DatabasePath(namespace: harness.namespace))
        let freshOwner = try await probe.firstProfileAccountUserID()
        XCTAssertNil(freshOwner)

        // Recreate the services over the same keychain/namespace/SDK storage
        // and retry as another eligible owner: the full order — identity
        // write, activation, success, publication — is observed, and the
        // worker starts only now.
        try mirroring.setBehavior(.success(liveSDKSession(userID: userA)))
        let (retryStore, retryModel) = await makeActivationFixture(ActivationFixture(
            harness: harness,
            sessionStore: orderStore,
            mirroring: mirroring,
            serviceLogger: logger,
            remote: gateway,
            analytics: analytics,
            hook: { stage in stages.append(stage.rawValue) }
        ))
        _ = retryStore
        retryModel.activate()
        await waitForAppModel { retryModel.launchDestination != .loading }
        XCTAssertEqual(retryModel.launchDestination, .splash)
        XCTAssertNil(retryModel.userID)
        XCTAssertNil(retryModel.profileID)
        XCTAssertEqual(try orderStore.readIdentity()?.userID, userB)
        XCTAssertEqual(stages.all, ["willActivate"])
        await auth01AssertNoGatewayTraffic(gateway)
        retryModel.continueFromSplash()
        retryModel.skipIntroduction()
        retryModel.signIn(provider: .google)
        await waitForAppModel { retryModel.launchDestination == .question(.episodeFrequency) }
        XCTAssertEqual(retryModel.userID, userA)
        XCTAssertEqual(try orderStore.readIdentity()?.userID, userA)
        XCTAssertEqual(Array(orderStore.events.suffix(2)), ["writeIdentity", "deleteLegacyMaterial"])
        XCTAssertEqual(stages.all, ["willActivate", "willActivate", "willSnapshot"])
        XCTAssertEqual(logger.events.filter { $0 == .signInSucceeded }.count, 1)
        XCTAssertTrue(analytics.identifiedUserIDs.contains { $0 == userA })
        await waitForGatewayCalls(gateway)
    }

    /// Returning A with pending work, activation fault after the identity
    /// write: pending revisions/attempts and the pre-existing profile stay
    /// intact with no publication. Retry over the same stores recovers Home.
    @MainActor
    func testReturningAActivationFailurePreservesPendingWork() async throws {
        let gateway = Auth01RecordingGateway()
        let analytics = Auth01RecordingAnalytics()
        let logger = SpyPrivacySafeLogger()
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
        let orderStore = OrderRecordingSessionStore(keychain: seedHarness.keychain)
        let stages = LockedStrings()
        let mirroring = try Auth01PersistenceMirroringAuthenticator(
            storage: seedHarness.sdkStorage,
            storageKey: seedHarness.sdkStorageKey,
            behavior: .success(liveSDKSession(userID: userA))
        )
        let (store, model) = await makeActivationFixture(ActivationFixture(
            harness: seedHarness,
            sessionStore: orderStore,
            mirroring: mirroring,
            serviceLogger: logger,
            remote: gateway,
            analytics: analytics,
            hook: { stage in
                stages.append(stage.rawValue)
                if stage == .willActivate {
                    throw Auth112ProbeError.activationFailed
                }
            }
        ))
        _ = store
        model.signIn(provider: .google)
        await waitForAppModel { model.authenticationState == .failed }
        XCTAssertEqual(try orderStore.readIdentity()?.userID, userA)
        XCTAssertFalse(orderStore.events.contains("deleteIdentity"))
        XCTAssertEqual(stages.all, ["willActivate"])
        XCTAssertEqual(logger.events.filter { $0 == .signInSucceeded }.count, 0)
        XCTAssertNil(model.userID)
        XCTAssertNotEqual(model.launchDestination, .home)
        await auth01AssertNoGatewayTraffic(gateway)
        let pendingAfter = try await inspector.operations(profileID: snapshot.profile.id)
        XCTAssertEqual(pendingAfter.count, pendingBefore.count)
        XCTAssertEqual(pendingAfter.map(\.localRevision).sorted(), pendingBefore.map(\.localRevision).sorted())
        XCTAssertEqual(pendingAfter.map(\.attemptCount).sorted(), pendingBefore.map(\.attemptCount).sorted())
        XCTAssertTrue(pendingAfter.allSatisfy { $0.state == .pending })
        let preservedProfile = try await inspector.profile(id: snapshot.profile.id)
        XCTAssertEqual(preservedProfile?.accountUserID, userA)

        // Retry over the same stores recovers the established owner.
        try mirroring.setBehavior(.success(liveSDKSession(userID: userA)))
        let (retryStore, retryModel) = await makeActivationFixture(ActivationFixture(
            harness: seedHarness,
            sessionStore: orderStore,
            mirroring: mirroring,
            serviceLogger: logger,
            remote: gateway,
            analytics: analytics,
            hook: { stage in stages.append(stage.rawValue) }
        ))
        _ = retryStore
        retryModel.signIn(provider: .google)
        await waitForAppModel { retryModel.launchDestination == .home }
        XCTAssertEqual(retryModel.userID, userA)
        XCTAssertEqual(logger.events.filter { $0 == .signInSucceeded }.count, 1)
    }

    /// Snapshot fault after enqueue: the profile and queued work exist, the
    /// accepted identity is kept, but no snapshot, worker, success, or
    /// publication follows. Retry enqueues nothing twice and drains once.
    @MainActor
    func testSnapshotFailureAfterEnqueuePreservesQueueWithoutWorker() async throws {
        let gateway = Auth01RecordingGateway()
        let analytics = Auth01RecordingAnalytics()
        let logger = SpyPrivacySafeLogger()
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
        let orderStore = OrderRecordingSessionStore(keychain: harness.keychain)
        let stages = LockedStrings()
        let mirroring = try Auth01PersistenceMirroringAuthenticator(
            storage: harness.sdkStorage,
            storageKey: harness.sdkStorageKey,
            behavior: .success(liveSDKSession(userID: userA))
        )
        let (_, model) = await makeActivationFixture(ActivationFixture(
            harness: harness,
            sessionStore: orderStore,
            mirroring: mirroring,
            serviceLogger: logger,
            remote: gateway,
            analytics: analytics,
            hook: { stage in
                stages.append(stage.rawValue)
                if stage == .willSnapshot {
                    throw Auth112ProbeError.snapshotFailed
                }
            }
        ))
        model.signIn(provider: .google)
        await waitForAppModel { model.authenticationState == .failed }
        XCTAssertEqual(try orderStore.readIdentity()?.userID, userA)
        XCTAssertFalse(orderStore.events.contains("deleteIdentity"))
        XCTAssertEqual(stages.all, ["willActivate", "willSnapshot"])
        XCTAssertEqual(logger.events.filter { $0 == .signInSucceeded }.count, 0)
        XCTAssertNil(model.userID)
        XCTAssertNotEqual(model.launchDestination, .home)
        await auth01AssertNoGatewayTraffic(gateway)
        let probe = try LocalDatabase(path: auth01DatabasePath(namespace: harness.namespace))
        let failureOwner = try await probe.firstProfileAccountUserID()
        XCTAssertEqual(failureOwner, userA)

        // This fault came after local activation. A cold launch can reopen the
        // matching profile even without a gateway to drain the pending work.
        let existing = try await probe.activeProfile()
        let profileID = try XCTUnwrap(existing?.id)
        let pending = try await probe.operations(profileID: profileID)
        XCTAssertEqual(pending.count, 2)
        let relaunched = makeTestAppModel(authService: harness.service, store: harness.store)
        relaunched.activate()
        await waitForAppModel { relaunched.launchDestination != .loading }
        XCTAssertEqual(relaunched.launchDestination, .question(.episodeFrequency))
        XCTAssertEqual(relaunched.profileID, profileID)
        XCTAssertEqual(relaunched.userID, userA)
        let preserved = try await probe.operations(profileID: profileID)
        XCTAssertEqual(Set(preserved.map(\.id)), Set(pending.map(\.id)))

        // Retry: activation completes, the worker drains the same queue once,
        // and no duplicate operations appear (enqueue is idempotent).
        let (retryStore, retryModel) = await makeActivationFixture(ActivationFixture(
            harness: harness,
            sessionStore: orderStore,
            mirroring: mirroring,
            serviceLogger: logger,
            remote: gateway,
            analytics: analytics,
            hook: { stage in stages.append(stage.rawValue) }
        ))
        _ = retryStore
        retryModel.signIn(provider: .google)
        await waitForAppModel { retryModel.launchDestination == .question(.episodeFrequency) }
        XCTAssertEqual(retryModel.userID, userA)
        XCTAssertEqual(logger.events.filter { $0 == .signInSucceeded }.count, 1)
        await waitForGatewayCalls(gateway)
        let retryProfileID = try XCTUnwrap(retryModel.profileID)
        for _ in 0 ..< 500 {
            let states = try await probe.operations(profileID: retryProfileID).map(\.state)
            if states.count == 2, states.allSatisfy({ $0 == .synced }) {
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let drained = try await probe.operations(profileID: retryProfileID)
        XCTAssertEqual(drained.count, 2)
        XCTAssertTrue(drained.allSatisfy { $0.state == .synced })
    }

    /// Cancellation after the identity write is distinct from rejection: the
    /// accepted identity is preserved, nothing is published, and retry
    /// succeeds over the same stores.
    @MainActor
    func testCancellationAfterIdentityWritePreservesAcceptedState() async throws {
        let logger = SpyPrivacySafeLogger()
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
        let orderStore = OrderRecordingSessionStore(keychain: harness.keychain)
        let stages = LockedStrings()
        let mirroring = try Auth01PersistenceMirroringAuthenticator(
            storage: harness.sdkStorage,
            storageKey: harness.sdkStorageKey,
            behavior: .success(liveSDKSession(userID: userA))
        )
        let (_, model) = await makeActivationFixture(ActivationFixture(
            harness: harness,
            sessionStore: orderStore,
            mirroring: mirroring,
            serviceLogger: logger,
            remote: nil,
            analytics: Auth01RecordingAnalytics(),
            hook: { stage in
                stages.append(stage.rawValue)
                if stage == .willActivate {
                    throw CancellationError()
                }
            }
        ))
        model.signIn(provider: .google)
        await waitForAppModel { model.authenticationState == .cancelled }
        XCTAssertEqual(try orderStore.readIdentity()?.userID, userA)
        XCTAssertFalse(orderStore.events.contains("deleteIdentity"))
        XCTAssertEqual(stages.all, ["willActivate"])
        XCTAssertEqual(logger.events.filter { $0 == .signInSucceeded }.count, 0)
        XCTAssertNil(model.userID)
        XCTAssertNotEqual(model.launchDestination, .home)
        let probe = try LocalDatabase(path: auth01DatabasePath(namespace: harness.namespace))
        let freshOwner = try await probe.firstProfileAccountUserID()
        XCTAssertNil(freshOwner)

        let (_, retryModel) = await makeActivationFixture(ActivationFixture(
            harness: harness,
            sessionStore: orderStore,
            mirroring: mirroring,
            serviceLogger: logger,
            remote: nil,
            analytics: Auth01RecordingAnalytics(),
            hook: { stage in stages.append(stage.rawValue) }
        ))
        retryModel.signIn(provider: .google)
        await waitForAppModel { retryModel.launchDestination == .question(.episodeFrequency) }
        XCTAssertEqual(retryModel.userID, userA)
        XCTAssertEqual(logger.events.filter { $0 == .signInSucceeded }.count, 1)
    }

    /// Post-activation SDK replacement: activation completes for accepted A,
    /// then the shared SDK session and Keychain identity are replaced by a
    /// newer B before publication. The pre-publication recheck rejects with
    /// wrongAccount, protects the newer identity (no withdrawal), publishes
    /// nothing, and the launched worker sends nothing while B is present.
    @MainActor
    func testPostActivationSDKSwapRejectsWithoutPublicationOrSends() async throws {
        let logger = SpyPrivacySafeLogger()
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
        Auth01NetworkBlocker.expect(
            host: harness.sdkHost,
            expectedToken: Auth01Markers.accessA,
            unrelatedToken: Auth01Markers.accessB
        )
        let orderStore = OrderRecordingSessionStore(keychain: harness.keychain)
        let stages = LockedStrings()
        let gate = Auth01ParkGate()
        let mirroring = try Auth01PersistenceMirroringAuthenticator(
            storage: harness.sdkStorage,
            storageKey: harness.sdkStorageKey,
            behavior: .success(liveSDKSession(userID: userA))
        )
        let (_, model) = await makeActivationFixture(ActivationFixture(
            harness: harness,
            sessionStore: orderStore,
            mirroring: mirroring,
            serviceLogger: logger,
            remote: SupabaseRemoteMutationGateway(
                client: harness.client,
                identifier: SystemIdentifierGenerator(),
                transport: auth01BlockedFetch()
            ),
            analytics: Auth01RecordingAnalytics(),
            hook: { stage in
                stages.append(stage.rawValue)
                if stage == .willSnapshot {
                    await gate.park()
                }
            }
        ))
        model.signIn(provider: .google)
        await waitForParkGate(gate)
        // A newer valid identity replaces the just-accepted one while
        // activation is suspended, alongside the SDK session.
        try KeychainSessionStore(keychain: harness.keychain).writeIdentity(AuthenticationIdentityRecord(
            userID: userB,
            provider: .google,
            expiresAt: liveSDKExpiresAt
        ))
        try seedAuth01SDKSession(Auth01SDKSessionSeed(
            storage: harness.sdkStorage,
            storageKey: harness.sdkStorageKey,
            userID: userB,
            provider: .google,
            accessMarker: Auth01Markers.accessB,
            refreshMarker: Auth01Markers.refreshB,
            expiresAt: liveSDKExpiresAt
        ))
        XCTAssertEqual(harness.client.auth.currentSession?.user.id, userB)
        let blockedBeforeRelease = harness.blockedRequestCount
        let kindsBeforeRelease = Auth01NetworkBlocker.authKinds(forHost: harness.sdkHost).count
        gate.release()
        await waitForAppModel { model.authenticationState == .failed }
        XCTAssertEqual(stages.all, ["willActivate", "willSnapshot"])
        XCTAssertEqual(model.accountAccessState, .wrongAccount)
        XCTAssertEqual(try orderStore.readIdentity()?.userID, userB)
        XCTAssertFalse(orderStore.events.contains("deleteIdentity"))
        XCTAssertNil(model.userID)
        XCTAssertNil(model.profileID)
        XCTAssertNotEqual(model.launchDestination, .home)
        XCTAssertEqual(logger.events.filter { $0 == .signInSucceeded }.count, 0)

        // The worker launched by the completed activation attempts the
        // accepted A work while SDK B is present: every attempt is blocked
        // at the credential-use boundary, so nothing is sent. Polling for
        // the settled authRequired states — not a fixed quiet window —
        // proves the worker attempted and was blocked.
        let probe = try LocalDatabase(path: auth01DatabasePath(namespace: harness.namespace))
        let ownedProfileID = try await probe.profileID(forAccountUserID: userA)
        let profileID = try XCTUnwrap(ownedProfileID)
        for _ in 0 ..< 500 {
            let states = try await probe.operations(profileID: profileID).map(\.state)
            if !states.isEmpty, states.allSatisfy({ $0 == .authRequired }) {
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let settled = try await probe.operations(profileID: profileID)
        XCTAssertFalse(settled.isEmpty)
        XCTAssertTrue(settled.allSatisfy { $0.state == .authRequired })
        XCTAssertTrue(settled.allSatisfy { $0.nextAttemptAt == nil })
        XCTAssertEqual(harness.blockedRequestCount, blockedBeforeRelease)
        XCTAssertEqual(Auth01NetworkBlocker.authKinds(forHost: harness.sdkHost).count, kindsBeforeRelease)

        // Established-owner retry: restoring SDK A and resetting the parked
        // operations lets the same pending mutation sync with the expected
        // credential and no loss or duplication.
        try seedAuth01SDKSession(Auth01SDKSessionSeed(
            storage: harness.sdkStorage,
            storageKey: harness.sdkStorageKey,
            userID: userA,
            provider: .google,
            accessMarker: Auth01Markers.accessA,
            refreshMarker: Auth01Markers.refreshA,
            expiresAt: liveSDKExpiresAt
        ))
        for var op in settled {
            op.state = .pending
            op.lastErrorCategory = nil
            op.nextAttemptAt = nil
            op.updatedAt = fixedNow
            try await probe.saveOperation(op)
        }
        let recoveryEngine = SynchronizationEngine(
            database: probe,
            payloadProvider: LocalDatabaseOutboundPayloadProvider(database: probe),
            remote: SupabaseRemoteMutationGateway(
                client: harness.client,
                identifier: SystemIdentifierGenerator(),
                transport: auth01BlockedFetch()
            ),
            clock: FixedClock(value: fixedNow),
            random: FixedUnitRandom(value: 0)
        )
        _ = try await recoveryEngine.synchronizeNext(profileID: profileID, authenticatedUserID: userA)
        XCTAssertGreaterThan(harness.blockedRequestCount, blockedBeforeRelease)
        let recoveryKinds = Array(Auth01NetworkBlocker.authKinds(forHost: harness.sdkHost)
            .dropFirst(kindsBeforeRelease))
        XCTAssertFalse(recoveryKinds.isEmpty)
        XCTAssertTrue(recoveryKinds.allSatisfy { $0 == .expected })
        let recovered = try await probe.operations(profileID: profileID)
        XCTAssertEqual(recovered.count, settled.count)
        XCTAssertEqual(recovered.map(\.localRevision).sorted(), settled.map(\.localRevision).sorted())
        XCTAssertTrue(recovered.allSatisfy { $0.state != .synced && $0.state != .deleted })
    }

    /// Withdrawal ownership is the full stored record, never userID alone:
    /// an identical record is withdrawn, absence is a no-op, and a newer
    /// same-user replacement or a different user is protected.
    func testWithdrawProtectsNewerAndSameUserReplacements() async throws {
        let keychain = LockedKeychain()
        let store = KeychainSessionStore(keychain: keychain)
        let logger = SpyPrivacySafeLogger()
        let (isolatedClient, _) = makeAuth01IsolatedClient(storageKey: "test-withdraw-\\(UUID().uuidString)")
        let service = SupabaseOAuthSessionService(
            client: isolatedClient,
            sessionStore: store,
            oauthAuthenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            logger: logger,
            clock: FixedClock(value: fixedNow)
        )
        func material(userID: UUID, expiresAt: Date) -> AuthenticationSessionMaterial {
            AuthenticationSessionMaterial(
                userID: userID,
                provider: .google,
                accessToken: Auth01Markers.accessA,
                refreshToken: Auth01Markers.refreshA,
                expiresAt: expiresAt
            )
        }
        let stale = material(userID: userA, expiresAt: fixedNow)
        try store.writeIdentity(AuthenticationIdentityRecord(session: stale))
        try await service.withdrawAcceptedSignInIfCurrentMatches(stale)
        XCTAssertNil(try store.readIdentity())

        // Absence is already withdrawn: idempotent no-op.
        try await service.withdrawAcceptedSignInIfCurrentMatches(stale)

        // Newer same-user replacement (distinct expiry) survives a stale
        // withdrawal.
        let newer = material(userID: userA, expiresAt: fixedNow.addingTimeInterval(60))
        try store.writeIdentity(AuthenticationIdentityRecord(session: newer))
        try await service.withdrawAcceptedSignInIfCurrentMatches(stale)
        XCTAssertEqual(try store.readIdentity()?.userID, userA)
        XCTAssertEqual(try store.readIdentity()?.expiresAt, newer.expiresAt)

        // A different user is protected as well.
        let other = material(userID: userB, expiresAt: fixedNow)
        try store.writeIdentity(AuthenticationIdentityRecord(session: other))
        try await service.withdrawAcceptedSignInIfCurrentMatches(stale)
        XCTAssertEqual(try store.readIdentity()?.userID, userB)
    }

    /// Withdrawal failure keeps access closed and surfaces the cause: the
    /// original wrongAccount propagates while the failed cleanup is visible
    /// in diagnostics. No success, Home, analytics, or device work follows.
    @MainActor
    func testWithdrawalFailureKeepsAccessClosedAndSurfacesCause() async throws {
        let logger = SpyPrivacySafeLogger()
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
        let failingStore = FailingDeleteSessionStore(keychain: harness.keychain)
        let gate = Auth01ParkGate()
        let mirroring = try Auth01PersistenceMirroringAuthenticator(
            storage: harness.sdkStorage,
            storageKey: harness.sdkStorageKey,
            behavior: .success(liveSDKSession(userID: userA))
        )
        let (_, model) = await makeActivationFixture(ActivationFixture(
            harness: harness,
            sessionStore: failingStore,
            mirroring: mirroring,
            serviceLogger: logger,
            remote: nil,
            analytics: Auth01RecordingAnalytics(),
            hook: { stage in
                if stage == .willSnapshot {
                    await gate.park()
                }
            }
        ))
        model.signIn(provider: .google)
        await waitForParkGate(gate)
        try seedAuth01SDKSession(Auth01SDKSessionSeed(
            storage: harness.sdkStorage,
            storageKey: harness.sdkStorageKey,
            userID: userB,
            provider: .google,
            accessMarker: Auth01Markers.accessB,
            refreshMarker: Auth01Markers.refreshB,
            expiresAt: liveSDKExpiresAt
        ))
        gate.release()
        await waitForAppModel { model.authenticationState == .failed }
        XCTAssertEqual(model.accountAccessState, .wrongAccount)
        // Cleanup failed: the just-accepted identity is still present, the
        // failure is in diagnostics, the cause is preserved, and nothing
        // was published.
        XCTAssertEqual(try failingStore.readIdentity()?.userID, userA)
        XCTAssertTrue(logger.events.contains(.signInFailedUnclassified))
        XCTAssertEqual(logger.events.filter { $0 == .signInSucceeded }.count, 0)
        XCTAssertNil(model.userID)
        XCTAssertNotEqual(model.launchDestination, .home)
    }
}
