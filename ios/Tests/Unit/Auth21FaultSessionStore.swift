import Foundation
@testable import SleepParalysisCompanion

/// Fault-injecting session store for AUTH-2.1 and AUTH-2.2 deletion tests
/// (test-only). Wraps the real `KeychainSessionStore` over the fixture
/// Keychain and flips reads, full deletes, legacy-slot deletes, and
/// deletion-cleanup state reads/writes independently.
final class Auth21FaultSessionStore: SessionSecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private let keychain: LockedKeychain
    private let base: KeychainSessionStore
    private var readFault = false
    private var deleteFault = false
    private var legacyDeleteFault = false
    private var cleanupReadFault = false
    private var cleanupWriteFault = false

    init(keychain: LockedKeychain) {
        self.keychain = keychain
        base = KeychainSessionStore(keychain: keychain)
    }

    var failReads: Bool {
        get { lock.withLock { readFault } }
        set { lock.withLock { readFault = newValue } }
    }

    var failDeletes: Bool {
        get { lock.withLock { deleteFault } }
        set { lock.withLock { deleteFault = newValue } }
    }

    var failLegacyDeletes: Bool {
        get { lock.withLock { legacyDeleteFault } }
        set { lock.withLock { legacyDeleteFault = newValue } }
    }

    var failCleanupReads: Bool {
        get { lock.withLock { cleanupReadFault } }
        set { lock.withLock { cleanupReadFault = newValue } }
    }

    var failCleanupWrites: Bool {
        get { lock.withLock { cleanupWriteFault } }
        set { lock.withLock { cleanupWriteFault = newValue } }
    }

    func writeLegacyForTest(_ material: AuthenticationSessionMaterial) throws {
        try keychain.write(
            JSONEncoder().encode(material),
            service: SessionKeychainIdentity.service,
            account: SessionKeychainIdentity.legacyAccount
        )
    }

    func readIdentity() throws -> AuthenticationIdentityRecord? {
        if failReads {
            throw AuthenticationError.keychainFailure
        }
        return try base.readIdentity()
    }

    func writeIdentity(_ identity: AuthenticationIdentityRecord) throws {
        try base.writeIdentity(identity)
    }

    func readLegacyMaterial() throws -> AuthenticationSessionMaterial? {
        if failReads {
            throw AuthenticationError.keychainFailure
        }
        return try base.readLegacyMaterial()
    }

    func deleteLegacyMaterial() throws {
        if failDeletes || failLegacyDeletes {
            throw AuthenticationError.keychainFailure
        }
        try base.deleteLegacyMaterial()
    }

    func deleteIdentity() throws {
        if failDeletes {
            throw AuthenticationError.keychainFailure
        }
        try base.deleteIdentity()
    }

    func delete() throws {
        if failDeletes {
            throw AuthenticationError.keychainFailure
        }
        try base.deleteIdentity()
        if failLegacyDeletes {
            throw AuthenticationError.keychainFailure
        }
        try base.deleteLegacyMaterial()
    }

    func readDeletionCleanupState() throws -> LocalDeletionCleanupRecord? {
        if failCleanupReads {
            throw AuthenticationError.keychainFailure
        }
        return try base.readDeletionCleanupState()
    }

    func writeDeletionCleanupState(_ state: LocalDeletionCleanupRecord) throws {
        if failCleanupWrites {
            throw AuthenticationError.keychainFailure
        }
        try base.writeDeletionCleanupState(state)
    }

    func deleteDeletionCleanupState() throws {
        if failCleanupWrites {
            throw AuthenticationError.keychainFailure
        }
        try base.deleteDeletionCleanupState()
    }
}
