import Foundation
@testable import SleepParalysisCompanion
import SwiftUI
import XCTest

@MainActor
final class Auth41ShellTests: XCTestCase {
    private func launch(_ source: Auth41Installation, state: String = "") -> InstallationSession {
        let shell = InstallationSession.isolated(authority: source) { makeTestAppModel(isolatedPresentation: true) }
        shell.launch(restoring: state)
        return shell
    }

    private func select(
        _ owner: Auth32Principal, in shell: InstallationSession, source: Auth41Installation
    ) async throws -> AppModel {
        let chooser = try XCTUnwrap(shell.current)
        XCTAssertTrue(chooser.launchDestination == .authentication && chooser.savedAccountEntryHint == .empty)
        chooser.signIn(provider: .google)
        let id = try XCTUnwrap(shell.pending)
        chooser.signIn(provider: .apple)
        try await source.returned(id, owner: owner)
        XCTAssertTrue(shell.current == nil && shell.pending == id)
        shell.resolve(id, accepting: true)
        let model = try XCTUnwrap(shell.current)
        XCTAssertTrue(model.userID == owner.subject && model.permitsPresentation)
        XCTAssertTrue(model.checkIns.count == 2 && model.personalClips.count == 3)
        return model
    }

    func testSwitchCancelAndReturnAcrossTwoRoots() async throws {
        for reverse in [false, true] {
            let rig = try await Auth34Rig(self, forward: reverse)
            defer { try? rig.flow.shutdown() }
            let source = Auth41Installation(rig)
            let shell = launch(source)
            let roots = (0 ..< 2).map { _ in
                UIHostingController(rootView: AppRootView(installation: shell).environment(\.scenePhase, .active))
            }
            for root in roots {
                root.view.layoutIfNeeded()
            }
            let first = reverse ? rig.second : rig.first
            let other = reverse ? rig.first : rig.second
            let model = try await select(first, in: shell, source: source)
            let profile = model.profile
            let clips = model.personalClips
            let history = model.checkIns
            let before = try rig.images()
            let generation = model.installationGeneration
            model.setPath([.dataPrivacy])
            model.presentSheet(.structuredExport)
            let state = model.restorationValue
            model.signOut()
            let operation = try XCTUnwrap(shell.closing)
            XCTAssertTrue(shell.current == nil && model.path.isEmpty && model.presentedSheet == nil)
            XCTAssertTrue(model.personalClips.isEmpty && model.checkIns.isEmpty && model.profile == nil)
            shell.resume(operation)
            let chooser = try XCTUnwrap(shell.current)
            chooser.signIn(provider: .google)
            let mistake = try XCTUnwrap(shell.pending)
            try await source.returned(mistake, owner: other)
            shell.resolve(mistake, accepting: false)
            XCTAssertTrue(source.sandbox?.disposed == true)
            try rig.slots.requireEmpty()
            let replacement = try await select(other, in: shell, source: source)
            XCTAssertTrue(replacement.profileID == profile?.id && replacement.profile != profile)
            XCTAssertTrue(replacement.profile?.onboardingCompletedAt != profile?.onboardingCompletedAt)
            shell.resolve(mistake, accepting: true)
            shell.resume(operation)
            model.signOut()
            model.setPath([.account])
            try model.openDeepLink(XCTUnwrap(URL(string: "spc://privacy")))
            XCTAssertFalse(model.requestSleepSessionAudioAction(.startOrResume))
            XCTAssertTrue(model.path.isEmpty && replacement.path.isEmpty && shell.current === replacement)
            XCTAssertTrue(replacement.installationGeneration != generation && replacement.restorationValue != state)
            replacement.signOut()
            try shell.resume(XCTUnwrap(shell.closing))
            let returned = try await select(first, in: shell, source: source)
            XCTAssertTrue(returned.profile == profile && returned.personalClips == clips && returned
                .checkIns == history)
            XCTAssertTrue(returned.installationGeneration != generation && returned.path.isEmpty)
            XCTAssertTrue(try rig.images() == before && source.selections == 4)
            for root in roots {
                root.view.layoutIfNeeded()
            }
        }
    }

    func testRelaunchWhileDrainingAndFailedExport() async throws {
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        let source = Auth41Installation(rig)
        let shell = launch(source)
        let model = try await select(rig.first, in: shell, source: source)
        model.signOut()
        let operation = try XCTUnwrap(shell.closing)
        rig.journal.failed = .exports
        shell.resume(operation)
        XCTAssertTrue(shell.current == nil && shell.closing == operation)
        try rig.restart()
        let fresh = launch(Auth41Installation(rig))
        XCTAssertTrue(fresh.current == nil && fresh.closing == operation)
        rig.journal.failed = nil
        shell.resume(operation)
        XCTAssertTrue(shell.current == nil && fresh.current == nil)
        fresh.resume(UUID())
        XCTAssertTrue(fresh.current == nil)
        fresh.resume(operation)
        XCTAssertTrue(fresh.current?.launchDestination == .authentication)
        XCTAssertTrue(rig.slots.removals == [1, 1, 1])
    }

    func testRestorationAndForegroundProof() async throws {
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        let source = Auth41Installation(rig)
        let shell = launch(source)
        let first = try await select(rig.first, in: shell, source: source)
        try first.openDeepLink(XCTUnwrap(URL(string: "spc://privacy")))
        XCTAssertTrue(first.path == [.dataPrivacy])
        let saved = first.restorationValue
        try rig.restart()
        let restored = launch(Auth41Installation(rig), state: saved)
        let model = try XCTUnwrap(restored.current)
        XCTAssertTrue(model.path == [.dataPrivacy])
        model.presentSheet(.structuredExport)
        model.handleScenePhase(.background)
        XCTAssertNil(model.presentedSheet)
        rig.slots.locked = true
        model.handleScenePhase(.active)
        XCTAssertNil(restored.current)
        rig.slots.locked = false
        restored.recheck()
        let unlocked = try XCTUnwrap(restored.current)
        XCTAssertTrue(unlocked !== model && unlocked.userID == rig.first.subject)
        unlocked.signOut()
        try restored.resume(XCTUnwrap(restored.closing))
        let next = Auth41Installation(rig)
        let second = launch(next)
        _ = try await select(rig.second, in: second, source: next)
        try rig.restart()
        let stale = launch(Auth41Installation(rig), state: saved)
        XCTAssertTrue(stale.current?.userID == rig.second.subject && stale.current?.path.isEmpty == true)
    }
}

extension Auth41ShellTests {
    func testTwoHostedWindowsDriveOneLogout() async throws {
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        let source = Auth41Installation(rig)
        let shell = launch(source)
        let model = try await select(rig.first, in: shell, source: source)
        model.selectTab(.me)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let windows = (0 ..< 2).map { _ in
            let window = UIWindow(windowScene: scene)
            window.rootViewController = UIHostingController(
                rootView: AppRootView(installation: shell).environment(\.scenePhase, .active)
            )
            window.isHidden = false
            window.layoutIfNeeded()
            return window
        }
        defer { for window in windows {
            window.isHidden = true
        } }
        let verified = expectation(description: "Both roots observe one verified closure")
        model.signOut()
        model.signOut()
        XCTAssertTrue(shell.current == nil && shell.closing != nil && model.profile == nil)
        let wait = Task { @MainActor in
            while !Task.isCancelled {
                if shell.current?.launchDestination == .authentication {
                    verified.fulfill()
                    return
                }
                await Task.yield()
            }
        }
        defer { wait.cancel() }
        await fulfillment(of: [verified], timeout: 5)
        XCTAssertTrue(rig.slots.removals == [1, 1, 1] && source.selections == 1 && rig.flow.worker == nil)
    }

    func testInterruptedAttemptAndUncertainCleanupRemainBound() async throws {
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        let source = Auth41Installation(rig)
        let shell = launch(source)
        shell.current?.signIn(provider: .google)
        let abandoned = try XCTUnwrap(shell.pending)
        let sandbox = try XCTUnwrap(source.sandbox)
        shell.obscure()
        XCTAssertTrue(sandbox.disposed)
        let model = try await select(rig.second, in: shell, source: source)
        shell.resolve(abandoned, accepting: true)
        XCTAssertTrue(shell.current === model)
        rig.journal.loseReply = true
        model.signOut()
        XCTAssertTrue(shell.current == nil && model.profile == nil)
        rig.journal.loseReply = false
        shell.recheck()
        let operation = try XCTUnwrap(shell.closing)
        shell.resume(operation)
        XCTAssertTrue(shell.current?.launchDestination == .authentication && rig.flow.worker == nil)
    }
}

extension Auth41ShellTests {
    func testRejectsUnscopedAndUnknownRestorationAndDamagedCandidate() async throws {
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        let source = Auth41Installation(rig)
        let shell = launch(source)
        shell.current?.signIn(provider: .google)
        let attempt = try XCTUnwrap(shell.pending)
        try await source.returned(attempt, owner: rig.first)
        try source.sandbox?.remove(key: Auth34SDKStorage.key)
        shell.resolve(attempt, accepting: true)
        XCTAssertTrue(shell.current?.launchDestination == .authentication && rig.flow.worker == nil)
        let model = try await select(rig.first, in: shell, source: source)
        model.setPath([.dataPrivacy])
        let data = try XCTUnwrap(Data(base64Encoded: model.restorationValue))
        let original = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for key in ["version", "path", "generation", "profileID"] {
            var invalid = original
            switch key {
            case "version": invalid[key] = -1
            case "path": invalid[key] = ["unknown"]
            case "generation": invalid[key] = nil
            default: invalid[key] = UUID().uuidString
            }
            let state = try JSONSerialization.data(withJSONObject: invalid).base64EncodedString()
            try rig.restart()
            let fresh = launch(Auth41Installation(rig), state: state)
            XCTAssertTrue(fresh.current?.path.isEmpty == true && fresh.current?.userID == rig.first.subject)
        }
    }
}
