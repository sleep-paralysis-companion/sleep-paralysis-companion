import CryptoKit
import Foundation
@testable import SleepParalysisCompanion
import SQLite3

extension Auth33Migration {
    func prepare(
        _ journal: inout Auth33Journal,
        stage: URL,
        recovery: URL,
        check: () throws -> Void,
        step: (Auth33Point) throws -> Void
    ) throws {
        guard try Auth33Journal.read(parent) == journal else { throw Auth32Error.stale }
        let before = try original(journal.fingerprint)
        try Auth33Files.create(stage.deletingLastPathComponent())
        try step(.protection)
        for root in [recovery, stage] {
            try Auth33Files.budget(source)
            try Auth33Files.create(root)
            try Auth33Files.put(root.appendingPathComponent("store"))
            try Auth33Files.put(root.appendingPathComponent("store.settings-worker.lock"))
            try checkSource()
            try Auth33Database.backup(from: source, to: root) {
                try step(.backup)
            }
            try step(.backedUp)
            try copyFiles(root, stage: stage, step: step)
            guard try original(journal.fingerprint) == before else { throw Auth32Error.corrupt }
            try sync(root)
        }
        journal.recovery = try Auth32Identity(recovery, directory: true)
        journal.recoveryFiles = try Auth33Files.inventory(recovery, originals: request.originals)
        journal.targetFiles = try Auth33Files.inventory(stage, originals: request.originals)
        guard try recover(recovery, journal) == before else { throw Auth32Error.corrupt }
        journal.target = try request.binding(at: stage)
        let upgrades: [(Int, (Auth33Point, Auth33Point))] = [
            (11, (.beforeEleven, .eleven)),
            (12, (.beforeTwelve, .twelve)),
            (13, (.beforeThirteen, .thirteen)),
            (14, (.beforeFourteen, .fourteen)),
        ]
        for (version, (start, finish)) in upgrades where version > before.version {
            try step(start)
            guard try Auth33Files.inventory(stage, originals: request.originals) == journal.targetFiles,
                  try request.binding(at: stage) == journal.target else { throw Auth32Error.stale }
            try Auth33Database.upgrade(stage, to: version)
            try step(finish)
            guard try Auth33Files.inventory(stage, originals: request.originals) == journal.targetFiles else {
                throw Auth32Error.stale
            }
            try Auth33Database.compare(before, observe(stage))
            guard try original(journal.fingerprint) == before else { throw Auth32Error.corrupt }
        }
        try step(.manifest)
        for _ in 0 ..< 2 {
            try verify(stage, journal: journal, against: before)
            guard try original(journal.fingerprint) == before else { throw Auth32Error.corrupt }
        }
        try step(.flush)
        try sync(stage)
        try journal.save(parent, phase: .verified, check: check)
        try step(.verified)
    }

    private func copyFiles(_ root: URL, stage: URL, step: (Auth33Point) throws -> Void) throws {
        for name in request.originals.keys.sorted() + ["marker"] {
            try step(.copy)
            try Auth33Files.budget(source)
            let file = source.appendingPathComponent(name)
            guard try Auth32Identity(file) == request.files[name] else { throw Auth32Error.stale }
            var bytes = try Auth32Files.contents(file)
            if root == stage, name == "marker" {
                bytes = request.principal.seal(root: request.target.uuidString) + bytes.dropFirst(32)
            }
            try Auth33Files.put(root.appendingPathComponent(name), bytes: bytes)
            try step(.copied)
        }
    }

    private func sync(_ root: URL) throws {
        let files = try Auth33Files.inventory(root, originals: request.originals)
        for name in files.keys {
            try Auth33Files.flush(root.appendingPathComponent(name), directory: false)
        }
        try Auth33Files.flush(root)
        try Auth33Files.flush(root.deletingLastPathComponent())
    }

    func recover(_ root: URL, _ journal: Auth33Journal) throws -> Auth3Observation {
        guard try Auth32Identity(root, directory: true) == journal.recovery else { throw Auth32Error.stale }
        guard try Auth33Files.inventory(root, originals: request.originals) == journal.recoveryFiles else {
            throw Auth32Error.stale
        }
        let snapshot = try observe(root)
        guard snapshot.fingerprint == journal.fingerprint, snapshot.version == journal.schema,
              let marker = snapshot.marker, Data(SHA256.hash(data: marker)) == request.marker
        else {
            throw Auth32Error.corrupt
        }
        return snapshot
    }

    func verify(_ root: URL, journal: Auth33Journal, against before: Auth3Observation) throws {
        guard try request.binding(at: root) == journal.target else { throw Auth32Error.stale }
        guard try Auth33Files.inventory(root, originals: request.originals) == journal.targetFiles else {
            throw Auth32Error.stale
        }
        let after = try observe(root)
        guard after.version == LocalSchema.currentVersion, let marker = before.marker,
              after.marker == request.principal.seal(root: request.target.uuidString) + marker.dropFirst(32),
              try Auth33Files.originals(root, required: true) == request.originals else { throw Auth32Error.corrupt }
        try Auth33Database.compare(before, after)
    }

    /// A read-only WAL connection may leave SQLite-owned sidecars. A final existing-only
    /// writer lets SQLite checkpoint and close them. Never unlink a live sidecar.
    func quiesce(_ expected: Auth3Observation) throws {
        try checkSource()
        let path = source.appendingPathComponent("store")
        guard try Auth32Identity(path) == request.main else { throw Auth32Error.stale }
        var handle: OpaquePointer?
        let status = sqlite3_open_v2(path.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil)
        guard status == SQLITE_OK, let handle else {
            if let handle {
                sqlite3_close(handle)
            }
            throw Auth32Error.locked
        }
        do {
            var persist: Int32 = 0
            var frames: Int32 = -1
            var copied: Int32 = -1
            guard sqlite3_file_control(handle, "main", SQLITE_FCNTL_PERSIST_WAL, &persist) == SQLITE_OK,
                  sqlite3_exec(handle, "SELECT count(*) FROM sqlite_master", nil, nil, nil) == SQLITE_OK,
                  sqlite3_wal_checkpoint_v2(handle, "main", SQLITE_CHECKPOINT_TRUNCATE, &frames, &copied) == SQLITE_OK,
                  frames == copied, frames == 0 || frames == -1 else { throw Auth32Error.busy }
            // Keep the last writer until the independent read closes its SQLite-owned index.
            guard try Auth33Files.wal(source) == nil,
                  try original(expected.fingerprint) == expected else { throw Auth32Error.corrupt }
        } catch {
            sqlite3_close(handle)
            throw error
        }
        guard sqlite3_close(handle) == SQLITE_OK,
              try Set(FileManager.default.contentsOfDirectory(atPath: source.path)) == Set(request.files.keys),
              try Auth32Identity(path) == request.main else { throw Auth32Error.busy }
        try Auth33Files.flush(path, directory: false)
    }

    func checkLegacy(_ url: URL) throws {
        let names = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
        guard !names.contains(where: { $0.hasPrefix("legacy-") }) else { throw Auth32Error.incomplete }
    }

    func validateFence(_ journal: Auth33Journal) throws {
        try validateAuthority(journal.previous)
        let path = source.appendingPathComponent("store")
        let legacy = work.appendingPathComponent(journal.attempt.uuidString).appendingPathComponent("legacy")
        let marker = source.appendingPathComponent("marker")
        try checkLegacy(legacy)
        var files = try Auth33Files.inventory(source, originals: request.originals)
        guard files.updateValue(request.main, forKey: "store") == journal.sentinel,
              files == request.files, try Auth32Identity(legacy) == request.main,
              try Data(SHA256.hash(data: Auth32Files.contents(marker))) == request.marker
        else { throw Auth32Error.stale }
        try Auth33Fence.verify(path)
    }
}
