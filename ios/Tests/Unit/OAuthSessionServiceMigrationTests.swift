import Foundation
@testable import SleepParalysisCompanion
import Supabase
import XCTest

final class OAuthSessionServiceMigrationTests: XCTestCase {
    private let fixedNow = Date(timeIntervalSince1970: 1_753_660_800)
    private let testUserID = UUID(
        uuid: (0x22, 0x22, 0x22, 0x22, 0x22, 0x22, 0x42, 0x22, 0x82, 0x22, 0x22, 0x22, 0x22, 0x22, 0x22, 0x22)
    )

    private func makeClient(
        storage: (any AuthLocalStorage)? = nil,
        storageKey: String? = nil
    ) -> SupabaseClient {
        let authOptions = if let storage {
            SupabaseClientOptions.AuthOptions(
                storage: storage,
                storageKey: storageKey
            )
        } else {
            SupabaseClientOptions.AuthOptions()
        }
        return SupabaseClient(
            supabaseURL: URL(string: "https://example.supabase.co")!,
            supabaseKey: "test-anon-key",
            options: SupabaseClientOptions(auth: authOptions)
        )
    }

    private func makeSyntheticSession(
        userID: UUID,
        accessToken: String = "synthetic-refreshed-access",
        refreshToken: String = "synthetic-refreshed-refresh",
        expiresAt: TimeInterval
    ) throws -> Session {
        let json = """
        {
            "access_token": "\(accessToken)",
            "token_type": "bearer",
            "expires_in": 3600,
            "expires_at": \(Int(expiresAt)),
            "refresh_token": "\(refreshToken)",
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

    func testLegacySessionMaterialMigrationSuccess() async throws {
        let keychain = LockedKeychain()
        let store = KeychainSessionStore(keychain: keychain)
        let legacySession = AuthenticationSessionMaterial(
            userID: testUserID,
            provider: .apple,
            accessToken: "legacy-access",
            refreshToken: "legacy-refresh-token",
            expiresAt: fixedNow.addingTimeInterval(300)
        )

        // Populate legacy account
        let legacyData = try JSONEncoder().encode(legacySession)
        try keychain.write(
            legacyData,
            service: SessionKeychainIdentity.service,
            account: SessionKeychainIdentity.legacyAccount
        )

        XCTAssertNotNil(try store.readLegacyMaterial())
        XCTAssertNil(try store.readIdentity())

        let updatedExpiry = fixedNow.addingTimeInterval(7200)
        let refreshedSDKSession = try makeSyntheticSession(
            userID: testUserID,
            accessToken: "migrated-access",
            refreshToken: "migrated-refresh",
            expiresAt: updatedExpiry.timeIntervalSince1970
        )
        let refresher = ScriptedSupabaseAuthRefresher(behavior: .success(refreshedSDKSession))
        let service = SupabaseOAuthSessionService(
            client: makeClient(),
            sessionStore: store,
            authRefresher: refresher,
            clock: FixedClock(value: fixedNow)
        )

        let result = try await service.restore()
        let callCount = refresher.refreshCallCount
        let passedToken = refresher.lastRefreshTokenPassed

        XCTAssertEqual(callCount, 1)
        XCTAssertEqual(passedToken, "legacy-refresh-token")

        guard case let .refreshed(material)? = result else {
            XCTFail("Expected .refreshed result from migration, got \(String(describing: result))")
            return
        }
        XCTAssertEqual(material.userID, testUserID)
        XCTAssertEqual(material.provider, .apple)
        XCTAssertEqual(material.accessToken, "migrated-access")
        XCTAssertEqual(material.refreshToken, "migrated-refresh")

        // Assert legacy entry deleted and identity record written
        XCTAssertNil(try store.readLegacyMaterial())
        let savedIdentity = try store.readIdentity()
        XCTAssertEqual(savedIdentity?.userID, testUserID)
        XCTAssertEqual(savedIdentity?.provider, .apple)
    }

    func testLegacySessionMaterialMigrationOfflinePreservesLegacyMaterial() async throws {
        let keychain = LockedKeychain()
        let store = KeychainSessionStore(keychain: keychain)
        let legacySession = AuthenticationSessionMaterial(
            userID: testUserID,
            provider: .apple,
            accessToken: "legacy-access",
            refreshToken: "legacy-refresh-token",
            expiresAt: fixedNow.addingTimeInterval(300)
        )

        let legacyData = try JSONEncoder().encode(legacySession)
        try keychain.write(
            legacyData,
            service: SessionKeychainIdentity.service,
            account: SessionKeychainIdentity.legacyAccount
        )

        let refresher = ScriptedSupabaseAuthRefresher(
            behavior: .failure(URLError(.notConnectedToInternet))
        )
        let service = SupabaseOAuthSessionService(
            client: makeClient(),
            sessionStore: store,
            authRefresher: refresher,
            clock: FixedClock(value: fixedNow)
        )

        let result = try await service.restore()
        XCTAssertEqual(result, .preservedOffline(legacySession, classification: .network))

        // Assert legacy material is preserved for next launch
        XCTAssertEqual(try store.readLegacyMaterial(), legacySession)
        XCTAssertNil(try store.readIdentity())
    }

    func testLegacySessionMaterialMigrationPurgedOnDefinitiveRejection() async throws {
        let keychain = LockedKeychain()
        let store = KeychainSessionStore(keychain: keychain)
        let legacySession = AuthenticationSessionMaterial(
            userID: testUserID,
            provider: .apple,
            accessToken: "legacy-access",
            refreshToken: "legacy-refresh-token",
            expiresAt: fixedNow.addingTimeInterval(300)
        )

        let legacyData = try JSONEncoder().encode(legacySession)
        try keychain.write(
            legacyData,
            service: SessionKeychainIdentity.service,
            account: SessionKeychainIdentity.legacyAccount
        )

        let invalidGrantError = NSError(
            domain: "AuthError",
            code: 400,
            userInfo: [NSLocalizedDescriptionKey: "invalid_grant: refresh token expired"]
        )
        let refresher = ScriptedSupabaseAuthRefresher(behavior: .failure(invalidGrantError))
        let logger = SpyPrivacySafeLogger()
        let service = SupabaseOAuthSessionService(
            client: makeClient(),
            sessionStore: store,
            authRefresher: refresher,
            logger: logger,
            clock: FixedClock(value: fixedNow)
        )

        do {
            _ = try await service.restore()
            XCTFail("Expected AuthenticationError.expired to be thrown")
        } catch let error as AuthenticationError {
            XCTAssertEqual(error, .expired)
        } catch {
            XCTFail("Unexpected error thrown: \(error)")
        }

        XCTAssertNil(try store.readLegacyMaterial())
        XCTAssertNil(try store.readIdentity())
        XCTAssertTrue(logger.events.contains(.restorePurgedOnRejection))
    }

    func testStaleIdentityUsesFreshSDKSessionWithoutNetworkRefreshAndUpdatesIdentity() async throws {
        let store = KeychainSessionStore(keychain: LockedKeychain())
        try store.writeIdentity(AuthenticationIdentityRecord(
            userID: testUserID,
            provider: .apple,
            expiresAt: fixedNow.addingTimeInterval(-100)
        ))

        let sdkExpiry = fixedNow.addingTimeInterval(3600)
        let freshSDKSession = try makeSyntheticSession(
            userID: testUserID,
            accessToken: "sdk-fresh-access",
            refreshToken: "sdk-fresh-refresh",
            expiresAt: sdkExpiry.timeIntervalSince1970
        )
        let storageKey = "test.sdk.session.\(UUID().uuidString)"
        let authStorage = SupabaseKeychainLocalStorage(
            keychain: LockedKeychain(),
            service: "test.sdk.storage.\(UUID().uuidString)"
        )
        try authStorage.store(key: storageKey, value: JSONEncoder().encode(freshSDKSession))

        let refresher = ScriptedSupabaseAuthRefresher(behavior: .failure(URLError(.notConnectedToInternet)))
        let service = SupabaseOAuthSessionService(
            client: makeClient(storage: authStorage, storageKey: storageKey),
            sessionStore: store,
            authRefresher: refresher,
            clock: FixedClock(value: fixedNow)
        )

        let result = try await service.restore()
        XCTAssertEqual(refresher.refreshCallCount, 0)
        guard case let .fresh(material)? = result else {
            return XCTFail("Expected .fresh result, got \(String(describing: result))")
        }
        XCTAssertEqual(material.userID, testUserID)
        XCTAssertEqual(material.accessToken, "sdk-fresh-access")
        XCTAssertEqual(material.refreshToken, "sdk-fresh-refresh")
        XCTAssertEqual(
            try store.readIdentity()?.expiresAt.timeIntervalSince1970,
            Double(Int(sdkExpiry.timeIntervalSince1970))
        )
    }

    func testConcurrentSDKRefreshRescuesDefinitiveRejectionWithoutPurgingKeychain() async throws {
        let store = KeychainSessionStore(keychain: LockedKeychain())
        try store.writeIdentity(AuthenticationIdentityRecord(
            userID: testUserID,
            provider: .google,
            expiresAt: fixedNow.addingTimeInterval(-100)
        ))

        let staleSDKSession = try makeSyntheticSession(
            userID: testUserID,
            accessToken: "old-access",
            refreshToken: "old-refresh",
            expiresAt: fixedNow.addingTimeInterval(-100).timeIntervalSince1970
        )
        let concurrentExpiry = fixedNow.addingTimeInterval(3600)
        let concurrentFreshSDKSession = try makeSyntheticSession(
            userID: testUserID,
            accessToken: "concurrent-access",
            refreshToken: "concurrent-refresh",
            expiresAt: concurrentExpiry.timeIntervalSince1970
        )
        let storageKey = "test.sdk.session.\(UUID().uuidString)"
        let authStorage = SupabaseKeychainLocalStorage(
            keychain: LockedKeychain(),
            service: "test.sdk.storage.\(UUID().uuidString)"
        )
        try authStorage.store(key: storageKey, value: JSONEncoder().encode(staleSDKSession))

        let refresher = ConcurrentStorageUpdatingRefresher {
            try authStorage.store(key: storageKey, value: JSONEncoder().encode(concurrentFreshSDKSession))
            throw NSError(
                domain: "AuthError",
                code: 400,
                userInfo: [NSLocalizedDescriptionKey: "invalid_grant: Refresh Token Not Found"]
            )
        }
        let service = SupabaseOAuthSessionService(
            client: makeClient(storage: authStorage, storageKey: storageKey),
            sessionStore: store,
            authRefresher: refresher,
            clock: FixedClock(value: fixedNow)
        )

        let result = try await service.restore()
        guard case let .refreshed(material)? = result else {
            return XCTFail("Expected .refreshed result, got \(String(describing: result))")
        }
        XCTAssertEqual(material.userID, testUserID)
        XCTAssertEqual(material.provider, .google)
        XCTAssertEqual(material.accessToken, "concurrent-access")
        XCTAssertEqual(material.refreshToken, "concurrent-refresh")
        XCTAssertEqual(
            try store.readIdentity()?.expiresAt.timeIntervalSince1970,
            Double(Int(concurrentExpiry.timeIntervalSince1970))
        )
    }
}

private final class ConcurrentStorageUpdatingRefresher: SupabaseAuthRefreshing, @unchecked Sendable {
    private let action: @Sendable () throws -> Session

    init(action: @escaping @Sendable () throws -> Session) {
        self.action = action
    }

    func refreshSession(refreshToken _: String?) async throws -> Session {
        try action()
    }
}
