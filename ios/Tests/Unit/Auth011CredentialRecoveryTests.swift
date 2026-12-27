import Foundation
@testable import SleepParalysisCompanion
import Supabase
import XCTest

/// Pauses each real worker dispatch before the existing blocked transport.
private actor Auth011DispatchGate {
    private var arrivals = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var released = false

    func hold() async {
        arrivals += 1
        guard !released else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func count() -> Int {
        arrivals
    }

    func releaseOne() {
        if !waiting.isEmpty {
            waiting.removeFirst().resume()
        }
    }

    func releaseAll() {
        released = true
        while !waiting.isEmpty {
            releaseOne()
        }
    }
}

/// AUTH-1B.2 finding 2: production recovery of credential-parked work.
///
/// Proves a real production transition moves authRequired operations back
/// to eligible at successful matching authentication — through the actual
/// AppModel sign-in / restore flow, never by editing operations in test
/// code — and that wrong-account, failed, offline-preserved, and rejected
/// authentication cannot trigger it.
///
/// Synthetic identities only. Isolated SDK storage, temporary databases,
/// fake gateways, isolated simulator, blocked network transport.
/// No tokens, headers, bodies, IDs, or user data are logged.
final class Auth011CredentialRecoveryTests: XCTestCase {
    private let fixedNow = Date(timeIntervalSince1970: 1_753_660_800)
    private let userA = UUID(
        uuid: (0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0x4A, 0xAA, 0x8A, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA)
    )
    private let userB = UUID(
        uuid: (0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0x4B, 0xBB, 0x8B, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB)
    )

    /// Far-future deterministic SDK expiry: the blocked transport cannot
    /// satisfy a refresh, so sessions must read as live for the observed
    /// Authorization header to be the test's subject.
    private let sdkExpiresAt = Date(timeIntervalSince1970: 2_000_000_000)

    private struct RecoverySetup {
        let harness: Auth01Harness
        let mirroring: Auth01PersistenceMirroringAuthenticator
        let store: IntegratedPhase1Store
        let model: AppModel
        let profileID: UUID
        let probe: LocalDatabase
    }

    private func seedSDK(_ harness: Auth01Harness, userID: UUID) throws {
        try seedAuth01SDKSession(Auth01SDKSessionSeed(
            storage: harness.sdkStorage,
            storageKey: harness.sdkStorageKey,
            userID: userID,
            provider: .google,
            accessMarker: userID == userA ? Auth01Markers.accessA : Auth01Markers.accessB,
            refreshMarker: userID == userA ? Auth01Markers.refreshA : Auth01Markers.refreshB,
            expiresAt: sdkExpiresAt
        ))
    }

    private func sdkSessionFor(userID: UUID) throws -> Session {
        try Auth01Markers.sdkSession(
            userID: userID,
            provider: .google,
            accessMarker: userID == userA ? Auth01Markers.accessA : Auth01Markers.accessB,
            refreshMarker: userID == userA ? Auth01Markers.refreshA : Auth01Markers.refreshB,
            expiresAt: sdkExpiresAt
        )
    }

    private func sessionMaterialFor(userID: UUID) -> AuthenticationSessionMaterial {
        AuthenticationSessionMaterial(
            userID: userID,
            provider: .google,
            accessToken: userID == userA ? Auth01Markers.accessA : Auth01Markers.accessB,
            refreshToken: userID == userA ? Auth01Markers.refreshA : Auth01Markers.refreshB,
            expiresAt: fixedNow.addingTimeInterval(3600)
        )
    }

    /// Signs A in through the real AppModel flow on a worker-silent store
    /// (remote nil: enqueue happens, nothing is sent), then saves one
    /// legitimate sentinel check-in. All three operations stay pending.
    @MainActor
    private func signInAWithPendingCheckIn() async throws -> RecoverySetup {
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
        let mirroring = Auth01PersistenceMirroringAuthenticator(
            storage: harness.sdkStorage,
            storageKey: harness.sdkStorageKey,
            behavior: .failure(AuthenticationError.cancelled)
        )
        let service = SupabaseOAuthSessionService(
            client: harness.client,
            sessionStore: harness.sessionStore,
            oauthAuthenticator: mirroring,
            logger: NoOpPrivacySafeLogger(),
            clock: FixedClock(value: fixedNow)
        )
        let store = IntegratedPhase1Store(
            location: LocalStoreLocation(namespace: harness.namespace),
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain()),
            remote: nil
        )
        let model = makeTestAppModel(
            authService: service,
            store: store,
            analytics: Auth01RecordingAnalytics()
        )
        try mirroring.setBehavior(.success(sdkSessionFor(userID: userA)))
        model.signIn(provider: .google)
        await waitForAppModel { model.launchDestination == .question(.episodeFrequency) }
        XCTAssertEqual(model.userID, userA)
        XCTAssertEqual(harness.client.auth.currentSession?.user.id, userA)
        let profileID = try XCTUnwrap(model.profileID)
        try await store.saveCheckIn(auth01Sentinel(profileID: profileID), userID: userA)
        let probe = try LocalDatabase(path: auth01DatabasePath(namespace: harness.namespace))
        let ops = try await probe.operations(profileID: profileID)
        XCTAssertEqual(ops.count, 3)
        XCTAssertTrue(ops.allSatisfy { $0.state == .pending })
        return RecoverySetup(
            harness: harness,
            mirroring: mirroring,
            store: store,
            model: model,
            profileID: profileID,
            probe: probe
        )
    }

    /// Production engine over the shared database with the real RPC
    /// gateway and the production payload provider. The caller seeds the
    /// SDK session first.
    private func productionEngine(_ setup: RecoverySetup) -> SynchronizationEngine {
        SynchronizationEngine(
            database: setup.probe,
            payloadProvider: LocalDatabaseOutboundPayloadProvider(database: setup.probe),
            remote: SupabaseRemoteMutationGateway(
                client: setup.harness.client,
                identifier: SystemIdentifierGenerator(),
                transport: auth01BlockedFetch()
            ),
            clock: FixedClock(value: fixedNow),
            random: FixedUnitRandom(value: 0)
        )
    }

    /// Parks every operation as authRequired through the production
    /// engine under a mismatched SDK session: each operation reaches the
    /// credential guard, sends nothing, and is preserved. Returns the
    /// parked operations.
    @discardableResult
    private func parkAllOpsAsAuthRequired(_ setup: RecoverySetup) async throws -> [SynchronizationOperation] {
        try seedSDK(setup.harness, userID: userB)
        XCTAssertEqual(setup.harness.client.auth.currentSession?.user.id, userB)
        let engine = productionEngine(setup)
        let blockedBefore = setup.harness.blockedRequestCount
        var processed = 0
        for _ in 0 ..< 10 {
            guard try await engine.synchronizeNext(
                profileID: setup.profileID,
                authenticatedUserID: userA
            ) else {
                break
            }
            processed += 1
        }
        XCTAssertEqual(processed, 3)
        XCTAssertEqual(setup.harness.blockedRequestCount, blockedBefore)
        let parked = try await setup.probe.operations(profileID: setup.profileID)
        XCTAssertEqual(parked.count, 3)
        XCTAssertTrue(parked.allSatisfy { $0.state == .authRequired })
        XCTAssertTrue(parked.allSatisfy { $0.nextAttemptAt == nil })
        return parked
    }

    /// Matching reauthentication through the real AppModel sign-in flow
    /// recovers the parked check-in without any test-side operation edit:
    /// the original operation (identity, revisions, idempotency) becomes
    /// eligible and reaches the blocked transport under A's expected
    /// authorization. Every new request classifies expected; none is B
    /// or anonymous.
    @MainActor
    func testMatchingReauthenticationRecoversParkedWorkUnderA() async throws {
        let setup = try await signInAWithPendingCheckIn()
        Auth01NetworkBlocker.expect(
            host: setup.harness.sdkHost,
            expectedToken: Auth01Markers.accessA,
            unrelatedToken: Auth01Markers.accessB
        )
        let parked = try await parkAllOpsAsAuthRequired(setup)
        let parkedCheckIn = try XCTUnwrap(parked.first { $0.entityType == .checkIn })
        let parkedAttempts = parkedCheckIn.attemptCount

        // Fresh services over the same stores; the store carries the real
        // gateway so the production worker's sends hit the blocked
        // transport. A signs in again through the real flow.
        let recoveryService = SupabaseOAuthSessionService(
            client: setup.harness.client,
            sessionStore: setup.harness.sessionStore,
            oauthAuthenticator: setup.mirroring,
            logger: NoOpPrivacySafeLogger(),
            clock: FixedClock(value: fixedNow)
        )
        let gate = Auth011DispatchGate()
        let deadline = Task {
            try await Task.sleep(for: .seconds(5))
            await gate.releaseAll()
            XCTFail("Dispatch gate exceeded its deadline")
        }
        defer {
            deadline.cancel()
            Task { await gate.releaseAll() }
        }
        let blockedFetch = auth01BlockedFetch()
        let recoveryStore = IntegratedPhase1Store(
            location: LocalStoreLocation(namespace: setup.harness.namespace),
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain()),
            remote: SupabaseRemoteMutationGateway(
                client: setup.harness.client,
                identifier: SystemIdentifierGenerator(),
                transport: { request in
                    await gate.hold()
                    return try await blockedFetch(request)
                }
            )
        )
        let recoveryModel = makeTestAppModel(
            authService: recoveryService,
            store: recoveryStore,
            analytics: Auth01RecordingAnalytics()
        )
        try setup.mirroring.setBehavior(.success(sdkSessionFor(userID: userA)))
        let kindsBefore = Auth01NetworkBlocker.authKinds(forHost: setup.harness.sdkHost).count
        let blockedBefore = setup.harness.blockedRequestCount
        recoveryModel.signIn(provider: .google)

        // Each request is held after the production claim and credential
        // check. Earlier queue entries proceed through the same blocker.
        var observedArrivals = 0
        var heldCheckIn: SynchronizationOperation?
        for _ in 0 ..< 500 {
            let arrivals = await gate.count()
            if arrivals > observedArrivals {
                XCTAssertEqual(arrivals, observedArrivals + 1, "Unexpected concurrent dispatch")
                observedArrivals = arrivals
                let operations = try await setup.probe.operations(profileID: setup.profileID)
                let sameEntity = try XCTUnwrap(
                    operations.first { $0.entityType == .checkIn && $0.entityID == parkedCheckIn.entityID },
                    "Parked operation disappeared"
                )
                guard sameEntity.id == parkedCheckIn.id else {
                    XCTFail("Parked operation was replaced")
                    return
                }
                guard sameEntity.attemptCount <= parkedAttempts + 1 else {
                    XCTFail("Unexpected further check-in attempt")
                    return
                }
                if sameEntity.attemptCount == parkedAttempts + 1 {
                    heldCheckIn = sameEntity
                    break
                }
                await gate.releaseOne()
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let held = try XCTUnwrap(heldCheckIn, "Timed out waiting for the matching dispatch")
        // This is exactly the condition used by the former wait, while the
        // same operation remains in progress and has no transport result.
        XCTAssertGreaterThan(held.attemptCount, parkedAttempts)
        XCTAssertEqual(held.state, .syncing)
        XCTAssertNil(held.lastErrorCategory)
        XCTAssertEqual(held.id, parkedCheckIn.id)
        deadline.cancel()
        await gate.releaseAll()

        var completed: SynchronizationOperation?
        for _ in 0 ..< 500 {
            let operations = try await setup.probe.operations(profileID: setup.profileID)
            let current = try XCTUnwrap(
                operations.first { $0.entityType == .checkIn && $0.entityID == parkedCheckIn.entityID },
                "Parked operation disappeared after dispatch"
            )
            guard current.id == parkedCheckIn.id else {
                XCTFail("Parked operation was replaced after dispatch")
                return
            }
            guard current.attemptCount == parkedAttempts + 1 else {
                XCTFail("Unexpected attempt count after dispatch")
                return
            }
            if current.state != .syncing {
                completed = current
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let sent = try XCTUnwrap(completed, "Timed out waiting for the matching attempt to finish")
        XCTAssertEqual(sent.id, parkedCheckIn.id)
        XCTAssertEqual(sent.idempotencyKey, parkedCheckIn.idempotencyKey)
        XCTAssertEqual(sent.localRevision, parkedCheckIn.localRevision)
        XCTAssertEqual(sent.baseRevision, parkedCheckIn.baseRevision)
        XCTAssertEqual(sent.state, .failedRecoverable)
        XCTAssertEqual(sent.lastErrorCategory, .network)
        let newKinds = Array(Auth01NetworkBlocker.authKinds(forHost: setup.harness.sdkHost).dropFirst(kindsBefore))
        XCTAssertFalse(newKinds.isEmpty)
        XCTAssertTrue(newKinds.allSatisfy { $0 == .expected })
        XCTAssertGreaterThan(setup.harness.blockedRequestCount, blockedBefore)
        // Publication is a separate asynchronous outcome from the worker.
        await waitForAppModel { recoveryModel.accountAccessState == .signedInMatching }
        XCTAssertEqual(recoveryModel.userID, userA)
        XCTAssertEqual(recoveryModel.accountAccessState, .signedInMatching)
        XCTAssertEqual(setup.harness.client.auth.currentSession?.user.id, userA)
    }

    /// A wrong account cannot trigger recovery at any layer: the database
    /// transition rejects a mismatched owner, resume's ownership guard
    /// throws before recovery even when the flag is set, and a B sign-in
    /// through the real flow fails without remote work.
    @MainActor
    func testWrongAccountCannotTriggerRecovery() async throws {
        let setup = try await signInAWithPendingCheckIn()
        _ = try await parkAllOpsAsAuthRequired(setup)

        // Database layer: mismatched owner throws authorization and
        // changes nothing.
        do {
            _ = try await setup.probe.recoverCredentialParkedOperations(
                profileID: setup.profileID,
                owner: userB,
                now: fixedNow
            )
            XCTFail("Recovery with a mismatched owner must throw")
        } catch {
            XCTAssertEqual(error as? RemoteMutationError, .authorization)
        }
        let afterOwnerMismatch = try await setup.probe.operations(profileID: setup.profileID)
        XCTAssertTrue(afterOwnerMismatch.allSatisfy { $0.state == .authRequired })

        // Store layer: the transactional guard throws before recovery.
        do {
            _ = try await setup.store.resume(
                session: sessionMaterialFor(userID: userB),
                credentialRecovery: true
            )
            XCTFail("Resume with a mismatched owner must throw")
        } catch {
            XCTAssertEqual(error as? AuthenticationError, .wrongAccount)
        }
        let afterGuardReject = try await setup.probe.operations(profileID: setup.profileID)
        XCTAssertTrue(afterGuardReject.allSatisfy { $0.state == .authRequired })

        // Application layer: B sign-in fails with no remote work.
        let gateway = Auth01RecordingGateway()
        let wrongAccountStore = IntegratedPhase1Store(
            location: LocalStoreLocation(namespace: setup.harness.namespace),
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain()),
            remote: gateway
        )
        let wrongAccountService = SupabaseOAuthSessionService(
            client: setup.harness.client,
            sessionStore: setup.harness.sessionStore,
            oauthAuthenticator: setup.mirroring,
            logger: NoOpPrivacySafeLogger(),
            clock: FixedClock(value: fixedNow)
        )
        let wrongAccountModel = makeTestAppModel(
            authService: wrongAccountService,
            store: wrongAccountStore,
            analytics: Auth01RecordingAnalytics()
        )
        try setup.mirroring.setBehavior(.success(sdkSessionFor(userID: userB)))
        wrongAccountModel.signIn(provider: .google)
        await waitForAppModel { wrongAccountModel.accountAccessState == .wrongAccount }
        await auth01AssertNoGatewayTraffic(gateway)
        let afterWrongSignIn = try await setup.probe.operations(profileID: setup.profileID)
        XCTAssertTrue(afterWrongSignIn.allSatisfy { $0.state == .authRequired })
        XCTAssertEqual(try setup.harness.sessionStore.readIdentity()?.userID, userA)
    }

    /// Failed authentication cannot trigger recovery: no resume, no
    /// worker, no remote work, parked operations untouched.
    @MainActor
    func testFailedAuthenticationCannotTriggerRecovery() async throws {
        let setup = try await signInAWithPendingCheckIn()
        _ = try await parkAllOpsAsAuthRequired(setup)
        let gateway = Auth01RecordingGateway()
        let failedStore = IntegratedPhase1Store(
            location: LocalStoreLocation(namespace: setup.harness.namespace),
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain()),
            remote: gateway
        )
        let failedService = SupabaseOAuthSessionService(
            client: setup.harness.client,
            sessionStore: setup.harness.sessionStore,
            oauthAuthenticator: setup.mirroring,
            logger: NoOpPrivacySafeLogger(),
            clock: FixedClock(value: fixedNow)
        )
        let failedModel = makeTestAppModel(
            authService: failedService,
            store: failedStore,
            analytics: Auth01RecordingAnalytics()
        )
        setup.mirroring.setBehavior(.failure(AuthenticationError.cancelled))
        failedModel.signIn(provider: .google)
        await waitForAppModel { failedModel.authenticationState == .cancelled }
        await auth01AssertNoGatewayTraffic(gateway)
        let afterFailure = try await setup.probe.operations(profileID: setup.profileID)
        XCTAssertTrue(afterFailure.allSatisfy { $0.state == .authRequired })
    }

    /// An offline-preserved restore keeps local access and runs the
    /// worker, but must not recover credential-parked work: a fresh
    /// pending check-in syncs (proving the worker completed a pass)
    /// while the parked check-in is never claimed. Recovery happens
    /// only in resume before the worker launches, so once the worker
    /// drains, the parked operation can no longer become eligible.
    @MainActor
    func testOfflineFallbackCannotTriggerRecovery() async throws {
        let setup = try await signInAWithPendingCheckIn()
        let parked = try await parkAllOpsAsAuthRequired(setup)
        let parkedCheckIn = try XCTUnwrap(parked.first { $0.entityType == .checkIn })
        let parkedAttempts = parkedCheckIn.attemptCount
        // Fresh eligible work through the production save path (no manual
        // operation edit): stays pending on the worker-silent setup store.
        // A distinct local date keeps the second submission unique.
        let freshCheckIn = SubmittedCheckIn(
            id: UUID(),
            profileID: setup.profileID,
            reportedForLocalDate: "2026-07-28",
            reportedTimezoneID: "Asia/Calcutta",
            occurrence: .yes,
            perceivedIntensity: nil,
            presentState: .fineNow,
            spcOutcome: .calmer,
            postEpisodeSupport: .calmingAudio,
            sleepHelpOutcome: nil,
            note: "auth01-sentinel-second",
            createdAt: fixedNow,
            updatedAt: fixedNow,
            revision: 1,
            deletedAt: nil
        )
        try await setup.store.saveCheckIn(freshCheckIn, userID: userA)
        let gateway = Auth01RecordingGateway()
        let offlineStore = IntegratedPhase1Store(
            location: LocalStoreLocation(namespace: setup.harness.namespace),
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain()),
            remote: gateway
        )
        let offlineModel = makeTestAppModel(
            authService: ScriptedOAuthSessionService(restoreResult: .preservedOffline(
                sessionMaterialFor(userID: userA),
                classification: .network
            )),
            store: offlineStore,
            analytics: Auth01RecordingAnalytics()
        )
        offlineModel.activate()
        await waitForAppModel { offlineModel.launchDestination != .loading }
        // Offline access is preserved (the flow ran): published locally.
        XCTAssertEqual(offlineModel.accountAccessState, .signedInMatching)
        XCTAssertEqual(offlineModel.userID, userA)
        XCTAssertEqual(offlineModel.profileID, setup.profileID)
        // The worker completed a pass: the fresh check-in synced.
        // Queue rows carry the entity id, so match on entityID.
        var workerRan = false
        for _ in 0 ..< 500 {
            let current = try await setup.probe.operations(profileID: setup.profileID)
            if let fresh = current.first(where: { $0.entityID == freshCheckIn.id }),
               fresh.state == .synced
            {
                workerRan = true
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(workerRan, "Worker never synced the fresh check-in")
        let after = try await setup.probe.operations(profileID: setup.profileID)
        let untouched = try XCTUnwrap(after.first { $0.entityID == parkedCheckIn.entityID })
        XCTAssertEqual(untouched.id, parkedCheckIn.id)
        XCTAssertEqual(untouched.state, .authRequired)
        XCTAssertEqual(untouched.attemptCount, parkedAttempts)
        XCTAssertEqual(untouched.lastErrorCategory, .authentication)
    }

    /// A candidate rejected at acceptance (SDK holds B while the
    /// candidate is A) never reaches resume: no recovery, no remote
    /// work, parked operations untouched.
    @MainActor
    func testRejectedCandidateCannotTriggerRecovery() async throws {
        let setup = try await signInAWithPendingCheckIn()
        _ = try await parkAllOpsAsAuthRequired(setup)
        // Scripted (non-mirroring) provider returns A while the SDK
        // stays B: rejection between validation and acceptance.
        let scripted = ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled))
        try scripted.setBehavior(.success(sdkSessionFor(userID: userA)))
        try seedSDK(setup.harness, userID: userB)
        XCTAssertEqual(setup.harness.client.auth.currentSession?.user.id, userB)
        let gateway = Auth01RecordingGateway()
        let rejectedStore = IntegratedPhase1Store(
            location: LocalStoreLocation(namespace: setup.harness.namespace),
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain()),
            remote: gateway
        )
        let rejectedService = SupabaseOAuthSessionService(
            client: setup.harness.client,
            sessionStore: setup.harness.sessionStore,
            oauthAuthenticator: scripted,
            logger: NoOpPrivacySafeLogger(),
            clock: FixedClock(value: fixedNow)
        )
        let rejectedModel = makeTestAppModel(
            authService: rejectedService,
            store: rejectedStore,
            analytics: Auth01RecordingAnalytics()
        )
        rejectedModel.signIn(provider: .google)
        await waitForAppModel { rejectedModel.authenticationState == .failed }
        await auth01AssertNoGatewayTraffic(gateway)
        let afterRejection = try await setup.probe.operations(profileID: setup.profileID)
        XCTAssertTrue(afterRejection.allSatisfy { $0.state == .authRequired })
    }

    /// Prerequisite A regression (AUTH-1C): an unexpired stored A with
    /// NO SDK session restores as `.fresh` with empty credentials. That
    /// tag alone must not recover parked work. Exercised through the
    /// actual restore service and `AppModel.activate`: local access
    /// stays usable and a fresh pending check-in syncs (a completed
    /// worker pass), while the parked check-in keeps its exact state,
    /// attempts, timestamps, and revisions — it is not unparked and
    /// re-parked by an incorrect retry.
    @MainActor
    func testFreshStoredIdentityWithoutSDKSessionDoesNotRecoverParkedWork() async throws {
        let setup = try await signInAWithPendingCheckIn()
        let parked = try await parkAllOpsAsAuthRequired(setup)
        let parkedCheckIn = try XCTUnwrap(parked.first { $0.entityType == .checkIn })

        let freshCheckIn = SubmittedCheckIn(
            id: UUID(),
            profileID: setup.profileID,
            reportedForLocalDate: "2026-07-28",
            reportedTimezoneID: "Asia/Calcutta",
            occurrence: .yes,
            perceivedIntensity: nil,
            presentState: .fineNow,
            spcOutcome: .calmer,
            postEpisodeSupport: .calmingAudio,
            sleepHelpOutcome: nil,
            note: "auth01-sentinel-second",
            createdAt: fixedNow,
            updatedAt: fixedNow,
            revision: 1,
            deletedAt: nil
        )
        try await setup.store.saveCheckIn(freshCheckIn, userID: userA)

        // Cold state: stored A is unexpired, SDK storage is empty.
        try setup.harness.sdkStorage.remove(key: setup.harness.sdkStorageKey)
        XCTAssertNil(setup.harness.client.auth.currentSession)
        try setup.harness.sessionStore.writeIdentity(AuthenticationIdentityRecord(
            userID: userA,
            provider: .google,
            expiresAt: fixedNow.addingTimeInterval(3600)
        ))

        let gateway = Auth01RecordingGateway()
        let coldStore = IntegratedPhase1Store(
            location: LocalStoreLocation(namespace: setup.harness.namespace),
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain()),
            remote: gateway
        )
        let coldService = SupabaseOAuthSessionService(
            client: setup.harness.client,
            sessionStore: setup.harness.sessionStore,
            oauthAuthenticator: setup.mirroring,
            logger: NoOpPrivacySafeLogger(),
            clock: FixedClock(value: fixedNow)
        )
        let coldModel = makeTestAppModel(
            authService: coldService,
            store: coldStore,
            analytics: Auth01RecordingAnalytics()
        )
        coldModel.activate()
        await waitForAppModel { coldModel.accountAccessState == .signedInMatching }

        // Local offline access remains usable.
        XCTAssertEqual(coldModel.userID, userA)
        XCTAssertEqual(coldModel.profileID, setup.profileID)

        // A completed worker pass is observed through fresh work syncing.
        var workerRan = false
        for _ in 0 ..< 500 {
            let current = try await setup.probe.operations(profileID: setup.profileID)
            if let fresh = current.first(where: { $0.entityID == freshCheckIn.id }),
               fresh.state == .synced
            {
                workerRan = true
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(workerRan, "Worker never completed a pass over fresh work")

        let after = try await setup.probe.operations(profileID: setup.profileID)
        let untouched = try XCTUnwrap(after.first { $0.entityID == parkedCheckIn.entityID })
        XCTAssertEqual(untouched.id, parkedCheckIn.id)
        XCTAssertEqual(untouched.state, .authRequired)
        XCTAssertEqual(untouched.attemptCount, parkedCheckIn.attemptCount)
        XCTAssertEqual(untouched.lastErrorCategory, .authentication)
        XCTAssertEqual(untouched.localRevision, parkedCheckIn.localRevision)
        XCTAssertEqual(untouched.baseRevision, parkedCheckIn.baseRevision)
        XCTAssertEqual(untouched.updatedAt, parkedCheckIn.updatedAt)
        XCTAssertNil(untouched.nextAttemptAt)
    }

    /// Positive cold control: the same stored A WITH a matching SDK
    /// session is verified authorization, so parked work recovers and
    /// is acknowledged under A.
    @MainActor
    func testFreshStoredIdentityWithMatchingSDKSessionRecoversParkedWork() async throws {
        let setup = try await signInAWithPendingCheckIn()
        let parked = try await parkAllOpsAsAuthRequired(setup)
        let parkedCheckIn = try XCTUnwrap(parked.first { $0.entityType == .checkIn })

        try seedSDK(setup.harness, userID: userA)
        try setup.harness.sessionStore.writeIdentity(AuthenticationIdentityRecord(
            userID: userA,
            provider: .google,
            expiresAt: fixedNow.addingTimeInterval(3600)
        ))
        let gateway = Auth01RecordingGateway()
        let coldStore = IntegratedPhase1Store(
            location: LocalStoreLocation(namespace: setup.harness.namespace),
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain()),
            remote: gateway
        )
        let coldService = SupabaseOAuthSessionService(
            client: setup.harness.client,
            sessionStore: setup.harness.sessionStore,
            oauthAuthenticator: setup.mirroring,
            logger: NoOpPrivacySafeLogger(),
            clock: FixedClock(value: fixedNow)
        )
        let coldModel = makeTestAppModel(
            authService: coldService,
            store: coldStore,
            analytics: Auth01RecordingAnalytics()
        )
        coldModel.activate()
        await waitForAppModel { coldModel.accountAccessState == .signedInMatching }

        var recovered = false
        for _ in 0 ..< 500 {
            let current = try await setup.probe.operations(profileID: setup.profileID)
            if let checkIn = current.first(where: { $0.entityID == parkedCheckIn.entityID }),
               checkIn.state == .synced
            {
                recovered = true
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(recovered, "Verified fresh A must recover parked work")
        XCTAssertEqual(setup.harness.client.auth.currentSession?.user.id, userA)
    }

    /// SDK disappearance during interactive preparation (the SDK session
    /// is removed as durable acceptance writes the identity) must keep
    /// parked work parked: activation rechecks ownership before resume,
    /// and publication is then refused by the existing final recheck.
    @MainActor
    func testInteractiveRecoverySkipsWhenSDKDisappearsDuringPreparation() async throws {
        let setup = try await signInAWithPendingCheckIn()
        let parked = try await parkAllOpsAsAuthRequired(setup)
        let parkedCheckIn = try XCTUnwrap(parked.first { $0.entityType == .checkIn })

        final class SDKRemovingStore: SessionSecretStore, @unchecked Sendable {
            let base: KeychainSessionStore
            let sdkStorage: Auth01InMemoryAuthStorage
            let sdkKey: String
            init(base: KeychainSessionStore, sdkStorage: Auth01InMemoryAuthStorage, sdkKey: String) {
                self.base = base
                self.sdkStorage = sdkStorage
                self.sdkKey = sdkKey
            }

            func readIdentity() throws -> AuthenticationIdentityRecord? {
                try base.readIdentity()
            }

            func writeIdentity(_ identity: AuthenticationIdentityRecord) throws {
                try base.writeIdentity(identity)
                try? sdkStorage.remove(key: sdkKey)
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

        let removingStore = SDKRemovingStore(
            base: setup.harness.sessionStore,
            sdkStorage: setup.harness.sdkStorage,
            sdkKey: setup.harness.sdkStorageKey
        )
        let gateway = Auth01RecordingGateway()
        let store = IntegratedPhase1Store(
            location: LocalStoreLocation(namespace: setup.harness.namespace),
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain()),
            remote: gateway
        )
        let service = SupabaseOAuthSessionService(
            client: setup.harness.client,
            sessionStore: removingStore,
            oauthAuthenticator: setup.mirroring,
            logger: NoOpPrivacySafeLogger(),
            clock: FixedClock(value: fixedNow)
        )
        let model = makeTestAppModel(
            authService: service,
            store: store,
            analytics: Auth01RecordingAnalytics()
        )
        try setup.mirroring.setBehavior(.success(sdkSessionFor(userID: userA)))
        model.signIn(provider: .google)
        await waitForAppModel { model.accountAccessState == .wrongAccount }
        XCTAssertNotEqual(model.launchDestination, .home)

        let after = try await setup.probe.operations(profileID: setup.profileID)
        let untouched = try XCTUnwrap(after.first { $0.entityID == parkedCheckIn.entityID })
        XCTAssertEqual(untouched.state, .authRequired)
        XCTAssertEqual(untouched.attemptCount, parkedCheckIn.attemptCount)
        XCTAssertEqual(untouched.updatedAt, parkedCheckIn.updatedAt)
    }

    /// The resume default skips recovery: activation still succeeds for
    /// the matching owner, but parked work stays parked until a caller
    /// with verified authentication opts in.
    @MainActor
    func testResumeDefaultSkipsRecovery() async throws {
        let setup = try await signInAWithPendingCheckIn()
        let parked = try await parkAllOpsAsAuthRequired(setup)
        let parkedCheckIn = try XCTUnwrap(parked.first { $0.entityType == .checkIn })
        let snapshot = try await setup.store.resume(session: sessionMaterialFor(userID: userA))
        XCTAssertEqual(snapshot.profile.accountUserID, userA)
        let afterDefault = try await setup.probe.operations(profileID: setup.profileID)
        let checkInAfter = try XCTUnwrap(afterDefault.first { $0.entityType == .checkIn })
        XCTAssertEqual(checkInAfter.state, .authRequired)
        XCTAssertEqual(checkInAfter.attemptCount, parkedCheckIn.attemptCount)
        XCTAssertEqual(checkInAfter.lastErrorCategory, .authentication)
    }
}
