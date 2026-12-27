import Foundation
@testable import SleepParalysisCompanion
import SwiftUI
import XCTest

@MainActor
final class Auth43ShellTests: XCTestCase {
    private func select(
        _ principal: Auth32Principal, _ source: Auth41Installation, _ shell: InstallationSession
    ) async throws -> AppModel {
        try XCTUnwrap(shell.current).signIn(provider: .google)
        let attempt = try XCTUnwrap(shell.pending)
        try await source.returned(attempt, owner: principal)
        shell.resolve(attempt, accepting: true)
        let model = try XCTUnwrap(shell.current)
        XCTAssertTrue(model.permitsPresentation && model.userID == principal.subject)
        return model
    }

    private func launch(_ source: Auth41Installation) -> InstallationSession {
        let shell = InstallationSession.isolated(authority: source) { makeTestAppModel(isolatedPresentation: true) }
        shell.launch()
        return shell
    }

    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try Auth33Files.create(url, policy: .complete)
        let identity = try Auth32Identity(url, directory: true)
        addTeardownBlock {
            guard try Auth32Identity(url, directory: true) == identity else { throw Auth32Error.stale }
            try FileManager.default.removeItem(at: url)
        }
        return url
    }

    func testRetirementDrainsWritersAndRejectsLateDeliveryInBothDirections() async throws {
        for reverse in [false, true] {
            for admitted in [false, true] {
                let rig = try await Auth34Rig(self)
                defer { try? rig.flow.shutdown() }
                let files = Auth35ExportFixture()
                rig.journal.exportDrain = try Auth43Exports(parent: directory(), files: files)
                let source = Auth41Installation(rig)
                let shell = launch(source)
                let model = try await select(reverse ? rig.second : rig.first, source, shell)
                model.createStructuredExport()
                await model.installationWriter?.value
                let callback = try XCTUnwrap(model.installationShare)
                let url = try XCTUnwrap(callback.deliver())
                XCTAssertNil(model.exportURL)
                try callback.remove()
                XCTAssertTrue(callback.deliver() == nil && !FileManager.default.fileExists(atPath: url.path))
                let gate = Auth34SDKGate()
                defer { gate.release() }
                if admitted {
                    source.afterWrite = gate
                } else {
                    source.afterFinish = gate
                }
                model.createStructuredExport()
                let task = try XCTUnwrap(model.installationWriter)
                try await gate.waitForEntry()
                model.signOut()
                let operation = try XCTUnwrap(shell.closing)
                model.createStructuredExport()
                XCTAssertNil(model.installationWriter)
                shell.resume(operation)
                if admitted {
                    XCTAssertTrue(shell.closing == operation && shell.current == nil)
                    gate.release()
                    await task.value
                    shell.resume(operation)
                }
                source.afterWrite = nil
                source.afterFinish = nil
                let next = try await select(reverse ? rig.first : rig.second, source, shell)
                next.createStructuredExport()
                await next.installationWriter?.value
                let nextShare = try XCTUnwrap(next.installationShare)
                let nextURL = try XCTUnwrap(nextShare.deliver())
                let before = try Data(contentsOf: nextURL)
                gate.release()
                await task.value
                try callback.remove()
                XCTAssertTrue(callback.deliver() == nil && model.installationShare == nil)
                XCTAssertTrue(model.feedbackMessage == nil && next.feedbackMessage == nil)
                XCTAssertTrue(try Data(contentsOf: nextURL) == before)
                files.now = files.now.addingTimeInterval(86400)
                XCTAssertNil(nextShare.deliver())
                next.signOut()
                try shell.resume(XCTUnwrap(shell.closing))
                XCTAssertTrue(shell.closing == nil && !FileManager.default.fileExists(atPath: nextURL.path))
            }
        }
    }

    func testAudioCommandsAndLiveShareWithdrawAcrossSwitchAndReturn() async throws {
        for reverse in [false, true] {
            let rig = try await Auth34Rig(self, forward: reverse)
            defer { try? rig.flow.shutdown() }
            rig.journal.exportDrain = try Auth43Exports(parent: directory(), files: Auth35ExportFixture())
            let source = Auth41Installation(rig)
            let shell = launch(source)
            let first = reverse ? rig.second : rig.first
            let model = try await select(first, source, shell)
            let media = rig.journal.deviceEffects.media
            let owner = try XCTUnwrap(rig.journal.deviceEffects.active)
            let clip = try XCTUnwrap(model.personalClips.first { $0.id == Auth3Owner.clipID })
            model.startRecording()
            XCTAssertFalse(model.isRecording)
            media.permission = true
            for phase in [SwiftUI.ScenePhase.inactive, .background] {
                model.startRecording()
                XCTAssertTrue(model.isRecording)
                model.handleScenePhase(phase)
                XCTAssertFalse(model.isRecording)
                model.startRecording()
                XCTAssertFalse(model.isRecording)
                model.handleScenePhase(.active)
            }
            let picker = try XCTUnwrap(URL(string: "fixture://input"))
            media.imports[picker] = Data([4, 9])
            model.importAudio(from: picker)
            model.startRecording()
            media.recording = Data([5, 8])
            model.stopAndSaveRecording()
            XCTAssertTrue(model.personalClips.count == 5 && !model.isRecording)
            model.prepareAudioExport(clip)
            let handle = try XCTUnwrap(media.share)
            let data = try XCTUnwrap(media.audio.deliver(handle, owner: owner))
            XCTAssertTrue(data == Data([reverse ? 2 : 1]))
            model.playSelectedRecoveryAudio()
            XCTAssertTrue(model.playbackState == .playing(clip.id.uuidString))
            model.createStructuredExport()
            await model.installationWriter?.value
            let share = try XCTUnwrap(model.installationShare)
            XCTAssertNotNil(share.deliver())
            model.startRecording()
            model.signOut()
            XCTAssertTrue(!model.isRecording && model.playbackState == .idle && share.deliver() == nil)
            try shell.resume(XCTUnwrap(shell.closing))
            let other = try await select(reverse ? rig.first : rig.second, source, shell)
            let successor = try XCTUnwrap(rig.journal.deviceEffects.active)
            let peer = try XCTUnwrap(other.personalClips.first { $0.id == clip.id })
            other.prepareAudioExport(peer)
            let live = try XCTUnwrap(media.share)
            model.cleanupAudioExport()
            model.deleteClip(clip)
            model.play(clip)
            try share.remove()
            XCTAssertNil(share.deliver())
            XCTAssertNil(media.audio.deliver(handle, owner: owner))
            XCTAssertTrue(media.audio.deliver(live, owner: successor) == Data([reverse ? 1 : 2]))
            try media.audio.prepare(peer.id, owner: successor)
            other.deleteClip(peer)
            XCTAssertNil(media.audio.deliver(live, owner: successor))
            XCTAssertThrowsError(try media.audio.preparedBytes(peer.id, owner: successor))
            XCTAssertTrue(other.personalClips.count == 2 && other.recoveryAudioDefault == nil)
            other.signOut()
            try shell.resume(XCTUnwrap(shell.closing))
            let returned = try await select(first, source, shell)
            XCTAssertTrue(returned.personalClips.count == 5)
            let fresh = try XCTUnwrap(rig.journal.deviceEffects.active)
            try media.audio.corruptClipForTest(clip.id, owner: fresh, bytes: Data([9]))
            returned.playSelectedRecoveryAudio()
            XCTAssertTrue(returned.playbackState == .visualFallback)
        }
    }
}
