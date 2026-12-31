import Foundation
import GRDB
@testable import SleepParalysisCompanion

/// Experimental older-reader refusal marker. It is never a substitute for the recovery copy.
nonisolated enum Auth33Fence {
    static func prepare(_ url: URL) throws {
        let identity = try Auth32Identity(url)
        try Auth32Files.check(url, as: Auth32Files.owner)
        guard try Auth32Files.contents(url).isEmpty else { throw Auth32Error.conflict }
        let queue = try DatabaseQueue(path: url.path)
        do {
            try queue.write { db in
                try db.execute(sql: """
                CREATE TABLE spc_schema_metadata (singleton INTEGER PRIMARY KEY, schema_version INTEGER NOT NULL);
                INSERT INTO spc_schema_metadata VALUES (1, 2147483647);
                """)
            }
            try queue.close()
        } catch {
            try? queue.close()
            throw error
        }
        guard try Auth32Identity(url) == identity else { throw Auth32Error.unsafe }
        try Auth32Files.check(url, as: Auth32Files.owner)
        let handle = try FileHandle(forWritingTo: url)
        try handle.synchronize()
        try handle.close()
        try verify(url)
    }

    static func verify(_ url: URL) throws {
        let identity = try Auth32Identity(url)
        try Auth32Files.check(url, as: Auth32Files.owner)
        var config = Configuration()
        config.readonly = true
        let queue = try DatabaseQueue(path: url.path, configuration: config)
        defer { try? queue.close() }
        try queue.read { db in
            let names = try String.fetchAll(
                db,
                sql: "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name"
            )
            let version = try Int.fetchOne(
                db,
                sql: "SELECT schema_version FROM spc_schema_metadata WHERE singleton = 1"
            )
            let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM spc_schema_metadata")
            let integrity = try String.fetchOne(db, sql: "PRAGMA integrity_check")
            guard names == ["spc_schema_metadata"], version == 2_147_483_647, count == 1, integrity == "ok"
            else { throw Auth32Error.corrupt }
        }
        guard try Auth32Identity(url) == identity else { throw Auth32Error.unsafe }
    }
}
