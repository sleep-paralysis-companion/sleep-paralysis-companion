import CryptoKit
import Foundation
import GRDB

nonisolated struct Auth3Observation: Equatable, Sendable {
    let tables: [String: [[DatabaseValue]]]
    let history: [String]
    let marker: Data?
    let version: Int

    static func read(_ reader: some DatabaseReader, site: Auth3Site) throws -> Self {
        try site.requireExisting()
        return try read(reader, root: site.root)
    }

    static func read(_ reader: some DatabaseReader, root: URL) throws -> Self {
        guard reader.path == root.appendingPathComponent("store").path else { throw Auth3Failure.location }
        return try reader.read { database in
            guard try String.fetchAll(database, sql: "PRAGMA integrity_check") == ["ok"],
                  try Row.fetchAll(database, sql: "PRAGMA foreign_key_check").isEmpty,
                  let version = try Int.fetchOne(
                      database,
                      sql: "SELECT schema_version FROM spc_schema_metadata WHERE singleton = 1"
                  )
            else { throw Auth3Failure.integrity }
            let names = try String.fetchAll(database, sql: """
            SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'
            """)
            var tables: [String: [[DatabaseValue]]] = [:]
            for name in names {
                let order = name == "sync_operations" ? "createdAt, id" : "rowid"
                let rows = try Row.fetchAll(
                    database,
                    sql: "SELECT * FROM \(name.quotedDatabaseIdentifier) ORDER BY \(order)"
                )
                tables[name] = rows.map { row in row.map(\.1) }
            }
            let history = try String.fetchAll(database, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid")
            let markerURL = root.appendingPathComponent("marker")
            let marker = FileManager.default
                .fileExists(atPath: markerURL.path) ? try Data(contentsOf: markerURL) : nil
            return Self(tables: tables, history: history, marker: marker, version: version)
        }
    }
}

extension Auth3Observation {
    /// Stable, typed and length-delimited across tables; the root-bound marker is external.
    var fingerprint: Data {
        var bytes = Data()
        func integer(_ number: UInt64) {
            var bigEndian = number.bigEndian
            withUnsafeBytes(of: &bigEndian) { bytes.append(contentsOf: $0) }
        }
        func field(_ data: Data) {
            integer(UInt64(data.count))
            bytes.append(data)
        }
        integer(UInt64(version))
        integer(UInt64(history.count))
        for name in history {
            field(Data(name.utf8))
        }
        integer(UInt64(tables.count))
        for name in tables.keys.sorted() {
            field(Data(name.utf8))
            let rows = tables[name] ?? []
            integer(UInt64(rows.count))
            for row in rows {
                integer(UInt64(row.count))
                for value in row {
                    switch value.storage {
                    case .null:
                        field(Data([0]))
                    case let .int64(number):
                        var encoded = Data([1])
                        var bits = UInt64(bitPattern: number).bigEndian
                        withUnsafeBytes(of: &bits) { encoded.append(contentsOf: $0) }
                        field(encoded)
                    case let .double(number):
                        var encoded = Data([2])
                        var bits = number.bitPattern.bigEndian
                        withUnsafeBytes(of: &bits) { encoded.append(contentsOf: $0) }
                        field(encoded)
                    case let .string(string):
                        field(Data([3]) + Data(string.utf8))
                    case let .blob(blob):
                        field(Data([4]) + blob)
                    }
                }
            }
        }
        return Data(SHA256.hash(data: bytes))
    }
}
