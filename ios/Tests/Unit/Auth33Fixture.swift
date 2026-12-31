import CryptoKit
import Foundation
import GRDB
@testable import SleepParalysisCompanion
import XCTest

struct Auth33Fixture: Sendable {
    let base: Auth32Fixture
    let source: UUID
    let checkIn: UUID

    init(_ test: XCTestCase, history: Auth3HistoryFixture?) async throws {
        let fixture = try Auth32Fixture(test)
        base = fixture
        source = try XCTUnwrap(UUID(uuidString: fixture.site(.alpha).root.lastPathComponent))
        checkIn = Phase1BFixture.entityID
        if let history {
            let site = fixture.site(.alpha)
            try Auth32Files.protect(site.root, as: Auth32Files.owner)
            _ = try await history.seed(site)
            try Auth32Files.protect(site.url, as: Auth32Files.owner)
            try (fixture.principal(.alpha).seal(root: site.root.lastPathComponent) + Auth3Owner.alpha.marker)
                .write(to: site.marker)
            try Auth32Files.protect(site.marker, as: Auth32Files.owner)
        } else {
            try await fixture.prepare(.alpha)
        }
        try await fixture.prepare(.beta)
        for owner in [Auth3Owner.alpha, .beta] {
            try Self.populate(fixture.site(owner), owner: owner)
        }
        let registry = try Auth32Registry(parent: fixture.parent)
        if case nil = history {
            try fixture.register(.alpha, in: registry)
        }
        try fixture.register(.beta, in: registry)
    }

    private static func populate(_ site: Auth3Site, owner: Auth3Owner) throws {
        let second = Phase1BFixture.uuid("72000000-0000-4000-8000-000000000005")
        let unavailable = Phase1BFixture.uuid("72000000-0000-4000-8000-000000000006")
        let queue = try DatabaseQueue(path: site.url.path)
        defer { XCTAssertNoThrow(try queue.close()) }
        try queue.write { db in
            for (id, availability) in [(Auth3Owner.clipID, "ready"), (second, "ready"), (unavailable, "unavailable")] {
                try db.execute(sql: """
                INSERT OR REPLACE INTO personal_audio_clip_metadata
                (id, profileID, source, storageFormat, byteCount, durationMilliseconds,
                 createdOrImportedAt, availability, protectionVersion)
                VALUES (?, ?, 'imported', 'm4a', 1, NULL, ?, ?, 1)
                """, arguments: [
                    id.uuidString,
                    Phase1BFixture.profileID.uuidString,
                    Phase1BFixture.now.timeIntervalSince1970,
                    availability,
                ])
            }
            try db.execute(sql: """
            INSERT OR REPLACE INTO local_recovery_audio_defaults (profileID, personalClipID, catalogItemID, updatedAt)
            VALUES (?, ?, NULL, ?)
            """, arguments: [
                Phase1BFixture.profileID.uuidString,
                Auth3Owner.clipID.uuidString,
                Phase1BFixture.now.timeIntervalSince1970,
            ])
            var first = SubmittedCheckInRecord(Phase1BFixture.checkIn(note: nil))
            try first.save(db)
            first.id = Phase1BFixture.uuid("72000000-0000-4000-8000-000000000007").uuidString
            first.reportedForLocalDate = "2026-07-28"
            try first.save(db)
            first.id = Phase1BFixture.uuid("72000000-0000-4000-8000-000000000008").uuidString
            first.reportedForLocalDate = "2026-07-29"
            first.deletedAt = Phase1BFixture.now.timeIntervalSince1970
            try first.save(db)
            try db.execute(sql: """
            INSERT INTO deletion_tombstones
                (id, profileID, entityType, entityID, deletedRevision, deletedAt, acknowledgedAt, purgeAfter)
            VALUES (?, ?, ?, ?, 1, ?, NULL, ?)
            """, arguments: [
                Phase1BFixture.uuid("72000000-0000-4000-8000-000000000009").uuidString,
                Phase1BFixture.profileID.uuidString,
                SyncEntityType.checkIn.rawValue,
                first.id,
                Phase1BFixture.now.timeIntervalSince1970,
                Phase1BFixture.now.addingTimeInterval(86400).timeIntervalSince1970,
            ])
        }
        for id in [Auth3Owner.clipID, second] {
            let file = site.root.appendingPathComponent(id.uuidString)
            try Data().write(to: file, options: .withoutOverwriting)
            try Auth32Files.protect(file, as: Auth32Files.owner)
            let value: UInt8 = owner == .alpha ? 1 : 2
            try Data([id == second ? value + 2 : value]).write(to: file)
            try Auth32Files.protect(file, as: Auth32Files.owner)
        }
        let lock = site.url.appendingPathExtension("settings-worker.lock")
        if !FileManager.default.fileExists(atPath: lock.path) {
            try Data().write(to: lock, options: .withoutOverwriting)
        }
        guard try Data(contentsOf: lock).isEmpty else { throw Auth32Error.corrupt }
        try Auth32Files.protect(lock, as: Auth32Files.owner)
    }

    /// Caller retains the queue until the snapshot is taken, keeping the committed WAL alive.
    func commitInWAL() throws -> DatabaseQueue {
        let url = base.site(.alpha).url
        var config = Configuration()
        config.journalMode = .wal
        let queue = try DatabaseQueue(path: url.path, configuration: config)
        do {
            try queue.writeWithoutTransaction { db in
                try db.execute(sql: "PRAGMA wal_autocheckpoint = 0")
                try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
            }
            let before = try Data(contentsOf: url)
            try queue.write { db in
                try db.execute(
                    sql: "UPDATE local_profiles SET displayName = 'WAL' WHERE id = ?",
                    arguments: [Phase1BFixture.profileID.uuidString]
                )
                guard db.changesCount == 1 else { throw Auth32Error.corrupt }
            }
            guard try Data(contentsOf: url) == before,
                  try Data(contentsOf: URL(fileURLWithPath: url.path + "-wal")).count > 32
            else { throw Auth32Error.corrupt }
            return queue
        } catch {
            try? queue.close()
            throw error
        }
    }
}

extension Auth33Fixture {
    func request() throws -> Auth33Request {
        let root = base.site(.alpha).root
        let originals = try XCTUnwrap(Auth33Files.originals(root, required: true))
        let index = base.parent.appendingPathComponent("registry")
        let snapshot = try Auth32Registry(parent: base.parent).maintenanceSnapshot()
        return try Auth33Request(
            operation: UUID(),
            principal: base.principal(.alpha),
            profile: Phase1BFixture.profileID,
            source: source,
            target: UUID(),
            generation: snapshot.entries.first { $0.principal == base.principal(.alpha) }?
                .generation ?? 0,
            registry: Auth32Identity(index),
            directory: Auth32Identity(root, directory: true),
            main: Auth32Identity(base.site(.alpha).url),
            lock: Auth32Identity(root.appendingPathComponent("store.settings-worker.lock")),
            files: Auth33Files.inventory(root, originals: originals, source: true),
            originals: originals,
            marker: Data(SHA256.hash(data: Auth32Files.contents(base.site(.alpha).marker))),
            authorizedFingerprint: base.observe(.alpha).fingerprint,
            wal: Auth33Files.wal(root)
        )
    }
}
