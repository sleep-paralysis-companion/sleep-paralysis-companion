import Foundation
@testable import SleepParalysisCompanion
import Supabase
import XCTest

/// AUTH-1D integrated recovery and lifecycle regressions.
///
/// - No live OAuth, no production data, no real network: synthetic accounts,
///   test Keychain, protected temporary stores, simulated provider callbacks,
///   isolated SDK storage, blocked transport.
/// - Credentials compared only as boolean classifications; nothing prints
///   tokens, headers, raw errors, account IDs beyond UUID equality, or
///   provider responses.
final class Auth01DIntegratedRecoveryTests: XCTestCase {
    // Internal (not private) so the AUTH-2.1 replay test can live in the
    // length-relief extension file while keeping its selector and class.
    let fixedNow = Date(timeIntervalSince1970: 1_753_660_800)
    let userA = UUID(
        uuid: (0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0x4A, 0xAA, 0x8A, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA)
    )
    let userB = UUID(
        uuid: (0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0x4B, 0xBB, 0x8A, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB)
    )

    func sdkSession(
        userID: UUID,
        mirrorTo harness: Auth01Harness? = nil,
        expiresAt: Date? = nil
    ) throws -> Session {
        let isA = userID == userA
        let session = try Auth01Markers.sdkSession(
            userID: userID,
            provider: .google,
            accessMarker: isA ? Auth01Markers.accessA : Auth01Markers.accessB,
            refreshMarker: isA ? Auth01Markers.refreshA : Auth01Markers.refreshB,
            expiresAt: expiresAt ?? fixedNow.addingTimeInterval(3600)
        )
        if let harness {
            try mirrorAuth01SDKSession(session, storage: harness.sdkStorage, storageKey: harness.sdkStorageKey)
        }
        return session
    }

    @MainActor
    func onboardedSignedOutModel(
        authenticator: Auth01GatedAuthenticator,
        harness: Auth01Harness
    ) async throws -> (AppModel, UUID) {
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
        try harness.sdkStorage.remove(key: harness.sdkStorageKey)
        model.signOut()
        await waitForAppModel { model.launchDestination == .authentication }
        return (model, snapshot.profile.id)
    }

    /// End-to-end stale-B recovery without manual credential repair.
    ///
    /// Seeds completed A with a sentinel + pending operation, runs older-B /
    /// newer-A with A finishing first and B last, then rebuilds SDK client,
    /// service, store and AppModel over the same persisted storage. The
    /// retry uses a persistence-mirroring provider that writes A only as
    /// part of the exchange — no direct re-seeding between rejection and
    /// retry. Verifies stable Home, original profile/sentinel, credential
    /// ownership, and a second clean relaunch.
    @MainActor
    func testStaleRaceRecoversViaModelRetryWithoutManualRepair() async throws {
        let authenticator = Auth01GatedAuthenticator()
        addTeardownBlock { authenticator.failAllParked() }
        let harness = makeAuth01Harness(authenticator: authenticator, now: fixedNow)
        let (model, profileID) = try await onboardedSignedOutModel(
            authenticator: authenticator, harness: harness
        )
        // Sentinel + pending operation seeded before the race so recovery
        // must preserve the same row (not a rewritten profile).
        let sentinel = auth01Sentinel(profileID: profileID)
        try await harness.store.saveCheckIn(sentinel, userID: userA)

        model.signIn(provider: .google)
        await waitForAppModel {
            authenticator.outstandingAttemptCount >= 1 && model.authenticationState == .processing(.google)
        }
        let older = model.activeSignInTask
        XCTAssertNotNil(older)
        model.signIn(provider: .google)
        await waitForAppModel { authenticator.outstandingAttemptCount == 2 }
        let newer = model.activeSignInTask
        XCTAssertNotNil(newer)

        try authenticator.settleNewest(with: .success(sdkSession(userID: userA, mirrorTo: harness)))
        await newer?.value
        XCTAssertEqual(model.launchDestination, .home)
        XCTAssertEqual(model.accountAccessState, .signedInMatching)

        try authenticator.settleNext(with: .success(sdkSession(userID: userB, mirrorTo: harness)))
        await older?.value
        XCTAssertEqual(model.accountAccessState, .signedInMatching)
        XCTAssertEqual(model.userID, userA)
        XCTAssertEqual(harness.client.auth.currentSession?.user.id, userB)

        // Immediate protected action: A mutation under SDK B sends nothing.
        let blockedBefore = harness.blockedRequestCount
        let executor = SupabaseRemoteMutationRPCExecutor(
            client: harness.client,
            transport: auth01BlockedFetch()
        )
        let parameters = RemoteMutationRPCParameters(
            receiptID: UUID(),
            idempotencyKey: UUID(),
            entityType: "submitted_checkins",
            entityID: UUID(),
            operation: "upsert",
            baseRevision: 0,
            entityRevision: 1,
            payload: .checkIn(
                RemoteCheckInDTO(
                    id: UUID(),
                    ownerUserID: userA,
                    reportedForLocalDate: "2026-07-27",
                    reportedTimezoneID: "Asia/Calcutta",
                    occurrence: "yes",
                    perceivedIntensity: nil,
                    presentState: "fine_now",
                    note: nil,
                    createdAt: fixedNow,
                    updatedAt: fixedNow,
                    revision: 1,
                    deletedAt: nil
                )
            )
        )
        do {
            _ = try await executor.execute(parameters)
            XCTFail("Stale SDK B must not authorize A work")
        } catch let error as RemoteMutationError {
            XCTAssertEqual(error, .authentication)
        }
        XCTAssertEqual(harness.blockedRequestCount, blockedBefore)

        // Rebuild over the same persisted storage: same Keychain, same SDK
        // storage instance, same database namespace. New SDK client shares
        // the B-holding storage; new service uses a persistence-mirroring
        // provider that writes A only as part of a real exchange.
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
        let rebuiltStore = IntegratedPhase1Store(
            location: LocalStoreLocation(namespace: harness.namespace),
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain()),
            remote: nil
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
        await waitForAppModel {
            rebuilt.launchDestination == .authentication || rebuilt.launchDestination == .home
        }
        // Stored A + SDK B must not expose B: wrongAccount over the
        // preserved A identity, reachable authentication route, no Home.
        XCTAssertEqual(rebuilt.accountAccessState, .wrongAccount)
        XCTAssertEqual(rebuilt.launchDestination, .authentication)
        XCTAssertNil(rebuilt.userID)
        XCTAssertNil(rebuilt.profileID)
        XCTAssertEqual(try KeychainSessionStore(keychain: harness.keychain).readIdentity()?.userID, userA)

        // Retry through the real model path. Mirroring writes SDK A as the
        // exchange side effect (not a test re-seed), so acceptance observes
        // a paired SDK and activation recovers.
        let retrySession = try Auth01Markers.sdkSession(
            userID: userA,
            provider: .google,
            accessMarker: Auth01Markers.accessA,
            refreshMarker: Auth01Markers.refreshA,
            expiresAt: fixedNow.addingTimeInterval(3600)
        )
        mirroring.setBehavior(.success(retrySession))
        rebuilt.signIn(provider: .google)
        await waitForAppModel { rebuilt.launchDestination == .home }
        XCTAssertEqual(rebuilt.accountAccessState, .signedInMatching)
        XCTAssertEqual(rebuilt.userID, userA)
        XCTAssertEqual(rebuilt.profileID, profileID)
        XCTAssertEqual(rebuiltClient.auth.currentSession?.user.id, userA)
        XCTAssertEqual(try KeychainSessionStore(keychain: harness.keychain).readIdentity()?.userID, userA)
        XCTAssertTrue(rebuilt.checkIns.contains { $0.note == "auth01-sentinel" })
        let database = try LocalDatabase(path: auth01DatabasePath(namespace: harness.namespace))
        let rebuiltProfileOwner = try await database.profile(id: profileID)?.accountUserID
        XCTAssertEqual(rebuiltProfileOwner, userA)

        // Second clean relaunch over the same stores reaches Home as A.
        let (cleanClient, _) = makeAuth01IsolatedClient(
            storageKey: harness.sdkStorageKey,
            storage: harness.sdkStorage,
            host: harness.sdkHost
        )
        let cleanService = SupabaseOAuthSessionService(
            client: cleanClient,
            sessionStore: KeychainSessionStore(keychain: harness.keychain),
            oauthAuthenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            logger: NoOpPrivacySafeLogger(),
            clock: FixedClock(value: fixedNow)
        )
        let cleanStore = IntegratedPhase1Store(
            location: LocalStoreLocation(namespace: harness.namespace),
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain()),
            remote: nil
        )
        let clean = makeTestAppModel(authService: cleanService, store: cleanStore)
        clean.activate()
        await waitForAppModel { clean.launchDestination == .home }
        XCTAssertEqual(clean.userID, userA)
        XCTAssertEqual(clean.profileID, profileID)
    }

    /// Mismatched SDK B must never be revoked by A's logout.
    ///
    /// Stored A + live SDK B with blocked transport: A's service sign-out
    /// must clear the local A identity without sending B's credential,
    /// must leave SDK B untouched, and must not delete another profile.
    func testSignOutWithMismatchedSDKDoesNotRevokeB() async throws {
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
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
        try seedAuth01SDKSession(
            Auth01SDKSessionSeed(
                storage: harness.sdkStorage,
                storageKey: harness.sdkStorageKey,
                userID: userB,
                provider: .google,
                accessMarker: Auth01Markers.accessB,
                refreshMarker: Auth01Markers.refreshB,
                expiresAt: fixedNow.addingTimeInterval(3600)
            )
        )
        XCTAssertEqual(harness.client.auth.currentSession?.user.id, userB)
        try harness.sessionStore.writeIdentity(
            AuthenticationIdentityRecord(
                userID: userA,
                provider: .google,
                expiresAt: fixedNow.addingTimeInterval(3600)
            )
        )
        let kindsBefore = Auth01NetworkBlocker.authKinds(forHost: harness.sdkHost).count
        let blockedBefore = harness.blockedRequestCount

        // TEXT-ONLY: no tokens printed; classifications only.
        try await harness.service.signOut()

        XCTAssertNil(try harness.sessionStore.readIdentity())
        XCTAssertEqual(harness.client.auth.currentSession?.user.id, userB)
        XCTAssertEqual(harness.blockedRequestCount, blockedBefore)
        XCTAssertEqual(Auth01NetworkBlocker.authKinds(forHost: harness.sdkHost).count, kindsBefore)
        let database = try LocalDatabase(path: auth01DatabasePath(namespace: harness.namespace))
        let signOutProfileOwner = try await database.profile(id: snapshot.profile.id)?.accountUserID
        XCTAssertEqual(signOutProfileOwner, userA)
    }

    /// Deleting local data during an outstanding sign-in must win: the late
    /// provider result cannot resurrect a session or recreate a profile.
    @MainActor
    func testDeleteDuringOutstandingSignInCannotResurrect() async throws {
        let authenticator = Auth01GatedAuthenticator()
        addTeardownBlock { authenticator.failAllParked() }
        let harness = makeAuth01Harness(authenticator: authenticator, now: fixedNow)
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
        XCTAssertEqual(model.userID, userA)

        // Outstanding second attempt parked at the provider.
        model.signIn(provider: .google)
        await waitForAppModel { authenticator.outstandingAttemptCount == 1 }
        let staleTask = model.activeSignInTask
        XCTAssertNotNil(staleTask)

        // Intervening deletion runs to completion (splash, in-memory cleared,
        // database empty). With blocked transport, offline local deletion must
        // still clear local session state without revoking a displaced account,
        // and repeated relaunches must never silently sign A back in or
        // recreate a profile.
        model.deleteAllLocalData()
        await waitForAppModel { model.launchDestination == .splash }
        XCTAssertNil(model.userID)
        XCTAssertNil(model.profileID)
        XCTAssertNil(model.feedbackMessage)
        XCTAssertEqual(model.authenticationState, .ready)
        XCTAssertNil(try harness.sessionStore.readIdentity())
        XCTAssertNil(harness.client.auth.currentSession)
        let databaseBeforeStale = try LocalDatabase(path: auth01DatabasePath(namespace: harness.namespace))
        let ownerBeforeStale = try await databaseBeforeStale.firstProfileAccountUserID()
        XCTAssertNil(ownerBeforeStale)

        try authenticator.settleNext(with: .success(sdkSession(userID: userA, mirrorTo: harness)))
        await staleTask?.value
        XCTAssertEqual(model.launchDestination, .splash)
        XCTAssertEqual(model.authenticationState, .ready)
        XCTAssertNil(model.feedbackMessage)
        XCTAssertNil(model.userID)
        XCTAssertNil(model.profileID)
        XCTAssertNil(try harness.sessionStore.readIdentity())
        let database = try LocalDatabase(path: auth01DatabasePath(namespace: harness.namespace))
        let remainingOwner = try await database.firstProfileAccountUserID()
        XCTAssertNil(remainingOwner)

        // Two clean relaunches over the exact same persisted fixtures must stay
        // signed out with no recreated profile, no queued work, and no gateway sends.
        for relaunch in 1 ... 2 {
            let gateway = Auth01RecordingGateway()
            let (relaunchClient, _) = makeAuth01IsolatedClient(
                storageKey: harness.sdkStorageKey,
                storage: harness.sdkStorage,
                host: harness.sdkHost
            )
            let relaunchService = SupabaseOAuthSessionService(
                client: relaunchClient,
                sessionStore: KeychainSessionStore(keychain: harness.keychain),
                oauthAuthenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError
                        .cancelled)),
                logger: NoOpPrivacySafeLogger(),
                clock: FixedClock(value: fixedNow)
            )
            let relaunchStore = IntegratedPhase1Store(
                location: LocalStoreLocation(namespace: harness.namespace),
                preferences: AccountBoundPreferencesStore(keychain: LockedKeychain()),
                remote: gateway
            )
            let relaunched = makeTestAppModel(authService: relaunchService, store: relaunchStore)
            relaunched.activate()
            await waitForAppModel { relaunched.launchDestination == .splash }
            XCTAssertEqual(relaunched.accountAccessState, .signedOut, "Relaunch \(relaunch) must stay signed out")
            XCTAssertNil(relaunched.userID, "Relaunch \(relaunch) must not restore user")
            XCTAssertNil(relaunched.profileID, "Relaunch \(relaunch) must not restore profile")
            XCTAssertTrue(relaunched.checkIns.isEmpty, "Relaunch \(relaunch) must not restore private check-ins")
            let relaunchDB = try LocalDatabase(path: auth01DatabasePath(namespace: harness.namespace))
            let relaunchOwner = try await relaunchDB.firstProfileAccountUserID()
            XCTAssertNil(relaunchOwner, "Relaunch \(relaunch) must not recreate a profile")
            await auth01AssertNoGatewayTraffic(gateway)

            // Navigating splash -> authentication leaves enabled provider controls and no stale feedback.
            relaunched.continueFromSplash()
            relaunched.skipIntroduction()
            XCTAssertEqual(relaunched.launchDestination, .authentication)
            XCTAssertEqual(relaunched.authenticationState, .ready)
            XCTAssertNil(relaunched.feedbackMessage)
        }
    }

    /// A resume parked at willActivate that is cancelled (logout equivalent)
    /// must make no profile, queue, or credential effects once the store
    /// guards Task cancellation after suspensions.
    func testParkedResumeCancelledByLogoutMakesNoEffects() async throws {
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
        let sessionB = AuthenticationSessionMaterial(
            userID: userB,
            provider: .google,
            accessToken: Auth01Markers.accessB,
            refreshToken: Auth01Markers.refreshB,
            expiresAt: fixedNow.addingTimeInterval(3600)
        )
        let gate = Auth01ParkGate()
        await harness.store.setResumeInterception { stage in
            if stage == .willActivate {
                await gate.park()
            }
        }
        let resumeTask = Task { try await harness.store.resume(session: sessionB, attemptID: UUID()) }
        for _ in 0 ..< 500 where gate.entryCount == 0 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(gate.entryCount, 1)
        resumeTask.cancel()
        gate.release()
        do {
            _ = try await resumeTask.value
            XCTFail("Cancelled resume must not complete successfully")
        } catch is CancellationError {
            // Expected after the store guards cancellation.
        } catch {
            XCTFail("Cancelled resume must throw CancellationError, got \(type(of: error))")
        }
        await harness.store.setResumeInterception(nil)
        let database = try LocalDatabase(path: auth01DatabasePath(namespace: harness.namespace))
        let noProfileOwner = try await database.firstProfileAccountUserID()
        XCTAssertNil(noProfileOwner)
        XCTAssertNil(try harness.sessionStore.readIdentity())
    }

    /// Two rapid sign-ins without waiting for the first to park: capture both
    /// non-nil task handles at creation, ensure the task cancelled before it
    /// starts cannot open a provider sheet or claim service ownership, release
    /// all parked providers, and await both task completions.
    @MainActor
    func testBackToBackAttemptsWithoutParkWaitSecondWins() async throws {
        let authenticator = Auth01GatedAuthenticator()
        addTeardownBlock { authenticator.failAllParked() }
        let harness = makeAuth01Harness(authenticator: authenticator, now: fixedNow)
        let (model, profileID) = try await onboardedSignedOutModel(
            authenticator: authenticator, harness: harness
        )
        let attemptsBefore = authenticator.startedAttemptCount
        model.signIn(provider: .google)
        let firstTask = model.activeSignInTask
        XCTAssertNotNil(firstTask)
        model.signIn(provider: .apple)
        let secondTask = model.activeSignInTask
        XCTAssertNotNil(secondTask)
        await waitForAppModel { authenticator.outstandingAttemptCount >= 1 }
        // Give the cancelled task a bounded turn to prove it never parks or
        // calls the provider before asserting exact count.
        let startedAfterSecond = authenticator.startedAttemptCount - attemptsBefore
        if startedAfterSecond == 2 {
            // Release all parked providers cleanly before asserting so a red
            // baseline never deadlocks awaiting a leaked continuation.
            authenticator.failAllParked()
            await firstTask?.value
            await secondTask?.value
            XCTFail(
                "A task cancelled before starting opened a provider sheet (startedAttemptCount delta = 2)"
            )
            return
        }
        XCTAssertEqual(
            startedAfterSecond,
            1,
            "A task cancelled before starting must not open a provider sheet or claim ownership"
        )
        XCTAssertEqual(authenticator.lastProviderPassed, .apple)

        try authenticator.settleNewest(with: .success(sdkSession(userID: userA, mirrorTo: harness)))
        await secondTask?.value
        await firstTask?.value
        XCTAssertEqual(authenticator.outstandingAttemptCount, 0)
        XCTAssertEqual(model.launchDestination, .home)
        XCTAssertEqual(model.authenticationState, .ready)
        XCTAssertNil(model.feedbackMessage)
        XCTAssertEqual(model.userID, userA)
        XCTAssertEqual(model.profileID, profileID)
    }

    /// Sign-out interrupting an active processing sign-in must clear the
    /// spinner, remove stale feedback, keep reminder cleanup warnings visible,
    /// and allow a fresh retry.
    @MainActor
    func testSignOutInterruptingProcessingClearsSpinnerAndAllowsRetry() async throws {
        final class RecordingLogger: PrivacySafeLogging, @unchecked Sendable {
            private let lock = NSLock()
            private var events: [AppLogEvent] = []
            func record(_ event: AppLogEvent, category _: AppLogCategory) {
                lock.withLock { events.append(event) }
            }

            var signOutCompletedCount: Int {
                lock.withLock { events.count { $0 == .signOutCompleted } }
            }
        }

        let logger = RecordingLogger()
        let authenticator = Auth01GatedAuthenticator()
        addTeardownBlock { authenticator.failAllParked() }
        let harness = makeAuth01Harness(authenticator: authenticator, now: fixedNow)
        let service = SupabaseOAuthSessionService(
            client: harness.client,
            sessionStore: harness.sessionStore,
            oauthAuthenticator: authenticator,
            logger: logger,
            clock: FixedClock(value: fixedNow)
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
        let analytics = Auth01RecordingAnalytics()
        let model = makeTestAppModel(authService: service, store: harness.store, analytics: analytics)
        model.feedbackMessage = "Previous stale error"
        model.signIn(provider: .google)
        await waitForAppModel {
            authenticator.outstandingAttemptCount == 1 && model.authenticationState == .processing(.google)
        }
        let staleTask = model.activeSignInTask
        XCTAssertNotNil(staleTask)
        let signOutsBefore = logger.signOutCompletedCount
        let clearsBefore = analytics.identifiedUserIDs.count { $0 == nil }

        // Real model logout while accountAccessState is already signedOut:
        // wait for actual sign-out completion (logger + clearSessionState nil identify).
        model.signOut()
        await waitForAppModel {
            logger.signOutCompletedCount == signOutsBefore + 1
                && analytics.identifiedUserIDs.count { $0 == nil } == clearsBefore + 1
        }
        try authenticator.settleNext(with: .success(sdkSession(userID: userA, mirrorTo: harness)))
        await staleTask?.value
        XCTAssertEqual(model.authenticationState, .ready)
        XCTAssertNil(model.feedbackMessage)
        XCTAssertNil(model.userID)
        XCTAssertEqual(model.accountAccessState, .signedOut)
        XCTAssertEqual(model.launchDestination, .authentication)

        // Fresh retry succeeds cleanly.
        try authenticator.stage(.success(sdkSession(userID: userA, mirrorTo: harness)))
        model.signIn(provider: .google)
        await waitForAppModel { model.launchDestination == .home }
        XCTAssertEqual(model.userID, userA)
        XCTAssertEqual(model.authenticationState, .ready)
    }

    /// SDK-only B with no stored app identity must never be revoked by signOut.
    func testSignOutWithSDKOnlyBAndNoStoredIdentityDoesNotRevokeB() async throws {
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
        Auth01NetworkBlocker.expect(
            host: harness.sdkHost,
            expectedToken: Auth01Markers.accessA,
            unrelatedToken: Auth01Markers.accessB
        )
        try seedAuth01SDKSession(
            Auth01SDKSessionSeed(
                storage: harness.sdkStorage,
                storageKey: harness.sdkStorageKey,
                userID: userB,
                provider: .google,
                accessMarker: Auth01Markers.accessB,
                refreshMarker: Auth01Markers.refreshB,
                expiresAt: fixedNow.addingTimeInterval(3600)
            )
        )
        XCTAssertNil(try harness.sessionStore.readIdentity())
        XCTAssertEqual(harness.client.auth.currentSession?.user.id, userB)
        let blockedBefore = harness.blockedRequestCount
        let kindsBefore = Auth01NetworkBlocker.authKinds(forHost: harness.sdkHost).count

        try await harness.service.signOut()

        XCTAssertNil(try harness.sessionStore.readIdentity())
        XCTAssertEqual(harness.client.auth.currentSession?.user.id, userB)
        XCTAssertEqual(harness.blockedRequestCount, blockedBefore)
        XCTAssertEqual(Auth01NetworkBlocker.authKinds(forHost: harness.sdkHost).count, kindsBefore)
    }

    /// Matching-owner logout keeps ordinary sign-out failure semantics:
    /// it attempts revocation under A and preserves the stored identity offline.
    func testSignOutWithMatchingOwnerAttemptsRevocationAndPreservesOffline() async throws {
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
        Auth01NetworkBlocker.expect(
            host: harness.sdkHost,
            expectedToken: Auth01Markers.accessA,
            unrelatedToken: Auth01Markers.accessB
        )
        let liveExpiry = Date(timeIntervalSince1970: 2_000_000_000)
        try seedAuth01SDKSession(
            Auth01SDKSessionSeed(
                storage: harness.sdkStorage,
                storageKey: harness.sdkStorageKey,
                userID: userA,
                provider: .google,
                accessMarker: Auth01Markers.accessA,
                refreshMarker: Auth01Markers.refreshA,
                expiresAt: liveExpiry
            )
        )
        try harness.sessionStore.writeIdentity(
            AuthenticationIdentityRecord(userID: userA, provider: .google, expiresAt: liveExpiry)
        )
        let kindsBefore = Auth01NetworkBlocker.authKinds(forHost: harness.sdkHost).count

        do {
            try await harness.service.signOut()
            XCTFail("Offline matching-owner signOut must propagate transport error")
        } catch let urlError as URLError {
            XCTAssertEqual(urlError.code, .notConnectedToInternet)
        }
        let newKinds = Array(Auth01NetworkBlocker.authKinds(forHost: harness.sdkHost).dropFirst(kindsBefore))
        XCTAssertFalse(newKinds.isEmpty)
        XCTAssertTrue(newKinds.contains(.expected))
        XCTAssertFalse(newKinds.contains(.unrelated))
        XCTAssertEqual(try harness.sessionStore.readIdentity()?.userID, userA)
    }

    /// Reminder cleanup failure during sign-out remains visible after session clearing.
    @MainActor
    func testSignOutPreservesReminderCleanupWarning() async throws {
        actor FailingRemoveScheduler: ReminderNotificationScheduling {
            func authorizationState() async -> ReminderAuthorizationState {
                .authorized
            }

            func requestAuthorization() async throws -> Bool {
                true
            }

            func pendingIdentifiers() async -> [String] {
                [SleepReminderPlanner.identifier(for: UUID(), weekday: 1)]
            }

            func remove(identifiers _: [String]) async {}
            func add(_: SleepReminderPlan) async throws {}
        }

        let authenticator = Auth01GatedAuthenticator()
        addTeardownBlock { authenticator.failAllParked() }
        let harness = makeAuth01Harness(authenticator: authenticator, now: fixedNow)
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
        let model = makeTestAppModel(
            authService: harness.service,
            store: harness.store,
            reminders: SleepReminderService(scheduler: FailingRemoveScheduler())
        )
        model.signIn(provider: .google)
        await waitForAppModel { model.launchDestination == .home }
        try harness.sdkStorage.remove(key: harness.sdkStorageKey)
        model.signOut()
        await waitForAppModel { model.launchDestination == .authentication }
        XCTAssertEqual(
            model.feedbackMessage,
            "Signed out, but some bedtime reminders could not be removed. Try again later."
        )
        XCTAssertEqual(model.authenticationState, .ready)
    }

    /// If clearing the app's own Keychain identity fails after local deletion,
    /// fail closed: no private Home, retained details, or recreated profile.
    /// The pending retry finishes the unfinished session clear idempotently.
    @MainActor
    func testDeleteAllLocalDataReportsHonestFailureWhenKeychainClearFails() async throws {
        addTeardownBlock { UserDefaults.standard.removeObject(forKey: AppModel.localDeletionCleanupPendingKey) }
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
        let failStore = Auth21FaultSessionStore(keychain: harness.keychain)
        failStore.failDeletes = true
        let service = try SupabaseOAuthSessionService(
            client: harness.client,
            sessionStore: failStore,
            oauthAuthenticator: Auth01PersistenceMirroringAuthenticator(
                storage: harness.sdkStorage,
                storageKey: harness.sdkStorageKey,
                behavior: .success(sdkSession(userID: userA))
            ),
            logger: NoOpPrivacySafeLogger(),
            clock: FixedClock(value: fixedNow)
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
        try await harness.store.saveCheckIn(auth01Sentinel(profileID: snapshot.profile.id), userID: userA)
        let model = makeTestAppModel(authService: service, store: harness.store)
        model.signIn(provider: .google)
        await waitForAppModel { model.launchDestination == .home }
        model.deleteAllLocalData()
        await waitForAppModel { model.launchDestination == .recoverableError }
        XCTAssertEqual(model.deletionCleanupFailure, .storageLocked)
        XCTAssertTrue(model.hasPendingLocalDeletionCleanup)
        XCTAssertNil(model.userID)
        XCTAssertNil(model.profileID)
        XCTAssertTrue(model.checkIns.isEmpty)
        XCTAssertTrue(model.path.isEmpty)
        XCTAssertNil(model.presentedSheet)
        XCTAssertTrue(UserDefaults.standard.bool(forKey: AppModel.localDeletionCleanupPendingKey))
        // The database wipe happened, but the Keychain identity survived.
        let probe = try LocalDatabase(path: auth01DatabasePath(namespace: harness.namespace))
        let wipedProfile = try await probe.profile(id: snapshot.profile.id)
        XCTAssertNil(wipedProfile)
        XCTAssertEqual(try harness.sessionStore.readIdentity()?.userID, userA)

        // The pending retry clears only the unfinished step, then splashes.
        failStore.failDeletes = false
        model.retryRecoverableError()
        await waitForAppModel { model.launchDestination == .splash }
        XCTAssertNil(try harness.sessionStore.readIdentity())
        XCTAssertFalse(UserDefaults.standard.bool(forKey: AppModel.localDeletionCleanupPendingKey))

        // A fresh launch over the same fixtures stays signed out.
        let (cleanClient, _) = makeAuth01IsolatedClient(
            storageKey: harness.sdkStorageKey,
            storage: harness.sdkStorage,
            host: harness.sdkHost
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
                preferences: AccountBoundPreferencesStore(keychain: LockedKeychain())
            )
        )
        clean.activate()
        await waitForAppModel { clean.launchDestination == .splash }
        XCTAssertEqual(clean.accountAccessState, .signedOut)
        XCTAssertNil(clean.profileID)
    }
}
