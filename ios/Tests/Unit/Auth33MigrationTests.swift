import Foundation
@testable import SleepParalysisCompanion
import XCTest

final class Auth33MigrationTests: XCTestCase {
    func testImportAndReplacement() async throws {
        let histories: [Auth3HistoryFixture?] = [.schedules, .reminders(true), .reminders(false), .replay, nil]
        for history in histories {
            let fixture = try await Auth33Fixture(self, history: history)
            let request = try fixture.request()
            let base = fixture.base
            let sibling = try base.observe(.beta)
            let before = try base.observe(.alpha)
            let coordinator = try Auth32LeaseCoordinator(parent: base.parent)
            var last = Auth33Point.beforeFreeze
            do {
                try Auth33Migration.run(request, on: coordinator, grant: base.grant(.alpha)) { last = $0 }
            } catch {
                XCTFail("Import failed after \(last), version \(history?.version ?? 0)")
                throw error
            }
            let journal = try Auth33Journal.read(base.parent)
            XCTAssertTrue(journal.phase == .forward && journal.target?.generation == request.generation + 1)
            let root = base.parent.appendingPathComponent(request.target.uuidString)
            let after = try Auth33Database.inspect(root, principal: request.principal, profile: request.profile)
            try Auth33Database.compare(before, after)
            XCTAssertTrue(try base.observe(.beta) == sibling)
            let lease = try coordinator.activate(base.grant(.alpha))
            XCTAssertTrue(try coordinator.marker(lease: lease) == Auth3Owner.alpha.marker)
            _ = try coordinator.perform(.edit(fixture.checkIn, "changed"), lease: lease)
            let other = try coordinator.activate(base.grant(.beta))
            XCTAssertTrue(try coordinator.marker(lease: other) == Auth3Owner.beta.marker)
            let fresh = try coordinator.activate(base.grant(.alpha))
            XCTAssertThrowsError(try coordinator.perform(.inspect, lease: lease))
            XCTAssertTrue(try coordinator.perform(.read(fixture.checkIn), lease: fresh) == "changed")
            try coordinator.close()
            let next = try Auth32LeaseCoordinator(parent: base.parent)
            try Auth33Migration.run(request, on: next, grant: base.grant(.alpha))
            let renewed = try next.activate(base.grant(.alpha))
            XCTAssertThrowsError(try next.perform(.inspect, lease: fresh))
            XCTAssertTrue(try next.perform(.read(fixture.checkIn), lease: renewed) == "changed")
            try next.close()
        }
    }
}

extension Auth33MigrationTests {
    private enum Stop: Error { case interrupted }

    func testRestartMatrix() async throws {
        for point in Auth33Point.allCases {
            do {
                try await restart(point, history: .schedules)
            } catch {
                XCTFail("Restart failed at \(point) with \(type(of: error))")
                throw error
            }
        }
    }

    func testVersionSpecificRestarts() async throws {
        try await restart(.twelve, history: .reminders(false))
        try await restart(.beforeTwelve, history: .reminders(true))
        try await restart(.beforeThirteen, history: .replay)
        try await restart(.thirteen, history: .replay)
        try await restart(.fenced, history: .replay)
        try await restart(.published, history: nil)
    }

    private func restart(_ point: Auth33Point, history: Auth3HistoryFixture?) async throws {
        let fixture = try await Auth33Fixture(self, history: history)
        let base = fixture.base
        let request = try fixture.request()
        let original = try base.observe(.alpha)
        let sibling = try base.observe(.beta)
        let siblingFiles = try Auth33Files.originals(base.site(.beta).root, required: true)
        let first = try Auth32LeaseCoordinator(parent: base.parent)
        do {
            try Auth33Migration.run(request, on: first, grant: base.grant(.alpha)) { current in
                if current == point {
                    throw Stop.interrupted
                }
            }
            XCTFail("Unreached interruption")
        } catch Stop.interrupted {}
        try first.close()
        let reopened = try Auth32LeaseCoordinator(parent: base.parent)
        if ![.beforeFreeze, .frozen, .discovered, .boundary].contains(point) {
            XCTAssertThrowsError(try reopened.activate(base.grant(.alpha)))
            XCTAssertThrowsError(try reopened.activate(base.grant(.beta)))
        }
        try Auth33Migration.run(request, on: reopened, grant: base.grant(.alpha))
        let result = try Auth33Journal.read(base.parent)
        XCTAssertTrue(result.request == request && result.phase == .forward)
        let recovery = base.parent.appendingPathComponent("migration")
            .appendingPathComponent(result.attempt.uuidString).appendingPathComponent("recovery")
        XCTAssertTrue(try Auth33Database.inspect(
            recovery,
            principal: request.principal,
            profile: request.profile
        ) == original)
        XCTAssertTrue(try Auth33Files.originals(recovery, required: true) == request.originals)
        XCTAssertTrue(try base.observe(.beta) == sibling)
        XCTAssertTrue(try Auth33Files.originals(base.site(.beta).root, required: true) == siblingFiles)
        let lease = try reopened.activate(base.grant(.alpha))
        _ = try reopened.perform(.inspect, lease: lease)
        try reopened.close()
    }
}

extension Auth33MigrationTests {
    func testForwardOnlyAfterEditAndRetirement() async throws {
        for stop in Auth33Migration.RetirementPoint.allCases {
            let fixture = try await Auth33Fixture(self, history: .schedules)
            let base = fixture.base
            let request = try fixture.request()
            let sibling = try base.observe(.beta)
            let coordinator = try Auth32LeaseCoordinator(parent: base.parent)
            try Auth33Migration.run(request, on: coordinator, grant: base.grant(.alpha))
            let lease = try coordinator.activate(base.grant(.alpha))
            _ = try coordinator.perform(.edit(fixture.checkIn, "retained"), lease: lease)
            try coordinator.close()
            let second = try Auth32LeaseCoordinator(parent: base.parent)
            XCTAssertThrowsError(try Auth33Migration.retire(
                request,
                on: second,
                grant: base.grant(.alpha),
                authorization: UUID()
            ))
            do {
                try Auth33Migration.retire(
                    request,
                    on: second,
                    grant: base.grant(.alpha),
                    authorization: request.operation
                ) { point in
                    if point == stop {
                        throw Stop.interrupted
                    }
                }
                XCTFail("Retirement probe not reached")
            } catch Stop.interrupted {}
            try second.close()
            let third = try Auth32LeaseCoordinator(parent: base.parent)
            try Auth33Migration.retire(request, on: third, grant: base.grant(.alpha), authorization: request.operation)
            // No migration call on this launch. Ordinary access must use the new store.
            let fresh = try third.activate(base.grant(.alpha))
            XCTAssertTrue(try third.perform(.read(fixture.checkIn), lease: fresh) == "retained")
            XCTAssertTrue(try base.observe(.beta) == sibling)
            XCTAssertTrue(try Auth33Journal.read(base.parent).retirement == .complete)
            try third.close()
        }
    }

    func testCommittedWALSurvivesMigration() async throws {
        let fixture = try await Auth33Fixture(self, history: .schedules)
        let base = fixture.base
        let writer = try fixture.commitInWAL()
        let expected = try base.observe(.alpha)
        let request = try fixture.request()
        let coordinator = try Auth32LeaseCoordinator(parent: base.parent)
        var closed = false
        defer {
            if !closed {
                try? writer.close()
            }
        }
        try Auth33Migration.run(request, on: coordinator, grant: base.grant(.alpha)) { point in
            if point == .beforeFence {
                try writer.close()
                closed = true
            }
        }
        let root = base.parent.appendingPathComponent(request.target.uuidString)
        try Auth33Database.compare(expected, Auth33Database.inspect(
            root,
            principal: request.principal,
            profile: request.profile
        ))
        try coordinator.close()
    }
}

extension Auth33MigrationTests {
    private func relocate(_ path: URL, to destination: URL, copy: Bool = false, under parent: URL) throws {
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        guard parent.deletingLastPathComponent().path == temporary.path,
              UUID(uuidString: parent.lastPathComponent)?.uuidString == parent.lastPathComponent,
              [path, destination].allSatisfy({
                  $0.standardizedFileURL.path.hasPrefix(parent.path + "/") &&
                      $0.resolvingSymlinksInPath().path == $0.path
              }) else { throw Auth3Failure.location }
        if copy {
            try FileManager.default.copyItem(at: path, to: destination)
        } else {
            try FileManager.default.moveItem(at: path, to: destination)
        }
    }

    func testRestartRejectsSubstitutedSourceDirectoryAndResumes() async throws {
        for substitute in [false, true] {
            let fixture = try await Auth33Fixture(self, history: .schedules)
            let base = fixture.base
            let request = try fixture.request()
            let original = try base.observe(.alpha)
            let sibling = try base.observe(.beta)
            let first = try Auth32LeaseCoordinator(parent: base.parent)
            do {
                try Auth33Migration.run(request, on: first, grant: base.grant(.alpha)) { point in
                    if point == .fenced {
                        throw Stop.interrupted
                    }
                }
                XCTFail("Expected interruption")
            } catch Stop.interrupted {}
            try first.close()
            let journal = try Auth33Journal.read(base.parent)
            let attempt = base.parent.appendingPathComponent("migration")
                .appendingPathComponent(journal.attempt.uuidString)
            let source = base.site(.alpha).root
            let saved = attempt.appendingPathComponent("saved-source")
            let replacement = attempt.appendingPathComponent("replacement-source")
            let registry = base.parent.appendingPathComponent("registry")
            let registryBytes = try Auth32Files.contents(registry)
            if substitute {
                try relocate(source, to: saved, under: base.parent)
                try Auth33Files.create(source)
                for name in try FileManager.default.contentsOfDirectory(atPath: saved.path) {
                    try relocate(
                        saved.appendingPathComponent(name),
                        to: source.appendingPathComponent(name),
                        under: base.parent
                    )
                }
                XCTAssertTrue(try Auth32Identity(source, directory: true) != request.directory)
                let lock = source.appendingPathComponent("store.settings-worker.lock")
                XCTAssertTrue(try Auth32Identity(lock) == request.lock)
            }
            let second = try Auth32LeaseCoordinator(parent: base.parent)
            if substitute {
                XCTAssertThrowsError(try Auth33Migration.run(request, on: second, grant: base.grant(.alpha))) {
                    XCTAssertTrue($0 as? Auth32Error == .stale)
                }
                XCTAssertTrue(try Auth32Files.contents(registry) == registryBytes)
                XCTAssertTrue(try Auth33Journal.read(base.parent) == journal)
                XCTAssertThrowsError(try second.activate(base.grant(.alpha)))
                XCTAssertThrowsError(try second.activate(base.grant(.beta)))
            } else {
                try Auth33Migration.run(request, on: second, grant: base.grant(.alpha))
            }
            try second.close()
            if substitute {
                for name in try FileManager.default.contentsOfDirectory(atPath: source.path) {
                    try relocate(
                        source.appendingPathComponent(name),
                        to: saved.appendingPathComponent(name),
                        under: base.parent
                    )
                }
                try relocate(source, to: replacement, under: base.parent)
                try relocate(saved, to: source, under: base.parent)
                XCTAssertEqual(try Auth32Identity(source, directory: true), request.directory)
                let third = try Auth32LeaseCoordinator(parent: base.parent)
                try Auth33Migration.run(request, on: third, grant: base.grant(.alpha))
                try third.close()
            }
            let result = try Auth33Journal.read(base.parent)
            XCTAssertEqual(result.phase, .forward)
            let recovery = attempt.appendingPathComponent("recovery")
            XCTAssertTrue(try Auth33Database
                .inspect(recovery, principal: request.principal, profile: request.profile) == original)
            XCTAssertTrue(try base.observe(.beta) == sibling)
            XCTAssertTrue(result.request == request && result.attempt == journal.attempt)
            XCTAssertEqual(result.entries.filter { $0.principal == request.principal }.count, 1)
        }
    }

    func testRestartRejectsSubstitutedSiblingBeforeAndAfterPublication() async throws {
        for point in [Auth33Point.beforePublish, .published, .sealed] {
            let fixture = try await Auth33Fixture(self, history: .schedules)
            let base = fixture.base
            let request = try fixture.request()
            let original = try base.observe(.alpha)
            let sibling = try base.observe(.beta)
            let first = try Auth32LeaseCoordinator(parent: base.parent)
            do {
                try Auth33Migration.run(request, on: first, grant: base.grant(.alpha)) { current in
                    if current == point {
                        throw Stop.interrupted
                    }
                }
                XCTFail("Expected interruption")
            } catch Stop.interrupted {}
            try first.close()
            let journal = try Auth33Journal.read(base.parent)
            let attempt = base.parent.appendingPathComponent("migration")
                .appendingPathComponent(journal.attempt.uuidString)
            let siblingMain = base.site(.beta).url
            let saved = attempt.appendingPathComponent("saved-sibling")
            let replacement = attempt.appendingPathComponent("replacement-sibling")

            let oldIdentity = try Auth32Identity(siblingMain)
            let registry = base.parent.appendingPathComponent("registry")
            let registryBytes = try Auth32Files.contents(registry)
            try relocate(siblingMain, to: saved, under: base.parent)
            try relocate(saved, to: siblingMain, copy: true, under: base.parent)
            try Auth32Files.protect(siblingMain, as: Auth32Files.owner)
            XCTAssertNotEqual(try Auth32Identity(siblingMain), oldIdentity)
            XCTAssertTrue(try Auth32Files.contents(siblingMain) == Auth32Files.contents(saved))
            let second = try Auth32LeaseCoordinator(parent: base.parent)
            XCTAssertThrowsError(try Auth33Migration.run(request, on: second, grant: base.grant(.alpha))) {
                XCTAssertTrue($0 as? Auth32Error == .stale)
            }
            XCTAssertTrue(try Auth32Files.contents(registry) == registryBytes)
            XCTAssertTrue(try Auth33Journal.read(base.parent) == journal)
            XCTAssertThrowsError(try second.activate(base.grant(.alpha)))
            XCTAssertThrowsError(try second.activate(base.grant(.beta)))
            try second.close()
            try relocate(siblingMain, to: replacement, under: base.parent)
            try relocate(saved, to: siblingMain, under: base.parent)
            XCTAssertEqual(try Auth32Identity(siblingMain), oldIdentity)
            let third = try Auth32LeaseCoordinator(parent: base.parent)
            try Auth33Migration.run(request, on: third, grant: base.grant(.alpha))
            let result = try Auth33Journal.read(base.parent)
            XCTAssertEqual(result.phase, .forward)
            XCTAssertTrue(result.request == request && result.attempt == journal.attempt)
            XCTAssertEqual(result.entries.filter { $0.principal == request.principal }.count, 1)
            XCTAssertTrue(try Auth33Database.inspect(
                attempt.appendingPathComponent("recovery"),
                principal: request.principal,
                profile: request.profile
            ) == original)
            XCTAssertTrue(try base.observe(.beta) == sibling)
            let lease = try third.activate(base.grant(.alpha))
            _ = try third.perform(.edit(fixture.checkIn, "after forward"), lease: lease)
            try third.close()
            let lateReplacement = attempt.appendingPathComponent("late-replacement-sibling")
            try relocate(siblingMain, to: saved, under: base.parent)
            try relocate(saved, to: siblingMain, copy: true, under: base.parent)
            try Auth32Files.protect(siblingMain, as: Auth32Files.owner)
            let fourth = try Auth32LeaseCoordinator(parent: base.parent)
            XCTAssertThrowsError(try fourth.activate(base.grant(.alpha)))
            XCTAssertThrowsError(try fourth.activate(base.grant(.beta)))
            XCTAssertThrowsError(try Auth33Migration.run(request, on: fourth, grant: base.grant(.alpha)))
            try fourth.close()
            try relocate(siblingMain, to: lateReplacement, under: base.parent)
            try relocate(saved, to: siblingMain, under: base.parent)
            let fifth = try Auth32LeaseCoordinator(parent: base.parent)
            let fresh = try fifth.activate(base.grant(.alpha))
            XCTAssertEqual(try fifth.perform(.read(fixture.checkIn), lease: fresh), "after forward")
            XCTAssertTrue(try base.observe(.beta) == sibling)
            try fifth.close()
        }
    }
}
