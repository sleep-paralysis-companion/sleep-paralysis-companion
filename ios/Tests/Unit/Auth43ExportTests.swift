import Foundation
@testable import SleepParalysisCompanion
import XCTest

@MainActor
final class Auth43ExportTests: XCTestCase {
    private func searchable(_ bytes: Data) throws -> String {
        try XCTUnwrap(String(bytes: bytes.map { (32 ... 126).contains($0) ? $0 : 32 }, encoding: .utf8))
    }

    private func parent() throws -> URL {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try Auth33Files.create(root, policy: .complete)
        let identity = try Auth32Identity(root, directory: true)
        addTeardownBlock {
            guard try Auth32Identity(root, directory: true) == identity else { throw Auth32Error.stale }
            try FileManager.default.removeItem(at: root)
        }
        return root
    }

    func testExactIntentAndSealedWriterCannotDeliver() async throws {
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        let exports = try Auth43Exports(parent: parent(), files: Auth35ExportFixture())
        rig.journal.exportDrain = exports
        try rig.reach(.published, owner: rig.first)
        let ticket = try XCTUnwrap(rig.flow.worker)
        let intent = try XCTUnwrap(rig.flow.presentedIntent)
        let altered = Auth34Intent(
            operation: UUID(),
            attempt: intent.attempt,
            stamp: intent.stamp,
            mapping: intent.mapping,
            priorClosure: intent.priorClosure
        )
        XCTAssertThrowsError(try exports.register(intent: altered, ticket: ticket, flow: rig.flow))
        try exports.register(intent: intent, ticket: ticket, flow: rig.flow)
        try exports.register(intent: intent, ticket: ticket, flow: rig.flow)
        let request = try exports.start(ticket: ticket, flow: rig.flow)
        let artifact = try exports.write(request, ticket: ticket, flow: rig.flow)
        XCTAssertThrowsError(try exports.drain(altered))
        try rig.flow.startClosing()
        XCTAssertThrowsError(try exports.start(ticket: ticket, flow: rig.flow))
        XCTAssertThrowsError(try exports.share(request, ticket: ticket, flow: rig.flow, artifact: artifact))
        XCTAssertThrowsError(try exports.drain(intent))
        XCTAssertNil(try exports.finish(request, ticket: ticket, flow: rig.flow, artifact: artifact))
        try exports.drain(intent)
        XCTAssertFalse(FileManager.default.fileExists(atPath: artifact.archiveURL.path))
    }

    func testOwnerProjectionAndCleanupRemainIsolated() async throws {
        for reverse in [false, true] {
            let files = Auth35ExportFixture()
            let root = try parent()
            let sentinel = root.appendingPathComponent(UUID().uuidString)
            try Auth33Files.put(sentinel, bytes: Data([4, 8]))
            let exports = try Auth43Exports(parent: root, files: files)
            let first = try await Auth34Rig(self)
            let second = try await Auth34Rig(self)
            defer { try? first.flow.shutdown(); try? second.flow.shutdown() }
            try first.reach(.published, owner: reverse ? first.second : first.first)
            try second.reach(.published, owner: reverse ? second.first : second.second)
            let outgoing = try XCTUnwrap(first.flow.worker)
            let incoming = try XCTUnwrap(second.flow.worker)
            try exports.register(intent: XCTUnwrap(first.flow.presentedIntent), ticket: outgoing, flow: first.flow)
            try exports.register(intent: XCTUnwrap(second.flow.presentedIntent), ticket: incoming, flow: second.flow)
            _ = try outgoing.coordinator.perform(.edit(first.fixture.checkIn, "alphaOnly"), lease: outgoing.lease)
            _ = try incoming.coordinator.perform(.edit(second.fixture.checkIn, "bravoOnly"), lease: incoming.lease)
            let ar = try exports.start(ticket: outgoing, flow: first.flow)
            let br = try exports.start(ticket: incoming, flow: second.flow)
            let aa = try exports.write(ar, ticket: outgoing, flow: first.flow)
            let ba = try exports.write(br, ticket: incoming, flow: second.flow)
            XCTAssertTrue(try exports.finish(ar, ticket: outgoing, flow: first.flow, artifact: aa) == aa.archiveURL)
            XCTAssertTrue(try exports.finish(br, ticket: incoming, flow: second.flow, artifact: ba) == ba.archiveURL)
            let aText = try searchable(Data(contentsOf: aa.archiveURL))
            let bBytes = try Data(contentsOf: ba.archiveURL)
            let bText = try searchable(bBytes)
            XCTAssertTrue(aText.contains("alphaOnly") && !aText.contains("bravoOnly"))
            XCTAssertTrue(bText.contains("bravoOnly") && !bText.contains("alphaOnly"))
            for forbidden in [
                "synthetic-access",
                "synthetic-refresh",
                "personal_audio",
                "personalClipID",
                "tombstone",
                "sync_operations",
                "draft",
                "diagnostic_events",
            ] {
                XCTAssertFalse(aText.contains(forbidden) || bText.contains(forbidden))
            }
            XCTAssertThrowsError(try exports.share(ar, ticket: incoming, flow: second.flow, artifact: aa))
            try exports.remove(ar, ticket: outgoing, flow: first.flow, artifact: aa)
            XCTAssertFalse(FileManager.default.fileExists(atPath: aa.archiveURL.path))
            XCTAssertTrue(try Data(contentsOf: ba.archiveURL) == bBytes)
            XCTAssertTrue(try Data(contentsOf: sentinel) == Data([4, 8]))
        }
    }

    func testForgedExpiryAndRemovalReconciliation() async throws {
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        let files = Auth35ExportFixture()
        let exports = try Auth43Exports(parent: parent(), files: files)
        rig.journal.exportDrain = exports
        try rig.reach(.published, owner: rig.first)
        let ticket = try XCTUnwrap(rig.flow.worker)
        let intent = try XCTUnwrap(rig.flow.presentedIntent)
        try exports.register(intent: intent, ticket: ticket, flow: rig.flow)
        let request = try exports.start(ticket: ticket, flow: rig.flow)
        let artifact = try exports.write(request, ticket: ticket, flow: rig.flow)
        _ = try exports.finish(request, ticket: ticket, flow: rig.flow, artifact: artifact)
        let original = artifact.metadata
        let forged = ExportArtifact(
            archiveURL: artifact.archiveURL,
            metadata: ExportMetadata(
                id: original.id,
                profileID: original.profileID,
                generatedAt: original.generatedAt,
                expiresAt: original.expiresAt.addingTimeInterval(100),
                scope: original.scope,
                manifestVersion: original.manifestVersion
            ),
            includedFileNames: artifact.includedFileNames
        )
        XCTAssertThrowsError(try exports.share(request, ticket: ticket, flow: rig.flow, artifact: forged))
        for fault in [Auth35ExportFixture.Fault.refused, .retained, .lostReply] {
            files.fault = fault
            XCTAssertThrowsError(try exports.remove(request, ticket: ticket, flow: rig.flow, artifact: artifact))
        }
        XCTAssertEqual(exports.unlinkAttempts, 3)
        XCTAssertEqual(exports.unlinkCompletions, 0)
        try rig.flow.startClosing()
        try rig.restart()
        files.fault = nil
        try exports.drain(intent)
        XCTAssertEqual(exports.unlinkAttempts, 3)
        XCTAssertEqual(exports.unlinkCompletions, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: artifact.archiveURL.path))
    }

    func testUnexpectedAbsenceAndReusedDestinationAreRefused() async throws {
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        let exports = try Auth43Exports(parent: parent(), files: Auth35ExportFixture())
        try rig.reach(.published, owner: rig.first)
        let ticket = try XCTUnwrap(rig.flow.worker)
        let intent = try XCTUnwrap(rig.flow.presentedIntent)
        try exports.register(intent: intent, ticket: ticket, flow: rig.flow)
        let request = try exports.start(ticket: ticket, flow: rig.flow)
        let artifact = try exports.write(request, ticket: ticket, flow: rig.flow)
        XCTAssertThrowsError(try exports.write(request, ticket: ticket, flow: rig.flow))
        _ = try exports.finish(request, ticket: ticket, flow: rig.flow, artifact: artifact)
        try FileManager.default.removeItem(at: artifact.archiveURL)
        XCTAssertThrowsError(try exports.drain(intent))
        XCTAssertEqual(exports.unlinkAttempts, 0)
        XCTAssertEqual(exports.unlinkCompletions, 0)
    }
}
