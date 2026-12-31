import Foundation
import GRDB
@testable import SleepParalysisCompanion
import XCTest

final class Auth32StoreTests: XCTestCase {
    func testRegistrationAcceptsHistoryForBothOwners() async throws {
        let fixture = try Auth32Fixture(self)
        let registry = try Auth32Registry(parent: fixture.parent)
        for owner in [Auth3Owner.alpha, .beta] {
            try await fixture.prepare(owner)
            try await addHistory(to: fixture.site(owner).url)
            try fixture.register(owner, in: registry)
            XCTAssertNoThrow(try registry.resolve(fixture.principal(owner)))
        }
    }

    func testResolutionAcceptsHistoryAddedAfterRegistration() async throws {
        let fixture = try Auth32Fixture(self)
        try await fixture.seed()
        let registry = try Auth32Registry(parent: fixture.parent)
        for owner in [Auth3Owner.alpha, .beta] {
            XCTAssertNoThrow(try registry.resolve(fixture.principal(owner)))
            try await addHistory(to: fixture.site(owner).url)
            XCTAssertNoThrow(try registry.resolve(fixture.principal(owner)))
        }
    }

    func testExplicitHistoryOperationsStayWithinOwnerAndEntity() async throws {
        let fixture = try Auth32Fixture(self)
        try await fixture.seed()
        for owner in [Auth3Owner.alpha, .beta] {
            try await addHistory(to: fixture.site(owner).url)
        }
        let foreign = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000103"))
        let writer = try DatabaseQueue(path: fixture.site(.beta).url.path)
        try await writer.write { db in
            try db.execute(sql: """
            INSERT INTO submitted_checkins
            (id, profileID, reportedForLocalDate, reportedTimezoneID, occurrence, note,
             createdAt, updatedAt, revision)
            VALUES (?, ?, '2099-01-03', 'UTC', 'no', 'foreign', 1, 1, 1)
            """, arguments: [foreign.uuidString, Phase1BFixture.profileID.uuidString])
        }
        try writer.close()
        let before = try fixture.observe(.alpha)
        let sibling = try fixture.observe(.beta)
        let coordinator = try Auth32LeaseCoordinator(parent: fixture.parent)
        let alpha = try coordinator.activate(fixture.grant(.alpha))
        let original = Phase1BFixture.entityID
        let extra = Phase1BFixture.uuid("00000000-0000-0000-0000-000000000101")
        let deleted = Phase1BFixture.uuid("00000000-0000-0000-0000-000000000102")
        XCTAssertTrue(try coordinator.marker(lease: alpha) == Auth3Owner.alpha.marker)
        XCTAssertTrue(try coordinator.perform(.read(extra), lease: alpha)?.isEmpty == true)
        for absent in [foreign, deleted, UUID()] {
            XCTAssertTrue(try coordinator.perform(.read(absent), lease: alpha) == nil)
            XCTAssertThrowsError(try coordinator.perform(.edit(absent, "no"), lease: alpha))
            _ = try coordinator.perform(.delete(absent), lease: alpha)
        }
        XCTAssertTrue(try fixture.observe(.alpha) == before)
        _ = try coordinator.perform(.edit(extra, "changed"), lease: alpha)
        XCTAssertTrue(try coordinator.perform(.read(extra), lease: alpha) == "changed")
        XCTAssertTrue(try coordinator.perform(.read(original), lease: alpha) == "alpha")
        let edited = try fixture.observe(.alpha)
        try compareNeighbors(before, edited, target: extra, deleting: false)
        XCTAssertTrue(try fixture.observe(.beta) == sibling)
        _ = try coordinator.perform(.delete(extra), lease: alpha)
        let after = try fixture.observe(.alpha)
        try compareNeighbors(edited, after, target: extra, deleting: true)
        _ = try coordinator.perform(.delete(extra), lease: alpha)
        XCTAssertTrue(try coordinator.perform(.read(extra), lease: alpha) == nil)
        XCTAssertTrue(try coordinator.perform(.read(original), lease: alpha) == "alpha")
        try verifyDeletion(fixture, target: extra)
        let beta = try coordinator.activate(fixture.grant(.beta))
        XCTAssertTrue(try coordinator.marker(lease: beta) == Auth3Owner.beta.marker)
        XCTAssertTrue(try coordinator.perform(.read(extra), lease: beta)?.isEmpty == true)
        XCTAssertTrue(try coordinator.perform(.read(foreign), lease: beta) == "foreign")
        XCTAssertThrowsError(try coordinator.perform(.delete(extra), lease: alpha))
        try coordinator.close()
        for _ in 0 ..< 2 {
            XCTAssertTrue(try fixture.observe(.alpha) == after)
            XCTAssertTrue(try fixture.observe(.beta) == sibling)
        }
    }

    private func compareNeighbors(
        _ before: Auth3Observation,
        _ after: Auth3Observation,
        target: UUID,
        deleting: Bool
    ) throws {
        XCTAssertTrue(before.marker == after.marker && before.history == after.history && before.version == after
            .version)
        var prior = before.tables
        var current = after.tables
        let oldRows = try XCTUnwrap(prior.removeValue(forKey: "submitted_checkins"))
        let newRows = try XCTUnwrap(current.removeValue(forKey: "submitted_checkins"))
        let key = target.uuidString.databaseValue
        XCTAssertTrue(oldRows.filter { $0.first != key } == newRows.filter { $0.first != key })
        XCTAssertTrue(oldRows.count == newRows.count)
        let row = try XCTUnwrap(newRows.first { $0.first == key })
        XCTAssertTrue(row[7] == "changed".databaseValue)
        XCTAssertTrue(row[10] == (deleting ? 3 : 2).databaseValue)
        if deleting {
            for table in ["sync_operations", "deletion_tombstones"] {
                let old = try XCTUnwrap(prior.removeValue(forKey: table))
                let new = try XCTUnwrap(current.removeValue(forKey: table))
                XCTAssertTrue(new.count == old.count + 1 && old.allSatisfy { new.contains($0) })
            }
        }
        XCTAssertTrue(prior == current)
    }

    private func verifyDeletion(_ fixture: Auth32Fixture, target: UUID) throws {
        var config = Configuration()
        config.readonly = true
        let queue = try DatabaseQueue(path: fixture.site(.alpha).url.path, configuration: config)
        defer { XCTAssertNoThrow(try queue.close()) }
        try queue.read { db in
            let query = """
            SELECT t.id, s.id, s.idempotencyKey FROM submitted_checkins c
            JOIN deletion_tombstones t ON t.entityID = c.id AND t.profileID = c.profileID
            JOIN sync_operations s ON s.entityID = t.id AND s.profileID = t.profileID
            WHERE c.id = ? AND c.profileID = ? AND c.deletedAt = t.deletedAt AND c.revision = 3
            AND t.deletedRevision = c.revision AND t.entityType = 'checkIn' AND t.acknowledgedAt IS NULL
            AND t.purgeAfter = t.deletedAt + 2592000 AND s.entityType = 'tombstone' AND s.operation = 'delete'
            AND s.state = 'pending' AND s.attemptCount = 0 AND s.baseRevision = 2 AND s.localRevision = 3
            """
            let args: StatementArguments = [target.uuidString, Phase1BFixture.profileID.uuidString]
            let rows = try Row.fetchAll(db, sql: query, arguments: args)
            XCTAssertEqual(rows.count, 1)
            let row = try XCTUnwrap(rows.first)
            let identities = (0 ..< 3).compactMap { UUID(uuidString: row[$0]) }
            XCTAssertTrue(Set(identities + [target]).count == 4)
        }
    }

    func testZeroActiveRowsAndDuplicateDateConstraint() async throws {
        let fixture = try Auth32Fixture(self)
        try await fixture.prepare(.alpha)
        let writer = try DatabaseQueue(path: fixture.site(.alpha).url.path)
        try await writer.write { db in
            try db.execute(sql: "UPDATE submitted_checkins SET deletedAt = updatedAt")
            do {
                try db.execute(sql: """
                INSERT INTO submitted_checkins
                (id, profileID, reportedForLocalDate, reportedTimezoneID, occurrence, createdAt, updatedAt, revision)
                SELECT ?, profileID, reportedForLocalDate, reportedTimezoneID, occurrence,
                       createdAt, updatedAt, revision
                FROM submitted_checkins
                """, arguments: [UUID().uuidString])
                XCTFail("Duplicate date accepted")
            } catch let error as DatabaseError {
                XCTAssertTrue(error.extendedResultCode == .SQLITE_CONSTRAINT_UNIQUE)
            }
        }
        try writer.close()
        do {
            let registry = try Auth32Registry(parent: fixture.parent)
            try fixture.register(.alpha, in: registry)
        }
        let coordinator = try Auth32LeaseCoordinator(parent: fixture.parent)
        let lease = try coordinator.activate(fixture.grant(.alpha))
        XCTAssertTrue(try coordinator.perform(.read(Phase1BFixture.entityID), lease: lease) == nil)
        XCTAssertTrue(try coordinator.marker(lease: lease) == Auth3Owner.alpha.marker)
        try coordinator.close()
    }

    private func addHistory(to url: URL) async throws {
        let queue = try DatabaseQueue(path: url.path)
        defer { XCTAssertNoThrow(try queue.close()) }
        try await queue.write { db in
            for (id, date, deleted) in [
                ("00000000-0000-0000-0000-000000000101", "2099-01-01", false),
                ("00000000-0000-0000-0000-000000000102", "2099-01-02", true),
            ] {
                try db.execute(sql: """
                INSERT INTO submitted_checkins
                (id, profileID, reportedForLocalDate, reportedTimezoneID, occurrence, note,
                 createdAt, updatedAt, revision, deletedAt)
                VALUES (?, ?, ?, 'UTC', 'no', NULL, 1, 1, 1, ?)
                """, arguments: [id, Phase1BFixture.profileID.uuidString, date, deleted ? 1 : nil])
            }
        }
    }

    func testExistingStoreReadAndTransactionalEdit() async throws {
        let fixture = try Auth32Fixture(self)
        try await fixture.seed()
        let registry = try Auth32Registry(parent: fixture.parent)
        let binding = try registry.resolve(fixture.principal(.alpha))
        XCTAssertEqual(try registry.perform(.read(Auth3Owner.alpha.checkIn.id), on: binding, commit: {}), "alpha")
        _ = try registry.perform(.edit(Auth3Owner.alpha.checkIn.id, "changed"), on: binding, commit: {})
        XCTAssertEqual(try registry.perform(.read(Auth3Owner.alpha.checkIn.id), on: binding, commit: {}), "changed")
        XCTAssertTrue(try fixture.observe(.alpha) != fixture.observe(.beta))
    }

    func testRejectedCommitRollsBackEdit() async throws {
        let fixture = try Auth32Fixture(self)
        try await fixture.seed()
        let registry = try Auth32Registry(parent: fixture.parent)
        let binding = try registry.resolve(fixture.principal(.alpha))
        XCTAssertThrowsError(try registry
            .perform(.edit(Auth3Owner.alpha.checkIn.id, "changed"), on: binding) { throw Auth32Error.stale })
        XCTAssertEqual(try registry.perform(.read(Auth3Owner.alpha.checkIn.id), on: binding, commit: {}), "alpha")
    }

    func testMissingStoreIsNeverCreated() throws {
        let space = try Auth3Space(self)
        let url = space.first.url
        XCTAssertThrowsError(try Auth32Store.perform(
            .inspect,
            url: url,
            owner: (Phase1BFixture.profileID, Auth3Owner.alpha.subject),
            verify: {},
            commit: {}
        ))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testMismatchedSubjectIsRejectedWithoutMutation() async throws {
        let fixture = try Auth32Fixture(self)
        try await fixture.seed()
        let before = try fixture.observe(.alpha)
        XCTAssertThrowsError(try Auth32Store.perform(
            .inspect,
            url: fixture.site(.alpha).url,
            owner: (Phase1BFixture.profileID, Auth3Owner.beta.subject),
            verify: {},
            commit: {}
        ))
        XCTAssertTrue(try fixture.observe(.alpha) == before)
    }

    func testHistoricalStoresNeedMigrationWithoutModification() async throws {
        for history in [Auth3HistoryFixture.schedules, .reminders(true)] {
            let space = try Auth3Space(self)
            _ = try await history.seed(space.first)
            let queue = try DatabaseQueue(path: space.first.url.path)
            let before = try Auth3Observation.read(queue, site: space.first)
            try queue.close()
            XCTAssertThrowsError(try Auth32Store.perform(
                .inspect,
                url: space.first.url,
                owner: (Phase1BFixture.profileID, Phase1BFixture.userID),
                verify: {},
                commit: {}
            )) { XCTAssertEqual($0 as? Auth32Error, .migration) }
            let afterQueue = try DatabaseQueue(path: space.first.url.path)
            let after = try Auth3Observation.read(afterQueue, site: space.first)
            try afterQueue.close()
            XCTAssertTrue(before == after)
        }
    }

    func testMissingBindingFailsClosed() async throws {
        let fixture = try Auth32Fixture(self)
        try await fixture.seed()
        let site = fixture.site(.alpha)
        let queue = try DatabaseQueue(path: site.url.path)
        try await queue.write { db in try db.execute(sql: "DELETE FROM account_bindings") }
        try queue.close()
        let before = try fixture.observe(.alpha)
        XCTAssertThrowsError(try Auth32Store.perform(
            .inspect,
            url: site.url,
            owner: (Phase1BFixture.profileID, Auth3Owner.alpha.subject),
            verify: {},
            commit: {}
        )) { XCTAssertEqual($0 as? Auth32Error, .ownership) }
        XCTAssertTrue(try fixture.observe(.alpha) == before)
    }

    func testRejectedOwnershipAndSchemaStatesPreserveStores() async throws {
        let statements = [
            "UPDATE local_profiles SET ownership = 'guestLocal', accountUserID = NULL, accountLinkState = 'localOnly'",
            "UPDATE local_profiles SET ownership = 'formerAccountProtected'",
            "UPDATE spc_schema_metadata SET schema_version = 15",
            "ALTER TABLE local_profiles ADD COLUMN unexpected TEXT",
            "UPDATE account_bindings SET requiresReauthentication = 1",
            "DELETE FROM grdb_migrations WHERE identifier = 'v12_settings_replay'",
            "DELETE FROM grdb_migrations WHERE identifier = 'v13_final_wake_alarm'",
            "DELETE FROM grdb_migrations WHERE identifier = 'v14_pending_onboarding_plan'",
            "UPDATE sync_operations SET baseRevision = baseRevision + 1 WHERE entityType = 'settings'",
            """
            INSERT INTO conversion_checkpoints (conversionID, profileID, expectedUserID, state, startedAt, updatedAt)
            SELECT 'test', id, accountUserID, 'converting', 1, 1 FROM local_profiles
            """,
        ]
        for statement in statements {
            let fixture = try Auth32Fixture(self)
            try await fixture.seed()
            let site = fixture.site(.alpha)
            let queue = try DatabaseQueue(path: site.url.path)
            try await queue.write { db in try db.execute(sql: statement) }
            try queue.close()
            let before = try fixture.observe(.alpha)
            XCTAssertThrowsError(try Auth32Store.perform(
                .inspect,
                url: site.url,
                owner: (Phase1BFixture.profileID, Auth3Owner.alpha.subject),
                verify: {},
                commit: {}
            ))
            XCTAssertTrue(try fixture.observe(.alpha) == before)
        }
    }

    func testCommittedWALOwnershipChangeIsObserved() async throws {
        let fixture = try Auth32Fixture(self)
        try await fixture.seed()
        let site = fixture.site(.alpha)
        XCTAssertNoThrow(try Auth32Store.perform(
            .inspect,
            url: site.url,
            owner: (Phase1BFixture.profileID, Auth3Owner.alpha.subject),
            verify: {},
            commit: {}
        ))
        let queue = try DatabaseQueue(path: site.url.path)
        let mainBefore = try Data(contentsOf: site.url)
        try await queue.write { db in
            try db.execute(sql: "PRAGMA wal_autocheckpoint = 0")
            try db.execute(
                sql: "UPDATE account_bindings SET userID = ?",
                arguments: [Auth3Owner.beta.subject.uuidString]
            )
        }
        defer { try? queue.close() }
        let wal = URL(fileURLWithPath: site.url.path + "-wal")
        XCTAssertFalse(try Data(contentsOf: wal).isEmpty)
        XCTAssertTrue(try Data(contentsOf: site.url) == mainBefore)
        XCTAssertThrowsError(try Auth32Store.perform(
            .inspect,
            url: site.url,
            owner: (Phase1BFixture.profileID, Auth3Owner.alpha.subject),
            verify: {},
            commit: {}
        )) { XCTAssertEqual($0 as? Auth32Error, .ownership) }
    }

    func testCorruptStoreIsRejectedWithoutRepair() async throws {
        let fixture = try Auth32Fixture(self)
        try await fixture.seed()
        let site = fixture.site(.alpha)
        let invalid = Data(repeating: 0, count: 4096)
        try invalid.write(to: site.url)
        XCTAssertThrowsError(try Auth32Store.perform(
            .inspect,
            url: site.url,
            owner: (Phase1BFixture.profileID, Auth3Owner.alpha.subject),
            verify: {},
            commit: {}
        ))
        XCTAssertTrue(try Data(contentsOf: site.url) == invalid)
    }

    func testEmptyDatabaseIsClassifiedWithoutMigration() throws {
        let space = try Auth3Space(self)
        try Data().write(to: space.first.url)
        XCTAssertThrowsError(try Auth32Store.perform(
            .inspect,
            url: space.first.url,
            owner: (Phase1BFixture.profileID, Auth3Owner.alpha.subject),
            verify: {},
            commit: {}
        )) { XCTAssertEqual($0 as? Auth32Error, .empty) }
        XCTAssertTrue(try Data(contentsOf: space.first.url).isEmpty)
    }

    func testQuestionnaireOwnerMismatchIsRejected() async throws {
        let fixture = try Auth32Fixture(self)
        try await fixture.seed()
        let site = fixture.site(.alpha)
        let queue = try DatabaseQueue(path: site.url.path)
        try await queue.write { db in
            let trigger = try XCTUnwrap(String.fetchOne(db, sql: """
            SELECT sql FROM sqlite_master WHERE name = 'questionnaire_drafts_account_matches_profile_update'
            """))
            try db.execute(sql: "DROP TRIGGER questionnaire_drafts_account_matches_profile_update")
            try db.execute(sql: "UPDATE questionnaire_drafts SET accountUserID = ?", arguments: [
                Auth3Owner.beta.subject.uuidString,
            ])
            try db.execute(sql: trigger)
        }
        try queue.close()
        let before = try fixture.observe(.alpha)
        XCTAssertThrowsError(try Auth32Store.perform(
            .inspect,
            url: site.url,
            owner: (Phase1BFixture.profileID, Auth3Owner.alpha.subject),
            verify: {},
            commit: {}
        )) { XCTAssertEqual($0 as? Auth32Error, .ownership) }
        XCTAssertTrue(try fixture.observe(.alpha) == before)
    }
}
