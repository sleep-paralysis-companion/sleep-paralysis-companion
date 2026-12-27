import Foundation
import GRDB
import XCTest

final class Auth341WALTests: XCTestCase {
    @MainActor
    func testReplacedClosedWALPairCannotAuthorizeOlderMain() async throws {
        try await replacedPair(afterLease: false)
    }

    @MainActor
    func testReplacedClosedWALPairAfterLeaseCannotActivateOlderMain() async throws {
        try await replacedPair(afterLease: true)
    }

    @MainActor
    func testInitializedReplacementAfterLeaseCannotActivateOlderMain() async throws {
        try await replacedPair(afterLease: true, initialize: true)
    }

    @MainActor
    func testEmptyReplacementAtSameOrdinalCannotRecover() async throws {
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        try rig.reach(.published)
        XCTAssertTrue(rig.flow.visible?.receipt == 1)
        let site = rig.fixture.base.site(.alpha)
        let writer = try rig.fixture.commitInWAL()
        defer { try? writer.close() }
        var config = Configuration()
        config.readonly = true
        let reader = try DatabaseQueue(path: site.url.path, configuration: config)
        defer { try? reader.close() }
        let main = try Data(contentsOf: site.url)
        try rig.restart()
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
            try Auth33Files.put(sidecar)
        }
        XCTAssertThrowsError(try rig.flow.recover() as UUID)
        rig.flow.assertUnopened()
        XCTAssertTrue(try Data(contentsOf: site.url) == main)
        for suffix in ["-wal", "-shm"] {
            XCTAssertTrue(try Data(contentsOf: URL(fileURLWithPath: site.url.path + suffix)).isEmpty)
        }
    }

    @MainActor
    func testUnchangedAndCheckpointedWALRemainUsable() async throws {
        for checkpoint in [false, true] {
            let rig = try await Auth34Rig(self)
            defer { try? rig.flow.shutdown() }
            let writer = try rig.fixture.commitInWAL()
            defer { try? writer.close() }
            let (id, _) = try rig.flow.review(rig.first)
            try rig.flow.inspect(id, evidence: .existing(rig.first))
            if checkpoint {
                try await writer.writeWithoutTransaction { db in
                    let row = try XCTUnwrap(Row.fetchOne(db, sql: "PRAGMA wal_checkpoint(TRUNCATE)"))
                    XCTAssertTrue((row[0] as Int) == 0)
                }
            }
            try rig.flow.consent(id)
            try rig.flow.finish(id)
            XCTAssertTrue(rig.flow.visible?.receipt == 1)
        }
    }

    @MainActor
    private func replacedPair(afterLease: Bool, initialize: Bool = false) async throws {
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        let fixture = rig.fixture
        let site = fixture.base.site(.alpha)
        let older = try fixture.base.observe(.alpha)
        let writer = try fixture.commitInWAL()
        defer { try? writer.close() }
        let committed = try fixture.base.observe(.alpha)
        XCTAssertTrue(committed != older)

        let (id, _) = try rig.flow.review(rig.first)
        try rig.flow.inspect(id, evidence: .existing(rig.first))
        XCTAssertTrue(rig.flow.phase == .eligible)
        rig.flow.assertUnopened()
        if afterLease {
            try rig.flow.consent(id)
            for _ in 0 ..< 4 {
                try rig.flow.advance(id)
            }
            XCTAssertTrue(rig.flow.phase == .leased)
        }

        // Leave a read-only connection last; both connections are closed before
        // quarantining only the identified sidecars of this disposable fixture.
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
        for suffix in ["-wal", "-shm"] {
            try Auth33Files.put(URL(fileURLWithPath: site.url.path + suffix))
        }
        XCTAssertTrue(try Data(contentsOf: site.url) == main)
        var initializedReader: DatabaseQueue?
        if initialize {
            initializedReader = try DatabaseQueue(path: site.url.path, configuration: config)
            XCTAssertTrue(try Auth3Observation.read(XCTUnwrap(initializedReader), site: site) == older)
        }
        defer { try? initializedReader?.close() }

        var accepted = false
        do {
            if afterLease {
                try rig.flow.advance(id)
            } else {
                try rig.flow.consent(id)
            }
            accepted = true
        } catch {}
        XCTAssertFalse(accepted)
        if accepted {
            // Preserve the observed unsafe continuation for Gate 0, including
            // the same receipt ordinal and the effect of a cold restart.
            try rig.flow.finish(id)
            XCTAssertTrue(rig.flow.visible?.receipt == 1)
            XCTAssertTrue(try fixture.base.observe(.alpha) == older)
            let ticket = try XCTUnwrap(rig.flow.worker)
            _ = try ticket.coordinator.perform(.edit(fixture.checkIn, "WAL regression"), lease: ticket.lease)
            XCTAssertTrue(try fixture.base.observe(.alpha) != older)
            try rig.restart()
            let resumed = try rig.flow.recover()
            try rig.flow.finish(resumed)
            XCTAssertTrue(rig.flow.visible?.receipt == 1)
            XCTAssertTrue(rig.flow.visible?.checkIns[fixture.checkIn]?.note == "WAL regression")
        } else {
            rig.flow.assertUnopened()
            if !afterLease {
                try rig.slots.requireEmpty()
            }
            XCTAssertTrue(try Data(contentsOf: site.url) == main)
        }
    }
}
