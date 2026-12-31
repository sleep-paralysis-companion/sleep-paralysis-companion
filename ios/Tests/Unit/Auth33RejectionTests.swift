import Foundation
import GRDB
@testable import SleepParalysisCompanion
import XCTest

final class Auth33RejectionTests: XCTestCase {
    private enum Damage: CaseIterable {
        case wrongOwner, extra, alias, missingRegistry, changedBinding, occupiedTarget
    }

    func testInvalidDiscoveryAndCollisionPreserveSyntheticStores() async throws {
        for damage in Damage.allCases {
            let fixture = try await Auth33Fixture(self, history: nil)
            let request = try fixture.request()
            let root = fixture.base.site(.alpha).root
            switch damage {
            case .wrongOwner:
                break
            case .extra:
                try Data([1]).write(to: root.appendingPathComponent("unexpected"))
            case .alias:
                let alias = root.appendingPathComponent("unexpected")
                try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.base.site(.alpha).url)
            case .missingRegistry:
                try FileManager.default.removeItem(at: fixture.base.parent.appendingPathComponent("registry"))
            case .changedBinding:
                let queue = try DatabaseQueue(path: fixture.base.site(.alpha).url.path)
                try await queue.write { db in
                    try db.execute(sql: "UPDATE account_bindings SET userID = ?", arguments: [UUID().uuidString])
                }
                try queue.close()
            case .occupiedTarget:
                try FileManager.default.createDirectory(
                    at: fixture.base.parent.appendingPathComponent(request.target.uuidString),
                    withIntermediateDirectories: false
                )
            }
            let source = try fixture.base.observe(.alpha)
            let sibling = try fixture.base.observe(.beta)
            let sourceFiles = try Auth33Files.originals(root, required: true)
            let siblingFiles = try Auth33Files.originals(fixture.base.site(.beta).root, required: true)
            let coordinator = try Auth32LeaseCoordinator(parent: fixture.base.parent)
            let grant = fixture.base.grant(damage == .wrongOwner ? .beta : .alpha)
            XCTAssertThrowsError(try Auth33Migration.run(request, on: coordinator, grant: grant))
            XCTAssertTrue(try fixture.base.observe(.alpha) == source)
            XCTAssertTrue(try fixture.base.observe(.beta) == sibling)
            XCTAssertTrue(try Auth33Files.originals(root, required: true) == sourceFiles)
            XCTAssertTrue(try Auth33Files.originals(fixture.base.site(.beta).root, required: true) == siblingFiles)
            try coordinator.close()
        }
    }

    func testDiskAndMissingJournalStopWithoutChangingOriginalOrSibling() async throws {
        for removeJournal in [false, true] {
            let fixture = try await Auth33Fixture(self, history: nil)
            let request = try fixture.request()
            let source = try fixture.base.observe(.alpha)
            let sibling = try fixture.base.observe(.beta)
            let coordinator = try Auth32LeaseCoordinator(parent: fixture.base.parent)
            XCTAssertThrowsError(try Auth33Migration
                .run(request, on: coordinator, grant: fixture.base.grant(.alpha)) { point in
                    if removeJournal, point == .journaled {
                        try FileManager.default
                            .removeItem(at: fixture.base.parent.appendingPathComponent("migration/journal"))
                    } else if !removeJournal, point == .copy {
                        throw Auth32Error.disk
                    }
                })
            XCTAssertTrue(try fixture.base.observe(.alpha) == source)
            XCTAssertTrue(try fixture.base.observe(.beta) == sibling)
            try coordinator.close()
        }
    }

    func testCleanupWithdrawalAndWorkerReplacementStopAtRevalidation() async throws {
        for replace in [false, true] {
            let fixture = try await Auth33Fixture(self, history: nil)
            let request = try fixture.request()
            let source = try fixture.base.observe(.alpha)
            let sibling = try fixture.base.observe(.beta)
            let cleanup = Auth32Authority()
            let coordinator = try Auth32LeaseCoordinator(parent: fixture.base.parent, cleanup: cleanup)
            XCTAssertThrowsError(try Auth33Migration
                .run(request, on: coordinator, grant: fixture.base.grant(.alpha)) { point in
                    guard point == .discovered else { return }
                    if replace {
                        let lock = fixture.base.site(.alpha).url.appendingPathExtension("settings-worker.lock")
                        try FileManager.default.removeItem(at: lock)
                        try Data().write(to: lock, options: .withoutOverwriting)
                    } else {
                        cleanup.invalidate()
                    }
                })
            XCTAssertTrue(try fixture.base.observe(.alpha) == source)
            XCTAssertTrue(try fixture.base.observe(.beta) == sibling)
            cleanup.renew()
            try coordinator.close()
        }
    }

    func testSourceReplacementIsDetectedAndOriginalRemainsRecoverable() async throws {
        let fixture = try await Auth33Fixture(self, history: nil)
        let request = try fixture.request()
        let source = try fixture.base.observe(.alpha)
        let sibling = try fixture.base.observe(.beta)
        let store = fixture.base.site(.alpha).url
        let displaced = fixture.base.site(.alpha).root.appendingPathComponent("displaced-test-store")
        let coordinator = try Auth32LeaseCoordinator(parent: fixture.base.parent)
        XCTAssertThrowsError(try Auth33Migration
            .run(request, on: coordinator, grant: fixture.base.grant(.alpha)) { point in
                guard point == .discovered else { return }
                try FileManager.default.moveItem(at: store, to: displaced)
                try Data().write(to: store, options: .withoutOverwriting)
            })
        try FileManager.default.removeItem(at: store)
        try FileManager.default.moveItem(at: displaced, to: store)
        XCTAssertTrue(try fixture.base.observe(.alpha) == source)
        XCTAssertTrue(try fixture.base.observe(.beta) == sibling)
        try coordinator.close()
    }
}

extension Auth33RejectionTests {
    private enum Interruption: CaseIterable {
        case truncated, swapped, replaced, protection, flush, canceled, budget
    }

    func testDamagedPrivateTreeOrFailedWriteCannotPublish() async throws {
        for damage in Interruption.allCases {
            let fixture = try await Auth33Fixture(self, history: .schedules)
            let base = fixture.base
            let request = try fixture.request()
            let source = try base.observe(.alpha)
            let sibling = try base.observe(.beta)
            let coordinator = try Auth32LeaseCoordinator(parent: base.parent)
            var exercised = false
            XCTAssertThrowsError(try Auth33Migration.run(
                request, on: coordinator, grant: base.grant(.alpha), available: damage == .budget ? 0 : nil
            ) { point in
                if point == .discovered, damage == .budget {
                    exercised = true
                }
                if point == .protection, damage == .protection {
                    exercised = true
                    throw Auth32Error.protection
                }
                if point == .flush, damage == .flush {
                    exercised = true
                    throw Auth32Error.disk
                }
                if point == .copy, damage == .canceled {
                    exercised = true
                    throw CancellationError()
                }
                guard point == .installed else { return }
                let target = base.parent.appendingPathComponent(request.target.uuidString)
                let file = target.appendingPathComponent(Auth3Owner.clipID.uuidString)
                switch damage {
                case .truncated, .swapped:
                    let bytes = damage == .truncated ? Data() : Auth3Owner.beta.marker
                    let handle = try FileHandle(forWritingTo: file)
                    try handle.truncate(atOffset: 0)
                    try handle.write(contentsOf: bytes)
                    try handle.close()
                case .replaced:
                    let main = target.appendingPathComponent("store")
                    let saved = base.parent.appendingPathComponent(UUID().uuidString)
                    try FileManager.default.moveItem(at: main, to: saved)
                    try FileManager.default.copyItem(at: saved, to: main)
                    try Auth32Files.protect(main, as: Auth32Files.owner)
                default: return
                }
                exercised = true
            })
            XCTAssertTrue(exercised)
            try coordinator.close()
            let fresh = try Auth32LeaseCoordinator(parent: base.parent)
            XCTAssertThrowsError(try fresh.activate(base.grant(.alpha)))
            if [.truncated, .swapped, .replaced].contains(damage) {
                XCTAssertThrowsError(try Auth33Migration.run(request, on: fresh, grant: base.grant(.alpha)))
            }
            XCTAssertTrue(try base.observe(.alpha) == source)
            XCTAssertTrue(try base.observe(.beta) == sibling)
            try fresh.close()
        }
    }

    func testStaleJournalAndRegistryCannotDisplaceEditedGeneration() async throws {
        for index in [false, true] {
            let fixture = try await Auth33Fixture(self, history: nil)
            let base = fixture.base
            let request = try fixture.request()
            let sibling = try base.observe(.beta)
            let coordinator = try Auth32LeaseCoordinator(parent: base.parent)
            let path = base.parent.appendingPathComponent(index ? "registry" : "migration/journal")
            var stale = Data()
            try Auth33Migration.run(request, on: coordinator, grant: base.grant(.alpha)) { point in
                if point == .verified {
                    stale = try Auth32Files.contents(path)
                }
            }
            let lease = try coordinator.activate(base.grant(.alpha))
            _ = try coordinator.perform(.edit(fixture.checkIn, "later"), lease: lease)
            try coordinator.close()
            let current = try Auth32Files.contents(path)
            func replace(_ data: Data) throws {
                let handle = try FileHandle(forWritingTo: path)
                try handle.truncate(atOffset: 0)
                try handle.write(contentsOf: data)
                try handle.synchronize()
                try handle.close()
            }
            try replace(stale)
            let next = try Auth32LeaseCoordinator(parent: base.parent)
            XCTAssertThrowsError(try next.activate(base.grant(.alpha)))
            XCTAssertThrowsError(try Auth33Migration.run(request, on: next, grant: base.grant(.alpha)))
            try next.close()
            try replace(current)
            let recovered = try Auth32LeaseCoordinator(parent: base.parent)
            let fresh = try recovered.activate(base.grant(.alpha))
            XCTAssertTrue(try recovered.perform(.read(fixture.checkIn), lease: fresh) == "later")
            XCTAssertTrue(try base.observe(.beta) == sibling)
            try recovered.close()
        }
    }
}
