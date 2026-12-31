import Foundation
@testable import SleepParalysisCompanion
import Supabase
import XCTest

/// AUTH-0 incident baseline.
///
/// The reported pattern was: logout from one Google account, then repeated
/// successful Apple and different-Google exchanges without apparent access.
/// Shared network/server success does not establish the device, the local
/// rejection, or the client's exact screen.
///
/// These tests use synthetic accounts only (boolean/UUID assertions, no token
/// values printed) and isolated stores: a fresh `LockedKeychain` per test,
/// the real `KeychainSessionStore`, the real `IntegratedPhase1Store` on a
/// unique local namespace, and a scripted OAuth authenticator standing in for
/// the provider callback. The pinned SDK client is real but never contacts the
/// network: the scripted authenticator bypasses `client.auth`, and
/// `client.auth.signOut()` returns early while the SDK holds no session.
///
/// Stable findings below are *observations of current behavior*, not approvals:
/// - `testRejectedBLeavesBIdentityAlongsideALocalProfile` pins the premature
///   identity write (Keychain claims B while the local database still holds A).
///   AUTH-1 should persist the new identity only after local activation
///   succeeds, or roll it back on `wrongAccount`.
/// - `testFreshRestoreWithoutSDKSessionCarriesNoTokens` pins the control case.
///   The fresh-restore fallback in `SupabaseOAuthSessionService` combines the
///   stored identity's user with the SDK session's tokens, so pairing a fresh
///   stored A with a live SDK B needs an AUTH-1 seam (injectable current-SDK
///   session) before it can be covered without touching production.
final class Auth0IncidentBaselineTests: XCTestCase {
    private let fixedNow = Date(timeIntervalSince1970: 1_753_660_800)
    private let userA = UUID(
        uuid: (0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0x4A, 0xAA, 0x8A, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA)
    )
    private let userB = UUID(
        uuid: (0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0x4B, 0xBB, 0x8B, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB)
    )

    private func auth0Session(userID: UUID, provider _: AuthenticationProvider, expiresAt: Date) throws -> Session {
        let json = """
        {
            "access_token": "synthetic-auth0-access",
            "token_type": "bearer",
            "expires_in": 3600,
            "expires_at": \(Int(expiresAt.timeIntervalSince1970)),
            "refresh_token": "synthetic-auth0-refresh",
            "user": {
                "id": "\(userID.uuidString.lowercased())",
                "aud": "authenticated",
                "role": "authenticated",
                "email": "user@example.com",
                "app_metadata": {},
                "user_metadata": {},
                "created_at": "2026-01-01T00:00:00Z",
                "updated_at": "2026-01-01T00:00:00Z"
            }
        }
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Session.self, from: Data(json.utf8))
    }

    private func sessionMaterial(
        userID: UUID,
        provider: AuthenticationProvider,
        expiresAt: Date
    ) -> AuthenticationSessionMaterial {
        AuthenticationSessionMaterial(
            userID: userID,
            provider: provider,
            accessToken: "synthetic-auth0-access",
            refreshToken: "synthetic-auth0-refresh",
            expiresAt: expiresAt
        )
    }

    private func freshExpiry() -> Date {
        fixedNow.addingTimeInterval(3600)
    }

    private struct Harness {
        let namespace: String
        let keychain: LockedKeychain
        let sessionStore: KeychainSessionStore
        let authenticator: ScriptedSupabaseOAuthAuthenticator
        let service: SupabaseOAuthSessionService
        let store: IntegratedPhase1Store
        let client: SupabaseClient
        let sdkStorage: Auth01InMemoryAuthStorage
        let sdkStorageKey: String
    }

    private func makeHarness(initialBehavior: ScriptedSupabaseOAuthAuthenticator.Behavior) throws -> Harness {
        let keychain = LockedKeychain()
        let sessionStore = KeychainSessionStore(keychain: keychain)
        let authenticator = ScriptedSupabaseOAuthAuthenticator(behavior: initialBehavior)
        // AUTH-1B.2: isolated SDK storage instead of the shared default
        // client — deterministic, offline, and free of cross-test leakage.
        let sdkStorageKey = "test-auth0-\(UUID().uuidString)"
        let (client, sdkStorage) = makeAuth01IsolatedClient(storageKey: sdkStorageKey)
        let service = SupabaseOAuthSessionService(
            client: client,
            sessionStore: sessionStore,
            oauthAuthenticator: authenticator,
            logger: NoOpPrivacySafeLogger(),
            clock: FixedClock(value: fixedNow)
        )
        let namespace = "test-auth0-\(UUID().uuidString)"
        let store = makeTestPhase1Store(namespace: namespace)
        // Mirror an initially successful staged result into SDK storage, as
        // the real SDK would during the exchange.
        if case let .success(session) = initialBehavior {
            try mirrorAuth01SDKSession(session, storage: sdkStorage, storageKey: sdkStorageKey)
        }
        return Harness(
            namespace: namespace,
            keychain: keychain,
            sessionStore: sessionStore,
            authenticator: authenticator,
            service: service,
            store: store,
            client: client,
            sdkStorage: sdkStorage,
            sdkStorageKey: sdkStorageKey
        )
    }

    private func databasePath(namespace: String) throws -> String {
        try LocalStoreLocation(namespace: namespace).databaseURL().path
    }

    private func sentinelCheckIn(profileID: UUID) -> SubmittedCheckIn {
        SubmittedCheckIn(
            id: UUID(),
            profileID: profileID,
            reportedForLocalDate: "2026-07-27",
            reportedTimezoneID: "Asia/Calcutta",
            occurrence: .yes,
            perceivedIntensity: nil,
            presentState: .fineNow,
            spcOutcome: .calmer,
            postEpisodeSupport: .calmingAudio,
            sleepHelpOutcome: nil,
            note: "auth0-sentinel",
            createdAt: fixedNow,
            updatedAt: fixedNow,
            revision: 1,
            deletedAt: nil
        )
    }

    private func completeOnboardingA(harness: Harness, profileID: UUID) async throws {
        try await harness.store.saveDraft(QuestionnaireDraft(
            id: UUID(),
            profileID: profileID,
            accountUserID: userA,
            episodeFrequency: .weekly,
            postEpisodeFeeling: .awakeScared,
            calmingPersonContext: .alone,
            createdAt: fixedNow,
            updatedAt: fixedNow
        ))
        _ = try await harness.store.completeQuestionnaire(profileID: profileID, userID: userA)
        var schedule = SleepSchedule.defaultValue
        schedule.isEnabled = false
        _ = try await harness.store.saveSchedule(schedule, profileID: profileID, userID: userA)
    }

    @MainActor
    private func signInAsA(harness: Harness, sessionA: AuthenticationSessionMaterial) async throws -> AppModel {
        let stagedA = try auth0Session(
            userID: sessionA.userID,
            provider: sessionA.provider,
            expiresAt: sessionA.expiresAt
        )
        try mirrorAuth01SDKSession(stagedA, storage: harness.sdkStorage, storageKey: harness.sdkStorageKey)
        harness.authenticator.setBehavior(.success(stagedA))
        let model = makeTestAppModel(authService: harness.service, store: harness.store)
        model.signIn(provider: sessionA.provider)
        await waitForAppModel { model.launchDestination == .home }
        return model
    }

    // MARK: - Sign-out baseline

    @MainActor
    func testSignOutClearsKeychainIdentityAndKeepsLocalProfileA() async throws {
        let sessionA = sessionMaterial(userID: userA, provider: .apple, expiresAt: freshExpiry())
        let harness = try makeHarness(initialBehavior: .success(auth0Session(
            userID: userA,
            provider: .apple,
            expiresAt: sessionA.expiresAt
        )))
        let snapshot = try await harness.store.resume(session: sessionA)
        XCTAssertEqual(snapshot.profile.accountUserID, userA)
        try await completeOnboardingA(harness: harness, profileID: snapshot.profile.id)

        let model = makeTestAppModel(authService: harness.service, store: harness.store)
        model.signIn(provider: .apple)
        await waitForAppModel { model.launchDestination == .home }
        XCTAssertEqual(model.userID, userA)

        // Offline-completable sign-out: drop the SDK session first (revoke is
        // unreachable on the blocked transport, and the conservative path
        // keeps local state when revocation fails).
        try harness.sdkStorage.remove(key: harness.sdkStorageKey)
        model.signOut()
        await waitForAppModel { model.launchDestination == .authentication }

        XCTAssertNil(try harness.sessionStore.readIdentity())
        XCTAssertNil(model.profileID)
        XCTAssertNil(model.userID)
        XCTAssertEqual(model.accountAccessState, .signedOut)

        let database = try LocalDatabase(path: databasePath(namespace: harness.namespace))
        let profile = try await database.profile(id: snapshot.profile.id)
        XCTAssertEqual(profile?.accountUserID, userA)
    }

    // MARK: - Cross-account rejection (same-provider and different-provider B)

    @MainActor
    func testRejectedBSameProviderExposesNoAContent() async throws {
        try await runRejectionFlow(bProvider: .apple)
    }

    @MainActor
    func testRejectedBDifferentProviderExposesNoAContent() async throws {
        try await runRejectionFlow(bProvider: .google)
    }

    @MainActor
    private func runRejectionFlow(bProvider: AuthenticationProvider) async throws {
        let sessionA = sessionMaterial(userID: userA, provider: .apple, expiresAt: freshExpiry())
        let harness = try makeHarness(initialBehavior: .success(auth0Session(
            userID: userA,
            provider: .apple,
            expiresAt: sessionA.expiresAt
        )))
        let snapshot = try await harness.store.resume(session: sessionA)
        try await completeOnboardingA(harness: harness, profileID: snapshot.profile.id)
        try await harness.store.saveCheckIn(sentinelCheckIn(profileID: snapshot.profile.id), userID: userA)

        let model = makeTestAppModel(authService: harness.service, store: harness.store)
        model.signIn(provider: .apple)
        await waitForAppModel { model.launchDestination == .home }
        try harness.sdkStorage.remove(key: harness.sdkStorageKey)
        model.signOut()
        await waitForAppModel { model.launchDestination == .authentication }

        let sessionB = sessionMaterial(userID: userB, provider: bProvider, expiresAt: freshExpiry())
        let stagedB = try auth0Session(
            userID: userB,
            provider: bProvider,
            expiresAt: sessionB.expiresAt
        )
        try mirrorAuth01SDKSession(stagedB, storage: harness.sdkStorage, storageKey: harness.sdkStorageKey)
        harness.authenticator.setBehavior(.success(stagedB))
        model.signIn(provider: bProvider)
        await waitForAppModel { model.accountAccessState == .wrongAccount }

        XCTAssertEqual(model.launchDestination, .authentication)
        XCTAssertEqual(model.authenticationState, .failed)
        XCTAssertNil(model.profileID)
        XCTAssertNil(model.userID)
        XCTAssertTrue(model.checkIns.isEmpty)

        do {
            _ = try await harness.store.resume(session: sessionB)
            XCTFail("Expected wrongAccount for a different account.")
        } catch {
            XCTAssertEqual(error as? AuthenticationError, .wrongAccount)
        }

        let database = try LocalDatabase(path: databasePath(namespace: harness.namespace))
        let profile = try await database.profile(id: snapshot.profile.id)
        XCTAssertEqual(profile?.accountUserID, userA)
        let visibleToB = try await database.profileVisibleToSignedInUser(profileID: snapshot.profile.id, userID: userB)
        XCTAssertNil(visibleToB)
    }

    // MARK: - Ordering observation (red baseline, pinned as passing)

    /// AUTH-1B successor to the former characterization
    /// `testRejectedBLeavesBIdentityAlongsideALocalProfile`: the rejected
    /// candidate must not leave an accepted B identity beside A's profile.
    @MainActor
    func testRejectedBDoesNotLeaveBIdentityAlongsideALocalProfile() async throws {
        let sessionA = sessionMaterial(userID: userA, provider: .apple, expiresAt: freshExpiry())
        let harness = try makeHarness(initialBehavior: .success(auth0Session(
            userID: userA,
            provider: .apple,
            expiresAt: sessionA.expiresAt
        )))
        let snapshot = try await harness.store.resume(session: sessionA)
        try await completeOnboardingA(harness: harness, profileID: snapshot.profile.id)

        let model = makeTestAppModel(authService: harness.service, store: harness.store)
        model.signIn(provider: .apple)
        await waitForAppModel { model.launchDestination == .home }
        try harness.sdkStorage.remove(key: harness.sdkStorageKey)
        model.signOut()
        await waitForAppModel { model.launchDestination == .authentication }

        let sessionB = sessionMaterial(userID: userB, provider: .google, expiresAt: freshExpiry())
        let stagedB = try auth0Session(
            userID: userB,
            provider: .google,
            expiresAt: sessionB.expiresAt
        )
        try mirrorAuth01SDKSession(stagedB, storage: harness.sdkStorage, storageKey: harness.sdkStorageKey)
        harness.authenticator.setBehavior(.success(stagedB))
        model.signIn(provider: .google)
        await waitForAppModel { model.accountAccessState == .wrongAccount }

        // AUTH-1B: the candidate is validated before durable acceptance,
        // so rejection leaves no B identity while the database holds A.
        XCTAssertNotEqual(try harness.sessionStore.readIdentity()?.userID, userB)
        XCTAssertNil(try harness.sessionStore.readIdentity())
        let database = try LocalDatabase(path: databasePath(namespace: harness.namespace))
        let currentProfile = try await database.profile(id: snapshot.profile.id)
        XCTAssertEqual(currentProfile?.accountUserID, userA)
    }

    // MARK: - Relaunch over the mismatched window

    @MainActor
    func testRelaunchAfterRejectedBDoesNotRestoreBAsAccepted() async throws {
        let sessionA = sessionMaterial(userID: userA, provider: .apple, expiresAt: freshExpiry())
        let harness = try makeHarness(initialBehavior: .success(auth0Session(
            userID: userA,
            provider: .apple,
            expiresAt: sessionA.expiresAt
        )))
        let snapshot = try await harness.store.resume(session: sessionA)
        try await completeOnboardingA(harness: harness, profileID: snapshot.profile.id)
        let sentinel = sentinelCheckIn(profileID: snapshot.profile.id)
        try await harness.store.saveCheckIn(sentinel, userID: userA)

        let firstModel = makeTestAppModel(authService: harness.service, store: harness.store)
        firstModel.signIn(provider: .apple)
        await waitForAppModel { firstModel.launchDestination == .home }
        try harness.sdkStorage.remove(key: harness.sdkStorageKey)
        firstModel.signOut()
        await waitForAppModel { firstModel.launchDestination == .authentication }

        let stagedB = try auth0Session(
            userID: userB,
            provider: .google,
            expiresAt: freshExpiry()
        )
        try mirrorAuth01SDKSession(stagedB, storage: harness.sdkStorage, storageKey: harness.sdkStorageKey)
        harness.authenticator.setBehavior(.success(stagedB))
        firstModel.signIn(provider: .google)
        await waitForAppModel { firstModel.accountAccessState == .wrongAccount }

        // AUTH-1B successor expectation: no mismatched identity survives
        // to relaunch into, so cold launch is a clean signed-out splash —
        // B is never restored as accepted and A is not auto-reopened.
        let relaunched = makeTestAppModel(authService: harness.service, store: harness.store)
        relaunched.activate()
        await waitForAppModel { relaunched.launchDestination == .splash }
        XCTAssertEqual(relaunched.accountAccessState, .signedOut)
        XCTAssertNil(relaunched.profileID)
        XCTAssertNil(relaunched.userID)

        let database = try LocalDatabase(path: databasePath(namespace: harness.namespace))
        let pending = try await database.operations(profileID: snapshot.profile.id).filter { $0.entityType == .checkIn }
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending.first?.state, .pending)
        XCTAssertEqual(pending.first?.attemptCount, 0)
    }

    // MARK: - Recovery as A

    @MainActor
    func testSignInAsAAfterRejectedBRecoversHomeWithSentinel() async throws {
        let sessionA = sessionMaterial(userID: userA, provider: .apple, expiresAt: freshExpiry())
        let harness = try makeHarness(initialBehavior: .success(auth0Session(
            userID: userA,
            provider: .apple,
            expiresAt: sessionA.expiresAt
        )))
        let seeded = try await harness.store.resume(session: sessionA)
        try await completeOnboardingA(harness: harness, profileID: seeded.profile.id)
        let sentinel = sentinelCheckIn(profileID: seeded.profile.id)
        try await harness.store.saveCheckIn(sentinel, userID: userA)

        let firstModel = makeTestAppModel(authService: harness.service, store: harness.store)
        firstModel.signIn(provider: .apple)
        await waitForAppModel { firstModel.launchDestination == .home }
        try harness.sdkStorage.remove(key: harness.sdkStorageKey)
        firstModel.signOut()
        await waitForAppModel { firstModel.launchDestination == .authentication }

        let stagedB = try auth0Session(
            userID: userB,
            provider: .google,
            expiresAt: freshExpiry()
        )
        try mirrorAuth01SDKSession(stagedB, storage: harness.sdkStorage, storageKey: harness.sdkStorageKey)
        harness.authenticator.setBehavior(.success(stagedB))
        firstModel.signIn(provider: .google)
        await waitForAppModel { firstModel.accountAccessState == .wrongAccount }

        let recovered = try await signInAsA(harness: harness, sessionA: sessionA)
        XCTAssertEqual(recovered.accountAccessState, .signedInMatching)
        XCTAssertEqual(recovered.profileID, seeded.profile.id)
        XCTAssertEqual(recovered.userID, userA)
        XCTAssertTrue(recovered.checkIns.contains { $0.note == "auth0-sentinel" })
    }

    // MARK: - Delayed activation after logout

    func testDelayedBActivationAfterLogoutIsRejected() async throws {
        let sessionA = sessionMaterial(userID: userA, provider: .apple, expiresAt: freshExpiry())
        let harness = try makeHarness(initialBehavior: .success(auth0Session(
            userID: userA,
            provider: .apple,
            expiresAt: sessionA.expiresAt
        )))
        let snapshot = try await harness.store.resume(session: sessionA)
        try harness.sessionStore.delete()

        let sessionB = sessionMaterial(userID: userB, provider: .google, expiresAt: freshExpiry())
        do {
            _ = try await harness.store.resume(session: sessionB)
            XCTFail("Expected wrongAccount for a different account.")
        } catch {
            XCTAssertEqual(error as? AuthenticationError, .wrongAccount)
        }

        let database = try LocalDatabase(path: databasePath(namespace: harness.namespace))
        let currentProfile = try await database.profile(id: snapshot.profile.id)
        XCTAssertEqual(currentProfile?.accountUserID, userA)
    }

    // MARK: - Partial onboarding still rejects B

    func testPartialOnboardingAStillRejectsB() async throws {
        let sessionA = sessionMaterial(userID: userA, provider: .apple, expiresAt: freshExpiry())
        let harness = try makeHarness(initialBehavior: .success(auth0Session(
            userID: userA,
            provider: .apple,
            expiresAt: sessionA.expiresAt
        )))
        let snapshot = try await harness.store.resume(session: sessionA)
        try await harness.store.saveDraft(QuestionnaireDraft(
            id: UUID(),
            profileID: snapshot.profile.id,
            accountUserID: userA,
            episodeFrequency: .weekly,
            postEpisodeFeeling: nil,
            calmingPersonContext: nil,
            createdAt: fixedNow,
            updatedAt: fixedNow
        ))

        let sessionB = sessionMaterial(userID: userB, provider: .google, expiresAt: freshExpiry())
        do {
            _ = try await harness.store.resume(session: sessionB)
            XCTFail("Expected wrongAccount for a different account.")
        } catch {
            XCTAssertEqual(error as? AuthenticationError, .wrongAccount)
        }

        let recovered = try await harness.store.resume(session: sessionA)
        XCTAssertEqual(recovered.profile.id, snapshot.profile.id)
        XCTAssertEqual(recovered.questionnaireDraft?.episodeFrequency, .weekly)
        XCTAssertNil(recovered.persona)
    }

    // MARK: - Restore controls (no SDK session present)

    func testFreshRestoreWithoutSDKSessionCarriesNoTokens() async throws {
        let harness = try makeHarness(initialBehavior: .failure(AuthenticationError.cancelled as any Error))
        try harness.sessionStore.writeIdentity(AuthenticationIdentityRecord(
            userID: userA,
            provider: .apple,
            expiresAt: freshExpiry()
        ))
        let refresher = ScriptedSupabaseAuthRefresher(behavior: .failure(URLError(.notConnectedToInternet)))
        let service = try SupabaseOAuthSessionService(
            client: SupabaseClient(
                supabaseURL: XCTUnwrap(URL(string: "https://example.supabase.co")),
                supabaseKey: "test-anon-key"
            ),
            sessionStore: harness.sessionStore,
            authRefresher: refresher,
            oauthAuthenticator: harness.authenticator,
            logger: NoOpPrivacySafeLogger(),
            clock: FixedClock(value: fixedNow)
        )

        let result = try await service.restore()
        guard case let .fresh(material) = try XCTUnwrap(result) else {
            return XCTFail("Expected a fresh restore without network use.")
        }
        XCTAssertEqual(material.userID, userA)
        XCTAssertTrue(material.accessToken.isEmpty)
        XCTAssertTrue(material.refreshToken.isEmpty)
        XCTAssertEqual(refresher.refreshCallCount, 0)
        XCTAssertEqual(try harness.sessionStore.readIdentity()?.userID, userA)
    }

    func testExpiredARestoreOfflinePreservesAWithoutCombining() async throws {
        let harness = try makeHarness(initialBehavior: .failure(AuthenticationError.cancelled as any Error))
        try harness.sessionStore.writeIdentity(AuthenticationIdentityRecord(
            userID: userA,
            provider: .apple,
            expiresAt: fixedNow.addingTimeInterval(-3600)
        ))
        let service = try SupabaseOAuthSessionService(
            client: SupabaseClient(
                supabaseURL: XCTUnwrap(URL(string: "https://example.supabase.co")),
                supabaseKey: "test-anon-key"
            ),
            sessionStore: harness.sessionStore,
            authRefresher: ScriptedSupabaseAuthRefresher(behavior: .failure(URLError(.notConnectedToInternet))),
            oauthAuthenticator: harness.authenticator,
            logger: NoOpPrivacySafeLogger(),
            clock: FixedClock(value: fixedNow)
        )

        let result = try await service.restore()
        guard case let .preservedOffline(material, classification) = try XCTUnwrap(result) else {
            return XCTFail("Expected expired A to be preserved offline.")
        }
        XCTAssertEqual(material.userID, userA)
        XCTAssertEqual(material.provider, .apple)
        XCTAssertTrue(material.accessToken.isEmpty)
        XCTAssertTrue(material.refreshToken.isEmpty)
        XCTAssertEqual(classification, .network)
        XCTAssertEqual(try harness.sessionStore.readIdentity()?.userID, userA)
    }
}
