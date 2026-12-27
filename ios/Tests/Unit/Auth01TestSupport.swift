import Foundation
@testable import SleepParalysisCompanion
import Supabase
import XCTest

/// AUTH-0-1 shared test-only doubles and fixtures.
///
/// Nothing in this file ships in production. All accounts are synthetic,
/// all storage is in-memory, and all network access is blocked at the
/// `URLSession` layer. Token markers are opaque labels used only for
/// boolean ownership comparisons; assertions never print token material.
enum Auth01Markers {
    static let accessA = "auth01-synthetic-access-A"
    static let refreshA = "auth01-synthetic-refresh-A"
    static let accessB = "auth01-synthetic-access-B"
    static let refreshB = "auth01-synthetic-refresh-B"

    static func sdkSession(
        userID: UUID,
        provider _: AuthenticationProvider,
        accessMarker: String,
        refreshMarker: String,
        expiresAt: Date
    ) throws -> Session {
        let json = """
        {
            "access_token": "\(accessMarker)",
            "token_type": "bearer",
            "expires_in": 3600,
            "expires_at": \(Int(expiresAt.timeIntervalSince1970)),
            "refresh_token": "\(refreshMarker)",
            "user": {
                "id": "\(userID.uuidString.lowercased())",
                "aud": "authenticated",
                "role": "authenticated",
                "email": "user@example.com",
                "app_metadata": {},
                "user_metadata": {},
                "created_at": "2026-01-01T00:00:00Z",
                "updated_at": "2026-01-01T00:00:00Z"
            }
        }
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Session.self, from: Data(json.utf8))
    }
}

/// Test-only in-memory implementation of the pinned SDK's
/// `AuthLocalStorage` protocol. One instance represents one device's
/// persistent SDK session storage across a simulated relaunch.
final class Auth01InMemoryAuthStorage: AuthLocalStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]

    func store(key: String, value: Data) throws {
        lock.lock()
        defer { lock.unlock() }
        values[key] = value
    }

    func retrieve(key: String) throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return values[key]
    }

    func remove(key: String) throws {
        lock.lock()
        defer { lock.unlock() }
        values.removeValue(forKey: key)
    }

    var storedKeys: [String] {
        lock.lock()
        defer { lock.unlock() }
        return Array(values.keys)
    }
}

/// Privacy-safe authorization classification for one blocked request
/// (AUTH-1B.2). Only the classification is stored — never tokens, headers,
/// bodies, or identifiers. A test registers the opaque expected/unrelated
/// markers for its fixture host; anything else stays `.other`/`.absent`.
nonisolated enum Auth01BlockedAuthKind: String, Sendable, Equatable {
    case expected
    case unrelated
    case absent
    case other
}

/// Test-only network blockade. Every request the SDK attempts is recorded
/// (URL host plus the privacy-safe authorization classification, no bodies,
/// headers, or tokens) and then failed, so tests prove which credential
/// actually authorized each attempt instead of merely hoping the host is
/// offline.
final class Auth01NetworkBlocker: URLProtocol {
    private final class Log: @unchecked Sendable {
        let lock = NSLock()
        var blockedHosts: [String] = []
        var authKinds: [String: [Auth01BlockedAuthKind]] = [:]
        var expectations: [String: (expected: String, unrelated: String)] = [:]
    }

    private static let log = Log()

    static func reset() {
        log.lock.lock()
        defer { log.lock.unlock() }
        log.blockedHosts = []
        log.authKinds = [:]
    }

    /// Registers the opaque bearer markers a fixture expects to observe on
    /// its own host. Stored in memory only, never logged or printed.
    static func expect(host: String, expectedToken: String, unrelatedToken: String) {
        log.lock.lock()
        defer { log.lock.unlock() }
        log.expectations[host] = (expected: expectedToken, unrelated: unrelatedToken)
    }

    static var blockedRequestCount: Int {
        log.lock.lock()
        defer { log.lock.unlock() }
        return log.blockedHosts.count
    }

    static var blockedHostsSnapshot: [String] {
        log.lock.lock()
        defer { log.lock.unlock() }
        return log.blockedHosts
    }

    /// Per-fixture attribution: each harness uses a unique SDK host, so a
    /// blocked request is credited only to the fixture that made it.
    static func blockedCount(forHost host: String) -> Int {
        log.lock.lock()
        defer { log.lock.unlock() }
        return log.blockedHosts.count { $0 == host }
    }

    /// Privacy-safe authorization classifications for one fixture host, in
    /// arrival order.
    static func authKinds(forHost host: String) -> [Auth01BlockedAuthKind] {
        log.lock.lock()
        defer { log.lock.unlock() }
        return log.authKinds[host] ?? []
    }

    override static func canInit(with _: URLRequest) -> Bool {
        true
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        if let host = request.url?.host {
            let header = request.value(forHTTPHeaderField: "Authorization")
            Auth01NetworkBlocker.log.lock.lock()
            Auth01NetworkBlocker.log.blockedHosts.append(host)
            Auth01NetworkBlocker.log.authKinds[host, default: []].append(
                Auth01NetworkBlocker.classify(header: header, host: host)
            )
            Auth01NetworkBlocker.log.lock.unlock()
        }
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }

    override func stopLoading() {}

    private static func classify(header: String?, host: String) -> Auth01BlockedAuthKind {
        guard let header else { return .absent }
        guard let expectation = log.expectations[host] else { return .other }
        if header == "Bearer \(expectation.expected)" {
            return .expected
        }
        if header == "Bearer \(expectation.unrelated)" {
            return .unrelated
        }
        return .other
    }
}

func auth01BlockedSession() -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [Auth01NetworkBlocker.self]
    return URLSession(configuration: configuration)
}

/// Blocked transport as a PostgREST fetch handler (AUTH-1C prerequisite
/// B): requests run through the same blocker classification as the SDK
/// session transport, so tests observe the actual final credential the
/// production per-operation client dispatch carries.
func auth01BlockedFetch() -> PostgrestClient.FetchHandler {
    { request in
        try await auth01BlockedSession().data(for: request)
    }
}

/// Synthetic PostgREST fetch handler: records the privacy-safe
/// authorization classification of each request it receives, then
/// replies with the scripted status/body. Used to verify request parity
/// and result handling of the production transport wiring locally.
///
/// AUTH-2.1 adds wire observation plus an opt-in acknowledgment echo:
/// with `echoRequestInAcknowledgment`, a decodable mutation request gets
/// an acknowledgment consistent with that request (its own idempotency
/// key, entity ID, and revision) instead of the fixed body, so a test can
/// prove the exact pending operation was replayed — not merely that some
/// request under the right credential succeeded.
final class Auth01ScriptedRPCFetch: @unchecked Sendable {
    private let lock = NSLock()
    private var storedKinds: [Auth01BlockedAuthKind] = []
    private var storedPaths: [String] = []
    private var storedMethods: [String] = []
    private var storedRequests: [Auth01ObservedRPCRequest] = []
    var statusCode: Int
    var body: Data
    var echoRequestInAcknowledgment = false

    init(statusCode: Int, body: Data) {
        self.statusCode = statusCode
        self.body = body
    }

    var requestCount: Int {
        lock.withLock { storedKinds.count }
    }

    var kinds: [Auth01BlockedAuthKind] {
        lock.withLock { storedKinds }
    }

    var paths: [String] {
        lock.withLock { storedPaths }
    }

    var methods: [String] {
        lock.withLock { storedMethods }
    }

    var observedRequests: [Auth01ObservedRPCRequest] {
        lock.withLock { storedRequests }
    }

    func setResponse(statusCode: Int, body: Data) {
        lock.withLock {
            self.statusCode = statusCode
            self.body = body
        }
    }

    var handler: PostgrestClient.FetchHandler {
        { [self] request in
            let header = request.value(forHTTPHeaderField: "Authorization")
            let kind: Auth01BlockedAuthKind = switch header {
            case "Bearer \(Auth01Markers.accessA)", "Bearer auth01-synthetic-access-A-rotated": .expected
            case "Bearer \(Auth01Markers.accessB)": .unrelated
            case nil: .absent
            default: .other
            }
            let observed = Self.decodeRequest(request.httpBody)
            let (status, data) = lock.withLock { () -> (Int, Data) in
                storedKinds.append(kind)
                storedPaths.append(request.url?.path ?? "")
                storedMethods.append(request.httpMethod ?? "")
                if let observed {
                    storedRequests.append(observed)
                }
                if echoRequestInAcknowledgment, let observed {
                    return (statusCode, Self.acknowledgment(for: observed))
                }
                return (statusCode, body)
            }
            let response = HTTPURLResponse(
                url: request.url ?? URL(filePath: "/"),
                statusCode: status,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )
            return (data, response ?? URLResponse())
        }
    }
}

/// Builds a real `SupabaseClient` backed by test-only seams:
/// - isolated in-memory SDK session storage under a unique storage key,
/// - automatic token refresh disabled,
/// - every network request recorded and failed.
///
/// Returns the client alongside the storage so tests can seed or inspect
/// the SDK session exactly as the pinned SDK serializes it.
func makeAuth01IsolatedClient(
    storageKey: String,
    storage: Auth01InMemoryAuthStorage = Auth01InMemoryAuthStorage(),
    host: String = "example.supabase.co"
) -> (SupabaseClient, Auth01InMemoryAuthStorage) {
    let options = SupabaseClientOptions(
        auth: SupabaseClientOptions.AuthOptions(
            storage: storage,
            storageKey: storageKey,
            autoRefreshToken: false,
            emitLocalSessionAsInitialSession: true
        ),
        global: SupabaseClientOptions.GlobalOptions(session: auth01BlockedSession())
    )
    guard let supabaseURL = URL(string: "https://\(host)") else {
        preconditionFailure("Invalid test fixture host.")
    }
    let client = SupabaseClient(
        supabaseURL: supabaseURL,
        supabaseKey: "test-anon-key",
        options: options
    )
    return (client, storage)
}

/// Seed descriptor for one synthetic SDK session.
struct Auth01SDKSessionSeed {
    let storage: Auth01InMemoryAuthStorage
    let storageKey: String
    let userID: UUID
    let provider: AuthenticationProvider
    let accessMarker: String
    let refreshMarker: String
    let expiresAt: Date
}

/// Mirrors one successful provider result into isolated SDK storage using
/// the pinned SDK's own serialization — what the real SDK does during an
/// exchange. Scripted or parked material alone leaves the SDK empty, which
/// no longer authorizes publication (AUTH-1B.2); stage every successful
/// result through this helper so the doubles stay faithful.
func mirrorAuth01SDKSession(
    _ session: Session,
    storage: Auth01InMemoryAuthStorage,
    storageKey: String
) throws {
    try storage.store(key: storageKey, value: JSONEncoder().encode(session))
}

/// Seeds one SDK session using the pinned SDK's own serialization
/// (`JSONEncoder().encode(session)` under the configured storage key),
/// which is exactly what `SessionStorage.live` reads back.
func seedAuth01SDKSession(_ seed: Auth01SDKSessionSeed) throws {
    let session = try Auth01Markers.sdkSession(
        userID: seed.userID,
        provider: seed.provider,
        accessMarker: seed.accessMarker,
        refreshMarker: seed.refreshMarker,
        expiresAt: seed.expiresAt
    )
    try seed.storage.store(key: seed.storageKey, value: JSONEncoder().encode(session))
}

/// Deterministic controllable OAuth provider stand-in. Each interactive
/// attempt parks on a gate until the test settles it, so the test can
/// observe the outstanding attempt, perform an intervening lifecycle
/// transition, and only then release the provider result.
///
/// No sleeps, no unbounded continuations: every parked attempt is resumed
/// exactly once, and any attempt still parked at test teardown is failed
/// closed instead of leaking a suspended task.
final class Auth01GatedAuthenticator: SupabaseOAuthAuthenticating, @unchecked Sendable {
    private struct ParkedAttempt {
        let id: Int
        let continuation: CheckedContinuation<Session, any Error>
    }

    private struct State {
        var attemptCount = 0
        var lastProvider: AuthenticationProvider?
        var parked: [ParkedAttempt] = []
        var staged: [Result<Session, any Error>] = []
        var events: [String] = []
    }

    private let queue = DispatchQueue(label: "app.sleepcompanion.test.Auth01GatedAuthenticator")
    private var state = State()

    var startedAttemptCount: Int {
        queue.sync { state.attemptCount }
    }

    var outstandingAttemptCount: Int {
        queue.sync { state.parked.count }
    }

    var lastProviderPassed: AuthenticationProvider? {
        queue.sync { state.lastProvider }
    }

    /// Deterministic event log (attempt IDs only, no credential material):
    /// `parked-<id>` when an attempt suspends, `settled-next-<id>` /
    /// `settled-newest-<id>` when the test releases an attempt. This lets a
    /// test prove the genuine release order instead of trusting its own
    /// call sequence.
    var recordedEvents: [String] {
        queue.sync { state.events }
    }

    /// Attempt IDs currently outstanding, oldest first.
    var outstandingAttemptIDs: [Int] {
        queue.sync { state.parked.map(\.id) }
    }

    /// Pre-stage results consumed in order by attempts that arrive later.
    func stage(_ results: Result<Session, any Error>...) {
        queue.sync { state.staged.append(contentsOf: results) }
    }

    func signInWithOAuth(provider: AuthenticationProvider) async throws -> Session {
        let attempt: (id: Int, staged: Result<Session, any Error>?) = queue.sync {
            state.attemptCount += 1
            state.lastProvider = provider
            let staged = state.staged.isEmpty ? nil : state.staged.removeFirst()
            return (id: state.attemptCount, staged: staged)
        }
        if let stagedResult = attempt.staged {
            return try stagedResult.get()
        }
        return try await withCheckedThrowingContinuation { continuation in
            queue.sync {
                state.parked.append(ParkedAttempt(id: attempt.id, continuation: continuation))
                state.events.append("parked-\(attempt.id)")
            }
        }
    }

    /// Resumes the oldest parked attempt. Fails the test when none is parked.
    func settleNext(with result: Result<Session, any Error>, file: StaticString = #filePath, line: UInt = #line) {
        let parked = queue.sync { () -> ParkedAttempt? in
            guard !state.parked.isEmpty else { return nil }
            let attempt = state.parked.removeFirst()
            state.events.append("settled-next-\(attempt.id)")
            return attempt
        }
        guard let parked else {
            XCTFail("No parked OAuth attempt to settle.", file: file, line: line)
            return
        }
        parked.continuation.resume(with: result)
    }

    /// Resumes the newest parked attempt, enabling explicit reverse-order
    /// completion. Production code assigns no attempt ownership, so the
    /// caller decides the order; the test documents whichever order it chose.
    func settleNewest(with result: Result<Session, any Error>, file: StaticString = #filePath, line: UInt = #line) {
        let parked = queue.sync { () -> ParkedAttempt? in
            guard !state.parked.isEmpty else { return nil }
            let attempt = state.parked.removeLast()
            state.events.append("settled-newest-\(attempt.id)")
            return attempt
        }
        guard let parked else {
            XCTFail("No parked OAuth attempt to settle.", file: file, line: line)
            return
        }
        parked.continuation.resume(with: result)
    }

    /// Fails every still-parked attempt so no task outlives the test.
    func failAllParked() {
        let parked = queue.sync { () -> [ParkedAttempt] in
            let copy = state.parked
            state.parked = []
            for attempt in copy {
                state.events.append("failed-all-\(attempt.id)")
            }
            return copy
        }
        for attempt in parked {
            attempt.continuation.resume(throwing: AuthenticationError.cancelled as any Error)
        }
    }
}

/// Persistence-aware provider stand-in (AUTH-1B): mirrors what the real
/// SDK does during an exchange — the session is written to isolated SDK
/// storage *before* the result is returned — so tests prove the app's
/// acceptance decision, not a scripted empty SDK. Markers only; nothing
/// prints token material.
final class Auth01PersistenceMirroringAuthenticator: SupabaseOAuthAuthenticating, @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.sleepcompanion.test.Auth01PersistenceMirroringAuthenticator")
    private var behavior: Result<Session, any Error>
    private let storage: Auth01InMemoryAuthStorage
    private let storageKey: String

    init(storage: Auth01InMemoryAuthStorage, storageKey: String, behavior: Result<Session, any Error>) {
        self.storage = storage
        self.storageKey = storageKey
        self.behavior = behavior
    }

    func setBehavior(_ behavior: Result<Session, any Error>) {
        queue.sync { self.behavior = behavior }
    }

    func signInWithOAuth(provider _: AuthenticationProvider) async throws -> Session {
        let current = queue.sync { behavior }
        let session = try current.get()
        try storage.store(key: storageKey, value: JSONEncoder().encode(session))
        return session
    }
}

/// Deterministic park point for boundary tests (AUTH-1B.2): the production
/// path suspends after its guard but before the guarded effect, so the test
/// can swap shared state and release the same in-flight operation. Bounded
/// entry wait, no sleeps on success.
final class Auth01ParkGate: @unchecked Sendable {
    private let lock = NSLock()
    private var entries = 0
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false

    var entryCount: Int {
        lock.withLock { entries }
    }

    func park() async {
        let shouldSuspend = lock.withLock { () -> Bool in
            entries += 1
            return !released
        }
        guard shouldSuspend else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.withLock { self.continuation = continuation }
        }
    }

    func release() {
        let pending = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            released = true
            let next = continuation
            continuation = nil
            return next
        }
        pending?.resume()
    }
}

/// Recording analytics double: identifiers only, no event payloads.
final class Auth01RecordingAnalytics: UsageAnalyticsRecording, @unchecked Sendable {
    private let lock = NSLock()
    private var identified: [UUID?] = []

    var identifiedUserIDs: [UUID?] {
        lock.withLock { identified }
    }

    func identify(userID: UUID?) {
        lock.withLock { identified.append(userID) }
    }

    func track(_: UsageAnalyticsEvent, parameters _: [String: String]) {}
}

/// Privacy-safe recording fake for `RemoteMutationGateway`.
///
/// Records only identifiers (authenticated owner, payload owner, entity
/// type, revision) and enforces the same owner-pairing guard as the
/// production gateway: a request whose authenticated user differs from the
/// payload owner is rejected with `.authorization` and never acknowledged.
/// Credential material is not observable through this boundary, so this
/// fake proves owner pairing at the identifier level only.
/// One observed outbound attempt: identifiers only, no credentials.
struct Auth01GatewayCall {
    let authenticatedUserID: UUID
    let payloadOwner: UUID
    let entityType: String
    let revision: Int64
}

/// Shared context for a completed sign-out-then-reject flow.
struct Auth01RejectFlow {
    let harness: Auth01Harness
    let profileID: UUID
    let model: AppModel
}

final class Auth01RecordingGateway: RemoteMutationGateway, @unchecked Sendable {
    private let lock = NSLock()
    private var storedCalls: [Auth01GatewayCall] = []
    private var storedEvents: [String] = []

    var calls: [Auth01GatewayCall] {
        get async { lock.withLock { storedCalls } }
    }

    var events: [String] {
        get async { lock.withLock { storedEvents } }
    }

    var callCount: Int {
        get async { lock.withLock { storedCalls.count } }
    }

    func apply(_ request: RemoteMutationRequest) async throws -> RemoteMutationAcknowledgment {
        let payloadOwner: UUID = switch request.payload {
        case let .profile(dto):
            dto.ownerUserID
        case let .settings(dto):
            dto.ownerUserID
        case let .alarm(dto):
            dto.ownerUserID
        case let .checkIn(dto):
            dto.ownerUserID
        case let .persona(dto):
            dto.ownerUserID
        case let .tombstone(dto):
            dto.ownerUserID
        }
        lock.withLock {
            storedCalls.append(Auth01GatewayCall(
                authenticatedUserID: request.authenticatedUserID,
                payloadOwner: payloadOwner,
                entityType: String(describing: request.operation.entityType),
                revision: request.operation.localRevision
            ))
        }
        guard request.authenticatedUserID == payloadOwner else {
            lock.withLock { storedEvents.append("rejected-authorization") }
            throw RemoteMutationError.authorization
        }
        lock.withLock { storedEvents.append("acknowledged") }
        return RemoteMutationAcknowledgment(
            idempotencyKey: request.operation.idempotencyKey,
            entityID: request.operation.entityID,
            acceptedRevision: request.operation.localRevision,
            serverMutationID: UUID(),
            acknowledgedAt: nil,
            purgeAfter: nil
        )
    }
}

/// Shared harness bundle for AUTH-0-1 tests. Mirrors the AUTH-0 harness but
/// routes the service through an isolated SDK client (in-memory session
/// storage, unique storage key, disabled auto-refresh, blocked network).
struct Auth01Harness {
    let namespace: String
    let keychain: LockedKeychain
    let sessionStore: KeychainSessionStore
    let service: SupabaseOAuthSessionService
    let store: IntegratedPhase1Store
    let client: SupabaseClient
    let sdkStorage: Auth01InMemoryAuthStorage
    let sdkStorageKey: String
    let sdkHost: String

    /// Blocked requests attributable to this fixture's SDK client only.
    var blockedRequestCount: Int {
        Auth01NetworkBlocker.blockedCount(forHost: sdkHost)
    }
}

func makeAuth01Harness(
    authenticator: any SupabaseOAuthAuthenticating,
    refresher: (any SupabaseAuthRefreshing)? = nil,
    remote: (any RemoteMutationGateway)? = nil,
    now: Date = Date(timeIntervalSince1970: 1_753_660_800)
) -> Auth01Harness {
    let keychain = LockedKeychain()
    let sessionStore = KeychainSessionStore(keychain: keychain)
    let namespace = "test-auth01-\(UUID().uuidString)"
    let sdkStorageKey = "auth01-sdk-\(namespace)"
    let sdkHost = "fixture-\(UUID().uuidString.lowercased()).example"
    let (client, sdkStorage) = makeAuth01IsolatedClient(storageKey: sdkStorageKey, host: sdkHost)
    let service = SupabaseOAuthSessionService(
        client: client,
        sessionStore: sessionStore,
        authRefresher: refresher,
        oauthAuthenticator: authenticator,
        logger: NoOpPrivacySafeLogger(),
        clock: FixedClock(value: now)
    )
    let store = IntegratedPhase1Store(
        location: LocalStoreLocation(namespace: namespace),
        preferences: AccountBoundPreferencesStore(keychain: LockedKeychain()),
        remote: remote
    )
    return Auth01Harness(
        namespace: namespace,
        keychain: keychain,
        sessionStore: sessionStore,
        service: service,
        store: store,
        client: client,
        sdkStorage: sdkStorage,
        sdkStorageKey: sdkStorageKey,
        sdkHost: sdkHost
    )
}

func auth01DatabasePath(namespace: String) throws -> String {
    try LocalStoreLocation(namespace: namespace).databaseURL().path
}

func auth01CompleteOnboarding(
    harness: Auth01Harness,
    profileID: UUID,
    userID: UUID,
    now: Date = Date(timeIntervalSince1970: 1_753_660_800)
) async throws {
    try await harness.store.saveDraft(QuestionnaireDraft(
        id: UUID(),
        profileID: profileID,
        accountUserID: userID,
        episodeFrequency: .weekly,
        postEpisodeFeeling: .awakeScared,
        calmingPersonContext: .alone,
        createdAt: now,
        updatedAt: now
    ))
    _ = try await harness.store.completeQuestionnaire(profileID: profileID, userID: userID)
    var schedule = SleepSchedule.defaultValue
    schedule.isEnabled = false
    _ = try await harness.store.saveSchedule(schedule, profileID: profileID, userID: userID)
}

func auth01Sentinel(
    profileID: UUID,
    now: Date = Date(timeIntervalSince1970: 1_753_660_800)
) -> SubmittedCheckIn {
    SubmittedCheckIn(
        id: UUID(),
        profileID: profileID,
        reportedForLocalDate: "2026-07-27",
        reportedTimezoneID: "Asia/Calcutta",
        occurrence: .yes,
        perceivedIntensity: nil,
        presentState: .fineNow,
        spcOutcome: .calmer,
        postEpisodeSupport: .calmingAudio,
        sleepHelpOutcome: nil,
        note: "auth01-sentinel",
        createdAt: now,
        updatedAt: now,
        revision: 1,
        deletedAt: nil
    )
}

/// Bounded absence assertion: polls briefly so a late-arriving call can
/// still fail the test, without sleeping a fixed duration on the green path.
func auth01AssertNoGatewayTraffic(
    _ gateway: Auth01RecordingGateway,
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    for _ in 0 ..< 50 {
        if await gateway.callCount > 0 {
            break
        }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    let count = await gateway.callCount
    XCTAssertEqual(count, 0, "Rejected activation must not contact the remote gateway.", file: file, line: line)
}
