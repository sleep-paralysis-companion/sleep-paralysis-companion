import CryptoKit
import Foundation
@testable import SleepParalysisCompanion
import XCTest

final class Auth32RegistryTests: XCTestCase {
    func testRestartAndExclusiveAuthority() async throws {
        let fixture = try Auth32Fixture(self)
        try await fixture.seed()
        let principal = fixture.principal(.alpha)
        for _ in 0 ..< 2 {
            let registry = try Auth32Registry(parent: fixture.parent)
            let binding = try registry.resolve(principal)
            XCTAssertTrue(try registry.perform(.read(Phase1BFixture.entityID), on: binding, commit: {}) == "alpha")
            XCTAssertThrowsError(try Auth32Registry(parent: fixture.parent)) { error in
                XCTAssertTrue(error as? Auth32Error == .busy)
            }
            XCTAssertThrowsError(try fixture.register(.alpha, in: registry))
            XCTAssertThrowsError(try registry.resolve(Auth32Principal(project: UUID(), subject: principal.subject)))
            withExtendedLifetime(registry) {}
        }
    }

    func testProvisioningRollback() async throws {
        let fixture = try Auth32Fixture(self)
        try await fixture.prepare(.alpha)
        for fault in [Auth32Error.locked, .disk, .protection, .transaction] {
            let registry = try Auth32Registry(parent: fixture.parent, fault: fault)
            XCTAssertThrowsError(try fixture.register(.alpha, in: registry)) { error in
                XCTAssertTrue(error as? Auth32Error == fault)
            }
            XCTAssertThrowsError(try registry.resolve(fixture.principal(.alpha)))
        }
        let registry = try Auth32Registry(parent: fixture.parent)
        try fixture.register(.alpha, in: registry)
        _ = try registry.resolve(fixture.principal(.alpha))
    }
}

extension Auth32RegistryTests {
    func testConcurrentProvisioningRejectsDuplicatePrincipalAndRoot() async throws {
        let fixture = try Auth32Fixture(self)
        try await fixture.prepare(.alpha)
        let registry = try Auth32Registry(parent: fixture.parent)
        let wins = await withTaskGroup(of: Bool.self) { group in
            for _ in 0 ..< 2 {
                group.addTask {
                    do {
                        try fixture.register(.alpha, in: registry)
                        return true
                    } catch { return false }
                }
            }
            var count = 0
            for await won in group where won {
                count += 1
            }
            return count
        }
        XCTAssertEqual(wins, 1)
        let binding = try registry.resolve(fixture.principal(.alpha))
        XCTAssertThrowsError(try registry.provision(
            fixture.principal(.beta), root: binding.root, profile: binding.profile
        ))
        XCTAssertThrowsError(try registry.provision(
            binding.principal, root: UUID(), profile: binding.profile
        ))
        XCTAssertTrue(try registry.resolve(binding.principal) == binding)
    }

    func testMissingRegistryAndPendingCleanupCannotRecoverByGuessing() async throws {
        let fixture = try Auth32Fixture(self)
        try await fixture.seed()
        let before = try fixture.observe(.alpha)
        do {
            let registry = try Auth32Registry(parent: fixture.parent, cleanupPending: { true })
            XCTAssertThrowsError(try registry.resolve(fixture.principal(.alpha)))
        }
        let index = fixture.parent.appendingPathComponent("registry")
        try FileManager.default.removeItem(at: index)
        let registry = try Auth32Registry(parent: fixture.parent)
        XCTAssertThrowsError(try registry.resolve(fixture.principal(.alpha))) { error in
            XCTAssertTrue(error as? Auth32Error == .incomplete)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: index.path))
        XCTAssertTrue(try fixture.observe(.alpha) == before)
    }

    func testFileLinksAndSwaps() async throws {
        let fixture = try Auth32Fixture(self)
        try await fixture.seed()
        let registry = try Auth32Registry(parent: fixture.parent)
        let principal = fixture.principal(.alpha)
        let first = fixture.site(.alpha)
        let other = fixture.site(.beta)
        let manager = FileManager.default
        let before = try fixture.observe(.beta)
        let binding = try registry.resolve(principal)
        for name in ["store", "marker", "store.settings-worker.lock", "store-journal", "store-wal", "store-shm"] {
            let item = first.root.appendingPathComponent(name)
            let saved = fixture.parent.appendingPathComponent(UUID().uuidString)
            let existed = manager.fileExists(atPath: item.path)
            if existed {
                try manager.moveItem(at: item, to: saved)
            }
            try manager.createSymbolicLink(at: item, withDestinationURL: other.marker)
            XCTAssertThrowsError(try registry.perform(.read(Phase1BFixture.entityID), on: binding, commit: {}))
            try manager.removeItem(at: item)
            try manager.linkItem(at: other.marker, to: item)
            XCTAssertThrowsError(try registry.resolve(principal))
            try manager.removeItem(at: item)
            if existed {
                try manager.moveItem(at: saved, to: item)
            }
        }
        let backup = fixture.parent.appendingPathComponent(UUID().uuidString)
        try manager.moveItem(at: first.root, to: backup)
        XCTAssertThrowsError(try registry.resolve(principal))
        try manager.createSymbolicLink(at: first.root, withDestinationURL: other.root)
        XCTAssertThrowsError(try registry.resolve(principal))
        try manager.removeItem(at: first.root)
        try manager.moveItem(at: other.root, to: first.root)
        XCTAssertThrowsError(try registry.resolve(principal))
        try manager.moveItem(at: first.root, to: other.root)
        try manager.moveItem(at: backup, to: first.root)
        XCTAssertTrue(try fixture.observe(.beta) == before)
        XCTAssertTrue(try registry.resolve(principal) == binding)
    }
}

extension Auth32RegistryTests {
    func testInvalidSnapshotsNeverGrantAccess() async throws {
        let fixture = try Auth32Fixture(self)
        try await fixture.seed()
        let index = fixture.parent.appendingPathComponent("registry")
        let original = try Data(contentsOf: index)
        let registry = try Auth32Registry(parent: fixture.parent)
        let principal = fixture.principal(.alpha)
        let before = try fixture.observe(.alpha)
        for expected in [Auth32Error.version, .conflict, .incomplete, .unsafe, .corrupt] {
            var object = try XCTUnwrap(PropertyListSerialization.propertyList(
                from: original.dropFirst(32), format: nil
            ) as? [String: Any])
            var entries = try XCTUnwrap(object["entries"] as? [[String: Any]])
            switch expected {
            case .version: object["version"] = 2
            case .conflict: entries.append(entries[0])
            case .incomplete: entries[0]["ready"] = false
            case .unsafe: entries[0]["root"] = "../store"
            default: break
            }
            object["entries"] = entries
            let body = try PropertyListSerialization.data(fromPropertyList: object, format: .binary, options: 0)
            let bytes = expected == .corrupt ? Data([0]) : Data(SHA256.hash(data: body)) + body
            try bytes.write(to: index)
            XCTAssertThrowsError(try registry.resolve(principal)) { error in
                XCTAssertTrue(error as? Auth32Error == (expected == .unsafe ? .corrupt : expected))
            }
            XCTAssertTrue(try Data(contentsOf: index) == bytes)
        }
        try original.write(to: index)
        _ = try registry.resolve(principal)
        XCTAssertTrue(try fixture.observe(.alpha) == before)
    }

    func testRemovedOrSubstitutedAfterLookup() async throws {
        for replacement in [false, true] {
            let fixture = try Auth32Fixture(self)
            try await fixture.seed()
            let first = fixture.site(.alpha)
            let second = fixture.site(.beta)
            let before = try fixture.observe(.beta)
            let principal = fixture.principal(.alpha)
            let binding = try Auth32Registry(parent: fixture.parent).resolve(principal)
            let registry = try Auth32Registry(parent: fixture.parent, beforeOpen: {
                try FileManager.default.removeItem(at: first.url)
                if replacement {
                    try FileManager.default.copyItem(at: second.url, to: first.url)
                }
            })
            XCTAssertThrowsError(try registry.perform(
                .edit(Phase1BFixture.entityID, "blocked"),
                on: binding,
                commit: {}
            ))
            XCTAssertTrue(FileManager.default.fileExists(atPath: first.url.path) == replacement)
            XCTAssertTrue(try fixture.observe(.beta) == before)
            if replacement {
                XCTAssertTrue(try Data(contentsOf: first.url) == Data(contentsOf: second.url))
            }
        }
    }
}

extension Auth32RegistryTests {
    func testEmptyInstallationAndUnexpectedPaths() throws {
        let manager = FileManager.default
        let parent = manager.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: parent, withIntermediateDirectories: false)
        let identity = try Auth32Identity(parent, directory: true)
        defer {
            if (try? Auth32Identity(parent, directory: true)) == identity {
                XCTAssertNoThrow(try manager.removeItem(at: parent))
            }
        }
        let registry = try Auth32Registry(parent: parent)
        let principal = Auth32Principal(project: UUID(), subject: UUID())
        XCTAssertThrowsError(try registry.resolve(principal)) { error in
            XCTAssertTrue(error as? Auth32Error == .empty)
        }
        XCTAssertTrue(try manager.contentsOfDirectory(atPath: parent.path).isEmpty)
        for path in ["primary", "../../primary", "/primary", UUID().uuidString.lowercased()] {
            XCTAssertThrowsError(try Auth32Registry(parent: parent.appendingPathComponent(path)))
        }
        withExtendedLifetime(registry) {}
    }

    func testProtectedRegistryReplacementAndFailedSecondCommit() async throws {
        let fixture = try Auth32Fixture(self)
        try await fixture.prepare(.alpha)
        try await fixture.prepare(.beta)
        let index = fixture.parent.appendingPathComponent("registry")
        try fixture.register(.alpha, in: Auth32Registry(parent: fixture.parent))
        let original = try Auth32Identity(index)
        try Auth32Files.check(index, as: .complete)
        do {
            let registry = try Auth32Registry(parent: fixture.parent, fault: .transaction)
            XCTAssertThrowsError(try fixture.register(.beta, in: registry))
            XCTAssertTrue(try Auth32Identity(index) == original)
            _ = try registry.resolve(fixture.principal(.alpha))
            XCTAssertThrowsError(try registry.resolve(fixture.principal(.beta)))
        }
        let registry = try Auth32Registry(parent: fixture.parent)
        try fixture.register(.beta, in: registry)
        XCTAssertTrue(try Auth32Identity(index) != original)
        try Auth32Files.check(index, as: .complete)
        let saved = try Data(contentsOf: index)
        try FileManager.default.removeItem(at: index)
        try saved.write(to: index, options: .withoutOverwriting)
        try Auth32Files.protect(index, as: .complete)
        XCTAssertThrowsError(try registry.resolve(fixture.principal(.alpha)))
    }
}
