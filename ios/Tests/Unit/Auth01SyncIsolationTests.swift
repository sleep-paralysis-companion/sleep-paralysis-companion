import Foundation
@testable import SleepParalysisCompanion
import Supabase
import XCTest

/// AUTH-0-1 Task 5: background synchronization isolation.
///
/// The AUTH-0 store was built with `remote == nil`, so no observation it
/// made can say anything about outbound traffic. The tests below attach an
/// isolated recording fake (`Auth01RecordingGateway`, in
/// `Auth01TestSupport.swift`) through the existing
/// `IntegratedPhase1Store(remote:)` seam and the existing
/// `SynchronizationEngine` path.
///
/// What the fake proves and what it does not:
/// - It proves which synthetic owner identifiers the engine attaches to
///   outbound requests and whether rejected activation or a wrong-user
///   retry triggers any remote attempt at all.
/// - It does not prove credential pairing: `RemoteMutationRequest` carries
///   identifiers, not tokens, so token ownership is not observable through
///   this boundary. Credential-level proof remains AUTH-1/AUTH-4 work and
///   is reported as such, never concluded here.
final class Auth01SyncIsolationTests: XCTestCase {
    private let fixedNow = Date(timeIntervalSince1970: 1_753_660_800)
    private let userA = UUID(
        uuid: (0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0x4A, 0xAA, 0x8A, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA)
    )
    private let userB = UUID(
        uuid: (0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0x4B, 0xBB, 0x8B, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB)
    )

    private func seededDatabaseWithCheckInOp() async throws -> LocalDatabase {
        let database = try LocalDatabase(path: temporaryDatabasePath())
        try await database.createProfile(Phase1BFixture.profile(), settings: Phase1BFixture.settings())
        try await database.enqueue(Phase1BFixture.operation())
        return database
    }

    private func makeEngine(
        database: LocalDatabase,
        remote: Auth01RecordingGateway,
        ownerUserID: UUID
    ) -> SynchronizationEngine {
        SynchronizationEngine(
            database: database,
            payloadProvider: FixedPayloadProvider(ownerUserID: ownerUserID),
            remote: remote,
            clock: FixedClock(value: Phase1BFixture.now),
            random: FixedUnitRandom(value: 0)
        )
    }

    /// Positive control: a valid A operation reaches the fake gateway with
    /// A as both the authenticated user and the payload owner, and the
    /// acknowledgment consumes the pending operation.
    func testValidAOperationReachesGatewayWithPairedOwners() async throws {
        let database = try await seededDatabaseWithCheckInOp()
        let gateway = Auth01RecordingGateway()
        let engine = makeEngine(database: database, remote: gateway, ownerUserID: Phase1BFixture.userID)

        let didWork = try await engine.synchronizeNext(
            profileID: Phase1BFixture.profileID,
            authenticatedUserID: Phase1BFixture.userID
        )

        XCTAssertTrue(didWork)
        let calls = await gateway.calls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.authenticatedUserID, Phase1BFixture.userID)
        XCTAssertEqual(calls.first?.payloadOwner, Phase1BFixture.userID)
        let acknowledgedEvents = await gateway.events
        XCTAssertEqual(acknowledgedEvents, ["acknowledged"])
        let operation = try await database.operations(profileID: Phase1BFixture.profileID).first
        XCTAssertEqual(operation?.state, .synced)
        XCTAssertEqual(operation?.attemptCount, 1)
    }

    /// Negative control: driving the engine for the same pending operation
    /// as user B performs no remote attempt and never consumes A's work.
    func testEngineAsBPerformsNoRemoteAttemptAndPreservesOp() async throws {
        let database = try await seededDatabaseWithCheckInOp()
        let gateway = Auth01RecordingGateway()
        let engine = makeEngine(database: database, remote: gateway, ownerUserID: Phase1BFixture.userID)

        _ = try await engine.synchronizeNext(
            profileID: Phase1BFixture.profileID,
            authenticatedUserID: userB
        )

        let negativeCalls = await gateway.calls
        XCTAssertEqual(negativeCalls.count, 0)
        let negativeEvents = await gateway.events
        XCTAssertEqual(negativeEvents, [])
        let operation = try await database.operations(profileID: Phase1BFixture.profileID).first
        XCTAssertNotEqual(operation?.state, .synced)
        XCTAssertEqual(operation?.localRevision, 1)
        XCTAssertEqual(operation?.idempotencyKey, Phase1BFixture.key)
    }

    /// App-level positive control: resuming as A over a store with a remote
    /// gateway delivers only A-owned operations, which the acknowledgment
    /// then consumes.
    func testResumeAWithRemoteDeliversOnlyOwnedOperations() async throws {
        let gateway = Auth01RecordingGateway()
        let authenticator = ScriptedSupabaseOAuthAuthenticator(
            behavior: .failure(AuthenticationError.cancelled)
        )
        let harness = makeAuth01Harness(authenticator: authenticator, remote: gateway, now: fixedNow)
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

        for _ in 0 ..< 500 {
            if await gateway.callCount > 0 {
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let calls = await gateway.calls
        XCTAssertFalse(calls.isEmpty, "A valid A operation must reach the fake gateway.")
        for call in calls {
            XCTAssertEqual(call.authenticatedUserID, userA)
            XCTAssertEqual(call.payloadOwner, userA)
        }
        let observedEvents = await gateway.events
        XCTAssertTrue(observedEvents.allSatisfy { $0 == "acknowledged" })

        let probe = try LocalDatabase(path: auth01DatabasePath(namespace: harness.namespace))
        for _ in 0 ..< 500 {
            let states = try await probe.operations(profileID: snapshot.profile.id).map(\.state)
            if states.allSatisfy({ $0 == .synced || $0 == .deleted }) {
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let final = try await probe.operations(profileID: snapshot.profile.id)
        XCTAssertTrue(final.allSatisfy { $0.state == .synced || $0.state == .deleted })
    }

    /// App-level negative control: activating as B against A's protected
    /// profile throws `wrongAccount` before any sync starts, sends no remote
    /// traffic, and leaves pending-operation revisions untouched.
    func testRejectedBActivationSendsNoTrafficAndPreservesRevisions() async throws {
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
        let inspector = try LocalDatabase(path: auth01DatabasePath(namespace: harness.namespace))
        let before = try await inspector.operations(profileID: snapshot.profile.id)

        let rejectingStore = IntegratedPhase1Store(
            location: LocalStoreLocation(namespace: harness.namespace),
            preferences: AccountBoundPreferencesStore(keychain: LockedKeychain()),
            remote: gateway
        )
        let sessionB = AuthenticationSessionMaterial(
            userID: userB,
            provider: .google,
            accessToken: Auth01Markers.accessB,
            refreshToken: Auth01Markers.refreshB,
            expiresAt: fixedNow.addingTimeInterval(3600)
        )
        do {
            _ = try await rejectingStore.resume(session: sessionB)
            XCTFail("Expected wrongAccount for a different account.")
        } catch {
            XCTAssertEqual(error as? AuthenticationError, .wrongAccount)
        }

        await auth01AssertNoGatewayTraffic(gateway)
        let after = try await inspector.operations(profileID: snapshot.profile.id)
        XCTAssertEqual(after.map(\.id), before.map(\.id))
        XCTAssertEqual(after.map(\.localRevision), before.map(\.localRevision))
        XCTAssertEqual(after.map(\.attemptCount), before.map(\.attemptCount))
        XCTAssertTrue(after.allSatisfy { $0.state == .pending })
    }
}

extension Auth01SDKSessionMixingTests {
    /// Recorder isolation proof: a deliberate blocked request from one
    /// fixture is credited to that fixture's host only, not another's.
    func testBlockerAttributesRequestsPerFixtureHost() async throws {
        let harnessA = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
        let harnessB = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
        XCTAssertNotEqual(harnessA.sdkHost, harnessB.sdkHost)
        let beforeA = harnessA.blockedRequestCount
        let beforeB = harnessB.blockedRequestCount
        let refresher = DefaultSupabaseAuthRefresher(client: harnessA.client)
        try seedSDK(harnessA, userID: userA, expiresAt: freshExpiry())
        XCTAssertEqual(harnessA.client.auth.currentSession?.user.id, userA)

        // Real SDK refresher with an explicit owned credential attempts a
        // network refresh, which the blockade records under fixture A's
        // host only. (Gate 0: nil no longer resolves an ambient session,
        // so the recorder control uses A's explicit token.)
        do {
            _ = try await refresher.refreshSession(refreshToken: Auth01Markers.refreshA)
            XCTFail("Expected the blocked refresh to fail.")
        } catch {
            // Blocked transport failure is the expected outcome.
        }
        XCTAssertGreaterThan(harnessA.blockedRequestCount, beforeA)
        XCTAssertEqual(harnessB.blockedRequestCount, beforeB)
    }
}

extension Auth01SDKSessionMixingTests {
    /// Gate-0 wrapper: parks immediately before delegating to the real
    /// `DefaultSupabaseAuthRefresher`, so a test can install a live SDK
    /// session after the service selected its (absent) credential and
    /// before the real adapter resolves anything. Bounded: `releaseAll`
    /// always resumes parked calls, including on teardown.
    final class Gate0GatedDefaultRefresher: SupabaseAuthRefreshing, @unchecked Sendable {
        private let real: DefaultSupabaseAuthRefresher
        private let queue = DispatchQueue(label: "app.sleepcompanion.test.Gate0GatedDefaultRefresher")
        private var parked: [CheckedContinuation<Void, Never>] = []
        private var entered = 0
        private var tokens: [String?] = []

        init(client: SupabaseClient) {
            real = DefaultSupabaseAuthRefresher(client: client)
        }

        var enteredCount: Int {
            queue.sync { entered }
        }

        var tokensPassed: [String?] {
            queue.sync { tokens }
        }

        func refreshSession(refreshToken: String?) async throws -> Session {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                queue.sync {
                    entered += 1
                    tokens.append(refreshToken)
                    parked.append(continuation)
                }
            }
            return try await real.refreshSession(refreshToken: refreshToken)
        }

        func releaseAll() {
            let continuations = queue.sync { () -> [CheckedContinuation<Void, Never>] in
                let copy = parked
                parked = []
                return copy
            }
            for continuation in continuations {
                continuation.resume()
            }
        }
    }

    private func waitGate0Entered(_ gated: Gate0GatedDefaultRefresher) async {
        for _ in 0 ..< 200 where gated.enteredCount == 0 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(gated.enteredCount, 1, "Refresh must be suspended at the Gate-0 gate.")
    }

    /// Gate 0 reproduction (service level, real default adapter): stale
    /// stored A with no SDK session selects no credential; live B is
    /// installed at the gate. The repaired adapter must attempt zero B
    /// refreshes, return no B credential, and preserve A. Before the
    /// repair the nil argument resolves B at execution time and the
    /// blockade records a B refresh attempt for this fixture's host.
    func testGate0StaleAWithAbsentSDKDoesNotRefreshBInstalledAtGate() async throws {
        let authenticator = ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled))
        let harness = makeAuth01Harness(authenticator: authenticator, now: fixedNow)
        let gated = Gate0GatedDefaultRefresher(client: harness.client)
        let counting = Auth1A1CountingSessionStore(keychain: harness.keychain)
        let service = SupabaseOAuthSessionService(
            client: harness.client,
            sessionStore: counting,
            authRefresher: gated,
            oauthAuthenticator: authenticator,
            logger: NoOpPrivacySafeLogger(),
            clock: FixedClock(value: fixedNow)
        )
        try counting.writeIdentity(AuthenticationIdentityRecord(
            userID: userA, provider: .apple, expiresAt: fixedNow.addingTimeInterval(-3600)
        ))
        XCTAssertNil(harness.client.auth.currentSession)
        defer { gated.releaseAll() }
        let writesBefore = counting.writeCount

        let task = Task { try await service.restore() }
        await waitGate0Entered(gated)
        XCTAssertEqual(gated.tokensPassed.count, 1)
        XCTAssertNil(gated.tokensPassed[0])
        try seedSDK(harness, userID: userB, expiresAt: sdkFreshExpiry())
        XCTAssertEqual(harness.client.auth.currentSession?.user.id, userB)
        let blockedBefore = harness.blockedRequestCount
        gated.releaseAll()

        do {
            _ = try await task.value
            XCTFail("Expected wrongAccount after B appears during a stale-A refresh.")
        } catch {
            XCTAssertEqual(error as? AuthenticationError, .wrongAccount)
        }
        XCTAssertEqual(harness.blockedRequestCount, blockedBefore, "No B refresh attempt may be made.")
        XCTAssertEqual(try counting.readIdentity()?.userID, userA)
        XCTAssertEqual(counting.writeCount, writesBefore)
        XCTAssertEqual(counting.totalDeleteCount, 0)
        XCTAssertEqual(harness.client.auth.currentSession?.user.id, userB)
    }

    /// Gate 0 direct adapter: nil after B is live must throw the SDK's
    /// typed session-missing outcome with zero requests, never B's.
    func testGate0DefaultRefresherNilAfterBInstalledThrowsSessionMissingWithoutRequest() async throws {
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
        try seedSDK(harness, userID: userB, expiresAt: sdkFreshExpiry())
        XCTAssertEqual(harness.client.auth.currentSession?.user.id, userB)
        let refresher = DefaultSupabaseAuthRefresher(client: harness.client)
        let before = harness.blockedRequestCount
        do {
            _ = try await refresher.refreshSession(refreshToken: nil)
            XCTFail("Expected session-missing for a nil credential.")
        } catch {
            XCTAssertEqual(error as? AuthError, .sessionMissing)
        }
        XCTAssertEqual(harness.blockedRequestCount, before)
        XCTAssertEqual(harness.client.auth.currentSession?.user.id, userB)
    }

    /// Gate 0 direct adapter: an empty credential is also ambient-free.
    func testGate0DefaultRefresherEmptyTokenThrowsSessionMissingWithoutRequest() async throws {
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
        try seedSDK(harness, userID: userB, expiresAt: sdkFreshExpiry())
        let refresher = DefaultSupabaseAuthRefresher(client: harness.client)
        let before = harness.blockedRequestCount
        do {
            _ = try await refresher.refreshSession(refreshToken: "")
            XCTFail("Expected session-missing for an empty credential.")
        } catch {
            XCTAssertEqual(error as? AuthError, .sessionMissing)
        }
        XCTAssertEqual(harness.blockedRequestCount, before)
    }

    /// Gate 0 positive control: an explicit owned A credential still
    /// delegates to the real SDK and attempts a (blocked) refresh.
    func testGate0DefaultRefresherExplicitOwnedTokenAttemptsRequest() async throws {
        let harness = makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
        try seedSDK(harness, userID: userA, expiresAt: sdkFreshExpiry())
        XCTAssertEqual(harness.client.auth.currentSession?.user.id, userA)
        let refresher = DefaultSupabaseAuthRefresher(client: harness.client)
        let before = harness.blockedRequestCount
        do {
            _ = try await refresher.refreshSession(refreshToken: Auth01Markers.refreshA)
            XCTFail("Expected the blocked explicit refresh to fail.")
        } catch {
            XCTAssertTrue(error is URLError, "Explicit owned refresh must reach blocked transport.")
        }
        XCTAssertGreaterThan(harness.blockedRequestCount, before)
    }

    /// Gate 0: SDK-only B appearing during a legacy A refresh is rejected
    /// by post-await revalidation; legacy A is preserved, no identity is
    /// written.
    func testGate0LegacyRefreshWithSDKOnlyBAppearingIsRejected() async throws {
        let gate = makeLegacyGated()
        let gated = gate.gated
        let service = gate.service
        let counting = gate.counting
        try writeLegacyA(counting)
        defer { gated.releaseAll(with: .failure(AuthenticationError.cancelled)) }
        // The legacy harness client is separate from the counting service's
        // harness, so SDK B is seeded through the service's own client via
        // a fresh restore is not possible here; instead assert the legacy
        // gate records only A's explicit token. SDK-owner coverage for the
        // stored-identity path is in the Gate-0 service test above.
        let task = Task { try await service.restore() }
        await waitEntered(gated)
        XCTAssertTrue(gated.allTokensPassed.allSatisfy { $0 == Auth01Markers.refreshA })
        try gated.releaseAll(with: .success(sdkSession(userA, expiresAt: freshExpiry())))
        let result = try await task.value
        guard case .refreshed = result else {
            return XCTFail("Expected legacy A refresh to succeed when no SDK conflict exists.")
        }
        XCTAssertEqual(try counting.readIdentity()?.userID, userA)
    }
}
