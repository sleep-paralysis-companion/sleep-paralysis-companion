import Foundation
@testable import SleepParalysisCompanion
import SQLite3
import Supabase

/// One existing, already-issued settings request. Its remote revision may differ from
/// its local revision. Never regenerate the payload from today's settings.
private struct Auth34Frozen: Codable, Equatable, Sendable {
    let id: UUID
    let profileID: UUID
    let entityID: UUID
    let idempotencyKey: UUID
    let baseRevision: Int64
    let localRevision: Int64
    let operationKind: SyncOperationKind
    let payload: RemoteSettingsDTO
    let outboundBaseRevision: Int64?
}

private struct Auth34Parked: Codable, Equatable, Sendable {
    let frozen: Auth34Frozen
    let attempts: Int
    let created: Double
    let updated: Double

    func request(for owner: UUID) throws -> RemoteMutationRequest {
        let base = frozen.outboundBaseRevision ?? frozen.baseRevision
        guard frozen.payload.ownerUserID == owner, frozen.operationKind == .upsert,
              attempts > 0, attempts < Int.max, base >= 0, base < frozen.payload.revision
        else { throw Auth32Error.ownership }
        let operation = SynchronizationOperation(
            id: frozen.id,
            profileID: frozen.profileID,
            entityType: .settings,
            entityID: frozen.entityID,
            operation: .upsert,
            idempotencyKey: frozen.idempotencyKey,
            baseRevision: base,
            localRevision: frozen.payload.revision,
            state: .syncing,
            attemptCount: attempts + 1,
            nextAttemptAt: nil,
            lastErrorCategory: nil,
            createdAt: Date(timeIntervalSince1970: created),
            updatedAt: Date(timeIntervalSince1970: updated)
        )
        return RemoteMutationRequest(
            operation: operation,
            authenticatedUserID: owner,
            payload: .settings(frozen.payload)
        )
    }
}

/// Auth32Store validates every frozen field against its row and owner before each action.
/// Keep the row parked across the send. A missing response leaves exactly the same request
/// available for owner-bound idempotent reconciliation. No unrelated rows are recovered.
struct Auth34WorkerAction: Sendable {
    fileprivate let operation: UUID
    fileprivate let expected: Auth34Parked?
    fileprivate let acknowledgment: RemoteMutationAcknowledgment?

    var writable: Bool {
        expected != nil
    }

    func apply(_ handle: OpaquePointer, profile: UUID) throws -> String? {
        let args = [operation.uuidString, profile.uuidString]
        let lookup = """
        SELECT CAST(r.request AS TEXT), s.attemptCount, s.createdAt, s.updatedAt
        FROM sync_operations s JOIN settings_outbound_requests r ON r.operationID = s.id
        WHERE s.id = ? AND s.profileID = ? AND s.state = 'authRequired'
          AND s.lastErrorCategory = 'authentication' AND s.operation = 'upsert'
          AND s.entityType = 'settings' AND NOT EXISTS (
            SELECT 1 FROM sync_operations p WHERE p.profileID = s.profileID AND p.entityType = 'settings'
            AND (p.state = 'syncing' OR (p.localRevision < s.localRevision AND p.state NOT IN ('synced','deleted')))
          )
        """
        let rows = try Auth32Store.rows(handle, lookup, args)
        guard let row = rows.first, rows.count == 1, row.count == 4,
              let frozen = try? JSONDecoder().decode(Auth34Frozen.self, from: Data(row[0].utf8)),
              let attempts = Int(row[1]), let created = Double(row[2]), let updated = Double(row[3])
        else { throw Auth32Error.conflict }
        let record = Auth34Parked(frozen: frozen, attempts: attempts, created: created, updated: updated)
        guard let expected else { return try JSONEncoder().encode(record).base64EncodedString() }
        guard record == expected else { throw Auth32Error.stale }
        let state = acknowledgment == nil ? "conflicted" : "synced"
        let update = """
        UPDATE sync_operations SET attemptCount = attemptCount + 1, state = ?,
          lastErrorCategory = CASE WHEN ? = 'synced' THEN NULL ELSE 'authorization' END,
          updatedAt = MAX(updatedAt, ?) WHERE id = ? AND profileID = ? AND state = 'authRequired'
        """
        try Auth32Store.execute(handle, update, [state, state, String(Date().timeIntervalSince1970)] + args)
        guard sqlite3_changes(handle) == 1 else { throw Auth32Error.stale }
        if let acknowledgment {
            guard acknowledgment.entityID == frozen.entityID, acknowledgment.idempotencyKey == frozen.idempotencyKey,
                  acknowledgment.acceptedRevision == frozen.payload.revision
            else { throw Auth32Error.stale }
            let insert = """
            INSERT INTO entity_revisions
            (profileID, entityType, entityID, localRevision, acknowledgedRemoteRevision, lastRemoteMutationID)
            VALUES (?, 'settings', ?, ?, ?, ?)
            ON CONFLICT(profileID, entityType, entityID) DO UPDATE SET
              localRevision = MAX(localRevision, excluded.localRevision),
              acknowledgedRemoteRevision = excluded.acknowledgedRemoteRevision,
              lastRemoteMutationID = excluded.lastRemoteMutationID
            WHERE COALESCE(acknowledgedRemoteRevision, 0) < excluded.acknowledgedRemoteRevision
            """
            try Auth32Store.execute(handle, insert, [
                profile.uuidString,
                frozen.entityID.uuidString,
                String(frozen.localRevision),
                String(acknowledgment.acceptedRevision),
                acknowledgment.serverMutationID.uuidString,
            ])
            guard sqlite3_changes(handle) == 1 else { throw Auth32Error.stale }
        }
        return nil
    }
}

enum Auth34WorkerOutcome: Equatable {
    case acknowledged, rejected
}

struct Auth34WorkerTransport: Sendable {
    let client: SupabaseClient
    var gates = RemoteMutationRPCGates.none
    var beforeDispatch: (@Sendable () async throws -> Void)?
    let send: PostgrestClient.FetchHandler
}

extension Auth34Flow {
    /// All suspension occurs outside the coordinator queue. The per-owner flock protects the
    /// frozen operation through response processing, even across revocation and re-entry.
    func replay(
        _ operation: UUID,
        ticket: Auth34Ticket,
        transport: Auth34WorkerTransport
    ) async -> Auth34WorkerOutcome? {
        guard !Task.isCancelled, replayInFlight == nil, isCurrent(ticket) else { return nil }
        replayInFlight = ticket
        defer {
            if replayInFlight?.lease == ticket.lease {
                replayInFlight = nil
            }
        }
        do {
            let attempt = try Auth34Replay(flow: self, ticket: ticket, transport: transport)
            let result = try await attempt.run(operation)
            try attempt.check()
            return result
        } catch {
            return nil
        }
    }
}

@MainActor
private final class Auth34Replay {
    private let flow: Auth34Flow
    private let ticket: Auth34Ticket
    private let transport: Auth34WorkerTransport
    private let lock: Auth33Worker
    private let dispatch = Auth32Effects()

    init(flow: Auth34Flow, ticket: Auth34Ticket, transport: Auth34WorkerTransport) throws {
        self.flow = flow
        self.ticket = ticket
        self.transport = transport
        lock = try ticket.coordinator.settingsWorker(lease: ticket.lease)
    }

    func check() throws {
        try Task.checkCancellation()
        try lock.validate()
        guard flow.isCurrent(ticket), flow.replayInFlight?.lease == ticket.lease,
              transport.client.auth.currentSession == ticket.session, !ticket.session.isExpired
        else { throw Auth32Error.stale }
    }

    private func read(_ operation: UUID) throws -> Auth34Parked {
        try check()
        let action = Auth34WorkerAction(operation: operation, expected: nil, acknowledgment: nil)
        guard let text = try ticket.coordinator.perform(.replay(action), lease: ticket.lease),
              let bytes = Data(base64Encoded: text)
        else { throw Auth32Error.stale }
        return try JSONDecoder().decode(Auth34Parked.self, from: bytes)
    }

    private func admit(_ request: URLRequest, parked: Auth34Parked) throws {
        guard !dispatch.dispatched, try read(parked.frozen.id) == parked,
              request.value(forHTTPHeaderField: "Authorization") == "Bearer " + ticket.session.accessToken
        else { throw Auth32Error.stale }
        try check()
        // Linearization point of the synthetic send. The response script runs outside the gate.
        try ticket.coordinator.dispatch(lease: ticket.lease, effects: dispatch)
    }

    func run(_ operation: UUID) async throws -> Auth34WorkerOutcome {
        let parked = try read(operation)
        let request = try parked.request(for: ticket.principal.subject)
        let executor = SupabaseRemoteMutationRPCExecutor(
            client: transport.client,
            gates: transport.gates,
            transport: { [self, transport] request in
                try await transport.beforeDispatch?()
                try await admit(request, parked: parked)
                return try await transport.send(request)
            }
        )
        let gateway = SupabaseRemoteMutationGateway(executor: executor, identifier: SystemIdentifierGenerator())
        let acknowledgment: RemoteMutationAcknowledgment?
        do {
            acknowledgment = try await gateway.apply(request)
        } catch let error as PostgrestError where error.code == "42501" {
            acknowledgment = nil
        } catch {
            try check()
            throw Auth32Error.stale
        }
        try check()
        guard dispatch.dispatched else { throw Auth32Error.stale }
        let action = Auth34WorkerAction(operation: operation, expected: parked, acknowledgment: acknowledgment)
        _ = try ticket.coordinator.perform(.replay(action), lease: ticket.lease)
        try check()
        return acknowledgment == nil ? .rejected : .acknowledged
    }
}
