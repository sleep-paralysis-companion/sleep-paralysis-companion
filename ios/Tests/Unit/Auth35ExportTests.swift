import Foundation
@testable import SleepParalysisCompanion
import XCTest

@MainActor
final class Auth35ExportTests: XCTestCase {
    private func parent() throws -> URL {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try Auth33Files.create(root, policy: .complete)
        let expected = try Auth32Identity(root, directory: true)
        addTeardownBlock {
            guard try Auth32Identity(root, directory: true) == expected else { throw Auth32Error.stale }
            try FileManager.default.removeItem(at: root)
        }
        return root
    }

    private func register(_ rig: Auth34Rig, exports: Auth35Exports, second: Bool = false) throws -> Auth34Ticket {
        try rig.reach(.published, owner: second ? rig.second : rig.first)
        let ticket = try XCTUnwrap(rig.flow.worker)
        rig.journal.exportDrain = exports
        try exports.register(ticket: ticket, binding: XCTUnwrap(rig.flow.visible?.binding), flow: rig.flow)
        return ticket
    }

    private func create(_ rig: Auth34Rig, ticket: Auth34Ticket, exports: Auth35Exports) throws -> ExportArtifact {
        let request = try exports.start(ticket: ticket, flow: rig.flow)
        let artifact = try exports.write(request, ticket: ticket, flow: rig.flow)
        XCTAssertThrowsError(try exports.write(request, ticket: ticket, flow: rig.flow))
        let url = try exports.finish(request, ticket: ticket, flow: rig.flow, artifact: artifact)
        XCTAssertTrue(url == artifact.archiveURL)
        try Auth32Files.check(artifact.archiveURL, as: .complete)
        return artifact
    }

    func testProjectionAndSiblingPreservationInBothDirections() async throws {
        for reverse in [false, true] {
            let root = try parent()
            let sentinel = root.appendingPathComponent(UUID().uuidString)
            try Auth33Files.put(sentinel, bytes: Data([8]))
            let files = Auth35ExportFixture()
            let exports = try Auth35Exports(parent: root, files: files)
            let rig = try await Auth34Rig(self, forward: reverse)
            defer { try? rig.flow.shutdown() }
            let ticket = try register(rig, exports: exports, second: reverse)
            let first = reverse ? "fixtureBravo" : "fixtureAlpha"
            let other = reverse ? "fixtureAlpha" : "fixtureBravo"
            _ = try ticket.coordinator.perform(.edit(rig.fixture.checkIn, first), lease: ticket.lease)
            let archive = try create(rig, ticket: ticket, exports: exports)
            let text = try searchable(Data(contentsOf: archive.archiveURL))
            XCTAssertTrue(text.contains(first) && !text.contains(other))
            for forbidden in [
                "synthetic-access",
                "synthetic-refresh",
                "tombstone",
                "sync_operations",
                "personalClipID",
                "personal_audio",
                "draft",
                "retryToken",
                "diagnostic_events",
            ] {
                XCTAssertFalse(text.contains(forbidden))
            }
            XCTAssertTrue(archive.metadata.expiresAt.timeIntervalSince(archive.metadata.generatedAt) == 86400)
            files.now = archive.metadata.expiresAt
            XCTAssertThrowsError(try exports.share(
                archive.metadata.id,
                ticket: ticket,
                flow: rig.flow,
                artifact: archive
            ))
            files.now = Phase1BFixture.now
            // A second installation seeds a real sibling artifact without bypassing
            // the single-presentation invariant of either installation.
            let sibling = try await Auth34Rig(self)
            defer { try? sibling.flow.shutdown() }
            let peer = try register(sibling, exports: exports, second: !reverse)
            _ = try peer.coordinator.perform(.edit(sibling.fixture.checkIn, other), lease: peer.lease)
            let retained = try create(sibling, ticket: peer, exports: exports)
            let bytes = try Data(contentsOf: retained.archiveURL)
            let peerText = try searchable(bytes)
            XCTAssertTrue(peerText.contains(other) && !peerText.contains(first))
            XCTAssertThrowsError(try exports.share(
                archive.metadata.id,
                ticket: peer,
                flow: sibling.flow,
                artifact: archive
            ))
            try rig.flow.close()
            XCTAssertFalse(FileManager.default.fileExists(atPath: archive.archiveURL.path))
            XCTAssertTrue(try Data(contentsOf: retained.archiveURL) == bytes)
            XCTAssertTrue(try Data(contentsOf: sentinel) == Data([8]))
            try sibling.flow.close()
            XCTAssertTrue(files.removals == 2)
        }
    }

    func testWriterDrainBeforeCreationCompletionAndShare() async throws {
        for stop in 0 ..< 3 {
            let rig = try await Auth34Rig(self)
            defer { try? rig.flow.shutdown() }
            let files = Auth35ExportFixture()
            let exports = try Auth35Exports(parent: parent(), files: files)
            let ticket = try register(rig, exports: exports)
            let request = try exports.start(ticket: ticket, flow: rig.flow)
            let artifact = try stop == 0 ? nil : exports.write(request, ticket: ticket, flow: rig.flow)
            if stop == 2 {
                _ = try exports.finish(request, ticket: ticket, flow: rig.flow, artifact: artifact)
            }
            try rig.flow.startClosing()
            XCTAssertThrowsError(try exports.start(ticket: ticket, flow: rig.flow))
            for effect in Auth34Effect.allCases.prefix(while: { $0 != .exports }) {
                try rig.flow.closeStep()
                XCTAssertTrue(rig.journal.completed.values.first?.contains(effect) == true)
            }
            if stop != 2 {
                XCTAssertThrowsError(try rig.flow.closeStep())
                XCTAssertThrowsError(try exports.write(request, ticket: ticket, flow: rig.flow))
                XCTAssertNil(try exports.finish(request, ticket: ticket, flow: rig.flow, artifact: artifact))
            }
            if let artifact {
                XCTAssertThrowsError(try exports.share(request, ticket: ticket, flow: rig.flow, artifact: artifact))
            }
            try rig.restart()
            try rig.flow.resumeClosing()
            while rig.flow.phase == .closing {
                try rig.flow.closeStep()
            }
            XCTAssertTrue(files.removals == (stop == 0 ? 0 : 1))
            XCTAssertThrowsError(try exports.finish(request, ticket: ticket, flow: rig.flow, artifact: artifact))
        }
    }

    func testRefusedRetainedPartialAndLostRemovalReconcile() async throws {
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        let files = Auth35ExportFixture()
        let exports = try Auth35Exports(parent: parent(), files: files)
        let ticket = try register(rig, exports: exports)
        let first = try create(rig, ticket: ticket, exports: exports)
        let second = try create(rig, ticket: ticket, exports: exports)
        try rig.flow.startClosing()
        for _ in Auth34Effect.allCases.prefix(while: { $0 != .exports }) {
            try rig.flow.closeStep()
        }
        for fault in [Auth35ExportFixture.Fault.refused, .retained, .lostReply] {
            files.fault = fault
            XCTAssertThrowsError(try rig.flow.closeStep())
            XCTAssertTrue(rig.journal.completed.values.first?.contains(.exports) == false)
            XCTAssertThrowsError(try rig.flow.begin(.apple))
        }
        XCTAssertTrue(files.removals == 1)
        files.fault = nil
        try rig.restart()
        try rig.flow.resumeClosing()
        while rig.flow.phase == .closing {
            try rig.flow.closeStep()
        }
        XCTAssertTrue(files.removals == 2)
        for item in [first, second] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: item.archiveURL.path))
        }
    }
}

extension Auth35ExportTests {
    func testDirectoryReplacementLinksProtectionAndUnknownFilesBlockRemoval() async throws {
        for defect in 0 ..< 6 {
            let rig = try await Auth34Rig(self)
            defer { try? rig.flow.shutdown() }
            let root = try parent()
            let files = Auth35ExportFixture()
            let exports = try Auth35Exports(parent: root, files: files)
            let ticket = try register(rig, exports: exports)
            let item = try create(rig, ticket: ticket, exports: exports)
            let file = item.archiveURL
            let directory = file.deletingLastPathComponent()
            let extra = directory.appendingPathComponent(UUID().uuidString)
            let moved = root.appendingPathComponent(UUID().uuidString)
            let manager = FileManager.default
            switch defect {
            case 0: try manager.linkItem(at: file, to: moved)
            case 1: try Auth33Files.put(extra)
            case 2: try Auth32Files.protect(file, as: Auth32Files.owner)
            case 3:
                try manager.moveItem(at: directory, to: moved)
                try Auth33Files.create(directory, policy: .complete)
            case 4:
                try manager.moveItem(at: file, to: moved)
                try manager.createSymbolicLink(at: file, withDestinationURL: moved)
            default:
                try manager.moveItem(at: file, to: moved)
                try manager.copyItem(at: moved, to: file)
            }
            XCTAssertThrowsError(try exports.start(ticket: ticket, flow: rig.flow))
            XCTAssertThrowsError(try rig.flow.close())
            XCTAssertTrue(files.removals == 0 && rig.flow.phase == .closing)
            XCTAssertThrowsError(try rig.flow.begin(.apple))
        }
    }
}

extension Auth35ExportTests {
    private func searchable(_ data: Data) throws -> String {
        try XCTUnwrap(String(bytes: data.map { (32 ... 126).contains($0) ? $0 : 32 }, encoding: .utf8))
    }
}

extension Auth35ExportTests {
    func testRemovalWaitsForExportThenSurvivorCanEditAndExport() async throws {
        for reverse in [false, true] {
            let rig = try await Auth34Rig(self)
            defer { try? rig.flow.shutdown() }
            let exports = try Auth35Exports(parent: parent(), files: Auth35ExportFixture())
            let survivor = reverse ? rig.first : rig.second
            let survivorOwner: Auth3Owner = reverse ? .alpha : .beta
            let before = try rig.fixture.base.observe(survivorOwner)
            let ticket = try register(rig, exports: exports, second: reverse)
            let request = try exports.start(ticket: ticket, flow: rig.flow)
            let artifact = try exports.write(request, ticket: ticket, flow: rig.flow)
            let adapter = try Auth35LocalRemoval(parent: rig.fixture.base.parent, journalDirectory: parent())
            rig.journal.removal = adapter
            let removalID = UUID()
            try rig.flow.startRemoval(ticket, request: removalID, remote: false)
            XCTAssertThrowsError(try rig.flow.startRemoval(ticket, request: removalID, remote: false))
            for _ in Auth34Effect.allCases.prefix(while: { $0 != .exports }) {
                try rig.flow.closeStep()
            }
            XCTAssertThrowsError(try rig.flow.closeStep())
            XCTAssertNil(try exports.finish(request, ticket: ticket, flow: rig.flow, artifact: artifact))
            try rig.flow.closeStep()
            XCTAssertFalse(FileManager.default.fileExists(atPath: artifact.archiveURL.path))
            rig.journal.removal = nil
            XCTAssertThrowsError(try rig.flow.closeStep())
            rig.journal.removal = adapter
            for _ in 0 ..< 40 where rig.flow.phase == .closing {
                do {
                    try rig.flow.closeStep()
                } catch Auth34Failure.interrupted {
                    try rig.restart()
                    try rig.flow.resumeClosing()
                }
            }
            XCTAssertTrue(rig.flow.phase == .signedOut)
            try rig.restart()
            XCTAssertTrue(try rig.fixture.base.observe(survivorOwner) == before)
            let fresh = try register(rig, exports: exports, second: !reverse)
            XCTAssertTrue(fresh.principal == survivor)
            XCTAssertThrowsError(try rig.flow.startRemoval(ticket, request: UUID(), remote: false))
            _ = try fresh.coordinator.perform(.edit(rig.fixture.checkIn, "retainedEdit"), lease: fresh.lease)
            let next = try create(rig, ticket: fresh, exports: exports)
            XCTAssertTrue(try searchable(Data(contentsOf: next.archiveURL)).contains("retainedEdit"))
            try rig.flow.close()
        }
    }
}
