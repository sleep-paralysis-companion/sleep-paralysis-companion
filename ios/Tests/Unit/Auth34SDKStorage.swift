import Foundation
import Supabase

/// A throwaway SDK namespace. No operation delegates to accepted storage, even for
/// keys unknown to the application. Revocation and promotion compete on one lock.
final class Auth34SDKStorage: AuthLocalStorage, @unchecked Sendable {
    enum Failure: Error {
        case revoked, stale, missing, corrupt, conflict, unusable
    }

    static let key = "synthetic-sdk"
    private let attempt: UUID
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    private var revoked = false
    private var sawLegacy = false

    init(attempt: UUID) {
        self.attempt = attempt
    }

    var disposed: Bool {
        lock.withLock { revoked && values.isEmpty }
    }

    func store(key: String, value: Data) throws {
        try lock.withLock {
            guard !revoked else { throw Failure.revoked }
            if key == "supabase.session" {
                sawLegacy = true
            }
            values[key] = value
        }
    }

    func retrieve(key: String) throws -> Data? {
        try lock.withLock {
            guard !revoked else { throw Failure.revoked }
            return values[key]
        }
    }

    func remove(key: String) throws {
        try lock.withLock {
            guard !revoked else { throw Failure.revoked }
            values[key] = nil
        }
    }

    func revoke() {
        lock.withLock { discard() }
    }

    private func discard() {
        revoked = true
        values.removeAll()
    }

    /// Take the persisted pair once, without SDK migrations. A failed readback
    /// ends this attempt. An unrelated attempt cannot consume or retire it.
    func consume(attempt: UUID, expected: Session) throws -> Session {
        let bytes = try lock.withLock {
            guard attempt == self.attempt else { throw Failure.stale }
            guard !revoked else { throw Failure.revoked }
            defer { discard() }
            guard !sawLegacy else { throw Failure.conflict }
            guard let data = values[Self.key] else { throw Failure.missing }
            return data
        }
        guard let value = try? JSONDecoder().decode(Session.self, from: bytes) else { throw Failure.corrupt }
        guard value == expected else { throw Failure.conflict }
        guard !value.accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !value.refreshToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              value.tokenType.lowercased() == "bearer", !value.isExpired
        else { throw Failure.unusable }
        return value
    }
}
