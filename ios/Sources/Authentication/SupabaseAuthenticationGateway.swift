import Foundation
import Supabase

/// # Supabase Authentication Gateway (Stack A OpenID Connect Adapter)
///
/// Conforms to `AuthenticationGateway` to perform native OpenID Connect identity
/// token exchanges (`signInWithIdToken`) and provider grant revocation.
///
/// Used by `AuthenticationCoordinator` in the Phase 1B hand-hardened native
/// identity stack and data-rights foundation.
///
/// See `docs/PHASE_SIGN_IN_FLOW.md` for architectural context.
nonisolated protocol ProviderGrantRevoking: Sendable {
    func revoke(_ request: ProviderGrantRevocationRequest) async throws
}

actor SupabaseAuthenticationGateway: AuthenticationGateway {
    private let client: SupabaseClient
    private let providerRevoker: any ProviderGrantRevoking

    init(client: SupabaseClient, providerRevoker: any ProviderGrantRevoking) {
        self.client = client
        self.providerRevoker = providerRevoker
    }

    func exchange(
        credential: NativeIdentityCredential,
        challenge: OAuthChallenge
    ) async throws -> AuthenticationSessionMaterial {
        let session = try await Self.exchangeSession(client.auth, credential: credential, nonce: challenge.rawNonce)
        return material(from: session, provider: credential.provider)
    }

    /// The caller supplies an attempt-private client for provisional exchanges.
    static func exchangeSession(
        _ auth: AuthClient, credential: NativeIdentityCredential, nonce: String
    ) async throws -> Session {
        let provider: OpenIDConnectCredentials.Provider = switch credential.provider {
        case .apple:
            .apple
        case .google:
            .google
        }
        return try await auth.signInWithIdToken(
            credentials: OpenIDConnectCredentials(
                provider: provider,
                idToken: credential.idToken,
                nonce: nonce
            )
        )
    }

    func refresh(_ session: AuthenticationSessionMaterial) async throws -> AuthenticationSessionMaterial {
        let refreshed = try await client.auth.refreshSession(refreshToken: session.refreshToken)
        guard refreshed.user.id == session.userID else {
            throw AuthenticationError.wrongAccount
        }
        return material(from: refreshed, provider: session.provider)
    }

    func revokeProviderGrant(_ request: ProviderGrantRevocationRequest) async throws {
        guard request.provider == request.credential.provider else {
            throw AuthenticationError.providerCollision
        }
        try await providerRevoker.revoke(request)
    }

    func signOut(_ session: AuthenticationSessionMaterial) async throws {
        _ = session
        try await client.auth.signOut()
    }

    private func material(
        from session: Session,
        provider: AuthenticationProvider
    ) -> AuthenticationSessionMaterial {
        AuthenticationSessionMaterial(
            userID: session.user.id,
            provider: provider,
            accessToken: session.accessToken,
            refreshToken: session.refreshToken,
            expiresAt: Date(timeIntervalSince1970: TimeInterval(session.expiresAt))
        )
    }
}
