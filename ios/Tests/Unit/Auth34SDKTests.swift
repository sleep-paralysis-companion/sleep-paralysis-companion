import Foundation
import Supabase
import XCTest

final class Auth34SDKTests: XCTestCase {
    private typealias Fixture = Auth34SDKFixture

    func testSharedStorageHazard() async throws {
        let first = try Fixture.session(subject: UUID(), generation: UUID())
        let second = try Fixture.session(subject: UUID(), generation: UUID())
        let shared = Auth01InMemoryAuthStorage()
        defer { try? shared.remove(key: Fixture.key) }
        let accepted = try Fixture.client(storage: shared, script: Auth34SDKScript([]))
        let script = Auth34SDKScript([.exchange(second)])
        let candidate = try Fixture.client(storage: shared, script: script)
        try mirrorAuth01SDKSession(first, storage: shared, storageKey: Fixture.key)
        XCTAssertTrue(accepted.currentSession == first)
        _ = try await Fixture.exchange(candidate)
        XCTAssertTrue(accepted.currentSession == second)
        try mirrorAuth01SDKSession(first, storage: shared, storageKey: Fixture.legacy)
        XCTAssertTrue(candidate.currentSession == first)
        XCTAssertTrue(accepted.currentSession == first)
        XCTAssertTrue(try shared.retrieve(key: Fixture.legacy) == nil)
        let complete = await script.complete
        XCTAssertTrue(complete)
    }

    func testFailedPersistenceStillEmitsSuccess() async throws {
        let storage = Auth34SDKFailedWrite()
        let session = try Fixture.session(subject: UUID(), generation: UUID())
        let script = Auth34SDKScript([.exchange(session)])
        let client = try Fixture.client(storage: storage, script: script)
        let events = Auth34SDKEvents()
        let observer = await client.onAuthStateChange { event, _ in events.observe(event) }
        defer { observer.remove() }
        let response = try await Fixture.exchange(client)
        XCTAssertTrue(storage.attempted)
        XCTAssertTrue(response == session)
        XCTAssertTrue(client.currentSession == nil)
        XCTAssertTrue(events.events == [.initialSession, .signedIn])
        let complete = await script.complete
        XCTAssertTrue(complete)
    }
}

extension Auth34SDKTests {
    func testIsolatedExchangeMigrationRefreshAndLocalSignOut() async throws {
        let first = try Fixture.session(subject: UUID(), generation: UUID())
        let other = try Fixture.session(subject: UUID(), generation: UUID())
        let rotated = try Fixture.session(subject: other.user.id, generation: UUID())
        let accepted = Auth34SDKStorage(attempt: UUID())
        let candidate = Auth34SDKStorage(attempt: UUID())
        defer {
            accepted.revoke()
            candidate.revoke()
        }
        let encoder = JSONEncoder()
        let original = try encoder.encode(first)
        let conflicting = try encoder.encode(other)
        let flow = Data([1, 2, 3])
        let protected = [Fixture.key: original, Fixture.legacy: conflicting, Fixture.verifier: flow]
        let owner = try Fixture.client(storage: accepted, script: Auth34SDKScript([]))
        try accepted.store(key: Fixture.key, value: original)
        XCTAssertTrue(owner.currentSession == first)
        for (key, data) in protected {
            try accepted.store(key: key, value: data)
        }
        func checkAccepted() throws {
            for (key, data) in protected {
                XCTAssertTrue(try accepted.retrieve(key: key) == data)
            }
        }

        try candidate.store(key: Fixture.key, value: conflicting)
        try candidate.store(key: Fixture.legacy, value: original)
        let script = Auth34SDKScript([.exchange(other), .refresh(rotated), .localLogout])
        let client = try Fixture.client(storage: candidate, script: script)
        XCTAssertTrue(client.currentSession == first)
        XCTAssertTrue(try candidate.retrieve(key: Fixture.legacy) == nil)
        _ = try client.getOAuthSignInURL(provider: .google)
        XCTAssertTrue(try candidate.retrieve(key: Fixture.verifier) != nil)
        try checkAccepted()

        let result = try await Fixture.exchange(client)
        XCTAssertTrue(result == other && client.currentSession == other)
        try checkAccepted()
        do {
            let refreshed = try await client.refreshSession()
            XCTAssertTrue(refreshed == rotated && client.currentSession == rotated)
            try checkAccepted()
            try await client.signOut(scope: .local)
        } catch {
            throw Fixture.Failure.unexpectedResponse
        }
        XCTAssertTrue(client.currentSession == nil)
        try checkAccepted()
        candidate.revoke()
        XCTAssertTrue(candidate.disposed)
        for key in [Fixture.key, Fixture.legacy, Fixture.verifier, "opaque-future-key"] {
            XCTAssertThrowsError(try candidate.store(key: key, value: conflicting))
            XCTAssertThrowsError(try candidate.retrieve(key: key) == nil)
            XCTAssertThrowsError(try candidate.remove(key: key))
        }
        try checkAccepted()
        let complete = await script.complete
        XCTAssertTrue(complete)
    }

    func testFacadeInitialListenerCannotMigrateAcceptedLegacy() async throws {
        let owner = Auth34SDKStorage(attempt: UUID())
        let candidate = Auth34SDKStorage(attempt: UUID())
        let accepted = try Fixture.session(subject: UUID(), generation: UUID())
        let current = try Fixture.session(subject: UUID(), generation: UUID())
        let network = auth01BlockedSession()
        defer {
            candidate.revoke()
            owner.revoke()
            network.invalidateAndCancel()
        }
        try owner.store(key: Fixture.legacy, value: JSONEncoder().encode(accepted))
        try candidate.store(key: Fixture.key, value: JSONEncoder().encode(current))
        let url = try XCTUnwrap(URL(string: "https://synthetic.invalid"))
        let client = SupabaseClient(
            supabaseURL: url,
            supabaseKey: "synthetic",
            options: .init(
                auth: .init(
                    storage: candidate,
                    storageKey: Fixture.key,
                    autoRefreshToken: false,
                    emitLocalSessionAsInitialSession: true
                ),
                global: .init(session: network)
            )
        )
        let events = Auth34SDKEvents()
        let observer = await client.auth.onAuthStateChange { event, session in
            if session == current {
                events.observe(event)
            }
        }
        defer { observer.remove() }
        XCTAssertTrue(events.events == [.initialSession])
        XCTAssertTrue(client.auth.currentSession == current)
        XCTAssertTrue(try owner.retrieve(key: Fixture.key) == nil)
        XCTAssertTrue(try owner.retrieve(key: Fixture.legacy) != nil)
        XCTAssertEqual(Auth01NetworkBlocker.blockedCount(forHost: "synthetic.invalid"), 0)
    }

    @MainActor
    func testLateRefreshAfterReplacement() async throws {
        for success in [true, false] {
            try await verifyLateRefresh(success: success)
        }
    }

    @MainActor
    private func verifyLateRefresh(success: Bool) async throws {
        let old = try Fixture.session(subject: UUID(), generation: UUID())
        let late = try Fixture.session(subject: old.user.id, generation: UUID())
        let replacement = try Fixture.session(subject: UUID(), generation: UUID())
        let fresh = try Fixture.session(subject: old.user.id, generation: UUID())
        XCTAssertTrue(old.expiresAt == fresh.expiresAt && old.accessToken != fresh.accessToken)
        let slots = Auth34SlotFixture()
        let project = UUID()
        let outgoing = try await accept(old, project: project, slots: slots)
        let attempt = UUID()
        let storage = Auth34SDKStorage(attempt: attempt)
        let gate = Auth34SDKGate()
        defer {
            gate.release()
            storage.revoke()
        }
        try storage.store(key: Fixture.key, value: JSONEncoder().encode(slots.verified(outgoing)))
        let script = Auth34SDKScript([.refresh(success ? late : nil, gate)])
        let client = try Fixture.client(storage: storage, script: script)
        let events = Auth34SDKEvents()
        let observer = await client.onAuthStateChange { event, _ in events.observe(event) }
        defer { observer.remove() }
        let task = Task { try await client.refreshSession() }
        try await gate.waitForEntry()
        storage.revoke()
        task.cancel()
        try slots.retireSDK(outgoing)
        try slots.retireIdentity(outgoing)
        let next = try await accept(replacement, project: project, slots: slots)
        try slots.retireSDK(next)
        try slots.retireIdentity(next)
        let current = try await accept(fresh, project: project, slots: slots)
        XCTAssertTrue(current.principal == outgoing.principal && current.provider == outgoing.provider)
        XCTAssertTrue(current.generation != outgoing.generation)
        let persisted = slots.sdk
        let identity = slots.identity
        gate.release()
        switch await task.result {
        case let .success(value):
            XCTAssertTrue(success && value == late)
            XCTAssertThrowsError(try storage.consume(attempt: attempt, expected: value) == value)
            XCTAssertThrowsError(try slots.installSDK(Auth34Pair(stamp: outgoing, session: value)))
        case let .failure(error):
            XCTAssertTrue(!success && error as? AuthError == .sessionMissing)
            XCTAssertThrowsError(try slots.retireSDK(outgoing))
            XCTAssertThrowsError(try slots.retireIdentity(outgoing))
        }
        XCTAssertTrue(events.events == [.initialSession, success ? .tokenRefreshed : .signedOut])
        XCTAssertThrowsError(try slots.verified(outgoing) == old)
        XCTAssertTrue(storage.disposed)
        XCTAssertTrue(try slots.verified(current) == fresh)
        XCTAssertTrue(slots.sdk == persisted && slots.identity == identity)
        try slots.retireSDK(current)
        try slots.retireIdentity(current)
        let complete = await script.complete
        XCTAssertTrue(complete)
        let reset = await client.onAuthStateChange { _, _ in }
        reset.remove()
    }

    @MainActor
    private func accept(_ session: Session, project: UUID, slots: Auth34SlotFixture) async throws -> Auth34Stamp {
        let attempt = UUID()
        let provisional = Auth34SDKStorage(attempt: attempt)
        defer { provisional.revoke() }
        let script = Auth34SDKScript([.exchange(session)])
        let client = try Fixture.client(storage: provisional, script: script)
        let exchanged = try await Fixture.exchange(client)
        XCTAssertThrowsError(try provisional.consume(attempt: UUID(), expected: exchanged) == exchanged)
        let verified = try provisional.consume(attempt: attempt, expected: exchanged)
        XCTAssertTrue(verified == session && provisional.disposed)
        XCTAssertThrowsError(try provisional.consume(attempt: attempt, expected: exchanged) == exchanged)
        let stamp = Auth34Stamp(
            principal: Auth32Principal(project: project, subject: session.user.id),
            provider: .google,
            generation: UUID()
        )
        let pair = Auth34Pair(stamp: stamp, session: verified)
        try slots.installSDK(pair)
        try slots.accept(pair)
        XCTAssertTrue(try slots.verified(stamp) == session)
        let reset = await client.onAuthStateChange { _, _ in }
        reset.remove()
        return stamp
    }

    func testReadbackRejectsIncompleteSubstitutedAndMigratedPairs() throws {
        let expected = try Fixture.session(subject: UUID(), generation: UUID())
        let rotated = try Fixture.session(subject: expected.user.id, generation: UUID())
        var expired = expected
        expired.expiresAt = 1
        var blank = expected
        blank.refreshToken = ""
        let encoder = JSONEncoder()
        func reject(_ data: Data?, _ session: Session, _ failure: Auth34SDKStorage.Failure) throws {
            let attempt = UUID()
            let storage = Auth34SDKStorage(attempt: attempt)
            if let data {
                try storage.store(key: Fixture.key, value: data)
            }
            XCTAssertThrowsError(try storage.consume(attempt: attempt, expected: session) == session) { error in
                XCTAssertTrue(error as? Auth34SDKStorage.Failure == failure)
            }
            XCTAssertTrue(storage.disposed)
        }
        try reject(nil, expected, .missing)
        try reject(Data(), expected, .corrupt)
        try reject(encoder.encode(rotated), expected, .conflict)
        try reject(encoder.encode(expired), expired, .unusable)
        try reject(encoder.encode(blank), blank, .unusable)
        let attempt = UUID()
        let storage = Auth34SDKStorage(attempt: attempt)
        try storage.store(key: Fixture.legacy, value: encoder.encode(expected))
        let client = try Fixture.client(storage: storage, script: Auth34SDKScript([]))
        XCTAssertTrue(client.currentSession == expected)
        XCTAssertThrowsError(try storage.consume(attempt: attempt, expected: expected) == expected)
        XCTAssertTrue(storage.disposed)
    }
}
