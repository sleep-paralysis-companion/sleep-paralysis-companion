import Foundation
@testable import SleepParalysisCompanion
import Supabase
import XCTest

/// AUTH-2.1 local-deletion failure and replacement-race coverage.
///
/// Synthetic A/B accounts, isolated temporary stores, blocked transport.
/// No live OAuth, production data, credentials in logs, or wellness data.
/// Complements `Auth01DIntegratedRecoveryTests`: that suite keeps the
/// success and revocation controls; this file proves the failure paths
/// fail closed, stay retryable, and never clear a replacement identity.
final class Auth21DeletionRecoveryTests: XCTestCase {
    private let fixedNow = Date(timeIntervalSince1970: 1_753_660_800)
    private let userA = UUID(
        uuid: (0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0x4A, 0xAA, 0x8A, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA)
    )
    private let userB = UUID(
        uuid: (0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0x4B, 0xBB, 0x8A, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB)
    )

    private func sessionMaterial(userID: UUID, expiresAt: Date? = nil) -> AuthenticationSessionMaterial {
        let isA = userID == userA
        return AuthenticationSessionMaterial(
            userID: userID,
            provider: .google,
            accessToken: isA ? Auth01Markers.accessA : Auth01Markers.accessB,
            refreshToken: isA ? Auth01Markers.refreshA : Auth01Markers.refreshB,
            expiresAt: expiresAt ?? fixedNow.addingTimeInterval(3600)
        )
    }

    private func sdkSession(userID: UUID, expiresAt: Date? = nil) throws -> Session {
        try Auth01Markers.sdkSession(
            userID: userID,
            provider: .google,
            accessMarker: userID == userA ? Auth01Markers.accessA : Auth01Markers.accessB,
            refreshMarker: userID == userA ? Auth01Markers.refreshA : Auth01Markers.refreshB,
            expiresAt: expiresAt ?? fixedNow.addingTimeInterval(3600)
        )
    }

    @MainActor
    private func makeSignedInModel(
        harness: Auth01Harness,
        faultStore: Auth21FaultSessionStore
    ) async throws -> (AppModel, UUID) {
        let service = try SupabaseOAuthSessionService(
            client: harness.client,
            sessionStore: faultStore,
            oauthAuthenticator: Auth01PersistenceMirroringAuthenticator(
                storage: harness.sdkStorage,
                storageKey: harness.sdkStorageKey,
                behavior: .success(sdkSession(userID: userA))
            ),
            logger: NoOpPrivacySafeLogger(),
            clock: FixedClock(value: fixedNow)
        )
        let sessionA = sessionMaterial(userID: userA)
        let snapshot = try await harness.store.resume(session: sessionA)
        try await auth01CompleteOnboarding(harness: harness, profileID: snapshot.profile.id, userID: userA)
        try await harness.store.saveCheckIn(auth01Sentinel(profileID: snapshot.profile.id), userID: userA)
        let model = makeTestAppModel(authService: service, store: harness.store)
        model.signIn(provider: .google)
        await waitForAppModel { model.launchDestination == .home }
        XCTAssertTrue(model.checkIns.contains { $0.note == "auth01-sentinel" })
        return (model, snapshot.profile.id)
    }

    private func waitForGateEntry(_ gate: Auth01ParkGate, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0 ..< 200 {
            if gate.entryCount >= 1 {
                return
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Cleanup never reached its suspension point.", file: file, line: line)
    }

    /// Keychain reads fail after the database wipe: fail closed with the
    /// honest message, keep the identity, and finish via idempotent retry.
    @MainActor
    func testDeleteAllLocalDataFailsClosedWhenKeychainReadFails() async throws {
        addTeardownBlock { UserDefaults.standard.removeObject(forKey: AppModel.localDeletionCleanupPendingKey) }
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
        let faultStore = Auth21FaultSessionStore(keychain: harness.keychain)
        let (model, profileID) = try await makeSignedInModel(harness: harness, faultStore: faultStore)
        await serviceReadFaultAfterDBWipe(model: model, faultStore: faultStore)

        model.deleteAllLocalData()
        await waitForAppModel { model.launchDestination == .recoverableError }
        XCTAssertEqual(model.deletionCleanupFailure, .storageLocked)
        XCTAssertEqual(
            model.localDeletionRecoveryPresentation?.title,
            "Device storage is locked"
        )
        XCTAssertNil(model.userID)
        XCTAssertNil(model.profileID)
        XCTAssertTrue(model.checkIns.isEmpty)
        XCTAssertTrue(UserDefaults.standard.bool(forKey: AppModel.localDeletionCleanupPendingKey))
        let probe = try LocalDatabase(path: auth01DatabasePath(namespace: harness.namespace))
        let wipedProfile = try await probe.profile(id: profileID)
        XCTAssertNil(wipedProfile)

        // Retry while reads still fail stays fail-closed without clearing the record.
        model.retryRecoverableError()
        await waitForAppModel {
            model.launchDestination == .recoverableError &&
                model.deletionCleanupFailure == .storageLocked &&
                !model.isDeletionCleanupRunning
        }
        XCTAssertEqual(model.launchDestination, .recoverableError)
        XCTAssertTrue(UserDefaults.standard.bool(forKey: AppModel.localDeletionCleanupPendingKey))

        faultStore.failReads = false
        if let supabaseService = model.authentication as? SupabaseOAuthSessionService {
            await supabaseService.setDeletionCleanupInterception(nil)
        }
        model.retryRecoverableError()
        await waitForAppModel { model.launchDestination == .splash }
        XCTAssertNil(try harness.sessionStore.readIdentity())
        XCTAssertFalse(UserDefaults.standard.bool(forKey: AppModel.localDeletionCleanupPendingKey))
    }

    @MainActor
    private func serviceReadFaultAfterDBWipe(model: AppModel, faultStore: Auth21FaultSessionStore) async {
        guard let supabaseService = model.authentication as? SupabaseOAuthSessionService else { return }
        await supabaseService.setDeletionCleanupInterception {
            faultStore.failReads = true
        }
    }

    /// Partial slot deletion (identity cleared, legacy throws) fails
    /// closed, preserves the surviving legacy slot, and finishes on retry.
    @MainActor
    func testDeleteAllLocalDataFailsClosedOnPartialLegacyDelete() async throws {
        addTeardownBlock { UserDefaults.standard.removeObject(forKey: AppModel.localDeletionCleanupPendingKey) }
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
        let faultStore = Auth21FaultSessionStore(keychain: harness.keychain)
        try faultStore.writeLegacyForTest(sessionMaterial(userID: userA))
        faultStore.failLegacyDeletes = true
        let (model, _) = try await makeSignedInModel(harness: harness, faultStore: faultStore)

        model.deleteAllLocalData()
        await waitForAppModel { model.launchDestination == .recoverableError }
        XCTAssertNil(model.userID)
        XCTAssertNil(try harness.sessionStore.readIdentity())
        XCTAssertEqual(try harness.sessionStore.readLegacyMaterial()?.userID, userA)
        XCTAssertTrue(UserDefaults.standard.bool(forKey: AppModel.localDeletionCleanupPendingKey))

        faultStore.failLegacyDeletes = false
        model.retryRecoverableError()
        await waitForAppModel { model.launchDestination == .splash }
        XCTAssertNil(try harness.sessionStore.readIdentity())
        XCTAssertNil(try harness.sessionStore.readLegacyMaterial())
        XCTAssertFalse(UserDefaults.standard.bool(forKey: AppModel.localDeletionCleanupPendingKey))
    }

    /// A nil-to-B swap during the SDK await refuses without deleting the
    /// replacement and leaves the displaced SDK session untouched.
    @MainActor
    func testClearLocalSessionAfterDeletionRefusesNilToBReplacement() async throws {
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
        let service = harness.service
        let gate = Auth01ParkGate()
        addTeardownBlock { gate.release() }
        await service.setDeletionCleanupInterception { await gate.park() }
        let blockedBefore = harness.blockedRequestCount

        let task = Task { try await service.clearLocalSessionAfterDeletion(expectedUserID: userA) }
        await waitForGateEntry(gate)
        let attemptB = UUID()
        try harness.sessionStore.writeIdentity(AuthenticationIdentityRecord(
            userID: userB,
            provider: .google,
            expiresAt: fixedNow.addingTimeInterval(3600)
        ))
        await service.markAcceptedAttempt(attemptB)
        try seedAuth01SDKSession(Auth01SDKSessionSeed(
            storage: harness.sdkStorage,
            storageKey: harness.sdkStorageKey,
            userID: userB,
            provider: .google,
            accessMarker: Auth01Markers.accessB,
            refreshMarker: Auth01Markers.refreshB,
            expiresAt: Date(timeIntervalSince1970: 2_000_000_000)
        ))
        gate.release()
        let result = await task.result
        guard case let .failure(error) = result else {
            return XCTFail("Nil-to-B replacement must refuse cleanup.")
        }
        XCTAssertEqual(error as? AuthenticationError, .wrongAccount)
        XCTAssertEqual(try harness.sessionStore.readIdentity()?.userID, userB)
        let trackedB = await service.trackedAcceptedAttemptID
        XCTAssertEqual(trackedB, attemptB)
        XCTAssertEqual(harness.client.auth.currentSession?.user.id, userB)
        XCTAssertEqual(harness.blockedRequestCount, blockedBefore)
        await service.setDeletionCleanupInterception(nil)
    }

    /// An A-to-B swap during the SDK await refuses without deleting B and
    /// without revoking the displaced SDK session.
    @MainActor
    func testClearLocalSessionAfterDeletionRefusesAToBReplacement() async throws {
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
        let service = harness.service
        let attemptA = UUID()
        try harness.sessionStore.writeIdentity(AuthenticationIdentityRecord(
            userID: userA,
            provider: .google,
            expiresAt: fixedNow.addingTimeInterval(3600)
        ))
        await service.markAcceptedAttempt(attemptA)
        try seedAuth01SDKSession(Auth01SDKSessionSeed(
            storage: harness.sdkStorage,
            storageKey: harness.sdkStorageKey,
            userID: userA,
            provider: .google,
            accessMarker: Auth01Markers.accessA,
            refreshMarker: Auth01Markers.refreshA,
            expiresAt: Date(timeIntervalSince1970: 2_000_000_000)
        ))
        let gate = Auth01ParkGate()
        addTeardownBlock { gate.release() }
        await service.setDeletionCleanupInterception { await gate.park() }
        let blockedBefore = harness.blockedRequestCount

        let task = Task { try await service.clearLocalSessionAfterDeletion(expectedUserID: userA) }
        await waitForGateEntry(gate)
        let attemptB = UUID()
        try harness.sessionStore.writeIdentity(AuthenticationIdentityRecord(
            userID: userB,
            provider: .google,
            expiresAt: fixedNow.addingTimeInterval(3600)
        ))
        await service.markAcceptedAttempt(attemptB)
        try seedAuth01SDKSession(Auth01SDKSessionSeed(
            storage: harness.sdkStorage,
            storageKey: harness.sdkStorageKey,
            userID: userB,
            provider: .google,
            accessMarker: Auth01Markers.accessB,
            refreshMarker: Auth01Markers.refreshB,
            expiresAt: Date(timeIntervalSince1970: 2_000_000_000)
        ))
        gate.release()
        let result = await task.result
        guard case let .failure(error) = result else {
            return XCTFail("A-to-B replacement must refuse cleanup.")
        }
        XCTAssertEqual(error as? AuthenticationError, .wrongAccount)
        XCTAssertEqual(try harness.sessionStore.readIdentity()?.userID, userB)
        let trackedSwap = await service.trackedAcceptedAttemptID
        XCTAssertEqual(trackedSwap, attemptB)
        XCTAssertEqual(harness.client.auth.currentSession?.user.id, userB)
        XCTAssertEqual(harness.blockedRequestCount, blockedBefore)
        await service.setDeletionCleanupInterception(nil)
    }

    /// A newer same-user acceptance during the SDK await refuses: a
    /// userID-only check would delete the replacement, the full-record
    /// check preserves it.
    @MainActor
    func testClearLocalSessionAfterDeletionRefusesNewerSameUserAcceptance() async throws {
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
        let service = harness.service
        let attemptA1 = UUID()
        try harness.sessionStore.writeIdentity(AuthenticationIdentityRecord(
            userID: userA,
            provider: .google,
            expiresAt: fixedNow.addingTimeInterval(3600)
        ))
        await service.markAcceptedAttempt(attemptA1)
        try seedAuth01SDKSession(Auth01SDKSessionSeed(
            storage: harness.sdkStorage,
            storageKey: harness.sdkStorageKey,
            userID: userA,
            provider: .google,
            accessMarker: Auth01Markers.accessA,
            refreshMarker: Auth01Markers.refreshA,
            expiresAt: Date(timeIntervalSince1970: 2_000_000_000)
        ))
        let gate = Auth01ParkGate()
        addTeardownBlock { gate.release() }
        await service.setDeletionCleanupInterception { await gate.park() }

        let task = Task { try await service.clearLocalSessionAfterDeletion(expectedUserID: userA) }
        await waitForGateEntry(gate)
        let attemptA2 = UUID()
        let renewedExpiry = fixedNow.addingTimeInterval(7200)
        try harness.sessionStore.writeIdentity(AuthenticationIdentityRecord(
            userID: userA,
            provider: .google,
            expiresAt: renewedExpiry
        ))
        await service.markAcceptedAttempt(attemptA2)
        gate.release()
        let result = await task.result
        guard case let .failure(error) = result else {
            return XCTFail("Newer same-user acceptance must refuse stale cleanup.")
        }
        XCTAssertEqual(error as? AuthenticationError, .invalidState)
        let storedRenewed = try harness.sessionStore.readIdentity()
        XCTAssertEqual(
            storedRenewed,
            AuthenticationIdentityRecord(userID: userA, provider: .google, expiresAt: renewedExpiry)
        )
        let trackedRenewed = await service.trackedAcceptedAttemptID
        XCTAssertEqual(trackedRenewed, attemptA2)
        XCTAssertEqual(harness.client.auth.currentSession?.user.id, userA)
        await service.setDeletionCleanupInterception(nil)
    }

    /// Unchanged A with a matching SDK session still clears both slots:
    /// ordinary offline local cleanup keeps working.
    @MainActor
    func testClearLocalSessionAfterDeletionSucceedsWithoutReplacement() async throws {
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
        let service = harness.service
        try harness.sessionStore.writeIdentity(AuthenticationIdentityRecord(
            userID: userA,
            provider: .google,
            expiresAt: fixedNow.addingTimeInterval(3600)
        ))
        try seedAuth01SDKSession(Auth01SDKSessionSeed(
            storage: harness.sdkStorage,
            storageKey: harness.sdkStorageKey,
            userID: userA,
            provider: .google,
            accessMarker: Auth01Markers.accessA,
            refreshMarker: Auth01Markers.refreshA,
            expiresAt: Date(timeIntervalSince1970: 2_000_000_000)
        ))

        try await service.clearLocalSessionAfterDeletion(expectedUserID: userA)
        XCTAssertNil(try harness.sessionStore.readIdentity())
        XCTAssertNil(try harness.sessionStore.readLegacyMaterial())
        XCTAssertNil(harness.client.auth.currentSession)
        XCTAssertFalse(Auth01NetworkBlocker.authKinds(forHost: harness.sdkHost).contains(.unrelated))
    }

    /// An interrupted deletion survives relaunch: ordinary restore is
    /// blocked past the pending flag, no profile is recreated, no work is
    /// enqueued, and the pending retry finishes the job idempotently.
    @MainActor
    func testInterruptedDeletionFailsClosedOnRelaunch() async throws {
        addTeardownBlock { UserDefaults.standard.removeObject(forKey: AppModel.localDeletionCleanupPendingKey) }
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
        let faultStore = Auth21FaultSessionStore(keychain: harness.keychain)
        faultStore.failDeletes = true
        let (model, profileID) = try await makeSignedInModel(harness: harness, faultStore: faultStore)
        model.deleteAllLocalData()
        await waitForAppModel { model.launchDestination == .recoverableError }

        // First rebuild over the same fixtures: ordinary restore must not
        // run past the pending flag.
        let rebuilt = makeRebuiltModel(harness: harness)
        rebuilt.activate()
        await waitForAppModel { rebuilt.launchDestination == .recoverableError }
        XCTAssertEqual(
            rebuilt.feedbackMessage,
            "Local data cleanup did not finish. Try again to complete it."
        )
        XCTAssertNil(rebuilt.userID)
        XCTAssertNil(rebuilt.profileID)
        let relaunchProfile = try await rebuiltStore(harness: harness).profileID(forAccountUserID: userA)
        XCTAssertNil(relaunchProfile)
        let probe = try LocalDatabase(path: auth01DatabasePath(namespace: harness.namespace))
        let pendingOps = try await probe.operations(profileID: profileID)
        XCTAssertTrue(pendingOps.isEmpty)
        XCTAssertEqual(try harness.sessionStore.readIdentity()?.userID, userA)

        // The pending retry finishes the unfinished session clear only.
        faultStore.failDeletes = false
        rebuilt.retryRecoverableError()
        await waitForAppModel { rebuilt.launchDestination == .splash }
        XCTAssertNil(try harness.sessionStore.readIdentity())
        XCTAssertFalse(UserDefaults.standard.bool(forKey: AppModel.localDeletionCleanupPendingKey))

        // Second clean relaunch stays signed out with no recreated profile.
        let clean = makeRebuiltModel(harness: harness)
        clean.activate()
        await waitForAppModel { clean.launchDestination == .splash }
        XCTAssertEqual(clean.accountAccessState, .signedOut)
        XCTAssertNil(clean.userID)
        let cleanProfile = try await rebuiltStore(harness: harness).profileID(forAccountUserID: userA)
        XCTAssertNil(cleanProfile)
    }

    /// Without a cleanup marker an empty database enters ordinary onboarding.
    /// Pending cleanup above must still block that route and finish the deletion.
    @MainActor
    func testRestoreWithoutDeletionPendingRequiresExistingProfile() async throws {
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
        try harness.sessionStore.writeIdentity(AuthenticationIdentityRecord(
            userID: userA,
            provider: .google,
            expiresAt: fixedNow.addingTimeInterval(3600)
        ))

        let model = makeRebuiltModel(harness: harness)
        model.activate()
        await waitForAppModel { model.launchDestination != .loading }
        XCTAssertEqual(model.launchDestination, .splash)
        XCTAssertNil(model.userID)
        XCTAssertNil(model.profileID)
        XCTAssertEqual(try harness.sessionStore.readIdentity()?.userID, userA)
        let store = rebuiltStore(harness: harness)
        let hint = try await store.savedAccountEntryHint()
        XCTAssertEqual(hint, .empty)

        // Positive control with the same identity and an existing local owner.
        let profile = try await store.resume(session: Phase1BFixture.session(userID: userA)).profile
        let returning = makeRebuiltModel(harness: harness)
        returning.activate()
        await waitForAppModel { returning.launchDestination != .loading }
        XCTAssertEqual(returning.launchDestination, .question(.episodeFrequency))
        XCTAssertEqual(returning.userID, userA)
        XCTAssertEqual(returning.profileID, profile.id)
    }

    @MainActor
    private func makeRebuiltModel(harness: Auth01Harness) -> AppModel {
        let (rebuiltClient, _) = makeAuth01IsolatedClient(
            storageKey: harness.sdkStorageKey,
            storage: harness.sdkStorage,
            host: harness.sdkHost
        )
        let service = SupabaseOAuthSessionService(
            client: rebuiltClient,
            sessionStore: KeychainSessionStore(keychain: harness.keychain),
            oauthAuthenticator: ScriptedSupabaseOAuthAuthenticator(
                behavior: .failure(AuthenticationError.cancelled)
            ),
            logger: NoOpPrivacySafeLogger(),
            clock: FixedClock(value: fixedNow)
        )
        return makeTestAppModel(authService: service, store: rebuiltStore(harness: harness))
    }

    private func rebuiltStore(harness: Auth01Harness) -> IntegratedPhase1Store {
        IntegratedPhase1Store(
            location: LocalStoreLocation(namespace: harness.namespace),
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain())
        )
    }
}

/// Length-relief home for AUTH-2.1 deletion tests: an extension on the
/// original suite, so the tests keep their class, selectors, and shared
/// fixtures while both files stay within the file/type length budgets.
extension Auth01DIntegratedRecoveryTests {
    /// Local deletion with displaced SDK B clears A's identity and DB without revoking B.
    @MainActor
    func testDeleteAllLocalDataWithDisplacedSDKBDoesNotRevokeB() async throws {
        let authenticator = Auth01GatedAuthenticator()
        addTeardownBlock { authenticator.failAllParked() }
        let harness = makeAuth01Harness(authenticator: authenticator, now: fixedNow)
        Auth01NetworkBlocker.expect(
            host: harness.sdkHost,
            expectedToken: Auth01Markers.accessA,
            unrelatedToken: Auth01Markers.accessB
        )
        let sessionA = AuthenticationSessionMaterial(
            userID: userA,
            provider: .google,
            accessToken: Auth01Markers.accessA,
            refreshToken: Auth01Markers.refreshA,
            expiresAt: fixedNow.addingTimeInterval(3600)
        )
        let snapshot = try await harness.store.resume(session: sessionA)
        try await auth01CompleteOnboarding(harness: harness, profileID: snapshot.profile.id, userID: userA)
        try authenticator.stage(.success(sdkSession(userID: userA, mirrorTo: harness)))
        let model = makeTestAppModel(authService: harness.service, store: harness.store)
        model.signIn(provider: .google)
        await waitForAppModel { model.launchDestination == .home }

        try seedAuth01SDKSession(
            Auth01SDKSessionSeed(
                storage: harness.sdkStorage,
                storageKey: harness.sdkStorageKey,
                userID: userB,
                provider: .google,
                accessMarker: Auth01Markers.accessB,
                refreshMarker: Auth01Markers.refreshB,
                expiresAt: Date(timeIntervalSince1970: 2_000_000_000)
            )
        )
        let blockedBefore = harness.blockedRequestCount
        model.deleteAllLocalData()
        await waitForAppModel { model.launchDestination == .splash }
        XCTAssertNil(try harness.sessionStore.readIdentity())
        XCTAssertEqual(harness.client.auth.currentSession?.user.id, userB)
        XCTAssertEqual(harness.blockedRequestCount, blockedBefore)
    }

    /// Reuses stale-B recovery with a credential-bound RPC gateway: verifies
    /// cancellation and offline failures send nothing under B, then deliberate
    /// retry as A replays the exact original pending operation — matched on
    /// the wire by entity, idempotency key, and revisions, with an
    /// acknowledgment consistent with that request — under A's credential,
    /// and relaunches cleanly. A second pending A operation acts as the
    /// negative control: the old fixed-acknowledgment inference would pass
    /// even if only the decoy had been sent.
    @MainActor
    func testStaleRaceRecoversPendingOperationUnderAWithBoundGateway() async throws {
        let authenticator = Auth01GatedAuthenticator()
        addTeardownBlock { authenticator.failAllParked() }
        let harness = makeAuth01Harness(authenticator: authenticator, now: fixedNow)
        let (model, profileID) = try await onboardedSignedOutModel(authenticator: authenticator, harness: harness)
        let sentinel = auth01Sentinel(profileID: profileID)
        try await harness.store.saveCheckIn(sentinel, userID: userA)
        let decoy = SubmittedCheckIn(
            id: UUID(),
            profileID: profileID,
            reportedForLocalDate: "2026-07-28",
            reportedTimezoneID: sentinel.reportedTimezoneID,
            occurrence: sentinel.occurrence,
            perceivedIntensity: sentinel.perceivedIntensity,
            presentState: sentinel.presentState,
            spcOutcome: sentinel.spcOutcome,
            postEpisodeSupport: sentinel.postEpisodeSupport,
            sleepHelpOutcome: sentinel.sleepHelpOutcome,
            note: "auth01-decoy",
            createdAt: sentinel.createdAt,
            updatedAt: sentinel.updatedAt,
            revision: sentinel.revision,
            deletedAt: sentinel.deletedAt
        )
        try await harness.store.saveCheckIn(decoy, userID: userA)
        let probe = try LocalDatabase(path: auth01DatabasePath(namespace: harness.namespace))
        let initialOps = try await probe.operations(profileID: profileID)
        let originalOp = try XCTUnwrap(initialOps.first { $0.entityID == sentinel.id })
        let decoyOp = try XCTUnwrap(initialOps.first { $0.entityID == decoy.id })
        XCTAssertNotEqual(originalOp.idempotencyKey, decoyOp.idempotencyKey)

        model.signIn(provider: .google)
        await waitForAppModel { authenticator.outstandingAttemptCount >= 1 }
        let older = model.activeSignInTask
        model.signIn(provider: .google)
        await waitForAppModel { authenticator.outstandingAttemptCount == 2 }
        let newer = model.activeSignInTask
        let liveExpiry = Date(timeIntervalSince1970: 2_000_000_000)
        try authenticator.settleNewest(with: .success(sdkSession(
            userID: userA,
            mirrorTo: harness,
            expiresAt: liveExpiry
        )))
        await newer?.value
        try authenticator.settleNext(with: .success(sdkSession(
            userID: userB,
            mirrorTo: harness,
            expiresAt: liveExpiry
        )))
        await older?.value
        XCTAssertEqual(harness.client.auth.currentSession?.user.id, userB)

        let rpcFetch = Auth01ScriptedRPCFetch(statusCode: 200, body: Data())
        rpcFetch.echoRequestInAcknowledgment = true
        let (rebuiltClient, _) = makeAuth01IsolatedClient(
            storageKey: harness.sdkStorageKey,
            storage: harness.sdkStorage,
            host: harness.sdkHost
        )
        let mirroring = Auth01PersistenceMirroringAuthenticator(
            storage: harness.sdkStorage,
            storageKey: harness.sdkStorageKey,
            behavior: .failure(AuthenticationError.cancelled)
        )
        let boundGateway = SupabaseRemoteMutationGateway(
            client: rebuiltClient,
            identifier: SystemIdentifierGenerator(),
            transport: rpcFetch.handler
        )
        let rebuiltStore = IntegratedPhase1Store(
            location: LocalStoreLocation(namespace: harness.namespace),
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain()),
            remote: boundGateway
        )
        let rebuiltService = SupabaseOAuthSessionService(
            client: rebuiltClient,
            sessionStore: KeychainSessionStore(keychain: harness.keychain),
            oauthAuthenticator: mirroring,
            logger: NoOpPrivacySafeLogger(),
            clock: FixedClock(value: fixedNow)
        )
        let rebuilt = makeTestAppModel(authService: rebuiltService, store: rebuiltStore)
        rebuilt.activate()
        await waitForAppModel { rebuilt.accountAccessState == .wrongAccount }
        XCTAssertEqual(rpcFetch.requestCount, 0)

        // Cancel retry, then offline retry: neither sends B or mutates queue.
        rebuilt.signIn(provider: .google)
        await waitForAppModel { rebuilt.authenticationState == .cancelled }
        XCTAssertEqual(rpcFetch.requestCount, 0)
        mirroring.setBehavior(.failure(URLError(.notConnectedToInternet)))
        rebuilt.signIn(provider: .google)
        await waitForAppModel { rebuilt.authenticationState == .failed && rebuilt.feedbackMessage != nil }
        XCTAssertEqual(rpcFetch.requestCount, 0)

        // Deliberate retry as A succeeds and replays the exact original
        // operation under A: the outgoing request is matched to the
        // original SQLite operation by entity, idempotency key, and
        // revisions (the local row ID is absent from the wire, so the
        // idempotency/entity pair is the correlation), and the
        // acknowledgment persisted for it is consistent with that request.
        try mirroring.setBehavior(.success(sdkSession(userID: userA, expiresAt: liveExpiry)))
        rebuilt.signIn(provider: .google)
        await waitForAppModel { rebuilt.launchDestination == .home }
        let expectedEntityType = originalOp.entityType.remoteName
        let expectedIdempotency = originalOp.idempotencyKey.uuidString.lowercased()
        let expectedEntity = originalOp.entityID.uuidString.lowercased()
        var confirmed: SynchronizationOperation?
        for _ in 0 ..< 200 {
            let afterOps = try await probe.operations(profileID: profileID)
            if let current = afterOps.first(where: { $0.id == originalOp.id }),
               current.state == .synced,
               current.idempotencyKey == originalOp.idempotencyKey,
               current.baseRevision == originalOp.baseRevision,
               current.localRevision == originalOp.localRevision
            {
                confirmed = current
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let replayed = try XCTUnwrap(confirmed, "Target acknowledgment never persisted for the original operation.")
        XCTAssertEqual(replayed.entityID, originalOp.entityID)
        await waitForAppModel { rpcFetch.requestCount >= 1 }
        let matchedOriginal = rpcFetch.observedRequests.filter {
            $0.idempotencyKey.lowercased() == expectedIdempotency
        }
        // Exactly one wire request carries the original keys: the decoy
        // (different keys) proves the matcher discriminates, and a run
        // that sent only the decoy would fail here — unlike the old
        // fixed-acknowledgment inference.
        XCTAssertEqual(matchedOriginal.count, 1)
        let wireRequest = try XCTUnwrap(matchedOriginal.first)
        XCTAssertEqual(wireRequest.entityID.lowercased(), expectedEntity)
        XCTAssertEqual(wireRequest.entityType, expectedEntityType)
        XCTAssertEqual(wireRequest.baseRevision, originalOp.baseRevision)
        XCTAssertEqual(wireRequest.entityRevision, originalOp.localRevision)
        let matchedDecoy = rpcFetch.observedRequests.filter {
            $0.entityID.lowercased() == decoyOp.entityID.uuidString.lowercased()
        }
        XCTAssertLessThanOrEqual(matchedDecoy.count, 1)
        XCTAssertTrue(rpcFetch.kinds.allSatisfy { $0 == .expected })
        XCTAssertFalse(rpcFetch.kinds.contains(.unrelated))

        // Clean second relaunch returns Home as A, with its own gateway
        // bound to its own rebuilt client. Settle workers before
        // observing final counts: no B request, no duplicate replay of
        // the original, sentinel preserved.
        let (cleanClient, _) = makeAuth01IsolatedClient(
            storageKey: harness.sdkStorageKey, storage: harness.sdkStorage, host: harness.sdkHost
        )
        let cleanGateway = SupabaseRemoteMutationGateway(
            client: cleanClient, identifier: SystemIdentifierGenerator(), transport: rpcFetch.handler
        )
        let clean = makeTestAppModel(
            authService: SupabaseOAuthSessionService(
                client: cleanClient,
                sessionStore: KeychainSessionStore(keychain: harness.keychain),
                oauthAuthenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError
                        .cancelled)),
                logger: NoOpPrivacySafeLogger(),
                clock: FixedClock(value: fixedNow)
            ),
            store: IntegratedPhase1Store(
                location: LocalStoreLocation(namespace: harness.namespace),
                preferences: AccountBoundPreferencesStore(keychain: LockedKeychain()),
                remote: cleanGateway
            )
        )
        clean.activate()
        await waitForAppModel { clean.launchDestination == .home }
        XCTAssertEqual(clean.userID, userA)
        XCTAssertEqual(clean.profileID, profileID)
        var settledCount = rpcFetch.observedRequests.count
        var stablePolls = 0
        for _ in 0 ..< 200 {
            try? await Task.sleep(nanoseconds: 10_000_000)
            let current = rpcFetch.observedRequests.count
            if current == settledCount {
                stablePolls += 1
                if stablePolls >= 30 {
                    break
                }
            } else {
                settledCount = current
                stablePolls = 0
            }
        }
        XCTAssertGreaterThanOrEqual(stablePolls, 1)
        XCTAssertTrue(rpcFetch.kinds.allSatisfy { $0 == .expected })
        XCTAssertFalse(rpcFetch.kinds.contains(.unrelated))
        let finalMatched = rpcFetch.observedRequests.filter {
            $0.idempotencyKey.lowercased() == expectedIdempotency
        }
        XCTAssertEqual(finalMatched.count, 1)
        XCTAssertTrue(clean.checkIns.contains { $0.note == "auth01-sentinel" })
        let cleanProfileOwner = try await probe.profile(id: profileID)?.accountUserID
        XCTAssertEqual(cleanProfileOwner, userA)
    }
}
