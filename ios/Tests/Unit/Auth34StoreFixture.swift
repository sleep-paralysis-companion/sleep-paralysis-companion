import Foundation
import XCTest

extension Auth33Fixture {
    private enum Interrupted: Error { case publication }

    func forward() throws {
        let intent = try request()
        let first = try Auth32LeaseCoordinator(parent: base.parent)
        do {
            try Auth33Migration.run(intent, on: first, grant: base.grant(.alpha)) {
                if $0 == .published {
                    throw Interrupted.publication
                }
            }
            throw Auth3Failure.fixture
        } catch Interrupted.publication {}
        try first.close()
        let resumed = try Auth32LeaseCoordinator(parent: base.parent)
        defer { try? resumed.close() }
        for owner in [Auth3Owner.alpha, .beta] {
            XCTAssertThrowsError(try resumed.inspect(base.grant(owner)))
        }
        try Auth33Migration.run(intent, on: resumed, grant: base.grant(.alpha))
        let current = try resumed.inspect(base.grant(.alpha))
        XCTAssertTrue(current.binding.root == intent.target && current.binding.generation == 2)
    }

    func observeCurrent(_ owner: Auth3Owner) throws -> Auth3Observation {
        let names = try FileManager.default.contentsOfDirectory(atPath: base.parent.path)
        guard owner == .alpha, names.contains("migration") else { return try base.observe(owner) }
        let journal = try Auth33Journal.read(base.parent)
        guard journal.phase == .forward, let target = journal.target,
              target.principal == base.principal(owner) else { throw Auth3Failure.fixture }
        let directory = base.parent.appendingPathComponent(target.root.uuidString)
        return try Auth33Database.inspect(directory, principal: target.principal, profile: target.profile)
    }
}
