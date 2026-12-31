import Foundation
import GRDB
@testable import SleepParalysisCompanion
import SQLite3

/// Existing-only SQLite operations for disposable migration fixtures. Callers hold exclusion.
nonisolated enum Auth33Database {
    private static func location(_ root: URL) throws -> URL {
        _ = try Auth32Identity(root, directory: true)
        let url = root.appendingPathComponent("store")
        _ = try Auth32Identity(url)
        return url
    }

    private static func open(_ url: URL, flags: Int32) throws -> OpaquePointer {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, flags | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK,
              let handle
        else {
            if let handle {
                sqlite3_close(handle)
            }
            throw Auth32Error.locked
        }
        return handle
    }

    static func inspect(_ root: URL, principal: Auth32Principal, profile: UUID) throws -> Auth3Observation {
        let url = try location(root)
        let identity = try Auth32Identity(url)
        let handle = try open(url, flags: SQLITE_OPEN_READONLY)
        defer { sqlite3_close(handle) }
        guard sqlite3_exec(handle, "PRAGMA foreign_keys = ON; BEGIN", nil, nil, nil) == SQLITE_OK else {
            throw Auth32Error.corrupt
        }
        defer { sqlite3_exec(handle, "ROLLBACK", nil, nil, nil) }
        try Auth32Store.validate(handle, profile: profile, subject: principal.subject, historical: true)
        var config = Configuration()
        config.readonly = true
        let reader = try DatabaseQueue(path: url.path, configuration: config)
        defer { try? reader.close() }
        let result = try Auth3Observation.read(reader, root: root)
        guard try Auth32Identity(url) == identity else { throw Auth32Error.stale }
        return result
    }

    static func backup(from source: URL, to destination: URL, progress: () throws -> Void) throws {
        let sourceURL = try location(source)
        let destinationURL = try location(destination)
        let sourceIdentity = try Auth32Identity(sourceURL)
        let destinationIdentity = try Auth32Identity(destinationURL)
        guard sourceIdentity != destinationIdentity,
              try FileManager.default.attributesOfItem(atPath: destinationURL.path)[.size] as? NSNumber == 0
        else {
            throw Auth32Error.unsafe
        }
        let input = try open(sourceURL, flags: SQLITE_OPEN_READONLY)
        defer { sqlite3_close(input) }
        let output = try open(destinationURL, flags: SQLITE_OPEN_READWRITE)
        defer { sqlite3_close(output) }
        // This is a new private destination with no other handles. Keep SQLite's
        // WAL index in memory during the transition back to rollback journaling.
        guard sqlite3_exec(output, "PRAGMA locking_mode = EXCLUSIVE", nil, nil, nil) == SQLITE_OK else {
            throw Auth32Error.locked
        }
        guard let backup = sqlite3_backup_init(output, "main", input, "main") else { throw Auth32Error.corrupt }
        var finished = false
        defer {
            if !finished {
                sqlite3_backup_finish(backup)
            }
        }
        while true {
            let status = sqlite3_backup_step(backup, 1)
            guard status == SQLITE_OK || status == SQLITE_DONE else { throw Auth32Error.locked }
            try progress()
            if status == SQLITE_DONE {
                break
            }
        }
        let result = sqlite3_backup_finish(backup)
        finished = true
        guard result == SQLITE_OK else { throw Auth32Error.corrupt }
        guard sqlite3_exec(output, "PRAGMA journal_mode = DELETE", nil, nil, nil) == SQLITE_OK,
              try Auth32Identity(sourceURL) == sourceIdentity,
              try Auth32Identity(destinationURL) == destinationIdentity else { throw Auth32Error.stale }
    }

    static func upgrade(_ root: URL, to version: Int) throws {
        let url = try location(root)
        let identity = try Auth32Identity(url)
        var config = Configuration()
        config.foreignKeysEnabled = true
        let queue = try DatabaseQueue(path: url.path, configuration: config)
        defer { try? queue.close() }
        let current = try queue.read { db in
            try Int.fetchOne(db, sql: "SELECT schema_version FROM spc_schema_metadata WHERE singleton = 1")
        }
        guard let current, (10 ..< LocalSchema.currentVersion).contains(current), version == current + 1 else {
            throw Auth32Error.version
        }
        let migrator = LocalSchema.migrator()
        let history = try queue.read { db in
            try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid")
        }
        guard history == Array(migrator.migrations.prefix(current)) else { throw Auth32Error.corrupt }
        try migrator.migrate(queue, upTo: migrator.migrations[version - 1])
        guard try Auth32Identity(url) == identity else { throw Auth32Error.stale }
    }

    static func compare(_ original: Auth3Observation, _ upgraded: Auth3Observation) throws {
        let migrator = LocalSchema.migrator()
        guard (10 ... LocalSchema.currentVersion).contains(original.version),
              (original.version ... LocalSchema.currentVersion).contains(upgraded.version),
              original.history == Array(migrator.migrations.prefix(original.version)),
              upgraded.history == Array(migrator.migrations.prefix(upgraded.version))
        else {
            throw Auth32Error.corrupt
        }
        let reference = try DatabaseQueue()
        defer { try? reference.close() }
        try migrator.migrate(reference, upTo: migrator.migrations[original.version - 1])
        let columns = try reference.read { db in
            try Dictionary(uniqueKeysWithValues: ["spc_schema_metadata", "sync_operations"].map { table in
                try (table, db.columns(in: table).map(\.name))
            })
        }
        guard let metadata = columns["spc_schema_metadata"],
              let schemaIndex = metadata.firstIndex(of: "schema_version"),
              let sync = columns["sync_operations"],
              let entity = sync.firstIndex(of: "entityType"), let operation = sync.firstIndex(of: "operation"),
              let attempts = sync.firstIndex(of: "attemptCount"), let state = sync.firstIndex(of: "state"),
              let error = sync.firstIndex(of: "lastErrorCategory"), let next = sync.firstIndex(of: "nextAttemptAt")
        else { throw Auth32Error.corrupt }
        var expected = original.tables
        guard var metaRows = expected["spc_schema_metadata"], metaRows.count == 1,
              metaRows[0].count > schemaIndex else { throw Auth32Error.corrupt }
        metaRows[0][schemaIndex] = upgraded.version.databaseValue
        expected["spc_schema_metadata"] = metaRows
        expected["grdb_migrations"] = upgraded.history.map { [$0.databaseValue] }
        guard original.tables["grdb_migrations"] == original.history.map({ [$0.databaseValue] }) else {
            throw Auth32Error.corrupt
        }
        let additions = [(11, "app_settings", 1), (13, "alarm_preferences", 1), (14, "local_profiles", 0)]
        for (version, table, value) in additions
            where original.version < version && upgraded.version >= version
        {
            expected[table] = expected[table]?.map { $0 + [value.databaseValue] }
        }
        if original.version < 12, upgraded.version >= 12 {
            expected["settings_outbound_requests"] = []
            expected["sync_operations"] = try expected["sync_operations"]?.map { row in
                guard row.count > max(entity, operation, attempts, state, error, next) else {
                    throw Auth32Error.corrupt
                }
                var result = row
                if row[entity] == "settings".databaseValue, row[operation] == "upsert".databaseValue,
                   let count = Int64.fromDatabaseValue(row[attempts]), count > 0,
                   ["pending", "syncing", "failedRecoverable", "deleted"].contains(where: {
                       row[state] == $0.databaseValue
                   })
                {
                    result[state] = "conflicted".databaseValue
                    result[error] = "conflict".databaseValue
                    result[next] = DatabaseValue.null
                }
                return result
            }
        }
        guard expected == upgraded.tables else { throw Auth32Error.corrupt }
    }

    static func clips(_ root: URL) throws -> [UUID: Int64] {
        let url = try location(root)
        var config = Configuration()
        config.readonly = true
        let reader = try DatabaseQueue(path: url.path, configuration: config)
        defer { try? reader.close() }
        return try reader.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT id, byteCount, availability FROM personal_audio_clip_metadata")
            var result: [UUID: Int64] = [:]
            for row in rows {
                let availability: String = row["availability"]
                guard ["ready", "unavailable", "corrupt"].contains(availability),
                      let id = UUID(uuidString: row["id"]), result[id] == nil else { throw Auth32Error.corrupt }
                if availability == "ready" {
                    let size: Int64 = row["byteCount"]
                    guard size >= 0 else { throw Auth32Error.corrupt }
                    result[id] = size
                }
            }
            return result
        }
    }
}
