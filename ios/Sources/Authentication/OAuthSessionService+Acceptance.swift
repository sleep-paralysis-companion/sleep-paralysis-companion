import Foundation
import Observation

extension OAuthSessionServicing {
    func clearLocalSessionAfterDeletion(expectedUserID: UUID) async throws {
        _ = expectedUserID
        try await signOut()
    }
}

extension SupabaseOAuthSessionService {
    /// Provider exchange only (AUTH-1B candidate; see `acceptSignIn`).
    func signIn(provider: AuthenticationProvider) async throws -> AuthenticationSessionMaterial {
        try await signIn(provider: provider, attemptID: UUID())
    }

    /// Attempt-scoped provider exchange (AUTH-1C): the attempt is
    /// registered before the first suspension, and ownership is
    /// rechecked after the provider returns. A superseded attempt's
    /// result or error is discarded as cancellation — providers may
    /// ignore task cancellation, so this check, not cancellation alone,
    /// protects a newer attempt. The provider/SDK may already have
    /// persisted a session for a stale result; that SDK outcome is
    /// handled at restore and credential-use boundaries, never here.
    func signIn(
        provider: AuthenticationProvider,
        attemptID: UUID
    ) async throws -> AuthenticationSessionMaterial {
        try Task.checkCancellation()
        currentInteractiveAttemptID = attemptID
        logger.record(.signInStarted, category: .authentication)
        do {
            let material = try await authenticate(
                provider: provider,
                selectAccount: provider == .google
            )
            guard currentInteractiveAttemptID == attemptID, !Task.isCancelled else {
                throw CancellationError()
            }
            return material
        } catch let error as AuthenticationError {
            guard currentInteractiveAttemptID == attemptID, !Task.isCancelled else {
                throw CancellationError()
            }
            logSignInOutcome(for: error)
            throw error
        } catch {
            guard currentInteractiveAttemptID == attemptID, !Task.isCancelled else {
                throw CancellationError()
            }
            let mapped = Self.classifySignInError(error)
            logSignInOutcome(for: mapped)
            throw mapped
        }
    }

    /// True when an attempt-scoped acceptance belongs to the latest
    /// registered attempt (AUTH-1C). Untracked legacy calls pass freely.
    func isCurrentInteractiveAttempt(_ attemptID: UUID?) -> Bool {
        guard let attemptID else { return true }
        return currentInteractiveAttemptID == nil || currentInteractiveAttemptID == attemptID
    }

    func markAcceptedAttempt(_ attemptID: UUID?) {
        acceptedAttemptID = attemptID
    }

    /// The attempt that accepted the current identity, if tracked.
    var trackedAcceptedAttemptID: UUID? {
        acceptedAttemptID
    }
}

extension SupabaseOAuthSessionService {
    /// Durable acceptance after local validation. Rejects when the SDK's
    /// current session conflicts with the candidate (AUTH-1B.1: never accept
    /// app A over a conflicting SDK B, including a replacement between
    /// validation and acceptance). On Keychain failure no SDK sign-out is
    /// attempted (it would target the SDK's current owner and revoke globally
    /// by default); the candidate stays quarantined.
    func acceptSignIn(_ material: AuthenticationSessionMaterial) async throws {
        try await acceptCandidate(material, attemptID: nil)
    }

    /// Attempt-scoped acceptance (AUTH-1C): a superseded attempt cannot
    /// durably accept its candidate over a newer attempt's work.
    func acceptSignIn(
        _ material: AuthenticationSessionMaterial,
        attemptID: UUID
    ) async throws {
        guard isCurrentInteractiveAttempt(attemptID) else {
            throw CancellationError()
        }
        try await acceptCandidate(material, attemptID: attemptID)
    }

    private func acceptCandidate(
        _ material: AuthenticationSessionMaterial,
        attemptID: UUID?
    ) async throws {
        if let sdkSession = currentSDKSession(), sdkSession.user.id != material.userID {
            logger.record(.signInFailedUnclassified, category: .authentication)
            throw AuthenticationError.wrongAccount
        }
        do {
            try sessionStore.writeIdentity(AuthenticationIdentityRecord(session: material))
        } catch {
            logger.record(.signInFailedUnclassified, category: .authentication)
            throw AuthenticationError.keychainFailure
        }
        markAcceptedAttempt(attemptID)
        try? sessionStore.deleteLegacyMaterial()
        // No success event here (AUTH-1B.2): acceptance is durable but the
        // sign-in is not complete until post-acceptance activation succeeds.
    }

    /// Records durable-acceptance success only after post-acceptance
    /// activation completes (AUTH-1B.2). `acceptSignIn` deliberately reports
    /// no success: a Keychain success followed by an activation failure must
    /// not look like a completed sign-in.
    nonisolated func recordSignInSucceeded() {
        logger.record(.signInSucceeded, category: .authentication)
    }

    func withdrawAcceptedSignInIfCurrentMatches(_ material: AuthenticationSessionMaterial) async throws {
        try await withdrawCandidate(material, attemptID: nil)
    }

    /// Attempt-scoped rollback (AUTH-1C): only the attempt that accepted
    /// the current identity may withdraw it. An older attempt whose
    /// user, provider, and expiry all match a newer acceptance still
    /// cannot remove it.
    func withdrawAcceptedSignInIfCurrentMatches(
        _ material: AuthenticationSessionMaterial,
        attemptID: UUID
    ) async throws {
        if let accepted = trackedAcceptedAttemptID, accepted != attemptID {
            return
        }
        try await withdrawCandidate(material, attemptID: attemptID)
    }

    private func withdrawCandidate(
        _ material: AuthenticationSessionMaterial,
        attemptID: UUID?
    ) async throws {
        let current: AuthenticationIdentityRecord?
        do {
            current = try sessionStore.readIdentity()
        } catch {
            logger.record(.signInFailedUnclassified, category: .authentication)
            throw AuthenticationError.keychainFailure
        }
        // Attempt ownership is the full stored record — user, provider, and
        // expiry — never userID alone, plus the accepting attempt when one
        // is tracked (AUTH-1C). A newer same-user replacement (a distinct
        // expiry from a later attempt) or a different user is protected;
        // only the just-accepted material is withdrawn. Absence means
        // already withdrawn: idempotent. Read/write failures are logged
        // here so the caller's original error keeps the cause while the
        // failed cleanup stays visible in diagnostics.
        guard let current else { return }
        guard current == AuthenticationIdentityRecord(session: material) else { return }
        do {
            try sessionStore.deleteIdentity()
        } catch {
            logger.record(.signInFailedUnclassified, category: .authentication)
            throw AuthenticationError.keychainFailure
        }
        if trackedAcceptedAttemptID == attemptID {
            markAcceptedAttempt(nil)
        }
    }
}

extension OAuthSessionServicing {
    /// Default covers doubles without Keychain state; the real service
    /// overrides it below.
    func storedSessionOwner() async throws -> UUID? {
        nil
    }

    func readDeletionCleanupState() async throws -> LocalDeletionCleanupRecord? {
        nil
    }

    func writeDeletionCleanupState(_: LocalDeletionCleanupRecord) async throws {
        throw AuthenticationError.keychainFailure
    }

    func deleteDeletionCleanupState() async throws {
        throw AuthenticationError.keychainFailure
    }

    func captureDeletionCleanupTarget(userID: UUID, profileID: UUID) async throws -> LocalDeletionCleanupTarget {
        LocalDeletionCleanupTarget(
            userID: userID,
            profileID: profileID,
            identitySnapshot: nil,
            legacyDigest: nil,
            acceptedAttemptID: nil
        )
    }

    func validateDeletionCleanupTarget(_: LocalDeletionCleanupTarget) async throws {}

    func clearLocalSessionAfterDeletion(target: LocalDeletionCleanupTarget) async throws {
        try await clearLocalSessionAfterDeletion(expectedUserID: target.userID)
    }
}

extension SupabaseOAuthSessionService {
    /// Test-only suspension between the ownership snapshot and the SDK
    /// session call (AUTH-2.1). Lets a test replace the app identity or
    /// the SDK session mid-cleanup and then release the same operation.
    /// Production never sets it.
    func setDeletionCleanupInterception(_ hook: (@Sendable () async throws -> Void)?) {
        deletionCleanupInterception = hook
    }

    /// Test-visible owner read backing deletion-cleanup retry (AUTH-2.1).
    /// Reads the serialized Keychain slots, never a cached value.
    func storedSessionOwner() async throws -> UUID? {
        try sessionStore.readIdentity()?.userID ?? sessionStore.readLegacyMaterial()?.userID
    }

    func readDeletionCleanupState() async throws -> LocalDeletionCleanupRecord? {
        try sessionStore.readDeletionCleanupState()
    }

    func writeDeletionCleanupState(_ state: LocalDeletionCleanupRecord) async throws {
        try sessionStore.writeDeletionCleanupState(state)
    }

    func deleteDeletionCleanupState() async throws {
        try sessionStore.deleteDeletionCleanupState()
    }

    /// Captures the original authorized deletion target from BOTH serialized
    /// Keychain slots unconditionally (AUTH-2.2). Refuses immediately if
    /// either slot belongs to a different user, so a coexisting mismatch
    /// cannot be silently bundled into the target.
    func captureDeletionCleanupTarget(userID: UUID, profileID: UUID) async throws -> LocalDeletionCleanupTarget {
        let identity = try sessionStore.readIdentity()
        let legacy = try sessionStore.readLegacyMaterial()
        if let identity, identity.userID != userID {
            throw AuthenticationError.wrongAccount
        }
        if let legacy, legacy.userID != userID {
            throw AuthenticationError.wrongAccount
        }
        return LocalDeletionCleanupTarget(
            userID: userID,
            profileID: profileID,
            identitySnapshot: identity,
            legacyDigest: legacy.map(LocalDeletionCleanupTarget.legacyDigest(for:)),
            acceptedAttemptID: acceptedAttemptID
        )
    }

    /// Revalidates that neither serialized Keychain slot nor the tracked
    /// accepting attempt has been replaced since `target` was captured
    /// (AUTH-2.2). Displaced SDK sessions are intentionally ignored here so
    /// local cleanup can finish without revoking or disturbing another user.
    func validateDeletionCleanupTarget(_ target: LocalDeletionCleanupTarget) async throws {
        let identity = try sessionStore.readIdentity()
        let legacy = try sessionStore.readLegacyMaterial()
        if let identity, identity != target.identitySnapshot {
            throw identity.userID == target.userID
                ? AuthenticationError.invalidState
                : AuthenticationError.wrongAccount
        }
        if let legacy {
            let currentDigest = LocalDeletionCleanupTarget.legacyDigest(for: legacy)
            if currentDigest != target.legacyDigest {
                throw legacy.userID == target.userID
                    ? AuthenticationError.invalidState
                    : AuthenticationError.wrongAccount
            }
        }
        if let acceptedAttemptID, acceptedAttemptID != target.acceptedAttemptID {
            throw AuthenticationError.invalidState
        }
    }

    /// AUTH-1D sign-out with a displaced SDK guard. The shared SDK targets
    /// its current session (global logout by default). When the SDK owner
    /// differs from the stored app identity — including a stale B left by a
    /// superseded callback — a networked sign-out would revoke another
    /// account. Skip the SDK call, clear only the local app identity, and
    /// leave SDK storage untouched (restore ignores an SDK-only session,
    /// and the bound executor refuses it for app work).
    func signOut() async throws {
        let storedOwner: UUID? = if let stored = try sessionStore.readIdentity() {
            stored.userID
        } else {
            try sessionStore.readLegacyMaterial()?.userID
        }
        if let sdkOwner = currentSDKOwnerID, sdkOwner != storedOwner {
            try sessionStore.delete()
            logger.record(.signOutCompleted, category: .authentication)
            return
        }
        try await client.auth.signOut()
        try sessionStore.delete()
        logger.record(.signOutCompleted, category: .authentication)
    }

    /// Target-bound local-deletion cleanup (AUTH-2.2). Reads and validates
    /// BOTH identity and legacy slots independently — never skipping the
    /// legacy slot when an identity slot exists — and deletes only the slot
    /// that still matches its original snapshot. Removes the local SDK session
    /// only when it still belongs to `target.userID` (local scope only).
    func clearLocalSessionAfterDeletion(target: LocalDeletionCleanupTarget) async throws {
        try await validateDeletionCleanupTarget(target)
        if let cleanupInterception = deletionCleanupInterception {
            try await cleanupInterception()
        }

        // Revalidate before touching shared SDK state: a replacement —
        // including a newer same-user acceptance sharing the SDK session —
        // is never disturbed.
        try await validateDeletionCleanupTarget(target)
        if currentSDKOwnerID == target.userID {
            try? await client.auth.signOut(scope: .local)
        }

        // Revalidate again at the mutation boundary and delete each slot
        // individually so a partial prior delete finishes idempotently
        // without touching a coexisting replacement slot.
        try await validateDeletionCleanupTarget(target)
        if let identity = try sessionStore.readIdentity() {
            guard identity == target.identitySnapshot else {
                throw identity.userID == target.userID
                    ? AuthenticationError.invalidState
                    : AuthenticationError.wrongAccount
            }
            try sessionStore.deleteIdentity()
        }
        if let legacy = try sessionStore.readLegacyMaterial() {
            let currentDigest = LocalDeletionCleanupTarget.legacyDigest(for: legacy)
            guard currentDigest == target.legacyDigest else {
                throw legacy.userID == target.userID
                    ? AuthenticationError.invalidState
                    : AuthenticationError.wrongAccount
            }
            try sessionStore.deleteLegacyMaterial()
        }
        if acceptedAttemptID == target.acceptedAttemptID {
            acceptedAttemptID = nil
        }
        logger.record(.signOutCompleted, category: .authentication)
    }

    /// Backward-compatible wrapper that snapshots BOTH serialized slots
    /// unconditionally and delegates to the target-bound implementation so
    /// coexisting mismatched slots are always rejected without deletion.
    func clearLocalSessionAfterDeletion(expectedUserID: UUID) async throws {
        let target = try await captureDeletionCleanupTarget(userID: expectedUserID, profileID: UUID())
        try await clearLocalSessionAfterDeletion(target: target)
    }

    /// Acceptance-outcome logging for the attempt-scoped `signIn` above
    /// (relocated from the service file for length; same module only).
    func logSignInOutcome(for error: AuthenticationError) {
        switch error {
        case .cancelled:
            // Canceled login produces no log noise.
            break
        case .networkUnavailable:
            logger.record(.signInNetworkUnavailable, category: .authentication)
        case .externalProviderUnavailable:
            logger.record(.signInProviderUnavailable, category: .authentication)
        case .serverRejected:
            logger.record(.signInServerRejected, category: .authentication)
        case .keychainFailure, .invalidState, .invalidNonce, .missingChallenge,
             .unsupportedProvider, .providerCollision, .wrongAccount, .expired, .revoked:
            logger.record(.signInFailedUnclassified, category: .authentication)
        }
    }
}

/// An isolated installation has its own provisional provider storage and pinned
/// credentials. It must never fall through to the single-profile SDK client.
enum InstallationSleepCommand {
    case start(Date, Bool), minimize, present, end, audio(SleepSessionAudioAction, Bool)
}

struct InstallationSleepState {
    let startedAt: Date?
    let presented: Bool
    let status: SleepSessionAudioStatus
}

enum InstallationAudioCommand {
    case state, start, save, cancel, inactive, stop, recover, cleanup
    case importFile(URL), delete(PersonalAudioClipMetadata), play(PersonalAudioClipMetadata)
    case share(PersonalAudioClipMetadata), select(LocalRecoveryAudioDefault)
    case download(CatalogAudioAsset), catalog(CatalogAudioAsset)
}

struct InstallationAudioState {
    var clips: [PersonalAudioClipMetadata] = []
    var selection: LocalRecoveryAudioDefault?
    var recording = false
    var playback = GroundingPlaybackState.idle
}

/// Keep isolated URLs out of legacy sheets. Ask again at actual delivery.
@MainActor
struct InstallationShare {
    let deliver: () -> URL?
    let remove: () throws -> Void
}

enum InstallationPreferenceCommand {
    case hasShownOnboardingPaywall
    case markOnboardingPaywallShown
    case clearOnboardingPaywallShown
}

@MainActor
protocol InstallationSessionAuthority: AnyObject {
    func media(_ command: InstallationAudioCommand, generation: UUID) throws -> InstallationAudioState
    func export(_ generation: UUID) async throws -> InstallationShare?
    func schedules(_ generation: UUID) throws -> [AlarmSchedule]
    func persist(_ schedules: [AlarmSchedule], generation: UUID) throws
    func reconcile(_ generation: UUID) throws
    func sleep(_ command: InstallationSleepCommand, generation: UUID) -> InstallationSleepState?
    func preferences(_ command: InstallationPreferenceCommand, generation: UUID) -> Bool
    func restorePresentation() throws -> InstallationPresentation
    func choose(_ provider: AuthenticationProvider) throws -> UUID
    func cancel(_ attempt: UUID) throws
    func accept(_ attempt: UUID) throws -> InstallationPresentation
    func withdraw(_ generation: UUID) throws -> UUID
    func resumeCleanup(_ operation: UUID) throws
    func permits(_ generation: UUID) -> Bool
}

enum InstallationPresentation {
    case chooser
    case closing(UUID)
    case owner(UUID, LocalProfile, [SubmittedCheckIn], [PersonalAudioClipMetadata])
}

/// Shared by all scenes. A model belongs to one publication only. Retired
/// callbacks keep the old object and cannot acquire the replacement's grant.
@MainActor
@Observable
final class InstallationSession {
    private let authority: any InstallationSessionAuthority
    private let makeModel: () -> AppModel
    private(set) var current: AppModel?
    private(set) var pending: UUID?
    private(set) var closing: UUID?
    private var started = false

    #if DEBUG && SPC_ENV_DEVELOPMENT && targetEnvironment(simulator)
        static func isolated(
            authority: any InstallationSessionAuthority,
            makeModel: @escaping () -> AppModel
        ) -> InstallationSession {
            InstallationSession(authority: authority, makeModel: makeModel)
        }
    #endif

    private init(authority: any InstallationSessionAuthority, makeModel: @escaping () -> AppModel) {
        self.authority = authority
        self.makeModel = makeModel
    }

    func launch(restoring value: String = "") {
        if !started {
            started = true
            recheck(restoring: value)
        } else {
            recheck()
        }
    }

    func recheck(restoring value: String = "") {
        guard pending == nil, closing == nil else { return }
        if let current, let generation = current.installationGeneration, permits(current, generation) {
            return
        }
        guard let presentation = try? authority.restorePresentation() else {
            seal()
            return
        }
        if case .chooser = presentation, current?.launchDestination == .authentication {
            return
        }
        seal()
        publish(presentation, restoring: value)
    }

    private func publish(_ presentation: InstallationPresentation, restoring value: String = "") {
        if case let .closing(operation) = presentation {
            closing = operation
            return
        }
        let model = makeModel()
        guard model.usesInstallation, model.installation == nil, model.launchDestination == .loading else { return }
        if case let .owner(generation, _, _, _) = presentation, !authority.permits(generation) {
            return
        }
        current = model
        model.attach(self, presentation: presentation, restoring: value)
    }

    func permits(_ model: AppModel, _ generation: UUID) -> Bool {
        current === model && model.installationGeneration == generation && authority.permits(generation)
    }

    /// Only the currently published model may dispatch through the installation.
    func effects(for model: AppModel) -> (any InstallationSessionAuthority)? {
        guard let generation = model.installationGeneration, permits(model, generation) else { return nil }
        return authority
    }

    func choose(_ provider: AuthenticationProvider, from model: AppModel) {
        guard current === model, model.launchDestination == .authentication else { return }
        seal()
        pending = try? authority.choose(provider)
    }

    func resolve(_ attempt: UUID, accepting: Bool) {
        guard pending == attempt else { return }
        pending = nil
        do {
            if accepting {
                try publish(authority.accept(attempt))
            } else {
                try authority.cancel(attempt)
                recheck()
            }
        } catch {
            try? authority.cancel(attempt)
            recheck()
        }
    }

    func signOut(_ model: AppModel) {
        guard let generation = model.installationGeneration, current === model else { return }
        seal()
        closing = try? authority.withdraw(generation)
    }

    func resume(_ operation: UUID) {
        guard closing == operation else { return }
        do {
            try authority.resumeCleanup(operation)
            closing = nil
            recheck()
        } catch {
            // Keep the original operation sealed for explicit reconciliation.
        }
    }

    func obscure() {
        current?.dismissInstallationPresentation()
        if let pending {
            resolve(pending, accepting: false)
        }
    }

    private func seal() {
        let previous = current
        current = nil
        previous?.retireInstallation()
    }
}
