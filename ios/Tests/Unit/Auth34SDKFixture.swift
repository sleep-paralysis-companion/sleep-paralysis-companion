import Foundation
@testable import SleepParalysisCompanion
import Supabase

enum Auth34SDKFixture {
    static let key = Auth34SDKStorage.key
    static let legacy = "supabase.session"
    static let verifier = key + "-code-verifier"

    static func session(subject: UUID, generation: UUID) throws -> Session {
        try Auth01Markers.sdkSession(
            userID: subject,
            provider: .google,
            accessMarker: "synthetic-access-\(generation)",
            refreshMarker: "synthetic-refresh-\(generation)",
            expiresAt: Date(timeIntervalSince1970: 4_000_000_000)
        )
    }

    enum Failure: Error {
        case invalidRequest, failedWrite, deadline, unexpectedResponse
    }

    static func client(storage: any AuthLocalStorage, script: Auth34SDKScript) throws -> AuthClient {
        guard let url = URL(string: "https://synthetic.invalid/auth/v1") else { throw Failure.invalidRequest }
        return AuthClient(
            url: url,
            storageKey: key,
            localStorage: storage,
            fetch: { try await script.respond(to: $0) },
            autoRefreshToken: false,
            emitLocalSessionAsInitialSession: true
        )
    }

    static func exchange(_ client: AuthClient) async throws -> Session {
        do {
            return try await client.signInWithIdToken(credentials: .init(provider: .google, idToken: "synthetic"))
        } catch {
            throw Failure.unexpectedResponse
        }
    }
}

/// Per-client, one-shot responses. No fall-through to URL loading or shared state.
actor Auth34SDKScript {
    enum Step {
        case exchange(Session)
        case refresh(Session?, Auth34SDKGate? = nil)
        case localLogout

        var path: String {
            switch self {
            case .exchange: "/auth/v1/token?grant_type=id_token"
            case .refresh: "/auth/v1/token?grant_type=refresh_token"
            case .localLogout: "/auth/v1/logout?scope=local"
            }
        }
    }

    private var steps: [Step]
    private var rejected = false

    init(_ steps: [Step]) {
        self.steps = steps
    }

    var complete: Bool {
        steps.isEmpty && !rejected
    }

    func respond(to request: URLRequest) async throws -> (Data, URLResponse) {
        guard let step = steps.first,
              let url = request.url,
              url.absoluteString == "https://synthetic.invalid" + step.path,
              request.httpMethod == "POST"
        else {
            rejected = true
            throw Auth34SDKFixture.Failure.invalidRequest
        }
        steps.removeFirst()
        let data: Data
        let status: Int
        switch step {
        case let .exchange(session):
            data = try AuthClient.Configuration.jsonEncoder.encode(session)
            status = 200
        case let .refresh(session, gate):
            try await gate?.park()
            if let session {
                data = try AuthClient.Configuration.jsonEncoder.encode(session)
                status = 200
            } else {
                data = Data(#"{"error_code":"refresh_token_not_found","message":"expired"}"#.utf8)
                status = 400
            }
        case .localLogout:
            data = Data()
            status = 204
        }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)
        else { throw Auth34SDKFixture.Failure.invalidRequest }
        return (data, response)
    }
}

final class Auth34SDKGate: @unchecked Sendable {
    private let lock = NSLock()
    private var entered = false
    private var released = false

    func park() async throws {
        lock.withLock { entered = true }
        try await wait(for: { self.released })
    }

    func waitForEntry() async throws {
        try await wait(for: { self.entered })
    }

    private func wait(for predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !lock.withLock(predicate) {
            guard ContinuousClock.now < deadline else { throw Auth34SDKFixture.Failure.deadline }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    func release() {
        lock.withLock { released = true }
    }
}

final class Auth34SDKEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var received: [AuthChangeEvent] = []

    func observe(_ event: AuthChangeEvent) {
        lock.withLock { received.append(event) }
    }

    var events: [AuthChangeEvent] {
        lock.withLock { received }
    }
}

final class Auth34SDKFailedWrite: AuthLocalStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var failed = false

    var attempted: Bool {
        lock.withLock { failed }
    }

    func store(key _: String, value _: Data) throws {
        lock.withLock { failed = true }
        throw Auth34SDKFixture.Failure.failedWrite
    }

    func retrieve(key _: String) throws -> Data? {
        nil
    }

    func remove(key _: String) throws {}
}
