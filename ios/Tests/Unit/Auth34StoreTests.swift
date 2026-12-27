import Foundation
import GRDB
import SQLite3
import XCTest

final class Auth34StoreTests: XCTestCase {
    private func files(_ fixture: Auth33Fixture) throws -> [[String: Auth32Identity]] {
        try [Auth3Owner.alpha, .beta].map { owner in
            let directory = fixture.base.site(owner).root
            let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            return try Dictionary(uniqueKeysWithValues: names.map {
                try ($0, Auth32Identity(directory.appendingPathComponent($0)))
            })
        }
    }

    private func owners(_ fixture: Auth33Fixture) throws -> [Auth3Observation] {
        try [fixture.base.observe(.alpha), fixture.base.observe(.beta)]
    }

    func testInspectionIsReadOnlyAndCannotActivate() async throws {
        let fixture = try await Auth33Fixture(self, history: nil)
        let base = fixture.base
        let before = try owners(fixture)
        let cleanup = Auth32Authority()
        let coordinator = try Auth32LeaseCoordinator(parent: base.parent, cleanup: cleanup, drain: {
            throw Auth32Error.locked
        })
        let inventory = try files(fixture)
        for owner in [Auth3Owner.alpha, .beta] {
            let grant = base.grant(owner)
            let result = try coordinator.inspect(grant)
            XCTAssertTrue(result.binding.principal == base.principal(owner))
            XCTAssertTrue(result.binding.generation == 1 && result.prior == 0)
            XCTAssertThrowsError(try coordinator.inspect(grant))
            XCTAssertThrowsError(try coordinator.inspect(Auth32Grant(verified: [
                Auth32Principal(project: UUID(), subject: owner.subject),
            ])))
            XCTAssertThrowsError(try Auth32Registry(parent: base.parent))
        }
        cleanup.invalidate()
        XCTAssertThrowsError(try coordinator.inspect(base.grant(.alpha)))
        XCTAssertTrue(try files(fixture) == inventory)
        XCTAssertTrue(try owners(fixture) == before)
        withExtendedLifetime(coordinator) {}
    }

    func testInspectionDoesNotCreateMissingWALSidecars() async throws {
        let fixture = try await Auth33Fixture(self, history: nil)
        let base = fixture.base
        let queue = try fixture.commitInWAL()
        defer { try? queue.close() }
        let coordinator = try Auth32LeaseCoordinator(parent: base.parent)
        defer { try? coordinator.close() }
        let openFiles = try files(fixture)
        XCTAssertTrue(try coordinator.inspect(base.grant(.alpha)).prior == 0)
        XCTAssertTrue(try files(fixture) == openFiles)
        try await queue.writeWithoutTransaction { db in
            var persist: Int32 = 0
            guard sqlite3_file_control(db.sqliteConnection, "main", SQLITE_FCNTL_PERSIST_WAL, &persist) == SQLITE_OK,
                  let row = try Row.fetchOne(db, sql: "PRAGMA wal_checkpoint(TRUNCATE)"), row[0] as Int == 0
            else { throw Auth3Failure.fixture }
        }
        try queue.close()
        let quarantine = try Auth3Space(self).stage
        let directory = base.site(.alpha).root
        let names = try files(fixture)[0]
        for name in ["store-wal", "store-shm"] where names[name] != nil {
            let source = directory.appendingPathComponent(name)
            let target = quarantine.root.appendingPathComponent(UUID().uuidString)
            guard try Auth32Identity(source) == names[name] else { throw Auth3Failure.fixture }
            do { try FileManager.default.moveItem(at: source, to: target) } catch { throw Auth3Failure.fixture }
        }
        let closedFiles = try files(fixture)
        guard closedFiles[0]["store-wal"] == nil, closedFiles[0]["store-shm"] == nil else {
            throw Auth3Failure.fixture
        }
        XCTAssertThrowsError(try coordinator.inspect(base.grant(.alpha)))
        XCTAssertTrue(try files(fixture) == closedFiles)
        let path = base.site(.alpha).root.appendingPathComponent("store-shm")
        try Auth33Files.put(path)
        let partial = try files(fixture)
        XCTAssertThrowsError(try coordinator.inspect(base.grant(.alpha)))
        XCTAssertTrue(try files(fixture) == partial)
    }

    func testUnboundFormerGuestConversionAndMissingSettingsRemainUnchanged() async throws {
        for change in [
            "DELETE FROM account_bindings",
            "UPDATE local_profiles SET ownership = 'formerAccountProtected', accountLinkState = 'authRequired'",
            "UPDATE local_profiles SET ownership = 'guestLocal', accountUserID = NULL, accountLinkState = 'localOnly'",
            """
            INSERT INTO conversion_checkpoints (conversionID, profileID, expectedUserID, state, startedAt, updatedAt)
            SELECT 'fixture', id, accountUserID, 'awaitingMergeChoice', 1, 1 FROM local_profiles
            """,
            "DELETE FROM app_settings",
            "PRAGMA user_version = 2147483647",
        ] {
            let fixture = try await Auth33Fixture(self, history: nil)
            let base = fixture.base
            let writer = try DatabaseQueue(path: base.site(.alpha).url.path)
            try await writer.write { try $0.execute(sql: change) }
            try writer.close()
            let before = try owners(fixture)
            let inventory = try files(fixture)
            let coordinator = try Auth32LeaseCoordinator(parent: base.parent)
            defer { try? coordinator.close() }
            XCTAssertThrowsError(try coordinator.inspect(base.grant(.alpha)))
            XCTAssertTrue(try files(fixture) == inventory)
            XCTAssertTrue(try owners(fixture) == before)
            XCTAssertTrue(try coordinator.inspect(base.grant(.beta)).prior == 0)
        }
    }

    func testReceiptRollbackRecoveryAndSupersession() async throws {
        for stop in [Auth32LeaseCoordinator.Phase.beforeCommit, .afterCommitAdmission, .afterOperation] {
            let fixture = try await Auth33Fixture(self, history: nil)
            let base = fixture.base
            let before = try owners(fixture)
            let authority = Auth32Authority()
            let first = try Auth32LeaseCoordinator(parent: base.parent, hook: {
                if $0 == stop {
                    authority.invalidate()
                }
            })
            let intent = try first.inspect(base.grant(.alpha))
            let grant = Auth32Grant(verified: [base.principal(.alpha)], authority: authority)
            let lease = try first.activate(grant)
            XCTAssertThrowsError(try first.confirm(intent, lease: lease))
            XCTAssertThrowsError(try first.commit(intent, lease: lease))
            XCTAssertThrowsError(try first.perform(.inspect, lease: lease))
            try first.close()
            let next = try Auth32LeaseCoordinator(parent: base.parent)
            defer { try? next.close() }
            let observed = try next.inspect(base.grant(.alpha))
            XCTAssertTrue(observed.binding == intent.binding && observed.prior == (stop == .beforeCommit ? 0 : 1))
            let fresh = try next.activate(base.grant(.alpha))
            let snapshot = try next.commit(intent, lease: fresh, recovering: true)
            XCTAssertTrue(snapshot.binding == intent.binding && snapshot.receipt == 1 && !snapshot.completedSetup)
            XCTAssertTrue(snapshot.checkIns.count == 2 && snapshot.checkIns[fixture.checkIn]?.revision == 1)
            XCTAssertTrue(snapshot.checkIns[fixture.checkIn]?.note == nil)
            XCTAssertTrue(try next.confirm(intent, lease: fresh) == snapshot)
            XCTAssertThrowsError(try next.commit(intent, lease: fresh))
            XCTAssertTrue(try owners(fixture) == before)
            _ = try next.perform(.edit(fixture.checkIn, "retained"), lease: fresh)
            let rebuilt = try next.commit(intent, lease: fresh, recovering: true)
            XCTAssertTrue(rebuilt.checkIns[fixture.checkIn]?.revision == 2)
            XCTAssertTrue(rebuilt.checkIns[fixture.checkIn]?.note == "retained" && rebuilt.receipt == 1)
            try next.retire()
            let second = try next.inspect(base.grant(.alpha))
            let other = try next.activate(base.grant(.beta))
            XCTAssertThrowsError(try next.commit(second, lease: other))
            XCTAssertThrowsError(try next.confirm(intent, lease: fresh))
            let last = try next.activate(base.grant(.alpha))
            XCTAssertTrue(try next.commit(second, lease: last).receipt == 2)
            XCTAssertThrowsError(try next.commit(intent, lease: last, recovering: true))
            XCTAssertTrue(try base.observe(.beta) == before[1])
        }
    }

    func testInterruptedForwardRequiresMatchingJournal() async throws {
        let fixture = try await Auth33Fixture(self, history: nil)
        let base = fixture.base
        let original = try Auth32LeaseCoordinator(parent: base.parent)
        let stale = try original.inspect(base.grant(.alpha))
        try original.close()
        try fixture.forward()
        let before = try fixture.observeCurrent(.alpha)
        let sibling = try fixture.observeCurrent(.beta)
        let current = try Auth32LeaseCoordinator(parent: base.parent)
        defer { try? current.close() }
        let target = try XCTUnwrap(Auth33Journal.read(base.parent).target)
        let installed = base.parent.appendingPathComponent(target.root.uuidString)
        let rollbackFiles = try Auth33Files.inventory(installed, originals: XCTUnwrap(target.originals))
        let mapped = try current.inspect(base.grant(.alpha))
        XCTAssertTrue(try Auth33Files.inventory(installed, originals: XCTUnwrap(target.originals)) == rollbackFiles)
        let lease = try current.activate(base.grant(.alpha))
        XCTAssertThrowsError(try current.commit(stale, lease: lease))
        XCTAssertTrue(try current.commit(mapped, lease: lease).binding.generation == 2)
        try current.retire()
        let journal = base.parent.appendingPathComponent("migration").appendingPathComponent("journal")
        let saved = journal.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        let manager = FileManager.default
        do { try manager.moveItem(at: journal, to: saved) } catch { throw Auth3Failure.fixture }
        for owner in [Auth3Owner.alpha, .beta] {
            XCTAssertThrowsError(try current.inspect(base.grant(owner)))
        }
        XCTAssertFalse(manager.fileExists(atPath: journal.path))
        do { try manager.moveItem(at: saved, to: journal) } catch { throw Auth3Failure.fixture }
        XCTAssertTrue(try current.inspect(base.grant(.alpha)).prior == 1)
        XCTAssertTrue(try fixture.observeCurrent(.alpha) == before)
        XCTAssertTrue(try fixture.observeCurrent(.beta) == sibling)
    }
}
