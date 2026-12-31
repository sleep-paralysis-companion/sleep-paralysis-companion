import AuthenticationServices
import Foundation
import Supabase
import Synchronization

/// # OAuth Session Service (Stack B — Production Web OAuth & Session Lifecycle)
///
/// This file defines the active production authentication engine used by `AppModel`
/// for user sign-in, cold-launch session restoration, error classification,
/// privacy-safe logging, and account deletion reauthentication.
///
/// ## Architecture & Invariant Ownership
/// - **SDK Delegation**: Interactive sign-in delegates browser session management
///   (`ASWebAuthenticationSession`) and OAuth 2.0 PKCE to `supabase-swift`
///   (`signInWithOAuth(provider:)`).
/// - **Offline-Tolerant Restore (S1)**: `restore()` checks stored expiration with 60-second
///   leeway, skipping network calls for fresh tokens. If refresh fails due to network/unclassified
///   errors, sessions are preserved offline instead of being purged. Only definitive grant
///   rejection purges the Keychain.
/// - **Error Taxonomy & Logging (S2)**: `classifySignInError` maps low-level errors to standard
///   `AuthenticationError` cases without logging PII or credentials.
/// - **Sanctioned Storage (S4)**: OAuth tokens are persisted by `supabase-swift` in
///   `SupabaseKeychainLocalStorage`, while the app maintains an `AuthenticationIdentityRecord`
///   in `KeychainSessionStore`.
/// - **Account Guard**: Validates that refreshed sessions match `stored.userID`, throwing
///   `wrongAccount` and purging Keychain if a mismatched user is returned.
///
/// See `docs/PHASE_SIGN_IN_FLOW.md` for the complete specification.
nonisolated enum SessionRestoreResult: Equatable, Sendable {
    case fresh(AuthenticationSessionMaterial)
    case refreshed(AuthenticationSessionMaterial)
    case preservedOffline(AuthenticationSessionMaterial, classification: SessionRefreshErrorClassification)

    var session: AuthenticationSessionMaterial {
        switch self {
        case let .fresh(material),
             let .refreshed(material),
             let .preservedOffline(material, _):
            material
        }
    }

    /// True only for a restore backed by a usable, verified matching
    /// credential (AUTH-1C prerequisite A): the no-SDK `.fresh` fallback
    /// carries empty material, which keeps local access but must never
    /// re-arm parked work. Offline-preserved material never qualifies.
    var allowsCredentialRecovery: Bool {
        switch self {
        case let .fresh(material), let .refreshed(material):
            !material.accessToken.isEmpty && !material.refreshToken.isEmpty
        case .preservedOffline:
            false
        }
    }
}

nonisolated protocol OAuthSessionServicing: AccountDeletionSessionSigningOut {
    var isConfigured: Bool { get }
    func restore() async throws -> SessionRestoreResult?
    /// Candidate only; see `acceptSignIn(_:)` for durable acceptance (AUTH-1B).
    func signIn(provider: AuthenticationProvider) async throws -> AuthenticationSessionMaterial
    /// Attempt-scoped candidate (AUTH-1C); see the attempt extension.
    func signIn(provider: AuthenticationProvider, attemptID: UUID) async throws -> AuthenticationSessionMaterial
    /// Durable acceptance of a validated candidate (AUTH-1B).
    func acceptSignIn(_ material: AuthenticationSessionMaterial) async throws
    /// Attempt-scoped durable acceptance (AUTH-1C).
    func acceptSignIn(_ material: AuthenticationSessionMaterial, attemptID: UUID) async throws
    /// Removes a just-accepted identity only when it still matches the given
    /// candidate (AUTH-1B.1 rollback after a failed post-acceptance activation).
    /// Never touches a newer replacement session. Idempotent.
    func withdrawAcceptedSignInIfCurrentMatches(_ material: AuthenticationSessionMaterial) async throws
    /// Attempt-scoped rollback (AUTH-1C).
    func withdrawAcceptedSignInIfCurrentMatches(
        _ material: AuthenticationSessionMaterial,
        attemptID: UUID
    ) async throws
    /// Owner currently held by the shared SDK session, if any (AUTH-1B.2:
    /// rechecked after activation before publication). No credential material.
    var currentSDKOwnerID: UUID? { get }
    /// Records durable-acceptance success only after post-acceptance
    /// activation completes (AUTH-1B.2). Never reported before activation
    /// succeeds.
    func recordSignInSucceeded()
    func clearLocalSessionAfterDeletion(expectedUserID: UUID) async throws
    func clearLocalSessionAfterDeletion(target: LocalDeletionCleanupTarget) async throws
    func captureDeletionCleanupTarget(userID: UUID, profileID: UUID) async throws -> LocalDeletionCleanupTarget
    func validateDeletionCleanupTarget(_ target: LocalDeletionCleanupTarget) async throws
    func readDeletionCleanupState() async throws -> LocalDeletionCleanupRecord?
    func writeDeletionCleanupState(_ state: LocalDeletionCleanupRecord) async throws
    func deleteDeletionCleanupState() async throws
    /// Owner of the locally stored app identity, if any, for
    /// deletion-cleanup retry (AUTH-2.1). Returned in memory only — never
    /// logged, never exposed in UI.
    func storedSessionOwner() async throws -> UUID?
    func reauthenticateForDeletion() async throws -> ReauthenticatedSession
}

extension OAuthSessionServicing {
    /// Untracked fallback for conformers without attempt ownership: the
    /// caller (AppModel) still arbitrates attempts at its own boundary.
    func signIn(
        provider: AuthenticationProvider,
        attemptID: UUID
    ) async throws -> AuthenticationSessionMaterial {
        _ = attemptID
        return try await signIn(provider: provider)
    }

    func acceptSignIn(_ material: AuthenticationSessionMaterial, attemptID: UUID) async throws {
        _ = attemptID
        try await acceptSignIn(material)
    }

    func withdrawAcceptedSignInIfCurrentMatches(
        _ material: AuthenticationSessionMaterial,
        attemptID: UUID
    ) async throws {
        _ = attemptID
        try await withdrawAcceptedSignInIfCurrentMatches(material)
    }
}

actor UnavailableOAuthSessionService: OAuthSessionServicing {
    nonisolated let isConfigured = false

    func restore() async throws -> SessionRestoreResult? {
        nil
    }

    func signIn(provider: AuthenticationProvider) async throws -> AuthenticationSessionMaterial {
        _ = provider
        throw Phase1ActionError.configurationRequired
    }

    func acceptSignIn(_ material: AuthenticationSessionMaterial) async throws {
        _ = material
        throw Phase1ActionError.configurationRequired
    }

    func withdrawAcceptedSignInIfCurrentMatches(_ material: AuthenticationSessionMaterial) async throws {
        _ = material
        throw Phase1ActionError.configurationRequired
    }

    nonisolated var currentSDKOwnerID: UUID? {
        nil
    }

    nonisolated func recordSignInSucceeded() {}

    func signOut() async throws {}
    func clearLocalSessionAfterDeletion(expectedUserID _: UUID) async throws {}
    func reauthenticateForDeletion() async throws -> ReauthenticatedSession {
        throw Phase1ActionError.configurationRequired
    }
}

#if DEBUG
    actor UITestOAuthSessionService: OAuthSessionServicing {
        nonisolated let isConfigured = true
        private let userID: UUID

        init(userID: UUID) {
            self.userID = userID
        }

        func restore() async throws -> SessionRestoreResult? {
            .fresh(session())
        }

        func signIn(provider: AuthenticationProvider) async throws -> AuthenticationSessionMaterial {
            _ = provider
            return session()
        }

        func acceptSignIn(_ material: AuthenticationSessionMaterial) async throws {
            _ = material
        }

        func withdrawAcceptedSignInIfCurrentMatches(_ material: AuthenticationSessionMaterial) async throws {
            _ = material
        }

        nonisolated var currentSDKOwnerID: UUID? {
            userID
        }

        nonisolated func recordSignInSucceeded() {}

        func signOut() async throws {}
        func clearLocalSessionAfterDeletion(expectedUserID _: UUID) async throws {}
        func reauthenticateForDeletion() async throws -> ReauthenticatedSession {
            let material = session()
            return ReauthenticatedSession(
                session: material,
                proof: RecentReauthentication(
                    userID: material.userID,
                    provider: material.provider,
                    authenticatedAt: Date()
                )
            )
        }

        private func session() -> AuthenticationSessionMaterial {
            AuthenticationSessionMaterial(
                userID: userID,
                provider: .apple,
                accessToken: "ui-test-only",
                refreshToken: "ui-test-only",
                expiresAt: Date.distantFuture
            )
        }
    }
#endif

nonisolated enum SessionRefreshErrorClassification: Equatable, Sendable {
    case network
    case definitiveRejection
    case unclassified
}

actor SupabaseOAuthSessionService: OAuthSessionServicing {
    nonisolated let isConfigured = true

    // Visible to the acceptance extension for the AUTH-1D sign-out guard
    // (file-length relocation; same module only).
    let client: SupabaseClient
    let sessionStore: any SessionSecretStore
    private let authRefresher: any SupabaseAuthRefreshing
    private let oauthAuthenticator: any SupabaseOAuthAuthenticating
    let logger: any PrivacySafeLogging
    private let clock: any Phase1BClock
    private let authStateObservation = TaskCancellationBox()
    /// AUTH-1C: latest registered attempt / accepting attempt (non-secret, unpersisted).
    var currentInteractiveAttemptID: UUID?
    var acceptedAttemptID: UUID?
    /// AUTH-2.1 test-only suspension for `clearLocalSessionAfterDeletion`
    /// (see the acceptance extension). Never set in production.
    var deletionCleanupInterception: (@Sendable () async throws -> Void)?

    init(
        client: SupabaseClient,
        sessionStore: any SessionSecretStore,
        authRefresher: (any SupabaseAuthRefreshing)? = nil,
        oauthAuthenticator: (any SupabaseOAuthAuthenticating)? = nil,
        appleSignInHandler: (any NativeAppleSignInHandling)? = nil,
        logger: (any PrivacySafeLogging)? = nil,
        clock: (any Phase1BClock)? = nil
    ) {
        self.client = client
        self.sessionStore = sessionStore
        self.authRefresher = authRefresher ?? DefaultSupabaseAuthRefresher(client: client)
        self.oauthAuthenticator = oauthAuthenticator ?? DefaultSupabaseOAuthAuthenticator(
            client: client,
            appleSignInHandler: appleSignInHandler
        )
        self.logger = logger ?? NoOpPrivacySafeLogger()
        self.clock = clock ?? SystemPhase1BClock()
        authStateObservation.store(
            Task { [weak self, client] in
                for await (event, session) in client.auth.authStateChanges {
                    guard !Task.isCancelled else { break }
                    guard event == .tokenRefreshed, let session else { continue }
                    await self?.syncRefreshedSessionExpiry(session)
                }
            }
        )
    }

    func restore() async throws -> SessionRestoreResult? {
        if let stored = try sessionStore.readIdentity() {
            return try await restoreStoredIdentity(stored)
        }
        if let legacy = try sessionStore.readLegacyMaterial() {
            return try await restoreLegacyMaterial(legacy)
        }
        return nil
    }

    /// AUTH-1A preflight: a conflicting SDK owner is rejected before any
    /// credential is combined; stored identity, SDK session, and local
    /// data are preserved with no deletion, sign-out, or network call.
    private func rejectConflictingSDKSession(
        _ sdkSession: Session?,
        storedUserID: UUID
    ) throws {
        if let sdkSession, sdkSession.user.id != storedUserID {
            throw AuthenticationError.wrongAccount
        }
    }

    /// False when the stored identity was replaced/removed in flight;
    /// read failures propagate (never treated as signed out).
    private func storedIdentityStillMatches(_ stored: AuthenticationIdentityRecord) throws -> Bool {
        guard let current = try sessionStore.readIdentity() else {
            return false
        }
        return current.userID == stored.userID
    }

    /// Post-suspension revalidation (AUTH-1A.1): replacement, removal,
    /// and SDK conflicts throw `wrongAccount`; locked reads propagate.
    private func revalidateOwnership(for stored: AuthenticationIdentityRecord) throws {
        guard try storedIdentityStillMatches(stored) else {
            throw AuthenticationError.wrongAccount
        }
        try rejectConflictingSDKSession(currentSDKSession(), storedUserID: stored.userID)
    }

    private func restoreStoredIdentity(
        _ stored: AuthenticationIdentityRecord
    ) async throws -> SessionRestoreResult {
        let now = clock.now()
        let sdkSession = currentSDKSession()
        try rejectConflictingSDKSession(sdkSession, storedUserID: stored.userID)
        if stored.expiresAt > now.addingTimeInterval(60) {
            if let sdkSession {
                // Matching owner is guaranteed by preflight. Fresh SDK
                // material may be returned directly; an expired SDK
                // session must not be presented as fresh, so it falls
                // through to the refresh path below.
                let sdkExpiry = Date(timeIntervalSince1970: TimeInterval(sdkSession.expiresAt))
                if sdkExpiry > now.addingTimeInterval(60) {
                    return .fresh(Self.material(from: sdkSession, provider: stored.provider))
                }
            } else {
                let fallback = AuthenticationSessionMaterial(
                    userID: stored.userID,
                    provider: stored.provider,
                    accessToken: "",
                    refreshToken: "",
                    expiresAt: stored.expiresAt
                )
                return .fresh(fallback)
            }
        }

        if let material = freshMaterialFromSDKSession(sdkSession, for: stored, now: now) {
            return .fresh(material)
        }

        // Preflight above guarantees the SDK session is absent or owned by
        // the stored identity, so only that owner's token can be passed.
        // Passing nil with a conflicting SDK session would make the SDK
        // fall back to the conflicting credential, which must never happen.
        let refreshToken = sdkSession.flatMap { $0.user.id == stored.userID ? $0.refreshToken : nil }
        let session: Session
        do {
            session = try await fetchRefreshedSession(refreshToken: refreshToken)
        } catch {
            return try await handleStoredIdentityRefreshError(
                error,
                stored: stored,
                previousSDKSession: sdkSession
            )
        }

        try Task.checkCancellation()
        try revalidateOwnership(for: stored)
        guard session.user.id == stored.userID else {
            // Genuine mismatch: purge only the app identity (never SDK signOut).
            try sessionStore.deleteIdentity()
            throw AuthenticationError.wrongAccount
        }

        let updatedIdentity = AuthenticationIdentityRecord(
            userID: session.user.id,
            provider: stored.provider,
            expiresAt: Date(timeIntervalSince1970: TimeInterval(session.expiresAt))
        )
        do {
            try sessionStore.writeIdentity(updatedIdentity)
            let material = Self.material(from: session, provider: stored.provider)
            return .refreshed(material)
        } catch {
            let material = Self.material(from: session, provider: stored.provider)
            return .preservedOffline(material, classification: .unclassified)
        }
    }

    private func freshMaterialFromSDKSession(
        _ sdkSession: Session?,
        for stored: AuthenticationIdentityRecord,
        now: Date
    ) -> AuthenticationSessionMaterial? {
        guard let sdkSession, sdkSession.user.id == stored.userID else {
            return nil
        }
        let sdkExpiry = Date(timeIntervalSince1970: TimeInterval(sdkSession.expiresAt))
        guard sdkExpiry > now.addingTimeInterval(60) else {
            return nil
        }
        let updatedIdentity = AuthenticationIdentityRecord(
            userID: stored.userID,
            provider: stored.provider,
            expiresAt: sdkExpiry
        )
        try? sessionStore.writeIdentity(updatedIdentity)
        return Self.material(from: sdkSession, provider: stored.provider)
    }

    private func handleStoredIdentityRefreshError(
        _ error: any Error,
        stored: AuthenticationIdentityRecord,
        previousSDKSession: Session?
    ) async throws -> SessionRestoreResult {
        if error is CancellationError {
            throw CancellationError()
        }
        try Task.checkCancellation()
        try revalidateOwnership(for: stored)
        let classification = Self.classifyRefreshError(error)
        switch classification {
        case .network, .unclassified:
            if let previousSDKSession, previousSDKSession.user.id == stored.userID {
                return .preservedOffline(
                    Self.material(from: previousSDKSession, provider: stored.provider),
                    classification: classification
                )
            }
            let fallback = AuthenticationSessionMaterial(
                userID: stored.userID,
                provider: stored.provider,
                accessToken: "",
                refreshToken: "",
                expiresAt: stored.expiresAt
            )
            return .preservedOffline(fallback, classification: classification)
        case .definitiveRejection:
            if let latestSDKSession = currentSDKSession(),
               latestSDKSession.refreshToken != previousSDKSession?.refreshToken,
               let material = freshMaterialFromSDKSession(latestSDKSession, for: stored, now: clock.now())
            {
                return .refreshed(material)
            }
            // Genuine rejection (owner revalidated): purge identity only.
            try sessionStore.deleteIdentity()
            logger.record(.restorePurgedOnRejection, category: .authentication)
            throw AuthenticationError.expired
        }
    }

    /// Legacy revalidation: legacy owner unchanged, no modern identity
    /// appeared, SDK owner matching; locked reads propagate.
    private func revalidateLegacyOwnership(for legacy: AuthenticationSessionMaterial) throws {
        if try sessionStore.readIdentity() != nil {
            throw AuthenticationError.wrongAccount
        }
        guard try sessionStore.readLegacyMaterial()?.userID == legacy.userID else {
            throw AuthenticationError.wrongAccount
        }
        try rejectConflictingSDKSession(currentSDKSession(), storedUserID: legacy.userID)
    }

    private func restoreLegacyMaterial(
        _ legacy: AuthenticationSessionMaterial
    ) async throws -> SessionRestoreResult {
        // Never migrate a legacy identity over a conflicting SDK session.
        try rejectConflictingSDKSession(currentSDKSession(), storedUserID: legacy.userID)
        let session: Session
        do {
            session = try await authRefresher.refreshSession(refreshToken: legacy.refreshToken)
        } catch {
            if error is CancellationError {
                throw CancellationError()
            }
            try Task.checkCancellation()
            // Post-await state decides: a modern identity or a changed
            // legacy record supersedes this attempt on every branch.
            // Read failures propagate as keychainFailure.
            try revalidateLegacyOwnership(for: legacy)
            let classification = Self.classifyRefreshError(error)
            switch classification {
            case .network, .unclassified:
                return .preservedOffline(legacy, classification: classification)
            case .definitiveRejection:
                // Narrow cleanup: only the legacy record, never the
                // modern identity, and never SDK signOut (it targets
                // the SDK's current session, globally by default).
                try sessionStore.deleteLegacyMaterial()
                logger.record(.restorePurgedOnRejection, category: .authentication)
                throw AuthenticationError.expired
            }
        }

        try Task.checkCancellation()
        try revalidateLegacyOwnership(for: legacy)
        guard session.user.id == legacy.userID else {
            try sessionStore.deleteLegacyMaterial()
            throw AuthenticationError.wrongAccount
        }

        let newIdentity = AuthenticationIdentityRecord(
            userID: session.user.id,
            provider: legacy.provider,
            expiresAt: Date(timeIntervalSince1970: TimeInterval(session.expiresAt))
        )
        do {
            try sessionStore.writeIdentity(newIdentity)
            try sessionStore.deleteLegacyMaterial()
        } catch {
            let material = Self.material(from: session, provider: legacy.provider)
            return .refreshed(material)
        }

        let material = Self.material(from: session, provider: legacy.provider)
        return .refreshed(material)
    }

    private func fetchRefreshedSession(refreshToken: String?) async throws -> Session {
        try await authRefresher.refreshSession(refreshToken: refreshToken)
    }

    /// Determines if an error represents an unreachable host or transport failure.
    nonisolated static func isNetworkError(_ error: any Error) -> Bool {
        if error is URLError {
            return true
        }

        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            return true
        }
        if nsError.domain == (kCFErrorDomainCFNetwork as String) || nsError.domain == "kCFErrorDomainCFNetwork" {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain {
            let networkPOSIXCodes: Set<Int32> = [
                POSIXErrorCode.ECONNREFUSED.rawValue,
                POSIXErrorCode.ECONNRESET.rawValue,
                POSIXErrorCode.ENETDOWN.rawValue,
                POSIXErrorCode.ENETUNREACH.rawValue,
                POSIXErrorCode.EHOSTUNREACH.rawValue,
                POSIXErrorCode.ETIMEDOUT.rawValue,
                POSIXErrorCode.ENOTCONN.rawValue,
            ]
            if networkPOSIXCodes.contains(Int32(nsError.code)) {
                return true
            }
        }
        return false
    }

    /// Refresh-failure classification (S1 contract):
    /// - URLError / NSURLErrorDomain / CFNetwork / POSIX → .network: preserve stored session (offline or transient).
    /// - Keywords ("invalid_grant", "session_not_found", …) → .definitiveRejection: purge session; throw .expired.
    /// - Bare HTTP 401, 403, 400 → .definitiveRejection: purge session; throw .expired; endpoint rejected token.
    /// - Bare HTTP 404, 422, 429, 5xx, decoding / other → .unclassified: preserve stored session (fail-safe).
    nonisolated static func classifyRefreshError(_ error: any Error) -> SessionRefreshErrorClassification {
        if isNetworkError(error) {
            return .network
        }

        let nsError = error as NSError
        let statusCode = (nsError.userInfo["statusCode"] as? Int)
            ?? (nsError.userInfo["status"] as? Int)
            ?? (nsError.userInfo["HTTPStatusCode"] as? Int)
            ?? ((nsError.code >= 400 && nsError.code < 600) ? nsError.code : nil)

        if let statusCode, statusCode == 429 || (statusCode >= 500 && statusCode < 600) {
            return .unclassified
        }

        let description = String(describing: error).lowercased()
        let definitivePatterns = [
            "invalid_grant",
            "invalid_request",
            "invalid_token",
            "invalid refresh token",
            "refresh_token_not_found",
            "refresh token not found",
            "session_not_found",
            "session not found",
            "user_not_found",
            "user not found",
            "token is expired",
            "jwt expired",
            "bad_jwt",
            "token has expired",
            "revoked",
        ]

        for pattern in definitivePatterns where description.contains(pattern) {
            return .definitiveRejection
        }

        if let statusCode, statusCode == 401 || statusCode == 403 {
            return .definitiveRejection
        }

        if let statusCode, statusCode == 400 {
            return .definitiveRejection
        }

        return .unclassified
    }

    private nonisolated static func classifyInteractiveSessionError(_ error: any Error) -> AuthenticationError? {
        if let asError = error as? ASWebAuthenticationSessionError {
            switch asError.code {
            case .canceledLogin:
                return .cancelled
            case .presentationContextNotProvided, .presentationContextInvalid:
                return .externalProviderUnavailable
            @unknown default:
                return .externalProviderUnavailable
            }
        }

        if let asAuthError = error as? ASAuthorizationError {
            switch asAuthError.code {
            case .canceled:
                return .cancelled
            default:
                return .externalProviderUnavailable
            }
        }

        return nil
    }

    private nonisolated static func isServerRejection(_ error: any Error) -> Bool {
        let nsError = error as NSError
        let isHTTPCode = nsError.code >= 400 && nsError.code < 600 &&
            nsError.domain != NSPOSIXErrorDomain &&
            nsError.domain != NSURLErrorDomain &&
            nsError.domain != (kCFErrorDomainCFNetwork as String) &&
            nsError.domain != "kCFErrorDomainCFNetwork"
        let statusCode = (nsError.userInfo["statusCode"] as? Int)
            ?? (nsError.userInfo["status"] as? Int)
            ?? (nsError.userInfo["HTTPStatusCode"] as? Int)
            ?? (isHTTPCode ? nsError.code : nil)

        let description = String(describing: error).lowercased()
        let rejectionKeywords = [
            "invalid_grant",
            "invalid_request",
            "invalid_token",
            "invalid_client",
            "unauthorized_client",
            "unsupported_grant_type",
            "access_denied",
            "unauthorized",
            "forbidden",
            "user_not_found",
            "oauth_error",
            "bad_oauth_callback",
            "server_error",
            "bad_jwt",
            "session_not_found",
            "revoked",
        ]

        for keyword in rejectionKeywords where description.contains(keyword) {
            return true
        }

        if let statusCode, statusCode >= 400, statusCode < 500 {
            return true
        }

        return false
    }

    /// Sign-in failure classification (S2 contract):
    /// - CancellationError / ASWebAuthenticationSessionError.canceledLogin → .cancelled.
    /// - URLError / NSURLErrorDomain / CFNetwork / POSIX → .networkUnavailable.
    /// - HTTP 400..499, AuthError keywords ("access_denied", "invalid_grant", …) → .serverRejected.
    /// - Presentation context failures / 5xx / remaining network-less → .externalProviderUnavailable.
    nonisolated static func classifySignInError(_ error: any Error) -> AuthenticationError {
        if error is CancellationError {
            return .cancelled
        }

        if let interactiveError = classifyInteractiveSessionError(error) {
            return interactiveError
        }

        if let authError = error as? AuthenticationError {
            return authError
        }

        if isNetworkError(error) {
            return .networkUnavailable
        }

        if isServerRejection(error) {
            return .serverRejected
        }

        return .externalProviderUnavailable
    }

    func reauthenticateForDeletion() async throws -> ReauthenticatedSession {
        let (storedProvider, storedUserID) = if let stored = try sessionStore.readIdentity() {
            (stored.provider, stored.userID)
        } else if let legacy = try sessionStore.readLegacyMaterial() {
            (legacy.provider, legacy.userID)
        } else {
            throw AuthenticationError.expired
        }

        do {
            let refreshed = try await authenticate(provider: storedProvider)
            guard refreshed.userID == storedUserID,
                  refreshed.provider == storedProvider
            else {
                // No SDK sign-out on mismatch (see `acceptSignIn`).
                throw AuthenticationError.wrongAccount
            }
            let identity = AuthenticationIdentityRecord(session: refreshed)
            do {
                try sessionStore.writeIdentity(identity)
                try? sessionStore.deleteLegacyMaterial()
            } catch {
                throw AuthenticationError.keychainFailure
            }
            return ReauthenticatedSession(
                session: refreshed,
                proof: RecentReauthentication(
                    userID: refreshed.userID,
                    provider: refreshed.provider,
                    authenticatedAt: Date()
                )
            )
        } catch let error as AuthenticationError {
            throw error
        } catch {
            throw Self.classifySignInError(error)
        }
    }

    static func verifyProvisional(_ candidate: Session, in client: AuthClient) throws {
        guard !candidate.isExpired, client.currentSession == candidate else { throw AuthenticationError.wrongAccount }
    }

    nonisolated func currentSDKSession() -> Session? {
        client.auth.currentSession
    }

    /// AUTH-1B.2 pre-publication recheck source: the owner currently held by
    /// the shared SDK session, if any. No credential material leaves the SDK.
    nonisolated var currentSDKOwnerID: UUID? {
        client.auth.currentSession?.user.id
    }

    private func syncRefreshedSessionExpiry(_ session: Session) {
        guard let stored = try? sessionStore.readIdentity(),
              stored.userID == session.user.id
        else {
            return
        }
        let updated = AuthenticationIdentityRecord(
            userID: stored.userID,
            provider: stored.provider,
            expiresAt: Date(timeIntervalSince1970: TimeInterval(session.expiresAt))
        )
        try? sessionStore.writeIdentity(updated)
    }

    func authenticate(
        provider: AuthenticationProvider,
        selectAccount: Bool = false
    ) async throws -> AuthenticationSessionMaterial {
        let session = try await oauthAuthenticator.signInWithOAuth(
            provider: provider,
            selectAccount: selectAccount
        )
        return Self.material(from: session, provider: provider)
    }

    private nonisolated static func material(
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

private final nonisolated class TaskCancellationBox: Sendable {
    private let task = Mutex<Task<Void, Never>?>(nil)

    func store(_ task: Task<Void, Never>) {
        self.task.withLock {
            $0 = task
        }
    }

    deinit {
        task.withLock {
            $0?.cancel()
        }
    }
}
