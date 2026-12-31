import Foundation
@testable import SleepParalysisCompanion
import Supabase
import XCTest

/// AUTH-2 sign-in query-parameter and entry-hint tests extracted into a
/// cohesive extension on `OAuthSessionServiceSignInTests` so both files stay
/// within the repository file-length limit with unchanged test selectors.
extension OAuthSessionServiceSignInTests {
    func testGoogleQueryParamsSelectAccountAndDeletionReauthControl() async throws {
        let (client, _) = makeAuth01IsolatedClient(storageKey: "test-google-prompt-\(UUID().uuidString)")
        let selectedURL = try client.auth.getOAuthSignInURL(
            provider: .google,
            queryParams: DefaultSupabaseOAuthAuthenticator.googleQueryParams(selectAccount: true)
        )
        let selectedPrompt = URLComponents(url: selectedURL, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first { $0.name == "prompt" }?
            .value
        XCTAssertEqual(selectedPrompt, "select_account")

        let defaultURL = try client.auth.getOAuthSignInURL(
            provider: .google,
            queryParams: DefaultSupabaseOAuthAuthenticator.googleQueryParams(selectAccount: false)
        )
        let defaultPrompt = URLComponents(url: defaultURL, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first { $0.name == "prompt" }
        XCTAssertNil(defaultPrompt)

        let keychain = LockedKeychain()
        let sessionStore = KeychainSessionStore(keychain: keychain)
        let authenticator = ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled))
        let service = makeService(store: sessionStore, authenticator: authenticator)

        _ = try? await service.signIn(provider: .google, attemptID: UUID())
        XCTAssertEqual(authenticator.lastProviderPassed, .google)
        XCTAssertEqual(authenticator.lastSelectAccountPassed, true)

        _ = try? await service.signIn(provider: .apple, attemptID: UUID())
        XCTAssertEqual(authenticator.lastProviderPassed, .apple)
        XCTAssertEqual(authenticator.lastSelectAccountPassed, false)

        try sessionStore.writeIdentity(
            AuthenticationIdentityRecord(
                userID: testUserID,
                provider: .google,
                expiresAt: fixedNow.addingTimeInterval(3600)
            )
        )
        _ = try? await service.reauthenticateForDeletion()
        XCTAssertEqual(authenticator.lastProviderPassed, .google)
        XCTAssertEqual(authenticator.lastSelectAccountPassed, false)
    }

    @MainActor
    func testSavedAccountEntryHintUsesPersistedBindingNeverRejectedCandidate() async throws {
        let userA = UUID()
        let userB = UUID()
        let store = makeTestPhase1Store(namespace: "test-hint-\(UUID().uuidString)")
        let emptyHint = try await store.savedAccountEntryHint()
        XCTAssertEqual(emptyHint, .empty)

        let sessionA = AuthenticationSessionMaterial(
            userID: userA,
            provider: .google,
            accessToken: "t-a",
            refreshToken: "r-a",
            expiresAt: Date().addingTimeInterval(3600)
        )
        _ = try await store.resume(session: sessionA)
        let sessionB = AuthenticationSessionMaterial(
            userID: userB,
            provider: .apple,
            accessToken: "t-b",
            refreshToken: "r-b",
            expiresAt: Date().addingTimeInterval(3600)
        )
        let model = makeAppModel(authService: ScriptedOAuthSessionService(result: .success(sessionB)), store: store)
        model.signIn(provider: .apple)
        await waitForAppModel {
            model.accountAccessState == .wrongAccount &&
                model.savedAccountEntryHint.hasSavedProfile
        }
        XCTAssertEqual(model.savedAccountEntryHint, SavedAccountEntryHint(hasSavedProfile: true, provider: .google))
    }
}
