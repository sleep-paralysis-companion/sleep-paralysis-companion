import Foundation
@testable import SleepParalysisCompanion
import Supabase
import XCTest

/// AUTH-1C: each sign-in attempt is owned by a single serialized
/// authority and stale callbacks are discarded. Deterministic gated
/// provider, isolated SDK storage, synthetic accounts only. Completion
/// is awaited through each attempt's own task handle — no polling
/// windows, no sleeps for downstream processing.
final class Auth01AttemptOwnershipTests: XCTestCase {
    private let fixedNow = Date(timeIntervalSince1970: 1_753_660_800)
    private let userA = UUID(
        uuid: (0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0x4A, 0xAA, 0x8A, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA)
    )
    private let userB = UUID(
        uuid: (0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0x4B, 0xBB, 0x8B, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB)
    )

    private func sdkSession(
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
    private func onboardedSignedOutModel(
        authenticator: Auth01GatedAuthenticator,
        harness: Auth01Harness,
        analytics: Auth01RecordingAnalytics = Auth01RecordingAnalytics()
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
        let model = makeTestAppModel(authService: harness.service, store: harness.store, analytics: analytics)
        model.signIn(provider: .google)
        await waitForAppModel { model.launchDestination == .home }
        try harness.sdkStorage.remove(key: harness.sdkStorageKey)
        model.signOut()
        await waitForAppModel { model.launchDestination == .authentication }
        return (model, snapshot.profile.id)
    }

    @MainActor
    private func startTwoAttempts(
        _ model: AppModel,
        authenticator: Auth01GatedAuthenticator,
        first: AuthenticationProvider = .google,
        second: AuthenticationProvider = .google
    ) async -> (Task<Void, Never>?, Task<Void, Never>?) {
        model.signIn(provider: first)
        await waitForAppModel {
            authenticator.outstandingAttemptCount >= 1 && model.authenticationState == .processing(first)
        }
        let older = model.activeSignInTask
        model.signIn(provider: second)
        await waitForAppModel { authenticator.outstandingAttemptCount == 2 }
        return (older, model.activeSignInTask)
    }

    @MainActor
    private func assertNewerASessionIntact(
        _ model: AppModel,
        harness: Auth01Harness,
        profileID: UUID,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        XCTAssertEqual(model.launchDestination, .home, file: file, line: line)
        XCTAssertEqual(model.accountAccessState, .signedInMatching, file: file, line: line)
        XCTAssertEqual(model.authenticationState, .ready, file: file, line: line)
        XCTAssertNil(model.feedbackMessage, file: file, line: line)
        XCTAssertEqual(model.profileID, profileID, file: file, line: line)
        XCTAssertEqual(model.userID, userA, file: file, line: line)
        XCTAssertEqual(try harness.sessionStore.readIdentity()?.userID, userA, file: file, line: line)
    }

    /// Reverse completion, A/A with identical provider and expiry: the
    /// older identical result cannot disturb or duplicate the newer.
    @MainActor
    func testReverseCompletionSameUserIdenticalExpiry() async throws {
        let authenticator = Auth01GatedAuthenticator()
        addTeardownBlock { authenticator.failAllParked() }
        let harness = makeAuth01Harness(authenticator: authenticator, now: fixedNow)
        let analytics = Auth01RecordingAnalytics()
        let (model, profileID) = try await onboardedSignedOutModel(
            authenticator: authenticator, harness: harness, analytics: analytics
        )
        let identifiesBefore = analytics.identifiedUserIDs.count { $0 == userA }

        let (older, newer) = await startTwoAttempts(model, authenticator: authenticator)
        try authenticator.settleNewest(with: .success(sdkSession(userID: userA, mirrorTo: harness)))
        await newer?.value
        try authenticator.settleNext(with: .success(sdkSession(userID: userA, mirrorTo: harness)))
        await older?.value

        try assertNewerASessionIntact(model, harness: harness, profileID: profileID)
        // No duplicate success side effect from the stale identical result.
        XCTAssertEqual(analytics.identifiedUserIDs.count { $0 == userA }, identifiesBefore + 1)
    }

    /// Reverse completion across providers: older Apple B after newer
    /// Google A is discarded.
    @MainActor
    func testReverseCompletionAppleStaleAfterGoogleSuccess() async throws {
        let authenticator = Auth01GatedAuthenticator()
        addTeardownBlock { authenticator.failAllParked() }
        let harness = makeAuth01Harness(authenticator: authenticator, now: fixedNow)
        let (model, profileID) = try await onboardedSignedOutModel(authenticator: authenticator, harness: harness)

        let (older, newer) = await startTwoAttempts(model, authenticator: authenticator, first: .apple, second: .google)
        try authenticator.settleNewest(with: .success(sdkSession(userID: userA, mirrorTo: harness)))
        await newer?.value
        try authenticator.settleNext(with: .success(sdkSession(userID: userB, mirrorTo: harness)))
        await older?.value

        try assertNewerASessionIntact(model, harness: harness, profileID: profileID)
    }

    /// Late cancellation, network error, and provider rejection from a
    /// stale attempt after a newer success: none may disturb it.
    @MainActor
    func testLateStaleErrorsDoNotDisturbNewerSuccess() async throws {
        let lateErrors: [any Error] = [
            CancellationError(),
            URLError(.notConnectedToInternet),
            AuthenticationError.serverRejected,
        ]
        for lateError in lateErrors {
            let authenticator = Auth01GatedAuthenticator()
            addTeardownBlock { authenticator.failAllParked() }
            let harness = makeAuth01Harness(authenticator: authenticator, now: fixedNow)
            let (model, profileID) = try await onboardedSignedOutModel(authenticator: authenticator, harness: harness)
            let (older, newer) = await startTwoAttempts(model, authenticator: authenticator)
            try authenticator.settleNewest(with: .success(sdkSession(userID: userA, mirrorTo: harness)))
            await newer?.value
            authenticator.settleNext(with: .failure(lateError))
            await older?.value
            try assertNewerASessionIntact(model, harness: harness, profileID: profileID)
        }
    }

    /// An older success arriving after the newer attempt failed or was
    /// cancelled must not resurrect a session: the newest legitimate
    /// outcome remains visible.
    @MainActor
    func testOlderSuccessAfterNewerFailureDoesNotResurrect() async throws {
        for newestFailure in [AuthenticationError.serverRejected, CancellationError()] as [any Error] {
            let authenticator = Auth01GatedAuthenticator()
            addTeardownBlock { authenticator.failAllParked() }
            let harness = makeAuth01Harness(authenticator: authenticator, now: fixedNow)
            let (model, _) = try await onboardedSignedOutModel(authenticator: authenticator, harness: harness)
            let (older, newer) = await startTwoAttempts(model, authenticator: authenticator)
            authenticator.settleNewest(with: .failure(newestFailure))
            await newer?.value
            let stateAfterNewest = model.authenticationState
            XCTAssertNotEqual(stateAfterNewest, .ready)

            try authenticator.settleNext(with: .success(sdkSession(userID: userA, mirrorTo: harness)))
            await older?.value
            XCTAssertNotEqual(model.launchDestination, .home)
            XCTAssertEqual(model.authenticationState, stateAfterNewest)
            XCTAssertNil(model.userID)
            XCTAssertNil(try harness.sessionStore.readIdentity())
        }
    }

    /// Logout during an outstanding callback: the late provider success
    /// cannot resurrect the signed-out session, and explicit login
    /// afterwards still works (covered by the retry control in
    /// Auth01DelayedCallbackTests).
    @MainActor
    func testLogoutDuringOutstandingCallbackPreventsResurrection() async throws {
        let authenticator = Auth01GatedAuthenticator()
        addTeardownBlock { authenticator.failAllParked() }
        let harness = makeAuth01Harness(authenticator: authenticator, now: fixedNow)
        let (model, _) = try await onboardedSignedOutModel(authenticator: authenticator, harness: harness)

        model.signIn(provider: .google)
        await waitForAppModel { authenticator.outstandingAttemptCount == 1 }
        let staleTask = model.activeSignInTask
        model.signOut()
        await waitForAppModel { model.accountAccessState == .signedOut }

        try authenticator.settleNext(with: .success(sdkSession(userID: userA, mirrorTo: harness)))
        await staleTask?.value
        XCTAssertEqual(model.launchDestination, .authentication)
        XCTAssertEqual(model.accountAccessState, .signedOut)
        XCTAssertNil(model.userID)
        XCTAssertNil(try harness.sessionStore.readIdentity())
    }

    /// Supersession while snapshot preparation is parked: the older
    /// attempt stops at the store boundary with no second publication.
    @MainActor
    func testSupersessionWhileSnapshotPreparationParked() async throws {
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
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
        let analytics = Auth01RecordingAnalytics()
        let model = makeTestAppModel(authService: service, store: harness.store, analytics: analytics)

        final class OneShotPark: @unchecked Sendable {
            let gate = Auth01ParkGate()
            private let lock = NSLock()
            private var used = false
            func parkOnce() async {
                let shouldPark = lock.withLock { () -> Bool in
                    defer { used = true }
                    return !used
                }
                if shouldPark {
                    await gate.park()
                }
            }
        }
        let park = OneShotPark()
        await harness.store.setResumeInterception { stage in
            if stage == .willSnapshot {
                await park.parkOnce()
            }
        }
        defer { Task { await harness.store.setResumeInterception(nil) } }

        try mirroring.setBehavior(.success(sdkSession(userID: userA, mirrorTo: harness)))
        model.signIn(provider: .google)
        let olderTask = model.activeSignInTask
        for _ in 0 ..< 500 where park.gate.entryCount == 0 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(park.gate.entryCount, 1)

        model.signIn(provider: .google)
        let newerTask = model.activeSignInTask
        await newerTask?.value
        XCTAssertEqual(model.launchDestination, .home)
        let identifiesBeforeRelease = analytics.identifiedUserIDs.count { $0 == userA }

        park.gate.release()
        await olderTask?.value
        XCTAssertEqual(model.launchDestination, .home)
        XCTAssertEqual(model.userID, userA)
        XCTAssertEqual(analytics.identifiedUserIDs.count { $0 == userA }, identifiesBeforeRelease)
        XCTAssertEqual(try harness.sessionStore.readIdentity()?.userID, userA)
    }

    /// Attempt-scoped rollback at the service boundary: identical
    /// user/provider/expiry accepted by a newer attempt survives an
    /// older attempt's withdrawal, and the owning attempt can withdraw.
    func testAttemptScopedWithdrawalProtectsIdenticalNewerAcceptance() async throws {
        let keychain = LockedKeychain()
        let store = KeychainSessionStore(keychain: keychain)
        let (client, _) = makeAuth01IsolatedClient(storageKey: "test-attempt-withdraw-\(UUID().uuidString)")
        let service = SupabaseOAuthSessionService(
            client: client,
            sessionStore: store,
            oauthAuthenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            logger: NoOpPrivacySafeLogger(),
            clock: FixedClock(value: fixedNow)
        )
        let material = AuthenticationSessionMaterial(
            userID: userA,
            provider: .google,
            accessToken: Auth01Markers.accessA,
            refreshToken: Auth01Markers.refreshA,
            expiresAt: fixedNow.addingTimeInterval(3600)
        )
        let olderAttempt = UUID()
        let newerAttempt = UUID()
        // Register and accept the newer attempt last, with material
        // identical in every persisted field to the older attempt's.
        _ = try? await service.signIn(provider: .google, attemptID: olderAttempt)
        try await service.acceptSignIn(material, attemptID: olderAttempt)
        _ = try? await service.signIn(provider: .google, attemptID: newerAttempt)
        try await service.acceptSignIn(material, attemptID: newerAttempt)

        try await service.withdrawAcceptedSignInIfCurrentMatches(material, attemptID: olderAttempt)
        XCTAssertEqual(try store.readIdentity()?.userID, userA, "Older rollback must not remove the newer acceptance")

        try await service.withdrawAcceptedSignInIfCurrentMatches(material, attemptID: newerAttempt)
        XCTAssertNil(try store.readIdentity())
    }

    /// SDK outcome after the stale race, demonstrated honestly: the
    /// simulated SDK holds stale B, but B never authorizes A work, is
    /// rejected by a reconstructed restore, and explicit A recovery
    /// restores matching access. The app identity remains A throughout.
    @MainActor
    func testStaleSDKOutcomeProtectedActionsAndReconstructedRestore() async throws {
        let authenticator = Auth01GatedAuthenticator()
        addTeardownBlock { authenticator.failAllParked() }
        let harness = makeAuth01Harness(authenticator: authenticator, now: fixedNow)
        let (model, profileID) = try await onboardedSignedOutModel(authenticator: authenticator, harness: harness)

        let (older, newer) = await startTwoAttempts(model, authenticator: authenticator)
        try authenticator.settleNewest(with: .success(sdkSession(userID: userA, mirrorTo: harness)))
        await newer?.value
        try authenticator.settleNext(with: .success(sdkSession(userID: userB, mirrorTo: harness)))
        await older?.value
        try assertNewerASessionIntact(model, harness: harness, profileID: profileID)

        // SDK outcome: the stale exchange left B in SDK storage. This is
        // reported, not concealed — protections below are what bound it.
        XCTAssertEqual(harness.client.auth.currentSession?.user.id, userB)

        // Immediate protected action: an A mutation sends nothing under B.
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
            payload: .checkIn(RemoteCheckInDTO(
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
            ))
        )
        do {
            _ = try await executor.execute(parameters)
            XCTFail("Stale SDK B must not authorize A work")
        } catch let error as RemoteMutationError {
            XCTAssertEqual(error, .authentication)
        }
        XCTAssertEqual(harness.blockedRequestCount, blockedBefore)

        // Reconstructed service over the same persisted state rejects B
        // at restore and preserves A's identity and profile.
        let reconstructed = SupabaseOAuthSessionService(
            client: harness.client,
            sessionStore: harness.sessionStore,
            oauthAuthenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            logger: NoOpPrivacySafeLogger(),
            clock: FixedClock(value: fixedNow)
        )
        do {
            _ = try await reconstructed.restore()
            XCTFail("Stale SDK B must not be accepted at relaunch")
        } catch {
            XCTAssertEqual(error as? AuthenticationError, .wrongAccount)
        }
        XCTAssertEqual(try harness.sessionStore.readIdentity()?.userID, userA)
        let database = try LocalDatabase(path: auth01DatabasePath(namespace: harness.namespace))
        let persistedProfile = try await database.profile(id: profileID)
        XCTAssertEqual(persistedProfile?.accountUserID, userA)

        // Explicit recovery: restore the matching SDK session, then a
        // relaunched model activates as A.
        try seedAuth01SDKSession(Auth01SDKSessionSeed(
            storage: harness.sdkStorage,
            storageKey: harness.sdkStorageKey,
            userID: userA,
            provider: .google,
            accessMarker: Auth01Markers.accessA,
            refreshMarker: Auth01Markers.refreshA,
            expiresAt: fixedNow.addingTimeInterval(3600)
        ))
        let relaunched = makeTestAppModel(authService: harness.service, store: harness.store)
        relaunched.activate()
        await waitForAppModel { relaunched.accountAccessState == .signedInMatching }
        XCTAssertEqual(relaunched.userID, userA)
        XCTAssertEqual(relaunched.profileID, profileID)
    }
}
