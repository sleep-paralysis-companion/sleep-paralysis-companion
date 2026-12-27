import CryptoKit
import Darwin
import Foundation
import SQLite3

/// This ordinal is meaningful only paired with the exact registered store and
/// an exclusive, durable reservation. It is never an authorization by itself.
nonisolated struct Auth34Mapping: Codable, Equatable, Sendable {
    let binding: Auth32Binding
    let prior: Int32
    let witness: Data
}

nonisolated struct Auth34Snapshot: Equatable, Sendable {
    struct Entry: Equatable, Sendable {
        let note: String?
        let revision: Int64
    }

    let binding: Auth32Binding
    let receipt: Int32
    let completedSetup: Bool
    let checkIns: [UUID: Entry]
}

nonisolated enum Auth34Store {
    /// A sidecar-free WAL main could be an old image after a lost commit.
    /// No immutable shortcut, creation or checkpoint is allowed during lookup.
    static func walMode(_ directory: URL, binding: Auth32Binding) throws -> Bool {
        let url = directory.appendingPathComponent("store")
        guard try Auth32Identity(directory, directory: true) == binding.directory,
              try Auth32Identity(url) == binding.main
        else { throw Auth32Error.stale }
        try Auth32Files.check(directory, as: Auth32Files.owner)
        try Auth32Files.check(url, as: Auth32Files.owner)
        let descriptor = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw Auth32Error.locked }
        defer { close(descriptor) }
        var versions = [UInt8](repeating: 0, count: 2)
        guard pread(descriptor, &versions, 2, 18) == 2, try Auth32Identity(url) == binding.main else {
            throw Auth32Error.corrupt
        }
        let names = try Set(FileManager.default.contentsOfDirectory(atPath: directory.path))
        guard !names.contains("store-journal") else { throw Auth32Error.incomplete }
        let pair: Set = ["store-wal", "store-shm"]
        if versions == [1, 1], pair.isDisjoint(with: names) {
            return false
        }
        guard versions == [2, 2], pair.isSubset(of: names) else { throw Auth32Error.incomplete }
        for name in pair {
            _ = try Auth32Identity(directory.appendingPathComponent(name))
        }
        // An uninitialized SHM paired with a WAL cannot prove which log
        // belonged to this main; do not let SQLite initialize it on lookup.
        let shm = directory.appendingPathComponent("store-shm")
        let identity = try Auth32Identity(shm)
        let shmDescriptor = Darwin.open(shm.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard shmDescriptor >= 0 else { throw Auth32Error.locked }
        defer { close(shmDescriptor) }
        var info = stat()
        var header = [UInt8](repeating: 0, count: 16)
        guard fstat(shmDescriptor, &info) == 0, info.st_ino == identity.inode, info.st_dev == identity.device,
              pread(shmDescriptor, &header, header.count, 0) == header.count,
              header[12] == 1, try Auth32Identity(shm) == identity else { throw Auth32Error.incomplete }
        return true
    }

    static func ordinal(_ db: OpaquePointer) throws -> Int32 {
        let rows = try Auth32Store.rows(db, "PRAGMA user_version")
        guard let raw = rows.first?.first, let number = Int32(raw), number >= 0 else { throw Auth32Error.corrupt }
        return number
    }

    /// Deterministic logical content read under the same transaction as the
    /// ordinal; a normal checkpoint does not change this evidence.
    static func witness(_ db: OpaquePointer) throws -> Data {
        let tables = try Auth32Store.rows(
            db, "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name"
        ).map { $0[0] }
        var image: [[Data]] = []
        for table in tables {
            let identifier = "\"" + table.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT * FROM \(identifier)", -1, &statement, nil) == SQLITE_OK,
                  let statement else { throw Auth32Error.corrupt }
            defer { sqlite3_finalize(statement) }
            var encodedRows: [Data] = []
            while true {
                let status = sqlite3_step(statement)
                if status == SQLITE_DONE {
                    break
                }
                guard status == SQLITE_ROW else { throw Auth32Error.transaction }
                var values: [Data] = []
                for column in 0 ..< sqlite3_column_count(statement) {
                    let type = sqlite3_column_type(statement, column)
                    var value = Data([UInt8(type)])
                    if type != SQLITE_NULL {
                        let count = Int(sqlite3_column_bytes(statement, column))
                        if count > 0 {
                            guard let bytes = sqlite3_column_blob(statement, column) else { throw Auth32Error.corrupt }
                            value.append(bytes.assumingMemoryBound(to: UInt8.self), count: count)
                        }
                    }
                    values.append(value)
                }
                try encodedRows.append(JSONEncoder().encode(values))
            }
            encodedRows.sort { $0.lexicographicallyPrecedes($1) }
            image.append([Data(table.utf8)] + encodedRows)
        }
        return try Data(SHA256.hash(data: JSONEncoder().encode(image)))
    }

    enum Operation {
        case fresh, reconcile, confirm
    }

    /// SQLite user_version is unused by the pinned schema and migrator. Reserve
    /// its nonnegative range exclusively in disposable owner databases. Only the
    /// durable transition owner can authorize reconciliation of an observed write.
    static func open(_ db: OpaquePointer, mapping: Auth34Mapping, operation: Operation) throws -> Auth34Snapshot {
        guard mapping.prior >= 0, mapping.prior < .max else { throw Auth32Error.version }
        let next = mapping.prior + 1
        let current = try ordinal(db)
        if current == mapping.prior, operation != .confirm {
            guard try witness(db) == mapping.witness else { throw Auth32Error.stale }
            try Auth32Store.execute(db, "PRAGMA user_version = \(next)")
        } else {
            guard current == next, operation != .fresh else { throw Auth32Error.stale }
        }
        guard try ordinal(db) == next else { throw Auth32Error.transaction }
        let key = mapping.binding.profile.uuidString
        let profile = try Auth32Store.rows(
            db,
            """
            SELECT p.onboardingCompletedAt IS NOT NULL FROM local_profiles p
            JOIN app_settings s ON p.id = s.profileID WHERE p.id = ? AND p.accountUserID = ?
            """,
            [key, mapping.binding.principal.subject.uuidString]
        )
        guard profile == [["0"]] || profile == [["1"]] else { throw Auth32Error.ownership }
        let rows = try Auth32Store.rows(
            db,
            """
            SELECT id, note IS NULL, COALESCE(note, ''), revision FROM submitted_checkins
            WHERE profileID = ? AND deletedAt IS NULL
            """,
            [key]
        )
        var entries: [UUID: Auth34Snapshot.Entry] = [:]
        for row in rows {
            guard let id = UUID(uuidString: row[0]), entries[id] == nil, let revision = Int64(row[3]) else {
                throw Auth32Error.corrupt
            }
            entries[id] = Auth34Snapshot.Entry(note: row[1] == "1" ? nil : row[2], revision: revision)
        }
        return Auth34Snapshot(
            binding: mapping.binding,
            receipt: next,
            completedSetup: profile == [["1"]],
            checkIns: entries
        )
    }
}
