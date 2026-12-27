import Foundation
@testable import SleepParalysisCompanion
import Supabase
import XCTest

/// AUTH-1C prerequisite B: the mutation credential is bound to the
/// operation at dispatch. Exercises the production executor wiring
/// (per-operation PostgREST client, verified credential header, pinned
/// encoder/decoder) against synthetic and blocked transports. Only
/// boolean credential classifications are recorded; no token material,
/// headers, or bodies are printed.
final class Auth011BoundTransportTests: XCTestCase {
    private let fixedNow = Date(timeIntervalSince1970: 1_753_660_800)
    private let userA = UUID(
        uuid: (0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0x4A, 0xAA, 0x8A, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA)
    )
    private let userB = UUID(
        uuid: (0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0x4B, 0xBB, 0x8B, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB, 0xBB)
    )
    private let sdkExpiresAt = Date(timeIntervalSince1970: 2_000_000_000)
    private let rotatedAccessA = Auth01Markers.accessA + "-rotated"

    private func seedSDK(_ harness: Auth01Harness, userID: UUID, accessMarker: String? = nil) throws {
        let isA = userID == userA
        try seedAuth01SDKSession(Auth01SDKSessionSeed(
            storage: harness.sdkStorage,
            storageKey: harness.sdkStorageKey,
            userID: userID,
            provider: .google,
            accessMarker: accessMarker ?? (isA ? Auth01Markers.accessA : Auth01Markers.accessB),
            refreshMarker: isA ? Auth01Markers.refreshA : Auth01Markers.refreshB,
            expiresAt: sdkExpiresAt
        ))
    }

    private func parameters(owner: UUID) -> RemoteMutationRPCParameters {
        RemoteMutationRPCParameters(
            receiptID: UUID(),
            idempotencyKey: UUID(),
            entityType: "submitted_checkins",
            entityID: UUID(),
            operation: "upsert",
            baseRevision: 0,
            entityRevision: 1,
            payload: .checkIn(RemoteCheckInDTO(
                id: UUID(),
                ownerUserID: owner,
                reportedForLocalDate: "2026-07-27",
                reportedTimezoneID: "Asia/Calcutta",
                occurrence: "yes",
                perceivedIntensity: nil,
                presentState: "fine_now",
                note: nil,
                createdAt: fixedNow,
                updatedAt: fixedNow,
                revision: 1,
                deletedAt: nil
            ))
        )
    }

    private func successBody() -> Data {
        Data("""
        [{"server_mutation_id":"11111111-1111-4111-8111-111111111111",\
        "accepted_revision":1,"acknowledged_at":null,"purge_after":null}]
        """.utf8)
    }

    private struct BoundExecutorRunner: @unchecked Sendable {
        let executor: SupabaseRemoteMutationRPCExecutor
        let parameters: RemoteMutationRPCParameters

        func run() async throws -> RemoteMutationRPCResult {
            try await executor.execute(parameters)
        }
    }

    private func makeHarness() -> Auth01Harness {
        makeAuth01Harness(
            authenticator: ScriptedSupabaseOAuthAuthenticator(behavior: .failure(AuthenticationError.cancelled)),
            now: fixedNow
        )
    }

    /// Success parity: the bound client posts the RPC to the rest
    /// endpoint with A's credential and decodes the result.
    func testBoundTransportSuccessUsesExpectedCredential() async throws {
        let harness = makeHarness()
        try seedSDK(harness, userID: userA)
        let fetch = Auth01ScriptedRPCFetch(statusCode: 200, body: successBody())
        let executor = SupabaseRemoteMutationRPCExecutor(
            client: harness.client,
            transport: fetch.handler
        )
        let result = try await executor.execute(parameters(owner: userA))
        XCTAssertEqual(result.acceptedRevision, 1)
        XCTAssertEqual(fetch.kinds, [.expected])
        XCTAssertEqual(fetch.methods, ["POST"])
        XCTAssertTrue(fetch.paths.first?.contains("/rest/v1/rpc/apply_sync_mutation") == true)
    }

    /// Server rejection propagates as the pinned PostgREST error, still
    /// under A's bound credential.
    func testBoundTransportRejectionPropagates() async throws {
        let harness = makeHarness()
        try seedSDK(harness, userID: userA)
        let body = Data(#"{"code":"42501","message":"rejected","details":null,"hint":null}"#.utf8)
        let fetch = Auth01ScriptedRPCFetch(statusCode: 400, body: body)
        let executor = SupabaseRemoteMutationRPCExecutor(
            client: harness.client,
            transport: fetch.handler
        )
        do {
            _ = try await executor.execute(parameters(owner: userA))
            XCTFail("A rejected RPC must propagate an error")
        } catch {
            XCTAssertTrue(error is PostgrestError)
        }
        XCTAssertEqual(fetch.kinds, [.expected])
    }

    /// Malformed success data fails decoding instead of being accepted.
    func testBoundTransportDecodingFailurePropagates() async throws {
        let harness = makeHarness()
        try seedSDK(harness, userID: userA)
        let fetch = Auth01ScriptedRPCFetch(statusCode: 200, body: Data("not-json".utf8))
        let executor = SupabaseRemoteMutationRPCExecutor(
            client: harness.client,
            transport: fetch.handler
        )
        do {
            _ = try await executor.execute(parameters(owner: userA))
            XCTFail("Malformed RPC data must not be accepted")
        } catch {
            XCTAssertFalse(error is RemoteMutationError)
        }
        XCTAssertEqual(fetch.kinds, [.expected])
    }

    /// Token rotation settling after the final preflight but before
    /// credential selection: zero sends, authentication pause. The next
    /// call (the engine's retry) rebinds the rotated A credential.
    func testRotationBeforeDispatchPausesThenRetryRebinds() async throws {
        let harness = makeHarness()
        try seedSDK(harness, userID: userA)
        let gate = Auth01ParkGate()
        let gates = RemoteMutationRPCGates(willSend: { await gate.park() }, didRespond: nil)
        let fetch = Auth01ScriptedRPCFetch(statusCode: 200, body: successBody())
        let executor = SupabaseRemoteMutationRPCExecutor(
            client: harness.client,
            gates: gates,
            transport: fetch.handler
        )
        let params = parameters(owner: userA)
        let runner = BoundExecutorRunner(executor: executor, parameters: params)
        let task = Task { try await runner.run() }
        for _ in 0 ..< 500 where gate.entryCount == 0 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(gate.entryCount, 1)
        try seedSDK(harness, userID: userA, accessMarker: rotatedAccessA)
        gate.release()
        do {
            _ = try await task.value
            XCTFail("Rotation before dispatch must pause the operation")
        } catch let error as RemoteMutationError {
            XCTAssertEqual(error, .authentication)
        }
        XCTAssertEqual(fetch.requestCount, 0)

        // Retry re-resolves and binds the rotated credential.
        let retryExecutor = SupabaseRemoteMutationRPCExecutor(
            client: harness.client,
            transport: fetch.handler
        )
        let result = try await retryExecutor.execute(parameters(owner: userA))
        XCTAssertEqual(result.acceptedRevision, 1)
        XCTAssertEqual(fetch.kinds, [.expected])
    }

    /// A swap landing after dispatch is irrevocable: the request itself
    /// carried only A's bound credential, and the obsolete success is
    /// discarded instead of acknowledged because the SDK owner changed
    /// before acceptance.
    func testSwapDuringDispatchDiscardsResult() async throws {
        let harness = makeHarness()
        try seedSDK(harness, userID: userA)
        let fetch = Auth01ScriptedRPCFetch(statusCode: 200, body: successBody())
        let storage = harness.sdkStorage
        let storageKey = harness.sdkStorageKey
        let otherUser = userB
        let swappingTransport: PostgrestClient.FetchHandler = { request in
            let response = try await fetch.handler(request)
            try seedAuth01SDKSession(Auth01SDKSessionSeed(
                storage: storage,
                storageKey: storageKey,
                userID: otherUser,
                provider: .google,
                accessMarker: Auth01Markers.accessB,
                refreshMarker: Auth01Markers.refreshB,
                expiresAt: Date(timeIntervalSince1970: 2_000_000_000)
            ))
            return response
        }
        let executor = SupabaseRemoteMutationRPCExecutor(
            client: harness.client,
            transport: swappingTransport
        )
        do {
            _ = try await executor.execute(parameters(owner: userA))
            XCTFail("A result arriving after an owner swap must be discarded")
        } catch let error as RemoteMutationError {
            XCTAssertEqual(error, .authentication)
        }
        XCTAssertEqual(fetch.kinds, [.expected])
        XCTAssertEqual(harness.client.auth.currentSession?.user.id, userB)
    }

    /// Missing or conflicting authorization is refused before dispatch:
    /// no anonymous request ever leaves through the bound client.
    func testMissingOrConflictingSessionSendsNothing() async throws {
        let harness = makeHarness()
        let fetch = Auth01ScriptedRPCFetch(statusCode: 200, body: successBody())
        let executor = SupabaseRemoteMutationRPCExecutor(
            client: harness.client,
            transport: fetch.handler
        )
        do {
            _ = try await executor.execute(parameters(owner: userA))
            XCTFail("A missing session must not dispatch")
        } catch let error as RemoteMutationError {
            XCTAssertEqual(error, .authentication)
        }
        try seedSDK(harness, userID: userB)
        do {
            _ = try await executor.execute(parameters(owner: userA))
            XCTFail("A conflicting session must not dispatch")
        } catch let error as RemoteMutationError {
            XCTAssertEqual(error, .authentication)
        }
        XCTAssertEqual(fetch.requestCount, 0)
    }
}
