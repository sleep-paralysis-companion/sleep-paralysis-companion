import Foundation
@testable import SleepParalysisCompanion
import Supabase

/// Full sync ownership fence binding an outbound operation to installation root,
/// store generation, accepted generation, installation operation, and credential generation.
nonisolated struct Auth44SyncToken: Equatable, Hashable, Sendable {
    let root: UUID
    let store: UInt64
    let generation: UUID
    let operation: UUID
    let credentialGeneration: UUID

    init(owner: Auth42Owner, credentialGeneration: UUID) {
        root = owner.root
        store = owner.store
        generation = owner.generation
        operation = owner.operation
        self.credentialGeneration = credentialGeneration
    }
}

/// Scripted server-side receipt ledger for AUTH-4.4. No live network traffic.
/// Tracks per-`(owner, idempotencyKey)` receipts, per-entity revisions, and tombstones.
actor Auth44ReceiptLedger {
    struct EntityKey: Hashable, Sendable {
        let owner: UUID
        let entityType: String
        let entityID: UUID
    }

    struct ReceiptKey: Hashable, Sendable {
        let owner: UUID
        let idempotencyKey: UUID
    }

    struct Receipt: Sendable {
        let payloadData: Data
        let serverMutationID: UUID
        let acceptedRevision: Int64
        let acknowledgedAt: Date?
        let purgeAfter: Date?
    }

    struct WireObservation: Sendable {
        let bearerMatchedPayloadOwner: Bool
        let entityType: String
        let entityID: UUID
        let idempotencyKey: UUID
        let baseRevision: Int64
        let entityRevision: Int64
        let statusCode: Int
        let replayedReceipt: Bool
    }

    private var bearerOwners: [String: UUID] = [:]
    private var receipts: [ReceiptKey: Receipt] = [:]
    private var revisions: [EntityKey: Int64] = [:]
    private var appliedCounts: [ReceiptKey: Int] = [:]
    private var tombstonedEntities: Set<EntityKey> = []
    private(set) var observations: [WireObservation] = []
    private(set) var wrongCredentialCount = 0
    private var dropNextReply = false
    private var offline = false
    private let baseDate: Date

    init(baseDate: Date = Phase1BFixture.now) {
        self.baseDate = baseDate
    }

    func register(accessMarker: String, owner: UUID) {
        bearerOwners[accessMarker] = owner
    }

    func seedRevision(owner: UUID, entityType: String, entityID: UUID, revision: Int64) {
        revisions[EntityKey(owner: owner, entityType: entityType, entityID: entityID)] = revision
    }

    func setDropNextReply(_ enabled: Bool) {
        dropNextReply = enabled
    }

    func setOffline(_ enabled: Bool) {
        offline = enabled
    }

    func remoteRevision(owner: UUID, entityType: String, entityID: UUID) -> Int64 {
        revisions[EntityKey(owner: owner, entityType: entityType, entityID: entityID)] ?? 0
    }

    func appliedCount(owner: UUID, idempotencyKey: UUID) -> Int {
        appliedCounts[ReceiptKey(owner: owner, idempotencyKey: idempotencyKey)] ?? 0
    }

    func isTombstoned(owner: UUID, entityType: String, entityID: UUID) -> Bool {
        tombstonedEntities.contains(EntityKey(owner: owner, entityType: entityType, entityID: entityID))
    }

    func handle(_ request: URLRequest, host: String) throws -> (Data, URLResponse) {
        guard !offline else {
            throw URLError(.notConnectedToInternet)
        }
        guard let url = request.url, url.host == host,
              request.httpMethod == "POST",
              url.path == "/rest/v1/rpc/apply_sync_mutation",
              let body = request.httpBody,
              let json = try JSONSerialization.jsonObject(with: body) as? [String: Any],
              let entityType = json["p_entity_type"] as? String,
              let entityIDRaw = json["p_entity_id"] as? String,
              let entityID = UUID(uuidString: entityIDRaw),
              let idempotencyRaw = json["p_idempotency_key"] as? String,
              let idempotencyKey = UUID(uuidString: idempotencyRaw),
              let baseRevision = (json["p_base_revision"] as? NSNumber)?.int64Value,
              let entityRevision = (json["p_entity_revision"] as? NSNumber)?.int64Value,
              let payload = json["p_payload"] as? [String: Any],
              let payloadOwnerRaw = payload["owner_user_id"] as? String,
              let payloadOwner = UUID(uuidString: payloadOwnerRaw)
        else {
            return try response(url: request.url, status: 400, object: [
                "code": "22023",
                "message": "invalid rpc payload",
            ])
        }

        let bearer = request.value(forHTTPHeaderField: "Authorization")?
            .replacingOccurrences(of: "Bearer ", with: "") ?? ""
        guard let headerOwner = bearerOwners[bearer], headerOwner == payloadOwner else {
            wrongCredentialCount += 1
            observations.append(WireObservation(
                bearerMatchedPayloadOwner: false,
                entityType: entityType,
                entityID: entityID,
                idempotencyKey: idempotencyKey,
                baseRevision: baseRevision,
                entityRevision: entityRevision,
                statusCode: 403,
                replayedReceipt: false
            ))
            return try response(url: url, status: 403, object: [
                "code": "42501",
                "message": "owner mismatch",
            ])
        }

        let payloadData = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let receiptKey = ReceiptKey(owner: payloadOwner, idempotencyKey: idempotencyKey)
        if let existing = receipts[receiptKey] {
            guard existing.payloadData == payloadData else {
                observations.append(WireObservation(
                    bearerMatchedPayloadOwner: true,
                    entityType: entityType,
                    entityID: entityID,
                    idempotencyKey: idempotencyKey,
                    baseRevision: baseRevision,
                    entityRevision: entityRevision,
                    statusCode: 409,
                    replayedReceipt: false
                ))
                return try response(url: url, status: 409, object: [
                    "code": "40001",
                    "message": "idempotency conflict",
                ])
            }
            observations.append(WireObservation(
                bearerMatchedPayloadOwner: true,
                entityType: entityType,
                entityID: entityID,
                idempotencyKey: idempotencyKey,
                baseRevision: baseRevision,
                entityRevision: entityRevision,
                statusCode: 200,
                replayedReceipt: true
            ))
            return try receiptResponse(url: url, receipt: existing)
        }

        let entityKey = EntityKey(owner: payloadOwner, entityType: entityType, entityID: entityID)
        let currentRevision = revisions[entityKey] ?? 0
        if entityType != "tombstone", baseRevision != currentRevision {
            let message = entityType == "settings" ? "settings revision conflict" : "revision conflict"
            observations.append(WireObservation(
                bearerMatchedPayloadOwner: true,
                entityType: entityType,
                entityID: entityID,
                idempotencyKey: idempotencyKey,
                baseRevision: baseRevision,
                entityRevision: entityRevision,
                statusCode: 409,
                replayedReceipt: false
            ))
            return try response(url: url, status: 409, object: [
                "code": "40001",
                "message": message,
            ])
        }

        revisions[entityKey] = entityRevision
        appliedCounts[receiptKey, default: 0] += 1
        let isTombstone = entityType == "tombstone"
        if isTombstone {
            tombstonedEntities.insert(entityKey)
        }
        let receipt = Receipt(
            payloadData: payloadData,
            serverMutationID: UUID(),
            acceptedRevision: entityRevision,
            acknowledgedAt: isTombstone ? baseDate : nil,
            purgeAfter: isTombstone ? baseDate.addingTimeInterval(30 * 86400) : nil
        )
        receipts[receiptKey] = receipt
        observations.append(WireObservation(
            bearerMatchedPayloadOwner: true,
            entityType: entityType,
            entityID: entityID,
            idempotencyKey: idempotencyKey,
            baseRevision: baseRevision,
            entityRevision: entityRevision,
            statusCode: 200,
            replayedReceipt: false
        ))
        if dropNextReply {
            dropNextReply = false
            throw URLError(.networkConnectionLost)
        }
        return try receiptResponse(url: url, receipt: receipt)
    }

    private func receiptResponse(url: URL, receipt: Receipt) throws -> (Data, URLResponse) {
        let formatter = ISO8601DateFormatter()
        var row: [String: Any] = [
            "server_mutation_id": receipt.serverMutationID.uuidString,
            "accepted_revision": receipt.acceptedRevision,
        ]
        if let acknowledgedAt = receipt.acknowledgedAt, let purgeAfter = receipt.purgeAfter {
            row["acknowledged_at"] = formatter.string(from: acknowledgedAt)
            row["purge_after"] = formatter.string(from: purgeAfter)
        }
        return try response(url: url, status: 200, object: [row])
    }

    private func response(url: URL?, status: Int, object: Any) throws -> (Data, URLResponse) {
        let data = try JSONSerialization.data(withJSONObject: object)
        guard let resolvedURL = url ?? URL(string: "https://receipt.invalid/rest/v1/rpc/apply_sync_mutation"),
              let http = HTTPURLResponse(
                  url: resolvedURL,
                  statusCode: status,
                  httpVersion: "HTTP/1.1",
                  headerFields: ["Content-Type": "application/json"]
              )
        else {
            throw Auth32Error.unsafe
        }
        return (data, http)
    }
}

struct Auth44SyncInvocation {
    let token: Auth44SyncToken
    let flow: Auth34Flow
    let database: LocalDatabase
    let profileID: UUID
    let authenticatedUserID: UUID
    let client: SupabaseClient
    let host: String
    let ledger: Auth44ReceiptLedger
    var gates: RemoteMutationRPCGates = .none
    var beforeSendGate: Auth34SDKGate?
    var afterSendGate: Auth34SDKGate?
    var offline: Bool = false
}

/// Owner-fenced synchronization controller wrapping the shipping `SynchronizationEngine`,
/// `LocalDatabaseOutboundPayloadProvider`, and `SupabaseRemoteMutationGateway`.
/// Never holds the installation lock across network suspension.
@MainActor
final class Auth44SyncCoordinator {
    private var activeToken: Auth44SyncToken?
    private var activeTicket: Auth34Ticket?
    private var activeExpiresAt: Date?
    private var paused = false
    private var now: () -> Date
    private var inFlightTasks: [UUID: Task<Bool, Error>] = [:]
    private(set) var blockedDispatches = 0
    private(set) var staleAcknowledgements = 0

    init(now: @escaping () -> Date = { Phase1BFixture.now }) {
        self.now = now
    }

    var currentToken: Auth44SyncToken? {
        paused ? nil : activeToken
    }

    func setClock(_ clock: @escaping () -> Date) {
        now = clock
    }

    func open(
        owner: Auth42Owner,
        credentialGeneration: UUID,
        ticket: Auth34Ticket,
        expiresAt: Date
    ) -> Auth44SyncToken {
        let token = Auth44SyncToken(owner: owner, credentialGeneration: credentialGeneration)
        activeToken = token
        activeTicket = ticket
        activeExpiresAt = expiresAt
        paused = false
        return token
    }

    /// Pause outgoing owner workers BEFORE sealing the installation.
    /// Existing pending edits remain unsent in the owner's local database.
    func pauseBeforeSeal(owner: Auth42Owner) {
        guard activeToken?.root == owner.root,
              activeToken?.store == owner.store,
              activeToken?.generation == owner.generation
        else { return }
        paused = true
        activeToken = nil
        activeTicket = nil
        activeExpiresAt = nil
        for task in inFlightTasks.values {
            task.cancel()
        }
        inFlightTasks.removeAll()
    }

    func isTokenCurrent(_ token: Auth44SyncToken, flow: Auth34Flow) -> Bool {
        guard !paused,
              activeToken == token,
              let ticket = activeTicket,
              let expiresAt = activeExpiresAt,
              now() < expiresAt,
              flow.isCurrent(ticket)
        else { return false }
        return true
    }

    func runNext(_ invocation: Auth44SyncInvocation) async -> Result<Bool, Error> {
        let token = invocation.token
        let flow = invocation.flow
        let client = invocation.client
        guard !invocation.offline, isTokenCurrent(token, flow: flow),
              let expectedToken = client.auth.currentSession?.accessToken,
              client.auth.currentSession?.user.id == invocation.authenticatedUserID
        else {
            blockedDispatches += 1
            return .failure(SyncFenceError.staleOwner)
        }
        let checkEngine: @Sendable () async -> Bool = { [weak self] in
            await MainActor.run { self?.isTokenCurrent(token, flow: flow) == true }
        }
        let checkDispatch: @Sendable (String?) async -> Bool = { [weak self] header in
            await MainActor.run {
                guard let self, self.isTokenCurrent(token, flow: flow),
                      header == "Bearer \(expectedToken)"
                else {
                    self?.blockedDispatches += 1
                    return false
                }
                return true
            }
        }
        let checkAck: @Sendable () async -> Bool = { [weak self] in
            await MainActor.run {
                guard let self, self.isTokenCurrent(token, flow: flow) else {
                    self?.staleAcknowledgements += 1
                    return false
                }
                return true
            }
        }
        let runID = UUID()
        let task = Task { @MainActor [weak self] () throws -> Bool in
            guard let self else { throw SyncFenceError.staleOwner }
            defer { self.inFlightTasks.removeValue(forKey: runID) }
            let executor = SupabaseRemoteMutationRPCExecutor(
                client: client,
                gates: invocation.gates,
                transport: { request in
                    if let beforeSendGate = invocation.beforeSendGate {
                        try await beforeSendGate.park()
                    }
                    guard await checkDispatch(request.value(forHTTPHeaderField: "Authorization")) else {
                        throw SyncFenceError.staleOwner
                    }
                    let reply = try await invocation.ledger.handle(request, host: invocation.host)
                    if let afterSendGate = invocation.afterSendGate {
                        try await afterSendGate.park()
                    }
                    guard await checkAck() else {
                        throw SyncFenceError.staleOwner
                    }
                    return reply
                }
            )
            let gateway = SupabaseRemoteMutationGateway(executor: executor, identifier: SystemIdentifierGenerator())
            let engine = SynchronizationEngine(
                database: invocation.database,
                payloadProvider: LocalDatabaseOutboundPayloadProvider(database: invocation.database),
                remote: gateway,
                clock: FixedClock(value: self.now()),
                random: FixedUnitRandom(value: 0),
                authorizationCheck: {
                    guard await checkEngine() else {
                        throw SyncFenceError.staleOwner
                    }
                }
            )
            return try await engine.synchronizeNext(
                profileID: invocation.profileID,
                authenticatedUserID: invocation.authenticatedUserID
            )
        }
        inFlightTasks[runID] = task
        do {
            return try await .success(task.value)
        } catch {
            return .failure(error)
        }
    }
}
