import Foundation
@testable import SleepParalysisCompanion
import Supabase

@MainActor
final class Auth34SlotFixture: Auth34Slots {
    enum Fault {
        case readSDK, readIdentity, writeSDK, writeIdentity, deleteSDK, deleteIdentity
        case dropSDK, dropIdentity, keepSDK, keepIdentity, loseDeleteSDK, loseDeleteIdentity
    }

    private(set) var removals = [0, 0, 0]
    var now = Date().timeIntervalSince1970
    var fault: Fault?
    var locked = false
    var corrupt = false
    var legacy = false
    var cleanupPending = false
    var sdk: Auth34Pair?
    var identity: Auth34Identity?
    private var pin: Auth34Identity?
    private var store: KeychainSessionStore?

    func installIdentityStore() {
        if store == nil {
            store = KeychainSessionStore(keychain: LockedKeychain(), service: UUID().uuidString)
        }
    }

    private func verifyStoredIdentity() throws {
        guard let store else { return }
        guard try store.readIdentity() == identity?.record, try store.readLegacyMaterial() == nil,
              try store.readDeletionCleanupState() == nil else { throw Auth34Failure.conflict }
    }

    func checkProtection() throws {
        if locked {
            throw Auth34Failure.locked
        }
        if corrupt {
            throw Auth34Failure.corrupt
        }
        if legacy {
            throw Auth34Failure.conflict
        }
        if cleanupPending {
            throw Auth34Failure.denied
        }
    }

    func readSDK() throws -> Auth34Pair? {
        if fault == .readSDK {
            throw Auth34Failure.locked
        }
        return sdk
    }

    func readIdentity() throws -> Auth34Identity? {
        if fault == .readIdentity {
            throw Auth34Failure.locked
        }
        try verifyStoredIdentity()
        return identity
    }

    func readPin() throws -> Auth34Identity? {
        try checkProtection()
        return pin
    }

    func clearPin() throws {
        removals[2] += 1
        pin = nil
    }

    func replaceSDK(_ pair: Auth34Pair?) throws {
        if pair == nil {
            removals[0] += 1
        }
        if fault == (pair == nil ? .deleteSDK : .writeSDK) {
            throw Auth34Failure.locked
        }
        if fault != (pair == nil ? .keepSDK : .dropSDK) {
            if let pair {
                guard pin == nil else { throw Auth34Failure.conflict }
                pin = try Auth34Identity(pair.stamp, session: pair.session, now: now)
            }
            sdk = pair
            if pair == nil, fault == .loseDeleteSDK {
                throw Auth34Failure.interrupted
            }
        }
    }

    func replaceIdentity(_ value: Auth34Identity?) throws {
        if value == nil {
            removals[1] += 1
        }
        if fault == (value == nil ? .deleteIdentity : .writeIdentity) {
            throw Auth34Failure.locked
        }
        if fault != (value == nil ? .keepIdentity : .dropIdentity) {
            try verifyStoredIdentity()
            if let value {
                try store?.writeIdentity(value.record)
            } else {
                try store?.deleteIdentity()
            }
            identity = value
            try verifyStoredIdentity()
            if value == nil, fault == .loseDeleteIdentity {
                throw Auth34Failure.interrupted
            }
        }
    }
}

private extension Auth34Identity {
    var record: AuthenticationIdentityRecord {
        AuthenticationIdentityRecord(
            userID: stamp.principal.subject,
            provider: stamp.provider == .google ? .google : .apple,
            expiresAt: Date(timeIntervalSince1970: expiry)
        )
    }
}
