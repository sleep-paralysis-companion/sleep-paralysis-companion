import Foundation
import XCTest

final class Auth35LocalRemovalTests: XCTestCase {
    @MainActor
    private func journalDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try Auth32Files.protect(directory, as: .complete)
        let identity = try Auth32Identity(directory, directory: true)
        addTeardownBlock {
            guard try Auth32Identity(directory, directory: true) == identity else { throw Auth32Error.unsafe }
            try FileManager.default.removeItem(at: directory)
        }
        return directory
    }

    @MainActor
    private func finishRemoval(_ rig: Auth34Rig) throws {
        for _ in 0 ..< 40 where rig.flow.phase != .signedOut {
            do {
                try rig.flow.closeStep()
            } catch Auth34Failure.interrupted {
                try rig.restart()
                try rig.flow.resumeClosing()
            }
        }
        XCTAssertEqual(rig.flow.phase, .signedOut)
    }

    @MainActor
    func testEachOwnerCanBeRetiredWithoutTouchingTheSurvivor() async throws {
        for owner in [Auth3Owner.alpha, .beta] {
            let rig = try await Auth34Rig(self)
            defer { try? rig.flow.shutdown() }
            let sibling: Auth3Owner = owner == .alpha ? .beta : .alpha
            let principal = rig.fixture.base.principal(owner)
            let survivor = rig.fixture.base.principal(sibling)
            let retained = try rig.fixture.base.observe(sibling)
            let survivorClip = rig.fixture.base.site(sibling).root.appendingPathComponent(Auth3Owner.clipID.uuidString)
            let retainedClip = try Data(contentsOf: survivorClip)
            let target = rig.fixture.base.site(owner).root
            let journal = try journalDirectory()
            rig.journal.removal = try Auth35LocalRemoval(parent: rig.fixture.base.parent, journalDirectory: journal)
            try rig.reach(.published, owner: principal)
            let ticket = try XCTUnwrap(rig.flow.worker)
            try rig.flow.startRemoval(ticket, request: UUID(), remote: false)
            try finishRemoval(rig)
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
            XCTAssertTrue(try rig.fixture.base.observe(sibling) == retained)
            XCTAssertTrue(try Data(contentsOf: survivorClip) == retainedClip)
            XCTAssertThrowsError(try ticket.coordinator.perform(.inspect, lease: ticket.lease))
            try rig.restart()
            try rig.reach(.published, owner: survivor)
            XCTAssertTrue(try rig.fixture.base.observe(sibling) == retained)
            let current = try XCTUnwrap(rig.flow.worker)
            _ = try current.coordinator.perform(.edit(rig.fixture.checkIn, "survivor edit"), lease: current.lease)
            XCTAssertTrue(try rig.fixture.base.observe(sibling) != retained)
        }
    }

    @MainActor
    func testMigratedRegistryCannotBeRemovedWithoutRetirementProof() async throws {
        for remote in [false, true] {
            let rig = try await Auth34Rig(self, forward: true)
            defer { try? rig.flow.shutdown() }
            let parent = rig.fixture.base.parent
            let journal = try journalDirectory()
            rig.journal.removal = try Auth35LocalRemoval(parent: parent, journalDirectory: journal)
            try rig.reach(.published, owner: remote ? rig.second : rig.first)
            let ticket = try XCTUnwrap(rig.flow.worker)
            let record = try rig.journal.read()
            guard case let .presented(intent) = record else { return XCTFail("Missing presentation") }
            let request = UUID()
            if remote {
                rig.journal.remoteReceipt = Auth35Receipt(request: request, intent: intent)
            }
            let before = try fileBytes(parent)
            XCTAssertThrowsError(try rig.flow.startRemoval(ticket, request: request, remote: remote)) {
                XCTAssertEqual($0 as? Auth32Error, .migration)
            }
            XCTAssertTrue(try fileBytes(parent) == before)
            XCTAssertTrue(try fileBytes(journal).isEmpty)
            XCTAssertTrue(rig.journal.plan == nil && rig.journal.calls.isEmpty && rig.journal.completions.isEmpty)
            XCTAssertTrue(try rig.journal.read() == record)
            XCTAssertTrue(rig.flow.phase == .published && rig.flow.isCurrent(ticket))
            guard rig.flow.phase == .published else { continue }
            _ = try rig.flow.exportSnapshot(ticket)
            try rig.flow.close()
            XCTAssertEqual(rig.flow.phase, .signedOut)
            try rig.restart()
            try rig.reach(.published, owner: ticket.principal)
        }
    }

    private func fileBytes(_ directory: URL) throws -> [URL: Data] {
        var result = [URL: Data]()
        for child in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            switch try child.resourceValues(forKeys: [.fileResourceTypeKey]).fileResourceType {
            case .directory:
                try result.merge(fileBytes(child)) { first, _ in first }
            case .regular:
                result[child] = try Data(contentsOf: child)
            default:
                throw Auth32Error.unsafe
            }
        }
        return result
    }

    @MainActor
    func testFinalOwnerLeavesAnExplicitNonresolvableInstallation() async throws {
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        rig.journal.removal = try Auth35LocalRemoval(
            parent: rig.fixture.base.parent,
            journalDirectory: journalDirectory()
        )
        try rig.reach(.published, owner: rig.first)
        try rig.flow.startRemoval(XCTUnwrap(rig.flow.worker), request: UUID(), remote: false)
        try finishRemoval(rig)
        rig.journal.removal = try Auth35LocalRemoval(
            parent: rig.fixture.base.parent,
            journalDirectory: journalDirectory()
        )
        try rig.reach(.published, owner: rig.second)
        try rig.flow.startRemoval(XCTUnwrap(rig.flow.worker), request: UUID(), remote: false)
        try finishRemoval(rig)
        let root = rig.fixture.base.site(.beta).root
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        XCTAssertTrue(FileManager.default
            .fileExists(atPath: rig.fixture.base.parent.appendingPathComponent("registry").path))
        try rig.restart()
        let (attempt, _) = try rig.flow.review(rig.second)
        XCTAssertThrowsError(try rig.flow.inspect(attempt, evidence: .existing(rig.second)))
        rig.flow.assertSealed()
    }
}
