import Foundation
import GRDB
@testable import SleepParalysisCompanion
import XCTest

final class Auth32BoundaryTests: XCTestCase {
    func testMissingMainCannotBecomeAStore() throws {
        let space = try Auth3Space(self)
        let site = space.first
        var config = Configuration()
        config.readonly = true
        XCTAssertThrowsError(try DatabaseQueue(path: site.url.path, configuration: config))
        XCTAssertFalse(FileManager.default.fileExists(atPath: site.url.path))
        XCTAssertThrowsError(try Auth32Store.perform(
            .edit(Phase1BFixture.entityID, "test"),
            url: site.url,
            owner: (UUID(), UUID()),
            verify: {},
            commit: {}
        ))
        XCTAssertFalse(FileManager.default.fileExists(atPath: site.url.path))
    }
}

extension Auth32BoundaryTests {
    func testAttributeReadback() throws {
        let site = try Auth3Space(self).first
        try Data().write(to: site.url)
        for item in [site.root, site.url] {
            try Auth32Files.protect(item, as: .complete)
            try Auth32Files.check(item, as: .complete)
            XCTAssertThrowsError(try Auth32Files.check(item, as: Auth32Files.owner))
        }
    }
}
