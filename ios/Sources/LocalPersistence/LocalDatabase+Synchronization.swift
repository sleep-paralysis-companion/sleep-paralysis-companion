import Foundation
import GRDB

extension LocalDatabase {
    /// Pre-v12 attempts have no replayable request. Only bootstrap an unacknowledged
    /// settings entity. A new key and remote base zero allow insertion only if absent.
    func prepareLegacySettingsRecovery(profileID: UUID, owner: UUID) throws {
        guard let ownership = try acquireSettingsWorkerLock() else { return }
        defer { withExtendedLifetime(ownership) {} }
        let key = profileID.uuidString
        try write { db in
            guard try String.fetchOne(
                db,
                sql: "SELECT accountUserID FROM local_profiles WHERE id = ?",
                arguments: [key]
            ) == owner.uuidString else { throw AuthenticationError.wrongAccount }
            guard try Int.fetchOne(
                db,
                sql: """
                SELECT 1 FROM entity_revisions WHERE profileID = ? AND entityType = 'settings'
                  AND entityID = ? AND acknowledgedRemoteRevision IS NOT NULL
                """,
                arguments: [key, key]
            ) == nil,
                let settings = try AppSettingsRecord.fetchOne(db, key: key),
                settings.revision < Int64.max else { return }

            let history = try SynchronizationOperationRecord.fetchAll(
                db,
                sql: """
                SELECT * FROM sync_operations
                WHERE profileID = ? AND entityType = 'settings' AND entityID = ?
                ORDER BY localRevision
                """,
                arguments: [key, key]
            )
            guard history.contains(where: { $0.state == "conflicted" }),
                  history.allSatisfy({ row in
                      guard row.operation == "upsert", row.localRevision <= settings.revision else { return false }
                      switch row.state {
                      case "conflicted":
                          return row.attemptCount > 0 && row.lastErrorCategory == "conflict"
                      case "pending", "deleted":
                          return row.attemptCount == 0
                      default:
                          return false
                      }
                  }),
                  try Int.fetchOne(
                      db,
                      sql: """
                      SELECT 1 FROM settings_outbound_requests r JOIN sync_operations s ON s.id = r.operationID
                      WHERE s.profileID = ? LIMIT 1
                      """,
                      arguments: [key]
                  ) == nil else { return }

            // As with enqueueLatestUpsert, 'deleted' means superseded in the queue.
            // Keep the original rows, keys and errors. Never delete the settings.
            let now = Date()
            try db.execute(
                sql: """
                UPDATE sync_operations SET state = 'deleted', updatedAt = ?
                WHERE profileID = ? AND entityType = 'settings' AND entityID = ?
                  AND (state = 'conflicted' OR (state = 'pending' AND localRevision < ?))
                """,
                arguments: [now.timeIntervalSince1970, key, key, settings.revision]
            )
            if history.last?.state == "pending", history.last?.localRevision == settings.revision {
                return
            }
            // Reserve a local queue revision without rewriting any preference values.
            try db.execute(
                sql: "UPDATE app_settings SET revision = revision + 1 WHERE profileID = ? AND revision = ?",
                arguments: [key, settings.revision]
            )
            guard db.changesCount == 1 else { throw LocalDatabaseError.writeFailed }
            let replacement = SynchronizationOperation(
                id: UUID(),
                profileID: profileID,
                entityType: .settings,
                entityID: profileID,
                operation: .upsert,
                idempotencyKey: UUID(),
                baseRevision: settings.revision,
                localRevision: settings.revision + 1,
                state: .pending,
                attemptCount: 0,
                nextAttemptAt: nil,
                lastErrorCategory: nil,
                createdAt: now,
                updatedAt: now
            )
            try enqueueLatestUpsert(replacement, in: db)
        }
    }

    /// Call only while holding the per-store worker lock. v12 conflicts pre-v12
    /// attempted rows during migration, so a remaining syncing v12 row without a
    /// snapshot could not have been dispatched by the v12 delivery path.
    func recoverInterruptedSettings(profileID: UUID, owner: UUID, ownership: SettingsWorkerLock) throws -> Bool {
        _ = ownership
        return try pool.write { database in
            guard try Int.fetchOne(
                database,
                sql: """
                SELECT count(*) FROM sync_operations
                WHERE profileID = ? AND entityType = 'settings' AND operation = 'upsert' AND state = 'syncing'
                """,
                arguments: [profileID.uuidString]
            ) != 0 else { return false }
            guard try String.fetchOne(
                database,
                sql: "SELECT accountUserID FROM local_profiles WHERE id = ?",
                arguments: [profileID.uuidString]
            ) == owner.uuidString else { throw RemoteMutationError.authorization }
            try database.execute(sql: """
            UPDATE sync_operations
            SET state = CASE
                WHEN EXISTS (SELECT 1 FROM settings_outbound_requests r WHERE r.operationID = sync_operations.id)
                    THEN 'pending'
                WHEN localRevision = (SELECT revision FROM app_settings WHERE profileID = sync_operations.profileID)
                    THEN 'pending'
                ELSE 'conflicted' END,
                attemptCount = CASE
                WHEN NOT EXISTS (SELECT 1 FROM settings_outbound_requests r WHERE r.operationID = sync_operations.id)
                  AND localRevision = (SELECT revision FROM app_settings WHERE profileID = sync_operations.profileID)
                    THEN 0
                ELSE attemptCount END,
                lastErrorCategory = CASE
                WHEN NOT EXISTS (SELECT 1 FROM settings_outbound_requests r WHERE r.operationID = sync_operations.id)
                  AND localRevision != (SELECT revision FROM app_settings WHERE profileID = sync_operations.profileID)
                    THEN 'conflict'
                ELSE NULL END,
                nextAttemptAt = NULL
            WHERE profileID = ? AND entityType = 'settings' AND operation = 'upsert' AND state = 'syncing'
            """, arguments: [profileID.uuidString])
            return true
        }
    }

    func enqueue(_ operation: SynchronizationOperation) throws {
        try write { try SynchronizationOperationRecord(operation).insert($0, onConflict: .ignore) }
    }

    func enqueueLatestUpsert(_ operation: SynchronizationOperation) throws {
        try write { try enqueueLatestUpsert(operation, in: $0) }
    }

    func enqueueLatestUpsert(_ operation: SynchronizationOperation, in database: Database) throws {
        guard operation.operation == .upsert,
              operation.entityType != .tombstone,
              operation.baseRevision >= 0,
              operation.localRevision > operation.baseRevision
        else {
            throw LocalDatabaseError.constraintViolation
        }
        // A settings write and its enqueue can arrive separately. Do not let a
        // delayed enqueue supersede the operation for a newer durable settings row.
        if operation.entityType == .settings,
           let currentRevision = try Int64.fetchOne(
               database,
               sql: "SELECT revision FROM app_settings WHERE profileID = ?",
               arguments: [operation.profileID.uuidString]
           ), operation.localRevision < currentRevision
        {
            return
        }
        try database.execute(
            sql: """
            UPDATE sync_operations
            SET state = 'deleted', updatedAt = ?
            WHERE profileID = ?
              AND entityType = ?
              AND entityID = ?
              AND operation = 'upsert'
              AND state IN ('pending', 'failedRecoverable')
              AND (entityType != 'settings' OR (
                  attemptCount = 0 AND NOT EXISTS (
                      SELECT 1 FROM settings_outbound_requests r WHERE r.operationID = sync_operations.id
                  )
              ))
            """,
            arguments: [
                operation.updatedAt.timeIntervalSince1970,
                operation.profileID.uuidString,
                operation.entityType.rawValue,
                operation.entityID.uuidString,
            ]
        )
        try SynchronizationOperationRecord(operation).insert(database)
    }

    func enqueueInitialUpsertIfNeeded(_ operation: SynchronizationOperation) throws {
        guard operation.operation == .upsert,
              operation.baseRevision == 0,
              operation.localRevision == 1
        else {
            throw LocalDatabaseError.constraintViolation
        }
        try write { database in
            let acknowledged = try Int64.fetchOne(
                database,
                sql: """
                SELECT acknowledgedRemoteRevision
                FROM entity_revisions
                WHERE profileID = ? AND entityType = ? AND entityID = ?
                """,
                arguments: [
                    operation.profileID.uuidString,
                    operation.entityType.rawValue,
                    operation.entityID.uuidString,
                ]
            )
            // A conflicted or superseded upsert still owns its revision. In particular,
            // v12 preserves interrupted settings writes as conflicts during upgrade.
            // Never seed revision one again over existing upsert history.
            let hasPriorWork = try Bool.fetchOne(
                database,
                sql: """
                SELECT EXISTS (
                    SELECT 1 FROM sync_operations
                    WHERE profileID = ?
                      AND entityType = ?
                      AND entityID = ?
                      AND (operation = 'upsert'
                           OR state IN ('pending', 'syncing', 'failedRecoverable', 'authRequired'))
                )
                """,
                arguments: [
                    operation.profileID.uuidString,
                    operation.entityType.rawValue,
                    operation.entityID.uuidString,
                ]
            ) == true
            guard (acknowledged ?? 0) < operation.localRevision, !hasPriorWork else {
                return
            }
            try SynchronizationOperationRecord(operation).insert(database)
        }
    }

    func claimNextOperation(
        profileID: UUID,
        now: Date,
        settingsOwnership: SettingsWorkerLock? = nil
    ) throws -> SynchronizationOperation? {
        try pool.write { database in
            guard var record = try SynchronizationOperationRecord.fetchOne(
                database,
                sql: """
                SELECT * FROM sync_operations
                WHERE profileID = ?
                  AND state IN ('pending', 'failedRecoverable')
                  AND (? OR entityType != 'settings' OR operation != 'upsert')
                  AND (nextAttemptAt IS NULL OR nextAttemptAt <= ?)
                  AND NOT EXISTS (
                    SELECT 1 FROM sync_operations predecessor
                    WHERE sync_operations.entityType = 'settings'
                      AND predecessor.profileID = sync_operations.profileID
                      AND predecessor.entityType = 'settings'
                      AND predecessor.entityID = sync_operations.entityID
                      AND predecessor.localRevision < sync_operations.localRevision
                      AND predecessor.attemptCount > 0
                      AND predecessor.state NOT IN ('synced', 'deleted')
                  )
                  AND NOT EXISTS (
                    SELECT 1 FROM sync_operations inflight
                    WHERE inflight.profileID = sync_operations.profileID
                      AND inflight.entityType = sync_operations.entityType
                      AND inflight.entityID = sync_operations.entityID
                      AND inflight.state = 'syncing'
                  )
                ORDER BY createdAt, id
                LIMIT 1
                """,
                arguments: [profileID.uuidString, settingsOwnership != nil, now.timeIntervalSince1970]
            ) else {
                return nil
            }
            record.state = SynchronizationState.syncing.rawValue
            record.attemptCount += 1
            record.updatedAt = now.timeIntervalSince1970
            try record.update(database)
            return try record.domainValue()
        }
    }

    /// AUTH-1B.2 owner-scoped recovery of credential-parked operations.
    /// Resets authRequired rows to pending after verified matching
    /// authentication. The profile must already be bound to `owner`
    /// (verified by activation before this runs); a mismatch throws
    /// authorization and changes nothing. Identity, revisions,
    /// idempotency keys, attempt history, and queue order are preserved;
    /// only the parked state and its error bookkeeping are cleared.
    /// Call only from the verified-authentication resume path — never for
    /// a rejected candidate, a wrong account, or an offline-preserved
    /// session. Returns the recovered count.
    func recoverCredentialParkedOperations(profileID: UUID, owner: UUID, now: Date) throws -> Int {
        try pool.write { database in
            guard try String.fetchOne(
                database,
                sql: "SELECT accountUserID FROM local_profiles WHERE id = ?",
                arguments: [profileID.uuidString]
            ) == owner.uuidString else { throw RemoteMutationError.authorization }
            try database.execute(
                sql: """
                UPDATE sync_operations
                SET state = 'pending',
                    lastErrorCategory = NULL,
                    nextAttemptAt = NULL,
                    updatedAt = ?
                WHERE profileID = ? AND state = 'authRequired'
                """,
                arguments: [now.timeIntervalSince1970, profileID.uuidString]
            )
            return database.changesCount
        }
    }

    func saveOperation(_ operation: SynchronizationOperation) throws {
        try write { try SynchronizationOperationRecord(operation).update($0) }
    }

    func acknowledgeRemoteMutation(
        operation: SynchronizationOperation,
        acknowledgment: RemoteMutationAcknowledgment,
        issuedOperation: SynchronizationOperation? = nil
    ) throws {
        let issued = issuedOperation ?? operation
        guard acknowledgment.idempotencyKey == operation.idempotencyKey,
              acknowledgment.entityID == operation.entityID,
              acknowledgment.acceptedRevision == issued.localRevision
        else {
            throw LocalDatabaseError.constraintViolation
        }

        try write { database in
            guard var operationRecord = try SynchronizationOperationRecord.fetchOne(
                database,
                key: operation.id.uuidString
            ),
                operationRecord.profileID == operation.profileID.uuidString,
                operationRecord.entityType == operation.entityType.rawValue,
                operationRecord.entityID == operation.entityID.uuidString
            else {
                throw LocalDatabaseError.constraintViolation
            }

            if operation.entityType == .settings, operation.operation == .upsert {
                guard let data = try Data.fetchOne(
                    database,
                    sql: "SELECT request FROM settings_outbound_requests WHERE operationID = ?",
                    arguments: [operation.id.uuidString]
                ),
                    let snapshot = try? JSONDecoder().decode(SettingsRequestSnapshot.self, from: data),
                    snapshot.matches(operation, owner: snapshot.payload.ownerUserID),
                    snapshot.outboundOperation(from: operation) == issued
                else { throw LocalDatabaseError.constraintViolation }
            }

            operationRecord.state = operation.state.rawValue
            operationRecord.attemptCount = operation.attemptCount
            operationRecord.nextAttemptAt = operation.nextAttemptAt?.timeIntervalSince1970
            operationRecord.lastErrorCategory = operation.lastErrorCategory?.rawValue
            operationRecord.updatedAt = operation.updatedAt.timeIntervalSince1970
            try operationRecord.update(database)

            try EntityRevisionRecord(
                profileID: operation.profileID.uuidString,
                entityType: operation.entityType.rawValue,
                entityID: operation.entityID.uuidString,
                localRevision: max(
                    operation.localRevision,
                    Int64
                        .fetchOne(
                            database,
                            sql: """
                            SELECT localRevision FROM entity_revisions
                            WHERE profileID = ? AND entityType = ? AND entityID = ?
                            """,
                            arguments: [
                                operation.profileID.uuidString,
                                operation.entityType.rawValue,
                                operation.entityID.uuidString,
                            ]
                        ) ?? operation.localRevision
                ),
                acknowledgedRemoteRevision: acknowledgment.acceptedRevision,
                lastRemoteMutationID: acknowledgment.serverMutationID.uuidString
            ).save(database)

            if operation.entityType == .tombstone {
                guard let acknowledgedAt = acknowledgment.acknowledgedAt,
                      let purgeAfter = acknowledgment.purgeAfter,
                      purgeAfter >= acknowledgedAt,
                      var tombstone = try DeletionTombstoneRecord.fetchOne(
                          database,
                          key: operation.entityID.uuidString
                      ),
                      tombstone.profileID == operation.profileID.uuidString
                else {
                    throw LocalDatabaseError.constraintViolation
                }
                tombstone.acknowledgedAt = acknowledgedAt.timeIntervalSince1970
                tombstone.purgeAfter = purgeAfter.timeIntervalSince1970
                try tombstone.update(database)
            }
        }
    }

    /// Persist the exact settings request before it can reach the gateway. Older
    /// attempted operations without a snapshot have an unknowable delivery outcome.
    func settingsRequestSnapshot(
        operation: SynchronizationOperation,
        owner: UUID,
        payload: RemoteSettingsDTO?
    ) throws -> (SynchronizationOperation, RemoteSettingsDTO) {
        try pool.write { database in
            guard try String.fetchOne(
                database,
                sql: "SELECT accountUserID FROM local_profiles WHERE id = ?",
                arguments: [operation.profileID.uuidString]
            ) == owner.uuidString else { throw RemoteMutationError.authorization }
            if let data = try Data.fetchOne(
                database,
                sql: "SELECT request FROM settings_outbound_requests WHERE operationID = ?",
                arguments: [operation.id.uuidString]
            ) {
                let snapshot = try JSONDecoder().decode(SettingsRequestSnapshot.self, from: data)
                guard snapshot.matches(operation, owner: owner) else { throw RemoteMutationError.staleResponse }
                return (snapshot.outboundOperation(from: operation), snapshot.payload)
            }
            guard operation.attemptCount == 1, let payload,
                  payload.ownerUserID == owner, payload.id == operation.entityID,
                  payload.revision == operation.localRevision,
                  try Int64.fetchOne(
                      database,
                      sql: "SELECT revision FROM app_settings WHERE profileID = ?",
                      arguments: [operation.profileID.uuidString]
                  ) == operation.localRevision
            else { throw RemoteMutationError.staleResponse }
            let base = try Int64.fetchOne(
                database,
                sql: """
                SELECT acknowledgedRemoteRevision FROM entity_revisions
                WHERE profileID = ? AND entityType = 'settings' AND entityID = ?
                """,
                arguments: [operation.profileID.uuidString, operation.entityID.uuidString]
            ) ?? 0
            guard base >= 0, base < Int64.max else { throw RemoteMutationError.validation }
            let outboundPayload = RemoteSettingsDTO(
                id: payload.id,
                ownerUserID: payload.ownerUserID,
                preferredGroundingAssetID: payload.preferredGroundingAssetID,
                preferredModality: payload.preferredModality,
                hapticsEnabled: payload.hapticsEnabled,
                defaultSleepSupport: payload.defaultSleepSupport,
                defaultPostEpisodeSupport: payload.defaultPostEpisodeSupport,
                revision: base + 1
            )
            let snapshot = SettingsRequestSnapshot(
                operation: operation,
                payload: outboundPayload,
                outboundBaseRevision: base
            )
            try database.execute(
                sql: "INSERT INTO settings_outbound_requests (operationID, request) VALUES (?, ?)",
                arguments: [operation.id.uuidString, JSONEncoder().encode(snapshot)]
            )
            return (snapshot.outboundOperation(from: operation), outboundPayload)
        }
    }

    func operations(profileID: UUID) throws -> [SynchronizationOperation] {
        try pool.read { database in
            try SynchronizationOperationRecord
                .filter(Column("profileID") == profileID.uuidString)
                .order(Column("createdAt"))
                .fetchAll(database)
                .map { try $0.domainValue() }
        }
    }

    func saveEntityRevision(_ revision: EntityRevision) throws {
        guard revision.localRevision > 0 else {
            throw Phase1BValidationError.invalidRevision
        }
        try write { database in
            try EntityRevisionRecord(
                profileID: revision.profileID.uuidString,
                entityType: revision.entityType.rawValue,
                entityID: revision.entityID.uuidString,
                localRevision: revision.localRevision,
                acknowledgedRemoteRevision: revision.acknowledgedRemoteRevision,
                lastRemoteMutationID: revision.lastRemoteMutationID?.uuidString
            ).save(database)
        }
    }

    func entityRevision(
        profileID: UUID,
        entityType: SyncEntityType,
        entityID: UUID
    ) throws -> EntityRevision? {
        try pool.read { database in
            guard let record = try EntityRevisionRecord.fetchOne(
                database,
                key: [
                    "profileID": profileID.uuidString,
                    "entityType": entityType.rawValue,
                    "entityID": entityID.uuidString,
                ]
            ) else {
                return nil
            }
            return EntityRevision(
                profileID: profileID,
                entityType: entityType,
                entityID: entityID,
                localRevision: record.localRevision,
                acknowledgedRemoteRevision: record.acknowledgedRemoteRevision,
                lastRemoteMutationID: record.lastRemoteMutationID.flatMap(UUID.init(uuidString:))
            )
        }
    }

    func tombstones(profileID: UUID) throws -> [DeletionTombstone] {
        try pool.read { database in
            try DeletionTombstoneRecord
                .filter(Column("profileID") == profileID.uuidString)
                .order(Column("deletedAt"))
                .fetchAll(database)
                .compactMap { record in
                    guard let id = UUID(uuidString: record.id),
                          let entityID = UUID(uuidString: record.entityID),
                          let entityType = SyncEntityType(rawValue: record.entityType)
                    else {
                        return nil
                    }
                    return DeletionTombstone(
                        id: id,
                        profileID: profileID,
                        entityType: entityType,
                        entityID: entityID,
                        deletedRevision: record.deletedRevision,
                        deletedAt: Date(timeIntervalSince1970: record.deletedAt),
                        acknowledgedAt: record.acknowledgedAt.map(Date.init(timeIntervalSince1970:)),
                        purgeAfter: Date(timeIntervalSince1970: record.purgeAfter)
                    )
                }
        }
    }

    func tombstone(id: UUID, profileID: UUID) throws -> DeletionTombstone? {
        try pool.read { database in
            guard let record = try DeletionTombstoneRecord.fetchOne(
                database,
                key: id.uuidString
            ),
                record.profileID == profileID.uuidString,
                let entityID = UUID(uuidString: record.entityID),
                let entityType = SyncEntityType(rawValue: record.entityType)
            else {
                return nil
            }
            return DeletionTombstone(
                id: id,
                profileID: profileID,
                entityType: entityType,
                entityID: entityID,
                deletedRevision: record.deletedRevision,
                deletedAt: Date(timeIntervalSince1970: record.deletedAt),
                acknowledgedAt: record.acknowledgedAt.map(Date.init(timeIntervalSince1970:)),
                purgeAfter: Date(timeIntervalSince1970: record.purgeAfter)
            )
        }
    }

    func acknowledgeTombstone(id: UUID, at date: Date, purgeAfter: Date) throws {
        try write { database in
            guard var record = try DeletionTombstoneRecord.fetchOne(
                database,
                key: id.uuidString
            ), purgeAfter >= date else {
                throw LocalDatabaseError.constraintViolation
            }
            record.acknowledgedAt = date.timeIntervalSince1970
            record.purgeAfter = purgeAfter.timeIntervalSince1970
            try record.update(database)
        }
    }

    @discardableResult
    func purgeAcknowledgedTombstones(before cutoff: Date) throws -> Int {
        try pool.write { database in
            try DeletionTombstoneRecord
                .filter(Column("acknowledgedAt") != nil)
                .filter(Column("purgeAfter") <= cutoff.timeIntervalSince1970)
                .deleteAll(database)
        }
    }
}

private nonisolated struct SettingsRequestSnapshot: Codable {
    let id: UUID
    let profileID: UUID
    let entityID: UUID
    let idempotencyKey: UUID
    let baseRevision: Int64
    let localRevision: Int64
    let operationKind: SyncOperationKind
    let payload: RemoteSettingsDTO
    let outboundBaseRevision: Int64?

    init(operation: SynchronizationOperation, payload: RemoteSettingsDTO, outboundBaseRevision: Int64) {
        id = operation.id
        profileID = operation.profileID
        entityID = operation.entityID
        idempotencyKey = operation.idempotencyKey
        baseRevision = operation.baseRevision
        localRevision = operation.localRevision
        operationKind = operation.operation
        self.payload = payload
        self.outboundBaseRevision = outboundBaseRevision
    }

    func outboundOperation(from operation: SynchronizationOperation) -> SynchronizationOperation {
        SynchronizationOperation(
            id: operation.id,
            profileID: operation.profileID,
            entityType: operation.entityType,
            entityID: operation.entityID,
            operation: operation.operation,
            idempotencyKey: operation.idempotencyKey,
            baseRevision: outboundBaseRevision ?? baseRevision,
            localRevision: outboundBaseRevision.map { $0 + 1 } ?? localRevision,
            state: operation.state,
            attemptCount: operation.attemptCount,
            nextAttemptAt: operation.nextAttemptAt,
            lastErrorCategory: operation.lastErrorCategory,
            createdAt: operation.createdAt,
            updatedAt: operation.updatedAt
        )
    }

    func matches(_ operation: SynchronizationOperation, owner: UUID) -> Bool {
        id == operation.id && profileID == operation.profileID && entityID == operation.entityID &&
            idempotencyKey == operation.idempotencyKey && baseRevision == operation.baseRevision &&
            localRevision == operation.localRevision && operationKind == operation.operation &&
            operation.entityType == .settings && payload.ownerUserID == owner &&
            payload.id == entityID && payload.revision == (outboundBaseRevision.map { $0 + 1 } ?? localRevision)
    }
}
