import Foundation
@testable import SleepParalysisCompanion
import Supabase
import XCTest

/// A fixture-only SDK and RPC script. Its only permitted HTTP operation is the synthetic mutation.
struct Auth34WorkerWire: Sendable {
    private let storage: Auth01InMemoryAuthStorage
    private let key = UUID().uuidString
    private let host = UUID().uuidString.lowercased() + ".invalid"
    let client: SupabaseClient
    let fetch: Auth01ScriptedRPCFetch
    let receipts = Auth34WorkerReceipts()

    init(reject: Bool) throws {
        (client, storage) = makeAuth01IsolatedClient(storageKey: key, host: host)
        fetch = Auth01ScriptedRPCFetch(
            statusCode: reject ? 400 : 200,
            body: Data(#"{"code":"42501","message":"rejected","details":null,"hint":null}"#.utf8)
        )
        fetch.echoRequestInAcknowledgment = !reject
        try install(.alpha)
    }

    func dispose() {
        try? storage.remove(key: key)
    }

    func install(_ owner: Auth3Owner, rotated: Bool = false) throws {
        try seedAuth01SDKSession(Auth01SDKSessionSeed(
            storage: storage,
            storageKey: key,
            userID: owner.subject,
            provider: .google,
            accessMarker: (owner == .alpha ? Auth01Markers.accessA : Auth01Markers.accessB) +
                (rotated ? "-rotated" : ""),
            refreshMarker: owner == .alpha ? Auth01Markers.refreshA : Auth01Markers.refreshB,
            expiresAt: Date(timeIntervalSince1970: 2_000_000_000)
        ))
    }

    func respond(_ request: URLRequest) async throws -> (Data, URLResponse) {
        guard request.url?.host == host, request.httpMethod == "POST",
              request.url?.path == "/rest/v1/rpc/apply_sync_mutation",
              Auth01ScriptedRPCFetch.decodeRequest(request.httpBody) != nil
        else { throw Auth32Error.unsafe }
        return try await fetch.handler(request)
    }
}

/// Characterization before adding generation checks. At didRespond the production executor
/// checks the owner only. Rotating to the same subject still delivers both response branches.
final class Auth34WorkerRiskTests: XCTestCase {
    func testProductionResponseGuardAloneCannotDistinguishReturningOwner() async throws {
        for reject in [false, true] {
            let wire = try Auth34WorkerWire(reject: reject)
            defer { wire.dispose() }
            let executor = SupabaseRemoteMutationRPCExecutor(
                client: wire.client,
                gates: RemoteMutationRPCGates(didRespond: { try? wire.install(.alpha, rotated: true) }),
                transport: { try await wire.respond($0) }
            )
            let operation = Phase1BFixture.operation()
            let parameters = RemoteMutationRPCParameters(
                receiptID: UUID(),
                idempotencyKey: operation.idempotencyKey,
                entityType: "submitted_checkins",
                entityID: operation.entityID,
                operation: "upsert",
                baseRevision: operation.baseRevision,
                entityRevision: operation.localRevision,
                payload: .checkIn(RemoteCheckInDTO(
                    id: operation.entityID,
                    ownerUserID: Auth3Owner.alpha.subject,
                    reportedForLocalDate: "2026-07-27",
                    reportedTimezoneID: "Asia/Calcutta",
                    occurrence: "yes",
                    perceivedIntensity: nil,
                    presentState: "fine_now",
                    note: nil,
                    createdAt: operation.createdAt,
                    updatedAt: operation.updatedAt,
                    revision: operation.localRevision,
                    deletedAt: nil
                ))
            )
            do {
                let result = try await executor.execute(parameters)
                XCTAssertFalse(reject)
                XCTAssertEqual(result.acceptedRevision, operation.localRevision)
            } catch {
                XCTAssertTrue(reject && error is PostgrestError)
            }
            XCTAssertTrue(wire.client.auth.currentSession?.accessToken == Auth01Markers.accessA + "-rotated")
            XCTAssertTrue(wire.fetch.kinds == [.expected])
        }
    }
}
