import Foundation
import GRDB
@testable import SleepParalysisCompanion
import XCTest

final class Auth33DatabaseTests: XCTestCase {
    func testHistoricalPrefixesAndSQLiteBackup() async throws {
        for history in [Auth3HistoryFixture.schedules, .reminders(false), .reminders(true), .replay] {
            let fixture = try await Auth33Fixture(self, history: history)
            let site = fixture.base.site(.alpha)
            let principal = fixture.base.principal(.alpha)
            let root = fixture.base.parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            try Auth32Files.protect(root, as: Auth32Files.owner)
            try Data().write(to: root.appendingPathComponent("store"))
            try Auth32Files.protect(root.appendingPathComponent("store"), as: Auth32Files.owner)
            let writer = try fixture.commitInWAL()
            defer { try? writer.close() }
            let original = try Auth33Database.inspect(
                site.root,
                principal: principal,
                profile: Phase1BFixture.profileID
            )
            XCTAssertEqual(original.version, history.version)
            XCTAssertEqual(try Auth33Database.clips(site.root).count, 2)
            XCTAssertThrowsError(try Auth33Database.backup(from: site.root, to: root) {
                throw CocoaError(.fileWriteOutOfSpace)
            })
            XCTAssertTrue(
                try Auth33Database
                    .inspect(site.root, principal: principal, profile: Phase1BFixture.profileID) == original
            )
            let store = root.appendingPathComponent("store")
            try FileManager.default.removeItem(at: store)
            try Data().write(to: store)
            try Auth32Files.protect(store, as: Auth32Files.owner)
            try Auth33Database.backup(from: site.root, to: root) {}
            let copied = try Auth33Database.inspect(root, principal: principal, profile: Phase1BFixture.profileID)
            XCTAssertTrue(copied.fingerprint == original.fingerprint)
            try Auth33Database.compare(original, copied)
            for target in (history.version + 1) ... LocalSchema.currentVersion {
                try Auth33Database.upgrade(root, to: target)
                let upgraded = try Auth33Database.inspect(root, principal: principal, profile: Phase1BFixture.profileID)
                try Auth33Database.compare(original, upgraded)
                var altered = upgraded.tables
                altered["local_profiles"]?[0][0] = "unexpected".databaseValue
                let tampered = Auth3Observation(
                    tables: altered, history: upgraded.history, marker: upgraded.marker, version: upgraded.version
                )
                XCTAssertThrowsError(try Auth33Database.compare(original, tampered))
            }
            XCTAssertTrue(
                try Auth33Database
                    .inspect(site.root, principal: principal, profile: Phase1BFixture.profileID) == original
            )
            let wrong = fixture.base.principal(.beta)
            XCTAssertThrowsError(try Auth33Database.inspect(root, principal: wrong, profile: Phase1BFixture.profileID))
        }
    }

    func testComparisonRejectsUnexpectedRowAndFingerprintIgnoresMarker() throws {
        let first = Auth3Observation(tables: ["x": [[1.databaseValue]]], history: [], marker: Data([1]), version: 12)
        let markerChanged = Auth3Observation(tables: first.tables, history: [], marker: Data([2]), version: 12)
        let rowChanged = Auth3Observation(tables: ["x": [[2.databaseValue]]], history: [], marker: nil, version: 12)
        XCTAssertTrue(first.fingerprint == markerChanged.fingerprint)
        XCTAssertTrue(first.fingerprint != rowChanged.fingerprint)
        XCTAssertThrowsError(try Auth33Database.compare(first, rowChanged))
    }
}

extension Auth33DatabaseTests {
    private enum Stop: Error { case interrupted }

    func testLostCommittedSidecarsCannotAuthorizeOlderMain() async throws {
        let fixture = try await Auth33Fixture(self, history: .schedules)
        let base = fixture.base
        let site = base.site(.alpha)
        let older = try base.observe(.alpha)
        let writer = try fixture.commitInWAL()
        defer { try? writer.close() }
        let committed = try base.observe(.alpha)
        XCTAssertTrue(committed != older)
        let request = try fixture.request()
        // Leave a read-only connection last so the writer cannot checkpoint on close.
        var config = Configuration()
        config.readonly = true
        let reader = try DatabaseQueue(path: site.url.path, configuration: config)
        defer { try? reader.close() }
        XCTAssertTrue(try Auth3Observation.read(reader, site: site) == committed)
        let main = try Data(contentsOf: site.url)
        try writer.close()
        try reader.close()
        XCTAssertTrue(try Data(contentsOf: site.url) == main)
        let quarantine = try Auth3Space(self).stage
        for suffix in ["-wal", "-shm"] {
            try site.requireExisting()
            try quarantine.validate(quarantine.url)
            let sidecar = URL(fileURLWithPath: site.url.path + suffix)
            _ = try Auth32Identity(sidecar)
            try FileManager.default.moveItem(at: sidecar, to: quarantine.root.appendingPathComponent(UUID().uuidString))
        }
        let absent = try Auth32LeaseCoordinator(parent: base.parent)
        XCTAssertThrowsError(try Auth33Migration.run(request, on: absent, grant: base.grant(.alpha))) {
            XCTAssertTrue(($0 as? DatabaseError)?.resultCode == .SQLITE_CANTOPEN)
        }
        try absent.close()
        XCTAssertTrue(try Data(contentsOf: site.url) == main)
        XCTAssertFalse(FileManager.default.fileExists(atPath: base.parent.appendingPathComponent("migration").path))
        for suffix in ["-wal", "-shm"] {
            try site.requireExisting()
            try Auth33Files.put(URL(fileURLWithPath: site.url.path + suffix))
        }
        XCTAssertTrue(try base.observe(.alpha) == older)
        let coordinator = try Auth32LeaseCoordinator(parent: base.parent)
        defer { try? coordinator.close() }
        XCTAssertThrowsError(try Auth33Migration.run(request, on: coordinator, grant: base.grant(.alpha))) {
            XCTAssertTrue($0 as? Auth32Error == .stale)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: base.parent.appendingPathComponent("migration").path))
        XCTAssertTrue(try base.observe(.alpha) == older)
    }

    func testAuthorizedCheckpointAndCloseAcrossRestart() async throws {
        let fixture = try await Auth33Fixture(self, history: .schedules)
        let base = fixture.base
        let writer = try fixture.commitInWAL()
        defer { try? writer.close() }
        let request = try fixture.request()
        let committed = try base.observe(.alpha)
        try await writer.writeWithoutTransaction { db in
            let row = try XCTUnwrap(Row.fetchOne(db, sql: "PRAGMA wal_checkpoint(TRUNCATE)"))
            XCTAssertEqual(row[0] as Int, 0)
        }
        try writer.close()
        XCTAssertTrue(try base.observe(.alpha) == committed)
        let first = try Auth32LeaseCoordinator(parent: base.parent)
        do {
            try Auth33Migration.run(request, on: first, grant: base.grant(.alpha)) { point in
                if point == .verified {
                    throw Stop.interrupted
                }
            }
            XCTFail("Missing verified stop")
        } catch Stop.interrupted {}
        try first.close()
        let journal = try Auth33Journal.read(base.parent)
        let attempt = base.parent.appendingPathComponent("migration").appendingPathComponent(journal.attempt.uuidString)
        func inspect(_ root: URL) throws -> Auth3Observation {
            try Auth33Database.inspect(root, principal: request.principal, profile: request.profile)
        }
        XCTAssertTrue(try inspect(attempt.appendingPathComponent("recovery")) == committed)
        try Auth33Database.compare(committed, inspect(attempt.appendingPathComponent(request.target.uuidString)))
        let next = try Auth32LeaseCoordinator(parent: base.parent)
        try Auth33Migration.run(request, on: next, grant: base.grant(.alpha))
        try next.close()
        try Auth33Database.compare(committed, inspect(base.parent.appendingPathComponent(request.target.uuidString)))
    }

    func testUnexpectedSealedPairRefusedBeforeRead() async throws {
        for point in [Auth33Point.verified, .beforeFence, .fenced] {
            let fixture = try await Auth33Fixture(self, history: .schedules)
            let base = fixture.base
            let request = try fixture.request()
            let first = try Auth32LeaseCoordinator(parent: base.parent)
            do {
                try Auth33Migration.run(request, on: first, grant: base.grant(.alpha)) { current in
                    if current == point {
                        throw Stop.interrupted
                    }
                }
                XCTFail("Missing sealed stop")
            } catch Stop.interrupted {}
            try first.close()
            let journal = try Auth33Journal.read(base.parent)
            let attempt = base.parent.appendingPathComponent("migration")
                .appendingPathComponent(journal.attempt.uuidString)
            let main: URL = switch point {
            case .verified: attempt.appendingPathComponent(request.target.uuidString).appendingPathComponent("store")
            case .beforeFence: attempt.appendingPathComponent("legacy")
            default: base.site(.alpha).url
            }
            let bytes = try Auth32Files.contents(main)
            let pair = ["-wal", "-shm"].map { URL(fileURLWithPath: main.path + $0) }
            for url in pair {
                try Auth33Files.put(url, bytes: Data([1]))
            }
            let next = try Auth32LeaseCoordinator(parent: base.parent)
            XCTAssertThrowsError(try Auth33Migration.run(request, on: next, grant: base.grant(.alpha))) {
                XCTAssertTrue($0 as? Auth32Error == .incomplete)
            }
            XCTAssertTrue(try Auth33Journal.read(base.parent).phase != .forward)
            XCTAssertTrue(try Auth32Files.contents(main) == bytes)
            for url in pair {
                XCTAssertTrue(try Auth32Files.contents(url) == Data([1]))
            }
            try next.close()
        }
    }
}

extension Auth33DatabaseTests {
    func testAdmittedEditRequiresFreshAuthorization() async throws {
        let fixture = try await Auth33Fixture(self, history: nil)
        let base = fixture.base
        let request = try fixture.request()
        let coordinator = try Auth32LeaseCoordinator(parent: base.parent)
        let issuer = Auth32Authority()
        let lease = try coordinator.activate(Auth32Grant(verified: [request.principal], authority: issuer))
        _ = try coordinator.perform(.edit(fixture.checkIn, "admitted"), lease: lease)
        issuer.invalidate()
        let edited = try base.observe(.alpha)
        XCTAssertThrowsError(try Auth33Migration.run(request, on: coordinator, grant: base.grant(.alpha))) {
            XCTAssertTrue($0 as? Auth32Error == .stale)
        }
        try coordinator.close()
        guard !FileManager.default.fileExists(atPath: base.parent.appendingPathComponent("migration").path) else {
            return XCTFail("Stale authorization advanced")
        }
        XCTAssertTrue(try base.observe(.alpha) == edited)
        let updated = try fixture.request()
        let next = try Auth32LeaseCoordinator(parent: base.parent)
        try Auth33Migration.run(updated, on: next, grant: base.grant(.alpha))
        let fresh = try next.activate(base.grant(.alpha))
        XCTAssertTrue(try next.perform(.read(fixture.checkIn), lease: fresh) == "admitted")
        try next.close()
    }

    func testSameOwnerClipExchangeCannotPublish() async throws {
        let fixture = try await Auth33Fixture(self, history: .schedules)
        let base = fixture.base
        let request = try fixture.request()
        let sibling = try XCTUnwrap(Auth33Files.originals(base.site(.beta).root, required: true))
        XCTAssertEqual(Set(Array(request.originals.values) + Array(sibling.values)).count, 4)
        let coordinator = try Auth32LeaseCoordinator(parent: base.parent)
        let root = base.parent.appendingPathComponent(request.target.uuidString)
        var swapped = false
        XCTAssertThrowsError(try Auth33Migration.run(request, on: coordinator, grant: base.grant(.alpha)) { point in
            guard point == .installed else { return }
            let journal = try Auth33Journal.read(base.parent)
            let files = request.originals.keys.sorted().map { root.appendingPathComponent($0) }
            guard files.count == 2 else { throw Auth3Failure.fixture }
            let contents = try files.map(Auth32Files.contents)
            for index in files.indices {
                let file = files[index]
                guard try Auth32Identity(root, directory: true) == journal.target?.directory,
                      try Auth32Identity(file) == journal.targetFiles?[file.lastPathComponent],
                      contents[index].count == 1 else { throw Auth3Failure.location }
                let handle = try FileHandle(forWritingTo: file)
                try handle.write(contentsOf: contents[1 - index])
                try handle.close()
            }
            swapped = true
        }) { XCTAssertTrue($0 as? Auth32Error == .corrupt) }
        XCTAssertTrue(swapped)
        XCTAssertTrue(try Auth33Files.originals(base.site(.alpha).root, required: true) == request.originals)
        XCTAssertTrue(try Auth33Files.originals(base.site(.beta).root, required: true) == sibling)
        try coordinator.close()
    }
}

extension Auth33DatabaseTests {
    func testBusyCheckpointPreservesSourceUntilReaderDrains() async throws {
        let fixture = try await Auth33Fixture(self, history: .schedules)
        let base = fixture.base
        let site = base.site(.alpha)
        let writer = try fixture.commitInWAL()
        defer { try? writer.close() }
        let request = try fixture.request()
        let committed = try base.observe(.alpha)
        var config = Configuration()
        config.readonly = true
        let reader = try DatabaseQueue(path: site.url.path, configuration: config)
        defer { try? reader.close() }
        let first = try Auth32LeaseCoordinator(parent: base.parent)
        try await reader.read { db in
            _ = try Int.fetchOne(db, sql: "SELECT count(*) FROM local_profiles")
            try Self.checkBusy(fixture, request, first)
        }
        try reader.close()
        try writer.close()
        try first.close()
        XCTAssertTrue(try base.observe(.alpha) == committed)
        let second = try Auth32LeaseCoordinator(parent: base.parent)
        try Auth33Migration.run(request, on: second, grant: base.grant(.alpha))
        try second.close()
        let root = base.parent.appendingPathComponent(request.target.uuidString)
        try Auth33Database.compare(committed, Auth33Database.inspect(
            root, principal: request.principal, profile: request.profile
        ))
    }

    private nonisolated static func checkBusy(
        _ fixture: Auth33Fixture, _ request: Auth33Request, _ first: Auth32LeaseCoordinator
    ) throws {
        let base = fixture.base
        var reached = false
        XCTAssertThrowsError(try Auth33Migration.run(request, on: first, grant: base.grant(.alpha)) { point in
            if point == .beforeFence {
                reached = true
            }
        }) { XCTAssertTrue($0 as? Auth32Error == .busy) }
        XCTAssertTrue(reached)
        XCTAssertTrue(try Auth33Journal.read(base.parent).phase == .fencing)
        XCTAssertTrue(try Auth32Identity(base.site(.alpha).url) == request.main)
    }
}
