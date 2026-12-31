import Foundation
import GRDB
@testable import SleepParalysisCompanion
import Supabase
import XCTest

/// AUTH-0-1 Task 2: stored-identity versus live-SDK-session mixing.
///
/// The pinned SDK (`supabase-swift` 2.53.0) exposes everything this phase
/// needs without touching production or the SDK:
/// - `SupabaseClientOptions.AuthOptions` accepts a custom `AuthLocalStorage`,
///   an isolated `storageKey`, and `autoRefreshToken: false`;
/// - `AuthClient.currentSession` is a synchronous read of that storage;
/// - `SessionStorage` persists `JSONEncoder().encode(session)` under the
///   configured key (plus documented migrations from older key formats);
/// - outbound traffic is fully determined by the injected
///   `GlobalOptions.session`, replaced here with a recording blockade.
///
/// Each test therefore seeds a synthetic SDK session with the SDK's own
/// serialization, then exercises the real `SupabaseOAuthSessionService`
/// `restore()` implementation. Synthetic A/B markers are distinct opaque
/// labels; assertions compare booleans or UUIDs only and never print
/// token material.
///
/// Provenance note: seeding happens after service creation on purpose. The
/// service subscribes to `client.auth.authStateChanges` at init; seeding
/// into an untouched store first would let that background task race the
/// test's own restore. Seeding just before `restore()` keeps every
/// observation synchronous and deterministic.
final class Auth01SDKSessionMixingTests: XCTestCase {
    let fixedNow = Date(timeIntervalSince1970: 1_753_660_800)
    let userA = UUID(
        uuid: (0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0x4A, 0xAA, 0x8A, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA)
    )
    let userB = UUID(
        uuid: (0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0x4B, 0xBB, 0x8B, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB)
    )

    /// Expiry that is fresh for both the fixed service clock and the
    /// real SDK clock, so the SDK does not refresh it on its own when
    /// its auth-state stream starts.
    func sdkFreshExpiry() -> Date {
        Date().addingTimeInterval(3600)
    }

    func freshExpiry() -> Date {
        fixedNow.addingTimeInterval(3600)
    }

    func makeServiceHarness(
        refresher: ScriptedSupabaseAuthRefresher
    ) -> (Auth01Harness, ScriptedSupabaseOAuthAuthenticator) {
        let authenticator = ScriptedSupabaseOAuthAuthenticator(
            behavior: .failure(AuthenticationError.cancelled)
        )
        let harness = makeAuth01Harness(authenticator: authenticator, refresher: refresher, now: fixedNow)
        return (harness, authenticator)
    }

    func writeStoredA(_ harness: Auth01Harness, expiresAt: Date) throws {
        try harness.sessionStore.writeIdentity(AuthenticationIdentityRecord(
            userID: userA,
            provider: .apple,
            expiresAt: expiresAt
        ))
    }

    func seedSDK(
        _ harness: Auth01Harness,
        userID: UUID,
        expiresAt: Date
    ) throws {
        let isA = userID == userA
        try seedAuth01SDKSession(Auth01SDKSessionSeed(
            storage: harness.sdkStorage,
            storageKey: harness.sdkStorageKey,
            userID: userID,
            provider: .apple,
            accessMarker: isA ? Auth01Markers.accessA : Auth01Markers.accessB,
            refreshMarker: isA ? Auth01Markers.refreshA : Auth01Markers.refreshB,
            expiresAt: expiresAt
        ))
    }

    /// Task 2 preconditions: app store claims A, the SDK resolves the
    /// expected live session, and that session carries the expected
    /// account's distinct markers. Boolean/UUID comparisons only.
    func checkPreconditions(
        _ harness: Auth01Harness,
        expectedSDKUserID: UUID?,
        expectedAccessMarker: String?,
        expectedRefreshMarker: String?,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(try? harness.sessionStore.readIdentity()?.userID, userA, file: file, line: line)
        XCTAssertEqual(harness.client.auth.currentSession?.user.id, expectedSDKUserID, file: file, line: line)
        XCTAssertEqual(
            harness.client.auth.currentSession?.accessToken == expectedAccessMarker,
            true,
            file: file,
            line: line
        )
        XCTAssertEqual(
            harness.client.auth.currentSession?.refreshToken == expectedRefreshMarker,
            true,
            file: file,
            line: line
        )
        if expectedSDKUserID == userB {
            XCTAssertTrue(Auth01Markers.accessB != Auth01Markers.accessA, file: file, line: line)
            XCTAssertTrue(Auth01Markers.refreshB != Auth01Markers.refreshA, file: file, line: line)
        }
    }

    // MARK: - Passing controls (no mixing possible or no mixing observed)

    /// Fresh stored A with a matching fresh SDK A restores with A's own
    /// credential markers and performs no refresh and no network traffic.
    func testFreshStoredAWithMatchingSDKAUsesOwnMarkers() async throws {
        let refresher = ScriptedSupabaseAuthRefresher(behavior: .failure(URLError(.notConnectedToInternet)))
        let (harness, _) = makeServiceHarness(refresher: refresher)
        try writeStoredA(harness, expiresAt: freshExpiry())
        try seedSDK(harness, userID: userA, expiresAt: sdkFreshExpiry())
        checkPreconditions(
            harness,
            expectedSDKUserID: userA,
            expectedAccessMarker: Auth01Markers.accessA,
            expectedRefreshMarker: Auth01Markers.refreshA
        )
        let blockedBefore = harness.blockedRequestCount

        let result = try await harness.service.restore()

        guard case let .fresh(material) = result else {
            return XCTFail("Expected a fresh restore for matching A sessions.")
        }
        XCTAssertEqual(material.userID, userA)
        XCTAssertTrue(material.accessToken == Auth01Markers.accessA)
        XCTAssertTrue(material.refreshToken == Auth01Markers.refreshA)
        XCTAssertEqual(refresher.refreshCallCount, 0)
        XCTAssertEqual(harness.blockedRequestCount, blockedBefore)
    }

    /// Fresh stored A with no SDK session restores without tokens and
    /// without network traffic.
    func testFreshStoredAWithoutSDKSessionCarriesNoTokens() async throws {
        let refresher = ScriptedSupabaseAuthRefresher(behavior: .failure(URLError(.notConnectedToInternet)))
        let (harness, _) = makeServiceHarness(refresher: refresher)
        try writeStoredA(harness, expiresAt: freshExpiry())
        checkPreconditions(harness, expectedSDKUserID: nil, expectedAccessMarker: nil, expectedRefreshMarker: nil)
        let blockedBefore = harness.blockedRequestCount

        let result = try await harness.service.restore()

        guard case let .fresh(material) = result else {
            return XCTFail("Expected a fresh restore without an SDK session.")
        }
        XCTAssertEqual(material.userID, userA)
        XCTAssertTrue(material.accessToken.isEmpty)
        XCTAssertTrue(material.refreshToken.isEmpty)
        XCTAssertEqual(refresher.refreshCallCount, 0)
        XCTAssertEqual(harness.blockedRequestCount, blockedBefore)
    }

    /// Expired stored A with a matching SDK A and an offline refresher
    /// preserves A using the SDK session's own markers; the attempted
    /// refresh demonstrably used A's refresh marker.
    func testExpiredStoredAWithMatchingSDKAOfflineUsesOwnMarkers() async throws {
        let refresher = ScriptedSupabaseAuthRefresher(behavior: .failure(URLError(.notConnectedToInternet)))
        let (harness, _) = makeServiceHarness(refresher: refresher)
        try writeStoredA(harness, expiresAt: fixedNow.addingTimeInterval(-3600))
        try seedSDK(harness, userID: userA, expiresAt: fixedNow.addingTimeInterval(-60))
        checkPreconditions(
            harness,
            expectedSDKUserID: userA,
            expectedAccessMarker: Auth01Markers.accessA,
            expectedRefreshMarker: Auth01Markers.refreshA
        )
        let result = try await harness.service.restore()

        guard case let .preservedOffline(material, classification) = result else {
            return XCTFail("Expected expired A to be preserved offline.")
        }
        XCTAssertEqual(material.userID, userA)
        XCTAssertTrue(material.accessToken == Auth01Markers.accessA)
        XCTAssertTrue(material.refreshToken == Auth01Markers.refreshA)
        XCTAssertEqual(classification, .network)
        XCTAssertEqual(refresher.refreshCallCount, 1)
        XCTAssertTrue(refresher.lastRefreshTokenPassed == Auth01Markers.refreshA)
        // No per-fixture blocked-count assertion here: the seeded SDK
        // session is expired on the real clock, and the pinned SDK
        // refreshes such a session itself when its session stream is
        // read (proven separately in the real-SDK boundary tests). That
        // SDK-initiated request is not app-initiated restore traffic.
    }

    /// Expired stored A with no SDK session and an offline refresher
    /// preserves A with empty tokens.
    func testExpiredStoredAWithoutSDKOfflinePreservesA() async throws {
        let refresher = ScriptedSupabaseAuthRefresher(behavior: .failure(URLError(.notConnectedToInternet)))
        let (harness, _) = makeServiceHarness(refresher: refresher)
        try writeStoredA(harness, expiresAt: fixedNow.addingTimeInterval(-3600))
        checkPreconditions(harness, expectedSDKUserID: nil, expectedAccessMarker: nil, expectedRefreshMarker: nil)
        let blockedBefore = harness.blockedRequestCount

        let result = try await harness.service.restore()

        guard case let .preservedOffline(material, classification) = result else {
            return XCTFail("Expected expired A to be preserved offline.")
        }
        XCTAssertEqual(material.userID, userA)
        XCTAssertTrue(material.accessToken.isEmpty)
        XCTAssertTrue(material.refreshToken.isEmpty)
        XCTAssertEqual(classification, .network)
        XCTAssertEqual(try harness.sessionStore.readIdentity()?.userID, userA)
        XCTAssertEqual(harness.blockedRequestCount, blockedBefore)
    }

    /// A stored identity expiring inside the 60-second leeway takes the
    /// expired path; a live SDK B alongside it must not leak into the
    /// preserved material when the refresh fails offline.
    func testExpiryThresholdWithSDKBOfflinePreservesAWithoutMixing() async throws {
        let refresher = ScriptedSupabaseAuthRefresher(behavior: .failure(URLError(.notConnectedToInternet)))
        let (harness, _) = makeServiceHarness(refresher: refresher)
        try writeStoredA(harness, expiresAt: fixedNow.addingTimeInterval(30))
        try seedSDK(harness, userID: userB, expiresAt: sdkFreshExpiry())
        checkPreconditions(
            harness,
            expectedSDKUserID: userB,
            expectedAccessMarker: Auth01Markers.accessB,
            expectedRefreshMarker: Auth01Markers.refreshB
        )
        let blockedBefore = harness.blockedRequestCount

        // AUTH-1A: a conflicting SDK owner is rejected preflight, before
        // any refresh. Stored A is preserved for a later retry as A.
        do {
            _ = try await harness.service.restore()
            XCTFail("Expected wrongAccount for stored A with SDK B (threshold case).")
        } catch {
            XCTAssertEqual(error as? AuthenticationError, .wrongAccount)
        }
        XCTAssertEqual(refresher.refreshCallCount, 0)
        XCTAssertTrue(refresher.allRefreshTokensPassed.allSatisfy { $0 != Auth01Markers.refreshB })
        XCTAssertEqual(try harness.sessionStore.readIdentity()?.userID, userA)
        XCTAssertEqual(harness.blockedRequestCount, blockedBefore)
    }

    /// Expired stored A with a live SDK B and an offline refresher
    /// preserves A with empty tokens: no mixed material escapes.
    func testExpiredStoredAWithSDKBOfflinePreservesAWithoutMixing() async throws {
        let refresher = ScriptedSupabaseAuthRefresher(behavior: .failure(URLError(.notConnectedToInternet)))
        let (harness, _) = makeServiceHarness(refresher: refresher)
        try writeStoredA(harness, expiresAt: fixedNow.addingTimeInterval(-3600))
        try seedSDK(harness, userID: userB, expiresAt: sdkFreshExpiry())
        checkPreconditions(
            harness,
            expectedSDKUserID: userB,
            expectedAccessMarker: Auth01Markers.accessB,
            expectedRefreshMarker: Auth01Markers.refreshB
        )
        let blockedBefore = harness.blockedRequestCount

        // AUTH-1A: preflight rejection, zero refresh, stored A preserved.
        do {
            _ = try await harness.service.restore()
            XCTFail("Expected wrongAccount for stored A with SDK B (expired case).")
        } catch {
            XCTAssertEqual(error as? AuthenticationError, .wrongAccount)
        }
        XCTAssertEqual(refresher.refreshCallCount, 0)
        XCTAssertTrue(refresher.allRefreshTokensPassed.allSatisfy { $0 != Auth01Markers.refreshB })
        XCTAssertEqual(try harness.sessionStore.readIdentity()?.userID, userA)
        XCTAssertEqual(harness.blockedRequestCount, blockedBefore)
    }

    /// AUTH-1A replacement for the former
    /// `testExpiredStoredAWithSuccessfulBRefreshFailsClosed` (which seeded
    /// SDK B and therefore now stops at preflight): a genuine post-refresh
    /// mismatch. The SDK session matches A, the refresh legitimately uses
    /// only A's token, and the scripted refresher returns B. That result is
    /// rejected, and this genuine branch purges the stored identity.
    func testPostRefreshMismatchFromMatchingSDKFailsClosed() async throws {
        let sdkB = try Auth01Markers.sdkSession(
            userID: userB,
            provider: .apple,
            accessMarker: Auth01Markers.accessB,
            refreshMarker: Auth01Markers.refreshB,
            expiresAt: freshExpiry()
        )
        let refresher = ScriptedSupabaseAuthRefresher(behavior: .success(sdkB))
        let (harness, _) = makeServiceHarness(refresher: refresher)
        try writeStoredA(harness, expiresAt: fixedNow.addingTimeInterval(-3600))
        try seedSDK(harness, userID: userA, expiresAt: fixedNow.addingTimeInterval(-60))
        checkPreconditions(
            harness,
            expectedSDKUserID: userA,
            expectedAccessMarker: Auth01Markers.accessA,
            expectedRefreshMarker: Auth01Markers.refreshA
        )

        do {
            _ = try await harness.service.restore()
            XCTFail("Expected wrongAccount when the refresh returns a different account.")
        } catch {
            XCTAssertEqual(error as? AuthenticationError, .wrongAccount)
        }
        XCTAssertEqual(refresher.refreshCallCount, 1)
        XCTAssertTrue(refresher.allRefreshTokensPassed.allSatisfy { $0 == Auth01Markers.refreshA })
        XCTAssertNil(try harness.sessionStore.readIdentity())
    }

    // MARK: - Intentional red regression (fresh-A / live-SDK-B mixing)

    /// Distinct AUTH-0.2 desired regression: when the stored identity is
    /// A and the live SDK session is B, the refresher must never be handed
    /// B's refresh token — even though the existing fail-closed test
    /// (`testExpiredStoredAWithSuccessfulBRefreshFailsClosed`) proves the
    /// returned B session is rejected afterwards. Sending B's credential
    /// outbound is itself the violation; catching the mismatch after the
    /// refresh round-trip does not undo it. RED on current production
    /// code, which passes `sdkSession?.refreshToken` unchecked.
    func testMismatchedRefreshTokenIsNeverSentForStoredA() async throws {
        let sdkB = try Auth01Markers.sdkSession(
            userID: userB,
            provider: .apple,
            accessMarker: Auth01Markers.accessB,
            refreshMarker: Auth01Markers.refreshB,
            expiresAt: freshExpiry()
        )
        let refresher = ScriptedSupabaseAuthRefresher(behavior: .success(sdkB))
        let (harness, _) = makeServiceHarness(refresher: refresher)
        try writeStoredA(harness, expiresAt: fixedNow.addingTimeInterval(-3600))
        try seedSDK(harness, userID: userB, expiresAt: fixedNow.addingTimeInterval(-60))
        checkPreconditions(
            harness,
            expectedSDKUserID: userB,
            expectedAccessMarker: Auth01Markers.accessB,
            expectedRefreshMarker: Auth01Markers.refreshB
        )

        // AUTH-1A: explicit preflight rejection; B's token never sent.
        do {
            _ = try await harness.service.restore()
            XCTFail("Expected wrongAccount for stored A with SDK B.")
        } catch {
            XCTAssertEqual(error as? AuthenticationError, .wrongAccount)
        }
        XCTAssertEqual(refresher.refreshCallCount, 0)
        XCTAssertTrue(refresher.allRefreshTokensPassed.allSatisfy { $0 != Auth01Markers.refreshB })
        XCTAssertEqual(try harness.sessionStore.readIdentity()?.userID, userA)
    }

    /// Fresh stored A with a live fresh SDK B must never return A's
    /// identity combined with B's credentials. The current fallback in
    /// `restoreStoredIdentity` returns exactly that combination, so this
    /// test FAILS until AUTH-1 provides the injectable current-SDK-session
    /// seam behavior or equivalent correction.
    ///
    /// AUTH-0.2 strengthening: access-token and refresh-token isolation
    /// are asserted independently (the AUTH-0.1 combined boolean passed
    /// when only one B credential leaked), and an explicitly rejected
    /// conflicting identity (thrown error, no material returned) is an
    /// acceptable safe outcome — this test does not require `.fresh`.
    func testFreshStoredAWithLiveSDKBDoesNotCombineIdentities() async throws {
        let refresher = ScriptedSupabaseAuthRefresher(behavior: .failure(URLError(.notConnectedToInternet)))
        let (harness, _) = makeServiceHarness(refresher: refresher)
        try writeStoredA(harness, expiresAt: freshExpiry())
        try seedSDK(harness, userID: userB, expiresAt: sdkFreshExpiry())
        checkPreconditions(
            harness,
            expectedSDKUserID: userB,
            expectedAccessMarker: Auth01Markers.accessB,
            expectedRefreshMarker: Auth01Markers.refreshB
        )
        let blockedBefore = harness.blockedRequestCount

        // AUTH-1A: exact preflight rejection, no material escapes.
        do {
            _ = try await harness.service.restore()
            XCTFail("Expected wrongAccount for fresh stored A with SDK B.")
        } catch {
            XCTAssertEqual(error as? AuthenticationError, .wrongAccount)
        }
        XCTAssertEqual(refresher.refreshCallCount, 0)
        XCTAssertEqual(try harness.sessionStore.readIdentity()?.userID, userA)
        XCTAssertEqual(harness.client.auth.currentSession?.user.id, userB)
        XCTAssertEqual(harness.blockedRequestCount, blockedBefore)
    }

    // MARK: - AUTH-1A additional restore integrity

    /// Exactly at the 60-second boundary the stored identity is stale
    /// (`expiresAt > now + 60` is false), so a fresh matching SDK session
    /// rescues it without a refresh.
    func testBoundaryExactlySixtySecondsUsesFreshMatchingSDKWithoutRefresh() async throws {
        let refresher = ScriptedSupabaseAuthRefresher(behavior: .failure(URLError(.notConnectedToInternet)))
        let (harness, _) = makeServiceHarness(refresher: refresher)
        try writeStoredA(harness, expiresAt: fixedNow.addingTimeInterval(60))
        try seedSDK(harness, userID: userA, expiresAt: sdkFreshExpiry())

        let result = try await harness.service.restore()

        guard case .fresh = result else {
            return XCTFail("Expected fresh rescue at the 60-second boundary.")
        }
        XCTAssertEqual(refresher.refreshCallCount, 0)
    }

    /// One second past the boundary the stored identity is fresh and the
    /// matching SDK session is used directly.
    func testBoundarySixtyOneSecondsRestoresFreshMatchingSDK() async throws {
        let refresher = ScriptedSupabaseAuthRefresher(behavior: .failure(URLError(.notConnectedToInternet)))
        let (harness, _) = makeServiceHarness(refresher: refresher)
        try writeStoredA(harness, expiresAt: fixedNow.addingTimeInterval(61))
        try seedSDK(harness, userID: userA, expiresAt: sdkFreshExpiry())

        let result = try await harness.service.restore()

        guard case .fresh = result else {
            return XCTFail("Expected fresh restore past the 60-second boundary.")
        }
        XCTAssertEqual(refresher.refreshCallCount, 0)
    }

    /// One second inside the boundary with no SDK session preserves A
    /// offline after one refresh attempt that carries no foreign token.
    func testBoundaryFiftyNineSecondsWithoutSDKPreservesAOffline() async throws {
        let refresher = ScriptedSupabaseAuthRefresher(behavior: .failure(URLError(.notConnectedToInternet)))
        let (harness, _) = makeServiceHarness(refresher: refresher)
        try writeStoredA(harness, expiresAt: fixedNow.addingTimeInterval(59))

        let result = try await harness.service.restore()

        guard case let .preservedOffline(material, _) = result else {
            return XCTFail("Expected offline preservation inside the boundary.")
        }
        XCTAssertEqual(material.userID, userA)
        XCTAssertEqual(refresher.refreshCallCount, 1)
        XCTAssertTrue(refresher.allRefreshTokensPassed.allSatisfy { $0 != Auth01Markers.refreshB })
    }

    /// A locked Keychain surfaces as `keychainFailure`, never as a
    /// signed-out or wrong-account decision, and nothing is deleted.
    func testLockedKeychainRestoreThrowsKeychainFailure() async throws {
        let lockedStore = KeychainSessionStore(keychain: LockedKeychain(failure: .keychainFailure))
        let refresher = ScriptedSupabaseAuthRefresher(behavior: .failure(URLError(.notConnectedToInternet)))
        let authenticator = ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled))
        let (client, _) = makeAuth01IsolatedClient(storageKey: "auth1a-locked-\(UUID().uuidString)")
        let service = SupabaseOAuthSessionService(
            client: client,
            sessionStore: lockedStore,
            authRefresher: refresher,
            oauthAuthenticator: authenticator,
            logger: NoOpPrivacySafeLogger(),
            clock: FixedClock(value: fixedNow)
        )

        do {
            _ = try await service.restore()
            XCTFail("Expected keychainFailure from a locked store.")
        } catch {
            XCTAssertEqual(error as? AuthenticationError, .keychainFailure)
        }
        XCTAssertEqual(refresher.refreshCallCount, 0)
    }

    /// Legacy material for A with a live SDK B is never migrated and
    /// never refreshed: explicit rejection, legacy record preserved.
    func testLegacyMaterialWithConflictingSDKIsNotMigrated() async throws {
        let refresher = ScriptedSupabaseAuthRefresher(behavior: .failure(URLError(.notConnectedToInternet)))
        let (harness, _) = makeServiceHarness(refresher: refresher)
        let legacy = AuthenticationSessionMaterial(
            userID: userA,
            provider: .apple,
            accessToken: Auth01Markers.accessA,
            refreshToken: Auth01Markers.refreshA,
            expiresAt: freshExpiry()
        )
        try harness.keychain.write(
            JSONEncoder().encode(legacy),
            service: SessionKeychainIdentity.service,
            account: SessionKeychainIdentity.legacyAccount
        )
        try seedSDK(harness, userID: userB, expiresAt: sdkFreshExpiry())
        XCTAssertEqual(harness.client.auth.currentSession?.user.id, userB)
        let blockedBefore = harness.blockedRequestCount

        do {
            _ = try await harness.service.restore()
            XCTFail("Expected wrongAccount for legacy A with SDK B.")
        } catch {
            XCTAssertEqual(error as? AuthenticationError, .wrongAccount)
        }
        XCTAssertEqual(refresher.refreshCallCount, 0)
        XCTAssertEqual(try harness.sessionStore.readLegacyMaterial()?.userID, userA)
        XCTAssertNil(try harness.sessionStore.readIdentity())
        XCTAssertEqual(harness.blockedRequestCount, blockedBefore)
    }

    /// While a legitimate stale-A refresh is in flight, the stored
    /// identity is replaced by B. The late A result must not overwrite,
    /// purge, or sign out the replacement: explicit rejection and the
    /// replacement identity intact.
    func testStoredIdentityReplacedDuringRefreshIsNotOverwritten() async throws {
        let gated = Auth1AGatedRefresher()
        let authenticator = ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled))
        let harness = makeAuth01Harness(authenticator: authenticator, refresher: gated, now: fixedNow)
        try writeStoredA(harness, expiresAt: fixedNow.addingTimeInterval(-3600))
        let refreshedA = try Auth01Markers.sdkSession(
            userID: userA,
            provider: .apple,
            accessMarker: Auth01Markers.accessA,
            refreshMarker: Auth01Markers.refreshA,
            expiresAt: freshExpiry()
        )
        defer { gated.releaseAll(with: .failure(AuthenticationError.cancelled)) }

        let restoreTask = Task { try await harness.service.restore() }
        for _ in 0 ..< 200 where gated.enteredCount == 0 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(gated.enteredCount, 1)
        XCTAssertTrue(gated.allTokensPassed.allSatisfy { $0 != Auth01Markers.refreshB })

        try harness.sessionStore.writeIdentity(AuthenticationIdentityRecord(
            userID: userB,
            provider: .apple,
            expiresAt: freshExpiry()
        ))
        gated.releaseAll(with: .success(refreshedA))

        do {
            _ = try await restoreTask.value
            XCTFail("Expected wrongAccount when the stored identity changed during refresh.")
        } catch {
            XCTAssertEqual(error as? AuthenticationError, .wrongAccount)
        }
        XCTAssertEqual(try harness.sessionStore.readIdentity()?.userID, userB)
    }
}

extension Auth01SDKSessionMixingTests {
    // MARK: - AUTH-1A.1 replacement-owner regressions

    func makeCountingService(
        harness: Auth01Harness,
        gated: Auth1AGatedRefresher
    ) -> (SupabaseOAuthSessionService, Auth1A1CountingSessionStore) {
        let counting = Auth1A1CountingSessionStore(keychain: harness.keychain)
        let authenticator = ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled))
        let service = SupabaseOAuthSessionService(
            client: harness.client,
            sessionStore: counting,
            authRefresher: gated,
            oauthAuthenticator: authenticator,
            logger: NoOpPrivacySafeLogger(),
            clock: FixedClock(value: fixedNow)
        )
        return (service, counting)
    }

    func waitEntered(_ gated: Auth1AGatedRefresher) async {
        for _ in 0 ..< 200 where gated.enteredCount == 0 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(gated.enteredCount, 1, "Refresh must be suspended at the gate.")
    }

    func sdkSession(_ userID: UUID, expiresAt: Date) throws -> Session {
        let isA = userID == userA
        return try Auth01Markers.sdkSession(
            userID: userID,
            provider: .apple,
            accessMarker: isA ? Auth01Markers.accessA : Auth01Markers.accessB,
            refreshMarker: isA ? Auth01Markers.refreshA : Auth01Markers.refreshB,
            expiresAt: expiresAt
        )
    }

    func definitiveError() -> NSError {
        NSError(
            domain: "AuthError",
            code: 400,
            userInfo: [NSLocalizedDescriptionKey: "invalid_grant: Refresh Token Not Found"]
        )
    }

    func replaceSDK(_ harness: Auth01Harness, with userID: UUID) throws {
        try seedSDK(harness, userID: userID, expiresAt: sdkFreshExpiry())
        XCTAssertEqual(harness.client.auth.currentSession?.user.id, userID)
    }

    /// App identity A -> B while suspended, released with network
    /// failure: no preserved-offline A, replacement B intact.
    func testAppIdentityReplacedDuringRefreshNetworkFailureIsRejected() async throws {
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
        defer { gated.releaseAll(with: .failure(AuthenticationError.cancelled)) }

        let task = Task { try await service.restore() }
        await waitEntered(gated)
        try counting.writeIdentity(AuthenticationIdentityRecord(
            userID: userB,
            provider: .apple,
            expiresAt: freshExpiry()
        ))
        gated.releaseAll(with: .failure(URLError(.notConnectedToInternet)))

        do {
            _ = try await task.value
            XCTFail("Expected wrongAccount when app identity changed during refresh.")
        } catch {
            XCTAssertEqual(error as? AuthenticationError, .wrongAccount)
        }
        XCTAssertEqual(try counting.readIdentity()?.userID, userB)
        XCTAssertEqual(counting.totalDeleteCount, 0)
    }

    /// App identity removed while suspended, released with an
    /// unclassified failure: no preserved-offline A.
    func testAppIdentityRemovedDuringRefreshUnclassifiedFailureIsRejected() async throws {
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
        defer { gated.releaseAll(with: .failure(AuthenticationError.cancelled)) }

        let task = Task { try await service.restore() }
        await waitEntered(gated)
        try counting.delete()
        let deletesBefore = counting.totalDeleteCount
        gated.releaseAll(with: .failure(NSError(domain: "AuthError", code: 500, userInfo: nil)))

        do {
            _ = try await task.value
            XCTFail("Expected wrongAccount when app identity was removed during refresh.")
        } catch {
            XCTAssertEqual(error as? AuthenticationError, .wrongAccount)
        }
        XCTAssertNil(try counting.readIdentity())
        XCTAssertEqual(counting.totalDeleteCount, deletesBefore)
    }

    /// Definitive rejection with a freshly rotated SDK A must not rescue
    /// (or write A expiry) when the app identity has become B.
    func testRotatedSDKRescueDoesNotOverwriteReplacementAppIdentity() async throws {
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
        // Same-owner rotation: SDK storage now holds a fresh A session.
        try seedSDK(harness, userID: userA, expiresAt: sdkFreshExpiry())
        XCTAssertEqual(harness.client.auth.currentSession?.user.id, userA)
        try counting.writeIdentity(AuthenticationIdentityRecord(
            userID: userB,
            provider: .apple,
            expiresAt: freshExpiry()
        ))
        let writesBefore = counting.writeCount
        gated.releaseAll(with: .failure(definitiveError()))

        do {
            _ = try await task.value
            XCTFail("Expected wrongAccount; rotated rescue must not overwrite B.")
        } catch {
            XCTAssertEqual(error as? AuthenticationError, .wrongAccount)
        }
        XCTAssertEqual(try counting.readIdentity()?.userID, userB)
        XCTAssertEqual(counting.writeCount, writesBefore)
        XCTAssertEqual(counting.totalDeleteCount, 0)
    }
}

extension Auth01SDKSessionMixingTests {
    private enum SurvivingCredentials {
        case fresh, identityOnly, legacy, offline
    }

    @MainActor
    private func checkNewStore(_ credentials: SurvivingCredentials) async throws {
        let gateway = Auth01RecordingGateway()
        let analytics = Auth01RecordingAnalytics()
        let authenticator = ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled))
        let refresher = try ScriptedSupabaseAuthRefresher(
            behavior: credentials == .legacy
                ? .success(sdkSession(userA, expiresAt: sdkFreshExpiry()))
                : .failure(URLError(.notConnectedToInternet))
        )
        let harness = makeAuth01Harness(
            authenticator: authenticator, refresher: refresher, remote: gateway, now: fixedNow
        )
        switch credentials {
        case .fresh:
            try writeStoredA(harness, expiresAt: freshExpiry())
            try seedSDK(harness, userID: userA, expiresAt: sdkFreshExpiry())
        case .identityOnly:
            try writeStoredA(harness, expiresAt: freshExpiry())
        case .offline:
            try writeStoredA(harness, expiresAt: fixedNow.addingTimeInterval(-3600))
        case .legacy:
            let legacy = AuthenticationSessionMaterial(
                userID: userA,
                provider: .apple,
                accessToken: Auth01Markers.accessA,
                refreshToken: Auth01Markers.refreshA,
                expiresAt: freshExpiry()
            )
            try harness.keychain.write(
                JSONEncoder().encode(legacy),
                service: SessionKeychainIdentity.service,
                account: SessionKeychainIdentity.legacyAccount
            )
        }
        let originalIdentity = try harness.sessionStore.readIdentity()
        let originalLegacy = try harness.sessionStore.readLegacyMaterial()
        let model = makeTestAppModel(
            authService: harness.service, store: harness.store, analytics: analytics
        )
        model.activate()
        await waitForAppModel { model.launchDestination != .loading }
        XCTAssertEqual(model.launchDestination, .splash)
        XCTAssertNil(model.profileID)
        XCTAssertNil(model.userID)
        XCTAssertEqual(model.accountAccessState, .signedOut)
        XCTAssertTrue(analytics.identifiedUserIDs.compactMap(\.self).isEmpty)
        XCTAssertEqual(authenticator.callCount, 0)
        XCTAssertEqual(refresher.refreshCallCount, 0)
        XCTAssertTrue(try harness.sessionStore.readIdentity() == originalIdentity)
        XCTAssertTrue(try harness.sessionStore.readLegacyMaterial() == originalLegacy)
        XCTAssertEqual(harness.client.auth.currentSession?.user.id, credentials == .fresh ? userA : nil)
        let database = try LocalDatabase(path: auth01DatabasePath(namespace: harness.namespace))
        let profile = try await database.activeProfile()
        XCTAssertNil(profile?.id)
        let queued = try await database.pool.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM sync_operations")
        }
        XCTAssertEqual(queued, 0)
        await auth01AssertNoGatewayTraffic(gateway)
    }

    @MainActor
    func testNewStoreWithFreshSDKAndIdentityRequiresExplicitSignIn() async throws {
        try await checkNewStore(.fresh)
    }

    @MainActor
    func testNewStoreWithIdentityOnlyRequiresExplicitSignIn() async throws {
        try await checkNewStore(.identityOnly)
    }

    @MainActor
    func testNewStoreWithLegacyMaterialRequiresExplicitSignIn() async throws {
        try await checkNewStore(.legacy)
    }

    @MainActor
    func testNewStoreWithOfflineIdentityRequiresExplicitSignIn() async throws {
        try await checkNewStore(.offline)
    }
}
