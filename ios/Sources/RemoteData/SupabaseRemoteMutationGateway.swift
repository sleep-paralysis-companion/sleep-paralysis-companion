import Foundation
import Supabase

nonisolated protocol RemoteMutationGateway: Sendable {
    func apply(_ request: RemoteMutationRequest) async throws -> RemoteMutationAcknowledgment
}

nonisolated protocol RemoteMutationRPCExecuting: Sendable {
    func execute(_ parameters: RemoteMutationRPCParameters) async throws -> RemoteMutationRPCResult
}

/// Test-only suspension points at the real credential-use boundary
/// (AUTH-1B.2, placement updated by AUTH-1C prerequisite B). A test parks
/// `willSend` after the final preflight but before credential selection,
/// swaps the shared SDK session, then releases the same operation;
/// `didRespond` parks after the RPC settles but before the result is
/// accepted. Production always uses `.none`: both hooks are skipped
/// and the guards plus verification below still run.
nonisolated struct RemoteMutationRPCGates: Sendable {
    var willSend: (@Sendable () async -> Void)?
    var didRespond: (@Sendable () async -> Void)?

    static let none = RemoteMutationRPCGates()
}

actor SupabaseRemoteMutationRPCExecutor: RemoteMutationRPCExecuting {
    private let client: SupabaseClient
    private let gates: RemoteMutationRPCGates
    private let transport: PostgrestClient.FetchHandler?

    /// - Parameter transport: request transport for the per-operation
    ///   PostgREST client. Nil uses the pinned SDK's default transport.
    ///   Tests inject the established blocked transport so the actual
    ///   final credential on the production wiring is observable. The
    ///   transport never selects authorization; the bound credential is
    ///   fixed in the per-operation configuration before dispatch.
    init(
        client: SupabaseClient,
        gates: RemoteMutationRPCGates = .none,
        transport: PostgrestClient.FetchHandler? = nil
    ) {
        self.client = client
        self.gates = gates
        self.transport = transport
    }

    func execute(_ parameters: RemoteMutationRPCParameters) async throws -> RemoteMutationRPCResult {
        // AUTH-1C prerequisite B credential binding: the mutation is
        // dispatched through a request-scoped PostgrestClient whose
        // Authorization header is the verified credential captured for
        // this operation only, with a transport that performs no shared
        // reauthorization. The shared SupabaseClient remains the auth
        // service (login, refresh, session storage); it is never used
        // to authorize this RPC, so a later SDK swap cannot replace the
        // bound credential, and no anonymous fallback exists.
        let boundOwner = parameters.payload.ownerUserID
        let resolved = try await resolvedSession(for: boundOwner)
        // Final preflight, then the test gate, then credential
        // selection: a known owner change, disappearance, or token
        // rotation settling before dispatch pauses with zero sends.
        guard client.auth.currentSession?.user.id == boundOwner else {
            throw RemoteMutationError.authentication
        }
        if let willSend = gates.willSend {
            await willSend()
        }
        try Task.checkCancellation()
        guard let current = client.auth.currentSession,
              current.user.id == boundOwner,
              current.accessToken == resolved.accessToken
        else {
            throw RemoteMutationError.authentication
        }

        let results: [RemoteMutationRPCResult]
        do {
            results = try await boundClient(boundAccessToken: resolved.accessToken)
                .rpc("apply_sync_mutation", params: parameters)
                .execute()
                .value
        } catch {
            await runDidRespondGate()
            guard client.auth.currentSession?.user.id == boundOwner else {
                throw RemoteMutationError.authentication
            }
            throw error
        }
        await runDidRespondGate()
        guard client.auth.currentSession?.user.id == boundOwner else {
            throw RemoteMutationError.authentication
        }
        guard let result = results.first else {
            throw RemoteMutationError.backendUnavailable
        }
        return result
    }

    /// Resolves a valid session through the shared SDK (refreshing when
    /// needed) and rechecks the expected owner after any refresh.
    private func resolvedSession(for boundOwner: UUID) async throws -> Session {
        guard client.auth.currentSession?.user.id == boundOwner else {
            throw RemoteMutationError.authentication
        }
        let resolved: Session
        do {
            resolved = try await client.auth.session
        } catch {
            guard client.auth.currentSession?.user.id == boundOwner else {
                throw RemoteMutationError.authentication
            }
            throw error
        }
        guard resolved.user.id == boundOwner, !resolved.accessToken.isEmpty else {
            throw RemoteMutationError.authentication
        }
        return resolved
    }

    private func runDidRespondGate() async {
        if let didRespond = gates.didRespond {
            await didRespond()
        }
    }

    /// Per-operation PostgREST client replicating the shared client's
    /// rest wiring (endpoint, schema, headers, encoder/decoder from the
    /// pinned SDK configuration) with the bound credential fixed as an
    /// explicit header and retry disabled, so each engine retry
    /// re-resolves and rebinds instead of reusing a stale client.
    private func boundClient(boundAccessToken: String) -> PostgrestClient {
        let base = client.schema("public").configuration
        var headers = base.headers
        headers["Authorization"] = "Bearer \(boundAccessToken)"
        var configuration = PostgrestClient.Configuration(
            url: base.url,
            schema: base.schema,
            headers: headers,
            encoder: base.encoder,
            decoder: base.decoder,
            retryEnabled: false
        )
        if let transport {
            configuration.fetch = transport
        }
        return PostgrestClient(configuration: configuration)
    }
}

actor SupabaseRemoteMutationGateway: RemoteMutationGateway {
    private let executor: any RemoteMutationRPCExecuting
    private let identifier: any IdentifierGenerating

    init(
        client: SupabaseClient,
        identifier: any IdentifierGenerating,
        transport: PostgrestClient.FetchHandler? = nil
    ) {
        executor = SupabaseRemoteMutationRPCExecutor(client: client, transport: transport)
        self.identifier = identifier
    }

    init(
        executor: any RemoteMutationRPCExecuting,
        identifier: any IdentifierGenerating
    ) {
        self.executor = executor
        self.identifier = identifier
    }

    func apply(_ request: RemoteMutationRequest) async throws -> RemoteMutationAcknowledgment {
        guard request.authenticatedUserID == request.payload.ownerUserID else {
            throw RemoteMutationError.authorization
        }
        guard SyncMutationCompatibility.validates(
            operation: request.operation,
            payload: request.payload
        ) else {
            throw RemoteMutationError.validation
        }
        try Task.checkCancellation()

        let receiptID = identifier.next()
        let result = try await applyAtomically(
            request: request,
            receiptID: receiptID
        )
        return RemoteMutationAcknowledgment(
            idempotencyKey: request.operation.idempotencyKey,
            entityID: request.operation.entityID,
            acceptedRevision: result.acceptedRevision,
            serverMutationID: result.serverMutationID,
            acknowledgedAt: result.acknowledgedAt,
            purgeAfter: result.purgeAfter
        )
    }

    private func applyAtomically(
        request: RemoteMutationRequest,
        receiptID: UUID
    ) async throws -> RemoteMutationRPCResult {
        let parameters = RemoteMutationRPCParameters(
            receiptID: receiptID,
            idempotencyKey: request.operation.idempotencyKey,
            entityType: request.operation.entityType.remoteName,
            entityID: request.operation.entityID,
            operation: request.operation.operation.rawValue,
            baseRevision: request.operation.baseRevision,
            entityRevision: request.operation.localRevision,
            payload: request.payload
        )
        do {
            return try await executor.execute(parameters)
        } catch let error as PostgrestError where
            request.operation.entityType == .settings &&
            request.operation.operation == .upsert &&
            error.code == "40001" && error.message == "settings revision conflict"
        {
            throw RemoteMutationError.conflict(remoteRevision: nil)
        }
    }
}
