import Foundation
@testable import SleepParalysisCompanion
import XCTest

final class Auth33FenceTests: XCTestCase {
    func testOlderReaderRefusesSentinelWithoutSidecars() throws {
        let space = try Auth3Space(self)
        let url = space.first.url
        try Data().write(to: url, options: .withoutOverwriting)
        try Auth32Files.protect(url, as: Auth32Files.owner)
        try Auth33Fence.prepare(url)
        try Auth33Fence.verify(url)
        XCTAssertThrowsError(try LocalDatabase(path: url.path)) { error in
            XCTAssertEqual(error as? LocalDatabaseError, .unsupportedNewerSchema(found: 2_147_483_647, supported: 14))
        }
        try Auth33Fence.verify(url)
    }

    func testOlderReaderRefusesSentinelWithStaleSidecars() throws {
        let space = try Auth3Space(self)
        let url = space.first.url
        try Data().write(to: url, options: .withoutOverwriting)
        try Auth32Files.protect(url, as: Auth32Files.owner)
        try Auth33Fence.prepare(url)
        for suffix in ["-wal", "-shm"] {
            try Data([0]).write(to: URL(fileURLWithPath: url.path + suffix), options: .withoutOverwriting)
        }
        XCTAssertThrowsError(try LocalDatabase(path: url.path))
        try Auth33Fence.verify(url)
    }

    func testMissingDatabaseIsCreatedByOlderReaderPositiveControl() async throws {
        let space = try Auth3Space(self)
        let url = space.first.url
        XCTAssertThrowsError(try Auth33Fence.verify(url))
        let database = try LocalDatabase(path: url.path)
        let pool = await database.pool
        let version = try await database.schemaVersion()
        XCTAssertEqual(version, LocalSchema.currentVersion)
        try pool.close()
    }
}
