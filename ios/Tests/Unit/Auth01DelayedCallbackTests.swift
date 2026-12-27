import Foundation
@testable import SleepParalysisCompanion
import Supabase
import XCTest

/// AUTH-0-1 Task 4: genuine delayed provider callbacks.
///
/// AUTH-0's `testDelayedBActivationAfterLogoutIsRejected` calls
/// `store.resume(session:)` directly. That pins local ownership at the
/// store boundary, but it never exercises an outstanding interactive
/// provider operation: nothing is in flight, so nothing is delayed. The
/// tests below use a deterministic gated authenticator behind the existing
/// `SupabaseOAuthAuthenticating` seam and drive the real `AppModel` and the
/// real `SupabaseOAuthSessionService`.
///
/// Architecture notes recorded here, not fixed here:
/// - `AppModel.signIn` launches an unstructured `Task` with no attempt
///   token and no cancellation handle; a second `signIn` starts a second
///   task, and whichever provider result resumes last wins.
/// - `AppModel.signOut` does not cancel an in-flight sign-in task, so a
///   late provider result still runs the full pipeline afterwards.
/// - On the reachable UI, provider buttons are disabled while
///   `authenticationState == .processing` (`FigmaAuthenticationView`
///   `.disabled(isProcessing)` on the Apple, Google, and create-account
///   actions, plus an early `guard` on the tap handler), which is why the
///   overlapping-attempt races below are programmatically reachable but
///   not reachable through two ordinary UI taps.
///
/// Gating discipline: every parked attempt is settled exactly once on the
/// test's chosen order; `addTeardownBlock` fails anything still parked so a
/// test can never leak a suspended task. No sleeps, no unbounded waits.
struct Auth1A1LegacyGate {
    let gated: Auth1AGatedRefresher
    let service: SupabaseOAuthSessionService
    let counting: Auth1A1CountingSessionStore
}

final class Auth01DelayedCallbackTests: XCTestCase {
    private let fixedNow = Date(timeIntervalSince1970: 1_753_660_800)
    private let userA = UUID(
        uuid: (0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0x4A, 0xAA, 0x8A, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA)
    )
    private let userB = UUID(
        uuid: (0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0x4B, 0xBB, 0x8B, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB)
    )

    /// Stages a scripted session AND mirrors it into isolated SDK storage
    /// when a harness is given — what the real SDK does during an exchange.
    /// Scripted material alone leaves the SDK empty, which no longer
    /// authorizes publication (AUTH-1B.2).
    private func sdkSession(userID: UUID, mirrorTo harness: Auth01Harness? = nil) throws -> Session {
        let isA = userID == userA
        let session = try Auth01Markers.sdkSession(
            userID: userID,
            provider: .google,
            accessMarker: isA ? Auth01Markers.accessA : Auth01Markers.accessB,
            refreshMarker: isA ? Auth01Markers.refreshA : Auth01Markers.refreshB,
            expiresAt: fixedNow.addingTimeInterval(3600)
        )
        if let harness {
            try mirrorAuth01SDKSession(session, storage: harness.sdkStorage, storageKey: harness.sdkStorageKey)
        }
        return session
    }

    @MainActor
    private func onboardedSignedOutModel(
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

    // Bounded downstream-processing wait for a stale callback, independent
    // of whether production accepts or rejects it (AUTH-0.2).
    //
    // Returns as soon as ANY of these is observed:
    // - the defect outcome (`wrongAccount`), proving AppModel processed the
    //   stale result and tore the session down; or
    // - a sustained quiescence window (30 consecutive 10 ms polls) in which
    //   no attempt is outstanding, authentication is `.ready`, the
    //   destination is Home, access is `signedInMatching`, and the persisted
    //   identity still names the accepted account.
    //
    // Limitation, recorded deliberately: with today's production code there
    // is no test-visible signal that fires exactly when AppModel finishes
    // processing a discarded result — a released continuation and zero
    // parked requests only prove the provider gate was released.
    // `AppModel.signIn` launches an unstructured `Task` and exposes no
    // completion handle, attempt token, or event stream. The quiescence
    // window is therefore the strongest available test-only evidence.

    @MainActor
    private func waitForOutstandingAttempt(
        _ authenticator: Auth01GatedAuthenticator,
        model: AppModel,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        await waitForAppModel(
            {
                authenticator.startedAttemptCount >= 1
                    && authenticator.outstandingAttemptCount >= 1
                    && model.authenticationState == .processing(.google)
            },
            file: file,
            line: line
        )
    }

    /// AUTH-1C successor (stronger than the AUTH-1B characterization it
    /// replaces): a delayed B provider result arriving after an
    /// intervening cold-start activation belongs to a superseded
    /// attempt. Activation takes ownership, so the stale result is
    /// discarded silently — no wrongAccount teardown, no failure state,
    /// no feedback, no Home, no A exposure, and no persisted identity.
    /// Completion is awaited through the attempt's own task handle, not
    /// a polling window.
    @MainActor
    func testDelayedBResultAfterSignOutIsRejected() async throws {
        let authenticator = Auth01GatedAuthenticator()
        addTeardownBlock { authenticator.failAllParked() }
        let harness = makeAuth01Harness(authenticator: authenticator, now: fixedNow)
        let (model, profileID) = try await onboardedSignedOutModel(authenticator: authenticator, harness: harness)

        model.signIn(provider: .google)
        await waitForOutstandingAttempt(authenticator, model: model)
        XCTAssertEqual(authenticator.lastProviderPassed, .google)
        let staleTask = model.activeSignInTask

        // Intervening lifecycle transition: a cold-start activation runs its
        // full restore pipeline while the provider result is outstanding.
        // Unlike a second sign-out here (observably a no-op while signed
        // out), activation has a synchronous loading transition and an
        // observable completion, so the test can prove the transition
        // finished before releasing the provider result. Activation
        // invalidates the parked attempt and restores nothing from the
        // empty Keychain.
        model.activate()
        XCTAssertEqual(model.launchDestination, .loading)
        await waitForAppModel { model.launchDestination == .splash }

        try authenticator.settleNext(with: .success(sdkSession(userID: userB, mirrorTo: harness)))
        await staleTask?.value

        // The stale callback is discarded: splash with the ordinary
        // signed-out state, usable provider controls, and no feedback.
        XCTAssertEqual(model.launchDestination, .splash)
        XCTAssertEqual(model.accountAccessState, .signedOut)
        XCTAssertEqual(model.authenticationState, .ready)
        XCTAssertNil(model.feedbackMessage)
        XCTAssertNil(model.profileID)
        XCTAssertNil(model.userID)
        XCTAssertTrue(model.checkIns.isEmpty)
        XCTAssertNil(try harness.sessionStore.readIdentity())
        let database = try LocalDatabase(path: auth01DatabasePath(namespace: harness.namespace))
        let currentProfile = try await database.profile(id: profileID)
        XCTAssertEqual(currentProfile?.accountUserID, userA)

        // Driving the normal splash/introduction path forward reaches
        // authentication in a clean signed-out state.
        model.continueFromSplash()
        XCTAssertEqual(model.launchDestination, .introduction(0))
        model.advanceIntroduction(from: 0)
        model.advanceIntroduction(from: 1)
        model.advanceIntroduction(from: 2)
        XCTAssertEqual(model.launchDestination, .authentication)
        XCTAssertEqual(model.accountAccessState, .signedOut)
        XCTAssertNil(model.feedbackMessage)
    }

    /// Provider cancellation before completion writes no identity and leaves
    /// the gate closed; a subsequent retry through the normal sign-in path
    /// still reaches Home.
    @MainActor
    func testCancelledSignInWritesNoIdentityAndRetrySucceeds() async throws {
        let authenticator = Auth01GatedAuthenticator()
        addTeardownBlock { authenticator.failAllParked() }
        let harness = makeAuth01Harness(authenticator: authenticator, now: fixedNow)
        let (model, profileID) = try await onboardedSignedOutModel(authenticator: authenticator, harness: harness)

        model.signIn(provider: .google)
        await waitForOutstandingAttempt(authenticator, model: model)

        authenticator.settleNext(with: .failure(CancellationError()))
        await waitForAppModel { model.authenticationState == .cancelled }
        XCTAssertNil(try harness.sessionStore.readIdentity())
        XCTAssertEqual(model.launchDestination, .authentication)
        XCTAssertNil(model.profileID)

        try authenticator.stage(.success(sdkSession(userID: userA, mirrorTo: harness)))
        model.signIn(provider: .google)
        await waitForAppModel { model.launchDestination == .home }
        XCTAssertEqual(model.accountAccessState, .signedInMatching)
        XCTAssertEqual(model.profileID, profileID)
        XCTAssertEqual(model.userID, userA)
    }

    /// A delayed older attempt does not prevent a newer valid attempt from
    /// activating: completing the newer attempt first reaches Home, and the
    /// older attempt then completes idempotently for the same account.
    @MainActor
    func testNewerValidAttemptCompletesBeforeDelayedOlderAttempt() async throws {
        let authenticator = Auth01GatedAuthenticator()
        addTeardownBlock { authenticator.failAllParked() }
        let harness = makeAuth01Harness(authenticator: authenticator, now: fixedNow)
        let (model, profileID) = try await onboardedSignedOutModel(authenticator: authenticator, harness: harness)

        let attemptBase = authenticator.startedAttemptCount
        model.signIn(provider: .google)
        await waitForOutstandingAttempt(authenticator, model: model)
        let olderTask = model.activeSignInTask
        model.signIn(provider: .google)
        await waitForAppModel {
            authenticator.startedAttemptCount == attemptBase + 2 && authenticator.outstandingAttemptCount == 2
        }
        let newerTask = model.activeSignInTask

        try authenticator.settleNewest(with: .success(sdkSession(userID: userA, mirrorTo: harness)))
        await newerTask?.value
        XCTAssertEqual(model.launchDestination, .home)

        // AUTH-0.2: release the remaining OLDEST attempt explicitly (the
        // AUTH-0.1 version used settleNewest again, which happened to be
        // equivalent with one attempt left but did not state the order).
        // AUTH-1C: completion is the older attempt's own task handle.
        try authenticator.settleNext(with: .success(sdkSession(userID: userA, mirrorTo: harness)))
        await olderTask?.value
        XCTAssertEqual(authenticator.outstandingAttemptCount, 0)
        let events = authenticator.recordedEvents
        XCTAssertTrue(
            events.contains { $0.hasPrefix("settled-newest-") },
            "Newest attempt must have been released first; events: \(events)"
        )
        XCTAssertTrue(
            events.contains { $0.hasPrefix("settled-next-") },
            "Oldest attempt must have been released last; events: \(events)"
        )
        XCTAssertEqual(model.launchDestination, .home)
        XCTAssertEqual(model.accountAccessState, .signedInMatching)
        XCTAssertEqual(model.profileID, profileID)
        XCTAssertEqual(model.userID, userA)
        XCTAssertEqual(try harness.sessionStore.readIdentity()?.userID, userA)
    }

    /// Intentional red regression (corrected in AUTH-0.2): the OLDER Google
    /// attempt resolves as B, the NEWER attempt resolves as A and reaches
    /// Home, and only then does the stale B result complete. Desired:
    /// attempt ownership — a superseded callback must not disturb a newer
    /// valid session. There is no such ownership in `AppModel.signIn`
    /// today, so the last writer wins and this FAILS.
    ///
    /// AUTH-0.1 correction: the previous version called `settleNext` twice.
    /// `settleNext` removes the OLDEST parked attempt, so the first call
    /// actually completed the older attempt as A and left the newer attempt
    /// to complete as B — the reverse of the scenario its name claimed.
    /// This version releases the NEWEST attempt first (`settleNewest`, as
    /// A) and the OLDEST last (`settleNext`, as B), and proves the order
    /// from the authenticator's recorded attempt-ID events. Completion
    /// synchronization no longer waits for `wrongAccount`; see
    /// `waitForStaleCallbackProcessing` for the method and its limitation.
    ///
    /// Reachability: programmatically reachable as shown; not reachable
    /// through two ordinary UI taps because provider buttons are disabled
    /// while `authenticationState == .processing`.
    @MainActor
    func testStaleBCompletionDoesNotDisturbNewerValidSession() async throws {
        let authenticator = Auth01GatedAuthenticator()
        addTeardownBlock { authenticator.failAllParked() }
        let harness = makeAuth01Harness(authenticator: authenticator, now: fixedNow)
        let (model, profileID) = try await onboardedSignedOutModel(authenticator: authenticator, harness: harness)

        // Steps 3-6: older attempt (will resolve as B), then newer (as A);
        // prove both are genuinely outstanding before releasing either.
        let attemptBase = authenticator.startedAttemptCount
        model.signIn(provider: .google)
        await waitForOutstandingAttempt(authenticator, model: model)
        let olderTask = model.activeSignInTask
        let olderAttemptID = authenticator.outstandingAttemptIDs.first
        model.signIn(provider: .google)
        await waitForAppModel {
            authenticator.startedAttemptCount == attemptBase + 2 && authenticator.outstandingAttemptCount == 2
        }
        let newerTask = model.activeSignInTask
        let outstandingIDs = authenticator.outstandingAttemptIDs
        XCTAssertEqual(outstandingIDs.count, 2)
        XCTAssertEqual(outstandingIDs.first, olderAttemptID)
        guard let olderID = outstandingIDs.first, let newerID = outstandingIDs.last, olderID != newerID else {
            return XCTFail("Expected two distinct outstanding attempts, got \(outstandingIDs).")
        }

        // Step 7-8: complete the NEWEST attempt successfully as A.
        try authenticator.settleNewest(with: .success(sdkSession(userID: userA, mirrorTo: harness)))
        await newerTask?.value
        XCTAssertEqual(model.launchDestination, .home)
        XCTAssertEqual(model.accountAccessState, .signedInMatching)
        XCTAssertEqual(model.profileID, profileID)
        XCTAssertEqual(model.userID, userA)
        XCTAssertEqual(try harness.sessionStore.readIdentity()?.userID, userA)
        XCTAssertNil(model.feedbackMessage)

        // A's protected local data marker, written before the stale
        // callback completes; it must survive that callback.
        let sentinel = auth01Sentinel(profileID: profileID)
        try await harness.store.saveCheckIn(sentinel, userID: userA)

        // Steps 9-10: complete the OLDEST outstanding request as B, then
        // await its full downstream processing through its own task.
        try authenticator.settleNext(with: .success(sdkSession(userID: userB, mirrorTo: harness)))
        await olderTask?.value

        // Genuine ordering proof from recorded attempt-ID events: the
        // newest attempt settled before the oldest, and the settled IDs
        // are exactly the two attempts proven outstanding above.
        let events = authenticator.recordedEvents
        let newestIndex = events.firstIndex(of: "settled-newest-\(newerID)")
        let oldestIndex = events.firstIndex(of: "settled-next-\(olderID)")
        XCTAssertNotNil(newestIndex, "Newest attempt \(newerID) settle not recorded; events: \(events)")
        XCTAssertNotNil(oldestIndex, "Oldest attempt \(olderID) settle not recorded; events: \(events)")
        if let newestIndex, let oldestIndex {
            XCTAssertLessThan(newestIndex, oldestIndex, "Newest must settle before oldest; events: \(events)")
        }

        // Step 11 / desired final state. RED on current production code,
        // which applies last-writer-wins: B's service-layer identity write
        // lands, resume throws wrongAccount, and every assertion below
        // except A's database ownership/data preservation fails.
        XCTAssertEqual(
            model.accountAccessState,
            .signedInMatching,
            "A stale B callback must not disturb the newer valid A session."
        )
        XCTAssertEqual(model.launchDestination, .home)
        XCTAssertEqual(model.userID, userA)
        XCTAssertEqual(model.profileID, profileID)
        XCTAssertEqual(try harness.sessionStore.readIdentity()?.userID, userA)
        XCTAssertEqual(model.authenticationState, .ready)
        XCTAssertNil(model.feedbackMessage)
        let database = try LocalDatabase(path: auth01DatabasePath(namespace: harness.namespace))
        let persistedProfile = try await database.profile(id: profileID)
        XCTAssertEqual(persistedProfile?.accountUserID, userA)
        let persistedCheckIns = try await database.checkIns(profileID: profileID)
        XCTAssertTrue(
            persistedCheckIns.contains { $0.id == sentinel.id },
            "A's protected local data must remain intact after a stale B callback."
        )
    }
}

extension Auth01SDKSessionMixingTests {
    // MARK: - AUTH-1A.1 legacy, expiry, and cancellation

    func writeLegacyA(_ counting: Auth1A1CountingSessionStore) throws {
        let legacy = AuthenticationSessionMaterial(
            userID: userA,
            provider: .apple,
            accessToken: Auth01Markers.accessA,
            refreshToken: Auth01Markers.refreshA,
            expiresAt: freshExpiry()
        )
        try counting.writeLegacyForTest(legacy)
    }

    func makeLegacyGated() -> Auth1A1LegacyGate {
        let gated = Auth1AGatedRefresher()
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            refresher: gated,
            now: fixedNow
        )
        let (service, counting) = makeCountingService(harness: harness, gated: gated)
        return Auth1A1LegacyGate(gated: gated, service: service, counting: counting)
    }

    /// Legacy A refresh succeeds while a modern B identity appeared:
    /// migration must not overwrite B; both records are preserved.
    func testLegacySuccessDoesNotOverwriteModernIdentityAddedDuringRefresh() async throws {
        let gate = makeLegacyGated()
        let gated = gate.gated
        let service = gate.service
        let counting = gate.counting
        try writeLegacyA(counting)
        defer { gated.releaseAll(with: .failure(AuthenticationError.cancelled)) }

        let task = Task { try await service.restore() }
        await waitEntered(gated)
        try counting.writeIdentity(AuthenticationIdentityRecord(
            userID: userB,
            provider: .apple,
            expiresAt: freshExpiry()
        ))
        try gated.releaseAll(with: .success(sdkSession(userA, expiresAt: freshExpiry())))

        do {
            _ = try await task.value
            XCTFail("Expected wrongAccount; legacy migration must not overwrite modern B.")
        } catch {
            XCTAssertEqual(error as? AuthenticationError, .wrongAccount)
        }
        XCTAssertEqual(try counting.readIdentity()?.userID, userB)
        XCTAssertEqual(try counting.readLegacyMaterial()?.userID, userA)
    }

    /// Legacy A is replaced by legacy B while suspended; a successful A
    /// response must not migrate over B.
    func testLegacyReplacedDuringRefreshSuccessIsRejected() async throws {
        let gate = makeLegacyGated()
        let gated = gate.gated
        let service = gate.service
        let counting = gate.counting
        try writeLegacyA(counting)
        defer { gated.releaseAll(with: .failure(AuthenticationError.cancelled)) }

        let task = Task { try await service.restore() }
        await waitEntered(gated)
        let legacyB = AuthenticationSessionMaterial(
            userID: userB,
            provider: .apple,
            accessToken: Auth01Markers.accessB,
            refreshToken: Auth01Markers.refreshB,
            expiresAt: freshExpiry()
        )
        try counting.writeLegacyForTest(legacyB)
        try gated.releaseAll(with: .success(sdkSession(userA, expiresAt: freshExpiry())))

        do {
            _ = try await task.value
            XCTFail("Expected wrongAccount when legacy record was replaced.")
        } catch {
            XCTAssertEqual(error as? AuthenticationError, .wrongAccount)
        }
        XCTAssertEqual(try counting.readLegacyMaterial()?.userID, userB)
        XCTAssertNil(try counting.readIdentity())
    }

    /// Legacy definitive rejection while a modern B identity exists
    /// must erase neither record (a both-records delete is forbidden).
    func testLegacyDefinitiveRejectionPreservesModernIdentity() async throws {
        let gate = makeLegacyGated()
        let gated = gate.gated
        let service = gate.service
        let counting = gate.counting
        try writeLegacyA(counting)
        defer { gated.releaseAll(with: .failure(AuthenticationError.cancelled)) }

        let task = Task { try await service.restore() }
        await waitEntered(gated)
        try counting.writeIdentity(AuthenticationIdentityRecord(
            userID: userB,
            provider: .apple,
            expiresAt: freshExpiry()
        ))
        gated.releaseAll(with: .failure(definitiveError()))

        do {
            _ = try await task.value
            XCTFail("Expected wrongAccount; legacy rejection must not erase modern B.")
        } catch {
            XCTAssertEqual(error as? AuthenticationError, .wrongAccount)
        }
        XCTAssertEqual(try counting.readIdentity()?.userID, userB)
        XCTAssertEqual(try counting.readLegacyMaterial()?.userID, userA)
        XCTAssertEqual(counting.totalDeleteCount, 0)
    }

    /// Legacy removed while suspended, released offline: rejection,
    /// not preserved A material for a record that no longer exists.
    func testLegacyRemovedDuringRefreshOfflineIsRejected() async throws {
        let gate = makeLegacyGated()
        let gated = gate.gated
        let service = gate.service
        let counting = gate.counting
        try writeLegacyA(counting)
        defer { gated.releaseAll(with: .failure(AuthenticationError.cancelled)) }

        let task = Task { try await service.restore() }
        await waitEntered(gated)
        try counting.deleteLegacyMaterial()
        gated.releaseAll(with: .failure(URLError(.notConnectedToInternet)))

        do {
            _ = try await task.value
            XCTFail("Expected wrongAccount when legacy record was removed.")
        } catch {
            XCTAssertEqual(error as? AuthenticationError, .wrongAccount)
        }
        XCTAssertNil(try counting.readLegacyMaterial())
        XCTAssertNil(try counting.readIdentity())
    }

    /// A Keychain read fault that begins after the refresh must surface
    /// as keychainFailure, not be swallowed into wrongAccount.
    func testLegacyPostAwaitReadFaultPropagatesKeychainFailure() async throws {
        let gate = makeLegacyGated()
        let gated = gate.gated
        let service = gate.service
        let counting = gate.counting
        try writeLegacyA(counting)
        defer { gated.releaseAll(with: .failure(AuthenticationError.cancelled)) }

        let task = Task { try await service.restore() }
        await waitEntered(gated)
        counting.failLegacyReads = true
        try gated.releaseAll(with: .success(sdkSession(userA, expiresAt: freshExpiry())))

        do {
            _ = try await task.value
            XCTFail("Expected keychainFailure from the post-await read.")
        } catch {
            XCTAssertEqual(error as? AuthenticationError, .keychainFailure)
        }
        counting.failLegacyReads = false
        XCTAssertEqual(try counting.readLegacyMaterial()?.userID, userA)
        XCTAssertNil(try counting.readIdentity())
    }

    /// Fresh app metadata with an expired matching SDK session must not
    /// return the expired SDK credentials as fresh; it refreshes instead.
    func testFreshStoredAWithExpiredSDKAAttemptsRefreshNotExpiredFresh() async throws {
        let refresher = ScriptedSupabaseAuthRefresher(behavior: .failure(URLError(.notConnectedToInternet)))
        let (harness, _) = makeServiceHarness(refresher: refresher)
        try writeStoredA(harness, expiresAt: freshExpiry())
        try seedSDK(harness, userID: userA, expiresAt: fixedNow.addingTimeInterval(-60))
        checkPreconditions(
            harness,
            expectedSDKUserID: userA,
            expectedAccessMarker: Auth01Markers.accessA,
            expectedRefreshMarker: Auth01Markers.refreshA
        )

        let result = try await harness.service.restore()

        guard case let .preservedOffline(material, _) = result else {
            return XCTFail("Expected offline preservation, not expired credentials as fresh.")
        }
        XCTAssertEqual(material.userID, userA)
        XCTAssertEqual(refresher.refreshCallCount, 1)
        XCTAssertTrue(refresher.allRefreshTokensPassed.allSatisfy { $0 == Auth01Markers.refreshA })
    }

    /// Cancelling at the gate, then releasing a successful A response,
    /// must surface cancellation and write nothing.
    func testCancelledRefreshSuccessWritesNothing() async throws {
        let gated = Auth1AGatedRefresher()
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            refresher: gated,
            now: fixedNow
        )
        let (service, counting) = makeCountingService(harness: harness, gated: gated)
        let staleA = AuthenticationIdentityRecord(
            userID: userA,
            provider: .apple,
            expiresAt: fixedNow.addingTimeInterval(-3600)
        )
        try counting.writeIdentity(staleA)
        defer { gated.releaseAll(with: .failure(AuthenticationError.cancelled)) }
        let writesBefore = counting.writeCount

        let task = Task { try await service.restore() }
        await waitEntered(gated)
        task.cancel()
        try gated.releaseAll(with: .success(sdkSession(userA, expiresAt: freshExpiry())))

        do {
            _ = try await task.value
            XCTFail("Expected CancellationError.")
        } catch {
            XCTAssertTrue(error is CancellationError, "Expected CancellationError, got a different typed error.")
        }
        XCTAssertEqual(try counting.readIdentity(), staleA)
        XCTAssertEqual(counting.writeCount, writesBefore)
        XCTAssertEqual(counting.totalDeleteCount, 0)
    }

    /// Cancelling at the gate, then releasing a network failure, must
    /// not masquerade as offline recovery.
    func testCancelledRefreshFailureIsNotOfflineRecovery() async throws {
        let gated = Auth1AGatedRefresher()
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            refresher: gated,
            now: fixedNow
        )
        let (service, counting) = makeCountingService(harness: harness, gated: gated)
        let staleA = AuthenticationIdentityRecord(
            userID: userA,
            provider: .apple,
            expiresAt: fixedNow.addingTimeInterval(-3600)
        )
        try counting.writeIdentity(staleA)
        defer { gated.releaseAll(with: .failure(AuthenticationError.cancelled)) }

        let task = Task { try await service.restore() }
        await waitEntered(gated)
        task.cancel()
        gated.releaseAll(with: .failure(URLError(.notConnectedToInternet)))

        do {
            _ = try await task.value
            XCTFail("Expected CancellationError.")
        } catch {
            XCTAssertTrue(error is CancellationError, "Expected CancellationError, got a different typed error.")
        }
        XCTAssertEqual(try counting.readIdentity(), staleA)
        XCTAssertEqual(counting.totalDeleteCount, 0)
    }

    /// Real SDK boundary: with no SDK session, the default refresher's
    /// nil argument throws session-missing without any network request.
    func testDefaultRefresherWithoutSDKSessionMakesNoRequest() async throws {
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
        let refresher = DefaultSupabaseAuthRefresher(client: harness.client)
        XCTAssertNil(harness.client.auth.currentSession)
        let before = harness.blockedRequestCount

        do {
            _ = try await refresher.refreshSession(refreshToken: nil)
            XCTFail("Expected session-missing.")
        } catch {
            XCTAssertEqual(error as? AuthError, .sessionMissing)
            XCTAssertFalse(error is URLError)
        }
        XCTAssertEqual(harness.blockedRequestCount, before)
    } // SDK storage changes A -> B while a stale-A refresh is suspended;
    /// a successful A response must not be accepted alongside SDK B.
    func testSDKReplacedDuringRefreshSuccessAIsRejected() async throws {
        let gated = Auth1AGatedRefresher()
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            refresher: gated,
            now: fixedNow
        )
        let (service, counting) = makeCountingService(harness: harness, gated: gated)
        try counting.writeIdentity(AuthenticationIdentityRecord(
            userID: userA,
            provider: .apple,
            expiresAt: fixedNow.addingTimeInterval(-3600)
        ))
        try seedSDK(harness, userID: userA, expiresAt: fixedNow.addingTimeInterval(-60))
        defer { gated.releaseAll(with: .failure(AuthenticationError.cancelled)) }
        let writesBefore = counting.writeCount

        let task = Task { try await service.restore() }
        await waitEntered(gated)
        try replaceSDK(harness, with: userB)
        try gated.releaseAll(with: .success(sdkSession(userA, expiresAt: freshExpiry())))

        do {
            _ = try await task.value
            XCTFail("Expected wrongAccount when SDK owner changed during refresh.")
        } catch {
            XCTAssertEqual(error as? AuthenticationError, .wrongAccount)
        }
        XCTAssertEqual(try counting.readIdentity()?.userID, userA)
        XCTAssertEqual(counting.writeCount, writesBefore)
        XCTAssertEqual(counting.totalDeleteCount, 0)
        XCTAssertEqual(harness.client.auth.currentSession?.user.id, userB)
    }

    /// Same SDK replacement, released with a network failure: no offline
    /// A material may be manufactured alongside SDK B.
    func testSDKReplacedDuringRefreshNetworkFailureIsRejected() async throws {
        let gated = Auth1AGatedRefresher()
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            refresher: gated,
            now: fixedNow
        )
        let (service, counting) = makeCountingService(harness: harness, gated: gated)
        try counting.writeIdentity(AuthenticationIdentityRecord(
            userID: userA,
            provider: .apple,
            expiresAt: fixedNow.addingTimeInterval(-3600)
        ))
        try seedSDK(harness, userID: userA, expiresAt: fixedNow.addingTimeInterval(-60))
        defer { gated.releaseAll(with: .failure(AuthenticationError.cancelled)) }

        let task = Task { try await service.restore() }
        await waitEntered(gated)
        try replaceSDK(harness, with: userB)
        gated.releaseAll(with: .failure(URLError(.notConnectedToInternet)))

        do {
            _ = try await task.value
            XCTFail("Expected wrongAccount on SDK replacement with network failure.")
        } catch {
            XCTAssertEqual(error as? AuthenticationError, .wrongAccount)
        }
        XCTAssertEqual(try counting.readIdentity()?.userID, userA)
        XCTAssertEqual(counting.totalDeleteCount, 0)
        XCTAssertEqual(harness.client.auth.currentSession?.user.id, userB)
    }

    /// Same SDK replacement, released with definitive rejection: A must
    /// not be purged and B must not be signed out.
    func testSDKReplacedDuringRefreshDefinitiveRejectionIsRejected() async throws {
        let gated = Auth1AGatedRefresher()
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            refresher: gated,
            now: fixedNow
        )
        let (service, counting) = makeCountingService(harness: harness, gated: gated)
        try counting.writeIdentity(AuthenticationIdentityRecord(
            userID: userA,
            provider: .apple,
            expiresAt: fixedNow.addingTimeInterval(-3600)
        ))
        try seedSDK(harness, userID: userA, expiresAt: fixedNow.addingTimeInterval(-60))
        defer { gated.releaseAll(with: .failure(AuthenticationError.cancelled)) }

        let task = Task { try await service.restore() }
        await waitEntered(gated)
        try replaceSDK(harness, with: userB)
        gated.releaseAll(with: .failure(definitiveError()))

        do {
            _ = try await task.value
            XCTFail("Expected wrongAccount on SDK replacement with definitive rejection.")
        } catch {
            XCTAssertEqual(error as? AuthenticationError, .wrongAccount)
        }
        XCTAssertEqual(try counting.readIdentity()?.userID, userA)
        XCTAssertEqual(counting.totalDeleteCount, 0)
        XCTAssertEqual(harness.client.auth.currentSession?.user.id, userB)
    }

    /// Same SDK replacement, released with a conflicting B response:
    /// rejected without purging A or removing B's SDK session.
    func testSDKReplacedDuringRefreshConflictingResponseIsRejected() async throws {
        let gated = Auth1AGatedRefresher()
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            refresher: gated,
            now: fixedNow
        )
        let (service, counting) = makeCountingService(harness: harness, gated: gated)
        try counting.writeIdentity(AuthenticationIdentityRecord(
            userID: userA,
            provider: .apple,
            expiresAt: fixedNow.addingTimeInterval(-3600)
        ))
        try seedSDK(harness, userID: userA, expiresAt: fixedNow.addingTimeInterval(-60))
        defer { gated.releaseAll(with: .failure(AuthenticationError.cancelled)) }

        let task = Task { try await service.restore() }
        await waitEntered(gated)
        try replaceSDK(harness, with: userB)
        try gated.releaseAll(with: .success(sdkSession(userB, expiresAt: freshExpiry())))

        do {
            _ = try await task.value
            XCTFail("Expected wrongAccount for conflicting response after SDK replacement.")
        } catch {
            XCTAssertEqual(error as? AuthenticationError, .wrongAccount)
        }
        XCTAssertEqual(try counting.readIdentity()?.userID, userA)
        XCTAssertEqual(counting.totalDeleteCount, 0)
        XCTAssertEqual(harness.client.auth.currentSession?.user.id, userB)
    }
}
