import Foundation
@testable import SleepParalysisCompanion
import Supabase
import XCTest

/// Deterministic gated refresher for AUTH-1A race coverage: parks the
/// refresh until the test releases it, records every token argument, and
/// always resumes parked continuations on release.
final class Auth1AGatedRefresher: SupabaseAuthRefreshing, @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.sleepcompanion.test.Auth1AGatedRefresher")
    private var parked: [CheckedContinuation<Session, any Error>] = []
    private var entered = 0
    private var tokens: [String?] = []

    var enteredCount: Int {
        queue.sync { entered }
    }

    var allTokensPassed: [String?] {
        queue.sync { tokens }
    }

    func refreshSession(refreshToken: String?) async throws -> Session {
        try await withCheckedThrowingContinuation { continuation in
            queue.sync {
                entered += 1
                tokens.append(refreshToken)
                parked.append(continuation)
            }
        }
    }

    func releaseAll(with result: Result<Session, any Error>) {
        let continuations = queue.sync { () -> [CheckedContinuation<Session, any Error>] in
            let copy = parked
            parked = []
            return copy
        }
        for continuation in continuations {
            continuation.resume(with: result)
        }
    }
}

/// Counting, fault-injecting wrapper over the real KeychainSessionStore
/// for AUTH-1A.1: proves exactly which records a restore wrote or
/// deleted, and can fail legacy reads on demand.
final class Auth1A1CountingSessionStore: SessionSecretStore, @unchecked Sendable {
    private let base: KeychainSessionStore
    private let keychain: LockedKeychain
    private let lock = NSLock()
    private var writes = 0
    private var deletes = 0
    private var legacyDeletes = 0
    private var identityDeletes = 0
    private var legacyFault = false

    init(keychain: LockedKeychain) {
        self.keychain = keychain
        base = KeychainSessionStore(keychain: keychain)
    }

    var writeCount: Int {
        lock.withLock { writes }
    }

    var totalDeleteCount: Int {
        lock.withLock { deletes + legacyDeletes + identityDeletes }
    }

    var failLegacyReads: Bool {
        get { lock.withLock { legacyFault } }
        set { lock.withLock { legacyFault = newValue } }
    }

    func writeLegacyForTest(_ material: AuthenticationSessionMaterial) throws {
        try keychain.write(
            JSONEncoder().encode(material),
            service: SessionKeychainIdentity.service,
            account: SessionKeychainIdentity.legacyAccount
        )
    }

    func readIdentity() throws -> AuthenticationIdentityRecord? {
        try base.readIdentity()
    }

    func writeIdentity(_ identity: AuthenticationIdentityRecord) throws {
        lock.withLock { writes += 1 }
        try base.writeIdentity(identity)
    }

    func readLegacyMaterial() throws -> AuthenticationSessionMaterial? {
        if failLegacyReads {
            throw AuthenticationError.keychainFailure
        }
        return try base.readLegacyMaterial()
    }

    func deleteLegacyMaterial() throws {
        lock.withLock { legacyDeletes += 1 }
        try base.deleteLegacyMaterial()
    }

    func deleteIdentity() throws {
        lock.withLock { identityDeletes += 1 }
        try base.deleteIdentity()
    }

    func delete() throws {
        lock.withLock { deletes += 1 }
        try base.delete()
    }
}

/// AUTH-1C: superseded by the per-attempt completion signal
/// (`AppModel.activeSignInTask`), which tests now await directly.
/// Retained only as a bounded fallback for characterization tests
/// that do not capture an attempt handle.
@MainActor
func waitForStaleCallbackProcessing(
    authenticator: Auth01GatedAuthenticator,
    model: AppModel,
    harness: Auth01Harness,
    acceptedUserID: UUID,
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    var stablePolls = 0
    for _ in 0 ..< 200 {
        if model.accountAccessState == .wrongAccount {
            return
        }
        let quiescent = authenticator.outstandingAttemptCount == 0
            && model.authenticationState == .ready
            && model.launchDestination == .home
            && model.accountAccessState == .signedInMatching
            && (try? harness.sessionStore.readIdentity()?.userID) == acceptedUserID
        stablePolls = quiescent ? stablePolls + 1 : 0
        if stablePolls >= 30 {
            return
        }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTFail("Stale callback never reached a settled downstream state.", file: file, line: line)
}
