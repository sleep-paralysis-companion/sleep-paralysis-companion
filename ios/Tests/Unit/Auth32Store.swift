import Darwin
import Foundation
import GRDB
@testable import SleepParalysisCompanion
import SQLite3

/// A short-lived, existing-only connection. No pool, URL, or SQL escapes this boundary.
nonisolated enum Auth32Store {
    static func perform(
        _ action: Auth32Action,
        url: URL,
        owner: (profile: UUID, subject: UUID),
        verify: () throws -> Void,
        commit: () throws -> Void
    ) throws -> String? {
        let writable = switch action {
        case .inspect, .read: false
        case .edit, .delete: true
        case let .replay(action): action.writable
        }
        return try transaction(
            target: (url, owner),
            writable: writable,
            verify: verify,
            commit: commit
        ) {
            try apply(action, handle: $0, profile: owner.profile)
        }
    }

    static func inspectExisting(
        _ directory: URL,
        binding: Auth32Binding,
        verify: () throws -> Void
    ) throws -> (Int32, Data) {
        try transaction(
            target: (directory.appendingPathComponent("store"), (binding.profile, binding.principal.subject)),
            writable: false,
            verify: verify,
            commit: {},
            body: { db in
                if binding.originals == nil {
                    let sql = "SELECT 1 FROM personal_audio_clip_metadata WHERE availability = 'ready' LIMIT 1"
                    guard try rows(db, sql).isEmpty else { throw Auth32Error.incomplete }
                }
                guard try rows(db, "SELECT profileID FROM app_settings") == [[binding.profile.uuidString]]
                else { throw Auth32Error.ownership }
                return try (Auth34Store.ordinal(db), Auth34Store.witness(db))
            }
        )
    }

    static func transitionExisting(
        _ url: URL,
        mapping: Auth34Mapping,
        operation: Auth34Store.Operation,
        verify: () throws -> Void,
        commit: () throws -> Void
    ) throws -> Auth34Snapshot {
        let binding = mapping.binding
        return try transaction(
            target: (url, (binding.profile, binding.principal.subject)),
            writable: operation != .confirm,
            verify: verify,
            commit: commit
        ) { db in
            try Auth34Store.open(db, mapping: mapping, operation: operation)
        }
    }

    private static func transaction<Value>(
        target: (URL, (profile: UUID, subject: UUID)),
        writable: Bool,
        verify: () throws -> Void,
        commit: () throws -> Void,
        body: (OpaquePointer) throws -> Value
    ) throws -> Value {
        let (url, owner) = target
        var handle: OpaquePointer?
        let flags = (writable ? SQLITE_OPEN_READWRITE : SQLITE_OPEN_READONLY) | SQLITE_OPEN_NOFOLLOW
        let status = sqlite3_open_v2(url.path, &handle, flags, nil)
        guard status == SQLITE_OK, let handle else {
            if let handle {
                sqlite3_close(handle)
            }
            throw status == SQLITE_CANTOPEN ? Auth32Error.missing : Auth32Error.locked
        }
        var closed = false
        defer {
            if !closed {
                sqlite3_close(handle)
            }
        }
        try verify()
        try confirmLocation(handle)
        try validateHeader(url)
        try execute(handle, "PRAGMA foreign_keys = ON")
        try execute(handle, writable ? "BEGIN IMMEDIATE" : "BEGIN")
        do {
            try validate(handle, profile: owner.profile, subject: owner.subject)
            try verify()
            try confirmLocation(handle)
            let result = try body(handle)
            try verify()
            try confirmLocation(handle)
            if writable {
                try commit()
            }
            try execute(handle, "COMMIT")
            guard sqlite3_close(handle) == SQLITE_OK else { throw Auth32Error.locked }
            closed = true
            return result
        } catch {
            try? execute(handle, "ROLLBACK")
            throw error
        }
    }

    private static func confirmLocation(_ handle: OpaquePointer) throws {
        // Ask SQLite's own VFS whether the open file still names this inode.
        var moved: Int32 = 1
        guard sqlite3_file_control(handle, "main", SQLITE_FCNTL_HAS_MOVED, &moved) == SQLITE_OK,
              moved == 0 else { throw Auth32Error.unsafe }
    }

    private static func validateHeader(_ url: URL) throws {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard descriptor >= 0 else { throw Auth32Error.unsafe }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1 else {
            throw Auth32Error.unsafe
        }
        if info.st_size == 0 {
            throw Auth32Error.empty
        }
        var bytes = [UInt8](repeating: 0, count: 16)
        let count = read(descriptor, &bytes, bytes.count)
        guard count == 16, bytes == Array("SQLite format 3\0".utf8) else { throw Auth32Error.corrupt }
    }

    static func validate(_ db: OpaquePointer, profile: UUID, subject: UUID, historical: Bool = false) throws {
        guard try rows(db, "PRAGMA integrity_check") == [["ok"]],
              try rows(db, "PRAGMA foreign_key_check").isEmpty else { throw Auth32Error.corrupt }
        if try rows(db, "PRAGMA page_count") == [["0"]] {
            throw Auth32Error.empty
        }
        let version = try rows(db, "SELECT schema_version FROM spc_schema_metadata WHERE singleton = 1")
        guard let value = version.first?.first.flatMap(Int.init) else { throw Auth32Error.corrupt }
        let requiresMigration = (10 ..< LocalSchema.currentVersion).contains(value)
        if !historical, requiresMigration {
            throw Auth32Error.migration
        }
        guard (historical && requiresMigration) || value == LocalSchema.currentVersion else {
            throw Auth32Error.version
        }
        let reference = try DatabaseQueue()
        defer { try? reference.close() }
        let migrator = LocalSchema.migrator()
        try migrator.migrate(reference, upTo: migrator.migrations[value - 1])
        let expected = try reference.read { database in
            try Row.fetchAll(
                database,
                sql: "SELECT type, name, tbl_name, sql FROM sqlite_master WHERE sql IS NOT NULL ORDER BY type, name"
            )
            .map { row in (0 ..< 4).map { (row[$0] as String?) ?? "" } }
        }
        guard try rows(
            db,
            "SELECT type, name, tbl_name, sql FROM sqlite_master WHERE sql IS NOT NULL ORDER BY type, name"
        ) == expected,
            try rows(db, "SELECT identifier FROM grdb_migrations ORDER BY rowid") == reference.read({ database in
                try String.fetchAll(database, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid")
                    .map { [$0] }
            }) else { throw Auth32Error.corrupt }
        let profileID = profile.uuidString
        let subjectID = subject.uuidString
        guard try rows(db, "SELECT id, ownership, accountUserID, accountLinkState FROM local_profiles") ==
            [[profileID, "accountLinked", subjectID, "linked"]],
            try rows(db, "SELECT profileID, userID, requiresReauthentication FROM account_bindings") ==
            [[profileID, subjectID, "0"]],
            try rows(db, "SELECT state FROM conversion_checkpoints WHERE state <> 'linked'").isEmpty,
            try rows(db, "SELECT expectedUserID FROM conversion_checkpoints WHERE expectedUserID <> ?", [subjectID])
            .isEmpty,
            try rows(db, "SELECT accountUserID FROM questionnaire_drafts WHERE accountUserID <> ?", [subjectID])
            .isEmpty,
            try rows(db, "SELECT accountUserID FROM persona_answer_aggregates WHERE accountUserID <> ?", [subjectID])
            .isEmpty
        else { throw Auth32Error.ownership }
        guard value >= 12 else { return }
        let frozen = try rows(
            db,
            """
                SELECT r.operationID, CAST(r.request AS TEXT), s.profileID, s.entityID, s.idempotencyKey,
                s.baseRevision, s.localRevision, s.operation, s.entityType FROM settings_outbound_requests r
                JOIN sync_operations s ON s.id = r.operationID
            """
        )
        for item in frozen {
            guard item.count == 9, let data = item[1].data(using: .utf8),
                  let snapshot = try? JSONDecoder().decode(FrozenRequest.self, from: data),
                  snapshot.id.uuidString == item[0], snapshot.profileID.uuidString == profileID,
                  item[2] == profileID, item[3] == profileID, snapshot.entityID == profile,
                  snapshot.payload.id == profile, snapshot.payload.ownerUserID == subject,
                  snapshot.idempotencyKey.uuidString == item[4], String(snapshot.baseRevision) == item[5],
                  String(snapshot.localRevision) == item[6], snapshot.operationKind.rawValue == item[7],
                  item[8] == "settings",
                  snapshot.outboundBaseRevision != Int64.max,
                  snapshot.payload.revision == (snapshot.outboundBaseRevision.map { $0 + 1 } ?? snapshot.localRevision)
            else { throw Auth32Error.ownership }
        }
    }

    private struct FrozenRequest: Decodable {
        let id: UUID
        let profileID: UUID
        let entityID: UUID
        let idempotencyKey: UUID
        let baseRevision: Int64
        let localRevision: Int64
        let operationKind: SyncOperationKind
        let outboundBaseRevision: Int64?
        let payload: RemoteSettingsDTO
    }

    private static func apply(_ action: Auth32Action, handle: OpaquePointer, profile: UUID) throws -> String? {
        let key = profile.uuidString
        switch action {
        case .inspect:
            return nil
        case let .replay(action):
            return try action.apply(handle, profile: profile)
        case let .read(entity):
            return try rows(
                handle,
                """
                SELECT COALESCE(note, '') FROM submitted_checkins
                WHERE id = ? AND profileID = ? AND deletedAt IS NULL
                """,
                [entity.uuidString, key]
            ).first?.first
        case let .edit(entity, note):
            let id = entity.uuidString
            guard !note.isEmpty, !note.utf8.contains(0), note.count <= 500 else {
                throw Auth32Error.conflict
            }
            try execute(
                handle,
                """
                    UPDATE submitted_checkins SET note = ?, revision = revision + 1, updatedAt = MAX(updatedAt,
                    ?) WHERE id = ? AND profileID = ? AND deletedAt IS NULL
                """,
                [note, String(Date().timeIntervalSince1970), id, key]
            )
            guard sqlite3_changes(handle) == 1 else { throw Auth32Error.conflict }
            return nil
        case let .delete(entity):
            let id = entity.uuidString
            let now = Date().timeIntervalSince1970
            let tombstone = UUID().uuidString
            try execute(
                handle,
                """
                    UPDATE submitted_checkins SET deletedAt = ?, updatedAt = MAX(updatedAt, ?), revision =
                    revision + 1 WHERE id = ? AND profileID = ? AND deletedAt IS NULL
                """,
                [String(now), String(now), id, key]
            )
            guard sqlite3_changes(handle) == 1 else { return nil }
            try execute(
                handle,
                """
                    INSERT INTO deletion_tombstones (id, profileID, entityType, entityID, deletedRevision,
                    deletedAt, purgeAfter) SELECT ?, profileID, 'checkIn', id, revision, ?, ? FROM
                    submitted_checkins WHERE id = ? AND profileID = ?
                """,
                [tombstone, String(now), String(now + 30 * 86400), id, key]
            )
            try execute(
                handle,
                """
                    INSERT INTO sync_operations (id, profileID, entityType, entityID, operation, idempotencyKey,
                    baseRevision, localRevision, state, attemptCount, createdAt, updatedAt) SELECT ?, profileID,
                    'tombstone', ?, 'delete', ?, revision - 1, revision, 'pending', 0, ?, ? FROM
                    submitted_checkins WHERE id = ? AND profileID = ?
                """,
                [UUID().uuidString, tombstone, UUID().uuidString, String(now), String(now), id, key]
            )
            return nil
        }
    }

    static func execute(_ db: OpaquePointer, _ sql: String, _ args: [String] = []) throws {
        _ = try rows(db, sql, args)
    }

    static func rows(_ db: OpaquePointer, _ sql: String, _ args: [String] = []) throws -> [[String]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw Auth32Error.corrupt
        }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, argument) in args.enumerated() {
            guard sqlite3_bind_text(statement, Int32(index + 1), argument, -1, transient) == SQLITE_OK else {
                throw Auth32Error.transaction
            }
        }
        var result: [[String]] = []
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE {
                return result
            }
            guard status == SQLITE_ROW else { throw Auth32Error.transaction }
            try result.append((0 ..< sqlite3_column_count(statement)).map { index in
                guard let text = sqlite3_column_text(statement, index) else { throw Auth32Error.corrupt }
                let count = Int(sqlite3_column_bytes(statement, index))
                let bytes = UnsafeBufferPointer(start: text, count: count)
                guard !bytes.contains(0), let value = String(bytes: bytes, encoding: .utf8) else {
                    throw Auth32Error.corrupt
                }
                return value
            })
        }
    }
}
