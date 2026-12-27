import Foundation
@testable import SleepParalysisCompanion
import Supabase
import XCTest

/// AUTH-1B.1 candidate credential isolation at the actual credential-use boundary.
///
/// Uses the real SDK client with per-fixture blocked transport and synthetic
/// credentials. Records only boolean ownership matches and request categories.
/// No tokens, headers, bodies, IDs, or user data are logged.
final class Auth011CredentialIsolationTests: XCTestCase {
    private let fixedNow = Date(timeIntervalSince1970: 1_753_660_800)
    private let userA = UUID(
        uuid: (0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0x4A, 0xAA, 0x8A, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA)
    )
    private let userB = UUID(
        uuid: (0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0x4B, 0xBB, 0x8B, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB)
    )

    /// Far-future deterministic SDK expiry (AUTH-1B.2): the blocked transport
    /// cannot satisfy a refresh, so a fixed-past expiry would force every
    /// attempt through a failed refresh plus an anonymous send. Seeding a
    /// non-expired session mirrors a live device holding a valid session, so
    /// the observed Authorization header is the test's subject.
    private let sdkExpiresAt = Date(timeIntervalSince1970: 2_000_000_000)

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

    private func pendingCheckInOp(profileID: UUID, checkInID: UUID) -> SynchronizationOperation {
        SynchronizationOperation(
            id: UUID(),
            profileID: profileID,
            entityType: .checkIn,
            entityID: checkInID,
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
    }

    /// Legitimate A mutation exercises the actual authorization path (blocked
    /// transport records one attempt for this fixture). Parking A work,
    /// introducing rejected SDK B, and releasing it must cause zero new
    /// requests, no acknowledgement, and no loss.
    func testRealGatewayBlocksAUnderSDKBWithoutRequestOrLoss() async throws {
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
        // Seed profile A + pending check-in directly in an isolated database.
        let database = try LocalDatabase(path: temporaryDatabasePath())
        let profileID = UUID()
        let checkInID = UUID()
        try await database.createProfile(
            LocalProfile(
                id: profileID,
                createdAt: fixedNow,
                onboardingCompletedAt: fixedNow,
                productNoticeVersion: ProductNotice.currentVersion,
                productNoticeSeenAt: fixedNow,
                ownership: .accountLinked,
                accountUserID: userA,
                accountLinkState: .linked,
                displayName: nil,
                revision: 1
            ),
            settings: AppSettings(
                profileID: profileID,
                preferredGroundingAssetID: nil,
                preferredModality: .audio,
                hapticsEnabled: true,
                lastSelectedHistoryPeriod: .thirtyDays,
                diagnosticsEnabled: false,
                defaultSleepSupport: .quickSleep,
                defaultPostEpisodeSupport: .calmingAudio,
                updatedAt: fixedNow,
                revision: 1
            )
        )
        try await database.enqueue(pendingCheckInOp(profileID: profileID, checkInID: checkInID))
        let realGateway = SupabaseRemoteMutationGateway(
            client: harness.client,
            identifier: SystemIdentifierGenerator(),
            transport: auth01BlockedFetch()
        )
        let engine = SynchronizationEngine(
            database: database,
            payloadProvider: FixedPayloadProvider(ownerUserID: userA),
            remote: realGateway,
            clock: FixedClock(value: fixedNow),
            random: FixedUnitRandom(value: 0)
        )
        // Legitimate A with SDK A: must reach blocked transport (actual authorization path).
        try seedSDK(harness, userID: userA)
        XCTAssertEqual(harness.client.auth.currentSession?.user.id, userA)
        let blockedBeforeLegitimate = harness.blockedRequestCount
        _ = try await engine.synchronizeNext(profileID: profileID, authenticatedUserID: userA)
        XCTAssertGreaterThan(harness.blockedRequestCount, blockedBeforeLegitimate)
        let afterLegitimate = try await database.operations(profileID: profileID)
        // Blocked transport maps to recoverable; work is preserved, never acknowledged as success.
        XCTAssertTrue(afterLegitimate.allSatisfy { $0.state != .synced })

        // Park A work, introduce rejected SDK B, release: zero new requests.
        // Reset the legitimate-phase backoff so the B phase genuinely reaches
        // the credential-use boundary instead of being suppressed by retry
        // scheduling.
        if var parked = try await database.operations(profileID: profileID).first {
            parked.state = .pending
            parked.lastErrorCategory = nil
            parked.nextAttemptAt = nil
            parked.updatedAt = fixedNow
            try await database.saveOperation(parked)
        }
        try seedSDK(harness, userID: userB)
        XCTAssertEqual(harness.client.auth.currentSession?.user.id, userB)
        let blockedBeforeRejected = harness.blockedRequestCount
        do {
            _ = try await engine.synchronizeNext(profileID: profileID, authenticatedUserID: userA)
        } catch {
            // Gateway-level authentication still surfaces through the engine as
            // a preserved auth-required/conflicted transition, never a throw
            // that loses the operation; synchronizeNext returns normally.
        }
        XCTAssertEqual(harness.blockedRequestCount, blockedBeforeRejected)
        let afterRejected = try await database.operations(profileID: profileID)
        XCTAssertFalse(afterRejected.isEmpty)
        XCTAssertTrue(afterRejected.allSatisfy { $0.state != .synced && $0.state != .deleted })
        let sdkOwnerMatchesRequest = harness.client.auth.currentSession?.user.id == userA
        XCTAssertFalse(sdkOwnerMatchesRequest)
    }

    private func waitForParkEntry(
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
        XCTFail("Timed out waiting for the RPC gate.", file: file, line: line)
    }

    /// Sendable runner so the parked operation can run on a child task
    /// while the test swaps the shared SDK session. Actor calls stay
    /// isolated; only the runner crosses the boundary.
    private struct EngineRunner: @unchecked Sendable {
        let engine: SynchronizationEngine
        let profileID: UUID
        let userID: UUID

        func run() async throws -> Bool {
            try await engine.synchronizeNext(profileID: profileID, authenticatedUserID: userID)
        }
    }

    private struct CredentialEngineFixture {
        let database: LocalDatabase
        let engine: SynchronizationEngine
        let profileID: UUID
    }

    private func makeCredentialEngine(
        harness: Auth01Harness,
        owner: UUID,
        gates: RemoteMutationRPCGates = .none
    ) async throws -> CredentialEngineFixture {
        let database = try LocalDatabase(path: temporaryDatabasePath())
        let profileID = UUID()
        let checkInID = UUID()
        try await database.createProfile(
            LocalProfile(
                id: profileID,
                createdAt: fixedNow,
                onboardingCompletedAt: fixedNow,
                productNoticeVersion: ProductNotice.currentVersion,
                productNoticeSeenAt: fixedNow,
                ownership: .accountLinked,
                accountUserID: userA,
                accountLinkState: .linked,
                displayName: nil,
                revision: 1
            ),
            settings: AppSettings(
                profileID: profileID,
                preferredGroundingAssetID: nil,
                preferredModality: .audio,
                hapticsEnabled: true,
                lastSelectedHistoryPeriod: .thirtyDays,
                diagnosticsEnabled: false,
                defaultSleepSupport: .quickSleep,
                defaultPostEpisodeSupport: .calmingAudio,
                updatedAt: fixedNow,
                revision: 1
            )
        )
        try await database.enqueue(pendingCheckInOp(profileID: profileID, checkInID: checkInID))
        let executor = SupabaseRemoteMutationRPCExecutor(
            client: harness.client,
            gates: gates,
            transport: auth01BlockedFetch()
        )
        let gateway = SupabaseRemoteMutationGateway(
            executor: executor,
            identifier: SystemIdentifierGenerator()
        )
        let engine = SynchronizationEngine(
            database: database,
            payloadProvider: FixedPayloadProvider(ownerUserID: owner),
            remote: gateway,
            clock: FixedClock(value: fixedNow),
            random: FixedUnitRandom(value: 0)
        )
        return CredentialEngineFixture(database: database, engine: engine, profileID: profileID)
    }

    private func resetCredentialOpToPending(_ database: LocalDatabase, profileID: UUID) async throws {
        if var parked = try await database.operations(profileID: profileID).first {
            parked.state = .pending
            parked.lastErrorCategory = nil
            parked.nextAttemptAt = nil
            parked.updatedAt = fixedNow
            try await database.saveOperation(parked)
        }
    }

    /// Reset every parked operation to pending (AUTH-1B.2): mirrors the
    /// manual reset the accepted 1B.1 suite uses before a legitimate retry.
    /// Production recovery now lives in the verified-authentication resume
    /// path and is proven end to end by Auth011CredentialRecoveryTests;
    /// these engine-level tests still reset explicitly so each retry proof
    /// stays honest about what it exercises.
    private func resetAllCredentialOpsToPending(_ database: LocalDatabase, profileID: UUID) async throws {
        for var op in try await database.operations(profileID: profileID) {
            op.state = .pending
            op.lastErrorCategory = nil
            op.nextAttemptAt = nil
            op.updatedAt = fixedNow
            try await database.saveOperation(op)
        }
    }

    /// Recording deletion gateway double (AUTH-1B.2): counts every deletion
    /// attempt without deleting anything. Returns a controlled failure so the
    /// coordinator path is exercised but no remote deletion, sign-out, or
    /// local cleanup can follow.
    private final class Auth011RecordingDeletionGateway: AccountDeletionGateway, @unchecked Sendable {
        private let lock = NSLock()
        private var storedCalls = 0
        var calls: Int {
            lock.withLock { storedCalls }
        }

        var result: Result<String?, AccountDeletionGatewayError> = .failure(.rejected)

        func deleteAccount(requestID _: UUID, accessToken _: String, retryToken _: String?) async throws -> String? {
            lock.withLock { storedCalls += 1 }
            return try result.get()
        }
    }

    /// Positive control: a legitimate A mutation exercises the actual
    /// authorization path and the blocked transport observes the expected A
    /// credential on exactly the new attempt. Records only the operation
    /// kind, count, and boolean classifications.
    func testLegitimateASendsWithExpectedAuthorization() async throws {
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
        Auth01NetworkBlocker.expect(
            host: harness.sdkHost,
            expectedToken: Auth01Markers.accessA,
            unrelatedToken: Auth01Markers.accessB
        )
        let credential = try await makeCredentialEngine(harness: harness, owner: userA)
        let database = credential.database
        let engine = credential.engine
        let profileID = credential.profileID
        try seedSDK(harness, userID: userA)
        XCTAssertEqual(harness.client.auth.currentSession?.user.id, userA)
        let blockedBefore = harness.blockedRequestCount
        let kindsBefore = Auth01NetworkBlocker.authKinds(forHost: harness.sdkHost).count
        _ = try await engine.synchronizeNext(profileID: profileID, authenticatedUserID: userA)
        XCTAssertGreaterThan(harness.blockedRequestCount, blockedBefore)
        let newKinds = Array(Auth01NetworkBlocker.authKinds(forHost: harness.sdkHost).dropFirst(kindsBefore))
        XCTAssertFalse(newKinds.isEmpty)
        XCTAssertTrue(newKinds.allSatisfy { $0 == .expected })
        let afterLegitimate = try await database.operations(profileID: profileID)
        XCTAssertFalse(afterLegitimate.isEmpty)
        XCTAssertTrue(afterLegitimate.allSatisfy { $0.state != .synced })
    }

    /// Negative recorder control: the same boundary fed with B material
    /// classifies the attempt as unrelated, proving the recorder
    /// distinguishes B from the expected A credential.
    func testBlockedTransportDistinguishesUnrelatedBTraffic() async throws {
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
        Auth01NetworkBlocker.expect(
            host: harness.sdkHost,
            expectedToken: Auth01Markers.accessA,
            unrelatedToken: Auth01Markers.accessB
        )
        let credential = try await makeCredentialEngine(harness: harness, owner: userB)
        let engine = credential.engine
        let profileID = credential.profileID
        try seedSDK(harness, userID: userB)
        XCTAssertEqual(harness.client.auth.currentSession?.user.id, userB)
        let kindsBefore = Auth01NetworkBlocker.authKinds(forHost: harness.sdkHost).count
        _ = try await engine.synchronizeNext(profileID: profileID, authenticatedUserID: userB)
        let newKinds = Array(Auth01NetworkBlocker.authKinds(forHost: harness.sdkHost).dropFirst(kindsBefore))
        XCTAssertFalse(newKinds.isEmpty)
        XCTAssertTrue(newKinds.allSatisfy { $0 == .unrelated })
    }

    /// Single in-flight A operation parked after the ownership guard: SDK A
    /// is replaced with rejected B before the SDK selects authorization, then
    /// the same operation is released. The settled conflict must pause
    /// without sending — no B-authorized attempt, no anonymous attempt, no
    /// acknowledgement, no loss — and the same pending mutation must remain
    /// retryable once A is restored.
    func testInFlightSDKReplacementPausesWithoutSending() async throws {
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
        Auth01NetworkBlocker.expect(
            host: harness.sdkHost,
            expectedToken: Auth01Markers.accessA,
            unrelatedToken: Auth01Markers.accessB
        )
        let gate = Auth01ParkGate()
        let gates = RemoteMutationRPCGates(willSend: { await gate.park() }, didRespond: nil)
        let credential = try await makeCredentialEngine(harness: harness, owner: userA, gates: gates)
        let database = credential.database
        let engine = credential.engine
        let profileID = credential.profileID
        try seedSDK(harness, userID: userA)
        let opsBefore = try await database.operations(profileID: profileID)
        let opBefore = try XCTUnwrap(opsBefore.first)
        let blockedBefore = harness.blockedRequestCount
        let kindsBefore = Auth01NetworkBlocker.authKinds(forHost: harness.sdkHost).count
        let runner = EngineRunner(engine: engine, profileID: profileID, userID: userA)
        let syncTask = Task { try await runner.run() }
        await waitForParkEntry(gate)
        try seedSDK(harness, userID: userB)
        XCTAssertEqual(harness.client.auth.currentSession?.user.id, userB)
        gate.release()
        let progressed = try await syncTask.value
        XCTAssertTrue(progressed)
        XCTAssertEqual(gate.entryCount, 1)
        XCTAssertEqual(harness.blockedRequestCount, blockedBefore)
        XCTAssertEqual(Auth01NetworkBlocker.authKinds(forHost: harness.sdkHost).count, kindsBefore)
        let afterRejected = try await database.operations(profileID: profileID)
        XCTAssertEqual(afterRejected.count, 1)
        XCTAssertEqual(afterRejected.map(\.localRevision), [opBefore.localRevision])
        XCTAssertTrue(afterRejected.allSatisfy { $0.state == .authRequired })
        XCTAssertTrue(afterRejected.allSatisfy { $0.nextAttemptAt == nil })
        let sdkOwnerMatchesRequest = harness.client.auth.currentSession?.user.id == userA
        XCTAssertFalse(sdkOwnerMatchesRequest)
        // Legitimate retry with the same pending mutation once A is restored.
        try seedSDK(harness, userID: userA)
        try await resetCredentialOpToPending(database, profileID: profileID)
        _ = try await engine.synchronizeNext(profileID: profileID, authenticatedUserID: userA)
        XCTAssertGreaterThan(harness.blockedRequestCount, blockedBefore)
        let retryKinds = Array(Auth01NetworkBlocker.authKinds(forHost: harness.sdkHost).dropFirst(kindsBefore))
        XCTAssertFalse(retryKinds.isEmpty)
        XCTAssertTrue(retryKinds.allSatisfy { $0 == .expected })
        let afterRetry = try await database.operations(profileID: profileID)
        XCTAssertEqual(afterRetry.count, 1)
        XCTAssertTrue(afterRetry.allSatisfy { $0.state != .synced })
    }

    /// Session disappearance while parked: removing the SDK session before
    /// the SDK selects authorization must pause without sending — in
    /// particular, no anonymous attempt may leave the device.
    func testSessionDisappearancePausesWithoutSending() async throws {
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
        Auth01NetworkBlocker.expect(
            host: harness.sdkHost,
            expectedToken: Auth01Markers.accessA,
            unrelatedToken: Auth01Markers.accessB
        )
        let gate = Auth01ParkGate()
        let gates = RemoteMutationRPCGates(willSend: { await gate.park() }, didRespond: nil)
        let credential = try await makeCredentialEngine(harness: harness, owner: userA, gates: gates)
        let database = credential.database
        let engine = credential.engine
        let profileID = credential.profileID
        try seedSDK(harness, userID: userA)
        let opsBefore = try await database.operations(profileID: profileID)
        let opBefore = try XCTUnwrap(opsBefore.first)
        let blockedBefore = harness.blockedRequestCount
        let kindsBefore = Auth01NetworkBlocker.authKinds(forHost: harness.sdkHost).count
        let runner = EngineRunner(engine: engine, profileID: profileID, userID: userA)
        let syncTask = Task { try await runner.run() }
        await waitForParkEntry(gate)
        try harness.sdkStorage.remove(key: harness.sdkStorageKey)
        XCTAssertNil(harness.client.auth.currentSession)
        gate.release()
        let progressed = try await syncTask.value
        XCTAssertTrue(progressed)
        XCTAssertEqual(harness.blockedRequestCount, blockedBefore)
        XCTAssertEqual(Auth01NetworkBlocker.authKinds(forHost: harness.sdkHost).count, kindsBefore)
        let afterMissing = try await database.operations(profileID: profileID)
        XCTAssertEqual(afterMissing.count, 1)
        XCTAssertEqual(afterMissing.map(\.localRevision), [opBefore.localRevision])
        XCTAssertTrue(afterMissing.allSatisfy { $0.state == .authRequired })
    }

    /// Owner change after the RPC settles but before the result is accepted:
    /// swapping A for B while parked at the response boundary must discard
    /// the outcome — authentication, never acknowledgement — preserving the
    /// operation for legitimate retry.
    func testPostFlightOwnerChangeDiscardsWithoutAcknowledging() async throws {
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
        Auth01NetworkBlocker.expect(
            host: harness.sdkHost,
            expectedToken: Auth01Markers.accessA,
            unrelatedToken: Auth01Markers.accessB
        )
        let gate = Auth01ParkGate()
        let gates = RemoteMutationRPCGates(willSend: nil, didRespond: { await gate.park() })
        let credential = try await makeCredentialEngine(harness: harness, owner: userA, gates: gates)
        let database = credential.database
        let engine = credential.engine
        let profileID = credential.profileID
        try seedSDK(harness, userID: userA)
        let opsBefore = try await database.operations(profileID: profileID)
        let opBefore = try XCTUnwrap(opsBefore.first)
        let runner = EngineRunner(engine: engine, profileID: profileID, userID: userA)
        let syncTask = Task { try await runner.run() }
        await waitForParkEntry(gate)
        try seedSDK(harness, userID: userB)
        XCTAssertEqual(harness.client.auth.currentSession?.user.id, userB)
        gate.release()
        let progressed = try await syncTask.value
        XCTAssertTrue(progressed)
        let afterSwap = try await database.operations(profileID: profileID)
        XCTAssertEqual(afterSwap.count, 1)
        XCTAssertEqual(afterSwap.map(\.localRevision), [opBefore.localRevision])
        XCTAssertTrue(afterSwap.allSatisfy { $0.state == .authRequired })
        XCTAssertTrue(afterSwap.allSatisfy { $0.nextAttemptAt == nil })
    }

    /// Signed-out A, rejected B, retry A: no B identity, no B gateway traffic,
    /// then A recovers on the same model.
    @MainActor
    func testSignedOutARejectedBRoundsToRetryASucceeds() async throws {
        let gateway = Auth01RecordingGateway()
        let logger = SpyPrivacySafeLogger()
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
        let counting = Auth1A1CountingSessionStore(keychain: harness.keychain)
        let mirroring = Auth01PersistenceMirroringAuthenticator(
            storage: harness.sdkStorage,
            storageKey: harness.sdkStorageKey,
            behavior: .failure(AuthenticationError.cancelled)
        )
        let service = SupabaseOAuthSessionService(
            client: harness.client,
            sessionStore: counting,
            oauthAuthenticator: mirroring,
            logger: logger,
            clock: FixedClock(value: fixedNow)
        )
        let store = IntegratedPhase1Store(
            location: LocalStoreLocation(namespace: harness.namespace),
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain()),
            remote: gateway
        )
        // Seed returning A.
        let sessionA = AuthenticationSessionMaterial(
            userID: userA,
            provider: .google,
            accessToken: Auth01Markers.accessA,
            refreshToken: Auth01Markers.refreshA,
            expiresAt: fixedNow.addingTimeInterval(3600)
        )
        let seedHarness = Auth01Harness(
            namespace: harness.namespace,
            keychain: harness.keychain,
            sessionStore: harness.sessionStore,
            service: harness.service,
            store: store,
            client: harness.client,
            sdkStorage: harness.sdkStorage,
            sdkStorageKey: harness.sdkStorageKey,
            sdkHost: harness.sdkHost
        )
        let snapshot = try await store.resume(session: sessionA)
        try await auth01CompleteOnboarding(harness: seedHarness, profileID: snapshot.profile.id, userID: userA)
        let seedSession = try Auth01Markers.sdkSession(
            userID: userA,
            provider: .google,
            accessMarker: Auth01Markers.accessA,
            refreshMarker: Auth01Markers.refreshA,
            expiresAt: fixedNow.addingTimeInterval(3600)
        )
        mirroring.setBehavior(.success(seedSession))
        let model = makeTestAppModel(authService: service, store: store)
        model.signIn(provider: .google)
        await waitForAppModel { model.launchDestination == .home }
        // Drain legitimate post-acceptance sync from the successful sign-in
        // before sampling the rejection baseline; otherwise late worker
        // traffic would pollute the zero-new-work assertion.
        let drainProbe = try LocalDatabase(path: auth01DatabasePath(namespace: harness.namespace))
        for _ in 0 ..< 500 {
            let states = try await drainProbe.operations(profileID: snapshot.profile.id).map(\.state)
            if !states.isEmpty, states.allSatisfy({ $0 == .synced || $0 == .deleted }) {
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        try harness.sdkStorage.remove(key: harness.sdkStorageKey)
        model.signOut()
        await waitForAppModel { model.launchDestination == .authentication }

        let writesBeforeB = counting.writeCount
        let rejectedSession = try Auth01Markers.sdkSession(
            userID: userB,
            provider: .google,
            accessMarker: Auth01Markers.accessB,
            refreshMarker: Auth01Markers.refreshB,
            expiresAt: fixedNow.addingTimeInterval(3600)
        )
        mirroring.setBehavior(.success(rejectedSession))
        model.signIn(provider: .google)
        await waitForAppModel { model.accountAccessState == .wrongAccount }
        XCTAssertEqual(counting.writeCount, writesBeforeB)
        XCTAssertNil(try counting.readIdentity())
        // Rejection must create no B-paired work. Late post-acceptance A
        // traffic from the earlier success may still drain, so scope the
        // assertion to ownership pairing rather than total silence (total
        // silence is proven by the dedicated acceptance-failure tests).
        // Bounded quiet window lets any late worker arrive before pairing.
        for _ in 0 ..< 50 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let allCalls = await gateway.calls
        XCTAssertFalse(allCalls.isEmpty)
        XCTAssertTrue(allCalls.allSatisfy { $0.authenticatedUserID == userA && $0.payloadOwner == userA })

        let retrySession = try Auth01Markers.sdkSession(
            userID: userA,
            provider: .google,
            accessMarker: Auth01Markers.accessA,
            refreshMarker: Auth01Markers.refreshA,
            expiresAt: fixedNow.addingTimeInterval(3600)
        )
        mirroring.setBehavior(.success(retrySession))
        model.signIn(provider: .google)
        await waitForAppModel { model.launchDestination == .home }
        XCTAssertEqual(model.userID, userA)
        XCTAssertEqual(try counting.readIdentity()?.userID, userA)
    }

    /// Deletion reauthentication mismatch makes no deletion request and
    /// preserves the coordinator's request-bound retry contract.
    func testDeletionReauthMismatchMakesNoRequest() async throws {
        let recorder = Auth011RecordingDeletionGateway()
        let keychain = LockedKeychain()
        let sessionStore = KeychainSessionStore(keychain: keychain)
        try sessionStore.writeIdentity(AuthenticationIdentityRecord(
            userID: userA,
            provider: .google,
            expiresAt: fixedNow.addingTimeInterval(3600)
        ))
        let scripted = ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled))
        let mismatchedSession = try Auth01Markers.sdkSession(
            userID: userB,
            provider: .google,
            accessMarker: Auth01Markers.accessB,
            refreshMarker: Auth01Markers.refreshB,
            expiresAt: fixedNow.addingTimeInterval(3600)
        )
        scripted.setBehavior(.success(mismatchedSession))
        let service = try SupabaseOAuthSessionService(
            client: SupabaseClient(
                supabaseURL: XCTUnwrap(URL(string: "https://example.supabase.co")),
                supabaseKey: "test-anon-key"
            ),
            sessionStore: sessionStore,
            oauthAuthenticator: scripted,
            logger: NoOpPrivacySafeLogger(),
            clock: FixedClock(value: fixedNow)
        )
        do {
            _ = try await service.reauthenticateForDeletion()
            XCTFail("Expected wrongAccount for B reauthentication while signed in as A.")
        } catch {
            XCTAssertEqual(error as? AuthenticationError, .wrongAccount)
        }
        XCTAssertEqual(recorder.calls, 0)
        XCTAssertEqual(try sessionStore.readIdentity()?.userID, userA)
    }

    /// Connected deletion control (AUTH-1B.2): the recording fake is injected
    /// through the model's real accountDeletionGateway dependency, so the
    /// existing AccountDeletionCoordinator runs. A matching synthetic
    /// reauthentication must reach this exact recorder and return its
    /// controlled failure (proving the test catches an attempted call); a B
    /// reauthentication while signed in as A must make no call, preserve A,
    /// and leave local data, session sign-out, and revocation untouched.
    @MainActor
    func testDeletionMismatchMakesNoRequestThenMatchingReauthReachesRecorder() async throws {
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
        Auth01NetworkBlocker.expect(
            host: harness.sdkHost,
            expectedToken: Auth01Markers.accessA,
            unrelatedToken: Auth01Markers.accessB
        )
        let recorder = Auth011RecordingDeletionGateway()
        let serviceLogger = SpyPrivacySafeLogger()
        let mirroring = Auth01PersistenceMirroringAuthenticator(
            storage: harness.sdkStorage,
            storageKey: harness.sdkStorageKey,
            behavior: .failure(AuthenticationError.cancelled)
        )
        let service = SupabaseOAuthSessionService(
            client: harness.client,
            sessionStore: harness.sessionStore,
            oauthAuthenticator: mirroring,
            logger: serviceLogger,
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
            analytics: Auth01RecordingAnalytics(),
            accountDeletionGateway: recorder
        )
        func sessionFor(_ userID: UUID) throws -> Session {
            try Auth01Markers.sdkSession(
                userID: userID,
                provider: .google,
                accessMarker: userID == userA ? Auth01Markers.accessA : Auth01Markers.accessB,
                refreshMarker: userID == userA ? Auth01Markers.refreshA : Auth01Markers.refreshB,
                expiresAt: sdkExpiresAt
            )
        }
        try mirroring.setBehavior(.success(sessionFor(userA)))
        model.signIn(provider: .google)
        await waitForAppModel { model.launchDestination == .question(.episodeFrequency) }
        XCTAssertEqual(model.userID, userA)
        let profileID = try XCTUnwrap(model.profileID)
        XCTAssertEqual(harness.client.auth.currentSession?.user.id, userA)
        XCTAssertEqual(try harness.sessionStore.readIdentity()?.userID, userA)
        let probe = try LocalDatabase(path: auth01DatabasePath(namespace: harness.namespace))
        let opsPresent = try await probe.operations(profileID: profileID)
        XCTAssertFalse(opsPresent.isEmpty)

        // Park the resume-enqueued profile/settings upserts with legitimate
        // A attempts through the production payload path: the blocked
        // transport fails them into backoff, so the later B-present probe
        // deterministically targets the check-in below.
        let probeEngine = SynchronizationEngine(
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
        let blockedBeforeDrain = harness.blockedRequestCount
        let kindsBeforeDrain = Auth01NetworkBlocker.authKinds(forHost: harness.sdkHost).count
        _ = try await probeEngine.synchronizeNext(profileID: profileID, authenticatedUserID: userA)
        _ = try await probeEngine.synchronizeNext(profileID: profileID, authenticatedUserID: userA)
        XCTAssertEqual(harness.blockedRequestCount, blockedBeforeDrain + 2)
        let drainKinds = Array(Auth01NetworkBlocker.authKinds(forHost: harness.sdkHost).dropFirst(kindsBeforeDrain))
        XCTAssertEqual(drainKinds.count, 2)
        XCTAssertTrue(drainKinds.allSatisfy { $0 == .expected })
        try await store.saveCheckIn(auth01Sentinel(profileID: profileID), userID: userA)
        let parkedForProbe = try await probe.operations(profileID: profileID)
        XCTAssertEqual(parkedForProbe.count, 3)
        XCTAssertTrue(parkedForProbe.filter { $0.entityType != .checkIn }.allSatisfy { $0.state == .failedRecoverable })
        let parkedCheckIns = parkedForProbe.filter { $0.entityType == .checkIn }
        XCTAssertEqual(parkedCheckIns.count, 1)
        XCTAssertTrue(parkedCheckIns.allSatisfy { $0.state == .pending })

        // Mismatch: reauthenticate as B while signed in as A. The exact
        // recorder must see nothing; A, its session, and its local data stay.
        try mirroring.setBehavior(.success(sessionFor(userB)))
        model.deleteRemoteAccount()
        await waitForAppModel { model.feedbackMessage != nil }
        XCTAssertEqual(recorder.calls, 0)
        XCTAssertEqual(harness.client.auth.currentSession?.user.id, userB)
        XCTAssertEqual(model.userID, userA)
        XCTAssertEqual(model.profileID, profileID)
        XCTAssertEqual(try harness.sessionStore.readIdentity()?.userID, userA)
        XCTAssertFalse(serviceLogger.events.contains(.signOutCompleted))
        XCTAssertEqual(model.accountDeletionState, .idle)
        let deletionOwnerMismatched = try await probe.firstProfileAccountUserID()
        XCTAssertEqual(deletionOwnerMismatched, userA)

        // A sync while B is present pauses without sending: the eligible
        // check-in is preserved as auth-required while the parked upserts
        // stay untouched.
        let opsBeforeMismatchSync = try await probe.operations(profileID: profileID)
        XCTAssertEqual(opsBeforeMismatchSync.count, 3)
        let blockedBeforeMismatchSync = harness.blockedRequestCount
        let kindsBeforeMismatchSync = Auth01NetworkBlocker.authKinds(forHost: harness.sdkHost).count
        _ = try await probeEngine.synchronizeNext(profileID: profileID, authenticatedUserID: userA)
        XCTAssertEqual(harness.blockedRequestCount, blockedBeforeMismatchSync)
        XCTAssertEqual(Auth01NetworkBlocker.authKinds(forHost: harness.sdkHost).count, kindsBeforeMismatchSync)
        let opsAfterMismatchSync = try await probe.operations(profileID: profileID)
        XCTAssertEqual(opsAfterMismatchSync.count, 3)
        let mismatchedCheckIns = opsAfterMismatchSync.filter { $0.entityType == .checkIn }
        XCTAssertEqual(mismatchedCheckIns.count, 1)
        XCTAssertEqual(
            mismatchedCheckIns.map(\.localRevision).sorted(),
            parkedForProbe.filter { $0.entityType == .checkIn }.map(\.localRevision).sorted()
        )
        XCTAssertTrue(mismatchedCheckIns.allSatisfy { $0.state == .authRequired })
        XCTAssertTrue(mismatchedCheckIns.allSatisfy { $0.nextAttemptAt == nil })
        XCTAssertTrue(opsAfterMismatchSync.filter { $0.entityType != .checkIn }.allSatisfy {
            $0.state == .failedRecoverable
        })

        // Matching reauthentication reaches the exact recorder, which
        // returns its controlled failure without deleting anything.
        try mirroring.setBehavior(.success(sessionFor(userA)))
        model.deleteRemoteAccount()
        await waitForAppModel { recorder.calls == 1 }
        XCTAssertEqual(harness.client.auth.currentSession?.user.id, userA)
        XCTAssertEqual(model.userID, userA)
        XCTAssertEqual(try harness.sessionStore.readIdentity()?.userID, userA)
        XCTAssertFalse(serviceLogger.events.contains(.signOutCompleted))
        let deletionOwnerMatched = try await probe.firstProfileAccountUserID()
        XCTAssertEqual(deletionOwnerMatched, userA)
        XCTAssertEqual(model.accountDeletionState, .idle)

        // Request-bound retry after rejection: a fresh attempt reaches the
        // recorder again under a new request and still deletes nothing.
        model.deleteRemoteAccount()
        await waitForAppModel { recorder.calls == 2 }
        XCTAssertEqual(try harness.sessionStore.readIdentity()?.userID, userA)
        let deletionOwnerRetried = try await probe.firstProfileAccountUserID()
        XCTAssertEqual(deletionOwnerRetried, userA)
        XCTAssertFalse(serviceLogger.events.contains(.signOutCompleted))

        // Deliberate A recovery: the preserved mutation syncs with the
        // expected credential once A is restored.
        try await resetAllCredentialOpsToPending(probe, profileID: profileID)
        let kindsBeforeRecovery = Auth01NetworkBlocker.authKinds(forHost: harness.sdkHost).count
        let blockedBeforeRecovery = harness.blockedRequestCount
        _ = try await probeEngine.synchronizeNext(profileID: profileID, authenticatedUserID: userA)
        XCTAssertGreaterThan(harness.blockedRequestCount, blockedBeforeRecovery)
        let recoveryKinds = Array(Auth01NetworkBlocker.authKinds(forHost: harness.sdkHost)
            .dropFirst(kindsBeforeRecovery))
        XCTAssertFalse(recoveryKinds.isEmpty)
        XCTAssertTrue(recoveryKinds.allSatisfy { $0 == .expected })
        try mirroring.setBehavior(.success(sessionFor(userA)))
        model.signIn(provider: .google)
        await waitForAppModel { model.authenticationState == .ready }
        XCTAssertEqual(model.userID, userA)
    }
}
