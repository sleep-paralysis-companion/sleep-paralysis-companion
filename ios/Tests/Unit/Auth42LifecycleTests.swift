import Foundation
@testable import SleepParalysisCompanion
import XCTest

@MainActor
final class Auth42LifecycleTests: XCTestCase {
    private func launch(_ source: Auth41Installation) -> InstallationSession {
        let shell = InstallationSession.isolated(authority: source) { makeTestAppModel(isolatedPresentation: true) }
        shell.launch()
        return shell
    }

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

    private var draft: ScheduleUIModel {
        var value = ScheduleUIModel.newSleep
        value.repeatWeekdaysMask = 1
        value.isEnabled = true
        return value
    }

    func testPersistBeforeReconcileAndCollidingReturn() async throws {
        for reverse in [false, true] {
            let rig = try await Auth34Rig(self, forward: reverse)
            defer { try? rig.flow.shutdown() }
            let source = Auth41Installation(rig)
            let shell = launch(source)
            let effects = rig.journal.deviceEffects
            let first = reverse ? rig.second : rig.first
            let second = reverse ? rig.first : rig.second
            let model = try await select(first, source, shell)
            let owner = try XCTUnwrap(effects.active)
            let schedule = draft
            model.setPath([.alarmHistory, .alarmScheduleEditor])
            var inspected = false
            effects.beforeReconcile = { [weak effects] in
                inspected = true
                XCTAssertTrue(model.path.isEmpty && model.launchDestination == .home)
                XCTAssertTrue(effects?.schedules.saved(owner).first?.id == schedule.id)
            }
            XCTAssertTrue(model.saveScheduleUI(schedule))
            XCTAssertTrue(inspected)
            effects.beforeReconcile = nil
            let stored = model.alarmSchedules
            let history = model.checkIns
            model.startSleepSession()
            XCTAssertTrue(model.isSleepSessionPresented && model.sleepSessionStartedAt != nil)
            XCTAssertTrue(model.performSleepSessionAudioAction(.startOrResume, presentSession: true))
            model.minimizeSleepSession()
            XCTAssertTrue(!model.isSleepSessionPresented && model.sleepSessionAudioStatus == .playing)
            model.presentActiveSleepSession()
            XCTAssertTrue(model.isSleepSessionPresented)
            model.endSleepSession()
            XCTAssertTrue(model.sleepSessionStartedAt == nil && model.sleepSessionAudioStatus == .ready)
            model.startSleepSession(startAudio: true)
            XCTAssertTrue(model.checkIns == history)
            model.signOut()
            let close = try XCTUnwrap(shell.closing)
            shell.resume(close)
            let other = try await select(second, source, shell)
            XCTAssertTrue(other.alarmSchedules.isEmpty && other.sleepSessionStartedAt == nil)
            var collision = schedule
            collision.wakeMinute = 45
            XCTAssertTrue(other.saveScheduleUI(collision))
            other.startSleepSession()
            let events = effects.schedules.systemEvents
            let timestamp = other.sleepSessionStartedAt
            shell.resume(close)
            model.endSleepSession()
            model.startSleepSession()
            model.triggerAlarmRinging()
            model.snoozeAlarm()
            model.scheduleSnoozeBackupNotification()
            model.startForegroundAlarmMonitoring()
            model.deleteScheduleUI(schedule)
            XCTAssertFalse(model.saveScheduleUI(schedule))
            XCTAssertFalse(model.isAlarmRinging)
            XCTAssertNil(model.foregroundAlarmMonitorTask)
            XCTAssertTrue(other.sleepSessionStartedAt == timestamp && timestamp != nil)
            XCTAssertTrue(events == effects.schedules.systemEvents)
            XCTAssertThrowsError(try source.reconcile(owner.generation))
            other.signOut()
            try shell.resume(XCTUnwrap(shell.closing))
            var runs = 0
            effects.beforeReconcile = { runs += 1 }
            let returned = try await select(first, source, shell)
            shell.recheck()
            returned.handleScenePhase(.active)
            XCTAssertTrue(returned.alarmSchedules == stored && returned.checkIns == history)
            XCTAssertEqual(runs, 1)
            XCTAssertTrue(effects.active?.root == owner.root && effects.active?.generation != owner.generation)
            XCTAssertTrue(returned.sleepSessionStartedAt == nil)
            returned.deleteScheduleUI(schedule)
            XCTAssertTrue(returned.alarmSchedules.isEmpty && effects.schedules.systemEvents.isEmpty)
        }
    }

    func testDrainRetainsShieldUntilLateCompletionAndVerifiedCancellation() async throws {
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        let source = Auth41Installation(rig)
        let shell = launch(source)
        let model = try await select(rig.first, source, shell)
        let effects = rig.journal.deviceEffects
        let owner = try XCTUnwrap(effects.active)
        let schedules = effects.schedules
        schedules.holdAdds = true
        XCTAssertTrue(model.saveScheduleUI(draft))
        model.signOut()
        let close = try XCTUnwrap(shell.closing)
        shell.resume(close)
        XCTAssertTrue(shell.current == nil && shell.closing == close && effects.residual == owner)
        XCTAssertFalse(model.saveScheduleUI(draft))
        XCTAssertThrowsError(try source.choose(.google))
        schedules.completeLateAdds()
        schedules.failCancellation = true
        shell.resume(close)
        XCTAssertTrue(shell.current == nil && effects.residual == owner)
        try rig.restart()
        let restored = launch(Auth41Installation(rig))
        XCTAssertTrue(restored.current == nil && restored.closing == close)
        restored.resume(UUID())
        XCTAssertTrue(restored.current == nil)
        schedules.failCancellation = false
        restored.resume(close)
        XCTAssertTrue(restored.current?.launchDestination == .authentication)
        XCTAssertTrue(effects.residual == nil && schedules.systemEvents.isEmpty)
        XCTAssertEqual(rig.journal.completions[close]?[.saves], 1)
        XCTAssertEqual(rig.journal.calls[close]?[.saves], 3)
    }

    func testCapturedWidgetCollisionAndActivityFailureAcrossReturn() async throws {
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        let source = Auth41Installation(rig)
        let shell = launch(source)
        let model = try await select(rig.first, source, shell)
        let effects = rig.journal.deviceEffects
        let surfaces = effects.surfaces
        let first = try XCTUnwrap(effects.active)
        let time = Date(timeIntervalSince1970: 100)
        let id = UUID()
        let expiry = time.addingTimeInterval(60)
        let old = try XCTUnwrap(surfaces.capture(
            id: id, owner: first, kind: .widget, action: .startOrResume, expiresAt: expiry
        ))
        XCTAssertTrue(surfaces.enqueue(old))
        model.startSleepSession(startAudio: true)
        let activity = try XCTUnwrap(surfaces.capture(
            owner: first, kind: .activity, action: .pause, expiresAt: expiry
        ))
        XCTAssertTrue(surfaces.enqueue(activity))
        model.minimizeSleepSession()
        XCTAssertTrue(source.deliver(activity, to: model, now: time))
        XCTAssertTrue(!model.isSleepSessionPresented && model.sleepSessionAudioStatus == .paused)
        let link = try XCTUnwrap(surfaces.capture(
            owner: first, kind: .deepLink, action: .startOrResume, expiresAt: expiry
        ))
        XCTAssertTrue(surfaces.enqueue(link))
        XCTAssertTrue(source.deliver(link, to: model, now: time))
        XCTAssertTrue(model.isSleepSessionPresented && model.sleepSessionAudioStatus == .paused)
        surfaces.failNextEnd = true
        model.signOut()
        let operation = try XCTUnwrap(shell.closing)
        shell.resume(operation)
        XCTAssertTrue(shell.current == nil && surfaces.activityActive && !surfaces.idleTimerDisabled)
        shell.resume(operation)
        XCTAssertEqual(surfaces.counts.endRetries, 1)
        let other = try await select(rig.second, source, shell)
        XCTAssertFalse(source.deliver(old, to: other, now: time))
        other.signOut()
        try shell.resume(XCTUnwrap(shell.closing))
        let returned = try await select(rig.first, source, shell)
        let history = returned.checkIns
        let current = try XCTUnwrap(effects.active)
        let fresh = try XCTUnwrap(surfaces.capture(
            id: id, owner: current, kind: .widget, action: .startOrResume, expiresAt: expiry
        ))
        XCTAssertTrue(surfaces.enqueue(fresh))
        XCTAssertFalse(source.deliver(old, to: returned, now: time))
        XCTAssertNil(surfaces.deliver(old, now: time))
        XCTAssertTrue(source.deliver(fresh, to: returned, now: time))
        XCTAssertTrue(returned.checkIns == history && returned.sleepSessionAudioStatus == .playing)
        XCTAssertEqual(surfaces.counts.delivered, 3)
        XCTAssertEqual(surfaces.counts.withdrawals, 1)
    }

    func testReturnFailurePreservesSavedScheduleAndSurfacesRecovery() async throws {
        let rig = try await Auth34Rig(self)
        defer { try? rig.flow.shutdown() }
        let source = Auth41Installation(rig)
        let shell = launch(source)
        let model = try await select(rig.first, source, shell)
        let service = rig.journal.deviceEffects.schedules
        XCTAssertTrue(model.saveScheduleUI(draft))
        let saved = model.alarmSchedules
        model.signOut()
        try shell.resume(XCTUnwrap(shell.closing))
        service.failNextAdd = true
        let returned = try await select(rig.first, source, shell)
        XCTAssertTrue(returned.alarmSchedules == saved && returned.launchDestination == .home)
        XCTAssertTrue(returned.feedbackMessage != nil)
        shell.recheck()
        XCTAssertEqual(service.counters.reconcile.invoked, 3)
        XCTAssertEqual(service.counters.permissionRequests, 0)
        XCTAssertTrue(try returned.saveScheduleUI(ScheduleUIModel(XCTUnwrap(saved.first))))
        XCTAssertEqual(service.counters.add.retried, 1)
    }
}
