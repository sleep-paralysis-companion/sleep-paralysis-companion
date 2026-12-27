import Foundation

/// Decoded outbound RPC mutation request (AUTH-2.1): the wire shape of one
/// `apply_sync_mutation` call — entity keys and revisions of synthetic
/// fixtures only. Recorded in memory for request/acknowledgment
/// correlation, never logged or printed.
struct Auth01ObservedRPCRequest: Sendable {
    let entityType: String
    let entityID: String
    let idempotencyKey: String
    let baseRevision: Int64
    let entityRevision: Int64
}

extension Auth01ScriptedRPCFetch {
    /// Best-effort decode of one mutation body. Returns nil for
    /// non-mutation traffic or malformed bodies, which keep the fixed
    /// scripted body.
    static func decodeRequest(_ data: Data?) -> Auth01ObservedRPCRequest? {
        guard let data,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entityType = object["p_entity_type"] as? String,
              let entityID = object["p_entity_id"] as? String,
              let idempotencyKey = object["p_idempotency_key"] as? String,
              let baseRevision = object["p_base_revision"] as? NSNumber,
              let entityRevision = object["p_entity_revision"] as? NSNumber
        else {
            return nil
        }
        return Auth01ObservedRPCRequest(
            entityType: entityType,
            entityID: entityID,
            idempotencyKey: idempotencyKey,
            baseRevision: baseRevision.int64Value,
            entityRevision: entityRevision.int64Value
        )
    }

    /// Acknowledgment consistent with the observed request: echoes its
    /// idempotency key, entity ID, and revision with a fresh server
    /// mutation ID, matching the `RemoteMutationRPCResult` wire shape (a
    /// single-row array, as the pinned PostgREST client decodes).
    static func acknowledgment(for request: Auth01ObservedRPCRequest) -> Data {
        Data(
            """
            [{"idempotency_key":"\(request.idempotencyKey)","entity_id":"\(request.entityID)",\
            "accepted_revision":\(request.entityRevision),\
            "server_mutation_id":"\(UUID().uuidString.lowercased())"}]
            """.utf8
        )
    }
}
