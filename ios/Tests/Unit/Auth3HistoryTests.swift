import Foundation
import GRDB
@testable import SleepParalysisCompanion
import XCTest

final class Auth3HistoryTests: XCTestCase {
    func testV10SchedulesAndPendingUpdate() async {
        await verify(.schedules)
    }

    func testV11RemindersOffAndAmbiguousWork() async {
        await verify(.reminders(false))
    }

    func testV11RemindersOnAndAmbiguousWork() async {
        await verify(.reminders(true))
    }

    func testV12FrozenParkedRequestAndInflightProfile() async {
        await verify(.replay)
    }

    private func verify(_ fixture: Auth3HistoryFixture) async {
        do {
            let space = try Auth3Space(self)
            let work = try await fixture.seed(space.first)
            let source = try commitInWAL(space.first)
            defer { XCTAssertNoThrow(try source.close()) }
            let original = try Auth3Observation.read(source, site: space.first)
            let migrations = LocalSchema.migrator().migrations
            XCTAssertTrue(original.history == Array(migrations.prefix(fixture.version)))
            XCTAssertTrue(original.version == fixture.version)
            XCTAssertTrue(original.tables["alarm_preferences"]?.count == 2)
            XCTAssertTrue(original.tables["sync_operations"]?.count == work.count)
            XCTAssertTrue(original.marker != nil)
            if case .replay = fixture {
                XCTAssertTrue(original.tables["settings_outbound_requests"]?.count == 1)
                XCTAssertTrue(original.tables["entity_revisions"]?.count == 1)
            }
            try backup(source, space: space, original: original)
            var expected = work
            if fixture.version < 12 {
                for index in expected.indices where expected[index].attemptCount > 0 {
                    expected[index].state = .conflicted
                    expected[index].lastErrorCategory = .conflict
                    expected[index].nextAttemptAt = nil
                }
            }
            let upgraded = try await open(space.stage, settings: fixture.settings, expected: expected)
            compare(original, upgraded)
            for _ in 0 ..< 2 {
                let reopened = try await open(space.stage, settings: fixture.settings, expected: expected)
                XCTAssertTrue(upgraded == reopened, "Reopen changed staged data")
                let frozen = try Auth3Observation.read(source, site: space.first)
                XCTAssertTrue(original == frozen, "Source changed")
            }
        } catch {
            XCTFail("Historical storage operation failed")
        }
    }

    /// Read bytes only as a checkpoint control. The independent copy uses SQLite's backup API.
    private func commitInWAL(_ site: Auth3Site) throws -> DatabaseQueue {
        try site.requireExisting()
        var config = Configuration()
        config.journalMode = .wal
        let source = try DatabaseQueue(path: site.url.path, configuration: config)
        do {
            try source.writeWithoutTransaction { db in
                try db.execute(sql: "PRAGMA wal_autocheckpoint = 0")
                try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
            }
            let main = try Data(contentsOf: site.url)
            let wal = URL(fileURLWithPath: site.url.path + "-wal")
            XCTAssertTrue(try Data(contentsOf: wal).isEmpty)
            try source.write { db in
                try db.execute(sql: "UPDATE local_profiles SET displayName = 'WAL' WHERE displayName IS NULL")
                XCTAssertTrue(db.changesCount == 1)
            }
            XCTAssertTrue(try main == Data(contentsOf: site.url))
            XCTAssertTrue(try Data(contentsOf: wal).count > 32)
            return source
        } catch {
            try source.close()
            throw error
        }
    }

    private func backup(_ source: DatabaseQueue, space: Auth3Space, original: Auth3Observation) throws {
        try space.stage.requireFresh()
        let target = try DatabaseQueue(path: space.stage.url.path)
        defer { XCTAssertNoThrow(try target.close()) }
        var interrupted = false
        do {
            try source.backup(to: target, pagesPerStep: 1) { step in
                if !step.isCompleted, step.completedPageCount == 1 {
                    throw CocoaError(.fileWriteOutOfSpace)
                }
            }
        } catch let error as CocoaError where error.code == .fileWriteOutOfSpace {
            interrupted = true
        }
        XCTAssertTrue(interrupted)
        let empty = try target.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table'") == 0
        }
        XCTAssertTrue(empty, "Partial schema after interrupted backup")
        XCTAssertTrue(try Auth3Observation.read(source, site: space.first) == original)
        try source.backup(to: target)
        try FileManager.default.copyItem(at: space.first.marker, to: space.stage.marker)
        XCTAssertTrue(try Auth3Observation.read(target, site: space.stage) == original)
    }

    private func open(
        _ site: Auth3Site,
        settings: AppSettings,
        expected: [SynchronizationOperation]
    ) async throws -> Auth3Observation {
        try site.requireExisting()
        let database = try LocalDatabase(path: site.url.path)
        let pool = await database.pool
        defer { XCTAssertNoThrow(try pool.close()) }
        let profile = try await database.profile(id: settings.profileID)
        XCTAssertTrue(profile?.displayName == "WAL", "Committed WAL value missing")
        let actual = try await database.settings(profileID: settings.profileID)
        XCTAssertTrue(actual == settings, "Unexpected settings delta")
        let schedules = try await database.alarmSchedules(profileID: settings.profileID)
        XCTAssertTrue(Set(schedules.map(\.name)).count == 2)
        XCTAssertTrue(schedules.allSatisfy(\.finalWakeAlarmEnabled))
        let operations = try await database.operations(profileID: settings.profileID)
        XCTAssertTrue(operations == expected, "Unexpected queue delta")
        if let parked = operations.first(where: { $0.state == .authRequired }) {
            let (outbound, payload) = try await database.settingsRequestSnapshot(
                operation: parked,
                owner: Phase1BFixture.userID,
                payload: nil
            )
            XCTAssertEqual(outbound.baseRevision, 3)
            XCTAssertEqual(payload.revision, 4)
        }
        return try Auth3Observation.read(pool, site: site)
    }

    private func compare(_ before: Auth3Observation, _ after: Auth3Observation) {
        XCTAssertTrue(after.version == LocalSchema.currentVersion)
        XCTAssertTrue(after.history == LocalSchema.migrator().migrations)
        XCTAssertTrue(after.marker == before.marker)
        XCTAssertNoThrow(try Auth33Database.compare(before, after))
        let checkedSeparately = [
            "grdb_migrations", "spc_schema_metadata", "sync_operations", "app_settings", "settings_outbound_requests",
            "alarm_preferences",
        ]
        XCTAssertEqual(after.tables["settings_outbound_requests"], before.tables["settings_outbound_requests"] ?? [])
        XCTAssertEqual(after.tables["alarm_preferences"], before.tables["alarm_preferences"]?.map {
            $0 + [1.databaseValue]
        })
        XCTAssertTrue(after.tables["app_settings"]?.count == 1)
        let expectedSettings = before.tables["app_settings"]?.map { row in
            before.version == 10 ? row + [1.databaseValue] : row
        }
        XCTAssertTrue(after.tables["app_settings"] == expectedSettings, "Unexpected settings column change")
        let original = before.tables.filter { !checkedSeparately.contains($0.key) }
        XCTAssertTrue(original == after.tables.filter { !checkedSeparately.contains($0.key) }, "Unexpected row change")
    }
}
