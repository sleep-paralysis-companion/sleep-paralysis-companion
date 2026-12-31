import Foundation
@testable import SleepParalysisCompanion
import Supabase
import XCTest

/// Only the logout response is simulated. All other HTTP is rejected.
private final class AccountSwitchLogoutTransport: URLProtocol {
    override static func canInit(with _: URLRequest) -> Bool {
        true
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.path == "/auth/v1/logout", request.httpMethod == "POST",
              let response = HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
}

/// AUTH-0-1 Task 3: relaunch over the rejected-B window with reconstructed
/// service instances.
///
/// The current relaunch test reuses the existing service and store. The
/// tests below recreate every stateful service (`AppModel`,
/// `SupabaseOAuthSessionService`, `SupabaseClient`, `IntegratedPhase1Store`)
/// over the same persisted state, which is the closest a unit test can come
/// to a real subsequent launch:
///
/// - preserved: the isolated database file, the shared synthetic Keychain
///   (`LockedKeychain` instance), and the shared synthetic SDK session
///   storage (`Auth01InMemoryAuthStorage` instance, seeded with B to mirror
///   what a real provider exchange would have persisted);
/// - recreated: everything else, including new authenticator doubles.
///
/// Prior-generation background work cannot contaminate the new fixture by
/// construction: the old store was built with `remote == nil`, so its
/// background sync is a synchronous no-op; the old model's tasks capture
/// `self` weakly and end with the old model; and the old service's
/// auth-state observation is cancelled when the old service deinitializes.
///
/// This is service reconstruction, not OS process termination: no claim is
/// made about process death, file-protection unlock timing, or physical
/// cold-launch behavior.
final class Auth01ReconstructedLaunchTests: XCTestCase {
    private let fixedNow = Date(timeIntervalSince1970: 1_753_660_800)
    private let userA = UUID(
        uuid: (0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0x4A, 0xAA, 0x8A, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA)
    )
    private let userB = UUID(
        uuid: (0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0x4B, 0xBB, 0x8B, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB)
    )

    @MainActor
    func testProductionRootAppleGoogleAppleIsolatesAndRestoresBothStores() async throws {
        let key = UUID().uuidString
        let storage = Auth01InMemoryAuthStorage()
        let network = URLSessionConfiguration.ephemeral
        network.protocolClasses = [AccountSwitchLogoutTransport.self]
        let client = try SupabaseClient(
            supabaseURL: XCTUnwrap(URL(string: "https://switch.invalid")),
            supabaseKey: "test-anon-key",
            options: SupabaseClientOptions(
                auth: .init(
                    storage: storage,
                    storageKey: key,
                    autoRefreshToken: false,
                    emitLocalSessionAsInitialSession: true
                ),
                global: .init(session: URLSession(configuration: network))
            )
        )
        let provider = Auth01PersistenceMirroringAuthenticator(
            storage: storage, storageKey: key, behavior: .failure(AuthenticationError.cancelled)
        )
        let identities = KeychainSessionStore(keychain: LockedKeychain())
        let service = SupabaseOAuthSessionService(
            client: client,
            sessionStore: identities,
            oauthAuthenticator: provider,
            logger: NoOpPrivacySafeLogger()
        )
        let store = makeTestPhase1Store(namespace: key)
        let root = AccountSessionRoot(model: makeTestAppModel(authService: service, store: store))
        defer { AlarmSoundSelectionStore.deactivate() }
        root.current.activate()
        await waitForAppModel { root.current.launchDestination == .splash }
        root.current.continueFromSplash()
        root.current.skipIntroduction()

        func enter(_ owner: UUID, via method: AuthenticationProvider) async throws -> AppModel {
            let model = root.current
            XCTAssertEqual(model.launchDestination, .authentication)
            try provider.setBehavior(.success(Auth01Markers.sdkSession(
                userID: owner,
                provider: method,
                accessMarker: owner == userA ? Auth01Markers.accessA : Auth01Markers.accessB,
                refreshMarker: owner == userA ? Auth01Markers.refreshA : Auth01Markers.refreshB,
                expiresAt: Date().addingTimeInterval(3600)
            )))
            model.signIn(provider: method)
            await model.activeSignInTask?.value
            XCTAssertEqual(model.userID, owner)
            XCTAssertEqual(try identities.readIdentity()?.userID, owner)
            XCTAssertEqual(client.auth.currentSession?.user.id, owner)
            XCTAssertEqual(model.accountAccessState, .signedInMatching)
            return model
        }

        func leave(_ model: AppModel) async throws {
            model.signOut()
            await waitForAppModel { root.current !== model }
            XCTAssertNil(model.profileID)
            XCTAssertNil(root.current.userID)
            XCTAssertNil(try identities.readIdentity())
            XCTAssertNil(client.auth.currentSession)
            XCTAssertTrue(root.current.checkIns.isEmpty)
        }

        let apple = try await enter(userA, via: .apple)
        let first = try XCTUnwrap(apple.profileID)
        let clip = PersonalAudioClipMetadata(
            id: UUID(),
            profileID: first,
            source: .recorded,
            storageFormat: .m4a,
            byteCount: 1024,
            durationMilliseconds: 2000,
            createdOrImportedAt: Date(),
            availability: .ready,
            protectionVersion: 1
        )
        try await apple.store.saveClip(clip, userID: userA)
        var schedule = AlarmSchedule(
            name: "Apple only",
            kind: .wakeOnlyRecurring,
            bedtimeHour: nil,
            bedtimeMinute: nil,
            wakeHour: 9,
            wakeMinute: 15,
            weekdaysMask: 0b0001_0000,
            bedtimeReminderLeadMinutes: nil,
            wakeReminderLeadMinutes: nil,
            finalWakeAlarmEnabled: true
        )
        schedule.isEnabled = false
        _ = try await apple.store.saveAlarmSchedule(schedule, profileID: first, userID: userA)
        try await apple.store.updateBedtimeRemindersEnabled(false, profileID: first)
        let checkIn = auth01Sentinel(profileID: first)
        try await apple.store.saveCheckIn(checkIn, userID: userA)
        _ = try await apple.store.updateDisplayName("Apple marker", profileID: first, userID: userA)
        AlarmSoundSelectionStore.selectAlarm(assetID: "apple-sound", fileName: "apple.caf")
        try await leave(apple)

        let google = try await enter(userB, via: .google)
        let second = try XCTUnwrap(google.profileID)
        XCTAssertNotEqual(first, second)
        XCTAssertNotEqual(apple.store.location.accountFolder, google.store.location.accountFolder)
        XCTAssertTrue(google.checkIns.isEmpty)
        XCTAssertTrue(google.personalClips.isEmpty)
        XCTAssertTrue(google.alarmSchedules.isEmpty)
        XCTAssertEqual(google.settings?.bedtimeRemindersEnabled, true)
        XCTAssertNil(google.profile?.displayName)
        XCTAssertNil(AlarmSoundSelectionStore.selectedAlarmAssetID())
        XCTAssertEqual(google.launchDestination, .question(.episodeFrequency))
        _ = try await google.store.updateDisplayName("Google marker", profileID: second, userID: userB)
        let googleCheckIn = auth01Sentinel(profileID: second)
        try await google.store.saveCheckIn(googleCheckIn, userID: userB)
        let selected = try root.selectedStore()
        let saved = try await selected.automaticRestoreProfileID()
        XCTAssertEqual(saved, second)
        let rebuilt = AccountSessionRoot(model: makeTestAppModel(
            authService: service,
            store: makeTestPhase1Store(namespace: key)
        ))
        rebuilt.current.activate()
        await waitForAppModel { rebuilt.current.launchDestination != .loading }
        XCTAssertEqual(rebuilt.current.profileID, second)
        XCTAssertEqual(rebuilt.current.profile?.displayName, "Google marker")
        XCTAssertEqual(rebuilt.current.checkIns.map(\.id), [googleCheckIn.id])
        rebuilt.current.stopForegroundAlarmMonitoring()
        apple.signOut()
        XCTAssertEqual(root.current.userID, userB)
        try await leave(google)

        let restored = try await enter(userA, via: .apple)
        XCTAssertEqual(restored.profileID, first)
        XCTAssertEqual(restored.personalClips.map(\.id), [clip.id])
        XCTAssertEqual(restored.alarmSchedules.map(\.id), [schedule.id])
        XCTAssertEqual(restored.settings?.bedtimeRemindersEnabled, false)
        XCTAssertEqual(restored.profile?.displayName, "Apple marker")
        XCTAssertEqual(restored.checkIns.map(\.id), [checkIn.id])
        XCTAssertEqual(AlarmSoundSelectionStore.selectedAlarmAssetID(), "apple-sound")
        try await leave(restored)
        let other = try await enter(userB, via: .google)
        XCTAssertEqual(other.profileID, second)
        XCTAssertEqual(other.profile?.displayName, "Google marker")
        XCTAssertEqual(other.checkIns.map(\.id), [googleCheckIn.id])
        XCTAssertNil(AlarmSoundSelectionStore.selectedAlarmAssetID())
        try await leave(other)
        try await other.store.deleteLocalData(expectedUserID: userB, expectedProfileID: second)
        let surviving = try await enter(userA, via: .apple)
        XCTAssertEqual(surviving.profileID, first)
        XCTAssertEqual(surviving.checkIns.map(\.id), [checkIn.id])
    }

    @MainActor
    func testAccountRootInvalidSelectionCannotFallBackToAnotherOwner() async throws {
        let store = makeTestPhase1Store()
        let location = store.location
        let marker = try location.databaseURL().deletingLastPathComponent().appendingPathComponent("active-store")
        try Data("../primary".utf8).write(to: marker, options: .atomic)
        let root = AccountSessionRoot(model: makeTestAppModel(store: store))
        root.current.activate()
        await waitForAppModel { root.current.launchDestination != .loading }
        XCTAssertEqual(root.current.launchDestination, .recoverableError)
        XCTAssertNil(root.current.userID)
        XCTAssertNil(root.current.profileID)
        XCTAssertThrowsError(try root.selectedStore())
    }

    private struct PersistedBundle {
        let namespace: String
        let keychain: LockedKeychain
        let sdkStorage: Auth01InMemoryAuthStorage
        let sdkStorageKey: String
        let profileID: UUID
    }

    private func sdkSession(userID: UUID, provider: AuthenticationProvider) throws -> Session {
        let isA = userID == userA
        return try Auth01Markers.sdkSession(
            userID: userID,
            provider: provider,
            accessMarker: isA ? Auth01Markers.accessA : Auth01Markers.accessB,
            refreshMarker: isA ? Auth01Markers.refreshA : Auth01Markers.refreshB,
            expiresAt: fixedNow.addingTimeInterval(3600)
        )
    }

    @MainActor
    func testNewStoreAllowsExplicitGoogleBAfterCancellingWithSurvivingAppleA() async throws {
        let key = "reinstall-\(UUID().uuidString)"
        let (client, storage) = makeAuth01IsolatedClient(storageKey: key)
        let identities = KeychainSessionStore(keychain: LockedKeychain())
        let provider = Auth01PersistenceMirroringAuthenticator(
            storage: storage, storageKey: key, behavior: .failure(AuthenticationError.cancelled)
        )
        let service = SupabaseOAuthSessionService(
            client: client,
            sessionStore: identities,
            oauthAuthenticator: provider,
            logger: NoOpPrivacySafeLogger(),
            clock: FixedClock(value: fixedNow)
        )
        let expiry = Date().addingTimeInterval(3600)
        try identities.writeIdentity(AuthenticationIdentityRecord(userID: userA, provider: .apple, expiresAt: expiry))
        try seedAuth01SDKSession(Auth01SDKSessionSeed(
            storage: storage,
            storageKey: key,
            userID: userA,
            provider: .apple,
            accessMarker: Auth01Markers.accessA,
            refreshMarker: Auth01Markers.refreshA,
            expiresAt: expiry
        ))
        let model = makeTestAppModel(authService: service)
        model.activate()
        await waitForAppModel { model.launchDestination != .loading }
        XCTAssertEqual(model.launchDestination, .splash)
        model.continueFromSplash()
        model.skipIntroduction()
        model.signIn(provider: .google)
        await model.activeSignInTask?.value
        XCTAssertEqual(model.authenticationState, .cancelled)
        XCTAssertEqual(model.launchDestination, .authentication)
        XCTAssertNil(model.profileID)
        XCTAssertNil(model.userID)
        XCTAssertEqual(client.auth.currentSession?.user.id, userA)
        XCTAssertEqual(try identities.readIdentity()?.userID, userA)

        // Only the explicit provider callback replaces the SDK session.
        try provider.setBehavior(.success(Auth01Markers.sdkSession(
            userID: userB,
            provider: .google,
            accessMarker: Auth01Markers.accessB,
            refreshMarker: Auth01Markers.refreshB,
            expiresAt: expiry
        )))
        model.signIn(provider: .google)
        await model.activeSignInTask?.value
        XCTAssertEqual(model.launchDestination, .question(.episodeFrequency))
        XCTAssertEqual(model.userID, userB)
        XCTAssertNotNil(model.profileID)
        XCTAssertEqual(client.auth.currentSession?.user.id, userB)
        XCTAssertEqual(try identities.readIdentity()?.userID, userB)
        XCTAssertEqual(try identities.readIdentity()?.provider, .google)
    }

    /// Phase 1 on a first fixture generation: complete A onboarding, add a
    /// sentinel plus its pending mutation, sign out through the real AppModel
    /// action, authenticate as B, and observe local rejection. Returns only
    /// the synthetic persisted state; every service object is released.
    @MainActor
    private func onboardAAndRejectB() async throws -> PersistedBundle {
        let authenticator = ScriptedSupabaseOAuthAuthenticator(
            behavior: .failure(AuthenticationError.cancelled)
        )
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
        try await harness.store.saveCheckIn(auth01Sentinel(profileID: snapshot.profile.id), userID: userA)

        try authenticator.setBehavior(.success(sdkSession(userID: userA, provider: .google)))
        // Scripted provider does not write SDK storage; seed SDK A to mirror
        // what a real exchange persists, so the pre-publication recheck
        // observes the paired SDK (AUTH-1B.2).
        try seedAuth01SDKSession(Auth01SDKSessionSeed(
            storage: harness.sdkStorage,
            storageKey: harness.sdkStorageKey,
            userID: userA,
            provider: .google,
            accessMarker: Auth01Markers.accessA,
            refreshMarker: Auth01Markers.refreshA,
            expiresAt: fixedNow.addingTimeInterval(3600)
        ))
        let model = makeTestAppModel(authService: harness.service, store: harness.store)
        model.signIn(provider: .google)
        await waitForAppModel { model.launchDestination == .home }
        XCTAssertEqual(model.accountAccessState, .signedInMatching)

        try harness.sdkStorage.remove(key: harness.sdkStorageKey)
        model.signOut()
        await waitForAppModel { model.launchDestination == .authentication }

        try authenticator.setBehavior(.success(sdkSession(userID: userB, provider: .google)))
        model.signIn(provider: .google)
        await waitForAppModel { model.accountAccessState == .wrongAccount }

        // Mirror what a real provider exchange would have persisted in the
        // SDK store, so the relaunched client observes a live SDK B session.
        try seedAuth01SDKSession(Auth01SDKSessionSeed(
            storage: harness.sdkStorage,
            storageKey: harness.sdkStorageKey,
            userID: userB,
            provider: .google,
            accessMarker: Auth01Markers.accessB,
            refreshMarker: Auth01Markers.refreshB,
            expiresAt: fixedNow.addingTimeInterval(3600)
        ))
        return PersistedBundle(
            namespace: harness.namespace,
            keychain: harness.keychain,
            sdkStorage: harness.sdkStorage,
            sdkStorageKey: harness.sdkStorageKey,
            profileID: snapshot.profile.id
        )
    }

    @MainActor
    private func relaunchedModel(over bundle: PersistedBundle) -> (
        AppModel,
        ScriptedSupabaseOAuthAuthenticator
    ) {
        let authenticator = ScriptedSupabaseOAuthAuthenticator(
            behavior: .failure(AuthenticationError.cancelled)
        )
        let sessionStore = KeychainSessionStore(keychain: bundle.keychain)
        let (client, _) = makeAuth01IsolatedClient(storageKey: bundle.sdkStorageKey, storage: bundle.sdkStorage)
        let service = SupabaseOAuthSessionService(
            client: client,
            sessionStore: sessionStore,
            oauthAuthenticator: authenticator,
            logger: NoOpPrivacySafeLogger(),
            clock: FixedClock(value: fixedNow)
        )
        let store = IntegratedPhase1Store(
            location: LocalStoreLocation(namespace: bundle.namespace),
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain()),
            remote: nil
        )
        return (makeTestAppModel(authService: service, store: store), authenticator)
    }

    /// Full reconstructed-launch flow: rejection survives the relaunch as a
    /// closed gate, and retrying as A through the relaunched app's normal
    /// sign-in path restores Home, the original profile, the sentinel, and
    /// the still-pending mutation.
    @MainActor
    func testReconstructedServicesRejectBAndRecoverA() async throws {
        let bundle = try await onboardAAndRejectB()
        let (relaunched, authenticator) = relaunchedModel(over: bundle)

        // AUTH-1B successor: rejection persisted no B identity, so the
        // reconstructed launch over SDK B alone is a clean signed-out
        // splash (formerly wrongAccount over a persisted-B window). B is
        // not accepted and A is not auto-reopened; explicit A retry below
        // is the recovery path.
        relaunched.activate()
        await waitForAppModel { relaunched.launchDestination == .splash }
        XCTAssertEqual(relaunched.accountAccessState, .signedOut)
        XCTAssertNil(relaunched.profileID)
        XCTAssertNil(relaunched.userID)

        let database = try LocalDatabase(path: auth01DatabasePath(namespace: bundle.namespace))
        let pending = try await database.operations(profileID: bundle.profileID).filter {
            $0.entityType == .checkIn
        }
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending.first?.state, .pending)
        XCTAssertEqual(pending.first?.attemptCount, 0)

        try authenticator.setBehavior(.success(sdkSession(userID: userA, provider: .google)))
        // Scripted provider does not write SDK storage; seed SDK A to mirror
        // what a real exchange persists (AUTH-1B.1: acceptance rejects app A
        // over a conflicting SDK B, so the retry must present a paired SDK).
        try seedAuth01SDKSession(Auth01SDKSessionSeed(
            storage: bundle.sdkStorage,
            storageKey: bundle.sdkStorageKey,
            userID: userA,
            provider: .google,
            accessMarker: Auth01Markers.accessA,
            refreshMarker: Auth01Markers.refreshA,
            expiresAt: fixedNow.addingTimeInterval(3600)
        ))
        relaunched.signIn(provider: .google)
        await waitForAppModel { relaunched.launchDestination == .home }
        XCTAssertEqual(relaunched.accountAccessState, .signedInMatching)
        XCTAssertEqual(relaunched.profileID, bundle.profileID)
        XCTAssertEqual(relaunched.userID, userA)
        XCTAssertTrue(relaunched.checkIns.contains { $0.note == "auth01-sentinel" })
        let stillPending = try await database.operations(profileID: bundle.profileID).filter {
            $0.entityType == .checkIn
        }
        XCTAssertEqual(stillPending.count, 1)
        XCTAssertEqual(stillPending.first?.state, .pending)
        XCTAssertEqual(stillPending.first?.attemptCount, 0)
    }

    /// AUTH-1A: cold activation with stored identity A and SDK B must not
    /// expose A's profile or start authorized work. The protected store,
    /// its pending sentinel mutation, and stored A survive, and a
    /// reconstructed activation with a correctly paired SDK A reaches
    /// Home with the original profile and pending work intact.
    @MainActor
    func testColdActivationWithStoredAAndSDKBStaysOnAuthenticationAndRecovers() async throws {
        let gateway = Auth01RecordingGateway()
        let authenticator = ScriptedSupabaseOAuthAuthenticator(
            behavior: .failure(AuthenticationError.cancelled)
        )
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
        try await harness.store.saveCheckIn(auth01Sentinel(profileID: snapshot.profile.id), userID: userA)
        try harness.sessionStore.writeIdentity(AuthenticationIdentityRecord(
            userID: userA,
            provider: .google,
            expiresAt: fixedNow.addingTimeInterval(3600)
        ))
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

        // The activation store carries the recording gateway; the seeding
        // store above deliberately had no remote, so setup writes cannot
        // masquerade as activation traffic.
        let activationStore = IntegratedPhase1Store(
            location: LocalStoreLocation(namespace: harness.namespace),
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain()),
            remote: gateway
        )
        let model = makeTestAppModel(authService: harness.service, store: activationStore)
        model.activate()
        await waitForAppModel { model.accountAccessState == .wrongAccount }
        XCTAssertEqual(model.launchDestination, .authentication)
        XCTAssertNil(model.profileID)
        XCTAssertNil(model.userID)
        await auth01AssertNoGatewayTraffic(gateway)
        XCTAssertEqual(try harness.sessionStore.readIdentity()?.userID, userA)

        let database = try LocalDatabase(path: auth01DatabasePath(namespace: harness.namespace))
        let pendingBefore = try await database.operations(profileID: snapshot.profile.id).filter {
            $0.entityType == .checkIn
        }
        XCTAssertEqual(pendingBefore.count, 1)
        XCTAssertEqual(pendingBefore.first?.state, .pending)
        XCTAssertEqual(pendingBefore.first?.attemptCount, 0)

        // Deliberate A retry through the model's real sign-in path. The
        // synthetic provider returns A; seeding SDK A below mirrors what
        // a real provider exchange would have persisted in SDK storage
        // (the scripted authenticator does not write SDK storage, so
        // this is not presented as an interactive-login proof).
        try authenticator.setBehavior(.success(sdkSession(userID: userA, provider: .google)))
        try seedAuth01SDKSession(Auth01SDKSessionSeed(
            storage: harness.sdkStorage,
            storageKey: harness.sdkStorageKey,
            userID: userA,
            provider: .google,
            accessMarker: Auth01Markers.accessA,
            refreshMarker: Auth01Markers.refreshA,
            expiresAt: fixedNow.addingTimeInterval(3600)
        ))
        model.signIn(provider: .google)
        await waitForAppModel { model.launchDestination == .home }
        XCTAssertEqual(model.accountAccessState, .signedInMatching)
        XCTAssertEqual(model.profileID, snapshot.profile.id)
        XCTAssertEqual(model.userID, userA)
        // Real app-to-store-to-gateway path: any traffic after resumption
        // is paired A-to-A only.
        let retryCalls = await gateway.calls
        XCTAssertTrue(retryCalls.allSatisfy { $0.authenticatedUserID == userA && $0.payloadOwner == userA })

        // Reconstruct over the same stores with SDK A correctly paired.
        try seedAuth01SDKSession(Auth01SDKSessionSeed(
            storage: harness.sdkStorage,
            storageKey: harness.sdkStorageKey,
            userID: userA,
            provider: .google,
            accessMarker: Auth01Markers.accessA,
            refreshMarker: Auth01Markers.refreshA,
            expiresAt: fixedNow.addingTimeInterval(3600)
        ))
        let sessionStore = KeychainSessionStore(keychain: harness.keychain)
        let (client, _) = makeAuth01IsolatedClient(storageKey: harness.sdkStorageKey, storage: harness.sdkStorage)
        let service = SupabaseOAuthSessionService(
            client: client,
            sessionStore: sessionStore,
            oauthAuthenticator: authenticator,
            logger: NoOpPrivacySafeLogger(),
            clock: FixedClock(value: fixedNow)
        )
        let store = IntegratedPhase1Store(
            location: LocalStoreLocation(namespace: harness.namespace),
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain()),
            remote: nil
        )
        // Positive control: the recording gateway acknowledges a correctly
        // paired owner request, so its silence above is meaningful.
        let controlOperation = SynchronizationOperation(
            id: UUID(),
            profileID: snapshot.profile.id,
            entityType: .checkIn,
            entityID: UUID(),
            operation: .upsert,
            idempotencyKey: UUID(),
            baseRevision: 0,
            localRevision: 1,
            state: .pending,
            attemptCount: 0,
            nextAttemptAt: nil,
            lastErrorCategory: nil,
            createdAt: fixedNow,
            updatedAt: fixedNow
        )
        let control = RemoteMutationRequest(
            operation: controlOperation,
            authenticatedUserID: userA,
            payload: .checkIn(RemoteCheckInDTO(
                id: controlOperation.entityID,
                ownerUserID: userA,
                reportedForLocalDate: "2026-07-27",
                reportedTimezoneID: "Asia/Calcutta",
                occurrence: "yes",
                perceivedIntensity: nil,
                presentState: "fine_now",
                note: "auth1a-control",
                createdAt: fixedNow,
                updatedAt: fixedNow,
                revision: 1,
                deletedAt: nil
            ))
        )
        let countBeforeControl = await gateway.callCount
        _ = try await gateway.apply(control)
        let controlCount = await gateway.callCount
        // At least the control itself; legitimate retry sync may also
        // land in this window, and every call must be paired A-to-A.
        XCTAssertGreaterThanOrEqual(controlCount, countBeforeControl + 1)
        let allCalls = await gateway.calls
        XCTAssertTrue(allCalls.allSatisfy { $0.authenticatedUserID == userA && $0.payloadOwner == userA })

        let recovered = makeTestAppModel(authService: service, store: store)
        recovered.activate()
        await waitForAppModel { recovered.launchDestination == .home }
        XCTAssertEqual(recovered.accountAccessState, .signedInMatching)
        XCTAssertEqual(recovered.profileID, snapshot.profile.id)
        XCTAssertEqual(recovered.userID, userA)
        XCTAssertTrue(recovered.checkIns.contains { $0.note == "auth01-sentinel" })
        // The sentinel survived the conflict untouched (asserted above);
        // after legitimate resumption it may remain pending or have
        // synced through the paired gateway, but never failed or vanished.
        // AUTH-1B.1 starts the worker after acceptance (later than before),
        // so drain a transient syncing state before asserting.
        var pendingAfter = try await database.operations(profileID: snapshot.profile.id).filter {
            $0.entityType == .checkIn
        }
        for _ in 0 ..< 200 where pendingAfter.first?.state == .syncing {
            try? await Task.sleep(nanoseconds: 10_000_000)
            pendingAfter = try await database.operations(profileID: snapshot.profile.id).filter {
                $0.entityType == .checkIn
            }
        }
        XCTAssertEqual(pendingAfter.count, 1)
        XCTAssertTrue(pendingAfter.first?.state == .pending || pendingAfter.first?.state == .synced)
    }

    /// Same-model retry as A directly after B rejection restores Home with
    /// the sentinel and the untouched pending mutation.
    @MainActor
    func testSameModelRetryAAfterRejectedBRecoversHome() async throws {
        let authenticator = ScriptedSupabaseOAuthAuthenticator(
            behavior: .failure(AuthenticationError.cancelled)
        )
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
        try await harness.store.saveCheckIn(auth01Sentinel(profileID: snapshot.profile.id), userID: userA)

        try authenticator.setBehavior(.success(sdkSession(userID: userA, provider: .google)))
        try seedAuth01SDKSession(Auth01SDKSessionSeed(
            storage: harness.sdkStorage,
            storageKey: harness.sdkStorageKey,
            userID: userA,
            provider: .google,
            accessMarker: Auth01Markers.accessA,
            refreshMarker: Auth01Markers.refreshA,
            expiresAt: fixedNow.addingTimeInterval(3600)
        ))
        let model = makeTestAppModel(authService: harness.service, store: harness.store)
        model.signIn(provider: .google)
        await waitForAppModel { model.launchDestination == .home }
        try harness.sdkStorage.remove(key: harness.sdkStorageKey)
        model.signOut()
        await waitForAppModel { model.launchDestination == .authentication }

        try authenticator.setBehavior(.success(sdkSession(userID: userB, provider: .google)))
        model.signIn(provider: .google)
        await waitForAppModel { model.accountAccessState == .wrongAccount }

        try authenticator.setBehavior(.success(sdkSession(userID: userA, provider: .google)))
        try seedAuth01SDKSession(Auth01SDKSessionSeed(
            storage: harness.sdkStorage,
            storageKey: harness.sdkStorageKey,
            userID: userA,
            provider: .google,
            accessMarker: Auth01Markers.accessA,
            refreshMarker: Auth01Markers.refreshA,
            expiresAt: fixedNow.addingTimeInterval(3600)
        ))
        model.signIn(provider: .google)
        await waitForAppModel { model.launchDestination == .home }
        XCTAssertEqual(model.accountAccessState, .signedInMatching)
        XCTAssertEqual(model.profileID, snapshot.profile.id)
        XCTAssertEqual(model.userID, userA)
        XCTAssertTrue(model.checkIns.contains { $0.note == "auth01-sentinel" })
    }
}
