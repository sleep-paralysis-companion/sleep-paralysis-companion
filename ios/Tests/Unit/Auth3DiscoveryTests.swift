import Foundation
import GRDB
@testable import SleepParalysisCompanion
import XCTest

final class Auth3DiscoveryTests: XCTestCase {
    func testOpeningMissingStore() async throws {
        let space = try Auth3Space(self)
        let site = space.first
        XCTAssertFalse(FileManager.default.fileExists(atPath: site.url.path))
        let store = try LocalDatabase(path: site.url.path)
        let pool = await store.pool
        defer { XCTAssertNoThrow(try pool.close()) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: site.url.path))
        let result = try Auth3Observation.read(pool, site: site)
        XCTAssertTrue(result.history == LocalSchema.migrator().migrations)
        XCTAssertTrue(result.tables["local_profiles"]?.isEmpty == true)
        XCTAssertTrue(result.tables["sync_operations"]?.isEmpty == true)
    }

    func testGuestAndEmptySchemaHaveSameFirstOwnerProbe() async throws {
        let space = try Auth3Space(self)
        let empty = try DatabaseQueue(path: space.second.url.path)
        do {
            defer { XCTAssertNoThrow(try empty.close()) }
            try LocalSchema.migrator().migrate(empty)
        }
        try space.second.requireExisting()
        for site in [space.guest, space.second] {
            let store = try LocalDatabase(path: site.url.path)
            let pool = await store.pool
            defer { XCTAssertNoThrow(try pool.close()) }
            let guest = site.url == space.guest.url
            if guest {
                try await store.createProfile(Phase1BFixture.profile(), settings: Phase1BFixture.settings())
            }
            let before = try Auth3Observation.read(pool, site: site)
            let owner = try await store.firstProfileAccountUserID()
            let hint = try await store.savedAccountEntryHint()
            XCTAssertTrue(owner == nil && hint.hasSavedProfile == guest && hint.provider == nil)
            XCTAssertTrue(before.tables["account_bindings"]?.isEmpty == true)
            XCTAssertTrue(before.tables["local_profiles"]?.count == (guest ? 1 : 0))
            XCTAssertTrue(try Auth3Observation.read(pool, site: site) == before)
        }
    }

    func testFirstOwnerProbeMissesAbsentAndConflictingBindings() async throws {
        let space = try Auth3Space(self)
        for site in [space.first, space.second] {
            let store = try LocalDatabase(path: site.url.path)
            let pool = await store.pool
            defer { XCTAssertNoThrow(try pool.close()) }
            try await Auth3Owner.alpha.seed(store, site: site)
            let missing = site.url == space.first.url
            try await pool.write { database in
                if missing {
                    try database.execute(sql: "DELETE FROM account_bindings")
                } else {
                    try database.execute(sql: "UPDATE account_bindings SET userID = ?", arguments: [
                        Auth3Owner.beta.subject.uuidString,
                    ])
                }
                XCTAssertTrue(database.changesCount == 1)
            }
            let before = try Auth3Observation.read(pool, site: site)
            let owner = try await store.firstProfileAccountUserID()
            let binding = try await store.accountBinding(profileID: Phase1BFixture.profileID)
            XCTAssertTrue(owner == Auth3Owner.alpha.subject)
            XCTAssertTrue(binding?.userID == (missing ? nil : Auth3Owner.beta.subject))
            XCTAssertTrue(try Auth3Observation.read(pool, site: site) == before)
        }
    }

    func testNewerAndCorruptStoresAreRejectedWithoutReset() async throws {
        let space = try Auth3Space(self)
        let newer = space.first
        _ = try await Auth3HistoryFixture.replay.seed(newer)
        let before: Auth3Observation
        let version = LocalSchema.currentVersion + 1
        do {
            let queue = try DatabaseQueue(path: newer.url.path)
            defer { XCTAssertNoThrow(try queue.close()) }
            try await queue.write { database in
                try database.execute(sql: "UPDATE spc_schema_metadata SET schema_version = ?", arguments: [version])
            }
            before = try Auth3Observation.read(queue, site: newer)
        }
        let corrupt = space.second
        let bytes = Data(repeating: 0xAA, count: 512)
        try bytes.write(to: corrupt.url, options: .withoutOverwriting)
        for _ in 0 ..< 2 {
            assertRejected(
                newer,
                expected: .unsupportedNewerSchema(found: version, supported: LocalSchema.currentVersion)
            )
            assertRejected(corrupt, expected: .corruptOrUnreadable)
            XCTAssertTrue(try Data(contentsOf: corrupt.url) == bytes)
            var configuration = Configuration()
            configuration.readonly = true
            let reader = try DatabaseQueue(path: newer.url.path, configuration: configuration)
            defer { XCTAssertNoThrow(try reader.close()) }
            XCTAssertTrue(try Auth3Observation.read(reader, site: newer) == before)
        }
    }

    private func assertRejected(_ site: Auth3Site, expected: LocalDatabaseError) {
        XCTAssertThrowsError(try LocalDatabase(path: site.url.path)) { error in
            XCTAssertTrue(error as? LocalDatabaseError == expected)
        }
    }

    func testInvalidAndAliasedDestinationsFailBeforeOpen() throws {
        let space = try Auth3Space(self)
        let site = space.stage
        let manager = FileManager.default
        XCTAssertThrowsError(try site.requireExisting())
        for candidate in [nil, space.first.url, site.root.appendingPathComponent("../escape")] {
            XCTAssertThrowsError(try site.validate(candidate))
        }
        XCTAssertTrue(try manager.contentsOfDirectory(atPath: site.root.path).isEmpty)
        try Data([1]).write(to: space.first.url, options: .withoutOverwriting)
        try manager.createSymbolicLink(at: site.url, withDestinationURL: space.first.url)
        XCTAssertThrowsError(try site.validate(site.url))
        try manager.linkItem(at: space.first.url, to: space.second.url)
        XCTAssertThrowsError(try space.second.validate(space.second.url))
        XCTAssertTrue(try Data(contentsOf: space.first.url) == Data([1]))
    }

    func testLockedWriteAndLowSpaceLeaveOwnerIntact() async throws {
        let site = try Auth3Space(self).first
        let before: Auth3Observation
        do {
            let setup = try LocalDatabase(path: site.url.path)
            let pool = await setup.pool
            defer { XCTAssertNoThrow(try pool.close()) }
            try await Auth3Owner.alpha.seed(setup, site: site)
            before = try Auth3Observation.read(pool, site: site)
        }
        for code in [CocoaError.Code.fileWriteNoPermission, .fileWriteOutOfSpace] {
            let store = try LocalDatabase(path: site.url.path, writeFault: Refusal(code: code))
            let writer = await store.pool
            defer { XCTAssertNoThrow(try writer.close()) }
            do {
                try await store.updateBedtimeRemindersEnabled(false, profileID: Phase1BFixture.profileID)
                XCTFail("Write unexpectedly succeeded")
            } catch LocalDatabaseError.writeFailed {}
            XCTAssertTrue(try Auth3Observation.read(writer, site: site) == before)
        }
    }
}

private nonisolated struct Refusal: LocalWriteFaultInjecting {
    let code: CocoaError.Code
    func beforeWrite() throws {
        throw CocoaError(code)
    }
}
