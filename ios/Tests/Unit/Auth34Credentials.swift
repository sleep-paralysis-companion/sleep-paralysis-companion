import CryptoKit
import Foundation
import Supabase

nonisolated enum Auth34Failure: Error, Equatable {
    case locked, missing, corrupt, conflict, denied, busy, interrupted, expired
}

nonisolated enum Auth34Provider {
    case apple, google
}

nonisolated struct Auth34Stamp: Equatable {
    let principal: Auth32Principal
    let provider: Auth34Provider
    let generation: UUID
}

nonisolated struct Auth34Identity: Equatable {
    let stamp: Auth34Stamp
    let expiry: TimeInterval
    /// Private accepted slot only. No credential evidence belongs in a transition receipt.
    private let witness: Data

    init(
        _ stamp: Auth34Stamp,
        session: Session,
        now: TimeInterval = Date().timeIntervalSince1970,
        requireFresh: Bool = true
    ) throws {
        guard session.user.id == stamp.principal.subject else { throw Auth34Failure.conflict }
        guard !session.accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !session.refreshToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              session.tokenType.lowercased() == "bearer" else { throw Auth34Failure.corrupt }
        guard !requireFresh || session.expiresAt > now else { throw Auth34Failure.expired }
        self.stamp = stamp
        expiry = session.expiresAt
        witness = try Data(SHA256.hash(data: JSONEncoder().encode([session.accessToken, session.refreshToken])))
    }
}

nonisolated struct Auth34Pair: Equatable {
    let stamp: Auth34Stamp
    let session: Session
}

/// Synthetic protected slots. The storage owner serializes comparisons and mutation.
/// Faults are supplied by a separate fixture implementation of the storage interface.
@MainActor
protocol Auth34Slots: AnyObject {
    var now: TimeInterval { get }
    func readSDK() throws -> Auth34Pair?
    func readIdentity() throws -> Auth34Identity?
    func readPin() throws -> Auth34Identity?
    func clearPin() throws
    func replaceSDK(_ pair: Auth34Pair?) throws
    func replaceIdentity(_ identity: Auth34Identity?) throws
    func checkProtection() throws
}

extension Auth34Slots {
    func requireEmpty() throws {
        try checkProtection()
        guard try readSDK() == nil, try readIdentity() == nil,
              try readPin() == nil else { throw Auth34Failure.conflict }
    }

    func installSDK(_ pair: Auth34Pair) throws {
        try requireEmpty()
        _ = try Auth34Identity(pair.stamp, session: pair.session, now: now)
        try replaceSDK(pair)
        guard try readSDK() == pair else { throw Auth34Failure.conflict }
    }

    func accept(_ pair: Auth34Pair) throws {
        try checkProtection()
        guard try readSDK() == pair, try readIdentity() == nil,
              try readPin() == Auth34Identity(pair.stamp, session: pair.session, now: now)
        else { throw Auth34Failure.conflict }
        try replaceIdentity(Auth34Identity(pair.stamp, session: pair.session, now: now))
        guard try verified(pair.stamp) == pair.session else { throw Auth34Failure.conflict }
    }

    func matching(_ stamp: Auth34Stamp) throws -> Session {
        try checkProtection()
        guard let pair = try readSDK(), let identity = try readIdentity(), let pin = try readPin() else {
            throw Auth34Failure.missing
        }
        guard pair.stamp == stamp, identity == pin,
              try pin == Auth34Identity(stamp, session: pair.session, now: now, requireFresh: false)
        else {
            throw Auth34Failure.conflict
        }
        return pair.session
    }

    func verified(_ stamp: Auth34Stamp) throws -> Session {
        let session = try matching(stamp)
        guard session.expiresAt > now else { throw Auth34Failure.expired }
        return session
    }

    /// Only after an exact closing intent. Each missing slot can represent a lost delete receipt.
    func retireSDK(_ stamp: Auth34Stamp) throws {
        try checkProtection()
        let identity = try readIdentity()
        let pin = try readPin()
        guard identity == nil || identity?.stamp == stamp,
              pin == nil || pin?.stamp == stamp else { throw Auth34Failure.conflict }
        if let pair = try readSDK() {
            guard pair.stamp == stamp else { throw Auth34Failure.conflict }
            guard let pin, identity == nil || identity == pin,
                  try pin == Auth34Identity(stamp, session: pair.session, now: now, requireFresh: false)
            else { throw Auth34Failure.conflict }
            try replaceSDK(nil)
        }
        guard try readSDK() == nil else { throw Auth34Failure.conflict }
    }

    func retireIdentity(_ stamp: Auth34Stamp) throws {
        try checkProtection()
        guard try readSDK() == nil else { throw Auth34Failure.conflict }
        let pin = try readPin()
        if let identity = try readIdentity() {
            guard identity.stamp == stamp, identity == pin else { throw Auth34Failure.conflict }
            try replaceIdentity(nil)
        }
        guard pin == nil || pin?.stamp == stamp else { throw Auth34Failure.conflict }
        guard try readIdentity() == nil else { throw Auth34Failure.conflict }
        try clearPin()
        try requireEmpty()
    }
}
